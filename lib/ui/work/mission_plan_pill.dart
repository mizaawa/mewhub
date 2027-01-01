import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Pure floating top-center execution status micro-capsule overlaid at the top
/// of the Work timeline.
///
/// Visible ONLY while the session is actively running/waiting/draining or in an
/// error state. Renders as a sleek 32px translucent frosted stadium pill with
/// concise status copy, an optional compact inline `completed/total` progress
/// badge, an isolated elapsed timer, and a circular stop micro-button while
/// active. Never expands into a checklist sheet or blocks gestures outside the
/// capsule itself.
class MissionPlanPill extends StatelessWidget {
  const MissionPlanPill({
    super.key,
    required this.steps,
    required this.sessionState,
    this.startedAt,
    this.agentLabel = '',
    this.onStop,
    this.onJumpToSeq,
  });

  final List<WorkPlanStep> steps;
  final WorkSessionState sessionState;
  final DateTime? startedAt;
  final String agentLabel;
  final VoidCallback? onStop;
  final ValueChanged<int>? onJumpToSeq;

  @override
  Widget build(BuildContext context) {
    final isActive = sessionState.isActive;
    final isError = sessionState == WorkSessionState.error;
    if (!isActive && !isError) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final total = steps.length;
    final completed = steps.where((s) => s.status == WorkPlanStepStatus.completed).length;

    final statusColor = switch (sessionState) {
      WorkSessionState.waitingApproval || WorkSessionState.waitingInput => mew.warning,
      WorkSessionState.error => scheme.error,
      _ => scheme.primary,
    };

    final statusLabel = switch (sessionState) {
      WorkSessionState.waitingApproval => t('等待审批', 'Awaiting'),
      WorkSessionState.waitingInput => t('等待输入', 'Input needed'),
      WorkSessionState.draining => t('排空中', 'Draining'),
      WorkSessionState.error => t('异常', 'Error'),
      _ => t('运行中', 'Running'),
    };

    final frostedBase = Color.alphaBlend(statusColor.withValues(alpha: dark ? 0.14 : 0.08), mew.glassSurface);
    final borderColor = statusColor.withValues(alpha: dark ? 0.42 : 0.30);
    final showStop = isActive && onStop != null;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 320),
      child: DecoratedBox(
        decoration: BoxDecoration(borderRadius: MewRadius.rPill, boxShadow: MewShadows.floating(context)),
        child: MewFrostedSurface(
          key: const ValueKey('mission-plan-pill'),
          borderRadius: MewRadius.rPill,
          baseColor: frostedBase,
          border: Border.all(color: borderColor, width: 0.85),
          sigma: 14.0,
          child: Material(
            type: MaterialType.transparency,
            child: SizedBox(
              height: 32,
              child: Padding(
                padding: EdgeInsets.fromLTRB(11, 0, showStop ? 5 : 11, 0),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _LeadingIndicator(
                      active: isActive,
                      waitingApproval: sessionState == WorkSessionState.waitingApproval,
                      hasError: isError,
                      color: statusColor,
                    ),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        statusLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 11.8,
                          fontWeight: FontWeight.w600,
                          color: isError ? statusColor : scheme.onSurface,
                        ),
                      ),
                    ),
                    if (total > 0) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: const ValueKey('mission-plan-progress-badge'),
                        padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: statusColor.withValues(alpha: dark ? 0.22 : 0.12),
                          borderRadius: MewRadius.rPill,
                        ),
                        child: Text(
                          '$completed/$total',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: statusColor,
                            fontWeight: FontWeight.w700,
                            fontSize: 10.5,
                            height: 1.1,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    if (startedAt != null) ...[
                      const SizedBox(width: 7),
                      RepaintBoundary(
                        child: _WorkElapsedClock(
                          start: startedAt!,
                          running: isActive,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.88),
                            fontSize: 10.8,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    if (showStop) ...[
                      const SizedBox(width: 6),
                      Container(width: 1, height: 13, color: borderColor.withValues(alpha: dark ? 0.8 : 0.9)),
                      const SizedBox(width: 4),
                      Semantics(
                        button: true,
                        label: t('停止当前执行', 'Stop execution'),
                        child: Tooltip(
                          message: t('停止当前执行', 'Stop execution'),
                          child: Material(
                            color: scheme.error.withValues(alpha: dark ? 0.18 : 0.10),
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              key: const ValueKey('mission-plan-stop-btn'),
                              onTap: () {
                                unawaited(HapticFeedback.lightImpact());
                                onStop?.call();
                              },
                              child: SizedBox(
                                width: 22,
                                height: 22,
                                child: Icon(Icons.stop_rounded, size: 13.5, color: scheme.error),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LeadingIndicator extends StatelessWidget {
  const _LeadingIndicator({
    required this.active,
    required this.waitingApproval,
    required this.hasError,
    required this.color,
  });

  final bool active;
  final bool waitingApproval;
  final bool hasError;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (waitingApproval) {
      return Icon(Icons.gpp_maybe_rounded, size: 13.5, color: color);
    }
    if (hasError) {
      return Icon(Icons.error_outline_rounded, size: 13.5, color: color);
    }
    if (active) {
      return RepaintBoundary(
        child: SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.7, color: color)),
      );
    }
    return Icon(Icons.check_circle_rounded, size: 13.5, color: color);
  }
}

/// Isolated elapsed-time label that ticks only while [running] is true.
class _WorkElapsedClock extends StatefulWidget {
  const _WorkElapsedClock({required this.start, required this.running, this.style});

  final DateTime start;
  final bool running;
  final TextStyle? style;

  @override
  State<_WorkElapsedClock> createState() => _WorkElapsedClockState();
}

class _WorkElapsedClockState extends State<_WorkElapsedClock> {
  Timer? _timer;
  DateTime? _stoppedAt;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_WorkElapsedClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running && !widget.running) {
      _stoppedAt = DateTime.now();
    } else if (!oldWidget.running && widget.running) {
      _stoppedAt = null;
    }
    _sync();
  }

  void _sync() {
    if (widget.running) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final end = widget.running ? DateTime.now() : (_stoppedAt ?? DateTime.now());
    final diff = end.difference(widget.start);
    final totalSec = diff.inSeconds < 0 ? 0 : diff.inSeconds;
    final mins = totalSec ~/ 60;
    final secs = totalSec % 60;
    final label = mins > 0 ? '${mins}m${secs.toString().padLeft(2, '0')}s' : '${secs}s';
    return Text(label, style: widget.style);
  }
}
