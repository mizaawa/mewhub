import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/work/work_crypto.dart';
import 'package:mewhub/work/work_event_reducer.dart';
import 'package:mewhub/work/work_models.dart';
import 'package:mewhub/work/work_session_controller.dart';
import 'package:mewhub/work/work_transport.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

WorkEvent _ev(
  int seq,
  String type,
  Map<String, dynamic> payload, {
  String sessionId = 's1',
  String? turnId,
  String? itemId,
  int tsMs = 1000,
}) => WorkEvent(
  eventId: 'ev-$seq',
  sessionId: sessionId,
  turnId: turnId,
  itemId: itemId,
  seq: seq,
  tsMs: tsMs,
  type: type,
  payload: payload,
);

Future<void> _waitFor(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  fail('Timed out waiting for condition');
}

class _FakeGapTransport extends WorkTransportClient {
  _FakeGapTransport({required super.node, required super.secrets, this.onFetchEvents}) : super(direct: true);

  bool connected = true;
  final List<int> fetchAfterSeqs = [];
  final List<int> ackedSeqs = [];
  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> Function(int afterSeq, int limit)? onFetchEvents;

  @override
  bool get isConnected => connected;

  @override
  Future<void> sendAck(String sessionId, int seq) async {
    ackedSeqs.add(seq);
  }

  @override
  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async => const [];

  @override
  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> fetchSessionEvents(
    String sessionId, {
    int afterSeq = 0,
    int limit = 500,
  }) async {
    fetchAfterSeqs.add(afterSeq);
    final handler = onFetchEvents;
    if (handler != null) {
      return handler(afterSeq, limit);
    }
    return (events: const <WorkEvent>[], headSeq: afterSeq, hasMore: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('WorkToolCall status normalization', () {
    test('isRunning recognizes non-terminal statuses and excludes terminal statuses', () {
      for (final st in [
        'running',
        'in_progress',
        'inProgress',
        'pending',
        'started',
        'queued',
        'active',
        'executing',
      ]) {
        expect(
          WorkToolCall(callId: 'c1', kind: 'shell', title: 'cmd', status: st, startedAtMs: 0, seq: 1).isRunning,
          isTrue,
          reason: 'expected $st to be running',
        );
      }
      for (final st in ['completed', 'failed', 'error', 'denied', 'declined', 'cancelled', 'canceled', 'done']) {
        expect(
          WorkToolCall(callId: 'c1', kind: 'shell', title: 'cmd', status: st, startedAtMs: 0, seq: 1).isRunning,
          isFalse,
          reason: 'expected $st to be terminal',
        );
      }
    });

    test('isError covers failure/cancelled/denied/declined statuses and non-zero exitCode', () {
      for (final st in ['failed', 'error', 'denied', 'declined', 'cancelled', 'canceled']) {
        expect(
          WorkToolCall(callId: 'c1', kind: 'shell', title: 'cmd', status: st, startedAtMs: 0, seq: 1).isError,
          isTrue,
          reason: 'expected $st to be error',
        );
      }
      expect(
        const WorkToolCall(
          callId: 'c1',
          kind: 'shell',
          title: 'cmd',
          status: 'completed',
          exitCode: 2,
          startedAtMs: 0,
          seq: 1,
        ).isError,
        isTrue,
      );
      expect(
        const WorkToolCall(
          callId: 'c1',
          kind: 'shell',
          title: 'cmd',
          status: 'completed',
          exitCode: 0,
          startedAtMs: 0,
          seq: 1,
        ).isError,
        isFalse,
      );
    });

    test('tool.completed and tool.done never leave non-terminal statuses running and normalize aliases', () {
      for (final raw in [
        'inProgress',
        'in_progress',
        'running',
        'pending',
        'started',
        'queued',
        'active',
        'executing',
        '',
      ]) {
        final state = WorkEventReducer.reduce([
          _ev(1, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Run'}, turnId: 't1', tsMs: 100),
          _ev(2, 'tool.completed', {'call_id': 'c1', 'status': raw}, turnId: 't1', tsMs: 250),
        ]);
        final call = state.entries.whereType<ToolCallEntry>().single.call;
        expect(call.isRunning, isFalse, reason: 'raw=$raw');
        expect(call.status, 'completed', reason: 'raw=$raw');
        expect(call.isError, isFalse, reason: 'raw=$raw');
        expect(call.durationMs, 150);

        final errState = WorkEventReducer.reduce([
          _ev(1, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Run'}, turnId: 't1', tsMs: 100),
          _ev(2, 'tool.done', {'call_id': 'c1', 'status': raw, 'is_error': true}, turnId: 't1', tsMs: 250),
        ]);
        final errCall = errState.entries.whereType<ToolCallEntry>().single.call;
        expect(errCall.isRunning, isFalse, reason: 'err raw=$raw');
        expect(errCall.status, 'failed', reason: 'err raw=$raw');
        expect(errCall.isError, isTrue, reason: 'err raw=$raw');
      }

      final aliases = <String, (String status, bool isError)>{
        'canceled': ('cancelled', true),
        'cancelled': ('cancelled', true),
        'rejected': ('declined', true),
        'declined': ('declined', true),
        'denied': ('denied', true),
        'error': ('failed', true),
        'errored': ('failed', true),
        'timeout': ('failed', true),
        'timed_out': ('failed', true),
        'done': ('completed', false),
        'ok': ('completed', false),
        'success': ('completed', false),
        'succeeded': ('completed', false),
        'finished': ('completed', false),
        'skipped': ('completed', false),
      };
      for (final entry in aliases.entries) {
        final state = WorkEventReducer.reduce([
          _ev(1, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Run'}, turnId: 't1'),
          _ev(2, 'tool.completed', {'call_id': 'c1', 'status': entry.key}, turnId: 't1'),
        ]);
        final call = state.entries.whereType<ToolCallEntry>().single.call;
        expect(call.status, entry.value.$1, reason: 'alias=${entry.key}');
        expect(call.isError, entry.value.$2, reason: 'alias=${entry.key}');
        expect(call.isRunning, isFalse, reason: 'alias=${entry.key}');
      }
    });
  });

  group('callId empty-safe fallback extraction', () {
    test('falls through empty strings across all supported callId keys', () {
      final variants = <({String label, Map<String, dynamic> payload, String? itemId, String expected})>[
        (
          label: 'tool_call_id',
          payload: {'call_id': '', 'callId': '  ', 'tool_call_id': 'tc-1'},
          itemId: null,
          expected: 'tc-1',
        ),
        (label: 'toolCallId', payload: {'call_id': '', 'toolCallId': 'tc-2'}, itemId: null, expected: 'tc-2'),
        (label: 'tool_use_id', payload: {'tool_use_id': 'tu-3'}, itemId: null, expected: 'tu-3'),
        (label: 'id', payload: {'id': 'raw-id-4'}, itemId: null, expected: 'raw-id-4'),
        (
          label: 'item.id',
          payload: {
            'tool_call_id': '',
            'item': {'id': 'item-id-5'},
          },
          itemId: null,
          expected: 'item-id-5',
        ),
        (label: 'ev.itemId', payload: {'call_id': ''}, itemId: 'ev-item-6', expected: 'ev-item-6'),
      ];

      for (final v in variants) {
        final startedEvents = [
          _ev(
            1,
            'tool.started',
            {...v.payload, 'kind': 'shell', 'title': 'Test ${v.label}'},
            turnId: 't1',
            itemId: v.itemId,
            tsMs: 100,
          ),
        ];
        final baseState = WorkEventReducer.reduce(startedEvents);
        final incrementalState = WorkEventReducer.reduceIncremental(baseState, [
          _ev(2, 'tool.output_delta', {...v.payload, 'delta': 'hello '}, turnId: 't1', itemId: v.itemId, tsMs: 120),
        ]);
        expect(
          incrementalState.entries.whereType<ToolCallEntry>().single.call.output,
          'hello ',
          reason: 'reduceIncremental delta failed for ${v.label}',
        );

        final finalState = WorkEventReducer.reduce([
          ...startedEvents,
          _ev(2, 'tool.output_delta', {...v.payload, 'delta': 'hello '}, turnId: 't1', itemId: v.itemId, tsMs: 120),
          _ev(
            3,
            'tool.completed',
            {...v.payload, 'status': 'completed', 'output': 'hello world'},
            turnId: 't1',
            itemId: v.itemId,
            tsMs: 200,
          ),
        ]);
        final call = finalState.entries.whereType<ToolCallEntry>().single.call;
        expect(call.callId, v.expected, reason: 'label=${v.label}');
        expect(call.isRunning, isFalse, reason: 'label=${v.label}');
        expect(call.output, 'hello world', reason: 'label=${v.label}');
      }
    });
  });

  group('Defensive finalization of open items', () {
    List<WorkEvent> openTurnEvents({String turnId = 't1', int baseSeq = 1, int baseTs = 1000}) => [
      _ev(baseSeq, 'turn.started', {'prompt': 'Do work'}, turnId: turnId, tsMs: baseTs),
      _ev(
        baseSeq + 1,
        'reasoning.delta',
        {'delta': 'Thinking...'},
        turnId: turnId,
        itemId: 'r-$turnId',
        tsMs: baseTs + 10,
      ),
      _ev(
        baseSeq + 2,
        'tool.started',
        {'call_id': 'exp-$turnId', 'kind': 'file_read', 'title': 'Read file'},
        turnId: turnId,
        tsMs: baseTs + 20,
      ),
      _ev(
        baseSeq + 3,
        'tool.started',
        {'call_id': 'sh-$turnId', 'kind': 'shell', 'title': 'Run cmd'},
        turnId: turnId,
        tsMs: baseTs + 30,
      ),
      _ev(
        baseSeq + 4,
        'message.delta',
        {'delta': 'Working...'},
        turnId: turnId,
        itemId: 'm-$turnId',
        tsMs: baseTs + 40,
      ),
    ];

    void expectAllFinalized(
      WorkReducedState state, {
      required String expectedToolStatus,
      required bool expectedError,
      String? onlyTurnId,
    }) {
      for (final entry in state.entries) {
        if (onlyTurnId != null && entry.turnId != onlyTurnId) continue;
        if (entry is ToolCallEntry) {
          expect(entry.call.isRunning, isFalse);
          expect(entry.call.status, expectedToolStatus);
          expect(entry.call.isError, expectedError);
          expect(entry.call.durationMs, greaterThanOrEqualTo(0));
          expect(entry.call.completedAtMs, isNotNull);
        } else if (entry is ExplorationGroupEntry) {
          expect(entry.group.isRunning, isFalse);
          expect(entry.group.completedAtMs, isNotNull);
          for (final c in entry.group.calls) {
            expect(c.status, expectedToolStatus);
            expect(c.isError, expectedError);
            expect(c.durationMs, greaterThanOrEqualTo(0));
          }
        } else if (entry is ReasoningEntry) {
          expect(entry.completed, isTrue);
        } else if (entry is AssistantMessageEntry) {
          expect(entry.completed, isTrue);
        }
      }
    }

    test('turn.completed (ok & failed) scopes finalization to turnId and clamps duration >= 0', () {
      final okState = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1', baseSeq: 1, baseTs: 1000),
        ...openTurnEvents(turnId: 't2', baseSeq: 10, baseTs: 2000),
        _ev(15, 'turn.completed', {'status': 'completed'}, turnId: 't1', tsMs: 500),
      ]);
      expectAllFinalized(okState, expectedToolStatus: 'completed', expectedError: false, onlyTurnId: 't1');
      // t2 remains open until t2 completes.
      expect(okState.entries.whereType<ToolCallEntry>().where((e) => e.turnId == 't2').single.call.isRunning, isTrue);
      expect(
        okState.entries.whereType<ExplorationGroupEntry>().where((e) => e.turnId == 't2').single.group.isRunning,
        isTrue,
      );

      final failState = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1', baseSeq: 1, baseTs: 1000),
        _ev(10, 'turn.completed', {'status': 'failed', 'error': 'boom'}, turnId: 't1', tsMs: 1200),
      ]);
      expectAllFinalized(failState, expectedToolStatus: 'failed', expectedError: true);
    });

    test('turn.failed and turn.interrupted finalize orphaned items', () {
      final failed = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1'),
        _ev(10, 'turn.failed', {'error': 'crash'}, turnId: 't1', tsMs: 1500),
      ]);
      expectAllFinalized(failed, expectedToolStatus: 'failed', expectedError: true);

      final interrupted = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1'),
        _ev(10, 'turn.interrupted', {'reason': 'stopped'}, turnId: 't1', tsMs: 1500),
      ]);
      expectAllFinalized(interrupted, expectedToolStatus: 'cancelled', expectedError: true);
    });

    test('session.state_changed(idle/error) finalizes all open items across turns', () {
      final idleState = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1', baseSeq: 1),
        ...openTurnEvents(turnId: 't2', baseSeq: 10),
        _ev(20, 'session.state_changed', {'state': 'idle'}, tsMs: 2000),
      ]);
      expect(idleState.sessionState, WorkSessionState.idle);
      expectAllFinalized(idleState, expectedToolStatus: 'completed', expectedError: false);

      final errState = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1', baseSeq: 1),
        _ev(20, 'session.state', {'status': 'error'}, tsMs: 2000),
      ]);
      expect(errState.sessionState, WorkSessionState.error);
      expectAllFinalized(errState, expectedToolStatus: 'failed', expectedError: true);
    });

    test('session.snapshot_reset(idle/error) finalizes stale running items inside recent_events', () {
      final idleSnap = WorkEventReducer.reduce([
        _ev(10, 'session.snapshot_reset', {
          'state': 'idle',
          'recent_events': [
            {
              'event_id': 're1',
              'seq': 8,
              'ts_ms': 900,
              'turn_id': 't1',
              'type': 'tool.started',
              'payload': {'call_id': 'c1', 'kind': 'shell', 'title': 'Stale cmd'},
            },
            {
              'event_id': 're2',
              'seq': 9,
              'ts_ms': 910,
              'turn_id': 't1',
              'item_id': 'r1',
              'type': 'reasoning.delta',
              'payload': {'delta': 'Stale reasoning'},
            },
            {
              'event_id': 're3',
              'seq': 10,
              'ts_ms': 920,
              'turn_id': 't1',
              'item_id': 'm1',
              'type': 'message.delta',
              'payload': {'delta': 'Stale answer'},
            },
          ],
        }, tsMs: 1200),
      ]);
      expect(idleSnap.sessionState, WorkSessionState.idle);
      expectAllFinalized(idleSnap, expectedToolStatus: 'completed', expectedError: false);

      final errSnap = WorkEventReducer.reduce([
        _ev(10, 'session.snapshot_reset', {
          'session': {'status': 'error'},
          'recent_events': [
            {
              'event_id': 're1',
              'seq': 8,
              'ts_ms': 900,
              'turn_id': 't1',
              'type': 'tool.started',
              'payload': {'call_id': 'c1', 'kind': 'file_read', 'title': 'Stale read'},
            },
          ],
        }, tsMs: 1200),
      ]);
      expect(errSnap.sessionState, WorkSessionState.error);
      expectAllFinalized(errSnap, expectedToolStatus: 'failed', expectedError: true);
    });

    test('new turn.started finalizes leaked open items from previous different turnId', () {
      final state = WorkEventReducer.reduce([
        ...openTurnEvents(turnId: 't1', baseSeq: 1, baseTs: 1000),
        _ev(10, 'turn.started', {'prompt': 'Next turn'}, turnId: 't2', tsMs: 2000),
        _ev(11, 'tool.started', {'call_id': 'sh-t2', 'kind': 'shell', 'title': 'New cmd'}, turnId: 't2', tsMs: 2010),
      ]);
      expectAllFinalized(state, expectedToolStatus: 'completed', expectedError: false, onlyTurnId: 't1');
      final t2Tool = state.entries.whereType<ToolCallEntry>().where((e) => e.turnId == 't2').single.call;
      expect(t2Tool.isRunning, isTrue);
    });
  });

  group('WorkSessionController gap self-healing & terminal reconciliation', () {
    late Directory tempDir;
    late AppDatabase db;
    late WorkNode node;
    late WorkNodeSecrets secrets;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('mewhub_client_sync');
      db = await AppDatabase.open(p.join(tempDir.path, 'mewhub.db'));
      final keys = await generateDeviceKeys(deviceId: 'dev-gap');
      node = WorkNode(id: 'n1', name: 'Gap Node', address: '127.0.0.1', port: 8443, useTls: false);
      secrets = WorkNodeSecrets(
        deviceId: keys.deviceId,
        deviceEd25519PrivB64: keys.ed25519PrivB64,
        deviceEd25519PubB64: keys.ed25519PubB64,
        accessToken: 'mhb_gap',
      );
      await db.saveWorkNode(node);
    });

    tearDown(() async {
      await db.close();
      await tempDir.delete(recursive: true);
    });

    test('recovers missed seq 3 (tool.completed) when seq jumps from 2 to 4', () async {
      final session = WorkSession(id: 's1', nodeId: 'n1', workspacePath: 'ws_1', title: 'Gap Test');
      await db.saveWorkSession(session);
      final transport = _FakeGapTransport(
        node: node,
        secrets: secrets,
        onFetchEvents: (afterSeq, limit) async {
          if (afterSeq == 2) {
            return (
              events: [
                _ev(
                  3,
                  'tool.completed',
                  {'call_id': 'c1', 'status': 'completed', 'output': 'ok'},
                  turnId: 't1',
                  tsMs: 1300,
                ),
                _ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1400),
              ],
              headSeq: 4,
              hasMore: false,
            );
          }
          return (events: const <WorkEvent>[], headSeq: 4, hasMore: false);
        },
      );
      addTearDown(transport.close);

      final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
      addTearDown(ctrl.dispose);

      await ctrl.applyIncomingEvent(_ev(1, 'turn.started', {'prompt': 'Run tool'}, turnId: 't1', tsMs: 1000));
      await ctrl.applyIncomingEvent(
        _ev(2, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Echo'}, turnId: 't1', tsMs: 1100),
      );
      expect(ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning, isTrue);

      // Jump past seq 3 straight to seq 4.
      await ctrl.applyIncomingEvent(_ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1400));
      expect(ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning, isTrue);

      await _waitFor(() => !ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning);
      expect(transport.fetchAfterSeqs, [2]);
      final tool = ctrl.entries.whereType<ToolCallEntry>().single.call;
      expect(tool.status, 'completed');
      expect(tool.output, 'ok');
    });

    test('skips gap fetch if missing seq arrives live during debounce window', () async {
      final session = WorkSession(id: 's1', nodeId: 'n1', workspacePath: 'ws_1', title: 'Live Fill');
      await db.saveWorkSession(session);
      final transport = _FakeGapTransport(node: node, secrets: secrets);
      addTearDown(transport.close);

      final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
      addTearDown(ctrl.dispose);

      await ctrl.applyIncomingEvent(_ev(1, 'turn.started', {'prompt': 'Run'}, turnId: 't1', tsMs: 1000));
      await ctrl.applyIncomingEvent(
        _ev(2, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Echo'}, turnId: 't1', tsMs: 1100),
      );
      await ctrl.applyIncomingEvent(_ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1400));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await ctrl.applyIncomingEvent(
        _ev(3, 'tool.completed', {'call_id': 'c1', 'status': 'completed'}, turnId: 't1', tsMs: 1300),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(transport.fetchAfterSeqs, isEmpty);
      expect(ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning, isFalse);
    });

    test('bounds retries when server gap is permanent', () async {
      final session = WorkSession(id: 's1', nodeId: 'n1', workspacePath: 'ws_1', title: 'Permanent Gap');
      await db.saveWorkSession(session);
      final transport = _FakeGapTransport(
        node: node,
        secrets: secrets,
        onFetchEvents: (afterSeq, limit) async => (
          events: [
            _ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1400),
          ],
          headSeq: 4,
          hasMore: false,
        ),
      );
      addTearDown(transport.close);

      final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
      addTearDown(ctrl.dispose);

      await ctrl.applyIncomingEvent(_ev(1, 'turn.started', {'prompt': 'Run'}, turnId: 't1', tsMs: 1000));
      await ctrl.applyIncomingEvent(
        _ev(2, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Echo'}, turnId: 't1', tsMs: 1100),
      );
      await ctrl.applyIncomingEvent(_ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1400));

      await _waitFor(() => transport.fetchAfterSeqs.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(transport.fetchAfterSeqs.length, 1);
    });

    test(
      'mergeRemoteMetadata triggers recent catch-up hydration when server is terminal and local tool is running',
      () async {
        final session = WorkSession(id: 's1', nodeId: 'n1', workspacePath: 'ws_1', title: 'Terminal Reconcile');
        await db.saveWorkSession(session);
        final serverEvents = [
          _ev(1, 'turn.started', {'prompt': 'Run'}, turnId: 't1', tsMs: 1000),
          _ev(2, 'tool.started', {'call_id': 'c1', 'kind': 'shell', 'title': 'Build'}, turnId: 't1', tsMs: 1100),
          _ev(
            3,
            'tool.completed',
            {'call_id': 'c1', 'status': 'completed', 'output': 'built'},
            turnId: 't1',
            tsMs: 1200,
          ),
          _ev(4, 'message.delta', {'delta': 'Done'}, turnId: 't1', itemId: 'm1', tsMs: 1300),
          _ev(5, 'turn.completed', {'status': 'completed'}, turnId: 't1', tsMs: 1400),
        ];
        final transport = _FakeGapTransport(
          node: node,
          secrets: secrets,
          onFetchEvents: (afterSeq, limit) async =>
              (events: serverEvents.where((e) => e.seq > afterSeq).take(limit).toList(), headSeq: 5, hasMore: false),
        );
        addTearDown(transport.close);

        final ctrl = WorkSessionController(session: session, db: db, transportProvider: () => transport);
        addTearDown(ctrl.dispose);

        // Seed local DB with seq 1, 2, 4 (missing seq 3 and 5).
        await db.insertWorkEvents([serverEvents[0], serverEvents[1], serverEvents[3]]);
        await ctrl.loadFromDb();
        expect(ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning, isTrue);

        ctrl.mergeRemoteMetadata(
          session.copyWith(
            state: WorkSessionState.idle,
            lastCompletedSeq: 5,
            lastAckedSeq: 5,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(2000),
          ),
        );

        await _waitFor(() => !ctrl.entries.whereType<ToolCallEntry>().single.call.isRunning);
        expect(transport.fetchAfterSeqs, contains(0));
        expect(ctrl.sessionState, WorkSessionState.idle);
        expect(ctrl.entries.whereType<ToolCallEntry>().single.call.output, 'built');
      },
    );
  });

  group('WorkTransportClient.compactSession', () {
    test('uses extended 60s timeout and returns async and sync payloads cleanly', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        var callCount = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          if (req.uri.path == '/api/v1/sessions/ses-1/compact' && req.method == 'POST') {
            callCount++;
            await utf8.decodeStream(req);
            if (callCount == 1) {
              // Exceeds _requestTimeout (100ms) to verify compactSession overrides timeout to 60s.
              await Future<void>.delayed(const Duration(milliseconds: 220));
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'ok': true, 'mode': 'native', 'async': false}));
            } else {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'ok': true, 'mode': 'native', 'async': true, 'turn_id': 't-c1'}));
            }
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final keys = await generateDeviceKeys(deviceId: 'dev-compact');
        final transport = WorkTransportClient(
          node: WorkNode(id: 'n1', name: 'Compact Node', address: '127.0.0.1', port: server.port, useTls: false),
          secrets: WorkNodeSecrets(
            deviceId: keys.deviceId,
            deviceEd25519PrivB64: keys.ed25519PrivB64,
            deviceEd25519PubB64: keys.ed25519PubB64,
            accessToken: 'mhb_compact',
          ),
          direct: true,
          requestTimeout: const Duration(milliseconds: 100),
        );
        addTearDown(transport.close);

        final syncRes = await transport.compactSession('ses-1');
        expect(syncRes['ok'], isTrue);
        expect(syncRes['mode'], 'native');
        expect(syncRes['async'], isFalse);

        final asyncRes = await transport.compactSession('ses-1');
        expect(asyncRes['ok'], isTrue);
        expect(asyncRes['async'], isTrue);
        expect(asyncRes['turn_id'], 't-c1');
      }, _DirectHttpOverrides());
    });
  });
}
