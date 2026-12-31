import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../theme.dart';
import 'desktop_layout.dart';
import 'motion.dart';

/// Platform channel shared with `windows/runner/flutter_window.cpp`.
const String kMewWindowChromeChannelName = 'mewhub/window_chrome';

/// Standard height for MewHub's custom frameless Windows title bar.
const double kMewWindowTitleBarHeight = kDesktopWindowTitleBarHeight;

/// Standard Windows 11 caption button width.
const double kMewWindowCaptionButtonWidth = 46.0;

/// Refined Windows 11 crimson fill on Close button hover and press.
const Color kMewWindowCloseHoverColor = Color(0xFFE81123);
const Color kMewWindowClosePressedColor = Color(0xFFC50F1F);

/// Bridges MewHub's custom Windows title bar UI with Win32 window chrome APIs
/// exposed by `windows/runner/flutter_window.cpp`.
class MewWindowChromeController extends ChangeNotifier {
  MewWindowChromeController({MethodChannel? channel, bool autoAttach = true})
    : _channel = channel ?? const MethodChannel(kMewWindowChromeChannelName) {
    if (autoAttach) {
      attach();
    }
  }

  final MethodChannel _channel;
  bool _attached = false;
  bool _disposed = false;
  bool _isMaximized = false;
  int _stateVersion = 0;
  bool? _lastSyncedDarkMode;
  int? _lastSyncedBackgroundColor;

  static final Map<String, MewWindowChromeController> _activeChannelOwners = <String, MewWindowChromeController>{};

  /// Whether the native top-level Windows host window is currently maximized.
  bool get isMaximized => _isMaximized;

  /// Attaches the native callback handler and hydrates initial maximized state.
  void attach() {
    if (_attached || _disposed) return;
    _attached = true;
    _activeChannelOwners[_channel.name] = this;
    _channel.setMethodCallHandler(_handleNativeCall);
    unawaited(syncMaximizedState());
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onWindowStateChanged') {
      final args = call.arguments;
      if (args is Map) {
        final maximized = args['maximized'];
        if (maximized is bool) {
          _setMaximized(maximized);
        }
      } else if (args is bool) {
        _setMaximized(args);
      }
    }
    return null;
  }

  void _setMaximized(bool value) {
    if (_disposed) return;
    _stateVersion++;
    if (_isMaximized == value) return;
    _isMaximized = value;
    notifyListeners();
  }

  /// Queries Win32 `IsZoomed(hwnd)` to keep the maximize/restore icon synced.
  Future<bool> syncMaximizedState() async {
    if (_disposed) return _isMaximized;
    final versionAtRequest = _stateVersion;
    try {
      final maximized = await _channel.invokeMethod<bool>('isMaximized');
      if (maximized != null && versionAtRequest == _stateVersion) {
        _setMaximized(maximized);
      }
    } on MissingPluginException {
      // Non-Windows platforms or headless tests without a mock handler.
    } on PlatformException {
      // Ignore transient host errors.
    }
    return _isMaximized;
  }

  /// Initiates a native Win32 Aero Snap caption drag (`WM_NCLBUTTONDOWN`).
  Future<void> startDrag() => _invokeVoid('startDrag');

  /// Minimizes the native Windows window.
  Future<void> minimize() => _invokeVoid('minimize');

  /// Toggles between maximized and restored window bounds.
  Future<void> toggleMaximize() async {
    if (_disposed) return;
    try {
      final next = await _channel.invokeMethod<bool>('toggleMaximize');
      if (next != null) {
        _setMaximized(next);
      }
    } on MissingPluginException {
      // No native handler registered.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  /// Requests graceful Win32 window closure (`WM_CLOSE`).
  Future<void> close() => _invokeVoid('close');

  /// Synchronizes DWM immersive dark mode and backing canvas color with theme.
  Future<void> syncTheme({required bool isDark, Color? backgroundColor}) async {
    if (_disposed) return;
    final bgArgb = backgroundColor?.toARGB32();
    if (_lastSyncedDarkMode == isDark && _lastSyncedBackgroundColor == bgArgb) {
      return;
    }
    _lastSyncedDarkMode = isDark;
    _lastSyncedBackgroundColor = bgArgb;
    try {
      await _channel.invokeMethod<void>('setDarkMode', <String, Object>{'dark': isDark, 'backgroundColor': ?bgArgb});
    } on MissingPluginException {
      // No native handler registered.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  Future<void> _invokeVoid(String method) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // No native handler registered.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_attached) {
      if (identical(_activeChannelOwners[_channel.name], this)) {
        _activeChannelOwners.remove(_channel.name);
        _channel.setMethodCallHandler(null);
      }
      _attached = false;
    }
    super.dispose();
  }
}

/// Wraps the root application navigator with MewHub's custom Windows title bar
/// so every route (onboarding, chat, work, settings, dialogs) inherits seamless
/// frameless desktop chrome without clipping or overlapping caption controls.
class MewWindowChromeFrame extends StatefulWidget {
  const MewWindowChromeFrame({
    super.key,
    required this.child,
    this.title = 'MewHub',
    this.controller,
    this.nativeBackgroundColor,
    this.forceEnableForTesting,
  });

  final Widget child;
  final String title;
  final MewWindowChromeController? controller;

  /// Optional resolved non-animated theme background synced to Win32's
  /// `WM_ERASEBKGND` canvas so resizing never flashes an unmatched surface.
  final Color? nativeBackgroundColor;

  /// Overrides automatic Windows platform detection for widget testing.
  final bool? forceEnableForTesting;

  @override
  State<MewWindowChromeFrame> createState() => _MewWindowChromeFrameState();
}

class _MewWindowChromeFrameState extends State<MewWindowChromeFrame> {
  MewWindowChromeController? _ownedController;

  bool get _enabled => widget.forceEnableForTesting ?? MewDesktop.hasCustomWindowChrome;

  MewWindowChromeController? get _activeController {
    if (!_enabled) return null;
    return widget.controller ?? _ownedController;
  }

  @override
  void initState() {
    super.initState();
    _ensureController();
  }

  @override
  void didUpdateWidget(MewWindowChromeFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    _ensureController();
  }

  void _ensureController() {
    if (!_enabled) {
      _ownedController?.dispose();
      _ownedController = null;
      return;
    }
    if (widget.controller != null) {
      _ownedController?.dispose();
      _ownedController = null;
      return;
    }
    _ownedController ??= MewWindowChromeController();
  }

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) {
      return widget.child;
    }

    final controller = _activeController!;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final targetBg = widget.nativeBackgroundColor ?? theme.scaffoldBackgroundColor;
    unawaited(controller.syncTheme(isDark: isDark, backgroundColor: targetBg));

    final mediaQuery = MediaQuery.of(context);
    final contentHeight = math.max(0.0, mediaQuery.size.height - kMewWindowTitleBarHeight);
    final contentMediaQuery = mediaQuery.copyWith(
      size: Size(mediaQuery.size.width, contentHeight),
      padding: mediaQuery.padding.copyWith(top: 0),
      viewPadding: mediaQuery.viewPadding.copyWith(top: 0),
    );

    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              const SizedBox(height: kMewWindowTitleBarHeight),
              Expanded(
                child: MediaQuery(data: contentMediaQuery, child: widget.child),
              ),
            ],
          ),
          // Host the title bar inside a dedicated sibling Overlay so caption
          // button tooltips float smoothly below the 36px bar without becoming
          // the root Overlay for app toasts, dialogs, or hit-testing below.
          Positioned.fill(
            child: _ChromeOverlayHost(
              child: Align(
                alignment: Alignment.topCenter,
                child: MewWindowTitleBar(controller: controller, title: widget.title),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChromeOverlayScope extends InheritedWidget {
  const _ChromeOverlayScope({required this.content, required super.child});

  final Widget content;

  static _ChromeOverlayScope of(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<_ChromeOverlayScope>()!;
  }

  @override
  bool updateShouldNotify(_ChromeOverlayScope oldWidget) => !identical(content, oldWidget.content);
}

class _ChromeOverlayHost extends StatefulWidget {
  const _ChromeOverlayHost({required this.child});

  final Widget child;

  @override
  State<_ChromeOverlayHost> createState() => _ChromeOverlayHostState();
}

class _ChromeOverlayHostState extends State<_ChromeOverlayHost> {
  late final OverlayEntry _entry = OverlayEntry(builder: (context) => _ChromeOverlayScope.of(context).content);
  bool _builtOverlay = false;

  @override
  void dispose() {
    if (_builtOverlay) {
      _entry.remove();
    }
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _builtOverlay = true;
    return _ChromeOverlayScope(
      content: widget.child,
      child: Overlay(initialEntries: <OverlayEntry>[_entry]),
    );
  }
}

/// Sleek, theme-matched custom Windows title bar seamlessly blended into
/// MewHub's light/dark & accent-retinted canvas.
class MewWindowTitleBar extends StatelessWidget {
  const MewWindowTitleBar({super.key, required this.controller, this.title = 'MewHub'});

  final MewWindowChromeController controller;
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final surfaceColor = theme.scaffoldBackgroundColor;
    final dividerColor = mew.subtleBorder.withValues(alpha: dark ? 0.68 : 0.78);
    final wordmarkColor = scheme.onSurface.withValues(alpha: dark ? 0.86 : 0.82);

    return Material(
      key: const ValueKey('mew-window-title-bar'),
      color: surfaceColor,
      surfaceTintColor: Colors.transparent,
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.15,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: dividerColor, width: 0.65)),
          ),
          child: SizedBox(
            height: kMewWindowTitleBarHeight,
            width: double.infinity,
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    key: const ValueKey('window-chrome-drag-region'),
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) => unawaited(controller.startDrag()),
                    onDoubleTap: () => unawaited(controller.toggleMaximize()),
                    child: SizedBox(
                      height: kMewWindowTitleBarHeight,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 12, right: 8),
                        child: Row(
                          children: [
                            _MewTitleBarMicroMark(
                              color: scheme.primary,
                              badgeColor: mew.accentSoft,
                              borderColor: mew.cardBorder.withValues(alpha: dark ? 0.65 : 0.72),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontSize: 12.2,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -0.15,
                                  height: 1.0,
                                  color: wordmarkColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                ListenableBuilder(
                  listenable: controller,
                  builder: (context, _) {
                    final maximized = controller.isMaximized;
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _WindowCaptionButton(
                          key: const ValueKey('window-chrome-minimize'),
                          tooltip: t('最小化', 'Minimize'),
                          kind: _CaptionGlyphKind.minimize,
                          onTap: () => unawaited(controller.minimize()),
                        ),
                        _WindowCaptionButton(
                          key: const ValueKey('window-chrome-maximize'),
                          tooltip: maximized ? t('向下还原', 'Restore') : t('最大化', 'Maximize'),
                          kind: maximized ? _CaptionGlyphKind.restore : _CaptionGlyphKind.maximize,
                          onTap: () => unawaited(controller.toggleMaximize()),
                        ),
                        _WindowCaptionButton(
                          key: const ValueKey('window-chrome-close'),
                          tooltip: t('关闭', 'Close'),
                          kind: _CaptionGlyphKind.close,
                          isClose: true,
                          onTap: () => unawaited(controller.close()),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MewTitleBarMicroMark extends StatelessWidget {
  const _MewTitleBarMicroMark({required this.color, required this.badgeColor, required this.borderColor});

  final Color color;
  final Color badgeColor;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: badgeColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: borderColor, width: 0.7),
      ),
      alignment: Alignment.center,
      child: Image.asset(
        'assets/images/icon_mono.png',
        width: 14,
        height: 14,
        color: color,
        colorBlendMode: BlendMode.srcIn,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => CustomPaint(
          size: const Size.square(12),
          painter: _FallbackMewMarkPainter(color: color),
        ),
      ),
    );
  }
}

class _FallbackMewMarkPainter extends CustomPainter {
  const _FallbackMewMarkPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final w = size.width;
    final h = size.height;
    final head = Path()
      ..moveTo(w * 0.16, h * 0.74)
      ..lineTo(w * 0.16, h * 0.22)
      ..lineTo(w * 0.38, h * 0.38)
      ..quadraticBezierTo(w * 0.5, h * 0.34, w * 0.62, h * 0.38)
      ..lineTo(w * 0.84, h * 0.22)
      ..lineTo(w * 0.84, h * 0.74);
    canvas.drawPath(head, paint);

    final chin = Path()
      ..moveTo(w * 0.28, h * 0.84)
      ..quadraticBezierTo(w * 0.5, h * 0.96, w * 0.72, h * 0.84);
    canvas.drawPath(chin, paint);
  }

  @override
  bool shouldRepaint(_FallbackMewMarkPainter oldDelegate) => oldDelegate.color != color;
}

enum _CaptionGlyphKind { minimize, maximize, restore, close }

class _WindowCaptionButton extends StatefulWidget {
  const _WindowCaptionButton({
    super.key,
    required this.tooltip,
    required this.kind,
    required this.onTap,
    this.isClose = false,
  });

  final String tooltip;
  final _CaptionGlyphKind kind;
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_WindowCaptionButton> createState() => _WindowCaptionButtonState();
}

class _WindowCaptionButtonState extends State<_WindowCaptionButton> {
  bool _hovered = false;
  bool _pressed = false;

  void _setHovered(bool value) {
    if (_hovered == value) return;
    setState(() => _hovered = value);
  }

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final duration = MewMotion.duration(context, MewMotion.instant);

    final Color background;
    final Color foreground;
    if (widget.isClose) {
      if (_pressed) {
        background = kMewWindowClosePressedColor;
        foreground = Colors.white;
      } else if (_hovered) {
        background = kMewWindowCloseHoverColor;
        foreground = Colors.white;
      } else {
        background = Colors.transparent;
        foreground = scheme.onSurface.withValues(alpha: dark ? 0.80 : 0.76);
      }
    } else {
      if (_pressed) {
        background = scheme.onSurface.withValues(alpha: dark ? 0.13 : 0.10);
        foreground = scheme.onSurface;
      } else if (_hovered) {
        background = scheme.onSurface.withValues(alpha: dark ? 0.085 : 0.055);
        foreground = scheme.onSurface;
      } else {
        background = Colors.transparent;
        foreground = scheme.onSurface.withValues(alpha: dark ? 0.80 : 0.76);
      }
    }

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 520),
      preferBelow: true,
      verticalOffset: 20,
      child: Semantics(
        button: true,
        label: widget.tooltip,
        child: MouseRegion(
          cursor: SystemMouseCursors.basic,
          onEnter: (_) => _setHovered(true),
          onExit: (_) {
            _setHovered(false);
            _setPressed(false);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => _setPressed(true),
            onTapUp: (_) => _setPressed(false),
            onTapCancel: () => _setPressed(false),
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: duration,
              curve: Curves.easeOut,
              width: kMewWindowCaptionButtonWidth,
              height: kMewWindowTitleBarHeight,
              color: background,
              alignment: Alignment.center,
              child: CustomPaint(
                size: const Size.square(10),
                painter: _WindowCaptionGlyphPainter(kind: widget.kind, color: foreground),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WindowCaptionGlyphPainter extends CustomPainter {
  const _WindowCaptionGlyphPainter({required this.kind, required this.color});

  final _CaptionGlyphKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    switch (kind) {
      case _CaptionGlyphKind.minimize:
        final y = size.height * 0.5;
        canvas.drawLine(Offset(0.5, y), Offset(size.width - 0.5, y), paint);
        return;

      case _CaptionGlyphKind.maximize:
        final rect = Rect.fromLTWH(0.6, 0.6, size.width - 1.2, size.height - 1.2);
        canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(1.5)), paint);
        return;

      case _CaptionGlyphKind.restore:
        final frontRect = Rect.fromLTWH(0.6, 2.5, size.width - 3.1, size.height - 3.1);
        canvas.drawRRect(RRect.fromRectAndRadius(frontRect, const Radius.circular(1.3)), paint);

        // Back window peek-out behind top-right corner without overlapping the front box.
        final backPath = Path()
          ..moveTo(2.5, 2.5)
          ..lineTo(2.5, 1.7)
          ..quadraticBezierTo(2.5, 0.6, 3.6, 0.6)
          ..lineTo(size.width - 1.7, 0.6)
          ..quadraticBezierTo(size.width - 0.6, 0.6, size.width - 0.6, 1.7)
          ..lineTo(size.width - 0.6, size.height - 3.6)
          ..quadraticBezierTo(size.width - 0.6, size.height - 2.5, size.width - 1.7, size.height - 2.5)
          ..lineTo(frontRect.right, size.height - 2.5);
        canvas.drawPath(backPath, paint);
        return;

      case _CaptionGlyphKind.close:
        paint.strokeWidth = 1.15;
        canvas.drawLine(const Offset(0.8, 0.8), Offset(size.width - 0.8, size.height - 0.8), paint);
        canvas.drawLine(Offset(size.width - 0.8, 0.8), Offset(0.8, size.height - 0.8), paint);
        return;
    }
  }

  @override
  bool shouldRepaint(_WindowCaptionGlyphPainter oldDelegate) => oldDelegate.kind != kind || oldDelegate.color != color;
}
