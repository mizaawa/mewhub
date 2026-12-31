import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Breakpoint where Chat and Work keep a collapsible left sidebar docked.
const double kDesktopSidebarBreakpoint = 900.0;

/// Breakpoint where Work keeps a collapsible right Inspector docked.
const double kDesktopInspectorBreakpoint = 1080.0;

/// Breakpoint where Chat docks the Conversation Map on the right instead of
/// replacing the main message column.
const double kDesktopMapBreakpoint = 1160.0;

/// Maximum readable width for the Chat message stream and composer on desktop.
const double kReadableChatMaxWidth = 880.0;

/// Maximum readable width for the Work timeline and composer on desktop.
const double kReadableWorkMaxWidth = 940.0;

/// Height of MewHub's custom frameless desktop window title bar on Windows.
const double kDesktopWindowTitleBarHeight = 36.0;

/// Platform detection helpers for MewHub's native desktop builds.
abstract final class MewDesktop {
  static bool get isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  static bool get isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static bool get isWindows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// True on native Windows builds where the Win32 runner strips the system
  /// caption bar and Flutter paints the custom integrated window title bar.
  static bool get hasCustomWindowChrome => !kIsWeb && Platform.isWindows;

  static String get primaryModifierLabel => isMacOS ? '⌘' : 'Ctrl';
}

/// Centers [child] within [maxWidth] on wide desktop viewports while letting it
/// span full width naturally on compact mobile screens.
class MewReadableColumn extends StatelessWidget {
  const MewReadableColumn({
    super.key,
    required this.maxWidth,
    required this.child,
    this.alignment = Alignment.topCenter,
    this.padding = EdgeInsets.zero,
  });

  final double maxWidth;
  final Widget child;
  final AlignmentGeometry alignment;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    Widget content = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: child,
    );
    if (padding != EdgeInsets.zero) {
      content = Padding(padding: padding, child: content);
    }
    return Align(alignment: alignment, widthFactor: 1.0, child: content);
  }
}

/// IME-safe desktop composer keyboard handler.
///
/// Submits on a bare `Enter` / `NumpadEnter` key-down only when no IME
/// composition session is active and no modifier (`Shift`, `Alt`, `Control`,
/// `Meta`) is held, so `Shift+Enter` inserts a newline and CJK candidate
/// confirmation never sends prematurely.
KeyEventResult handleDesktopComposerKeyEvent(TextEditingController ctrl, KeyEvent event, VoidCallback onSubmit) {
  if (event is! KeyDownEvent) return KeyEventResult.ignored;
  final key = event.logicalKey;
  if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) {
    return KeyEventResult.ignored;
  }

  final composing = ctrl.value.composing;
  if (composing.isValid && !composing.isCollapsed) {
    return KeyEventResult.ignored;
  }

  final keyboard = HardwareKeyboard.instance;
  if (keyboard.isShiftPressed || keyboard.isAltPressed || keyboard.isControlPressed || keyboard.isMetaPressed) {
    return KeyEventResult.ignored;
  }

  onSubmit();
  return KeyEventResult.handled;
}
