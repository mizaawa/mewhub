import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

typedef WorkApprovalResponder = Future<void> Function(
  String approvalId,
  WorkApprovalDecision decision, {
  String? rulePattern,
  String? feedback,
  Map<String, List<String>>? answers,
});

/// Zero-token static Blast-Radius impact capsules attached to approvals and diffs.
class BlastRadiusPills extends StatelessWidget {
  const BlastRadiusPills({super.key, required this.blastRadius});

  final WorkBlastRadius blastRadius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final pills = <Widget>[];

    if (blastRadius.touchesSensitivePaths) {
      final preview = blastRadius.sensitivePaths.isEmpty
          ? ''
          : ': ${blastRadius.sensitivePaths.take(2).join(', ')}${blastRadius.sensitivePaths.length > 2 ? '…' : ''}';
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-sensitive'),
          label: t('高敏路径$preview', 'Sensitive paths$preview'),
          icon: Icons.gpp_bad_outlined,
          color: scheme.error,
          compact: true,
        ),
      );
    }

    if (blastRadius.addsDependencies) {
      final count = blastRadius.addedDependencies.length;
      final suffix = count > 0 ? ' +$count' : '';
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-deps'),
          label: t('新增依赖$suffix', 'New deps$suffix'),
          icon: Icons.inventory_2_outlined,
          color: mew.warning,
          compact: true,
        ),
      );
    }

    if (blastRadius.publicSymbolsChanged > 0) {
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-symbols'),
          label: t('公开符号 ${blastRadius.publicSymbolsChanged}', 'Public API ${blastRadius.publicSymbolsChanged}'),
          icon: Icons.hub_outlined,
          color: scheme.primary,
          compact: true,
        ),
      );
    }

    final testStatus = blastRadius.testStatus.trim().toLowerCase();
    if (testStatus.isNotEmpty && testStatus != 'unknown') {
      final (label, icon, color) = switch (testStatus) {
        'passing' => (t('测试通过', 'Tests passing'), Icons.verified_rounded, mew.success),
        'failing' => (t('测试失败', 'Tests failing'), Icons.bug_report_outlined, scheme.error),
        'not_run' => (t('尚未跑测试', 'Tests not run'), Icons.science_outlined, mew.warning),
        _ => (testStatus, Icons.science_outlined, scheme.onSurfaceVariant),
      };
      pills.add(
        MewPillBadge(key: const ValueKey('blast-pill-tests'), label: label, icon: icon, color: color, compact: true),
      );
    }

    if (pills.isEmpty) return const SizedBox.shrink();
    return Wrap(spacing: 6, runSpacing: 6, children: pills);
  }
}

/// Interactive human-in-the-loop approval dock rendered above [WorkComposer].
///
/// - L1 / L2: calm elevated card with parsed localized header, monospace detail
///   box, and balanced 2-row action grid (Allow Session / Allow Once, Deny / Deny & Steer).
/// - L3: restrained crimson-accented alert banner that opens [showL3ApprovalSheet]
///   with a mandatory [SlideToApproveControl] (plain click can never approve L3).
class ApprovalDock extends StatefulWidget {
  const ApprovalDock({
    super.key,
    required this.approvals,
    required this.onRespond,
    this.errorLookup,
    this.infoNoticeLookup,
    this.minimized,
    this.onMinimizedChanged,
  });

  final List<WorkApprovalRequest> approvals;
  final WorkApprovalResponder onRespond;
  final String? Function()? errorLookup;
  final String? Function()? infoNoticeLookup;
  final bool? minimized;
  final ValueChanged<bool>? onMinimizedChanged;

  @override
  State<ApprovalDock> createState() => _ApprovalDockState();
}

class _ApprovalDockState extends State<ApprovalDock> {
  bool _submitting = false;
  bool _showSteerInput = false;
  bool _internalMinimized = false;
  final _steerCtrl = TextEditingController();
  int _selectedIndex = 0;
  String? _activeApprovalId;
  final Map<String, Set<String>> _selectedOptions = <String, Set<String>>{};
  final Map<String, TextEditingController> _customAnswerCtrls = <String, TextEditingController>{};

  bool get _isMinimized => widget.minimized ?? _internalMinimized;

  void _setMinimized(bool next) {
    widget.onMinimizedChanged?.call(next);
    if (widget.minimized == null && _internalMinimized != next) {
      setState(() => _internalMinimized = next);
    }
  }

  WorkApprovalRequest get _currentRequest {
    final idx = _selectedIndex.clamp(0, widget.approvals.length - 1);
    return widget.approvals[idx];
  }

  @override
  void initState() {
    super.initState();
    if (widget.approvals.isNotEmpty) {
      _initApprovalState(widget.approvals.first);
    }
  }

  @override
  void didUpdateWidget(covariant ApprovalDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.approvals.isEmpty) {
      _activeApprovalId = null;
      _selectedIndex = 0;
      _internalMinimized = false;
      _resetTransientState(disposeControllers: true);
      return;
    }
    final activeId = _activeApprovalId;
    var nextIdx = activeId == null ? -1 : widget.approvals.indexWhere((a) => a.approvalId == activeId);
    if (nextIdx < 0) {
      nextIdx = _selectedIndex.clamp(0, widget.approvals.length - 1);
    }
    _selectedIndex = nextIdx;
    final nextReq = widget.approvals[nextIdx];
    if (nextReq.approvalId != _activeApprovalId) {
      _initApprovalState(nextReq);
    }
  }

  @override
  void dispose() {
    _steerCtrl.dispose();
    _disposeQuestionControllers();
    super.dispose();
  }

  void _disposeQuestionControllers() {
    for (final ctrl in _customAnswerCtrls.values) {
      ctrl.dispose();
    }
    _customAnswerCtrls.clear();
  }

  void _resetTransientState({required bool disposeControllers}) {
    _steerCtrl.clear();
    _showSteerInput = false;
    _selectedOptions.clear();
    if (disposeControllers) {
      _disposeQuestionControllers();
    }
  }

  void _initApprovalState(WorkApprovalRequest req) {
    _activeApprovalId = req.approvalId;
    _resetTransientState(disposeControllers: true);
    if (req.isUserInput) {
      for (final q in req.questions) {
        _customAnswerCtrls[q.id] = TextEditingController();
      }
    }
  }

  void _selectApprovalIndex(int index) {
    if (widget.approvals.isEmpty) return;
    final next = index.clamp(0, widget.approvals.length - 1);
    if (next == _selectedIndex) return;
    setState(() {
      _selectedIndex = next;
      _initApprovalState(widget.approvals[next]);
    });
  }

  bool _hasAnswerForQuestion(WorkUserInputQuestion q) {
    final custom = _customAnswerCtrls[q.id]?.text.trim() ?? '';
    if (custom.isNotEmpty) return true;
    final chosen = _selectedOptions[q.id];
    return chosen != null && chosen.isNotEmpty;
  }

  bool _canSubmitAnswers(WorkApprovalRequest req) {
    if (req.questions.isEmpty) return false;
    return req.questions.every(_hasAnswerForQuestion);
  }

  Map<String, List<String>> _collectAnswers(WorkApprovalRequest req) {
    final answers = <String, List<String>>{};
    for (final q in req.questions) {
      final values = <String>[];
      final chosen = _selectedOptions[q.id];
      if (chosen != null && chosen.isNotEmpty) {
        values.addAll(chosen);
      }
      final custom = _customAnswerCtrls[q.id]?.text.trim() ?? '';
      if (custom.isNotEmpty && !values.contains(custom)) {
        values.add(custom);
      }
      if (values.isNotEmpty) {
        answers[q.id] = values;
      }
    }
    return answers;
  }

  Future<void> _respond(
    WorkApprovalRequest req,
    WorkApprovalDecision decision, {
    String? feedback,
    Map<String, List<String>>? answers,
  }) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onRespond(req.approvalId, decision, feedback: feedback, answers: answers);
      final info = widget.infoNoticeLookup?.call();
      if (info != null && info.isNotEmpty) {
        if (mounted) {
          toast(context, info);
          setState(() {
            _resetTransientState(disposeControllers: req.isUserInput);
            if (req.isUserInput) {
              _activeApprovalId = null;
            }
          });
        }
        return;
      }
      final err = widget.errorLookup?.call();
      if (err != null && err.isNotEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
        }
        return;
      }
      if (mounted) {
        setState(() {
          _resetTransientState(disposeControllers: req.isUserInput);
          if (req.isUserInput) {
            _activeApprovalId = null;
          }
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _openL3Modal(WorkApprovalRequest req) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await showL3ApprovalSheet(
      context,
      request: req,
      onRespond: widget.onRespond,
      errorLookup: widget.errorLookup,
      infoNoticeLookup: widget.infoNoticeLookup,
    );
  }

  Widget _buildMinimizeButton(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    return Tooltip(
      message: t('缩小到旁边', 'Minimize to side'),
      child: Material(
        color: mew.codeSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(9),
          side: BorderSide(color: mew.cardBorder, width: 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('approval-minimize-btn'),
          onTap: () => _setMinimized(true),
          child: SizedBox(
            width: 28,
            height: 28,
            child: Icon(Icons.close_fullscreen_rounded, size: 15, color: scheme.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  Widget _buildPager(BuildContext context, Color accent) {
    final total = widget.approvals.length;
    if (total <= 1) return const SizedBox.shrink();
    final idx = _selectedIndex.clamp(0, total - 1);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          key: const ValueKey('approval-pager-prev'),
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          icon: const Icon(Icons.chevron_left_rounded, size: 16),
          onPressed: _submitting || idx == 0 ? null : () => _selectApprovalIndex(idx - 1),
        ),
        MewPillBadge(label: '${idx + 1}/$total', color: accent, compact: true),
        IconButton(
          key: const ValueKey('approval-pager-next'),
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          icon: const Icon(Icons.chevron_right_rounded, size: 16),
          onPressed: _submitting || idx >= total - 1 ? null : () => _selectApprovalIndex(idx + 1),
        ),
      ],
    );
  }

  Widget _buildUserInputCard(BuildContext context, WorkApprovalRequest req) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final accent = scheme.primary;
    final btnShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
    final canSubmit = _canSubmitAnswers(req);

    return Padding(
      key: const ValueKey('approval-dock-state-expanded-input'),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: _ApprovalCardShell(
        key: const ValueKey('approval-user-input-card'),
        accent: accent,
        stripeAlpha: dark ? 0.72 : 0.60,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Flexible(
                  child: MewPillBadge(
                    label: t('等待回答', 'Input needed'),
                    icon: Icons.quiz_outlined,
                    color: accent,
                    compact: true,
                  ),
                ),
                const Spacer(),
                _buildPager(context, accent),
                const SizedBox(width: 6),
                _buildMinimizeButton(context),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              req.title.isNotEmpty ? req.title : t('代理请求你的输入', 'Agent requested input'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
                height: 1.28,
              ),
            ),
            if (req.questions.isEmpty) ...[
              const SizedBox(height: 8),
              Text(
                t('此请求没有包含可填写的问题。', 'No structured questions were included with this request.'),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ] else ...[
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 280),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < req.questions.length; i++) ...[
                        if (i > 0) const SizedBox(height: 12),
                        _buildQuestionBlock(context, req, req.questions[i]),
                      ],
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 38,
                    child: OutlinedButton(
                      key: const ValueKey('approval-user-input-skip'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: scheme.onSurface,
                        side: BorderSide(color: mew.cardBorder, width: 0.9),
                        shape: btnShape,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                      child: Text(t('跳过', 'Skip'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 38,
                    child: FilledButton.icon(
                      key: const ValueKey('approval-user-input-submit'),
                      style: FilledButton.styleFrom(
                        backgroundColor: scheme.primary,
                        foregroundColor: scheme.onPrimary,
                        elevation: 0,
                        shape: btnShape,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: (_submitting || !canSubmit)
                          ? null
                          : () => _respond(req, WorkApprovalDecision.allowOnce, answers: _collectAnswers(req)),
                      icon: const Icon(Icons.send_rounded, size: 15),
                      label: Text(t('提交回答', 'Submit'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuestionBlock(BuildContext context, WorkApprovalRequest req, WorkUserInputQuestion q) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final selectedSet = _selectedOptions[q.id] ?? const <String>{};
    final customCtrl = _customAnswerCtrls[q.id];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (q.header.trim().isNotEmpty) ...[
          MewPillBadge(label: q.header.trim(), color: scheme.primary, compact: true),
          const SizedBox(height: 5),
        ],
        Text(
          q.question,
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
        ),
        if (q.options.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final opt in q.options)
                q.multiSelect
                    ? FilterChip(
                        selected: selectedSet.contains(opt.label),
                        selectedColor: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
                        backgroundColor: mew.codeSurface,
                        side: BorderSide(
                          color: selectedSet.contains(opt.label)
                              ? scheme.primary.withValues(alpha: 0.45)
                              : mew.cardBorder,
                          width: 0.85,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                        label: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(opt.label, style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700)),
                            if (opt.description.trim().isNotEmpty)
                              Text(
                                opt.description.trim(),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 10.5,
                                ),
                              ),
                          ],
                        ),
                        onSelected: _submitting
                            ? null
                            : (val) => setState(() {
                                final set = _selectedOptions.putIfAbsent(q.id, () => <String>{});
                                if (val) {
                                  set.add(opt.label);
                                } else {
                                  set.remove(opt.label);
                                }
                              }),
                      )
                    : ChoiceChip(
                        selected: selectedSet.contains(opt.label),
                        selectedColor: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
                        backgroundColor: mew.codeSurface,
                        side: BorderSide(
                          color: selectedSet.contains(opt.label)
                              ? scheme.primary.withValues(alpha: 0.45)
                              : mew.cardBorder,
                          width: 0.85,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                        label: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(opt.label, style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700)),
                            if (opt.description.trim().isNotEmpty)
                              Text(
                                opt.description.trim(),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 10.5,
                                ),
                              ),
                          ],
                        ),
                        onSelected: _submitting
                            ? null
                            : (val) => setState(() {
                                if (val) {
                                  _selectedOptions[q.id] = <String>{opt.label};
                                  customCtrl?.clear();
                                } else {
                                  _selectedOptions.remove(q.id);
                                }
                              }),
                      ),
            ],
          ),
        ],
        if (customCtrl != null) ...[
          const SizedBox(height: 8),
          TextField(
            key: ValueKey('approval-user-input-field-${req.approvalId}-${q.id}'),
            controller: customCtrl,
            autofocus: false,
            obscureText: q.isSecret,
            autocorrect: !q.isSecret,
            enableSuggestions: !q.isSecret,
            onChanged: (val) {
              setState(() {
                if (!q.multiSelect && val.trim().isNotEmpty) {
                  _selectedOptions.remove(q.id);
                }
              });
            },
            style: theme.textTheme.bodySmall,
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: mew.codeSurface,
              hintText: q.options.isEmpty
                  ? (q.isSecret ? t('输入敏感内容…', 'Enter secret value…') : t('输入你的回答…', 'Enter your answer…'))
                  : t('或输入其他自定义回答…', 'Other (type a custom answer)…'),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: scheme.primary, width: 1.1),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildMinimizedPill(BuildContext context, WorkApprovalRequest req) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isL3 = req.requiresSlideToApprove;
    final accent = isL3 ? scheme.error : scheme.primary;
    final parsed = _parseApproval(req);
    final statusIcon = isL3
        ? Icons.gpp_maybe_rounded
        : (req.isUserInput ? Icons.quiz_outlined : Icons.shield_outlined);
    final statusLabel = isL3
        ? t('高危待审', 'Critical')
        : (req.isUserInput ? t('待回答', 'Input') : t('待审批', 'Approval'));
    final badgeLabel = widget.approvals.length > 1 ? '${widget.approvals.length}' : req.riskLevel.wire;
    final contextChip = parsed.serverChip ?? (req.isUserInput ? req.title.trim() : parsed.headline.trim());

    return Padding(
      key: const ValueKey('approval-dock-state-minimized'),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Align(
        alignment: Alignment.centerRight,
        child: Semantics(
          button: true,
          label: t('展开待审批', 'Expand approval'),
          child: Tooltip(
            message: t('展开', 'Expand'),
            child: Container(
              height: 38,
              decoration: BoxDecoration(
                color: Color.alphaBlend(
                  accent.withValues(alpha: dark ? 0.08 : 0.045),
                  mew.elevatedSurface,
                ),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: accent.withValues(alpha: dark ? 0.45 : 0.30),
                  width: 0.95,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Color(dark ? 0x33000000 : 0x14000000),
                    blurRadius: dark ? 16 : 14,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const ValueKey('approval-minimized-pill'),
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => _setMinimized(false),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(statusIcon, size: 15, color: accent),
                        const SizedBox(width: 6),
                        Text(
                          statusLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: isL3 ? scheme.error : scheme.onSurface,
                          ),
                        ),
                        const SizedBox(width: 6),
                        MewPillBadge(
                          label: badgeLabel,
                          color: accent,
                          compact: true,
                        ),
                        if (contextChip.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Flexible(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 112),
                              child: Text(
                                contextChip,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 7),
                        Icon(Icons.open_in_full_rounded, size: 14, color: accent),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.approvals.isEmpty) return const SizedBox.shrink();
    final req = _currentRequest;
    final child = _isMinimized
        ? _buildMinimizedPill(context, req)
        : (req.isUserInput ? _buildUserInputCard(context, req) : _buildApprovalCard(context, req));
    return AnimatedSwitcher(
      duration: MewMotion.reduceMotion(context) ? Duration.zero : const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeOutCubic,
      child: child,
    );
  }

  Widget _buildApprovalCard(BuildContext context, WorkApprovalRequest req) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isL3 = req.requiresSlideToApprove;
    final accent = isL3 ? scheme.error : scheme.primary;
    final parsed = _parseApproval(req);
    final rationale = req.rationale.trim();
    final showRationale = rationale.isNotEmpty && rationale != parsed.headline && rationale != parsed.detailText;
    final localizedReasons = [for (final r in req.riskReasons) _localizeRiskReason(r)]
        .where((r) => r.isNotEmpty)
        .toList();
    final allowSessionAllowed = req.allowedDecisions.contains(WorkApprovalDecision.allowSession);
    final denyAndSteerAllowed = req.allowedDecisions.contains(WorkApprovalDecision.denyAndSteer);
    final btnShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));

    return Padding(
      key: ValueKey('approval-dock-state-expanded-${isL3 ? 'l3' : 'perm'}'),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: _ApprovalCardShell(
        key: ValueKey(isL3 ? 'approval-l3-banner' : 'approval-dock-card'),
        accent: accent,
        tintAlphaLight: 0.035,
        tintAlphaDark: 0.05,
        borderTintAlpha: isL3 ? (dark ? 0.28 : 0.20) : 0.0,
        stripeAlpha: isL3 ? (dark ? 0.88 : 0.80) : (dark ? 0.72 : 0.58),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _RiskBadge(level: req.riskLevel, pulsing: isL3),
                if (parsed.serverChip != null) ...[
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _ServerChip(label: parsed.serverChip!),
                    ),
                  ),
                ] else
                  const Spacer(),
                if (widget.approvals.length > 1) ...[const SizedBox(width: 6), _buildPager(context, accent)],
                const SizedBox(width: 6),
                _buildMinimizeButton(context),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              parsed.headline,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
                height: 1.28,
                letterSpacing: -0.1,
              ),
            ),
            if (showRationale) ...[
              const SizedBox(height: 5),
              Text(
                rationale,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.38),
              ),
            ],
            if (parsed.detailText != null && parsed.detailText!.isNotEmpty) ...[
              const SizedBox(height: 9),
              _ApprovalDetailBox(icon: parsed.icon, text: parsed.detailText!, workdir: parsed.workdir),
            ],
            if (req.blastRadius != null) ...[
              const SizedBox(height: 8),
              BlastRadiusPills(blastRadius: req.blastRadius!),
            ],
            if (localizedReasons.isNotEmpty) ...[
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1.5),
                    child: Icon(
                      isL3 ? Icons.warning_amber_rounded : Icons.shield_outlined,
                      size: 13.5,
                      color: isL3 ? scheme.error : scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      localizedReasons.join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: isL3 ? scheme.error : scheme.onSurfaceVariant,
                        fontWeight: isL3 ? FontWeight.w600 : FontWeight.w500,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 11),
            if (isL3)
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: OutlinedButton(
                        key: const ValueKey('approval-deny'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: scheme.error.withValues(alpha: dark ? 0.92 : 0.86),
                          backgroundColor: scheme.error.withValues(alpha: dark ? 0.08 : 0.03),
                          side: BorderSide(color: scheme.error.withValues(alpha: dark ? 0.36 : 0.28), width: 0.85),
                          shape: btnShape,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                        child: Text(t('直接拒绝', 'Deny'), maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: SizedBox(
                      height: 38,
                      child: FilledButton.icon(
                        key: const ValueKey('approval-l3-open-sheet'),
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.error,
                          foregroundColor: scheme.onError,
                          elevation: 0,
                          shape: btnShape,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _submitting ? null : () => _openL3Modal(req),
                        icon: const Icon(Icons.swipe_right_alt_rounded, size: 17),
                        label: Text(
                          t('高危滑块核验…', 'Review & Slide to Approve…'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                ],
              )
            else ...[
              // Primary row: Allow Session (soft tonal) + Allow Once (calm flagship filled)
              Row(
                children: [
                  if (allowSessionAllowed) ...[
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: FilledButton.tonal(
                          key: const ValueKey('approval-allow-session'),
                          style: FilledButton.styleFrom(
                            backgroundColor: scheme.primary.withValues(alpha: dark ? 0.16 : 0.10),
                            foregroundColor: scheme.primary,
                            elevation: 0,
                            side: BorderSide(color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22), width: 0.85),
                            shape: btnShape,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.allowSession),
                          child: Text(t('本会话放行', 'Allow session'), maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: FilledButton(
                        key: const ValueKey('approval-allow-once'),
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.primary,
                          foregroundColor: scheme.onPrimary,
                          elevation: 0,
                          shape: btnShape,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.allowOnce),
                        child: Text(t('允许一次', 'Allow once'), maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // Secondary row: Deny (muted error outline) + Deny & Steer (subtle neutral outline)
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: OutlinedButton(
                        key: const ValueKey('approval-deny'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: scheme.error.withValues(alpha: dark ? 0.90 : 0.85),
                          backgroundColor: scheme.error.withValues(alpha: dark ? 0.08 : 0.03),
                          side: BorderSide(color: scheme.error.withValues(alpha: dark ? 0.34 : 0.26), width: 0.85),
                          shape: btnShape,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                        child: Text(t('拒绝', 'Deny'), maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ),
                  if (denyAndSteerAllowed) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: OutlinedButton(
                          key: const ValueKey('approval-deny-steer'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: _showSteerInput ? scheme.primary : scheme.onSurface,
                            backgroundColor: _showSteerInput
                                ? scheme.primary.withValues(alpha: dark ? 0.14 : 0.07)
                                : Colors.transparent,
                            side: BorderSide(
                              color: _showSteerInput
                                  ? scheme.primary.withValues(alpha: dark ? 0.36 : 0.28)
                                  : mew.cardBorder,
                              width: 0.9,
                            ),
                            shape: btnShape,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _submitting ? null : () => setState(() => _showSteerInput = !_showSteerInput),
                          child: Text(t('拒绝并纠偏', 'Deny & steer'), maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (_showSteerInput) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('approval-steer-field'),
                        controller: _steerCtrl,
                        autofocus: false,
                        textInputAction: TextInputAction.send,
                        onChanged: (_) => setState(() {}),
                        onSubmitted: _submitting || _steerCtrl.text.trim().isEmpty
                            ? null
                            : (_) => _respond(req, WorkApprovalDecision.denyAndSteer, feedback: _steerCtrl.text.trim()),
                        style: theme.textTheme.bodySmall,
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: mew.codeSurface,
                          hintText: t('告诉代理应该改用什么方案…', 'Tell the agent what to do instead…'),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: scheme.primary, width: 1.1),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      height: 38,
                      child: FilledButton(
                        key: const ValueKey('approval-steer-submit'),
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.primary,
                          foregroundColor: scheme.onPrimary,
                          elevation: 0,
                          shape: btnShape,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _submitting || _steerCtrl.text.trim().isEmpty
                            ? null
                            : () => _respond(req, WorkApprovalDecision.denyAndSteer, feedback: _steerCtrl.text.trim()),
                        child: Text(t('发送', 'Send')),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// Opens the mandatory L3 critical approval modal sheet featuring [SlideToApproveControl].
Future<void> showL3ApprovalSheet(
  BuildContext context, {
  required WorkApprovalRequest request,
  required WorkApprovalResponder onRespond,
  String? Function()? errorLookup,
  String? Function()? infoNoticeLookup,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetCtx) => L3ApprovalModalSheet(
    request: request,
    errorLookup: errorLookup,
    infoNoticeLookup: infoNoticeLookup,
    onRespond: (id, decision, {rulePattern, feedback, answers}) async {
      await onRespond(id, decision, rulePattern: rulePattern, feedback: feedback, answers: answers);
      final info = infoNoticeLookup?.call();
      if (info != null && info.isNotEmpty) {
        if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
        if (context.mounted) toast(context, info);
        return;
      }
      final err = errorLookup?.call();
      if (err != null && err.isNotEmpty) {
        if (sheetCtx.mounted) {
          ScaffoldMessenger.of(sheetCtx).showSnackBar(SnackBar(content: Text(err)));
        }
        return;
      }
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
    },
  ),
);

/// Modal sheet body for L3 critical operations. Enforces slide-to-approve with zero
/// tap-to-approve shortcut, plus deny-with-steering feedback.
class L3ApprovalModalSheet extends StatefulWidget {
  const L3ApprovalModalSheet({
    super.key,
    required this.request,
    required this.onRespond,
    this.errorLookup,
    this.infoNoticeLookup,
  });

  final WorkApprovalRequest request;
  final WorkApprovalResponder onRespond;
  final String? Function()? errorLookup;
  final String? Function()? infoNoticeLookup;

  @override
  State<L3ApprovalModalSheet> createState() => _L3ApprovalModalSheetState();
}

class _L3ApprovalModalSheetState extends State<L3ApprovalModalSheet> {
  final _feedbackCtrl = TextEditingController();
  bool _submitting = false;

  @override
  void dispose() {
    _feedbackCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit(WorkApprovalDecision decision, {String? feedback, Map<String, List<String>>? answers}) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onRespond(widget.request.approvalId, decision, feedback: feedback, answers: answers);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final req = widget.request;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final parsed = _parseApproval(req);
    final rationale = req.rationale.trim();
    final showRationale = rationale.isNotEmpty && rationale != parsed.headline && rationale != parsed.detailText;
    final localizedReasons = [for (final r in req.riskReasons) _localizeRiskReason(r)]
        .where((r) => r.isNotEmpty)
        .toList();
    final btnShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));

    return Padding(
      key: const ValueKey('approval-l3-modal'),
      padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const _RiskBadge(level: WorkRiskLevel.l3, pulsing: true),
                if (parsed.serverChip != null) ...[
                  const SizedBox(width: 8),
                  Flexible(child: _ServerChip(label: parsed.serverChip!)),
                ],
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    t('L3 高危操作强制确认', 'L3 Critical Risk Confirmation'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700, color: scheme.error),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              parsed.headline.isNotEmpty
                  ? parsed.headline
                  : t('此操作可能造成不可逆影响，请仔细核对命令与影响面。', 'This action may be irreversible. Inspect carefully.'),
              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
            ),
            if (showRationale) ...[
              const SizedBox(height: 6),
              Text(rationale, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
            ],
            if (req.blastRadius != null) ...[
              const SizedBox(height: 12),
              BlastRadiusPills(blastRadius: req.blastRadius!),
            ],
            if (localizedReasons.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: BoxDecoration(
                  color: scheme.error.withValues(alpha: dark ? 0.12 : 0.06),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.error.withValues(alpha: dark ? 0.30 : 0.22), width: 0.9),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final reason in localizedReasons)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(Icons.warning_amber_rounded, size: 14.5, color: scheme.error),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                reason,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.error,
                                  fontWeight: FontWeight.w600,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (parsed.detailText != null && parsed.detailText!.isNotEmpty) ...[
              const SizedBox(height: 12),
              _ApprovalDetailBox(
                icon: parsed.icon,
                text: parsed.detailText!,
                workdir: parsed.workdir,
                maxHeight: 168,
                selectable: true,
              ),
            ],
            const SizedBox(height: 16),
            SlideToApproveControl(
              key: const ValueKey('approval-l3-slide'),
              enabled: !_submitting,
              label: t('向右滑动确认放行一次', 'Slide right to allow once'),
              onApproved: () => _submit(WorkApprovalDecision.allowOnce),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('approval-l3-steer-input'),
              controller: _feedbackCtrl,
              autofocus: false,
              maxLines: 2,
              minLines: 1,
              style: theme.textTheme.bodySmall,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: mew.codeSurface,
                hintText: t('拒绝并附带纠偏建议（可选）…', 'Optional steering guidance if denying…'),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: scheme.primary, width: 1.1),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 38,
                    child: OutlinedButton(
                      key: const ValueKey('approval-l3-deny'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: scheme.error.withValues(alpha: dark ? 0.92 : 0.86),
                        backgroundColor: scheme.error.withValues(alpha: dark ? 0.08 : 0.03),
                        side: BorderSide(color: scheme.error.withValues(alpha: dark ? 0.36 : 0.28), width: 0.85),
                        shape: btnShape,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _submitting ? null : () => _submit(WorkApprovalDecision.deny),
                      child: Text(t('拒绝', 'Deny'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 38,
                    child: OutlinedButton(
                      key: const ValueKey('approval-l3-deny-steer'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: scheme.onSurface,
                        side: BorderSide(color: mew.cardBorder, width: 0.9),
                        shape: btnShape,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _submitting
                          ? null
                          : () => _submit(
                              WorkApprovalDecision.denyAndSteer,
                              feedback: _feedbackCtrl.text.trim().isEmpty
                                  ? t(
                                      '不要执行该高危命令，请采用更安全的替代方案。',
                                      'Do not run this risky command; use a safer alternative.',
                                    )
                                  : _feedbackCtrl.text.trim(),
                            ),
                      child: Text(t('拒绝并纠偏', 'Deny & steer'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Mandatory slide-to-approve gesture slider preventing accidental tap approval of L3 actions.
class SlideToApproveControl extends StatefulWidget {
  const SlideToApproveControl({super.key, required this.label, required this.onApproved, this.enabled = true});

  final String label;
  final VoidCallback onApproved;
  final bool enabled;

  @override
  State<SlideToApproveControl> createState() => _SlideToApproveControlState();
}

class _SlideToApproveControlState extends State<SlideToApproveControl> {
  double _progress = 0;
  bool _completed = false;
  bool _tappedHint = false;

  static const _trackHeight = 56.0;
  static const _thumbSize = 48.0;
  static const _pad = 4.0;
  static const _threshold = 0.85;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxTravel = (constraints.maxWidth - _thumbSize - _pad * 2).clamp(1.0, double.infinity);

        void handleUpdate(DragUpdateDetails details) {
          if (!widget.enabled || _completed) return;
          setState(() {
            _tappedHint = false;
            _progress = (_progress + details.delta.dx / maxTravel).clamp(0.0, 1.0);
          });
        }

        void handleEnd(DragEndDetails _) {
          if (!widget.enabled || _completed) return;
          if (_progress >= _threshold) {
            setState(() {
              _progress = 1.0;
              _completed = true;
            });
            unawaited(HapticFeedback.heavyImpact());
            widget.onApproved();
          } else {
            setState(() => _progress = 0.0);
          }
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (!widget.enabled || _completed) return;
            unawaited(HapticFeedback.selectionClick());
            setState(() => _tappedHint = true);
          },
          onHorizontalDragUpdate: handleUpdate,
          onHorizontalDragEnd: handleEnd,
          onHorizontalDragCancel: () {
            if (!_completed) setState(() => _progress = 0.0);
          },
          child: Container(
            height: _trackHeight,
            decoration: BoxDecoration(
              color: scheme.error.withValues(alpha: dark ? 0.22 : 0.12),
              borderRadius: MewRadius.rPill,
              border: Border.all(color: scheme.error.withValues(alpha: 0.55), width: 1.2),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                FractionallySizedBox(
                  widthFactor: (_progress * 0.85 + 0.15).clamp(0.0, 1.0),
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.error.withValues(alpha: _completed ? 0.92 : (0.14 + _progress * 0.45)),
                    ),
                  ),
                ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 54),
                    child: Text(
                      _completed
                          ? t('已确认执行', 'Approved')
                          : _tappedHint
                          ? t('请按住滑块向右滑到底', 'Drag slider all the way right')
                          : widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge
                          ?.copyWith(fontWeight: FontWeight.w700, color: _completed ? scheme.onError : scheme.error),
                    ),
                  ),
                ),
                Positioned(
                  left: _pad + _progress * maxTravel,
                  top: _pad,
                  child: Container(
                    key: const ValueKey('approval-l3-slide-thumb'),
                    width: _thumbSize,
                    height: _thumbSize,
                    decoration: BoxDecoration(
                      color: scheme.error,
                      shape: BoxShape.circle,
                      boxShadow: MewShadows.soft(context),
                    ),
                    child: Icon(
                      _completed ? Icons.check_rounded : Icons.keyboard_double_arrow_right_rounded,
                      color: scheme.onError,
                      size: 22,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Compact inline timeline card representing an approval event (resolved or pending).
class ApprovalInlineCard extends StatelessWidget {
  const ApprovalInlineCard({super.key, required this.request, this.onOpenL3});

  final WorkApprovalRequest request;
  final VoidCallback? onOpenL3;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final resolved = request.resolved;
    final approved =
        request.decision == WorkApprovalDecision.allowOnce ||
        request.decision == WorkApprovalDecision.allowSession ||
        request.decision == WorkApprovalDecision.allowRule;
    final tint = resolved
        ? (approved ? mew.success : scheme.error)
        : (request.requiresSlideToApprove ? scheme.error : scheme.primary);
    final parsed = _parseApproval(request);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: MewCard(
        borderRadius: BorderRadius.circular(16),
        color: Color.alphaBlend(tint.withValues(alpha: dark ? 0.05 : 0.03), mew.cardSurface),
        borderColor: Color.alphaBlend(tint.withValues(alpha: dark ? 0.24 : 0.18), mew.cardBorder),
        onTap: !resolved && request.requiresSlideToApprove ? onOpenL3 : null,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _RiskBadge(level: request.riskLevel, pulsing: !resolved && request.requiresSlideToApprove),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        flex: 2,
                        child: Text(
                          parsed.headline,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      if (parsed.serverChip != null) ...[
                        const SizedBox(width: 6),
                        Flexible(child: _ServerChip(label: parsed.serverChip!)),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                MewPillBadge(
                  label: resolved
                      ? (request.isUserInput
                            ? (approved ? t('已回答', 'Answered') : t('已跳过', 'Skipped'))
                            : (approved ? t('已允许', 'Allowed') : t('已拒绝', 'Denied')))
                      : (request.isUserInput ? t('等待回答', 'Input needed') : t('待审批', 'Pending')),
                  color: tint,
                  dot: true,
                  compact: true,
                ),
              ],
            ),
            if (request.blastRadius != null) ...[
              const SizedBox(height: 8),
              BlastRadiusPills(blastRadius: request.blastRadius!),
            ],
            if (request.resolvedNote != null && request.resolvedNote!.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                request.resolvedNote!.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RiskBadge extends StatefulWidget {
  const _RiskBadge({required this.level, this.pulsing = false});

  final WorkRiskLevel level;
  final bool pulsing;

  @override
  State<_RiskBadge> createState() => _RiskBadgeState();
}

class _RiskBadgeState extends State<_RiskBadge> with SingleTickerProviderStateMixin {
  AnimationController? _pulse;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_RiskBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final shouldPulse = widget.pulsing && !MewMotion.reduceMotion(context);
    if (shouldPulse) {
      _pulse ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
      if (!_pulse!.isAnimating) _pulse!.repeat(reverse: true);
    } else {
      _pulse?.stop();
    }
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isL3 = widget.level == WorkRiskLevel.l3;
    final color = switch (widget.level) {
      WorkRiskLevel.l0 => mew.success,
      WorkRiskLevel.l1 => scheme.primary,
      WorkRiskLevel.l2 => Color.lerp(scheme.primary, mew.warning, 0.35)!,
      WorkRiskLevel.l3 => scheme.error,
    };

    Widget badge(double alpha) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: alpha),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: color.withValues(alpha: isL3 ? 0.45 : (dark ? 0.34 : 0.24)), width: 0.8),
      ),
      child: Text(
        widget.level.wire,
        style: theme.textTheme.labelSmall?.copyWith(
          color: isL3 ? scheme.onError : (dark ? Color.lerp(color, Colors.white, 0.24)! : color),
          fontWeight: FontWeight.w700,
          fontSize: 10.5,
          letterSpacing: 0.2,
          height: 1.0,
        ),
      ),
    );

    if (_pulse == null || !widget.pulsing || MewMotion.reduceMotion(context)) {
      return badge(isL3 ? 0.90 : (dark ? 0.16 : 0.10));
    }
    return AnimatedBuilder(animation: _pulse!, builder: (_, _) => badge(0.74 + 0.22 * _pulse!.value));
  }
}

/// Calm elevated card shell with crisp uniform hairline border, soft shadow,
/// subtle semantic tint, and an internal edge-clipped left accent stripe.
class _ApprovalCardShell extends StatelessWidget {
  const _ApprovalCardShell({
    super.key,
    required this.accent,
    required this.child,
    this.tintAlphaLight = 0.035,
    this.tintAlphaDark = 0.05,
    this.borderTintAlpha = 0.0,
    this.stripeAlpha = 0.72,
  });

  final Color accent;
  final Widget child;
  final double tintAlphaLight;
  final double tintAlphaDark;
  final double borderTintAlpha;
  final double stripeAlpha;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const radius = BorderRadius.all(Radius.circular(20));
    final borderColor = borderTintAlpha > 0
        ? Color.alphaBlend(accent.withValues(alpha: borderTintAlpha), mew.cardBorder)
        : mew.cardBorder;

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Color.alphaBlend(accent.withValues(alpha: dark ? tintAlphaDark : tintAlphaLight), mew.elevatedSurface),
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: Color(dark ? 0x33000000 : 0x14000000),
            blurRadius: dark ? 22 : 20,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: borderColor, width: 0.9),
      ),
      child: Stack(
        children: [
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            child: Container(width: 3.5, color: accent.withValues(alpha: stripeAlpha)),
          ),
          Padding(padding: const EdgeInsets.fromLTRB(17.5, 13, 14, 13), child: child),
        ],
      ),
    );
  }
}

class _ServerChip extends StatelessWidget {
  const _ServerChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.5),
      decoration: BoxDecoration(
        color: mew.codeSurface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: mew.subtleBorder, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.extension_outlined, size: 11, color: scheme.onSurfaceVariant),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontFamilyFallback: const ['Menlo', 'Courier'],
                fontSize: 10.2,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
                height: 1.05,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ApprovalDetailBox extends StatelessWidget {
  const _ApprovalDetailBox({
    required this.icon,
    required this.text,
    this.workdir,
    this.maxHeight,
    this.selectable = false,
  });

  final IconData icon;
  final String text;
  final String? workdir;
  final double? maxHeight;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    const monoFallback = ['Menlo', 'Courier'];

    final textStyle = TextStyle(
      fontFamily: 'monospace',
      fontFamilyFallback: monoFallback,
      fontSize: selectable ? 12.2 : 11.8,
      height: 1.45,
      color: scheme.onSurface,
    );

    final bodyText = selectable
        ? SelectableText(text, style: textStyle)
        : Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: textStyle);

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 14, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: 8),
            Expanded(child: bodyText),
          ],
        ),
        if (workdir != null && workdir!.trim().isNotEmpty) ...[
          const SizedBox(height: 6),
          Container(height: 0.7, color: mew.subtleBorder),
          const SizedBox(height: 5),
          Row(
            children: [
              Icon(Icons.folder_outlined, size: 12.5, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  workdir!.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontFamily: 'monospace',
                    fontFamilyFallback: monoFallback,
                    fontSize: 10.8,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );

    return Container(
      constraints: maxHeight == null ? null : BoxConstraints(maxHeight: maxHeight!),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: mew.codeSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: mew.subtleBorder, width: 0.9),
      ),
      child: maxHeight == null ? content : SingleChildScrollView(child: content),
    );
  }
}

class _ParsedApproval {
  const _ParsedApproval({required this.headline, required this.icon, this.serverChip, this.detailText, this.workdir});

  final String headline;
  final IconData icon;
  final String? serverChip;
  final String? detailText;
  final String? workdir;
}

final _mcpRunToolRe = RegExp(
  r'^(?:([\w.-]+)\s*:\s*)?Allow\s+(?:the\s+)?([\w.-]+)\s+MCP\s+server\s+to\s+(?:run|call|execute|invoke|use)\s+(?:the\s+)?tool\s+["\x27`\u201c]([^"\x27`\u201d]+)["\x27`\u201d]\s*\??$',
  caseSensitive: false,
);

final _mcpGenericAllowRe = RegExp(
  r'^(?:([\w.-]+)\s*:\s*)?Allow\s+(?:the\s+)?([\w.-]+)(?:\s+MCP\s+server)?\s+to\s+(?:run|call|execute|invoke|use)\s+(?:the\s+tool\s+)?["\x27`\u201c]?([\w./:-]+)["\x27`\u201d]?\s*\??$',
  caseSensitive: false,
);

final _claudeMcpRe = RegExp(r'^mcp__([^_]+(?:_[^_]+)*)__(.+)$');

final _serverPrefixedRe = RegExp(r'^([\w.-]+)\s*:\s*(.+)$', dotAll: true);

final _shellLikePrefixRe = RegExp(
  r'^(?:sudo|git|go|node|npm|npx|pnpm|yarn|python3?|pip3?|uv|cargo|rustc|flutter|dart|docker|curl|wget|rm|mv|cp|chmod|chown|ls|cat|rg|grep|find|sed|awk|sh|bash|zsh|make|cmake|ssh|scp|rsync|apt|apt-get|brew|mkdir|touch|echo|tar|unzip|pkill|kill|systemctl|journalctl|/|~|\./)',
);

String? _extractWorkdirFromArgs(Map<String, dynamic>? args) {
  if (args == null || args.isEmpty) return null;
  for (final key in const ['cwd', 'workdir', 'working_directory', 'workingDirectory']) {
    final val = args[key];
    if (val is String && val.trim().isNotEmpty) return val.trim();
  }
  return null;
}

_ParsedApproval _parseApproval(WorkApprovalRequest req) {
  final rawTitle = req.title.trim();
  final rawCommand = req.command.trim();
  final rawDiff = req.diffPreview.trim();
  final isL3 = req.requiresSlideToApprove;
  final kind = req.kind.trim().toLowerCase();
  var workdir = _extractWorkdirFromArgs(req.mcpArgs);

  // 1) Parse explicit MCP "Allow the <server> MCP server to run tool \"<tool>\"?" strings
  //    or Claude Code `mcp__<server>__<tool>` identifiers.
  final mcpSource = rawTitle.isNotEmpty ? rawTitle : rawCommand;
  final claudeMcpMatch = _claudeMcpRe.firstMatch(rawTitle);
  if (claudeMcpMatch != null) {
    final server = claudeMcpMatch.group(1)!.trim();
    final tool = claudeMcpMatch.group(2)!.trim();
    return _ParsedApproval(
      headline: t('授权调用工具 · $tool', 'Run tool · $tool'),
      serverChip: server.isEmpty ? null : server,
      icon: Icons.extension_outlined,
      detailText: rawCommand.isNotEmpty ? rawCommand : mcpSource,
      workdir: workdir,
    );
  }
  final mcpMatch = _mcpRunToolRe.firstMatch(mcpSource);
  if (mcpMatch != null) {
    final server = (mcpMatch.group(2) ?? mcpMatch.group(1) ?? '').trim();
    final tool = (mcpMatch.group(3) ?? '').trim();
    return _ParsedApproval(
      headline: t('授权调用工具 · $tool', 'Run tool · $tool'),
      serverChip: server.isEmpty ? null : server,
      icon: Icons.extension_outlined,
      detailText: rawCommand.isNotEmpty ? rawCommand : mcpSource,
      workdir: workdir,
    );
  }

  final isMcp =
      kind == 'mcp_tool' ||
      kind.contains('mcp') ||
      RegExp(r'\bMCP\s+server\b', caseSensitive: false).hasMatch(mcpSource);

  if (isMcp) {
    final genericMatch = _mcpGenericAllowRe.firstMatch(mcpSource);
    if (genericMatch != null) {
      final server = (genericMatch.group(2) ?? genericMatch.group(1) ?? '').trim();
      final tool = (genericMatch.group(3) ?? '').trim();
      return _ParsedApproval(
        headline: t('授权调用工具 · $tool', 'Run tool · $tool'),
        serverChip: server.isEmpty ? null : server,
        icon: Icons.extension_outlined,
        detailText: rawCommand.isNotEmpty ? rawCommand : mcpSource,
        workdir: workdir,
      );
    }

    final prefixMatch = _serverPrefixedRe.firstMatch(mcpSource);
    if (prefixMatch != null) {
      final server = prefixMatch.group(1)!.trim();
      final msg = prefixMatch.group(2)!.trim();
      final detail = rawCommand.isNotEmpty ? rawCommand : mcpSource;
      final headline = msg.length <= 44 && !msg.contains('\n') && !msg.toLowerCase().startsWith('allow ')
          ? msg
          : t('授权调用工具 · $server', 'MCP tool · $server');
      return _ParsedApproval(
        headline: headline,
        serverChip: server,
        icon: Icons.extension_outlined,
        detailText: detail,
        workdir: workdir,
      );
    }

    return _ParsedApproval(
      headline: rawTitle.isEmpty || rawTitle.toLowerCase() == 'mcp server request'
          ? t('授权调用 MCP 工具', 'MCP tool request')
          : rawTitle,
      icon: Icons.extension_outlined,
      detailText: rawCommand.isNotEmpty ? rawCommand : (rawDiff.isNotEmpty ? rawDiff : null),
      workdir: workdir,
    );
  }

  // 2) File patch / edit requests.
  if (kind == 'file_change' || kind.contains('file') || kind.contains('patch')) {
    final detail = rawDiff.isNotEmpty ? rawDiff : (rawCommand.isNotEmpty ? rawCommand : null);
    final looksLikeRawPatch =
        rawTitle.isEmpty ||
        rawTitle == rawCommand ||
        rawTitle.startsWith('diff --git') ||
        rawTitle.startsWith('*** Begin Patch') ||
        rawTitle.contains('\n');
    final headline = looksLikeRawPatch ? t('授权修改文件', 'File change approval') : rawTitle;
    return _ParsedApproval(headline: headline, icon: Icons.description_outlined, detailText: detail, workdir: workdir);
  }

  // 3) Permission escalation requests (extract cwd=... cleanly into workdir row).
  if (kind == 'permission_escalation' || kind.contains('permission')) {
    final source = rawTitle.isNotEmpty ? rawTitle : rawCommand;
    final parts = source.split('|').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    final kept = <String>[];
    for (final part in parts) {
      if (part.toLowerCase().startsWith('cwd=')) {
        final extracted = part.substring(4).trim();
        if (extracted.isNotEmpty) workdir = extracted;
      } else {
        kept.add(part);
      }
    }
    final headline =
        kept.length == 1 && kept.first.toLowerCase() != 'permission escalation request' && kept.first.length <= 42
        ? kept.first
        : t('授权提升权限', 'Permission request');
    final hasSeparateArgs = rawCommand.isNotEmpty && rawCommand != rawTitle;
    final detail = hasSeparateArgs
        ? rawCommand
        : (kept.length > 1 ? kept.join(' · ') : (kept.isNotEmpty && kept.first != headline ? kept.first : null));
    return _ParsedApproval(
      headline: headline,
      icon: Icons.admin_panel_settings_outlined,
      detailText: detail,
      workdir: workdir,
    );
  }

  // 4) Shell commands / fallback.
  final detail = rawCommand.isNotEmpty ? rawCommand : (rawDiff.isNotEmpty ? rawDiff : null);
  final looksLikeRawCommand =
      rawTitle.isEmpty ||
      (rawCommand.isNotEmpty && rawTitle == rawCommand) ||
      rawTitle.contains('\n') ||
      rawTitle.contains(' && ') ||
      rawTitle.contains(' | ') ||
      _shellLikePrefixRe.hasMatch(rawTitle);
  final headline = looksLikeRawCommand
      ? (isL3 ? t('高危命令待确认', 'Critical command approval') : t('授权执行命令', 'Run command'))
      : rawTitle;
  return _ParsedApproval(headline: headline, icon: Icons.terminal_rounded, detailText: detail, workdir: workdir);
}

String _localizeRiskReason(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return trimmed;
  final lower = trimmed.toLowerCase();
  return switch (lower) {
    'external tool or permission request' => t('外部工具调用授权请求', 'External tool or permission request'),
    'external mcp tool call' => t('外部 MCP 工具调用', 'External MCP tool call'),
    'tool execution request' => t('工具执行授权请求', 'Tool execution request'),
    'network access' => t('网络访问请求', 'Network access'),
    'outbound network request' => t('外网访问请求', 'Outbound network request'),
    'filesystem write' => t('文件写入操作', 'Filesystem write'),
    'workspace file edit' => t('工作区文件修改', 'Workspace file edit'),
    'workspace modification or local build/test' => t('工作区修改或本地构建/测试', 'Workspace modification or local build/test'),
    'read-only workspace inspection' => t('只读工作区检查', 'Read-only workspace inspection'),
    'agent requested user input' => t('代理请求你的输入', 'Agent requested user input'),
    'shell command' => t('终端命令执行', 'Shell command'),
    'destructive' => t('高危破坏性操作', 'Destructive operation'),
    'destructive recursive delete escaping workspace' => t(
      '越出工作区的高危递归删除',
      'Destructive recursive delete escaping workspace',
    ),
    'destructive path operation targets location outside workspace' => t(
      '针对工作区外部路径的破坏性操作',
      'Destructive path operation outside workspace',
    ),
    'destructive host system command' => t('高危系统级破坏命令', 'Destructive host system command'),
    'privilege escalation command' => t('提权命令执行', 'Privilege escalation command'),
    'force push to remote git repository' => t('向远程仓库强制推送', 'Force push to remote repository'),
    'reverse shell pattern detected' => t('检测到反向 Shell 特征', 'Reverse shell pattern detected'),
    'piping remote script directly into shell' => t('将远程脚本直接管道传入 Shell 执行', 'Piping remote script into shell'),
    'piping decoded payload into shell' => t('将解码载荷管道传入 Shell 执行', 'Piping decoded payload into shell'),
    'access to sensitive credential or system path' => t(
      '访问敏感凭据或系统路径',
      'Access to sensitive credential or system path',
    ),
    'privileged container execution' => t('特权容器执行', 'Privileged container execution'),
    'unsafe global filesystem permission change' => t('不安全的全局文件权限修改', 'Unsafe global permission change'),
    'external package manager network operation' => t('外部包管理器联网操作', 'External package manager network operation'),
    'python package installation' => t('Python 依赖包安装', 'Python package installation'),
    'go module network download' => t('Go 模块联网下载', 'Go module download'),
    'rust crate download' => t('Rust 依赖包下载', 'Rust crate download'),
    'dart/flutter package download' => t('Dart/Flutter 依赖包下载', 'Dart/Flutter package download'),
    'system package manager operation' => t('系统包管理器操作', 'System package manager operation'),
    'remote git network operation' => t('远程 Git 网络操作', 'Remote git network operation'),
    'remote host transfer or shell' => t('远程主机传输或登录', 'Remote host transfer or shell'),
    'container runtime operation' => t('容器运行时操作', 'Container runtime operation'),
    'empty command' => t('空命令', 'Empty command'),
    _ => trimmed,
  };
}
