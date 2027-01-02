import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/code_block.dart';
import '../widgets/common.dart';
import '../widgets/markdown_view.dart';
import '../widgets/motion.dart';
import 'approval_dock.dart';
import 'work_slash_text.dart';

export '../../work/work_session_controller.dart' show isDisplayableSubagent;

/// Shared role label, icon, and semantic accent color for sub-agent views.
(String, IconData, Color) workAgentRoleMeta(String role, ColorScheme scheme, MewThemeColors mew) => switch (role
    .trim()
    .toLowerCase()) {
  'coordinator' => ('Coordinator', Icons.hub_rounded, const Color(0xFFB35F2C)),
  'researcher' => ('Researcher', Icons.travel_explore_rounded, scheme.tertiary),
  'explorer' => ('Explorer', Icons.travel_explore_rounded, scheme.tertiary),
  'planner' => ('Planner', Icons.architecture_rounded, scheme.primary),
  'coder' || 'worker' => (role.trim().toLowerCase() == 'worker' ? 'Worker' : 'Coder', Icons.code_rounded, mew.success),
  'verifier' => ('Verifier', Icons.verified_outlined, const Color(0xFF3E7CB1)),
  'reviewer' => ('Reviewer', Icons.rate_review_outlined, const Color(0xFF3E7CB1)),
  'helper' => ('Helper', Icons.support_agent_rounded, scheme.secondary),
  _ => ('Subagent', Icons.smart_toy_outlined, scheme.secondary),
};

/// Shared localized status label and accent color for sub-agent lifecycle states.
(String, Color) workAgentStatusMeta(String status, bool isActive, ColorScheme scheme, MewThemeColors mew) =>
    switch (status.trim().toLowerCase()) {
      'completed' || 'done' => (t('已完成', 'Completed'), mew.success),
      'failed' || 'error' => (t('已失败', 'Failed'), scheme.error),
      'cancelled' || 'canceled' => (t('已取消', 'Cancelled'), mew.warning),
      'queued' || 'pending' => (t('排队中', 'Queued'), mew.warning),
      _ when isActive => (t('运行中', 'Running'), scheme.primary),
      _ => (status.trim().isEmpty ? t('空闲', 'Idle') : status.trim(), scheme.onSurfaceVariant),
    };

/// Deduplicates lifecycle snapshots for the same `agentId`, keeping the latest state.
List<WorkAgentInfo> dedupeWorkAgents(List<WorkAgentInfo> agents) {
  if (agents.length <= 1) return agents;
  final byId = <String, WorkAgentInfo>{};
  final order = <String>[];
  for (final agent in agents) {
    final key = agent.agentId.trim().isNotEmpty ? agent.agentId.trim() : agent.name.trim();
    final existing = byId[key];
    if (existing == null) {
      order.add(key);
      byId[key] = agent;
      continue;
    }
    final useIncomingStatus = agent.updatedAtMs >= existing.updatedAtMs;
    final incomingPrompt = agent.prompt.trim().isNotEmpty ? agent.prompt : existing.prompt;
    final incomingSummary = agent.taskSummary.trim().isNotEmpty ? agent.taskSummary : existing.taskSummary;
    final incomingAction = agent.currentAction.trim().isNotEmpty ? agent.currentAction : existing.currentAction;
    final incomingPreview = useIncomingStatus && agent.outputPreview.trim().isNotEmpty
        ? agent.outputPreview
        : (existing.outputPreview.trim().isNotEmpty ? existing.outputPreview : agent.outputPreview);
    byId[key] = (useIncomingStatus ? agent : existing).copyWith(
      name: agent.name.trim().isNotEmpty ? agent.name : existing.name,
      role: agent.role.trim().isNotEmpty ? agent.role : existing.role,
      modelRef: agent.modelRef.trim().isNotEmpty ? agent.modelRef : existing.modelRef,
      reasoningEffort: agent.reasoningEffort.trim().isNotEmpty ? agent.reasoningEffort : existing.reasoningEffort,
      prompt: incomingPrompt,
      taskSummary: incomingSummary,
      currentAction: incomingAction,
      outputPreview: incomingPreview,
      tokensUsed: agent.tokensUsed > existing.tokensUsed ? agent.tokensUsed : existing.tokensUsed,
      startedAtMs: existing.startedAtMs > 0
          ? (agent.startedAtMs > 0 && agent.startedAtMs < existing.startedAtMs
                ? agent.startedAtMs
                : existing.startedAtMs)
          : agent.startedAtMs,
      updatedAtMs: agent.updatedAtMs >= existing.updatedAtMs ? agent.updatedAtMs : existing.updatedAtMs,
      completedAtMs: agent.completedAtMs ?? existing.completedAtMs,
    );
  }
  return [for (final key in order) byId[key]!];
}

/// Returns true when [agent] represents the primary root session thread rather than a sub-agent.
bool isPrimarySessionAgent(WorkAgentInfo agent) {
  if (agent.parentAgentId.trim().isNotEmpty) return false;
  final id = agent.agentId.trim().toLowerCase();
  return id == 'agent_main' || id == 'primary' || id == 'main';
}

/// Filters to displayable real sub-agents for [currentSessionId], deduplicates,
/// and sorts for display: active/running first (sorted by `updatedAtMs` desc
/// then `startedAtMs` desc), followed by ended agents sorted by completion
/// timestamp desc (later completions higher).
List<WorkAgentInfo> sortWorkAgentsForDisplay(List<WorkAgentInfo> agents, {String? currentSessionId}) {
  final filtered = agents.where((a) => isDisplayableSubagent(a, currentSessionId: currentSessionId)).toList();
  if (filtered.isEmpty) return const [];
  final deduped = [...dedupeWorkAgents(filtered)];
  deduped.sort((a, b) {
    if (a.isActive != b.isActive) {
      return a.isActive ? -1 : 1;
    }
    if (!a.isActive) {
      final aDone = a.completedAtMs ?? a.updatedAtMs;
      final bDone = b.completedAtMs ?? b.updatedAtMs;
      final doneCmp = bDone.compareTo(aDone);
      if (doneCmp != 0) return doneCmp;
    }
    final updCmp = b.updatedAtMs.compareTo(a.updatedAtMs);
    if (updCmp != 0) return updCmp;
    final startCmp = b.startedAtMs.compareTo(a.startedAtMs);
    if (startCmp != 0) return startCmp;
    return a.agentId.compareTo(b.agentId);
  });
  return deduped;
}

/// Concise single-line summary for a [WorkToolCall] header or sticky collapse bar.
String workShellSummary(WorkToolCall call) {
  final rawTitle = call.title.trim();
  final args = call.argsPreview.replaceAll(RegExp(r'\s+'), ' ').trim();
  final kindLower = call.kind.trim().toLowerCase();
  if (kindLower == 'shell') {
    final detail = args.isNotEmpty ? args : rawTitle;
    if (detail.isNotEmpty) {
      return call.isRunning ? t('运行中 · $detail', 'Running · $detail') : detail;
    }
    return call.isRunning ? t('运行中', 'Running') : t('终端命令', 'Command');
  }
  final label = rawTitle.isNotEmpty ? rawTitle : _defaultToolLabel(kindLower);
  if (args.isNotEmpty && !label.contains(args)) {
    return '$label · $args';
  }
  return label;
}

/// Concise command preview text for a [WorkToolCall] header without redundant status prefix.
String _workShellCommandText(WorkToolCall call) {
  final rawTitle = call.title.trim();
  final args = call.argsPreview.replaceAll(RegExp(r'\s+'), ' ').trim();
  final kindLower = call.kind.trim().toLowerCase();
  if (kindLower == 'shell') {
    final detail = args.isNotEmpty ? args : rawTitle;
    return detail.isNotEmpty ? detail : t('终端命令', 'Command');
  }
  final label = rawTitle.isNotEmpty ? rawTitle : _defaultToolLabel(kindLower);
  if (args.isNotEmpty && !label.contains(args)) {
    return '$label · $args';
  }
  return label;
}

/// Concise single-line summary for a [WorkExplorationGroup] header or sticky collapse bar.
String workExplorationSummary(WorkExplorationGroup group) {
  final reads = group.fileReadCount;
  final searches = group.searchCount;
  final others = group.calls.length - reads - searches;
  final parts = <String>[];
  if (reads > 0) parts.add(t('读 $reads 文件', '$reads reads'));
  if (searches > 0) parts.add(t('搜 $searches 次', '$searches searches'));
  if (others > 0) parts.add(t('$others 项', '$others ops'));
  final detail = parts.isEmpty ? t('${group.calls.length} 项', '${group.calls.length} ops') : parts.join(' · ');
  return group.isRunning ? t('探查中 · $detail', 'Exploring · $detail') : t('探查 · $detail', 'Explored · $detail');
}

/// Concise single-line summary for a [ReasoningEntry] header or sticky collapse bar.
String workReasoningSummary(ReasoningEntry entry) {
  final thinking = !entry.completed;
  final label = thinking ? t('思考中', 'Thinking') : t('思考', 'Thought');
  final durationMs = entry.durationMs;
  if (!thinking && durationMs != null && durationMs > 0) {
    return '$label · ${_formatDuration(durationMs)}';
  }
  return label;
}

/// Concise single-line summary for a deduplicated sub-agent group.
String workAgentGroupSummary(List<WorkAgentInfo> agents) {
  final deduped = dedupeWorkAgents(agents);
  if (deduped.isEmpty) return t('多智能体', 'Agents');
  if (deduped.length == 1) {
    final a = deduped.first;
    final name = a.name.trim().isNotEmpty ? a.name.trim() : a.role;
    final s = a.status.trim().toLowerCase();
    final suffix = switch (s) {
      'completed' || 'done' => t('已完成', 'done'),
      'failed' || 'error' => t('已失败', 'failed'),
      'cancelled' || 'canceled' => t('已取消', 'cancelled'),
      _ when a.isActive => t('运行中', 'running'),
      _ => '',
    };
    return suffix.isEmpty ? name : '$name · $suffix';
  }
  final running = deduped.where((a) => a.isActive).length;
  final ended = deduped.length - running;
  if (running > 0 && ended > 0) {
    return t('多智能体 · $running 运行中 · $ended 完成', 'Agents · $running running · $ended done');
  }
  if (running > 0) {
    return t('多智能体 · $running 运行中', 'Agents · $running running');
  }
  final hasAbnormal = deduped.any((a) {
    final s = a.status.trim().toLowerCase();
    return s == 'failed' || s == 'error' || s == 'cancelled' || s == 'canceled';
  });
  return hasAbnormal
      ? t('多智能体 · ${deduped.length} 已结束', 'Agents · ${deduped.length} finished')
      : t('多智能体 · ${deduped.length} 已完成', 'Agents · ${deduped.length} done');
}

bool _isVisibleActivityEntry(WorkTimelineEntry entry) => switch (entry) {
  ToolCallEntry() => true,
  ExplorationGroupEntry() => true,
  ReasoningEntry() => entry.text.trim().isNotEmpty || !entry.completed,
  _ => false,
};

/// Returns true when an execution timeline [entry] is still actively running.
bool workActivityEntryIsRunning(WorkTimelineEntry entry) => switch (entry) {
  ToolCallEntry(:final call) => call.isRunning,
  ExplorationGroupEntry(:final group) => group.isRunning,
  ReasoningEntry(:final completed) => !completed,
  _ => false,
};

/// Returns true when an execution timeline [entry] ended in an error state.
bool workActivityEntryIsError(WorkTimelineEntry entry) => switch (entry) {
  ToolCallEntry(:final call) => call.isError,
  ExplorationGroupEntry(:final group) => group.calls.any((c) => c.isError),
  _ => false,
};

/// Counts visible activity entries in [entries] that ended in an error state.
int workActivityErrorCount(List<WorkTimelineEntry> entries) {
  var count = 0;
  for (final entry in entries) {
    if (_isVisibleActivityEntry(entry) && workActivityEntryIsError(entry)) {
      count++;
    }
  }
  return count;
}

/// Concise single-line summary for a collapsed group of consecutive remote
/// tool, MCP, shell command, exploration, and reasoning entries.
String workActivityGroupSummary(List<WorkTimelineEntry> entries) {
  final visible = entries.where(_isVisibleActivityEntry).toList();
  if (visible.isEmpty) return t('执行', 'Activity');

  var toolCount = 0;
  var commandCount = 0;
  var exploreCount = 0;
  var reasoningCount = 0;
  var doneCount = 0;
  String activeLabel = '';

  for (final entry in visible) {
    final running = workActivityEntryIsRunning(entry);
    if (!running) doneCount++;
    switch (entry) {
      case ToolCallEntry(:final call):
        final kindLower = call.kind.trim().toLowerCase();
        if (kindLower == 'shell') {
          commandCount++;
          if (running) {
            final cmd = call.argsPreview.replaceAll(RegExp(r'\s+'), ' ').trim();
            activeLabel = cmd.isNotEmpty
                ? cmd
                : (call.title.trim().isNotEmpty ? call.title.trim() : t('终端命令', 'Command'));
          }
        } else {
          toolCount++;
          if (running) {
            activeLabel = call.title.trim().isNotEmpty ? call.title.trim() : _defaultToolLabel(kindLower);
          }
        }
      case ExplorationGroupEntry():
        exploreCount++;
        if (running) activeLabel = t('探查', 'Exploring');
      case ReasoningEntry():
        reasoningCount++;
        if (running) activeLabel = t('思考', 'Thinking');
      default:
        break;
    }
  }

  final total = visible.length;
  if (doneCount < total) {
    if (activeLabel.isNotEmpty) {
      return t('运行中 · $activeLabel ($doneCount/$total)', 'Running · $activeLabel ($doneCount/$total)');
    }
    return t('运行中 · $doneCount/$total', 'Running · $doneCount/$total');
  }

  if (toolCount > 0 && commandCount == 0 && exploreCount == 0 && reasoningCount == 0) {
    return t('工具 · $toolCount 项', 'Tools · $toolCount');
  }
  if (commandCount > 0 && toolCount == 0 && exploreCount == 0 && reasoningCount == 0) {
    return t('命令 · $commandCount 项', 'Commands · $commandCount');
  }

  final parts = <String>[
    if (toolCount > 0) t('$toolCount 工具', '$toolCount tool${toolCount == 1 ? '' : 's'}'),
    if (commandCount > 0) t('$commandCount 命令', '$commandCount cmd${commandCount == 1 ? '' : 's'}'),
    if (exploreCount > 0) t('$exploreCount 探查', '$exploreCount explore'),
    if (reasoningCount > 0) t('$reasoningCount 思考', '$reasoningCount thought${reasoningCount == 1 ? '' : 's'}'),
  ];
  return t('执行 · ${parts.join(' · ')}', 'Activity · ${parts.join(' · ')}');
}

/// Icon matching a [WorkToolCall.kind].
IconData workToolKindIcon(String kind) => switch (kind.trim().toLowerCase()) {
  'shell' => Icons.terminal_rounded,
  'file_edit' => Icons.edit_document,
  'file_read' || 'read' => Icons.description_outlined,
  'search' || 'grep' => Icons.search_rounded,
  'list_files' || 'glob' || 'ls' => Icons.folder_open_outlined,
  'mcp' => Icons.extension_rounded,
  'web_search' => Icons.public_rounded,
  'web_fetch' => Icons.language_rounded,
  'subagent' => Icons.hub_outlined,
  'user_input' => Icons.quiz_outlined,
  'permission_escalation' => Icons.admin_panel_settings_outlined,
  'review' => Icons.rate_review_outlined,
  'tool' => Icons.build_outlined,
  'image_view' => Icons.image_search_outlined,
  'image_gen' => Icons.auto_awesome_outlined,
  'dynamic_tool' => Icons.handyman_outlined,
  'sleep' => Icons.bedtime_outlined,
  _ => Icons.build_circle_outlined,
};

/// Localized human label matching a [WorkToolCall.kind].
String workToolKindLabel(String kind) => _defaultToolLabel(kind.trim().toLowerCase());

String _defaultToolLabel(String kindLower) => switch (kindLower) {
  'shell' => 'Bash',
  'file_edit' => t('编辑文件', 'Edit file'),
  'file_read' || 'read' => t('读取文件', 'Read file'),
  'search' || 'grep' => t('搜索', 'Search'),
  'list_files' || 'glob' || 'ls' => t('列出文件', 'List files'),
  'mcp' => 'MCP',
  'web_search' => t('网页搜索', 'Web search'),
  'web_fetch' => t('网页抓取', 'Web fetch'),
  'subagent' => t('子智能体', 'Subagent'),
  'user_input' => t('请求输入', 'User input'),
  'permission_escalation' => t('权限请求', 'Permission request'),
  'review' => t('代码审阅', 'Review'),
  'tool' => t('工具调用', 'Tool'),
  'image_view' => t('查看图片', 'View image'),
  'image_gen' => t('生成图片', 'Generate image'),
  'dynamic_tool' => t('动态工具', 'Dynamic tool'),
  'sleep' => t('休眠等待', 'Sleep'),
  _ => kindLower.isEmpty ? t('工具调用', 'Tool call') : kindLower,
};

String _displayAttachmentName(String raw) {
  final normalized = raw.replaceAll('\\', '/').trim();
  if (normalized.isEmpty) return raw;
  final base = normalized.split('/').where((seg) => seg.isNotEmpty).lastOrNull ?? normalized;
  final stripped = base.replaceFirst(
    RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}_'),
    '',
  );
  return stripped.isNotEmpty ? stripped : base;
}

bool _isImageAttachmentName(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.png') ||
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg') ||
      lower.endsWith('.webp') ||
      lower.endsWith('.gif') ||
      lower.endsWith('.bmp') ||
      lower.endsWith('.heic');
}

/// Renders a [UserPromptEntry] in the Antigravity work timeline.
class WorkUserPromptBubble extends StatelessWidget {
  const WorkUserPromptBubble({super.key, required this.entry, this.onCancelQueued});

  final UserPromptEntry entry;
  final VoidCallback? onCancelQueued;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final queued = entry.queuedOffline;
    final promptStyle = theme.textTheme.bodyMedium?.copyWith(
      color: queued ? scheme.onSurface : scheme.onPrimaryContainer,
      height: 1.48,
    );
    final slashSpan = workSlashSpan(entry.text, scheme);

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Align(
        alignment: Alignment.centerRight,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Container(
            padding: const EdgeInsets.fromLTRB(15, 11, 15, 11),
            decoration: BoxDecoration(
              gradient: queued
                  ? null
                  : LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        scheme.primaryContainer,
                        Color.alphaBlend(mew.accentGlow.withValues(alpha: dark ? 0.14 : 0.24), scheme.primaryContainer),
                      ],
                    ),
              color: queued ? mew.warning.withValues(alpha: 0.10) : null,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(20),
                topRight: Radius.circular(20),
                bottomLeft: Radius.circular(20),
                bottomRight: Radius.circular(7),
              ),
              border: Border.all(
                color: queued
                    ? mew.warning.withValues(alpha: 0.50)
                    : scheme.primary.withValues(alpha: dark ? 0.25 : 0.18),
                width: 0.85,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (queued)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.schedule_send_rounded, size: 13, color: mew.warning),
                        const SizedBox(width: 5),
                        Text(
                          t('离线待发队列', 'Queued offline'),
                          style: theme.textTheme.labelSmall?.copyWith(color: mew.warning, fontWeight: FontWeight.w700),
                        ),
                        if (onCancelQueued != null) ...[
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: onCancelQueued,
                            child: Text(
                              t('撤回', 'Cancel'),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.error,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                if (slashSpan == null)
                  SelectableText(entry.text, style: promptStyle)
                else
                  SelectableText.rich(slashSpan, style: promptStyle),
                if (entry.attachments.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final att in entry.attachments)
                        Builder(
                          builder: (_) {
                            final name = _displayAttachmentName(att);
                            final isImage = _isImageAttachmentName(name);
                            return MewPillBadge(
                              label: name,
                              icon: isImage ? Icons.image_outlined : Icons.attach_file_rounded,
                              compact: true,
                            );
                          },
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Collapsible warm-toned reasoning card with optional controlled state and
/// `hideHeader` support for sticky collapse headers in [WorkPage].
class WorkReasoningTile extends StatefulWidget {
  const WorkReasoningTile({
    super.key,
    required this.entry,
    this.autoCollapse = true,
    this.expanded,
    this.onToggleExpanded,
    this.hideHeader = false,
    this.embedded = false,
  });

  final ReasoningEntry entry;
  final bool autoCollapse;
  final bool? expanded;
  final VoidCallback? onToggleExpanded;
  final bool hideHeader;
  final bool embedded;

  @override
  State<WorkReasoningTile> createState() => _WorkReasoningTileState();
}

class _WorkReasoningTileState extends State<WorkReasoningTile> {
  bool _localExpanded = false;

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  @override
  void didUpdateWidget(WorkReasoningTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.expanded == null && !oldWidget.entry.completed && widget.entry.completed && widget.autoCollapse) {
      setState(() => _localExpanded = false);
    }
  }

  void _toggle() {
    if (widget.onToggleExpanded != null) {
      widget.onToggleExpanded!();
      return;
    }
    setState(() => _localExpanded = !_localExpanded);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final entry = widget.entry;
    final thinking = !entry.completed;
    final text = entry.text.trim();
    if (text.isEmpty && !thinking) return const SizedBox.shrink();

    final expanded = _isExpanded;
    final effortLabel = _effortBadgeLabel(entry.reasoningEffort);
    final bg = widget.embedded
        ? (thinking || expanded ? scheme.primary.withValues(alpha: dark ? 0.08 : 0.045) : Colors.transparent)
        : scheme.primary.withValues(alpha: thinking ? (dark ? 0.11 : 0.065) : (dark ? 0.08 : 0.04));
    final border = mew.cardBorder.withValues(alpha: dark ? 0.78 : 0.85);
    final radius = widget.hideHeader
        ? const BorderRadius.vertical(bottom: Radius.circular(16))
        : BorderRadius.circular(16);

    final bodyContent = text.isEmpty
        ? Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
            child: Text(
              t('正在生成推理过程…', 'Reasoning in progress…'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(13, 8, 13, 12),
            child: DefaultTextStyle.merge(
              style: TextStyle(color: scheme.onSurfaceVariant),
              child: MarkdownView(data: text, latex: false, fontScale: 0.92, selectable: true, codeWrap: true),
            ),
          );

    if (widget.hideHeader) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CustomPaint(
          foregroundPainter: _BottomRoundedBorderPainter(color: border, radius: 16.0),
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Container(
              key: ValueKey('work-reasoning-${entry.id}'),
              width: double.infinity,
              decoration: BoxDecoration(color: bg, borderRadius: radius),
              clipBehavior: Clip.antiAlias,
              child: bodyContent,
            ),
          ),
        ),
      );
    }

    final headerAndBody = Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: _toggle,
            child: Padding(
              padding: widget.embedded
                  ? const EdgeInsets.fromLTRB(12, 9, 10, 9)
                  : const EdgeInsets.fromLTRB(11, 8, 9, 8),
              child: Row(
                children: [
                  if (thinking)
                    RepaintBoundary(
                      child: SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                      ),
                    )
                  else
                    Icon(Icons.psychology_alt_rounded, size: 15, color: scheme.primary.withValues(alpha: 0.85)),
                  const SizedBox(width: 8),
                  if (thinking) ...[
                    _MiniStatusChip(label: t('思考中', 'Thinking'), color: scheme.primary),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      thinking ? t('正在分析上下文…', 'Analyzing context…') : workReasoningSummary(entry),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: thinking ? scheme.primary : scheme.onSurface.withValues(alpha: 0.84),
                        fontWeight: FontWeight.w600,
                        fontSize: widget.embedded ? 12.0 : 12.2,
                      ),
                    ),
                  ),
                  if (effortLabel != null) ...[
                    const SizedBox(width: 6),
                    Text(
                      effortLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                        fontWeight: FontWeight.w600,
                        fontSize: 10.5,
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: MewMotion.duration(context, MewMotion.fast),
                    curve: MewMotion.decelerate,
                    child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          _maybeAnimatedSize(
            context,
            expanded
                ? Container(
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                    ),
                    child: bodyContent,
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );

    if (widget.embedded) {
      return ColoredBox(key: ValueKey('work-reasoning-${entry.id}'), color: bg, child: headerAndBody);
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        key: ValueKey('work-reasoning-${entry.id}'),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: radius,
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(15.25),
          clipBehavior: Clip.antiAlias,
          child: headerAndBody,
        ),
      ),
    );
  }
}

/// Renders an [AssistantMessageEntry] with MewHub's [MarkdownView], syntax
/// highlighting, and optional downloadable file chips for completed replies.
class WorkAssistantMessageCard extends StatelessWidget {
  const WorkAssistantMessageCard({
    super.key,
    required this.entry,
    this.nodeName = '',
    this.engineId = 'codex-appserver',
    this.onDownloadFile,
  });

  final AssistantMessageEntry entry;
  final String nodeName;
  final String engineId;
  final Future<void> Function(String path)? onDownloadFile;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (entry.text.trim().isEmpty && entry.completed) return const SizedBox.shrink();
    final engine = WorkCodingEngine.resolve(engineId);
    final trimmedNode = nodeName.trim();
    final headerName = trimmedNode.isNotEmpty ? trimmedNode : engine.shortName;
    final modelId = entry.modelId?.trim() ?? '';
    final effortLabel = _effortBadgeLabel(entry.reasoningEffort);
    final isUltraEffort = entry.reasoningEffort.trim().toLowerCase() == 'ultra';
    final effortColor = isUltraEffort ? const Color(0xFFB35F2C) : scheme.tertiary;
    final downloadablePaths = (onDownloadFile != null && entry.completed && entry.text.trim().isNotEmpty)
        ? extractDownloadableFilePaths(entry.text)
        : const <String>[];

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  headerName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 6),
              MewPillBadge(label: engine.shortName, color: scheme.primary, compact: true),
              if (modelId.isNotEmpty) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    modelId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              if (effortLabel != null) ...[
                const SizedBox(width: 6),
                MewPillBadge(
                  label: isUltraEffort ? effortLabel.replaceFirst(RegExp(r'^✦\s*'), '') : effortLabel,
                  icon: isUltraEffort ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                  color: effortColor,
                  compact: true,
                ),
              ],
              if (!entry.completed) ...[const SizedBox(width: 8), TypingDots(size: 4.5, color: scheme.primary)],
              const Spacer(),
              if (entry.text.trim().isNotEmpty)
                IconButton(
                  tooltip: t('复制内容', 'Copy'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: () => unawaited(copyText(context, entry.text)),
                  icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
                ),
            ],
          ),
          if (entry.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 2, right: 2),
              child: MarkdownView(data: entry.text, selectable: true, codeWrap: true),
            ),
          if (downloadablePaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final filePath in downloadablePaths)
                  _DownloadFileChip(path: filePath, onDownload: () => onDownloadFile!(filePath)),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _DownloadFileChip extends StatefulWidget {
  const _DownloadFileChip({required this.path, required this.onDownload});

  final String path;
  final Future<void> Function() onDownload;

  @override
  State<_DownloadFileChip> createState() => _DownloadFileChipState();
}

class _DownloadFileChipState extends State<_DownloadFileChip> {
  bool _busy = false;

  String get _displayName {
    final segments = widget.path.split('/').where((s) => s.isNotEmpty).toList();
    return segments.isEmpty ? widget.path : segments.last;
  }

  Future<void> _run() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onDownload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Tooltip(
      message: t('下载 ${widget.path}', 'Download ${widget.path}'),
      child: Material(
        color: mew.cardSurface,
        shape: StadiumBorder(side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.9), width: 0.8)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _busy ? null : () => unawaited(_run()),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(9, 5, 10, 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_busy)
                  RepaintBoundary(
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.7, color: scheme.primary),
                    ),
                  )
                else
                  Icon(Icons.download_rounded, size: 13.5, color: scheme.primary),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    _displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                      fontSize: 11,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Collapses consecutive L0 read-only exploration calls (`file_read`, `search`, `list_files`)
/// into one clean warm tonal disclosure row.
class ExplorationGroupCard extends StatefulWidget {
  const ExplorationGroupCard({
    super.key,
    required this.group,
    this.expanded,
    this.onToggleExpanded,
    this.hideHeader = false,
    this.embedded = false,
  });

  final WorkExplorationGroup group;
  final bool? expanded;
  final VoidCallback? onToggleExpanded;
  final bool hideHeader;
  final bool embedded;

  @override
  State<ExplorationGroupCard> createState() => _ExplorationGroupCardState();
}

class _ExplorationGroupCardState extends State<ExplorationGroupCard> {
  bool _localExpanded = false;

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  void _toggle() {
    if (widget.onToggleExpanded != null) {
      widget.onToggleExpanded!();
      return;
    }
    setState(() => _localExpanded = !_localExpanded);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final g = widget.group;
    final durationMs = g.totalDurationMs;
    final expanded = _isExpanded;
    final bg = widget.embedded
        ? (g.isRunning || expanded ? scheme.primary.withValues(alpha: dark ? 0.08 : 0.045) : Colors.transparent)
        : (g.isRunning
              ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.065)
              : mew.cardSurface.withValues(alpha: dark ? 0.65 : 0.72));
    final border = mew.cardBorder.withValues(alpha: dark ? 0.80 : 0.88);
    final radius = widget.hideHeader
        ? const BorderRadius.vertical(bottom: Radius.circular(16))
        : BorderRadius.circular(16);

    final bodyContent = Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Column(
        children: [
          for (final call in g.calls)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3.5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(
                        call.isError ? Icons.error_outline_rounded : workToolKindIcon(call.kind),
                        size: 13.5,
                        color: call.isError ? scheme.error : scheme.primary.withValues(alpha: 0.82),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          call.argsPreview.isNotEmpty ? '${call.title} · ${call.argsPreview}' : call.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            fontFamilyFallback: const ['Menlo', 'Courier'],
                            fontSize: 11.4,
                            color: call.isError ? scheme.error : scheme.onSurface.withValues(alpha: 0.88),
                          ),
                        ),
                      ),
                      if (call.isError) ...[
                        const SizedBox(width: 6),
                        MewPillBadge(label: t('失败', 'Failed'), color: scheme.error, compact: true),
                      ] else if (call.durationMs != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          _formatDuration(call.durationMs!),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (call.isError &&
                      (call.stderr.trim().isNotEmpty ||
                          call.output.trim().isNotEmpty ||
                          (call.summary?.trim().isNotEmpty ?? false)))
                    Padding(
                      padding: const EdgeInsets.only(left: 20.5, top: 3),
                      child: Text(
                        call.stderr.trim().isNotEmpty
                            ? call.stderr.trim()
                            : (call.output.trim().isNotEmpty ? call.output.trim() : call.summary!.trim()),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.error.withValues(alpha: 0.9),
                          fontFamily: 'monospace',
                          fontFamilyFallback: const ['Menlo', 'Courier'],
                          fontSize: 10.6,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );

    if (widget.hideHeader) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CustomPaint(
          foregroundPainter: _BottomRoundedBorderPainter(color: border, radius: 16.0),
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Container(
              key: ValueKey('exploration-group-${g.id}'),
              width: double.infinity,
              decoration: BoxDecoration(color: bg, borderRadius: radius),
              clipBehavior: Clip.antiAlias,
              child: bodyContent,
            ),
          ),
        ),
      );
    }

    final headerAndBody = Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: _toggle,
            child: Padding(
              padding: widget.embedded
                  ? const EdgeInsets.fromLTRB(12, 9, 10, 9)
                  : const EdgeInsets.fromLTRB(11, 8, 9, 8),
              child: Row(
                children: [
                  if (g.isRunning)
                    RepaintBoundary(
                      child: SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                      ),
                    )
                  else
                    Icon(Icons.travel_explore_rounded, size: 15, color: scheme.primary.withValues(alpha: 0.88)),
                  const SizedBox(width: 8),
                  if (g.isRunning) ...[
                    _MiniStatusChip(label: t('探查中', 'Exploring'), color: scheme.primary),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      g.isRunning
                          ? workExplorationSummary(g).replaceFirst(RegExp(r'^(探查中|Exploring)\s*·\s*'), '')
                          : workExplorationSummary(g),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.88),
                        fontWeight: FontWeight.w600,
                        fontSize: widget.embedded ? 12.0 : 12.2,
                      ),
                    ),
                  ),
                  if (durationMs > 0) ...[
                    const SizedBox(width: 6),
                    Text(
                      _formatDuration(durationMs),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontSize: 10.8,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: MewMotion.duration(context, MewMotion.fast),
                    curve: MewMotion.decelerate,
                    child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          _maybeAnimatedSize(
            context,
            expanded
                ? Container(
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                    ),
                    child: bodyContent,
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );

    if (widget.embedded) {
      return ColoredBox(key: ValueKey('exploration-group-${g.id}'), color: bg, child: headerAndBody);
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        key: ValueKey('exploration-group-${g.id}'),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: radius,
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(15.25),
          clipBehavior: Clip.antiAlias,
          child: headerAndBody,
        ),
      ),
    );
  }
}

/// Claude Desktop-style lightweight collapsible command / tool card.
///
/// Collapsed by default into a single compact tonal disclosure row with zero
/// drop shadow and no multi-line output dump. Expanding reveals a clean warm
/// terminal surface (`mew.codeSurface`) with header copy action, `$ command`,
/// full selectable output, and truncation note.
class WorkShellCard extends StatefulWidget {
  const WorkShellCard({
    super.key,
    required this.call,
    this.expanded,
    this.onToggleExpanded,
    this.hideHeader = false,
    this.embedded = false,
    this.onDownloadFile,
  });

  final WorkToolCall call;
  final bool? expanded;
  final VoidCallback? onToggleExpanded;
  final bool hideHeader;
  final bool embedded;
  final Future<void> Function(String path)? onDownloadFile;

  @override
  State<WorkShellCard> createState() => _WorkShellCardState();
}

class _WorkShellCardState extends State<WorkShellCard> {
  bool _localExpanded = false;

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  void _toggle() {
    if (widget.onToggleExpanded != null) {
      widget.onToggleExpanded!();
      return;
    }
    setState(() => _localExpanded = !_localExpanded);
  }

  Widget _buildExpandedBody(BuildContext context, WorkToolCall c, Color border) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final commandText = c.argsPreview.trim();
    final combinedOut = [if (c.output.isNotEmpty) c.output, if (c.stderr.isNotEmpty) c.stderr].join('\n').trim();
    final isShell = c.kind.trim().toLowerCase() == 'shell';
    final toolLabel = isShell ? 'Bash' : _defaultToolLabel(c.kind.trim().toLowerCase());
    final copyPayload = [
      if (commandText.isNotEmpty) isShell ? '\$ $commandText' : commandText,
      if (combinedOut.isNotEmpty) combinedOut,
    ].join('\n');
    final downloadablePaths = (widget.onDownloadFile != null && !c.isRunning && combinedOut.isNotEmpty)
        ? extractDownloadableFilePaths(combinedOut)
        : const <String>[];

    return Container(
      color: mew.codeSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: border.withValues(alpha: 0.55), width: 0.6)),
            ),
            child: Row(
              children: [
                Icon(workToolKindIcon(c.kind), size: 13.5, color: scheme.onSurfaceVariant),
                const SizedBox(width: 6),
                Text(
                  toolLabel,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                    fontSize: 11,
                  ),
                ),
                if (c.exitCode != null) ...[
                  const SizedBox(width: 8),
                  MewPillBadge(
                    label: 'exit ${c.exitCode}',
                    color: c.exitCode == 0 ? mew.success : scheme.error,
                    compact: true,
                  ),
                ] else if (c.isError) ...[
                  const SizedBox(width: 8),
                  MewPillBadge(label: t('失败', 'Failed'), color: scheme.error, compact: true),
                ] else if (c.durationMs != null) ...[
                  const SizedBox(width: 8),
                  Text(
                    _formatDuration(c.durationMs!),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 10.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const Spacer(),
                if (copyPayload.isNotEmpty)
                  IconButton(
                    tooltip: t('复制', 'Copy'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                    padding: EdgeInsets.zero,
                    iconSize: 15,
                    onPressed: () => unawaited(copyText(context, copyPayload)),
                    icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 11),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (commandText.isNotEmpty) ...[
                  SelectableText.rich(
                    TextSpan(
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['Menlo', 'Courier'],
                        fontSize: 11.8,
                        height: 1.45,
                        color: scheme.onSurface,
                      ),
                      children: [
                        if (isShell)
                          TextSpan(
                            text: '\$ ',
                            style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700),
                          ),
                        TextSpan(text: commandText),
                      ],
                    ),
                  ),
                  if (combinedOut.isNotEmpty || c.summary?.isNotEmpty == true) const SizedBox(height: 8),
                ],
                if (combinedOut.isNotEmpty)
                  SelectableText(
                    combinedOut,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                      fontSize: 11.5,
                      height: 1.48,
                      color: c.isError ? scheme.error : scheme.onSurface.withValues(alpha: 0.90),
                    ),
                  )
                else
                  Text(
                    c.summary?.isNotEmpty == true ? c.summary! : t('无终端输出', 'No output'),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                if (downloadablePaths.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final filePath in downloadablePaths)
                        _DownloadFileChip(path: filePath, onDownload: () => widget.onDownloadFile!(filePath)),
                    ],
                  ),
                ],
                if (c.truncated) ...[
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      Icon(Icons.info_outline_rounded, size: 13, color: mew.warning),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          t('输出已截断（完整日志保留在远端节点）', 'Output truncated (full log kept on remote node)'),
                          style: theme.textTheme.labelSmall?.copyWith(color: mew.warning, fontSize: 10.8),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final c = widget.call;
    final expanded = _isExpanded;
    final accent = c.isError
        ? scheme.error
        : c.isRunning
        ? scheme.primary
        : scheme.onSurfaceVariant;
    final headerBg = widget.embedded
        ? (c.isError
              ? scheme.error.withValues(alpha: dark ? 0.08 : 0.045)
              : (c.isRunning || expanded ? scheme.primary.withValues(alpha: dark ? 0.08 : 0.04) : Colors.transparent))
        : (c.isError
              ? scheme.error.withValues(alpha: dark ? 0.12 : 0.065)
              : c.isRunning
              ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
              : mew.codeSurface.withValues(alpha: dark ? 0.72 : 0.85));
    final border = c.isError ? scheme.error.withValues(alpha: 0.36) : mew.cardBorder.withValues(alpha: 0.85);
    final hasNonZeroExit = c.exitCode != null && c.exitCode != 0;

    if (widget.hideHeader) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CustomPaint(
          foregroundPainter: _BottomRoundedBorderPainter(color: border, radius: 16.0),
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Container(
              key: ValueKey('work-shell-card-${c.callId}'),
              width: double.infinity,
              decoration: BoxDecoration(
                color: mew.codeSurface,
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
              ),
              clipBehavior: Clip.antiAlias,
              child: _buildExpandedBody(context, c, border),
            ),
          ),
        ),
      );
    }

    final headerAndBody = Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: _toggle,
            child: Padding(
              padding: widget.embedded
                  ? const EdgeInsets.fromLTRB(12, 9, 10, 9)
                  : const EdgeInsets.fromLTRB(11, 8, 9, 8),
              child: Row(
                children: [
                  if (c.isRunning)
                    RepaintBoundary(
                      child: SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                      ),
                    )
                  else
                    Icon(workToolKindIcon(c.kind), size: 15, color: accent),
                  const SizedBox(width: 8),
                  if (c.isRunning) ...[
                    _MiniStatusChip(label: t('运行中', 'Running'), color: scheme.primary),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      _workShellCommandText(c),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontSize: widget.embedded ? 11.8 : 12.0,
                        fontWeight: c.kind.trim().toLowerCase() == 'shell' ? FontWeight.w500 : FontWeight.w600,
                        color: c.isError ? scheme.error : scheme.onSurface.withValues(alpha: 0.90),
                        fontFamily: c.kind.trim().toLowerCase() == 'shell' ? 'monospace' : null,
                        fontFamilyFallback: c.kind.trim().toLowerCase() == 'shell' ? const ['Menlo', 'Courier'] : null,
                      ),
                    ),
                  ),
                  if (hasNonZeroExit) ...[
                    const SizedBox(width: 6),
                    MewPillBadge(label: 'exit ${c.exitCode}', color: scheme.error, compact: true),
                  ] else if (c.isError) ...[
                    const SizedBox(width: 6),
                    MewPillBadge(label: t('失败', 'Failed'), color: scheme.error, compact: true),
                  ] else if (c.durationMs != null && c.durationMs! > 0) ...[
                    const SizedBox(width: 6),
                    Text(
                      _formatDuration(c.durationMs!),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontSize: 10.8,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: MewMotion.duration(context, MewMotion.fast),
                    curve: MewMotion.decelerate,
                    child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          _maybeAnimatedSize(
            context,
            expanded
                ? Container(
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                    ),
                    child: _buildExpandedBody(context, c, border),
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );

    if (widget.embedded) {
      return ColoredBox(key: ValueKey('work-shell-card-${c.callId}'), color: headerBg, child: headerAndBody);
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        key: ValueKey('work-shell-card-${c.callId}'),
        decoration: BoxDecoration(
          color: headerBg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(15.25),
          clipBehavior: Clip.antiAlias,
          child: headerAndBody,
        ),
      ),
    );
  }
}

/// Antigravity-style collapsible sub-agent collaboration group card.
///
/// Deduplicates repeated lifecycle events per `agentId`, stays collapsed by
/// default as a calm single disclosure strip, and expands into cleanly separated
/// `运行中 (N)` and `已完成 (M)` lists with `查看对话 >` navigation.
class WorkAgentGroupCard extends StatefulWidget {
  const WorkAgentGroupCard({
    super.key,
    required this.agents,
    this.groupId = '',
    this.onOpenAgent,
    this.expanded,
    this.onToggleExpanded,
    this.hideHeader = false,
  });

  final List<WorkAgentInfo> agents;
  final String groupId;
  final void Function(WorkAgentInfo agent)? onOpenAgent;
  final bool? expanded;
  final VoidCallback? onToggleExpanded;
  final bool hideHeader;

  @override
  State<WorkAgentGroupCard> createState() => _WorkAgentGroupCardState();
}

class _WorkAgentGroupCardState extends State<WorkAgentGroupCard> {
  bool _localExpanded = false;

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  void _toggle() {
    if (widget.onToggleExpanded != null) {
      widget.onToggleExpanded!();
      return;
    }
    setState(() => _localExpanded = !_localExpanded);
  }

  Widget _buildExpandedList(
    BuildContext context,
    List<WorkAgentInfo> running,
    List<WorkAgentInfo> ended,
    Color border,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final hasAbnormal = ended.any((a) {
      final s = a.status.trim().toLowerCase();
      return s == 'failed' || s == 'error' || s == 'cancelled' || s == 'canceled';
    });

    Widget sectionHeader(String label, Color color) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w700,
          fontSize: 10.8,
          letterSpacing: 0.2,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (running.isNotEmpty) ...[
          sectionHeader(t('运行中 (${running.length})', 'Running (${running.length})'), scheme.primary),
          for (var i = 0; i < running.length; i++) ...[
            _AgentGroupRow(
              agent: running[i],
              onTap: widget.onOpenAgent == null ? null : () => widget.onOpenAgent!(running[i]),
            ),
            if (i < running.length - 1)
              Divider(height: 1, indent: 46, endIndent: 12, color: mew.subtleBorder.withValues(alpha: 0.9)),
          ],
        ],
        if (running.isNotEmpty && ended.isNotEmpty)
          Divider(height: 1, indent: 12, endIndent: 12, color: border.withValues(alpha: 0.7)),
        if (ended.isNotEmpty) ...[
          sectionHeader(
            hasAbnormal
                ? t('已完成 / 已结束 (${ended.length})', 'Finished (${ended.length})')
                : t('已完成 (${ended.length})', 'Completed (${ended.length})'),
            scheme.onSurfaceVariant,
          ),
          for (var i = 0; i < ended.length; i++) ...[
            _AgentGroupRow(
              agent: ended[i],
              onTap: widget.onOpenAgent == null ? null : () => widget.onOpenAgent!(ended[i]),
            ),
            if (i < ended.length - 1)
              Divider(height: 1, indent: 46, endIndent: 12, color: mew.subtleBorder.withValues(alpha: 0.9)),
          ],
        ],
        const SizedBox(height: 5),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final deduped = sortWorkAgentsForDisplay(widget.agents);
    if (deduped.isEmpty) return const SizedBox.shrink();

    final running = deduped.where((a) => a.isActive).toList();
    final ended = deduped.where((a) => !a.isActive).toList();
    final anyRunning = running.isNotEmpty;
    final expanded = _isExpanded;
    final keyId = widget.groupId.isNotEmpty ? widget.groupId : deduped.first.agentId;
    final bg = anyRunning
        ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
        : mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.80);
    final border = anyRunning
        ? scheme.primary.withValues(alpha: dark ? 0.34 : 0.24)
        : mew.cardBorder.withValues(alpha: dark ? 0.82 : 0.90);

    if (widget.hideHeader) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CustomPaint(
          foregroundPainter: _BottomRoundedBorderPainter(color: border, radius: 16.0),
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Container(
              key: ValueKey('agent-group-$keyId'),
              width: double.infinity,
              decoration: BoxDecoration(
                color: mew.cardSurface.withValues(alpha: dark ? 0.84 : 0.92),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
              ),
              clipBehavior: Clip.antiAlias,
              child: Material(
                type: MaterialType.transparency,
                child: _buildExpandedList(context, running, ended, border),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        key: ValueKey('agent-group-$keyId'),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(15.25),
          clipBehavior: Clip.antiAlias,
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                InkWell(
                  onTap: _toggle,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(11, 8, 9, 8),
                    child: Row(
                      children: [
                        if (anyRunning)
                          RepaintBoundary(
                            child: SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                            ),
                          )
                        else
                          Icon(Icons.hub_outlined, size: 15, color: scheme.onSurfaceVariant),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            workAgentGroupSummary(deduped),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              fontSize: 12.2,
                              fontWeight: FontWeight.w600,
                              color: anyRunning ? scheme.onSurface : scheme.onSurface.withValues(alpha: 0.88),
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        AnimatedRotation(
                          turns: expanded ? 0.5 : 0,
                          duration: MewMotion.duration(context, MewMotion.fast),
                          curve: MewMotion.decelerate,
                          child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ),
                _maybeAnimatedSize(
                  context,
                  expanded
                      ? Container(
                          decoration: BoxDecoration(
                            color: mew.cardSurface.withValues(alpha: dark ? 0.84 : 0.92),
                            border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                          ),
                          child: _buildExpandedList(context, running, ended, border),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AgentGroupRow extends StatelessWidget {
  const _AgentGroupRow({required this.agent, this.onTap});

  final WorkAgentInfo agent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final (roleLabel, roleIcon, roleColor) = workAgentRoleMeta(agent.role, scheme, mew);
    final (statusLabel, statusColor) = workAgentStatusMeta(agent.status, agent.isActive, scheme, mew);
    final summary = agent.isActive && agent.currentAction.trim().isNotEmpty
        ? agent.currentAction.trim()
        : (agent.taskSummary.trim().isNotEmpty
              ? agent.taskSummary.trim()
              : (agent.prompt.trim().isNotEmpty ? agent.prompt.trim() : roleLabel));

    return InkWell(
      key: ValueKey('agent-group-row-${agent.agentId}'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
        child: Row(
          children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: roleColor.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(roleIcon, size: 14.5, color: roleColor),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (agent.isActive)
                        RepaintBoundary(
                          child: SizedBox(
                            width: 9.5,
                            height: 9.5,
                            child: CircularProgressIndicator(strokeWidth: 1.5, color: statusColor),
                          ),
                        )
                      else
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                        ),
                      const SizedBox(width: 4),
                      Text(
                        statusLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: statusColor,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 1.5),
                  Text(
                    summary.replaceAll(RegExp(r'\s+'), ' '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 11.4,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    t('查看对话', 'View chat'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w600,
                      fontSize: 11.2,
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, size: 16, color: scheme.primary),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Multi-agent-style collapsible card grouping consecutive remote tool, MCP,
/// shell command, exploration, and reasoning entries into one calm disclosure
/// strip.
///
/// Expanding reveals compact nested expandable rows separated by hairline
/// dividers; tapping any row toggles its detailed output, payload, or thought
/// inline via [WorkShellCard], [ExplorationGroupCard], or [WorkReasoningTile].
class WorkActivityGroupCard extends StatefulWidget {
  const WorkActivityGroupCard({
    super.key,
    required this.entries,
    this.groupId = '',
    this.expanded,
    this.onToggleExpanded,
    this.hideHeader = false,
    this.onDownloadFile,
  });

  final List<WorkTimelineEntry> entries;
  final String groupId;
  final bool? expanded;
  final VoidCallback? onToggleExpanded;
  final bool hideHeader;
  final Future<void> Function(String path)? onDownloadFile;

  @override
  State<WorkActivityGroupCard> createState() => _WorkActivityGroupCardState();
}

class _WorkActivityGroupCardState extends State<WorkActivityGroupCard> {
  bool _localExpanded = false;
  final Set<String> _expandedRowIds = <String>{};

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  void _toggle() {
    if (widget.onToggleExpanded != null) {
      widget.onToggleExpanded!();
      return;
    }
    setState(() => _localExpanded = !_localExpanded);
  }

  void _toggleRow(String rowId) {
    setState(() {
      if (!_expandedRowIds.add(rowId)) {
        _expandedRowIds.remove(rowId);
      }
    });
  }

  Widget _buildExpandedList(BuildContext context, List<WorkTimelineEntry> visible) {
    final mew = MewThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < visible.length; i++) ...[
          _buildNestedRow(visible[i]),
          if (i < visible.length - 1)
            Divider(height: 1, indent: 36, endIndent: 12, color: mew.subtleBorder.withValues(alpha: 0.9)),
        ],
      ],
    );
  }

  Widget _buildNestedRow(WorkTimelineEntry entry) {
    final rowId = _activityEntryKey(entry);
    final rowExpanded = _expandedRowIds.contains(rowId);
    return switch (entry) {
      ToolCallEntry(:final call) => WorkShellCard(
        call: call,
        embedded: true,
        expanded: rowExpanded,
        onToggleExpanded: () => _toggleRow(rowId),
        onDownloadFile: widget.onDownloadFile,
      ),
      ExplorationGroupEntry(:final group) => ExplorationGroupCard(
        group: group,
        embedded: true,
        expanded: rowExpanded,
        onToggleExpanded: () => _toggleRow(rowId),
      ),
      ReasoningEntry() => WorkReasoningTile(
        entry: entry,
        embedded: true,
        expanded: rowExpanded,
        onToggleExpanded: () => _toggleRow(rowId),
      ),
      _ => const SizedBox.shrink(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final visible = widget.entries.where(_isVisibleActivityEntry).toList();
    if (visible.isEmpty) return const SizedBox.shrink();

    final anyRunning = visible.any(workActivityEntryIsRunning);
    final errorCount = workActivityErrorCount(visible);
    final durationMs = _activityTotalDurationMs(visible);
    final expanded = _isExpanded;
    final keyId = widget.groupId.isNotEmpty ? widget.groupId : visible.first.id;
    final accent = anyRunning ? scheme.primary : scheme.onSurfaceVariant;
    final bg = anyRunning
        ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
        : mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.80);
    final bodyBg = mew.cardSurface.withValues(alpha: dark ? 0.84 : 0.92);
    final border = anyRunning
        ? scheme.primary.withValues(alpha: dark ? 0.34 : 0.24)
        : mew.cardBorder.withValues(alpha: dark ? 0.82 : 0.90);

    if (widget.hideHeader) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CustomPaint(
          foregroundPainter: _BottomRoundedBorderPainter(color: border, radius: 16.0),
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: Container(
              key: ValueKey('activity-group-$keyId'),
              width: double.infinity,
              decoration: BoxDecoration(
                color: bodyBg,
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
              ),
              clipBehavior: Clip.antiAlias,
              child: Material(type: MaterialType.transparency, child: _buildExpandedList(context, visible)),
            ),
          ),
        ),
      );
    }

    final summaryText = anyRunning
        ? workActivityGroupSummary(visible).replaceFirst(RegExp(r'^(运行中|Running)\s*·\s*'), '')
        : workActivityGroupSummary(visible);

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        key: ValueKey('activity-group-$keyId'),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(15.25),
          clipBehavior: Clip.antiAlias,
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                InkWell(
                  onTap: _toggle,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(11, 8, 9, 8),
                    child: Row(
                      children: [
                        if (anyRunning)
                          RepaintBoundary(
                            child: SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                            ),
                          )
                        else
                          Icon(Icons.handyman_outlined, size: 15, color: accent),
                        const SizedBox(width: 8),
                        if (anyRunning) ...[
                          _MiniStatusChip(label: t('运行中', 'Running'), color: scheme.primary),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  summaryText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelMedium?.copyWith(
                                    fontSize: 12.2,
                                    fontWeight: FontWeight.w600,
                                    color: anyRunning ? scheme.onSurface : scheme.onSurface.withValues(alpha: 0.88),
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                              if (errorCount > 0) ...[
                                const SizedBox(width: 6),
                                MewPillBadge(
                                  key: ValueKey('activity-group-error-badge-$keyId'),
                                  label: t('$errorCount 个错误', '$errorCount error${errorCount == 1 ? '' : 's'}'),
                                  color: scheme.error,
                                  compact: true,
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (durationMs > 0) ...[
                          const SizedBox(width: 6),
                          Text(
                            _formatDuration(durationMs),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontSize: 10.8,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                        const SizedBox(width: 4),
                        AnimatedRotation(
                          turns: expanded ? 0.5 : 0,
                          duration: MewMotion.duration(context, MewMotion.fast),
                          curve: MewMotion.decelerate,
                          child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ),
                _maybeAnimatedSize(
                  context,
                  expanded
                      ? Container(
                          decoration: BoxDecoration(
                            color: bodyBg,
                            border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                          ),
                          child: _buildExpandedList(context, visible),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BottomRoundedBorderPainter extends CustomPainter {
  const _BottomRoundedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 0.75;
    final half = stroke / 2;
    final r = radius.clamp(0.0, math.min(size.width / 2, size.height)).toDouble();
    final arcR = math.max(0.0, r - half);
    final path = Path()
      ..moveTo(half, 0)
      ..lineTo(half, size.height - r)
      ..arcToPoint(Offset(r, size.height - half), radius: Radius.circular(arcR), clockwise: false)
      ..lineTo(size.width - r, size.height - half)
      ..arcToPoint(Offset(size.width - half, size.height - r), radius: Radius.circular(arcR), clockwise: false)
      ..lineTo(size.width - half, 0);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _BottomRoundedBorderPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}

String _activityEntryKey(WorkTimelineEntry entry) => switch (entry) {
  ToolCallEntry(:final call) => 'tool:${call.callId}',
  ExplorationGroupEntry(:final group) => 'explore:${group.id}',
  ReasoningEntry() => 'reason:${entry.id}',
  _ => 'entry:${entry.id}',
};

int _activityTotalDurationMs(List<WorkTimelineEntry> entries) {
  var total = 0;
  for (final entry in entries) {
    switch (entry) {
      case ToolCallEntry(:final call):
        final d = call.durationMs;
        if (d != null && d > 0) {
          total += d;
        } else if (call.completedAtMs != null && call.completedAtMs! >= call.startedAtMs) {
          total += call.completedAtMs! - call.startedAtMs;
        }
      case ExplorationGroupEntry(:final group):
        final d = group.totalDurationMs;
        if (d > 0) total += d;
      case ReasoningEntry(:final durationMs):
        if (durationMs != null && durationMs > 0) total += durationMs;
      default:
        break;
    }
  }
  return total;
}

/// Refined editorial code diff summary card with a sleek collapsed bar while
/// edits are in progress, a tinted completion header with a 5-segment ratio bar,
/// a compact statistics ribbon, smart-truncated file rows (capped at 5 until
/// expanded), optional per-file downloads, and optional checkpoint rollback.
class WorkDiffSummaryCard extends StatefulWidget {
  const WorkDiffSummaryCard({
    super.key,
    required this.entry,
    required this.onReviewDiff,
    this.onRollbackCheckpoint,
    this.onDownloadFile,
    this.isRunning = false,
    this.editCount = 1,
    this.changeCount,
  });

  final DiffSummaryEntry entry;
  final void Function(List<WorkDiffFile> files, String? initialPath) onReviewDiff;
  final ValueChanged<String>? onRollbackCheckpoint;
  final Future<void> Function(String path)? onDownloadFile;
  final bool isRunning;
  final int editCount;
  final int? changeCount;

  @override
  State<WorkDiffSummaryCard> createState() => _WorkDiffSummaryCardState();
}

class _WorkDiffSummaryCardState extends State<WorkDiffSummaryCard> {
  bool _expandedDuringRun = false;
  bool _showAllFiles = false;

  @override
  void didUpdateWidget(WorkDiffSummaryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isRunning && !widget.isRunning) {
      _expandedDuringRun = false;
    }
    if (oldWidget.entry.id != widget.entry.id) {
      _expandedDuringRun = false;
      _showAllFiles = false;
    }
  }

  int get _effectiveChangeCount {
    if (widget.changeCount != null) return widget.changeCount!;
    var total = 0;
    for (final f in widget.entry.files) {
      if (f.hunks.isNotEmpty) {
        total += f.hunks.length;
      } else if (f.additions + f.deletions > 0) {
        total += 1;
      }
    }
    return total;
  }

  int get _maxFileChurn {
    var maxChurn = 0;
    for (final f in widget.entry.files) {
      final churn = f.additions + f.deletions;
      if (churn > maxChurn) maxChurn = churn;
    }
    return maxChurn;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.entry.files.isEmpty) return const SizedBox.shrink();
    final child = widget.isRunning ? _buildRunningBar(context) : _buildCompletedCard(context);
    if (MewMotion.reduceMotion(context)) return child;
    return AnimatedSwitcher(
      duration: MewMotion.standard,
      switchInCurve: MewMotion.decelerate,
      switchOutCurve: MewMotion.exit,
      layoutBuilder: (currentChild, previousChildren) =>
          Stack(alignment: Alignment.topCenter, children: [...previousChildren, ?currentChild]),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SizeTransition(sizeFactor: animation, alignment: Alignment.topCenter, child: child),
      ),
      child: child,
    );
  }

  Widget _buildRunningBar(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final entry = widget.entry;
    final bg = scheme.primary.withValues(alpha: dark ? 0.11 : 0.06);
    final bodyBg = mew.cardSurface.withValues(alpha: dark ? 0.84 : 0.94);
    final border = scheme.primary.withValues(alpha: dark ? 0.34 : 0.24);
    final maxChurn = _maxFileChurn;

    return Padding(
      key: ValueKey('work-diff-running-${entry.id}'),
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border, width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: () => setState(() => _expandedDuringRun = !_expandedDuringRun),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(11, 8, 9, 8),
                  child: Row(
                    children: [
                      RepaintBoundary(
                        child: SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _MiniStatusChip(label: t('修改中', 'Editing'), color: scheme.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                t('项目变更 · ${entry.files.length} 个文件', 'Project changes · ${entry.files.length} files'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontSize: 12.2,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '+${entry.totalAdditions}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 11.2,
                                fontWeight: FontWeight.w700,
                                color: entry.totalAdditions > 0
                                    ? mew.success
                                    : scheme.onSurfaceVariant.withValues(alpha: 0.55),
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '-${entry.totalDeletions}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 11.2,
                                fontWeight: FontWeight.w700,
                                color: entry.totalDeletions > 0
                                    ? scheme.error
                                    : scheme.onSurfaceVariant.withValues(alpha: 0.55),
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      AnimatedRotation(
                        turns: _expandedDuringRun ? 0.5 : 0,
                        duration: MewMotion.duration(context, MewMotion.fast),
                        curve: MewMotion.decelerate,
                        child: Icon(Icons.expand_more_rounded, size: 17, color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              _maybeAnimatedSize(
                context,
                _expandedDuringRun
                    ? Container(
                        decoration: BoxDecoration(
                          color: bodyBg,
                          border: Border(top: BorderSide(color: border.withValues(alpha: 0.65), width: 0.65)),
                        ),
                        child: Material(
                          type: MaterialType.transparency,
                          child: entry.files.isEmpty
                              ? Padding(
                                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                                  child: Text(
                                    t('正在写入变更…', 'Applying edits…'),
                                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                  ),
                                )
                              : Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    for (var i = 0; i < entry.files.length; i++) ...[
                                      _DiffFileRow(
                                        file: entry.files[i],
                                        maxFileChurn: maxChurn,
                                        onTap: () => widget.onReviewDiff(entry.files, entry.files[i].path),
                                        onDownload:
                                            widget.onDownloadFile != null &&
                                                normalizeWorkDiffStatus(entry.files[i].status) != 'D'
                                            ? () => widget.onDownloadFile!(entry.files[i].path)
                                            : null,
                                      ),
                                      if (i < entry.files.length - 1)
                                        Divider(
                                          height: 1,
                                          thickness: 0.6,
                                          indent: 43,
                                          endIndent: 12,
                                          color: mew.subtleBorder.withValues(alpha: dark ? 0.65 : 0.85),
                                        ),
                                    ],
                                  ],
                                ),
                        ),
                      )
                    : const SizedBox(width: double.infinity),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompletedCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final entry = widget.entry;
    final files = entry.files;
    final effectiveChanges = _effectiveChangeCount;
    final maxChurn = _maxFileChurn;
    final hasOverflow = files.length > 5;
    final visibleFiles = _showAllFiles || !hasOverflow ? files : files.take(5).toList();
    final hasCheckpoint =
        entry.checkpointId != null && entry.checkpointId!.isNotEmpty && widget.onRollbackCheckpoint != null;

    var addedCount = 0;
    var modifiedCount = 0;
    var deletedCount = 0;
    var renamedCount = 0;
    for (final f in files) {
      switch (normalizeWorkDiffStatus(f.status)) {
        case 'A':
          addedCount++;
        case 'D':
          deletedCount++;
        case 'R':
          renamedCount++;
        default:
          modifiedCount++;
      }
    }

    final headerStart = Color.alphaBlend(mew.success.withValues(alpha: dark ? 0.11 : 0.068), mew.cardSurface);
    final headerEnd = Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.08 : 0.048), mew.cardSurface);
    final hasBlastRadius = entry.blastRadius != null && _hasVisibleBlastRadius(entry.blastRadius!);

    return Padding(
      key: ValueKey('work-diff-summary-${entry.id}'),
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        decoration: BoxDecoration(
          color: mew.cardSurface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.90 : 0.96), width: 0.85),
          boxShadow: MewShadows.soft(context),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header strip
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: [headerStart, headerEnd],
                  ),
                  border: Border(
                    bottom: BorderSide(color: mew.subtleBorder.withValues(alpha: dark ? 0.85 : 1.0), width: 0.7),
                  ),
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    onTap: () => widget.onReviewDiff(files, files.isEmpty ? null : files.first.path),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(13, 12, 13, 11),
                      child: Row(
                        children: [
                          Container(
                            width: 34,
                            height: 34,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: mew.success.withValues(alpha: dark ? 0.18 : 0.12),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: mew.success.withValues(alpha: dark ? 0.30 : 0.20), width: 0.75),
                            ),
                            child: Icon(Icons.difference_outlined, size: 18, color: mew.success),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 3,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  t('项目变更', 'Project changes'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontSize: 13.8,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.1,
                                    color: scheme.onSurface,
                                  ),
                                ),
                                _MiniStatusChip(label: t('已完成', 'Done'), color: mew.success),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                            decoration: BoxDecoration(
                              color: dark
                                  ? Colors.black.withValues(alpha: 0.22)
                                  : mew.cardSurface.withValues(alpha: 0.88),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: mew.cardBorder.withValues(alpha: dark ? 0.74 : 0.82),
                                width: 0.7,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '+${entry.totalAdditions}',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 11.2,
                                    fontWeight: FontWeight.w800,
                                    color: entry.totalAdditions > 0
                                        ? mew.success
                                        : scheme.onSurfaceVariant.withValues(alpha: 0.50),
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  '-${entry.totalDeletions}',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 11.2,
                                    fontWeight: FontWeight.w800,
                                    color: entry.totalDeletions > 0
                                        ? scheme.error
                                        : scheme.onSurfaceVariant.withValues(alpha: 0.50),
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                                const SizedBox(width: 7),
                                _DiffProportionBar(
                                  additions: entry.totalAdditions,
                                  deletions: entry.totalDeletions,
                                  segments: 5,
                                  pureRatio: true,
                                  segmentWidth: 4.5,
                                  segmentHeight: 6.5,
                                  gap: 1.8,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // Statistics ribbon
              Padding(
                padding: EdgeInsets.fromLTRB(13, 10, 13, files.isEmpty && !hasCheckpoint ? 12 : 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _DiffStatChip(
                          icon: Icons.insert_drive_file_outlined,
                          label: t('${files.length} 个文件', '${files.length} files'),
                          color: scheme.onSurfaceVariant,
                        ),
                        _DiffStatChip(
                          icon: Icons.segment_rounded,
                          label: t('$effectiveChanges 处修改', '$effectiveChanges changes'),
                          color: scheme.onSurfaceVariant,
                        ),
                        if (widget.editCount > 0)
                          _DiffStatChip(
                            icon: Icons.edit_outlined,
                            label: t('${widget.editCount} 次变更', '${widget.editCount} edits'),
                            color: scheme.primary,
                            tinted: true,
                          ),
                        if (addedCount > 0)
                          _DiffStatChip(
                            dotColor: mew.success,
                            label: t('新增 $addedCount', 'Added $addedCount'),
                            color: mew.success,
                            tinted: true,
                          ),
                        if (modifiedCount > 0)
                          _DiffStatChip(
                            dotColor: mew.warning,
                            label: t('修改 $modifiedCount', 'Modified $modifiedCount'),
                            color: mew.warning,
                            tinted: true,
                          ),
                        if (deletedCount > 0)
                          _DiffStatChip(
                            dotColor: scheme.error,
                            label: t('删除 $deletedCount', 'Deleted $deletedCount'),
                            color: scheme.error,
                            tinted: true,
                          ),
                        if (renamedCount > 0)
                          _DiffStatChip(
                            dotColor: scheme.tertiary,
                            label: t('重命名 $renamedCount', 'Renamed $renamedCount'),
                            color: scheme.tertiary,
                            tinted: true,
                          ),
                      ],
                    ),
                    if (hasBlastRadius) ...[
                      const SizedBox(height: 7),
                      BlastRadiusPills(blastRadius: entry.blastRadius!),
                    ],
                  ],
                ),
              ),
              // File rows
              if (files.isNotEmpty) ...[
                Divider(height: 1, thickness: 0.7, color: mew.subtleBorder.withValues(alpha: dark ? 0.90 : 1.0)),
                _maybeAnimatedSize(
                  context,
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < visibleFiles.length; i++) ...[
                        _DiffFileRow(
                          file: visibleFiles[i],
                          maxFileChurn: maxChurn,
                          onTap: () => widget.onReviewDiff(files, visibleFiles[i].path),
                          onDownload:
                              widget.onDownloadFile != null && normalizeWorkDiffStatus(visibleFiles[i].status) != 'D'
                              ? () => widget.onDownloadFile!(visibleFiles[i].path)
                              : null,
                        ),
                        if (i < visibleFiles.length - 1)
                          Divider(
                            height: 1,
                            thickness: 0.6,
                            indent: 43,
                            endIndent: 12,
                            color: mew.subtleBorder.withValues(alpha: dark ? 0.65 : 0.85),
                          ),
                      ],
                    ],
                  ),
                ),
                if (hasOverflow)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: mew.codeSurface.withValues(alpha: dark ? 0.45 : 0.56),
                      border: Border(
                        top: BorderSide(color: mew.subtleBorder.withValues(alpha: dark ? 0.90 : 1.0), width: 0.7),
                      ),
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        key: ValueKey('work-diff-show-all-${entry.id}'),
                        onTap: () => setState(() => _showAllFiles = !_showAllFiles),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9.5),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                _showAllFiles
                                    ? t('收起部分文件', 'Show fewer')
                                    : t('查看全部 (${files.length} 个文件)', 'View all (${files.length} files)'),
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: scheme.primary,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12.0,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                _showAllFiles ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                                size: 17,
                                color: scheme.primary,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
              // Optional checkpoint rollback footer
              if (hasCheckpoint) ...[
                Divider(height: 1, thickness: 0.7, color: mew.subtleBorder.withValues(alpha: dark ? 0.88 : 0.96)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.bookmark_outline_rounded,
                        size: 13.5,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          entry.checkpointId!.length > 8 ? entry.checkpointId!.substring(0, 8) : entry.checkpointId!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            fontFamilyFallback: const ['Menlo', 'Courier'],
                            fontSize: 10.4,
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                          ),
                        ),
                      ),
                      const Spacer(),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          foregroundColor: scheme.onSurfaceVariant,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          textStyle: theme.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w600, fontSize: 11.4),
                        ),
                        onPressed: () => widget.onRollbackCheckpoint!(entry.checkpointId!),
                        icon: const Icon(Icons.history_rounded, size: 15),
                        label: Text(t('回滚到此检查点', 'Rollback checkpoint')),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _DiffFileRow extends StatelessWidget {
  const _DiffFileRow({required this.file, required this.maxFileChurn, required this.onTap, this.onDownload});

  final WorkDiffFile file;
  final int maxFileChurn;
  final VoidCallback onTap;
  final Future<void> Function()? onDownload;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final (dirPrefix, baseName) = _splitDiffPath(file.path);
    final isDeleted = normalizeWorkDiffStatus(file.status) == 'D';
    final isBinaryNoDelta = file.binary && file.additions == 0 && file.deletions == 0;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 8.5, onDownload != null ? 6 : 12, 8.5),
        child: Row(
          children: [
            _StatusBadge(status: file.status, size: 22),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    baseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                      fontSize: 12.0,
                      fontWeight: FontWeight.w700,
                      height: 1.25,
                      color: isDeleted ? scheme.onSurface.withValues(alpha: 0.72) : scheme.onSurface,
                    ),
                  ),
                  if (dirPrefix.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(
                      _compactDirPrefix(dirPrefix),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['Menlo', 'Courier'],
                        fontSize: 10.3,
                        height: 1.2,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.80),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isBinaryNoDelta)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      'BIN',
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: 9.8,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.3,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else ...[
                  _DiffProportionBar(
                    additions: file.additions,
                    deletions: file.deletions,
                    segments: 4,
                    maxTotal: maxFileChurn,
                    segmentWidth: 4.0,
                    segmentHeight: 6.0,
                    gap: 1.5,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '+${file.additions}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 10.9,
                      fontWeight: FontWeight.w700,
                      color: file.additions > 0 ? mew.success : scheme.onSurfaceVariant.withValues(alpha: 0.42),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '-${file.deletions}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 10.9,
                      fontWeight: FontWeight.w700,
                      color: file.deletions > 0 ? scheme.error : scheme.onSurfaceVariant.withValues(alpha: 0.42),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                if (onDownload != null) ...[
                  const SizedBox(width: 2),
                  _AsyncDownloadIconButton(
                    tooltip: t('下载 ${file.path}', 'Download ${file.path}'),
                    onDownload: onDownload!,
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DiffProportionBar extends StatelessWidget {
  const _DiffProportionBar({
    required this.additions,
    required this.deletions,
    required this.segments,
    this.pureRatio = false,
    this.maxTotal = 0,
    this.segmentWidth = 4.5,
    this.segmentHeight = 6.0,
    this.gap = 1.6,
  });

  final int additions;
  final int deletions;
  final int segments;
  final bool pureRatio;
  final int maxTotal;
  final double segmentWidth;
  final double segmentHeight;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final neutralColor = scheme.onSurfaceVariant.withValues(alpha: dark ? 0.24 : 0.16);
    final total = additions + deletions;

    var addCount = 0;
    var delCount = 0;

    if (total > 0 && segments > 0) {
      if (pureRatio) {
        if (deletions == 0) {
          addCount = segments;
        } else if (additions == 0) {
          delCount = segments;
        } else if (additions == deletions && segments.isOdd) {
          addCount = segments ~/ 2;
          delCount = segments ~/ 2;
        } else {
          addCount = ((additions / total) * segments).round().clamp(1, segments - 1);
          delCount = segments - addCount;
        }
      } else {
        final denom = maxTotal > 0 ? maxTotal : total;
        var filled = ((total / denom) * segments).ceil().clamp(1, segments);
        if (additions > 0 && deletions > 0 && filled < 2 && segments >= 2) {
          filled = 2;
        }
        if (deletions == 0) {
          addCount = filled;
        } else if (additions == 0) {
          delCount = filled;
        } else {
          addCount = ((additions / total) * filled).round().clamp(1, filled - 1);
          delCount = filled - addCount;
        }
      }
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < segments; i++) ...[
          Container(
            width: segmentWidth,
            height: segmentHeight,
            decoration: BoxDecoration(
              color: i < addCount ? mew.success : (i < addCount + delCount ? scheme.error : neutralColor),
              borderRadius: BorderRadius.circular(1.6),
            ),
          ),
          if (i < segments - 1) SizedBox(width: gap),
        ],
      ],
    );
  }
}

class _DiffStatChip extends StatelessWidget {
  const _DiffStatChip({required this.label, required this.color, this.icon, this.dotColor, this.tinted = false});

  final String label;
  final Color color;
  final IconData? icon;
  final Color? dotColor;
  final bool tinted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final bg = tinted
        ? color.withValues(alpha: dark ? 0.16 : 0.09)
        : mew.codeSurface.withValues(alpha: dark ? 0.65 : 0.85);
    final borderColor = tinted
        ? color.withValues(alpha: dark ? 0.28 : 0.18)
        : mew.cardBorder.withValues(alpha: dark ? 0.68 : 0.78);
    final fg = tinted ? color : scheme.onSurface.withValues(alpha: 0.82);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 3.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor, width: 0.65),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: 5.5,
              height: 5.5,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 4.5),
          ] else if (icon != null) ...[
            Icon(icon, size: 12, color: tinted ? color : scheme.onSurfaceVariant),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 10.8,
              fontWeight: FontWeight.w600,
              color: fg,
              height: 1.15,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

(String dir, String base) _splitDiffPath(String rawPath) {
  final normalized = rawPath.replaceAll('\\', '/').trim();
  if (normalized.isEmpty) return ('', rawPath);
  final trimmed = normalized.endsWith('/') && normalized.length > 1
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
  final slash = trimmed.lastIndexOf('/');
  if (slash < 0) return ('', trimmed);
  return (trimmed.substring(0, slash + 1), trimmed.substring(slash + 1));
}

String _compactDirPrefix(String dir) {
  if (dir.length <= 36) return dir;
  final parts = dir.split('/').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 3) return dir;
  return '${parts.first}/…/${parts[parts.length - 2]}/${parts.last}/';
}

bool _hasVisibleBlastRadius(WorkBlastRadius br) {
  final ts = br.testStatus.trim().toLowerCase();
  return br.touchesSensitivePaths ||
      br.addsDependencies ||
      br.publicSymbolsChanged > 0 ||
      (ts.isNotEmpty && ts != 'unknown');
}

/// Deliverable artifact card (reports, plans, patches, generated files) with
/// optional remote/inline download button on both the card and viewer sheet.
class WorkArtifactCard extends StatelessWidget {
  const WorkArtifactCard({super.key, required this.artifact, this.onDownload});

  final WorkArtifact artifact;
  final Future<void> Function(WorkArtifact artifact)? onDownload;

  bool get _canDownload => onDownload != null && (artifact.inlinePreview.isNotEmpty || artifact.url.trim().isNotEmpty);

  void _openViewer(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.78,
        maxChildSize: 0.96,
        minChildSize: 0.4,
        builder: (ctx, scroll) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      artifact.title,
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (_canDownload)
                    _AsyncDownloadIconButton(
                      tooltip: t('下载产物', 'Download artifact'),
                      iconSize: 19,
                      size: 36,
                      onDownload: () => onDownload!(artifact),
                    ),
                  if (artifact.inlinePreview.isNotEmpty)
                    IconButton(
                      tooltip: t('复制', 'Copy'),
                      onPressed: () => unawaited(copyText(ctx, artifact.inlinePreview)),
                      icon: const Icon(Icons.copy_rounded, size: 19),
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.all(16),
                child: artifact.kind == 'markdown' || artifact.mime.contains('markdown')
                    ? MarkdownView(data: artifact.inlinePreview, selectable: true, codeWrap: true)
                    : CodeBlock(code: artifact.inlinePreview, wrap: true, lineNumbers: true),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        key: ValueKey('work-artifact-${artifact.artifactId}'),
        color: mew.cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.9), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: artifact.inlinePreview.isNotEmpty ? () => _openViewer(context) : null,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    IconBadge(Icons.inventory_rounded, size: 32, iconSize: 17, color: scheme.tertiary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            artifact.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          Text(
                            [artifact.kind, if (artifact.size > 0) formatBytes(artifact.size)].join(' · '),
                            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    if (_canDownload) ...[
                      _AsyncDownloadIconButton(
                        tooltip: t('下载产物', 'Download artifact'),
                        iconSize: 17,
                        size: 32,
                        onDownload: () => onDownload!(artifact),
                      ),
                      const SizedBox(width: 2),
                    ],
                    if (artifact.inlinePreview.isNotEmpty)
                      Icon(Icons.open_in_full_rounded, size: 16.5, color: scheme.onSurfaceVariant),
                  ],
                ),
                if (artifact.inlinePreview.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: mew.codeSurface,
                      borderRadius: MewRadius.rXs,
                      border: Border.all(color: mew.subtleBorder, width: 0.6),
                    ),
                    child: Text(
                      artifact.inlinePreview,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Single-port ephemeral reverse-proxy preview card.
class WorkPreviewPortCard extends StatelessWidget {
  const WorkPreviewPortCard({super.key, required this.preview});

  final WorkPreviewPort preview;

  Future<void> _openPreview(BuildContext context) async {
    final uri = Uri.tryParse(preview.previewUrl);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (context.mounted) {
        toast(context, t('无法打开预览链接，已复制到剪贴板', 'Could not open URL; copied to clipboard'));
        await copyText(context, preview.previewUrl);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final activeColor = preview.open ? mew.success : scheme.outline;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        key: ValueKey('work-preview-port-${preview.previewId}'),
        padding: const EdgeInsets.fromLTRB(14, 11, 12, 11),
        decoration: BoxDecoration(
          color: mew.cardSurface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: preview.open ? mew.success.withValues(alpha: 0.36) : mew.cardBorder.withValues(alpha: 0.9),
            width: 0.8,
          ),
        ),
        child: Row(
          children: [
            IconBadge(Icons.language_rounded, size: 34, iconSize: 18, color: activeColor),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          preview.label.isNotEmpty
                              ? preview.label
                              : t('实时预览 :${preview.port}', 'Live preview :${preview.port}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: 6),
                      MewPillBadge(
                        label: preview.open ? ':${preview.port}' : t('已关闭', 'Closed'),
                        color: activeColor,
                        dot: preview.open,
                        compact: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    preview.previewUrl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: t('复制链接', 'Copy URL'),
              visualDensity: VisualDensity.compact,
              iconSize: 17,
              onPressed: () => unawaited(copyText(context, preview.previewUrl)),
              icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
            ),
            FilledButton.tonal(
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: preview.open ? () => unawaited(_openPreview(context)) : null,
              child: Text(t('打开', 'Open')),
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact system/error notice banner in the timeline.
class WorkSystemNoticeCard extends StatelessWidget {
  const WorkSystemNoticeCard({super.key, required this.entry});

  final SystemNoticeEntry entry;

  @override
  Widget build(BuildContext context) {
    final message = entry.message.trim();
    if (message.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final severity = entry.severity.toLowerCase();
    final isRetrying = entry.code == 'codex_retrying';
    final (icon, color, badgeLabel) = isRetrying
        ? (Icons.refresh_rounded, mew.warning, t('正在重试', 'Retrying'))
        : switch (severity) {
            'error' || 'fatal' => (Icons.error_outline_rounded, scheme.error, t('错误', 'Error')),
            'warning' => (Icons.warning_amber_rounded, mew.warning, t('提示', 'Warning')),
            _ => (Icons.info_outline_rounded, scheme.primary, null),
          };

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withValues(alpha: 0.28), width: 0.75),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 15.5, color: color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (badgeLabel != null) ...[
                    MewPillBadge(label: badgeLabel, color: color, compact: true),
                    const SizedBox(height: 5),
                  ],
                  SelectableText(
                    message,
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface, height: 1.4),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status, this.size = 22});

  final String status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final s = normalizeWorkDiffStatus(status);
    final color = switch (s) {
      'A' => mew.success,
      'D' => scheme.error,
      'R' => scheme.tertiary,
      _ => mew.warning,
    };
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: dark ? 0.19 : 0.12),
        borderRadius: BorderRadius.circular(6.5),
        border: Border.all(color: color.withValues(alpha: dark ? 0.30 : 0.20), width: 0.65),
      ),
      child: Text(
        s.isEmpty ? 'M' : s.substring(0, 1),
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: color, height: 1.0),
      ),
    );
  }
}

/// Compact single-agent milestone card retained for standalone compatibility.
class WorkAgentActivityCard extends StatelessWidget {
  const WorkAgentActivityCard({super.key, required this.entry, this.onTap});

  final AgentActivityEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final agent = entry.agent;
    final (roleLabel, roleIcon, roleColor) = workAgentRoleMeta(agent.role, scheme, mew);
    final eventType = entry.eventType.trim().toLowerCase();
    final (statusLabel, statusColor) = switch (eventType) {
      'agent.spawned' => (t('已派发', 'Spawned'), scheme.primary),
      'agent.completed' => (t('已完成', 'Completed'), mew.success),
      'agent.failed' => (t('已失败', 'Failed'), scheme.error),
      'agent.cancelled' || 'agent.canceled' => (t('已取消', 'Cancelled'), mew.warning),
      _ when agent.isActive => (t('运行中', 'Running'), scheme.primary),
      _ => (t('已更新', 'Updated'), mew.warning),
    };
    final bodyText = entry.message.trim().isNotEmpty ? entry.message.trim() : agent.taskSummary.trim();

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Material(
        key: ValueKey('agent-activity-${entry.id}'),
        color: mew.cardSurface.withValues(alpha: theme.brightness == Brightness.dark ? 0.76 : 0.85),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.88), width: 0.75),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(11, 8, 9, 8),
            child: Row(
              children: [
                if (agent.isActive)
                  RepaintBoundary(
                    child: SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(strokeWidth: 1.8, color: statusColor),
                    ),
                  )
                else
                  Icon(roleIcon, size: 15, color: roleColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    [
                      agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel,
                      statusLabel,
                      if (bodyText.isNotEmpty) bodyText.replaceAll(RegExp(r'\s+'), ' '),
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontSize: 12.2,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface.withValues(alpha: 0.88),
                    ),
                  ),
                ),
                if (onTap != null) ...[
                  const SizedBox(width: 4),
                  Icon(Icons.chevron_right_rounded, size: 17, color: scheme.onSurfaceVariant),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AsyncDownloadIconButton extends StatefulWidget {
  const _AsyncDownloadIconButton({
    required this.tooltip,
    required this.onDownload,
    this.iconSize = 15.5,
    this.size = 28,
  });

  final String tooltip;
  final Future<void> Function() onDownload;
  final double iconSize;
  final double size;

  @override
  State<_AsyncDownloadIconButton> createState() => _AsyncDownloadIconButtonState();
}

class _AsyncDownloadIconButtonState extends State<_AsyncDownloadIconButton> {
  bool _busy = false;

  Future<void> _run() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onDownload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: widget.tooltip,
      visualDensity: VisualDensity.compact,
      constraints: BoxConstraints.tightFor(width: widget.size, height: widget.size),
      padding: EdgeInsets.zero,
      iconSize: widget.iconSize,
      onPressed: _busy ? null : () => unawaited(_run()),
      icon: _busy
          ? RepaintBoundary(
              child: SizedBox(
                width: widget.iconSize - 2,
                height: widget.iconSize - 2,
                child: CircularProgressIndicator(strokeWidth: 1.7, color: scheme.primary),
              ),
            )
          : Icon(Icons.download_rounded, color: scheme.primary),
    );
  }
}

class _MiniStatusChip extends StatelessWidget {
  const _MiniStatusChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: dark ? 0.20 : 0.11),
        borderRadius: MewRadius.rPill,
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: color, fontSize: 10.2, fontWeight: FontWeight.w700, height: 1.2),
      ),
    );
  }
}

Widget _maybeAnimatedSize(BuildContext context, Widget child) {
  if (MewMotion.reduceMotion(context)) return child;
  return AnimatedSize(
    duration: MewMotion.standard,
    curve: MewMotion.decelerate,
    alignment: Alignment.topCenter,
    child: child,
  );
}

String? _effortBadgeLabel(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return switch (trimmed.toLowerCase()) {
    'none' || 'off' || 'disabled' => 'None',
    'minimal' || 'min' => 'Minimal',
    'low' => WorkReasoningEffort.low.label,
    'medium' || 'med' => WorkReasoningEffort.medium.label,
    'high' => WorkReasoningEffort.high.label,
    'xhigh' || 'x_high' || 'x-high' || 'very_high' || 'very-high' => WorkReasoningEffort.xhigh.label,
    'max' => WorkReasoningEffort.max.label,
    'persistent' || 'persist' => WorkReasoningEffort.persistent.label,
    'ultra' => WorkReasoningEffort.ultra.label,
    _ => trimmed,
  };
}

String _formatDuration(int ms) {
  if (ms < 1000) return '${ms}ms';
  return '${(ms / 1000).toStringAsFixed(1)}s';
}

/// Calm inline Antigravity-style status indicator shown directly beneath the
/// active turn while the session is running.
class WorkLiveStatusIndicator extends StatefulWidget {
  const WorkLiveStatusIndicator({
    super.key,
    required this.sessionState,
    required this.entries,
    required this.agents,
    this.startedAt,
  });

  final WorkSessionState sessionState;
  final List<WorkTimelineEntry> entries;
  final List<WorkAgentInfo> agents;
  final DateTime? startedAt;

  @override
  State<WorkLiveStatusIndicator> createState() => _WorkLiveStatusIndicatorState();
}

class _WorkLiveStatusIndicatorState extends State<WorkLiveStatusIndicator> with SingleTickerProviderStateMixin {
  static const Duration _linuxCycle = Duration(milliseconds: 1800);
  static const Duration _linuxTick = Duration(milliseconds: 150);

  AnimationController? _controller;
  Timer? _linuxTimer;
  final ValueNotifier<double> _linuxPhase = ValueNotifier<double>(0.0);

  void _syncTicker(bool animate) {
    if (!animate) {
      _controller?.stop();
      _linuxTimer?.cancel();
      _linuxTimer = null;
      return;
    }
    if (MewPerf.isLinux) {
      _controller?.stop();
      _linuxTimer ??= Timer.periodic(_linuxTick, (_) {
        if (!mounted) return;
        _linuxPhase.value = (_linuxPhase.value + _linuxTick.inMilliseconds / _linuxCycle.inMilliseconds) % 1.0;
      });
      return;
    }
    _linuxTimer?.cancel();
    _linuxTimer = null;
    _controller ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
    if (!_controller!.isAnimating) _controller!.repeat();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker(!MewMotion.reduceMotion(context));
  }

  @override
  void dispose() {
    _linuxTimer?.cancel();
    _linuxPhase.dispose();
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final reduce = MewMotion.reduceMotion(context);
    final (label, isWarning) = _deriveLiveStatus(
      sessionState: widget.sessionState,
      entries: widget.entries,
      agents: widget.agents,
    );
    final accent = isWarning ? mew.warning : scheme.onSurfaceVariant;
    final dotColor = isWarning ? mew.warning : scheme.primary;
    final controller = _controller;

    Widget buildGrid(double phaseValue, {required bool animated}) {
      const staticOpacities = [0.85, 0.55, 0.35];
      Widget dot(int row, int col) {
        final double opacity;
        if (!animated) {
          opacity = staticOpacities[row + col];
        } else {
          final phase = (phaseValue - (row + col) * 0.18) % 1.0;
          final wave = 0.5 - 0.5 * math.cos(phase * math.pi * 2);
          opacity = 0.25 + 0.70 * wave;
        }
        return Container(
          width: 3.2,
          height: 3.2,
          decoration: BoxDecoration(
            color: dotColor.withValues(alpha: opacity),
            shape: BoxShape.circle,
          ),
        );
      }

      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(mainAxisSize: MainAxisSize.min, children: [dot(0, 0), const SizedBox(width: 2.2), dot(0, 1)]),
          const SizedBox(height: 2.2),
          Row(mainAxisSize: MainAxisSize.min, children: [dot(1, 0), const SizedBox(width: 2.2), dot(1, 1)]),
        ],
      );
    }

    final Widget indicatorDots;
    if (reduce) {
      indicatorDots = buildGrid(0, animated: false);
    } else if (MewPerf.isLinux) {
      indicatorDots = ValueListenableBuilder<double>(
        valueListenable: _linuxPhase,
        builder: (_, phase, _) => buildGrid(phase, animated: true),
      );
    } else if (controller == null) {
      indicatorDots = buildGrid(0, animated: false);
    } else {
      indicatorDots = AnimatedBuilder(
        animation: controller,
        builder: (_, _) => buildGrid(controller.value, animated: true),
      );
    }

    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
        child: Row(
          children: [
            RepaintBoundary(child: indicatorDots),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontSize: 13.0,
                  fontWeight: FontWeight.w500,
                  color: accent,
                  height: 1.3,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

(String label, bool isWarning) _deriveLiveStatus({
  required WorkSessionState sessionState,
  required List<WorkTimelineEntry> entries,
  required List<WorkAgentInfo> agents,
}) {
  if (sessionState == WorkSessionState.waitingApproval) {
    return (t('等待审批确认…', 'Waiting for approval…'), true);
  }
  if (sessionState == WorkSessionState.waitingInput) {
    return (t('等待你的回答…', 'Waiting for your answer…'), true);
  }

  final activeAgents = sortWorkAgentsForDisplay(agents).where((a) => a.isActive).toList();
  if (activeAgents.isNotEmpty) {
    final agent = activeAgents.first;
    final action = agent.currentAction.replaceAll(RegExp(r'\s+'), ' ').trim();
    final name = agent.name.trim().isNotEmpty ? agent.name.trim() : agent.role.trim();
    final detail = action.isNotEmpty ? action : (name.isNotEmpty ? name : t('协作中', 'working'));
    return (t('子智能体协作中 · $detail', 'Subagent working · $detail'), false);
  }

  var turnStart = 0;
  for (var i = entries.length - 1; i >= 0; i--) {
    if (entries[i] is UserPromptEntry) {
      turnStart = i + 1;
      break;
    }
  }

  for (var i = entries.length - 1; i >= turnStart; i--) {
    final entry = entries[i];
    switch (entry) {
      case ExplorationGroupEntry(:final group) when group.isRunning:
        return (t('正在检索代码…', 'Exploring codebase…'), false);
      case ToolCallEntry(:final call) when call.isRunning:
        final rawTitle = call.title.replaceAll(RegExp(r'\s+'), ' ').trim();
        final toolTitle = rawTitle.isNotEmpty ? rawTitle : workToolKindLabel(call.kind);
        return (t('正在执行 · $toolTitle', 'Running · $toolTitle'), false);
      case ReasoningEntry() when !entry.completed:
        final preview = _extractReasoningPreview(entry.text);
        return (preview ?? t('思考中…', 'Thinking…'), false);
      case AssistantMessageEntry() when !entry.completed:
        return (entry.text.trim().isEmpty ? t('思考中…', 'Thinking…') : t('正在生成回复…', 'Generating response…'), false);
      default:
        break;
    }
  }

  return (t('思考中…', 'Thinking…'), false);
}

String? _extractReasoningPreview(String raw) {
  final lines = raw.split(RegExp(r'\r?\n'));
  for (var i = lines.length - 1; i >= 0; i--) {
    var line = lines[i].trim();
    if (line.isEmpty) continue;
    line = line
        .replaceFirst(RegExp(r'^(?:#{1,6}\s+|>\s*|[-*+]\s+)'), '')
        .replaceAll('**', '')
        .replaceAll('__', '')
        .replaceAll('`', '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (line.isNotEmpty) return line;
  }
  return null;
}
