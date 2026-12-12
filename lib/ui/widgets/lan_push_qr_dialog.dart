import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/sources/lan_push_server.dart';
import '../../core/sources/source_manager.dart';
import '../theme/cupo_theme.dart';

/// Opens the ephemeral LAN QR push modal shared by [SettingsPage] and [LivePage].
Future<void> showLanPushQrDialog(
  BuildContext context, {
  required SourceManager sourceManager,
  required void Function(LanPushPayload payload, LanPushResult result)
      onPushApplied,
  String title = '手机扫码局域网推送',
  String readyHint =
      '手机连同一 Wi-Fi 扫码，即可推送订阅链接、直播源 (M3U / TXT)、JSON 文件或网盘 Cookie',
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => LanPushQrDialog(
      sourceManager: sourceManager,
      onPushApplied: onPushApplied,
      title: title,
      readyHint: readyHint,
    ),
  );
}

/// Ephemeral LAN QR push modal: starts [LanPushServer] on open and strictly
/// stops it on close / dispose so zero ports stay open when idle.
class LanPushQrDialog extends StatefulWidget {
  const LanPushQrDialog({
    super.key,
    required this.sourceManager,
    required this.onPushApplied,
    this.title = '手机扫码局域网推送',
    this.readyHint =
        '手机连同一 Wi-Fi 扫码，即可推送订阅链接、直播源 (M3U / TXT)、JSON 文件或网盘 Cookie',
  });

  final SourceManager sourceManager;
  final void Function(LanPushPayload payload, LanPushResult result)
      onPushApplied;
  final String title;
  final String readyHint;

  @override
  State<LanPushQrDialog> createState() => _LanPushQrDialogState();
}

class _LanPushQrDialogState extends State<LanPushQrDialog> {
  late final LanPushServer _server;
  String? _pushUrl;
  bool _starting = true;
  bool _lastPushOk = false;
  String _statusText = '正在启动局域网推送服务...';

  @override
  void initState() {
    super.initState();
    _server = LanPushServer(
      onPush: _handleIncomingPush,
    );
    _startServer();
  }

  @override
  void dispose() {
    unawaited(_server.stop());
    super.dispose();
  }

  Future<void> _startServer() async {
    try {
      final url = await _server.start();
      if (!mounted) {
        await _server.stop();
        return;
      }
      setState(() {
        _pushUrl = url;
        _starting = false;
        _statusText = widget.readyHint;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _statusText = '局域网服务启动失败：$e';
      });
    }
  }

  Future<LanPushResult> _handleIncomingPush(LanPushPayload payload) async {
    if (mounted) {
      setState(() {
        _lastPushOk = false;
        _statusText = '正在接收并导入手机推送配置...';
      });
    }
    final result = await LanPushServer.applyPayloadToSourceManager(
      widget.sourceManager,
      payload,
    );
    if (mounted) {
      setState(() {
        _lastPushOk = result.ok;
        _statusText =
            result.ok ? '已接收：${result.message}' : '推送失败：${result.message}';
      });
      widget.onPushApplied(payload, result);
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final url = _pushUrl;

    return AlertDialog(
      backgroundColor: CupoColors.surface,
      title: Row(
        children: [
          const Icon(Icons.qr_code_2_rounded, color: CupoColors.red, size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.title,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 340,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 224,
                height: 224,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                alignment: Alignment.center,
                child: _starting
                    ? const CircularProgressIndicator(color: CupoColors.red)
                    : (url != null
                        ? QrImageView(
                            data: url,
                            version: QrVersions.auto,
                            size: 200,
                            backgroundColor: Colors.white,
                          )
                        : const Icon(
                            Icons.wifi_off_rounded,
                            color: CupoColors.red,
                            size: 48,
                          )),
              ),
              if (url != null) ...[
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: CupoColors.surfaceElevated,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: SelectableText(
                          url,
                          style: const TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: '复制地址',
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: url));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('已复制局域网推送地址')),
                          );
                        },
                        icon: const Icon(
                          Icons.copy_rounded,
                          size: 16,
                          color: CupoColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: _lastPushOk
                      ? CupoColors.success.withValues(alpha: 0.14)
                      : CupoColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _lastPushOk
                        ? CupoColors.success.withValues(alpha: 0.45)
                        : CupoColors.hairline,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _lastPushOk
                          ? Icons.check_circle_rounded
                          : Icons.cell_tower_rounded,
                      size: 18,
                      color: _lastPushOk
                          ? CupoColors.success
                          : CupoColors.textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _statusText,
                        style: TextStyle(
                          color: _lastPushOk
                              ? CupoColors.success
                              : CupoColors.textSecondary,
                          fontSize: 12.5,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '关闭此窗口将立即停止本地端口监听',
                style: TextStyle(
                  color: CupoColors.textMuted,
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('完成并关闭服务'),
        ),
      ],
    );
  }
}
