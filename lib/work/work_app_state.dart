import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import '../ai/message.dart';
import '../chat/helpers.dart';
import '../core/accent_colors.dart';
import '../core/net.dart';
import '../core/util.dart';
import '../data/database.dart';
import '../data/proxy_config.dart';
import '../state/notifications.dart';
import '../state/settings_store.dart';
import 'work_crypto.dart';
import 'work_models.dart';
import 'work_session_controller.dart';
import 'work_sync_service.dart';
import 'work_transport.dart';

typedef WorkTransportFactory = WorkTransportClient Function({
  required WorkNode node,
  required WorkNodeSecrets secrets,
  ProxyConfig? proxy,
  bool direct,
  Future<void> Function(String newToken)? onTokenRefreshed,
  void Function(int latencyMs)? onLatencyMeasured,
  void Function(WorkConnectionState state, String? error)? onConnectionStateChanged,
});

/// Application-wide state coordinator for MewHub 2.0 Remote Work Mode.
///
/// Manages workspace mode switching (`chat` / `work`), remote node registry and
/// persistent connections, multi-session lifecycle and controllers, 500ms
/// debounced E2EE settings synchronization, offline outbox replay on reconnect,
/// aggregate approval/running badges, remote WorkPack update status, and the
/// Chat-to-Work ("聊转工") handoff wormhole.
class WorkAppState extends ChangeNotifier {
  WorkAppState({
    required this.store,
    required this.db,
    WorkSyncService? syncService,
    WorkTransportFactory? transportFactory,
    this.syncDebounce = const Duration(milliseconds: 500),
  }) : syncService = syncService ?? WorkSyncService(),
       _transportFactory = transportFactory ?? _defaultTransportFactory;

  final SettingsStore store;
  final AppDatabase db;
  final WorkSyncService syncService;
  final WorkTransportFactory _transportFactory;
  final Duration syncDebounce;

  AppWorkspaceMode _mode = AppWorkspaceMode.chat;
  List<WorkNode> _nodes = const [];
  String? _activeNodeId;
  List<WorkSession> _sessions = const [];
  String? _activeSessionId;
  List<WorkWorkspaceInfo> _activeWorkspaces = const [];
  List<WorkSkillInfo> _activeSkills = const [];
  String? _selectedWorkspaceFilter;

  final Map<String, WorkTransportClient> _transports = {};
  final Map<String, StreamSubscription<WorkEvent>> _eventSubs = {};
  final Map<String, Future<void>> _eventQueues = {};
  final Map<String, WorkSessionController> _controllers = {};
  final Map<String, WorkConnectionState> _connectionStates = {};
  final Map<String, String?> _connectionErrors = {};
  final Map<String, int?> _latencies = {};
  final Map<String, WorkPackStatus> _packStatusByNode = {};
  final Map<String, WorkNodeMetrics> _metricsByNode = {};
  final Map<String, Set<String>> _dismissedVersionNotices = {};
  final Map<String, WorkUpdateProgress> _updateProgressByNode = {};
  final Map<String, WorkUpgradeOutcome> _lastUpgradeOutcomeByNode = {};
  final Map<String, Timer> _updateDismissTimers = {};
  final Set<String> _remoteRestartSignaled = {};
  final Set<String> _activeManualUpgrades = {};
  final Map<String, String> _preUpgradeVersions = {};
  final Map<String, Future<void>> _postRestartWatchers = {};
  final Set<String> _notifiedCompletions = {};
  final Map<String, List<WorkSyncConflict>> _conflictsByNode = {};
  final Map<String, WorkVaultSyncStatus> _syncStatusByNode = {};
  final Map<String, Future<void>> _syncingSessionsByNode = {};
  final Map<String, Future<void>> _connectingByNode = {};
  final Set<String> _nodesWithAccessSecret = <String>{};
  final Map<String, Map<String, bool>> _workspacePinOverrides = {};
  final Map<String, bool> _sessionPinOverrides = {};
  final Map<String, int> _pendingRemoteReadSeqs = <String, int>{};
  final Set<String> _clientTitlingSessions = <String>{};

  String _clientAppVersion = '2.10.0';
  String? _pendingHandoffContext;
  String? _pendingHandoffTitle;
  Timer? _syncDebounceTimer;
  String? _lastSyncSettingsSignature;
  int _sessionOpenRevision = 0;
  bool _isAppInForeground = true;
  bool _initialized = false;
  bool _disposed = false;

  // ---------------------------------------------------------------- getters

  AppWorkspaceMode get mode => _mode;
  bool get isWorkMode => _mode == AppWorkspaceMode.work;
  bool get isAppInForeground => _isAppInForeground;
  bool get isInitialized => _initialized;
  String get clientAppVersion => _clientAppVersion;
  int get sessionOpenRevision => _sessionOpenRevision;
  bool hasLocalSecretForNode(String nodeId) => _nodesWithAccessSecret.contains(nodeId);

  void setAppInForeground(bool inForeground) {
    _isAppInForeground = inForeground;
  }

  @visibleForTesting
  void setClientAppVersionForTest(String version) {
    final trimmed = version.trim();
    if (trimmed.isEmpty || _clientAppVersion == trimmed) return;
    _clientAppVersion = trimmed;
    notifyListeners();
  }

  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(_nodes);
  String? get activeNodeId => _activeNodeId;
  WorkNode? get activeNode {
    final id = _activeNodeId;
    if (id == null) return _nodes.isEmpty ? null : _nodes.first;
    for (final node in _nodes) {
      if (node.id == id) return node;
    }
    return _nodes.isEmpty ? null : _nodes.first;
  }

  List<WorkWorkspaceInfo> get activeWorkspaces => List<WorkWorkspaceInfo>.unmodifiable(_activeWorkspaces);
  List<WorkSkillInfo> get activeSkills => List<WorkSkillInfo>.unmodifiable(_activeSkills);
  String? get selectedWorkspaceFilter => _selectedWorkspaceFilter;

  List<WorkSession> get sessions => List<WorkSession>.unmodifiable(_sessions);
  List<WorkSession> sessionsForNode(String nodeId) => _sessions.where((s) => s.nodeId == nodeId).toList();

  /// Returns whether [session] has no conversation history, pending work, or
  /// user/AI customization yet and can be hidden from history and reused.
  bool isUntouchedEmptySession(WorkSession session) {
    final ctrl = _controllers[session.id];
    if (ctrl != null &&
        (ctrl.entries.isNotEmpty ||
            ctrl.isRunning ||
            ctrl.pendingOutbox.isNotEmpty ||
            ctrl.cloudQueue.isNotEmpty ||
            ctrl.pendingApprovals.isNotEmpty)) {
      return false;
    }
    if (!session.isDefaultPlaceholderTitle ||
        session.titleSource == 'user' ||
        session.titleSource == 'ai' ||
        session.pinned ||
        session.state.isActive ||
        session.activeAgentCount > 0 ||
        session.queuedCount > 0 ||
        session.unreadApprovals > 0) {
      return false;
    }
    if (session.hasHistory == true) return false;
    if (session.hasHistory == false) return true;
    return session.lastPreview.trim().isEmpty &&
        session.lastCompletedSeq == 0 &&
        session.totalInputTokens == 0 &&
        session.totalOutputTokens == 0 &&
        session.filesChanged == 0 &&
        session.additions == 0 &&
        session.deletions == 0;
  }

  String? _preferredSessionId(String nodeId) {
    final nodeSessions = sessionsForNode(nodeId);
    if (nodeSessions.isEmpty) return null;
    final preferred = nodeSessions.where((s) => !isUntouchedEmptySession(s)).firstOrNull ?? nodeSessions.first;
    return preferred.id;
  }

  /// Returns the authoritative session state, preferring a live controller over
  /// cached session metadata.
  WorkSessionState effectiveSessionState(WorkSession session) {
    final ctrl = _controllers[session.id];
    if (ctrl != null) return ctrl.sessionState;
    return (_findSession(session.id) ?? session).state;
  }

  /// Returns the authoritative active sub-agent count, preferring a live
  /// controller (so detached helper agents remain visible) and otherwise
  /// returning `0` when the session is not in an active state.
  int effectiveActiveAgentCount(WorkSession session) {
    final ctrl = _controllers[session.id];
    if (ctrl != null) return ctrl.activeAgentCount;
    return effectiveSessionState(session).isActive ? (_findSession(session.id) ?? session).activeAgentCount : 0;
  }

  /// Returns whether [session] is currently active.
  bool isSessionRunning(WorkSession session) => effectiveSessionState(session).isActive;

  List<WorkSession> runningSessionsForNode(String nodeId) =>
      _sessions.where((s) => s.nodeId == nodeId && !s.archived && isSessionRunning(s)).toList();

  /// Returns whether [session] has an unread completed turn.
  ///
  /// When [excludeActiveForeground] is true, the active session is treated as
  /// read while Work mode is open in the foreground.
  bool isSessionUnread(WorkSession session, {bool excludeActiveForeground = true}) {
    if (session.archived) return false;
    final mem = _findSession(session.id) ?? session;
    if (mem.archived) return false;
    final ctrl = _controllers[session.id];
    if (effectiveSessionState(mem).isActive) return false;
    if (excludeActiveForeground &&
        _mode == AppWorkspaceMode.work &&
        _isAppInForeground &&
        _activeSessionId == session.id) {
      return false;
    }
    final completedSeq = math.max(
      session.lastCompletedSeq,
      math.max(mem.lastCompletedSeq, ctrl?.session.lastCompletedSeq ?? 0),
    );
    final readSeq = math.max(
      session.lastReadSeq,
      math.max(mem.lastReadSeq, math.max(ctrl?.session.lastReadSeq ?? 0, _pendingRemoteReadSeqs[session.id] ?? 0)),
    );
    return completedSeq > 0 && completedSeq > readSeq;
  }

  List<WorkSession> unreadCompletedSessionsForNode(String nodeId) =>
      _sessions.where((s) => s.nodeId == nodeId && isSessionUnread(s)).toList();

  int get unreadCompletedSessionCount => _sessions.where(isSessionUnread).length;

  int unreadCompletedCountForNode(String nodeId) => unreadCompletedSessionsForNode(nodeId).length;

  String? get activeSessionId => _activeSessionId;
  WorkSession? get activeSession {
    final id = _activeSessionId;
    if (id == null) return null;
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return null;
  }

  WorkSessionController? get activeSessionController =>
      _activeSessionId == null ? null : _controllers[_activeSessionId!];

  WorkSessionController? controllerForSession(String sessionId) => _controllers[sessionId];

  WorkTransportClient? transportForNode(String nodeId) => _transports[nodeId];

  WorkConnectionState connectionStateFor(String nodeId) =>
      _connectionStates[nodeId] ?? WorkConnectionState.disconnected;

  int? latencyFor(String nodeId) => _latencies[nodeId] ?? _findNode(nodeId)?.latencyMs;

  String? connectionErrorFor(String nodeId) => _connectionErrors[nodeId];

  WorkPackStatus? packStatusFor(String nodeId) => _packStatusByNode[nodeId];

  WorkNodeMetrics? metricsFor(String nodeId) => _metricsByNode[nodeId];

  WorkUpdateProgress? updateProgressFor(String nodeId) => _updateProgressByNode[nodeId];

  WorkUpgradeOutcome? lastUpgradeOutcomeFor(String nodeId) => _lastUpgradeOutcomeByNode[nodeId];

  /// Evaluates client/server/cloud version compatibility for [nodeId].
  WorkVersionAssessment versionStatusFor(String nodeId) {
    final node = _findNode(nodeId);
    final packStatus = _packStatusByNode[nodeId];
    final serverVersion = (packStatus != null && packStatus.currentVersion.trim().isNotEmpty)
        ? packStatus.currentVersion
        : (node?.packVersion ?? '');
    final cloudVersion = (packStatus != null && packStatus.availableVersion.trim().isNotEmpty)
        ? packStatus.availableVersion
        : (node?.availablePackVersion ?? '');
    return evaluateNodeVersionStatus(
      clientVersion: _clientAppVersion,
      serverVersion: serverVersion,
      cloudVersion: cloudVersion,
      minAppVersion: packStatus?.minAppVersion ?? '',
      lastCheckAtMs: packStatus?.lastCheckAtMs ?? 0,
      hasBeenChecked: packStatus?.hasBeenChecked ?? false,
    );
  }

  /// Session-scoped dismissal for a version mismatch banner on [nodeId].
  void dismissVersionNotice(String nodeId, String key) {
    final set = _dismissedVersionNotices.putIfAbsent(nodeId, () => <String>{});
    if (set.add(key)) {
      notifyListeners();
    }
  }

  bool isVersionNoticeDismissed(String nodeId, String key) => _dismissedVersionNotices[nodeId]?.contains(key) ?? false;

  List<WorkSyncConflict> conflictsFor(String nodeId) =>
      List<WorkSyncConflict>.unmodifiable(_conflictsByNode[nodeId] ?? const []);

  WorkVaultSyncStatus? syncStatusFor(String nodeId) => _syncStatusByNode[nodeId];

  WorkCloudKeyOverlapSummary? cloudKeyOverlapFor(String nodeId) {
    final node = _findNode(nodeId);
    final status = _syncStatusByNode[nodeId];
    if (node == null || status == null) return null;
    return computeCloudKeyOverlap(
      node: node,
      settings: store.value,
      remoteProviders: status.providers,
      cloudDeviceCount: status.deviceCount,
    );
  }

  /// Total unresolved approval requests across all remote work sessions.
  int get totalPendingApprovals {
    var total = 0;
    for (final s in _sessions) {
      final controller = _controllers[s.id];
      total += controller != null ? controller.pendingApprovals.length : s.unreadApprovals;
    }
    return total;
  }

  /// Number of work sessions currently active (running, waiting approval/input, or draining).
  int get runningSessionCount {
    var count = 0;
    for (final s in _sessions) {
      if (isSessionRunning(s)) count++;
    }
    return count;
  }

  /// Nodes reporting an available remote WorkPack update.
  List<WorkNode> get nodesWithPackUpdate => _nodes.where((node) {
    if (node.hasPackUpdate) return true;
    final status = _packStatusByNode[node.id];
    return status != null && status.hasUpdate;
  }).toList();

  String? get pendingHandoffContext => _pendingHandoffContext;
  String? get pendingHandoffTitle => _pendingHandoffTitle;

  // ---------------------------------------------------------------- lifecycle

  /// Loads persisted nodes/sessions from SQLite, subscribes to [SettingsStore]
  /// changes for debounced sync, and auto-connects strictly the single active node.
  Future<void> init({bool autoConnect = true}) async {
    if (_initialized || _disposed) return;
    try {
      final pkg = await PackageInfo.fromPlatform();
      final version = pkg.version.trim();
      if (version.isNotEmpty) {
        _clientAppVersion = version;
      }
    } catch (_) {
      // Safe fallback in headless tests without platform channels.
    }
    _nodes = await db.listWorkNodes();
    _sessions = await db.listWorkSessions();
    try {
      final allSecrets = await store.allWorkNodeSecrets();
      _nodesWithAccessSecret
        ..clear()
        ..addAll([
          for (final entry in allSecrets.entries)
            if (entry.value.accessSecret.trim().isNotEmpty) entry.key,
        ]);
    } catch (_) {}
    final savedActive = store.value.work.activeNodeId.trim();
    if (_nodes.isNotEmpty) {
      final hasSaved = savedActive.isNotEmpty && _nodes.any((n) => n.id == savedActive);
      _activeNodeId = hasSaved ? savedActive : _nodes.first.id;
    } else {
      _activeNodeId = null;
    }
    if (_activeNodeId != null) {
      _activeSessionId = _preferredSessionId(_activeNodeId!);
    } else {
      _activeSessionId = null;
    }
    _lastSyncSettingsSignature = _computeSyncSettingsSignature();
    store.addListener(_onSettingsStoreChanged);
    _initialized = true;
    notifyListeners();

    if (autoConnect && _activeNodeId != null) {
      final secrets = await store.getWorkNodeSecrets(_activeNodeId!);
      if (secrets != null && secrets.isBound) {
        unawaited(connectNode(_activeNodeId!));
      }
    }
    if (_activeSessionId != null) {
      unawaited(openSession(_activeSessionId!));
    }
  }

  /// Reloads persisted Work nodes, sessions, and local access-secret markers
  /// from storage (e.g. after restoring a backup) and reconciles active IDs.
  Future<void> reloadFromStorage() async {
    if (_disposed) return;
    _nodes = await db.listWorkNodes();
    _sessions = await db.listWorkSessions();
    try {
      final allSecrets = await store.allWorkNodeSecrets();
      _nodesWithAccessSecret
        ..clear()
        ..addAll([
          for (final entry in allSecrets.entries)
            if (entry.value.accessSecret.trim().isNotEmpty) entry.key,
        ]);
    } catch (_) {}
    if (_nodes.isEmpty) {
      _activeNodeId = null;
    } else if (_activeNodeId == null || !_nodes.any((n) => n.id == _activeNodeId)) {
      final savedActive = store.value.work.activeNodeId.trim();
      final hasSaved = savedActive.isNotEmpty && _nodes.any((n) => n.id == savedActive);
      _activeNodeId = hasSaved ? savedActive : _nodes.first.id;
    }
    if (_activeNodeId == null) {
      _activeSessionId = null;
    } else if (_activeSessionId == null ||
        !_sessions.any((s) => s.id == _activeSessionId && s.nodeId == _activeNodeId)) {
      _activeSessionId = _preferredSessionId(_activeNodeId!);
    }
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Called when the mobile app returns to foreground to immediately reconnect
  /// strictly the active node and refresh its sessions, workspaces, and skills.
  Future<void> onAppResumed() async {
    _isAppInForeground = true;
    if (_disposed) return;
    _maybeAutoMarkActiveSessionRead();
    final nodeId = _activeNodeId;
    if (nodeId == null) return;
    final transport = _transports[nodeId];
    if (transport == null) {
      final secrets = await store.getWorkNodeSecrets(nodeId);
      if (secrets != null && secrets.isBound) {
        unawaited(connectNode(nodeId));
      }
      return;
    }
    if (!transport.isConnected) {
      unawaited(transport.connect());
      return;
    }
    await Future.wait([refreshNodeSessions(nodeId), refreshActiveWorkspaces(), refreshActiveSkills()]);
    _maybeAutoMarkActiveSessionRead();
  }

  void setMode(AppWorkspaceMode next) {
    if (_mode == next) return;
    _mode = next;
    if (next == AppWorkspaceMode.work) {
      _maybeAutoMarkActiveSessionRead();
    }
    notifyListeners();
  }

  void _maybeAutoMarkActiveSessionRead() {
    if (_disposed || _mode != AppWorkspaceMode.work || !_isAppInForeground) return;
    final activeId = _activeSessionId;
    if (activeId == null) return;
    final active = _findSession(activeId);
    final activeCtrl = _controllers[activeId];
    final completedSeq = math.max(active?.lastCompletedSeq ?? 0, activeCtrl?.session.lastCompletedSeq ?? 0);
    final readSeq = math.max(
      active?.lastReadSeq ?? 0,
      math.max(activeCtrl?.session.lastReadSeq ?? 0, _pendingRemoteReadSeqs[activeId] ?? 0),
    );
    if (completedSeq > 0 && completedSeq > readSeq) {
      unawaited(markSessionRead(activeId));
    }
  }

  void toggleMode() => setMode(_mode == AppWorkspaceMode.chat ? AppWorkspaceMode.work : AppWorkspaceMode.chat);

  // ---------------------------------------------------------------- nodes

  /// Probes TLS/SPKI and binds a new or existing remote node via `POST /api/v1/auth/connect`.
  ///
  /// When the server uses a self-signed certificate without [expectedSpkiPin]
  /// and [allowTofuProbe] is false, returns a [WorkConnectResult] with
  /// `requiresTofuConfirmation == true` so the UI can ask the user to verify
  /// `shortFingerprint` before retrying with `expectedSpkiPin`.
  Future<WorkConnectResult> probeAndAddNode({
    required String address,
    required String accessSecret,
    int port = 8443,
    bool useTls = true,
    String? expectedSpkiPin,
    bool allowTofuProbe = false,
    String? name,
    ProxyConfig? proxy,
    bool direct = false,
    String clientProxyId = '',
    void Function(String spkiPin)? onCertificateObserved,
  }) async {
    final result = await WorkTransportClient.probeAndConnect(
      address,
      accessSecret,
      port: port,
      useTls: useTls,
      expectedSpkiPin: expectedSpkiPin,
      allowTofuProbe: allowTofuProbe,
      nodeName: name,
      proxy: proxy,
      direct: direct,
      onCertificateObserved: onCertificateObserved,
    );
    if (result.requiresTofuConfirmation || result.node == null || result.secrets == null) {
      return result;
    }

    final defaultEffort = WorkReasoningEffort.fromWire(store.value.work.defaultReasoningEffort);
    final defaultTier = defaultEffort.isUltra
        ? WorkExecutionTier.ultra
        : WorkExecutionTier.fromWire(store.value.work.defaultExecutionTier);
    final savedNode = result.node!.copyWith(
      defaultApprovalPolicy: WorkApprovalPolicy.fromWire(store.value.work.defaultApprovalPolicy),
      defaultReasoningEffort: defaultEffort,
      defaultExecutionTier: defaultTier,
      clientProxyId: clientProxyId,
    );
    await saveNode(savedNode, secrets: result.secrets);
    selectNode(savedNode.id);
    return WorkConnectResult(
      requiresTofuConfirmation: false,
      observedSpkiPin: result.observedSpkiPin,
      shortFingerprint: result.shortFingerprint,
      latencyMs: result.latencyMs,
      node: savedNode,
      secrets: result.secrets,
      capabilities: result.capabilities,
    );
  }

  /// Parses a `mewhub://pair/v1?d=...` QR URI and connects with its pinned certificate fingerprint.
  Future<WorkConnectResult> connectFromPairUri(
    String rawUri, {
    String? nameOverride,
    ProxyConfig? proxy,
    String? hostOverride,
    int? portOverride,
    bool trustFingerprintFromSsh = false,
    int maxRetries = 0,
  }) async {
    final payload = parsePairUri(rawUri);
    final resolvedName = (nameOverride != null && nameOverride.trim().isNotEmpty)
        ? nameOverride.trim()
        : payload.nodeName;
    final expectedPin = payload.normalizedCertPin.isEmpty ? null : payload.normalizedCertPin;

    final primaryHost = (hostOverride != null && hostOverride.trim().isNotEmpty)
        ? hostOverride.trim()
        : payload.resolvedAddress;
    final primaryPort = (portOverride != null && portOverride > 0) ? portOverride : payload.resolvedPort;
    final fallbackHost = payload.resolvedAddress.trim();
    final fallbackPort = payload.resolvedPort;

    final targets = <(String, int)>[(primaryHost, primaryPort)];
    if (fallbackHost.isNotEmpty && fallbackPort > 0 && (fallbackHost != primaryHost || fallbackPort != primaryPort)) {
      targets.add((fallbackHost, fallbackPort));
    }

    const backoffsMs = <int>[600, 1200, 2000, 2500];
    Future<WorkConnectResult> attemptTarget(String host, int port) async {
      final totalAttempts = maxRetries > 0 ? maxRetries + 1 : 1;
      Object? lastError;
      for (var attempt = 0; attempt < totalAttempts; attempt++) {
        try {
          var res = await probeAndAddNode(
            address: host,
            accessSecret: payload.accessSecret,
            port: port,
            useTls: payload.resolvedUseTls,
            expectedSpkiPin: expectedPin,
            name: resolvedName,
            proxy: proxy,
          );
          if (res.requiresTofuConfirmation && trustFingerprintFromSsh && res.observedSpkiPin.isNotEmpty) {
            res = await probeAndAddNode(
              address: host,
              accessSecret: payload.accessSecret,
              port: port,
              useTls: payload.resolvedUseTls,
              expectedSpkiPin: res.observedSpkiPin,
              name: resolvedName,
              proxy: proxy,
            );
          }
          return res;
        } catch (e) {
          lastError = e;
          if (attempt + 1 >= totalAttempts || !_isRetryablePairConnectError(e)) {
            rethrow;
          }
          final delayMs = backoffsMs[attempt < backoffsMs.length ? attempt : backoffsMs.length - 1];
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }
      }
      throw lastError ?? StateError('Failed to connect to $host:$port');
    }

    WorkConnectResult? res;
    Object? firstError;
    for (var i = 0; i < targets.length; i++) {
      final (host, port) = targets[i];
      try {
        res = await attemptTarget(host, port);
        break;
      } catch (e) {
        firstError ??= e;
        final canFallback = i + 1 < targets.length && _isRetryablePairConnectError(e);
        if (!canFallback) rethrow;
      }
    }
    if (res == null) {
      throw firstError ?? StateError('Failed to connect from pair URI');
    }

    final node = res.node;
    if (res.requiresTofuConfirmation || node == null) return res;
    final hasExplicitPairHint =
        payload.agentKind.trim().isNotEmpty ||
        payload.engineId.trim().isNotEmpty ||
        payload.resolvedPort == 8445 ||
        payload.resolvedPort == 8446 ||
        payload.resolvedPort == 8447 ||
        payload.resolvedPort == 8448;
    final capsHaveExplicitAgent =
        (res.capabilities?.agentKind.trim().isNotEmpty ?? false) ||
        (res.capabilities?.defaultEngineId.trim().isNotEmpty ?? false);
    if (hasExplicitPairHint && !capsHaveExplicitAgent) {
      final patched = node.copyWith(agentKind: payload.resolvedAgentKind, defaultEngineId: payload.resolvedEngineId);
      await saveNode(patched);
      return WorkConnectResult(
        requiresTofuConfirmation: false,
        observedSpkiPin: res.observedSpkiPin,
        shortFingerprint: res.shortFingerprint,
        latencyMs: res.latencyMs,
        node: patched,
        secrets: res.secrets,
        capabilities: res.capabilities,
      );
    }
    return res;
  }

  /// Immediately persists a [WorkNode] and [WorkNodeSecrets] parsed from a
  /// `mewhub://pair/v1?d=...` URI even when the external HTTPS port is not yet
  /// reachable from this device.
  Future<WorkNode> saveUnboundNodeFromPairUri(
    String rawUri, {
    String? nameOverride,
    String? hostOverride,
    int? portOverride,
    ProxyConfig? proxy,
    WorkNodeSecrets? preboundSecrets,
    bool select = true,
  }) async {
    final payload = parsePairUri(rawUri);
    final host = (hostOverride != null && hostOverride.trim().isNotEmpty)
        ? hostOverride.trim()
        : payload.resolvedAddress;
    final port = (portOverride != null && portOverride > 0) ? portOverride : payload.resolvedPort;
    final resolvedName = (nameOverride != null && nameOverride.trim().isNotEmpty)
        ? nameOverride.trim()
        : (payload.nodeName.trim().isNotEmpty ? payload.nodeName.trim() : host);
    final resolvedNodeId = payload.nodeId.trim().isNotEmpty ? payload.nodeId.trim() : newId();
    final defaultEffort = WorkReasoningEffort.fromWire(store.value.work.defaultReasoningEffort);
    final defaultTier = defaultEffort.isUltra
        ? WorkExecutionTier.ultra
        : WorkExecutionTier.fromWire(store.value.work.defaultExecutionTier);

    final node = WorkNode(
      id: resolvedNodeId,
      name: resolvedName,
      address: host,
      port: port,
      useTls: payload.resolvedUseTls,
      spkiPin: payload.normalizedCertPin,
      agentKind: payload.resolvedAgentKind,
      defaultEngineId: payload.resolvedEngineId,
      defaultApprovalPolicy: WorkApprovalPolicy.fromWire(store.value.work.defaultApprovalPolicy),
      defaultReasoningEffort: defaultEffort,
      defaultExecutionTier: defaultTier,
      clientProxyId: proxy?.id ?? '',
      online: false,
    );
    final secrets =
        preboundSecrets ?? WorkNodeSecrets(accessSecret: payload.accessSecret, spkiPin: payload.normalizedCertPin);
    await saveNode(node, secrets: secrets);

    if (select) {
      final changed = _activeNodeId != node.id;
      _activeNodeId = node.id;
      if (changed) {
        _selectedWorkspaceFilter = null;
        _activeWorkspaces = const [];
        _activeSkills = const [];
        _activeSessionId = _preferredSessionId(node.id);
      }
      if (store.value.work.activeNodeId != node.id) {
        store.update((s) => s.copyWith(work: s.work.copyWith(activeNodeId: node.id)));
      }
      notifyListeners();
    }
    return node;
  }

  static bool _isRetryablePairConnectError(Object error) {
    if (error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is http.ClientException ||
        error is IOException) {
      return true;
    }
    if (error is ApiException) {
      final cause = error.cause;
      if (cause is TimeoutException ||
          cause is SocketException ||
          cause is HttpException ||
          cause is http.ClientException ||
          cause is IOException) {
        return true;
      }
      final status = error.status;
      return status == null || status == 502 || status == 503 || status == 504;
    }
    return false;
  }

  /// Persists a [WorkNode] to SQLite and optionally stores its sensitive credentials
  /// in `mewhub.work.secrets.v1`.
  Future<void> saveNode(WorkNode node, {WorkNodeSecrets? secrets}) async {
    final normalizedNode = node.defaultReasoningEffort.isUltra && node.defaultExecutionTier != WorkExecutionTier.ultra
        ? node.copyWith(defaultExecutionTier: WorkExecutionTier.ultra)
        : node;
    await db.saveWorkNode(normalizedNode);
    if (secrets != null) {
      await store.saveWorkNodeSecrets(normalizedNode.id, secrets);
      if (secrets.accessSecret.trim().isNotEmpty) {
        _nodesWithAccessSecret.add(normalizedNode.id);
      } else {
        _nodesWithAccessSecret.remove(normalizedNode.id);
      }
    }
    _upsertNodeInMemory(normalizedNode);
    final existingTransport = _transports[normalizedNode.id];
    if (existingTransport != null && secrets != null) {
      existingTransport.updateNodeAndSecrets(normalizedNode, secrets);
    }
    notifyListeners();
  }

  /// Updates node-level sandbox network access optimistically and syncs it to
  /// the connected remote daemon, reverting locally on non-404/405 failures.
  Future<void> setNodeSandboxNetwork(String nodeId, bool enabled) async {
    final previous = _findNode(nodeId);
    if (previous == null) return;
    final optimistic = previous.copyWith(sandboxNetwork: enabled);
    await db.saveWorkNode(optimistic);
    _upsertNodeInMemory(optimistic);
    if (!_disposed) notifyListeners();

    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) return;

    try {
      final confirmed = await transport.updateNodeSandboxNetwork(enabled);
      if (confirmed != null && confirmed != enabled) {
        final current = _findNode(nodeId) ?? optimistic;
        final synced = current.copyWith(sandboxNetwork: confirmed);
        await db.saveWorkNode(synced);
        _upsertNodeInMemory(synced);
        if (!_disposed) notifyListeners();
      }
    } catch (_) {
      final reverted = (_findNode(nodeId) ?? optimistic).copyWith(sandboxNetwork: previous.sandboxNetwork);
      await db.saveWorkNode(reverted);
      _upsertNodeInMemory(reverted);
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Removes a node, tears down its transport, deletes its sessions/events/outbox
  /// from SQLite, and removes its secrets from `mewhub.work.secrets.v1`.
  Future<void> removeNode(String nodeId) async {
    await disconnectNode(nodeId);
    await _closeTransport(nodeId);
    final removedSessionIds = _sessions.where((s) => s.nodeId == nodeId).map((s) => s.id).toSet();
    for (final sid in removedSessionIds) {
      _controllers.remove(sid)?.dispose();
    }
    await db.deleteWorkNode(nodeId);
    await store.deleteWorkNodeSecrets(nodeId);
    _nodesWithAccessSecret.remove(nodeId);
    syncService.resetNodeSyncState(nodeId);

    _nodes = _nodes.where((n) => n.id != nodeId).toList();
    _sessions = _sessions.where((s) => s.nodeId != nodeId).toList();
    _connectionStates.remove(nodeId);
    _connectionErrors.remove(nodeId);
    _latencies.remove(nodeId);
    _packStatusByNode.remove(nodeId);
    _metricsByNode.remove(nodeId);
    _dismissedVersionNotices.remove(nodeId);
    _updateDismissTimers.remove(nodeId)?.cancel();
    _remoteRestartSignaled.remove(nodeId);
    _activeManualUpgrades.remove(nodeId);
    _preUpgradeVersions.remove(nodeId);
    unawaited(_postRestartWatchers.remove(nodeId));
    _updateProgressByNode.remove(nodeId);
    _lastUpgradeOutcomeByNode.remove(nodeId);
    _conflictsByNode.remove(nodeId);
    _syncStatusByNode.remove(nodeId);
    _workspacePinOverrides.remove(nodeId);
    _sessionPinOverrides.removeWhere((id, _) => removedSessionIds.contains(id));
    _pendingRemoteReadSeqs.removeWhere((id, _) => removedSessionIds.contains(id));

    if (_activeNodeId == nodeId) {
      _activeNodeId = _nodes.isEmpty ? null : _nodes.first.id;
      _activeWorkspaces = const [];
      _activeSkills = const [];
      _selectedWorkspaceFilter = null;
    }
    if (_activeSessionId != null && removedSessionIds.contains(_activeSessionId)) {
      _activeSessionId = _activeNodeId == null ? null : _preferredSessionId(_activeNodeId!);
    }

    // Clean per-node sync allowlist entries and update persisted activeNodeId.
    store.update((s) {
      final w = s.work;
      final providersMap = Map<String, List<String>>.from(w.syncedProvidersByNode)..remove(nodeId);
      final mcpMap = Map<String, List<String>>.from(w.syncedMcpByNode)..remove(nodeId);
      final searchMap = Map<String, bool>.from(w.syncSearchByNode)..remove(nodeId);
      final promptsMap = Map<String, bool>.from(w.syncPromptsByNode)..remove(nodeId);
      return s.copyWith(
        work: w.copyWith(
          activeNodeId: w.activeNodeId == nodeId ? (_activeNodeId ?? '') : w.activeNodeId,
          syncedProvidersByNode: providersMap,
          syncedMcpByNode: mcpMap,
          syncSearchByNode: searchMap,
          syncPromptsByNode: promptsMap,
        ),
      );
    });

    notifyListeners();
  }

  /// Selects [nodeId] as the sole active node, persists it, disconnects all other
  /// connected nodes, connects [nodeId], refreshes its workspaces/skills/sessions,
  /// and selects its most recent session (or `null` if none).
  void selectNode(String nodeId) {
    final changed = _activeNodeId != nodeId;
    _activeNodeId = nodeId;
    if (changed) {
      _selectedWorkspaceFilter = null;
      _activeWorkspaces = const [];
      _activeSkills = const [];
      _activeSessionId = _preferredSessionId(nodeId);
    }
    if (store.value.work.activeNodeId != nodeId) {
      store.update((s) => s.copyWith(work: s.work.copyWith(activeNodeId: nodeId)));
    }
    notifyListeners();
    unawaited(_switchToActiveNode(nodeId));
  }

  Future<void> _switchToActiveNode(String nodeId) async {
    if (_disposed) return;
    // Disconnect every other connected node to enforce strict single active node.
    final otherIds = _transports.keys.where((id) => id != nodeId).toList();
    for (final otherId in otherIds) {
      final other = _transports[otherId];
      if (other != null &&
          (other.isConnected ||
              _connectionStates[otherId] == WorkConnectionState.connecting ||
              _connectionStates[otherId] == WorkConnectionState.reconnecting)) {
        await disconnectNode(otherId);
      }
    }
    if (_disposed || _activeNodeId != nodeId) return;

    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) {
      await connectNode(nodeId);
    } else {
      await Future.wait([refreshActiveWorkspaces(), refreshActiveSkills(), refreshNodeSessions(nodeId)]);
    }
    if (_disposed || _activeNodeId != nodeId) return;
    final nextSessionId = _preferredSessionId(nodeId);
    if (_activeSessionId != nextSessionId) {
      _activeSessionId = nextSessionId;
      notifyListeners();
    }
    if (nextSessionId != null) {
      unawaited(openSession(nextSessionId).then<void>((_) {}, onError: (Object _) {}));
    }
  }

  /// Opens the persistent WSS (with SSE fallback) connection for [nodeId].
  Future<void> connectNode(String nodeId) {
    if (_disposed) return Future<void>.value();
    final inflight = _connectingByNode[nodeId];
    if (inflight != null) return inflight;
    late final Future<void> future;
    future = _connectNodeImpl(nodeId).whenComplete(() {
      if (identical(_connectingByNode[nodeId], future)) {
        _connectingByNode.remove(nodeId);
      }
    });
    _connectingByNode[nodeId] = future;
    return future;
  }

  Future<void> _connectNodeImpl(String nodeId) async {
    if (_disposed) return;
    var node = _findNode(nodeId);
    if (node == null) return;
    var secrets = await store.getWorkNodeSecrets(nodeId);
    if (secrets == null) return;
    if (!secrets.isBound) {
      if (secrets.accessSecret.trim().isEmpty) return;
      _connectionStates[nodeId] = WorkConnectionState.connecting;
      _connectionErrors[nodeId] = null;
      if (!_disposed) notifyListeners();
      try {
        final expectedPin = node.spkiPin.trim().isNotEmpty
            ? node.spkiPin.trim()
            : (secrets.spkiPin.trim().isNotEmpty ? secrets.spkiPin.trim() : null);
        final proxy = _resolveProxyForNode(node);
        final direct = node.clientProxyId == 'direct';
        final bindRes = await WorkTransportClient.probeAndConnect(
          node.address,
          secrets.accessSecret,
          port: node.port,
          useTls: node.useTls,
          expectedSpkiPin: expectedPin,
          nodeName: node.name,
          proxy: proxy,
          direct: direct,
        );
        if (bindRes.requiresTofuConfirmation) {
          _connectionStates[nodeId] = WorkConnectionState.error;
          _connectionErrors[nodeId] = 'TLS verification required (${bindRes.shortFingerprint})';
          if (!_disposed) notifyListeners();
          return;
        }
        final boundSecrets = bindRes.secrets;
        if (boundSecrets == null || !boundSecrets.isBound) {
          _connectionStates[nodeId] = WorkConnectionState.error;
          _connectionErrors[nodeId] = 'Failed to bind remote node session';
          if (!_disposed) notifyListeners();
          return;
        }
        secrets = boundSecrets;
        final resolvedPin = bindRes.observedSpkiPin.isNotEmpty ? bindRes.observedSpkiPin : node.spkiPin;
        final boundNode = bindRes.capabilities != null
            ? _mergeNodeFromCapabilities(
                node.copyWith(spkiPin: resolvedPin, latencyMs: bindRes.latencyMs ?? node.latencyMs),
                bindRes.capabilities!,
                online: false,
              )
            : (bindRes.node != null
                  ? node.copyWith(
                      spkiPin: resolvedPin,
                      latencyMs: bindRes.latencyMs ?? node.latencyMs,
                      protocolVersion: bindRes.node!.protocolVersion,
                      agentKind: bindRes.node!.agentKind.isNotEmpty ? bindRes.node!.agentKind : node.agentKind,
                      defaultEngineId: bindRes.node!.defaultEngineId.isNotEmpty
                          ? bindRes.node!.defaultEngineId
                          : node.defaultEngineId,
                      codexVersion: bindRes.node!.codexVersion.isNotEmpty
                          ? bindRes.node!.codexVersion
                          : node.codexVersion,
                      claudeVersion: bindRes.node!.claudeVersion.isNotEmpty
                          ? bindRes.node!.claudeVersion
                          : node.claudeVersion,
                      opencodeVersion: bindRes.node!.opencodeVersion.isNotEmpty
                          ? bindRes.node!.opencodeVersion
                          : node.opencodeVersion,
                      agentCliVersion: bindRes.node!.agentCliVersion.isNotEmpty
                          ? bindRes.node!.agentCliVersion
                          : node.agentCliVersion,
                    )
                  : node.copyWith(spkiPin: resolvedPin));
        await saveNode(boundNode, secrets: secrets);
        node = _findNode(nodeId) ?? boundNode;
      } catch (e) {
        _connectionStates[nodeId] = WorkConnectionState.error;
        _connectionErrors[nodeId] = e.toString();
        if (!_disposed) notifyListeners();
        return;
      }
    }

    if (_disposed) return;
    _activeNodeId ??= nodeId;
    // Disconnect any other connected nodes so at most one node remains active.
    for (final otherId in _transports.keys.toList()) {
      if (otherId == nodeId) continue;
      final other = _transports[otherId];
      if (other != null &&
          (other.isConnected ||
              _connectionStates[otherId] == WorkConnectionState.connecting ||
              _connectionStates[otherId] == WorkConnectionState.reconnecting)) {
        await disconnectNode(otherId);
      }
    }
    if (_disposed) return;

    final transport = _ensureTransport(node, secrets);
    await transport.connect();
  }

  /// Disconnects [nodeId] without deleting it.
  Future<void> disconnectNode(String nodeId) async {
    final transport = _transports[nodeId];
    if (transport != null) {
      await transport.disconnect();
    }
    _connectionStates[nodeId] = WorkConnectionState.disconnected;
    _updateNodeOnlineStatus(nodeId, online: false);
    notifyListeners();
  }

  // ---------------------------------------------------------------- workspaces & skills

  /// Updates the active workspace filter (`null` = all, `'_none'` = No Project, or workspace id/path).
  void setWorkspaceFilter(String? filter) {
    final normalized = (filter == null || filter.trim().isEmpty) ? null : filter.trim();
    if (_selectedWorkspaceFilter == normalized) return;
    _selectedWorkspaceFilter = normalized;
    notifyListeners();
  }

  /// Fetches the remote workspace list for the active node.
  Future<List<WorkWorkspaceInfo>> refreshActiveWorkspaces() async {
    final nodeId = _activeNodeId;
    if (_disposed || nodeId == null) return _activeWorkspaces;
    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) return _activeWorkspaces;
    try {
      final list = await transport.listWorkspaces();
      if (_disposed || _activeNodeId != nodeId) return _activeWorkspaces;
      _activeWorkspaces = list.map((ws) => _mergeWorkspacePinState(nodeId, ws)).toList();
      notifyListeners();
    } catch (_) {}
    return _activeWorkspaces;
  }

  /// Returns whether [workspaceKey] is pinned on [nodeId], honoring in-flight
  /// overrides, server-provided [WorkWorkspaceInfo.pinned], and local fallback pins.
  bool isWorkspacePinned(String nodeId, String workspaceKey, {WorkWorkspaceInfo? workspace}) {
    final resolvedWs = workspace ?? (nodeId == _activeNodeId ? _findActiveWorkspaceByKey(workspaceKey) : null);
    final candidates = _workspacePinCandidates(workspaceKey, resolvedWs);
    final overrides = _workspacePinOverrides[nodeId];
    if (overrides != null) {
      for (final c in candidates) {
        final override = overrides[c];
        if (override != null) return override;
      }
    }
    if (resolvedWs != null && resolvedWs.pinned) return true;
    return _isInPinnedWorkspaceList(store.value.work.pinnedWorkspacesFor(nodeId), candidates);
  }

  /// Toggles the pinned status of [workspaceKey] locally immediately and syncs
  /// registered workspaces to the connected node.
  Future<void> togglePinWorkspace(String workspaceKey, {String? nodeId}) async {
    final targetNodeId = nodeId ?? _activeNodeId;
    if (targetNodeId == null) return;
    final trimmed = workspaceKey.trim();
    if (trimmed.isEmpty) return;

    final ws = targetNodeId == _activeNodeId ? _findActiveWorkspaceByKey(trimmed) : null;
    final candidates = _workspacePinCandidates(trimmed, ws);
    final canonicalKey = _canonicalWorkspacePinKey(trimmed, ws);
    if (canonicalKey.isEmpty) return;

    final nextPinned = !isWorkspacePinned(targetNodeId, trimmed, workspace: ws);
    final nodeOverrides = _workspacePinOverrides.putIfAbsent(targetNodeId, () => <String, bool>{});
    for (final c in candidates) {
      nodeOverrides[c] = nextPinned;
    }

    store.update((s) {
      final currentMap = Map<String, List<String>>.from(s.work.pinnedWorkspacesByNode);
      final currentList = [...(currentMap[targetNodeId] ?? const <String>[])];
      final candidateSet = candidates.toSet();
      currentList.removeWhere((item) => candidateSet.contains(_normalizeWorkspacePath(item)));
      if (nextPinned) {
        currentList.add(canonicalKey);
      }
      if (currentList.isEmpty) {
        currentMap.remove(targetNodeId);
      } else {
        currentMap[targetNodeId] = currentList;
      }
      return s.copyWith(work: s.work.copyWith(pinnedWorkspacesByNode: currentMap));
    });

    if (targetNodeId == _activeNodeId && ws != null) {
      final nextWorkspaces = [..._activeWorkspaces];
      final idx = nextWorkspaces.indexWhere((w) => w.id == ws.id);
      if (idx >= 0) {
        nextWorkspaces[idx] = ws.copyWith(pinned: nextPinned);
        _activeWorkspaces = nextWorkspaces;
      }
    }
    if (!_disposed) notifyListeners();

    if (ws != null) {
      final transport = _transports[targetNodeId];
      if (transport != null && transport.isConnected) {
        try {
          final updated = await transport.updateWorkspace(ws.id, pinned: nextPinned);
          if (_disposed) return;
          if (updated.pinned == nextPinned) {
            final activeOverrides = _workspacePinOverrides[targetNodeId];
            if (activeOverrides != null) {
              for (final c in candidates) {
                activeOverrides.remove(c);
              }
              if (activeOverrides.isEmpty) _workspacePinOverrides.remove(targetNodeId);
            }
          }
          if (targetNodeId == _activeNodeId) {
            final merged = _mergeWorkspacePinState(targetNodeId, updated);
            final nextWorkspaces = [..._activeWorkspaces];
            final idx = nextWorkspaces.indexWhere((w) => w.id == ws.id || w.id == updated.id);
            if (idx >= 0) {
              nextWorkspaces[idx] = merged;
              _activeWorkspaces = nextWorkspaces;
              notifyListeners();
            }
          }
        } catch (_) {}
      }
    }
  }

  /// Switches the active empty session to [targetWorkspaceId] in place when
  /// possible, or creates a new session in [targetWorkspaceId] otherwise.
  Future<WorkSessionController> switchActiveSessionWorkspace(String targetWorkspaceId, {String? nodeId}) async {
    final targetNodeId = nodeId ?? _activeNodeId;
    if (targetNodeId == null) {
      throw StateError('No remote Work node configured');
    }
    final trimmedTarget = targetWorkspaceId.trim();
    final normalizedTarget = trimmedTarget.isEmpty ? '_none' : trimmedTarget;
    final isNoProjectTarget = normalizedTarget == '_none';
    final targetWs = (targetNodeId == _activeNodeId && !isNoProjectTarget)
        ? _findActiveWorkspaceByKey(normalizedTarget)
        : null;

    final session = activeSession;
    final controller = activeSessionController;
    final isEmptySession = session != null && session.nodeId == targetNodeId && isUntouchedEmptySession(session);

    if (!isEmptySession) {
      return createSession(nodeId: targetNodeId, workspacePath: normalizedTarget);
    }

    final expectedPath = isNoProjectTarget
        ? '_none'
        : (targetWs?.id.isNotEmpty == true ? targetWs!.id : normalizedTarget);
    final expectedName = isNoProjectTarget ? '' : (targetWs?.name ?? '');
    final expectedBranch = isNoProjectTarget ? '' : (targetWs?.gitBranch ?? '');

    final transport = _transports[targetNodeId];
    if (transport != null && transport.isConnected) {
      WorkSession? remote;
      try {
        remote = await transport.updateRemoteSession(session.id, workspaceId: normalizedTarget);
      } on ApiException catch (e) {
        if (e.status == 409) {
          return createSession(nodeId: targetNodeId, workspacePath: normalizedTarget);
        }
        rethrow;
      }
      final matched =
          remote != null &&
          (isNoProjectTarget
              ? remote.isNoProject
              : (remote.workspacePath == normalizedTarget ||
                    (remote.workspacePath.trim().isNotEmpty &&
                        _normalizeWorkspacePath(remote.workspacePath) == _normalizeWorkspacePath(normalizedTarget)) ||
                    (targetWs != null &&
                        (remote.workspacePath == targetWs.id ||
                            (targetWs.path.trim().isNotEmpty &&
                                remote.workspacePath.trim().isNotEmpty &&
                                _normalizeWorkspacePath(remote.workspacePath) ==
                                    _normalizeWorkspacePath(targetWs.path))))));
      if (!matched) {
        return createSession(nodeId: targetNodeId, workspacePath: normalizedTarget);
      }

      final updated = session.copyWith(
        workspacePath: isNoProjectTarget
            ? '_none'
            : (remote.workspacePath.isNotEmpty ? remote.workspacePath : expectedPath),
        workspaceName: isNoProjectTarget ? '' : (remote.workspaceName.isNotEmpty ? remote.workspaceName : expectedName),
        gitBranch: isNoProjectTarget ? '' : (remote.gitBranch.isNotEmpty ? remote.gitBranch : expectedBranch),
        title: remote.title.isNotEmpty ? remote.title : session.title,
        hasHistory: remote.hasHistory ?? session.hasHistory,
        titleSource: remote.titleSource.isNotEmpty ? remote.titleSource : session.titleSource,
        approvalPolicy: remote.approvalPolicy,
        updatedAt: remote.updatedAt,
      );
      await db.saveWorkSession(updated);
      _upsertSessionInMemory(updated);
      _activeNodeId = targetNodeId;
      _activeSessionId = updated.id;
      final ensured = controller ?? await _ensureController(updated);
      ensured.mergeRemoteMetadata(updated);
      if (!_disposed) notifyListeners();
      return ensured;
    }

    final offlineTitle = session.isDefaultPlaceholderTitle
        ? (isNoProjectTarget ? 'Scratch session' : (expectedName.isNotEmpty ? 'Work session in $expectedName' : ''))
        : session.title;
    final updated = session.copyWith(
      workspacePath: expectedPath,
      workspaceName: expectedName,
      gitBranch: expectedBranch,
      title: offlineTitle,
      updatedAt: DateTime.now(),
    );
    await db.saveWorkSession(updated);
    _upsertSessionInMemory(updated);
    _activeNodeId = targetNodeId;
    _activeSessionId = updated.id;
    final ensured = controller ?? await _ensureController(updated);
    ensured.mergeRemoteMetadata(updated);
    if (!_disposed) notifyListeners();
    return ensured;
  }

  /// Fetches git branches for [workspaceId] on [nodeId], returning an empty list
  /// when offline, non-git, or on error.
  Future<List<WorkGitBranch>> fetchWorkspaceBranches(String workspaceId, {String? nodeId}) async {
    final targetNodeId = nodeId ?? _activeNodeId;
    if (_disposed || targetNodeId == null) return const [];
    final transport = _transports[targetNodeId];
    if (transport == null || !transport.isConnected) return const [];
    final trimmed = workspaceId.trim();
    if (trimmed.isEmpty || trimmed == '_none') return const [];
    try {
      return await transport.gitBranches(trimmed);
    } catch (_) {
      return const [];
    }
  }

  /// Checks out (or creates and checks out) [branch] for [workspaceId] on [nodeId],
  /// updating cached workspace metadata and matching sessions.
  Future<String> checkoutWorkspaceBranch(
    String workspaceId, {
    required String branch,
    bool create = false,
    String? nodeId,
  }) async {
    final targetNodeId = nodeId ?? _activeNodeId;
    if (targetNodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(targetNodeId);
    final res = await transport.gitCheckout(workspaceId, branch: branch, create: create);
    final resolvedBranch = asStr(res['branch'], branch).trim();

    WorkWorkspaceInfo? existingWs;
    if (targetNodeId == _activeNodeId) {
      existingWs = _findActiveWorkspaceByKey(workspaceId);
    }
    WorkWorkspaceInfo? returnedWs;
    final rawWs = res['workspace'];
    if (rawWs is Map) {
      final parsed = WorkWorkspaceInfo.fromJson(asMap(rawWs));
      returnedWs = parsed.copyWith(
        gitBranch: parsed.gitBranch.isNotEmpty ? parsed.gitBranch : resolvedBranch,
        hasBranches: parsed.hasBranches ?? true,
      );
    }

    if (!_disposed && targetNodeId == _activeNodeId) {
      final nextWorkspaces = [..._activeWorkspaces];
      final idx = nextWorkspaces.indexWhere(
        (w) =>
            w.id == workspaceId ||
            (existingWs != null && w.id == existingWs.id) ||
            (returnedWs != null && w.id == returnedWs.id),
      );
      if (idx >= 0) {
        nextWorkspaces[idx] = returnedWs != null
            ? _mergeWorkspacePinState(targetNodeId, returnedWs)
            : nextWorkspaces[idx].copyWith(gitBranch: resolvedBranch, hasBranches: true);
        _activeWorkspaces = nextWorkspaces;
      } else if (returnedWs != null) {
        _activeWorkspaces = [...nextWorkspaces, _mergeWorkspacePinState(targetNodeId, returnedWs)];
      }
    }

    final wsId = returnedWs?.id ?? existingWs?.id ?? workspaceId;
    final wsPath = returnedWs?.path ?? existingWs?.path ?? '';
    final normalizedWsPath = wsPath.trim().isEmpty ? '' : _normalizeWorkspacePath(wsPath);
    final normalizedInput = _normalizeWorkspacePath(workspaceId);

    final seenIds = <String>{};
    final candidates = <WorkSession>[];
    for (final session in _sessions) {
      if (session.nodeId == targetNodeId && seenIds.add(session.id)) {
        candidates.add(session);
      }
    }
    final stored = await db.listWorkSessions(nodeId: targetNodeId);
    for (final session in stored) {
      if (seenIds.add(session.id)) {
        candidates.add(session);
      }
    }
    for (final session in candidates) {
      if (session.worktreePath.trim().isNotEmpty) continue;
      final normalizedSessionPath = _normalizeWorkspacePath(session.workspacePath);
      final matches =
          session.workspacePath == workspaceId ||
          session.workspacePath == wsId ||
          (normalizedInput.isNotEmpty && normalizedSessionPath == normalizedInput) ||
          (normalizedWsPath.isNotEmpty && normalizedSessionPath == normalizedWsPath);
      if (!matches || session.gitBranch == resolvedBranch) continue;
      final nextSession = session.copyWith(gitBranch: resolvedBranch);
      await db.saveWorkSession(nextSession);
      if (_sessions.any((s) => s.id == nextSession.id)) {
        _upsertSessionInMemory(nextSession);
      }
      _controllers[nextSession.id]?.mergeRemoteMetadata(nextSession);
    }

    if (!_disposed && targetNodeId == _activeNodeId) {
      unawaited(refreshActiveWorkspaces());
    }
    if (!_disposed) notifyListeners();
    return resolvedBranch;
  }

  /// Fetches discovered and custom skills for the active node.
  Future<List<WorkSkillInfo>> refreshActiveSkills({String? workspaceId}) async {
    final nodeId = _activeNodeId;
    if (_disposed || nodeId == null) return _activeSkills;
    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) return _activeSkills;
    try {
      final effectiveWs = workspaceId ?? activeSession?.workspacePath;
      final list = await transport.listSkills(workspaceId: effectiveWs);
      if (_disposed || _activeNodeId != nodeId) return _activeSkills;
      _activeSkills = list;
      notifyListeners();
    } catch (_) {}
    return _activeSkills;
  }

  /// Registers, creates, or clones a workspace on the active node and refreshes caches.
  Future<WorkWorkspaceInfo> createProjectWorkspace({
    String mode = 'existing',
    String? name,
    String? path,
    String? repoUrl,
    String? branch,
    bool gitInit = false,
    String? githubToken,
    String? adoptKey,
  }) async {
    final nodeId = _activeNodeId;
    if (nodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(nodeId);
    final effectiveToken = (githubToken != null && githubToken.trim().isNotEmpty)
        ? githubToken.trim()
        : (mode == 'clone' ? await store.getGithubToken() : '');
    final trimmedPath = path?.trim();
    final hasPath = trimmedPath != null && trimmedPath.isNotEmpty;
    WorkWorkspaceInfo created;
    try {
      created = await transport.createWorkspace(
        mode: mode,
        name: name,
        path: hasPath ? trimmedPath : null,
        repoUrl: repoUrl,
        branch: branch,
        gitInit: gitInit,
        githubToken: effectiveToken.isEmpty ? null : effectiveToken,
        adoptKey: adoptKey,
      );
    } on ApiException catch (e) {
      if (hasPath || (mode != 'create' && mode != 'clone') || !_isPathRequiredError(e)) {
        rethrow;
      }
      final base = store.value.work.githubDefaultCloneDir.trim();
      final slug = mode == 'clone' ? _deriveRepoSlug(repoUrl, name) : _sanitizeWorkspaceSlug(name ?? '');
      final fallbackPath = _legacyFallbackWorkspacePath(base, slug);
      created = await transport.createWorkspace(
        mode: mode,
        name: name,
        path: fallbackPath,
        repoUrl: repoUrl,
        branch: branch,
        gitInit: gitInit,
        githubToken: effectiveToken.isEmpty ? null : effectiveToken,
        adoptKey: adoptKey,
      );
    }
    await refreshActiveWorkspaces();
    if (adoptKey != null && adoptKey.trim().isNotEmpty) {
      await refreshNodeSessions(nodeId);
    }
    return created;
  }

  /// Updates a workspace on the active node, refreshes the in-memory workspace
  /// list, keeps the workspace filter valid, and syncs matching sessions and
  /// active controllers in memory and SQLite.
  Future<WorkWorkspaceInfo> updateProjectWorkspace(
    String workspaceId, {
    String? name,
    String? path,
    bool createIfMissing = false,
    bool moveFiles = false,
    String? defaultEngine,
    String? defaultModel,
    String? approvalPolicy,
    bool? sandboxNetwork,
    bool? pinned,
  }) async {
    final nodeId = _activeNodeId;
    if (nodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(nodeId);
    WorkWorkspaceInfo? oldWorkspace;
    for (final ws in _activeWorkspaces) {
      if (ws.id == workspaceId) {
        oldWorkspace = ws;
        break;
      }
    }
    final oldPath = oldWorkspace?.path;
    final normalizedOldPath = oldPath == null ? '' : _normalizeWorkspacePath(oldPath);
    final updated = await transport.updateWorkspace(
      workspaceId,
      name: name,
      path: path,
      createIfMissing: createIfMissing,
      moveFiles: moveFiles,
      defaultEngine: defaultEngine,
      defaultModel: defaultModel,
      approvalPolicy: approvalPolicy,
      sandboxNetwork: sandboxNetwork,
      pinned: pinned,
    );
    final normalizedUpdatedPath = _normalizeWorkspacePath(updated.path);
    if (!_disposed && _activeNodeId == nodeId) {
      final mergedUpdated = _mergeWorkspacePinState(nodeId, updated);
      final nextWorkspaces = [..._activeWorkspaces];
      final idx = nextWorkspaces.indexWhere((w) => w.id == workspaceId || w.id == updated.id);
      if (idx >= 0) {
        nextWorkspaces[idx] = mergedUpdated;
      } else {
        nextWorkspaces.add(mergedUpdated);
      }
      _activeWorkspaces = nextWorkspaces;
      final selectedFilter = _selectedWorkspaceFilter;
      if (updated.id.isNotEmpty &&
          ((normalizedOldPath.isNotEmpty &&
                  selectedFilter != null &&
                  _normalizeWorkspacePath(selectedFilter) == normalizedOldPath) ||
              selectedFilter == workspaceId)) {
        _selectedWorkspaceFilter = updated.id;
      }
    }

    final pathChanged =
        normalizedOldPath.isNotEmpty && normalizedUpdatedPath.isNotEmpty && normalizedUpdatedPath != normalizedOldPath;
    final seenIds = <String>{};
    final candidates = <WorkSession>[];
    for (final session in _sessions) {
      if (session.nodeId == nodeId && seenIds.add(session.id)) {
        candidates.add(session);
      }
    }
    final stored = await db.listWorkSessions(nodeId: nodeId);
    for (final session in stored) {
      if (seenIds.add(session.id)) {
        candidates.add(session);
      }
    }
    for (final session in candidates) {
      final matchesId = session.workspacePath == workspaceId;
      final matchesOldPath =
          normalizedOldPath.isNotEmpty && _normalizeWorkspacePath(session.workspacePath) == normalizedOldPath;
      if (!matchesId && !matchesOldPath) continue;
      final nextPath = (matchesOldPath && pathChanged) ? updated.path : session.workspacePath;
      final nextName = updated.name.isNotEmpty ? updated.name : session.workspaceName;
      if (nextPath == session.workspacePath && nextName == session.workspaceName) continue;
      final nextSession = session.copyWith(workspacePath: nextPath, workspaceName: nextName);
      await db.saveWorkSession(nextSession);
      if (_sessions.any((s) => s.id == nextSession.id)) {
        _upsertSessionInMemory(nextSession);
      }
      _controllers[nextSession.id]?.mergeRemoteMetadata(nextSession);
    }

    if (!_disposed) notifyListeners();
    return updated;
  }

  /// Adopts an orphaned workspace key or unregistered directory on the active
  /// node, falling back to [WorkTransportClient.createWorkspace] on older
  /// daemons without `POST /api/v1/workspaces/adopt`.
  Future<WorkWorkspaceInfo> adoptProjectWorkspace({
    required String workspaceKey,
    String? name,
    String? path,
    bool createIfMissing = false,
  }) async {
    final nodeId = _activeNodeId;
    if (nodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(nodeId);
    final trimmedKey = workspaceKey.trim();
    final trimmedPath = path?.trim();
    final effectivePath = (trimmedPath != null && trimmedPath.isNotEmpty) ? trimmedPath : null;
    WorkWorkspaceInfo adopted;
    try {
      adopted = await transport.adoptWorkspace(
        workspaceKey: trimmedKey,
        name: name,
        path: effectivePath,
        createIfMissing: createIfMissing,
      );
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      adopted = await transport.createWorkspace(
        mode: createIfMissing ? 'create' : 'existing',
        name: name,
        path: effectivePath ?? trimmedKey,
      );
    }
    await refreshActiveWorkspaces();
    await refreshNodeSessions(nodeId);
    return adopted;
  }

  /// Lists subdirectories on [nodeId] for remote folder browsing.
  Future<WorkRemoteDirListing> listRemoteDirs(String nodeId, {String? path, bool includeHidden = false}) async {
    final transport = await _requireTransport(nodeId);
    return transport.listRemoteDirs(path: path, includeHidden: includeHidden);
  }

  /// Deletes a workspace registration on the active node and refreshes caches.
  ///
  /// When [deleteSessions] is true, passes `delete_sessions=1` to the server,
  /// falls back to [WorkTransportClient.bulkDeleteSessions] on older daemons if
  /// matching sessions remain, and cleans matching local sessions & controllers.
  Future<void> deleteProjectWorkspace(
    String workspaceId, {
    bool deleteFiles = false,
    bool deleteSessions = false,
  }) async {
    final nodeId = _activeNodeId;
    if (nodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(nodeId);

    WorkWorkspaceInfo? existingWs;
    for (final ws in _activeWorkspaces) {
      if (ws.id == workspaceId || ws.path == workspaceId) {
        existingWs = ws;
        break;
      }
    }
    final wsPath = existingWs?.path ?? '';
    final wsId = existingWs?.id ?? workspaceId;

    final matchingIds = <String>{};
    if (deleteSessions) {
      for (final s in _sessions) {
        if (s.nodeId == nodeId &&
            (s.workspacePath == workspaceId ||
                s.workspacePath == wsId ||
                (wsPath.isNotEmpty && s.workspacePath == wsPath))) {
          matchingIds.add(s.id);
        }
      }
      final stored = await db.listWorkSessions(nodeId: nodeId);
      for (final s in stored) {
        if (s.workspacePath == workspaceId ||
            s.workspacePath == wsId ||
            (wsPath.isNotEmpty && s.workspacePath == wsPath)) {
          matchingIds.add(s.id);
        }
      }
    }

    await transport.deleteWorkspace(workspaceId, deleteFiles: deleteFiles, deleteSessions: deleteSessions);

    if (deleteSessions && matchingIds.isNotEmpty) {
      try {
        final remoteAll = await transport.listRemoteSessions(includeArchived: true);
        final stillThere = remoteAll.where((s) => matchingIds.contains(s.id)).map((s) => s.id).toList();
        if (stillThere.isNotEmpty) {
          await transport.bulkDeleteSessions(stillThere, hardDelete: true);
        }
      } catch (_) {}
      for (final sid in matchingIds) {
        unawaited(transport.unsubscribeSession(sid).catchError((Object _) {}));
        await _removeLocalSession(sid);
      }
    }

    if (_selectedWorkspaceFilter == workspaceId || (wsPath.isNotEmpty && _selectedWorkspaceFilter == wsPath)) {
      _selectedWorkspaceFilter = null;
    }
    await refreshActiveWorkspaces();
  }

  /// Purges an orphaned project group (workspace key not in registered list),
  /// falling back to `bulkDeleteSessions` on older servers without `purge-orphan`.
  Future<void> deleteOrphanProject(
    String workspaceKey,
    List<String> sessionIds, {
    bool deleteFiles = true,
    bool deleteSessions = true,
  }) async {
    final nodeId = _activeNodeId;
    if (nodeId == null) throw StateError('No active Work node selected');
    final transport = await _requireTransport(nodeId);

    try {
      await transport.purgeOrphanWorkspace(workspaceKey, deleteFiles: deleteFiles, deleteSessions: deleteSessions);
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      if (deleteSessions && sessionIds.isNotEmpty) {
        try {
          await transport.bulkDeleteSessions(sessionIds, hardDelete: true);
        } on ApiException catch (bulkErr) {
          if (bulkErr.status != 404 && bulkErr.status != 405) rethrow;
        }
      }
    }

    if (deleteSessions) {
      final toRemove = <String>{...sessionIds};
      for (final s in _sessions) {
        if (s.nodeId == nodeId && s.workspacePath == workspaceKey) {
          toRemove.add(s.id);
        }
      }
      for (final sid in toRemove) {
        unawaited(transport.unsubscribeSession(sid).catchError((Object _) {}));
        await _removeLocalSession(sid);
      }
    }

    if (_selectedWorkspaceFilter == workspaceKey) {
      _selectedWorkspaceFilter = null;
    }
    await refreshActiveWorkspaces();
  }

  // ---------------------------------------------------------------- sessions

  /// Opens [sessionId], ensuring its [WorkSessionController] is hydrated from
  /// SQLite, auto-binding a concrete model if unset, marking unread completions
  /// read, catching up missing remote history when connected, and subscribing
  /// from its latest locally persisted sequence cursor.
  Future<WorkSessionController> openSession(String sessionId) async {
    final session = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (session == null) {
      throw StateError('Work session "$sessionId" not found');
    }
    final previousNodeId = _activeNodeId;
    final previousSessionId = _activeSessionId;
    final nodeChanged = previousNodeId != null && previousNodeId != session.nodeId;
    _sessionOpenRevision++;
    _activeSessionId = session.id;
    _activeNodeId = session.nodeId;
    if (nodeChanged) {
      _selectedWorkspaceFilter = null;
      _activeWorkspaces = const [];
      _activeSkills = const [];
      final prevTransport = _transports[previousNodeId];
      if (prevTransport != null && prevTransport.isConnected) {
        if (previousSessionId != null) {
          unawaited(prevTransport.unsubscribeSession(previousSessionId).catchError((Object _) {}));
        }
        unawaited(disconnectNode(previousNodeId).catchError((Object _) {}));
      }
      if (store.value.work.activeNodeId != session.nodeId) {
        store.update((s) => s.copyWith(work: s.work.copyWith(activeNodeId: session.nodeId)));
      }
    }
    final controller = await _ensureController(session);
    if (_disposed) return controller;

    if (controller.session.modelRef.trim().isEmpty) {
      final resolvedModel = resolveEffectiveWorkModelRef(
        store.value,
        controller: controller,
        session: controller.session,
        node: _findNode(session.nodeId),
        nodeSessions: sessionsForNode(session.nodeId),
        allowedProviderIds: store.value.work.syncedProvidersFor(session.nodeId).toSet(),
      );
      if (resolvedModel.isNotEmpty) {
        await controller.updateModelRef(resolvedModel, awaitRemote: false);
        if (_disposed) return controller;
      }
    }

    if (controller.session.lastCompletedSeq > controller.session.lastReadSeq ||
        session.lastCompletedSeq > session.lastReadSeq) {
      unawaited(markSessionRead(session.id));
    }

    final transport = _transports[session.nodeId];
    if (transport != null && transport.isConnected) {
      if (nodeChanged) {
        unawaited(refreshActiveWorkspaces());
        unawaited(refreshActiveSkills(workspaceId: session.workspacePath));
      }
      unawaited(
        controller
            .hydrateFromRemote()
            .catchError((Object _) => 0)
            .then((_) async {
              if (_disposed || !transport.isConnected) return;
              if (_activeSessionId != session.id) return;
              if (!nodeChanged && previousSessionId != null && previousSessionId != session.id) {
                final prevCtrl = _controllers[previousSessionId];
                if (prevCtrl == null || !prevCtrl.isRunning) {
                  unawaited(transport.unsubscribeSession(previousSessionId).catchError((Object _) {}));
                }
              }
              if (_mode == AppWorkspaceMode.work &&
                  _isAppInForeground &&
                  controller.session.lastCompletedSeq > controller.session.lastReadSeq) {
                unawaited(markSessionRead(session.id));
              }
              await transport.subscribeSession(session.id, lastSeq: controller.lastSeq);
            })
            .catchError((Object _) {}),
      );
    } else if (nodeChanged) {
      unawaited(connectNode(session.nodeId).catchError((Object _) {}));
    }
    if (!_disposed) notifyListeners();
    return controller;
  }

  /// Marks [sessionId] read locally immediately and notifies the remote daemon
  /// so read state stays synced across devices.
  Future<void> markSessionRead(String sessionId, {int? seq, bool force = false}) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (existing == null) return;
    final controller = _controllers[sessionId];
    final base = controller?.session ?? existing;
    final pendingSeq = _pendingRemoteReadSeqs[sessionId] ?? 0;
    var targetSeq = seq ?? 0;
    if (base.lastCompletedSeq > targetSeq) targetSeq = base.lastCompletedSeq;
    if (existing.lastCompletedSeq > targetSeq) targetSeq = existing.lastCompletedSeq;
    if ((controller?.lastSeq ?? 0) > targetSeq) targetSeq = controller!.lastSeq;
    if (base.lastAckedSeq > targetSeq) targetSeq = base.lastAckedSeq;
    if (existing.lastAckedSeq > targetSeq) targetSeq = existing.lastAckedSeq;
    if (base.lastReadSeq > targetSeq) targetSeq = base.lastReadSeq;
    if (existing.lastReadSeq > targetSeq) targetSeq = existing.lastReadSeq;
    if (pendingSeq > targetSeq) targetSeq = pendingSeq;
    if (targetSeq <= 0) return;
    if (!force &&
        targetSeq <= base.lastReadSeq &&
        targetSeq <= existing.lastReadSeq &&
        !_pendingRemoteReadSeqs.containsKey(sessionId)) {
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final updated = base.copyWith(lastReadSeq: targetSeq, lastReadAtMs: nowMs);
    await db.saveWorkSession(updated);
    _upsertSessionInMemory(updated);
    controller?.mergeRemoteMetadata(updated);
    _pendingRemoteReadSeqs[sessionId] = math.max(_pendingRemoteReadSeqs[sessionId] ?? 0, targetSeq);
    if (!_disposed) notifyListeners();

    unawaited(_flushSinglePendingRead(existing.nodeId, sessionId, targetSeq));
  }

  Future<void> _flushSinglePendingRead(String nodeId, String sessionId, int targetSeq) async {
    final transport = _transports[nodeId];
    if (_disposed || transport == null || !transport.isConnected) return;
    try {
      await transport.markSessionRead(sessionId, lastReadSeq: targetSeq);
      final currentPending = _pendingRemoteReadSeqs[sessionId];
      if (currentPending != null && currentPending <= targetSeq) {
        _pendingRemoteReadSeqs.remove(sessionId);
      }
    } catch (_) {
      // Keep in _pendingRemoteReadSeqs so it retries on reconnect or next sync.
    }
  }

  Future<void> _flushPendingRemoteReads(String nodeId) async {
    final transport = _transports[nodeId];
    if (_disposed || transport == null || !transport.isConnected) return;
    if (_pendingRemoteReadSeqs.isEmpty) return;
    for (final entry in _pendingRemoteReadSeqs.entries.toList()) {
      if (_disposed || !transport.isConnected) return;
      final session = _findSession(entry.key) ?? await db.getWorkSession(entry.key);
      if (session == null || session.nodeId != nodeId) continue;
      await _flushSinglePendingRead(nodeId, entry.key, entry.value);
    }
  }

  /// Lists archived remote sessions on [nodeId].
  Future<List<WorkSession>> listArchivedRemoteSessions(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    final all = await transport.listRemoteSessions(includeArchived: true);
    return all.where((s) => s.archived || s.state == WorkSessionState.archived).toList();
  }

  /// Restores an archived remote session into local storage and memory.
  Future<WorkSession?> unarchiveSession(String sessionId, {String? nodeId}) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    final targetNodeId = nodeId ?? existing?.nodeId ?? _activeNodeId;
    if (targetNodeId == null) return null;
    final transport = await _requireTransport(targetNodeId);
    final restored = await transport.unarchiveRemoteSession(sessionId);
    if (restored != null) {
      final normalized = restored.copyWith(nodeId: targetNodeId, archived: false);
      await db.saveWorkSession(normalized);
      _upsertSessionInMemory(normalized);
      if (!_disposed) notifyListeners();
      return normalized;
    }
    await refreshNodeSessions(targetNodeId);
    return _findSession(sessionId);
  }

  /// Downloads a file from a remote workspace on [nodeId] with progress callbacks.
  Future<DownloadedWorkFile> downloadWorkspaceFile(
    String nodeId,
    String workspaceId,
    String path, {
    void Function(int received, int? total)? onProgress,
  }) async {
    final transport = await _requireTransport(nodeId);
    return transport.downloadWorkspaceFile(workspaceId, path, onProgress: onProgress);
  }

  /// Downloads a file from the remote scratch cache on [nodeId] with progress callbacks.
  Future<DownloadedWorkFile> downloadScratchFile(
    String nodeId,
    String relPath, {
    void Function(int received, int? total)? onProgress,
  }) async {
    final transport = await _requireTransport(nodeId);
    return transport.downloadScratchFile(relPath, onProgress: onProgress);
  }

  String _resolveEffectiveWorkspaceForNode(WorkNode targetNode, {String? workspacePath}) {
    if (workspacePath != null && workspacePath.trim().isNotEmpty) {
      return workspacePath.trim();
    }
    final defaultWs = targetNode.defaultWorkspace.trim();
    if (_activeNodeId == targetNode.id &&
        _activeWorkspaces.isNotEmpty &&
        defaultWs.isNotEmpty &&
        defaultWs != '_none') {
      final normalizedDefault = _normalizeWorkspacePath(defaultWs);
      final matches = _activeWorkspaces.any(
        (ws) =>
            ws.id == defaultWs || (ws.path.trim().isNotEmpty && _normalizeWorkspacePath(ws.path) == normalizedDefault),
      );
      if (matches) {
        return defaultWs;
      }
      final first = _activeWorkspaces.first;
      return first.id.isNotEmpty ? first.id : first.path;
    }
    return defaultWs;
  }

  bool _sessionMatchesWorkspaceTarget(WorkSession session, String targetNodeId, String normalizedTarget) {
    if (normalizedTarget == '_none') return session.isNoProject;
    if (session.isNoProject) return false;
    if (session.workspacePath == normalizedTarget) return true;
    final normSession = _normalizeWorkspacePath(session.workspacePath);
    final normTarget = _normalizeWorkspacePath(normalizedTarget);
    if (normTarget.isNotEmpty && normSession == normTarget) return true;
    if (targetNodeId == _activeNodeId) {
      final targetWs = _findActiveWorkspaceByKey(normalizedTarget);
      if (targetWs != null) {
        if (session.workspacePath == targetWs.id) return true;
        final normWsPath = _normalizeWorkspacePath(targetWs.path);
        if (normWsPath.isNotEmpty && normSession == normWsPath) return true;
      }
    }
    return false;
  }

  /// Reuses and rebinds an existing untouched empty session on [nodeId] when
  /// available, falling back to [createSession] otherwise.
  Future<WorkSessionController> createOrReuseEmptySession({String? nodeId, String? workspacePath}) async {
    final targetNode = (nodeId != null ? _findNode(nodeId) : null) ?? activeNode;
    if (targetNode == null) {
      throw StateError('No remote Work node configured');
    }
    final effectiveWorkspace = _resolveEffectiveWorkspaceForNode(targetNode, workspacePath: workspacePath);
    final normalizedTarget = effectiveWorkspace.isEmpty ? '_none' : effectiveWorkspace;

    final currentActive = activeSession;
    if (currentActive != null && currentActive.nodeId == targetNode.id && isUntouchedEmptySession(currentActive)) {
      if (_sessionMatchesWorkspaceTarget(currentActive, targetNode.id, normalizedTarget)) {
        final ctrl = activeSessionController ?? await _ensureController(currentActive);
        if (!_disposed) notifyListeners();
        return ctrl;
      }
      return switchActiveSessionWorkspace(normalizedTarget, nodeId: targetNode.id);
    }

    final reusable = sessionsForNode(targetNode.id).where(isUntouchedEmptySession).firstOrNull;
    if (reusable != null) {
      final ctrl = await openSession(reusable.id);
      if (_disposed || _sessionMatchesWorkspaceTarget(ctrl.session, targetNode.id, normalizedTarget)) {
        return ctrl;
      }
      return switchActiveSessionWorkspace(normalizedTarget, nodeId: targetNode.id);
    }

    return createSession(nodeId: targetNode.id, workspacePath: workspacePath);
  }

  /// Creates a new remote (or offline-ready local) work session on [nodeId].
  Future<WorkSessionController> createSession({
    String? nodeId,
    String? workspacePath,
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    String? engineId,
  }) async {
    final targetNode = (nodeId != null ? _findNode(nodeId) : null) ?? activeNode;
    if (targetNode == null) {
      throw StateError('No remote Work node configured');
    }

    final effectiveWorkspace = _resolveEffectiveWorkspaceForNode(targetNode, workspacePath: workspacePath);
    WorkApprovalPolicy effectivePolicy = approvalPolicy ?? targetNode.defaultApprovalPolicy;
    if (approvalPolicy == null &&
        _activeNodeId == targetNode.id &&
        effectiveWorkspace.isNotEmpty &&
        effectiveWorkspace != '_none') {
      final normalizedTargetWs = _normalizeWorkspacePath(effectiveWorkspace);
      for (final ws in _activeWorkspaces) {
        final matchesWs =
            ws.id == effectiveWorkspace ||
            (ws.path.trim().isNotEmpty && _normalizeWorkspacePath(ws.path) == normalizedTargetWs);
        if (matchesWs && ws.approvalPolicy.trim().isNotEmpty) {
          effectivePolicy = WorkApprovalPolicy.fromWire(ws.approvalPolicy, targetNode.defaultApprovalPolicy);
          break;
        }
      }
    }
    final effectiveEffort = reasoningEffort ?? targetNode.defaultReasoningEffort;
    final effectiveTier = effectiveEffort.isUltra
        ? WorkExecutionTier.ultra
        : (executionTier ?? targetNode.defaultExecutionTier);
    final effectiveEngineId = (engineId != null && engineId.trim().isNotEmpty)
        ? engineId.trim()
        : targetNode.codingEngine.id;
    final explicitModel = modelRef?.trim() ?? '';
    final effectiveModel = explicitModel.isNotEmpty
        ? canonicalWorkModelRef(store.value, explicitModel)
        : resolveEffectiveWorkModelRef(
            store.value,
            node: targetNode,
            nodeSessions: sessionsForNode(targetNode.id),
            allowedProviderIds: store.value.work.syncedProvidersFor(targetNode.id).toSet(),
          );
    if (effectiveModel.isNotEmpty) {
      _rememberNodeModel(targetNode.id, effectiveModel);
    }

    WorkSession session;
    final transport = _transports[targetNode.id];
    if (transport != null && transport.isConnected) {
      try {
        session = await transport.createRemoteSession(
          workspaceId: effectiveWorkspace,
          title: title,
          modelRef: effectiveModel,
          approvalPolicy: effectivePolicy,
          reasoningEffort: effectiveEffort,
          executionTier: effectiveTier,
          engineId: effectiveEngineId,
        );
      } catch (e) {
        if (!WorkSessionController.isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
          rethrow;
        }
        session = WorkSession(
          nodeId: targetNode.id,
          workspacePath: effectiveWorkspace,
          title: title ?? '',
          approvalPolicy: effectivePolicy,
          reasoningEffort: effectiveEffort,
          executionTier: effectiveTier,
          modelRef: effectiveModel,
          engineId: effectiveEngineId,
        );
      }
    } else {
      session = WorkSession(
        nodeId: targetNode.id,
        workspacePath: effectiveWorkspace,
        title: title ?? '',
        approvalPolicy: effectivePolicy,
        reasoningEffort: effectiveEffort,
        executionTier: effectiveTier,
        modelRef: effectiveModel,
        engineId: effectiveEngineId,
      );
    }

    await db.saveWorkSession(session);
    _upsertSessionInMemory(session);
    _activeNodeId = targetNode.id;
    _activeSessionId = session.id;
    final controller = await _ensureController(session);
    if (transport != null && transport.isConnected) {
      unawaited(transport.subscribeSession(session.id, lastSeq: 0).catchError((Object _) {}));
    }
    if (!_disposed) notifyListeners();
    return controller;
  }

  /// Forks an existing remote session on its node and opens the newly forked session.
  Future<WorkSessionController> forkSession(String sessionId, {String? title, bool createGitWorktree = false}) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (existing == null) throw StateError('Work session "$sessionId" not found');
    final transport = await _requireTransport(existing.nodeId);
    final forked = await transport.forkRemoteSession(sessionId, title: title, createGitWorktree: createGitWorktree);
    await db.saveWorkSession(forked);
    _upsertSessionInMemory(forked);
    _activeNodeId = forked.nodeId;
    _activeSessionId = forked.id;
    final controller = await _ensureController(forked);
    if (transport.isConnected) {
      unawaited(
        controller
            .hydrateFromRemote()
            .catchError((Object _) => 0)
            .then((_) async {
              if (_disposed || !transport.isConnected) return;
              await transport.subscribeSession(forked.id, lastSeq: controller.lastSeq);
            })
            .catchError((Object _) {}),
      );
    }
    if (!_disposed) notifyListeners();
    return controller;
  }

  /// Deletes a work session and its locally cached events & outbox entries,
  /// archiving it on the connected remote node as well.
  Future<void> deleteSession(String sessionId) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (existing != null) {
      final transport = _transports[existing.nodeId];
      if (transport != null && transport.isConnected) {
        unawaited(transport.unsubscribeSession(sessionId).catchError((Object _) {}));
        await transport.archiveRemoteSession(sessionId);
      }
    }
    await _removeLocalSession(sessionId);
  }

  /// Archives a work session on the connected remote node (preserving the
  /// server's archived record for Data Management) and removes it from the
  /// active local list/cache and controller map.
  Future<void> archiveSession(String sessionId) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (existing != null) {
      final transport = _transports[existing.nodeId];
      if (transport != null && transport.isConnected) {
        unawaited(transport.unsubscribeSession(sessionId).catchError((Object _) {}));
        await transport.archiveRemoteSession(sessionId);
      }
    }
    await _removeLocalSession(sessionId);
  }

  /// Permanently deletes a work session from both the connected remote node and
  /// local SQLite, falling back gracefully to [deleteSession] when offline or
  /// when the server returns 404/405 (older `mewhubd` without bulk-delete).
  Future<void> hardDeleteSession(String sessionId) async {
    final existing = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (existing == null) {
      await _removeLocalSession(sessionId);
      return;
    }
    final transport = _transports[existing.nodeId];
    if (transport == null || !transport.isConnected) {
      await deleteSession(sessionId);
      return;
    }
    try {
      unawaited(transport.unsubscribeSession(sessionId).catchError((Object _) {}));
      await bulkDeleteSessions(existing.nodeId, [sessionId], hardDelete: true);
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 405) {
        await deleteSession(sessionId);
        return;
      }
      rethrow;
    }
  }

  /// Toggles the pinned status of a work session and syncs it to the remote server.
  Future<void> togglePinSession(String sessionId) async {
    final existing = _findSession(sessionId);
    if (existing == null) return;
    final nextPinned = !existing.pinned;
    final transport = _transports[existing.nodeId];
    final hasConnectedTransport = transport != null && transport.isConnected;
    if (hasConnectedTransport) {
      _sessionPinOverrides[sessionId] = nextPinned;
    }
    await db.setWorkSessionPinned(sessionId, nextPinned);
    _upsertSessionInMemory(existing.copyWith(pinned: nextPinned));
    _controllers[sessionId]?.mergeRemoteMetadata(existing.copyWith(pinned: nextPinned));
    if (!_disposed) notifyListeners();
    if (hasConnectedTransport) {
      unawaited(
        transport
            .updateRemoteSession(sessionId, pinned: nextPinned)
            .then((updated) {
              if (updated != null && updated.pinned == nextPinned && _sessionPinOverrides[sessionId] == nextPinned) {
                _sessionPinOverrides.remove(sessionId);
              }
            })
            .catchError((Object _) {}),
      );
    }
  }

  /// "聊转工" (Chat-to-Work) wormhole: switches to Work Mode, creates a new
  /// session seeded with [contextText] on the target/active node (if configured),
  /// and optionally dispatches/queues it immediately.
  Future<WorkSessionController?> handoffFromChat(
    String contextText, {
    String? title,
    String? nodeId,
    bool autoSend = false,
  }) async {
    final trimmed = contextText.trim();
    if (trimmed.isEmpty) return null;

    final targetNode = (nodeId != null ? _findNode(nodeId) : null) ?? activeNode;
    _mode = AppWorkspaceMode.work;
    if (targetNode == null || !autoSend) {
      _pendingHandoffContext = trimmed;
      _pendingHandoffTitle = title?.trim();
    } else {
      _pendingHandoffContext = null;
      _pendingHandoffTitle = null;
    }
    if (!_disposed) notifyListeners();

    if (targetNode == null) {
      return null;
    }

    final derivedTitle = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : truncate(trimmed.replaceAll(RegExp(r'\s+'), ' '), 48);
    final controller = await createSession(nodeId: targetNode.id, title: derivedTitle);
    if (_disposed) return controller;
    if (autoSend) {
      _pendingHandoffContext = null;
      _pendingHandoffTitle = null;
      await controller.sendTurn(trimmed);
    }
    if (!_disposed) notifyListeners();
    return controller;
  }

  /// Consumes and clears any pending Chat-to-Work handoff draft so the Work
  /// composer can pre-fill it once.
  ({String contextText, String? title})? consumePendingHandoff() {
    final ctx = _pendingHandoffContext;
    if (ctx == null || ctx.isEmpty) return null;
    final out = (contextText: ctx, title: _pendingHandoffTitle);
    _pendingHandoffContext = null;
    _pendingHandoffTitle = null;
    return out;
  }

  // ---------------------------------------------------------------- sync & admin

  /// Immediately pushes authorized local configuration to [nodeId] using E2EE.
  Future<WorkSyncResult> syncNodeNow(String nodeId, {bool fullSnapshot = false}) async {
    final node = _findNode(nodeId);
    if (node == null) throw StateError('Node "$nodeId" not found');
    final secrets = await store.getWorkNodeSecrets(nodeId);
    if (secrets == null || !secrets.isBound) {
      throw StateError('Node "${node.name}" is not paired');
    }
    final transport = _ensureTransport(node, secrets);
    final githubToken = await store.getGithubToken();
    final result = await syncService.syncNode(
      node: node,
      secrets: secrets,
      settings: store.value,
      transport: transport,
      fullSnapshot: fullSnapshot,
      githubToken: githubToken,
    );
    if (result.conflicts.isNotEmpty) {
      _conflictsByNode[nodeId] = result.conflicts;
    } else if (result.pushedEntityCount > 0 || fullSnapshot) {
      _conflictsByNode.remove(nodeId);
    }
    if (!fullSnapshot && result.pushedEntityCount == 0 && result.conflicts.isEmpty) {
      return result;
    }
    final updated = node.copyWith(syncRevision: result.revision, lastSeenAt: DateTime.now());
    await db.saveWorkNode(updated);
    _upsertNodeInMemory(updated);
    notifyListeners();
    await fetchSyncStatus(nodeId);
    return result;
  }

  /// Fetches non-secret vault sync inventory and key fingerprint status for [nodeId].
  /// Returns `null` when unavailable or when talking to an older server.
  Future<WorkVaultSyncStatus?> fetchSyncStatus(String nodeId) async {
    try {
      final transport = await _requireTransport(nodeId);
      final status = await transport.fetchSyncStatus();
      if (!_disposed) {
        _syncStatusByNode[nodeId] = status;
        if (status.conflicts.isNotEmpty) {
          _conflictsByNode[nodeId] = status.conflicts;
        } else {
          _conflictsByNode.remove(nodeId);
        }
        notifyListeners();
      }
      return status;
    } catch (_) {
      return null;
    }
  }

  /// Revokes a provider's credentials globally across every authorized Work node.
  Future<Map<String, Object?>> revokeProviderGlobally(String providerId) async {
    final results = await syncService.revokeProviderGlobally(
      providerId: providerId,
      nodes: _nodes,
      settings: store.value,
      secretsLookup: store.getWorkNodeSecrets,
      transportForNode: _ensureTransport,
    );
    await Future.wait([
      for (final entry in results.entries)
        if (entry.value == null) fetchSyncStatus(entry.key),
    ]);
    return results;
  }

  /// Resolves a multi-device secret conflict on [nodeId].
  Future<void> resolveSyncConflict(String nodeId, String entityId, String resolution) async {
    final transport = await _requireTransport(nodeId);
    await transport.resolveSyncConflict(entityId, resolution);
    final remaining = (_conflictsByNode[nodeId] ?? const []).where((c) => c.entityId != entityId).toList();
    if (remaining.isEmpty) {
      _conflictsByNode.remove(nodeId);
    } else {
      _conflictsByNode[nodeId] = remaining;
    }
    notifyListeners();
    await fetchSyncStatus(nodeId);
  }

  /// Fetches live host CPU, memory, disk, and process telemetry for [nodeId].
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    final metrics = await transport.fetchNodeMetrics();
    if (!_disposed) {
      _metricsByNode[nodeId] = metrics;
      notifyListeners();
    }
    return metrics;
  }

  /// Fetches remote storage usage across data dir, workspaces, scratch cache, and sessions.
  Future<WorkStorageOverview> fetchStorageOverview(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    return transport.fetchStorageOverview();
  }

  Future<List<WorkScratchFile>> listScratchFiles(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    return transport.listScratchFiles();
  }

  Future<WorkFileContent> readScratchFile(String nodeId, String relPath) async {
    final transport = await _requireTransport(nodeId);
    return transport.readScratchFile(relPath);
  }

  Future<Map<String, dynamic>> deleteScratchFile(String nodeId, String relPath) async {
    final transport = await _requireTransport(nodeId);
    return transport.deleteScratchFile(relPath);
  }

  Future<Map<String, dynamic>> clearAllScratchFiles(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    return transport.clearAllScratchFiles();
  }

  Future<WorkCleanResult> cleanWorkspaceCache(String nodeId, String workspaceId, {List<String>? categories}) async {
    final transport = await _requireTransport(nodeId);
    return transport.cleanWorkspaceCache(workspaceId, categories: categories);
  }

  Future<WorkPruneResult> pruneNodeStorage(
    String nodeId, {
    bool blobs = false,
    bool staging = false,
    bool archivedSessions = false,
    bool scratch = false,
    bool vacuumDb = false,
  }) async {
    final transport = await _requireTransport(nodeId);
    return transport.pruneNodeStorage(
      blobs: blobs,
      staging: staging,
      archivedSessions: archivedSessions,
      scratch: scratch,
      vacuumDb: vacuumDb,
    );
  }

  Future<({int deletedCount, int freedEvents})> bulkDeleteSessions(
    String nodeId,
    List<String> sessionIds, {
    bool hardDelete = false,
  }) async {
    final transport = await _requireTransport(nodeId);
    for (final sid in sessionIds) {
      unawaited(transport.unsubscribeSession(sid).catchError((Object _) {}));
    }
    final res = await transport.bulkDeleteSessions(sessionIds, hardDelete: hardDelete);
    for (final sid in sessionIds) {
      await _removeLocalSession(sid);
    }
    return res;
  }

  Future<Map<String, dynamic>> compactSession(String sessionId) async {
    final session = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (session == null) throw StateError('Work session "$sessionId" not found');
    final transport = await _requireTransport(session.nodeId);
    return transport.compactSession(sessionId);
  }

  Future<Map<String, dynamic>> reviewSession(
    String sessionId, {
    String instructions = '',
    String baseBranch = '',
  }) async {
    final session = _findSession(sessionId) ?? await db.getWorkSession(sessionId);
    if (session == null) throw StateError('Work session "$sessionId" not found');
    final transport = await _requireTransport(session.nodeId);
    return transport.reviewSession(sessionId, instructions: instructions, baseBranch: baseBranch);
  }

  /// Clears locally cached `work_events` and non-pinned `work_sessions` without
  /// deleting paired `work_nodes`.
  Future<({int clearedEvents, int clearedSessions})> clearLocalWorkCache({bool keepPinned = true}) async {
    final result = await db.clearLocalWorkEventsCache(keepPinned: keepPinned);
    final remaining = await db.listWorkSessions();
    final remainingIds = remaining.map((s) => s.id).toSet();
    for (final sid in _controllers.keys.toList()) {
      if (!remainingIds.contains(sid)) {
        _controllers.remove(sid)?.dispose();
      }
    }
    _sessions = remaining;
    for (final session in remaining) {
      final controller = _controllers[session.id];
      if (controller != null) {
        controller.mergeRemoteMetadata(session);
        await controller.loadFromDb();
      }
    }
    if (_activeSessionId != null && !remainingIds.contains(_activeSessionId)) {
      _activeSessionId = _activeNodeId == null ? null : _preferredSessionId(_activeNodeId!);
    }
    if (!_disposed) notifyListeners();
    return result;
  }

  WorkNode _mergeNodeFromPackStatus(WorkNode node, WorkPackStatus status, {bool keepExistingAvailable = false}) {
    final nextAgentKind = status.agentKind.trim().isNotEmpty ? status.agentKind.trim() : node.agentKind;
    final nextClaudeVersion = status.claudeVersion.trim().isNotEmpty ? status.claudeVersion.trim() : node.claudeVersion;
    final nextOpenCodeVersion = status.opencodeVersion.trim().isNotEmpty
        ? status.opencodeVersion.trim()
        : node.opencodeVersion;
    final resolvedAgent = nextAgentKind.isNotEmpty ? WorkDeployAgent.fromWire(nextAgentKind) : node.deployAgent;
    final nextAgentCliVersion = status.agentCliVersion.trim().isNotEmpty
        ? status.agentCliVersion.trim()
        : switch (resolvedAgent) {
            WorkDeployAgent.claude => nextClaudeVersion.isNotEmpty ? nextClaudeVersion : node.agentCliVersion,
            WorkDeployAgent.opencode => nextOpenCodeVersion.isNotEmpty ? nextOpenCodeVersion : node.agentCliVersion,
            WorkDeployAgent.codex =>
              status.codexVersion.trim().isNotEmpty ? status.codexVersion.trim() : node.agentCliVersion,
          };
    final nextDefaultEngineId =
        status.agentKind.trim().isNotEmpty &&
            (node.defaultEngineId.trim().isEmpty || node.defaultEngineId.trim().toLowerCase() == 'codex-appserver')
        ? WorkDeployAgent.fromWire(status.agentKind).engineId
        : node.defaultEngineId;
    return node.copyWith(
      packVersion: status.currentVersion.isNotEmpty ? status.currentVersion : node.packVersion,
      codexVersion: status.codexVersion.isNotEmpty ? status.codexVersion : node.codexVersion,
      agentKind: nextAgentKind,
      defaultEngineId: nextDefaultEngineId,
      claudeVersion: nextClaudeVersion,
      opencodeVersion: nextOpenCodeVersion,
      agentCliVersion: nextAgentCliVersion,
      availablePackVersion: status.hasUpdate
          ? status.availableVersion
          : (keepExistingAvailable ? node.availablePackVersion : null),
    );
  }

  WorkNode _mergeNodeFromCapabilities(
    WorkNode node,
    WorkNodeCapabilities caps, {
    bool online = true,
    Object? availablePackVersion,
    bool updateAvailablePackVersion = false,
    String? packVersionOverride,
    String? defaultWorkspaceOverride,
  }) {
    final pack = caps.packStatus;
    final nextAgentKind = caps.agentKind.trim().isNotEmpty
        ? caps.agentKind.trim()
        : (pack != null && pack.agentKind.trim().isNotEmpty
              ? pack.agentKind.trim()
              : (caps.defaultEngineId.trim().isNotEmpty
                    ? WorkDeployAgent.fromEngineId(caps.defaultEngineId).wire
                    : node.agentKind));
    final nextDefaultEngineId = caps.defaultEngineId.trim().isNotEmpty
        ? caps.defaultEngineId.trim()
        : (caps.agentKind.trim().isNotEmpty
              ? WorkDeployAgent.fromWire(caps.agentKind).engineId
              : (pack != null && pack.agentKind.trim().isNotEmpty
                    ? WorkDeployAgent.fromWire(pack.agentKind).engineId
                    : node.defaultEngineId));
    final nextClaudeVersion = caps.claudeVersion.trim().isNotEmpty
        ? caps.claudeVersion.trim()
        : ((pack?.claudeVersion.trim().isNotEmpty ?? false) ? pack!.claudeVersion.trim() : node.claudeVersion);
    final nextOpenCodeVersion = caps.opencodeVersion.trim().isNotEmpty
        ? caps.opencodeVersion.trim()
        : ((pack?.opencodeVersion.trim().isNotEmpty ?? false) ? pack!.opencodeVersion.trim() : node.opencodeVersion);
    final nextCodexVersion = caps.codexVersion.trim().isNotEmpty
        ? caps.codexVersion.trim()
        : ((pack?.codexVersion.trim().isNotEmpty ?? false) ? pack!.codexVersion.trim() : node.codexVersion);
    final capCliVer = caps.effectiveAgentCliVersion.trim();
    final nextAgentCliVersion = capCliVer.isNotEmpty ? capCliVer : node.agentCliVersion;
    final nextPackVer = (packVersionOverride != null && packVersionOverride.trim().isNotEmpty)
        ? packVersionOverride.trim()
        : (caps.packVersion.isNotEmpty
              ? caps.packVersion
              : (pack != null && pack.currentVersion.isNotEmpty ? pack.currentVersion : node.packVersion));
    return node.copyWith(
      online: online,
      packVersion: nextPackVer,
      codexVersion: nextCodexVersion,
      agentKind: nextAgentKind,
      defaultEngineId: nextDefaultEngineId,
      sandboxNetwork: caps.sandboxNetwork ?? node.sandboxNetwork,
      claudeVersion: nextClaudeVersion,
      opencodeVersion: nextOpenCodeVersion,
      agentCliVersion: nextAgentCliVersion,
      protocolVersion: caps.protocolVersion,
      securityTier: caps.securityTier,
      vaultMode: caps.vaultMode,
      availablePackVersion: updateAvailablePackVersion ? availablePackVersion : node.availablePackVersion,
      defaultWorkspace: defaultWorkspaceOverride ?? node.defaultWorkspace,
      lastSeenAt: DateTime.now(),
    );
  }

  Future<void> _applyPackStatus(String nodeId, WorkPackStatus status) async {
    _packStatusByNode[nodeId] = status;
    final node = _findNode(nodeId);
    if (node != null) {
      final updated = _mergeNodeFromPackStatus(node, status);
      await db.saveWorkNode(updated);
      _upsertNodeInMemory(updated);
    }
    if (!_disposed) notifyListeners();
  }

  /// Fetches the persisted remote auto-update policy and current WorkPack status.
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> fetchUpdatePolicy(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    final res = await transport.fetchUpdatePolicy();
    await _applyPackStatus(nodeId, res.status);
    return res;
  }

  /// Updates the persisted remote auto-update policy on [nodeId].
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> saveUpdatePolicy(
    String nodeId,
    WorkUpdatePolicy policy,
  ) async {
    final transport = await _requireTransport(nodeId);
    final res = await transport.saveUpdatePolicy(policy);
    await _applyPackStatus(nodeId, res.status);
    return res;
  }

  /// Checks remote WorkPack updates via the rate-limit-aware v2.2 endpoint (with
  /// automatic fallback to `/api/v1/admin/pack/status?check=1` on older nodes).
  Future<WorkPackStatus> checkNodeUpdate(String nodeId, {bool force = false, String? mirrorPrefix}) async {
    final transport = await _requireTransport(nodeId);
    final status = await transport.checkNodeUpdate(
      force: force,
      mirrorPrefix: mirrorPrefix ?? store.value.work.preferredMirrorPrefix,
    );
    await _applyPackStatus(nodeId, status);
    return status;
  }

  /// Queries remote WorkPack status and available updates on [nodeId].
  Future<WorkPackStatus> checkNodePackUpdate(String nodeId, {String? mirrorPrefix}) =>
      checkNodeUpdate(nodeId, force: true, mirrorPrefix: mirrorPrefix);

  /// Dismisses the live update progress banner for [nodeId] immediately.
  void dismissUpdateProgress(String nodeId) {
    _updateDismissTimers.remove(nodeId)?.cancel();
    if (_updateProgressByNode.remove(nodeId) != null && !_disposed) {
      notifyListeners();
    }
  }

  void _scheduleUpdateDismiss(String nodeId, {Duration delay = const Duration(seconds: 3)}) {
    _updateDismissTimers.remove(nodeId)?.cancel();
    _updateDismissTimers[nodeId] = Timer(delay, () {
      _updateDismissTimers.remove(nodeId);
      if (_disposed) return;
      if (_updateProgressByNode.remove(nodeId) != null) {
        notifyListeners();
      }
    });
  }

  String _normalizeVer(String raw) {
    var s = raw.trim();
    while (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1).trim();
    }
    final plusIdx = s.indexOf('+');
    if (plusIdx >= 0) {
      s = s.substring(0, plusIdx).trim();
    }
    return s;
  }

  String _currentKnownLiveVersion(String nodeId) {
    final packVer = _packStatusByNode[nodeId]?.currentVersion.trim() ?? '';
    if (packVer.isNotEmpty) return packVer;
    return _findNode(nodeId)?.packVersion.trim() ?? '';
  }

  bool _isVersionSwitched(String liveVersion, String previousVersion, String expectedVersion) {
    final live = _normalizeVer(liveVersion);
    if (live.isEmpty) return false;
    final expected = _normalizeVer(expectedVersion);
    if (expected.isNotEmpty) {
      return compareWorkSemver(live, expected) >= 0;
    }
    final prev = _normalizeVer(previousVersion);
    return prev.isEmpty ? true : live != prev;
  }

  Future<void> _resetConnectingNode(String nodeId) async {
    unawaited(_connectingByNode.remove(nodeId));
    await _closeTransport(nodeId).timeout(const Duration(seconds: 2), onTimeout: () {});
  }

  bool _isPreRestartStage(String stage) => stage == 'staged' || stage == 'switching' || stage == 'restarting';

  bool _isInFlightUpgradeStage(String stage) =>
      stage == 'downloading' ||
      stage == 'verifying' ||
      stage == 'extracting' ||
      stage == 'draining' ||
      _isPreRestartStage(stage);

  bool _isTransientUpgradeTransportError(Object error) =>
      error is TimeoutException || error is SocketException || error is http.ClientException || error is HttpException;

  Future<bool> _maybeCompleteUpgradeFromVersion(
    String nodeId, {
    WorkNodeCapabilities? liveCaps,
    WorkPackStatus? packStatus,
    bool forceCompleteWhenActive = false,
  }) async {
    final progress = _updateProgressByNode[nodeId];
    if (progress == null || progress.isTerminal) return false;
    final isRestarting = _isPreRestartStage(progress.stage);
    if (!isRestarting && !(forceCompleteWhenActive && !progress.isTerminal)) return false;

    final liveVer = (liveCaps?.packVersion.trim().isNotEmpty ?? false)
        ? liveCaps!.packVersion.trim()
        : (packStatus?.currentVersion.trim() ?? '');
    if (liveVer.isEmpty && !forceCompleteWhenActive) return false;

    final targetVer = progress.version.trim();
    final preVer = _preUpgradeVersions[nodeId] ?? '';
    final reachedTarget = liveVer.isNotEmpty && targetVer.isNotEmpty && compareWorkSemver(liveVer, targetVer) >= 0;
    final advancedPastPre = liveVer.isNotEmpty && preVer.isNotEmpty && compareWorkSemver(liveVer, preVer) > 0;
    if (!forceCompleteWhenActive && !reachedTarget && !advancedPastPre) return false;

    final node = _findNode(nodeId);
    final effectiveCaps =
        liveCaps ??
        WorkNodeCapabilities(
          nodeId: nodeId,
          nodeName: node?.name ?? '',
          protocolVersion: node?.protocolVersion ?? 1,
          securityTier: node?.securityTier ?? WorkSecurityTier.tierB,
          vaultMode: node?.vaultMode ?? 'machine_sealed',
          packVersion: liveVer.isNotEmpty ? liveVer : (node?.packVersion ?? ''),
          codexVersion: (packStatus?.codexVersion.isNotEmpty ?? false)
              ? packStatus!.codexVersion
              : (node?.codexVersion ?? ''),
          agentKind: (packStatus?.agentKind.isNotEmpty ?? false) ? packStatus!.agentKind : (node?.agentKind ?? ''),
          defaultEngineId: node?.defaultEngineId ?? '',
          claudeVersion: (packStatus?.claudeVersion.isNotEmpty ?? false)
              ? packStatus!.claudeVersion
              : (node?.claudeVersion ?? ''),
          opencodeVersion: (packStatus?.opencodeVersion.isNotEmpty ?? false)
              ? packStatus!.opencodeVersion
              : (node?.opencodeVersion ?? ''),
          agentCliVersion: (packStatus?.agentCliVersion.isNotEmpty ?? false)
              ? packStatus!.agentCliVersion
              : (node?.agentCliVersion ?? ''),
          availablePackVersion: packStatus != null
              ? (packStatus.hasUpdate ? packStatus.availableVersion : null)
              : node?.availablePackVersion,
          packStatus: packStatus ?? _packStatusByNode[nodeId],
        );
    await _completeNodeUpgrade(nodeId, liveCaps: effectiveCaps, fallbackStatus: packStatus);
    return true;
  }

  void _watchPostRestartCompletion(String nodeId, String targetVersion) {
    if (_disposed || _postRestartWatchers.containsKey(nodeId)) return;
    final expected = targetVersion.trim();
    final preVersion = _preUpgradeVersions[nodeId] ?? _currentKnownLiveVersion(nodeId);
    late final Future<void> watcher;
    watcher = _runPostRestartWatcher(nodeId, expectedVersion: expected, previousVersion: preVersion).whenComplete(() {
      if (identical(_postRestartWatchers[nodeId], watcher)) {
        _postRestartWatchers.remove(nodeId);
      }
    });
    _postRestartWatchers[nodeId] = watcher;
  }

  Future<void> _runPostRestartWatcher(
    String nodeId, {
    required String expectedVersion,
    required String previousVersion,
  }) async {
    const maxAttempts = 20;
    var shouldResetTransport = true;
    var sawDisconnect = false;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (_disposed) return;
      final cur = _updateProgressByNode[nodeId];
      if (cur == null || cur.isTerminal || _activeManualUpgrades.contains(nodeId)) return;

      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (_disposed) return;
      final curAfterDelay = _updateProgressByNode[nodeId];
      if (curAfterDelay == null || curAfterDelay.isTerminal || _activeManualUpgrades.contains(nodeId)) return;

      if (shouldResetTransport) {
        await _resetConnectingNode(nodeId);
        shouldResetTransport = false;
      }
      try {
        await connectNode(nodeId).timeout(const Duration(seconds: 5));
      } on TimeoutException {
        sawDisconnect = true;
        shouldResetTransport = true;
        await _resetConnectingNode(nodeId);
        continue;
      } catch (_) {
        sawDisconnect = true;
        shouldResetTransport = true;
        continue;
      }
      if (_disposed) return;

      final afterConnect = _updateProgressByNode[nodeId];
      if (afterConnect == null || afterConnect.isTerminal) return;

      final liveTransport = _transports[nodeId];
      if (liveTransport == null) {
        sawDisconnect = true;
        shouldResetTransport = true;
        continue;
      }

      try {
        final liveCaps = await liveTransport.fetchCapabilities().timeout(const Duration(seconds: 5));
        if (_disposed) return;
        final switched =
            _isVersionSwitched(liveCaps.packVersion, previousVersion, expectedVersion) ||
            (sawDisconnect &&
                expectedVersion.isNotEmpty &&
                _normalizeVer(liveCaps.packVersion) == _normalizeVer(expectedVersion));
        if (switched) {
          await _completeNodeUpgrade(nodeId, liveCaps: liveCaps);
          return;
        }
        shouldResetTransport = true;
      } catch (_) {
        sawDisconnect = true;
        shouldResetTransport = true;
      }
    }
  }

  Future<void> _completeNodeUpgrade(
    String nodeId, {
    required WorkNodeCapabilities liveCaps,
    WorkPackStatus? fallbackStatus,
  }) async {
    final liveVer = liveCaps.packVersion.trim().isNotEmpty
        ? liveCaps.packVersion.trim()
        : (fallbackStatus?.currentVersion.trim() ?? '');
    final existingPack = liveCaps.packStatus ?? fallbackStatus ?? _packStatusByNode[nodeId];
    if (existingPack != null) {
      final clearAvail =
          existingPack.availableVersion.trim().isNotEmpty &&
          liveVer.isNotEmpty &&
          compareWorkSemver(existingPack.availableVersion, liveVer) <= 0;
      _packStatusByNode[nodeId] = existingPack.copyWith(
        currentVersion: liveVer.isNotEmpty ? liveVer : existingPack.currentVersion,
        codexVersion: liveCaps.codexVersion.isNotEmpty ? liveCaps.codexVersion : existingPack.codexVersion,
        agentKind: liveCaps.agentKind.isNotEmpty ? liveCaps.agentKind : existingPack.agentKind,
        claudeVersion: liveCaps.claudeVersion.isNotEmpty ? liveCaps.claudeVersion : existingPack.claudeVersion,
        opencodeVersion: liveCaps.opencodeVersion.isNotEmpty ? liveCaps.opencodeVersion : existingPack.opencodeVersion,
        agentCliVersion: liveCaps.effectiveAgentCliVersion.isNotEmpty
            ? liveCaps.effectiveAgentCliVersion
            : existingPack.agentCliVersion,
        availableVersion: clearAvail ? '' : existingPack.availableVersion,
        updateAvailable: clearAvail ? false : existingPack.updateAvailable,
      );
    }

    final node = _findNode(nodeId);
    if (node != null) {
      final currentPack = _packStatusByNode[nodeId];
      final clearAvail =
          node.availablePackVersion != null &&
          liveVer.isNotEmpty &&
          compareWorkSemver(node.availablePackVersion!, liveVer) <= 0;
      final nextAvail = clearAvail
          ? null
          : (currentPack != null
                ? (currentPack.hasUpdate ? currentPack.availableVersion : null)
                : node.availablePackVersion);
      final updated = _mergeNodeFromCapabilities(
        node,
        liveCaps,
        online: true,
        packVersionOverride: liveVer.isNotEmpty ? liveVer : null,
        availablePackVersion: nextAvail,
        updateAvailablePackVersion: true,
      );
      await db.saveWorkNode(updated);
      _upsertNodeInMemory(updated);
    }

    if (_disposed) return;
    _remoteRestartSignaled.remove(nodeId);
    _preUpgradeVersions.remove(nodeId);
    final cleanVer = formatCleanWorkVersion(liveVer);
    final msg = cleanVer.isNotEmpty ? '服务器已更新至 $cleanVer' : '服务器已完成更新';
    _updateProgressByNode[nodeId] = WorkUpdateProgress(stage: 'updated', progress: 1.0, version: liveVer, message: msg);
    _lastUpgradeOutcomeByNode[nodeId] = WorkUpgradeOutcome(
      status: WorkUpgradeOutcomeStatus.upgraded,
      version: liveVer,
      message: msg,
      packStatus: _packStatusByNode[nodeId],
    );
    _scheduleUpdateDismiss(nodeId);
    notifyListeners();

    if (!_disposed) {
      try {
        await fetchNodeMetrics(nodeId).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (_activeNodeId == nodeId && !_disposed) {
      try {
        await refreshActiveWorkspaces().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (!_disposed) {
      try {
        await fetchSyncStatus(nodeId).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  /// Fetches and persists the latest capabilities (including `agentKind`,
  /// `defaultEngineId`, `codexVersion`, `claudeVersion`, `opencodeVersion`,
  /// and `packStatus`).
  Future<WorkNodeCapabilities?> refreshNodeCapabilities(String nodeId) async {
    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) return null;
    final caps = await transport.fetchCapabilities().timeout(const Duration(seconds: 5));
    final node = _findNode(nodeId);
    if (node != null && !_disposed) {
      if (_activeNodeId == nodeId && caps.workspaces.isNotEmpty) {
        _activeWorkspaces = caps.workspaces.map((ws) => _mergeWorkspacePinState(nodeId, ws)).toList();
      }
      if (caps.packStatus != null) {
        _packStatusByNode[nodeId] = caps.packStatus!;
      }
      final resolvedAvailable = caps.packStatus != null
          ? (caps.packStatus!.hasUpdate ? caps.packStatus!.availableVersion : null)
          : caps.availablePackVersion;
      final updated = _mergeNodeFromCapabilities(
        node,
        caps,
        online: true,
        availablePackVersion: resolvedAvailable,
        updateAvailablePackVersion: true,
        defaultWorkspaceOverride: node.defaultWorkspace.isEmpty && caps.workspaces.isNotEmpty
            ? (caps.workspaces.first.id.isNotEmpty ? caps.workspaces.first.id : caps.workspaces.first.path)
            : null,
      );
      await db.saveWorkNode(updated);
      _upsertNodeInMemory(updated);
      notifyListeners();
    }
    return caps;
  }

  /// Refreshes the live running binary version from `/api/v1/node/capabilities`
  /// and forces a fresh WorkPack update check against the daemon.
  Future<WorkPackStatus> refreshNodeVersionStatus(String nodeId, {String? mirrorPrefix}) async {
    final transport = await _requireTransport(nodeId);
    WorkNodeCapabilities? liveCaps;
    try {
      liveCaps = await transport.fetchCapabilities().timeout(const Duration(seconds: 5));
      final node = _findNode(nodeId);
      if (node != null && !_disposed) {
        final updated = _mergeNodeFromCapabilities(node, liveCaps, online: true);
        await db.saveWorkNode(updated);
        _upsertNodeInMemory(updated);
        if (liveCaps.packStatus != null) {
          _packStatusByNode[nodeId] = liveCaps.packStatus!;
        }
        notifyListeners();
        await _maybeCompleteUpgradeFromVersion(nodeId, liveCaps: liveCaps);
      }
    } catch (_) {}

    final checked = await checkNodeUpdate(nodeId, force: true, mirrorPrefix: mirrorPrefix);
    final liveVer = liveCaps?.packVersion.trim() ?? '';
    if (liveVer.isNotEmpty && checked.currentVersion.trim() != liveVer) {
      final clearAvail =
          checked.availableVersion.trim().isNotEmpty && compareWorkSemver(checked.availableVersion, liveVer) <= 0;
      final reconciled = checked.copyWith(
        currentVersion: liveVer,
        codexVersion: (liveCaps?.codexVersion.isNotEmpty ?? false) ? liveCaps!.codexVersion : checked.codexVersion,
        agentKind: (liveCaps?.agentKind.isNotEmpty ?? false) ? liveCaps!.agentKind : checked.agentKind,
        claudeVersion: (liveCaps?.claudeVersion.isNotEmpty ?? false) ? liveCaps!.claudeVersion : checked.claudeVersion,
        opencodeVersion: (liveCaps?.opencodeVersion.isNotEmpty ?? false)
            ? liveCaps!.opencodeVersion
            : checked.opencodeVersion,
        agentCliVersion: (liveCaps?.effectiveAgentCliVersion.isNotEmpty ?? false)
            ? liveCaps!.effectiveAgentCliVersion
            : checked.agentCliVersion,
        availableVersion: clearAvail ? '' : checked.availableVersion,
        updateAvailable: clearAvail ? false : checked.updateAvailable,
      );
      await _applyPackStatus(nodeId, reconciled);
      return reconciled;
    }
    return checked;
  }

  /// Triggers an online remote WorkPack hot-upgrade on [nodeId], verifies that
  /// the live running binary actually switched versions, and schedules banner
  /// auto-dismissal once completed.
  Future<void> triggerNodeUpgrade(
    String nodeId, {
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    await triggerNodeUpgradeDetailed(
      nodeId,
      channel: channel,
      mirrorPrefix: mirrorPrefix,
      force: force,
      targetVersion: targetVersion,
    );
  }

  /// Triggers an online remote WorkPack upgrade on [nodeId] and returns a
  /// structured [WorkUpgradeOutcome] distinguishing real restarts from no-op
  /// `already_up_to_date` / `restarting: false` responses.
  Future<WorkUpgradeOutcome> triggerNodeUpgradeDetailed(
    String nodeId, {
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    final transport = await _requireTransport(nodeId);
    final previousVersion = _currentKnownLiveVersion(nodeId);
    final previousAvailable = _packStatusByNode[nodeId]?.availableVersion.trim() ?? '';
    _updateDismissTimers.remove(nodeId)?.cancel();
    _remoteRestartSignaled.remove(nodeId);
    _activeManualUpgrades.add(nodeId);
    if (previousVersion.isNotEmpty) {
      _preUpgradeVersions[nodeId] = previousVersion;
    }
    _updateProgressByNode[nodeId] = const WorkUpdateProgress(stage: 'checking', progress: 0.05);
    notifyListeners();

    try {
      WorkPackStatus? updatedStatus;
      WorkRemoteUpgradeResult? remoteResult;
      var sawRestartSignal = false;
      try {
        WorkTransportClient.clearLastUpgradeResult(transport);
        updatedStatus = await transport.triggerRemoteUpgrade(
          channel: channel,
          mirrorPrefix: mirrorPrefix ?? store.value.work.preferredMirrorPrefix,
          force: force,
          targetVersion: targetVersion,
        );
        remoteResult = WorkTransportClient.lastUpgradeResultFor(transport);
      } catch (e) {
        final stage = _updateProgressByNode[nodeId]?.stage ?? '';
        final isPreRestart = _isPreRestartStage(stage) || _remoteRestartSignaled.contains(nodeId);
        final isTransientTransport = _isTransientUpgradeTransportError(e);
        final isInFlightUpgrade = _isInFlightUpgradeStage(stage);
        final isProxyGatewayDrop = e is ApiException && (e.status == 502 || e.status == 503 || e.status == 504);
        final hasExplicitApiError =
            e is ApiException && !isProxyGatewayDrop && e.status != null && e.status! >= 400 && e.status! < 600;
        if (isTransientTransport || isPreRestart || (isInFlightUpgrade && !hasExplicitApiError)) {
          sawRestartSignal = true;
        } else {
          final outcome = WorkUpgradeOutcome(
            status: WorkUpgradeOutcomeStatus.failed,
            version: targetVersion?.trim() ?? '',
            error: '$e',
          );
          _lastUpgradeOutcomeByNode[nodeId] = outcome;
          if (!_disposed) {
            _updateProgressByNode[nodeId] = WorkUpdateProgress(
              stage: 'failed',
              progress: 1.0,
              version: targetVersion?.trim() ?? '',
              error: '$e',
            );
            notifyListeners();
          }
          rethrow;
        }
      }

      // When the daemon explicitly signals already_up_to_date or restarting: false,
      // apply pack_status immediately and exit without entering the 30-attempt poll loop.
      if (remoteResult != null && remoteResult.skippedRestart) {
        final respPack = remoteResult.packStatus ?? updatedStatus;
        if (respPack != null) {
          await _applyPackStatus(nodeId, respPack);
        } else if (remoteResult.alreadyUpToDate) {
          final existingPack = _packStatusByNode[nodeId];
          if (existingPack != null) {
            await _applyPackStatus(nodeId, existingPack.copyWith(availableVersion: '', updateAvailable: false));
          } else {
            final node = _findNode(nodeId);
            if (node != null && node.availablePackVersion != null) {
              final cleared = node.copyWith(availablePackVersion: null);
              await db.saveWorkNode(cleared);
              _upsertNodeInMemory(cleared);
            }
          }
        }
        final resolvedVer = (respPack?.currentVersion.trim().isNotEmpty ?? false)
            ? respPack!.currentVersion.trim()
            : previousVersion;
        final cleanVer = formatCleanWorkVersion(resolvedVer);
        final msg = remoteResult.message.trim().isNotEmpty
            ? remoteResult.message.trim()
            : (remoteResult.alreadyUpToDate
                  ? (cleanVer.isNotEmpty ? '服务器已是最新版本 ($cleanVer)' : '服务器已是最新版本')
                  : '当前无需重启切换');
        final outcome = WorkUpgradeOutcome(
          status: remoteResult.alreadyUpToDate
              ? WorkUpgradeOutcomeStatus.alreadyUpToDate
              : WorkUpgradeOutcomeStatus.skippedRestart,
          version: resolvedVer,
          message: msg,
          packStatus: respPack ?? _packStatusByNode[nodeId],
        );
        _lastUpgradeOutcomeByNode[nodeId] = outcome;
        _remoteRestartSignaled.remove(nodeId);
        _preUpgradeVersions.remove(nodeId);
        if (!_disposed) {
          _updateProgressByNode[nodeId] = WorkUpdateProgress(
            stage: 'updated',
            progress: 1.0,
            version: resolvedVer,
            message: msg,
          );
          _scheduleUpdateDismiss(nodeId);
          notifyListeners();
        }
        return outcome;
      }

      final expectedVer = (updatedStatus?.currentVersion.trim().isNotEmpty ?? false)
          ? updatedStatus!.currentVersion.trim()
          : ((targetVersion?.trim().isNotEmpty ?? false) ? targetVersion!.trim() : previousAvailable);

      final prePollStage = _updateProgressByNode[nodeId]?.stage ?? '';
      if (_isPreRestartStage(prePollStage) || _remoteRestartSignaled.contains(nodeId)) {
        sawRestartSignal = true;
      }

      var unchangedLiveCount = 0;

      // Probe immediately so mock/no-restart servers complete without polling delay.
      if (updatedStatus != null && transport.isConnected) {
        try {
          final liveCaps = await transport.fetchCapabilities().timeout(const Duration(seconds: 5));
          final switched =
              _isVersionSwitched(liveCaps.packVersion, previousVersion, expectedVer) ||
              ((sawRestartSignal || _remoteRestartSignaled.contains(nodeId)) &&
                  expectedVer.isNotEmpty &&
                  _normalizeVer(liveCaps.packVersion) == _normalizeVer(expectedVer));
          if (switched) {
            await _completeNodeUpgrade(nodeId, liveCaps: liveCaps, fallbackStatus: updatedStatus);
            return _lastUpgradeOutcomeByNode[nodeId] ??
                WorkUpgradeOutcome(
                  status: WorkUpgradeOutcomeStatus.upgraded,
                  version: liveCaps.packVersion,
                  packStatus: _packStatusByNode[nodeId],
                );
          }
          if (!sawRestartSignal &&
              !_remoteRestartSignaled.contains(nodeId) &&
              _normalizeVer(liveCaps.packVersion) == _normalizeVer(previousVersion) &&
              expectedVer.isNotEmpty &&
              compareWorkSemver(liveCaps.packVersion, expectedVer) < 0) {
            unchangedLiveCount++;
          }
        } catch (_) {
          sawRestartSignal = true;
        }
      }

      if (_disposed) {
        return _lastUpgradeOutcomeByNode[nodeId] ??
            WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.skippedRestart, version: expectedVer);
      }
      _updateProgressByNode[nodeId] = WorkUpdateProgress(
        stage: 'restarting',
        progress: 0.96,
        version: expectedVer,
        message: '服务器正在重启并加载新版本…',
      );
      notifyListeners();

      final serviceUnit = _findNode(nodeId)?.deployAgent.systemdUnit ?? 'mewhub-watchdog.service';
      const maxAttempts = 30;
      var shouldResetTransport = sawRestartSignal || _remoteRestartSignaled.contains(nodeId);
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        if (_disposed) {
          return _lastUpgradeOutcomeByNode[nodeId] ??
              WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.skippedRestart, version: expectedVer);
        }
        await Future<void>.delayed(Duration(milliseconds: attempt == 0 ? 1200 : 1500));
        if (_disposed) {
          return _lastUpgradeOutcomeByNode[nodeId] ??
              WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.skippedRestart, version: expectedVer);
        }
        if (_updateProgressByNode[nodeId]?.isSuccess == true) {
          return _lastUpgradeOutcomeByNode[nodeId] ??
              WorkUpgradeOutcome(
                status: WorkUpgradeOutcomeStatus.upgraded,
                version: _updateProgressByNode[nodeId]?.version ?? expectedVer,
                packStatus: _packStatusByNode[nodeId],
              );
        }

        if (shouldResetTransport) {
          await _resetConnectingNode(nodeId);
          shouldResetTransport = false;
        }

        try {
          await connectNode(nodeId).timeout(const Duration(seconds: 5));
        } on TimeoutException {
          sawRestartSignal = true;
          shouldResetTransport = true;
          await _resetConnectingNode(nodeId);
          continue;
        } catch (_) {
          sawRestartSignal = true;
          shouldResetTransport = true;
          continue;
        }
        if (_disposed) {
          return _lastUpgradeOutcomeByNode[nodeId] ??
              WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.skippedRestart, version: expectedVer);
        }
        if (_updateProgressByNode[nodeId]?.isSuccess == true) {
          return _lastUpgradeOutcomeByNode[nodeId] ??
              WorkUpgradeOutcome(
                status: WorkUpgradeOutcomeStatus.upgraded,
                version: _updateProgressByNode[nodeId]?.version ?? expectedVer,
                packStatus: _packStatusByNode[nodeId],
              );
        }

        final liveTransport = _transports[nodeId];
        if (liveTransport == null) {
          sawRestartSignal = true;
          shouldResetTransport = true;
          continue;
        }

        try {
          final liveCaps = await liveTransport.fetchCapabilities().timeout(const Duration(seconds: 5));
          final switched =
              _isVersionSwitched(liveCaps.packVersion, previousVersion, expectedVer) ||
              ((sawRestartSignal || _remoteRestartSignaled.contains(nodeId)) &&
                  expectedVer.isNotEmpty &&
                  _normalizeVer(liveCaps.packVersion) == _normalizeVer(expectedVer));
          if (switched) {
            await _completeNodeUpgrade(nodeId, liveCaps: liveCaps, fallbackStatus: updatedStatus);
            return _lastUpgradeOutcomeByNode[nodeId] ??
                WorkUpgradeOutcome(
                  status: WorkUpgradeOutcomeStatus.upgraded,
                  version: liveCaps.packVersion,
                  packStatus: _packStatusByNode[nodeId],
                );
          }
          if (!sawRestartSignal &&
              !_remoteRestartSignaled.contains(nodeId) &&
              _normalizeVer(liveCaps.packVersion) == _normalizeVer(previousVersion) &&
              expectedVer.isNotEmpty &&
              compareWorkSemver(liveCaps.packVersion, expectedVer) < 0) {
            unchangedLiveCount++;
            if (unchangedLiveCount >= 6) {
              final err = '新版本已下载就绪，但旧版服务端不会自动重启，请在服务器执行 systemctl restart $serviceUnit 或重新运行安装脚本以完成切换';
              final outcome = WorkUpgradeOutcome(
                status: WorkUpgradeOutcomeStatus.failed,
                version: expectedVer,
                error: err,
              );
              _lastUpgradeOutcomeByNode[nodeId] = outcome;
              _updateProgressByNode[nodeId] = WorkUpdateProgress(
                stage: 'failed',
                progress: 1.0,
                version: expectedVer,
                error: err,
              );
              notifyListeners();
              return outcome;
            }
          }
          shouldResetTransport = true;
        } catch (_) {
          sawRestartSignal = true;
          shouldResetTransport = true;
        }
      }

      if (_disposed) {
        return _lastUpgradeOutcomeByNode[nodeId] ??
            WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.skippedRestart, version: expectedVer);
      }
      if (_updateProgressByNode[nodeId]?.isSuccess == true) {
        return _lastUpgradeOutcomeByNode[nodeId] ??
            WorkUpgradeOutcome(
              status: WorkUpgradeOutcomeStatus.upgraded,
              version: _updateProgressByNode[nodeId]?.version ?? expectedVer,
              packStatus: _packStatusByNode[nodeId],
            );
      }
      final err = '新版本已下载就绪，但等待服务器重启超时，请检查 $serviceUnit 服务状态';
      final outcome = WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.failed, version: expectedVer, error: err);
      _lastUpgradeOutcomeByNode[nodeId] = outcome;
      _updateProgressByNode[nodeId] = WorkUpdateProgress(
        stage: 'failed',
        progress: 1.0,
        version: expectedVer,
        error: err,
      );
      notifyListeners();
      return outcome;
    } finally {
      _activeManualUpgrades.remove(nodeId);
    }
  }

  /// Relays a WorkPack `.tar.gz` bundle from this phone to an air-gapped node in chunks.
  Future<WorkPackStatus> uploadNodePackChunked(
    String nodeId,
    Stream<List<int>> byteStream, {
    required int totalSize,
    required String expectedSha256,
    String? manifestJson,
    String? manifestSigB64,
    void Function(double progress, int sentBytes, int totalBytes)? onProgress,
  }) async {
    final transport = await _requireTransport(nodeId);
    final status = await transport.uploadWorkPackChunked(
      byteStream,
      totalSize: totalSize,
      expectedSha256: expectedSha256,
      manifestJson: manifestJson,
      manifestSigB64: manifestSigB64,
      onProgress: (progress, sent, total) {
        _updateProgressByNode[nodeId] = WorkUpdateProgress(
          stage: 'uploading_from_phone',
          progress: progress,
          message: '${formatBytes(sent)} / ${formatBytes(total)}',
        );
        notifyListeners();
        onProgress?.call(progress, sent, total);
      },
    );
    _packStatusByNode[nodeId] = status;
    _updateProgressByNode[nodeId] = WorkUpdateProgress(stage: 'updated', progress: 1.0, version: status.currentVersion);
    _scheduleUpdateDismiss(nodeId);
    notifyListeners();
    return status;
  }

  /// Rolls back the remote WorkPack on [nodeId] to its previous A/B slot.
  Future<WorkPackStatus> rollbackNodePack(String nodeId) async {
    final transport = await _requireTransport(nodeId);
    final status = await transport.rollbackWorkPack();
    _packStatusByNode[nodeId] = status;
    notifyListeners();
    return status;
  }

  /// Sends a test webhook notification through [nodeId].
  Future<Map<String, dynamic>> sendTestWebhook(String nodeId, {WorkWebhookConfig? webhook}) async {
    final transport = await _requireTransport(nodeId);
    final effective =
        webhook ?? _findNode(nodeId)?.webhookOverride ?? WorkWebhookConfig.fromSettings(store.value.work.globalWebhook);
    return transport.sendTestWebhook(webhook: effective);
  }

  /// Triggers a cryptographic Remote Wipe on [nodeId].
  Future<Map<String, dynamic>> remoteWipeNode(String nodeId, {String scope = 'secrets_only'}) async {
    final transport = await _requireTransport(nodeId);
    final receipt = await transport.remoteWipe(scope: scope);
    syncService.resetNodeSyncState(nodeId);
    notifyListeners();
    return receipt;
  }

  // ---------------------------------------------------------------- internals

  String _computeSyncSettingsSignature() {
    final s = store.value;
    final w = s.work;
    return jsonEncode({
      'providers': s.providers
          .map(
            (p) => {
              'id': p.id,
              'kind': p.kind.name,
              'name': p.name,
              'base': p.trimmedBaseUrl,
              'key': p.apiKey,
              'chatPath': p.chatPath,
              'responsesPath': p.responsesPath,
              'useResponsesApi': p.useResponsesApi,
              'includeHistoryReasoning': p.includeHistoryReasoning,
              'promptCaching': p.promptCaching,
              'vertex': p.vertex,
              'proxyId': p.proxyId,
              'headers': p.headers.map((h) => [h.key, h.value]).toList(),
              'models': p.models
                  .map(
                    (m) => {
                      'id': m.id,
                      'modelId': m.modelId,
                      'displayName': m.displayName,
                      'contextLength': m.contextLength,
                      'headers': m.headers.map((h) => [h.key, h.value]).toList(),
                      'bodies': m.bodies.map((b) => [b.key, b.value]).toList(),
                    },
                  )
                  .toList(),
            },
          )
          .toList(),
      'mcps': s.mcpServers
          .map(
            (m) => {
              'id': m.id,
              'name': m.name,
              'url': m.url,
              'transport': m.transport.name,
              'enabled': m.enabled,
              'disabledTools': m.disabledTools.toList()..sort(),
              'headers': m.headers,
            },
          )
          .toList(),
      'search': s.currentSearch == null
          ? null
          : {
              'id': s.currentSearch!.id,
              'type': s.currentSearch!.type.name,
              'url': s.currentSearch!.url,
              'apiKey': s.currentSearch!.apiKey,
              'maxResults': s.currentSearch!.maxResults,
            },
      'prompts': s.customPromptTemplates.map((t) => [t.id, t.title, t.content]).toList(),
      'assistants': s.assistants
          .map(
            (a) => {
              'id': a.id,
              'name': a.name,
              'systemPrompt': a.systemPrompt,
              'toolApproval': a.toolApproval,
              'headers': a.headers.map((h) => [h.key, h.value]).toList(),
            },
          )
          .toList(),
      'currentAssistantId': s.currentAssistantId,
      'proxies': s.proxies.map((p) => [p.id, p.url]).toList(),
      'proxy': s.proxy,
      'network': s.network.toJson(),
      'syncedProvidersByNode': w.syncedProvidersByNode,
      'syncedMcpByNode': w.syncedMcpByNode,
      'syncSearchByNode': w.syncSearchByNode,
      'syncPromptsByNode': w.syncPromptsByNode,
      'syncGithubTokenToNodes': w.syncGithubTokenToNodes,
      'githubUsername': w.githubUsername,
      'githubTokenHash': store.githubToken.isEmpty ? '' : sha256HexSync(utf8.encode(store.githubToken)),
    });
  }

  void _onSettingsStoreChanged() {
    if (_disposed) return;
    final sig = _computeSyncSettingsSignature();
    if (_lastSyncSettingsSignature != null && _lastSyncSettingsSignature == sig) {
      return;
    }
    _lastSyncSettingsSignature = sig;
    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = Timer(syncDebounce, () {
      unawaited(_syncAllAuthorizedOnlineNodes());
    });
  }

  Future<void> _syncAllAuthorizedOnlineNodes() async {
    if (_disposed) return;
    final workPrefs = store.value.work;
    for (final node in _nodes) {
      final transport = _transports[node.id];
      if (transport == null || !transport.isConnected) continue;
      final hasAuthorized =
          workPrefs.syncedProvidersFor(node.id).isNotEmpty ||
          workPrefs.syncedMcpFor(node.id).isNotEmpty ||
          workPrefs.syncSearchFor(node.id) ||
          workPrefs.syncPromptsFor(node.id) ||
          (workPrefs.syncGithubTokenToNodes && store.githubToken.isNotEmpty) ||
          syncService.lastSyncedHashes(node.id).isNotEmpty ||
          syncService.hasSyncedState(node.id) ||
          node.syncRevision > 0;
      if (!hasAuthorized) continue;
      try {
        await syncNodeNow(node.id);
      } catch (e) {
        debugPrint('Debounced work sync failed for ${node.id}: $e');
      }
    }
  }

  WorkTransportClient _ensureTransport(WorkNode node, WorkNodeSecrets secrets) {
    final existing = _transports[node.id];
    if (existing != null) {
      existing.updateNodeAndSecrets(node, secrets);
      return existing;
    }

    final proxy = _resolveProxyForNode(node);
    final direct = node.clientProxyId == 'direct';
    final transport = _transportFactory(
      node: node,
      secrets: secrets,
      proxy: proxy,
      direct: direct,
      onTokenRefreshed: (newToken) async {
        final current = await store.getWorkNodeSecrets(node.id) ?? secrets;
        await store.saveWorkNodeSecrets(node.id, current.copyWith(accessToken: newToken));
      },
      onLatencyMeasured: (ms) {
        if (_disposed) return;
        _latencies[node.id] = ms;
        final cur = _findNode(node.id);
        if (cur != null) {
          _upsertNodeInMemory(cur.copyWith(latencyMs: ms, lastSeenAt: DateTime.now()));
        }
        notifyListeners();
      },
      onConnectionStateChanged: (state, error) {
        if (_disposed) return;
        final prev = _connectionStates[node.id];
        _connectionStates[node.id] = state;
        _connectionErrors[node.id] = error;
        final isOnline = state == WorkConnectionState.connected || state == WorkConnectionState.degradedSse;
        _updateNodeOnlineStatus(node.id, online: isOnline);
        notifyListeners();
        if (isOnline && prev != WorkConnectionState.connected && prev != WorkConnectionState.degradedSse) {
          unawaited(_onNodeConnected(node.id));
        }
      },
    );

    _transports[node.id] = transport;
    _eventSubs[node.id] = transport.events.listen((ev) {
      final prev = _eventQueues[node.id] ?? Future<void>.value();
      final next = prev.then((_) => _handleNodeEvent(node.id, ev)).catchError((Object _) {});
      _eventQueues[node.id] = next;
    });
    return transport;
  }

  Future<WorkTransportClient> _requireTransport(String nodeId) async {
    final node = _findNode(nodeId);
    if (node == null) throw StateError('Node "$nodeId" not found');
    final secrets = await store.getWorkNodeSecrets(nodeId);
    if (secrets == null || !secrets.isBound) throw StateError('Node "${node.name}" is not paired');
    return _ensureTransport(node, secrets);
  }

  /// Synchronizes remote session headers for [nodeId] into local SQLite while
  /// keeping `lastAckedSeq == localMaxSeq` until events are hydrated.
  Future<void> syncRemoteSessions(String nodeId, {bool hydrateHistory = true}) async {
    final inflight = _syncingSessionsByNode[nodeId];
    if (inflight != null) return inflight;
    final future = _syncRemoteSessionsImpl(nodeId, hydrateHistory: hydrateHistory);
    _syncingSessionsByNode[nodeId] = future;
    try {
      await future;
    } finally {
      if (identical(_syncingSessionsByNode[nodeId], future)) {
        unawaited(_syncingSessionsByNode.remove(nodeId));
      }
    }
  }

  Future<void> _syncRemoteSessionsImpl(String nodeId, {required bool hydrateHistory}) async {
    final transport = _transports[nodeId];
    if (_disposed || transport == null || !transport.isConnected) return;

    await _flushPendingRemoteReads(nodeId);
    if (_disposed || !transport.isConnected) return;

    final remoteSessions = await transport.listRemoteSessions();
    if (_disposed) return;

    final remoteIds = <String>{};
    final remoteSeqById = <String, int>{};
    final localMaxSeqById = <String, int>{};
    final mergedList = <WorkSession>[];

    for (final remote in remoteSessions) {
      if (remote.archived || remote.state == WorkSessionState.archived) continue;
      remoteIds.add(remote.id);
      remoteSeqById[remote.id] = remote.lastAckedSeq;

      final local = _findSession(remote.id) ?? await db.getWorkSession(remote.id);
      final localMaxSeq = await db.maxWorkEventSeq(remote.id);
      if (_disposed || !transport.isConnected) return;
      localMaxSeqById[remote.id] = localMaxSeq;

      final merged = _mergeRemoteSession(nodeId, remote, local, localMaxSeq);
      await db.saveWorkSession(merged);
      if (_disposed || !transport.isConnected) return;
      _upsertSessionInMemory(merged);
      _controllers[merged.id]?.mergeRemoteMetadata(merged);
      mergedList.add(merged);
    }

    // Remove local sessions deleted/archived on another device unless they have queued offline commands.
    final localNodeSessions = _sessions.where((s) => s.nodeId == nodeId).toList();
    String? switchedActiveSessionId;
    for (final local in localNodeSessions) {
      if (remoteIds.contains(local.id)) continue;
      final pending = await db.listWorkOutbox(sessionId: local.id);
      if (pending.isNotEmpty) continue;
      _pendingRemoteReadSeqs.remove(local.id);
      _controllers.remove(local.id)?.dispose();
      await db.deleteWorkSession(local.id);
      _sessions = _sessions.where((s) => s.id != local.id).toList();
      if (_activeSessionId == local.id) {
        _activeSessionId = _preferredSessionId(nodeId);
        switchedActiveSessionId = _activeSessionId;
      }
    }

    if (_disposed) return;
    _maybeAutoMarkActiveSessionRead();
    notifyListeners();

    if (switchedActiveSessionId != null) {
      final switched = _findSession(switchedActiveSessionId);
      if (switched != null) {
        final ctrl = await _ensureController(switched);
        if (hydrateHistory && transport.isConnected) {
          try {
            await ctrl.hydrateFromRemote();
          } catch (_) {}
        }
      }
    }

    if (hydrateHistory && transport.isConnected) {
      final candidates = mergedList.where((s) => (remoteSeqById[s.id] ?? 0) > (localMaxSeqById[s.id] ?? 0)).toList()
        ..sort((a, b) {
          if (a.id == _activeSessionId) return -1;
          if (b.id == _activeSessionId) return 1;
          return b.updatedAt.compareTo(a.updatedAt);
        });
      // Always hydrate the active session completely first, then all remaining sessions with missing events.
      for (final candidate in candidates) {
        if (_disposed || !transport.isConnected) break;
        try {
          final controller = await _ensureController(candidate);
          await controller.hydrateFromRemote();
        } catch (_) {
          // Keep syncing other sessions if one session fails to hydrate.
        }
      }
    }

    if (_disposed || !transport.isConnected) return;
    _maybeAutoMarkActiveSessionRead();
    for (final session in _sessions.where((s) => s.nodeId == nodeId)) {
      if (session.id == _activeSessionId || session.state.isActive) {
        final controller = _controllers[session.id];
        final cursor = controller?.lastSeq ?? session.lastAckedSeq;
        unawaited(transport.subscribeSession(session.id, lastSeq: cursor).catchError((Object _) {}));
      }
    }
  }

  WorkSession _mergeRemoteSession(String nodeId, WorkSession remote, WorkSession? local, int localMaxSeq) {
    final isNoProject = remote.isNoProject;
    final effectiveWorkspacePath = isNoProject
        ? '_none'
        : (remote.workspacePath.isNotEmpty ? remote.workspacePath : (local?.workspacePath ?? ''));
    final effectiveWorkspaceName = isNoProject
        ? ''
        : (remote.workspaceName.isNotEmpty ? remote.workspaceName : (local?.workspaceName ?? ''));
    final localCompletedSeq = local?.lastCompletedSeq ?? 0;
    final localCompletedAtMs = local?.lastCompletedAtMs ?? 0;
    final mergedCompletedSeq = remote.lastCompletedSeq > localCompletedSeq
        ? remote.lastCompletedSeq
        : localCompletedSeq;
    final mergedCompletedAtMs = remote.lastCompletedSeq > localCompletedSeq
        ? remote.lastCompletedAtMs
        : (remote.lastCompletedAtMs > localCompletedAtMs ? remote.lastCompletedAtMs : localCompletedAtMs);
    final localReadSeq = math.max(local?.lastReadSeq ?? 0, _pendingRemoteReadSeqs[remote.id] ?? 0);
    final localReadAtMs = local?.lastReadAtMs ?? 0;
    final mergedReadSeq = math.max(remote.lastReadSeq, localReadSeq);
    final mergedReadAtMs = remote.lastReadSeq > localReadSeq
        ? remote.lastReadAtMs
        : math.max(remote.lastReadAtMs, localReadAtMs);
    final pinOverride = _sessionPinOverrides[remote.id];
    final resolvedPinned = pinOverride ?? remote.pinned;
    if (pinOverride != null && remote.pinned == pinOverride) {
      _sessionPinOverrides.remove(remote.id);
    }
    final keepLocalTitle = remote.isDefaultPlaceholderTitle && local != null && !local.isDefaultPlaceholderTitle;
    final resolvedTitle = keepLocalTitle ? local.title : remote.title;
    final resolvedHasHistory = (remote.hasHistory == true || local?.hasHistory == true) ? true : remote.hasHistory;
    final resolvedTitleSource = keepLocalTitle
        ? (local.titleSource.isNotEmpty ? local.titleSource : remote.titleSource)
        : (remote.titleSource.isNotEmpty ? remote.titleSource : (local?.titleSource ?? ''));
    return WorkSession(
      id: remote.id,
      nodeId: nodeId,
      workspacePath: effectiveWorkspacePath,
      workspaceName: effectiveWorkspaceName,
      gitBranch: remote.gitBranch,
      worktreePath: remote.worktreePath,
      title: resolvedTitle,
      state: remote.state,
      approvalPolicy: remote.approvalPolicy,
      reasoningEffort: remote.reasoningEffort,
      executionTier: remote.executionTier,
      modelRef: canonicalWorkModelRef(store.value, remote.modelRef),
      engineId: remote.engineId.isNotEmpty
          ? remote.engineId
          : (local?.engineId ?? _findNode(nodeId)?.codingEngine.id ?? 'codex-appserver'),
      // CRITICAL CURSOR INVARIANT: never advance lastAckedSeq ahead of local SQLite events.
      lastAckedSeq: localMaxSeq,
      unreadApprovals: localMaxSeq > 0 ? (local?.unreadApprovals ?? remote.unreadApprovals) : remote.unreadApprovals,
      pinned: resolvedPinned,
      totalInputTokens: remote.totalInputTokens > 0 ? remote.totalInputTokens : (local?.totalInputTokens ?? 0),
      totalOutputTokens: remote.totalOutputTokens > 0 ? remote.totalOutputTokens : (local?.totalOutputTokens ?? 0),
      estimatedUsd: remote.estimatedUsd > 0 ? remote.estimatedUsd : (local?.estimatedUsd ?? 0),
      lastPreview: remote.lastPreview.isNotEmpty ? remote.lastPreview : (local?.lastPreview ?? ''),
      activeAgentCount: remote.activeAgentCount,
      filesChanged: remote.filesChanged > 0 ? remote.filesChanged : (local?.filesChanged ?? 0),
      additions: remote.additions > 0 ? remote.additions : (local?.additions ?? 0),
      deletions: remote.deletions > 0 ? remote.deletions : (local?.deletions ?? 0),
      lastCompletedSeq: mergedCompletedSeq,
      lastCompletedAtMs: mergedCompletedAtMs,
      lastReadSeq: mergedReadSeq,
      lastReadAtMs: mergedReadAtMs,
      queuedCount: remote.queuedCount,
      archived: remote.archived,
      hasHistory: resolvedHasHistory,
      titleSource: resolvedTitleSource,
      createdAt: local?.createdAt ?? remote.createdAt,
      updatedAt: remote.updatedAt,
      snapshotJson: local?.snapshotJson ?? remote.snapshotJson,
    );
  }

  /// Refreshes remote session headers and missing history for [nodeId].
  Future<void> refreshNodeSessions(String nodeId) async {
    final transport = _transports[nodeId];
    if (_disposed || transport == null || !transport.isConnected) return;
    try {
      await syncRemoteSessions(nodeId);
    } catch (_) {}
  }

  /// Refreshes remote session headers and missing history across all connected nodes.
  Future<void> refreshAllConnectedSessions() async {
    if (_disposed) return;
    final connectedIds = [
      for (final node in _nodes)
        if (_transports[node.id]?.isConnected == true) node.id,
    ];
    await Future.wait(connectedIds.map(refreshNodeSessions));
  }

  Future<void> _onNodeConnected(String nodeId) async {
    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected) return;

    // 1. Refresh capabilities & online metadata.
    try {
      final caps = await refreshNodeCapabilities(nodeId);
      if (caps != null && !_disposed) {
        final activeProgress = _updateProgressByNode[nodeId];
        if (activeProgress != null && !activeProgress.isTerminal) {
          final liveVer = caps.packVersion.trim().isNotEmpty
              ? caps.packVersion.trim()
              : (caps.packStatus?.currentVersion.trim() ?? '');
          final targetVer = activeProgress.version.trim();
          final preVer = _preUpgradeVersions[nodeId] ?? '';
          final reachedUpgraded =
              liveVer.isNotEmpty &&
              ((targetVer.isNotEmpty &&
                      compareWorkSemver(liveVer, targetVer) >= 0 &&
                      (preVer.isEmpty || compareWorkSemver(liveVer, preVer) > 0)) ||
                  (preVer.isNotEmpty && compareWorkSemver(liveVer, preVer) > 0));
          await _maybeCompleteUpgradeFromVersion(
            nodeId,
            liveCaps: caps,
            packStatus: caps.packStatus,
            forceCompleteWhenActive: reachedUpgraded,
          );
        }
      }
    } catch (_) {}

    // 2. Refresh workspaces & skills cache for the active node.
    if (_activeNodeId == nodeId) {
      await Future.wait([refreshActiveWorkspaces(), refreshActiveSkills()]);
    }

    // 3. Sync remote session list and hydrate missing history before flushing outbox.
    try {
      await syncRemoteSessions(nodeId);
    } catch (_) {
      // Fall back to resubscribing known local active sessions if session listing fails.
      for (final session in _sessions.where((s) => s.nodeId == nodeId)) {
        if (session.id == _activeSessionId || session.state.isActive) {
          final controller = _controllers[session.id];
          final cursor = controller?.lastSeq ?? session.lastAckedSeq;
          unawaited(transport.subscribeSession(session.id, lastSeq: cursor).catchError((Object _) {}));
        }
      }
    }

    // 4. Refresh non-secret vault sync status & key inventory (best-effort).
    await fetchSyncStatus(nodeId);

    // 5. FIFO replay offline outbox commands for this node.
    await _flushNodeOutbox(nodeId);
  }

  Future<void> _flushNodeOutbox(String nodeId) async {
    final transport = _transports[nodeId];
    if (transport == null || !transport.isConnected || _disposed) return;

    // First flush loaded session controllers so UI updates immediately.
    final handledSessionIds = <String>{};
    for (final entry in _controllers.entries.toList()) {
      if (_disposed || !transport.isConnected) return;
      if (entry.value.session.nodeId == nodeId) {
        handledSessionIds.add(entry.key);
        await entry.value.flushOutbox();
      }
    }

    if (_disposed || !transport.isConnected) return;

    // Then replay any remaining outbox entries for unloaded sessions on this node.
    final remaining = await db.listWorkOutbox(nodeId: nodeId);
    for (final item in remaining) {
      if (_disposed || !transport.isConnected) return;
      if (handledSessionIds.contains(item.sessionId)) continue;
      if (item.status == 'failed') continue;
      await db.updateWorkOutboxStatus(item.id, status: 'sending');
      try {
        await transport.sendRpc(item.kind, item.payload, clientMsgId: item.clientMsgId);
        await db.deleteWorkOutboxItem(item.id);
      } catch (e) {
        if (WorkSessionController.isTransportDisconnectError(e, transportConnected: transport.isConnected)) {
          await db.incrementWorkOutboxRetry(item.id, lastError: e.toString(), status: 'pending');
          break;
        }
        await db.incrementWorkOutboxRetry(item.id, lastError: e.toString(), status: 'failed');
      }
    }
  }

  Future<void> _handleNodeEvent(String nodeId, WorkEvent ev) async {
    if (_disposed) return;
    if (ev.sessionId == '_node' || ev.sessionId.isEmpty) {
      await _handleNodeBroadcastEvent(nodeId, ev);
      return;
    }

    var session = _findSession(ev.sessionId);
    if (session == null) {
      session =
          await db.getWorkSession(ev.sessionId) ??
          WorkSession(id: ev.sessionId, nodeId: nodeId, workspacePath: _findNode(nodeId)?.defaultWorkspace ?? '');
      await db.saveWorkSession(session);
      _upsertSessionInMemory(session);
    }
    final controller = await _ensureController(session);
    await controller.applyIncomingEvent(ev);
    if (ev.type == 'turn.completed' || ev.type == 'turn.failed') {
      if (ev.sessionId == _activeSessionId && _mode == AppWorkspaceMode.work && _isAppInForeground) {
        unawaited(markSessionRead(ev.sessionId, seq: ev.seq));
      } else {
        _maybeNotifyCompletion(controller.session);
      }
      if (ev.type == 'turn.completed') {
        _maybeGenerateClientTitle(nodeId, controller);
      }
    }
  }

  void _maybeGenerateClientTitle(String nodeId, WorkSessionController controller) {
    if (_disposed) return;
    if ((_syncStatusByNode[nodeId]?.providerCount ?? -1) != 0) return;
    final settings = store.value;
    if (!settings.autoTitle) return;
    final hasLocalModel =
        settings.findModel(settings.titleModelId) != null || settings.findModel(settings.chatModelId) != null;
    if (!hasLocalModel) return;
    final session = controller.session;
    if (session.titleSource == 'ai' || session.titleSource == 'user') return;
    if (!_clientTitlingSessions.add(session.id)) return;

    final msgs = <ChatMessage>[];
    for (final entry in controller.entries) {
      if (entry is UserPromptEntry && entry.text.trim().isNotEmpty) {
        msgs.add(ChatMessage.text(Role.user, entry.text.trim()));
      } else if (entry is AssistantMessageEntry && entry.text.trim().isNotEmpty) {
        msgs.add(ChatMessage.text(Role.assistant, entry.text.trim()));
      }
    }
    if (msgs.isEmpty) {
      _clientTitlingSessions.remove(session.id);
      return;
    }

    unawaited(() async {
      try {
        final generated = await AiHelpers.title(settings, msgs, db: db);
        final clean = generated?.trim() ?? '';
        if (_disposed || clean.isEmpty) return;
        final current = _controllers[session.id];
        if (current == null) return;
        if (current.session.titleSource == 'ai' || current.session.titleSource == 'user') return;
        await current.rename(clean);
      } catch (_) {
        // Best-effort client-side title fallback when remote vault has zero providers.
      } finally {
        _clientTitlingSessions.remove(session.id);
      }
    }());
  }

  Future<void> _handleNodeBroadcastEvent(String nodeId, WorkEvent ev) async {
    final p = ev.payload;
    switch (ev.type) {
      case 'session.created':
      case 'session.updated':
        final sessMap = asMap(p['session']);
        if (sessMap.isEmpty) return;
        final parsed = WorkSession.fromJson({
          ...sessMap,
          if (asStr(sessMap['node_id'] ?? sessMap['nodeId']).isEmpty) 'node_id': nodeId,
        });
        if (parsed.archived || parsed.state == WorkSessionState.archived) {
          await _removeLocalSession(parsed.id);
          return;
        }
        final remoteSeq = parsed.lastAckedSeq;
        final local = _findSession(parsed.id) ?? await db.getWorkSession(parsed.id);
        final wasLocallyActive = (local?.state.isActive ?? false) || (_controllers[parsed.id]?.isRunning ?? false);
        final localMaxSeq = await db.maxWorkEventSeq(parsed.id);
        final merged = _mergeRemoteSession(nodeId, parsed, local, localMaxSeq);
        await db.saveWorkSession(merged);
        _upsertSessionInMemory(merged);
        _controllers[merged.id]?.mergeRemoteMetadata(merged);
        notifyListeners();
        if (merged.hasUnreadCompletion) {
          if (merged.id == _activeSessionId && _mode == AppWorkspaceMode.work && _isAppInForeground) {
            unawaited(markSessionRead(merged.id, seq: merged.lastCompletedSeq));
          } else {
            _maybeNotifyCompletion(merged);
          }
        }
        final transport = _transports[nodeId];
        if (transport != null && transport.isConnected) {
          final currentSubSeq = transport.subscribedSeq(merged.id);
          final shouldHydrateForCompletion = wasLocallyActive && remoteSeq > localMaxSeq;
          if (merged.id == _activeSessionId || merged.state.isActive || shouldHydrateForCompletion) {
            if (remoteSeq > localMaxSeq) {
              unawaited(
                _ensureController(merged)
                    .then(
                      (c) => c.hydrateFromRemote().then((_) async {
                        if (_disposed || !transport.isConnected) return;
                        if (merged.id != _activeSessionId && !c.sessionState.isActive) {
                          if (transport.subscribedSeq(merged.id) != null) {
                            unawaited(transport.unsubscribeSession(merged.id).catchError((Object _) {}));
                          }
                          return;
                        }
                        await transport.subscribeSession(merged.id, lastSeq: c.lastSeq);
                      }),
                    )
                    .catchError((Object _) {}),
              );
            } else if ((merged.id == _activeSessionId || merged.state.isActive) && currentSubSeq == null) {
              unawaited(transport.subscribeSession(merged.id, lastSeq: localMaxSeq).catchError((Object _) {}));
            } else if (!merged.state.isActive && merged.id != _activeSessionId && currentSubSeq != null) {
              unawaited(transport.unsubscribeSession(merged.id).catchError((Object _) {}));
            }
          } else if (!merged.state.isActive && merged.id != _activeSessionId && currentSubSeq != null) {
            unawaited(transport.unsubscribeSession(merged.id).catchError((Object _) {}));
          }
        }
      case 'session.archived':
        final sid = asStr(
          p['session_id'] ?? p['sessionId'] ?? asMap(p['session'])['session_id'] ?? asMap(p['session'])['id'],
        );
        if (sid.isEmpty) return;
        await _removeLocalSession(sid);
      case 'pack.update_progress':
        final progress = WorkUpdateProgress.fromJson(p);
        final existing = _updateProgressByNode[nodeId];
        final isRestartStage = _isPreRestartStage(progress.stage);
        final livePackVer = _currentKnownLiveVersion(nodeId);

        // Never let stale/late progress events overwrite an already-completed upgrade.
        if (existing != null && existing.isSuccess && !progress.isSuccess) {
          final isNewerTarget =
              (progress.stage == 'checking' || progress.stage == 'downloading') &&
              progress.version.trim().isNotEmpty &&
              existing.version.trim().isNotEmpty &&
              compareWorkSemver(progress.version, existing.version) > 0;
          if (!isNewerTarget) {
            break;
          }
        }

        // Never let stale/late restarting/switching events contradict a live version
        // that has already reached or exceeded progress.version.
        if (isRestartStage &&
            livePackVer.isNotEmpty &&
            progress.version.trim().isNotEmpty &&
            compareWorkSemver(livePackVer, progress.version) >= 0 &&
            !_activeManualUpgrades.contains(nodeId)) {
          _remoteRestartSignaled.remove(nodeId);
          _preUpgradeVersions.remove(nodeId);
          final cleanVer = formatCleanWorkVersion(livePackVer);
          _updateProgressByNode[nodeId] = WorkUpdateProgress(
            stage: 'updated',
            progress: 1.0,
            version: livePackVer,
            message: cleanVer.isNotEmpty ? '服务器已更新至 $cleanVer' : '服务器已完成更新',
          );
          _scheduleUpdateDismiss(nodeId);
          notifyListeners();
          break;
        }

        if (isRestartStage && !_preUpgradeVersions.containsKey(nodeId) && livePackVer.isNotEmpty) {
          _preUpgradeVersions[nodeId] = livePackVer;
        }
        _updateProgressByNode[nodeId] = progress;
        if (isRestartStage) {
          _remoteRestartSignaled.add(nodeId);
          if (!_activeManualUpgrades.contains(nodeId)) {
            _watchPostRestartCompletion(nodeId, progress.version);
          }
        }
        if (progress.isSuccess) {
          _remoteRestartSignaled.remove(nodeId);
          _preUpgradeVersions.remove(nodeId);
          _scheduleUpdateDismiss(nodeId);
        } else if (!progress.isTerminal) {
          _updateDismissTimers.remove(nodeId)?.cancel();
        }
        notifyListeners();
      case 'pack.update_available':
      case 'pack.status_changed':
      case 'pack.updated':
      case 'pack.rolled_back':
        final statusSource = p['pack_status'] is Map ? asMap(p['pack_status']) : p;
        final restored = asStr(statusSource['restored_version'] ?? p['restored_version']);
        final status = restored.isNotEmpty && statusSource['current_version'] == null
            ? WorkPackStatus.fromJson({...statusSource, 'current_version': restored, 'state': 'rolled_back'})
            : WorkPackStatus.fromJson(statusSource);
        await _applyPackStatus(nodeId, status);
        if (ev.type == 'pack.status_changed' || ev.type == 'pack.updated') {
          await _maybeCompleteUpgradeFromVersion(
            nodeId,
            packStatus: status,
            forceCompleteWhenActive: ev.type == 'pack.updated',
          );
        }
      case 'sync.conflict_detected':
        final incoming = p['conflicts'] is List
            ? mapList(p['conflicts'], WorkSyncConflict.fromJson)
            : [WorkSyncConflict.fromJson(p)];
        final current = [...(_conflictsByNode[nodeId] ?? const <WorkSyncConflict>[])];
        for (final conflict in incoming) {
          if (conflict.entityId.isEmpty) continue;
          current.removeWhere((c) => c.entityId == conflict.entityId);
          current.add(conflict);
        }
        _conflictsByNode[nodeId] = current;
        notifyListeners();
    }
  }

  void _maybeNotifyCompletion(WorkSession session) {
    if (!store.value.display.notifyOnFinish) return;
    if (!session.hasUnreadCompletion) return;
    final dedupKey = '${session.id}:${session.lastCompletedSeq}';
    if (!_notifiedCompletions.add(dedupKey)) return;
    final title = session.title.trim().isEmpty ? 'MewHub Work' : session.title.trim();
    final body = session.lastPreview.trim().isNotEmpty
        ? session.lastPreview.trim()
        : (session.state == WorkSessionState.error ? 'Task failed' : 'Task completed');
    unawaited(
      Notifier.showDone(
        title,
        body,
        conversationId: 'work:${session.id}',
        accent: accentColorAt(store.value.accentIndex),
      ),
    );
  }

  void _rememberNodeModel(String nodeId, String modelRef) {
    final canonical = canonicalWorkModelRef(store.value, modelRef);
    if (canonical.isEmpty) return;
    final node = _findNode(nodeId);
    if (node == null || node.defaultModelRef == canonical) return;
    final updated = node.copyWith(defaultModelRef: canonical);
    _upsertNodeInMemory(updated);
    unawaited(db.saveWorkNode(updated).catchError((Object _) {}));
  }

  Future<void> _removeLocalSession(String sessionId) async {
    _sessionPinOverrides.remove(sessionId);
    _pendingRemoteReadSeqs.remove(sessionId);
    _controllers.remove(sessionId)?.dispose();
    await db.deleteWorkSession(sessionId);
    _sessions = _sessions.where((s) => s.id != sessionId).toList();
    if (_activeSessionId == sessionId) {
      _activeSessionId = _activeNodeId == null ? null : _preferredSessionId(_activeNodeId!);
    }
    if (!_disposed) notifyListeners();
  }

  Future<WorkSessionController> _ensureController(WorkSession session) async {
    final existing = _controllers[session.id];
    if (existing != null) {
      if (!existing.isLoaded) await existing.loadFromDb();
      return existing;
    }
    final controller = WorkSessionController(
      session: session,
      db: db,
      transportProvider: () => _transports[session.nodeId],
      modelRefNormalizer: (ref) => canonicalWorkModelRef(store.value, ref),
      onModelUsed: (ref) => _rememberNodeModel(session.nodeId, ref),
      onSessionChanged: (updated) {
        _upsertSessionInMemory(updated);
        if (_mode == AppWorkspaceMode.work &&
            _isAppInForeground &&
            _activeSessionId == updated.id &&
            updated.lastCompletedSeq > 0 &&
            updated.lastCompletedSeq > math.max(updated.lastReadSeq, _pendingRemoteReadSeqs[updated.id] ?? 0)) {
          unawaited(markSessionRead(updated.id));
        }
        notifyListeners();
      },
    );
    _controllers[session.id] = controller;
    await controller.loadFromDb();
    return controller;
  }

  ProxyConfig? _resolveProxyForNode(WorkNode node) {
    if (node.clientProxyId.isEmpty || node.clientProxyId == 'direct') return null;
    for (final proxy in store.value.proxies) {
      if (proxy.id == node.clientProxyId) return proxy;
    }
    return null;
  }

  WorkNode? _findNode(String id) {
    for (final n in _nodes) {
      if (n.id == id) return n;
    }
    return null;
  }

  WorkSession? _findSession(String id) {
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return null;
  }

  List<String> _workspacePinCandidates(String workspaceKey, WorkWorkspaceInfo? workspace) {
    final out = <String>[];
    void addCandidate(String raw) {
      final norm = _normalizeWorkspacePath(raw);
      if (norm.isNotEmpty && !out.contains(norm)) {
        out.add(norm);
      }
    }

    addCandidate(workspaceKey);
    if (workspace != null) {
      addCandidate(workspace.id);
      addCandidate(workspace.path);
    }
    return out;
  }

  String _canonicalWorkspacePinKey(String workspaceKey, WorkWorkspaceInfo? workspace) {
    if (workspace != null) {
      final id = _normalizeWorkspacePath(workspace.id);
      if (id.isNotEmpty) return id;
      final path = _normalizeWorkspacePath(workspace.path);
      if (path.isNotEmpty) return path;
    }
    return _normalizeWorkspacePath(workspaceKey);
  }

  bool _isInPinnedWorkspaceList(List<String> pinnedList, List<String> candidates) {
    if (pinnedList.isEmpty || candidates.isEmpty) return false;
    final normalizedPinned = pinnedList.map(_normalizeWorkspacePath).toSet();
    for (final c in candidates) {
      if (normalizedPinned.contains(c)) return true;
    }
    return false;
  }

  WorkWorkspaceInfo? _findActiveWorkspaceByKey(String workspaceKey) {
    final trimmed = workspaceKey.trim();
    if (trimmed.isEmpty || trimmed == '_none') return null;
    final normalized = _normalizeWorkspacePath(trimmed);
    for (final ws in _activeWorkspaces) {
      if (ws.id == trimmed || _normalizeWorkspacePath(ws.id) == normalized) {
        return ws;
      }
      if (ws.path.trim().isNotEmpty && _normalizeWorkspacePath(ws.path) == normalized) {
        return ws;
      }
    }
    return null;
  }

  WorkWorkspaceInfo _mergeWorkspacePinState(String nodeId, WorkWorkspaceInfo remote) {
    final candidates = _workspacePinCandidates(remote.id, remote);
    final overrides = _workspacePinOverrides[nodeId];
    if (overrides != null) {
      for (final c in candidates) {
        final override = overrides[c];
        if (override != null) {
          if (remote.pinned == override) {
            for (final k in candidates) {
              overrides.remove(k);
            }
            if (overrides.isEmpty) _workspacePinOverrides.remove(nodeId);
            return remote;
          }
          return remote.copyWith(pinned: override);
        }
      }
    }
    final pinnedLocal = _isInPinnedWorkspaceList(store.value.work.pinnedWorkspacesFor(nodeId), candidates);
    if (!remote.pinned && pinnedLocal) {
      return remote.copyWith(pinned: true);
    }
    return remote;
  }

  void _upsertNodeInMemory(WorkNode node) {
    final list = [..._nodes];
    final idx = list.indexWhere((n) => n.id == node.id);
    if (idx >= 0) {
      list[idx] = node;
    } else {
      list.add(node);
    }
    _nodes = list;
  }

  void _updateNodeOnlineStatus(String nodeId, {required bool online}) {
    final cur = _findNode(nodeId);
    if (cur == null || cur.online == online) return;
    _upsertNodeInMemory(cur.copyWith(online: online, lastSeenAt: online ? DateTime.now() : cur.lastSeenAt));
  }

  void _upsertSessionInMemory(WorkSession session) {
    final list = [..._sessions];
    final idx = list.indexWhere((s) => s.id == session.id);
    if (idx >= 0) {
      list[idx] = session;
    } else {
      list.insert(0, session);
    }
    list.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    _sessions = list;
  }

  Future<void> _closeTransport(String nodeId) async {
    await _eventSubs.remove(nodeId)?.cancel();
    final transport = _transports.remove(nodeId);
    if (transport != null) {
      await transport.close();
    }
  }

  static WorkTransportClient _defaultTransportFactory({
    required WorkNode node,
    required WorkNodeSecrets secrets,
    ProxyConfig? proxy,
    bool direct = false,
    Future<void> Function(String newToken)? onTokenRefreshed,
    void Function(int latencyMs)? onLatencyMeasured,
    void Function(WorkConnectionState state, String? error)? onConnectionStateChanged,
  }) => WorkTransportClient(
    node: node,
    secrets: secrets,
    proxy: proxy,
    direct: direct,
    onTokenRefreshed: onTokenRefreshed,
    onLatencyMeasured: onLatencyMeasured,
    onConnectionStateChanged: onConnectionStateChanged,
  );

  @override
  void dispose() {
    _disposed = true;
    _syncDebounceTimer?.cancel();
    for (final timer in _updateDismissTimers.values) {
      timer.cancel();
    }
    _updateDismissTimers.clear();
    _remoteRestartSignaled.clear();
    _activeManualUpgrades.clear();
    _preUpgradeVersions.clear();
    _postRestartWatchers.clear();
    store.removeListener(_onSettingsStoreChanged);
    for (final sub in _eventSubs.values) {
      unawaited(sub.cancel());
    }
    _eventSubs.clear();
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    _controllers.clear();
    for (final transport in _transports.values) {
      unawaited(transport.close());
    }
    _transports.clear();
    super.dispose();
  }
}

String _normalizeWorkspacePath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '/') return trimmed;
  final stripped = trimmed.replaceAll(RegExp(r'/+$'), '');
  return stripped.isEmpty ? '/' : stripped;
}

String _sanitizeWorkspaceSlug(String raw) {
  var s = raw.trim();
  s = s.replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f\x7f\s]+'), '-');
  s = s.replaceAll('..', '-');
  s = s.replaceAll(RegExp(r'-{2,}'), '-');
  s = s.replaceAll(RegExp(r'^[\s.\-]+|[\s.\-]+$'), '');
  return s.isEmpty ? 'project' : s;
}

String _deriveRepoSlug(String? repoUrl, String? fallbackName) {
  final raw = repoUrl?.trim() ?? '';
  if (raw.isNotEmpty) {
    final cleaned = raw.replaceAll(RegExp(r'/+$'), '');
    final slashIdx = cleaned.lastIndexOf('/');
    final colonIdx = cleaned.lastIndexOf(':');
    final cut = slashIdx >= colonIdx ? slashIdx : colonIdx;
    var segment = (cut >= 0 && cut < cleaned.length - 1) ? cleaned.substring(cut + 1) : cleaned;
    if (segment.toLowerCase().endsWith('.git')) {
      segment = segment.substring(0, segment.length - 4);
    }
    if (segment.trim().isNotEmpty) {
      return _sanitizeWorkspaceSlug(segment);
    }
  }
  return _sanitizeWorkspaceSlug(fallbackName ?? '');
}

String _legacyFallbackWorkspacePath(String baseDir, String slug) {
  final normalizedBase = _normalizeWorkspacePath(baseDir.isEmpty ? '~/projects' : baseDir);
  if (normalizedBase == '/') return '/$slug';
  return '$normalizedBase/$slug';
}

bool _isPathRequiredError(ApiException e) {
  if (e.status != 400) return false;
  return e.message.toLowerCase().contains('path is required') ||
      (e.body ?? '').toLowerCase().contains('path is required');
}
