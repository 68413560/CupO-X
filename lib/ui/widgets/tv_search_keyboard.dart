import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/cupo_theme.dart';
import 'tv_focusable.dart';

/// Netflix-style built-in TV remote virtual keyboard with a deterministic 2D
/// D-Pad focus matrix:
/// - Top action row: `[退格] [清空] [搜索]`
/// - 6x6 alphanumeric grid: `A–Z` + `1–9`, `0`
/// - Bottom subtle utility toggle: `[系统键盘]` (for occasional Chinese IME)
///
/// Guarantees:
/// - Never pops up Android TV's system soft keyboard.
/// - ArrowUp on top row & ArrowDown on bottom toggle clamp cleanly (`handled`)
///   so focus never jumps back to Browse or the navigation rail by mistake.
/// - ArrowRight on the rightmost column hands focus smoothly to the right-side
///   suggestion strip / poster grid via [onMoveRight].
/// - Remembers the last focused key so pressing Left from the results panel
///   restores focus right back where the user was typing.
class TvSearchKeyboard extends StatefulWidget {
  const TvSearchKeyboard({
    super.key,
    required this.onCharTap,
    required this.onBackspace,
    required this.onClear,
    required this.onSearch,
    required this.onSwitchSystemKeyboard,
    this.onMoveRight,
    this.compact = false,
  });

  final ValueChanged<String> onCharTap;
  final VoidCallback onBackspace;
  final VoidCallback onClear;
  final VoidCallback onSearch;
  final VoidCallback onSwitchSystemKeyboard;

  /// Invoked when the user presses ArrowRight from the rightmost column.
  /// Returns `true` if focus was handed off to the right-side panel.
  final bool Function()? onMoveRight;
  final bool compact;

  /// Deterministic 6x6 alphanumeric layout (26 letters + 10 digits = 36 keys).
  static const List<List<String>> keyRows = [
    ['A', 'B', 'C', 'D', 'E', 'F'],
    ['G', 'H', 'I', 'J', 'K', 'L'],
    ['M', 'N', 'O', 'P', 'Q', 'R'],
    ['S', 'T', 'U', 'V', 'W', 'X'],
    ['Y', 'Z', '1', '2', '3', '4'],
    ['5', '6', '7', '8', '9', '0'],
  ];

  @override
  State<TvSearchKeyboard> createState() => TvSearchKeyboardState();
}

class TvSearchKeyboardState extends State<TvSearchKeyboard> {
  static const int _cols = 6;
  static const int _gridRows = 6;

  final FocusNode _backspaceNode = FocusNode(debugLabel: 'TvKb_Backspace');
  final FocusNode _clearNode = FocusNode(debugLabel: 'TvKb_Clear');
  final FocusNode _searchNode = FocusNode(debugLabel: 'TvKb_Search');
  final FocusNode _sysKbNode = FocusNode(debugLabel: 'TvKb_SystemToggle');

  late final List<List<FocusNode>> _gridNodes = List.generate(
    _gridRows,
    (r) => List.generate(
      _cols,
      (c) => FocusNode(
        debugLabel: 'TvKb_${TvSearchKeyboard.keyRows[r][c]}',
      ),
    ),
  );

  FocusNode? _lastFocusedNode;

  @override
  void initState() {
    super.initState();
    CupoFocusNavigationTracker.ensureInitialized();
  }

  @override
  void dispose() {
    _backspaceNode.dispose();
    _clearNode.dispose();
    _searchNode.dispose();
    _sysKbNode.dispose();
    for (final row in _gridNodes) {
      for (final node in row) {
        node.dispose();
      }
    }
    super.dispose();
  }

  /// Focuses the last active key (or `'A'` on first entry).
  void focusPrimaryKey() {
    final target = (_lastFocusedNode != null &&
            _lastFocusedNode!.canRequestFocus &&
            _lastFocusedNode!.context != null)
        ? _lastFocusedNode!
        : _gridNodes[0][0];
    if (target.canRequestFocus && target.context != null) {
      target.requestFocus();
    }
  }

  /// Returns `true` when focus currently resides inside this virtual keyboard.
  bool get hasKeyboardFocus {
    if (_backspaceNode.hasFocus ||
        _clearNode.hasFocus ||
        _searchNode.hasFocus ||
        _sysKbNode.hasFocus) {
      return true;
    }
    for (final row in _gridNodes) {
      for (final node in row) {
        if (node.hasFocus) return true;
      }
    }
    return false;
  }

  void _recordFocus(FocusNode node, bool focused) {
    if (focused) {
      _lastFocusedNode = node;
    }
  }

  void _focusNode(FocusNode node) {
    CupoFocusNavigationTracker.markDirectionalNavigation();
    if (node.canRequestFocus && node.context != null) {
      node.requestFocus();
    }
  }

  KeyEventResult _handleActionRowKey(int actionIndex, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowUp) {
      // Clamp at top edge — never escape to Browse or left rail.
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      final targetCol = switch (actionIndex) {
        0 => 0,
        1 => 2,
        _ => 4,
      };
      _focusNode(_gridNodes[0][targetCol]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (actionIndex == 0) {
        // Leftmost edge: let CupoShell open navigation rail intentionally.
        return KeyEventResult.ignored;
      }
      _focusNode(actionIndex == 1 ? _backspaceNode : _clearNode);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (actionIndex == 0) {
        _focusNode(_clearNode);
        return KeyEventResult.handled;
      }
      if (actionIndex == 1) {
        _focusNode(_searchNode);
        return KeyEventResult.handled;
      }
      // Rightmost action key (`搜索`): hand off smoothly to right panel.
      widget.onMoveRight?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleGridKey(int row, int col, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowUp) {
      if (row == 0) {
        if (col <= 1) {
          _focusNode(_backspaceNode);
        } else if (col <= 3) {
          _focusNode(_clearNode);
        } else {
          _focusNode(_searchNode);
        }
      } else {
        _focusNode(_gridNodes[row - 1][col]);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      if (row == _gridRows - 1) {
        _focusNode(_sysKbNode);
      } else {
        _focusNode(_gridNodes[row + 1][col]);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (col == 0) {
        // Leftmost column: allow CupoShell to reveal left rail intentionally.
        return KeyEventResult.ignored;
      }
      _focusNode(_gridNodes[row][col - 1]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (col == _cols - 1) {
        // Rightmost column: hand focus cleanly into suggestions / results wall.
        widget.onMoveRight?.call();
        return KeyEventResult.handled;
      }
      _focusNode(_gridNodes[row][col + 1]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleSysKbKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowUp) {
      _focusNode(_gridNodes[_gridRows - 1][2]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      // Clamp at bottom edge.
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      widget.onMoveRight?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final keyHeight = widget.compact ? 34.0 : 38.0;
    final actionHeight = widget.compact ? 34.0 : 38.0;
    final gap = widget.compact ? 5.0 : 6.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Row 0: Action bar [退格] [清空] [搜索]
        Row(
          children: [
            Expanded(
              child: _TvKeyTile(
                key: const ValueKey('tv_kb_backspace'),
                focusNode: _backspaceNode,
                height: actionHeight,
                label: '退格',
                icon: Icons.backspace_outlined,
                fontSize: widget.compact ? 11.5 : 12.5,
                onTap: widget.onBackspace,
                onFocusChange: (f) => _recordFocus(_backspaceNode, f),
                onKeyEvent: (_, e) => _handleActionRowKey(0, e),
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: _TvKeyTile(
                key: const ValueKey('tv_kb_clear'),
                focusNode: _clearNode,
                height: actionHeight,
                label: '清空',
                icon: Icons.delete_sweep_outlined,
                fontSize: widget.compact ? 11.5 : 12.5,
                onTap: widget.onClear,
                onFocusChange: (f) => _recordFocus(_clearNode, f),
                onKeyEvent: (_, e) => _handleActionRowKey(1, e),
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: _TvKeyTile(
                key: const ValueKey('tv_kb_search'),
                focusNode: _searchNode,
                height: actionHeight,
                label: '搜索',
                icon: Icons.search_rounded,
                accent: true,
                fontSize: widget.compact ? 11.5 : 12.5,
                onTap: widget.onSearch,
                onFocusChange: (f) => _recordFocus(_searchNode, f),
                onKeyEvent: (_, e) => _handleActionRowKey(2, e),
              ),
            ),
          ],
        ),
        SizedBox(height: gap + 2),

        // Rows 1–6: Deterministic 6x6 A–Z + 0–9 grid
        for (var r = 0; r < _gridRows; r++) ...[
          if (r > 0) SizedBox(height: gap),
          Row(
            children: [
              for (var c = 0; c < _cols; c++) ...[
                if (c > 0) SizedBox(width: gap),
                Expanded(
                  child: _TvKeyTile(
                    key: ValueKey('tv_kb_key_${TvSearchKeyboard.keyRows[r][c]}'),
                    focusNode: _gridNodes[r][c],
                    height: keyHeight,
                    label: TvSearchKeyboard.keyRows[r][c],
                    fontSize: widget.compact ? 14.0 : 15.5,
                    isDigit: r >= 4 && (r > 4 || c >= 2),
                    onTap: () => widget.onCharTap(
                      TvSearchKeyboard.keyRows[r][c],
                    ),
                    onFocusChange: (f) => _recordFocus(_gridNodes[r][c], f),
                    onKeyEvent: (_, e) => _handleGridKey(r, c, e),
                  ),
                ),
              ],
            ],
          ),
        ],

        SizedBox(height: gap + 4),

        // Bottom subtle utility button for occasional system IME Chinese input
        _TvKeyTile(
          key: const ValueKey('tv_kb_system_toggle'),
          focusNode: _sysKbNode,
          height: widget.compact ? 30.0 : 32.0,
          label: '系统键盘（手输中文）',
          icon: Icons.keyboard_alt_outlined,
          subtle: true,
          fontSize: 11.5,
          onTap: widget.onSwitchSystemKeyboard,
          onFocusChange: (f) => _recordFocus(_sysKbNode, f),
          onKeyEvent: (_, e) => _handleSysKbKey(e),
        ),
      ],
    );
  }
}

class _TvKeyTile extends StatefulWidget {
  const _TvKeyTile({
    super.key,
    required this.focusNode,
    required this.height,
    required this.label,
    required this.onTap,
    required this.onFocusChange,
    required this.onKeyEvent,
    this.icon,
    this.fontSize = 15,
    this.accent = false,
    this.subtle = false,
    this.isDigit = false,
  });

  final FocusNode focusNode;
  final double height;
  final String label;
  final IconData? icon;
  final double fontSize;
  final bool accent;
  final bool subtle;
  final bool isDigit;
  final VoidCallback onTap;
  final ValueChanged<bool> onFocusChange;
  final KeyEventResult Function(FocusNode node, KeyEvent event) onKeyEvent;

  @override
  State<_TvKeyTile> createState() => _TvKeyTileState();
}

class _TvKeyTileState extends State<_TvKeyTile> {
  Timer? _pressTimer;
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  @override
  void dispose() {
    _pressTimer?.cancel();
    super.dispose();
  }

  void _trigger() {
    _pressTimer?.cancel();
    setState(() => _pressed = true);
    _pressTimer = Timer(const Duration(milliseconds: 90), () {
      if (mounted && _pressed) {
        setState(() => _pressed = false);
      }
    });
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    final Color bgColor;
    if (widget.accent) {
      bgColor = _focused
          ? CupoColors.redHover
          : CupoColors.red.withValues(alpha: _hovered ? 0.96 : 0.88);
    } else if (widget.subtle) {
      bgColor = _focused
          ? CupoColors.surfaceElevated
          : Colors.white.withValues(alpha: _hovered ? 0.07 : 0.03);
    } else {
      bgColor = _focused
          ? const Color(0xFF282F40)
          : (widget.isDigit
              ? const Color(0xFF151924)
              : const Color(0xFF191E2A));
    }

    final borderColor = _focused
        ? Colors.white.withValues(alpha: 0.98)
        : (widget.accent
            ? CupoColors.red
            : (active ? CupoColors.hairlineStrong : CupoColors.hairline));

    final fgColor = _focused || widget.accent
        ? Colors.white
        : (widget.subtle
            ? CupoColors.textSecondary
            : (widget.isDigit
                ? CupoColors.gold.withValues(alpha: 0.92)
                : CupoColors.textPrimary));

    return Focus(
      focusNode: widget.focusNode,
      canRequestFocus: true,
      skipTraversal: false,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
        widget.onFocusChange(focused);
      },
      onKeyEvent: (node, event) {
        CupoFocusNavigationTracker.recordKeyEvent(event);
        final custom = widget.onKeyEvent(node, event);
        if (custom == KeyEventResult.handled) {
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent && isTvActivateKey(event.logicalKey)) {
          _trigger();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _trigger,
          child: AnimatedScale(
            scale: _pressed ? 0.94 : (_focused ? 1.07 : 1.0),
            duration: const Duration(milliseconds: 110),
            curve: Curves.easeOutCubic,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              curve: Curves.easeOutCubic,
              height: widget.height,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(widget.subtle ? 9 : 10),
                border: Border.all(
                  color: borderColor,
                  width: _focused ? 2.2 : 0.9,
                ),
                boxShadow: _focused
                    ? [
                        BoxShadow(
                          color: (widget.accent ? CupoColors.red : Colors.white)
                              .withValues(alpha: 0.34),
                          blurRadius: 12,
                          spreadRadius: 0.6,
                        ),
                      ]
                    : const [],
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.icon != null) ...[
                    Icon(
                      widget.icon,
                      size: widget.subtle ? 13 : 14,
                      color: fgColor,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: fgColor,
                        fontSize: widget.fontSize,
                        fontWeight: _focused || widget.accent
                            ? FontWeight.w800
                            : FontWeight.w600,
                        letterSpacing: widget.icon == null ? 0.4 : 0,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
