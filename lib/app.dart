import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'core/i18n.dart';
import 'data/settings.dart';
import 'state/settings_store.dart';
import 'ui/assistant/assistants_page.dart';
import 'ui/chat/chat_page.dart';
import 'ui/onboarding.dart';
import 'ui/pages/extensions_pages.dart';
import 'ui/pages/history_page.dart';
import 'ui/pages/misc_settings.dart';
import 'ui/pages/tools_pages.dart';
import 'ui/settings/providers_page.dart';
import 'ui/settings/settings_page.dart';
import 'ui/theme.dart';
import 'ui/widgets/motion.dart';

/// Releases active text focus across route transitions so Flutter's focus
/// restoration never pops the soft keyboard back up on its own.
class MewUnfocusNavigatorObserver extends NavigatorObserver {
  void _unfocusIfRoute(Route<dynamic>? route, {bool schedulePostFrame = false}) {
    if (route is! PageRoute<dynamic> && route is! ModalRoute<dynamic>) return;
    FocusManager.instance.primaryFocus?.unfocus();
    if (schedulePostFrame) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final focus = FocusManager.instance.primaryFocus;
        if (focus != null && focus is! FocusScopeNode) {
          focus.unfocus();
        }
      });
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _unfocusIfRoute(route);
    super.didPush(route, previousRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _unfocusIfRoute(route, schedulePostFrame: true);
    super.didPop(route, previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _unfocusIfRoute(newRoute ?? oldRoute, schedulePostFrame: true);
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _unfocusIfRoute(route, schedulePostFrame: true);
    super.didRemove(route, previousRoute);
  }
}

class MewHubApp extends StatefulWidget {
  const MewHubApp({super.key});

  @override
  State<MewHubApp> createState() => _MewHubAppState();
}

class _MewHubAppState extends State<MewHubApp> with WidgetsBindingObserver {
  bool _observerLang = I18n.isZh;
  List<NavigatorObserver> _navigatorObservers = [MewUnfocusNavigatorObserver()];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Persist settings when the app goes to background (iOS may kill it).
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      context.read<SettingsStore>().flush();
    }
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    final store = context.read<SettingsStore>();
    if (store.value.language == AppLang.system) store.update((s) => s);
  }

  static final Map<String, WidgetBuilder> _routes = {
    '/settings': (_) => const SettingsPage(),
    '/providers': (_) => const ProvidersPage(),
    '/assistants': (_) => const AssistantsPage(),
    '/settings/models': (_) => const DefaultModelsPage(),
    '/settings/display': (_) => const DisplaySettingsPage(),
    '/settings/search': (_) => const SearchSettingsPage(),
    '/settings/tts': (_) => const TtsSettingsPage(),
    '/settings/network': (_) => const NetworkSettingsPage(),
    '/settings/network/proxies': (_) => const ProxyManagerPage(),
    '/settings/mcp': (_) => const McpPage(),
    '/settings/prompts': (_) => const PromptsPage(),
    '/settings/quick': (_) => const QuickMessagesPage(),
    '/settings/memory': (_) => const MemoryPage(),
    '/settings/backup': (_) => const BackupPage(),
    '/settings/stats': (_) => const StatsPage(),
    '/settings/about': (_) => const AboutPage(),
    '/translator': (_) => const TranslatorPage(),
    '/imagegen': (_) => const ImageGenPage(),
    '/favorites': (_) => const FavoritesPage(),
    '/history': (_) => const HistoryPage(),
    '/search': (_) => const SearchPage(),
  };

  @override
  Widget build(BuildContext context) {
    final s = context.watch<SettingsStore>().value;
    if (_observerLang != I18n.isZh) {
      _observerLang = I18n.isZh;
      _navigatorObservers = [MewUnfocusNavigatorObserver()];
    }
    return MaterialApp(
      title: 'MewHub',
      debugShowCheckedModeBanner: false,
      theme: MewTheme.light(s.accentIndex),
      darkTheme: MewTheme.dark(s.accentIndex),
      themeMode: switch (s.themeMode) {
        ThemeModePref.system => ThemeMode.system,
        ThemeModePref.light => ThemeMode.light,
        ThemeModePref.dark => ThemeMode.dark,
      },
      themeAnimationDuration: MewMotion.emphasized,
      themeAnimationCurve: MewMotion.decelerate,
      locale: switch (s.language) {
        AppLang.zh => const Locale('zh', 'CN'),
        AppLang.en => const Locale('en'),
        AppLang.system => null,
      },
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      navigatorObservers: _navigatorObservers,
      builder: (context, child) {
        final theme = Theme.of(context);
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: mewSystemUiOverlayStyle(theme.brightness),
          // Both routes can be translucent mid-transition. Keep the app's
          // surface behind the Navigator, even if the native window is light.
          child: ColoredBox(color: theme.scaffoldBackgroundColor, child: child),
        );
      },
      // Rebuild every page when the language changes, since strings come from t().
      key: ValueKey('lang-${I18n.isZh}'),
      home: const _Root(),
      routes: _routes,
    );
  }
}

/// Cross-fades from onboarding to chat once setup is finished.
class _Root extends StatelessWidget {
  const _Root();

  @override
  Widget build(BuildContext context) {
    final onboarded = context.select<SettingsStore, bool>((s) => s.value.onboarded);
    final duration = MewMotion.duration(context, MewMotion.slow);
    return AnimatedSwitcher(
      duration: duration,
      switchInCurve: MewMotion.decelerate,
      switchOutCurve: MewMotion.exit,
      transitionBuilder: (child, animation) {
        if (duration == Duration.zero) return child;
        return FadeTransition(
          opacity: animation,
          child: ScaleTransition(scale: Tween<double>(begin: 0.985, end: 1.0).animate(animation), child: child),
        );
      },
      child: onboarded ? const ChatPage(key: ValueKey('chat')) : const OnboardingPage(key: ValueKey('onboarding')),
    );
  }
}
