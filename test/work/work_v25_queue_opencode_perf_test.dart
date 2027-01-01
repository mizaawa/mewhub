import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/proxy_config.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/streaming_reveal.dart';
import 'package:mewhub/ui/work/mission_plan_pill.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_server_deploy_page.dart';
import 'package:mewhub/ui/work/work_ssh_deploy_sheet.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _QueueFakeTransport extends Fake implements WorkTransportClient {
  _QueueFakeTransport({required this.node});

  @override
  final WorkNode node;
  bool connected = true;

  List<WorkQueuedMessage> remoteQueue = [];
  List<WorkEvent> remoteEvents = [];
  List<WorkWorkspaceInfo> remoteWorkspaces = [];
  Object? fetchQueueError;
  Object? enqueueError;
  Object? updateSessionError;
  Object? rpcError;
  Completer<WorkSession?>? updateSessionCompleter;
  final List<String> calls = [];
  final List<String?> enqueueApprovalPolicies = [];
  final List<WorkApprovalPolicy?> updateSessionPolicies = [];
  final List<WorkApprovalPolicy?> createdSessionPolicies = [];
  final List<({String method, Map<String, dynamic> params})> rpcCalls = [];
  final StreamController<WorkEvent> _eventsCtrl = StreamController<WorkEvent>.broadcast();

  @override
  bool get isConnected => connected;

  @override
  Stream<WorkEvent> get events => _eventsCtrl.stream;

  @override
  Future<void> connect() async {
    connected = true;
  }

  @override
  Future<void> close() async {
    connected = false;
    await _eventsCtrl.close();
  }

  @override
  Future<void> sendAck(String sessionId, int seq) async {}

  @override
  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> fetchSessionEvents(
    String sessionId, {
    int afterSeq = 0,
    int limit = 500,
  }) async {
    final matching = remoteEvents.where((e) => e.seq > afterSeq).take(limit).toList();
    final head = remoteEvents.isEmpty ? 0 : remoteEvents.map((e) => e.seq).reduce(math.max);
    return (events: matching, headSeq: head, hasMore: false);
  }

  @override
  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async {
    calls.add('fetchSessionQueue');
    if (fetchQueueError != null) throw fetchQueueError!;
    return List<WorkQueuedMessage>.from(remoteQueue);
  }

  @override
  Future<({WorkQueuedMessage item, List<WorkQueuedMessage> items})> enqueueSessionTurn(
    String sessionId, {
    required String prompt,
    List<String> images = const [],
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
    String? clientMsgId,
  }) async {
    calls.add('enqueueSessionTurn:$prompt');
    enqueueApprovalPolicies.add(approvalPolicy);
    if (enqueueError != null) throw enqueueError!;
    final item = WorkQueuedMessage(
      queueId: 'q-${remoteQueue.length + 1}',
      sessionId: sessionId,
      clientMsgId: clientMsgId ?? '',
      prompt: prompt,
      images: images,
      modelRef: modelRef ?? '',
      reasoningEffort: reasoningEffort ?? '',
      executionTier: executionTier ?? '',
      approvalPolicy: approvalPolicy ?? '',
      position: remoteQueue.length,
      createdAt: 1000 + remoteQueue.length,
      updatedAt: 1000 + remoteQueue.length,
    );
    remoteQueue = [...remoteQueue, item];
    return (item: item, items: List<WorkQueuedMessage>.from(remoteQueue));
  }

  @override
  Future<({WorkQueuedMessage? item, List<WorkQueuedMessage> items})> popQueuedTurn(
    String sessionId,
    String queueId,
  ) async {
    calls.add('popQueuedTurn:$queueId');
    final found = remoteQueue.where((m) => m.queueId == queueId).firstOrNull;
    remoteQueue = remoteQueue.where((m) => m.queueId != queueId).toList();
    return (item: found, items: List<WorkQueuedMessage>.from(remoteQueue));
  }

  @override
  Future<({WorkQueuedMessage item, List<WorkQueuedMessage> items})> editQueuedTurn(
    String sessionId,
    String queueId, {
    String? prompt,
    List<String>? images,
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
  }) async {
    calls.add('editQueuedTurn:$queueId:$prompt');
    WorkQueuedMessage? updated;
    remoteQueue = [
      for (final m in remoteQueue)
        if (m.queueId == queueId)
          updated = m.copyWith(prompt: prompt ?? m.prompt, images: images ?? m.images, updatedAt: 2000)
        else
          m,
    ];
    return (
      item: updated ?? WorkQueuedMessage(queueId: queueId, sessionId: sessionId, prompt: prompt ?? ''),
      items: List<WorkQueuedMessage>.from(remoteQueue),
    );
  }

  @override
  Future<List<WorkQueuedMessage>> deleteQueuedTurn(String sessionId, String queueId) async {
    calls.add('deleteQueuedTurn:$queueId');
    remoteQueue = remoteQueue.where((m) => m.queueId != queueId).toList();
    return List<WorkQueuedMessage>.from(remoteQueue);
  }

  @override
  Future<List<WorkQueuedMessage>> steerQueuedTurn(String sessionId, String queueId) async {
    calls.add('steerQueuedTurn:$queueId');
    remoteQueue = remoteQueue.where((m) => m.queueId != queueId).toList();
    return List<WorkQueuedMessage>.from(remoteQueue);
  }

  @override
  Future<Map<String, dynamic>> sendRpc(String method, Map<String, dynamic> params, {String? clientMsgId}) async {
    rpcCalls.add((method: method, params: params));
    if (rpcError != null) throw rpcError!;
    return const {'ok': true};
  }

  @override
  Future<WorkSession?> updateRemoteSession(
    String sessionId, {
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? workspaceId,
    String? gitBranch,
  }) async {
    calls.add('updateRemoteSession:${approvalPolicy?.wire}');
    updateSessionPolicies.add(approvalPolicy);
    if (updateSessionError != null) throw updateSessionError!;
    if (updateSessionCompleter != null) {
      return updateSessionCompleter!.future;
    }
    return WorkSession(
      id: sessionId,
      nodeId: node.id,
      workspacePath: '/srv/app',
      approvalPolicy: approvalPolicy ?? WorkApprovalPolicy.ask,
    );
  }

  @override
  Future<WorkNodeCapabilities> fetchCapabilities() async =>
      WorkNodeCapabilities(nodeId: node.id, nodeName: node.name, packVersion: '2.5.0', workspaces: remoteWorkspaces);

  @override
  Future<List<WorkWorkspaceInfo>> listWorkspaces() async => List<WorkWorkspaceInfo>.from(remoteWorkspaces);

  @override
  Future<List<WorkSession>> listRemoteSessions({String? workspaceId, bool includeArchived = false}) async => const [];

  @override
  Future<WorkSession> createRemoteSession({
    required String workspaceId,
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? engineId,
  }) async {
    createdSessionPolicies.add(approvalPolicy);
    return WorkSession(
      id: 'created-${createdSessionPolicies.length}',
      nodeId: node.id,
      workspacePath: workspaceId,
      title: title ?? '',
      modelRef: modelRef ?? '',
      approvalPolicy: approvalPolicy ?? WorkApprovalPolicy.ask,
      reasoningEffort: reasoningEffort ?? WorkReasoningEffort.high,
      executionTier: executionTier ?? WorkExecutionTier.standard,
      engineId: engineId ?? node.codingEngine.id,
    );
  }

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {}

  @override
  Future<void> unsubscribeSession(String sessionId) async {}

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus() async => const WorkVaultSyncStatus();
}

class _DrawerRunningWorkState extends WorkAppState {
  _DrawerRunningWorkState({
    required super.store,
    required super.db,
    required WorkNode node,
    required List<WorkWorkspaceInfo> workspaces,
    required List<WorkSession> sessions,
  }) : _nodes = [node],
       _workspaces = List<WorkWorkspaceInfo>.unmodifiable(workspaces),
       _sessions = List<WorkSession>.unmodifiable(sessions);

  final List<WorkNode> _nodes;
  final List<WorkWorkspaceInfo> _workspaces;
  final List<WorkSession> _sessions;

  @override
  List<WorkNode> get nodes => List.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _nodes.first.id;

  @override
  WorkNode? get activeNode => _nodes.first;

  @override
  List<WorkWorkspaceInfo> get activeWorkspaces => List.unmodifiable(_workspaces);

  @override
  List<WorkSession> get sessions => List.unmodifiable(_sessions);

  @override
  List<WorkSession> sessionsForNode(String nodeId) => _sessions.where((s) => s.nodeId == nodeId).toList();

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 12;

  @override
  WorkPackStatus? packStatusFor(String nodeId) => null;

  @override
  WorkUpdateProgress? updateProgressFor(String nodeId) => null;

  @override
  WorkVersionAssessment versionStatusFor(String nodeId) =>
      evaluateNodeVersionStatus(clientVersion: '2.5.0', serverVersion: '2.5.0', cloudVersion: '2.5.0');
}

class _V25ScriptedDeployer extends WorkSshDeployer {
  _V25ScriptedDeployer({required this.onDeploy});

  final Stream<WorkSshDeployProgress> Function(
    WorkSshDeployConfig config,
    Future<void> Function(String pairUri, String? nodeName)? onPairUriReady,
    bool Function(String nodeId)? hasExistingSecret,
  )
  onDeploy;

  @override
  Stream<WorkSshDeployProgress> deploy(
    WorkSshDeployConfig config, {
    Future<void> Function(String pairUri, String? nodeName)? onPairUriReady,
    bool Function(String nodeId)? hasExistingSecret,
  }) => onDeploy(config, onPairUriReady, hasExistingSecret);

  @override
  void cancel() {}
}

class _PairCall {
  const _PairCall({
    required this.rawUri,
    this.nameOverride,
    this.hostOverride,
    this.portOverride,
    this.trustFingerprintFromSsh = false,
    this.maxRetries = 0,
  });

  final String rawUri;
  final String? nameOverride;
  final String? hostOverride;
  final int? portOverride;
  final bool trustFingerprintFromSsh;
  final int maxRetries;
}

class _DeployRecordingWorkState extends WorkAppState {
  _DeployRecordingWorkState({required super.store, required super.db, Set<String> secretNodeIds = const {}})
    : _secretNodeIds = Set<String>.from(secretNodeIds);

  final Set<String> _secretNodeIds;
  final List<_PairCall> connectCalls = [];
  final List<_PairCall> unboundCalls = [];
  final List<WorkNode> savedNodes = [];
  Object? connectError;

  @override
  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(savedNodes);

  @override
  bool hasLocalSecretForNode(String nodeId) => _secretNodeIds.contains(nodeId);

  @override
  Future<WorkConnectResult> connectFromPairUri(
    String rawUri, {
    String? nameOverride,
    ProxyConfig? proxy,
    String? hostOverride,
    int? portOverride,
    bool trustFingerprintFromSsh = false,
    int maxRetries = 0,
  }) async {
    connectCalls.add(
      _PairCall(
        rawUri: rawUri,
        nameOverride: nameOverride,
        hostOverride: hostOverride,
        portOverride: portOverride,
        trustFingerprintFromSsh: trustFingerprintFromSsh,
        maxRetries: maxRetries,
      ),
    );
    if (connectError != null) throw connectError!;
    final p = parsePairUri(rawUri);
    final node = WorkNode(
      id: p.nodeId.isEmpty ? 'n-auto' : p.nodeId,
      name: (nameOverride?.trim().isNotEmpty ?? false) ? nameOverride!.trim() : p.nodeName,
      address: (hostOverride?.trim().isNotEmpty ?? false) ? hostOverride!.trim() : p.resolvedAddress,
      port: (portOverride != null && portOverride > 0) ? portOverride : p.resolvedPort,
      spkiPin: p.normalizedCertPin,
      agentKind: p.resolvedAgentKind,
      defaultEngineId: p.resolvedEngineId,
    );
    savedNodes.add(node);
    notifyListeners();
    return WorkConnectResult(
      requiresTofuConfirmation: false,
      observedSpkiPin: p.normalizedCertPin,
      shortFingerprint: p.shortFingerprint,
      latencyMs: 12,
      node: node,
    );
  }

  @override
  Future<WorkNode> saveUnboundNodeFromPairUri(
    String rawUri, {
    String? nameOverride,
    String? hostOverride,
    int? portOverride,
    ProxyConfig? proxy,
    WorkNodeSecrets? preboundSecrets,
    bool select = true,
  }) async {
    unboundCalls.add(
      _PairCall(rawUri: rawUri, nameOverride: nameOverride, hostOverride: hostOverride, portOverride: portOverride),
    );
    final p = parsePairUri(rawUri);
    final node = WorkNode(
      id: p.nodeId.isEmpty ? 'n-unbound' : p.nodeId,
      name: (nameOverride?.trim().isNotEmpty ?? false) ? nameOverride!.trim() : p.nodeName,
      address: (hostOverride?.trim().isNotEmpty ?? false) ? hostOverride!.trim() : p.resolvedAddress,
      port: (portOverride != null && portOverride > 0) ? portOverride : p.resolvedPort,
      spkiPin: p.normalizedCertPin,
      agentKind: p.resolvedAgentKind,
      defaultEngineId: p.resolvedEngineId,
    );
    savedNodes.add(node);
    notifyListeners();
    return node;
  }

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  WorkPackStatus? packStatusFor(String nodeId) => null;

  @override
  WorkUpdateProgress? updateProgressFor(String nodeId) => null;

  @override
  WorkVersionAssessment versionStatusFor(String nodeId) =>
      evaluateNodeVersionStatus(clientVersion: '2.5.0', serverVersion: '2.5.0', cloudVersion: '2.5.0');
}

double _relativeLuminance(Color color) {
  double linearize(double c) => c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * linearize(color.r) + 0.7152 * linearize(color.g) + 0.0722 * linearize(color.b);
}

double _contrastRatio(Color fg, Color bg) {
  final l1 = _relativeLuminance(fg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 24));
  }
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() predicate, {int maxPumps = 80}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (predicate()) return;
    await tester.pump(const Duration(milliseconds: 30));
  }
}

WorkQueuedMessage _q(String id, String prompt, {int pos = 0}) => WorkQueuedMessage(
  queueId: id,
  sessionId: 's1',
  clientMsgId: 'cm-$id',
  prompt: prompt,
  position: pos,
  createdAt: 1000 + pos,
  updatedAt: 1000 + pos,
);

String _samplePairUri({
  String nodeId = 'node-oc-1',
  String nodeName = 'Prod OpenCode',
  String address = '203.0.113.55',
  int port = 8447,
  String agentKind = 'opencode',
  String engineId = 'opencode',
}) => buildPairUri(
  WorkPairPayload(
    nodeId: nodeId,
    nodeName: nodeName,
    address: address,
    port: port,
    useTls: true,
    certPin: 'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99',
    certPinShort: 'AABBCCDD',
    accessSecret: 'test-secret-xyz',
    agentKind: agentKind,
    engineId: engineId,
  ),
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Compact MissionPlanPill', () {
    testWidgets('renders concise status labels with steps.isEmpty and hides steer/chevron', (tester) async {
      I18n.apply(AppLang.zh);
      for (final tc in [
        (state: WorkSessionState.running, label: '运行中'),
        (state: WorkSessionState.waitingApproval, label: '等待审批'),
        (state: WorkSessionState.waitingInput, label: '等待输入'),
        (state: WorkSessionState.draining, label: '排空中'),
      ]) {
        var stopped = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: MissionPlanPill(steps: const [], sessionState: tc.state, onStop: () => stopped = true),
            ),
          ),
        );
        await _pumpFrames(tester, 3);
        expect(find.text(tc.label), findsOneWidget);
        expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
        expect(find.byKey(const ValueKey('mission-plan-steer-input')), findsNothing);
        expect(find.byKey(const ValueKey('mission-plan-steer-send')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('mission-plan-stop-btn')));
        expect(stopped, isTrue);
      }

      // Error state remains visible even with empty steps, without Stop button or chevron.
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: MissionPlanPill(steps: const [], sessionState: WorkSessionState.error, onStop: () {}),
          ),
        ),
      );
      await _pumpFrames(tester, 2);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsOneWidget);
      expect(find.text('异常'), findsOneWidget);
      expect(find.byKey(const ValueKey('mission-plan-stop-btn')), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-steer-input')), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-steer-send')), findsNothing);

      // Idle state with empty steps collapses cleanly to SizedBox.shrink().
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: MissionPlanPill(steps: [], sessionState: WorkSessionState.idle),
          ),
        ),
      );
      await _pumpFrames(tester, 2);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsNothing);
    });

    testWidgets('shows concise status + inline completed/total badge without folding sheet, and hides when idle', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      const steps = [
        WorkPlanStep(id: '1', title: 'Read files', status: WorkPlanStepStatus.completed),
        WorkPlanStep(id: '2', title: 'Patch reducer', status: WorkPlanStepStatus.inProgress),
        WorkPlanStep(id: '3', title: 'Run tests', status: WorkPlanStepStatus.pending),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: MissionPlanPill(steps: steps, sessionState: WorkSessionState.running),
          ),
        ),
      );
      await _pumpFrames(tester, 3);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsOneWidget);
      expect(find.text('运行中'), findsOneWidget);
      expect(find.text('1/3'), findsOneWidget);
      expect(find.text('Patch reducer'), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-sheet')), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-steer-input')), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-steer-send')), findsNothing);

      // Even when steps is non-empty, idle/completed sessions hide the floating pill completely.
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: MissionPlanPill(steps: steps, sessionState: WorkSessionState.idle),
          ),
        ),
      );
      await _pumpFrames(tester, 2);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsNothing);
    });
  });

  group('WorkComposer redesign & Floating Cloud Queue UI', () {
    testWidgets('removes steer/kill buttons in idle & running states and routes running submit to onSend', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      final sent = <String>[];
      final steered = <String>[];
      var killed = false;

      for (final running in [false, true]) {
        sent.clear();
        steered.clear();
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: WorkComposer(
                  isRunning: running,
                  isOnline: true,
                  modelLabel: 'gpt-5',
                  onSend: (text) async => sent.add(text),
                  onSteer: (text) async => steered.add(text),
                  onKillSwitch: () => killed = true,
                  onPickModel: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpFrames(tester, 4);
        expect(find.byKey(const ValueKey('work-composer-steer')), findsNothing);
        expect(find.byKey(const ValueKey('work-composer-kill')), findsNothing);
        expect(find.byKey(const ValueKey('work-composer-send')), findsOneWidget);

        await tester.enterText(find.byKey(const ValueKey('work-composer-input')), 'Follow-up $running');
        await _pumpFrames(tester, 2);
        await tester.tap(find.byKey(const ValueKey('work-composer-send')));
        await _pumpFrames(tester, 3);
        expect(sent, ['Follow-up $running']);
        expect(steered, isEmpty);
        expect(killed, isFalse);
      }
    });

    testWidgets('WorkCloudQueueBar handles empty, 1 item icon-only actions, and edit restore', (tester) async {
      I18n.apply(AppLang.zh);
      final composerKey = GlobalKey<WorkComposerState>();
      String? steeredId;
      String? deletedId;
      WorkQueuedMessage? editedItem;

      Widget buildHost(List<WorkQueuedMessage> queue) => MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: WorkComposer(
              key: composerKey,
              isRunning: true,
              isOnline: true,
              modelLabel: 'gpt-5',
              cloudQueue: queue,
              onSend: (_) async {},
              onPickModel: () {},
              onSteerQueued: (id) async => steeredId = id,
              onEditQueued: (item) async {
                editedItem = item;
                composerKey.currentState?.setText(item.prompt);
              },
              onDeleteQueued: (id) async => deletedId = id,
            ),
          ),
        ),
      );

      // Empty queue hides bar.
      await tester.pumpWidget(buildHost(const []));
      await _pumpFrames(tester, 3);
      expect(find.byKey(const ValueKey('work-cloud-queue-bar')), findsNothing);

      // 1 item shows bar with 3 icon-only buttons and no Text labels inside them.
      final single = _q('q1', 'Refactor queue popover', pos: 0);
      await tester.pumpWidget(buildHost([single]));
      await _pumpFrames(tester, 4);
      expect(find.byKey(const ValueKey('work-cloud-queue-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-cloud-queue-toggle')), findsNothing);
      expect(find.text('Refactor queue popover'), findsOneWidget);

      for (final btnKey in [
        const ValueKey('work-queue-steer-q1'),
        const ValueKey('work-queue-edit-q1'),
        const ValueKey('work-queue-delete-q1'),
      ]) {
        final btn = find.byKey(btnKey);
        expect(btn, findsOneWidget);
        expect(find.descendant(of: btn, matching: find.byType(Text)), findsNothing);
        expect(find.descendant(of: btn, matching: find.byType(Icon)), findsOneWidget);
      }

      await tester.tap(find.byKey(const ValueKey('work-queue-steer-q1')));
      await _pumpFrames(tester, 2);
      expect(steeredId, 'q1');

      await tester.tap(find.byKey(const ValueKey('work-queue-edit-q1')));
      await _pumpFrames(tester, 2);
      expect(editedItem?.queueId, 'q1');
      final input = tester.widget<TextField>(find.byKey(const ValueKey('work-composer-input')));
      expect(input.controller!.text, 'Refactor queue popover');

      await tester.tap(find.byKey(const ValueKey('work-queue-delete-q1')));
      await _pumpFrames(tester, 2);
      expect(deletedId, 'q1');
    });

    testWidgets('3-item cloud queue expands in FIFO order without duplicate keys, auto-collapses, and closes on /', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final items = [
        _q('a1', 'First queued', pos: 0),
        _q('a2', 'Second queued', pos: 1),
        _q('a3', 'Third queued', pos: 2),
      ];

      Widget buildHost(List<WorkQueuedMessage> queue) => MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: WorkComposer(
              isRunning: true,
              isOnline: true,
              modelLabel: 'gpt-5',
              cloudQueue: queue,
              onSend: (_) async {},
              onPickModel: () {},
              onSteerQueued: (_) async {},
              onEditQueued: (_) async {},
              onDeleteQueued: (_) async {},
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildHost(items));
      await _pumpFrames(tester, 5);
      expect(find.byKey(const ValueKey('work-cloud-queue-bar')), findsOneWidget);
      expect(find.text('#1'), findsOneWidget);
      expect(find.text('First queued'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);
      expect(find.byKey(const ValueKey('work-cloud-queue-expanded')), findsNothing);

      // Expand floating popover.
      await tester.tap(find.byKey(const ValueKey('work-cloud-queue-toggle')));
      await _pumpFrames(tester, 5);
      final expanded = find.byKey(const ValueKey('work-cloud-queue-expanded'));
      expect(expanded, findsOneWidget);

      // Zero duplicate widget keys across all items while expanded.
      for (final id in ['a1', 'a2', 'a3']) {
        expect(find.byKey(ValueKey('work-queue-steer-$id')), findsOneWidget);
        expect(find.byKey(ValueKey('work-queue-edit-$id')), findsOneWidget);
        expect(find.byKey(ValueKey('work-queue-delete-$id')), findsOneWidget);
      }

      // FIFO vertical order.
      final y1 = tester.getTopLeft(find.text('First queued')).dy;
      final y2 = tester.getTopLeft(find.text('Second queued')).dy;
      final y3 = tester.getTopLeft(find.text('Third queued')).dy;
      expect(y1, lessThan(y2));
      expect(y2, lessThan(y3));

      // Opening slash palette closes expanded popover.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/');
      await _pumpFrames(tester, 5);
      expect(find.byKey(const ValueKey('work-cloud-queue-expanded')), findsNothing);

      // Clear slash text, re-expand, then shrink to <= 1 item -> auto-collapses.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '');
      await _pumpFrames(tester, 4);
      await tester.tap(find.byKey(const ValueKey('work-cloud-queue-toggle')));
      await _pumpFrames(tester, 4);
      expect(find.byKey(const ValueKey('work-cloud-queue-expanded')), findsOneWidget);

      await tester.pumpWidget(buildHost([items.first]));
      await _pumpFrames(tester, 4);
      expect(find.byKey(const ValueKey('work-cloud-queue-expanded')), findsNothing);
      expect(find.byKey(const ValueKey('work-cloud-queue-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('WorkSessionController Cloud Queue', () {
    late Directory root;
    late AppDatabase db;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('mewhub_v25_queue_');
      db = await AppDatabase.open(p.join(root.path, 'mewhub.db'));
    });

    tearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });

    WorkSessionController makeController(
      _QueueFakeTransport transport, {
      WorkSessionState state = WorkSessionState.running,
    }) {
      final session = WorkSession(
        id: 's1',
        nodeId: transport.node.id,
        workspacePath: '/srv/app',
        state: state,
        modelRef: 'gpt-5',
      );
      return WorkSessionController(session: session, db: db, transportProvider: () => transport);
    }

    test('hydrateFromRemote loads queue and falls back safely on 404', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _QueueFakeTransport(node: node)..remoteQueue = [_q('q1', 'Hydrated task', pos: 0)];
      final ctrl = makeController(transport);
      addTearDown(ctrl.dispose);

      await ctrl.hydrateFromRemote();
      expect(ctrl.cloudQueue.map((e) => e.queueId), ['q1']);
      expect(ctrl.session.queuedCount, 1);

      // 404 fallback on older daemon does not throw or overwrite lastError.
      transport.fetchQueueError = ApiException('Not Found', status: 404);
      await ctrl.hydrateFromRemote();
      expect(ctrl.lastError, isNull);
      expect(ctrl.cloudQueue.map((e) => e.queueId), ['q1']);
    });

    test('handles session.snapshot_reset queued_messages and live queue.updated events', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _QueueFakeTransport(node: node);
      final ctrl = makeController(transport);
      addTearDown(ctrl.dispose);

      await ctrl.applyIncomingEvent(
        WorkEvent(
          eventId: 'ev-reset',
          sessionId: 's1',
          seq: 5,
          tsMs: 1005,
          type: 'session.snapshot_reset',
          payload: {
            'state': 'running',
            'queued_messages': [_q('sr1', 'Snapshot item', pos: 0).toJson()],
          },
        ),
      );
      expect(ctrl.cloudQueue.map((e) => e.prompt), ['Snapshot item']);
      expect(ctrl.session.queuedCount, 1);

      // Ephemeral queue.updated (seq <= 0) updates immediately.
      await ctrl.applyIncomingEvent(
        WorkEvent(
          eventId: 'ev-q-live',
          sessionId: 's1',
          seq: 0,
          tsMs: 1006,
          type: 'queue.updated',
          payload: {
            'items': [_q('l1', 'Live 1', pos: 0).toJson(), _q('l2', 'Live 2', pos: 1).toJson()],
          },
        ),
      );
      expect(ctrl.cloudQueue.map((e) => e.queueId), ['l1', 'l2']);
      expect(ctrl.session.queuedCount, 2);
    });

    test('enqueueTurn routes running->cloud, offline->outbox, HTTP 409->lastError without outbox', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _QueueFakeTransport(node: node);
      final ctrl = makeController(transport, state: WorkSessionState.running);
      addTearDown(ctrl.dispose);

      // Running + online -> sendTurn routes to cloud queue.
      await ctrl.applyIncomingEvent(
        const WorkEvent(eventId: 'e1', sessionId: 's1', seq: 1, tsMs: 1001, type: 'turn.started'),
      );
      await ctrl.sendTurn('Queued via sendTurn');
      expect(ctrl.cloudQueue.length, 1);
      expect(ctrl.cloudQueue.first.prompt, 'Queued via sendTurn');
      expect(transport.rpcCalls, isEmpty);

      // HTTP 409 app error -> records lastError, does NOT write to offline outbox.
      transport.enqueueError = ApiException('Queue full (409)', status: 409);
      final rejected = await ctrl.enqueueTurn('Should reject');
      expect(rejected, isNull);
      expect(ctrl.lastError, contains('Queue full'));
      expect(await db.listWorkOutbox(sessionId: 's1'), isEmpty);

      // Offline -> writes to local work_outbox.
      transport.enqueueError = null;
      transport.connected = false;
      final offlineRes = await ctrl.enqueueTurn('Queued offline');
      expect(offlineRes, isNull);
      final outbox = await db.listWorkOutbox(sessionId: 's1');
      expect(outbox.length, 1);
      expect(outbox.first.payload['prompt'], 'Queued offline');
    });

    test('popQueuedMessage, editQueuedMessage, deleteQueuedMessage, and steerQueuedMessage mutate queue', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _QueueFakeTransport(node: node)
        ..remoteQueue = [_q('m1', 'Item 1', pos: 0), _q('m2', 'Item 2', pos: 1), _q('m3', 'Item 3', pos: 2)];
      final ctrl = makeController(transport);
      addTearDown(ctrl.dispose);

      await ctrl.hydrateFromRemote();
      await ctrl.editQueuedMessage('m1', prompt: 'Item 1 edited');
      expect(ctrl.cloudQueue.first.prompt, 'Item 1 edited');

      final popped = await ctrl.popQueuedMessage('m2');
      expect(popped?.queueId, 'm2');
      expect(ctrl.cloudQueue.map((e) => e.queueId), ['m1', 'm3']);

      await ctrl.steerQueuedMessage('m1');
      expect(ctrl.cloudQueue.map((e) => e.queueId), ['m3']);

      await ctrl.deleteQueuedMessage('m3');
      expect(ctrl.cloudQueue, isEmpty);
      expect(ctrl.session.queuedCount, 0);
      expect(
        transport.calls,
        containsAll([
          'editQueuedTurn:m1:Item 1 edited',
          'popQueuedTurn:m2',
          'steerQueuedTurn:m1',
          'deleteQueuedTurn:m3',
        ]),
      );
    });
  });

  group('Deploy Center redesign & SSH auto-write / one-click write', () {
    late Directory root;
    late SettingsStore store;
    late AppDatabase db;
    late AppState app;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('mewhub_v25_deploy_');
      AppPaths.support = root;
      AppPaths.cache = root;
      await AppPaths.files.create(recursive: true);
      FlutterSecureStorage.setMockInitialValues({});
      store = await SettingsStore.load();
      store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
      await store.flush();
      I18n.apply(AppLang.zh);
      db = await AppDatabase.open(p.join(root.path, 'mewhub.db'));
      app = AppState(store: store, db: db);
      await app.init();
    });

    tearDown(() async {
      app.dispose();
      store.dispose();
      await store.flush();
      await db.close();
      await root.delete(recursive: true);
    });

    Widget wrap(Widget home, WorkAppState work, {bool dark = false}) => MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsStore>.value(value: store),
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<WorkAppState>.value(value: work),
        ChangeNotifierProvider(create: (_) => TtsService()),
      ],
      child: MaterialApp(
        theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
        builder: (context, child) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: child!),
        home: home,
      ),
    );

    testWidgets('compact 3-agent selector renders at 360x780 without overflow and details toggle works', (
      tester,
    ) async {
      final work = _DeployRecordingWorkState(store: store, db: db);
      addTearDown(work.dispose);

      for (final dark in [false, true]) {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(wrap(WorkServerDeployPage(key: ValueKey('deploy-$dark')), work, dark: dark));
        await _pumpFrames(tester, 5);

        expect(find.byKey(const ValueKey('deploy-agent-codex-card')), findsOneWidget);
        expect(find.byKey(const ValueKey('deploy-agent-claude-card')), findsOneWidget);
        expect(find.byKey(const ValueKey('deploy-agent-opencode-card')), findsOneWidget);
        // Details collapsed by default.
        expect(find.text('/opt/mewhub'), findsNothing);

        // Expand details -> visible, then collapse again.
        await tester.tap(find.byKey(const ValueKey('deploy-agent-details-toggle')));
        await _pumpFrames(tester, 4);
        expect(find.text('/opt/mewhub'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('deploy-agent-opencode-card')));
        await _pumpFrames(tester, 3);
        expect(find.textContaining('/opt/mewhub-opencode'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('deploy-agent-details-toggle')));
        await _pumpFrames(tester, 4);
        expect(find.textContaining('/opt/mewhub-opencode'), findsNothing);
        expect(tester.takeException(), isNull, reason: 'Overflow in dark=$dark at 360x780');
      }
      tester.view.reset();
    });

    testWidgets('auto-write ON passes hasExistingSecret, overrides host/port, and falls back to saveUnbound', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      bool? secretCheckKnown;
      bool? secretCheckUnknown;
      final pairUri = _samplePairUri(address: '10.0.0.1', port: 8447);

      // First run: connectFromPairUri succeeds.
      final workOk = _DeployRecordingWorkState(store: store, db: db, secretNodeIds: {'existing-node'});
      addTearDown(workOk.dispose);

      await tester.pumpWidget(
        wrap(
          WorkServerDeployPage(
            args: const WorkServerDeployArgs(initialAgent: WorkDeployAgent.opencode),
            deployerFactory: () => _V25ScriptedDeployer(
              onDeploy: (config, onPairUriReady, hasExistingSecret) async* {
                secretCheckKnown = hasExistingSecret?.call('existing-node');
                secretCheckUnknown = hasExistingSecret?.call('other-node');
                await onPairUriReady?.call(pairUri, 'My OpenCode');
                yield WorkSshDeployProgress(
                  stage: WorkSshDeployStage.completed,
                  progress: 1.0,
                  statusText: 'Done',
                  extractedPairUri: pairUri,
                );
              },
            ),
          ),
          workOk,
        ),
      );
      await _pumpFrames(tester, 5);
      // Toggle defaults ON.
      expect(tester.widget<SwitchListTile>(find.byKey(const ValueKey('deploy-auto-write-node-toggle'))).value, isTrue);

      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-host-field')), '203.0.113.55');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-password-field')), 'pw');
      final startBtn = find.byKey(const ValueKey('deploy-ssh-start-btn'));
      await tester.scrollUntilVisible(startBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.tap(startBtn);
      await _pumpUntil(tester, () => find.byKey(const ValueKey('deploy-success-card')).evaluate().isNotEmpty);

      expect(secretCheckKnown, isTrue);
      expect(secretCheckUnknown, isFalse);
      expect(workOk.connectCalls.length, 1);
      expect(workOk.connectCalls.first.hostOverride, '203.0.113.55');
      expect(workOk.connectCalls.first.portOverride, 8447);
      expect(workOk.connectCalls.first.trustFingerprintFromSsh, isTrue);
      expect(workOk.connectCalls.first.maxRetries, 4);
      expect(workOk.unboundCalls, isEmpty);
      expect(find.byKey(const ValueKey('deploy-written-badge')), findsOneWidget);
      // Continuation buttons exist for BOTH remaining agents (codex & claude).
      expect(find.byKey(const ValueKey('deploy-continue-other-agent-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('deploy-continue-agent-claude-btn')), findsOneWidget);

      // Second run: direct HTTPS fails -> falls back to saveUnboundNodeFromPairUri.
      final workFallback = _DeployRecordingWorkState(store: store, db: db)
        ..connectError = const SocketException('Connection refused');
      addTearDown(workFallback.dispose);

      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpFrames(tester, 3);
      await tester.pumpWidget(
        wrap(
          WorkServerDeployPage(
            args: const WorkServerDeployArgs(initialAgent: WorkDeployAgent.opencode),
            deployerFactory: () => _V25ScriptedDeployer(
              onDeploy: (config, onPairUriReady, hasExistingSecret) async* {
                await onPairUriReady?.call(pairUri, 'Fallback Node');
                yield WorkSshDeployProgress(
                  stage: WorkSshDeployStage.completed,
                  progress: 1.0,
                  statusText: 'Done',
                  extractedPairUri: pairUri,
                );
              },
            ),
          ),
          workFallback,
        ),
      );
      await _pumpFrames(tester, 5);
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-host-field')), '203.0.113.66');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-password-field')), 'pw');
      await tester.scrollUntilVisible(startBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.tap(startBtn);
      await _pumpUntil(tester, () => find.byKey(const ValueKey('deploy-success-card')).evaluate().isNotEmpty);

      expect(workFallback.connectCalls.length, 1);
      expect(workFallback.unboundCalls.length, 1);
      expect(workFallback.unboundCalls.first.hostOverride, '203.0.113.66');
      expect(workFallback.unboundCalls.first.portOverride, 8447);
      expect(tester.takeException(), isNull);
    });

    testWidgets('auto-write OFF shows WorkOneClickWriteNodeCard and tapping flips to deploy-written-badge', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final work = _DeployRecordingWorkState(store: store, db: db);
      addTearDown(work.dispose);
      final pairUri = _samplePairUri(nodeName: 'Manual Save OpenCode', address: '203.0.113.77', port: 8447);

      await tester.pumpWidget(
        wrap(
          WorkServerDeployPage(
            args: const WorkServerDeployArgs(initialAgent: WorkDeployAgent.opencode),
            deployerFactory: () => _V25ScriptedDeployer(
              onDeploy: (config, onPairUriReady, hasExistingSecret) async* {
                // Intentionally emit extractedPairUri on terminal event without calling onPairUriReady
                // to also cover the unresolved extractedPairUri path.
                yield WorkSshDeployProgress(
                  stage: WorkSshDeployStage.completed,
                  progress: 1.0,
                  statusText: 'Done',
                  extractedPairUri: pairUri,
                );
              },
            ),
          ),
          work,
        ),
      );
      await _pumpFrames(tester, 5);
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-host-field')), '203.0.113.77');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-password-field')), 'pw');

      final toggle = find.byKey(const ValueKey('deploy-auto-write-node-toggle'));
      await tester.scrollUntilVisible(toggle, 300, scrollable: find.byType(Scrollable).first);
      await tester.tap(toggle);
      await _pumpFrames(tester, 3);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);

      final startBtn = find.byKey(const ValueKey('deploy-ssh-start-btn'));
      await tester.scrollUntilVisible(startBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.tap(startBtn);
      await _pumpUntil(
        tester,
        () => find.byKey(const ValueKey('deploy-one-click-write-node-btn')).evaluate().isNotEmpty,
      );

      expect(work.connectCalls, isEmpty);
      expect(find.byType(WorkOneClickWriteNodeCard), findsOneWidget);
      expect(find.text('Manual Save OpenCode'), findsOneWidget);
      expect(find.text('OpenCode'), findsWidgets);
      expect(find.text('203.0.113.77:8447'), findsOneWidget);
      expect(find.textContaining('AABBCCDD'), findsOneWidget);
      expect(find.byKey(const ValueKey('deploy-written-badge')), findsNothing);

      // Tap one-click write -> connects and displays deploy-written-badge.
      final writeBtn = find.byKey(const ValueKey('deploy-one-click-write-node-btn'));
      await tester.ensureVisible(writeBtn);
      await _pumpFrames(tester, 3);
      await tester.tap(writeBtn);
      await _pumpUntil(tester, () => find.byKey(const ValueKey('deploy-written-badge')).evaluate().isNotEmpty);
      expect(work.connectCalls.length, 1);
      expect(find.byKey(const ValueKey('deploy-written-badge')), findsOneWidget);
      expect(find.byKey(const ValueKey('deploy-continue-other-agent-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('deploy-continue-agent-claude-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('OpenCode parity & WCAG AA contrast', () {
    test('WorkCodingEngine, WorkDeployAgent, WorkPairPayload, slash commands, and version isolation', () {
      expect(WorkCodingEngine.openCode.id, 'opencode');
      expect(WorkCodingEngine.resolve('open-code').id, 'opencode');
      expect(WorkCodingEngine.resolve('opencode-ai').id, 'opencode');

      expect(WorkDeployAgent.opencode.defaultPort, 8447);
      expect(WorkDeployAgent.opencode.safePort, 8448);
      expect(WorkDeployAgent.opencode.defaultHomeRoot, '/opt/mewhub-opencode');
      expect(WorkDeployAgent.fromPort(8447), WorkDeployAgent.opencode);
      expect(WorkDeployAgent.fromPort(8448), WorkDeployAgent.opencode);

      final parsedByPort = parsePairUri(
        buildPairUri(const WorkPairPayload(nodeName: 'PortOC', address: '1.2.3.4', port: 8447)),
      );
      expect(parsedByPort.resolvedEngineId, 'opencode');
      expect(parsedByPort.resolvedAgentKind, 'opencode');

      final parsedBySafePort = parsePairUri(
        buildPairUri(const WorkPairPayload(nodeName: 'SafeOC', address: '1.2.3.4', port: 8448)),
      );
      expect(parsedBySafePort.resolvedEngineId, 'opencode');
      expect(parsedBySafePort.resolvedAgentKind, 'opencode');

      // Slash registry: no /ps, /init references AGENTS.md.
      expect(kWorkOpenCodeSlashCommands.any((c) => c.name == 'ps'), isFalse);
      final initCmd = kWorkOpenCodeSlashCommands.firstWhere((c) => c.name == 'init');
      expect(initCmd.titleEn, contains('AGENTS.md'));
      expect(initCmd.descriptionZh, contains('AGENTS.md'));

      // Version getters never fall back to codexVersion for OpenCode.
      final node = WorkNode(
        name: 'oc',
        address: '1.2.3.4',
        port: 8447,
        agentKind: 'opencode',
        defaultEngineId: 'opencode',
        codexVersion: '9.9.9',
        opencodeVersion: '',
      );
      expect(node.opencodeVersion, isEmpty);
      expect(node.activeAgentCliVersion, isEmpty);

      const pack = WorkPackStatus(agentKind: 'opencode', codexVersion: '9.9.9', opencodeVersion: '');
      expect(pack.effectiveAgentCliVersion, isEmpty);

      const caps = WorkNodeCapabilities(
        agentKind: 'opencode',
        defaultEngineId: 'opencode',
        codexVersion: '9.9.9',
        opencodeVersion: '',
      );
      expect(caps.effectiveAgentCliVersion, isEmpty);
    });

    testWidgets('/ps guard applies to both claude-code and opencode, not codex-appserver', (tester) async {
      I18n.apply(AppLang.zh);
      for (final tc in [
        (engine: 'claude-code', expectsHint: true),
        (engine: 'opencode', expectsHint: true),
        (engine: 'codex-appserver', expectsHint: false),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: WorkComposer(
                  isRunning: false,
                  isOnline: true,
                  engineId: tc.engine,
                  modelLabel: 'm',
                  onSend: (_) async {},
                  onPickModel: () {},
                ),
              ),
            ),
          ),
        );
        await _pumpFrames(tester, 4);
        await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/ps');
        await _pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey('work-slash-codex-only-hint')),
          tc.expectsHint ? findsOneWidget : findsNothing,
          reason: 'engine=${tc.engine}',
        );
      }
    });

    testWidgets('all 3 agent brand colors meet WCAG AA >= 4.5:1 on light and dark surfaces', (tester) async {
      const lightSurfaces = [Color(0xFFFFFDF9), Color(0xFFFBF7F1), Color(0xFFF4EEE5)];
      const darkSurfaces = [Color(0xFF16130F), Color(0xFF211D18), Color(0xFF2A241E)];

      for (final dark in [false, true]) {
        final surfaces = dark ? darkSurfaces : lightSurfaces;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('wcag-$dark'),
            themeAnimationDuration: Duration.zero,
            theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
            home: Builder(
              builder: (ctx) {
                for (final agent in WorkDeployAgent.values) {
                  final color = workDeployAgentColor(ctx, agent);
                  for (final bg in surfaces) {
                    final ratio = _contrastRatio(color, bg);
                    expect(
                      ratio,
                      greaterThanOrEqualTo(4.5),
                      reason:
                          'WCAG AA contrast failed for ${agent.wire} (${color.toARGB32().toRadixString(16)}) '
                          'on ${bg.toARGB32().toRadixString(16)} (dark=$dark): ${ratio.toStringAsFixed(2)}:1',
                    );
                  }
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }
    });
  });

  group('Performance regressions', () {
    test('WorkEventReducerAccumulator matches full reduce across deltas, tools, queue.updated, and snapshot_reset', () {
      final baseEvents = <WorkEvent>[
        const WorkEvent(
          eventId: 'e1',
          sessionId: 's1',
          seq: 1,
          tsMs: 1001,
          type: 'turn.started',
          turnId: 't1',
          payload: {'prompt': 'Run check'},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 's1',
          seq: 2,
          tsMs: 1002,
          type: 'reasoning.delta',
          turnId: 't1',
          itemId: 'r1',
          payload: {'delta': 'Thinking '},
        ),
        const WorkEvent(
          eventId: 'e3',
          sessionId: 's1',
          seq: 3,
          tsMs: 1003,
          type: 'reasoning.delta',
          turnId: 't1',
          itemId: 'r1',
          payload: {'delta': 'hard.'},
        ),
        const WorkEvent(
          eventId: 'e4',
          sessionId: 's1',
          seq: 4,
          tsMs: 1004,
          type: 'tool.started',
          turnId: 't1',
          payload: {'call_id': 'c1', 'kind': 'shell', 'title': 'ls -la'},
        ),
        const WorkEvent(
          eventId: 'e5',
          sessionId: 's1',
          seq: 5,
          tsMs: 1005,
          type: 'tool.output_delta',
          turnId: 't1',
          payload: {'call_id': 'c1', 'delta': 'file1\n'},
        ),
        const WorkEvent(
          eventId: 'e6',
          sessionId: 's1',
          seq: 6,
          tsMs: 1006,
          type: 'tool.completed',
          turnId: 't1',
          payload: {'call_id': 'c1', 'exit_code': 0},
        ),
        const WorkEvent(
          eventId: 'e7',
          sessionId: 's1',
          seq: 7,
          tsMs: 1007,
          type: 'message.delta',
          turnId: 't1',
          itemId: 'm1',
          payload: {'delta': 'Done '},
        ),
        WorkEvent(
          eventId: 'e8',
          sessionId: 's1',
          seq: 8,
          tsMs: 1008,
          type: 'queue.updated',
          payload: {
            'items': [_q('qi', 'Next').toJson()],
          },
        ),
        const WorkEvent(
          eventId: 'e9',
          sessionId: 's1',
          seq: 9,
          tsMs: 1009,
          type: 'message.delta',
          turnId: 't1',
          itemId: 'm1',
          payload: {'delta': 'now.'},
        ),
      ];

      final acc = WorkEventReducerAccumulator();
      expect(acc.tryApplyIncremental(baseEvents), isTrue);
      final incState = acc.build();
      final fullState = WorkEventReducer.reduce(baseEvents);

      expect(incState.lastSeq, fullState.lastSeq);
      expect(incState.sessionState, fullState.sessionState);
      expect(incState.entries.length, fullState.entries.length);
      for (var i = 0; i < fullState.entries.length; i++) {
        expect(incState.entries[i].runtimeType, fullState.entries[i].runtimeType);
        expect(incState.entries[i].id, fullState.entries[i].id);
        expect(incState.entries[i].seq, fullState.entries[i].seq);
      }
      final incMsg = incState.entries.whereType<AssistantMessageEntry>().single;
      final fullMsg = fullState.entries.whereType<AssistantMessageEntry>().single;
      expect(incMsg.text, fullMsg.text);

      // Out-of-order seq must return false without mutating.
      expect(
        acc.tryApplyIncremental([
          const WorkEvent(
            eventId: 'e-dup',
            sessionId: 's1',
            seq: 9,
            tsMs: 1010,
            type: 'message.delta',
            turnId: 't1',
            itemId: 'm1',
            payload: {'delta': 'BAD'},
          ),
        ]),
        isFalse,
      );
      expect(acc.build().entries.whereType<AssistantMessageEntry>().single.text, 'Done now.');

      // session.snapshot_reset must return false and resetAndReduce matches full reduce.
      const resetEvent = WorkEvent(
        eventId: 'e10',
        sessionId: 's1',
        seq: 10,
        tsMs: 1011,
        type: 'session.snapshot_reset',
        payload: {'state': 'idle'},
      );
      expect(acc.tryApplyIncremental([resetEvent]), isFalse);
      final allWithReset = [...baseEvents, resetEvent];
      acc.resetAndReduce(allWithReset);
      final postResetInc = acc.build();
      final postResetFull = WorkEventReducer.reduce(allWithReset);
      expect(postResetInc.lastSeq, postResetFull.lastSeq);
      expect(postResetInc.sessionState, postResetFull.sessionState);
      expect(postResetInc.entries.length, postResetFull.entries.length);
    });

    testWidgets('StreamingReveal keeps settled prefix stable across incremental streaming appends', (tester) async {
      final p1 = List.filled(20, 'Paragraph one alpha beta.').join(' ');
      final p2 = List.filled(10, 'Second block gamma delta.').join(' ');
      final initial = '$p1\n\n$p2';

      Widget host(String text, {required bool streaming}) => MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: SingleChildScrollView(
            child: StreamingReveal(text: text, streaming: streaming),
          ),
        ),
      );

      await tester.pumpWidget(host(initial, streaming: true));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }

      Finder settledFinder() => find.byWidgetPredicate(
        (w) =>
            w is RepaintBoundary &&
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('settled-'),
      );

      expect(settledFinder(), findsOneWidget);
      final firstSettledKey = (tester.widget<RepaintBoundary>(settledFinder()).key! as ValueKey<String>).value;
      final firstSettledLen = int.parse(firstSettledKey.replaceFirst('settled-', ''));
      expect(firstSettledLen, greaterThan(0));

      // Incremental append without paragraph break: settled prefix must NOT reset or shift backwards.
      final appended = '$initial extra streaming words arriving now';
      await tester.pumpWidget(host(appended, streaming: true));
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 30));

      expect(find.byKey(ValueKey(firstSettledKey)), findsOneWidget);

      // Append a new paragraph break and advance: settled boundary moves monotonically forward.
      final p3 = List.filled(8, 'Third paragraph settled tail.').join(' ');
      final extended = '$appended\n\n$p3';
      await tester.pumpWidget(host(extended, streaming: true));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(settledFinder(), findsOneWidget);
      final nextSettledKey = (tester.widget<RepaintBoundary>(settledFinder()).key! as ValueKey<String>).value;
      final nextSettledLen = int.parse(nextSettledKey.replaceFirst('settled-', ''));
      expect(nextSettledLen, greaterThanOrEqualTo(firstSettledLen));

      // Streaming finishes -> merges cleanly without settled split.
      await tester.pumpWidget(host(extended, streaming: false));
      await tester.pump(const Duration(milliseconds: 30));
      expect(settledFinder(), findsNothing);
    });
  });

  group('Phase 0 approval policy & sidebar regressions', () {
    late Directory root;
    late SettingsStore store;
    late AppDatabase db;
    late AppState app;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('mewhub_v25_phase0_');
      AppPaths.support = root;
      AppPaths.cache = root;
      await AppPaths.files.create(recursive: true);
      FlutterSecureStorage.setMockInitialValues({});
      store = await SettingsStore.load();
      store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
      await store.flush();
      I18n.apply(AppLang.zh);
      db = await AppDatabase.open(p.join(root.path, 'mewhub.db'));
      app = AppState(store: store, db: db);
      await app.init();
    });

    tearDown(() async {
      app.dispose();
      store.dispose();
      await store.flush();
      await db.close();
      await root.delete(recursive: true);
    });

    testWidgets('WorkDrawerPanel removes standalone running card while preserving folder and row running pills', (
      tester,
    ) async {
      final node = WorkNode(id: 'n1', name: 'Node 1', address: '127.0.0.1', port: 8443);
      final ws = const WorkWorkspaceInfo(id: 'ws-main', name: 'Main Project', path: '/srv/main');
      final runningSession = WorkSession(
        id: 's-run',
        nodeId: 'n1',
        workspacePath: 'ws-main',
        workspaceName: 'Main Project',
        title: 'Active Build',
        state: WorkSessionState.running,
      );
      final work = _DrawerRunningWorkState(
        store: store,
        db: db,
        node: node,
        workspaces: [ws],
        sessions: [runningSession],
      );
      addTearDown(work.dispose);

      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsStore>.value(value: store),
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider<WorkAppState>.value(value: work),
            ChangeNotifierProvider(create: (_) => TtsService()),
          ],
          child: MaterialApp(
            theme: MewTheme.light(0),
            builder: (context, child) =>
                MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: child!),
            home: Scaffold(
              body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
            ),
          ),
        ),
      );
      await _pumpFrames(tester, 5);

      expect(find.byKey(const ValueKey('work-drawer-activity-strip')), findsNothing);
      expect(find.text('正在运行 (1)'), findsNothing);
      expect(find.byKey(const ValueKey('work-folder-running-ws-main')), findsOneWidget);
      expect(find.text('运行中 1'), findsOneWidget);

      if (find.text('Active Build').evaluate().isEmpty) {
        await tester.tap(find.byKey(const ValueKey('work-folder-ws-main')));
        await _pumpFrames(tester, 4);
      }
      expect(find.text('Active Build'), findsOneWidget);
      expect(find.text('运行中'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    test(
      'WorkSessionController.updateApprovalPolicy handles optimistic override, RPC error revert, and offline outbox',
      () async {
        final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
        final transport = _QueueFakeTransport(node: node);
        final session = WorkSession(
          id: 's-pol',
          nodeId: 'n1',
          workspacePath: '/srv/app',
          approvalPolicy: WorkApprovalPolicy.ask,
        );
        final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
        addTearDown(ctrl.dispose);

        // 1. In-flight PATCH: stale mergeRemoteMetadata does NOT revert optimistic override.
        final completer = Completer<WorkSession?>();
        transport.updateSessionCompleter = completer;
        final patchFuture = ctrl.updateApprovalPolicy(WorkApprovalPolicy.fullBypass);
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.fullBypass);

        ctrl.mergeRemoteMetadata(session.copyWith(approvalPolicy: WorkApprovalPolicy.ask));
        expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.fullBypass);

        completer.complete(session.copyWith(approvalPolicy: WorkApprovalPolicy.fullBypass));
        await patchFuture;
        transport.updateSessionCompleter = null;
        expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.fullBypass);

        // Once PATCH resolves, override clears and subsequent remote updates apply normally.
        ctrl.mergeRemoteMetadata(session.copyWith(approvalPolicy: WorkApprovalPolicy.sandboxAuto));
        expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.sandboxAuto);

        // 2. Explicit non-transport RPC error reverts policy and sets lastError.
        transport.updateSessionError = ApiException('Policy forbidden', status: 400);
        await ctrl.updateApprovalPolicy(WorkApprovalPolicy.plan);
        expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.sandboxAuto);
        expect(ctrl.lastError, contains('Policy forbidden'));
        expect(await db.listWorkOutbox(sessionId: 's-pol'), isEmpty);

        // 3. Transport disconnect enqueues session.update in work_outbox.
        transport.updateSessionError = const SocketException('Network down');
        transport.rpcError = const SocketException('Network down');
        await ctrl.updateApprovalPolicy(WorkApprovalPolicy.fullBypass);
        var outbox = await db.listWorkOutbox(sessionId: 's-pol');
        expect(outbox.length, 1);
        expect(outbox.first.kind, 'session.update');
        expect(outbox.first.payload['approval_policy'], 'full_bypass');

        // 4. Offline enqueues session.update in work_outbox.
        transport.updateSessionError = null;
        transport.rpcError = null;
        transport.connected = false;
        await ctrl.updateApprovalPolicy(WorkApprovalPolicy.plan);
        outbox = await db.listWorkOutbox(sessionId: 's-pol');
        expect(outbox.length, 2);
        expect(outbox.last.kind, 'session.update');
        expect(outbox.last.payload['approval_policy'], 'plan');
      },
    );

    test('WorkSessionController.enqueueTurn omits approval_policy when null and sends explicit override', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _QueueFakeTransport(node: node);
      final ctrl = WorkSessionController(
        session: WorkSession(
          id: 's-eq',
          nodeId: 'n1',
          workspacePath: '/srv/app',
          state: WorkSessionState.running,
          approvalPolicy: WorkApprovalPolicy.ask,
        ),
        db: db,
        transportProvider: () => transport,
      );
      addTearDown(ctrl.dispose);

      await ctrl.enqueueTurn('Inherit live policy');
      expect(transport.enqueueApprovalPolicies.last, isNull);

      await ctrl.enqueueTurn('Explicit policy', approvalPolicy: WorkApprovalPolicy.fullBypass);
      expect(transport.enqueueApprovalPolicies.last, 'full_bypass');
    });

    test(
      'WorkAppState.createSession inherits workspace approvalPolicy, falls back to node default, and respects override',
      () async {
        final node = WorkNode(
          id: 'n-ws',
          name: 'Workspace Node',
          address: '127.0.0.1',
          port: 8443,
          defaultApprovalPolicy: WorkApprovalPolicy.ask,
          defaultWorkspace: 'ws-policy',
        );
        late _QueueFakeTransport fakeTransport;
        final work = WorkAppState(
          store: store,
          db: db,
          transportFactory:
              ({
                required node,
                required secrets,
                proxy,
                direct = false,
                onTokenRefreshed,
                onLatencyMeasured,
                onConnectionStateChanged,
              }) {
                fakeTransport = _QueueFakeTransport(node: node)
                  ..remoteWorkspaces = const [
                    WorkWorkspaceInfo(
                      id: 'ws-policy',
                      name: 'Policy Repo',
                      path: '/srv/policy',
                      approvalPolicy: 'full_bypass',
                    ),
                    WorkWorkspaceInfo(id: 'ws-default', name: 'Default Repo', path: '/srv/default', approvalPolicy: ''),
                  ];
                return fakeTransport;
              },
        );
        addTearDown(work.dispose);

        await work.init();
        await work.saveNode(
          node,
          secrets: const WorkNodeSecrets(
            accessSecret: 'sec',
            deviceId: 'dev1',
            deviceEd25519PrivB64: 'priv',
            accessToken: 'tok',
          ),
        );
        work.selectNode(node.id);
        await work.connectNode(node.id);
        await work.refreshActiveWorkspaces();

        final inherited = await work.createSession(workspacePath: 'ws-policy');
        expect(inherited.session.approvalPolicy, WorkApprovalPolicy.fullBypass);
        expect(fakeTransport.createdSessionPolicies.last, WorkApprovalPolicy.fullBypass);

        final fallback = await work.createSession(workspacePath: 'ws-default');
        expect(fallback.session.approvalPolicy, WorkApprovalPolicy.ask);
        expect(fakeTransport.createdSessionPolicies.last, WorkApprovalPolicy.ask);

        final overridden = await work.createSession(
          workspacePath: 'ws-policy',
          approvalPolicy: WorkApprovalPolicy.plan,
        );
        expect(overridden.session.approvalPolicy, WorkApprovalPolicy.plan);
        expect(fakeTransport.createdSessionPolicies.last, WorkApprovalPolicy.plan);
      },
    );
  });
}
