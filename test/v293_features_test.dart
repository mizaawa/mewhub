import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/desktop_secret_vault.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/settings/settings_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/motion.dart';
import 'package:mewhub/ui/work/github_settings_page.dart';
import 'package:mewhub/ui/work/work_cloud_git_sheet.dart';
import 'package:mewhub/ui/work/work_node_metrics_card.dart';
import 'package:mewhub/work/work.dart';
import 'package:provider/provider.dart';

class _FakeGitTransport extends Fake implements WorkTransportClient {
  _FakeGitTransport({required this.node, WorkNodeGitConfig? initialConfig})
    : config = initialConfig ?? const WorkNodeGitConfig();

  @override
  final WorkNode node;

  WorkNodeGitConfig config;
  Object? getConfigError;
  WorkNodeGitCheckResult? checkResult;
  int updateCalls = 0;
  int checkCalls = 0;
  String? lastUpdatedToken;

  @override
  bool get isConnected => true;

  @override
  Future<WorkNodeGitConfig> getNodeGitConfig() async {
    if (getConfigError != null) throw getConfigError!;
    return config;
  }

  @override
  Future<WorkNodeGitConfig> updateNodeGitConfig({
    String? token,
    bool keepExistingToken = false,
    String? authorName,
    String? email,
    String? gitHost,
    String? apiBase,
    bool? preferHttps,
    bool? configureGhCli,
    bool verify = true,
    bool allowUnverified = false,
  }) async {
    updateCalls++;
    lastUpdatedToken = token;
    final effToken = (token != null && token.trim().isNotEmpty) ? token.trim() : '';
    config = config.copyWith(
      hasToken: effToken.isNotEmpty || keepExistingToken && config.hasToken,
      maskedToken: effToken.isNotEmpty
          ? '${effToken.substring(0, effToken.length > 8 ? 8 : effToken.length)}****'
          : config.maskedToken,
      tokenFingerprint: effToken.isNotEmpty ? workKeyFingerprint(effToken) : config.tokenFingerprint,
      authorName: authorName ?? config.authorName,
      email: email ?? config.email,
      preferHttps: preferHttps ?? config.preferHttps,
      configureGhCli: configureGhCli ?? config.configureGhCli,
      tokenValid: true,
      verifiedLogin: 'octo-v293',
      gitInstalled: true,
      gitVersion: '2.43.0',
    );
    return config;
  }

  @override
  Future<WorkNodeGitConfig> clearNodeGitConfig() async {
    config = const WorkNodeGitConfig(gitInstalled: true, gitVersion: '2.43.0');
    return config;
  }

  @override
  Future<WorkNodeGitCheckResult> checkNodeGitConfig({String? candidateToken}) async {
    checkCalls++;
    return checkResult ??
        WorkNodeGitCheckResult(
          ok: true,
          summary: '检测完成：4 项通过',
          checks: const [
            WorkNodeGitCheckItem(id: 'git_binary', label: 'Git 运行环境', status: 'ok', detail: 'Git 2.43.0'),
            WorkNodeGitCheckItem(
              id: 'git_identity',
              label: '提交身份 (user.name / email)',
              status: 'ok',
              detail: 'Octo <octo@example.com>',
            ),
            WorkNodeGitCheckItem(
              id: 'github_token',
              label: 'GitHub Token 校验',
              status: 'ok',
              detail: '已验证账号 @octo-v293',
            ),
            WorkNodeGitCheckItem(id: 'git_remote', label: '远程 Git 连通性', status: 'ok', detail: '已验证仓库鉴权连通正常'),
          ],
          config: config,
        );
  }

  @override
  Future<Map<String, dynamic>> installNodeGit() async => {
    'ok': true,
    'already_installed': true,
    'git_version': '2.43.0',
    'config': config.copyWith(gitInstalled: true, gitVersion: '2.43.0').toJson(),
  };
}

class _FakeWorkAppState extends ChangeNotifier implements WorkAppState {
  _FakeWorkAppState({required this.node, this.transport, this.metrics});

  final WorkNode node;
  final WorkTransportClient? transport;
  final WorkNodeMetrics? metrics;

  @override
  List<WorkNode> get nodes => [node];

  @override
  WorkNode? get activeNode => node;

  @override
  WorkTransportClient? transportForNode(String nodeId) => nodeId == node.id ? transport : null;

  @override
  WorkConnectionState connectionStateFor(String nodeId) =>
      nodeId == node.id ? WorkConnectionState.connected : WorkConnectionState.disconnected;

  @override
  int? latencyFor(String nodeId) => 18;

  @override
  WorkNodeMetrics? metricsFor(String nodeId) => nodeId == node.id ? metrics : null;

  @override
  List<WorkSyncConflict> conflictsFor(String nodeId) => const [];

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async => metrics ?? const WorkNodeMetrics();

  @override
  Future<void> connectNode(String nodeId, {bool userInitiated = true}) async {}

  @override
  WorkUpgradeOutcome? lastUpgradeOutcomeFor(String nodeId) => null;

  @override
  Future<void> triggerNodeUpgrade(
    String nodeId, {
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGitHubService extends GitHubService {
  const _FakeGitHubService();

  @override
  Future<GitHubUser> verifyToken(String token) async =>
      const GitHubUser(login: 'octo-v293', name: 'Octo', avatarUrl: '', scopes: ['repo']);

  @override
  Future<List<GitHubRepo>> listRepos(String token, {String? query, int page = 1, int perPage = 50}) async => const [];
}

Widget _wrapApp({required Widget child, SettingsStore? settingsStore, WorkAppState? workState}) {
  final providers = [
    if (settingsStore != null) ChangeNotifierProvider<SettingsStore>.value(value: settingsStore),
    if (workState != null) ChangeNotifierProvider<WorkAppState>.value(value: workState),
  ];
  Widget body = MaterialApp(theme: MewTheme.light(0), home: child);
  if (providers.isNotEmpty) {
    body = MultiProvider(providers: providers, child: body);
  }
  return body;
}

Future<void> _pumpSettleFrames(WidgetTester tester, [int count = 20]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late SettingsStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('mewhub_v293_test_');
    AppPaths.support = tempDir;
    AppPaths.cache = tempDir;
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    I18n.apply(AppLang.zh);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('DesktopSecretVault', () {
    test('AES-256-GCM round-trip encrypts payload at rest without plaintext leakage', () async {
      final keyring = <String, String>{};
      final vault = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );

      await vault.write('mewhub.work.secrets.v1', '{"token":"ghp_ultra_secret_roundtrip"}');
      expect(vault.isKeyringDegraded, isFalse);
      expect(keyring.containsKey(DesktopSecretVault.masterKeyName), isTrue);
      expect(await vault.fallbackMasterKeyFile.exists(), isFalse);

      final rawDisk = await vault.vaultFile.readAsString();
      expect(rawDisk, isNot(contains('ghp_ultra_secret_roundtrip')));

      final reloaded = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );
      expect(await reloaded.read('mewhub.work.secrets.v1'), '{"token":"ghp_ultra_secret_roundtrip"}');
    });

    test('keyring timeout falls back immediately to .vault_master.key and survives reload', () async {
      final vault = DesktopSecretVault(
        supportDir: tempDir.path,
        keyringTimeout: const Duration(milliseconds: 120),
        readKeyring: (_) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return null;
        },
        writeKeyring: (_, _) async {
          await Future<void>.delayed(const Duration(seconds: 5));
        },
      );

      final sw = Stopwatch()..start();
      await vault.write('mewhub.work.secrets.v1', '{"token":"ghp_timeout_fallback"}');
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1500));
      expect(vault.isKeyringDegraded, isTrue);
      expect(await vault.fallbackMasterKeyFile.exists(), isTrue);

      final reloaded = DesktopSecretVault(
        supportDir: tempDir.path,
        keyringTimeout: const Duration(milliseconds: 120),
        readKeyring: (_) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return null;
        },
        writeKeyring: (_, _) async {},
      );
      expect(await reloaded.read('mewhub.work.secrets.v1'), '{"token":"ghp_timeout_fallback"}');
      expect(reloaded.isKeyringDegraded, isTrue);
    });

    test('stores >10KB multi-node payload exceeding Windows 2560-byte Credential Manager limit', () async {
      final keyring = <String, String>{};
      final vault = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );

      final nodes = <String, dynamic>{
        for (var i = 0; i < 40; i++)
          'node-$i': {
            'accessSecret': 'mew_live_secret_${i}_${'A' * 120}',
            'deviceEd25519PrivB64': 'priv_${i}_${'B' * 120}',
            'accessToken': 'mhb_tok_${i}_${'C' * 80}',
          },
      };
      final bigPayload = jsonEncode({'nodes': nodes});
      expect(utf8.encode(bigPayload).length, greaterThan(10240));

      await vault.write('mewhub.work.secrets.v1', bigPayload);
      expect(keyring[DesktopSecretVault.masterKeyName]!.length, 44);

      final reloaded = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );
      expect(await reloaded.read('mewhub.work.secrets.v1'), bigPayload);
    });

    test('performs one-time migration read from legacy keyring entries when vault file does not exist', () async {
      final keyring = <String, String>{
        'mewhub.secrets.v1': '{"apiKey":"sk-legacy-chat"}',
        'mewhub.work.secrets.v1': '{"githubToken":"ghp_legacy_work"}',
      };
      final vault = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );

      expect(await vault.vaultFile.exists(), isFalse);
      expect(await vault.read('mewhub.secrets.v1'), '{"apiKey":"sk-legacy-chat"}');
      expect(await vault.read('mewhub.work.secrets.v1'), '{"githubToken":"ghp_legacy_work"}');
      expect(await vault.vaultFile.exists(), isTrue);

      // Subsequent reload reads exclusively from encrypted vault file even if legacy keys vanish.
      keyring.remove('mewhub.secrets.v1');
      keyring.remove('mewhub.work.secrets.v1');
      final reloaded = DesktopSecretVault(
        supportDir: tempDir.path,
        readKeyring: (k) async => keyring[k],
        writeKeyring: (k, v) async => keyring[k] = v,
      );
      expect(await reloaded.read('mewhub.work.secrets.v1'), '{"githubToken":"ghp_legacy_work"}');
    });
  });

  group('WorkCloudGitConfigPage', () {
    testWidgets('renders masked token, local sync pill, 4-stage check, and zero overflow at 320x640 & 360x800', (
      tester,
    ) async {
      const localToken = 'github_pat_v293_local_sync_123456';
      await tester.runAsync(() async {
        await store.saveGithubToken(localToken);
        store.update(
          (s) => s.copyWith(
            language: AppLang.zh,
            work: s.work.copyWith(githubUsername: 'octo-v293'),
          ),
        );
        await store.flush();
      });

      final node = WorkNode(id: 'n1', name: 'Cloud Box', address: '127.0.0.1');
      final transport = _FakeGitTransport(
        node: node,
        initialConfig: WorkNodeGitConfig(
          hasToken: true,
          maskedToken: 'github_pat_****3456',
          tokenFingerprint: workKeyFingerprint(localToken),
          tokenKind: 'fine_grained',
          authorName: 'Octo',
          email: 'octo@users.noreply.github.com',
          verifiedLogin: 'octo-v293',
          tokenValid: true,
          tokenExpiresAt: '2027-06-01',
          gitInstalled: true,
          gitVersion: '2.43.0',
          ghInstalled: true,
          ghVersion: '2.60.0',
        ),
      );
      final workState = _FakeWorkAppState(node: node, transport: transport);

      for (final size in const [Size(320, 640), Size(360, 800)]) {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapApp(
            settingsStore: store,
            workState: workState,
            child: WorkCloudGitConfigPage(key: ValueKey('cloud-git-${size.width.toInt()}'), nodeId: 'n1'),
          ),
        );
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await _pumpSettleFrames(tester);

        // Tap 4-stage diagnostic button in Card 1 and assert all 4 stages render.
        final checkBtn = find.byKey(const ValueKey('cloud-git-check-btn'));
        await tester.ensureVisible(checkBtn);
        await _pumpSettleFrames(tester, 4);
        await tester.tap(checkBtn);
        await _pumpSettleFrames(tester);

        expect(transport.checkCalls, greaterThanOrEqualTo(1));
        expect(find.text('Git 运行环境'), findsOneWidget);
        expect(find.text('提交身份 (user.name / email)'), findsOneWidget);
        expect(find.text('GitHub Token 校验'), findsOneWidget);
        expect(find.text('远程 Git 连通性'), findsOneWidget);

        // Scroll to Card 2 (local sync pill) & Card 3 (masked token).
        final syncedPill = find.text('已与本地「GitHub 集成」一致');
        await tester.ensureVisible(syncedPill);
        await _pumpSettleFrames(tester, 4);
        expect(syncedPill, findsOneWidget);

        final maskedTok = find.text('github_pat_****3456');
        await tester.ensureVisible(maskedTok);
        await _pumpSettleFrames(tester, 4);
        expect(maskedTok, findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Unexpected exception/overflow at $size');

        // Dismiss the floating toast overlay before the next viewport size iteration.
        await tester.pump(const Duration(seconds: 5));
        await _pumpSettleFrames(tester, 6);
        transport.checkCalls = 0;
      }
    });

    testWidgets('one-tap import from local GitHub Integration updates cloud config', (tester) async {
      const localToken = 'ghp_one_tap_import_token_7890';
      await tester.runAsync(() async {
        await store.saveGithubToken(localToken);
        await store.flush();
      });

      final node = WorkNode(id: 'n1', name: 'Cloud Box', address: '127.0.0.1');
      final transport = _FakeGitTransport(
        node: node,
        initialConfig: const WorkNodeGitConfig(hasToken: false, gitInstalled: true, gitVersion: '2.43.0'),
      );
      final workState = _FakeWorkAppState(node: node, transport: transport);

      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _wrapApp(
          settingsStore: store,
          workState: workState,
          child: const WorkCloudGitConfigPage(nodeId: 'n1'),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await _pumpSettleFrames(tester);

      final importBtn = find.byKey(const ValueKey('cloud-git-import-local-btn'));
      expect(importBtn, findsOneWidget);
      await tester.ensureVisible(importBtn);
      await _pumpSettleFrames(tester, 4);
      await tester.tap(importBtn);
      await _pumpSettleFrames(tester);

      expect(transport.updateCalls, 1);
      expect(transport.lastUpdatedToken, localToken);
      expect(find.text('已与本地「GitHub 集成」一致'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders expired/invalid token warning and HTTP 404 upgrade notice cleanly', (tester) async {
      final node = WorkNode(id: 'n1', name: 'Cloud Box', address: '127.0.0.1');
      final invalidTransport = _FakeGitTransport(
        node: node,
        initialConfig: const WorkNodeGitConfig(
          hasToken: true,
          maskedToken: 'ghp_****dead',
          tokenValid: false,
          lastCheckError: 'GitHub Token 无效或已过期 (HTTP 401 Bad credentials)',
          gitInstalled: true,
          gitVersion: '2.43.0',
        ),
      );
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _wrapApp(
          settingsStore: store,
          workState: _FakeWorkAppState(node: node, transport: invalidTransport),
          child: const WorkCloudGitConfigPage(nodeId: 'n1'),
        ),
      );
      await _pumpSettleFrames(tester);

      final invalidBadge = find.text('令牌失效');
      await tester.ensureVisible(invalidBadge);
      await _pumpSettleFrames(tester, 4);
      expect(invalidBadge, findsOneWidget);
      expect(find.textContaining('HTTP 401'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Pre-v2.9.3 HTTP 404 upgrade notice.
      final oldTransport = _FakeGitTransport(node: node)..getConfigError = ApiException('Not Found', status: 404);
      await tester.pumpWidget(
        _wrapApp(
          settingsStore: store,
          workState: _FakeWorkAppState(node: node, transport: oldTransport),
          child: const WorkCloudGitConfigPage(key: ValueKey('old-server-git-page'), nodeId: 'n1'),
        ),
      );
      await _pumpSettleFrames(tester);

      expect(find.textContaining('升级至 v2.9.3'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('GitHubSettingsPage 2-column token creation cards', () {
    testWidgets('stacks cleanly at 320px and uses equal-height 2-column row at 360px & 390px with zero overflow', (
      tester,
    ) async {
      for (final width in const [320.0, 360.0, 390.0]) {
        await tester.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapApp(
            settingsStore: store,
            child: GitHubSettingsPage(
              key: ValueKey('gh-settings-${width.toInt()}'),
              service: const _FakeGitHubService(),
            ),
          ),
        );
        await _pumpSettleFrames(tester);

        final fineFinder = find.byKey(const ValueKey('github-create-fine-token-btn'));
        final classicFinder = find.byKey(const ValueKey('github-create-classic-token-btn'));
        expect(fineFinder, findsOneWidget);
        expect(classicFinder, findsOneWidget);

        final fineRect = tester.getRect(fineFinder);
        final classicRect = tester.getRect(classicFinder);
        if (width >= 360.0) {
          expect(fineRect.top, closeTo(classicRect.top, 0.5), reason: 'Cards should align in one row at ${width}px');
          expect(
            fineRect.height,
            closeTo(classicRect.height, 0.5),
            reason: 'Cards should have equal height at ${width}px',
          );
          expect(
            fineRect.width,
            closeTo(classicRect.width, 1.0),
            reason: 'Cards should have equal width at ${width}px',
          );
        } else {
          // 320px phone leaves 256px inside page+card padding (<290px breakpoint), so cards stack cleanly.
          expect(classicRect.top, greaterThanOrEqualTo(fineRect.bottom));
        }
        expect(tester.takeException(), isNull, reason: 'Unexpected overflow at ${width}px');
      }
    });
  });

  group('WorkNodeMetricsCard disk bar layout', () {
    testWidgets('renders CPU + Memory gauges and full-width disk bar cleanly at 320px, 360px, and 800px', (
      tester,
    ) async {
      const oneGiB = 1024 * 1024 * 1024;
      final node = WorkNode(id: 'n1', name: 'Telemetry Node', address: '127.0.0.1', online: true);
      final metrics = WorkNodeMetrics(
        hostname: 'cloud-dev',
        os: 'linux',
        arch: 'amd64',
        cpu: const WorkCpuMetrics(usagePercent: 42, cores: 8, load1: 1.25),
        memory: const WorkMemoryMetrics(totalBytes: 16 * oneGiB, usedBytes: 8 * oneGiB, usedPercent: 50),
        disk: const WorkDiskMetrics(
          mountPath: '/',
          totalBytes: 200 * oneGiB,
          usedBytes: 125 * oneGiB,
          freeBytes: 75 * oneGiB,
          usedPercent: 62.5,
        ),
      );
      final workState = _FakeWorkAppState(node: node, metrics: metrics);

      for (final width in const [320.0, 360.0, 800.0]) {
        await tester.binding.setSurfaceSize(Size(width, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapApp(
            settingsStore: store,
            workState: workState,
            child: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(12),
                child: WorkNodeMetricsCard(nodeId: 'n1'),
              ),
            ),
          ),
        );
        await _pumpSettleFrames(tester, 25);

        final diskBar = find.byKey(const ValueKey('node-metrics-disk-bar'));
        expect(diskBar, findsOneWidget);
        expect(find.text('63%'), findsOneWidget);
        expect(find.textContaining('已用'), findsOneWidget);
        expect(find.textContaining('可用'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Unexpected overflow at ${width}px');
      }
    });
  });

  group('EntranceFx & SettingsPage', () {
    testWidgets('EntranceFx unwraps transitions after completion on mobile', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.pumpWidget(
          const MediaQuery(
            data: MediaQueryData(disableAnimations: false),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: EntranceFx(index: 0, durationMs: 120, child: Text('hello-entrance')),
            ),
          ),
        );

        // Immediately after mount on mobile, transitions are active.
        await tester.pump();
        expect(find.descendant(of: find.byType(EntranceFx), matching: find.byType(FadeTransition)), findsOneWidget);
        expect(find.descendant(of: find.byType(EntranceFx), matching: find.byType(SlideTransition)), findsOneWidget);

        // After completion, EntranceFx returns raw child with zero lingering transition/opacity layers.
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        expect(find.descendant(of: find.byType(EntranceFx), matching: find.byType(FadeTransition)), findsNothing);
        expect(find.descendant(of: find.byType(EntranceFx), matching: find.byType(SlideTransition)), findsNothing);
        expect(find.descendant(of: find.byType(EntranceFx), matching: find.byType(Opacity)), findsNothing);
        expect(find.text('hello-entrance'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('EntranceFx skips animation when mounted inside an already-scrolled ListView', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        final ctrl = ScrollController();
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(disableAnimations: false),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: SizedBox(
                width: 360,
                height: 400,
                child: ListView.builder(
                  controller: ctrl,
                  itemCount: 30,
                  itemBuilder: (_, i) => SizedBox(
                    height: 120,
                    child: i >= 10 ? EntranceFx(index: i, child: Text('scrolled-item-$i')) : Text('top-item-$i'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Scroll past 8px so newly built EntranceFx widgets mount inside an already-scrolled viewport.
        ctrl.jumpTo(1400);
        await tester.pump();

        final lateEntrance = find.ancestor(of: find.text('scrolled-item-12'), matching: find.byType(EntranceFx));
        expect(lateEntrance, findsOneWidget);
        expect(find.descendant(of: lateEntrance, matching: find.byType(FadeTransition)), findsNothing);
        expect(find.descendant(of: lateEntrance, matching: find.byType(SlideTransition)), findsNothing);
        expect(find.descendant(of: lateEntrance, matching: find.byType(Opacity)), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('SettingsPage renders and scrolls cleanly at 360x800', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(_wrapApp(settingsStore: store, child: const SettingsPage()));
      await _pumpSettleFrames(tester);

      final scrollView = find.byType(CustomScrollView);
      expect(scrollView, findsOneWidget);

      await tester.drag(scrollView, const Offset(0, -600));
      await _pumpSettleFrames(tester);
      await tester.drag(scrollView, const Offset(0, -600));
      await _pumpSettleFrames(tester);
      expect(tester.takeException(), isNull);
    });
  });
}
