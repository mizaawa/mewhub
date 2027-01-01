import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work_event_reducer.dart';
import 'package:mewhub/work/work_models.dart';

void main() {
  group('WorkEventReducer', () {
    test('native slash commands are user entries without starting a phantom turn', () {
      final state = WorkEventReducer.reduce(const [
        WorkEvent(eventId: 'c1', sessionId: 's', seq: 1, tsMs: 1, type: 'turn.command', payload: {'text': '/compact'}),
        WorkEvent(
          eventId: 'c2',
          sessionId: 's',
          seq: 2,
          tsMs: 2,
          type: 'turn.command',
          payload: {'text': '/review UI'},
        ),
      ]);
      expect(state.entries.whereType<UserPromptEntry>().map((e) => e.text), ['/compact', '/review UI']);
      expect(state.sessionState, isNot(WorkSessionState.running));
    });

    test('merges consecutive L0 read-only exploration tools into ExplorationGroupEntry and separates non-L0 tools', () {
      final events = <WorkEvent>[
        const WorkEvent(
          eventId: 'e1',
          sessionId: 's1',
          turnId: 't1',
          seq: 1,
          tsMs: 1000,
          type: 'turn.started',
          payload: {'prompt': 'Inspect repo and run tests', 'client_msg_id': 'cmsg-1'},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 's1',
          turnId: 't1',
          seq: 2,
          tsMs: 1100,
          type: 'tool.started',
          payload: {'call_id': 'c1', 'kind': 'file_read', 'title': 'Read pubspec.yaml', 'risk_level': 'L0'},
        ),
        const WorkEvent(
          eventId: 'e3',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 1200,
          type: 'tool.completed',
          payload: {'call_id': 'c1', 'status': 'completed', 'duration_ms': 40},
        ),
        const WorkEvent(
          eventId: 'e4',
          sessionId: 's1',
          turnId: 't1',
          seq: 4,
          tsMs: 1300,
          type: 'tool.started',
          payload: {'call_id': 'c2', 'kind': 'search', 'title': 'rg WorkNode', 'risk_level': 'L0'},
        ),
        const WorkEvent(
          eventId: 'e5',
          sessionId: 's1',
          turnId: 't1',
          seq: 5,
          tsMs: 1400,
          type: 'tool.completed',
          payload: {'call_id': 'c2', 'status': 'completed', 'duration_ms': 60},
        ),
        // Non-L0 shell command breaks the exploration group.
        const WorkEvent(
          eventId: 'e6',
          sessionId: 's1',
          turnId: 't1',
          seq: 6,
          tsMs: 1500,
          type: 'tool.started',
          payload: {'call_id': 'c3', 'kind': 'shell', 'title': 'flutter test', 'risk_level': 'L1'},
        ),
        const WorkEvent(
          eventId: 'e7',
          sessionId: 's1',
          turnId: 't1',
          seq: 7,
          tsMs: 1600,
          type: 'tool.output_delta',
          payload: {'call_id': 'c3', 'stream': 'stdout', 'chunk': 'All tests passed!\n'},
        ),
        const WorkEvent(
          eventId: 'e8',
          sessionId: 's1',
          turnId: 't1',
          seq: 8,
          tsMs: 1700,
          type: 'tool.completed',
          payload: {'call_id': 'c3', 'status': 'completed', 'exit_code': 0},
        ),
        // Another L0 read starts a second exploration group.
        const WorkEvent(
          eventId: 'e9',
          sessionId: 's1',
          turnId: 't1',
          seq: 9,
          tsMs: 1800,
          type: 'tool.started',
          payload: {'call_id': 'c4', 'kind': 'file_read', 'title': 'Read README.md', 'risk_level': 'L0'},
        ),
      ];

      // Shuffle order to verify deterministic reduction.
      final reversed = events.reversed.toList();
      final state = WorkEventReducer.reduce(reversed);

      expect(state.entries.length, 4);
      expect(state.entries[0], isA<UserPromptEntry>());
      expect(state.entries[1], isA<ExplorationGroupEntry>());
      expect(state.entries[2], isA<ToolCallEntry>());
      expect(state.entries[3], isA<ExplorationGroupEntry>());

      final firstGroup = (state.entries[1] as ExplorationGroupEntry).group;
      expect(firstGroup.calls.length, 2);
      expect(firstGroup.fileReadCount, 1);
      expect(firstGroup.searchCount, 1);
      expect(firstGroup.isRunning, isFalse);

      final shellCall = (state.entries[2] as ToolCallEntry).call;
      expect(shellCall.output, 'All tests passed!\n');
      expect(shellCall.exitCode, 0);

      final secondGroup = (state.entries[3] as ExplorationGroupEntry).group;
      expect(secondGroup.calls.length, 1);
      expect(secondGroup.isRunning, isTrue);
    });

    test('reduces plan, reasoning, message, approvals, diffs, preview ports, usage, terminal, and outbox', () {
      final events = <WorkEvent>[
        const WorkEvent(
          eventId: 'e1',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'r1',
          seq: 1,
          tsMs: 1000,
          type: 'reasoning.delta',
          payload: {'delta': 'Step 1 '},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'r1',
          seq: 2,
          tsMs: 1100,
          type: 'reasoning.completed',
          payload: {'text': 'Authoritative reasoning', 'duration_ms': 100},
        ),
        const WorkEvent(
          eventId: 'e3',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 1200,
          type: 'plan.updated',
          payload: {
            'steps': [
              {'id': 'p1', 'title': 'Edit file', 'status': 'completed'},
              {'id': 'p2', 'title': 'Run tests', 'status': 'in_progress'},
            ],
          },
        ),
        const WorkEvent(
          eventId: 'e4',
          sessionId: 's1',
          turnId: 't1',
          seq: 4,
          tsMs: 1300,
          type: 'approval.requested',
          payload: {
            'approval_id': 'apr-1',
            'kind': 'command',
            'risk_level': 'L3',
            'command': 'rm -rf /tmp/foo',
            'allowed_decisions': ['allow_once', 'allow_rule', 'deny'],
          },
        ),
        const WorkEvent(
          eventId: 'e5',
          sessionId: 's1',
          turnId: 't1',
          seq: 5,
          tsMs: 1400,
          type: 'file.diff_updated',
          payload: {
            'files': [
              {'path': 'lib/main.dart', 'status': 'M', 'additions': 12, 'deletions': 3},
            ],
            'blast_radius': {'touches_sensitive_paths': true, 'public_symbols_changed': 2, 'test_status': 'passing'},
          },
        ),
        const WorkEvent(
          eventId: 'e6',
          sessionId: 's1',
          turnId: 't1',
          seq: 6,
          tsMs: 1500,
          type: 'preview.port_detected',
          payload: {'preview_id': 'pv-1', 'port': 3000, 'framework_hint': 'vite', 'preview_url': '/p/tok123/'},
        ),
        WorkEvent(
          eventId: 'e7',
          sessionId: 's1',
          turnId: 't1',
          seq: 7,
          tsMs: 1600,
          type: 'terminal.chunk',
          payload: {'data_b64': base64Encode(utf8.encode('listening on :3000\n'))},
        ),
        const WorkEvent(
          eventId: 'e8',
          sessionId: 's1',
          turnId: 't1',
          seq: 8,
          tsMs: 1700,
          type: 'usage.metrics',
          payload: {'input_tokens': 500, 'output_tokens': 250, 'cached_tokens': 100, 'estimated_usd': 0.042},
        ),
        const WorkEvent(
          eventId: 'e9',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'm1',
          seq: 9,
          tsMs: 1800,
          type: 'message.delta',
          payload: {'delta': 'Done!'},
        ),
      ];

      final outbox = [
        const WorkOutboxItem(
          id: 'ob-1',
          sessionId: 's1',
          nodeId: 'n1',
          clientMsgId: 'offline-msg-1',
          kind: 'turn.start',
          payload: {'prompt': 'Follow up queued offline'},
          createdAtMs: 1900,
        ),
      ];

      final state = WorkEventReducer.reduce(events, pendingOutbox: outbox);

      expect(state.sessionState, WorkSessionState.waitingApproval);
      expect(state.planSteps.length, 2);
      expect(state.planSteps[1].status, WorkPlanStepStatus.inProgress);
      expect(state.pendingApprovals.length, 1);
      expect(state.pendingApprovals.single.requiresSlideToApprove, isTrue);
      // L3 invariant: allowRule is stripped even if server sent it.
      expect(state.pendingApprovals.single.allowedDecisions, isNot(contains(WorkApprovalDecision.allowRule)));
      expect(state.diffs.single.path, 'lib/main.dart');
      expect(state.openPreviewPorts.single.port, 3000);
      expect(state.totalInputTokens, 500);
      expect(state.totalOutputTokens, 250);
      expect(state.estimatedUsd, closeTo(0.042, 0.0001));
      expect(state.terminalOutput, 'listening on :3000\n');

      final reasoning = state.entries.whereType<ReasoningEntry>().single;
      expect(reasoning.text, 'Authoritative reasoning');
      expect(reasoning.completed, isTrue);

      final queued = state.entries.whereType<UserPromptEntry>().single;
      expect(queued.queuedOffline, isTrue);
      expect(queued.text, 'Follow up queued offline');

      // Resolving approval transitions state back to running.
      final afterResolve = WorkEventReducer.reduce([
        ...events,
        const WorkEvent(
          eventId: 'e10',
          sessionId: 's1',
          turnId: 't1',
          seq: 10,
          tsMs: 2000,
          type: 'approval.resolved',
          payload: {'approval_id': 'apr-1', 'decision': 'allow_once'},
        ),
      ]);
      expect(afterResolve.pendingApprovals, isEmpty);
      expect(afterResolve.sessionState, WorkSessionState.running);
    });

    test('session.snapshot_reset discards stale events prior to reset', () {
      final state = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'old-1',
          sessionId: 's1',
          seq: 1,
          tsMs: 100,
          type: 'message.completed',
          payload: {'text': 'Old history before compaction'},
        ),
        const WorkEvent(
          eventId: 'reset-1',
          sessionId: 's1',
          seq: 50,
          tsMs: 500,
          type: 'session.snapshot_reset',
          payload: {
            'state': 'idle',
            'total_input_tokens': 999,
            'plan_steps': [
              {'id': 's1', 'title': 'Reset step', 'status': 'completed'},
            ],
          },
        ),
        const WorkEvent(
          eventId: 'new-1',
          sessionId: 's1',
          seq: 51,
          tsMs: 600,
          type: 'message.completed',
          payload: {'text': 'Fresh message after reset'},
        ),
      ]);

      expect(state.entries.whereType<AssistantMessageEntry>().length, 1);
      expect(state.entries.whereType<AssistantMessageEntry>().single.text, 'Fresh message after reset');
      expect(state.totalInputTokens, 999);
      expect(state.planSteps.single.title, 'Reset step');
    });

    test('ignores empty system.notice, coalesces codex_retrying per turn, and clears on reply or completion', () {
      final events = <WorkEvent>[
        const WorkEvent(eventId: 'n-empty-1', sessionId: 's1', seq: 1, tsMs: 100, type: 'system.notice', payload: {}),
        const WorkEvent(
          eventId: 'n-empty-2',
          sessionId: 's1',
          seq: 2,
          tsMs: 110,
          type: 'system.notice',
          payload: {'message': '   ', 'severity': 'error'},
        ),
        const WorkEvent(
          eventId: 'n-retry-1',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 120,
          type: 'system.notice',
          payload: {'code': 'codex_retrying', 'message': 'Retrying 1/5'},
        ),
        const WorkEvent(
          eventId: 'n-retry-2',
          sessionId: 's1',
          turnId: 't1',
          seq: 4,
          tsMs: 130,
          type: 'system.notice',
          payload: {
            'will_retry': true,
            'error': {'message': 'Retrying 2/5'},
          },
        ),
      ];

      final retryingState = WorkEventReducer.reduce(events);
      final notices = retryingState.entries.whereType<SystemNoticeEntry>().toList();
      expect(notices.length, 1);
      expect(notices.single.message, 'Retrying 2/5');
      expect(notices.single.code, 'codex_retrying');

      final afterReply = WorkEventReducer.reduce([
        ...events,
        const WorkEvent(
          eventId: 'm1',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'item-1',
          seq: 5,
          tsMs: 140,
          type: 'message.delta',
          payload: {'delta': 'Recovered!'},
        ),
      ]);
      expect(afterReply.entries.whereType<SystemNoticeEntry>(), isEmpty);
      expect(afterReply.entries.whereType<AssistantMessageEntry>().single.text, 'Recovered!');

      // Also clears when turn.completed arrives with empty turnId.
      final afterComplete = WorkEventReducer.reduce([
        ...events,
        const WorkEvent(
          eventId: 'tc1',
          sessionId: 's1',
          seq: 6,
          tsMs: 150,
          type: 'turn.completed',
          payload: {'status': 'completed'},
        ),
      ]);
      expect(afterComplete.entries.whereType<SystemNoticeEntry>(), isEmpty);
      expect(afterComplete.sessionState, WorkSessionState.idle);
    });

    test('surfaces nested turn.completed error, handles map turn.failed, and ignores userMessage tool.completed', () {
      final state = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'r1',
          sessionId: 's1',
          turnId: 't1',
          seq: 1,
          tsMs: 100,
          type: 'system.notice',
          payload: {'code': 'codex_retrying', 'message': 'Retrying...'},
        ),
        const WorkEvent(
          eventId: 'um1',
          sessionId: 's1',
          turnId: 't1',
          seq: 2,
          tsMs: 110,
          type: 'tool.completed',
          payload: {
            'item': {'type': 'userMessage', 'text': 'hi'},
            'status': 'completed',
          },
        ),
        const WorkEvent(
          eventId: 'tc-fail',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 120,
          type: 'turn.completed',
          payload: {
            'turn': {
              'status': 'failed',
              'error': {'message': 'Upstream HTTP 404', 'additionalDetails': 'model not found'},
            },
          },
        ),
      ]);

      expect(state.sessionState, WorkSessionState.error);
      expect(state.entries.whereType<ToolCallEntry>(), isEmpty);
      final notice = state.entries.whereType<SystemNoticeEntry>().single;
      expect(notice.severity, 'error');
      expect(notice.message, 'Upstream HTTP 404 (model not found)');

      final failedState = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'tf1',
          sessionId: 's1',
          turnId: 't2',
          seq: 4,
          tsMs: 200,
          type: 'turn.failed',
          payload: {
            'turn': {
              'error': {'message': 'Nested turn failure'},
            },
          },
        ),
      ]);
      expect(failedState.sessionState, WorkSessionState.error);
      expect(failedState.entries.whereType<SystemNoticeEntry>().single.message, 'Nested turn failure');
    });

    test('unpacks session.snapshot_reset session and recent_events without double-counting tokens', () {
      final state = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'snap-1',
          sessionId: 's1',
          seq: 10,
          tsMs: 500,
          type: 'session.snapshot_reset',
          payload: {
            'session': {'state': 'idle', 'total_input_tokens': 300, 'total_output_tokens': 120},
            'recent_events': [
              {
                'event_id': 're1',
                'seq': 8,
                'ts_ms': 400,
                'turn_id': 't1',
                'type': 'turn.started',
                'payload': {'prompt': 'Restored prompt'},
              },
              {
                'event_id': 're2',
                'seq': 9,
                'ts_ms': 450,
                'turn_id': 't1',
                'type': 'usage.metrics',
                'payload': {'input_tokens': 100, 'output_tokens': 40},
              },
              {
                'event_id': 're3',
                'seq': 10,
                'ts_ms': 480,
                'turn_id': 't1',
                'item_id': 'm1',
                'type': 'message.completed',
                'payload': {'text': 'Restored answer'},
              },
            ],
          },
        ),
      ]);

      expect(state.entries.whereType<UserPromptEntry>().single.text, 'Restored prompt');
      expect(state.entries.whereType<AssistantMessageEntry>().single.text, 'Restored answer');
      expect(state.totalInputTokens, 300);
      expect(state.totalOutputTokens, 120);
      expect(state.lastSeq, 10);
    });

    test('deduplicates duplicate turn.started by turnId+text and by client_msg_id', () {
      final state = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'ts1',
          sessionId: 's1',
          turnId: 't1',
          seq: 1,
          tsMs: 100,
          type: 'turn.started',
          payload: {'prompt': 'hi', 'client_msg_id': 'cmsg-1'},
        ),
        const WorkEvent(
          eventId: 'ts2',
          sessionId: 's1',
          turnId: 't1',
          seq: 2,
          tsMs: 105,
          type: 'turn.started',
          payload: {'text': 'hi'},
        ),
        const WorkEvent(
          eventId: 'ts3',
          sessionId: 's1',
          turnId: 't1-alt',
          seq: 3,
          tsMs: 110,
          type: 'turn.started',
          payload: {'prompt': 'hi', 'client_msg_id': 'cmsg-1'},
        ),
        const WorkEvent(
          eventId: 'ts4',
          sessionId: 's1',
          turnId: 't2',
          seq: 4,
          tsMs: 120,
          type: 'turn.started',
          payload: {'prompt': '   '},
        ),
        const WorkEvent(
          eventId: 'ts5',
          sessionId: 's1',
          turnId: 't3',
          seq: 5,
          tsMs: 130,
          type: 'turn.started',
          payload: {'prompt': 'second prompt'},
        ),
      ]);

      final prompts = state.entries.whereType<UserPromptEntry>().map((e) => e.text).toList();
      expect(prompts, ['hi', 'second prompt']);
    });
  });

  group('Work modelRef helpers', () {
    const modelUuid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    final settings = AppSettings.initial().copyWith(
      providers: [
        ProviderConfig(
          id: 'prov-1',
          kind: ProviderKind.openai,
          name: 'OpenAI',
          apiKey: 'sk-x',
          baseUrl: 'https://api.openai.com/v1',
          models: [ModelConfig(id: modelUuid, modelId: 'gpt-5.3-codex', displayName: 'GPT-5.3 Codex')],
        ),
      ],
    );

    test('isUuidLike, canonicalWorkModelRef, resolveLocalModelId, and formatWorkModelLabel behave consistently', () {
      expect(isUuidLike(modelUuid), isTrue);
      expect(isUuidLike('gpt-5.3-codex'), isFalse);
      expect(isUuidLike('prov-1/gpt-5.3-codex'), isFalse);

      expect(canonicalWorkModelRef(settings, modelUuid), 'prov-1/gpt-5.3-codex');
      expect(canonicalWorkModelRef(settings, 'prov-1/$modelUuid'), 'prov-1/gpt-5.3-codex');
      expect(canonicalWorkModelRef(settings, 'other/$modelUuid'), 'prov-1/gpt-5.3-codex');
      expect(canonicalWorkModelRef(settings, 'prov-1/gpt-5.3-codex'), 'prov-1/gpt-5.3-codex');
      expect(
        canonicalWorkModelRef(settings, 'openrouter/anthropic/claude-3.7-sonnet'),
        'openrouter/anthropic/claude-3.7-sonnet',
      );

      expect(resolveLocalModelId(settings, 'prov-1/gpt-5.3-codex'), modelUuid);
      expect(resolveLocalModelId(settings, modelUuid), modelUuid);
      expect(resolveLocalModelId(settings, 'gpt-5.3-codex'), modelUuid);
      expect(resolveLocalModelId(settings, 'unknown/missing'), isNull);

      expect(formatWorkModelLabel(settings, 'prov-1/gpt-5.3-codex'), 'GPT-5.3 Codex');
      expect(formatWorkModelLabel(settings, modelUuid), 'GPT-5.3 Codex');
      expect(formatWorkModelLabel(settings, 'gpt-5.3-codex'), 'GPT-5.3 Codex');
      expect(formatWorkModelLabel(settings, 'other-dev/claude-sonnet-4'), 'claude-sonnet-4');
      expect(formatWorkModelLabel(settings, 'other-dev/$modelUuid'), 'other-dev/$modelUuid');
    });
  });

  group('WorkSystemNoticeCard', () {
    testWidgets('hides empty notices and shows retry pill with SelectableText', (tester) async {
      I18n.apply(AppLang.en);
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: Column(
              children: [
                WorkSystemNoticeCard(
                  entry: SystemNoticeEntry(id: 'e1', seq: 1, tsMs: 1, severity: 'error', message: '   '),
                ),
                WorkSystemNoticeCard(
                  entry: SystemNoticeEntry(
                    id: 'e2',
                    seq: 2,
                    tsMs: 2,
                    severity: 'warning',
                    code: 'codex_retrying',
                    message: 'Retrying upstream 2/5',
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.text('Retrying upstream 2/5'), findsOneWidget);
      expect(find.text('Retrying'), findsOneWidget);
      expect(find.text('Error'), findsNothing);
    });
  });
}
