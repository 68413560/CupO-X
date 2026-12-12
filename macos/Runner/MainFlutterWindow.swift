import AVFoundation
import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var nativeEdrController: CupoMacNativeEdrController?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.appearance = NSAppearance(named: .darkAqua)
    self.backgroundColor = NSColor(
      red: 0.039,
      green: 0.043,
      blue: 0.055,
      alpha: 1.0
    )

    RegisterGeneratedPlugins(registry: flutterViewController)

    let registrar = flutterViewController.registrar(forPlugin: "CupoNativeEdrPlugin")
    let controller = CupoMacNativeEdrController(messenger: registrar.messenger)
    self.nativeEdrController = controller
    registrar.register(
      CupoMacNativeEdrViewFactory(controller: controller),
      withId: "com.cupox.player/native_edr_view"
    )

    super.awakeFromNib()
  }
}

private final class CupoMacNativeEdrView: NSView {
  let playerLayer = AVPlayerLayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer = CALayer()
    layer?.backgroundColor = NSColor.black.cgColor
    playerLayer.videoGravity = .resizeAspect
    if #available(macOS 14.0, *) {
      playerLayer.wantsExtendedDynamicRangeContent = true
    }
    layer?.addSublayer(playerLayer)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.frame = bounds
    CATransaction.commit()
  }
}

private final class CupoMacNativeEdrViewFactory: NSObject, FlutterPlatformViewFactory {
  private weak var controller: CupoMacNativeEdrController?

  init(controller: CupoMacNativeEdrController) {
    self.controller = controller
    super.init()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let view = CupoMacNativeEdrView(frame: .zero)
    controller?.attach(layer: view.playerLayer)
    return view
  }
}

private final class CupoMacNativeEdrController: NSObject {
  private let channel: FlutterMethodChannel
  private let player = AVPlayer()
  private weak var attachedLayer: AVPlayerLayer?

  private var timeObserver: Any?
  private var statusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var durationObs: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var failedObserver: NSObjectProtocol?

  private var targetSpeed: Float = 1.0
  private var isCompleted = false
  private var didEmitFailure = false
  private var currentGravity: AVLayerVideoGravity = .resizeAspect

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupox.player/native_edr_channel",
      binaryMessenger: messenger
    )
    super.init()
    player.automaticallyWaitsToMinimizeStalling = true
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  func attach(layer: AVPlayerLayer) {
    attachedLayer = layer
    layer.videoGravity = currentGravity
    layer.player = player
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "open":
      guard let urlStr = args?["url"] as? String, let url = URL(string: urlStr) else {
        result(FlutterError(code: "INVALID_URL", message: "Invalid stream URL", details: nil))
        return
      }
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      let positionMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      let volume = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      let autoplay = (args?["autoplay"] as? Bool) ?? true
      open(
        url: url,
        headers: headers,
        positionMs: positionMs,
        speed: speed,
        volume: volume,
        autoplay: autoplay
      )
      result(nil)
    case "play":
      isCompleted = false
      player.rate = max(0.25, targetSpeed)
      emitState()
      result(nil)
    case "pause":
      player.pause()
      emitState()
      result(nil)
    case "seekTo":
      let ms = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let target = CMTime(value: max(0, ms), timescale: 1000)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
        self?.emitState()
      }
      result(nil)
    case "setSpeed":
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      targetSpeed = max(0.25, min(4.0, speed))
      if player.timeControlStatus == .playing || player.rate > 0 {
        player.rate = targetSpeed
      }
      result(nil)
    case "setVolume":
      let vol = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      player.volume = max(0.0, min(1.0, vol / 100.0))
      result(nil)
    case "setVideoGravity":
      let mode = (args?["mode"] as? String) ?? "fit"
      switch mode {
      case "cover":
        currentGravity = .resizeAspectFill
      case "fill":
        currentGravity = .resize
      default:
        currentGravity = .resizeAspect
      }
      attachedLayer?.videoGravity = currentGravity
      result(nil)
    case "dispose":
      teardownCurrentItem()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func open(
    url: URL,
    headers: [String: String],
    positionMs: Int64,
    speed: Float,
    volume: Float,
    autoplay: Bool
  ) {
    teardownCurrentItem()

    targetSpeed = max(0.25, min(4.0, speed))
    player.volume = max(0.0, min(1.0, volume / 100.0))
    isCompleted = false
    didEmitFailure = false

    let options: [String: Any]? = headers.isEmpty
      ? nil
      : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    if #available(macOS 11.0, *) {
      item.appliesPerFrameHDRDisplayMetadata = true
    }

    attachedLayer?.player = player
    player.replaceCurrentItem(with: item)

    statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
      guard let self else { return }
      if observed.status == .readyToPlay {
        if positionMs > 0 {
          let target = CMTime(value: positionMs, timescale: 1000)
          self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            if autoplay {
              self.player.rate = self.targetSpeed
            }
            self.emitState()
          }
        } else if autoplay {
          self.player.rate = self.targetSpeed
        }
      } else if observed.status == .failed {
        self.didEmitFailure = true
      }
      self.emitState()
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    durationObs = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }

    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.isCompleted = true
      self?.emitState()
    }

    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.didEmitFailure = true
      self?.emitState()
    }

    let interval = CMTime(seconds: 0.25, preferredTimescale: 1000)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.emitState()
    }

    if autoplay {
      player.play()
    }
    emitState()
  }

  private func teardownCurrentItem() {
    if let obs = timeObserver {
      player.removeTimeObserver(obs)
      timeObserver = nil
    }
    statusObs?.invalidate()
    statusObs = nil
    bufferEmptyObs?.invalidate()
    bufferEmptyObs = nil
    keepUpObs?.invalidate()
    keepUpObs = nil
    durationObs?.invalidate()
    durationObs = nil
    if let endObs = endObserver {
      NotificationCenter.default.removeObserver(endObs)
      endObserver = nil
    }
    if let failObs = failedObserver {
      NotificationCenter.default.removeObserver(failObs)
      failedObserver = nil
    }
    player.pause()
    player.replaceCurrentItem(with: nil)
    isCompleted = false
    didEmitFailure = false
  }

  private func emitState() {
    let item = player.currentItem
    let currentSec = player.currentTime().seconds
    let posMs = (currentSec.isFinite && currentSec > 0) ? Int64(currentSec * 1000.0) : 0
    let durSec = item?.duration.seconds ?? 0
    let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
    let isPlaying = (player.timeControlStatus == .playing) || (player.rate > 0 && !isCompleted)
    let isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate) ||
      (item?.isPlaybackBufferEmpty ?? false && !(item?.isPlaybackLikelyToKeepUp ?? false))
    let failed = didEmitFailure || (item?.status == .failed)
    let errorMsg = item?.error?.localizedDescription ?? ""

    channel.invokeMethod("onState", arguments: [
      "isPlaying": isPlaying,
      "isBuffering": isBuffering,
      "positionMs": posMs,
      "durationMs": durMs,
      "failed": failed,
      "error": errorMsg,
      "completed": isCompleted,
    ])
  }

  deinit {
    teardownCurrentItem()
  }
}
