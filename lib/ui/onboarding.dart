import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../ai/factory.dart';
import '../ai/model_registry.dart';
import '../ai/provider_config.dart';
import '../core/i18n.dart';
import '../state/settings_store.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/motion.dart';

/// First-run flow: welcome → connect a provider (optional) → chat.
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key});

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  final _pages = PageController();
  int _page = 0;
  String _templateId = 'p-openai';
  final _key = TextEditingController();
  final _url = TextEditingController();
  bool _busy = false;
  bool _obscureKey = true;

  @override
  void dispose() {
    _pages.dispose();
    _key.dispose();
    _url.dispose();
    super.dispose();
  }

  void _finish() => context.read<SettingsStore>().update((s) => s.copyWith(onboarded: true));

  void _next() {
    final duration = MewMotion.duration(context, MewMotion.slow);
    if (duration == Duration.zero) {
      _pages.jumpToPage(1);
    } else {
      _pages.nextPage(duration: duration, curve: MewMotion.decelerate);
    }
  }

  void _back() {
    final duration = MewMotion.duration(context, MewMotion.emphasized);
    if (duration == Duration.zero) {
      _pages.jumpToPage(0);
    } else {
      _pages.previousPage(duration: duration, curve: MewMotion.decelerate);
    }
  }

  Future<void> _connect() async {
    final store = context.read<SettingsStore>();
    final tpl = store.value.providers.firstWhere((p) => p.id == _templateId);
    if (_key.text.trim().isEmpty && !tpl.baseUrl.contains('127.0.0.1')) {
      toast(context, t('请填写 API Key', 'Enter your API key'), error: true);
      return;
    }
    setState(() => _busy = true);
    var p = tpl.copyWith(
      apiKey: _key.text.trim(),
      baseUrl: _url.text.trim().isEmpty ? tpl.baseUrl : _url.text.trim(),
      enabled: true,
    );
    try {
      final remote = await providerFor(p).listModels();
      if (remote.isNotEmpty) {
        final existing = p.models.map((m) => m.modelId).toSet();
        final chatLike = remote.where((r) => ModelRegistry.guess(r.id).type == ModelType.chat).take(40);
        p = p.copyWith(
          models: [
            ...p.models.where((m) => remote.any((r) => r.id == m.modelId) || remote.length < 3),
            for (final r in chatLike)
              if (!existing.contains(r.id)) ModelRegistry.guess(r.id, displayName: r.name),
          ],
        );
      }
    } catch (e) {
      if (mounted) toast(context, t('无法获取模型列表，已使用预设模型：$e', 'Could not list models, using presets: $e'), error: true);
    }
    store.upsertProvider(p);
    final first = p.models.where((m) => m.type == ModelType.chat).firstOrNull;
    if (first != null) store.update((s) => s.copyWith(chatModelId: s.chatModelId ?? first.id));
    if (mounted) setState(() => _busy = false);
    _finish();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduce = MewMotion.reduceMotion(context);
    return Scaffold(
      body: AmbientBackground(
        intensity: 1.45,
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
                child: Row(
                  children: [
                    AnimatedOpacity(
                      opacity: _page > 0 ? 1 : 0,
                      duration: MewMotion.duration(context, MewMotion.fast),
                      child: IgnorePointer(
                        ignoring: _page == 0,
                        child: MewIconButton(
                          icon: Icons.arrow_back_rounded,
                          onTap: _back,
                          tooltip: t('返回', 'Back'),
                          size: 40,
                          iconSize: 20,
                        ),
                      ),
                    ),
                    const Spacer(),
                    TextButton(onPressed: _finish, child: Text(t('跳过', 'Skip'))),
                  ],
                ),
              ),
              Expanded(
                child: PageView(
                  controller: _pages,
                  physics: const NeverScrollableScrollPhysics(),
                  onPageChanged: (i) => setState(() => _page = i),
                  children: [_welcome(context), _connectPage(context)],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 18),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < 2; i++)
                      AnimatedContainer(
                        duration: reduce ? Duration.zero : MewMotion.standard,
                        curve: MewMotion.decelerate,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: _page == i ? 24 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: _page == i ? scheme.primary : scheme.outline.withValues(alpha: 0.45),
                          borderRadius: MewRadius.rPill,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _welcome(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final reduce = MewMotion.reduceMotion(context);
    final features = [
      (
        Icons.hub_outlined,
        scheme.primary,
        t('OpenAI / Claude / Gemini 及任意兼容接口', 'OpenAI, Claude, Gemini & any compatible API'),
      ),
      (Icons.psychology_alt_outlined, mew.accentPartner, t('深度思考、联网搜索、MCP 工具', 'Reasoning, web search & MCP tools')),
      (Icons.lock_outline_rounded, mew.success, t('数据只留在你的设备上', 'Your data stays on your device')),
    ];

    final heroIcon = Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        borderRadius: MewRadius.rSheet,
        color: mew.cardSurface.withValues(alpha: dark ? 0.76 : 0.90),
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.9), width: 1),
        boxShadow: [
          BoxShadow(
            color: scheme.primary.withValues(alpha: dark ? 0.24 : 0.28),
            blurRadius: 32,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: Image.asset('assets/images/icon.png', width: 92, height: 92),
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: math.max(0.0, constraints.maxHeight - 16)),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (reduce)
                heroIcon
              else
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: const Duration(milliseconds: 680),
                  curve: MewMotion.spring,
                  builder: (context, v, child) => Opacity(
                    opacity: v.clamp(0.0, 1.0),
                    child: Transform.scale(scale: 0.82 + 0.18 * v, child: child),
                  ),
                  child: heroIcon,
                ),
              const SizedBox(height: 18),
              EntranceFx(
                index: 1,
                child: Text(
                  'MewHub',
                  style: theme.textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -1.1),
                ),
              ),
              const SizedBox(height: 6),
              EntranceFx(
                index: 2,
                child: Text(
                  t('温柔又聪明的 AI 聊天客户端', 'A gentle, clever AI chat client'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(height: 22),
              EntranceFx(
                index: 3,
                child: MewCard(
                  borderRadius: MewRadius.rXl,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    children: [
                      for (var i = 0; i < features.length; i++) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                          child: Row(
                            children: [
                              IconBadge(features[i].$1, color: features[i].$2, size: 38, iconSize: 19),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Text(
                                  features[i].$3,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: scheme.onSurface,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (i < features.length - 1) const Divider(indent: 68, endIndent: 16, height: 1),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              EntranceFx(
                index: 5,
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _next,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(t('开始', 'Get started')),
                        const SizedBox(width: 6),
                        const Icon(Icons.arrow_forward_rounded, size: 18),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _connectPage(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final store = context.watch<SettingsStore>();
    final templates = store.value.providers.where((p) => p.builtIn).toList();
    final tpl = templates.firstWhere((p) => p.id == _templateId, orElse: () => templates.first);
    final isLocal = tpl.baseUrl.contains('127.0.0.1');
    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 4, 22, 20),
      children: [
        EntranceFx(
          child: Text(
            t('连接一个模型服务', 'Connect a model service'),
            style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
          ),
        ),
        const SizedBox(height: 6),
        EntranceFx(
          index: 1,
          child: Text(
            t('之后可以在 设置 → 供应商 添加更多，或导入第三方配置。', 'Add more later in Settings → Providers, or import configs.'),
            style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 18),
        EntranceFx(
          index: 2,
          child: MewCard(
            borderRadius: MewRadius.rLg,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  MewL10n.presetTemplates,
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final p in templates)
                      ChoiceChip(
                        label: Text(p.name),
                        selected: p.id == tpl.id,
                        onSelected: (_) => setState(() {
                          _templateId = p.id;
                          _url.text = '';
                        }),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        EntranceFx(
          index: 3,
          child: MewCard(
            borderRadius: MewRadius.rLg,
            padding: const EdgeInsets.all(18),
            child: Column(
              children: [
                TextField(
                  controller: _url,
                  autofocus: false,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(labelText: 'Base URL', hintText: tpl.baseUrl),
                ),
                if (!isLocal) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: _key,
                    autofocus: false,
                    obscureText: _obscureKey,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'API Key',
                      hintText: 'sk-...',
                      suffixIcon: IconButton(
                        tooltip: _obscureKey ? t('显示 API Key', 'Show API key') : t('隐藏 API Key', 'Hide API key'),
                        onPressed: () => setState(() => _obscureKey = !_obscureKey),
                        icon: Icon(_obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 19),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(Icons.lock_outline_rounded, size: 14, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t(
                          'Key 加密保存在系统钥匙串中，只发送给上面的地址。',
                          'Keys are kept in the system keychain and only sent to the URL above.',
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 22),
        EntranceFx(
          index: 4,
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _busy ? null : _connect,
              child: MewAnimatedSwitcher(
                duration: MewMotion.fast,
                child: _busy
                    ? const SizedBox(
                        key: ValueKey('busy'),
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : Text(t('连接并开始聊天', 'Connect & start chatting'), key: const ValueKey('idle')),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: TextButton(onPressed: _finish, child: Text(t('稍后再说', 'Later'))),
        ),
      ],
    );
  }
}
