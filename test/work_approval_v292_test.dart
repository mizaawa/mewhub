import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/approval_dock.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _PatchCall {
  _PatchCall({required this.seq, this.modelRef, this.approvalPolicy, this.reasoningEffort, this.executionTier});

  final int seq;
  final String? modelRef;
  final WorkApprovalPolicy? approvalPolicy;
  final WorkReasoningEffort? reasoningEffort;
  final WorkExecutionTier? executionTier;
}

class _V292FakeTransport extends Fake implements WorkTransportClient {
  _V292FakeTransport({required this.node});

  @override
  final WorkNode node;
  bool connected = true;

  Object? rpcError;
  final List<({String method, Map<String, dynamic> params})> rpcCalls = [];
  final List<_PatchCall> patchCalls = [];
  final List<Completer<WorkSession?>> patchCompleters = [];
  bool useManualPatchCompleters = false;
  int listSessionsCalls = 0;

  WorkSession _lastSessionState = WorkSession(id: 's1', nodeId: 'n1', workspacePath: '/srv/app');

  @override
  bool get isConnected => connected;

  @override
  Stream<WorkEvent> get events => const Stream<WorkEvent>.empty();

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
    final call = _PatchCall(
      seq: patchCalls.length + 1,
      modelRef: modelRef,
      approvalPolicy: approvalPolicy,
      reasoningEffort: reasoningEffort,
      executionTier: executionTier,
    );
    patchCalls.add(call);
    if (useManualPatchCompleters) {
      final c = Completer<WorkSession?>();
      patchCompleters.add(c);
      return c.future;
    }
    _lastSessionState = _lastSessionState.copyWith(
      modelRef: modelRef ?? _lastSessionState.modelRef,
      approvalPolicy: approvalPolicy ?? _lastSessionState.approvalPolicy,
      reasoningEffort: reasoningEffort ?? _lastSessionState.reasoningEffort,
      executionTier: executionTier ?? _lastSessionState.executionTier,
    );
    return _lastSessionState;
  }

  @override
  Future<List<WorkSession>> listRemoteSessions({String? workspaceId, bool includeArchived = false}) async {
    listSessionsCalls++;
    return [_lastSessionState];
  }

  @override
  Future<void> sendAck(String sessionId, int seq) async {}

  @override
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {}

  @override
  Future<void> unsubscribeSession(String sessionId) async {}
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 20]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 24));
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('WorkEventReducer v2.9.2 approval invariants', () {
    test(
      'out-of-order approval.resolved before approval.requested never leaves pending approval or waitingApproval',
      () {
        final events = [
          const WorkEvent(
            eventId: 'ev-1',
            sessionId: 's1',
            turnId: 't1',
            seq: 1,
            type: 'turn.started',
            tsMs: 100,
            payload: {},
          ),
          const WorkEvent(
            eventId: 'ev-2',
            sessionId: 's1',
            turnId: 't1',
            seq: 2,
            type: 'approval.resolved',
            tsMs: 110,
            payload: {'approval_id': 'apr_ooo_1', 'decision': 'allow_session', 'resolved_by': 'policy_auto'},
          ),
          const WorkEvent(
            eventId: 'ev-3',
            sessionId: 's1',
            turnId: 't1',
            seq: 3,
            type: 'approval.requested',
            tsMs: 120,
            payload: {
              'approval_id': 'apr_ooo_1',
              'kind': 'mcp_tool',
              'risk_level': 'L2',
              'title': 'mewhub_web: Allow the mewhub_web MCP server to run tool "web_fetch"?',
            },
          ),
        ];

        final reduced = WorkEventReducer.reduce(events);
        expect(reduced.pendingApprovals, isEmpty);
        expect(reduced.sessionState, isNot(WorkSessionState.waitingApproval));
        expect(reduced.sessionState, WorkSessionState.running);

        // Incremental accumulator produces identical invariant.
        final acc = WorkEventReducerAccumulator();
        for (final ev in events) {
          expect(acc.tryApplyIncremental([ev]), isTrue);
        }
        final inc = acc.build();
        expect(inc.pendingApprovals, isEmpty);
        expect(inc.sessionState, WorkSessionState.running);
      },
    );

    test('turn.completed and session.state_changed(idle) expire lingering pending approvals', () {
      // 1. turn.completed expires pending approval from that turn.
      final acc1 = WorkEventReducerAccumulator();
      expect(
        acc1.tryApplyIncremental(const [
          WorkEvent(
            eventId: 'ev-11',
            sessionId: 's1',
            turnId: 't1',
            seq: 1,
            type: 'turn.started',
            tsMs: 100,
            payload: {},
          ),
          WorkEvent(
            eventId: 'ev-12',
            sessionId: 's1',
            turnId: 't1',
            seq: 2,
            type: 'approval.requested',
            tsMs: 110,
            payload: {
              'approval_id': 'apr_turn_end',
              'kind': 'command',
              'risk_level': 'L2',
              'command': 'curl https://example.com',
            },
          ),
        ]),
        isTrue,
      );
      expect(acc1.build().pendingApprovals.length, 1);
      expect(
        acc1.tryApplyIncremental(const [
          WorkEvent(
            eventId: 'ev-13',
            sessionId: 's1',
            turnId: 't1',
            seq: 3,
            type: 'turn.completed',
            tsMs: 120,
            payload: {'status': 'completed'},
          ),
        ]),
        isTrue,
      );
      final afterTurn = acc1.build();
      expect(afterTurn.pendingApprovals, isEmpty);
      expect(afterTurn.sessionState, WorkSessionState.idle);

      // 2. session.state_changed(idle) expires ALL lingering pending approvals even across turn IDs.
      final acc2 = WorkEventReducerAccumulator();
      expect(
        acc2.tryApplyIncremental(const [
          WorkEvent(
            eventId: 'ev-21',
            sessionId: 's1',
            turnId: 't2',
            seq: 1,
            type: 'turn.started',
            tsMs: 100,
            payload: {},
          ),
          WorkEvent(
            eventId: 'ev-22',
            sessionId: 's1',
            turnId: 't2',
            seq: 2,
            type: 'approval.requested',
            tsMs: 110,
            payload: {
              'approval_id': 'apr_idle_1',
              'kind': 'mcp_tool',
              'risk_level': 'L2',
              'title': 'mewhub_web: web_fetch',
            },
          ),
          WorkEvent(
            eventId: 'ev-23',
            sessionId: 's1',
            turnId: 't_other',
            seq: 3,
            type: 'approval.requested',
            tsMs: 115,
            payload: {'approval_id': 'apr_idle_2', 'kind': 'user_input', 'risk_level': 'L1', 'title': 'Pick one'},
          ),
        ]),
        isTrue,
      );
      expect(acc2.build().pendingApprovals.length, 2);
      expect(
        acc2.tryApplyIncremental(const [
          WorkEvent(
            eventId: 'ev-24',
            sessionId: 's1',
            turnId: '',
            seq: 4,
            type: 'session.state_changed',
            tsMs: 120,
            payload: {'state': 'idle'},
          ),
        ]),
        isTrue,
      );
      final afterIdle = acc2.build();
      expect(afterIdle.pendingApprovals, isEmpty);
      expect(afterIdle.sessionState, WorkSessionState.idle);
    });
  });

  group('ApprovalDock minimize/expand & overflow matrix', () {
    final l2Approvals = [
      const WorkApprovalRequest(
        approvalId: 'apr_mcp_1',
        sessionId: 's1',
        kind: 'mcp_tool',
        riskLevel: WorkRiskLevel.l2,
        riskReasons: ['external tool or permission request'],
        title: 'mewhub_web: Allow the mewhub_web MCP server to run tool "web_fetch"?',
        mcpArgs: {'url': 'https://example.com/very/long/path/for/overflow/check'},
        seq: 1,
      ),
      const WorkApprovalRequest(
        approvalId: 'apr_mcp_2',
        sessionId: 's1',
        kind: 'mcp_tool',
        riskLevel: WorkRiskLevel.l2,
        title: 'mewhub_web: Allow the mewhub_web MCP server to run tool "web_fetch"?',
        seq: 2,
      ),
      const WorkApprovalRequest(
        approvalId: 'apr_mcp_3',
        sessionId: 's1',
        kind: 'mcp_tool',
        riskLevel: WorkRiskLevel.l2,
        title: 'mewhub_web: Allow the mewhub_web MCP server to run tool "web_fetch"?',
        seq: 3,
      ),
    ];

    const l3Approval = [
      WorkApprovalRequest(
        approvalId: 'apr_l3_1',
        sessionId: 's1',
        kind: 'command',
        riskLevel: WorkRiskLevel.l3,
        riskReasons: ['destructive recursive deletion'],
        command: 'rm -rf /srv/app/build/artifacts/production',
        seq: 10,
      ),
    ];

    const userInputApproval = [
      WorkApprovalRequest(
        approvalId: 'apr_ui_1',
        sessionId: 's1',
        kind: 'user_input',
        riskLevel: WorkRiskLevel.l1,
        title: 'Choose deployment environment',
        questions: [
          WorkUserInputQuestion(
            id: 'env',
            header: 'Environment',
            question: 'Which environment should receive this release?',
            options: [
              WorkUserInputOption(label: 'Staging', description: 'Pre-production verification'),
              WorkUserInputOption(label: 'Production', description: 'Live traffic'),
            ],
          ),
        ],
        seq: 20,
      ),
    ];

    for (final viewport in [const Size(320, 640), const Size(360, 800)]) {
      testWidgets(
        'minimize/expand and zero overflow at ${viewport.width.toInt()}x${viewport.height.toInt()} across L2 pager, L3, and user_input',
        (tester) async {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final cases = <({String name, List<WorkApprovalRequest> reqs})>[
            (name: 'L2 1/3 pager + mewhub_web', reqs: l2Approvals),
            (name: 'L3 banner', reqs: l3Approval),
            (name: 'user_input card', reqs: userInputApproval),
          ];

          for (final c in cases) {
            await tester.pumpWidget(
              MaterialApp(
                theme: MewTheme.light(0),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: ApprovalDock(
                      key: ValueKey('dock-${c.name}'),
                      approvals: c.reqs,
                      onRespond: (id, decision, {rulePattern, feedback, answers}) async {},
                    ),
                  ),
                ),
              ),
            );
            await _pumpFrames(tester);
            expect(tester.takeException(), isNull, reason: '${c.name} expanded overflow at $viewport');

            if (c.name.startsWith('L2')) {
              expect(find.text('1/3'), findsOneWidget);
              expect(find.text('mewhub_web'), findsOneWidget);
            }

            // Collapse via minimize button.
            expect(find.byKey(const ValueKey('approval-minimize-btn')), findsOneWidget);
            await tester.tap(find.byKey(const ValueKey('approval-minimize-btn')));
            await _pumpFrames(tester);
            expect(tester.takeException(), isNull, reason: '${c.name} minimized overflow at $viewport');
            expect(find.byKey(const ValueKey('approval-minimized-pill')), findsOneWidget);
            expect(find.byKey(const ValueKey('approval-minimize-btn')), findsNothing);

            // Expand back by tapping minimized pill.
            await tester.tap(find.byKey(const ValueKey('approval-minimized-pill')));
            await _pumpFrames(tester);
            expect(tester.takeException(), isNull, reason: '${c.name} re-expanded overflow at $viewport');
            expect(find.byKey(const ValueKey('approval-minimize-btn')), findsOneWidget);
            expect(find.byKey(const ValueKey('approval-minimized-pill')), findsNothing);
          }
        },
      );
    }
  });

  group('WorkSessionController v2.9.2 stale approval & patch coalescing', () {
    late Directory tmpDir;
    late AppDatabase db;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('mewhub_v292_test_');
      db = await AppDatabase.open(p.join(tmpDir.path, 'test.db'));
    });

    tearDown(() async {
      await db.close();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('stale "approval apr_... not pending" response self-heals card, clears lastError, and sets notice', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _V292FakeTransport(node: node);
      final session = WorkSession(
        id: 's1',
        nodeId: 'n1',
        workspacePath: '/srv/app',
        state: WorkSessionState.waitingApproval,
        lastAckedSeq: 5,
      );
      final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
      addTearDown(ctrl.dispose);

      await ctrl.applyIncomingEvent(
        const WorkEvent(
          eventId: 'ev-stale-1',
          sessionId: 's1',
          turnId: 't1',
          seq: 6,
          type: 'approval.requested',
          tsMs: 1000,
          payload: {
            'approval_id': 'apr_stale_1',
            'kind': 'mcp_tool',
            'risk_level': 'L2',
            'title': 'mewhub_web: web_fetch',
          },
        ),
      );
      expect(ctrl.pendingApprovals.length, 1);
      final seqBefore = ctrl.lastSeq;

      transport.rpcError = ApiException('approval apr_stale_1 not pending', status: 500);
      await ctrl.respondApproval('apr_stale_1', WorkApprovalDecision.allowOnce);

      expect(ctrl.pendingApprovals, isEmpty);
      expect(ctrl.lastError, isNull);
      expect(ctrl.lastSeq, seqBefore);
      expect(ctrl.sessionState, WorkSessionState.running);
      final notice = ctrl.consumeStaleApprovalNotice();
      expect(notice, isNotNull);
      expect(notice, isNotEmpty);
      expect(ctrl.consumeStaleApprovalNotice(), isNull);
      expect(transport.listSessionsCalls, greaterThanOrEqualTo(1));
    });

    test('rapid 10-tap burst on policy, effort/tier, and modelRef coalesces and preserves final tap against delayed responses', () async {
      final node = WorkNode(id: 'n1', name: 'Node', address: '127.0.0.1');
      final transport = _V292FakeTransport(node: node)..useManualPatchCompleters = true;
      final session = WorkSession(
        id: 's1',
        nodeId: 'n1',
        workspacePath: '/srv/app',
        modelRef: 'p1/gpt-5',
        approvalPolicy: WorkApprovalPolicy.ask,
        reasoningEffort: WorkReasoningEffort.high,
        executionTier: WorkExecutionTier.standard,
      );
      final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
      addTearDown(ctrl.dispose);

      // 1. Synchronous 10-tap burst coalesces into a single PATCH with final values.
      final policies = [
        WorkApprovalPolicy.ask,
        WorkApprovalPolicy.sandboxAuto,
        WorkApprovalPolicy.fullBypass,
        WorkApprovalPolicy.plan,
      ];
      final efforts = [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
      ];
      for (var i = 0; i < 10; i++) {
        unawaited(ctrl.updateApprovalPolicy(policies[i % policies.length]));
        unawaited(
          ctrl.updateReasoningEffortAndTier(
            reasoningEffort: efforts[i % efforts.length],
            executionTier: i.isEven ? WorkExecutionTier.standard : WorkExecutionTier.ultra,
          ),
        );
        unawaited(ctrl.updateModelRef('p1/model-$i', awaitRemote: false));
      }

      // Let the coalesced microtask fire the first PATCH.
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(transport.patchCalls.length, 1);
      final first = transport.patchCalls.first;
      expect(first.approvalPolicy, policies[9 % policies.length]); // sandboxAuto
      expect(first.reasoningEffort, efforts[9 % efforts.length]); // medium
      expect(first.executionTier, WorkExecutionTier.ultra);
      expect(first.modelRef, 'p1/model-9');

      // 2. While first PATCH is in flight, tap final values again and simulate delayed stale response.
      unawaited(ctrl.updateApprovalPolicy(WorkApprovalPolicy.fullBypass));
      unawaited(
        ctrl.updateReasoningEffortAndTier(
          reasoningEffort: WorkReasoningEffort.low,
          executionTier: WorkExecutionTier.standard,
        ),
      );
      final finalModelFuture = ctrl.updateModelRef('p1/model-final');

      // Stale metadata sync arriving while PATCH is active must NOT revert optimistic UI.
      ctrl.mergeRemoteMetadata(
        session.copyWith(
          modelRef: 'p1/model-0',
          approvalPolicy: WorkApprovalPolicy.plan,
          reasoningEffort: WorkReasoningEffort.high,
          executionTier: WorkExecutionTier.ultra,
        ),
      );
      expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.fullBypass);
      expect(ctrl.session.reasoningEffort, WorkReasoningEffort.low);
      expect(ctrl.session.executionTier, WorkExecutionTier.standard);
      expect(ctrl.session.modelRef, 'p1/model-final');

      // Resolve delayed first PATCH with old intermediate values.
      transport.patchCompleters[0].complete(
        session.copyWith(
          modelRef: 'p1/model-9',
          approvalPolicy: WorkApprovalPolicy.sandboxAuto,
          reasoningEffort: WorkReasoningEffort.medium,
          executionTier: WorkExecutionTier.ultra,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      // Drain must follow up with a second PATCH carrying the final tap values.
      expect(transport.patchCalls.length, 2);
      final second = transport.patchCalls[1];
      expect(second.approvalPolicy, WorkApprovalPolicy.fullBypass);
      expect(second.reasoningEffort, WorkReasoningEffort.low);
      expect(second.executionTier, WorkExecutionTier.standard);
      expect(second.modelRef, 'p1/model-final');

      transport.patchCompleters[1].complete(
        session.copyWith(
          modelRef: 'p1/model-final',
          approvalPolicy: WorkApprovalPolicy.fullBypass,
          reasoningEffort: WorkReasoningEffort.low,
          executionTier: WorkExecutionTier.standard,
        ),
      );
      await finalModelFuture;

      expect(ctrl.session.approvalPolicy, WorkApprovalPolicy.fullBypass);
      expect(ctrl.session.reasoningEffort, WorkReasoningEffort.low);
      expect(ctrl.session.executionTier, WorkExecutionTier.standard);
      expect(ctrl.session.modelRef, 'p1/model-final');
    });

    test('model-switch effort availability excludes Persistent for non-GPT models', () {
      final gptEfforts = WorkReasoningEffort.availableEffortsFor(
        engineId: 'codex-appserver',
        modelId: 'gpt-5.3-codex',
        modelDisplayName: 'GPT-5.3 Codex',
      );
      expect(gptEfforts, contains(WorkReasoningEffort.persistent));

      final claudeEfforts = WorkReasoningEffort.availableEffortsFor(
        engineId: 'codex-appserver',
        modelId: 'claude-sonnet-4-5',
        modelDisplayName: 'Claude Sonnet 4.5',
      );
      expect(claudeEfforts, isNot(contains(WorkReasoningEffort.persistent)));
      expect(claudeEfforts, contains(WorkReasoningEffort.high));

      // Configured levels listing persistent on a non-GPT model also strip persistent.
      final configuredNonGpt = WorkReasoningEffort.availableEffortsFor(
        engineId: 'codex-appserver',
        modelId: 'claude-opus-4-5',
        configuredModelLevels: const ['low', 'medium', 'high', 'persistent'],
      );
      expect(configuredNonGpt, isNot(contains(WorkReasoningEffort.persistent)));
      expect(configuredNonGpt.where((e) => !e.isUltra).last, WorkReasoningEffort.high);
    });
  });
}
