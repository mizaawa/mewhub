import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Two adjacent pages: chat on the left, conversation map on the right.
/// Keep the chat mounted so the draft and the reading position survive.
/// Nested code/table scrollables and the drawer edge win their own drags.
class MapSwipe extends StatefulWidget {
  const MapSwipe({super.key, required this.chat, required this.map, required this.open, required this.onChanged});
  final Widget chat;
  final Widget? map;
  final bool open;
  final ValueChanged<bool> onChanged;

  /// Android selection areas claim horizontal drags. Register inside them so
  /// an ordinary touch swipe opens the map, but a long press still selects.
  static Widget selectableContent(BuildContext context, Widget child) {
    final scope = context.dependOnInheritedWidgetOfExactType<_SwipeScope>();
    return scope?.state._gestures(child, touchOnly: true) ?? child;
  }

  @override
  State<MapSwipe> createState() => _MapSwipeState();
}

class _MapSwipeState extends State<MapSwipe> with SingleTickerProviderStateMixin {
  // Reversing an unfinished exit starts a fresh visit even though the old
  // list has not yet been unmounted at progress zero.
  int _visit = 0;
  late final _slide = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 210),
    value: widget.open ? 1 : 0,
  );

  @override
  void didUpdateWidget(MapSwipe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.open && !oldWidget.open && _slide.isAnimating) _visit++;
    if (widget.open != oldWidget.open || widget.map == null) _settle();
  }

  void _settle() {
    final goal = widget.open && widget.map != null ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context) || widget.map == null) {
      _slide.value = goal;
    } else {
      _slide.animateTo(goal, curve: Curves.easeOutCubic);
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  Widget _gestures(Widget child, {bool touchOnly = false}) => GestureDetector(
    supportedDevices: touchOnly ? const {PointerDeviceKind.touch} : null,
    dragStartBehavior: DragStartBehavior.down,
    behavior: HitTestBehavior.opaque,
    onHorizontalDragStart: widget.map == null
        ? null
        : (_) {
            _slide.stop();
            if (!widget.open && _slide.value > 0) _visit++;
          },
    onHorizontalDragUpdate: widget.map == null ? null : (d) => _slide.value -= d.delta.dx / context.size!.width,
    onHorizontalDragCancel: widget.map == null ? null : _settle,
    onHorizontalDragEnd: widget.map == null
        ? null
        : (details) {
            final speed = details.velocity.pixelsPerSecond.dx;
            final open = speed.abs() >= 420 ? speed < 0 : _slide.value > (widget.open ? .69 : .31);
            if (open == widget.open) {
              _settle();
            } else {
              widget.onChanged(open);
            }
          },
    child: child,
  );

  @override
  Widget build(BuildContext context) => _gestures(
    AnimatedBuilder(
      animation: _slide,
      builder: (context, _) {
        final progress = _slide.value;
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: progress == 1,
                child: ExcludeFocus(
                  excluding: widget.open,
                  child: FractionalTranslation(
                    translation: Offset(-progress, 0),
                    child: _SwipeScope(state: this, child: widget.chat),
                  ),
                ),
              ),
              if ((progress > 0 || widget.open) && widget.map != null)
                FractionalTranslation(key: ValueKey(_visit), translation: Offset(1 - progress, 0), child: widget.map),
            ],
          ),
        );
      },
    ),
  );
}

class _SwipeScope extends InheritedWidget {
  const _SwipeScope({required this.state, required super.child});
  final _MapSwipeState state;

  @override
  bool updateShouldNotify(_SwipeScope oldWidget) => oldWidget.state != state;
}
