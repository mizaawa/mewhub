import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../ai/provider_config.dart';
import '../../ai/share_codec.dart';
import '../../core/i18n.dart';
import '../../data/provider_branding.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import '../widgets/provider_logo.dart';
import 'provider_detail_page.dart';
import 'qr_pages.dart';

class ProvidersPage extends StatelessWidget {
  const ProvidersPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final all = store.value.providers;
    final official = all.where((p) => p.isZako).firstOrNull;
    final list = all.where((p) => !p.isZako).toList();
    final enabledCount = all.where((p) => p.enabled).length;
    final readyCount = all.where((p) => p.enabled && p.keys.isNotEmpty).length;
    final totalModels = all.fold<int>(0, (sum, p) => sum + p.models.length);

    return Scaffold(
      appBar: AppBar(
        title: Text(t('供应商', 'Providers')),
        actions: [
          IconButton(
            tooltip: t('扫码导入', 'Scan QR'),
            icon: const Icon(Icons.qr_code_scanner_rounded),
            onPressed: () async {
              final code = await Navigator.of(context)
                  .push<String>(MaterialPageRoute(builder: (_) => const QrScanPage()));
              if (code != null && context.mounted) await importProviderCode(context, code);
            },
          ),
          IconButton(
            tooltip: t('从剪贴板导入', 'Import from clipboard'),
            icon: const Icon(Icons.content_paste_go_rounded),
            onPressed: () async {
              final d = await Clipboard.getData(Clipboard.kTextPlain);
              if (d?.text == null || !context.mounted) return;
              await importProviderCode(context, d!.text!);
            },
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _add(context),
        icon: const Icon(Icons.add_rounded),
        label: Text(t('添加', 'Add')),
      ),
      body: ReorderableListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 108),
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ProvidersOverviewStrip(
              readyCount: readyCount,
              enabledCount: enabledCount,
              totalCount: all.length,
              totalModels: totalModels,
            ),
            const SizedBox(height: 12),
            if (official != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _ProviderCard(p: official),
              ),
          ],
        ),
        itemCount: list.length,
        onReorderItem: (from, to) => store.update((s) {
          final l = s.providers.where((p) => !p.isZako).toList();
          final item = l.removeAt(from);
          l.insert(to, item);
          return s.copyWith(providers: [?official, ...l]);
        }),
        proxyDecorator: (child, i, anim) => Material(
          color: Colors.transparent,
          child: ScaleTransition(scale: Tween(begin: 1.0, end: 1.025).animate(anim), child: child),
        ),
        itemBuilder: (context, i) {
          final p = list[i];
          return Padding(
            key: ValueKey(p.id),
            padding: const EdgeInsets.only(bottom: 10),
            child: EntranceFx(
              index: i,
              child: _ProviderCard(p: p),
            ),
          );
        },
      ),
    );
  }

  /// Opens the provider setup screen directly without an intermediate method picker.
  Future<void> _add(BuildContext context) async {
    final draft = ProviderConfig(
      kind: ProviderKind.openai,
      name: t('自定义供应商', 'Custom provider'),
      baseUrl: ProviderKind.openai.defaultBaseUrl,
    );
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ProviderDetailPage(providerId: draft.id, initialProvider: draft),
      ),
    );
  }
}

class _ProvidersOverviewStrip extends StatelessWidget {
  const _ProvidersOverviewStrip({
    required this.readyCount,
    required this.enabledCount,
    required this.totalCount,
    required this.totalModels,
  });

  final int readyCount;
  final int enabledCount;
  final int totalCount;
  final int totalModels;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tt = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.primaryContainer.withValues(alpha: dark ? 0.34 : 0.42),
            scheme.surfaceContainerLow,
          ],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.85)),
      ),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: dark ? 0.22 : 0.14),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(Icons.hub_outlined, size: 18, color: scheme.primary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t('已启用 $enabledCount / $totalCount 个供应商', '$enabledCount of $totalCount providers enabled'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 1),
                Text(
                  t(
                    '$readyCount 个已就绪 · 共 $totalModels 个模型 · 长按可排序',
                    '$readyCount ready · $totalModels models · hold to reorder',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProviderCard extends StatelessWidget {
  const _ProviderCard({required this.p});
  final ProviderConfig p;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final reduce = MediaQuery.of(context).disableAnimations;
    final store = context.read<SettingsStore>();
    final hasKey = p.keys.isNotEmpty;
    final configured = p.enabled && hasKey;
    final brandAccent = p.brandStyle.accent;
    final activeBorder = Color.lerp(scheme.primary, brandAccent, 0.35)!;

    return Pressable(
      scale: 0.985,
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ProviderDetailPage(providerId: p.id))),
      child: AnimatedContainer(
        duration: reduce ? Duration.zero : const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.fromLTRB(13, 12, 10, 12),
        decoration: BoxDecoration(
          gradient: p.enabled
              ? LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [
                    brandAccent.withValues(alpha: dark ? 0.09 : 0.055),
                    scheme.surfaceContainerLowest,
                  ],
                  stops: const [0.0, 0.45],
                )
              : null,
          color: p.enabled ? null : scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: configured
                ? activeBorder.withValues(alpha: dark ? 0.45 : 0.38)
                : p.enabled
                ? scheme.primary.withValues(alpha: dark ? 0.32 : 0.28)
                : scheme.outlineVariant.withValues(alpha: dark ? 0.8 : 0.9),
            width: configured ? 1.15 : 0.9,
          ),
          boxShadow: configured
              ? [
                  BoxShadow(
                    color: (dark ? Colors.black : activeBorder).withValues(alpha: dark ? 0.22 : 0.08),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
        ),
        child: Row(
          children: [
            ProviderLogo(provider: p, size: 46, showStatusDot: true),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          p.name,
                          style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (p.isZako) ...[const SizedBox(width: 6), const OfficialProviderTag()],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      _Tag(p.protocolLabel),
                      _Tag(t('${p.models.length} 个模型', '${p.models.length} models')),
                      if (configured)
                        _Tag(t('已就绪', 'Ready'), tone: _TagTone.positive)
                      else if (!hasKey)
                        _Tag(t('未填 Key', 'No key'), tone: _TagTone.warn),
                    ],
                  ),
                ],
              ),
            ),
            if (!p.isZako)
              Switch(
                value: p.enabled,
                onChanged: (v) => store.upsertProvider(p.copyWith(enabled: v)),
              )
            else
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant),
              ),
          ],
        ),
      ),
    );
  }
}

enum _TagTone { neutral, positive, warn }

class _Tag extends StatelessWidget {
  const _Tag(this.label, {this.tone = _TagTone.neutral});
  final String label;
  final _TagTone tone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final (fg, bg) = switch (tone) {
      _TagTone.positive => (mew.success, mew.success.withValues(alpha: dark ? 0.18 : 0.12)),
      _TagTone.warn => (scheme.error, scheme.error.withValues(alpha: dark ? 0.18 : 0.10)),
      _TagTone.neutral => (scheme.onSurfaceVariant, scheme.onSurfaceVariant.withValues(alpha: dark ? 0.14 : 0.085)),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(7)),
      child: Text(
        label,
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }
}

Future<bool> importProviderCode(BuildContext context, String code) async {
  final store = context.read<SettingsStore>();
  try {
    final list = ProviderShareCodec.decode(code);
    if (list.isEmpty) throw const FormatException('empty');
    final ok = await confirm(
      context,
      t('导入 ${list.length} 个供应商？', 'Import ${list.length} provider(s)?'),
      message: list.map((e) => '• ${e.name} (${e.protocolLabel})\n  ${e.baseUrl}').join('\n'),
      ok: t('导入', 'Import'),
    );
    if (!ok) return false;
    for (final p in list) {
      store.upsertProvider(p);
    }
    if (context.mounted) toast(context, t('导入成功', 'Imported'));
    return true;
  } catch (e) {
    if (context.mounted) toast(context, t('无法识别的配置: $e', 'Unrecognised config: $e'), error: true);
    return false;
  }
}
