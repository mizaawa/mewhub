import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/backup.dart';
import 'package:mewhub/data/chat_folder.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/models_misc.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/pages/backup_restore.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/work/work_app_state.dart';
import 'package:mewhub/work/work_models.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _seedRichDatabase(Directory root, AppDatabase db, AppSettings settings) async {
  AppPaths.support = root;
  AppPaths.cache = root;

  final chat = Conversation(
    id: 'chat-scope-1',
    assistantId: settings.currentAssistantId,
    title: 'Selective chat',
    folder: 'folder-a',
    nodes: [
      MessageNode(messages: [ChatMessage.text(Role.user, 'Keep this chat')]),
    ],
  );
  await db.saveConversation(chat);
  await db.saveMemory(MemoryItem(id: 'mem-scope-1', content: 'Scoped memory'));
  await db.addFavorite(
    FavoriteItem(
      id: 'fav-scope-1',
      conversationId: chat.id,
      messageId: chat.nodes.single.current.id,
      snapshot: '{"title":"Selective chat"}',
    ),
  );

  final node = WorkNode(
    id: 'node-scope-1',
    name: 'Cloud Dev Box',
    address: '10.0.0.10',
    port: 8443,
    defaultEngineId: 'codex-appserver',
    webhookOverride: const WorkWebhookConfig(enabled: true, url: 'https://hook.local', token: 'node-wh-token'),
  );
  await db.saveWorkNode(node);

  final session = WorkSession(
    id: 'ws-scope-1',
    nodeId: node.id,
    workspacePath: '/opt/project',
    workspaceName: 'project',
    title: 'Refactor upload pipeline',
  );
  await db.saveWorkSession(session);
  await db.insertWorkEvents([
    WorkEvent(
      eventId: 'ev-scope-1',
      nodeId: node.id,
      sessionId: session.id,
      seq: 1,
      tsMs: 1700000000000,
      type: 'turn.started',
      payload: const {'prompt': 'Fix WebDAV'},
    ),
    WorkEvent(
      eventId: 'ev-scope-2',
      nodeId: node.id,
      sessionId: session.id,
      seq: 2,
      tsMs: 1700000001000,
      type: 'turn.completed',
      payload: const {'summary': 'Fixed'},
    ),
  ]);

  await db.recordUsage('gpt-5', 'GPT-5', 250, 120, 60);
  await db.recordAppLaunch();

  final file = File('${AppPaths.files.path}/photo.bin');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(List<int>.filled(2048, 7));
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Selective backup round trips', () {
    test('chats-only backup excludes other sections and preserves local settings on restore', () async {
      final root = await Directory.systemTemp.createTemp('mewhub_scope_chats');
      addTearDown(() => root.delete(recursive: true));
      final srcDir = Directory('${root.path}/src')..createSync();
      final dstDir = Directory('${root.path}/dst')..createSync();

      final sourceSettings = AppSettings.initial().copyWith(
        chatFolders: [ChatFolder(id: 'folder-a', assistantId: AppSettings.initial().currentAssistantId, name: 'Src')],
      );
      final srcDb = await AppDatabase.open('${srcDir.path}/mewhub.db');
      await _seedRichDatabase(srcDir, srcDb, sourceSettings);

      const scope = BackupScopeOptions(
        includeSettings: false,
        includeChats: true,
        includeWorkMode: false,
        includeFiles: false,
        includeUsage: false,
        includeSecrets: false,
      );
      final bytes = await BackupService(srcDb).build(sourceSettings, scope: scope);
      await srcDb.close();

      final archive = ZipDecoder().decodeBytes(bytes);
      expect(archive.findFile('manifest.json'), isNotNull);
      expect(archive.findFile('conversations.jsonl'), isNotNull);
      expect(archive.findFile('memories.json'), isNotNull);
      expect(archive.findFile('favorites.json'), isNotNull);
      expect(archive.findFile('settings.json'), isNull);
      expect(archive.findFile('work_nodes.json'), isNull);
      expect(archive.findFile('work_sessions.jsonl'), isNull);
      expect(archive.findFile('work_events.jsonl'), isNull);
      expect(archive.findFile('work_secrets.json'), isNull);
      expect(archive.findFile('usage.json'), isNull);
      expect(archive.findFile('app_launches.json'), isNull);
      expect(archive.files.where((f) => f.name.startsWith('files/')), isEmpty);

      AppPaths.support = dstDir;
      final dstDb = await AppDatabase.open('${dstDir.path}/mewhub.db');
      addTearDown(dstDb.close);
      final localSettings = AppSettings.initial().copyWith(
        chatFolders: [
          ChatFolder(id: 'local-only', assistantId: AppSettings.initial().currentAssistantId, name: 'Keep'),
        ],
      );

      final restoredSettings = await BackupService(dstDb).restore(bytes, localSettings);
      expect(restoredSettings.chatFolders.single.id, 'local-only');
      expect((await dstDb.getConversation('chat-scope-1'))?.title, 'Selective chat');
      expect((await dstDb.allMemories()).single.content, 'Scoped memory');
      expect((await dstDb.favorites()).single.id, 'fav-scope-1');
      expect(await dstDb.listWorkNodes(), isEmpty);
      expect(await dstDb.rawUsage(), isEmpty);
      expect(await File('${AppPaths.files.path}/photo.bin').exists(), isFalse);
    });

    test('work-only backup restores nodes, sessions, events, and work secrets', () async {
      final root = await Directory.systemTemp.createTemp('mewhub_scope_work');
      addTearDown(() => root.delete(recursive: true));
      final srcDir = Directory('${root.path}/src')..createSync();
      final dstDir = Directory('${root.path}/dst')..createSync();

      final settings = AppSettings.initial();
      final srcDb = await AppDatabase.open('${srcDir.path}/mewhub.db');
      await _seedRichDatabase(srcDir, srcDb, settings);

      const snapshot = WorkSecretsSnapshot(
        nodeSecrets: {
          'node-scope-1': WorkNodeSecrets(
            accessSecret: 'fake-access-secret',
            deviceId: 'dev-1',
            accessToken: 'fake-token',
          ),
        },
        githubToken: 'fake-gh-token',
        webhookToken: 'fake-wh-token',
      );
      const scope = BackupScopeOptions(
        includeSettings: false,
        includeChats: false,
        includeWorkMode: true,
        includeFiles: false,
        includeUsage: false,
        includeSecrets: true,
      );
      final bytes = await BackupService(srcDb).build(settings, scope: scope, workSecrets: snapshot);
      await srcDb.close();

      final archive = ZipDecoder().decodeBytes(bytes);
      expect(archive.findFile('work_nodes.json'), isNotNull);
      expect(archive.findFile('work_sessions.jsonl'), isNotNull);
      expect(archive.findFile('work_events.jsonl'), isNotNull);
      expect(archive.findFile('work_secrets.json'), isNotNull);
      expect(archive.findFile('settings.json'), isNull);
      expect(archive.findFile('conversations.jsonl'), isNull);

      AppPaths.support = dstDir;
      final dstDb = await AppDatabase.open('${dstDir.path}/mewhub.db');
      addTearDown(dstDb.close);
      WorkSecretsSnapshot? restoredSecrets;
      await BackupService(dstDb).restore(bytes, settings, onRestoreWorkSecrets: (s) async => restoredSecrets = s);

      final nodes = await dstDb.listWorkNodes();
      expect(nodes, hasLength(1));
      expect(nodes.single.id, 'node-scope-1');
      // AppDatabase.saveWorkNode always strips webhookOverride.token from meta_json;
      // node/webhook/GitHub credentials travel exclusively in work_secrets.json.
      expect(nodes.single.webhookOverride?.token, isEmpty);

      final sessions = await dstDb.listWorkSessions();
      expect(sessions, hasLength(1));
      expect(sessions.single.title, 'Refactor upload pipeline');

      final events = await dstDb.listWorkEvents('ws-scope-1');
      expect(events.map((e) => e.seq), [1, 2]);
      expect(events.last.payload['summary'], 'Fixed');

      expect(restoredSecrets, isNotNull);
      expect(restoredSecrets!.githubToken, 'fake-gh-token');
      expect(restoredSecrets!.webhookToken, 'fake-wh-token');
      expect(restoredSecrets!.nodeSecrets['node-scope-1']?.accessSecret, 'fake-access-secret');
      expect(await dstDb.conversationCount(), 0);
    });

    test('work-only backup without secrets omits work_secrets.json and strips credentials', () async {
      final root = await Directory.systemTemp.createTemp('mewhub_scope_work_nosec');
      addTearDown(() => root.delete(recursive: true));
      final srcDir = Directory('${root.path}/src')..createSync();
      final dstDir = Directory('${root.path}/dst')..createSync();

      final settings = AppSettings.initial();
      final srcDb = await AppDatabase.open('${srcDir.path}/mewhub.db');
      await _seedRichDatabase(srcDir, srcDb, settings);

      const snapshot = WorkSecretsSnapshot(
        nodeSecrets: {'node-scope-1': WorkNodeSecrets(accessSecret: 'should-not-export')},
        githubToken: 'gh-no-export',
        webhookToken: 'wh-no-export',
      );
      const scope = BackupScopeOptions(
        includeSettings: false,
        includeChats: false,
        includeWorkMode: true,
        includeFiles: false,
        includeUsage: false,
        includeSecrets: false,
      );
      final bytes = await BackupService(srcDb).build(settings, scope: scope, workSecrets: snapshot);
      await srcDb.close();

      final archive = ZipDecoder().decodeBytes(bytes);
      expect(archive.findFile('work_secrets.json'), isNull);
      final rawNodes = utf8.decode(archive.findFile('work_nodes.json')!.content);
      expect(rawNodes, isNot(contains('node-wh-token')));
      expect(rawNodes, isNot(contains('should-not-export')));

      AppPaths.support = dstDir;
      final dstDb = await AppDatabase.open('${dstDir.path}/mewhub.db');
      addTearDown(dstDb.close);
      await dstDb.saveWorkNode(
        WorkNode(
          id: 'node-scope-1',
          name: 'Local Existing',
          address: '10.0.0.10',
          webhookOverride: const WorkWebhookConfig(enabled: true, url: 'https://hook.local', token: 'keep-local-wh'),
        ),
      );
      var callbackCalled = false;
      await BackupService(dstDb).restore(bytes, settings, onRestoreWorkSecrets: (_) async => callbackCalled = true);
      expect(callbackCalled, isFalse);
      final restoredNode = (await dstDb.getWorkNode('node-scope-1'))!;
      expect(restoredNode.name, 'Cloud Dev Box');
      expect(restoredNode.webhookOverride?.url, 'https://hook.local');
      expect(restoredNode.webhookOverride?.token, isEmpty);
    });

    test(
      'lite backup excludes attachments while retaining settings, chats, work mode, usage, and isolate encode',
      () async {
        final root = await Directory.systemTemp.createTemp('mewhub_scope_lite');
        addTearDown(() => root.delete(recursive: true));
        final srcDir = Directory('${root.path}/src')..createSync();
        final dstDir = Directory('${root.path}/dst')..createSync();

        final settings = AppSettings.initial();
        final srcDb = await AppDatabase.open('${srcDir.path}/mewhub.db');
        await _seedRichDatabase(srcDir, srcDb, settings);
        // Push staged text past 512 KB to exercise the Isolate.run ZIP encode path.
        await srcDb.saveMemory(MemoryItem(id: 'mem-large', content: 'A' * (600 * 1024)));

        const scope = BackupScopeOptions(includeFiles: false);
        final bytes = await BackupService(srcDb).build(settings, scope: scope);
        await srcDb.close();

        final archive = ZipDecoder().decodeBytes(bytes);
        expect(archive.findFile('settings.json'), isNotNull);
        expect(archive.findFile('conversations.jsonl'), isNotNull);
        expect(archive.findFile('work_nodes.json'), isNotNull);
        expect(archive.findFile('usage.json'), isNotNull);
        expect(archive.files.where((f) => f.name.startsWith('files/')), isEmpty);

        AppPaths.support = dstDir;
        final dstDb = await AppDatabase.open('${dstDir.path}/mewhub.db');
        addTearDown(dstDb.close);
        await BackupService(dstDb).restore(bytes, settings);
        expect(await dstDb.getConversation('chat-scope-1'), isNotNull);
        expect(await dstDb.getWorkNode('node-scope-1'), isNotNull);
        expect((await dstDb.allMemories()).any((m) => m.id == 'mem-large'), isTrue);
        expect(await dstDb.rawUsage(), isNotEmpty);
        expect(await File('${AppPaths.files.path}/photo.bin').exists(), isFalse);
      },
    );

    test('WorkAppState.reloadFromStorage refreshes nodes, sessions, and access secret flags', () async {
      final root = await Directory.systemTemp.createTemp('mewhub_work_reload');
      addTearDown(() => root.delete(recursive: true));
      AppPaths.support = root;
      AppPaths.cache = root;

      final store = await SettingsStore.load();
      addTearDown(() async {
        store.dispose();
        await store.flush();
      });
      final db = await AppDatabase.open('${root.path}/mewhub.db');
      addTearDown(db.close);
      final workState = WorkAppState(store: store, db: db);
      addTearDown(workState.dispose);
      await workState.init(autoConnect: false);
      expect(workState.nodes, isEmpty);

      var notified = 0;
      workState.addListener(() => notified++);

      await db.saveWorkNode(WorkNode(id: 'n-reload', name: 'Reloaded', address: '127.0.0.1'));
      await db.saveWorkSession(
        WorkSession(id: 's-reload', nodeId: 'n-reload', workspacePath: '/repo', title: 'Restored session'),
      );
      await store.saveWorkNodeSecrets('n-reload', const WorkNodeSecrets(accessSecret: 'fake-secret'));

      await workState.reloadFromStorage();
      expect(notified, greaterThan(0));
      expect(workState.nodes.map((n) => n.id), ['n-reload']);
      expect(workState.sessions.map((s) => s.id), ['s-reload']);
      expect(workState.activeNodeId, 'n-reload');
      expect(workState.activeSessionId, 's-reload');
      expect(workState.hasLocalSecretForNode('n-reload'), isTrue);
    });
  });

  group('showBackupScopeDialog', () {
    testWidgets('presets toggle media, unchecking all disables confirm, secrets switch updates result', (tester) async {
      late Directory root;
      late AppDatabase db;
      late SettingsStore store;
      late AppState app;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('mewhub_scope_dlg');
        AppPaths.support = root;
        AppPaths.cache = root;
        db = await AppDatabase.open('${root.path}/mewhub.db');
        store = await SettingsStore.load();
        await _seedRichDatabase(root, db, store.value);
        app = AppState(db: db, store: store);
      });
      addTearDown(() async {
        app.dispose();
        store.dispose();
        await store.flush();
        await db.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      BackupScopeOptions? picked;
      I18n.isZh = true;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsStore>.value(value: store),
            ChangeNotifierProvider<AppState>.value(value: app),
          ],
          child: MaterialApp(
            theme: MewTheme.light(0),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      picked = await showBackupScopeDialog(
                        context,
                        kind: BackupTransferKind.upload,
                        initialIncludeSecrets: false,
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 40 && find.textContaining('2.0 KB').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('backup-preset-full')), findsOneWidget);
      expect(find.byKey(const ValueKey('backup-preset-lite')), findsOneWidget);
      expect(find.textContaining('2.0 KB'), findsOneWidget);
      expect(find.textContaining('1 对话 / 1 记忆'), findsOneWidget);
      expect(find.textContaining('1 节点 / 1 会话'), findsOneWidget);

      // Lite preset turns off media files.
      await tester.tap(find.byKey(const ValueKey('backup-preset-lite')));
      await tester.pumpAndSettle();
      // Confirm enabled while other categories remain selected.
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('backup-scope-confirm-btn'))).onPressed, isNotNull);

      // Uncheck all 4 remaining categories -> confirm must disable.
      await tester.tap(find.byKey(const ValueKey('backup-scope-settings')));
      await tester.tap(find.byKey(const ValueKey('backup-scope-chats')));
      await tester.tap(find.byKey(const ValueKey('backup-scope-work')));
      await tester.tap(find.byKey(const ValueKey('backup-scope-usage')));
      await tester.pumpAndSettle();

      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('backup-scope-confirm-btn'))).onPressed, isNull);

      // Re-select Lite + enable secrets switch + confirm.
      await tester.tap(find.byKey(const ValueKey('backup-preset-lite')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('backup-scope-secrets')));
      await tester.tap(find.byKey(const ValueKey('backup-scope-secrets')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('backup-scope-confirm-btn')));
      await tester.pumpAndSettle();

      expect(
        picked,
        const BackupScopeOptions(
          includeSettings: true,
          includeChats: true,
          includeWorkMode: true,
          includeFiles: false,
          includeUsage: true,
          includeSecrets: true,
        ),
      );
      expect(tester.takeException(), isNull);
    });

    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('renders cleanly at 360x640 with zero overflow ($brightness)', (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        I18n.isZh = true;
        await tester.pumpWidget(
          MaterialApp(
            theme: brightness == Brightness.dark ? MewTheme.dark(0) : MewTheme.light(0),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showBackupScopeDialog(
                      context,
                      kind: BackupTransferKind.exportLocal,
                      initialIncludeSecrets: true,
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('backup-scope-confirm-btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('BackupTransferProgressCard failedPhase stepper', () {
    testWidgets('marks Upload step red on upload failure instead of Pack', (tester) async {
      I18n.isZh = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: BackupTransferProgressCard(
              kind: BackupTransferKind.upload,
              progress: BackupTransferProgress(
                phase: BackupTransferPhase.failed,
                failedPhase: BackupTransferPhase.uploading,
                transferredBytes: 1024,
                totalBytes: 4096,
                detail: 'Socket closed',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final packRow = find.ancestor(of: find.text('打包'), matching: find.byType(Row)).first;
      final uploadRow = find.ancestor(of: find.text('上传'), matching: find.byType(Row)).first;
      final finalizeRow = find.ancestor(of: find.text('确认'), matching: find.byType(Row)).first;

      expect(find.descendant(of: packRow, matching: find.byIcon(Icons.check_rounded)), findsOneWidget);
      expect(find.descendant(of: uploadRow, matching: find.byIcon(Icons.close_rounded)), findsOneWidget);
      expect(find.descendant(of: finalizeRow, matching: find.byIcon(Icons.close_rounded)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('marks Finalize step red on finalizing failure', (tester) async {
      I18n.isZh = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.dark(0),
          home: const Scaffold(
            body: BackupTransferProgressCard(
              kind: BackupTransferKind.upload,
              progress: BackupTransferProgress(
                phase: BackupTransferPhase.failed,
                failedPhase: BackupTransferPhase.finalizing,
                transferredBytes: 4096,
                totalBytes: 4096,
                detail: 'HTTP 507',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final packRow = find.ancestor(of: find.text('打包'), matching: find.byType(Row)).first;
      final uploadRow = find.ancestor(of: find.text('上传'), matching: find.byType(Row)).first;
      final finalizeRow = find.ancestor(of: find.text('确认'), matching: find.byType(Row)).first;

      expect(find.descendant(of: packRow, matching: find.byIcon(Icons.check_rounded)), findsOneWidget);
      expect(find.descendant(of: uploadRow, matching: find.byIcon(Icons.check_rounded)), findsOneWidget);
      expect(find.descendant(of: finalizeRow, matching: find.byIcon(Icons.close_rounded)), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
