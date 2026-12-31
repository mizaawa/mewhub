import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../ai/provider_config.dart';
import '../../../core/i18n.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/motion.dart';
import '../../widgets/provider_logo.dart';
import 'node_api_keys_page.dart';
import 'node_settings_shared.dart';

/// Secondary sub-page for encrypted sync allowlists: model providers &
/// per-node overrides, MCP servers, web search, and assistant prompts/skills.
class NodeSyncConfigPage extends StatefulWidget {
  const NodeSyncConfigPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeSyncConfigPage> createState() => _NodeSyncConfigPageState();
}

class _NodeSyncConfigPageState extends State<NodeSyncConfigPage> {
  bool _syncing = false;
  bool _autoFetched = false;
  String? _lastSyncSummary;

  void _maybeAutoFetch(WorkAppState work, WorkNode node, WorkConnectionState state) {
    if (!canAutoFetchNodeData(state)) {
      _autoFetched = false;
      return;
    }
    if (!_autoFetched) {
      _autoFetched = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(work.fetchSyncStatus(node.id));
      });
    }
  }

  Future<void> _syncNow(WorkAppState work, WorkNode node) async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final summary = await syncNodeNowWithFeedback(context, work, node);
      if (mounted && summary != null) {
        setState(() => _lastSyncSummary = summary);
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  void _toggleProviderSync(SettingsStore store, WorkNode node, String providerId, bool enabled) {
    store.update((s) {
      final map = Map<String, List<String>>.from(s.work.syncedProvidersByNode);
      final current = List<String>.from(map[node.id] ?? const <String>[]);
      if (enabled) {
        if (!current.contains(providerId)) current.add(providerId);
      } else {
        current.remove(providerId);
      }
      map[node.id] = current;
      return s.copyWith(work: s.work.copyWith(syncedProvidersByNode: map));
    });
  }

  void _toggleMcpSync(SettingsStore store, WorkNode node, String mcpId, bool enabled) {
    store.update((s) {
      final map = Map<String, List<String>>.from(s.work.syncedMcpByNode);
      final current = List<String>.from(map[node.id] ?? const <String>[]);
      if (enabled) {
        if (!current.contains(mcpId)) current.add(mcpId);
      } else {
        current.remove(mcpId);
      }
      map[node.id] = current;
      return s.copyWith(work: s.work.copyWith(syncedMcpByNode: map));
    });
  }

  void _toggleSearchSync(SettingsStore store, WorkNode node, bool enabled) {
    store.update((s) {
      final map = Map<String, bool>.from(s.work.syncSearchByNode)..[node.id] = enabled;
      return s.copyWith(work: s.work.copyWith(syncSearchByNode: map));
    });
  }

  void _togglePromptsSync(SettingsStore store, WorkNode node, bool enabled) {
    store.update((s) {
      final map = Map<String, bool>.from(s.work.syncPromptsByNode)..[node.id] = enabled;
      return s.copyWith(work: s.work.copyWith(syncPromptsByNode: map));
    });
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('配置与能力同步', 'Config & Capability Sync'));
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final palette = NodeSettingsPalette.of(context);

    final connState = work.connectionStateFor(node.id);
    _maybeAutoFetch(work, node, connState);
    final syncStatus = work.syncStatusFor(node.id);
    final conflicts = work.conflictsFor(node.id);
    final syncedProviderIds = settings.work.syncedProvidersFor(node.id).toSet();
    final syncedMcpIds = settings.work.syncedMcpFor(node.id).toSet();
    final syncSearch = settings.work.syncSearchFor(node.id);
    final syncPrompts = settings.work.syncPromptsFor(node.id);

    final rowDeltas = [
      for (final provider in settings.providers)
        (
          provider: provider,
          isSynced: syncedProviderIds.contains(provider.id),
          remoteInv: findRemoteProviderInventory(syncStatus, provider),
          delta: computeProviderSyncDelta(
            provider,
            syncedProviderIds.contains(provider.id),
            syncStatus,
            findRemoteProviderInventory(syncStatus, provider),
          ),
        ),
    ];
    final pendingSyncProviders = [
      for (final item in rowDeltas)
        if (item.delta.needsSync) item.provider,
    ];
    final hasModelsModified = rowDeltas.any((item) => item.delta.modelsModified);
    final calloutTitle = hasModelsModified
        ? t('检测到已绑定供应商的模型列表或思考强度有修改', 'Bound provider models or thinking levels modified')
        : t(
            '检测到 ${pendingSyncProviders.length} 个已绑定供应商待同步至云端',
            '${pendingSyncProviders.length} bound provider(s) pending cloud sync',
          );

    return Scaffold(
      appBar: AppBar(
        title: Text(t('配置与能力同步', 'Config & Capability Sync')),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 14),
            child: Center(
              child: MewPillBadge(label: 'rev #${node.syncRevision}', compact: true, color: scheme.primary),
            ),
          ),
        ],
      ),
      body: NodeSettingsScrollView(
        children: [
          // Quick link to dedicated API Keys directory + Conflicts
          SettingsGroup(
            index: 0,
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-sync-open-apikeys-tile'),
                icon: Icons.key_rounded,
                color: palette.amber,
                title: t('API Key 管理与密钥池', 'API Keys & Cloud Key Pool'),
                subtitle: t('集中查看掩码密钥、编辑供应商 Key 与多端去重状态', 'Inspect masked keys, edit API keys & dedup pool'),
                onTap: () => unawaited(
                  Navigator.of(context).push(MewPageRoute<void>(builder: (_) => NodeApiKeysPage(nodeId: node.id))),
                ),
              ),
              if (conflicts.isNotEmpty)
                NodeNavTile(
                  key: const ValueKey('node-detail-conflicts-tile'),
                  icon: Icons.sync_problem_rounded,
                  color: mew.warning,
                  title: t('存在 ${conflicts.length} 项多设备密钥冲突', '${conflicts.length} secret sync conflict(s)'),
                  subtitle: t('点击对比设备掩码并选择保留版本', 'Tap to inspect masked keys and choose resolution'),
                  onTap: () => unawaited(showNodeConflictResolutionSheet(context, work, node, conflicts)),
                ),
            ],
          ),

          // Pending sync callout banner
          if (pendingSyncProviders.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
              child: MewAnimatedSurface(
                key: const ValueKey('node-detail-models-modified-callout'),
                padding: const EdgeInsets.all(14),
                color: mew.warning.withValues(alpha: dark ? 0.16 : 0.10),
                borderColor: mew.warning.withValues(alpha: 0.48),
                borderWidth: 0.9,
                borderRadius: MewRadius.rLg,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        IconBadge(Icons.cloud_upload_rounded, color: mew.warning, size: 34, iconSize: 18),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                calloutTitle,
                                style: theme.textTheme.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSurface,
                                  height: 1.3,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                pendingSyncProviders.map((p) => p.name).join('、'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Semantics(
                      button: true,
                      enabled: !_syncing,
                      child: MewPressScale(
                        enabled: !_syncing,
                        scale: 0.98,
                        onTap: () => unawaited(_syncNow(work, node)),
                        child: Container(
                          key: const ValueKey('node-detail-callout-sync-btn'),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                          decoration: BoxDecoration(
                            color: _syncing ? const Color(0xFFB35F2C).withValues(alpha: 0.65) : const Color(0xFFB35F2C),
                            borderRadius: MewRadius.rPill,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              if (_syncing)
                                const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                )
                              else
                                const Icon(Icons.sync_rounded, size: 17, color: Colors.white),
                              const SizedBox(width: 7),
                              Flexible(
                                child: Text(
                                  _syncing ? t('正在同步…', 'Syncing…') : t('一键同步至云端', 'Sync to cloud'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          // Section 1: Model Providers Allowlist & Per-Node Overrides
          SettingsGroup(
            index: 1,
            title: t('模型供应商同步与覆写', 'Model providers & overrides'),
            dividerIndent: 66,
            children: [
              if (rowDeltas.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    t('尚未配置模型供应商，请前往「设置 → 供应商」添加。', 'No model providers configured yet.'),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                )
              else
                for (final item in rowDeltas)
                  _SyncProviderRow(
                    provider: item.provider,
                    isSynced: item.isSynced,
                    providerOverride: node.providerOverrides[item.provider.id],
                    delta: item.delta,
                    syncing: _syncing,
                    onToggle: (v) => _toggleProviderSync(store, node, item.provider.id, v),
                    onEditKey: () => unawaited(
                      editAndSyncProviderApiKey(
                        context: context,
                        work: work,
                        store: store,
                        node: node,
                        provider: item.provider,
                        remoteInventory: item.remoteInv,
                        onSyncNow: () => _syncNow(work, node),
                      ),
                    ),
                    onEditOverride: () => unawaited(editProviderNodeOverride(context, work, node, item.provider)),
                    onSyncNow: () => unawaited(_syncNow(work, node)),
                  ),
            ],
          ),

          // Section 2: MCP Servers
          if (settings.mcpServers.isNotEmpty)
            SettingsGroup(
              index: 2,
              title: t('MCP 工具服务器', 'MCP tool servers'),
              dividerIndent: 66,
              children: [
                for (final mcp in settings.mcpServers)
                  SwitchListTile(
                    key: ValueKey('node-mcp-switch-${mcp.id}'),
                    secondary: IconBadge(Icons.extension_outlined, color: palette.violet),
                    title: Text('MCP · ${mcp.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(mcp.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                    value: syncedMcpIds.contains(mcp.id),
                    onChanged: (v) => _toggleMcpSync(store, node, mcp.id, v),
                  ),
              ],
            ),

          // Section 3: Search & Prompts/Skills + Sync Action
          SettingsGroup(
            index: 3,
            title: t('搜索与技能扩展', 'Search & assistant skills'),
            dividerIndent: 66,
            footer:
                _lastSyncSummary ??
                t(
                  '仅勾选的供应商、MCP、搜索与技能会以 X25519 + AES-GCM 端到端加密同步到本节点，手机端本机回环代理会被自动过滤。',
                  'Only checked items are E2EE-synced to this node. Local loopback proxies are filtered automatically.',
                ),
            children: [
              SwitchListTile(
                key: const ValueKey('node-search-switch'),
                secondary: IconBadge(Icons.travel_explore_rounded, color: palette.cerulean),
                title: Text(t('同步联网搜索配置', 'Sync web search config')),
                subtitle: Text(
                  settings.currentSearch?.label ?? t('当前未配置搜索服务', 'No search service configured'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                value: syncSearch,
                onChanged: (v) => _toggleSearchSync(store, node, v),
              ),
              SwitchListTile(
                key: const ValueKey('node-prompts-switch'),
                secondary: IconBadge(Icons.auto_stories_outlined, color: palette.coral),
                title: Text(t('同步快捷指令与助手技能', 'Sync prompts & assistant skills')),
                subtitle: Text(
                  t(
                    '${settings.customPromptTemplates.length} 条自定义指令 · 当前助手系统提示词',
                    '${settings.customPromptTemplates.length} custom prompts · active assistant prompt',
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                value: syncPrompts,
                onChanged: (v) => _togglePromptsSync(store, node, v),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('node-detail-sync-now-btn'),
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 13)),
                    onPressed: _syncing ? null : () => unawaited(_syncNow(work, node)),
                    icon: _syncing
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.lock_reset_rounded, size: 18),
                    label: Text(
                      _syncing
                          ? t('正在加密同步…', 'Encrypting & syncing…')
                          : t('更新密钥并立即加密同步', 'Update keys & encrypt-sync now'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SyncProviderRow extends StatelessWidget {
  const _SyncProviderRow({
    required this.provider,
    required this.isSynced,
    required this.providerOverride,
    required this.delta,
    required this.syncing,
    required this.onToggle,
    required this.onEditKey,
    required this.onEditOverride,
    required this.onSyncNow,
  });

  final ProviderConfig provider;
  final bool isSynced;
  final WorkProviderOverride? providerOverride;
  final ({String? badge, bool highlight, bool modelsModified, bool needsSync}) delta;
  final bool syncing;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEditKey;
  final VoidCallback onEditOverride;
  final VoidCallback onSyncNow;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final ov = providerOverride;
    final hasOverride = ov != null && (ov.baseUrl.isNotEmpty || ov.upstreamProxy.isNotEmpty || !ov.enabled);
    final baseSub = providerSyncBaseSubtitle(provider, ov);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 14, 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ProviderLogo(provider: provider, size: 36, showStatusDot: true),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      provider.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    if (delta.badge != null && delta.badge!.isNotEmpty)
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: '$baseSub · '),
                            TextSpan(
                              text: delta.badge,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: delta.highlight ? mew.warning : mew.success,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      )
                    else
                      Text(
                        baseSub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Switch(key: ValueKey('node-provider-switch-${provider.id}'), value: isSynced, onChanged: onToggle),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 50, top: 6),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (delta.modelsModified)
                  MewPillBadge(
                    label: t('模型或思考强度已修改', 'Models or levels modified'),
                    icon: Icons.edit_note_rounded,
                    color: mew.warning,
                    compact: true,
                  ),
                if (delta.needsSync)
                  MewPressScale(
                    enabled: !syncing,
                    scale: 0.94,
                    onTap: onSyncNow,
                    child: Container(
                      key: ValueKey('node-provider-sync-btn-${provider.id}'),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                      decoration: BoxDecoration(
                        color: mew.warning.withValues(alpha: dark ? 0.22 : 0.14),
                        borderRadius: MewRadius.rPill,
                        border: Border.all(color: mew.warning.withValues(alpha: 0.48), width: 0.85),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (syncing)
                            SizedBox(
                              width: 11,
                              height: 11,
                              child: CircularProgressIndicator(strokeWidth: 1.7, color: mew.warning),
                            )
                          else
                            Icon(Icons.sync_rounded, size: 13, color: mew.warning),
                          const SizedBox(width: 4),
                          Text(
                            t('一键同步', 'Sync'),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: dark ? const Color(0xFFF3C382) : mew.warning,
                              fontWeight: FontWeight.w700,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                TextButton.icon(
                  key: ValueKey('node-provider-update-key-${provider.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: delta.highlight ? mew.warning : scheme.onSurfaceVariant,
                  ),
                  icon: const Icon(Icons.key_rounded, size: 15),
                  label: Text(
                    t('更新密钥', 'API key'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: delta.highlight ? mew.warning : scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: onEditKey,
                ),
                TextButton.icon(
                  key: ValueKey('node-provider-override-${provider.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: hasOverride ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  icon: const Icon(Icons.tune_rounded, size: 15),
                  label: Text(
                    hasOverride ? t('已覆写参数', 'Overridden') : t('覆写参数', 'Override'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: hasOverride ? scheme.primary : scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: onEditOverride,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
