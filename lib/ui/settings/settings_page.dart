import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final reduce = MediaQuery.of(context).disableAnimations;
    final enabledProviders = s.providers.where((p) => p.enabled).length;
    final readyProviders = s.providers.where((p) => p.enabled && p.keys.isNotEmpty).length;
    final models = s.allModels().length;
    final chatModel = s.findModel(s.chatModelId);
    final defaultProxy = s.proxies.where((e) => e.id == s.defaultProxyId).firstOrNull;
    final accentIdx = s.accentIndex.clamp(0, MewColors.accents.length - 1);
    final accentLabel = _accentDisplayName(MewColors.accentNames[accentIdx]);

    // Harmonized category tints calibrated for both milk-light and espresso-dark palettes.
    Color tint(Color light, Color night) => dark ? night : light;
    final cPrimary = scheme.primary;
    final cRose = tint(const Color(0xFFC45B76), const Color(0xFFE0839B));
    final cIndigo = tint(const Color(0xFF5369C8), const Color(0xFF8CA0F2));
    final cTeal = tint(const Color(0xFF2D8C7D), const Color(0xFF63BEA9));
    final cAmber = tint(const Color(0xFFC47D2C), const Color(0xFFE5A95E));
    final cCerulean = tint(const Color(0xFF2D82B5), const Color(0xFF6CB8E6));
    final cViolet = tint(const Color(0xFF7B5AC8), const Color(0xFFA78DF0));
    final cEmerald = tint(const Color(0xFF3A9462), const Color(0xFF6AD096));
    final cPlum = tint(const Color(0xFF9C5496), const Color(0xFFC985C3));
    final cCoral = tint(const Color(0xFFCF6448), const Color(0xFFEB8E75));
    final cSlate = tint(const Color(0xFF5F6D82), const Color(0xFF99A7BD));

    Widget nav(IconData icon, String title, String route, {String? subtitle, Color? color}) => ListTile(
      leading: IconBadge(icon, color: color),
      title: Text(title),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
      trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
      onTap: () => Navigator.of(context).pushNamed(route),
    );

    final backupSubtitle = s.webDav.configured
        ? t('WebDAV 已配置', 'WebDAV configured')
        : s.lastBackupAt != null
        ? t('上次：${formatDateTime(s.lastBackupAt!)}', 'Last: ${formatDateTime(s.lastBackupAt!)}')
        : t('本地导出与 WebDAV 同步', 'Local export & WebDAV sync');

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar.large(title: Text(t('设置', 'Settings'))),
          SliverList.list(
            children: [
              EntranceFx(
                index: 0,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: _QuickStatusCard(
                          icon: Icons.hub_outlined,
                          tint: cPrimary,
                          metric: '$readyProviders/$enabledProviders',
                          label: t('就绪供应商', 'Providers'),
                          detail: t('$models 个模型', '$models models'),
                          onTap: () => Navigator.of(context).pushNamed('/providers'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _QuickStatusCard(
                          icon: Icons.face_retouching_natural_outlined,
                          tint: cRose,
                          metric: '${s.assistants.length}',
                          label: t('助手', 'Assistants'),
                          detail: s.currentAssistant.name,
                          onTap: () => Navigator.of(context).pushNamed('/assistants'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _QuickStatusCard(
                          icon: Icons.cloud_sync_outlined,
                          tint: cTeal,
                          metric: s.webDav.configured
                              ? 'WebDAV'
                              : s.lastBackupAt != null
                              ? t('已备份', 'Saved')
                              : t('未备份', 'None'),
                          label: t('备份', 'Backup'),
                          detail: s.webDav.configured ? t('云端同步', 'Cloud sync') : t('点击管理', 'Manage'),
                          onTap: () => Navigator.of(context).pushNamed('/settings/backup'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SettingsGroup(
                index: 1,
                title: t('外观', 'Appearance'),
                children: [
                  ListTile(
                    leading: IconBadge(Icons.contrast_rounded, color: cPrimary),
                    title: Text(t('主题模式', 'Theme')),
                    trailing: SegmentedButton<ThemeModePref>(
                      showSelectedIcon: false,
                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                      segments: const [
                        ButtonSegment(value: ThemeModePref.system, icon: Icon(Icons.brightness_auto_rounded, size: 18)),
                        ButtonSegment(value: ThemeModePref.light, icon: Icon(Icons.light_mode_rounded, size: 18)),
                        ButtonSegment(value: ThemeModePref.dark, icon: Icon(Icons.dark_mode_rounded, size: 18)),
                      ],
                      selected: {s.themeMode},
                      onSelectionChanged: (v) => store.update((x) => x.copyWith(themeMode: v.first)),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            IconBadge(Icons.palette_outlined, color: cRose),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Text(t('主题色', 'Accent color'), style: Theme.of(context).textTheme.bodyLarge),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                              decoration: BoxDecoration(
                                color: cPrimary.withValues(alpha: dark ? 0.20 : 0.12),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                accentLabel,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(color: cPrimary, fontWeight: FontWeight.w700),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Padding(
                          padding: const EdgeInsets.only(left: 50),
                          child: Wrap(
                            spacing: 11,
                            runSpacing: 10,
                            children: [
                              for (var i = 0; i < MewColors.accents.length; i++)
                                _AccentSwatch(
                                  color: MewColors.accents[i],
                                  name: MewColors.accentNames[i],
                                  selected: accentIdx == i,
                                  reduce: reduce,
                                  onTap: () => store.update((x) => x.copyWith(accentIndex: i)),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  ListTile(
                    leading: IconBadge(Icons.language_rounded, color: cIndigo),
                    title: Text(t('语言', 'Language')),
                    trailing: DropdownButton<AppLang>(
                      value: s.language,
                      underline: const SizedBox.shrink(),
                      borderRadius: BorderRadius.circular(14),
                      items: [
                        DropdownMenuItem(value: AppLang.system, child: Text(t('跟随系统', 'System'))),
                        const DropdownMenuItem(value: AppLang.zh, child: Text('简体中文')),
                        const DropdownMenuItem(value: AppLang.en, child: Text('English')),
                      ],
                      onChanged: (v) => store.update((x) => x.copyWith(language: v)),
                    ),
                  ),
                  nav(
                    Icons.chat_bubble_outline_rounded,
                    t('聊天显示', 'Chat display'),
                    '/settings/display',
                    color: cTeal,
                    subtitle: t(
                      '字号 ${(s.display.fontScale * 100).round()}% · ${_fontLabel(s.display.chatFont)}',
                      '${(s.display.fontScale * 100).round()}% font · ${_fontLabel(s.display.chatFont)}',
                    ),
                  ),
                ],
              ),
              SettingsGroup(
                index: 2,
                title: t('模型与服务', 'Models & services'),
                children: [
                  nav(
                    Icons.hub_outlined,
                    t('供应商', 'Providers'),
                    '/providers',
                    color: cPrimary,
                    subtitle: t('已启用 $enabledProviders 个 · $models 个模型', '$enabledProviders enabled · $models models'),
                  ),
                  nav(
                    Icons.auto_awesome_outlined,
                    t('默认模型', 'Default models'),
                    '/settings/models',
                    color: cAmber,
                    subtitle: chatModel == null
                        ? t('未设置默认对话模型', 'No default chat model')
                        : '${chatModel.model.displayName} · ${chatModel.provider.name}',
                  ),
                  nav(
                    Icons.face_retouching_natural_outlined,
                    t('助手', 'Assistants'),
                    '/assistants',
                    color: cRose,
                    subtitle: t(
                      '${s.assistants.length} 个助手 · 当前 ${s.currentAssistant.name}',
                      '${s.assistants.length} assistants · ${s.currentAssistant.name}',
                    ),
                  ),
                  nav(
                    Icons.travel_explore_rounded,
                    t('联网搜索', 'Web search'),
                    '/settings/search',
                    color: cCerulean,
                    subtitle: s.currentSearch?.label ?? t('未配置', 'Not configured'),
                  ),
                  nav(
                    Icons.extension_outlined,
                    'MCP',
                    '/settings/mcp',
                    color: cViolet,
                    subtitle: t('${s.mcpServers.length} 个服务器', '${s.mcpServers.length} servers'),
                  ),
                  nav(
                    Icons.record_voice_over_outlined,
                    t('语音朗读', 'Text to speech'),
                    '/settings/tts',
                    color: cEmerald,
                    subtitle: t(
                      '语速 ${s.tts.rate.toStringAsFixed(2)} · 音调 ${s.tts.pitch.toStringAsFixed(2)}',
                      'Rate ${s.tts.rate.toStringAsFixed(2)} · Pitch ${s.tts.pitch.toStringAsFixed(2)}',
                    ),
                  ),
                ],
              ),
              SettingsGroup(
                index: 3,
                title: t('扩展', 'Extensions'),
                children: [
                  nav(
                    Icons.menu_book_outlined,
                    t('世界书 / 模式', 'Lorebooks & modes'),
                    '/settings/prompts',
                    color: cPlum,
                    subtitle: t(
                      '${s.lorebooks.length} 本世界书 · ${s.modes.length} 个模式',
                      '${s.lorebooks.length} lorebooks · ${s.modes.length} modes',
                    ),
                  ),
                  nav(
                    Icons.short_text_rounded,
                    t('快捷短语', 'Quick messages'),
                    '/settings/quick',
                    color: cCoral,
                    subtitle: s.quickMessages.isEmpty
                        ? t('点击添加常用提示词', 'Save frequent prompts')
                        : t('${s.quickMessages.length} 条快捷短语', '${s.quickMessages.length} saved'),
                  ),
                  nav(
                    Icons.psychology_outlined,
                    t('记忆', 'Memories'),
                    '/settings/memory',
                    color: cRose,
                    subtitle: t('管理长期记忆与偏好', 'Manage saved preferences & facts'),
                  ),
                ],
              ),
              SettingsGroup(
                index: 4,
                title: t('数据', 'Data'),
                children: [
                  nav(
                    Icons.cloud_sync_outlined,
                    t('备份与恢复', 'Backup & restore'),
                    '/settings/backup',
                    color: cTeal,
                    subtitle: backupSubtitle,
                  ),
                  nav(
                    Icons.insights_outlined,
                    t('用量统计', 'Usage stats'),
                    '/settings/stats',
                    color: cIndigo,
                    subtitle: t('热力图、Token 与模型分布', 'Activity heatmap & token breakdown'),
                  ),
                  nav(
                    Icons.wifi_tethering_rounded,
                    t('网络', 'Network'),
                    '/settings/network',
                    color: cCerulean,
                    subtitle: defaultProxy != null
                        ? t('代理：${defaultProxy.displayName}', 'Proxy: ${defaultProxy.displayName}')
                        : t(
                            '直连 · 超时 ${s.network.responseTimeoutSeconds}s',
                            'Direct · ${s.network.responseTimeoutSeconds}s timeout',
                          ),
                  ),
                ],
              ),
              SettingsGroup(
                index: 5,
                children: [
                  nav(
                    Icons.info_outline_rounded,
                    t('关于 MewHub', 'About MewHub'),
                    '/settings/about',
                    color: cSlate,
                    subtitle: t('版本信息、隐私与开源许可', 'Version, privacy & licenses'),
                  ),
                ],
              ),
              const SizedBox(height: 36),
            ],
          ),
        ],
      ),
    );
  }

  String _accentDisplayName(String combined) {
    final parts = combined.split(' ');
    if (parts.length < 2) return combined;
    return I18n.isZh ? parts.first : parts.skip(1).join(' ');
  }

  String _fontLabel(ChatFont font) => switch (font) {
    ChatFont.system => t('系统字体', 'System'),
    ChatFont.serif => t('衬线字体', 'Serif'),
    ChatFont.mono => t('等宽字体', 'Mono'),
  };
}

class _QuickStatusCard extends StatelessWidget {
  const _QuickStatusCard({
    required this.icon,
    required this.tint,
    required this.metric,
    required this.label,
    required this.detail,
    required this.onTap,
  });

  final IconData icon;
  final Color tint;
  final String metric;
  final String label;
  final String detail;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tt = Theme.of(context).textTheme;
    return Pressable(
      scale: 0.96,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 11, 10, 11),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              tint.withValues(alpha: dark ? 0.18 : 0.11),
              scheme.surfaceContainerLow,
            ],
          ),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: tint.withValues(alpha: dark ? 0.28 : 0.20), width: 0.9),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: dark ? 0.24 : 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(icon, size: 15, color: tint),
                ),
                const Spacer(),
                Icon(Icons.arrow_outward_rounded, size: 14, color: scheme.onSurfaceVariant.withValues(alpha: 0.55)),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                metric,
                maxLines: 1,
                style: tt.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            const SizedBox(height: 1),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.labelSmall?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
            ),
            Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.labelSmall?.copyWith(fontSize: 10, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  const _AccentSwatch({
    required this.color,
    required this.name,
    required this.selected,
    required this.reduce,
    required this.onTap,
  });

  final Color color;
  final String name;
  final bool selected;
  final bool reduce;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: name,
      child: Pressable(
        onTap: onTap,
        child: AnimatedContainer(
          duration: reduce ? Duration.zero : const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          width: 34,
          height: 34,
          padding: EdgeInsets.all(selected ? 2.5 : 0),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: selected ? scheme.onSurface : Colors.transparent, width: 2),
            boxShadow: selected
                ? [BoxShadow(color: color.withValues(alpha: 0.36), blurRadius: 10, offset: const Offset(0, 3))]
                : null,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color.lerp(color, Colors.white, 0.14)!, color],
              ),
              shape: BoxShape.circle,
            ),
            child: selected ? const Icon(Icons.check_rounded, size: 17, color: Colors.white) : null,
          ),
        ),
      ),
    );
  }
}
