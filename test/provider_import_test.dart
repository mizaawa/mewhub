import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/settings/provider_detail_page.dart';
import 'package:mewhub/ui/settings/providers_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late SettingsStore store;
  const urls = {
    ProviderKind.openai: 'https://api.openai.com/v1',
    ProviderKind.anthropic: 'https://api.anthropic.com/v1',
    ProviderKind.google: 'https://generativelanguage.googleapis.com/v1beta',
  };
  const protocols = [
    ('OpenAI Responses', ProviderKind.openai, true),
    ('Anthropic', ProviderKind.anthropic, false),
    ('Gemini', ProviderKind.google, false),
    ('OpenAI Chat', ProviderKind.openai, false),
  ];
  const fixtureProviderId = 'provider-import-fixture';

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mewhub_provider_import');
    AppPaths.support = tmp;
    AppPaths.cache = tmp;
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    store.update((s) => s.copyWith(language: AppLang.zh, providers: []));
    await store.flush();
  });

  tearDown(() async {
    await store.flush();
    await tmp.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester, Widget page) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: store,
        child: MaterialApp(theme: MewTheme.light(0), home: page),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> selectProtocol(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.byType(DropdownButton<String>));
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.runAsync(store.flush);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.runAsync(store.flush);
    await tester.pumpAndSettle();
  }

  for (final lang in [AppLang.zh, AppLang.en]) {
    testWidgets('tapping Add opens provider setup directly without intermediate API key picker: ${lang.name}', (
      tester,
    ) async {
      store.update((s) => s.copyWith(language: lang));
      await tester.runAsync(store.flush);
      await mount(tester, const ProvidersPage());
      final idsBeforeAdd = store.value.providers.map((provider) => provider.id).toSet();

      // First tap Add and back out untouched — no bottom sheet and no stray ghost provider.
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text(lang == AppLang.zh ? '选择导入方式' : 'Choose import method'), findsNothing);
      expect(find.text(lang == AppLang.zh ? '从 API KEY 导入' : 'Import from API key'), findsNothing);
      expect(find.byType(ProviderDetailPage), findsOneWidget);
      expect(find.widgetWithText(TextField, 'API Key'), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Base URL'), findsOneWidget);
      expect(find.byType(DropdownButton<String>), findsOneWidget);
      expect(find.byIcon(Icons.qr_code_scanner_rounded), findsOneWidget);
      expect(find.byIcon(Icons.content_paste_go_rounded), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(store.value.providers.map((provider) => provider.id).toSet(), idsBeforeAdd);

      // Tap Add again, enter an API key directly, and verify it persists.
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderDetailPage), findsOneWidget);
      final detail = tester.widget<ProviderDetailPage>(find.byType(ProviderDetailPage));
      expect(idsBeforeAdd.contains(detail.providerId), isFalse);

      await tester.enterText(find.widgetWithText(TextField, 'API Key'), 'sk-direct-setup-test');
      await tester.tap(find.text(lang == AppLang.zh ? '保存' : 'Save'));
      await tester.pump();
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();

      expect(find.byType(ProvidersPage), findsOneWidget);
      expect(store.value.providers.length, idsBeforeAdd.length + 1);
      final created = store.value.providers.firstWhere((provider) => provider.id == detail.providerId);
      expect(created.kind, ProviderKind.openai);
      expect(created.baseUrl, urls[ProviderKind.openai]);
      expect(created.apiKey, 'sk-direct-setup-test');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('quick preset chips in direct setup fill name, URL, and protocol', (tester) async {
    await mount(tester, const ProvidersPage());
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    final detail = tester.widget<ProviderDetailPage>(find.byType(ProviderDetailPage));

    await tester.tap(find.widgetWithText(ChoiceChip, 'DeepSeek'));
    await tester.runAsync(store.flush);
    await tester.pumpAndSettle();

    final created = store.value.providers.firstWhere((provider) => provider.id == detail.providerId);
    expect(created.name, 'DeepSeek');
    expect(created.baseUrl, 'https://api.deepseek.com/v1');
    expect(created.kind, ProviderKind.openai);
    expect(created.useResponsesApi, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  for (final initial in ProviderKind.values) {
    testWidgets('default Base URL follows protocol changes from ${initial.name}', (tester) async {
      final provider = ProviderConfig(id: fixtureProviderId, kind: initial, name: 'Fixture', baseUrl: urls[initial]!);
      store.upsertProvider(provider);
      await tester.runAsync(store.flush);
      await mount(tester, ProviderDetailPage(providerId: provider.id));
      for (final (label, kind, responses) in protocols) {
        await selectProtocol(tester, label);
        final current = store.value.providers.firstWhere((provider) => provider.id == fixtureProviderId);
        expect(current.kind, kind);
        expect(current.useResponsesApi, responses);
        expect(current.baseUrl, urls[kind]);
        final field = tester.widget<TextField>(find.widgetWithText(TextField, 'Base URL'));
        expect(field.controller!.text, current.baseUrl);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  for (final custom in ['https://zakoapi.ai/v1', 'zakoapi.ai', 'https://api.openai.com/v1/proxy']) {
    testWidgets('protocol changes preserve an edited Base URL: $custom', (tester) async {
      final provider = ProviderConfig(
        id: fixtureProviderId,
        kind: ProviderKind.openai,
        name: 'Fixture',
        baseUrl: urls[ProviderKind.openai]!,
      );
      store.upsertProvider(provider);
      await tester.runAsync(store.flush);
      await mount(tester, ProviderDetailPage(providerId: provider.id));
      await tester.enterText(find.widgetWithText(TextField, 'Base URL'), custom);
      // Keep the edit focused and unsubmitted while changing the protocol.
      tester.widget<DropdownButton<String>>(find.byType(DropdownButton<String>)).onChanged!('anthropic');
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();
      final afterFocusedSwitch = store.value.providers.firstWhere((provider) => provider.id == fixtureProviderId);
      expect(afterFocusedSwitch.kind, ProviderKind.anthropic);
      expect(afterFocusedSwitch.baseUrl, custom);
      for (final (label, kind, responses) in protocols) {
        await selectProtocol(tester, label);
        final current = store.value.providers.firstWhere((provider) => provider.id == fixtureProviderId);
        expect(current.kind, kind);
        expect(current.useResponsesApi, responses);
        expect(current.baseUrl, custom);
        final field = tester.widget<TextField>(find.widgetWithText(TextField, 'Base URL'));
        expect(field.controller!.text, current.baseUrl);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
