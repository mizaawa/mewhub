import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:provider/provider.dart';

import '../../ai/provider_config.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../../work/work_models.dart';
import '../chat/prompt_templates_sheet.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import '../work/work_install_guide_card.dart';
import 'accent_color_picker.dart';

export 'accent_color_picker.dart' show CollapsibleAccentColorPicker;

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final work = maybeWatchWorkState(context);
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final enabledProviders = s.providers.where((p) => p.enabled).length;
    final readyProviders = s.providers.where((p) => p.enabled && p.keys.isNotEmpty).length;
    final models = s.allModels().length;
    final chatModel = s.findModel(s.chatModelId) ?? s.allModels(type: ModelType.chat).firstOrNull;
    final defaultProxy = s.proxies.where((e) => e.id == s.defaultProxyId).firstOrNull;
    final promptCount = s.allPromptTemplates.length;

    // Remote Work dynamic status readouts (safe when WorkAppState is absent).
    final workNodes = work?.nodes ?? const <WorkNode>[];
    final activeNode = work?.activeNode;
    final activeNodeState = activeNode != null ? work?.connectionStateFor(activeNode.id) : null;
    final activeNodeOnline =
        activeNode != null &&
        (activeNodeState == WorkConnectionState.connected ||
            activeNodeState == WorkConnectionState.degradedSse ||
            activeNode.online);
    final activeNodeLatency = activeNode != null ? work?.latencyFor(activeNode.id) : null;

    var onlineWorkNodes = 0;
    int? bestWorkLatency;
    var workConflictCount = 0;
    if (work != null) {
      for (final node in workNodes) {
        final st = work.connectionStateFor(node.id);
        final isOnline = st == WorkConnectionState.connected || st == WorkConnectionState.degradedSse || node.online;
        if (isOnline) {
          onlineWorkNodes++;
          final ms = work.latencyFor(node.id);
          if (ms != null && (bestWorkLatency == null || ms < bestWorkLatency)) {
            bestWorkLatency = ms;
          }
        }
        workConflictCount += work.conflictsFor(node.id).length;
      }
    }
    final syncedProviderIds = <String>{for (final ids in s.work.syncedProvidersByNode.values) ...ids};
    final workNodesSubtitle = workNodes.isEmpty
        ? t('SSH 自动部署或扫码连接云电脑', 'Auto-deploy via SSH or pair a node')
        : onlineWorkNodes > 0
        ? t(
            '$onlineWorkNodes/${workNodes.length} 在线${bestWorkLatency != null ? ' · ${bestWorkLatency}ms' : ''}',
            '$onlineWorkNodes/${workNodes.length} online${bestWorkLatency != null ? ' · ${bestWorkLatency}ms' : ''}',
          )
        : t('${workNodes.length} 个节点 · 当前离线', '${workNodes.length} nodes · offline');
    final workSyncSubtitle = workConflictCount > 0
        ? t('$workConflictCount 项密钥冲突待解决', '$workConflictCount secret conflict(s)')
        : syncedProviderIds.isNotEmpty
        ? t('已授权同步 ${syncedProviderIds.length} 个供应商', '${syncedProviderIds.length} provider(s) authorized')
        : t('按节点加密同步供应商与 MCP', 'E2EE sync for providers & MCP');
    final activeEngineId = activeNode?.defaultEngineId;
    final activeEngine = WorkCodingEngine.resolve(activeEngineId);
    final activeTier = WorkExecutionTier.fromWire(s.work.defaultExecutionTier);
    final activeEffort = WorkReasoningEffort.displayEffortForEngine(
      WorkReasoningEffort.fromWire(s.work.defaultReasoningEffort),
      activeTier,
      activeEngineId,
    );
    final showMultiAgentMode = activeEngine.supportsMultiAgentSwitch && activeTier == WorkExecutionTier.ultra;
    final workPrefSubtitle =
        '${workApprovalPolicyWireLabel(s.work.defaultApprovalPolicy)} · ${activeEffort.label}${showMultiAgentMode ? ' · ${activeEngine.multiAgentModeName}' : ''}';

    final ghUsername = s.work.githubUsername.trim();
    final ghSubtitle = ghUsername.isNotEmpty
        ? t(
            '@$ghUsername · ${s.work.syncGithubTokenToNodes ? 'E2EE 同步开启' : '仅本地'}',
            '@$ghUsername · ${s.work.syncGithubTokenToNodes ? 'E2EE sync on' : 'Local only'}',
          )
        : t('配置 PAT 克隆私有仓库与发起 PR', 'Configure PAT for private clone & PRs');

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

    Widget nav(
      IconData icon,
      String title,
      String route, {
      Key? key,
      String? subtitle,
      Color? color,
      Object? arguments,
    }) => ListTile(
      key: key,
      leading: IconBadge(icon, color: color),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
      trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
      onTap: () => Navigator.of(context).pushNamed(route, arguments: arguments),
    );

    final storageSubtitle = workNodes.isEmpty
        ? t('本机存储清理、缓存与云电脑数据管理', 'Local storage cleanup, cache & cloud data')
        : t('本机存储清理 · ${workNodes.length} 台云电脑工作区与缓存', 'Local storage cleanup · ${workNodes.length} cloud node(s)');

    final backupSubtitle = s.webDav.configured
        ? t('WebDAV 已配置', 'WebDAV configured')
        : s.lastBackupAt != null
        ? t('上次：${formatDateTime(s.lastBackupAt!)}', 'Last: ${formatDateTime(s.lastBackupAt!)}')
        : t('本地导出与 WebDAV 同步', 'Local export & WebDAV sync');

    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth.isFinite ? constraints.maxWidth : MediaQuery.sizeOf(context).width;
          final horizontalInset = width > 880 ? (width - 880) / 2 : 0.0;
          final narrow = width < 380;
          return CustomScrollView(
            scrollCacheExtent: const ScrollCacheExtent.pixels(1000),
            slivers: [
              SliverAppBar.large(title: Text(t('设置', 'Settings'))),
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: horizontalInset),
                sliver: SliverList.list(
                  children: [
                    // 3-card top status strip: 就绪供应商 / 当前云电脑 / GitHub
                    EntranceFx(
                      index: 0,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                        child: IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: _QuickStatusCard(
                                  icon: Icons.hub_outlined,
                                  tint: cPrimary,
                                  metric: '$readyProviders/$enabledProviders',
                                  label: t('就绪供应商', 'Providers'),
                                  detail: t('$models 个模型', '$models models'),
                                  compact: narrow,
                                  onTap: () => Navigator.of(context).pushNamed('/providers'),
                                ),
                              ),
                              SizedBox(width: narrow ? 8 : 10),
                              Expanded(
                                child: _QuickStatusCard(
                                  icon: Icons.dns_outlined,
                                  tint: cTeal,
                                  metric: activeNode != null ? activeNode.name : t('未连接', 'None'),
                                  label: t('当前云电脑', 'Cloud Server'),
                                  detail: activeNode == null
                                      ? t('点击部署', 'Tap to add')
                                      : activeNodeOnline
                                      ? (activeNodeLatency != null ? '${activeNodeLatency}ms' : t('在线', 'Online'))
                                      : t('离线', 'Offline'),
                                  compact: narrow,
                                  onTap: () => Navigator.of(context).pushNamed('/work/nodes'),
                                ),
                              ),
                              SizedBox(width: narrow ? 8 : 10),
                              Expanded(
                                child: _QuickStatusCard(
                                  icon: Icons.code_rounded,
                                  tint: cIndigo,
                                  metric: ghUsername.isNotEmpty ? '@$ghUsername' : t('未连接', 'Unlinked'),
                                  label: 'GitHub',
                                  detail: ghUsername.isNotEmpty
                                      ? (s.work.syncGithubTokenToNodes ? t('E2EE 同步', 'E2EE sync') : t('仅本地', 'Local'))
                                      : t('配置 PAT', 'Set PAT'),
                                  compact: narrow,
                                  onTap: () => Navigator.of(context).pushNamed('/work/github'),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                    // Group 1: 模型与 AI 引擎
                    SettingsGroup(
                      index: 1,
                      dividerIndent: 66,
                      title: t('模型与 AI 引擎', 'Models & AI Engine'),
                      children: [
                        nav(
                          Icons.hub_outlined,
                          t('供应商', 'Providers'),
                          '/providers',
                          color: cPrimary,
                          subtitle: t(
                            '已启用 $enabledProviders 个 · $models 个模型',
                            '$enabledProviders enabled · $models models',
                          ),
                        ),
                        nav(
                          Icons.auto_awesome_outlined,
                          t('默认模型', 'Default models'),
                          '/settings/models',
                          color: cAmber,
                          subtitle: chatModel == null
                              ? t('未添加模型', 'No models yet')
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
                      ],
                    ),

                    // Group 2: 云电脑与远端开发
                    SettingsGroup(
                      index: 2,
                      dividerIndent: 66,
                      title: t('云电脑与远端开发', 'Cloud Server & Remote Dev'),
                      children: [
                        nav(
                          Icons.dns_outlined,
                          t('云电脑节点', 'Cloud server nodes'),
                          '/work/nodes',
                          color: cTeal,
                          subtitle: workNodesSubtitle,
                        ),
                        nav(
                          Icons.code_rounded,
                          t('GitHub 集成', 'GitHub Integration'),
                          '/work/github',
                          color: cIndigo,
                          subtitle: ghSubtitle,
                        ),
                        nav(
                          Icons.tune_rounded,
                          t('Agent 策略与 Ultra 模式', 'Agent Policy & Ultra Mode'),
                          '/work/preferences',
                          color: cAmber,
                          subtitle: workPrefSubtitle,
                        ),
                        nav(
                          Icons.vpn_key_outlined,
                          t('密钥与配置同步', 'Secrets & config sync'),
                          '/work/sync',
                          color: cViolet,
                          subtitle: workSyncSubtitle,
                        ),
                      ],
                    ),

                    // Group 3: 界面与交互体验
                    SettingsGroup(
                      index: 3,
                      dividerIndent: 66,
                      title: t('界面与交互体验', 'Appearance & Interaction'),
                      children: [
                        ListTile(
                          leading: IconBadge(Icons.contrast_rounded, color: cPrimary),
                          title: Text(t('主题模式', 'Theme'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: SegmentedButton<ThemeModePref>(
                            showSelectedIcon: false,
                            style: SegmentedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              minimumSize: const Size(36, 34),
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              shape: const StadiumBorder(),
                            ),
                            segments: [
                              ButtonSegment(
                                value: ThemeModePref.system,
                                tooltip: t('跟随系统', 'System'),
                                icon: const Icon(Icons.brightness_auto_rounded, size: 17),
                              ),
                              ButtonSegment(
                                value: ThemeModePref.light,
                                tooltip: t('浅色模式', 'Light'),
                                icon: const Icon(Icons.light_mode_rounded, size: 17),
                              ),
                              ButtonSegment(
                                value: ThemeModePref.dark,
                                tooltip: t('深色模式', 'Dark'),
                                icon: const Icon(Icons.dark_mode_rounded, size: 17),
                              ),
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
                          title: Text(t('语言', 'Language'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: narrow ? 136 : 180),
                            child: MewDropdownButton<AppLang>(
                              key: const ValueKey('settings-lang-dropdown'),
                              compact: true,
                              title: t('语言', 'Language'),
                              value: s.language,
                              options: [
                                MewDropdownOption<AppLang>(
                                  value: AppLang.system,
                                  label: t('跟随系统', 'System'),
                                  icon: Icons.brightness_auto_outlined,
                                ),
                                const MewDropdownOption<AppLang>(
                                  value: AppLang.zh,
                                  label: '简体中文',
                                  icon: Icons.translate_rounded,
                                ),
                                const MewDropdownOption<AppLang>(
                                  value: AppLang.en,
                                  label: 'English',
                                  icon: Icons.translate_rounded,
                                ),
                              ],
                              onChanged: (v) => store.update((x) => x.copyWith(language: v)),
                            ),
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

                    // Group 4: 效率与提示词扩展
                    SettingsGroup(
                      index: 4,
                      dividerIndent: 66,
                      title: t('效率与提示词扩展', 'Productivity & Prompt Extensions'),
                      children: [
                        ListTile(
                          leading: IconBadge(Icons.bolt_rounded, color: cAmber),
                          title: Text(MewL10n.quickPromptsTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            t(
                              '$promptCount 个指令 · ${MewL10n.quickPromptsHint}',
                              '$promptCount templates · ${MewL10n.quickPromptsHint}',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                          trailing: Icon(
                            Icons.chevron_right_rounded,
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                          ),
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
                          Icons.psychology_outlined,
                          t('记忆', 'Memories'),
                          '/settings/memory',
                          color: cRose,
                          subtitle: t('管理长期记忆与偏好', 'Manage saved preferences & facts'),
                        ),
                      ],
                    ),

                    // Group 5: 网络、数据与系统
                    SettingsGroup(
                      index: 5,
                      dividerIndent: 66,
                      title: t('网络、数据与系统', 'Network, Data & System'),
                      children: [
                        nav(
                          Icons.wifi_tethering_rounded,
                          t('网络与代理', 'Network & Proxy'),
                          '/settings/network',
                          color: cCerulean,
                          subtitle: defaultProxy != null
                              ? t('代理：${defaultProxy.displayName}', 'Proxy: ${defaultProxy.displayName}')
                              : t(
                                  '直连 · 超时 ${s.network.responseTimeoutSeconds}s',
                                  'Direct · ${s.network.responseTimeoutSeconds}s timeout',
                                ),
                        ),
                        nav(
                          Icons.storage_rounded,
                          t('存储与数据管理', 'Storage & data'),
                          '/settings/storage',
                          key: const ValueKey('settings-storage-tile'),
                          color: cEmerald,
                          subtitle: storageSubtitle,
                          arguments: const DataManagementRouteArgs(scope: StorageScope.local),
                        ),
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
              ),
            ],
          );
        },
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
    this.compact = false,
  });

  final IconData icon;
  final Color tint;
  final String metric;
  final String label;
  final String detail;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tt = Theme.of(context).textTheme;
    return Pressable(
      scale: 0.96,
      onTap: onTap,
      child: Container(
        padding: compact ? const EdgeInsets.fromLTRB(10, 11, 10, 11) : const EdgeInsets.all(12),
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
            Text(
              metric,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.titleSmall?.copyWith(
                fontWeight: FontWeight.w800,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.labelSmall?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
            ),
            const SizedBox(height: 1),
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
