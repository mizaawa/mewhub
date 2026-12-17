import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Only the reading pane moves. The composer, draft, and chat scroll position
/// survive a visit to the map. Nested code/table scrollables win their drags.
class MapSwipe extends StatefulWidget {
  const MapSwipe({super.key, required this.chat, required this.map, required this.open, required this.onChanged});
  final Widget chat;
  final Widget? map;
  final bool open;
  final ValueChanged<bool> onChanged;
  @override
  State<MapSwipe> createState() => _MapSwipeState();
}

class _MapSwipeState extends State<MapSwipe> with SingleTickerProviderStateMixin {
  late final _slide = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 230),
    value: widget.open ? 1 : 0,
  );

  @override
  void didUpdateWidget(MapSwipe oldWidget) {
    super.didUpdateWidget(oldWidget);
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

  @override
  Widget build(BuildContext context) => GestureDetector(
    dragStartBehavior: DragStartBehavior.down,
    behavior: HitTestBehavior.opaque,
    onHorizontalDragUpdate: widget.map == null ? null : (d) => _slide.value += d.delta.dx / context.size!.width,
    onHorizontalDragCancel: widget.map == null ? null : _settle,
    onHorizontalDragEnd: widget.map == null
        ? null
        : (details) {
            final speed = details.velocity.pixelsPerSecond.dx;
            final open = speed.abs() >= 420 ? speed > 0 : _slide.value > (widget.open ? .69 : .31);
            if (open == widget.open) {
              _settle();
            } else {
              widget.onChanged(open);
            }
          },
    child: AnimatedBuilder(
      animation: _slide,
      builder: (context, _) {
        final progress = _slide.value;
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: progress == 1,
                child: FractionalTranslation(translation: Offset(progress, 0), child: widget.chat),
              ),
              if (progress > 0 && widget.map != null)
                FractionalTranslation(translation: Offset(progress - 1, 0), child: widget.map),
            ],
          ),
        );
      },
    ),
  );
}
