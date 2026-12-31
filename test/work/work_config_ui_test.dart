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
import 'package:mewhub/data/provider_branding.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/settings/provider_detail_page.dart';
import 'package:mewhub/ui/settings/settings_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_install_guide_card.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_nodes_page.dart';
import 'package:mewhub/ui/work/work_preferences_page.dart';
import 'package:mewhub/ui/work/work_server_deploy_page.dart';
import 'package:mewhub/ui/work/work_sync_overview_page.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

// Self-signed ECDSA P-256 cert for 127.0.0.1 / localhost (matches work_net_spki_test.dart).
const _testCertPem =
    '-----BEGIN CERTIFICATE-----\n'
    'MIIByzCCAXGgAwIBAgIBKjAKBggqhkjOPQQDAjAqMRQwEgYDVQQKEwtNZXdIdWIg\n'
    'VGVzdDESMBAGA1UEAxMJMTI3LjAuMC4xMB4XDTI2MTIyNjE1MDI1MloXDTI3MTIy\n'
    'NjE2MDI1MlowKjEUMBIGA1UEChMLTWV3SHViIFRlc3QxEjAQBgNVBAMTCTEyNy4w\n'
    'LjAuMTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABKk6UUHgSMSK3ujjyDxDoTJr\n'
    'JcNetzaqDRiKAEj/oBo70HC7F4GMvvbxipcG7/YZygJsGxrFkX8qHTUMBu06L+qj\n'
    'gYcwgYQwDgYDVR0PAQH/BAQDAgKkMBMGA1UdJQQMMAoGCCsGAQUFBwMBMA8GA1Ud\n'
    'EwEB/wQFMAMBAf8wHQYDVR0OBBYEFMrcVMVm/Rh0RtMyjZ9mDVbgoFtrMC0GA1Ud\n'
    'EQQmMCSCCWxvY2FsaG9zdIIRbWV3aHViLW5vZGUubG9jYWyHBH8AAAEwCgYIKoZI\n'
    'zj0EAwIDSAAwRQIhAPnJiOge9ZnpexSpPP1LGbNukF9MmQM9x5Epsh86RxhaAiBP\n'
    'xXNBU8Q+w8Rr9eOf8c7jmgyLkbD1l/81y/TsEo3oFg==\n'
    '-----END CERTIFICATE-----\n';

const _testKeyPem =
    '-----BEGIN EC PRIVATE KEY-----\n'
    'MHcCAQEEII9Piv7yzBIDCX9QDTaWhP4HpcwBHkcZ/S3eV98uygqOoAoGCCqGSM49\n'
    'AwEHoUQDQgAEqTpRQeBIxIre6OPIPEOhMmslw163NqoNGIoASP+gGjvQcLsXgYy+\n'
    '9vGKlwbv9hnKAmwbGsWRfyodNQwG7Tov6g==\n'
    '-----END EC PRIVATE KEY-----\n';

const _expectedShortFingerprint = 'B576-AF95-FD53-D37C';

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 5));
    if (predicate()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
  }
  await tester.pump();
  expect(predicate(), isTrue, reason: 'Timed out waiting for async UI condition');
}

Future<T> _drain<T>(WidgetTester tester, Future<T> future, {Duration timeout = const Duration(seconds: 6)}) async {
  var done = false;
  late T value;
  Object? error;
  StackTrace? stack;
  unawaited(
    future.then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e, StackTrace st) {
        error = e;
        stack = st;
        done = true;
      },
    ),
  );
  final deadline = DateTime.now().add(timeout);
  while (!done && DateTime.now().isBefore(deadline)) {
    await tester.pump();
    if (done) break;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  await tester.pump();
  if (!done) fail('Timed out draining async future');
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  return value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late SettingsStore store;
  late AppDatabase db;
  late WorkAppState work;
  var storesDisposedInTest = false;
  final launchedUrls = <String>[];
  String clipboardText = '';

  const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mewhub_work_config_ui');
    AppPaths.support = tmp;
    AppPaths.cache = tmp;
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    store.update((s) => s.copyWith(language: AppLang.zh));
    await store.flush();
    db = await AppDatabase.open(p.join(tmp.path, 'mewhub.db'));
    work = WorkAppState(store: store, db: db);
    await work.init(autoConnect: false);
    storesDisposedInTest = false;
    I18n.apply(AppLang.zh);
    launchedUrls.clear();
    clipboardText = '';

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(urlLauncherChannel, (
      call,
    ) async {
      final args = call.arguments;
      if (args is Map && args['url'] is String) {
        launchedUrls.add(args['url'] as String);
      }
      return true;
    });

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

  Future<void> disposeStoresInTest(WidgetTester tester) async {
    if (storesDisposedInTest) return;
    storesDisposedInTest = true;
    work.dispose();
    store.dispose();
    await _drain(tester, store.flush());
  }

  tearDown(() async {
    if (!storesDisposedInTest) {
      work.dispose();
      store.dispose();
      await store.flush();
    }
    await db.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      urlLauncherChannel,
      null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await tmp.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 4) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    }
  });

  Widget wrapApp(Widget home, {bool includeWork = true, bool dark = false}) {
    final child = MaterialApp(theme: dark ? MewTheme.dark(0) : MewTheme.light(0), home: home);
    if (!includeWork) {
      return ChangeNotifierProvider<SettingsStore>.value(value: store, child: child);
    }
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsStore>.value(value: store),
        ChangeNotifierProvider<WorkAppState>.value(value: work),
      ],
      child: child,
    );
  }

  group('parseWorkNodeEndpoint', () {
    test('parses IP:port, domain, URLs, and IPv6 endpoints cleanly', () {
      expect(parseWorkNodeEndpoint('1.2.3.4:8443'), (address: '1.2.3.4', port: 8443, useTls: true));
      expect(parseWorkNodeEndpoint('work.example.com:9443'), (address: 'work.example.com', port: 9443, useTls: true));
      expect(parseWorkNodeEndpoint('work.example.com'), (address: 'work.example.com', port: 8443, useTls: true));
      expect(parseWorkNodeEndpoint('https://work.example.com'), (address: 'work.example.com', port: 443, useTls: true));
      expect(parseWorkNodeEndpoint('https://work.example.com/mewhub'), (
        address: 'https://work.example.com/mewhub',
        port: 443,
        useTls: true,
      ));
      expect(parseWorkNodeEndpoint('http://127.0.0.1:18080'), (address: '127.0.0.1', port: 18080, useTls: false));
      expect(parseWorkNodeEndpoint('[2001:db8::1]:9443'), (address: '2001:db8::1', port: 9443, useTls: true));
    });
  });

  group('WorkInstallGuideCard', () {
    testWidgets('customizes install script live, copies to clipboard, expands cheat sheet, and opens GitHub URLs', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrapApp(
          const Scaffold(
            body: SingleChildScrollView(padding: EdgeInsets.all(16), child: WorkInstallGuideCard()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Manual CLI fallback starts collapsed in v2.1.0; expand it before checking command text.
      expect(find.byKey(const ValueKey('install-command-text')), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('install-manual-cli-toggle')));
      await tester.tap(find.byKey(const ValueKey('install-manual-cli-toggle')));
      await tester.pumpAndSettle();

      SelectableText commandWidget() =>
          tester.widget<SelectableText>(find.byKey(const ValueKey('install-command-text')));

      expect(commandWidget().data, 'curl -fsSL $installScriptUrl | bash -s -- --port 8443');

      // Customize port, domain, mirror, docker, dev-tools
      await tester.ensureVisible(find.byKey(const ValueKey('install-port-field')));
      await tester.enterText(find.byKey(const ValueKey('install-port-field')), '9443');
      await tester.enterText(find.byKey(const ValueKey('install-domain-field')), 'work.example.com');
      await tester.tap(find.byKey(const ValueKey('install-mirror-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('GHFast 镜像加速').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('install-docker-toggle')));
      await tester.tap(find.byKey(const ValueKey('install-devtools-toggle')));
      await tester.pumpAndSettle();

      final expectedCmd = commandWidget().data!;
      expect(expectedCmd, contains('https://ghfast.top/$installScriptUrl'));
      expect(expectedCmd, contains('--port 9443'));
      expect(expectedCmd, contains('--domain work.example.com'));
      expect(expectedCmd, contains('--mirror https://ghfast.top/'));
      expect(expectedCmd, contains('--with-docker'));
      expect(expectedCmd, contains('--with-dev-tools'));

      // Copy button copies exact command
      await tester.tap(find.byKey(const ValueKey('install-copy-btn')));
      await tester.pump();
      expect(clipboardText, expectedCmd);

      // Expand management commands cheat sheet
      await tester.ensureVisible(find.byKey(const ValueKey('install-cheatsheet-toggle')));
      await tester.tap(find.byKey(const ValueKey('install-cheatsheet-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('mewhubctl status'), findsOneWidget);
      expect(find.text('mewhubctl doctor'), findsOneWidget);
      expect(find.text('mewhubctl pair'), findsOneWidget);
      expect(find.text('mewhubctl key rotate'), findsOneWidget);
      expect(find.text('mewhubctl upgrade'), findsOneWidget);
      expect(find.text('mewhubctl rollback'), findsOneWidget);

      // Launch external GitHub URLs
      for (final (key, expectedUrl) in <(String, String)>[
        ('install-link-tutorial', tutorialUrl),
        ('install-link-repo', repoUrl),
        ('install-link-releases', releasesUrl),
      ]) {
        final finder = find.byKey(ValueKey(key));
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
        expect(launchedUrls.last, expectedUrl);
      }

      // Advance past toast/copy timers cleanly
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });

  group('WorkNodesPage & WorkNodeConnectPage', () {
    testWidgets('WorkNodesPage separates deploy/connect CTAs from WorkInstallGuideCard and renders node badges', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrapApp(const WorkNodesPage()));
      await tester.pumpAndSettle();

      expect(find.byType(WorkInstallGuideCard), findsNothing);
      expect(find.byKey(const ValueKey('work-nodes-ssh-deploy-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-nodes-empty-add-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-nodes-tutorial-btn')), findsOneWidget);

      // Add a node with update available and verify card rendering + top deploy/connect bar
      final node = WorkNode(
        id: 'node-tokyo',
        name: 'Tokyo VPS',
        address: 'tokyo.example.com',
        port: 8443,
        securityTier: WorkSecurityTier.tierS,
        packVersion: '2.0.0',
        availablePackVersion: '2.0.1',
        online: true,
        latencyMs: 36,
      );
      await tester.runAsync(() => work.saveNode(node));
      await tester.pumpAndSettle();

      expect(find.byType(WorkInstallGuideCard), findsNothing);
      expect(find.byKey(const ValueKey('work-nodes-deploy-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-nodes-connect-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-node-card-node-tokyo')), findsOneWidget);
      expect(find.text('Tokyo VPS'), findsOneWidget);
      expect(find.text('Codex CLI'), findsOneWidget);
      expect(find.text('tokyo.example.com:8443'), findsOneWidget);
      expect(find.text('36ms'), findsOneWidget);
      expect(find.text('Tier-S'), findsOneWidget);
      expect(find.text('WorkPack 2.0.0'), findsOneWidget);
      expect(find.byKey(const ValueKey('work-node-update-badge-node-tokyo')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('WorkNodeConnectPage auto-fills from pasted mewhub://pair/v1 URI', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      clipboardText = buildPairUri(
        const WorkPairPayload(
          nodeId: 'node-qr-1',
          nodeName: 'Singapore Box',
          address: 'sg.example.com',
          port: 9443,
          certPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
          certPinShort: _expectedShortFingerprint,
          accessSecret: 'mew_live_qr_secret',
        ),
      );

      await tester.pumpWidget(wrapApp(const WorkNodeConnectPage()));
      await tester.pumpAndSettle();

      // Quick port chips and deploy-center link are present without embedded install guide clutter.
      expect(find.byType(WorkInstallGuideCard), findsNothing);
      expect(find.byKey(const ValueKey('work-connect-port-8443')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-connect-port-8445')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-connect-goto-deploy-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('work-connect-paste-uri-btn')));
      await tester.pumpAndSettle();

      final nameField = tester.widget<TextField>(find.byKey(const ValueKey('work-connect-name-field')));
      final addrField = tester.widget<TextField>(find.byKey(const ValueKey('work-connect-address-field')));
      final secretField = tester.widget<TextField>(find.byKey(const ValueKey('work-connect-secret-field')));

      expect(nameField.controller!.text, 'Singapore Box');
      expect(addrField.controller!.text, 'sg.example.com:9443');
      expect(secretField.controller!.text, 'mew_live_qr_secret');
      expect(find.byKey(const ValueKey('work-connect-pinned-fp-badge')), findsOneWidget);
      expect(find.text('sg.example.com:9443'), findsWidgets);
      expect(find.text('TLS 指纹 $_expectedShortFingerprint'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('WorkNodeConnectPage completes real self-signed TLS TOFU verification and initial E2EE sync dialog', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = _DirectHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);

      // Give Zako an API key so it is pre-selected in the initial sync dialog
      store.upsertProvider(store.value.providers.first.copyWith(apiKey: 'sk-zako-test-key'));
      await tester.runAsync(store.flush);

      var snapshotReceived = false;
      late HttpServer server;
      WebSocket? serverWs;
      late WorkDeviceKeys serverKeys;

      await tester.runAsync(() async {
        serverKeys = await generateDeviceKeys(deviceId: 'srv-tofu');
        final ctx = SecurityContext()
          ..useCertificateChainBytes(utf8.encode(_testCertPem))
          ..usePrivateKeyBytes(utf8.encode(_testKeyPem));
        server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, ctx);
        server.listen((req) async {
          if (req.uri.path == '/healthz') {
            req.response.write('ok');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/api/v1/auth/connect') {
            final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'access_token': 'mhb_live_token_tofu',
                'device_id': body['device_id'],
                'node_id': 'node-tofu-1',
                'node_name': 'Self-Signed VPS',
                'e2ee_pub': serverKeys.x25519PubB64,
                'protocol_version': 1,
                'capabilities': {'pack_version': '2.0.0', 'codex_version': '0.180.0', 'security_tier': 'Tier-S'},
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/api/v1/sync/snapshot') {
            snapshotReceived = true;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'revision': 1, 'conflicts': const <Object>[]}));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/api/v1/ws') {
            serverWs = await WebSocketTransformer.upgrade(req);
            serverWs!.listen((_) {});
            return;
          }
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{}');
          await req.response.close();
        });
      });
      addTearDown(() async {
        await serverWs?.close();
        await server.close(force: true);
      });

      await tester.pumpWidget(
        wrapApp(
          Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  key: const ValueKey('open-connect'),
                  onPressed: () =>
                      Navigator.of(ctx).push(MaterialPageRoute<void>(builder: (_) => const WorkNodeConnectPage())),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('open-connect')));
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const ValueKey('work-connect-name-field')), 'Tokyo TOFU');
      await tester.enterText(find.byKey(const ValueKey('work-connect-address-field')), '127.0.0.1:${server.port}');
      await tester.enterText(find.byKey(const ValueKey('work-connect-secret-field')), 'mew_live_test_secret');
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('work-connect-submit-btn')));
      await _pumpUntil(tester, () => find.byKey(const ValueKey('work-tofu-dialog')).evaluate().isNotEmpty);

      // TOFU dialog must appear with the exact short fingerprint
      expect(find.byKey(const ValueKey('work-tofu-dialog')), findsOneWidget);
      expect(find.text(_expectedShortFingerprint), findsOneWidget);

      // Confirm TOFU -> binds node and opens initial sync allowlist dialog
      await tester.tap(find.byKey(const ValueKey('work-tofu-confirm-btn')));
      await _pumpUntil(tester, () => find.byKey(const ValueKey('work-initial-sync-dialog')).evaluate().isNotEmpty);

      expect(find.byKey(const ValueKey('work-initial-sync-dialog')), findsOneWidget);
      expect(work.nodes.any((n) => n.id == 'node-tofu-1' && n.name == 'Tokyo TOFU'), isTrue);

      // Confirm initial E2EE sync
      await tester.tap(find.byKey(const ValueKey('work-initial-sync-confirm-btn')));
      await _pumpUntil(tester, () => snapshotReceived);
      await _drain(tester, store.flush());

      expect(store.value.work.syncedProvidersFor('node-tofu-1'), contains(zakoProviderId));
      expect(snapshotReceived, isTrue);

      await _drain(tester, work.disconnectNode('node-tofu-1'));
      await tester.runAsync(() async {
        await serverWs?.close();
        await server.close(force: true);
      });
      await tester.pump(const Duration(seconds: 25));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
      await disposeStoresInTest(tester);
    });
  });

  group('WorkNodeDetailPage, WorkSyncOverviewPage & WorkPreferencesPage', () {
    testWidgets('WorkNodeDetailPage edits provider sync, overrides, policy, and executes remote wipe', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = _DirectHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);

      String? wipedScope;
      late HttpServer server;
      late WorkDeviceKeys deviceKeys;

      await tester.runAsync(() async {
        deviceKeys = await generateDeviceKeys(deviceId: 'dev-detail');
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path == '/api/v1/admin/wipe') {
            final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
            wipedScope = body['scope'] as String?;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'entities_cleared': 3, 'wiped_at': 1700000000000}));
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write('{}');
          await req.response.close();
        });

        final node = WorkNode(
          id: 'node-detail-1',
          name: 'Build Box',
          address: '127.0.0.1',
          port: server.port,
          useTls: false,
          spkiPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
          securityTier: WorkSecurityTier.tierS,
          packVersion: '2.0.0',
          codexVersion: '0.180.0',
          online: true,
          latencyMs: 18,
        );
        final secrets = WorkNodeSecrets(
          accessSecret: 'mew_live_detail',
          deviceId: deviceKeys.deviceId,
          deviceEd25519PrivB64: deviceKeys.ed25519PrivB64,
          deviceEd25519PubB64: deviceKeys.ed25519PubB64,
          deviceX25519PrivB64: deviceKeys.x25519PrivB64,
          deviceX25519PubB64: deviceKeys.x25519PubB64,
          nodeX25519PubB64: deviceKeys.x25519PubB64,
          accessToken: 'mhb_live_detail_token',
        );
        await work.saveNode(node, secrets: secrets);
      });
      addTearDown(() => server.close(force: true));

      await tester.pumpWidget(wrapApp(const WorkNodeDetailPage(nodeId: 'node-detail-1')));
      await tester.pumpAndSettle();

      // Section 1: Connection & Security sub-page displays SPKI fingerprint
      final connNav = find.byKey(const ValueKey('node-settings-nav-connection'));
      expect(connNav, findsOneWidget);
      await tester.tap(connNav);
      await tester.pumpAndSettle();
      expect(find.text(_expectedShortFingerprint), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Section 2: Config & Capability Sync sub-page toggles provider sync & Base URL override
      final syncNav = find.byKey(const ValueKey('node-settings-nav-sync'));
      await tester.scrollUntilVisible(syncNav, 250, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(syncNav);
      await tester.pumpAndSettle();
      await tester.tap(syncNav);
      await tester.pumpAndSettle();

      final providerSwitch = find.byKey(const ValueKey('node-provider-switch-$zakoProviderId'));
      await tester.scrollUntilVisible(providerSwitch, 250, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(providerSwitch);
      await tester.pumpAndSettle();
      await tester.tap(providerSwitch);
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();
      expect(store.value.work.syncedProvidersFor('node-detail-1'), contains(zakoProviderId));

      // Edit Per-Node Base URL override
      final overrideBtn = find.byKey(const ValueKey('node-provider-override-$zakoProviderId'));
      await tester.tap(overrideBtn);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('override-base-url-field')), 'https://mirror.internal/v1');
      await tester.tap(find.byKey(const ValueKey('override-save-btn')));
      await _pumpUntil(
        tester,
        () => work.nodes.firstWhere((n) => n.id == 'node-detail-1').providerOverrides[zakoProviderId] != null,
      );
      expect(
        work.nodes.firstWhere((n) => n.id == 'node-detail-1').providerOverrides[zakoProviderId]?.baseUrl,
        'https://mirror.internal/v1',
      );

      // Clear the top-mounted save toast and return to node settings overview.
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Section 3: Engine & Runtime Policy sub-page changes approval policy
      final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
      await tester.scrollUntilVisible(engineNav, 250, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(engineNav);
      await tester.pumpAndSettle();
      await tester.tap(engineNav);
      await tester.pumpAndSettle();

      final policySeg = find.byKey(const ValueKey('node-detail-policy-segment'));
      await tester.scrollUntilVisible(policySeg, 300, scrollable: find.byType(Scrollable).first);
      final sandboxAuto = find.descendant(of: policySeg, matching: find.text('沙箱自动'));
      await Scrollable.ensureVisible(tester.element(sandboxAuto), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(sandboxAuto);
      await _pumpUntil(
        tester,
        () =>
            work.nodes.firstWhere((n) => n.id == 'node-detail-1').defaultApprovalPolicy ==
            WorkApprovalPolicy.sandboxAuto,
      );
      expect(
        work.nodes.firstWhere((n) => n.id == 'node-detail-1').defaultApprovalPolicy,
        WorkApprovalPolicy.sandboxAuto,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      // Section 5: Remote Wipe two-step confirmation on overview Danger Zone
      final wipeBtn = find.byKey(const ValueKey('node-detail-wipe-btn'));
      await tester.scrollUntilVisible(wipeBtn, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(wipeBtn);
      await tester.pumpAndSettle();
      await tester.tap(wipeBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('node-wipe-dialog')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('node-wipe-confirm-btn')));
      await _pumpUntil(tester, () => wipedScope != null);
      expect(wipedScope, 'secrets_only');

      await tester.pump(const Duration(seconds: 25));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    });

    testWidgets('WorkSyncOverviewPage toggles sync matrix and revokes provider globally', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = _DirectHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);

      var revokedEntityIds = <String>[];
      late HttpServer server;

      await tester.runAsync(() async {
        final keys = await generateDeviceKeys(deviceId: 'dev-sync');
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path == '/api/v1/sync/revoke') {
            final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
            revokedEntityIds = (body['entity_ids'] as List<dynamic>).cast<String>();
            req.response.headers.contentType = ContentType.json;
            req.response.write('{}');
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write('{}');
          await req.response.close();
        });

        await work.saveNode(
          WorkNode(id: 'node-sync-1', name: 'EU Node', address: '127.0.0.1', port: server.port, useTls: false),
          secrets: WorkNodeSecrets(
            deviceId: keys.deviceId,
            deviceEd25519PrivB64: keys.ed25519PrivB64,
            deviceEd25519PubB64: keys.ed25519PubB64,
            deviceX25519PrivB64: keys.x25519PrivB64,
            deviceX25519PubB64: keys.x25519PubB64,
            nodeX25519PubB64: keys.x25519PubB64,
            accessToken: 'mhb_live_sync_token',
          ),
        );
      });
      addTearDown(() => server.close(force: true));

      await tester.pumpWidget(wrapApp(const WorkSyncOverviewPage()));
      await tester.pumpAndSettle();

      final chip = find.byKey(const ValueKey('sync-matrix-chip-$zakoProviderId-node-sync-1'));
      expect(chip, findsOneWidget);
      await tester.tap(chip);
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();
      expect(store.value.work.syncedProvidersFor('node-sync-1'), contains(zakoProviderId));

      final revokeBtn = find.byKey(const ValueKey('sync-overview-revoke-$zakoProviderId'));
      expect(revokeBtn, findsOneWidget);
      await tester.tap(revokeBtn);
      await tester.pumpAndSettle();

      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('全网吊销')));
      await _pumpUntil(
        tester,
        () =>
            revokedEntityIds.isNotEmpty && !store.value.work.syncedProvidersFor('node-sync-1').contains(zakoProviderId),
      );
      await tester.pump();
      await tester.runAsync(store.flush);

      expect(revokedEntityIds, contains('provider:$zakoProviderId'));
      expect(store.value.work.syncedProvidersFor('node-sync-1'), isNot(contains(zakoProviderId)));

      await tester.pump(const Duration(seconds: 25));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    });

    testWidgets(
      'WorkPreferencesPage updates preferences and persists webhook token exclusively in work secure storage',
      (tester) async {
        tester.view.physicalSize = const Size(412, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(wrapApp(const WorkPreferencesPage()));
        await tester.pumpAndSettle();

        // Top-bar quick switch preference tile was removed (mode switching is sidebar-only)
        expect(find.byKey(const ValueKey('work-pref-header-switch')), findsNothing);

        // Change default approval policy
        final policySeg = find.byKey(const ValueKey('work-pref-policy-segment'));
        await tester.tap(find.descendant(of: policySeg, matching: find.text('仅规划')));
        await tester.runAsync(store.flush);
        await tester.pumpAndSettle();
        expect(store.value.work.defaultApprovalPolicy, 'plan');

        // Enter webhook URL & secret token and verify secure storage separation
        await tester.tap(find.byKey(const ValueKey('work-pref-webhook-enabled')));
        await _drain(tester, store.flush());
        await tester.enterText(find.byKey(const ValueKey('work-pref-webhook-url')), 'https://api.day.app/demo');
        await tester.enterText(find.byKey(const ValueKey('work-pref-webhook-token')), 'wh_secret_999');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await _drain(tester, store.flush());
        await tester.pumpAndSettle();

        expect(await _drain(tester, store.getWorkWebhookToken()), 'wh_secret_999');
        final rawJson = await tester.runAsync(() => File(AppPaths.settingsPath).readAsString());
        expect(rawJson, isNot(contains('wh_secret_999')));

        // Switch mirror preset
        final mirrorDropdown = find.byKey(const ValueKey('work-pref-mirror-dropdown'));
        await tester.scrollUntilVisible(mirrorDropdown, 250, scrollable: find.byType(Scrollable).first);
        await tester.ensureVisible(mirrorDropdown);
        await tester.pumpAndSettle();
        await tester.tap(mirrorDropdown);
        await tester.pumpAndSettle();
        await tester.tap(find.text('GHFast 镜像加速').last);
        await _drain(tester, store.flush());
        await tester.pumpAndSettle();
        expect(store.value.work.preferredMirrorPrefix, 'https://ghfast.top/');

        await tester.pump(const Duration(seconds: 3));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await disposeStoresInTest(tester);
      },
    );
  });

  group('SettingsPage & ProviderDetailPage compatibility and narrow layout', () {
    testWidgets('SettingsPage renders Remote Work group safely with and without WorkAppState', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // Without WorkAppState (legacy test tree compatibility)
      await tester.pumpWidget(wrapApp(const SettingsPage(), includeWork: false));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('云电脑与远端开发'), 260, scrollable: find.byType(Scrollable).first);
      expect(find.text('云电脑与远端开发'), findsOneWidget);
      expect(find.text('云电脑节点'), findsOneWidget);
      expect(find.text('GitHub 集成'), findsOneWidget);
      expect(find.text('密钥与配置同步'), findsOneWidget);
      expect(find.text('Agent 策略与 Ultra 模式'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // With WorkAppState populated
      await tester.runAsync(
        () => work.saveNode(
          WorkNode(id: 'node-s1', name: 'Prod', address: 'prod.example.com', online: true, latencyMs: 28),
        ),
      );
      store.update(
        (s) => s.copyWith(
          work: s.work.copyWith(
            syncedProvidersByNode: const {
              'node-s1': [zakoProviderId],
            },
          ),
        ),
      );
      await tester.runAsync(store.flush);

      await tester.pumpWidget(wrapApp(const SettingsPage(), includeWork: true));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('云电脑节点'), 260, scrollable: find.byType(Scrollable).first);
      expect(find.text('1/1 在线 · 28ms'), findsOneWidget);
      expect(find.text('已授权同步 1 个供应商'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await disposeStoresInTest(tester);
    });

    testWidgets('ProviderDetailPage shows setup CTA without nodes and interactive sync chips with nodes', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // Without WorkAppState
      await tester.pumpWidget(wrapApp(const ProviderDetailPage(providerId: zakoProviderId), includeWork: false));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('provider-work-setup-cta')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const ValueKey('provider-work-setup-cta')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // With WorkAppState & node
      await tester.runAsync(
        () => work.saveNode(WorkNode(id: 'node-p1', name: 'GPU Rig', address: 'gpu.example.com', online: true)),
      );
      await tester.pumpWidget(wrapApp(const ProviderDetailPage(providerId: zakoProviderId), includeWork: true));
      await tester.pumpAndSettle();
      final chip = find.byKey(const ValueKey('provider-work-sync-chip-node-p1'));
      await tester.scrollUntilVisible(chip, 300, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      expect(chip, findsOneWidget);
      await tester.tap(chip);
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();
      expect(store.value.work.syncedProvidersFor('node-p1'), contains(zakoProviderId));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('all Remote Work config pages fit 320x700 narrow phones in dark mode under reduced motion', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.runAsync(
        () => work.saveNode(
          WorkNode(
            id: 'node-narrow',
            name: 'Very Long Remote Server Name For Narrow Phone Layout Check',
            address: 'very-long-hostname.example.com',
            port: 8443,
            packVersion: '2.0.0',
            availablePackVersion: '2.0.1',
            online: true,
            latencyMs: 45,
          ),
        ),
      );

      for (final page in <Widget>[
        const WorkNodesPage(),
        const WorkNodeConnectPage(),
        const WorkServerDeployPage(),
        const WorkServerDeployPage(args: WorkServerDeployArgs(initialMode: WorkDeployMode.manual)),
        const WorkNodeDetailPage(nodeId: 'node-narrow'),
        const WorkSyncOverviewPage(),
        const WorkPreferencesPage(),
      ]) {
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(320, 700), disableAnimations: true),
            child: wrapApp(page, dark: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'No overflow or ticker leak on ${page.runtimeType}');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });
  });
}
