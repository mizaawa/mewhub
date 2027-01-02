import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/markdown_view.dart';
import '../widgets/motion.dart';
import 'work_tool_cards.dart';

/// Dedicated read-only chat view displaying a single sub-agent's conversation
/// stream (prompt bubble, collapsible execution steps, Markdown replies, and
/// live working status) without sibling switcher chips.
class WorkSubagentChatPage extends StatefulWidget {
  const WorkSubagentChatPage({super.key, required this.work, required this.controller, required this.initialAgent});

  final WorkAppState work;
  final WorkSessionController? controller;
  final WorkAgentInfo initialAgent;

  @override
  State<WorkSubagentChatPage> createState() => _WorkSubagentChatPageState();
}

class _WorkSubagentChatPageState extends State<WorkSubagentChatPage> {
  final _scrollCtrl = ScrollController();
  late final String _activeAgentId = widget.initialAgent.agentId;
  WorkAgentInfo? _fetchedAgent;
  List<WorkEvent> _fetchedEvents = const [];
  bool _loading = false;
  String? _loadError;
  int _fetchToken = 0;
  bool _stepsExpanded = false;
  final Set<String> _expandedCardIds = <String>{};

  String? _lastWatchedAgentStatus;
  int _lastWatchedAgentUpdatedMs = 0;

  @override
  void initState() {
    super.initState();
    _lastWatchedAgentStatus = widget.initialAgent.status;
    _lastWatchedAgentUpdatedMs = widget.initialAgent.updatedAtMs;
    widget.controller?.addListener(_onControllerUpdated);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_fetchEvents());
    });
  }

  @override
  void didUpdateWidget(covariant WorkSubagentChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?.removeListener(_onControllerUpdated);
      widget.controller?.addListener(_onControllerUpdated);
    }
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_onControllerUpdated);
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onControllerUpdated() {
    final ctrl = widget.controller;
    if (!mounted || ctrl == null || _loading) return;
    final matching = ctrl.agents.where((a) => a.agentId == _activeAgentId).firstOrNull;
    if (matching == null) return;
    final changed = matching.status != _lastWatchedAgentStatus || matching.updatedAtMs > _lastWatchedAgentUpdatedMs;
    if (!changed) return;
    _lastWatchedAgentStatus = matching.status;
    _lastWatchedAgentUpdatedMs = matching.updatedAtMs;
    if (_connectedTransport != null) {
      unawaited(_fetchEvents());
    }
  }

  String get _sessionId {
    final fromCtrl = widget.controller?.session.id ?? '';
    if (fromCtrl.isNotEmpty) return fromCtrl;
    return widget.initialAgent.sessionId;
  }

  WorkTransportClient? get _connectedTransport {
    final nodeId = widget.controller?.session.nodeId ?? widget.work.activeNode?.id;
    if (nodeId == null || nodeId.isEmpty) return null;
    final transport = widget.work.transportForNode(nodeId);
    if (transport == null || !transport.isConnected) return null;
    return transport;
  }

  Future<void> _fetchEvents() async {
    final transport = _connectedTransport;
    final sid = _sessionId;
    if (transport == null || sid.isEmpty || _activeAgentId.isEmpty) {
      if (mounted) {
        setState(() {
          _loading = false;
          if (transport == null && _fetchedEvents.isEmpty) {
            _loadError = t('当前离线，无法同步远端记录', 'Offline; remote transcript unavailable');
          }
        });
      }
      return;
    }
    final token = ++_fetchToken;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final result = await transport.fetchAgentEvents(sid, _activeAgentId);
      if (!mounted || token != _fetchToken) return;
      setState(() {
        _fetchedAgent = result.agent;
        _fetchedEvents = result.events;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || token != _fetchToken) return;
      setState(() {
        _loadError = '$e';
        _loading = false;
      });
    }
  }

  WorkAgentInfo _resolveActiveAgent() {
    final candidates = <WorkAgentInfo>[widget.initialAgent];
    for (final a in widget.controller?.agents ?? const <WorkAgentInfo>[]) {
      if (a.agentId == _activeAgentId) candidates.add(a);
    }
    final fetched = _fetchedAgent;
    if (fetched != null && fetched.agentId == _activeAgentId) {
      candidates.add(fetched);
    }
    return dedupeWorkAgents(candidates).first;
  }

  List<WorkAgentLogStep> _mergeLogs(List<WorkAgentLogStep> local, List<WorkAgentLogStep> remote) {
    final byId = <String, WorkAgentLogStep>{};
    for (final step in local) {
      final key = step.eventId.isNotEmpty ? step.eventId : '${step.seq}:${step.tsMs}:${step.eventType}';
      byId[key] = step;
    }
    for (final step in remote) {
      final key = step.eventId.isNotEmpty ? step.eventId : '${step.seq}:${step.tsMs}:${step.eventType}';
      byId[key] = step;
    }
    final merged = byId.values.toList()
      ..sort((a, b) {
        final cmp = a.seq.compareTo(b.seq);
        return cmp != 0 ? cmp : a.tsMs.compareTo(b.tsMs);
      });
    return merged;
  }

  void _toggleCard(String id) {
    setState(() {
      if (!_expandedCardIds.add(id)) {
        _expandedCardIds.remove(id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final listenable = Listenable.merge([widget.work, ?widget.controller]);

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final mew = MewThemeColors.of(context);
        final dark = theme.brightness == Brightness.dark;
        final settings = context.watch<SettingsStore>().value;
        final agent = _resolveActiveAgent();
        final (roleLabel, roleIcon, roleColor) = workAgentRoleMeta(agent.role, scheme, mew);
        final (statusLabel, statusColor) = workAgentStatusMeta(agent.status, agent.isActive, scheme, mew);
        final agentDisplayName = agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel;
        final modelLabel = agent.modelRef.trim().isEmpty ? '' : formatWorkModelLabel(settings, agent.modelRef);
        final effortLabel = agent.reasoningEffort.trim().isEmpty
            ? ''
            : WorkReasoningEffort.fromWire(agent.reasoningEffort).label.replaceFirst(RegExp(r'^✦\s*'), '');
        final canRefresh = _connectedTransport != null && _sessionId.isNotEmpty;

        final reduced = _fetchedEvents.isEmpty ? const WorkReducedState() : WorkEventReducer.reduce(_fetchedEvents);
        final localLogs = widget.controller?.agentLogsFor(_activeAgentId) ?? const <WorkAgentLogStep>[];
        final remoteLogs = reduced.agentLogsById[_activeAgentId] ?? const <WorkAgentLogStep>[];
        final mergedLogs = _mergeLogs(localLogs, remoteLogs);

        final detailEntries = reduced.entries
            .where((e) => e is ReasoningEntry || e is ExplorationGroupEntry || e is ToolCallEntry)
            .toList();
        final assistantMessages = reduced.entries
            .whereType<AssistantMessageEntry>()
            .map((e) => (entry: e, text: _stripUltraContextEcho(e.text)))
            .where((pair) => pair.text.isNotEmpty)
            .toList();

        final rawPrompt = agent.prompt.trim().isNotEmpty ? agent.prompt.trim() : agent.taskSummary.trim();
        final assignedPrompt = _stripUltraContextEcho(rawPrompt);
        final outputPreview = _stripUltraContextEcho(agent.outputPreview);
        final lastAssistantText = assistantMessages.lastOrNull?.text ?? '';
        final showOutputBubble = outputPreview.isNotEmpty && outputPreview != lastAssistantText;

        final stepCount = detailEntries.isNotEmpty ? detailEntries.length : mergedLogs.length;
        final hasSteps = detailEntries.isNotEmpty || mergedLogs.isNotEmpty;
        final metadataParts = <String>[
          if (modelLabel.isNotEmpty) modelLabel,
          if (effortLabel.isNotEmpty) effortLabel,
          if (agent.tokensUsed > 0) '${_formatTokenCount(agent.tokensUsed)} tok',
        ];

        final skipBlur = !MewPerf.shouldUseBackdropBlur(context);

        Widget footerContent = Container(
          key: const ValueKey('subagent-readonly-bar'),
          decoration: BoxDecoration(
            color: mew.glassSurface.withValues(alpha: dark ? (skipBlur ? 0.94 : 0.84) : (skipBlur ? 0.96 : 0.88)),
            border: Border(top: BorderSide(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.75)),
          ),
          child: SafeArea(
            top: false,
            child: Center(
              heightFactor: 1.0,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kReadableWorkMaxWidth),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 14, 10),
                  child: Row(
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: mew.codeSurface.withValues(alpha: dark ? 0.85 : 0.95),
                          shape: BoxShape.circle,
                          border: Border.all(color: mew.cardBorder.withValues(alpha: 0.75), width: 0.7),
                        ),
                        child: Icon(Icons.visibility_outlined, size: 14.5, color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          t('只读视图 · 仅展示子智能体对话记录', 'Read-only · Sub-agent transcript'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                            fontSize: 11.8,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton.tonal(
                        key: const ValueKey('subagent-readonly-back'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                        ),
                        onPressed: () => Navigator.of(context).maybePop(),
                        child: Text(t('返回', 'Back')),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        if (!skipBlur) {
          footerContent = ClipRect(
            child: BackdropFilter(filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12), child: footerContent),
          );
        }

        return AmbientBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              leading: IconButton(
                key: const ValueKey('subagent-back-btn'),
                tooltip: t('返回', 'Back'),
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              titleSpacing: 0,
              title: Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: roleColor.withValues(alpha: dark ? 0.20 : 0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: roleColor.withValues(alpha: 0.24), width: 0.7),
                    ),
                    child: Icon(roleIcon, size: 16, color: roleColor),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                agentDisplayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 15,
                                  letterSpacing: -0.2,
                                ),
                              ),
                            ),
                            if (modelLabel.isNotEmpty) ...[
                              const SizedBox(width: 7),
                              Flexible(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: mew.cardSurface.withValues(alpha: dark ? 0.85 : 0.92),
                                    borderRadius: MewRadius.rPill,
                                    border: Border.all(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.65),
                                  ),
                                  child: Text(
                                    modelLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 1),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (agent.isActive) ...[
                              RepaintBoundary(
                                child: SizedBox(
                                  width: 9,
                                  height: 9,
                                  child: CircularProgressIndicator(strokeWidth: 1.4, color: statusColor),
                                ),
                              ),
                              const SizedBox(width: 5),
                            ] else ...[
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                              ),
                              const SizedBox(width: 5),
                            ],
                            Flexible(
                              child: Text(
                                '$roleLabel · $statusLabel',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: statusColor,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              actions: [
                if (canRefresh)
                  IconButton(
                    key: const ValueKey('subagent-refresh-btn'),
                    tooltip: t('刷新对话记录', 'Refresh transcript'),
                    onPressed: _loading ? null : () => unawaited(_fetchEvents()),
                    icon: _loading
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh_rounded, size: 20),
                  ),
                const SizedBox(width: 4),
              ],
            ),
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(height: 1, color: mew.cardBorder.withValues(alpha: 0.72)),
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: kReadableWorkMaxWidth),
                      child: ListView(
                        key: ValueKey('subagent-timeline-$_activeAgentId'),
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
                        children: [
                          if (metadataParts.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 14),
                              child: Center(
                                child: Container(
                                  key: const ValueKey('subagent-metadata-pill'),
                                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4.5),
                                  decoration: BoxDecoration(
                                    color: mew.cardSurface.withValues(alpha: dark ? 0.62 : 0.78),
                                    borderRadius: MewRadius.rPill,
                                    border: Border.all(color: mew.cardBorder.withValues(alpha: 0.68), width: 0.65),
                                  ),
                                  child: Text(
                                    metadataParts.join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                                      fontSize: 10.6,
                                      fontWeight: FontWeight.w500,
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (_loading)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: CircularProgressIndicator(strokeWidth: 1.6, color: scheme.primary),
                                  ),
                                  const SizedBox(width: 7),
                                  Text(
                                    t('正在同步对话记录…', 'Syncing transcript…'),
                                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            )
                          else if (_loadError != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(12, 7, 8, 7),
                                decoration: BoxDecoration(
                                  color: mew.warning.withValues(alpha: 0.09),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: mew.warning.withValues(alpha: 0.30), width: 0.75),
                                ),
                                child: Row(
                                  children: [
                                    Icon(Icons.info_outline_rounded, size: 15, color: mew.warning),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        canRefresh
                                            ? t(
                                                '远端记录拉取失败，当前显示本地快照',
                                                'Remote history unavailable; showing local snapshot',
                                              )
                                            : _loadError!,
                                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                      ),
                                    ),
                                    if (canRefresh)
                                      TextButton(
                                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                        onPressed: () => unawaited(_fetchEvents()),
                                        child: Text(t('重试', 'Retry')),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          // Right-aligned user / assigned prompt chat bubble.
                          if (assignedPrompt.isNotEmpty) ...[
                            Align(
                              alignment: Alignment.centerRight,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: _bubbleMaxWidth(context)),
                                child: Container(
                                  key: const ValueKey('subagent-prompt-bubble'),
                                  padding: const EdgeInsets.fromLTRB(15, 11, 15, 12),
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        scheme.primaryContainer,
                                        Color.alphaBlend(
                                          mew.accentGlow.withValues(alpha: dark ? 0.14 : 0.24),
                                          scheme.primaryContainer,
                                        ),
                                      ],
                                    ),
                                    borderRadius: const BorderRadius.only(
                                      topLeft: Radius.circular(20),
                                      topRight: Radius.circular(20),
                                      bottomLeft: Radius.circular(20),
                                      bottomRight: Radius.circular(6),
                                    ),
                                    border: Border.all(
                                      color: scheme.primary.withValues(alpha: dark ? 0.24 : 0.18),
                                      width: 0.85,
                                    ),
                                  ),
                                  child: SelectableText(
                                    assignedPrompt,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: scheme.onPrimaryContainer,
                                      height: 1.48,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          // Collapsed-by-default activity disclosure pill + native step cards.
                          if (hasSteps) ...[
                            Align(
                              alignment: Alignment.centerLeft,
                              child: Material(
                                key: const ValueKey('subagent-steps-toggle'),
                                color: mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.88),
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: _stepsExpanded
                                        ? scheme.primary.withValues(alpha: 0.36)
                                        : mew.cardBorder.withValues(alpha: 0.85),
                                    width: 0.75,
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () => setState(() => _stepsExpanded = !_stepsExpanded),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(11, 6, 8, 6),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.layers_outlined,
                                          size: 14,
                                          color: _stepsExpanded ? scheme.primary : scheme.onSurfaceVariant,
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          t('执行步骤 · $stepCount 步', 'Steps · $stepCount'),
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: _stepsExpanded
                                                ? scheme.primary
                                                : scheme.onSurface.withValues(alpha: 0.84),
                                            fontWeight: FontWeight.w600,
                                            fontSize: 11.6,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                          ),
                                        ),
                                        const SizedBox(width: 2),
                                        AnimatedRotation(
                                          turns: _stepsExpanded ? 0.5 : 0,
                                          duration: MewMotion.duration(context, MewMotion.fast),
                                          curve: MewMotion.decelerate,
                                          child: Icon(
                                            Icons.expand_more_rounded,
                                            size: 16,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            _wrapAnimatedSteps(
                              context,
                              _stepsExpanded
                                  ? Padding(
                                      padding: const EdgeInsets.only(top: 10),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          if (detailEntries.isNotEmpty)
                                            for (final entry in detailEntries)
                                              switch (entry) {
                                                ReasoningEntry() => WorkReasoningTile(
                                                  entry: entry,
                                                  expanded: _expandedCardIds.contains(entry.id),
                                                  onToggleExpanded: () => _toggleCard(entry.id),
                                                ),
                                                ExplorationGroupEntry() => ExplorationGroupCard(
                                                  group: entry.group,
                                                  expanded: _expandedCardIds.contains(entry.id),
                                                  onToggleExpanded: () => _toggleCard(entry.id),
                                                ),
                                                ToolCallEntry() => WorkShellCard(
                                                  call: entry.call,
                                                  expanded: _expandedCardIds.contains(entry.id),
                                                  onToggleExpanded: () => _toggleCard(entry.id),
                                                ),
                                                _ => const SizedBox.shrink(),
                                              }
                                          else if (mergedLogs.isNotEmpty)
                                            Container(
                                              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                                              decoration: BoxDecoration(
                                                color: mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.86),
                                                borderRadius: BorderRadius.circular(16),
                                                border: Border.all(color: mew.cardBorder, width: 0.75),
                                              ),
                                              child: Column(
                                                children: [
                                                  for (var i = 0; i < mergedLogs.length; i++)
                                                    _LogMilestoneRow(
                                                      step: mergedLogs[i],
                                                      isLast: i == mergedLogs.length - 1,
                                                    ),
                                                ],
                                              ),
                                            ),
                                        ],
                                      ),
                                    )
                                  : const SizedBox(width: double.infinity),
                            ),
                            const SizedBox(height: 12),
                          ],
                          // Left-aligned Markdown assistant reply bubbles.
                          for (final pair in assistantMessages) ...[
                            _AssistantReplyBubble(
                              agentName: agentDisplayName,
                              roleIcon: roleIcon,
                              roleColor: roleColor,
                              text: pair.text,
                              streaming: !pair.entry.completed,
                            ),
                            const SizedBox(height: 10),
                          ],
                          if (showOutputBubble) ...[
                            if (agent.status.trim().toLowerCase() == 'failed' ||
                                agent.status.trim().toLowerCase() == 'error' ||
                                agent.status.trim().toLowerCase() == 'cancelled' ||
                                agent.status.trim().toLowerCase() == 'canceled')
                              Align(
                                key: const ValueKey('subagent-output-bubble'),
                                alignment: Alignment.centerLeft,
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(maxWidth: _bubbleMaxWidth(context)),
                                  child: Container(
                                    padding: const EdgeInsets.fromLTRB(13, 10, 13, 10),
                                    decoration: BoxDecoration(
                                      color:
                                          (agent.status.trim().toLowerCase().startsWith('cancel')
                                                  ? mew.warning
                                                  : scheme.error)
                                              .withValues(alpha: dark ? 0.14 : 0.08),
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(
                                        color:
                                            (agent.status.trim().toLowerCase().startsWith('cancel')
                                                    ? mew.warning
                                                    : scheme.error)
                                                .withValues(alpha: 0.38),
                                        width: 0.85,
                                      ),
                                    ),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Icon(
                                          agent.status.trim().toLowerCase().startsWith('cancel')
                                              ? Icons.cancel_outlined
                                              : Icons.error_outline_rounded,
                                          size: 16,
                                          color: agent.status.trim().toLowerCase().startsWith('cancel')
                                              ? mew.warning
                                              : scheme.error,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: SelectableText(
                                            outputPreview,
                                            style: theme.textTheme.bodySmall?.copyWith(
                                              color: agent.status.trim().toLowerCase().startsWith('cancel')
                                                  ? mew.warning
                                                  : scheme.error,
                                              height: 1.4,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              )
                            else
                              _AssistantReplyBubble(
                                key: const ValueKey('subagent-output-bubble'),
                                agentName: agentDisplayName,
                                roleIcon: roleIcon,
                                roleColor: roleColor,
                                text: outputPreview,
                                streaming: false,
                              ),
                            const SizedBox(height: 10),
                          ],
                          // Live working bubble while active.
                          if (agent.isActive)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: _bubbleMaxWidth(context)),
                                child: Container(
                                  key: const ValueKey('subagent-working-bubble'),
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: mew.cardSurface.withValues(alpha: dark ? 0.82 : 0.94),
                                    borderRadius: const BorderRadius.only(
                                      topLeft: Radius.circular(20),
                                      topRight: Radius.circular(20),
                                      bottomLeft: Radius.circular(6),
                                      bottomRight: Radius.circular(20),
                                    ),
                                    border: Border.all(
                                      color: statusColor.withValues(alpha: dark ? 0.34 : 0.24),
                                      width: 0.8,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      TypingDots(size: 4.5, color: statusColor),
                                      const SizedBox(width: 9),
                                      Flexible(
                                        child: Text(
                                          agent.currentAction.trim().isNotEmpty
                                              ? agent.currentAction.trim()
                                              : t('正在执行任务…', 'Working on task…'),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall?.copyWith(
                                            color: scheme.onSurface.withValues(alpha: 0.84),
                                            height: 1.38,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          if (assignedPrompt.isEmpty &&
                              !hasSteps &&
                              assistantMessages.isEmpty &&
                              !showOutputBubble &&
                              !agent.isActive &&
                              !_loading)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 42),
                              child: EmptyState(
                                icon: Icons.chat_bubble_outline_rounded,
                                title: t('暂无更多对话内容', 'No detailed messages yet'),
                                subtitle: t(
                                  '子智能体启动并产生步骤后，将在此实时显示。',
                                  'Progress steps and output appear here live as the sub-agent runs.',
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                footerContent,
              ],
            ),
          ),
        );
      },
    );
  }
}

class _AssistantReplyBubble extends StatelessWidget {
  const _AssistantReplyBubble({
    super.key,
    required this.agentName,
    required this.roleIcon,
    required this.roleColor,
    required this.text,
    required this.streaming,
  });

  final String agentName;
  final IconData roleIcon;
  final Color roleColor;
  final String text;
  final bool streaming;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: _bubbleMaxWidth(context)),
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 9, 10, 12),
          decoration: BoxDecoration(
            color: mew.cardSurface.withValues(alpha: dark ? 0.90 : 0.96),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(20),
              topRight: Radius.circular(20),
              bottomLeft: Radius.circular(6),
              bottomRight: Radius.circular(20),
            ),
            border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.85 : 0.90), width: 0.8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(roleIcon, size: 14, color: roleColor),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      agentName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.82),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (streaming) ...[TypingDots(size: 4, color: scheme.primary), const SizedBox(width: 6)],
                  IconButton(
                    tooltip: t('复制内容', 'Copy'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                    padding: EdgeInsets.zero,
                    iconSize: 15,
                    onPressed: () => unawaited(copyText(context, text)),
                    icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: MarkdownView(data: text, selectable: true, codeWrap: true),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LogMilestoneRow extends StatelessWidget {
  const _LogMilestoneRow({required this.step, required this.isLast});

  final WorkAgentLogStep step;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final typeLower = step.eventType.trim().toLowerCase();
    final (label, color) = switch (typeLower) {
      'agent.spawned' => (t('已派发', 'Spawned'), scheme.primary),
      'agent.completed' => (t('已完成', 'Completed'), mew.success),
      'agent.failed' => (t('已失败', 'Failed'), scheme.error),
      'agent.output' => (t('输出更新', 'Output'), scheme.tertiary),
      _ => (t('进度更新', 'Updated'), mew.warning),
    };
    final detail = [
      if (step.action.trim().isNotEmpty) step.action.trim(),
      if (step.message.trim().isNotEmpty && step.message.trim() != step.action.trim()) step.message.trim(),
      if (step.message.trim().isEmpty && step.output.trim().isNotEmpty) step.output.trim(),
    ].join('\n');

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 14,
            child: Column(
              children: [
                const SizedBox(height: 5),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                ),
                if (!isLast)
                  Expanded(
                    child: Container(
                      width: 1.2,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: mew.cardBorder,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        label,
                        style: theme.textTheme.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
                      ),
                      if (step.tsMs > 0) ...[
                        const SizedBox(width: 8),
                        Text(
                          _formatClock(step.tsMs),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                            fontSize: 10.2,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (detail.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    SelectableText(
                      _stripUltraContextEcho(detail),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.86),
                        height: 1.38,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _wrapAnimatedSteps(BuildContext context, Widget child) {
  if (MewMotion.reduceMotion(context)) return child;
  return AnimatedSize(
    duration: MewMotion.standard,
    curve: MewMotion.decelerate,
    alignment: Alignment.topCenter,
    child: child,
  );
}

double _bubbleMaxWidth(BuildContext context) {
  final screenW = MediaQuery.sizeOf(context).width;
  final capped = screenW < kReadableWorkMaxWidth ? screenW : kReadableWorkMaxWidth;
  return (capped * 0.86).clamp(240.0, 620.0);
}

String _stripUltraContextEcho(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  const contextHeader = '[MewHub Ultra Multi-Agent Context]';
  const requestMarker = '[User Request]';
  final headerIdx = trimmed.indexOf(contextHeader);
  if (headerIdx < 0) return trimmed;
  final reqIdx = trimmed.indexOf(requestMarker, headerIdx);
  if (reqIdx < 0) return trimmed;
  final prefix = trimmed.substring(0, headerIdx).trim();
  final after = trimmed.substring(reqIdx + requestMarker.length).trim();
  if (prefix.isEmpty && after.isNotEmpty) return after;
  if (prefix.isNotEmpty && after.isNotEmpty) return '$prefix\n\n$after';
  return prefix.isNotEmpty ? prefix : trimmed;
}

String _formatTokenCount(int tokens) {
  if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(1)}M';
  if (tokens >= 1000) return '${(tokens / 1000).toStringAsFixed(1)}k';
  return '$tokens';
}

String _formatClock(int tsMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(tsMs).toLocal();
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  final s = dt.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}
