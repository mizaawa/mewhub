import 'dart:convert';

import '../core/util.dart';
import 'work_models.dart';

/// Deterministic projection of a remote work session's event ledger.
class WorkReducedState {
  const WorkReducedState({
    this.entries = const [],
    this.planSteps = const [],
    this.pendingApprovals = const [],
    this.allApprovals = const [],
    this.diffs = const [],
    this.previewPorts = const [],
    this.artifacts = const [],
    this.checkpoints = const [],
    this.agents = const [],
    this.agentLogsById = const {},
    this.activeAgentCount = 0,
    this.totalFilesChanged = 0,
    this.totalAdditions = 0,
    this.totalDeletions = 0,
    this.activeReasoningEffort = '',
    this.sessionState = WorkSessionState.idle,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCachedTokens = 0,
    this.estimatedUsd = 0,
    this.lastSeq = 0,
    this.terminalOutput = '',
  });

  final List<WorkTimelineEntry> entries;
  final List<WorkPlanStep> planSteps;
  final List<WorkApprovalRequest> pendingApprovals;
  final List<WorkApprovalRequest> allApprovals;
  final List<WorkDiffFile> diffs;
  final List<WorkPreviewPort> previewPorts;
  final List<WorkArtifact> artifacts;
  final List<WorkCheckpoint> checkpoints;
  final List<WorkAgentInfo> agents;
  final Map<String, List<WorkAgentLogStep>> agentLogsById;
  final int activeAgentCount;
  final int totalFilesChanged;
  final int totalAdditions;
  final int totalDeletions;
  final String activeReasoningEffort;
  final WorkSessionState sessionState;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCachedTokens;
  final double estimatedUsd;
  final int lastSeq;
  final String terminalOutput;

  List<WorkPreviewPort> get openPreviewPorts => previewPorts.where((p) => p.open).toList();
}

/// Pure, deterministic reducer turning an ordered or unordered list of
/// [WorkEvent]s into a [WorkReducedState] suitable for direct UI rendering.
abstract final class WorkEventReducer {
  static const Set<String> _kStreamingDeltaTypes = {
    'message.delta',
    'reasoning.delta',
    'thinking.delta',
    'tool.output_delta',
    'tool.delta',
    'agent.output',
  };

  static final RegExp _wsNormalize = RegExp(r'\s+');

  /// Returns true when [type] is a pure streaming delta event that updates
  /// existing timeline/agent content without altering session control state.
  static bool isStreamingDeltaEvent(String type) => _kStreamingDeltaTypes.contains(type);

  static WorkReducedState reduce(List<WorkEvent> events, {List<WorkOutboxItem> pendingOutbox = const []}) {
    if (events.isEmpty && pendingOutbox.isEmpty) {
      return const WorkReducedState();
    }
    final acc = WorkEventReducerAccumulator();
    acc.resetAndReduce(events);
    return acc.build(pendingOutbox: pendingOutbox);
  }

  /// Incrementally applies a monotonic batch of pure streaming delta events
  /// onto [prev] without re-reducing historical events.
  ///
  /// Falls back to full [reduce] using [fallbackEvents] (when provided) on
  /// `session.snapshot_reset`, out-of-order `seq <= prev.lastSeq`, non-delta
  /// transitions, or retrying-notice clearing. For lossless O(1) incremental
  /// reduction across all event types, cache a [WorkEventReducerAccumulator].
  static WorkReducedState reduceIncremental(
    WorkReducedState prev,
    List<WorkEvent> newEvents, {
    List<WorkOutboxItem> pendingOutbox = const [],
    List<WorkEvent>? fallbackEvents,
  }) {
    if (newEvents.isEmpty) {
      if (fallbackEvents != null) {
        final hasOutboxEntries = prev.entries.any((e) => e.id.startsWith('outbox:'));
        if (pendingOutbox.isEmpty && !hasOutboxEntries) {
          return prev;
        }
        return reduce(fallbackEvents, pendingOutbox: pendingOutbox);
      }
      return prev;
    }

    var expectedSeq = prev.lastSeq;
    var hasBase = prev.lastSeq > 0 || prev.entries.isNotEmpty;
    var sawSnapshotReset = false;
    var canApplyIncrementally = true;
    for (final ev in newEvents) {
      if (ev.type == 'session.snapshot_reset') {
        sawSnapshotReset = true;
        canApplyIncrementally = false;
        break;
      }
      if ((hasBase && ev.seq <= expectedSeq) || !isStreamingDeltaEvent(ev.type)) {
        canApplyIncrementally = false;
        break;
      }
      expectedSeq = ev.seq;
      hasBase = true;
    }

    if (!canApplyIncrementally) {
      if (fallbackEvents != null) {
        return reduce(fallbackEvents, pendingOutbox: pendingOutbox);
      }
      if (sawSnapshotReset) {
        return reduce(newEvents, pendingOutbox: pendingOutbox);
      }
      return prev;
    }

    final entries = <WorkTimelineEntry>[
      for (final e in prev.entries)
        if (!e.id.startsWith('outbox:')) e,
    ];
    final seenClientMsgIds = <String>{
      for (final e in entries)
        if (e is UserPromptEntry && e.clientMsgId != null && e.clientMsgId!.isNotEmpty) e.clientMsgId!,
    };

    List<WorkAgentInfo>? agentsList;
    Map<String, WorkAgentInfo>? agentsById;
    Map<String, List<WorkAgentLogStep>>? agentLogsById;
    var lastSeq = prev.lastSeq;

    for (final ev in newEvents) {
      if (ev.seq > lastSeq) lastSeq = ev.seq;
      final p = ev.payload;

      switch (ev.type) {
        case 'reasoning.delta':
        case 'thinking.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
          final delta = asStr(p['delta'] ?? p['text']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : prev.activeReasoningEffort;
          final targetId = 'reasoning:$key';
          var idx = -1;
          for (var i = entries.length - 1; i >= 0; i--) {
            final e = entries[i];
            if (e is ReasoningEntry && e.id == targetId) {
              idx = i;
              break;
            }
          }
          if (idx >= 0) {
            final existing = entries[idx] as ReasoningEntry;
            entries[idx] = ReasoningEntry(
              id: existing.id,
              turnId: existing.turnId,
              seq: ev.seq,
              tsMs: existing.tsMs,
              itemId: existing.itemId,
              text: '${existing.text}$delta',
              completed: existing.completed,
              durationMs: existing.durationMs,
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : existing.reasoningEffort,
            );
          } else {
            entries.add(
              ReasoningEntry(
                id: targetId,
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: delta,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'message.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
          final delta = asStr(p['delta'] ?? p['text']);
          if (delta.isNotEmpty) {
            final hasRetrying = entries.any((e) => e is SystemNoticeEntry && e.code == 'codex_retrying');
            if (hasRetrying) {
              if (fallbackEvents != null) {
                return reduce(fallbackEvents, pendingOutbox: pendingOutbox);
              }
              _clearRetryingInList(entries, ev.turnId);
            }
          }
          final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : prev.activeReasoningEffort;
          final targetId = 'msg:$key';
          var idx = -1;
          for (var i = entries.length - 1; i >= 0; i--) {
            final e = entries[i];
            if (e is AssistantMessageEntry && e.id == targetId) {
              idx = i;
              break;
            }
          }
          if (idx >= 0) {
            final existing = entries[idx] as AssistantMessageEntry;
            entries[idx] = AssistantMessageEntry(
              id: existing.id,
              turnId: existing.turnId,
              seq: ev.seq,
              tsMs: existing.tsMs,
              itemId: existing.itemId,
              text: '${existing.text}$delta',
              completed: existing.completed,
              modelId: modelId ?? existing.modelId,
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : existing.reasoningEffort,
            );
          } else {
            entries.add(
              AssistantMessageEntry(
                id: targetId,
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: delta,
                modelId: modelId,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'tool.output_delta':
        case 'tool.delta':
          final callId = _extractCallId(ev);
          final chunk = asStr(p['chunk'] ?? p['delta'] ?? p['text']);
          final stream = asStr(p['stream'], 'stdout');
          final truncated = asBool(p['truncated']);
          _applyToolDeltaInList(entries, callId, chunk, stream, truncated);

        case 'agent.output':
          agentsById ??= {for (final a in prev.agents) a.agentId: a};
          agentLogsById ??= Map<String, List<WorkAgentLogStep>>.of(prev.agentLogsById);
          final merged = _mergeAgentEvent(ev, agentsById, activeReasoningEffort: prev.activeReasoningEffort);
          agentsById[merged.agent.agentId] = merged.agent;
          final existingLogs = agentLogsById[merged.agent.agentId];
          agentLogsById[merged.agent.agentId] = List<WorkAgentLogStep>.unmodifiable([...?existingLogs, merged.logStep]);
          agentsList = null;
      }
    }

    _overlayPendingOutbox(entries, pendingOutbox, seenClientMsgIds, lastSeq);

    final nextAgents = agentsById == null
        ? prev.agents
        : (agentsList ??= (agentsById.values.toList()..sort(_compareAgents)));
    final nextActiveAgentCount = agentsById == null
        ? prev.activeAgentCount
        : nextAgents.where((a) => a.isActive).length;

    return WorkReducedState(
      entries: entries,
      planSteps: prev.planSteps,
      pendingApprovals: prev.pendingApprovals,
      allApprovals: prev.allApprovals,
      diffs: prev.diffs,
      previewPorts: prev.previewPorts,
      artifacts: prev.artifacts,
      checkpoints: prev.checkpoints,
      agents: nextAgents,
      agentLogsById: agentLogsById ?? prev.agentLogsById,
      activeAgentCount: nextActiveAgentCount,
      totalFilesChanged: prev.totalFilesChanged,
      totalAdditions: prev.totalAdditions,
      totalDeletions: prev.totalDeletions,
      activeReasoningEffort: prev.activeReasoningEffort,
      sessionState: prev.sessionState,
      totalInputTokens: prev.totalInputTokens,
      totalOutputTokens: prev.totalOutputTokens,
      totalCachedTokens: prev.totalCachedTokens,
      estimatedUsd: prev.estimatedUsd,
      lastSeq: lastSeq,
      terminalOutput: prev.terminalOutput,
    );
  }

  static void _clearRetryingInList(List<WorkTimelineEntry> entries, String? turnId) {
    final key = turnId?.trim() ?? '';
    if (key.isNotEmpty) {
      for (var i = entries.length - 1; i >= 0; i--) {
        final e = entries[i];
        if (e is SystemNoticeEntry && e.code == 'codex_retrying' && (e.turnId?.trim() ?? '') == key) {
          entries.removeAt(i);
          return;
        }
      }
      return;
    }
    for (var i = entries.length - 1; i >= 0; i--) {
      final e = entries[i];
      if (e is SystemNoticeEntry && e.code == 'codex_retrying' && (e.turnId?.trim() ?? '').isEmpty) {
        entries.removeAt(i);
        return;
      }
    }
    for (var i = entries.length - 1; i >= 0; i--) {
      final e = entries[i];
      if (e is SystemNoticeEntry && e.code == 'codex_retrying') {
        entries.removeAt(i);
        return;
      }
    }
  }

  static void _applyToolDeltaInList(
    List<WorkTimelineEntry> entries,
    String callId,
    String chunk,
    String stream,
    bool truncated,
  ) {
    for (var i = entries.length - 1; i >= 0; i--) {
      final current = entries[i];
      if (current is ToolCallEntry && current.call.callId == callId) {
        final existing = current.call;
        final updated = stream == 'stderr'
            ? existing.copyWith(stderr: '${existing.stderr}$chunk', truncated: existing.truncated || truncated)
            : existing.copyWith(output: '${existing.output}$chunk', truncated: existing.truncated || truncated);
        entries[i] = ToolCallEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          call: updated,
        );
        return;
      }
      if (current is ExplorationGroupEntry) {
        final callIdx = current.group.calls.indexWhere((c) => c.callId == callId);
        if (callIdx >= 0) {
          final calls = [...current.group.calls];
          final existing = calls[callIdx];
          final updatedCall = stream == 'stderr'
              ? existing.copyWith(stderr: '${existing.stderr}$chunk', truncated: existing.truncated || truncated)
              : existing.copyWith(output: '${existing.output}$chunk', truncated: existing.truncated || truncated);
          calls[callIdx] = updatedCall;
          final completedAt =
              updatedCall.completedAtMs != null &&
                  (current.group.completedAtMs == null || updatedCall.completedAtMs! > current.group.completedAtMs!)
              ? updatedCall.completedAtMs
              : current.group.completedAtMs;
          entries[i] = ExplorationGroupEntry(
            id: current.id,
            turnId: current.turnId,
            seq: current.seq,
            tsMs: current.tsMs,
            group: WorkExplorationGroup(
              id: current.group.id,
              turnId: current.group.turnId,
              calls: calls,
              startedAtMs: current.group.startedAtMs,
              completedAtMs: completedAt,
            ),
          );
          return;
        }
      }
    }
  }

  static void _overlayPendingOutbox(
    List<WorkTimelineEntry> target,
    List<WorkOutboxItem> pendingOutbox,
    Set<String> seenClientMsgIds,
    int lastSeq,
  ) {
    for (final item in pendingOutbox) {
      if ((item.kind == 'turn.start' || item.kind == 'turn.steer') && !seenClientMsgIds.contains(item.clientMsgId)) {
        final text = asStr(item.payload['prompt'] ?? item.payload['instruction'] ?? item.payload['text']);
        if (text.isNotEmpty) {
          target.add(
            UserPromptEntry(
              id: 'outbox:${item.clientMsgId}',
              seq: lastSeq,
              tsMs: item.createdAtMs,
              text: text,
              queuedOffline: true,
              clientMsgId: item.clientMsgId,
            ),
          );
        }
      }
    }
  }

  static int _compareAgents(WorkAgentInfo a, WorkAgentInfo b) {
    final cmp = a.startedAtMs.compareTo(b.startedAtMs);
    return cmp != 0 ? cmp : a.agentId.compareTo(b.agentId);
  }

  static ({WorkAgentInfo agent, WorkAgentLogStep logStep, String eventMessage}) _mergeAgentEvent(
    WorkEvent ev,
    Map<String, WorkAgentInfo> agentsById, {
    required String activeReasoningEffort,
  }) {
    final p = ev.payload;
    final rawAgent = p['agent'] is Map ? asMap(p['agent']) : p;
    final parsed = WorkAgentInfo.fromJson(rawAgent, sessionId: ev.sessionId);
    final agentId = parsed.agentId.isNotEmpty
        ? parsed.agentId
        : asStr(p['agent_id'] ?? p['agentId'] ?? ev.itemId, ev.eventId);
    final existing = agentsById[agentId];
    final defaultStatus = switch (ev.type) {
      'agent.completed' => 'completed',
      'agent.failed' => 'failed',
      _ => existing?.status ?? 'running',
    };
    final incomingStatus = asStr(rawAgent['status']).trim();
    final resolvedStatus = incomingStatus.isNotEmpty ? incomingStatus : defaultStatus;
    final previewChunk = asStr(rawAgent['output_preview'] ?? rawAgent['outputPreview'] ?? p['output'] ?? p['delta']);
    final mergedOutput = ev.type == 'agent.output' && rawAgent['output_preview'] == null && p['delta'] != null
        ? '${existing?.outputPreview ?? ''}$previewChunk'
        : (previewChunk.isNotEmpty ? previewChunk : (existing?.outputPreview ?? ''));
    final mergedPrompt = parsed.prompt.isNotEmpty
        ? parsed.prompt
        : (existing?.prompt.isNotEmpty == true ? existing!.prompt : parsed.taskSummary);
    final stepAction = asStr(rawAgent['current_action'] ?? rawAgent['currentAction'] ?? p['action']);
    final mergedAgent = WorkAgentInfo(
      agentId: agentId,
      sessionId: parsed.sessionId.isNotEmpty ? parsed.sessionId : (existing?.sessionId ?? ev.sessionId),
      turnId: parsed.turnId.isNotEmpty ? parsed.turnId : (ev.turnId ?? existing?.turnId ?? ''),
      parentAgentId: parsed.parentAgentId.isNotEmpty ? parsed.parentAgentId : (existing?.parentAgentId ?? ''),
      name: rawAgent['name'] != null && parsed.name.isNotEmpty
          ? parsed.name
          : (existing?.name.isNotEmpty == true ? existing!.name : parsed.name),
      role: rawAgent['role'] != null && parsed.role.isNotEmpty
          ? parsed.role
          : (existing?.role.isNotEmpty == true ? existing!.role : parsed.role),
      status: resolvedStatus,
      modelRef: parsed.modelRef.isNotEmpty ? parsed.modelRef : (existing?.modelRef ?? ''),
      reasoningEffort: parsed.reasoningEffort.isNotEmpty
          ? parsed.reasoningEffort
          : (existing?.reasoningEffort ?? activeReasoningEffort),
      prompt: mergedPrompt,
      taskSummary: parsed.taskSummary.isNotEmpty ? parsed.taskSummary : (existing?.taskSummary ?? ''),
      currentAction: parsed.currentAction.isNotEmpty ? parsed.currentAction : (existing?.currentAction ?? ''),
      outputPreview: mergedOutput,
      tokensUsed: parsed.tokensUsed > 0 ? parsed.tokensUsed : (existing?.tokensUsed ?? 0),
      startedAtMs: parsed.startedAtMs > 0
          ? parsed.startedAtMs
          : (existing != null && existing.startedAtMs > 0 ? existing.startedAtMs : ev.tsMs),
      updatedAtMs: parsed.updatedAtMs > 0 ? parsed.updatedAtMs : ev.tsMs,
      completedAtMs: (ev.type == 'agent.completed' || ev.type == 'agent.failed')
          ? (parsed.completedAtMs ?? ev.tsMs)
          : (parsed.completedAtMs ?? existing?.completedAtMs),
    );
    final logMessage = switch (ev.type) {
      'agent.spawned' => asStr(
        p['message'],
        mergedAgent.prompt.isNotEmpty ? mergedAgent.prompt : mergedAgent.taskSummary,
      ),
      'agent.failed' => asStr(p['error'] ?? p['message'], previewChunk),
      _ => asStr(p['message'] ?? p['error']),
    };
    final logStep = WorkAgentLogStep(
      eventId: ev.eventId,
      seq: ev.seq,
      tsMs: ev.tsMs,
      eventType: ev.type,
      status: resolvedStatus,
      action: stepAction,
      message: logMessage,
      output: previewChunk,
    );
    final eventMessage = asStr(
      p['message'] ?? p['error'] ?? (ev.type == 'agent.spawned' ? mergedAgent.taskSummary : mergedAgent.outputPreview),
    );
    return (agent: mergedAgent, logStep: logStep, eventMessage: eventMessage);
  }

  static String _extractErrorMessage(Object? raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map) {
      final m = asMap(raw);
      final msg = _extractErrorMessage(m['message'] ?? m['error'] ?? m['reason'] ?? m['detail']);
      final extra = asStr(m['additionalDetails'] ?? m['additional_details'] ?? m['details']).trim();
      if (msg.isNotEmpty && extra.isNotEmpty && !msg.contains(extra)) {
        return '$msg ($extra)';
      }
      if (msg.isNotEmpty) return msg;
      if (extra.isNotEmpty) return extra;
      return '';
    }
    return asStr(raw).trim();
  }

  static String _extractCallId(WorkEvent ev, {String fallback = ''}) {
    final p = ev.payload;
    final item = asMap(p['item']);
    for (final candidate in [
      p['call_id'],
      p['callId'],
      p['tool_call_id'],
      p['toolCallId'],
      p['tool_use_id'],
      p['id'],
      item['id'],
      ev.itemId,
    ]) {
      final s = asStr(candidate).trim();
      if (s.isNotEmpty) return s;
    }
    return fallback;
  }

  static bool _isReadOnlyKind(String kind) {
    final lower = kind.trim().toLowerCase();
    return lower == 'file_read' ||
        lower == 'read' ||
        lower == 'search' ||
        lower == 'grep' ||
        lower == 'list_files' ||
        lower == 'glob' ||
        lower == 'ls' ||
        lower == 'web_search' ||
        lower == 'web_fetch';
  }
}

/// Stateful O(1) incremental accumulator matching [WorkEventReducer.reduce]
/// semantics across monotonic event streams while preserving internal lookup
/// indices and cached derived projections.
class WorkEventReducerAccumulator {
  static const int _kMaxPreResolvedApprovals = 256;

  final List<WorkTimelineEntry> _entries = [];
  List<WorkPlanStep> _planSteps = const [];
  final Map<String, WorkApprovalRequest> _approvalsById = {};
  final Map<String, ({WorkApprovalDecision decision, String? resolvedBy, String? note})> _preResolvedApprovals = {};
  final Map<String, int> _approvalEntryIndex = {};
  final Map<String, WorkDiffFile> _diffsByPath = {};
  final Map<String, WorkPreviewPort> _previewPortsById = {};
  final Map<String, int> _previewEntryIndex = {};
  final Map<String, WorkArtifact> _artifactsById = {};
  final Map<String, int> _artifactEntryIndex = {};
  final List<WorkCheckpoint> _checkpoints = [];
  final Map<String, WorkAgentInfo> _agentsById = {};
  final Map<String, List<WorkAgentLogStep>> _agentLogsById = {};

  final Map<String, int> _reasoningIndexByKey = {};
  final Map<String, int> _messageIndexByKey = {};
  final Map<String, _ToolLocation> _toolLocByCallId = {};
  final Set<String> _seenClientMsgIds = {};
  final Map<String, int> _retryingNoticeIndexByTurn = {};
  final Set<int> _suppressedEntryIndices = {};

  WorkSessionState _sessionState = WorkSessionState.idle;
  String _activeReasoningEffort = '';
  int? _explicitFilesChanged;
  int? _explicitAdditions;
  int? _explicitDeletions;
  int _totalInputTokens = 0;
  int _totalOutputTokens = 0;
  int _totalCachedTokens = 0;
  double _estimatedUsd = 0.0;
  int _lastSeq = 0;
  bool _hasAppliedEvent = false;
  final StringBuffer _terminalBuf = StringBuffer();

  // Cached derived projections so streaming deltas avoid rebuilding unrelated lists.
  bool _approvalsDirty = false;
  List<WorkApprovalRequest> _cachedAllApprovals = const [];
  List<WorkApprovalRequest> _cachedPendingApprovals = const [];

  bool _diffsDirty = false;
  List<WorkDiffFile> _cachedDiffs = const [];
  int _cachedTotalFilesChanged = 0;
  int _cachedTotalAdditions = 0;
  int _cachedTotalDeletions = 0;

  bool _previewPortsDirty = false;
  List<WorkPreviewPort> _cachedPreviewPorts = const [];

  bool _artifactsDirty = false;
  List<WorkArtifact> _cachedArtifacts = const [];

  bool _checkpointsDirty = false;
  List<WorkCheckpoint> _cachedCheckpoints = const [];

  bool _agentsDirty = false;
  List<WorkAgentInfo> _cachedAgents = const [];
  int _cachedActiveAgentCount = 0;

  final Set<String> _dirtyAgentLogKeys = {};
  Map<String, List<WorkAgentLogStep>> _cachedAgentLogsById = const {};

  bool _terminalDirty = false;
  String _cachedTerminalOutput = '';

  int get lastSeq => _lastSeq;
  bool get hasAppliedEvent => _hasAppliedEvent;

  /// Clears all accumulated state back to an empty session.
  void reset() {
    _entries.clear();
    _planSteps = const [];
    _approvalsById.clear();
    _preResolvedApprovals.clear();
    _approvalEntryIndex.clear();
    _diffsByPath.clear();
    _previewPortsById.clear();
    _previewEntryIndex.clear();
    _artifactsById.clear();
    _artifactEntryIndex.clear();
    _checkpoints.clear();
    _agentsById.clear();
    _agentLogsById.clear();

    _reasoningIndexByKey.clear();
    _messageIndexByKey.clear();
    _toolLocByCallId.clear();
    _seenClientMsgIds.clear();
    _retryingNoticeIndexByTurn.clear();
    _suppressedEntryIndices.clear();

    _sessionState = WorkSessionState.idle;
    _activeReasoningEffort = '';
    _explicitFilesChanged = null;
    _explicitAdditions = null;
    _explicitDeletions = null;
    _totalInputTokens = 0;
    _totalOutputTokens = 0;
    _totalCachedTokens = 0;
    _estimatedUsd = 0.0;
    _lastSeq = 0;
    _hasAppliedEvent = false;
    _terminalBuf.clear();

    _approvalsDirty = false;
    _cachedAllApprovals = const [];
    _cachedPendingApprovals = const [];
    _diffsDirty = false;
    _cachedDiffs = const [];
    _cachedTotalFilesChanged = 0;
    _cachedTotalAdditions = 0;
    _cachedTotalDeletions = 0;
    _previewPortsDirty = false;
    _cachedPreviewPorts = const [];
    _artifactsDirty = false;
    _cachedArtifacts = const [];
    _checkpointsDirty = false;
    _cachedCheckpoints = const [];
    _agentsDirty = false;
    _cachedAgents = const [];
    _cachedActiveAgentCount = 0;
    _dirtyAgentLogKeys.clear();
    _cachedAgentLogsById = const {};
    _terminalDirty = false;
    _cachedTerminalOutput = '';
  }

  /// Resets internal state and reduces [events] deterministically, matching
  /// [WorkEventReducer.reduce].
  void resetAndReduce(List<WorkEvent> events) {
    reset();
    if (events.isEmpty) return;

    // Deduplicate by seq and enforce deterministic ascending sequence order.
    final bySeq = <int, WorkEvent>{};
    for (final ev in events) {
      bySeq[ev.seq] = ev;
    }
    final ordered = bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));

    // If a snapshot_reset exists, start cleanly from the latest snapshot_reset.
    var startIndex = 0;
    for (var i = ordered.length - 1; i >= 0; i--) {
      if (ordered[i].type == 'session.snapshot_reset') {
        startIndex = i;
        break;
      }
    }

    for (var i = startIndex; i < ordered.length; i++) {
      _processEvent(ordered[i]);
    }
  }

  /// Attempts to apply a strictly monotonic batch of [newEvents] in place.
  ///
  /// Returns `false` without mutating state if any event is
  /// `session.snapshot_reset` or out-of-order (`seq <= lastSeq`), signaling the
  /// caller to fall back to [resetAndReduce].
  bool tryApplyIncremental(List<WorkEvent> newEvents) {
    if (newEvents.isEmpty) return true;

    var expectedSeq = _lastSeq;
    var hasAny = _hasAppliedEvent;
    for (final ev in newEvents) {
      if (ev.type == 'session.snapshot_reset') return false;
      if (hasAny && ev.seq <= expectedSeq) return false;
      expectedSeq = ev.seq;
      hasAny = true;
    }

    for (final ev in newEvents) {
      _processEvent(ev);
    }
    return true;
  }

  /// Materializes an immutable [WorkReducedState] snapshot overlaid with
  /// [pendingOutbox], recomputing only projections invalidated since the last
  /// build.
  WorkReducedState build({List<WorkOutboxItem> pendingOutbox = const []}) {
    final finalEntries = <WorkTimelineEntry>[
      if (_suppressedEntryIndices.isEmpty)
        ..._entries
      else
        for (var i = 0; i < _entries.length; i++)
          if (!_suppressedEntryIndices.contains(i)) _entries[i],
    ];
    if (pendingOutbox.isNotEmpty) {
      WorkEventReducer._overlayPendingOutbox(finalEntries, pendingOutbox, _seenClientMsgIds, _lastSeq);
    }

    if (_approvalsDirty) {
      final all = _approvalsById.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
      _cachedAllApprovals = all;
      _cachedPendingApprovals = all.where((a) => a.isPending).toList();
      _approvalsDirty = false;
    }

    if (_diffsDirty) {
      final diffs = _diffsByPath.values.toList();
      final summedAdditions = diffs.fold<int>(0, (sum, f) => sum + f.additions);
      final summedDeletions = diffs.fold<int>(0, (sum, f) => sum + f.deletions);
      _cachedDiffs = diffs;
      _cachedTotalFilesChanged = _explicitFilesChanged ?? diffs.length;
      _cachedTotalAdditions = _explicitAdditions ?? summedAdditions;
      _cachedTotalDeletions = _explicitDeletions ?? summedDeletions;
      _diffsDirty = false;
    }

    if (_previewPortsDirty) {
      _cachedPreviewPorts = _previewPortsById.values.toList();
      _previewPortsDirty = false;
    }

    if (_artifactsDirty) {
      _cachedArtifacts = _artifactsById.values.toList();
      _artifactsDirty = false;
    }

    if (_checkpointsDirty) {
      _cachedCheckpoints = List<WorkCheckpoint>.of(_checkpoints);
      _checkpointsDirty = false;
    }

    if (_agentsDirty) {
      final agents = _agentsById.values.toList()..sort(WorkEventReducer._compareAgents);
      _cachedAgents = agents;
      _cachedActiveAgentCount = agents.where((a) => a.isActive).length;
      _agentsDirty = false;
    }

    if (_dirtyAgentLogKeys.isNotEmpty) {
      final nextLogs = Map<String, List<WorkAgentLogStep>>.of(_cachedAgentLogsById);
      for (final key in _dirtyAgentLogKeys) {
        final logs = _agentLogsById[key];
        if (logs != null) {
          nextLogs[key] = List<WorkAgentLogStep>.unmodifiable(logs);
        }
      }
      _cachedAgentLogsById = nextLogs;
      _dirtyAgentLogKeys.clear();
    }

    if (_terminalDirty) {
      _cachedTerminalOutput = _terminalBuf.toString();
      _terminalDirty = false;
    }

    return WorkReducedState(
      entries: finalEntries,
      planSteps: _planSteps,
      pendingApprovals: _cachedPendingApprovals,
      allApprovals: _cachedAllApprovals,
      diffs: _cachedDiffs,
      previewPorts: _cachedPreviewPorts,
      artifacts: _cachedArtifacts,
      checkpoints: _cachedCheckpoints,
      agents: _cachedAgents,
      agentLogsById: _cachedAgentLogsById,
      activeAgentCount: _cachedActiveAgentCount,
      totalFilesChanged: _cachedTotalFilesChanged,
      totalAdditions: _cachedTotalAdditions,
      totalDeletions: _cachedTotalDeletions,
      activeReasoningEffort: _activeReasoningEffort,
      sessionState: _sessionState,
      totalInputTokens: _totalInputTokens,
      totalOutputTokens: _totalOutputTokens,
      totalCachedTokens: _totalCachedTokens,
      estimatedUsd: _estimatedUsd,
      lastSeq: _lastSeq,
      terminalOutput: _cachedTerminalOutput,
    );
  }

  void _clearRetrying(String? turnId) {
    final key = turnId?.trim() ?? '';
    if (key.isNotEmpty) {
      final idx = _retryingNoticeIndexByTurn.remove(key);
      if (idx != null) _suppressedEntryIndices.add(idx);
      return;
    }
    final emptyIdx = _retryingNoticeIndexByTurn.remove('');
    if (emptyIdx != null) {
      _suppressedEntryIndices.add(emptyIdx);
    } else if (_retryingNoticeIndexByTurn.isNotEmpty) {
      final lastKey = _retryingNoticeIndexByTurn.keys.last;
      final idx = _retryingNoticeIndexByTurn.remove(lastKey);
      if (idx != null) _suppressedEntryIndices.add(idx);
    }
  }

  static String _normalizeNoticeText(String raw) =>
      raw.trim().replaceAll(WorkEventReducer._wsNormalize, ' ').toLowerCase();

  static bool _isLegacyMultiAgentDeprecation(String msg) =>
      msg.contains('[features].multi_agent') && msg.toLowerCase().contains('deprecated');

  void _addNotice(SystemNoticeEntry notice) {
    final msg = notice.message.trim();
    if (msg.isEmpty || _isLegacyMultiAgentDeprecation(msg)) return;
    final normMsg = _normalizeNoticeText(msg);
    final normSeverity = notice.severity.trim().toLowerCase();
    final normTurn = notice.turnId?.trim() ?? '';
    for (var i = _entries.length - 1; i >= 0; i--) {
      if (_suppressedEntryIndices.contains(i)) continue;
      final prev = _entries[i];
      if (prev is SystemNoticeEntry &&
          (prev.turnId?.trim() ?? '') == normTurn &&
          prev.severity.trim().toLowerCase() == normSeverity &&
          _normalizeNoticeText(prev.message) == normMsg) {
        return;
      }
      break;
    }
    _entries.add(notice);
  }

  void _expirePendingApprovals(WorkEvent ev, {required String note, bool ignoreTurnId = false}) {
    final turnId = ignoreTurnId ? '' : (ev.turnId?.trim() ?? '');
    for (final entry in _approvalsById.entries.toList()) {
      final req = entry.value;
      if (req.resolved) continue;
      final reqTurnId = req.turnId?.trim() ?? '';
      if (turnId.isNotEmpty && reqTurnId.isNotEmpty && reqTurnId != turnId) continue;
      final updated = req.copyWith(resolved: true, decision: WorkApprovalDecision.deny, resolvedNote: note);
      _approvalsById[entry.key] = updated;
      _approvalsDirty = true;
      final idx = _approvalEntryIndex[entry.key];
      if (idx != null) {
        _entries[idx] = ApprovalEntry(
          id: 'approval:${entry.key}',
          turnId: updated.turnId,
          seq: ev.seq,
          tsMs: ev.tsMs,
          request: updated,
        );
      }
    }
  }

  void _finalizeActiveAgents(WorkEvent ev, {required String status, required String action}) {
    for (final entry in _agentsById.entries.toList()) {
      final agent = entry.value;
      if (!agent.isActive) continue;
      _agentsById[entry.key] = agent.copyWith(
        status: status,
        currentAction: agent.currentAction.isNotEmpty && agent.currentAction != 'running'
            ? agent.currentAction
            : action,
        updatedAtMs: ev.tsMs >= agent.updatedAtMs ? ev.tsMs : agent.updatedAtMs,
        completedAtMs: agent.completedAtMs ?? (ev.tsMs >= agent.startedAtMs ? ev.tsMs : agent.startedAtMs),
      );
      _agentsDirty = true;
    }
  }

  void _finalizeOpenItems(
    WorkEvent ev, {
    required String toolStatus,
    required bool isError,
    bool ignoreTurnId = false,
    String? excludeTurnId,
  }) {
    final targetTurnId = ignoreTurnId ? '' : (ev.turnId?.trim() ?? '');
    final excludedTurn = excludeTurnId?.trim() ?? '';
    final normalizedStatus = WorkToolCall.normalizeTerminalStatus(toolStatus, isError: isError);
    final resolvedError =
        isError ||
        normalizedStatus == 'failed' ||
        normalizedStatus == 'denied' ||
        normalizedStatus == 'declined' ||
        normalizedStatus == 'cancelled';

    bool matchesTurn(String? entryTurnId) {
      if (ignoreTurnId) return true;
      final t = entryTurnId?.trim() ?? '';
      if (excludedTurn.isNotEmpty) {
        return t.isNotEmpty && t != excludedTurn;
      }
      if (targetTurnId.isEmpty) return true;
      return t.isEmpty || t == targetTurnId;
    }

    for (var i = 0; i < _entries.length; i++) {
      final current = _entries[i];
      if (current is ToolCallEntry) {
        final call = current.call;
        if (!call.isRunning || !matchesTurn(call.turnId ?? current.turnId)) continue;
        final completedAt = ev.tsMs >= call.startedAtMs ? ev.tsMs : call.startedAtMs;
        final duration = call.durationMs ?? (completedAt - call.startedAtMs).clamp(0, 1 << 30);
        _entries[i] = ToolCallEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          call: call.copyWith(
            status: normalizedStatus,
            isError: resolvedError,
            durationMs: duration,
            completedAtMs: call.completedAtMs ?? completedAt,
          ),
        );
      } else if (current is ExplorationGroupEntry) {
        if (!current.group.isRunning) continue;
        var groupChanged = false;
        var groupCompletedAt = current.group.completedAtMs;
        final calls = <WorkToolCall>[];
        for (final call in current.group.calls) {
          if (call.isRunning && matchesTurn(call.turnId ?? current.turnId)) {
            final completedAt = ev.tsMs >= call.startedAtMs ? ev.tsMs : call.startedAtMs;
            final duration = call.durationMs ?? (completedAt - call.startedAtMs).clamp(0, 1 << 30);
            calls.add(
              call.copyWith(
                status: normalizedStatus,
                isError: resolvedError,
                durationMs: duration,
                completedAtMs: call.completedAtMs ?? completedAt,
              ),
            );
            if (groupCompletedAt == null || completedAt > groupCompletedAt) {
              groupCompletedAt = completedAt;
            }
            groupChanged = true;
          } else {
            calls.add(call);
          }
        }
        if (groupChanged) {
          _entries[i] = ExplorationGroupEntry(
            id: current.id,
            turnId: current.turnId,
            seq: current.seq,
            tsMs: current.tsMs,
            group: WorkExplorationGroup(
              id: current.group.id,
              turnId: current.group.turnId,
              calls: calls,
              startedAtMs: current.group.startedAtMs,
              completedAtMs: groupCompletedAt,
            ),
          );
        }
      } else if (current is ReasoningEntry) {
        if (current.completed || !matchesTurn(current.turnId)) continue;
        final completedAt = ev.tsMs >= current.tsMs ? ev.tsMs : current.tsMs;
        _entries[i] = ReasoningEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          itemId: current.itemId,
          text: current.text,
          completed: true,
          durationMs: current.durationMs ?? (completedAt - current.tsMs).clamp(0, 1 << 30),
          reasoningEffort: current.reasoningEffort,
        );
      } else if (current is AssistantMessageEntry) {
        if (current.completed || !matchesTurn(current.turnId)) continue;
        _entries[i] = AssistantMessageEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          itemId: current.itemId,
          text: current.text,
          completed: true,
          modelId: current.modelId,
          reasoningEffort: current.reasoningEffort,
        );
      }
    }
  }

  /// Marks a locally cached approval as resolved without advancing [lastSeq],
  /// used to self-heal stale cards rejected by the daemon as no longer pending.
  bool evictStaleApproval(
    String approvalId, {
    WorkApprovalDecision decision = WorkApprovalDecision.deny,
    String? resolvedBy = 'stale_reconcile',
    String? note = 'Approval already handled or expired',
    bool sessionIdle = false,
  }) {
    final id = approvalId.trim();
    if (id.isEmpty) return false;
    final existing = _approvalsById[id];
    if (existing == null || existing.resolved) {
      return false;
    }
    final updated = existing.copyWith(
      resolved: true,
      decision: decision,
      resolvedByDevice: resolvedBy,
      resolvedNote: note,
    );
    _approvalsById[id] = updated;
    _approvalsDirty = true;
    final idx = _approvalEntryIndex[id];
    if (idx != null) {
      final prev = _entries[idx];
      _entries[idx] = ApprovalEntry(
        id: 'approval:$id',
        turnId: updated.turnId,
        seq: prev.seq,
        tsMs: prev.tsMs,
        request: updated,
      );
    }
    if ((_sessionState == WorkSessionState.waitingApproval || _sessionState == WorkSessionState.waitingInput) &&
        _approvalsById.values.every((a) => a.resolved)) {
      _sessionState = sessionIdle ? WorkSessionState.idle : WorkSessionState.running;
    }
    return true;
  }

  void _applyToolCallUpdate(String callId, WorkToolCall Function(WorkToolCall existing) transform) {
    final loc = _toolLocByCallId[callId];
    if (loc == null) return;
    final current = _entries[loc.entryIndex];
    if (loc.groupCallIndex != null && current is ExplorationGroupEntry) {
      final calls = [...current.group.calls];
      final updatedCall = transform(calls[loc.groupCallIndex!]);
      calls[loc.groupCallIndex!] = updatedCall;
      final completedAt =
          updatedCall.completedAtMs != null &&
              (current.group.completedAtMs == null || updatedCall.completedAtMs! > current.group.completedAtMs!)
          ? updatedCall.completedAtMs
          : current.group.completedAtMs;
      _entries[loc.entryIndex] = ExplorationGroupEntry(
        id: current.id,
        turnId: current.turnId,
        seq: current.seq,
        tsMs: current.tsMs,
        group: WorkExplorationGroup(
          id: current.group.id,
          turnId: current.group.turnId,
          calls: calls,
          startedAtMs: current.group.startedAtMs,
          completedAtMs: completedAt,
        ),
      );
    } else if (current is ToolCallEntry) {
      _entries[loc.entryIndex] = ToolCallEntry(
        id: current.id,
        turnId: current.turnId,
        seq: current.seq,
        tsMs: current.tsMs,
        call: transform(current.call),
      );
    }
  }

  void _processEvent(WorkEvent ev, {bool allowRecentEvents = true}) {
    _hasAppliedEvent = true;
    if (ev.seq > _lastSeq) _lastSeq = ev.seq;
    final p = ev.payload;

    switch (ev.type) {
      case 'session.snapshot_reset':
        final snapSession = asMap(p['session']);
        final rawSnapState = p['state'] ?? p['status'] ?? snapSession['state'] ?? snapSession['status'];
        final authoritativeSnapState = rawSnapState != null
            ? WorkSessionState.fromWire(rawSnapState, _sessionState)
            : null;
        if (authoritativeSnapState != null) {
          _sessionState = authoritativeSnapState;
        }
        final snapSteps =
            p['plan_steps'] ??
            p['steps'] ??
            p['plan'] ??
            snapSession['plan_steps'] ??
            snapSession['steps'] ??
            snapSession['plan'];
        if (snapSteps != null) {
          _planSteps = mapList(snapSteps, WorkPlanStep.fromJson);
        }
        for (final rawApproval in asList(p['pending_approvals'])) {
          if (rawApproval is! Map) continue;
          final req = WorkApprovalRequest.fromJson(asMap(rawApproval), sessionId: ev.sessionId, seq: ev.seq);
          _approvalsById[req.approvalId] = req;
          _approvalsDirty = true;
          final existingIdx = _approvalEntryIndex[req.approvalId];
          final entry = ApprovalEntry(
            id: 'approval:${req.approvalId}',
            turnId: req.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            request: req,
          );
          if (existingIdx != null) {
            _entries[existingIdx] = entry;
          } else {
            _approvalEntryIndex[req.approvalId] = _entries.length;
            _entries.add(entry);
          }
        }
        final snapFiles = mapList(p['diffs'] ?? p['files'], WorkDiffFile.fromJson);
        for (final f in snapFiles) {
          _diffsByPath[f.path] = f;
          _diffsDirty = true;
        }
        if (p.containsKey('files_changed') || p.containsKey('filesChanged')) {
          _explicitFilesChanged = asIntOrNull(p['files_changed'] ?? p['filesChanged']);
          _diffsDirty = true;
        }
        if (p.containsKey('total_additions') || p.containsKey('additions')) {
          _explicitAdditions = asIntOrNull(p['total_additions'] ?? p['additions']);
          _diffsDirty = true;
        }
        if (p.containsKey('total_deletions') || p.containsKey('deletions')) {
          _explicitDeletions = asIntOrNull(p['total_deletions'] ?? p['deletions']);
          _diffsDirty = true;
        }
        final snapEffort = asStr(
          p['reasoning_effort'] ??
              p['reasoningEffort'] ??
              snapSession['reasoning_effort'] ??
              snapSession['reasoningEffort'],
        ).trim();
        if (snapEffort.isNotEmpty) {
          _activeReasoningEffort = snapEffort;
        }
        for (final rawAgent in asList(p['agents'])) {
          if (rawAgent is! Map) continue;
          final agent = WorkAgentInfo.fromJson(asMap(rawAgent), sessionId: ev.sessionId);
          if (agent.agentId.isNotEmpty) {
            _agentsById[agent.agentId] = agent;
            _agentsDirty = true;
          }
        }
        for (final rawPort in asList(p['preview_ports'])) {
          if (rawPort is! Map) continue;
          final port = WorkPreviewPort.fromJson(asMap(rawPort), openedAtMs: ev.tsMs);
          _previewPortsById[port.previewId] = port;
          _previewPortsDirty = true;
        }
        final snapInput = asInt(
          p['total_input_tokens'] ??
              p['input_tokens'] ??
              snapSession['total_input_tokens'] ??
              snapSession['input_tokens'],
          _totalInputTokens,
        );
        final snapOutput = asInt(
          p['total_output_tokens'] ??
              p['output_tokens'] ??
              snapSession['total_output_tokens'] ??
              snapSession['output_tokens'],
          _totalOutputTokens,
        );
        final snapCached = asInt(
          p['total_cached_tokens'] ??
              p['cached_tokens'] ??
              snapSession['total_cached_tokens'] ??
              snapSession['cached_tokens'],
          _totalCachedTokens,
        );
        final snapUsd = asDouble(p['estimated_usd'] ?? snapSession['estimated_usd'], _estimatedUsd);

        if (allowRecentEvents) {
          final recentEvents = <WorkEvent>[];
          for (final rawEv in asList(p['recent_events'])) {
            if (rawEv is! Map) continue;
            final evMap = asMap(rawEv);
            if (asStr(evMap['type']).isEmpty) continue;
            recentEvents.add(
              WorkEvent.fromJson({
                ...evMap,
                if (asStr(evMap['session_id'] ?? evMap['sessionId']).isEmpty) 'session_id': ev.sessionId,
                if (asStr(evMap['node_id'] ?? evMap['nodeId']).isEmpty && ev.nodeId.isNotEmpty) 'node_id': ev.nodeId,
              }),
            );
          }
          recentEvents.sort((a, b) => a.seq.compareTo(b.seq));
          for (final recEv in recentEvents) {
            if (recEv.type == 'session.snapshot_reset') continue;
            _processEvent(recEv, allowRecentEvents: false);
          }
        }

        if (authoritativeSnapState == WorkSessionState.idle || authoritativeSnapState == WorkSessionState.error) {
          final isSnapError = authoritativeSnapState == WorkSessionState.error;
          _sessionState = authoritativeSnapState!;
          _expirePendingApprovals(
            ev,
            note: isSnapError ? 'Session entered error state' : 'Session returned to idle',
            ignoreTurnId: true,
          );
          _finalizeActiveAgents(
            ev,
            status: isSnapError ? 'failed' : 'completed',
            action: isSnapError ? 'Session error' : 'Turn completed',
          );
          _finalizeOpenItems(
            ev,
            toolStatus: isSnapError ? 'failed' : 'completed',
            isError: isSnapError,
            ignoreTurnId: true,
          );
        }

        // Preserve cumulative snapshot counters without double-counting recent_events usage.
        if (snapInput > _totalInputTokens) _totalInputTokens = snapInput;
        if (snapOutput > _totalOutputTokens) _totalOutputTokens = snapOutput;
        if (snapCached > _totalCachedTokens) _totalCachedTokens = snapCached;
        if (snapUsd > _estimatedUsd) _estimatedUsd = snapUsd;

      case 'session.state_changed':
      case 'session.state':
        _sessionState = WorkSessionState.fromWire(p['state'] ?? p['status'], _sessionState);
        if (_sessionState == WorkSessionState.idle || _sessionState == WorkSessionState.error) {
          final isErr = _sessionState == WorkSessionState.error;
          _expirePendingApprovals(
            ev,
            note: isErr ? 'Session entered error state' : 'Session returned to idle',
            ignoreTurnId: true,
          );
          _finalizeActiveAgents(
            ev,
            status: isErr ? 'failed' : 'completed',
            action: isErr ? 'Session error' : 'Turn completed',
          );
          _finalizeOpenItems(ev, toolStatus: isErr ? 'failed' : 'completed', isError: isErr, ignoreTurnId: true);
        }

      case 'turn.started':
        final startedTurnId = ev.turnId?.trim() ?? '';
        if (startedTurnId.isNotEmpty) {
          _finalizeOpenItems(ev, toolStatus: 'completed', isError: false, excludeTurnId: startedTurnId);
        }
        _sessionState = WorkSessionState.running;
        final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
        if (effort.isNotEmpty) {
          _activeReasoningEffort = effort;
        }
        final clientMsgId = asStrOrNull(p['client_msg_id'] ?? p['clientMsgId']);
        final hadClientMsgId = clientMsgId != null && clientMsgId.isNotEmpty && _seenClientMsgIds.contains(clientMsgId);
        if (clientMsgId != null && clientMsgId.isNotEmpty) {
          _seenClientMsgIds.add(clientMsgId);
        }
        final text = asStr(p['prompt'] ?? p['text']);
        if (text.trim().isNotEmpty && !hadClientMsgId) {
          final turnId = ev.turnId?.trim() ?? '';
          final isDupTurnPrompt =
              turnId.isNotEmpty &&
              _entries.indexed.any((pair) {
                if (_suppressedEntryIndices.contains(pair.$1)) return false;
                final e = pair.$2;
                return e is UserPromptEntry && e.turnId == turnId && e.text == text;
              });
          if (!isDupTurnPrompt) {
            _entries.add(
              UserPromptEntry(
                id: 'prompt:${ev.turnId ?? ev.eventId}',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                text: text,
                attachments: asList(p['attachments'] ?? p['images']).map((e) => e.toString()).toList(),
                clientMsgId: clientMsgId,
              ),
            );
          }
        }

      case 'turn.command':
      case 'turn.steered':
        final clientMsgId = asStrOrNull(p['client_msg_id'] ?? p['clientMsgId']);
        if (clientMsgId != null && clientMsgId.isNotEmpty) {
          _seenClientMsgIds.add(clientMsgId);
        }
        final instruction = asStr(p['instruction'] ?? p['text']);
        if (instruction.isNotEmpty) {
          _entries.add(
            UserPromptEntry(
              id: 'steer:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              text: instruction,
              clientMsgId: clientMsgId,
            ),
          );
        }

      case 'turn.completed':
        final turnMap = asMap(p['turn']);
        final status = asStr(turnMap['status'] ?? p['status']).trim().toLowerCase();
        var errMsg = WorkEventReducer._extractErrorMessage(turnMap['error']);
        if (errMsg.isEmpty) errMsg = WorkEventReducer._extractErrorMessage(p['error']);
        if (errMsg.isEmpty) errMsg = WorkEventReducer._extractErrorMessage(turnMap['message']);
        if (errMsg.isEmpty) errMsg = WorkEventReducer._extractErrorMessage(p['message']);
        final isFailed = status == 'failed' || status == 'error' || errMsg.isNotEmpty;
        _clearRetrying(ev.turnId);
        _expirePendingApprovals(ev, note: isFailed ? 'Turn failed' : 'Turn completed');
        _finalizeActiveAgents(
          ev,
          status: isFailed ? 'failed' : 'completed',
          action: isFailed ? 'Turn failed' : 'Turn completed',
        );
        _finalizeOpenItems(ev, toolStatus: isFailed ? 'failed' : 'completed', isError: isFailed);
        if (isFailed) {
          _sessionState = WorkSessionState.error;
          if (errMsg.isNotEmpty) {
            _addNotice(
              SystemNoticeEntry(
                id: 'notice:${ev.eventId}',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                severity: 'error',
                message: errMsg,
                code: asStrOrNull(p['code'] ?? turnMap['code']),
              ),
            );
          }
        } else if (_approvalsById.values.every((a) => a.resolved)) {
          _sessionState = WorkSessionState.idle;
        }

      case 'turn.interrupted':
        _clearRetrying(ev.turnId);
        _expirePendingApprovals(ev, note: 'Turn interrupted');
        _finalizeActiveAgents(ev, status: 'cancelled', action: 'Interrupted');
        _finalizeOpenItems(ev, toolStatus: 'cancelled', isError: true);
        if (_sessionState == WorkSessionState.running ||
            _sessionState == WorkSessionState.waitingApproval ||
            _sessionState == WorkSessionState.waitingInput) {
          _sessionState = WorkSessionState.idle;
        }
        final reason = WorkEventReducer._extractErrorMessage(p['reason'] ?? p['message']);
        if (reason.isNotEmpty) {
          _addNotice(
            SystemNoticeEntry(
              id: 'notice:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: 'info',
              message: reason,
              code: 'turn_interrupted',
            ),
          );
        }

      case 'turn.failed':
        _clearRetrying(ev.turnId);
        _expirePendingApprovals(ev, note: 'Turn failed');
        _finalizeActiveAgents(ev, status: 'failed', action: 'Turn failed');
        _finalizeOpenItems(ev, toolStatus: 'failed', isError: true);
        _sessionState = WorkSessionState.error;
        final turnMap = asMap(p['turn']);
        var msg = WorkEventReducer._extractErrorMessage(p['error']);
        if (msg.isEmpty) msg = WorkEventReducer._extractErrorMessage(p['message']);
        if (msg.isEmpty) msg = WorkEventReducer._extractErrorMessage(turnMap['error']);
        if (msg.isEmpty) msg = WorkEventReducer._extractErrorMessage(turnMap['message']);
        if (msg.isEmpty) msg = 'Turn failed';
        _addNotice(
          SystemNoticeEntry(
            id: 'notice:${ev.eventId}',
            turnId: ev.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            severity: 'error',
            message: msg,
            code: asStrOrNull(p['code'] ?? turnMap['code']),
          ),
        );

      case 'plan.updated':
        _planSteps = mapList(p['steps'] ?? p['plan'], WorkPlanStep.fromJson);

      case 'reasoning.delta':
      case 'thinking.delta':
        final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
        final delta = asStr(p['delta'] ?? p['text']);
        final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
        final resolvedEffort = effort.isNotEmpty ? effort : _activeReasoningEffort;
        final existingIdx = _reasoningIndexByKey[key];
        if (existingIdx != null && _entries[existingIdx] is ReasoningEntry) {
          final prev = _entries[existingIdx] as ReasoningEntry;
          _entries[existingIdx] = ReasoningEntry(
            id: prev.id,
            turnId: prev.turnId,
            seq: ev.seq,
            tsMs: prev.tsMs,
            itemId: prev.itemId,
            text: '${prev.text}$delta',
            completed: prev.completed,
            durationMs: prev.durationMs,
            reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
          );
        } else {
          _reasoningIndexByKey[key] = _entries.length;
          _entries.add(
            ReasoningEntry(
              id: 'reasoning:$key',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              itemId: ev.itemId,
              text: delta,
              reasoningEffort: resolvedEffort,
            ),
          );
        }

      case 'reasoning.completed':
      case 'thinking.completed':
        final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
        final finalText = asStr(p['text']);
        final durationMs = asIntOrNull(p['duration_ms'] ?? p['durationMs']);
        final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
        final resolvedEffort = effort.isNotEmpty ? effort : _activeReasoningEffort;
        final existingIdx = _reasoningIndexByKey[key];
        if (existingIdx != null && _entries[existingIdx] is ReasoningEntry) {
          final prev = _entries[existingIdx] as ReasoningEntry;
          _entries[existingIdx] = ReasoningEntry(
            id: prev.id,
            turnId: prev.turnId,
            seq: ev.seq,
            tsMs: prev.tsMs,
            itemId: prev.itemId,
            text: finalText.isNotEmpty ? finalText : prev.text,
            completed: true,
            durationMs: durationMs ?? (ev.tsMs - prev.tsMs).clamp(0, 1 << 30),
            reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
          );
        } else if (finalText.isNotEmpty) {
          _reasoningIndexByKey[key] = _entries.length;
          _entries.add(
            ReasoningEntry(
              id: 'reasoning:$key',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              itemId: ev.itemId,
              text: finalText,
              completed: true,
              durationMs: durationMs,
              reasoningEffort: resolvedEffort,
            ),
          );
        }

      case 'message.delta':
        final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
        final delta = asStr(p['delta'] ?? p['text']);
        if (delta.isNotEmpty && _retryingNoticeIndexByTurn.isNotEmpty) {
          _clearRetrying(ev.turnId);
        }
        final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
        final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
        final resolvedEffort = effort.isNotEmpty ? effort : _activeReasoningEffort;
        final existingIdx = _messageIndexByKey[key];
        if (existingIdx != null && _entries[existingIdx] is AssistantMessageEntry) {
          final prev = _entries[existingIdx] as AssistantMessageEntry;
          _entries[existingIdx] = AssistantMessageEntry(
            id: prev.id,
            turnId: prev.turnId,
            seq: ev.seq,
            tsMs: prev.tsMs,
            itemId: prev.itemId,
            text: '${prev.text}$delta',
            completed: prev.completed,
            modelId: modelId ?? prev.modelId,
            reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
          );
        } else {
          _messageIndexByKey[key] = _entries.length;
          _entries.add(
            AssistantMessageEntry(
              id: 'msg:$key',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              itemId: ev.itemId,
              text: delta,
              modelId: modelId,
              reasoningEffort: resolvedEffort,
            ),
          );
        }

      case 'message.completed':
        final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
        final finalText = asStr(p['text']);
        final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
        final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
        final resolvedEffort = effort.isNotEmpty ? effort : _activeReasoningEffort;
        final existingIdx = _messageIndexByKey[key];
        if (finalText.isNotEmpty || existingIdx != null) _clearRetrying(ev.turnId);
        if (existingIdx != null && _entries[existingIdx] is AssistantMessageEntry) {
          final prev = _entries[existingIdx] as AssistantMessageEntry;
          _entries[existingIdx] = AssistantMessageEntry(
            id: prev.id,
            turnId: prev.turnId,
            seq: ev.seq,
            tsMs: prev.tsMs,
            itemId: prev.itemId,
            text: finalText.isNotEmpty ? finalText : prev.text,
            completed: true,
            modelId: modelId ?? prev.modelId,
            reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
          );
        } else {
          _messageIndexByKey[key] = _entries.length;
          _entries.add(
            AssistantMessageEntry(
              id: 'msg:$key',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              itemId: ev.itemId,
              text: finalText,
              completed: true,
              modelId: modelId,
              reasoningEffort: resolvedEffort,
            ),
          );
        }

      case 'tool.started':
        final callId = WorkEventReducer._extractCallId(ev, fallback: ev.eventId);
        final kind = asStr(p['kind'] ?? p['category'], 'shell');
        final defaultRisk = WorkEventReducer._isReadOnlyKind(kind) ? WorkRiskLevel.l0 : WorkRiskLevel.l1;
        final riskLevel = p['risk_level'] != null || p['riskLevel'] != null
            ? WorkRiskLevel.fromWire(p['risk_level'] ?? p['riskLevel'], defaultRisk)
            : defaultRisk;
        final title = asStr(p['title'] ?? p['name'], kind);
        final argsPreview = asStr(p['args_preview'] ?? p['argsPreview'] ?? p['command']);
        final args = asMap(p['args']);
        if (_toolLocByCallId.containsKey(callId)) {
          _applyToolCallUpdate(
            callId,
            (existing) => existing.copyWith(
              kind: kind,
              title: title.isNotEmpty ? title : existing.title,
              argsPreview: argsPreview.isNotEmpty ? argsPreview : existing.argsPreview,
              args: args.isNotEmpty ? args : existing.args,
              riskLevel: riskLevel,
            ),
          );
          break;
        }
        final call = WorkToolCall(
          callId: callId,
          itemId: ev.itemId,
          turnId: ev.turnId,
          kind: kind,
          title: title,
          argsPreview: argsPreview,
          args: args,
          riskLevel: riskLevel,
          startedAtMs: ev.tsMs,
          parentCallId: asStrOrNull(p['parent_call_id'] ?? p['parentCallId']),
          seq: ev.seq,
        );

        if (call.isReadOnlyExploration) {
          if (_entries.isNotEmpty && _entries.last is ExplorationGroupEntry) {
            final prevEntry = _entries.last as ExplorationGroupEntry;
            if (prevEntry.turnId == null || ev.turnId == null || prevEntry.turnId == ev.turnId) {
              final updatedCalls = [...prevEntry.group.calls, call];
              _entries[_entries.length - 1] = ExplorationGroupEntry(
                id: prevEntry.id,
                turnId: prevEntry.turnId ?? ev.turnId,
                seq: ev.seq,
                tsMs: prevEntry.tsMs,
                group: WorkExplorationGroup(
                  id: prevEntry.group.id,
                  turnId: prevEntry.group.turnId ?? ev.turnId,
                  calls: updatedCalls,
                  startedAtMs: prevEntry.group.startedAtMs,
                  completedAtMs: prevEntry.group.completedAtMs,
                ),
              );
              _toolLocByCallId[callId] = _ToolLocation(_entries.length - 1, updatedCalls.length - 1);
              break;
            }
          }
          final groupId = 'explore:${ev.seq}:$callId';
          _entries.add(
            ExplorationGroupEntry(
              id: groupId,
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              group: WorkExplorationGroup(id: groupId, turnId: ev.turnId, calls: [call], startedAtMs: ev.tsMs),
            ),
          );
          _toolLocByCallId[callId] = _ToolLocation(_entries.length - 1, 0);
        } else {
          _entries.add(ToolCallEntry(id: 'tool:$callId', turnId: ev.turnId, seq: ev.seq, tsMs: ev.tsMs, call: call));
          _toolLocByCallId[callId] = _ToolLocation(_entries.length - 1, null);
        }

      case 'tool.output_delta':
      case 'tool.delta':
        final callId = WorkEventReducer._extractCallId(ev);
        final chunk = asStr(p['chunk'] ?? p['delta'] ?? p['text']);
        final stream = asStr(p['stream'], 'stdout');
        final truncated = asBool(p['truncated']);
        _applyToolCallUpdate(callId, (existing) {
          if (stream == 'stderr') {
            return existing.copyWith(stderr: '${existing.stderr}$chunk', truncated: existing.truncated || truncated);
          }
          return existing.copyWith(output: '${existing.output}$chunk', truncated: existing.truncated || truncated);
        });

      case 'tool.completed':
      case 'tool.done':
        final itemType = asStr(asMap(p['item'])['type']).trim().toLowerCase();
        if (itemType == 'usermessage' || itemType == 'user_message') break;
        final callId = WorkEventReducer._extractCallId(ev);
        final exitCode = asIntOrNull(p['exit_code'] ?? p['exitCode']);
        final rawStatus = asStr(p['status']);
        final explicitOrExitError = asBool(p['is_error'] ?? p['isError']) || (exitCode != null && exitCode != 0);
        final status = WorkToolCall.normalizeTerminalStatus(rawStatus, isError: explicitOrExitError);
        final isError =
            explicitOrExitError ||
            status == 'failed' ||
            status == 'denied' ||
            status == 'declined' ||
            status == 'cancelled';
        final durationMs = asIntOrNull(p['duration_ms'] ?? p['durationMs']);
        final summary = asStrOrNull(p['summary']);
        final fullOutput = asStrOrNull(p['output']);
        _applyToolCallUpdate(callId, (existing) {
          final trimmedFull = fullOutput?.trim() ?? '';
          final trimmedStderr = existing.stderr.trim();
          final isDupStderr =
              isError && trimmedFull.isNotEmpty && trimmedStderr.isNotEmpty && trimmedFull == trimmedStderr;
          final nextOutput = (fullOutput != null && fullOutput.isNotEmpty && !isDupStderr)
              ? fullOutput
              : existing.output;
          return existing.copyWith(
            status: status,
            isError: isError,
            exitCode: exitCode ?? existing.exitCode,
            durationMs: durationMs ?? (ev.tsMs - existing.startedAtMs).clamp(0, 1 << 30),
            summary: summary ?? existing.summary,
            output: nextOutput,
            completedAtMs: ev.tsMs,
          );
        });

      case 'approval.requested':
        var req = WorkApprovalRequest.fromJson(p, sessionId: ev.sessionId, seq: ev.seq);
        final pre = req.approvalId.isEmpty ? null : _preResolvedApprovals.remove(req.approvalId);
        if (pre != null) {
          req = req.copyWith(
            resolved: true,
            decision: pre.decision,
            resolvedByDevice: pre.resolvedBy,
            resolvedNote: pre.note,
          );
        }
        _approvalsById[req.approvalId] = req;
        _approvalsDirty = true;
        final existingIdx = _approvalEntryIndex[req.approvalId];
        final entry = ApprovalEntry(
          id: 'approval:${req.approvalId}',
          turnId: ev.turnId ?? req.turnId,
          seq: ev.seq,
          tsMs: ev.tsMs,
          request: req,
        );
        if (existingIdx != null) {
          _entries[existingIdx] = entry;
        } else {
          _approvalEntryIndex[req.approvalId] = _entries.length;
          _entries.add(entry);
        }
        if (!req.resolved) {
          _sessionState = req.isUserInput ? WorkSessionState.waitingInput : WorkSessionState.waitingApproval;
        }

      case 'approval.resolved':
        final approvalId = asStr(p['approval_id'] ?? p['approvalId']);
        final decision = WorkApprovalDecision.fromWire(p['decision']);
        final resolvedBy = asStrOrNull(p['resolved_by_device'] ?? p['resolved_by'] ?? p['resolvedByDevice']);
        final note = asStrOrNull(p['auto_reviewer_note'] ?? p['note'] ?? p['feedback']);
        final existing = _approvalsById[approvalId];
        if (existing != null) {
          final updated = existing.copyWith(
            resolved: true,
            decision: decision,
            resolvedByDevice: resolvedBy,
            resolvedNote: note,
          );
          _approvalsById[approvalId] = updated;
          _approvalsDirty = true;
          final idx = _approvalEntryIndex[approvalId];
          if (idx != null) {
            _entries[idx] = ApprovalEntry(
              id: 'approval:$approvalId',
              turnId: updated.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              request: updated,
            );
          }
        } else if (approvalId.isNotEmpty) {
          _preResolvedApprovals.remove(approvalId);
          _preResolvedApprovals[approvalId] = (decision: decision, resolvedBy: resolvedBy, note: note);
          if (_preResolvedApprovals.length > _kMaxPreResolvedApprovals) {
            _preResolvedApprovals.remove(_preResolvedApprovals.keys.first);
          }
        }
        if ((_sessionState == WorkSessionState.waitingApproval || _sessionState == WorkSessionState.waitingInput) &&
            _approvalsById.values.every((a) => a.resolved)) {
          _sessionState = WorkSessionState.running;
        }

      case 'file.diff_updated':
      case 'file.diff':
        final hasFilesList = p['files'] is List;
        final isSummaryOnly = !hasFilesList && p['path'] == null;
        final replaceAll = asBool(p['_replace_all']);
        final autoRefreshed = asBool(p['_auto_refreshed']);
        final files = <WorkDiffFile>[];
        if (hasFilesList) {
          files.addAll(mapList(p['files'], WorkDiffFile.fromJson));
        } else if (p['path'] != null) {
          files.add(WorkDiffFile.fromJson(p));
        }
        if (replaceAll || (autoRefreshed && hasFilesList && files.isEmpty)) {
          _diffsByPath.clear();
          _diffsDirty = true;
          if (files.isEmpty) {
            _explicitFilesChanged = 0;
            _explicitAdditions = 0;
            _explicitDeletions = 0;
          }
        }
        for (final file in files) {
          _diffsByPath[file.path] = file;
          _diffsDirty = true;
        }
        final hasExplicitFilesChanged = p.containsKey('files_changed') || p.containsKey('filesChanged');
        final hasExplicitAdd =
            p.containsKey('total_additions') ||
            p.containsKey('totalAdditions') ||
            ((hasFilesList || isSummaryOnly) && p.containsKey('additions'));
        final hasExplicitDel =
            p.containsKey('total_deletions') ||
            p.containsKey('totalDeletions') ||
            ((hasFilesList || isSummaryOnly) && p.containsKey('deletions'));
        final hasExplicitSummary = hasExplicitFilesChanged || hasExplicitAdd || hasExplicitDel;
        if (hasExplicitSummary) {
          if (hasExplicitFilesChanged) {
            _explicitFilesChanged = asIntOrNull(p['files_changed'] ?? p['filesChanged']);
            _diffsDirty = true;
          }
          if (hasExplicitAdd) {
            _explicitAdditions = asIntOrNull(
              p['total_additions'] ?? p['totalAdditions'] ?? ((hasFilesList || isSummaryOnly) ? p['additions'] : null),
            );
            _diffsDirty = true;
          }
          if (hasExplicitDel) {
            _explicitDeletions = asIntOrNull(
              p['total_deletions'] ?? p['totalDeletions'] ?? ((hasFilesList || isSummaryOnly) ? p['deletions'] : null),
            );
            _diffsDirty = true;
          }
        } else if (files.isNotEmpty) {
          _explicitFilesChanged = null;
          _explicitAdditions = null;
          _explicitDeletions = null;
          _diffsDirty = true;
        }
        if (files.isNotEmpty) {
          final rawBlast = asMapOrNull(p['blast_radius'] ?? p['blastRadius']);
          final blast = rawBlast == null ? null : WorkBlastRadius.fromJson(rawBlast);
          final checkpointId = asStrOrNull(p['checkpoint_id'] ?? p['checkpointId']);
          _entries.add(
            DiffSummaryEntry(
              id: 'diff:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              files: files,
              checkpointId: checkpointId,
              blastRadius: blast,
            ),
          );
        }

      case 'checkpoint.created':
        _checkpoints.add(
          WorkCheckpoint.fromJson({...p, if (ev.turnId != null) 'turn_id': ev.turnId, 'created_at_ms': ev.tsMs}),
        );
        _checkpointsDirty = true;

      case 'artifact.updated':
      case 'artifact.created':
        final artifact = WorkArtifact.fromJson(p);
        _artifactsById[artifact.artifactId] = artifact;
        _artifactsDirty = true;
        final idx = _artifactEntryIndex[artifact.artifactId];
        final entry = ArtifactEntry(
          id: 'artifact:${artifact.artifactId}',
          turnId: ev.turnId,
          seq: ev.seq,
          tsMs: ev.tsMs,
          artifact: artifact,
        );
        if (idx != null) {
          _entries[idx] = entry;
        } else {
          _artifactEntryIndex[artifact.artifactId] = _entries.length;
          _entries.add(entry);
        }

      case 'preview.port_detected':
      case 'preview.port_opened':
        final port = WorkPreviewPort.fromJson(p, openedAtMs: ev.tsMs);
        _previewPortsById[port.previewId] = port;
        _previewPortsDirty = true;
        final idx = _previewEntryIndex[port.previewId];
        final entry = PreviewPortEntry(
          id: 'preview:${port.previewId}',
          turnId: ev.turnId,
          seq: ev.seq,
          tsMs: ev.tsMs,
          preview: port,
        );
        if (idx != null) {
          _entries[idx] = entry;
        } else {
          _previewEntryIndex[port.previewId] = _entries.length;
          _entries.add(entry);
        }

      case 'preview.port_closed':
        final id = asStr(p['preview_id'] ?? p['previewId'], 'port-${asInt(p['port'])}');
        final existing = _previewPortsById[id];
        if (existing != null) {
          final closed = existing.copyWith(open: false);
          _previewPortsById[id] = closed;
          _previewPortsDirty = true;
          final idx = _previewEntryIndex[id];
          if (idx != null) {
            _entries[idx] = PreviewPortEntry(
              id: 'preview:$id',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              preview: closed,
            );
          }
        }

      case 'terminal.chunk':
        final dataB64 = asStr(p['data_b64'] ?? p['dataB64']);
        if (dataB64.isNotEmpty) {
          try {
            _terminalBuf.write(utf8.decode(base64Decode(dataB64), allowMalformed: true));
          } catch (_) {
            _terminalBuf.write(dataB64);
          }
        } else {
          _terminalBuf.write(asStr(p['data'] ?? p['chunk']));
        }
        _terminalDirty = true;

      case 'usage.metrics':
      case 'cost.metrics':
        _totalInputTokens += asInt(p['input_tokens'] ?? p['inputTokens'] ?? p['input']);
        _totalOutputTokens += asInt(p['output_tokens'] ?? p['outputTokens'] ?? p['output']);
        _totalCachedTokens += asInt(p['cached_tokens'] ?? p['cachedTokens'] ?? p['cached']);
        _estimatedUsd += asDouble(p['estimated_usd'] ?? p['estimatedUsd'] ?? p['estimated_cost_usd']);

      case 'system.notice':
        var msg = WorkEventReducer._extractErrorMessage(p['message']);
        if (msg.isEmpty) msg = WorkEventReducer._extractErrorMessage(p['error']);
        if (msg.trim().isEmpty) break;
        final code = asStrOrNull(p['code'])?.trim();
        if (code == 'worker_idle_sleep' ||
            msg.toLowerCase().contains('entered idle sleep to conserve memory') ||
            _isLegacyMultiAgentDeprecation(msg)) {
          break;
        }
        final isRetrying = code == 'codex_retrying' || asBool(p['will_retry']);
        final severity = asStr(p['severity'], isRetrying ? 'warning' : 'info');
        if (isRetrying) {
          final turnKey = ev.turnId?.trim() ?? '';
          final existingIdx = _retryingNoticeIndexByTurn[turnKey];
          final notice = SystemNoticeEntry(
            id: 'notice:retry:$turnKey',
            turnId: ev.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            severity: severity,
            message: msg,
            code: code ?? 'codex_retrying',
          );
          if (existingIdx != null && !_suppressedEntryIndices.contains(existingIdx)) {
            _entries[existingIdx] = notice;
            _retryingNoticeIndexByTurn.remove(turnKey);
            _retryingNoticeIndexByTurn[turnKey] = existingIdx;
          } else {
            _retryingNoticeIndexByTurn[turnKey] = _entries.length;
            _entries.add(notice);
          }
          break;
        }
        _addNotice(
          SystemNoticeEntry(
            id: 'notice:${ev.eventId}',
            turnId: ev.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            severity: severity,
            message: msg,
            code: code,
          ),
        );

      case 'agent.spawned':
      case 'agent.updated':
      case 'agent.output':
      case 'agent.completed':
      case 'agent.failed':
        final merged = WorkEventReducer._mergeAgentEvent(
          ev,
          _agentsById,
          activeReasoningEffort: _activeReasoningEffort,
        );
        final agentId = merged.agent.agentId;
        _agentsById[agentId] = merged.agent;
        _agentsDirty = true;
        _agentLogsById.putIfAbsent(agentId, () => <WorkAgentLogStep>[]).add(merged.logStep);
        _dirtyAgentLogKeys.add(agentId);
        if (ev.type == 'agent.spawned' || ev.type == 'agent.completed' || ev.type == 'agent.failed') {
          _entries.add(
            AgentActivityEntry(
              id: 'agent:${ev.eventId}',
              turnId: ev.turnId ?? (merged.agent.turnId.isEmpty ? null : merged.agent.turnId),
              seq: ev.seq,
              tsMs: ev.tsMs,
              agent: merged.agent,
              eventType: ev.type,
              message: merged.eventMessage,
            ),
          );
        }
    }
  }
}

class _ToolLocation {
  const _ToolLocation(this.entryIndex, this.groupCallIndex);

  final int entryIndex;
  final int? groupCallIndex;
}
