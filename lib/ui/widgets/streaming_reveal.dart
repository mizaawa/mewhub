import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../core/i18n.dart';
import '../theme.dart';
import 'markdown_view.dart';

/// Reveals streamed text the way it is written: a few graphemes per frame,
/// catching up faster when the model runs ahead, with a soft caret while the
/// reply is still arriving.
///
/// The buffer that has already settled is rendered as its own [MarkdownView],
/// so only the tail is re-parsed while the caret advances.
class StreamingReveal extends StatefulWidget {
  const StreamingReveal({
    super.key,
    required this.text,
    required this.streaming,
    this.latex = true,
    this.codeWrap = false,
    this.lineNumbers = false,
    this.fontScale = 1.0,
    this.fontFamily,
  });

  final String text;
  final bool streaming;
  final bool latex;
  final bool codeWrap;
  final bool lineNumbers;
  final double fontScale;
  final String? fontFamily;

  @override
  State<StreamingReveal> createState() => StreamingRevealState();
}

class StreamingRevealState extends State<StreamingReveal> with SingleTickerProviderStateMixin {
  static const _maxInterval = Duration(milliseconds: 16);
  static const _charsPerFrame = 6.0;

  /// Settled text shorter than this stays in the live tail, so short replies
  /// are not split into two markdown blocks.
  static const _settledFloor = 480;

  late final Ticker _ticker;
  int _shown = 0;
  Duration? _last;

  /// Characters that will never change again; rendered outside the live tail.
  int _settled = 0;

  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
    // Text that is not streaming is already complete: show it at once.
    _shown = widget.streaming ? 0 : widget.text.length;
    if (widget.streaming && _shown < widget.text.length) _ticker.start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduced motion (and every non-streaming bubble) shows the whole text at
    // once; the reveal only exists for text that is genuinely still arriving.
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (reduce != _reduceMotion) {
      _reduceMotion = reduce;
      if (reduce) {
        _ticker.stop();
        _shown = widget.text.length;
        _settled = 0;
      }
    }
    if (_reduceMotion && _shown < widget.text.length) {
      _shown = widget.text.length;
      _settled = 0;
      _ticker.stop();
    }
  }

  @override
  void didUpdateWidget(StreamingReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    final total = widget.text.length;
    if (!widget.streaming || _reduceMotion) {
      _ticker.stop();
      // The finished reply is parsed as one block, exactly like reloading it.
      _settled = 0;
      if (_shown < total) setState(() => _shown = total);
      return;
    }
    if (total < _shown) {
      // The text was replaced (new branch or a provider reset): start over.
      setState(() {
        _shown = total;
        _settled = 0;
      });
      return;
    }
    if (_shown < total && !_ticker.isActive) {
      _last = null;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _tick(Duration elapsed) {
    final backlog = widget.text.length - _shown;
    if (backlog <= 0) {
      _ticker.stop();
      if (mounted) setState(() {});
      return;
    }
    final last = _last;
    if (last != null && elapsed - last < MewPerf.streamingTickInterval()) {
      return;
    }
    final dt = last == null ? _maxInterval.inMicroseconds / 1000 : (elapsed - last).inMicroseconds / 1000;
    _last = elapsed;
    // A steady cadence near the model's own speed, speeding up when the buffer
    // runs far ahead so the caret never lags behind a finished reply.
    final pace = 0.35 + math.min(1.6, backlog / 90);
    final step = math.max(1, math.min(backlog, (dt / 16 * _charsPerFrame * pace).round()));
    final next = math.min(widget.text.length, _shown + step);
    if (!mounted) return;
    setState(() => _shown = next);
    if (next >= widget.text.length) _ticker.stop();
  }

  /// Last paragraph break outside a fenced code block up to [limit], leaving
  /// the live tail whole and guaranteeing the returned boundary is `<= limit`.
  int _settleBoundary(int limit) {
    final text = widget.text;
    final start = _settled.clamp(0, limit);
    var fenced = false;
    var boundary = start;
    for (var i = start; i < limit; i++) {
      final n = text.codeUnitAt(i);
      if (i == 0 || text.codeUnitAt(i - 1) == 0x0A) {
        if (text.startsWith('```', i) || text.startsWith('~~~', i)) fenced = !fenced;
      }
      if (fenced) continue;
      if (n == 0x0A && i + 1 < limit && text.codeUnitAt(i + 1) == 0x0A) boundary = i + 2;
    }
    return boundary;
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.text.length;
    final shown = total <= _shown ? total : _shown;
    final live = widget.streaming && shown < total;
    if (!widget.streaming || _reduceMotion || total < _shown) {
      _settled = 0;
    }
    if (widget.streaming && !_reduceMotion && shown - _settled > _settledFloor) {
      final boundary = _settleBoundary(shown);
      // Only ever move forward, so a settled paragraph is parsed once and the
      // live tail stays short even for very long replies.
      if (boundary > _settled && boundary <= shown) _settled = boundary;
    }
    final settledEnd = _settled.clamp(0, shown);
    final settled = widget.text.substring(0, settledEnd);
    final tail = widget.text.substring(settledEnd, shown);
    Widget markdown(String data, {Key? key}) => MarkdownView(
      key: key,
      data: data,
      latex: widget.latex,
      codeWrap: widget.codeWrap,
      lineNumbers: widget.lineNumbers,
      fontScale: widget.fontScale,
      fontFamily: widget.fontFamily,
    );
    final children = <Widget>[];
    if (settled.isNotEmpty) {
      children.add(RepaintBoundary(key: ValueKey('settled-$settledEnd'), child: markdown(settled)));
    }
    if (tail.isNotEmpty) {
      children.add(
        RepaintBoundary(
          key: const ValueKey('tail-boundary'),
          child: markdown(tail, key: const ValueKey('tail')),
        ),
      );
    }
    if (live) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: _Caret(color: Theme.of(context).colorScheme.primary),
        ),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: children);
  }
}

/// A quiet breathing bar under the text while it is still growing.
///
/// Isolated in its own [RepaintBoundary] and driven via [FadeTransition] so
/// its pulse never repaints or rebuilds the surrounding Markdown text.
class _Caret extends StatefulWidget {
  const _Caret({required this.color});
  final Color color;

  @override
  State<_Caret> createState() => _CaretState();
}

class _CaretState extends State<_Caret> with SingleTickerProviderStateMixin {
  AnimationController? _c;
  Animation<double>? _opacity;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _c?.stop();
    } else {
      final controller = _c ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
      _opacity ??= controller.drive(Tween<double>(begin: 0.25, end: 0.70).chain(CurveTween(curve: Curves.easeInOut)));
      if (!controller.isAnimating) unawaited(controller.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final bar = Container(
      width: 18,
      height: 3,
      margin: const EdgeInsets.only(left: 1),
      decoration: BoxDecoration(color: reduce ? scheme.primary : widget.color, borderRadius: BorderRadius.circular(3)),
    );
    return RepaintBoundary(
      child: Semantics(
        label: t('正在输出', 'Streaming'),
        child: reduce || _opacity == null ? bar : FadeTransition(opacity: _opacity!, child: bar),
      ),
    );
  }
}
