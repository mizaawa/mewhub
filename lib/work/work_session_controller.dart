import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../ai/provider_config.dart';
import '../core/i18n.dart';
import '../core/net.dart';
import '../core/util.dart';
import '../data/database.dart';
import '../data/settings.dart';
import '../state/background_generation.dart';
import 'work_crypto.dart';
import 'work_event_reducer.dart';
import 'work_models.dart';
import 'work_transport.dart';

const Set<String> _kLegacySyntheticUltraAgentIds = {'coordinator', 'researcher', 'planner', 'coder', 'verifier'};

const Set<String> _kLegacySyntheticUltraDescriptions = {
  'scan workspace structure and git state',
  'scan workspace structure, stack markers, and git state',
  'draft structured execution plan',
  'inspect git diff and status on turn completion',
  'inspect git status and diff on turn completion',
  'orchestrating parallel sub-agents',
  'executing primary worker turn',
  'waiting for coder turn completion',
  'workspace scan completed',
  'workspace scan cancelled',
  'scanning repository files',
  'finalizing background scan',
  'synthesizing plan from scan',
  'plan ready',
  'checking git status and diff',
  'verification finished',
  'verification cancelled',
  'skipped due to turn failure',
  'all ultra sub-agents finished',
  'orchestration stopped',
  'code turn completed',
  'code turn failed',
  'running turn',
};

bool _isPrimarySessionAgentRecord(WorkAgentInfo agent) {
  if (agent.parentAgentId.trim().isNotEmpty) return false;
  final id = agent.agentId.trim().toLowerCase();
  return id == 'agent_main' || id == 'primary' || id == 'main';
}

/// Returns true when [agent] represents a genuine sub-agent invoked in
/// [currentSessionId] rather than a primary thread wrapper, a cross-session
/// record, or a legacy persisted synthetic Ultra placeholder.
bool isDisplayableSubagent(WorkAgentInfo agent, {String? currentSessionId}) {
  if (_isPrimarySessionAgentRecord(agent)) return false;
  final sid = currentSessionId?.trim() ?? '';
  final agentSid = agent.sessionId.trim();
  if (sid.isNotEmpty && agentSid.isNotEmpty && agentSid != sid) return false;
  final id = agent.agentId.trim().toLowerCase();
  if (_kLegacySyntheticUltraAgentIds.contains(id)) {
    final summary = agent.taskSummary.trim().toLowerCase();
    final action = agent.currentAction.trim().toLowerCase();
    final prompt = agent.prompt.trim().toLowerCase();
    if (_kLegacySyntheticUltraDescriptions.contains(summary) ||
        _kLegacySyntheticUltraDescriptions.contains(action) ||
        _kLegacySyntheticUltraDescriptions.contains(prompt) ||
        prompt.startsWith('scan workspace structure, stack markers, and git state at ')) {
      return false;
    }
  }
  return true;
}

/// Reactive controller for a single remote Work Mode session.
///
/// Manages SQLite event persistence, deterministic projection through
/// [WorkEventReducer], offline [WorkOutboxItem] queueing with FIFO replay,
/// `usage.metrics` attribution into `usage_stats(source: 'work')`, and
/// mobile background-generation lifetime hooks.
class WorkSessionController extends ChangeNotifier {
  WorkSessionController({
    required this._session,
    required this._db,
    required this._transportProvider,
    this._onSessionChanged,
    this._modelRefNormalizer,
    this._onModelUsed,
  });

  final AppDatabase _db;
  final WorkTransportClient? Function() _transportProvider;
  final void Function(WorkSession updated)? _onSessionChanged;
  final String Function(String ref)? _modelRefNormalizer;
  final void Function(String modelRef)? _onModelUsed;

  static const Duration _kSessionSaveDebounce = Duration(milliseconds: 350);
  static const Duration _kNotifyCoalesceInterval = Duration(milliseconds: 16);
  static const Duration _kLinuxNotifyCoalesceInterval = Duration(milliseconds: 33);
  static const Duration _kGapRecoveryDebounce = Duration(milliseconds: 250);
  static const Duration _kGapRecoveryCooldown = Duration(seconds: 15);
  static const int _kMaxGapRecoveryAttempts = 2;
  static const int _kRecentCatchUpWindow = 200;

  static Duration get _notifyCoalesceInterval => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux
      ? _kLinuxNotifyCoalesceInterval
      : _kNotifyCoalesceInterval;

  WorkSession _session;
  final List<WorkEvent> _events = [];
  final Set<int> _seenSeqs = {};
  final Set<String> _recordedUsageEventIds = {};
  final WorkEventReducerAccumulator _reducerAccumulator = WorkEventReducerAccumulator();
  List<WorkOutboxItem> _pendingOutbox = const [];
  List<WorkQueuedMessage> _cloudQueue = const [];
  bool _hasLoadedCloudQueue = false;
  List<WorkAgentInfo> _remoteAgents = const [];
  List<WorkDiffFile> _remoteDiffs = const [];
  WorkDiffSummary? _remoteDiffSummary;
  bool _hasRemoteDiffs = false;
  WorkReducedState _state = const WorkReducedState();
  WorkReasoningEffort? _reasoningEffortOverride;
  WorkExecutionTier? _executionTierOverride;
  String? _modelRefOverride;
  WorkApprovalPolicy? _approvalPolicyOverride;
  WorkApprovalPolicy? _lastCommittedPolicy;
  WorkReasoningEffort? _lastCommittedEffort;
  WorkExecutionTier? _lastCommittedTier;
  String? _lastCommittedModelRef;
  int _policyGen = 0;
  int _effortTierGen = 0;
  int _modelGen = 0;
  WorkApprovalPolicy? _pendingPatchPolicy;
  WorkReasoningEffort? _pendingPatchEffort;
  bool _pendingPatchSyncEffort = false;
  WorkExecutionTier? _pendingPatchTier;
  String? _pendingPatchModelRef;
  bool _patchDrainActive = false;
  final List<({int modelGen, Completer<void> completer})> _modelPatchWaiters = [];
  final Set<String> _locallyEvictedApprovalIds = {};
  String? _staleApprovalNotice;
  int? _activeTurnStartedAtMs;
  int _diffRefreshSeq = 0;
  String? _lastError;
  WorkSessionState? _remoteTerminalStateOverride;
  int _remoteOverrideSeq = 0;
  bool _remoteZeroActiveAgentsOverride = false;
  bool _loaded = false;
  bool _hydratingState = false;
  bool _backgroundActive = false;
  bool _disposed = false;
  bool _flushingOutbox = false;
  Future<int>? _hydrating;
  Timer? _sessionSaveTimer;
  bool _sessionSaveDirty = false;
  Timer? _notifyThrottleTimer;
  bool _notifyPending = false;
  Timer? _gapRecoveryTimer;
  int? _pendingGapAfterSeq;
  bool _gapRecoveryInFlight = false;
  final Map<int, ({int attempts, DateTime lastAttempt})> _gapRecoveryHistory = {};
  String? _lastTerminalCatchUpKey;
  DateTime? _lastTerminalCatchUpAt;

  WorkSession get session => _session;
  List<WorkEvent> get events => List<WorkEvent>.unmodifiable(_events);
  List<WorkOutboxItem> get pendingOutbox => List<WorkOutboxItem>.unmodifiable(_pendingOutbox);
  List<WorkQueuedMessage> get cloudQueue => List<WorkQueuedMessage>.unmodifiable(_cloudQueue);
  WorkReducedState get state => _state;
  String? get lastError => _lastError;

  /// Consumes a one-shot non-error notice raised when a stale approval was
  /// reconciled locally after the daemon reported it was no longer pending.
  String? consumeStaleApprovalNotice() {
    final notice = _staleApprovalNotice;
    _staleApprovalNotice = null;
    return notice;
  }

  bool get isLoaded => _loaded;
  bool get isHydrating => _hydratingState;
  DateTime? get activeTurnStartedAt =>
      _activeTurnStartedAtMs == null ? null : DateTime.fromMillisecondsSinceEpoch(_activeTurnStartedAtMs!);

  List<WorkTimelineEntry> get entries => _state.entries;
  List<WorkPlanStep> get planSteps => _state.planSteps;
  List<WorkApprovalRequest> get pendingApprovals => _state.pendingApprovals;
  List<WorkDiffFile> get diffs => _hasRemoteDiffs ? List<WorkDiffFile>.unmodifiable(_remoteDiffs) : _state.diffs;
  List<WorkPreviewPort> get previewPorts => _state.previewPorts;
  List<WorkArtifact> get artifacts => _state.artifacts;
  List<WorkCheckpoint> get checkpoints => _state.checkpoints;
  Map<String, List<WorkAgentLogStep>> get agentLogsById => _state.agentLogsById;
  List<WorkAgentLogStep> agentLogsFor(String agentId) => _state.agentLogsById[agentId] ?? const [];

  List<WorkAgentInfo> get agents {
    final List<WorkAgentInfo> combined;
    if (_remoteAgents.isEmpty) {
      combined = _state.agents;
    } else if (_state.agents.isEmpty) {
      combined = _remoteAgents;
    } else {
      final merged = <String, WorkAgentInfo>{for (final a in _remoteAgents) a.agentId: a};
      for (final a in _state.agents) {
        final prev = merged[a.agentId];
        if (prev == null || a.updatedAtMs >= prev.updatedAtMs) {
          merged[a.agentId] = a;
        }
      }
      combined = merged.values.toList()
        ..sort((a, b) {
          final cmp = a.startedAtMs.compareTo(b.startedAtMs);
          return cmp != 0 ? cmp : a.agentId.compareTo(b.agentId);
        });
    }
    return List<WorkAgentInfo>.unmodifiable(
      combined.where((a) => isDisplayableSubagent(a, currentSessionId: _session.id)),
    );
  }

  int get activeAgentCount {
    if (_remoteZeroActiveAgentsOverride ||
        (_remoteTerminalStateOverride != null && !_remoteTerminalStateOverride!.isActive)) {
      return 0;
    }
    final currentAgents = agents;
    if (currentAgents.isNotEmpty) {
      return currentAgents.where((a) => a.isActive).length;
    }
    if (_events.isNotEmpty || _remoteAgents.isNotEmpty) {
      return 0;
    }
    return _session.activeAgentCount;
  }

  int get totalFilesChanged {
    if (_hasRemoteDiffs && _remoteDiffSummary != null) return _remoteDiffSummary!.filesChanged;
    if (_state.diffs.isNotEmpty || _state.totalFilesChanged > 0) return _state.totalFilesChanged;
    return _session.filesChanged;
  }

  int get totalAdditions {
    if (_hasRemoteDiffs && _remoteDiffSummary != null) return _remoteDiffSummary!.additions;
    if (_state.diffs.isNotEmpty || _state.totalAdditions > 0) return _state.totalAdditions;
    return _session.additions;
  }

  int get totalDeletions {
    if (_hasRemoteDiffs && _remoteDiffSummary != null) return _remoteDiffSummary!.deletions;
    if (_state.diffs.isNotEmpty || _state.totalDeletions > 0) return _state.totalDeletions;
    return _session.deletions;
  }

  String get activeReasoningEffort {
    final override = _reasoningEffortOverride;
    if (override != null) return override.wire;
    final raw = _state.activeReasoningEffort.trim();
    if (raw.isNotEmpty) return WorkReasoningEffort.fromWire(raw, _session.reasoningEffort).wire;
    return _session.reasoningEffort.wire;
  }

  WorkSessionState get sessionState {
    if (!_reducerAccumulator.hasAppliedEvent && _events.isEmpty && _pendingOutbox.isEmpty) {
      return _remoteTerminalStateOverride ?? _session.state;
    }
    return _remoteTerminalStateOverride ?? _state.sessionState;
  }

  int get totalInputTokens => _state.totalInputTokens;
  int get totalOutputTokens => _state.totalOutputTokens;
  double get estimatedUsd => _state.estimatedUsd;
  int get lastSeq => _state.lastSeq > _session.lastAckedSeq ? _state.lastSeq : _session.lastAckedSeq;
  String get terminalOutput => _state.terminalOutput;

  bool get isRunning => sessionState.isActive;
  bool get hasPendingApprovals => pendingApprovals.isNotEmpty;
  bool get hasQueuedOffline => _pendingOutbox.isNotEmpty;

  String _normalizeModelRef(String ref) {
    final trimmed = ref.trim();
    if (trimmed.isEmpty) return '';
    return _modelRefNormalizer == null ? trimmed : _modelRefNormalizer(trimmed);
  }

  /// Updates non-cursor session metadata synced from the remote node without
  /// discarding locally reduced timeline state or advancing `lastAckedSeq`.
  void mergeRemoteMetadata(WorkSession remote) {
    if (_disposed || remote.id != _session.id) return;
    final nextLastCompletedSeq = remote.lastCompletedSeq > _session.lastCompletedSeq
        ? remote.lastCompletedSeq
        : _session.lastCompletedSeq;
    final nextLastCompletedAtMs = remote.lastCompletedSeq > _session.lastCompletedSeq
        ? remote.lastCompletedAtMs
        : (remote.lastCompletedAtMs > _session.lastCompletedAtMs
              ? remote.lastCompletedAtMs
              : _session.lastCompletedAtMs);
    final nextLastReadSeq = remote.lastReadSeq > _session.lastReadSeq ? remote.lastReadSeq : _session.lastReadSeq;
    final nextLastReadAtMs = remote.lastReadSeq > _session.lastReadSeq
        ? remote.lastReadAtMs
        : (remote.lastReadAtMs > _session.lastReadAtMs ? remote.lastReadAtMs : _session.lastReadAtMs);
    final nextArchived = remote.archived;
    final nextQueuedCount = _hasLoadedCloudQueue ? _cloudQueue.length : remote.queuedCount;
    final pendingPolicy = _approvalPolicyOverride;
    final nextApprovalPolicy = pendingPolicy ?? remote.approvalPolicy;
    if (pendingPolicy != null &&
        !_patchDrainActive &&
        _pendingPatchPolicy == null &&
        remote.approvalPolicy == pendingPolicy) {
      _approvalPolicyOverride = null;
      _lastCommittedPolicy = remote.approvalPolicy;
    } else if (pendingPolicy == null) {
      _lastCommittedPolicy = remote.approvalPolicy;
    }
    final pendingEffort = _reasoningEffortOverride;
    final nextReasoningEffort = pendingEffort ?? remote.reasoningEffort;
    if (pendingEffort != null &&
        !_patchDrainActive &&
        _pendingPatchEffort == null &&
        remote.reasoningEffort == pendingEffort) {
      _reasoningEffortOverride = null;
      _lastCommittedEffort = remote.reasoningEffort;
    } else if (pendingEffort == null) {
      _lastCommittedEffort = remote.reasoningEffort;
    }
    final pendingTier = _executionTierOverride;
    final nextExecutionTier = pendingTier ?? remote.executionTier;
    if (pendingTier != null && !_patchDrainActive && _pendingPatchTier == null && remote.executionTier == pendingTier) {
      _executionTierOverride = null;
      _lastCommittedTier = remote.executionTier;
    } else if (pendingTier == null) {
      _lastCommittedTier = remote.executionTier;
    }
    final pendingModel = _modelRefOverride;
    final nextModelRef = pendingModel ?? remote.modelRef;
    if (pendingModel != null &&
        !_patchDrainActive &&
        _pendingPatchModelRef == null &&
        remote.modelRef == pendingModel) {
      _modelRefOverride = null;
      _lastCommittedModelRef = remote.modelRef;
    } else if (pendingModel == null) {
      _lastCommittedModelRef = remote.modelRef;
    }
    final nextWorkspaceName = (remote.isNoProject || remote.workspacePath != _session.workspacePath)
        ? remote.workspaceName
        : (remote.workspaceName.isNotEmpty ? remote.workspaceName : _session.workspaceName);
    final keepLocalTitle = remote.isDefaultPlaceholderTitle && !_session.isDefaultPlaceholderTitle;
    final nextTitle = keepLocalTitle ? _session.title : remote.title;
    final nextHasHistory = (remote.hasHistory == true || _session.hasHistory == true) ? true : remote.hasHistory;
    final nextTitleSource = keepLocalTitle
        ? (_session.titleSource.isNotEmpty ? _session.titleSource : remote.titleSource)
        : (remote.titleSource.isNotEmpty ? remote.titleSource : _session.titleSource);
    final prevState = _session.state;
    final prevActiveAgentCount = _session.activeAgentCount;
    final prevEffectiveState = sessionState;
    final prevEffectiveActiveAgents = activeAgentCount;
    var overrideChanged = false;
    var updateStateFromRemote = _events.isEmpty;
    var updateAgentsFromRemote = _events.isEmpty;

    final remoteUpdatedMs = remote.updatedAt.millisecondsSinceEpoch;
    final localUpdatedMs = _session.updatedAt.millisecondsSinceEpoch;
    final localActive = _state.sessionState.isActive || _session.state.isActive;
    final hasRunningLocalEntries = _hasRunningLocalEntries();
    final remoteAuthoritativeTerminal =
        !remote.state.isActive &&
        (localActive || hasRunningLocalEntries) &&
        _pendingOutbox.isEmpty &&
        (remote.lastCompletedSeq > _session.lastCompletedSeq ||
            (_state.lastSeq > 0 && remote.lastCompletedSeq >= _state.lastSeq) ||
            remoteUpdatedMs > localUpdatedMs ||
            (!_reducerAccumulator.hasAppliedEvent && _events.isEmpty));

    var shouldCatchUpFromRemote = false;
    if (remoteAuthoritativeTerminal) {
      final nextOverrideSeq = math.max(remote.lastAckedSeq, remote.lastCompletedSeq);
      final nextZeroAgents = remote.activeAgentCount == 0;
      if (_remoteTerminalStateOverride != remote.state ||
          _remoteOverrideSeq != nextOverrideSeq ||
          _remoteZeroActiveAgentsOverride != nextZeroAgents) {
        overrideChanged = true;
      }
      _remoteTerminalStateOverride = remote.state;
      _remoteOverrideSeq = nextOverrideSeq;
      _remoteZeroActiveAgentsOverride = nextZeroAgents;
      updateStateFromRemote = true;
      updateAgentsFromRemote = true;
      final transport = _transportProvider();
      if (transport != null && transport.isConnected) {
        final now = DateTime.now();
        final key = '${_state.lastSeq}:${remote.lastCompletedSeq}';
        final recentlyAttempted =
            _lastTerminalCatchUpKey == key &&
            _lastTerminalCatchUpAt != null &&
            now.difference(_lastTerminalCatchUpAt!) < _kGapRecoveryCooldown;
        if (overrideChanged || !recentlyAttempted) {
          _lastTerminalCatchUpKey = key;
          _lastTerminalCatchUpAt = now;
          shouldCatchUpFromRemote = true;
        }
      }
    } else if (_events.isNotEmpty &&
        !remote.state.isActive &&
        !_state.sessionState.isActive &&
        remote.activeAgentCount == 0 &&
        _session.activeAgentCount > 0) {
      if (!_remoteZeroActiveAgentsOverride) {
        overrideChanged = true;
      }
      _remoteZeroActiveAgentsOverride = true;
      updateAgentsFromRemote = true;
    } else if (remote.state.isActive && (remote.lastAckedSeq > _state.lastSeq || remoteUpdatedMs > localUpdatedMs)) {
      if (_remoteTerminalStateOverride != null || _remoteZeroActiveAgentsOverride || _remoteOverrideSeq != 0) {
        overrideChanged = true;
      }
      _remoteTerminalStateOverride = null;
      _remoteZeroActiveAgentsOverride = false;
      _remoteOverrideSeq = 0;
    }

    final nextState = updateStateFromRemote ? remote.state : _session.state;
    final nextActiveAgentCount = updateAgentsFromRemote ? remote.activeAgentCount : _session.activeAgentCount;

    final changed =
        _session.title != nextTitle ||
        _session.hasHistory != nextHasHistory ||
        _session.titleSource != nextTitleSource ||
        _session.workspacePath != remote.workspacePath ||
        _session.workspaceName != nextWorkspaceName ||
        _session.gitBranch != remote.gitBranch ||
        _session.worktreePath != remote.worktreePath ||
        _session.modelRef != nextModelRef ||
        _session.approvalPolicy != nextApprovalPolicy ||
        _session.reasoningEffort != nextReasoningEffort ||
        _session.executionTier != nextExecutionTier ||
        _session.engineId != remote.engineId ||
        _session.pinned != remote.pinned ||
        _session.lastPreview != remote.lastPreview ||
        _session.activeAgentCount != nextActiveAgentCount ||
        _session.filesChanged != remote.filesChanged ||
        _session.additions != remote.additions ||
        _session.deletions != remote.deletions ||
        _session.lastCompletedSeq != nextLastCompletedSeq ||
        _session.lastCompletedAtMs != nextLastCompletedAtMs ||
        _session.lastReadSeq != nextLastReadSeq ||
        _session.lastReadAtMs != nextLastReadAtMs ||
        _session.queuedCount != nextQueuedCount ||
        _session.archived != nextArchived ||
        _session.state != nextState;
    _session = _session.copyWith(
      workspacePath: remote.workspacePath,
      workspaceName: nextWorkspaceName,
      gitBranch: remote.gitBranch,
      worktreePath: remote.worktreePath,
      title: nextTitle,
      hasHistory: nextHasHistory,
      titleSource: nextTitleSource,
      modelRef: nextModelRef,
      approvalPolicy: nextApprovalPolicy,
      reasoningEffort: nextReasoningEffort,
      executionTier: nextExecutionTier,
      engineId: remote.engineId,
      pinned: remote.pinned,
      lastPreview: remote.lastPreview.isNotEmpty ? remote.lastPreview : _session.lastPreview,
      activeAgentCount: nextActiveAgentCount,
      filesChanged: _events.isEmpty ? remote.filesChanged : _session.filesChanged,
      additions: _events.isEmpty ? remote.additions : _session.additions,
      deletions: _events.isEmpty ? remote.deletions : _session.deletions,
      lastCompletedSeq: nextLastCompletedSeq,
      lastCompletedAtMs: nextLastCompletedAtMs,
      lastReadSeq: nextLastReadSeq,
      lastReadAtMs: nextLastReadAtMs,
      queuedCount: nextQueuedCount,
      archived: nextArchived,
      state: nextState,
      updatedAt: remote.updatedAt.isAfter(_session.updatedAt) ? remote.updatedAt : _session.updatedAt,
    );
    final stateTransitioned = prevState != _session.state || prevEffectiveState != sessionState;
    final activeAgentCountTransitioned =
        prevActiveAgentCount != _session.activeAgentCount || prevEffectiveActiveAgents != activeAgentCount;
    if (stateTransitioned) {
      _syncBackgroundTask();
    }
    if (stateTransitioned || activeAgentCountTransitioned) {
      _onSessionChanged?.call(_session);
    }
    if (changed || overrideChanged || stateTransitioned || activeAgentCountTransitioned) {
      notifyListeners();
    }
    if (shouldCatchUpFromRemote) {
      unawaited(hydrateFromRemote(forceRecentCatchUp: hasRunningLocalEntries));
    }
  }

  /// Loads persisted events and pending outbox entries from SQLite.
  Future<void> loadFromDb() async {
    final storedEvents = await _db.listWorkEvents(_session.id);
    final storedOutbox = await _db.listWorkOutbox(sessionId: _session.id);
    if (_disposed) return;

    _events
      ..clear()
      ..addAll(storedEvents);
    _seenSeqs
      ..clear()
      ..addAll(storedEvents.map((e) => e.seq));
    _activeTurnStartedAtMs = null;
    for (final ev in storedEvents) {
      if (ev.type == 'usage.metrics' || ev.type == 'cost.metrics') {
        _recordedUsageEventIds.add(ev.eventId);
      }
      if (ev.type == 'turn.started' && ev.tsMs > 0) {
        _activeTurnStartedAtMs = ev.tsMs;
      } else if (ev.type == 'turn.completed' || ev.type == 'turn.interrupted' || ev.type == 'turn.failed') {
        _activeTurnStartedAtMs = null;
      }
    }
    _pendingOutbox = storedOutbox;
    _loaded = true;
    _recomputeState();
    if (_remoteOverrideSeq > 0 && _state.lastSeq >= _remoteOverrideSeq) {
      _remoteTerminalStateOverride = null;
      _remoteZeroActiveAgentsOverride = false;
      _remoteOverrideSeq = 0;
    }
    notifyListeners();
  }

  /// Applies a live or replayed [WorkEvent] from the remote daemon.
  Future<void> applyIncomingEvent(WorkEvent event) async {
    final applied = await applyBatchEvents([event]);
    if (_disposed || applied == 0) return;
    final transport = _transportProvider();
    if (transport != null && transport.isConnected && event.seq > 0) {
      unawaited(transport.sendAck(_session.id, event.seq));
    }
  }

  /// Inserts unseen [WorkEvent]s in a single SQLite batch, handles
  /// `session.snapshot_reset`, clears echoed outbox items, attributes usage,
  /// recomputes reduced state once, and persists the updated session header.
  Future<int> applyBatchEvents(List<WorkEvent> incoming) async {
    if (_disposed || incoming.isEmpty) return 0;

    final relevant = incoming.where((e) => e.sessionId == _session.id).toList()..sort((a, b) => a.seq.compareTo(b.seq));
    if (relevant.isEmpty) return 0;

    var latestResetIndex = -1;
    for (var i = relevant.length - 1; i >= 0; i--) {
      if (relevant[i].type == 'session.snapshot_reset') {
        latestResetIndex = i;
        break;
      }
    }

    final List<WorkEvent> newEvents;
    List<WorkEvent>? replacedEvents;
    final ephemeralQueueEvents = <WorkEvent>[];
    if (latestResetIndex >= 0) {
      final bySeq = <int, WorkEvent>{};
      for (var i = latestResetIndex; i < relevant.length; i++) {
        bySeq[relevant[i].seq] = relevant[i];
      }
      final replaced = bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
      _seenSeqs
        ..clear()
        ..addAll(replaced.map((e) => e.seq));
      newEvents = replaced;
      replacedEvents = replaced;
      await _db.replaceWorkEvents(_session.id, replaced);
    } else {
      newEvents = <WorkEvent>[];
      for (final event in relevant) {
        if (event.type == 'queue.updated' && event.seq <= 0) {
          ephemeralQueueEvents.add(event);
          continue;
        }
        if (_seenSeqs.add(event.seq)) {
          newEvents.add(event);
        }
      }
      if (newEvents.isEmpty && ephemeralQueueEvents.isEmpty) return 0;
      if (newEvents.isNotEmpty) {
        await _db.insertWorkEvents(newEvents);
      }
    }

    if (_disposed) return newEvents.length + ephemeralQueueEvents.length;

    // Clear confirmed offline outbox items when echoed back by the daemon.
    final echoedIds = <String>{};
    for (final event in newEvents) {
      final echoedClientMsgId = asStrOrNull(event.payload['client_msg_id'] ?? event.payload['clientMsgId']);
      if (echoedClientMsgId != null && echoedClientMsgId.isNotEmpty) {
        echoedIds.add(echoedClientMsgId);
      }
    }
    var outboxChanged = false;
    if (echoedIds.isNotEmpty && _pendingOutbox.isNotEmpty) {
      final matchedIds = _pendingOutbox
          .where((item) => echoedIds.contains(item.clientMsgId))
          .map((item) => item.clientMsgId)
          .toSet();
      if (matchedIds.isNotEmpty) {
        outboxChanged = true;
        for (final clientMsgId in matchedIds) {
          await _db.deleteWorkOutboxByClientMsgId(clientMsgId);
        }
        _pendingOutbox = _pendingOutbox.where((item) => !matchedIds.contains(item.clientMsgId)).toList();
      }
    }

    // Track cloud queue updates, diff invalidation, effort resets, and token usage attribution.
    var queueChanged = false;
    var needsQueueRefresh = false;
    void applyQueueEvent(WorkEvent event) {
      if (event.type == 'session.snapshot_reset' && event.payload.containsKey('queued_messages')) {
        final raw = event.payload['queued_messages'];
        final next = raw is List ? _parseQueueItems(raw) : const <WorkQueuedMessage>[];
        _hasLoadedCloudQueue = true;
        _cloudQueue = List<WorkQueuedMessage>.unmodifiable(next);
        queueChanged = true;
      } else if (event.type == 'queue.updated') {
        final raw = event.payload['items'];
        if (raw is List) {
          final next = _parseQueueItems(raw);
          _hasLoadedCloudQueue = true;
          _cloudQueue = List<WorkQueuedMessage>.unmodifiable(next);
          queueChanged = true;
        } else {
          needsQueueRefresh = true;
        }
      }
    }

    if (replacedEvents != null) {
      _activeTurnStartedAtMs = null;
      _locallyEvictedApprovalIds.clear();
    }
    for (final event in newEvents) {
      applyQueueEvent(event);
      if (event.type == 'file.diff_updated' || event.type == 'file.diff' || event.type == 'session.snapshot_reset') {
        _hasRemoteDiffs = false;
        _diffRefreshSeq++;
      }
      if (event.type == 'turn.started' && event.tsMs > 0) {
        _activeTurnStartedAtMs = event.tsMs;
      } else if (event.type == 'turn.completed' || event.type == 'turn.interrupted' || event.type == 'turn.failed') {
        _activeTurnStartedAtMs = null;
      }
      if (event.type == 'turn.started' || event.type == 'session.snapshot_reset') {
        final evEffort = asStr(event.payload['reasoning_effort'] ?? event.payload['reasoningEffort']).trim();
        if (evEffort.isNotEmpty) {
          final pendingEffort = _reasoningEffortOverride;
          if (pendingEffort != null &&
              !_patchDrainActive &&
              _pendingPatchEffort == null &&
              WorkReasoningEffort.fromWire(evEffort, pendingEffort) == pendingEffort) {
            _reasoningEffortOverride = null;
            _lastCommittedEffort = pendingEffort;
          }
        }
      }
      if ((event.type == 'usage.metrics' || event.type == 'cost.metrics') &&
          _recordedUsageEventIds.add(event.eventId)) {
        final input = asInt(event.payload['input_tokens'] ?? event.payload['inputTokens'] ?? event.payload['input']);
        final output = asInt(
          event.payload['output_tokens'] ?? event.payload['outputTokens'] ?? event.payload['output'],
        );
        final cached = asInt(
          event.payload['cached_tokens'] ?? event.payload['cachedTokens'] ?? event.payload['cached'],
        );
        if (input > 0 || output > 0 || cached > 0) {
          final modelId = asStr(
            event.payload['model_id'] ?? event.payload['modelId'],
            _session.modelRef.isEmpty ? 'work-remote' : _session.modelRef,
          );
          final modelName = asStr(event.payload['model_name'] ?? event.payload['modelName'], modelId);
          await _db.recordUsage(modelId, modelName, input, output, cached, source: 'work');
        }
      }
    }
    for (final event in ephemeralQueueEvents) {
      applyQueueEvent(event);
    }
    if (needsQueueRefresh) {
      unawaited(refreshQueue());
    }

    if (_disposed) return newEvents.length + ephemeralQueueEvents.length;
    final prevLastSeq = _state.lastSeq;
    if (replacedEvents != null) {
      _gapRecoveryTimer?.cancel();
      _gapRecoveryTimer = null;
      _pendingGapAfterSeq = null;
      _gapRecoveryHistory.clear();
      _events
        ..clear()
        ..addAll(replacedEvents);
      _recomputeState();
    } else if (newEvents.isNotEmpty) {
      _events.addAll(newEvents);
      if (_reducerAccumulator.tryApplyIncremental(newEvents)) {
        _rebuildStateFromAccumulator();
      } else {
        _recomputeState();
      }
      if (!_hydratingState) {
        final gapAfterSeq = _detectSequenceGapAfter(prevLastSeq, newEvents);
        if (gapAfterSeq != null) {
          _scheduleGapRecovery(gapAfterSeq);
        }
      }
    }

    final prevSession = _session;
    final isPureDeltaBatch =
        replacedEvents == null &&
        !outboxChanged &&
        !queueChanged &&
        newEvents.isNotEmpty &&
        newEvents.every((e) => WorkEventReducer.isStreamingDeltaEvent(e.type));

    var maxSeq = prevSession.lastAckedSeq;
    var maxTsMs = prevSession.updatedAt.millisecondsSinceEpoch;
    var maxEvTsMs = 0;
    var nextCompletedSeq = prevSession.lastCompletedSeq;
    var nextCompletedAtMs = prevSession.lastCompletedAtMs;
    var sawActiveEventAfterOverride = false;
    var sawStateEvent = false;
    var sawAgentOrTurnStartEvent = false;
    for (final ev in newEvents) {
      if (ev.seq > maxSeq) maxSeq = ev.seq;
      if (ev.tsMs > maxTsMs) maxTsMs = ev.tsMs;
      if (ev.tsMs > maxEvTsMs) maxEvTsMs = ev.tsMs;
      if ((ev.type == 'turn.completed' || ev.type == 'turn.failed') && ev.seq > nextCompletedSeq) {
        nextCompletedSeq = ev.seq;
        nextCompletedAtMs = ev.tsMs;
      }
      if (ev.type == 'turn.completed' ||
          ev.type == 'turn.failed' ||
          ev.type == 'turn.interrupted' ||
          ev.type == 'session.state_changed' ||
          ev.type == 'session.state' ||
          ev.type == 'turn.started') {
        sawStateEvent = true;
      }
      if (ev.type == 'turn.started' || ev.type == 'agent.spawned') {
        sawAgentOrTurnStartEvent = true;
      }
      if ((_remoteTerminalStateOverride != null || _remoteZeroActiveAgentsOverride) &&
          ev.seq > _remoteOverrideSeq &&
          (ev.type == 'turn.started' ||
              ev.type == 'approval.requested' ||
              ((ev.type == 'session.state_changed' ||
                      ev.type == 'session.state' ||
                      ev.type == 'session.snapshot_reset') &&
                  WorkSessionState.fromWire(
                    ev.payload['state'] ?? ev.payload['status'],
                    WorkSessionState.idle,
                  ).isActive))) {
        sawActiveEventAfterOverride = true;
      }
    }
    if (_state.lastSeq > maxSeq) maxSeq = _state.lastSeq;

    if (!_state.sessionState.isActive && _remoteAgents.any((a) => a.isActive)) {
      final terminalStatus = _state.sessionState == WorkSessionState.error ? 'failed' : 'completed';
      final terminalAction = _state.sessionState == WorkSessionState.error ? 'Session error' : 'Turn completed';
      _remoteAgents = [
        for (final a in _remoteAgents)
          if (a.isActive)
            a.copyWith(
              status: terminalStatus,
              currentAction: a.currentAction.isNotEmpty && a.currentAction != 'running'
                  ? a.currentAction
                  : terminalAction,
              updatedAtMs: maxEvTsMs >= a.updatedAtMs ? maxEvTsMs : a.updatedAtMs,
              completedAtMs: a.completedAtMs ?? (maxEvTsMs >= a.startedAtMs ? maxEvTsMs : a.startedAtMs),
            )
          else
            a,
      ];
    }

    final caughtUpToOverride = _remoteOverrideSeq > 0 && _state.lastSeq >= _remoteOverrideSeq;
    if (caughtUpToOverride || (sawActiveEventAfterOverride && _state.sessionState.isActive)) {
      _remoteTerminalStateOverride = null;
      _remoteZeroActiveAgentsOverride = false;
      _remoteOverrideSeq = 0;
    } else {
      if (sawStateEvent) {
        _remoteTerminalStateOverride = null;
        _remoteOverrideSeq = 0;
      }
      if (sawAgentOrTurnStartEvent) {
        _remoteZeroActiveAgentsOverride = false;
      }
    }

    var latestPreview = prevSession.lastPreview;
    for (var i = _state.entries.length - 1; i >= 0; i--) {
      final entry = _state.entries[i];
      if (entry is AssistantMessageEntry && entry.text.trim().isNotEmpty) {
        latestPreview = _extractPreview(entry.text);
        break;
      }
      if (entry is UserPromptEntry && entry.text.trim().isNotEmpty) {
        latestPreview = _extractPreview(entry.text);
        break;
      }
    }

    final nextHasHistory = (_state.entries.isNotEmpty || prevSession.hasHistory == true)
        ? true
        : prevSession.hasHistory;
    _session = prevSession.copyWith(
      state: sessionState,
      lastAckedSeq: maxSeq,
      unreadApprovals: _state.pendingApprovals.length,
      totalInputTokens: _state.totalInputTokens,
      totalOutputTokens: _state.totalOutputTokens,
      estimatedUsd: _state.estimatedUsd,
      lastPreview: latestPreview,
      activeAgentCount: activeAgentCount,
      filesChanged: totalFilesChanged,
      additions: totalAdditions,
      deletions: totalDeletions,
      lastCompletedSeq: nextCompletedSeq,
      lastCompletedAtMs: nextCompletedAtMs,
      queuedCount: _hasLoadedCloudQueue ? _cloudQueue.length : prevSession.queuedCount,
      hasHistory: nextHasHistory,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(maxTsMs),
    );

    final sessionHeaderChanged =
        queueChanged ||
        prevSession.state != _session.state ||
        prevSession.title != _session.title ||
        prevSession.hasHistory != _session.hasHistory ||
        prevSession.modelRef != _session.modelRef ||
        prevSession.activeAgentCount != _session.activeAgentCount ||
        prevSession.filesChanged != _session.filesChanged ||
        prevSession.additions != _session.additions ||
        prevSession.deletions != _session.deletions ||
        prevSession.unreadApprovals != _session.unreadApprovals ||
        prevSession.lastCompletedSeq != _session.lastCompletedSeq ||
        prevSession.queuedCount != _session.queuedCount;

    if (isPureDeltaBatch && !sessionHeaderChanged) {
      _scheduleDebouncedSessionSave();
      _syncBackgroundTask();
      _notifyCoalesced();
    } else {
      await _persistSessionNow();
      _syncBackgroundTask();
      _onSessionChanged?.call(_session);
      _notifyImmediate();
    }
    return newEvents.length + ephemeralQueueEvents.length;
  }

  /// Downloads missing session event pages from the remote daemon into SQLite.
  /// Concurrent calls coalesce onto the same in-flight hydration future.
  Future<int> hydrateFromRemote({bool forceRecentCatchUp = false}) {
    if (_disposed) return Future<int>.value(0);
    final inflight = _hydrating;
    if (inflight != null) return inflight;
    final future = _hydrateFromRemoteImpl(forceRecentCatchUp: forceRecentCatchUp).whenComplete(() => _hydrating = null);
    _hydrating = future;
    return future;
  }

  Future<int> _hydrateFromRemoteImpl({bool forceRecentCatchUp = false}) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return 0;

    _hydratingState = true;
    notifyListeners();
    var totalApplied = 0;
    try {
      final dbCursor = await _db.maxWorkEventSeq(_session.id);
      var cursor = (forceRecentCatchUp && dbCursor > 0) ? math.max(0, dbCursor - _kRecentCatchUpWindow) : dbCursor;
      const pageSize = 500;
      while (!_disposed && transport.isConnected) {
        final page = await transport.fetchSessionEvents(_session.id, afterSeq: cursor, limit: pageSize);
        if (_disposed || page.events.isEmpty) break;
        final applied = await applyBatchEvents(page.events);
        totalApplied += applied;
        final nextCursor = page.events.fold<int>(cursor, (m, e) => e.seq > m ? e.seq : m);
        if (nextCursor <= cursor) break;
        cursor = nextCursor;
        if (!page.hasMore) break;
      }

      final ackSeq = math.max(cursor, _state.lastSeq);
      if (!_disposed && totalApplied > 0 && transport.isConnected && ackSeq > 0) {
        unawaited(transport.sendAck(_session.id, ackSeq));
      }

      if (!_disposed && transport.isConnected) {
        try {
          final q = await transport.fetchSessionQueue(_session.id);
          if (!_disposed) {
            await _applyCloudQueueUpdate(q, notify: false);
          }
        } catch (_) {
          // Older daemons without /api/v1/sessions/:id/queue return 404/405.
        }
      }
      return totalApplied;
    } finally {
      _hydratingState = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Refreshes the remote server-persisted cloud queue for this session.
  Future<void> refreshQueue() async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    try {
      final items = await transport.fetchSessionQueue(_session.id);
      if (!_disposed) {
        await _applyCloudQueueUpdate(items);
      }
    } catch (_) {
      // Safe no-op for older daemons without cloud queue endpoints.
    }
  }

  /// Enqueues a follow-up turn onto the remote server's FIFO cloud queue,
  /// falling back to the local offline outbox when disconnected.
  Future<WorkQueuedMessage?> enqueueTurn(
    String prompt, {
    List<String> attachments = const [],
    String? modelRef,
    String? reasoningEffort,
    WorkExecutionTier? executionTier,
    WorkApprovalPolicy? approvalPolicy,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty && attachments.isEmpty) return null;
    final effectivePrompt = trimmed.isNotEmpty ? trimmed : 'Inspect the attached image(s).';
    _lastError = null;

    final clientMsgId = newUuidV7();
    final effectiveModel = _normalizeModelRef(modelRef ?? _session.modelRef);
    final effectivePolicy = approvalPolicy ?? _session.approvalPolicy;
    final effectiveEffort = (reasoningEffort != null && reasoningEffort.trim().isNotEmpty)
        ? reasoningEffort.trim()
        : _session.reasoningEffort.wire;
    final resolvedEffort = WorkReasoningEffort.fromWire(effectiveEffort, _session.reasoningEffort);
    final effectiveTier = executionTier ?? (resolvedEffort.isUltra ? WorkExecutionTier.ultra : _session.executionTier);
    final params = <String, dynamic>{
      'session_id': _session.id,
      'client_msg_id': clientMsgId,
      'prompt': effectivePrompt,
      if (attachments.isNotEmpty) 'attachments': attachments,
      if (attachments.isNotEmpty) 'images': attachments,
      if (effectiveModel.isNotEmpty) 'model_ref': effectiveModel,
      'reasoning_effort': effectiveEffort,
      'execution_tier': effectiveTier.wire,
      'approval_policy': effectivePolicy.wire,
    };

    if (effectiveModel.isNotEmpty) {
      _onModelUsed?.call(effectiveModel);
    }

    await _maybeDeriveTitleAndBindModel(effectivePrompt, effectiveModel);

    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      try {
        final res = await transport.enqueueSessionTurn(
          _session.id,
          prompt: effectivePrompt,
          images: attachments,
          modelRef: effectiveModel.isEmpty ? null : effectiveModel,
          reasoningEffort: effectiveEffort,
          executionTier: effectiveTier.wire,
          approvalPolicy: approvalPolicy?.wire,
          clientMsgId: clientMsgId,
        );
        if (!_disposed) {
          await _applyCloudQueueUpdate(res.items);
        }
        return res.item;
      } catch (e) {
        if (e is ApiException && (e.status == 404 || e.status == 405)) {
          // Graceful fallback for older daemons without /queue.
          await _sendOrEnqueue(kind: 'turn.start', clientMsgId: clientMsgId, params: params);
          return null;
        }
        _lastError = e.toString();
        if (_isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
          await _sendOrEnqueue(kind: 'turn.start', clientMsgId: clientMsgId, params: params);
          return null;
        }
        if (!_disposed) _notifyImmediate();
        return null;
      }
    }

    await _sendOrEnqueue(kind: 'turn.start', clientMsgId: clientMsgId, params: params);
    return null;
  }

  /// Pops a queued cloud message back to the composer for re-editing.
  Future<WorkQueuedMessage?> popQueuedMessage(String queueId) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return null;
    _lastError = null;
    try {
      final res = await transport.popQueuedTurn(_session.id, queueId);
      if (!_disposed) {
        await _applyCloudQueueUpdate(res.items);
      }
      return res.item;
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) _notifyImmediate();
      return null;
    }
  }

  /// Edits a queued cloud message in place.
  Future<void> editQueuedMessage(String queueId, {String? prompt, List<String>? images}) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    _lastError = null;
    try {
      final res = await transport.editQueuedTurn(_session.id, queueId, prompt: prompt, images: images);
      if (!_disposed) {
        await _applyCloudQueueUpdate(res.items);
      }
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) _notifyImmediate();
    }
  }

  /// Deletes a queued cloud message.
  Future<void> deleteQueuedMessage(String queueId) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    _lastError = null;
    try {
      final items = await transport.deleteQueuedTurn(_session.id, queueId);
      if (!_disposed) {
        await _applyCloudQueueUpdate(items);
      }
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) _notifyImmediate();
    }
  }

  /// Promotes a queued cloud message into an immediate mid-turn steering instruction.
  Future<void> steerQueuedMessage(String queueId) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    _lastError = null;
    try {
      final items = await transport.steerQueuedTurn(_session.id, queueId);
      if (!_disposed) {
        await _applyCloudQueueUpdate(items);
      }
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) _notifyImmediate();
    }
  }

  Future<void> _applyCloudQueueUpdate(List<WorkQueuedMessage> next, {bool notify = true}) async {
    _hasLoadedCloudQueue = true;
    _cloudQueue = List<WorkQueuedMessage>.unmodifiable(next);
    if (_session.queuedCount != _cloudQueue.length) {
      _session = _session.copyWith(queuedCount: _cloudQueue.length);
      await _persistSessionNow();
      _onSessionChanged?.call(_session);
    }
    if (notify && !_disposed) {
      _notifyImmediate();
    }
  }

  static List<WorkQueuedMessage> _parseQueueItems(List<dynamic> raw) => raw
      .whereType<Map<dynamic, dynamic>>()
      .map((e) => WorkQueuedMessage.fromJson(Map<String, dynamic>.from(e)))
      .toList();

  static String _deriveTitleFromPrompt(String raw) {
    var cleaned = raw.replaceAll(RegExp(r'```[a-zA-Z0-9_-]*'), ' ');
    final lines = cleaned
        .split('\n')
        .map((line) => line.trim().replaceFirst(RegExp(r'^#{1,6}\s*'), '').trim())
        .where((line) => line.isNotEmpty);
    cleaned = lines.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) {
      cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    return cleaned.length > 48 ? '${cleaned.substring(0, 48).trimRight()}…' : cleaned;
  }

  Future<void> _maybeDeriveTitleAndBindModel(String effectivePrompt, String effectiveModel) async {
    final shouldDeriveTitle = _session.isDefaultPlaceholderTitle;
    final shouldBindModel = _session.modelRef.trim().isEmpty && effectiveModel.isNotEmpty;
    final shouldMarkHistory = _session.hasHistory != true;
    if (shouldDeriveTitle || shouldBindModel || shouldMarkHistory) {
      _session = _session.copyWith(
        title: shouldDeriveTitle ? _deriveTitleFromPrompt(effectivePrompt) : _session.title,
        modelRef: shouldBindModel ? effectiveModel : _session.modelRef,
        hasHistory: true,
        titleSource: shouldDeriveTitle && _session.titleSource.isEmpty ? 'prompt' : _session.titleSource,
        updatedAt: DateTime.now(),
      );
      await _persistSessionNow();
      _onSessionChanged?.call(_session);
      if (shouldDeriveTitle && !_disposed) {
        _notifyImmediate();
      }
    }
  }

  /// Sends a new user prompt turn, queueing onto the server cloud queue when a
  /// turn is actively running online, or queueing idempotently in SQLite
  /// `work_outbox` with a UUIDv7 `client_msg_id` when offline.
  Future<void> sendTurn(
    String prompt, {
    List<String> attachments = const [],
    String? modelRef,
    String? reasoningEffort,
    WorkExecutionTier? executionTier,
    WorkApprovalPolicy? approvalPolicy,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty && attachments.isEmpty) return;

    final transport = _transportProvider();
    if (isRunning && transport != null && transport.isConnected) {
      await enqueueTurn(
        prompt,
        attachments: attachments,
        modelRef: modelRef,
        reasoningEffort: reasoningEffort,
        executionTier: executionTier,
        approvalPolicy: approvalPolicy,
      );
      return;
    }

    final effectivePrompt = trimmed.isNotEmpty ? trimmed : 'Inspect the attached image(s).';
    _lastError = null;

    final clientMsgId = newUuidV7();
    final effectiveModel = _normalizeModelRef(modelRef ?? _session.modelRef);
    final effectivePolicy = approvalPolicy ?? _session.approvalPolicy;
    final effectiveEffort = (reasoningEffort != null && reasoningEffort.trim().isNotEmpty)
        ? reasoningEffort.trim()
        : _session.reasoningEffort.wire;
    final resolvedEffort = WorkReasoningEffort.fromWire(effectiveEffort, _session.reasoningEffort);
    final effectiveTier = executionTier ?? (resolvedEffort.isUltra ? WorkExecutionTier.ultra : _session.executionTier);
    final params = <String, dynamic>{
      'session_id': _session.id,
      'client_msg_id': clientMsgId,
      'prompt': effectivePrompt,
      if (attachments.isNotEmpty) 'attachments': attachments,
      if (attachments.isNotEmpty) 'images': attachments,
      if (effectiveModel.isNotEmpty) 'model_ref': effectiveModel,
      'reasoning_effort': effectiveEffort,
      'execution_tier': effectiveTier.wire,
      'approval_policy': effectivePolicy.wire,
    };

    if (effectiveModel.isNotEmpty) {
      _onModelUsed?.call(effectiveModel);
    }

    await _maybeDeriveTitleAndBindModel(effectivePrompt, effectiveModel);
    await _sendOrEnqueue(kind: 'turn.start', clientMsgId: clientMsgId, params: params);
  }

  /// Sends a mid-turn steering instruction to redirect an active turn.
  Future<void> steerTurn(String instruction) async {
    final trimmed = instruction.trim();
    if (trimmed.isEmpty) return;
    _lastError = null;
    final clientMsgId = newUuidV7();
    await _sendOrEnqueue(
      kind: 'turn.steer',
      clientMsgId: clientMsgId,
      params: {'session_id': _session.id, 'client_msg_id': clientMsgId, 'text': trimmed, 'instruction': trimmed},
    );
  }

  /// Requests graceful interruption of the currently running turn.
  Future<void> interruptTurn() async {
    final transport = _transportProvider();
    if (transport == null) return;
    try {
      await transport.sendRpc('turn.interrupt', {'session_id': _session.id});
    } catch (e) {
      _lastError = e.toString();
      notifyListeners();
    }
  }

  static bool _isStaleApprovalError(Object error) {
    final lower = error.toString().toLowerCase();
    return lower.contains('not pending') ||
        lower.contains('already resolved') ||
        lower.contains('no active worker') ||
        lower.contains('not found') ||
        lower.contains('expired');
  }

  /// Responds to a pending approval request. Enforces the red-team invariant
  /// that L3 critical operations can never be approved via `allow_rule`, and
  /// self-heals stale approval cards when the daemon reports they are no longer
  /// pending without corrupting `lastSeq`.
  Future<void> respondApproval(
    String approvalId,
    WorkApprovalDecision decision, {
    String? rulePattern,
    String? feedback,
    Map<String, List<String>>? answers,
  }) async {
    final target = pendingApprovals.where((a) => a.approvalId == approvalId).firstOrNull;
    if (target != null && target.riskLevel == WorkRiskLevel.l3 && decision == WorkApprovalDecision.allowRule) {
      throw ArgumentError('L3 high-risk approvals do not permit allow_rule');
    }

    _lastError = null;
    final clientMsgId = newUuidV7();
    final cleanFeedback = feedback?.trim() ?? '';
    final params = <String, dynamic>{
      'session_id': _session.id,
      'approval_id': approvalId,
      'decision': decision.wire,
      if (rulePattern != null && rulePattern.trim().isNotEmpty) 'rule_pattern': rulePattern.trim(),
      if (cleanFeedback.isNotEmpty) 'steer_text': cleanFeedback,
      if (cleanFeedback.isNotEmpty) 'feedback': cleanFeedback,
      if (answers != null && answers.isNotEmpty) 'answers': answers,
    };

    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      try {
        await transport.sendRpc('approval.respond', params, clientMsgId: clientMsgId);
        return;
      } catch (e) {
        if (_disposed) return;
        if (_isStaleApprovalError(e)) {
          final noWorker = e.toString().toLowerCase().contains('no active worker');
          await _reconcileStaleApproval(approvalId, transport: transport, sessionIdle: noWorker);
          return;
        }
        if (isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
          _lastError = e.toString();
          await _enqueueOutbox(kind: 'approval.respond', clientMsgId: clientMsgId, params: params);
          return;
        }
        _lastError = e.toString();
        _notifyImmediate();
        return;
      }
    }

    await _enqueueOutbox(kind: 'approval.respond', clientMsgId: clientMsgId, params: params);
  }

  Future<void> _reconcileStaleApproval(
    String approvalId, {
    required WorkTransportClient transport,
    required bool sessionIdle,
  }) async {
    final trimmed = approvalId.trim();
    if (trimmed.isNotEmpty) {
      _locallyEvictedApprovalIds.add(trimmed);
      _reducerAccumulator.evictStaleApproval(
        trimmed,
        decision: WorkApprovalDecision.deny,
        resolvedBy: 'stale_reconcile',
        note: 'Approval already handled or expired',
        sessionIdle: sessionIdle,
      );
    }
    _rebuildStateFromAccumulator();
    _lastError = null;
    _staleApprovalNotice = t('该审批已自动处理或已过期，状态已同步', 'Approval already handled or expired; state synced');
    _session = _session.copyWith(state: _state.sessionState, unreadApprovals: _state.pendingApprovals.length);
    _syncBackgroundTask();
    _onSessionChanged?.call(_session);
    _notifyImmediate();
    await _persistSessionNow();

    unawaited(
      transport
          .listRemoteSessions()
          .then((sessions) {
            if (_disposed) return;
            final match = sessions.where((s) => s.id == _session.id).firstOrNull;
            if (match != null) {
              mergeRemoteMetadata(match);
            }
          })
          .catchError((Object _) {}),
    );
  }

  /// Triggers the three-level Kill Switch (`soft`, `hard`, or `panic`).
  Future<void> killSwitch({WorkKillSwitchLevel level = WorkKillSwitchLevel.soft}) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('control.kill_switch', {'session_id': _session.id, 'level': level.wire});
  }

  /// Sends input bytes/text to an attached remote PTY terminal.
  Future<void> sendTerminalInput(String ptyId, String data) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('terminal.input', {'session_id': _session.id, 'pty_id': ptyId, 'data': data});
  }

  /// Resizes an attached remote PTY terminal window.
  Future<void> resizeTerminal(String ptyId, int cols, int rows) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('terminal.resize', {
      'session_id': _session.id,
      'pty_id': ptyId,
      'cols': cols,
      'rows': rows,
    });
  }

  void _updateCloudQueueSettings({
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
  }) {
    if (_cloudQueue.isEmpty) return;
    _cloudQueue = List<WorkQueuedMessage>.unmodifiable([
      for (final item in _cloudQueue)
        item.copyWith(
          modelRef: modelRef,
          reasoningEffort: reasoningEffort,
          executionTier: executionTier,
          approvalPolicy: approvalPolicy,
        ),
    ]);
  }

  /// Updates the session's default approval policy and persists it via the
  /// serialized coalescing patch queue.
  Future<void> updateApprovalPolicy(WorkApprovalPolicy policy) async {
    if (_disposed) return;
    if (_approvalPolicyOverride == null) {
      _lastCommittedPolicy = _session.approvalPolicy;
    }
    _lastError = null;
    _policyGen++;
    _approvalPolicyOverride = policy;
    _session = _session.copyWith(approvalPolicy: policy, updatedAt: DateTime.now());
    _updateCloudQueueSettings(approvalPolicy: policy.wire);
    _onSessionChanged?.call(_session);
    notifyListeners();

    final persistFuture = _persistSessionNow();
    final transport = _transportProvider();
    final params = <String, dynamic>{'session_id': _session.id, 'approval_policy': policy.wire};
    if (transport != null && transport.isConnected) {
      _pendingPatchPolicy = policy;
      _kickPatchDrain();
      await persistFuture;
      return;
    }
    await persistFuture;
    await _enqueueOutbox(kind: 'session.update', clientMsgId: newUuidV7(), params: params);
  }

  /// Updates the session's reasoning effort (and implied execution tier) atomically.
  Future<void> updateReasoningEffort(WorkReasoningEffort effort) =>
      updateReasoningEffortAndTier(reasoningEffort: effort, executionTier: effort.impliedExecutionTier);

  /// Updates the session's execution tier (`standard` / `ultra`) and syncs it to the remote node.
  Future<void> updateExecutionTier(WorkExecutionTier tier) {
    final previousEffort = _session.reasoningEffort;
    final nextEffort = tier == WorkExecutionTier.ultra
        ? WorkReasoningEffort.ultra
        : (previousEffort.isUltra ? WorkReasoningEffort.high : previousEffort);
    return updateReasoningEffortAndTier(
      reasoningEffort: nextEffort,
      executionTier: tier,
      syncEffort: tier == WorkExecutionTier.ultra || nextEffort != previousEffort,
    );
  }

  /// Atomically updates both reasoning effort and execution tier with optimistic
  /// generation guards, cloud-queue badge updates, and coalesced remote patching.
  Future<void> updateReasoningEffortAndTier({
    required WorkReasoningEffort reasoningEffort,
    required WorkExecutionTier executionTier,
    bool syncEffort = true,
  }) async {
    if (_disposed) return;
    if (_reasoningEffortOverride == null) {
      _lastCommittedEffort = _session.reasoningEffort;
    }
    if (_executionTierOverride == null) {
      _lastCommittedTier = _session.executionTier;
    }
    _lastError = null;
    _effortTierGen++;
    if (syncEffort) {
      _reasoningEffortOverride = reasoningEffort;
    }
    _executionTierOverride = executionTier;
    _session = _session.copyWith(
      reasoningEffort: reasoningEffort,
      executionTier: executionTier,
      updatedAt: DateTime.now(),
    );
    _updateCloudQueueSettings(
      reasoningEffort: syncEffort ? reasoningEffort.wire : null,
      executionTier: executionTier.wire,
    );
    _onSessionChanged?.call(_session);
    notifyListeners();

    final persistFuture = _persistSessionNow();
    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      if (syncEffort) {
        _pendingPatchEffort = reasoningEffort;
        _pendingPatchSyncEffort = true;
      }
      _pendingPatchTier = executionTier;
      _kickPatchDrain();
    }
    await persistFuture;
  }

  /// Updates the session's model reference and persists it with optimistic
  /// generation guards and coalesced remote patching.
  Future<void> updateModelRef(String modelRef, {bool awaitRemote = true}) async {
    if (_disposed) return;
    final canonical = _normalizeModelRef(modelRef);
    if (_modelRefOverride == null) {
      _lastCommittedModelRef = _session.modelRef;
    }
    _lastError = null;
    if (canonical.isNotEmpty) {
      _onModelUsed?.call(canonical);
    }
    final myGen = ++_modelGen;
    _modelRefOverride = canonical;
    _session = _session.copyWith(modelRef: canonical, updatedAt: DateTime.now());
    _updateCloudQueueSettings(modelRef: canonical);
    _onSessionChanged?.call(_session);
    notifyListeners();

    final persistFuture = _persistSessionNow();
    final transport = _transportProvider();
    Completer<void>? waiter;
    if (transport != null && transport.isConnected) {
      _pendingPatchModelRef = canonical;
      if (awaitRemote) {
        waiter = Completer<void>();
        _modelPatchWaiters.add((modelGen: myGen, completer: waiter));
      }
      _kickPatchDrain();
    }
    await persistFuture;
    if (waiter != null && !_disposed) {
      await waiter.future;
    }
  }

  void _kickPatchDrain() {
    if (_patchDrainActive || _disposed) return;
    _patchDrainActive = true;
    unawaited(_drainPendingSessionPatches());
  }

  bool get _hasPendingSessionPatches =>
      _pendingPatchPolicy != null ||
      _pendingPatchEffort != null ||
      _pendingPatchTier != null ||
      _pendingPatchModelRef != null;

  void _completeModelWaitersUpTo(int completedGen) {
    for (var i = _modelPatchWaiters.length - 1; i >= 0; i--) {
      final entry = _modelPatchWaiters[i];
      if (entry.modelGen <= completedGen) {
        _modelPatchWaiters.removeAt(i);
        if (!entry.completer.isCompleted) {
          entry.completer.complete();
        }
      }
    }
  }

  void _completeAllModelWaiters() {
    for (final entry in _modelPatchWaiters) {
      if (!entry.completer.isCompleted) {
        entry.completer.complete();
      }
    }
    _modelPatchWaiters.clear();
  }

  Future<void> _drainPendingSessionPatches() async {
    try {
      // Yield one microtask so synchronous bursts coalesce into a single PATCH.
      await Future<void>.value();
      while (!_disposed && _hasPendingSessionPatches) {
        final policy = _pendingPatchPolicy;
        final syncEffort = _pendingPatchSyncEffort;
        final effort = syncEffort ? _pendingPatchEffort : null;
        final tier = _pendingPatchTier;
        final modelRef = _pendingPatchModelRef;

        final capturedPolicyGen = _policyGen;
        final capturedEffortTierGen = _effortTierGen;
        final capturedModelGen = _modelGen;

        _pendingPatchPolicy = null;
        _pendingPatchEffort = null;
        _pendingPatchSyncEffort = false;
        _pendingPatchTier = null;
        _pendingPatchModelRef = null;

        final transport = _transportProvider();
        if (transport == null || !transport.isConnected) {
          if (policy != null) {
            await _enqueueOutbox(
              kind: 'session.update',
              clientMsgId: newUuidV7(),
              params: <String, dynamic>{'session_id': _session.id, 'approval_policy': policy.wire},
            );
          }
          if (modelRef != null) {
            _completeModelWaitersUpTo(capturedModelGen);
          }
          continue;
        }

        try {
          final updated = await transport.updateRemoteSession(
            _session.id,
            modelRef: modelRef,
            approvalPolicy: policy,
            reasoningEffort: syncEffort ? effort : null,
            executionTier: tier,
          );
          if (_disposed) break;

          if (policy != null) {
            final committed = updated?.approvalPolicy ?? policy;
            _lastCommittedPolicy = committed;
            if (capturedPolicyGen == _policyGen && _pendingPatchPolicy == null) {
              if (updated == null || updated.approvalPolicy == policy) {
                _approvalPolicyOverride = null;
              }
            }
          }
          if (tier != null || syncEffort) {
            if (syncEffort && effort != null) {
              _lastCommittedEffort = updated?.reasoningEffort ?? effort;
              if (capturedEffortTierGen == _effortTierGen && _pendingPatchEffort == null) {
                if (updated == null || updated.reasoningEffort == effort) {
                  _reasoningEffortOverride = null;
                }
              }
            }
            if (tier != null) {
              _lastCommittedTier = updated?.executionTier ?? tier;
              if (capturedEffortTierGen == _effortTierGen && _pendingPatchTier == null) {
                if (updated == null || updated.executionTier == tier) {
                  _executionTierOverride = null;
                }
              }
            }
          }
          if (modelRef != null) {
            _lastCommittedModelRef = updated?.modelRef ?? modelRef;
            if (capturedModelGen == _modelGen && _pendingPatchModelRef == null) {
              if (updated == null || updated.modelRef == modelRef) {
                _modelRefOverride = null;
              }
            }
            _completeModelWaitersUpTo(capturedModelGen);
          }
        } catch (e) {
          if (_disposed) break;
          _lastError = e.toString();
          final isDisconnect = isTransportDisconnectError(e, transportConnected: transport.isConnected);
          if (isDisconnect) {
            if (policy != null) {
              await _enqueueOutbox(
                kind: 'session.update',
                clientMsgId: newUuidV7(),
                params: <String, dynamic>{'session_id': _session.id, 'approval_policy': policy.wire},
              );
            }
          } else {
            var rolledBack = false;
            var nextPolicy = _session.approvalPolicy;
            var nextEffort = _session.reasoningEffort;
            var nextTier = _session.executionTier;
            var nextModel = _session.modelRef;
            String? queuePolicy;
            String? queueEffort;
            String? queueTier;
            String? queueModel;

            if (policy != null && capturedPolicyGen == _policyGen && _pendingPatchPolicy == null) {
              _approvalPolicyOverride = null;
              if (_lastCommittedPolicy != null) {
                nextPolicy = _lastCommittedPolicy!;
                queuePolicy = nextPolicy.wire;
                rolledBack = true;
              }
            }
            if ((tier != null || syncEffort) &&
                capturedEffortTierGen == _effortTierGen &&
                _pendingPatchEffort == null &&
                _pendingPatchTier == null) {
              if (syncEffort) {
                _reasoningEffortOverride = null;
                if (_lastCommittedEffort != null) {
                  nextEffort = _lastCommittedEffort!;
                  queueEffort = nextEffort.wire;
                  rolledBack = true;
                }
              }
              if (tier != null) {
                _executionTierOverride = null;
                if (_lastCommittedTier != null) {
                  nextTier = _lastCommittedTier!;
                  queueTier = nextTier.wire;
                  rolledBack = true;
                }
              }
            }
            if (modelRef != null && capturedModelGen == _modelGen && _pendingPatchModelRef == null) {
              _modelRefOverride = null;
              if (_lastCommittedModelRef != null) {
                nextModel = _lastCommittedModelRef!;
                queueModel = nextModel;
                rolledBack = true;
              }
            }
            if (rolledBack) {
              _session = _session.copyWith(
                approvalPolicy: nextPolicy,
                reasoningEffort: nextEffort,
                executionTier: nextTier,
                modelRef: nextModel,
                updatedAt: DateTime.now(),
              );
              _updateCloudQueueSettings(
                modelRef: queueModel,
                reasoningEffort: queueEffort,
                executionTier: queueTier,
                approvalPolicy: queuePolicy,
              );
              await _persistSessionNow();
              if (_disposed) break;
              _onSessionChanged?.call(_session);
            }
          }
          if (modelRef != null) {
            _completeModelWaitersUpTo(capturedModelGen);
          }
          _notifyImmediate();
        }
      }
    } finally {
      _patchDrainActive = false;
      if (!_hasPendingSessionPatches || _disposed) {
        _completeAllModelWaiters();
      } else {
        _kickPatchDrain();
      }
    }
  }

  /// Renames this session locally and persists it.
  Future<void> rename(String title) async {
    final trimmed = title.trim();
    _session = _session.copyWith(title: trimmed, titleSource: 'user', updatedAt: DateTime.now());
    await _persistSessionNow();
    _onSessionChanged?.call(_session);
    notifyListeners();
    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      unawaited(transport.updateRemoteSession(_session.id, title: trimmed).catchError((Object _) => null));
    }
  }

  /// Refreshes workspace git diffs and summary line totals from the remote node.
  Future<void> refreshDiffs() async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    final wid = _session.workspacePath.isEmpty ? '_none' : _session.workspacePath;
    final startSeq = _diffRefreshSeq;
    try {
      final result = await transport.gitDiffSummary(wid);
      if (_disposed || startSeq != _diffRefreshSeq) return;
      _remoteDiffs = result.files;
      _remoteDiffSummary = result.summary;
      _hasRemoteDiffs = true;
      _session = _session.copyWith(
        filesChanged: result.summary.filesChanged,
        additions: result.summary.additions,
        deletions: result.summary.deletions,
      );
      await _persistSessionNow();
      _onSessionChanged?.call(_session);
      notifyListeners();
    } catch (_) {
      // Passive background diff refresh should not overwrite user-facing _lastError.
    }
  }

  /// Refreshes active and historical agent records for this session.
  Future<List<WorkAgentInfo>> refreshAgents() async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return agents;
    try {
      final list = await transport.listAgents(_session.id);
      if (_disposed) return agents;
      _remoteAgents = list;
      _session = _session.copyWith(activeAgentCount: activeAgentCount);
      await _persistSessionNow();
      _onSessionChanged?.call(_session);
      notifyListeners();
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
    }
    return agents;
  }

  /// Spawns a helper sub-agent inside this session on the remote node.
  Future<WorkAgentInfo?> spawnAgent({
    required String name,
    required String role,
    required String prompt,
    String? modelRef,
    String? reasoningEffort,
  }) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return null;
    final created = await transport.spawnAgent(
      _session.id,
      name: name,
      role: role,
      prompt: prompt,
      modelRef: modelRef ?? (_session.modelRef.isEmpty ? null : _session.modelRef),
      reasoningEffort: reasoningEffort ?? _session.reasoningEffort.wire,
    );
    if (_disposed) return created;
    final next = [..._remoteAgents];
    final idx = next.indexWhere((a) => a.agentId == created.agentId);
    if (idx >= 0) {
      next[idx] = created;
    } else {
      next.add(created);
    }
    _remoteAgents = next;
    _remoteZeroActiveAgentsOverride = false;
    _session = _session.copyWith(activeAgentCount: activeAgentCount);
    await _persistSessionNow();
    _onSessionChanged?.call(_session);
    notifyListeners();
    return created;
  }

  /// Cancels a running sub-agent inside this session.
  Future<void> cancelAgent(String agentId) async {
    final transport = _transportProvider();
    if (_disposed || transport == null || !transport.isConnected) return;
    await transport.cancelAgent(_session.id, agentId);
    if (_disposed) return;
    _remoteAgents = [for (final a in _remoteAgents) a.agentId == agentId ? a.copyWith(status: 'cancelled') : a];
    _session = _session.copyWith(activeAgentCount: activeAgentCount);
    await _persistSessionNow();
    _onSessionChanged?.call(_session);
    notifyListeners();
  }

  /// Requests context compaction on the active remote session.
  Future<Map<String, dynamic>> compactContext() async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.compactSession(_session.id);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Launches a structured code review on the active remote session.
  Future<Map<String, dynamic>> startCodeReview({
    String instructions = '',
    String baseBranch = '',
    String commitSha = '',
  }) async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.reviewSession(
        _session.id,
        instructions: instructions,
        baseBranch: baseBranch,
        commitSha: commitSha,
      );
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Uploads an attachment (e.g. image) to the active remote session and returns its server path.
  Future<WorkUploadedAttachment> uploadAttachment({
    required String filename,
    required Uint8List bytes,
    String mimeType = 'application/octet-stream',
  }) async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.uploadSessionAttachment(_session.id, filename: filename, bytes: bytes, mimeType: mimeType);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Reverts the last turn (or before [beforeTurnId]), optionally restoring workspace files from shadow git.
  Future<Map<String, dynamic>> undoLastTurn({String beforeTurnId = '', bool revertFiles = false}) async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.revertSession(_session.id, beforeTurnId: beforeTurnId, revertFiles: revertFiles);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Runs a shell command directly in the session's workspace.
  Future<Map<String, dynamic>> runShellCommand(String command, {int timeoutMs = 60000}) async {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return const <String, dynamic>{};
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    if (_session.isDefaultPlaceholderTitle || _session.hasHistory != true) {
      final shouldDeriveTitle = _session.isDefaultPlaceholderTitle;
      _session = _session.copyWith(
        title: shouldDeriveTitle ? _deriveTitleFromPrompt('!$trimmed') : _session.title,
        hasHistory: true,
        titleSource: shouldDeriveTitle && _session.titleSource.isEmpty ? 'prompt' : _session.titleSource,
        updatedAt: DateTime.now(),
      );
      await _persistSessionNow();
      _onSessionChanged?.call(_session);
      if (!_disposed) _notifyImmediate();
    }
    try {
      return await transport.runSessionShell(_session.id, command, timeoutMs: timeoutMs);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Fetches live and configured MCP server statuses for this session.
  Future<List<WorkMcpServerStatus>> fetchMcpStatus() async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.fetchSessionMcpStatus(_session.id);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Reloads MCP server configuration on the active session and returns updated statuses and errors.
  Future<({List<WorkMcpServerStatus> servers, bool reloaded, String reloadError, String liveError})>
  reloadMcpServers() async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.reloadSessionMcp(_session.id);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Lists Codex background terminals running for this session.
  Future<List<WorkBackgroundTerminal>> listBackgroundTerminals() async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      return await transport.listBackgroundTerminals(_session.id);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Terminates a specific Codex background terminal by [processId].
  Future<void> terminateBackgroundTerminal(String processId) async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      await transport.terminateBackgroundTerminal(_session.id, processId);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Cleans exited Codex background terminal records for this session.
  Future<void> cleanBackgroundTerminals() async {
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) {
      throw StateError('Not connected to remote Work node');
    }
    _lastError = null;
    try {
      await transport.cleanBackgroundTerminals(_session.id);
    } catch (e) {
      _lastError = e.toString();
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Replays all queued offline commands in strict FIFO order once online.
  Future<int> flushOutbox() async {
    if (_disposed || _flushingOutbox) return 0;
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) return 0;

    _flushingOutbox = true;
    var flushed = 0;
    try {
      final items = await _db.listWorkOutbox(sessionId: _session.id);
      for (final item in items) {
        if (_disposed) break;
        if (!transport.isConnected) break;
        if (item.status == 'failed') continue;
        await _db.updateWorkOutboxStatus(item.id, status: 'sending');
        try {
          await transport.sendRpc(item.kind, item.payload, clientMsgId: item.clientMsgId);
          await _db.deleteWorkOutboxItem(item.id);
          flushed++;
        } catch (e) {
          _lastError = e.toString();
          if (isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
            await _db.incrementWorkOutboxRetry(item.id, lastError: e.toString(), status: 'pending');
            break;
          }
          // Explicit non-transient server rejection: mark failed and continue draining queued items behind it.
          await _db.incrementWorkOutboxRetry(item.id, lastError: e.toString(), status: 'failed');
        }
      }
      _pendingOutbox = await _db.listWorkOutbox(sessionId: _session.id);
      if (!_disposed) {
        _rebuildStateFromAccumulator();
        _notifyImmediate();
      }
    } finally {
      _flushingOutbox = false;
    }
    return flushed;
  }

  /// Removes a queued offline command before it is sent.
  Future<void> cancelQueuedCommand(String clientMsgId) async {
    await _db.deleteWorkOutboxByClientMsgId(clientMsgId);
    _pendingOutbox = _pendingOutbox.where((item) => item.clientMsgId != clientMsgId).toList();
    if (!_disposed) {
      _rebuildStateFromAccumulator();
      _notifyImmediate();
    }
  }

  /// Flushes any debounced session-header SQLite write and coalesced UI
  /// notification immediately.
  Future<void> flushPendingPersistence() async {
    final notifyTimer = _notifyThrottleTimer;
    if (notifyTimer != null) {
      notifyTimer.cancel();
      _notifyThrottleTimer = null;
      if (_notifyPending && !_disposed) {
        _notifyPending = false;
        notifyListeners();
      }
    }
    if (_sessionSaveDirty || _sessionSaveTimer != null) {
      await _persistSessionNow();
    }
  }

  Future<void> _sendOrEnqueue({
    required String kind,
    required String clientMsgId,
    required Map<String, dynamic> params,
  }) async {
    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      try {
        await transport.sendRpc(kind, params, clientMsgId: clientMsgId);
        if (kind == 'turn.start') {
          _clearRemoteStateOverrides();
        }
        return;
      } catch (e) {
        _lastError = e.toString();
        if (!isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
          // Remote node explicitly rejected the RPC; do not replay via offline outbox.
          if (!_disposed) _notifyImmediate();
          return;
        }
      }
    }

    await _enqueueOutbox(kind: kind, clientMsgId: clientMsgId, params: params);
  }

  Future<void> _enqueueOutbox({
    required String kind,
    required String clientMsgId,
    required Map<String, dynamic> params,
  }) async {
    if (kind == 'turn.start') {
      _clearRemoteStateOverrides();
    }
    final item = WorkOutboxItem(
      id: newId(),
      sessionId: _session.id,
      nodeId: _session.nodeId,
      clientMsgId: clientMsgId,
      kind: kind,
      payload: params,
      status: 'pending',
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await _db.enqueueWorkOutbox(item);
    _pendingOutbox = await _db.listWorkOutbox(sessionId: _session.id);
    if (!_disposed) {
      _rebuildStateFromAccumulator();
      _notifyImmediate();
    }
  }

  void _clearRemoteStateOverrides() {
    _remoteTerminalStateOverride = null;
    _remoteZeroActiveAgentsOverride = false;
    _remoteOverrideSeq = 0;
  }

  static bool isTransportDisconnectError(Object error, {required bool transportConnected}) =>
      _isTransportDisconnectError(error, transportConnected: transportConnected);

  static bool _isTransportDisconnectError(Object error, {required bool transportConnected}) {
    if (!transportConnected) return true;
    if (error is SocketException ||
        error is IOException ||
        error is TimeoutException ||
        error is http.ClientException ||
        error is StateError) {
      return true;
    }
    if (error is ApiException) {
      final cause = error.cause;
      if (cause != null &&
          (cause is SocketException ||
              cause is IOException ||
              cause is TimeoutException ||
              cause is http.ClientException ||
              cause is StateError)) {
        return true;
      }
      // WorkTransportClient._teardownStreams completes pending RPCs with
      // ApiException('Connection closed') (no HTTP status or cause).
      // Explicit server RPC errors carry either an HTTP status or the remote
      // error string from `ok: false`.
      return error.status == null && error.message == 'Connection closed';
    }
    return false;
  }

  Future<void> _persistSessionNow() async {
    _sessionSaveTimer?.cancel();
    _sessionSaveTimer = null;
    _sessionSaveDirty = false;
    await _db.saveWorkSession(_session);
  }

  void _scheduleDebouncedSessionSave() {
    _sessionSaveDirty = true;
    _sessionSaveTimer?.cancel();
    _sessionSaveTimer = Timer(_kSessionSaveDebounce, () {
      _sessionSaveTimer = null;
      if (!_sessionSaveDirty || _disposed) return;
      _sessionSaveDirty = false;
      unawaited(_db.saveWorkSession(_session).catchError((Object _) {}));
    });
  }

  void _notifyImmediate() {
    _notifyThrottleTimer?.cancel();
    _notifyThrottleTimer = null;
    _notifyPending = false;
    if (!_disposed) notifyListeners();
  }

  void _notifyCoalesced() {
    if (_disposed) return;
    if (_notifyThrottleTimer == null) {
      // Deliver the first delta immediately (leading edge) and coalesce any
      // burst that follows within one frame window (33ms on Linux desktop, 16ms elsewhere).
      notifyListeners();
      _notifyThrottleTimer = Timer(_notifyCoalesceInterval, () {
        _notifyThrottleTimer = null;
        if (_notifyPending && !_disposed) {
          _notifyPending = false;
          notifyListeners();
        }
      });
    } else {
      _notifyPending = true;
    }
  }

  bool _hasRunningLocalEntries() {
    for (final entry in _state.entries) {
      if (entry is ToolCallEntry && entry.call.isRunning) return true;
      if (entry is ExplorationGroupEntry && entry.group.isRunning) return true;
      if (entry is ReasoningEntry && !entry.completed) return true;
    }
    return false;
  }

  int? _detectSequenceGapAfter(int prevLastSeq, List<WorkEvent> newEvents) {
    if (newEvents.isEmpty) return null;
    var expectedNext = prevLastSeq > 0 ? prevLastSeq + 1 : 0;
    for (final ev in newEvents) {
      if (ev.seq <= 0) continue;
      if (prevLastSeq > 0 && ev.seq <= prevLastSeq) continue;
      if (expectedNext == 0) {
        expectedNext = ev.seq + 1;
        continue;
      }
      if (ev.seq > expectedNext && !_seenSeqs.contains(expectedNext)) {
        return expectedNext - 1;
      }
      if (ev.seq >= expectedNext) {
        expectedNext = ev.seq + 1;
      }
    }
    return null;
  }

  void _scheduleGapRecovery(int afterSeq) {
    if (_disposed || afterSeq < 0) return;
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) return;

    final now = DateTime.now();
    final history = _gapRecoveryHistory[afterSeq];
    if (history != null) {
      if (now.difference(history.lastAttempt) < _kGapRecoveryCooldown) return;
      if (history.attempts >= _kMaxGapRecoveryAttempts) return;
    }

    if (_pendingGapAfterSeq == null || afterSeq < _pendingGapAfterSeq!) {
      _pendingGapAfterSeq = afterSeq;
    }
    if (_gapRecoveryInFlight || _gapRecoveryTimer != null) return;
    _gapRecoveryTimer = Timer(_kGapRecoveryDebounce, () {
      _gapRecoveryTimer = null;
      unawaited(_runGapRecovery());
    });
  }

  Future<void> _runGapRecovery() async {
    if (_disposed || _gapRecoveryInFlight) return;
    final initialAfterSeq = _pendingGapAfterSeq;
    _pendingGapAfterSeq = null;
    if (initialAfterSeq == null) return;

    var afterSeq = initialAfterSeq;
    // Skip fetching if all missing sequences arrived live during the debounce window.
    while (afterSeq < _state.lastSeq && _seenSeqs.contains(afterSeq + 1)) {
      afterSeq++;
    }
    if (afterSeq >= _state.lastSeq) return;

    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) return;

    final now = DateTime.now();
    final prev = _gapRecoveryHistory[afterSeq];
    if (prev != null &&
        (now.difference(prev.lastAttempt) < _kGapRecoveryCooldown || prev.attempts >= _kMaxGapRecoveryAttempts)) {
      return;
    }
    if (_gapRecoveryHistory.length >= 64) {
      _gapRecoveryHistory.remove(_gapRecoveryHistory.keys.first);
    }
    _gapRecoveryHistory[afterSeq] = (attempts: (prev?.attempts ?? 0) + 1, lastAttempt: now);

    _gapRecoveryInFlight = true;
    try {
      var cursor = afterSeq;
      const pageSize = 500;
      while (!_disposed && transport.isConnected) {
        final page = await transport.fetchSessionEvents(_session.id, afterSeq: cursor, limit: pageSize);
        if (_disposed || page.events.isEmpty) break;
        await applyBatchEvents(page.events);
        final nextCursor = page.events.fold<int>(cursor, (m, e) => e.seq > m ? e.seq : m);
        if (nextCursor <= cursor) break;
        cursor = nextCursor;
        if (!page.hasMore || cursor >= _state.lastSeq) break;
      }
    } catch (_) {
      // Best-effort background recovery; avoid surfacing transient failures as _lastError.
    } finally {
      _gapRecoveryInFlight = false;
      if (!_disposed && _pendingGapAfterSeq != null && _gapRecoveryTimer == null) {
        final nextGap = _pendingGapAfterSeq!;
        final hist = _gapRecoveryHistory[nextGap];
        if (hist == null ||
            (DateTime.now().difference(hist.lastAttempt) >= _kGapRecoveryCooldown &&
                hist.attempts < _kMaxGapRecoveryAttempts)) {
          _gapRecoveryTimer = Timer(_kGapRecoveryDebounce, () {
            _gapRecoveryTimer = null;
            unawaited(_runGapRecovery());
          });
        } else {
          _pendingGapAfterSeq = null;
        }
      }
    }
  }

  void _recomputeState() {
    _reducerAccumulator.resetAndReduce(_events);
    for (final id in _locallyEvictedApprovalIds) {
      _reducerAccumulator.evictStaleApproval(id);
    }
    _rebuildStateFromAccumulator();
  }

  void _rebuildStateFromAccumulator() {
    _state = _reducerAccumulator.build(pendingOutbox: _pendingOutbox);
  }

  static String _extractPreview(String raw, [int max = 120]) {
    final buf = StringBuffer();
    var wroteAny = false;
    var pendingSpace = false;
    var len = 0;
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      final isWs = cu <= 0x20
          ? (cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D || cu == 0x0B || cu == 0x0C)
          : (cu >= 0x85 &&
                (cu == 0x85 ||
                    cu == 0xA0 ||
                    cu == 0x1680 ||
                    (cu >= 0x2000 && cu <= 0x200A) ||
                    cu == 0x2028 ||
                    cu == 0x2029 ||
                    cu == 0x202F ||
                    cu == 0x205F ||
                    cu == 0x3000 ||
                    cu == 0xFEFF));
      if (isWs) {
        if (wroteAny) pendingSpace = true;
        continue;
      }
      if (pendingSpace) {
        if (len >= max) return '${buf.toString()}…';
        buf.writeCharCode(0x20);
        len++;
        pendingSpace = false;
      }
      if (len >= max) return '${buf.toString()}…';
      buf.writeCharCode(cu);
      len++;
      wroteAny = true;
    }
    return buf.toString();
  }

  void _syncBackgroundTask() {
    final shouldBeActive = sessionState.isActive;
    if (shouldBeActive && !_backgroundActive) {
      _backgroundActive = true;
      unawaited(BackgroundGeneration.start('work:${_session.id}'));
    } else if (!shouldBeActive && _backgroundActive) {
      _backgroundActive = false;
      unawaited(BackgroundGeneration.stop('work:${_session.id}'));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _completeAllModelWaiters();
    _notifyThrottleTimer?.cancel();
    _notifyThrottleTimer = null;
    _notifyPending = false;
    _gapRecoveryTimer?.cancel();
    _gapRecoveryTimer = null;
    _pendingGapAfterSeq = null;
    _gapRecoveryHistory.clear();
    _sessionSaveTimer?.cancel();
    _sessionSaveTimer = null;
    if (_sessionSaveDirty) {
      _sessionSaveDirty = false;
      unawaited(_db.saveWorkSession(_session).catchError((Object _) {}));
    }
    if (_backgroundActive) {
      _backgroundActive = false;
      unawaited(BackgroundGeneration.stop('work:${_session.id}'));
    }
    super.dispose();
  }
}

/// Resolves the effective canonical `providerId/modelId` ref for a Work session.
///
/// Priority:
/// 1. Current session model (`controller?.session.modelRef` or `session?.modelRef`),
///    or latest `AssistantMessageEntry` in `controller?.entries` with non-empty `modelId`.
/// 2. Node's remembered `defaultModelRef` (if resolvable in [settings] or when no
///    local chat models exist), else the most recently updated session in
///    [nodeSessions] with a non-empty `modelRef`.
/// 3. Concrete fallback from [settings] (preferring [allowedProviderIds] when
///    non-empty): `lastChatModelId`, `chatModelId`, first enabled chat model,
///    then first chat model overall.
/// 4. Empty string only when zero models exist in [settings].
String resolveEffectiveWorkModelRef(
  AppSettings settings, {
  WorkSessionController? controller,
  WorkSession? session,
  WorkNode? node,
  List<WorkSession> nodeSessions = const [],
  Set<String>? allowedProviderIds,
}) {
  final currentRef = (controller?.session.modelRef ?? '').trim().isNotEmpty
      ? controller!.session.modelRef.trim()
      : (session?.modelRef ?? '').trim();
  if (currentRef.isNotEmpty) {
    return canonicalWorkModelRef(settings, currentRef);
  }

  if (controller != null) {
    final entries = controller.entries;
    for (var i = entries.length - 1; i >= 0; i--) {
      final entry = entries[i];
      if (entry is AssistantMessageEntry) {
        final modelId = entry.modelId?.trim() ?? '';
        if (modelId.isNotEmpty) {
          return canonicalWorkModelRef(settings, modelId);
        }
      }
    }
  }

  final scoped = allowedProviderIds != null && allowedProviderIds.isNotEmpty;
  final allChat = settings.allModels(type: ModelType.chat);
  final allChatIncludingDisabled = settings.allModels(type: ModelType.chat, enabledOnly: false);
  final hasLocalChatModels = allChatIncludingDisabled.isNotEmpty;

  bool refAllowedByScope(String ref) {
    if (!scoped) return true;
    final localId = resolveLocalModelId(settings, ref);
    if (localId != null) {
      final found = settings.findModel(localId);
      return found != null && allowedProviderIds.contains(found.provider.id);
    }
    final slash = ref.indexOf('/');
    if (slash > 0 && slash < ref.length - 1) {
      final prefix = ref.substring(0, slash);
      final isUnimportedLocal = settings.providers.any((p) => p.id == prefix) && !allowedProviderIds.contains(prefix);
      return !isUnimportedLocal;
    }
    return !hasLocalChatModels;
  }

  final nodeRef = node?.defaultModelRef.trim() ?? '';
  if (nodeRef.isNotEmpty &&
      (resolveLocalModelId(settings, nodeRef) != null || !hasLocalChatModels || (scoped && nodeRef.contains('/'))) &&
      refAllowedByScope(nodeRef)) {
    return canonicalWorkModelRef(settings, nodeRef);
  }

  if (nodeSessions.isNotEmpty) {
    final sorted = [...nodeSessions]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    for (final s in sorted) {
      final ref = s.modelRef.trim();
      if (ref.isEmpty) continue;
      final canonical = canonicalWorkModelRef(settings, ref);
      if (canonical.isNotEmpty && (!isUuidLike(canonical) || !hasLocalChatModels) && refAllowedByScope(canonical)) {
        return canonical;
      }
    }
  }

  final candidateLast = settings.findModel(settings.lastChatModelId);
  final candidateDefault = settings.findModel(settings.chatModelId);
  final fallbackModel = scoped
      ? ((candidateLast != null && allowedProviderIds.contains(candidateLast.provider.id) ? candidateLast : null) ??
            (candidateDefault != null && allowedProviderIds.contains(candidateDefault.provider.id)
                ? candidateDefault
                : null) ??
            allChat.where((e) => allowedProviderIds.contains(e.provider.id)).firstOrNull ??
            allChatIncludingDisabled.where((e) => allowedProviderIds.contains(e.provider.id)).firstOrNull)
      : (candidateLast ?? candidateDefault ?? allChat.firstOrNull ?? allChatIncludingDisabled.firstOrNull);
  if (fallbackModel != null) {
    return canonicalWorkModelRef(settings, fallbackModel.model.id);
  }
  return '';
}
