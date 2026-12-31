import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/desktop_secret_vault.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/background_generation.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/work/work_models.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('mewhub_work_storage');
    AppPaths.support = tempDir;
    AppPaths.cache = tempDir;
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('io.github.mizaawa.mewhub/chat_generation'),
      null,
    );
    await tempDir.delete(recursive: true);
  });

  group('AppDatabase v2 -> v3 migration & Work CRUD', () {
    test('losslessly migrates an existing v2 SQLite database to v3 with all 4 work tables', () async {
      final dbPath = p.join(tempDir.path, 'legacy_v2.db');
      final legacy = await openDatabase(
        dbPath,
        version: 2,
        onCreate: (db, v) async {
          await db.execute('''CREATE TABLE conversations(
            id TEXT PRIMARY KEY,
            assistant_id TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            pinned INTEGER NOT NULL DEFAULT 0,
            folder TEXT,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            preview TEXT NOT NULL DEFAULT '',
            search_text TEXT NOT NULL DEFAULT '',
            data TEXT NOT NULL)''');
          await db.execute('''CREATE TABLE memories(
            id TEXT PRIMARY KEY,
            assistant_id TEXT,
            content TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL)''');
          await db.execute('''CREATE TABLE favorites(
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            message_id TEXT NOT NULL UNIQUE,
            snapshot TEXT NOT NULL,
            created_at INTEGER NOT NULL)''');
          await db.execute('''CREATE TABLE usage_stats(
            day TEXT NOT NULL,
            model_id TEXT NOT NULL,
            model_name TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL DEFAULT 'chat',
            requests INTEGER NOT NULL DEFAULT 0,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            cached_tokens INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(day, model_id, source))''');
          await db.execute('''CREATE TABLE app_launches(
            day TEXT PRIMARY KEY,
            launches INTEGER NOT NULL DEFAULT 0)''');
          await db.insert('app_launches', {'day': '2026-12-25', 'launches': 7});
        },
      );
      await legacy.close();

      final db = await AppDatabase.open(dbPath);
      addTearDown(db.close);

      // Existing v2 data is preserved.
      expect(await db.appLaunchCount(), 7);

      // Work nodes CRUD.
      final node = WorkNode(
        id: 'node-1',
        name: 'VPS Tokyo',
        address: '1.2.3.4',
        port: 8443,
        spkiPin: 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM',
        securityTier: WorkSecurityTier.tierS,
        packVersion: '2.0.0',
        codexVersion: '0.180.0',
        providerOverrides: {'p-openai': const WorkProviderOverride(baseUrl: 'https://override.example/v1')},
      );
      await db.saveWorkNode(node);
      final loadedNode = await db.getWorkNode('node-1');
      expect(loadedNode, isNotNull);
      expect(loadedNode!.name, 'VPS Tokyo');
      expect(loadedNode.securityTier, WorkSecurityTier.tierS);
      expect(loadedNode.providerOverrides['p-openai']?.baseUrl, 'https://override.example/v1');

      // Work sessions CRUD.
      final session = WorkSession(
        id: 'ses-1',
        nodeId: 'node-1',
        workspacePath: '/srv/app',
        title: 'Refactor auth',
        state: WorkSessionState.running,
        approvalPolicy: WorkApprovalPolicy.sandboxAuto,
      );
      await db.saveWorkSession(session);
      expect((await db.listWorkSessions(nodeId: 'node-1')).single.title, 'Refactor auth');

      // Work events batch insert + afterSeq query + deduplication.
      await db.insertWorkEvents([
        const WorkEvent(
          eventId: 'e1',
          sessionId: 'ses-1',
          seq: 1,
          tsMs: 1000,
          type: 'turn.started',
          payload: {'prompt': 'hi'},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 'ses-1',
          seq: 2,
          tsMs: 1100,
          type: 'message.delta',
          payload: {'delta': 'ok'},
        ),
        // Duplicate event_id and seq should be ignored safely.
        const WorkEvent(
          eventId: 'e2',
          sessionId: 'ses-1',
          seq: 2,
          tsMs: 1100,
          type: 'message.delta',
          payload: {'delta': 'dup'},
        ),
      ]);
      expect((await db.listWorkEvents('ses-1')).length, 2);
      expect((await db.listWorkEvents('ses-1', afterSeq: 1)).single.seq, 2);
      expect(await db.maxWorkEventSeq('ses-1'), 2);

      // Work outbox enqueue + idempotent dedup + retry counter + delete.
      await db.enqueueWorkOutbox(
        const WorkOutboxItem(
          id: 'ob-1',
          sessionId: 'ses-1',
          nodeId: 'node-1',
          clientMsgId: 'msg-v7-1',
          kind: 'turn.start',
          payload: {'prompt': 'run tests'},
          createdAtMs: 2000,
        ),
      );
      await db.enqueueWorkOutbox(
        const WorkOutboxItem(
          id: 'ob-dup',
          sessionId: 'ses-1',
          nodeId: 'node-1',
          clientMsgId: 'msg-v7-1',
          kind: 'turn.start',
          payload: {'prompt': 'run tests'},
          createdAtMs: 2001,
        ),
      );
      var outbox = await db.listWorkOutbox(nodeId: 'node-1');
      expect(outbox.length, 1);
      await db.incrementWorkOutboxRetry('ob-1', lastError: 'offline');
      outbox = await db.listWorkOutbox(nodeId: 'node-1');
      expect(outbox.single.retryCount, 1);
      expect(outbox.single.lastError, 'offline');
      await db.deleteWorkOutboxByClientMsgId('msg-v7-1');
      expect(await db.listWorkOutbox(nodeId: 'node-1'), isEmpty);

      // Usage tracking with source='work'.
      await db.recordUsage('gpt-5.3-codex', 'GPT-5.3 Codex', 1200, 450, 300, source: 'work');
      final bySource = await db.usageBySource();
      expect(bySource.any((r) => r['source'] == 'work' && r['input'] == 1200), isTrue);

      // Deleting node cascades sessions & events cleanly.
      await db.deleteWorkNode('node-1');
      expect(await db.listWorkNodes(), isEmpty);
      expect(await db.listWorkSessions(), isEmpty);
      expect(await db.listWorkEvents('ses-1'), isEmpty);
    });
  });

  group('WorkPreferences & isolated mewhub.work.secrets.v1', () {
    test('legacy settings.json loads with safe WorkPreferences defaults', () {
      final legacy = AppSettings.fromJson(const {'themeMode': 'dark'});
      expect(legacy.work.showHeaderSwitch, isTrue);
      expect(legacy.work.defaultApprovalPolicy, 'ask');
      expect(legacy.work.globalWebhook.enabled, isFalse);
      expect(legacy.work.syncedProvidersByNode, isEmpty);
    });

    test(
      'work secrets stay strictly in mewhub.work.secrets.v1 and never leak into settings.json or mewhub.secrets.v1',
      () async {
        final store = await SettingsStore.load();
        store.update(
          (s) => s.copyWith(
            work: s.work.copyWith(
              showHeaderSwitch: false,
              defaultApprovalPolicy: 'sandbox_auto',
              globalWebhook: const WorkWebhookSettings(
                enabled: true,
                provider: 'telegram',
                url: 'https://api.telegram.org',
                token: 'tg-super-secret-token',
                chatId: '123456',
              ),
              syncedProvidersByNode: const {
                'node-1': ['p-openai'],
              },
            ),
          ),
        );
        await store.saveWorkNodeSecrets(
          'node-1',
          const WorkNodeSecrets(
            accessSecret: 'mew_live_secret_value',
            deviceId: 'dev-1',
            deviceEd25519PrivB64: 'ed-priv-secret',
            deviceEd25519PubB64: 'ed-pub',
            deviceX25519PrivB64: 'x-priv-secret',
            nodeX25519PubB64: 'node-x-pub',
            accessToken: 'mhb_bearer_token',
            spkiPin: 'pin-abc',
          ),
        );
        await store.flush();

        // Verify zero leakage into settings.json.
        final diskSettings = await File(AppPaths.settingsPath).readAsString();
        for (final secret in ['tg-super-secret-token', 'mew_live_secret_value', 'ed-priv-secret', 'mhb_bearer_token']) {
          expect(diskSettings.contains(secret), isFalse, reason: '$secret leaked into settings.json');
        }

        // Verify zero leakage into chat secure storage key mewhub.secrets.v1.
        const secure = FlutterSecureStorage();
        final useDesktopVault = !kIsWeb && (Platform.isLinux || Platform.isWindows);
        final desktopVault = useDesktopVault ? DesktopSecretVault(supportDir: AppPaths.support.path) : null;
        final chatSecretsRaw =
            (useDesktopVault
                ? await desktopVault!.read('mewhub.secrets.v1')
                : await secure.read(key: 'mewhub.secrets.v1')) ??
            '';
        expect(chatSecretsRaw.contains('tg-super-secret-token'), isFalse);
        expect(chatSecretsRaw.contains('mew_live_secret_value'), isFalse);
        expect(chatSecretsRaw.contains('mhb_bearer_token'), isFalse);

        // Verify mewhub.work.secrets.v1 holds both node secrets and webhook token.
        final workSecretsRaw = useDesktopVault
            ? await desktopVault!.read('mewhub.work.secrets.v1')
            : await secure.read(key: 'mewhub.work.secrets.v1');
        expect(workSecretsRaw, isNotNull);
        final workMap = jsonDecode(workSecretsRaw!) as Map<String, dynamic>;
        expect(workMap['webhookToken'], 'tg-super-secret-token');
        if (useDesktopVault) {
          expect(await secure.read(key: 'mewhub.work.secrets.v1'), isNull);
          expect(await secure.read(key: DesktopSecretVault.masterKeyName), isNotNull);
          final rawVaultFile = await desktopVault!.vaultFile.readAsString();
          expect(rawVaultFile.contains('tg-super-secret-token'), isFalse);
          expect(rawVaultFile.contains('mew_live_secret_value'), isFalse);
        }

        // Reloading restores everything cleanly.
        final reloaded = await SettingsStore.load();
        expect(reloaded.value.work.showHeaderSwitch, isFalse);
        expect(reloaded.value.work.defaultApprovalPolicy, 'sandbox_auto');
        expect(reloaded.value.work.globalWebhook.token, 'tg-super-secret-token');
        expect(reloaded.value.work.syncedProvidersFor('node-1'), ['p-openai']);
        final loadedSecrets = await reloaded.getWorkNodeSecrets('node-1');
        expect(loadedSecrets?.accessSecret, 'mew_live_secret_value');
        expect(loadedSecrets?.accessToken, 'mhb_bearer_token');
        expect(loadedSecrets?.deviceId, 'dev-1');

        await reloaded.deleteWorkNodeSecrets('node-1');
        expect(await reloaded.getWorkNodeSecrets('node-1'), isNull);
      },
    );
  });

  group('BackgroundGeneration Android & iOS channel', () {
    test('invokes chat_generation channel on both Android and iOS and catches MissingPluginException', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('io.github.mizaawa.mewhub/chat_generation');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await BackgroundGeneration.start('work:ses-1');
      await BackgroundGeneration.stop('work:ses-1');

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await BackgroundGeneration.start('chat:c-1');

      expect(calls.map((c) => '${c.method}:${(c.arguments as Map)['conversationId']}'), [
        'start:work:ses-1',
        'stop:work:ses-1',
        'start:chat:c-1',
      ]);

      // Remove handler -> MissingPluginException is safely swallowed without throwing.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await BackgroundGeneration.start('work:ses-2');
    });
  });
}
