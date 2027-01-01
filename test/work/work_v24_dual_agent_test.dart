import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_codex_sheets.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_node_switcher_popover.dart';
import 'package:mewhub/ui/work/work_nodes_page.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_server_deploy_page.dart';
import 'package:mewhub/ui/work/work_ssh_deploy_sheet.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _FakeSshSession implements SshSessionAdapter {
  _FakeSshSession();

  final StreamController<String> _stdoutCtrl = StreamController<String>();
  final StreamController<String> _stderrCtrl = StreamController<String>();
  bool closed = false;

  @override
  Stream<String> get stdout => _stdoutCtrl.stream;

  @override
  Stream<String> get stderr => _stderrCtrl.stream;

  @override
  Future<int> get exitCode => Future<int>.value(0);

  void emitStdout(String chunk) {
    if (!_stdoutCtrl.isClosed) _stdoutCtrl.add(chunk);
  }

  Future<void> finish() async {
    if (!_stdoutCtrl.isClosed) await _stdoutCtrl.close();
    if (!_stderrCtrl.isClosed) await _stderrCtrl.close();
  }

  @override
  Future<void> close() async {
    closed = true;
    await finish();
  }
}

class _FakeSshTransport implements SshTransportAdapter {
  _FakeSshTransport(this._handler);

  final Future<SshSessionAdapter> Function(WorkSshDeployConfig config, String command) _handler;
  final List<String> commands = [];
  bool closed = false;

  @override
  Future<SshSessionAdapter> connectAndExecute(WorkSshDeployConfig config, String command) {
    commands.add(command);
    return _handler(config, command);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _ScriptedDeployer extends WorkSshDeployer {
  _ScriptedDeployer({required this.onDeploy});

  final Stream<WorkSshDeployProgress> Function(
    WorkSshDeployConfig config,
    Future<void> Function(String pairUri, String? nodeName)? onPairUriReady,
  )
  onDeploy;

  bool cancelled = false;

  @override
  Stream<WorkSshDeployProgress> deploy(
    WorkSshDeployConfig config, {
    Future<void> Function(String pairUri, String? nodeName)? onPairUriReady,
    bool Function(String nodeId)? hasExistingSecret,
  }) => onDeploy(config, onPairUriReady);

  @override
  void cancel() {
    cancelled = true;
  }
}

class _RecordingWorkState extends WorkAppState {
  _RecordingWorkState({
    required super.store,
    required super.db,
    List<WorkNode> initialNodes = const [],
    this.packStatuses = const {},
    List<WorkSession> initialSessions = const [],
    this.activeNodeOverride,
  }) : _nodes = List<WorkNode>.from(initialNodes),
       _sessions = List<WorkSession>.from(initialSessions),
       _activeNodeId = activeNodeOverride ?? (initialNodes.isEmpty ? null : initialNodes.first.id);

  final List<WorkNode> _nodes;
  final List<WorkSession> _sessions;
  final String? activeNodeOverride;
  String? _activeNodeId;
  final Map<String, WorkPackStatus> packStatuses;

  final List<({String nodeId, bool force, String? targetVersion})> upgradeCalls = [];
  int checkUpdateCalls = 0;
  int refreshCapabilitiesCalls = 0;

  @override
  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(_nodes);

  @override
  List<WorkSession> get sessions => List<WorkSession>.unmodifiable(_sessions);

  @override
  String? get activeNodeId => _activeNodeId;

  @override
  WorkNode? get activeNode => _nodes.where((n) => n.id == _activeNodeId).firstOrNull;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 24;

  @override
  WorkPackStatus? packStatusFor(String nodeId) => packStatuses[nodeId];

  @override
  WorkUpdateProgress? updateProgressFor(String nodeId) => null;

  @override
  WorkVersionAssessment versionStatusFor(String nodeId) {
    final pack = packStatuses[nodeId];
    final node = _nodes.where((n) => n.id == nodeId).firstOrNull;
    return evaluateNodeVersionStatus(
      clientVersion: '2.4.0',
      serverVersion: pack?.currentVersion ?? node?.packVersion ?? '',
      cloudVersion: pack?.availableVersion ?? node?.availablePackVersion ?? '',
      minAppVersion: pack?.minAppVersion ?? '',
      lastCheckAtMs: pack?.lastCheckAtMs ?? 0,
      hasBeenChecked: pack?.hasBeenChecked ?? false,
    );
  }

  @override
  List<WorkSession> sessionsForNode(String nodeId) => _sessions.where((s) => s.nodeId == nodeId).toList();

  @override
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> fetchUpdatePolicy(String nodeId) async {
    final status =
        packStatuses[nodeId] ??
        WorkPackStatus(currentVersion: _nodes.where((n) => n.id == nodeId).firstOrNull?.packVersion ?? '');
    return (policy: status.policy ?? const WorkUpdatePolicy(), status: status);
  }

  @override
  Future<WorkPackStatus> checkNodeUpdate(String nodeId, {bool force = false, String? mirrorPrefix}) async {
    checkUpdateCalls++;
    return packStatuses[nodeId] ?? const WorkPackStatus(currentVersion: '2.4.0');
  }

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async => throw StateError('metrics unavailable');

  @override
  Future<WorkNodeCapabilities?> refreshNodeCapabilities(String nodeId) async {
    refreshCapabilitiesCalls++;
    return null;
  }

  @override
  Future<WorkUpgradeOutcome> triggerNodeUpgradeDetailed(
    String nodeId, {
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    upgradeCalls.add((nodeId: nodeId, force: force, targetVersion: targetVersion));
    return const WorkUpgradeOutcome(status: WorkUpgradeOutcomeStatus.upgraded, version: '2.4.0');
  }

  @override
  void selectNode(String nodeId) {
    _activeNodeId = nodeId;
    notifyListeners();
  }
}

Future<void> _waitFor(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  fail('Timed out waiting for condition');
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 15));
    if (predicate()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
  }
  await tester.pump();
  expect(predicate(), isTrue, reason: 'Timed out waiting for UI condition');
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 8]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory root;
  late SettingsStore store;
  late AppDatabase db;
  late AppState app;
  String clipboardText = '';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mewhub_v24_dual_agent_');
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
    clipboardText = '';

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<dynamic, dynamic>;
          clipboardText = (args['text'] as String?) ?? '';
          return null;
        }
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': clipboardText};
        }
        return null;
      },
    );
  });

  tearDown(() async {
    app.dispose();
    store.dispose();
    await store.flush();
    await db.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    for (var attempt = 0; attempt < 8; attempt++) {
      try {
        await root.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 7) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
    }
  });

  Widget wrap(Widget home, WorkAppState work, {bool dark = false, bool disableAnimations = true}) => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
      routes: {
        '/work/deploy': (_) => const WorkServerDeployPage(),
        '/work/pair': (_) => const WorkNodeConnectPage(),
        '/work/nodes': (_) => const WorkNodesPage(),
        '/settings': (_) => const Scaffold(body: Text('settings-route')),
        '/settings/mcp': (_) => const Scaffold(body: Text('mcp-route')),
        '/settings/storage': (_) => const Scaffold(body: Text('storage-route')),
        '/work/github': (_) => const Scaffold(body: Text('github-route')),
      },
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
        child: child!,
      ),
      home: home,
    ),
  );

  group('Version management & duplicate-update guard', () {
    test('evaluateNodeVersionStatus distinguishes unchecked, upToDate, and update available', () {
      final unchecked = evaluateNodeVersionStatus(
        clientVersion: '2.4.0',
        serverVersion: '2.4.0',
        cloudVersion: '',
        lastCheckAtMs: 0,
      );
      expect(unchecked.isUnchecked, isTrue);
      expect(unchecked.hasBeenChecked, isFalse);
      expect(unchecked.hasActualUpdate, isFalse);

      final upToDate = evaluateNodeVersionStatus(
        clientVersion: '2.4.0',
        serverVersion: '2.4.0',
        cloudVersion: '2.4.0',
        lastCheckAtMs: 1735275600000,
      );
      expect(upToDate.kind, WorkVersionMismatchKind.upToDate);
      expect(upToDate.hasBeenChecked, isTrue);
      expect(upToDate.isUnchecked, isFalse);
      expect(upToDate.hasActualUpdate, isFalse);

      final updateAvailable = evaluateNodeVersionStatus(
        clientVersion: '2.4.0',
        serverVersion: '2.3.0',
        cloudVersion: '2.4.0',
        lastCheckAtMs: 1735275600000,
      );
      expect(updateAvailable.hasActualUpdate, isTrue);
      expect(updateAvailable.canUpgradeServer, isTrue);
    });

    test(
      'triggerNodeUpgradeDetailed finishes immediately when server returns already_up_to_date without polling',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          var capabilitiesCallsAfterUpgrade = 0;
          var healthzCallsAfterUpgrade = 0;
          var upgradeCalled = false;
          var returnAlreadyUpToDate = true;
          bool? lastForceBody;
          WebSocket? serverWs;
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            await serverWs?.close();
            await server.close(force: true);
          });

          server.listen((req) async {
            if (req.uri.path == '/api/v1/ws') {
              serverWs = await WebSocketTransformer.upgrade(req);
              return;
            }
            if (req.uri.path == '/healthz') {
              if (upgradeCalled) healthzCallsAfterUpgrade++;
              req.response.write('ok');
              await req.response.close();
              return;
            }
            final bodyText = await utf8.decoder.bind(req).join();
            final body = bodyText.isEmpty ? <String, dynamic>{} : jsonDecode(bodyText) as Map<String, dynamic>;
            req.response.headers.contentType = ContentType.json;

            switch ('${req.method} ${req.uri.path}') {
              case 'GET /api/v1/node/capabilities':
                if (upgradeCalled) capabilitiesCallsAfterUpgrade++;
                req.response.write(
                  jsonEncode({
                    'node_id': 'n-guard',
                    'node_name': 'Guard Box',
                    'pack_version': '2.4.0',
                    'protocol_version': 1,
                    'pack_status': {
                      'current_version': '2.4.0',
                      'available_version': '2.4.0',
                      'update_available': false,
                      'last_check_at': 1735275600000,
                    },
                    'workspaces': const [],
                  }),
                );
              case 'POST /api/v1/admin/upgrade':
                upgradeCalled = true;
                lastForceBody = body['force'] as bool?;
                req.response.write(
                  jsonEncode(
                    returnAlreadyUpToDate
                        ? {
                            'ok': true,
                            'already_up_to_date': true,
                            'restarting': false,
                            'pack_status': {
                              'current_version': '2.4.0',
                              'available_version': '2.4.0',
                              'update_available': false,
                              'last_check_at': 1735275600000,
                            },
                          }
                        : {'ok': true, 'restarting': false, 'message': 'already up to date (queued)'},
                  ),
                );
              default:
                req.response.write(jsonEncode(const {}));
            }
            await req.response.close();
          });

          final keys = await generateDeviceKeys(deviceId: 'dev-guard');
          final work = WorkAppState(store: store, db: db);
          addTearDown(work.dispose);
          await work.saveNode(
            WorkNode(
              id: 'n-guard',
              name: 'Guard Box',
              address: '127.0.0.1',
              port: server.port,
              useTls: false,
              packVersion: '2.4.0',
              availablePackVersion: '2.4.1',
            ),
            secrets: WorkNodeSecrets(
              deviceId: keys.deviceId,
              deviceEd25519PrivB64: keys.ed25519PrivB64,
              deviceEd25519PubB64: keys.ed25519PubB64,
              accessToken: 'tok-guard',
            ),
          );
          work.setClientAppVersionForTest('2.4.0');
          await work.init(autoConnect: false);
          await work.connectNode('n-guard');
          await _waitFor(() => work.packStatusFor('n-guard') != null);

          final sw = Stopwatch()..start();
          final outcome = await work.triggerNodeUpgradeDetailed('n-guard', force: false);
          sw.stop();

          expect(lastForceBody, isFalse);
          expect(outcome.status, WorkUpgradeOutcomeStatus.alreadyUpToDate);
          expect(outcome.skippedRestart, isTrue);
          expect(sw.elapsedMilliseconds, lessThan(1500));
          expect(capabilitiesCallsAfterUpgrade, 0);
          expect(healthzCallsAfterUpgrade, 0);
          expect(work.updateProgressFor('n-guard')?.stage, 'updated');
          expect(work.lastUpgradeOutcomeFor('n-guard')?.status, WorkUpgradeOutcomeStatus.alreadyUpToDate);

          // Also verify restarting: false without already_up_to_date returns skippedRestart immediately.
          returnAlreadyUpToDate = false;
          final skipped = await work.triggerNodeUpgradeDetailed('n-guard', force: false);
          expect(skipped.status, WorkUpgradeOutcomeStatus.skippedRestart);
          expect(capabilitiesCallsAfterUpgrade, 0);
          expect(healthzCallsAfterUpgrade, 0);
        }, _DirectHttpOverrides());
      },
    );

    testWidgets('unchecked node shows 尚未检查远端更新 and 检查更新 with no active update button', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final node = WorkNode(
        id: 'n-unchecked',
        name: 'Fresh Codex Box',
        address: '10.0.0.5',
        port: 8443,
        packVersion: '2.4.0',
        codexVersion: '0.185.0',
        online: true,
      );
      final work = _RecordingWorkState(
        store: store,
        db: db,
        initialNodes: [node],
        packStatuses: const {
          'n-unchecked': WorkPackStatus(currentVersion: '2.4.0', availableVersion: '', lastCheckAtMs: 0),
        },
      );
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodeDetailPage(nodeId: 'n-unchecked'), work));
      await _pumpFrames(tester);

      final opsNav1 = find.byKey(const ValueKey('node-settings-nav-server-ops'));
      await tester.scrollUntilVisible(opsNav1, 250, scrollable: find.byType(Scrollable).first);
      await _pumpFrames(tester);
      await tester.tap(opsNav1);
      await _pumpFrames(tester);

      final scrollable = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('node-detail-version-mismatch-banner')),
        250,
        scrollable: scrollable,
      );
      await _pumpFrames(tester);

      expect(find.text('尚未检查远端更新'), findsOneWidget);
      expect(find.byKey(const ValueKey('node-detail-check-update-btn')), findsOneWidget);
      expect(find.text('检查更新'), findsOneWidget);
      expect(find.byKey(const ValueKey('node-detail-remote-upgrade-btn')), findsNothing);
      expect(find.text('手动更新服务器'), findsNothing);
      expect(find.text('v0.185.0'), findsOneWidget);
      expect(find.text('Codex CLI'), findsWidgets);

      final rollbackBtn = tester.widget<OutlinedButton>(find.byKey(const ValueKey('node-detail-rollback-btn')));
      expect(rollbackBtn.onPressed, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('already up-to-date Claude node shows 当前已是最新版本, Claude Code CLI version, and disables rollback', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final node = WorkNode(
        id: 'n-claude-latest',
        name: 'Claude Prod',
        address: '10.0.0.9',
        port: 8445,
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        packVersion: '2.4.0',
        claudeVersion: '2.1.40',
        agentCliVersion: '2.1.40',
        online: true,
      );
      final work = _RecordingWorkState(
        store: store,
        db: db,
        initialNodes: [node],
        packStatuses: {
          'n-claude-latest': WorkPackStatus(
            currentVersion: '2.4.0',
            availableVersion: '2.4.0',
            updateAvailable: false,
            agentKind: 'claude',
            claudeVersion: '2.1.40',
            lastCheckAtMs: DateTime(2026, 12, 28, 10, 0).millisecondsSinceEpoch,
          ),
        },
      );
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodeDetailPage(nodeId: 'n-claude-latest'), work));
      await _pumpFrames(tester);

      final opsNav2 = find.byKey(const ValueKey('node-settings-nav-server-ops'));
      await tester.scrollUntilVisible(opsNav2, 250, scrollable: find.byType(Scrollable).first);
      await _pumpFrames(tester);
      await tester.tap(opsNav2);
      await _pumpFrames(tester);

      final scrollable = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('node-detail-version-mismatch-banner')),
        250,
        scrollable: scrollable,
      );
      await _pumpFrames(tester);

      expect(find.text('当前已是最新版本'), findsOneWidget);
      expect(find.text('检查更新'), findsOneWidget);
      expect(find.byKey(const ValueKey('node-detail-remote-upgrade-btn')), findsNothing);
      expect(find.text('手动更新服务器'), findsNothing);
      expect(find.text('Claude Code'), findsWidgets);
      expect(find.text('v2.1.40'), findsOneWidget);

      final rollbackBtn = tester.widget<OutlinedButton>(find.byKey(const ValueKey('node-detail-rollback-btn')));
      expect(rollbackBtn.onPressed, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('update available uses force: false and force reinstall dialog strictly gates force: true', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final node = WorkNode(
        id: 'n-update',
        name: 'Upgradeable Box',
        address: '10.0.0.12',
        port: 8443,
        packVersion: '2.3.0',
        availablePackVersion: '2.4.0',
        codexVersion: '0.180.0',
        online: true,
      );
      final work = _RecordingWorkState(
        store: store,
        db: db,
        initialNodes: [node],
        packStatuses: {
          'n-update': WorkPackStatus(
            currentVersion: '2.3.0',
            availableVersion: '2.4.0',
            updateAvailable: true,
            previousVersion: '2.2.0',
            lastCheckAtMs: DateTime(2026, 12, 28, 10, 0).millisecondsSinceEpoch,
          ),
        },
      );
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodeDetailPage(nodeId: 'n-update'), work));
      await _pumpFrames(tester);

      final opsNav3 = find.byKey(const ValueKey('node-settings-nav-server-ops'));
      await tester.scrollUntilVisible(opsNav3, 250, scrollable: find.byType(Scrollable).first);
      await _pumpFrames(tester);
      await tester.tap(opsNav3);
      await _pumpFrames(tester);

      final scrollable = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('node-detail-remote-upgrade-btn')),
        250,
        scrollable: scrollable,
      );
      await _pumpFrames(tester);

      expect(find.text('发现新版本 v2.4.0'), findsOneWidget);
      expect(find.text('立即更新至 v2.4.0'), findsOneWidget);

      // Rollback is enabled when previousVersion is populated.
      final rollbackBtn = tester.widget<OutlinedButton>(find.byKey(const ValueKey('node-detail-rollback-btn')));
      expect(rollbackBtn.onPressed, isNotNull);

      // Primary update calls force: false.
      await tester.tap(find.byKey(const ValueKey('node-detail-remote-upgrade-btn')));
      await _pumpFrames(tester, 6);
      await tester.pump(const Duration(seconds: 4));
      await _pumpFrames(tester, 4);
      expect(work.upgradeCalls, hasLength(1));
      expect(work.upgradeCalls.single.force, isFalse);

      // Force reinstall opens confirmation dialog; cancel does NOT call upgrade.
      final forceBtn = find.byKey(const ValueKey('node-detail-force-reinstall-btn'));
      await tester.scrollUntilVisible(forceBtn, 200, scrollable: scrollable);
      await tester.ensureVisible(forceBtn);
      await _pumpFrames(tester, 6);
      await tester.tap(forceBtn);
      await _pumpFrames(tester, 6);
      expect(find.text('强制重新安装服务端？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _pumpFrames(tester, 6);
      expect(work.upgradeCalls, hasLength(1));

      // Confirming calls force: true.
      await tester.ensureVisible(forceBtn);
      await _pumpFrames(tester, 4);
      await tester.tap(forceBtn);
      await _pumpFrames(tester, 6);
      await tester.tap(find.text('确认强制重装'));
      await _pumpFrames(tester, 6);
      expect(work.upgradeCalls, hasLength(2));
      expect(work.upgradeCalls.last.force, isTrue);

      await tester.pump(const Duration(seconds: 4));
      expect(tester.takeException(), isNull);
    });
  });

  group('Standalone Server Deployment Center (WorkServerDeployPage)', () {
    test('SSH & script builders isolate Claude Code (--agent claude, :8445, no bare mewhubctl fallback)', () {
      expect(
        buildInstallCommand(agent: WorkDeployAgent.claude),
        'curl -fsSL $installScriptUrl | bash -s -- --agent claude --port 8445',
      );
      expect(buildManagementCommandsCheatSheet(agent: WorkDeployAgent.claude), contains('mewhubctl-claude'));

      const claudeCfg = WorkSshDeployConfig(host: '203.0.113.20', agent: WorkDeployAgent.claude);
      expect(claudeCfg.effectiveListenPort, 8445);
      final deployCmd = WorkSshDeployer.buildDeployCommand(claudeCfg);
      expect(deployCmd, contains('--agent claude'));
      expect(deployCmd, contains('--port 8445'));

      final claudePair = WorkSshDeployer.buildPairCommand(agent: WorkDeployAgent.claude);
      expect(claudePair, contains('/opt/mewhub-claude'));
      expect(claudePair, contains('mewhubctl-claude pair'));
      expect(claudePair, contains('--agent claude pair'));
      expect(claudePair, isNot(contains('&& mewhubctl pair)')));

      expect(workDeployPortConflictWarning(WorkDeployAgent.claude, 8443), isNotNull);
      expect(workDeployPortConflictWarning(WorkDeployAgent.claude, 8444), isNotNull);
      expect(workDeployPortConflictWarning(WorkDeployAgent.claude, 8445), isNull);
      expect(workDeployPortConflictWarning(WorkDeployAgent.codex, 8445), isNotNull);
      expect(workDeployPortConflictWarning(WorkDeployAgent.codex, 8446), isNotNull);
      expect(workDeployPortConflictWarning(WorkDeployAgent.codex, 8443), isNull);
    });

    test('SSH deployer falls back to mewhubctl --agent claude pair for Claude Code deployments', () async {
      const pairUri = 'mewhub://pair/v1?d=Y2xhdWRl';
      final sessions = <_FakeSshSession>[];
      final adapter = _FakeSshTransport((config, cmd) async {
        final s = _FakeSshSession();
        sessions.add(s);
        unawaited(
          Future<void>.microtask(() async {
            if (sessions.length == 1) {
              s.emitStdout('[mewhub-install] Installing Claude Code instance\n');
            } else {
              s.emitStdout('$pairUri\n');
            }
            await s.finish();
          }),
        );
        return s;
      });

      final deployer = WorkSshDeployer(adapterFactory: () => adapter);
      final events = await deployer
          .deploy(const WorkSshDeployConfig(host: '198.51.100.44', agent: WorkDeployAgent.claude))
          .toList();

      expect(adapter.commands, hasLength(2));
      expect(adapter.commands[0], contains('--agent claude --port 8445'));
      expect(adapter.commands[1], contains('--agent claude pair'));
      expect(adapter.commands[1], isNot(contains('&& mewhubctl pair)')));
      expect(events.last.stage, WorkSshDeployStage.completed);
      expect(events.last.extractedPairUri, pairUri);
    });

    testWidgets(
      'agent switch updates port/script, conflict warnings & reset chip work, and existing node banner displays',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final work = _RecordingWorkState(
          store: store,
          db: db,
          initialNodes: [
            WorkNode(
              id: 'existing-codex',
              name: 'Prod Codex',
              address: '203.0.113.10',
              port: 8443,
              agentKind: 'codex',
              online: true,
            ),
          ],
        );
        addTearDown(work.dispose);

        await tester.pumpWidget(wrap(const WorkServerDeployPage(), work));
        await _pumpFrames(tester);

        // Existing same-endpoint node banner appears for host:8443.
        await tester.enterText(find.byKey(const ValueKey('deploy-ssh-host-field')), '203.0.113.10');
        await _pumpFrames(tester);
        expect(find.byKey(const ValueKey('deploy-existing-node-banner')), findsOneWidget);

        // Switch to Manual tab to verify script & port auto-switch.
        await tester.tap(find.byKey(const ValueKey('deploy-mode-manual')));
        await _pumpFrames(tester);
        SelectableText cmdText() =>
            tester.widget<SelectableText>(find.byKey(const ValueKey('deploy-manual-command-text')));
        expect(cmdText().data, contains('--port 8443'));

        // Switch to Claude Code -> port auto-switches to 8445, script updates, same-endpoint banner clears.
        await tester.tap(find.byKey(const ValueKey('deploy-agent-claude-card')));
        await _pumpFrames(tester);
        String portField() =>
            tester.widget<TextField>(find.byKey(const ValueKey('deploy-listen-port-field'))).controller!.text;
        expect(portField(), '8445');
        expect(cmdText().data, contains('--agent claude'));
        expect(cmdText().data, contains('--port 8445'));
        expect(find.byKey(const ValueKey('deploy-existing-node-banner')), findsNothing);

        // Manually setting Claude port to 8443 triggers conflict warning and reset chip.
        await tester.enterText(find.byKey(const ValueKey('deploy-listen-port-field')), '8443');
        await _pumpFrames(tester);
        expect(find.textContaining('8443'), findsWidgets);
        expect(find.textContaining('Codex CLI'), findsWidgets);
        expect(find.byKey(const ValueKey('deploy-reset-port-btn')), findsOneWidget);

        // Switching back to Codex preserves manual override 8443 (wait: reset chip hides when equal to default 8443).
        await tester.enterText(find.byKey(const ValueKey('deploy-listen-port-field')), '8444');
        await _pumpFrames(tester);
        expect(find.textContaining('8444'), findsWidgets);

        await tester.tap(find.byKey(const ValueKey('deploy-reset-port-btn')));
        await _pumpFrames(tester);
        expect(portField(), '8445');
        expect(find.byKey(const ValueKey('deploy-reset-port-btn')), findsNothing);

        // Switch to Codex and enter 8445 -> shows Claude Code conflict warning.
        await tester.tap(find.byKey(const ValueKey('deploy-agent-codex-card')));
        await _pumpFrames(tester);
        expect(portField(), '8443');
        await tester.enterText(find.byKey(const ValueKey('deploy-listen-port-field')), '8445');
        await _pumpFrames(tester);
        expect(find.textContaining('8445'), findsWidgets);
        expect(find.textContaining('Claude Code'), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('deploy-continue-other-agent-btn flips agent, resets port, and preserves SSH credentials', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      WorkSshDeployConfig? lastConfig;
      final work = _RecordingWorkState(store: store, db: db);
      addTearDown(work.dispose);

      await tester.pumpWidget(
        wrap(
          WorkServerDeployPage(
            deployerFactory: () => _ScriptedDeployer(
              onDeploy: (config, onPairUriReady) {
                lastConfig = config;
                return Stream<WorkSshDeployProgress>.fromIterable([
                  WorkSshDeployProgress(
                    stage: WorkSshDeployStage.completed,
                    progress: 1.0,
                    statusText: 'Done',
                    logLines: ['Installed ${config.agent.displayName} on :${config.effectiveListenPort}'],
                  ),
                ]);
              },
            ),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);

      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-host-field')), '203.0.113.42');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-port-field')), '2222');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-user-field')), 'ubuntu');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-nodename-field')), 'First Codex');
      await tester.enterText(find.byKey(const ValueKey('deploy-ssh-password-field')), 'secret-pw');
      // Enter optional domain before first deploy to verify _continueWithOtherAgent clears it (P1 #7).
      final advToggle = find.byKey(const ValueKey('deploy-advanced-toggle'));
      await tester.ensureVisible(advToggle);
      await _pumpFrames(tester, 4);
      await tester.tap(advToggle);
      await _pumpFrames(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('deploy-domain-field')), 'codex.example.com');
      await _pumpFrames(tester, 2);

      final startBtn = find.byKey(const ValueKey('deploy-ssh-start-btn'));
      await tester.scrollUntilVisible(startBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(startBtn);
      await _pumpFrames(tester, 4);
      await tester.tap(startBtn);
      await _pumpUntil(tester, () => find.byKey(const ValueKey('deploy-success-card')).evaluate().isNotEmpty);

      expect(lastConfig?.agent, WorkDeployAgent.codex);
      expect(lastConfig?.effectiveListenPort, 8443);
      expect(lastConfig?.domain, 'codex.example.com');

      final continueBtn = find.byKey(const ValueKey('deploy-continue-other-agent-btn'));
      await tester.scrollUntilVisible(continueBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(continueBtn);
      await _pumpFrames(tester, 6);
      await tester.tap(continueBtn);
      await _pumpFrames(tester, 6);

      expect(find.byKey(const ValueKey('deploy-success-card')), findsNothing);
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('deploy-ssh-host-field'))).controller!.text,
        '203.0.113.42',
      );
      expect(tester.widget<TextField>(find.byKey(const ValueKey('deploy-ssh-port-field'))).controller!.text, '2222');
      expect(tester.widget<TextField>(find.byKey(const ValueKey('deploy-ssh-user-field'))).controller!.text, 'ubuntu');
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('deploy-ssh-password-field'))).controller!.text,
        'secret-pw',
      );
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('deploy-ssh-nodename-field'))).controller!.text,
        isEmpty,
      );

      // Re-run deploy -> verifies agent flipped to Claude Code, port reset to 8445, domain cleared!
      await tester.scrollUntilVisible(startBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(startBtn);
      await _pumpFrames(tester, 6);
      await tester.tap(startBtn);
      await _pumpUntil(tester, () => find.byKey(const ValueKey('deploy-success-card')).evaluate().isNotEmpty);
      expect(lastConfig?.agent, WorkDeployAgent.claude);
      expect(lastConfig?.effectiveListenPort, 8445);
      expect(lastConfig?.domain, isEmpty);
      await tester.pump(const Duration(seconds: 4));
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkServerDeployPage has zero overflow at 320x700 dark, 360x800, and 1280x800 across SSH & Manual', (
      tester,
    ) async {
      final work = _RecordingWorkState(store: store, db: db);
      addTearDown(work.dispose);

      for (final cfg in [
        (size: const Size(320, 700), dark: true, mode: WorkDeployMode.ssh),
        (size: const Size(320, 700), dark: true, mode: WorkDeployMode.manual),
        (size: const Size(360, 800), dark: false, mode: WorkDeployMode.ssh),
        (size: const Size(360, 800), dark: false, mode: WorkDeployMode.manual),
        (size: const Size(1280, 800), dark: true, mode: WorkDeployMode.ssh),
        (size: const Size(1280, 800), dark: false, mode: WorkDeployMode.manual),
      ]) {
        tester.view.physicalSize = cfg.size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(size: cfg.size, disableAnimations: true),
            child: wrap(
              WorkServerDeployPage(
                args: WorkServerDeployArgs(initialAgent: WorkDeployAgent.claude, initialMode: cfg.mode),
              ),
              work,
              dark: cfg.dark,
            ),
          ),
        );
        await _pumpFrames(tester);
        expect(tester.takeException(), isNull, reason: 'Overflow on $cfg');
        await tester.pumpWidget(const SizedBox.shrink());
        await _pumpFrames(tester, 4);
      }
      tester.view.reset();
    });
  });

  group('Multi-instance same-IP nodes & Connect flow', () {
    test('applyWorkNodePort handles bare IP, IP:port, https URL, and IPv6 brackets', () {
      expect(applyWorkNodePort('10.0.0.8', 8445), '10.0.0.8:8445');
      expect(applyWorkNodePort('10.0.0.8:8443', 8445), '10.0.0.8:8445');
      expect(applyWorkNodePort('https://vps.example.com:8443', 8445), 'https://vps.example.com:8445');
      expect(applyWorkNodePort('https://vps.example.com', 8443), 'https://vps.example.com:8443');
      expect(applyWorkNodePort('[2001:db8::1]:8443', 8445), '[2001:db8::1]:8445');
      expect(applyWorkNodePort('[2001:db8::1]', 8445), '[2001:db8::1]:8445');
      expect(applyWorkNodePort('2001:db8::1', 8443), '[2001:db8::1]:8443');
      expect(applyWorkNodePort('   ', 8443), '');
    });

    test('pair URI round-trips agent_kind: claude and engine_id: claude-code', () {
      final uri = buildPairUri(
        const WorkPairPayload(
          nodeId: 'claude-node-1',
          nodeName: 'Tokyo Claude',
          address: '10.20.30.40',
          port: 8445,
          accessSecret: 'mew_secret_claude',
          agentKind: 'claude',
          engineId: 'claude-code',
        ),
      );
      final parsed = parsePairUri(uri);
      expect(parsed.agentKind, 'claude');
      expect(parsed.engineId, 'claude-code');
      expect(parsed.resolvedAgentKind, 'claude');
      expect(parsed.resolvedEngineId, 'claude-code');
      expect(parsed.port, 8445);
    });

    testWidgets('same-IP Codex (:8443) and Claude (:8445) render distinctly in WorkNodesPage & popover', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final codexNode = WorkNode(
        id: 'n-codex',
        name: 'Shared VPS A',
        address: '10.20.30.40',
        port: 8443,
        agentKind: 'codex',
        defaultEngineId: 'codex-appserver',
        online: true,
        latencyMs: 22,
      );
      final claudeNode = WorkNode(
        id: 'n-claude',
        name: 'Shared VPS B',
        address: '10.20.30.40',
        port: 8445,
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        online: true,
        latencyMs: 25,
      );
      final work = _RecordingWorkState(store: store, db: db, initialNodes: [codexNode, claudeNode]);
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodesPage(), work));
      await _pumpFrames(tester);

      expect(find.byKey(const ValueKey('work-node-card-n-codex')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-node-card-n-claude')), findsOneWidget);
      expect(find.text('Codex CLI'), findsOneWidget);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('10.20.30.40:8443'), findsOneWidget);
      expect(find.text('10.20.30.40:8445'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  key: const ValueKey('open-pop'),
                  onPressed: () => unawaited(
                    showWorkNodeSwitcherPopover(ctx, anchorRect: const Rect.fromLTWH(20, 80, 220, 40), work: work),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const ValueKey('open-pop')));
      await _pumpFrames(tester);

      expect(find.byKey(const ValueKey('work-node-popover-item-n-codex')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-node-popover-item-n-claude')), findsOneWidget);
      expect(find.textContaining('10.20.30.40:8443'), findsWidgets);
      expect(find.textContaining('10.20.30.40:8445'), findsWidgets);
      expect(find.text('Codex CLI'), findsWidgets);
      expect(find.text('Claude Code'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkNodeConnectPage previews Claude Code pair URI and quick port chips rewrite endpoints cleanly', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      clipboardText = buildPairUri(
        const WorkPairPayload(
          nodeId: 'pair-claude',
          nodeName: 'Claude Tokyo',
          address: '10.20.30.40',
          port: 8445,
          certPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
          certPinShort: 'B576-AF95-FD53-D37C',
          accessSecret: 'mew_live_claude',
          agentKind: 'claude',
          engineId: 'claude-code',
        ),
      );
      final work = _RecordingWorkState(store: store, db: db);
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodeConnectPage(), work));
      await _pumpFrames(tester);

      await tester.tap(find.byKey(const ValueKey('work-connect-paste-uri-btn')));
      await _pumpFrames(tester);

      expect(find.byKey(const ValueKey('work-connect-pinned-fp-badge')), findsOneWidget);
      expect(find.text('Claude Code'), findsWidgets);
      expect(find.text('10.20.30.40:8445'), findsWidgets);

      final addrFinder = find.byKey(const ValueKey('work-connect-address-field'));
      final addrCtrl = tester.widget<TextField>(addrFinder).controller!;

      for (final sample in [
        (input: '10.20.30.40', port8443: '10.20.30.40:8443', port8445: '10.20.30.40:8445'),
        (input: '10.20.30.40:9443', port8443: '10.20.30.40:8443', port8445: '10.20.30.40:8445'),
        (
          input: 'https://edge.example.com:9443',
          port8443: 'https://edge.example.com:8443',
          port8445: 'https://edge.example.com:8445',
        ),
        (input: '[2001:db8::1]:8443', port8443: '[2001:db8::1]:8443', port8445: '[2001:db8::1]:8445'),
      ]) {
        await tester.enterText(addrFinder, sample.input);
        await _pumpFrames(tester, 2);
        await tester.tap(find.byKey(const ValueKey('work-connect-port-8445')));
        await _pumpFrames(tester, 2);
        expect(addrCtrl.text, sample.port8445, reason: 'chip 8445 on ${sample.input}');
        await tester.tap(find.byKey(const ValueKey('work-connect-port-8443')));
        await _pumpFrames(tester, 2);
        expect(addrCtrl.text, sample.port8443, reason: 'chip 8443 on ${sample.input}');
      }

      await tester.pump(const Duration(seconds: 4));
      expect(tester.takeException(), isNull);
    });
  });

  group('Per-node dynamic chat dispatch', () {
    test('slash registries adapt between 17 Codex commands and 18 Claude commands', () {
      expect(kWorkNativeSlashCommands, hasLength(17));
      expect(kWorkClaudeSlashCommands, hasLength(18));
      expect(kWorkNativeSlashCommands.any((c) => c.name == 'ps'), isTrue);
      expect(kWorkClaudeSlashCommands.any((c) => c.name == 'ps'), isFalse);
      expect(kWorkClaudeSlashCommands.any((c) => c.name == 'clear'), isTrue);
      expect(kWorkClaudeSlashCommands.any((c) => c.name == 'doctor'), isTrue);
      expect(kWorkClaudeSlashCommands.any((c) => c.name == 'cost'), isTrue);
      expect(
        kWorkNativeSlashCommands.firstWhere((c) => c.id == WorkSlashCommandId.init).titleEn,
        contains('AGENTS.md'),
      );
      expect(
        kWorkClaudeSlashCommands.firstWhere((c) => c.id == WorkSlashCommandId.init).titleEn,
        contains('CLAUDE.md'),
      );

      expect(workSlashCommandsForEngine('claude-code'), equals(kWorkClaudeSlashCommands));
      expect(workSlashCommandsForEngine('codex-appserver'), equals(kWorkNativeSlashCommands));
      expect(filterWorkSlashCommands('doc', engineId: 'claude-code').first.id, WorkSlashCommandId.doctor);
      expect(filterWorkSlashCommands('doc', engineId: 'codex-appserver'), isEmpty);
      expect(filterWorkSlashCommands('ps', engineId: 'claude-code').any((c) => c.id == WorkSlashCommandId.ps), isFalse);
      expect(filterWorkSlashCommands('ps', engineId: 'codex-appserver').first.id, WorkSlashCommandId.ps);
      expect(parseWorkSlashInput('/clear', engineId: 'claude-code').command?.id, WorkSlashCommandId.newSession);
      expect(parseWorkSlashInput('/doctor', engineId: 'claude-code').command?.id, WorkSlashCommandId.doctor);
      expect(parseWorkSlashInput('/cost', engineId: 'claude-code').command?.id, WorkSlashCommandId.cost);
    });

    testWidgets('switching Codex <-> Claude nodes updates header, empty stage, palette & /init prompt', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final sentPolicies = <String>[];
      final sentPrompts = <String, List<String>>{'n-codex': [], 'n-claude': []};
      final createdSessions = <String, List<Map<String, dynamic>>>{'n-codex': [], 'n-claude': []};
      final sockets = <WebSocket>[];
      final servers = <HttpServer>[];

      Future<HttpServer> startMockNode(String nodeId, String agentKind, String engineId, String cliVer) async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        servers.add(server);
        server.listen((req) async {
          if (req.uri.path == '/api/v1/ws') {
            final ws = await WebSocketTransformer.upgrade(req);
            sockets.add(ws);
            ws.listen((raw) {
              if (raw is! String) return;
              final frame = jsonDecode(raw) as Map<String, dynamic>;
              final id = frame['id'];
              final method = frame['method'] as String?;
              if (method == 'turn.start') {
                final params = (frame['params'] as Map<String, dynamic>?) ?? const {};
                final prompt = (params['prompt'] as String?) ?? (params['input'] as String?) ?? '';
                sentPrompts[nodeId]!.add(prompt);
                sentPolicies.add(params['approval_policy'] as String);
              }
              if (id != null && ws.closeCode == null && ws.readyState == WebSocket.open) {
                try {
                  ws.add(jsonEncode({'type': 'rpc.result', 'id': id, 'ok': true, 'result': const {}}));
                } on StateError {
                  // Ignore late acks during test teardown.
                }
              }
            });
            return;
          }
          final bodyText = await utf8.decoder.bind(req).join();
          final body = bodyText.isEmpty ? <String, dynamic>{} : jsonDecode(bodyText) as Map<String, dynamic>;
          req.response.persistentConnection = false;
          req.response.headers.contentType = ContentType.json;
          switch ('${req.method} ${req.uri.path}') {
            case 'GET /api/v1/node/capabilities':
              req.response.write(
                jsonEncode({
                  'node_id': nodeId,
                  'node_name': nodeId,
                  'pack_version': '2.4.0',
                  'agent_kind': agentKind,
                  'default_engine_id': engineId,
                  'codex_version': agentKind == 'codex' ? cliVer : '',
                  'claude_version': agentKind == 'claude' ? cliVer : '',
                  'agent_cli_version': cliVer,
                  'workspaces': const [],
                }),
              );
            case 'POST /api/v1/sessions':
              final session = <String, dynamic>{
                'session_id': 'sess-$nodeId',
                'node_id': nodeId,
                'workspace_id': body['workspace_id'] ?? '',
                'title': body['title'] ?? '',
                'engine_id': body['engine_id'] ?? engineId,
              };
              createdSessions[nodeId]!
                ..removeWhere((s) => s['session_id'] == session['session_id'])
                ..add(session);
              req.response.write(jsonEncode(session));
            case 'GET /api/v1/sessions':
              req.response.write(jsonEncode({'sessions': createdSessions[nodeId]!}));
            case 'GET /api/v1/workspaces':
              req.response.write(jsonEncode({'workspaces': const []}));
            default:
              req.response.write(jsonEncode(const {}));
          }
          await req.response.close();
        });
        return server;
      }

      await HttpOverrides.runWithHttpOverrides(() async {
        late HttpServer codexServer;
        late HttpServer claudeServer;
        late WorkAppState work;
        late WorkDeviceKeys keys;

        await tester.runAsync(() async {
          codexServer = await startMockNode('n-codex', 'codex', 'codex-appserver', '0.185.0');
          claudeServer = await startMockNode('n-claude', 'claude', 'claude-code', '2.1.40');
          keys = await generateDeviceKeys(deviceId: 'dev-dispatch');
          work = WorkAppState(store: store, db: db);
          work.setClientAppVersionForTest('2.4.0');
          await work.saveNode(
            WorkNode(
              id: 'n-codex',
              name: 'Dual Box',
              address: '127.0.0.1',
              port: codexServer.port,
              useTls: false,
              agentKind: 'codex',
              defaultEngineId: 'codex-appserver',
              packVersion: '2.4.0',
              codexVersion: '0.185.0',
            ),
            secrets: WorkNodeSecrets(
              deviceId: keys.deviceId,
              deviceEd25519PrivB64: keys.ed25519PrivB64,
              deviceEd25519PubB64: keys.ed25519PubB64,
              accessToken: 'tok-codex',
            ),
          );
          await work.saveNode(
            WorkNode(
              id: 'n-claude',
              name: 'Dual Box',
              address: '127.0.0.1',
              port: claudeServer.port,
              useTls: false,
              agentKind: 'claude',
              defaultEngineId: 'claude-code',
              packVersion: '2.4.0',
              claudeVersion: '2.1.40',
              agentCliVersion: '2.1.40',
            ),
            secrets: WorkNodeSecrets(
              deviceId: keys.deviceId,
              deviceEd25519PrivB64: keys.ed25519PrivB64,
              deviceEd25519PubB64: keys.ed25519PubB64,
              accessToken: 'tok-claude',
            ),
          );
          await work.init(autoConnect: false);
          work.selectNode('n-codex');
          await work.connectNode('n-codex');
          await work.createSession(nodeId: 'n-codex', workspacePath: 'ws-1', title: 'Codex Session');
          await Future<void>.delayed(const Duration(milliseconds: 80));
        });
        addTearDown(() async {
          work.dispose();
          for (final ws in sockets) {
            await ws.close();
          }
          for (final s in servers) {
            await s.close(force: true);
          }
        });

        work.setMode(AppWorkspaceMode.work);
        await tester.pumpWidget(wrap(const WorkPage(), work));
        await _pumpFrames(tester, 12);

        // Codex CLI header & empty-stage pill
        expect(find.textContaining('Dual Box · Codex CLI'), findsOneWidget);
        expect(find.text('Codex CLI 0.185.0'), findsOneWidget);

        // Codex slash palette shows /ps, omits /doctor and /cost
        await tester.tap(find.byKey(const ValueKey('work-composer-slash')));
        await _pumpFrames(tester);
        expect(find.text('Codex CLI 快捷指令'), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-ps')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-doctor')), findsNothing);
        expect(find.byKey(const ValueKey('work-slash-item-cost')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('work-composer-slash')));
        await _pumpFrames(tester);

        // Keep the original /init in the event ledger. The worker selects the project file.
        await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/init');
        await _pumpFrames(tester, 4);
        await tester.tap(find.byKey(const ValueKey('work-composer-send')));
        await _pumpUntil(tester, () => sentPrompts['n-codex']!.isNotEmpty);
        expect(sentPrompts['n-codex']!.single, '/init');
        final priorPolicy = work.activeSessionController!.session.approvalPolicy;
        final input = find.byKey(const ValueKey('work-composer-input'));
        await tester.enterText(input, '/plan');
        await _pumpFrames(tester, 2);
        await tester.tap(find.byKey(const ValueKey('work-composer-send')));
        await _pumpFrames(tester, 4);
        expect(tester.widget<TextField>(input).controller!.text, '/plan ');
        expect(sentPrompts['n-codex'], ['/init']);
        expect(work.activeSessionController!.session.approvalPolicy, priorPolicy);
        await tester.enterText(input, '/plan update the UI');
        await _pumpFrames(tester, 2);
        await tester.tap(find.byKey(const ValueKey('work-composer-send')));
        await _pumpUntil(tester, () => sentPrompts['n-codex']!.length == 2);
        expect(sentPrompts['n-codex']!.last, '/plan update the UI');
        expect(sentPolicies.last, priorPolicy.wire);
        expect(work.activeSessionController!.session.approvalPolicy, priorPolicy);

        // Switch active node to Claude Code, connect it, and start fresh empty session
        await tester.runAsync(() async {
          work.selectNode('n-claude');
          await work.connectNode('n-claude');
          await work.createSession(nodeId: 'n-claude', workspacePath: 'ws-2', title: 'Claude Session');
          await Future<void>.delayed(const Duration(milliseconds: 80));
        });
        await _pumpFrames(tester, 12);

        // Claude Code header & empty-stage pill
        expect(find.textContaining('Dual Box · Claude Code'), findsOneWidget);
        expect(find.text('Claude Code 2.1.40'), findsOneWidget);

        // Claude slash palette shows /clear, /doctor, /cost, omits /ps
        await tester.tap(find.byKey(const ValueKey('work-composer-slash')));
        await _pumpFrames(tester);
        expect(find.text('Claude Code 快捷指令'), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-clear')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-doctor')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-cost')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-slash-item-ps')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('work-composer-slash')));
        await _pumpFrames(tester);

        // Typing /ps on Claude Code surfaces inline Codex-only hint.
        await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/ps');
        await _pumpFrames(tester, 4);
        expect(find.byKey(const ValueKey('work-slash-codex-only-hint')), findsOneWidget);

        // Claude Code gets the same raw command.
        await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/init');
        await _pumpFrames(tester, 2);
        await tester.tap(find.byKey(const ValueKey('work-composer-send')));
        await _pumpUntil(tester, () => sentPrompts['n-claude']!.isNotEmpty);
        expect(sentPrompts['n-claude']!.single, '/init');
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
        await _pumpFrames(tester, 4);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await _pumpFrames(tester, 2);
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          await work.disconnectNode('n-codex');
          await work.disconnectNode('n-claude');
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 31));
      }, _DirectHttpOverrides());
    });

    testWidgets('showWorkAgentDoctorSheet and showWorkSessionCostSheet render cleanly on 320x700 dark & 1280x800', (
      tester,
    ) async {
      final claudeNode = WorkNode(
        id: 'n-claude-doc',
        name: 'Claude Box',
        address: '10.20.30.40',
        port: 8445,
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        packVersion: '2.4.0',
        claudeVersion: '2.1.40',
        agentCliVersion: '2.1.40',
        online: true,
      );
      final session = WorkSession(
        id: 's-cost',
        nodeId: 'n-claude-doc',
        workspacePath: 'ws-1',
        title: 'Cost Check',
        totalInputTokens: 12000,
        totalOutputTokens: 3500,
        estimatedUsd: 0.425,
      );
      final work = _RecordingWorkState(store: store, db: db, initialNodes: [claudeNode], initialSessions: [session]);
      addTearDown(work.dispose);

      for (final cfg in [(size: const Size(320, 700), dark: true), (size: const Size(1280, 800), dark: false)]) {
        tester.view.physicalSize = cfg.size;
        tester.view.devicePixelRatio = 1;

        await tester.pumpWidget(
          wrap(
            Builder(
              builder: (ctx) => Scaffold(
                body: Column(
                  children: [
                    ElevatedButton(
                      key: const ValueKey('open-doc'),
                      onPressed: () => unawaited(
                        showWorkAgentDoctorSheet(
                          ctx,
                          work: work,
                          node: claudeNode,
                          engine: WorkCodingEngine.claudeCode,
                          syncedProviderCount: 2,
                          configuredMcpIds: const ['mcp-1'],
                        ),
                      ),
                      child: const Text('Doctor'),
                    ),
                    ElevatedButton(
                      key: const ValueKey('open-cost'),
                      onPressed: () => unawaited(
                        showWorkSessionCostSheet(
                          ctx,
                          work: work,
                          node: claudeNode,
                          engine: WorkCodingEngine.claudeCode,
                          controller: WorkSessionController(session: session, db: db, transportProvider: () => null),
                          modelLabel: 'claude-sonnet-4-5',
                          providerRoute: 'Anthropic Vault Bridge',
                        ),
                      ),
                      child: const Text('Cost'),
                    ),
                  ],
                ),
              ),
            ),
            work,
            dark: cfg.dark,
          ),
        );
        await _pumpFrames(tester);

        await tester.tap(find.byKey(const ValueKey('open-doc')));
        await _pumpFrames(tester);
        expect(find.byKey(const ValueKey('work-doctor-sheet')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-doctor-refresh-btn')), findsOneWidget);
        expect(find.textContaining('Claude Code'), findsWidgets);
        expect(find.textContaining('10.20.30.40:8445'), findsWidgets);
        expect(find.textContaining('ANTHROPIC_BASE_URL'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'doctor overflow at $cfg');
        Navigator.of(tester.element(find.byKey(const ValueKey('work-doctor-sheet')))).pop();
        await _pumpFrames(tester);

        await tester.tap(find.byKey(const ValueKey('open-cost')));
        await _pumpFrames(tester);
        expect(find.byKey(const ValueKey('work-cost-sheet')), findsOneWidget);
        expect(find.textContaining('claude-sonnet-4-5'), findsWidgets);
        expect(find.textContaining('0.425'), findsWidgets);
        expect(tester.takeException(), isNull, reason: 'cost overflow at $cfg');
        Navigator.of(tester.element(find.byKey(const ValueKey('work-cost-sheet')))).pop();
        await _pumpFrames(tester);
      }
      tester.view.reset();
    });
  });

  group('v2.4.0 polish & edge-case regressions (#33)', () {
    test('non-semver source builds are never flagged outdated and format cleanly without double v', () {
      final src = evaluateNodeVersionStatus(
        clientVersion: '2.4.0',
        serverVersion: 'source-abc1234',
        cloudVersion: '2.4.0',
        lastCheckAtMs: 1735275600000,
      );
      expect(src.kind, WorkVersionMismatchKind.unknown);
      expect(src.hasActualUpdate, isFalse);
      expect(src.canUpgradeServer, isFalse);
      expect(formatCleanWorkVersion('source-abc1234'), 'source-abc1234');
      expect(formatCleanWorkVersion('vv2.4.0'), 'v2.4.0');
      expect(formatCleanWorkVersion('2.4.0.0'), 'v2.4.0');
    });

    test('Claude pack/capabilities never fall back to codexVersion when Claude version is empty', () {
      const pack = WorkPackStatus(
        currentVersion: '2.4.0',
        agentKind: 'claude',
        codexVersion: '0.180.0',
        claudeVersion: '',
      );
      expect(pack.effectiveAgentCliVersion, isEmpty);

      const caps = WorkNodeCapabilities(
        nodeId: 'n1',
        nodeName: 'Claude',
        packVersion: '2.4.0',
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        codexVersion: '0.180.0',
        claudeVersion: '',
        packStatus: pack,
      );
      expect(caps.effectiveAgentCliVersion, isEmpty);
    });

    test('WorkSshDeployer.formatActionableError maps auth, network, npm, and sudo failures', () {
      expect(
        WorkSshDeployer.formatActionableError('Authentication failed', exitCode: null),
        anyOf(contains('密码'), contains('password'), contains('密钥')),
      );
      expect(
        WorkSshDeployer.formatActionableError('Connection refused', exitCode: null),
        anyOf(contains('22'), contains('防火墙'), contains('firewall')),
      );
      expect(
        WorkSshDeployer.formatActionableError('sudo: a password is required', exitCode: 1),
        anyOf(contains('sudo'), contains('root')),
      );
      expect(
        WorkSshDeployer.formatActionableError('npm ERR! ETIMEDOUT', exitCode: 1),
        anyOf(contains('npm'), contains('镜像'), contains('mirror')),
      );
    });

    testWidgets('WorkNodeDetailPage disables check-update while rate-limited and avoids green up-to-date lie', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final futureCooldown = DateTime.now().add(const Duration(minutes: 15)).millisecondsSinceEpoch;
      final node = WorkNode(
        id: 'n-rl',
        name: 'Rate Limited Box',
        address: '10.0.0.20',
        port: 8445,
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        packVersion: '2.4.0',
        claudeVersion: '2.1.40',
        online: true,
      );
      final work = _RecordingWorkState(
        store: store,
        db: db,
        initialNodes: [node],
        packStatuses: {
          'n-rl': WorkPackStatus(
            currentVersion: '2.4.0',
            availableVersion: '',
            updateAvailable: false,
            lastCheckAtMs: DateTime.now().millisecondsSinceEpoch,
            lastCheckStatus: 'rate_limited',
            rateLimitedUntilMs: futureCooldown,
          ),
        },
      );
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(const WorkNodeDetailPage(nodeId: 'n-rl'), work));
      await _pumpFrames(tester);
      final opsNav = find.byKey(const ValueKey('node-settings-nav-server-ops'));
      await tester.scrollUntilVisible(opsNav, 250, scrollable: find.byType(Scrollable).first);
      await _pumpFrames(tester);
      await tester.tap(opsNav);
      await _pumpFrames(tester);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('node-detail-check-update-btn')),
        250,
        scrollable: find.byType(Scrollable).last,
      );
      await _pumpFrames(tester);

      final checkBtn = tester.widget<ButtonStyleButton>(find.byKey(const ValueKey('node-detail-check-update-btn')));
      expect(checkBtn.onPressed, isNull);
      expect(find.text('当前已是最新版本'), findsNothing);
      expect(find.text('已是最新'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
