import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/proxy_config.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_nodes_page.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RedesignFakeWorkState extends WorkAppState {
  _RedesignFakeWorkState({
    required super.store,
    required super.db,
    required List<WorkNode> initialNodes,
    this.seedSyncStatus,
    this.seedMetrics,
    this.seedPackStatus,
  }) : _mutableNodes = List<WorkNode>.from(initialNodes),
       _activeId = initialNodes.isEmpty ? null : initialNodes.first.id;

  final List<WorkNode> _mutableNodes;
  String? _activeId;
  WorkVaultSyncStatus? seedSyncStatus;
  WorkNodeMetrics? seedMetrics;
  WorkPackStatus? seedPackStatus;
  WorkUpdatePolicy _policy = const WorkUpdatePolicy(
    autoCheckEnabled: true,
    autoApplyEnabled: false,
    checkIntervalHours: 24,
  );
  final List<({String nodeId, bool fullSnapshot})> syncCalls = [];
  int testWebhookCalls = 0;

  @override
  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(_mutableNodes);

  @override
  String? get activeNodeId => _activeId;

  @override
  WorkNode? get activeNode {
    final id = _activeId;
    if (id == null) return null;
    for (final n in _mutableNodes) {
      if (n.id == id) return n;
    }
    return null;
  }

  @override
  void selectNode(String? nodeId) {
    _activeId = nodeId;
    notifyListeners();
  }

  @override
  Future<void> saveNode(WorkNode node, {WorkNodeSecrets? secrets}) async {
    final idx = _mutableNodes.indexWhere((n) => n.id == node.id);
    if (idx >= 0) {
      _mutableNodes[idx] = node;
    } else {
      _mutableNodes.add(node);
    }
    notifyListeners();
  }

  @override
  Future<void> connectNode(String nodeId) async {}

  @override
  Future<void> disconnectNode(String nodeId) async {}

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 24;

  @override
  WorkVaultSyncStatus? syncStatusFor(String nodeId) => seedSyncStatus;

  @override
  WorkNodeMetrics? metricsFor(String nodeId) => seedMetrics;

  @override
  WorkPackStatus? packStatusFor(String nodeId) => seedPackStatus;

  @override
  Future<WorkVaultSyncStatus?> fetchSyncStatus(String nodeId) async => seedSyncStatus;

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async => seedMetrics ?? _sampleMetrics();

  @override
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> fetchUpdatePolicy(String nodeId) async =>
      (policy: _policy, status: seedPackStatus ?? const WorkPackStatus(currentVersion: '2.9.4'));

  @override
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> saveUpdatePolicy(
    String nodeId,
    WorkUpdatePolicy policy,
  ) async {
    _policy = policy;
    notifyListeners();
    return (policy: _policy, status: seedPackStatus ?? const WorkPackStatus(currentVersion: '2.9.4'));
  }

  @override
  Future<WorkSyncResult> syncNodeNow(String nodeId, {bool fullSnapshot = false}) async {
    syncCalls.add((nodeId: nodeId, fullSnapshot: fullSnapshot));
    return WorkSyncResult(nodeId: nodeId, revision: 9, pushedEntityCount: 2, isDelta: false);
  }

  @override
  Future<Map<String, dynamic>> sendTestWebhook(String nodeId, {WorkWebhookConfig? webhook}) async {
    testWebhookCalls++;
    return const {'ok': true};
  }

  @override
  Future<void> setNodeSandboxNetwork(String nodeId, bool enabled) async {
    final current = _mutableNodes.firstWhere((n) => n.id == nodeId);
    await saveNode(current.copyWith(sandboxNetwork: enabled));
  }
}

class _TestHarness {
  _TestHarness({required this.tmpDir, required this.store, required this.db, required this.app});

  final Directory tmpDir;
  final SettingsStore store;
  final AppDatabase db;
  final AppState app;
}

Future<_TestHarness> _createHarness() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  FlutterSecureStorage.setMockInitialValues({});
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_node_redesign_test_');
  final supportDir = Directory(p.join(tmpDir.path, 'support'));
  await supportDir.create(recursive: true);
  AppPaths.support = supportDir;
  AppPaths.cache = tmpDir;
  await AppPaths.files.create(recursive: true);
  final db = await AppDatabase.open(p.join(tmpDir.path, 'test.db'));
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: AppLang.zh));
  await store.flush();
  I18n.apply(AppLang.zh);
  final app = AppState(db: db, store: store);
  await app.refreshList();
  return _TestHarness(tmpDir: tmpDir, store: store, db: db, app: app);
}

Future<void> _disposeHarness(WidgetTester tester, _TestHarness h) async {
  await tester.runAsync(() async {
    h.app.dispose();
    await h.store.flush();
    h.store.dispose();
    await h.db.close();
    if (await h.tmpDir.exists()) {
      await h.tmpDir.delete(recursive: true);
    }
  });
}

Widget _wrapApp({
  required SettingsStore store,
  required AppState app,
  required WorkAppState work,
  required Widget child,
  bool dark = false,
}) => MultiProvider(
  providers: [
    ChangeNotifierProvider<SettingsStore>.value(value: store),
    ChangeNotifierProvider<AppState>.value(value: app),
    ChangeNotifierProvider<WorkAppState>.value(value: work),
  ],
  child: MaterialApp(
    theme: MewTheme.light(0),
    darkTheme: MewTheme.dark(0),
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    routes: {
      '/settings/storage': (_) => const Scaffold(body: Center(child: Text('Storage Route'))),
      '/settings/network/proxies': (_) => const Scaffold(body: Center(child: Text('Global Proxies Route'))),
      '/work/deploy': (_) => const Scaffold(body: Center(child: Text('Deploy Center Route'))),
    },
    home: child,
  ),
);

Future<void> _pumpFrames(WidgetTester tester, [int count = 8]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Finder _verticalListScrollable({bool last = false}) {
  final listFinder = last ? find.byType(ListView).last : find.byType(ListView).first;
  return find.descendant(of: listFinder, matching: find.byType(Scrollable)).first;
}

Future<void> _scrollAndTap(WidgetTester tester, Finder target, {double delta = 220, bool lastList = false}) async {
  await tester.scrollUntilVisible(target, delta, scrollable: _verticalListScrollable(last: lastList));
  await tester.ensureVisible(target);
  await _pumpFrames(tester, 4);
  await tester.tap(target);
  await _pumpFrames(tester, 8);
}

WorkNodeMetrics _sampleMetrics() => WorkNodeMetrics(
  tsMs: DateTime(2026, 12, 31, 12, 0, 0).millisecondsSinceEpoch,
  hostname: 'tokyo-prod-01',
  os: 'linux',
  arch: 'amd64',
  kernel: '6.8.0-generic',
  uptimeSec: 86400,
  packVersion: '2.9.4',
  codexVersion: '0.190.0',
  activeSessions: 2,
  runningTurns: 1,
  processRssBytes: 128 * 1024 * 1024,
  goroutines: 28,
  cpu: const WorkCpuMetrics(usagePercent: 28.5, cores: 8, load1: 0.72),
  memory: const WorkMemoryMetrics(
    usedBytes: 4 * 1024 * 1024 * 1024,
    totalBytes: 16 * 1024 * 1024 * 1024,
    usedPercent: 25.0,
  ),
  disk: const WorkDiskMetrics(
    mountPath: '/',
    usedBytes: 35 * 1024 * 1024 * 1024,
    totalBytes: 100 * 1024 * 1024 * 1024,
    freeBytes: 65 * 1024 * 1024 * 1024,
    usedPercent: 35.0,
  ),
  history: [
    WorkMetricsSample(
      tsMs: DateTime(2026, 12, 31, 11, 59, 50).millisecondsSinceEpoch,
      cpuPercent: 22.0,
      memoryPercent: 24.0,
    ),
    WorkMetricsSample(
      tsMs: DateTime(2026, 12, 31, 12, 0, 0).millisecondsSinceEpoch,
      cpuPercent: 28.5,
      memoryPercent: 25.0,
    ),
  ],
);

void main() {
  group('Cloud Computer Node Settings luxury redesign', () {
    testWidgets('overview groups settings cleanly and navigates into dedicated API Keys secondary page', (
      tester,
    ) async {
      final h = (await tester.runAsync(_createHarness))!;
      final provider = ProviderConfig(
        id: 'prov-redesign',
        name: 'OpenAI Gateway',
        kind: ProviderKind.openai,
        baseUrl: 'https://api.openai.com/v1',
        apiKey: 'sk-1234567890abcdef',
        models: [ModelConfig(modelId: 'gpt-5.4', displayName: 'GPT-5.4')],
      );
      await tester.runAsync(() async {
        h.store.update(
          (s) => s.copyWith(
            providers: [provider],
            work: s.work.copyWith(
              syncedProvidersByNode: const {
                'node-r1': ['prov-redesign'],
              },
            ),
          ),
        );
        await h.store.flush();
      });

      final node = WorkNode(
        id: 'node-r1',
        name: 'Tokyo Production Node',
        address: 'tokyo.example.com',
        port: 8443,
        spkiPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
        securityTier: WorkSecurityTier.tierS,
        packVersion: '2.9.4',
        codexVersion: '0.190.0',
        online: true,
        latencyMs: 24,
      );
      final work = _RedesignFakeWorkState(
        store: h.store,
        db: h.db,
        initialNodes: [node],
        seedMetrics: _sampleMetrics(),
        seedPackStatus: const WorkPackStatus(
          currentVersion: '2.9.4',
          availableVersion: '2.9.4',
          lastCheckAtMs: 1700000000000,
        ),
        seedSyncStatus: const WorkVaultSyncStatus(
          revision: 4,
          deviceCount: 2,
          totalKeyCount: 1,
          providers: [
            WorkVaultProviderInventory(
              id: 'prov-redesign',
              name: 'OpenAI Gateway',
              kind: 'openai',
              baseUrl: 'https://api.openai.com/v1',
              keyCount: 1,
              maskedKeys: ['sk-12••••cdef'],
              sourceDevices: ['dev-1', 'dev-2'],
              modelCount: 1,
              models: ['gpt-5.4'],
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapApp(
          store: h.store,
          app: h.app,
          work: work,
          child: const WorkNodeDetailPage(nodeId: 'node-r1'),
        ),
      );
      await _pumpFrames(tester);

      // Overview renders clean Hero Card + 5 organized functional groups without inline clutter.
      expect(find.byKey(const ValueKey('node-detail-hero-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-hero-telemetry-glance')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-settings-nav-connection')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-settings-nav-proxy')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-settings-nav-api-keys')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-settings-nav-sync')), findsOneWidget);

      final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
      await tester.scrollUntilVisible(engineNav, 250, scrollable: _verticalListScrollable());
      expect(engineNav, findsOneWidget);
      expect(find.byKey(const ValueKey('node-settings-nav-server-ops')), findsOneWidget);

      final webhookNav = find.byKey(const ValueKey('node-settings-nav-webhook'));
      await tester.scrollUntilVisible(webhookNav, 250, scrollable: _verticalListScrollable());
      expect(webhookNav, findsOneWidget);

      // Dense settings are tucked in secondary sub-pages, NOT cluttering the overview.
      expect(find.byKey(const ValueKey('node-detail-workspace-field')), findsNothing);
      expect(find.byKey(const ValueKey('node-metrics-card')), findsNothing);
      expect(find.byKey(const ValueKey('node-provider-switch-prov-redesign')), findsNothing);

      // Navigate into the dedicated API Key Management secondary page.
      await _scrollAndTap(tester, find.byKey(const ValueKey('node-settings-nav-api-keys')), delta: -250);
      await _pumpFrames(tester, 6);

      expect(find.text('API Key 管理'), findsOneWidget);
      expect(find.byKey(const ValueKey('node-api-keys-reauth-tile')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-sync-dedup-card-node-r1')), findsOneWidget);
      // Local key is masked safely (full plaintext key never rendered in list).
      expect(find.text('sk-1••••cdef'), findsOneWidget);
      expect(find.text('sk-1234567890abcdef'), findsNothing);

      // Edit provider API key & sync immediately.
      await _scrollAndTap(tester, find.byKey(const ValueKey('node-provider-update-key-prov-redesign')), lastList: true);

      expect(find.byKey(const ValueKey('node-update-key-dialog-prov-redesign')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('node-update-key-field')), 'sk-rotated-9999');
      await tester.tap(find.byKey(const ValueKey('node-update-key-save-btn')));
      await _pumpFrames(tester, 6);

      expect(h.store.value.providers.firstWhere((p) => p.id == 'prov-redesign').apiKey, 'sk-rotated-9999');
      expect(work.syncCalls, hasLength(1));
      expect(work.syncCalls.single.fullSnapshot, isTrue);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 7));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Client Connection Proxy sub-page supports Auto, Direct, HTTP, and first-class SOCKS5', (tester) async {
      final h = (await tester.runAsync(_createHarness))!;
      final savedHttp = ProxyConfig(id: 'proxy-http-1', name: 'Office HTTP', url: 'http://10.0.0.2:7890');
      await tester.runAsync(() async {
        h.store.upsertProxy(savedHttp);
        await h.store.flush();
      });

      final node = WorkNode(
        id: 'node-proxy',
        name: 'Proxy Test Box',
        address: '10.10.10.10',
        port: 8443,
        clientProxyId: savedHttp.id,
        online: true,
      );
      final work = _RedesignFakeWorkState(store: h.store, db: h.db, initialNodes: [node]);
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapApp(
          store: h.store,
          app: h.app,
          work: work,
          child: const WorkNodeDetailPage(nodeId: 'node-proxy'),
        ),
      );
      await _pumpFrames(tester);

      // Open Client Connection Proxy secondary sub-page (initially hydrated to savedHttp).
      await _scrollAndTap(tester, find.byKey(const ValueKey('node-settings-nav-proxy')));

      expect(find.byKey(const ValueKey('node-proxy-mode-auto')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-proxy-mode-direct')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-proxy-mode-http')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-proxy-mode-socks5')), findsOneWidget);

      // Switch directly from hydrated HTTP proxy -> SOCKS5 (must clear stale name and NOT clobber savedHttp).
      await tester.tap(find.byKey(const ValueKey('node-proxy-mode-socks5')));
      await _pumpFrames(tester, 8);
      final nameFieldAfterSwitch = tester.widget<TextField>(find.byKey(const ValueKey('node-proxy-name-field')));
      expect(nameFieldAfterSwitch.controller?.text, isEmpty);

      // Also verify Direct mode updates clientProxyId cleanly, then switch back to SOCKS5.
      await tester.tap(find.byKey(const ValueKey('node-proxy-mode-direct')));
      await _pumpFrames(tester, 6);
      expect(work.nodes.firstWhere((n) => n.id == 'node-proxy').clientProxyId, 'direct');

      // Select SOCKS5 mode — defaults to socks5h:// and port 1080.
      await tester.tap(find.byKey(const ValueKey('node-proxy-mode-socks5')));
      await _pumpFrames(tester, 8);
      expect(find.byKey(const ValueKey('node-proxy-scheme-socks5h')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-proxy-scheme-socks5')), findsOneWidget);
      final portField = tester.widget<TextField>(find.byKey(const ValueKey('node-proxy-port-field')));
      expect(portField.controller?.text, '1080');

      // Enter host + custom name + auth credentials and save SOCKS5 proxy.
      await tester.enterText(find.byKey(const ValueKey('node-proxy-host-field')), '127.0.0.1');
      await tester.enterText(find.byKey(const ValueKey('node-proxy-name-field')), 'Tokyo SOCKS5');
      await _scrollAndTap(tester, find.byKey(const ValueKey('node-proxy-auth-switch')), lastList: true);
      await tester.enterText(find.byKey(const ValueKey('node-proxy-user-field')), 'alice');
      await tester.enterText(find.byKey(const ValueKey('node-proxy-pass-field')), 's3cret');
      await _pumpFrames(tester, 4);

      await _scrollAndTap(tester, find.byKey(const ValueKey('node-proxy-save-btn')), lastList: true);

      final updatedNode = work.nodes.firstWhere((n) => n.id == 'node-proxy');
      expect(updatedNode.clientProxyId, isNotEmpty);
      expect(updatedNode.clientProxyId, isNot('direct'));
      expect(updatedNode.clientProxyId, isNot(savedHttp.id));

      // Regression guard: original saved HTTP proxy must remain completely untouched.
      final preservedHttp = h.store.value.proxies.firstWhere((p) => p.id == savedHttp.id);
      expect(preservedHttp.name, 'Office HTTP');
      expect(preservedHttp.url, 'http://10.0.0.2:7890');

      final savedSocks = h.store.value.proxies.firstWhere((p) => p.id == updatedNode.clientProxyId);
      expect(savedSocks.name, 'Tokyo SOCKS5');
      expect(savedSocks.url, 'socks5h://alice:s3cret@127.0.0.1:1080');
      expect(savedSocks.isSocks5, isTrue);

      // Return to overview and verify SOCKS5H summary badge is shown on Client Connection Proxy tile.
      await tester.pump(const Duration(seconds: 3));
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byKey(const ValueKey('node-settings-nav-proxy')), matching: find.text('SOCKS5H')),
        findsOneWidget,
      );
      expect(find.textContaining('Tokyo SOCKS5'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkNodeConnectPage exposes SOCKS5 protocol selector in Advanced Options', (tester) async {
      final h = (await tester.runAsync(_createHarness))!;
      final work = _RedesignFakeWorkState(store: h.store, db: h.db, initialNodes: const []);
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_wrapApp(store: h.store, app: h.app, work: work, child: const WorkNodeConnectPage()));
      await _pumpFrames(tester);

      await _scrollAndTap(tester, find.byKey(const ValueKey('work-connect-advanced-tile')));

      expect(find.byKey(const ValueKey('proxy-protocol-http')), findsOneWidget);
      expect(find.byKey(const ValueKey('proxy-protocol-socks5')), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('work-connect-proxy-field')), 'http://127.0.0.1:7890');
      await _pumpFrames(tester, 4);
      await tester.tap(find.byKey(const ValueKey('proxy-protocol-socks5')));
      await _pumpFrames(tester, 6);

      final proxyField = tester.widget<TextField>(find.byKey(const ValueKey('work-connect-proxy-field')));
      expect(proxyField.controller?.text, 'socks5://127.0.0.1:1080');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Webhook secondary sub-page toggles node override and triggers test delivery', (tester) async {
      final h = (await tester.runAsync(_createHarness))!;
      final node = WorkNode(id: 'node-wh', name: 'Webhook Node', address: 'wh.example.com', port: 8443, online: true);
      final work = _RedesignFakeWorkState(store: h.store, db: h.db, initialNodes: [node]);
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapApp(
          store: h.store,
          app: h.app,
          work: work,
          child: const WorkNodeDetailPage(nodeId: 'node-wh'),
        ),
      );
      await _pumpFrames(tester);

      await _scrollAndTap(tester, find.byKey(const ValueKey('node-settings-nav-webhook')));

      final overrideSwitch = find.byKey(const ValueKey('node-detail-webhook-override-switch'));
      expect(overrideSwitch, findsOneWidget);
      await tester.tap(overrideSwitch);
      await _pumpFrames(tester, 8);
      expect(work.nodes.first.webhookOverride, isNotNull);
      expect(find.byKey(const ValueKey('node-detail-webhook-provider-dropdown')), findsOneWidget);

      await _scrollAndTap(tester, find.byKey(const ValueKey('node-detail-test-webhook-btn')), lastList: true);
      expect(work.testWebhookCalls, 1);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('zero layout overflow across overview & all secondary pages on 360px mobile and 1280px desktop', (
      tester,
    ) async {
      final h = (await tester.runAsync(_createHarness))!;
      await tester.runAsync(() async {
        h.store.update(
          (s) => s.copyWith(
            providers: [
              ProviderConfig(
                id: 'prov-layout',
                name: 'Very Long Multi-Region AI Provider Name For Responsive Check',
                kind: ProviderKind.openai,
                baseUrl: 'https://gateway.example.com/v1',
                apiKey: 'sk-layout-test-key-1234',
                models: [ModelConfig(modelId: 'gpt-5.4', displayName: 'GPT-5.4')],
              ),
            ],
            proxies: [ProxyConfig(id: 'px-s5', name: 'Local SOCKS5 Tunnel', url: 'socks5h://127.0.0.1:1080')],
            work: s.work.copyWith(
              syncedProvidersByNode: const {
                'node-layout': ['prov-layout'],
              },
            ),
          ),
        );
        await h.store.flush();
      });

      final node = WorkNode(
        id: 'node-layout',
        name: 'Very Long Production Claude Server Name For Narrow & Wide Layout Checks',
        address: 'very-long-cloud-server-hostname.region.example.com',
        port: 8445,
        agentKind: 'claude',
        defaultEngineId: 'claude-code',
        spkiPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
        securityTier: WorkSecurityTier.tierS,
        packVersion: '2.9.4',
        claudeVersion: '2.1.40',
        clientProxyId: 'px-s5',
        online: true,
        latencyMs: 32,
      );
      final work = _RedesignFakeWorkState(
        store: h.store,
        db: h.db,
        initialNodes: [node],
        seedMetrics: _sampleMetrics(),
        seedPackStatus: const WorkPackStatus(currentVersion: '2.9.4', availableVersion: '2.9.5', updateAvailable: true),
        seedSyncStatus: const WorkVaultSyncStatus(
          revision: 3,
          deviceCount: 2,
          totalKeyCount: 1,
          providers: [
            WorkVaultProviderInventory(
              id: 'prov-layout',
              name: 'Very Long Multi-Region AI Provider Name For Responsive Check',
              kind: 'openai',
              baseUrl: 'https://gateway.example.com/v1',
              keyCount: 1,
              maskedKeys: ['sk-la••••1234'],
              sourceDevices: ['dev-1'],
              modelCount: 1,
              models: ['gpt-5.4'],
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      final pages = <Widget>[
        const WorkNodesPage(),
        const WorkNodeDetailPage(nodeId: 'node-layout'),
        const NodeConnectionPage(nodeId: 'node-layout'),
        const NodeProxySettingsPage(nodeId: 'node-layout'),
        const NodeApiKeysPage(nodeId: 'node-layout'),
        const NodeSyncConfigPage(nodeId: 'node-layout'),
        const NodeEnginePolicyPage(nodeId: 'node-layout'),
        const NodeServerOpsPage(nodeId: 'node-layout'),
        const NodeWebhookPage(nodeId: 'node-layout'),
      ];

      for (final cfg in [
        (size: const Size(360, 780), dark: false),
        (size: const Size(360, 780), dark: true),
        (size: const Size(1280, 900), dark: false),
        (size: const Size(1280, 900), dark: true),
      ]) {
        tester.view.physicalSize = cfg.size;
        tester.view.devicePixelRatio = 1.0;

        for (final page in pages) {
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(size: cfg.size, disableAnimations: true),
              child: _wrapApp(store: h.store, app: h.app, work: work, dark: cfg.dark, child: page),
            ),
          );
          await _pumpFrames(tester, 8);
          expect(
            tester.takeException(),
            isNull,
            reason: 'Zero overflow or exception expected on ${page.runtimeType} at ${cfg.size} (dark=${cfg.dark})',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      }
      await tester.pump(const Duration(seconds: 7));
      addTearDown(tester.view.reset);
    });
  });
}
