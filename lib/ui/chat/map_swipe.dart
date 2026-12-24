import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Deliberate horizontal travel required before [MapSwipe] claims a drag.
/// Larger than Flutter's 18px touch slop so vertical scrolling and nested
/// horizontal code/table scrollables win first.
const mapSwipeActivationSlop = 32.0;

/// Maximum cumulative vertical travel tolerated before horizontal activation.
/// Any vertical movement beyond this locks out the map swipe for that pointer.
const mapSwipeMaxVerticalDrift = 14.0;

/// Small vertical travel after which horizontal motion must strictly dominate
/// by [mapSwipeDominanceRatio], preventing diagonal thumb scrolls from firing.
const mapSwipeVerticalLockoutSlop = 8.0;

/// Minimum |dx| / |dy| ratio required to treat a gesture as a deliberate swipe.
const mapSwipeDominanceRatio = 2.4;

/// Wrong-direction horizontal drag distance before yielding early to the arena.
const mapSwipeWrongDirectionSlop = 14.0;

/// Minimum horizontal fling velocity (px/s) needed to commit an open or close.
const mapSwipeFlingVelocity = 760.0;

/// Horizontal-to-vertical fling speed dominance required to commit via velocity.
const mapSwipeFlingDominance = 2.2;

/// Minimum slide progress traveled before a velocity flick is allowed to commit.
const mapSwipeMinFlingProgress = 0.08;

/// Slide fraction needed to commit when released slowly without a fast flick.
const mapSwipeCommitFraction = 0.42;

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
  /// an intentional touch swipe opens the map, while long press still selects.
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
    duration: const Duration(milliseconds: 220),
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

  bool _canDragDirection(double dx) {
    if (widget.map == null || dx == 0) return false;
    final progress = _slide.value;
    // Allow catching and reversing an in-flight transition in either direction.
    if (progress > 0 && progress < 1) return true;
    return widget.open ? dx > 0 : dx < 0;
  }

  void _handleDragStart() {
    _slide.stop();
    if (!widget.open && _slide.value > 0) _visit++;
  }

  void _handleDragUpdate(double dx) {
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    _slide.value -= dx / width;
  }

  void _handleDragEnd(Velocity velocity) {
    final vx = velocity.pixelsPerSecond.dx;
    final vy = velocity.pixelsPerSecond.dy;
    final progress = _slide.value;
    final movedEnoughForFlick = widget.open
        ? (1 - progress) >= mapSwipeMinFlingProgress
        : progress >= mapSwipeMinFlingProgress;
    final strongHorizontalFlick =
        movedEnoughForFlick && vx.abs() >= mapSwipeFlingVelocity && vx.abs() > mapSwipeFlingDominance * vy.abs();
    final open = strongHorizontalFlick
        ? vx < 0
        : progress > (widget.open ? 1 - mapSwipeCommitFraction : mapSwipeCommitFraction);
    if (open == widget.open) {
      _settle();
    } else {
      widget.onChanged(open);
    }
  }

  Widget _gestures(Widget child, {bool touchOnly = false}) => RawGestureDetector(
    behavior: HitTestBehavior.opaque,
    gestures: <Type, GestureRecognizerFactory>{
      _DeliberateMapSwipeRecognizer: GestureRecognizerFactoryWithHandlers<_DeliberateMapSwipeRecognizer>(
        () => _DeliberateMapSwipeRecognizer(
          supportedDevices: touchOnly ? const {PointerDeviceKind.touch} : null,
          debugOwner: this,
        ),
        (_DeliberateMapSwipeRecognizer instance) {
          instance
            ..enabled = widget.map != null
            ..canDragDirection = _canDragDirection
            ..onStart = _handleDragStart
            ..onUpdate = _handleDragUpdate
            ..onEnd = _handleDragEnd
            ..onCancel = _settle;
        },
      ),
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
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _SwipeScope(state: this, child: widget.chat),
                        if (progress > 0 && progress < 1)
                          IgnorePointer(
                            child: ColoredBox(color: Colors.black.withValues(alpha: progress * 0.05)),
                          ),
                      ],
                    ),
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

/// Custom horizontal recognizer that strictly rejects vertical and diagonal
/// scroll gestures, locks out for the rest of a pointer's lifetime once
/// vertical movement begins, and only claims deliberate horizontal swipes in
/// the currently valid direction.
class _DeliberateMapSwipeRecognizer extends OneSequenceGestureRecognizer {
  _DeliberateMapSwipeRecognizer({super.debugOwner, super.supportedDevices});

  bool enabled = true;
  bool Function(double dx)? canDragDirection;
  VoidCallback? onStart;
  ValueChanged<double>? onUpdate;
  ValueChanged<Velocity>? onEnd;
  VoidCallback? onCancel;

  int? _pointer;
  Offset _start = Offset.zero;
  double _totalVerticalTravel = 0;
  double _pendingExcessDx = 0;
  bool _arenaAccepted = false;
  bool _thresholdPassed = false;
  bool _dragging = false;
  bool _lockedOut = false;
  VelocityTracker? _velocityTracker;

  @override
  String get debugDescription => 'deliberate map swipe';

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    if (!enabled || _pointer != null) return false;
    return super.isPointerAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _reset();
    _pointer = event.pointer;
    _start = event.position;
    _velocityTracker = VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.position);
    startTrackingPointer(event.pointer, event.transform);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _velocityTracker?.addPosition(event.timeStamp, event.position);
      if (_lockedOut) return;
      if (_dragging) {
        onUpdate?.call(event.delta.dx);
        return;
      }
      _totalVerticalTravel += event.delta.dy.abs();
      final dx = event.position.dx - _start.dx;
      final absDx = dx.abs();
      final absDy = (event.position.dy - _start.dy).abs();
      final vertical = _totalVerticalTravel > absDy ? _totalVerticalTravel : absDy;

      // Immediately lock out once vertical drift exceeds the tight cap or
      // dominates horizontal movement.
      if (vertical > mapSwipeMaxVerticalDrift ||
          (vertical >= mapSwipeVerticalLockoutSlop && absDx < mapSwipeDominanceRatio * vertical)) {
        _lockOutAndReject();
        return;
      }

      // Reject early if the user is dragging in the opposite horizontal direction
      // (e.g. pulling right to open the drawer when the map is closed).
      final directionAllowed = canDragDirection?.call(dx) ?? false;
      if (!directionAllowed && absDx >= mapSwipeWrongDirectionSlop) {
        _lockOutAndReject();
        return;
      }

      if (absDx >= mapSwipeActivationSlop &&
          vertical <= mapSwipeMaxVerticalDrift &&
          absDx > mapSwipeDominanceRatio * vertical &&
          directionAllowed) {
        _thresholdPassed = true;
        _pendingExcessDx = dx - dx.sign * mapSwipeActivationSlop;
        if (_arenaAccepted) {
          _tryStartDrag();
        } else {
          resolve(GestureDisposition.accepted);
        }
      } else if (!_arenaAccepted &&
          absDx >= kTouchSlop &&
          vertical <= mapSwipeMaxVerticalDrift &&
          absDx > mapSwipeDominanceRatio * vertical &&
          directionAllowed) {
        // Claim the arena at standard touch slop only when movement is strictly
        // horizontal in the valid direction so SelectionArea's touch drag
        // recognizer cannot swallow deliberate swipes. Visual dragging still
        // waits for [mapSwipeActivationSlop] and remains lock-out-guarded.
        resolve(GestureDisposition.accepted);
      }
    } else if (event is PointerUpEvent) {
      final wasDragging = _dragging;
      final velocity = _velocityTracker?.getVelocity() ?? Velocity.zero;
      final pointer = _pointer;
      if (!_arenaAccepted) {
        resolve(GestureDisposition.rejected);
      }
      _reset();
      if (pointer != null) stopTrackingPointer(pointer);
      if (wasDragging) onEnd?.call(velocity);
    } else if (event is PointerCancelEvent) {
      final wasDragging = _dragging;
      final pointer = _pointer;
      if (!_arenaAccepted) {
        resolve(GestureDisposition.rejected);
      }
      _reset();
      if (pointer != null) stopTrackingPointer(pointer);
      if (wasDragging) onCancel?.call();
    }
  }

  void _lockOutAndReject() {
    _lockedOut = true;
    if (!_arenaAccepted) {
      resolve(GestureDisposition.rejected);
    }
  }

  void _tryStartDrag() {
    if (_dragging || !_arenaAccepted || !_thresholdPassed || _lockedOut) return;
    _dragging = true;
    onStart?.call();
    if (_pendingExcessDx != 0) {
      final excess = _pendingExcessDx;
      _pendingExcessDx = 0;
      onUpdate?.call(excess);
    }
  }

  @override
  void acceptGesture(int pointer) {
    if (pointer != _pointer || _lockedOut) return;
    _arenaAccepted = true;
    _tryStartDrag();
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer != _pointer) return;
    final wasDragging = _dragging;
    _lockedOut = true;
    _reset();
    stopTrackingPointer(pointer);
    if (wasDragging) onCancel?.call();
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _reset();
  }

  void _reset() {
    _pointer = null;
    _start = Offset.zero;
    _totalVerticalTravel = 0;
    _pendingExcessDx = 0;
    _arenaAccepted = false;
    _thresholdPassed = false;
    _dragging = false;
    _lockedOut = false;
    _velocityTracker = null;
  }
}
