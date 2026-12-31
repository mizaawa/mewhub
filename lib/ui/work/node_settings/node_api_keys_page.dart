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
import 'node_settings_shared.dart';

/// Dedicated secondary sub-page for managing API Keys and cloud credential
/// synchronization for a single [WorkNode].
class NodeApiKeysPage extends StatefulWidget {
  const NodeApiKeysPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeApiKeysPage> createState() => _NodeApiKeysPageState();
}

class _NodeApiKeysPageState extends State<NodeApiKeysPage> {
  bool _syncing = false;
  bool _refreshingStatus = false;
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
        if (mounted) unawaited(_refreshStatus(work, node.id));
      });
    }
  }

  Future<void> _refreshStatus(WorkAppState work, String nodeId) async {
    if (_refreshingStatus) return;
    setState(() => _refreshingStatus = true);
    try {
      await work.fetchSyncStatus(nodeId);
    } finally {
      if (mounted) setState(() => _refreshingStatus = false);
    }
  }

  Future<void> _syncAll(WorkAppState work, WorkNode node) async {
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

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('API Key 管理', 'API Keys'));
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final palette = NodeSettingsPalette.of(context);

    final connState = work.connectionStateFor(node.id);
    _maybeAutoFetch(work, node, connState);
    final syncStatus = work.syncStatusFor(node.id);
    final keyOverlap = work.cloudKeyOverlapFor(node.id);
    final conflicts = work.conflictsFor(node.id);
    final syncedProviderIds = settings.work.syncedProvidersFor(node.id).toSet();

    final providerItems = [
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

    final configuredKeyCount = settings.providers.where((p) => p.keys.isNotEmpty).length;
    final syncedKeyCount = providerItems.where((e) => e.isSynced && e.provider.keys.isNotEmpty).length;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('API Key 管理', 'API Keys')),
        actions: [
          IconButton(
            tooltip: t('刷新云端密钥库存', 'Refresh cloud inventory'),
            icon: _refreshingStatus
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded),
            onPressed: _refreshingStatus ? null : () => unawaited(_refreshStatus(work, node.id)),
          ),
        ],
      ),
      body: NodeSettingsScrollView(
        children: [
          // Section 1: Node Access Credential
          SettingsGroup(
            index: 0,
            title: t('节点访问凭据', 'Node access credential'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-api-keys-reauth-tile'),
                icon: Icons.vpn_key_outlined,
                color: palette.amber,
                title: t('云电脑配对访问密钥', 'Node access secret'),
                subtitle: t(
                  '安全隔离 ${node.securityTier.wire} · Vault: ${node.vaultMode} · 点击重新验证或更新密钥',
                  'Tier ${node.securityTier.wire} · Vault: ${node.vaultMode} · Tap to re-verify or rotate',
                ),
                trailingBadge: MewPillBadge(
                  label: t('E2EE 已绑定', 'Bound'),
                  color: mew.success,
                  dot: true,
                  compact: true,
                ),
                onTap: () => unawaited(reauthenticateWorkNode(context, work, node)),
              ),
            ],
          ),

          // Section 2: Cloud Key Pool & Dedup Status
          EntranceFx(
            index: 1,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
              child: WorkSyncDedupCard(
                key: ValueKey('work-sync-dedup-card-${node.id}'),
                node: node,
                status: syncStatus,
                overlap: keyOverlap,
                loading: _refreshingStatus,
                onRefresh: () => unawaited(_refreshStatus(work, node.id)),
              ),
            ),
          ),

          // Conflicts Banner (when present)
          if (conflicts.isNotEmpty)
            SettingsGroup(
              index: 2,
              title: t('待处理密钥冲突', 'Key conflicts'),
              dividerIndent: 66,
              children: [
                NodeNavTile(
                  key: const ValueKey('node-detail-conflicts-tile'),
                  icon: Icons.sync_problem_rounded,
                  color: mew.warning,
                  title: t('存在 ${conflicts.length} 项多设备密钥冲突', '${conflicts.length} secret sync conflict(s)'),
                  subtitle: t('点击对比设备掩码并选择合并或保留版本', 'Tap to inspect masked keys and choose resolution'),
                  onTap: () => unawaited(showNodeConflictResolutionSheet(context, work, node, conflicts)),
                ),
              ],
            ),

          // Section 3: Provider API Keys
          SettingsGroup(
            index: 3,
            title: t('模型供应商 API Key', 'Provider API keys'),
            trailing: MewPillBadge(
              label: t('$syncedKeyCount/$configuredKeyCount 已授权', '$syncedKeyCount/$configuredKeyCount synced'),
              color: scheme.primary,
              compact: true,
            ),
            dividerIndent: 66,
            footer:
                _lastSyncSummary ??
                t(
                  '密钥以掩码形式安全展示。编辑密钥后可立即通过 X25519 + AES-GCM 端到端加密同步至本云电脑，多设备相同密钥自动去重。',
                  'Keys are masked for safety. Edits can be E2EE-synced to this node immediately with automatic multi-device deduplication.',
                ),
            children: [
              if (providerItems.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    t('尚未配置模型供应商，请先前往「设置 → 供应商」添加。', 'No providers configured yet. Add one in Settings → Providers.'),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                )
              else
                for (final item in providerItems)
                  _ProviderApiKeyRow(
                    provider: item.provider,
                    isSynced: item.isSynced,
                    remoteInv: item.remoteInv,
                    delta: item.delta,
                    syncing: _syncing,
                    onToggleSync: (v) => _toggleProviderSync(store, node, item.provider.id, v),
                    onEditKey: () => unawaited(
                      editAndSyncProviderApiKey(
                        context: context,
                        work: work,
                        store: store,
                        node: node,
                        provider: item.provider,
                        remoteInventory: item.remoteInv,
                        onSyncNow: () => _syncAll(work, node),
                      ),
                    ),
                    onSyncNow: () => unawaited(_syncAll(work, node)),
                    onCopyKey: item.provider.keys.isEmpty
                        ? null
                        : () => unawaited(copyText(context, item.provider.keys.first)),
                  ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('node-api-keys-sync-all-btn'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      backgroundColor: dark ? scheme.primary : scheme.primary,
                    ),
                    onPressed: _syncing ? null : () => unawaited(_syncAll(work, node)),
                    icon: _syncing
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.lock_reset_rounded, size: 18),
                    label: Text(
                      _syncing ? t('正在加密同步…', 'Encrypting & syncing…') : t('立即加密同步所有密钥', 'Encrypt & sync all keys now'),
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

class _ProviderApiKeyRow extends StatelessWidget {
  const _ProviderApiKeyRow({
    required this.provider,
    required this.isSynced,
    required this.remoteInv,
    required this.delta,
    required this.syncing,
    required this.onToggleSync,
    required this.onEditKey,
    required this.onSyncNow,
    this.onCopyKey,
  });

  final ProviderConfig provider;
  final bool isSynced;
  final WorkVaultProviderInventory? remoteInv;
  final ({String? badge, bool highlight, bool modelsModified, bool needsSync}) delta;
  final bool syncing;
  final ValueChanged<bool> onToggleSync;
  final VoidCallback onEditKey;
  final VoidCallback onSyncNow;
  final VoidCallback? onCopyKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final localKeys = provider.keys;
    final remoteCount = remoteInv?.keyCount ?? 0;

    final String statusLabel;
    final Color statusColor;
    if (!isSynced) {
      statusLabel = t('未授权同步', 'Not synced');
      statusColor = scheme.onSurfaceVariant;
    } else if (delta.needsSync) {
      statusLabel = t('待同步', 'Pending sync');
      statusColor = mew.warning;
    } else if (localKeys.isEmpty && remoteCount == 0) {
      statusLabel = t('未填密钥', 'No key');
      statusColor = scheme.onSurfaceVariant;
    } else {
      statusLabel = t('已同步', 'Synced');
      statusColor = mew.success;
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Row 1: Provider identity + sync toggle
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
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            provider.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
                          ),
                        ),
                        const SizedBox(width: 8),
                        MewPillBadge(label: statusLabel, color: statusColor, dot: delta.needsSync, compact: true),
                      ],
                    ),
                    const SizedBox(height: 2.5),
                    Text(
                      remoteInv != null
                          ? t(
                              '本地 ${localKeys.length} 个 Key · 云端 $remoteCount 个 · ${provider.models.length} 模型',
                              'Local ${localKeys.length} key(s) · Cloud $remoteCount · ${provider.models.length} models',
                            )
                          : t(
                              '本地 ${localKeys.length} 个 Key · ${provider.models.length} 模型',
                              'Local ${localKeys.length} key(s) · ${provider.models.length} models',
                            ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Switch(key: ValueKey('node-apikey-sync-switch-${provider.id}'), value: isSynced, onChanged: onToggleSync),
            ],
          ),

          // Row 2: Masked local/cloud key previews
          Padding(
            padding: const EdgeInsets.only(left: 50, top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (localKeys.isNotEmpty)
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final key in localKeys.take(2))
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: mew.codeSurface,
                            borderRadius: MewRadius.rPill,
                            border: Border.all(color: mew.subtleBorder, width: 0.8),
                          ),
                          child: Text(
                            maskApiKeyPreview(key),
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontFamily: 'monospace',
                              fontFamilyFallback: const ['Menlo', 'Courier'],
                              color: scheme.onSurfaceVariant,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      if (localKeys.length > 2)
                        MewPillBadge(label: '+${localKeys.length - 2}', color: scheme.primary, compact: true),
                    ],
                  )
                else
                  Text(
                    t('尚未填写本地 API Key', 'No local API key configured'),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),

                const SizedBox(height: 8),

                // Row 3: Crisp inline actions
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.tonalIcon(
                      key: ValueKey('node-provider-update-key-${provider.id}'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: onEditKey,
                      icon: const Icon(Icons.key_rounded, size: 15),
                      label: Text(
                        localKeys.isEmpty ? t('填写密钥', 'Add key') : t('编辑密钥', 'Edit key'),
                        style: theme.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (onCopyKey != null)
                      OutlinedButton.icon(
                        key: ValueKey('node-apikey-copy-${provider.id}'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: const Size(0, 32),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: onCopyKey,
                        icon: const Icon(Icons.copy_rounded, size: 14),
                        label: Text(
                          t('复制', 'Copy'),
                          style: theme.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    if (delta.needsSync)
                      MewPressScale(
                        enabled: !syncing,
                        scale: 0.94,
                        onTap: onSyncNow,
                        child: Container(
                          key: ValueKey('node-provider-sync-btn-${provider.id}'),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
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
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
