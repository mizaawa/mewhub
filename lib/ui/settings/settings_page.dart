import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../chat/prompt_templates_sheet.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'accent_color_picker.dart';

export 'accent_color_picker.dart' show CollapsibleAccentColorPicker;

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final enabledProviders = s.providers.where((p) => p.enabled).length;
    final readyProviders = s.providers.where((p) => p.enabled && p.keys.isNotEmpty).length;
    final models = s.allModels().length;
    final chatModel = s.findModel(s.chatModelId);
    final defaultProxy = s.proxies.where((e) => e.id == s.defaultProxyId).firstOrNull;
    final promptCount = s.allPromptTemplates.length;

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
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        shape: const StadiumBorder(),
                      ),
                      segments: const [
                        ButtonSegment(value: ThemeModePref.system, icon: Icon(Icons.brightness_auto_rounded, size: 18)),
                        ButtonSegment(value: ThemeModePref.light, icon: Icon(Icons.light_mode_rounded, size: 18)),
                        ButtonSegment(value: ThemeModePref.dark, icon: Icon(Icons.dark_mode_rounded, size: 18)),
                      ],
                      selected: {s.themeMode},
                      onSelectionChanged: (v) => store.update((x) => x.copyWith(themeMode: v.first)),
                    ),
                  ),
                  CollapsibleAccentColorPicker(
                    selectedIndex: s.accentIndex,
                    iconColor: cRose,
                    onSelected: (index) => store.update((x) => x.copyWith(accentIndex: index)),
                  ),
                  ListTile(
                    leading: IconBadge(Icons.language_rounded, color: cIndigo),
                    title: Text(t('语言', 'Language')),
                    trailing: DropdownButton<AppLang>(
                      value: s.language,
                      underline: const SizedBox.shrink(),
                      borderRadius: MewRadius.rMd,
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
                  ListTile(
                    leading: IconBadge(Icons.bolt_rounded, color: cAmber),
                    title: Text(MewL10n.quickPromptsTitle),
                    subtitle: Text(
                      t(
                        '$promptCount 个指令 · ${MewL10n.quickPromptsHint}',
                        '$promptCount templates · ${MewL10n.quickPromptsHint}',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
                    onTap: () =>
                        Navigator.of(context)
                            .push(MaterialPageRoute<void>(builder: (_) => const PromptTemplatesPage())),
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
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              tint.withValues(alpha: dark ? 0.18 : 0.11),
              scheme.surfaceContainerLow,
            ],
          ),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: tint.withValues(alpha: dark ? 0.28 : 0.20), width: 0.9),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: dark ? 0.24 : 0.16),
                    shape: BoxShape.circle,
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
