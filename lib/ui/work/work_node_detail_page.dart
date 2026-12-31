import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/util.dart';
import '../../data/storage_manager.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'node_settings/node_api_keys_page.dart';
import 'node_settings/node_connection_page.dart';
import 'node_settings/node_engine_policy_page.dart';
import 'node_settings/node_proxy_page.dart';
import 'node_settings/node_server_ops_page.dart';
import 'node_settings/node_settings_shared.dart';
import 'node_settings/node_sync_config_page.dart';
import 'node_settings/node_webhook_page.dart';
import 'work_cloud_git_sheet.dart';
import 'work_ssh_deploy_sheet.dart';

export 'node_settings/node_api_keys_page.dart';
export 'node_settings/node_connection_page.dart';
export 'node_settings/node_engine_policy_page.dart';
export 'node_settings/node_proxy_page.dart';
export 'node_settings/node_server_ops_page.dart';
export 'node_settings/node_settings_shared.dart' show WorkSyncDedupCard, formatWorkSyncMergeSummary;
export 'node_settings/node_sync_config_page.dart';
export 'node_settings/node_webhook_page.dart';

/// Luxury overview hub for managing a single Cloud Computer [WorkNode].
///
/// Organizes connection, client proxy (HTTP/HTTPS/SOCKS5), API keys, encrypted
/// config sync, runtime policy, telemetry & updates, webhook alerts, storage,
/// and maintenance into scannable functional groups with dedicated secondary
/// sub-pages for dense settings.
class WorkNodeDetailPage extends StatefulWidget {
  const WorkNodeDetailPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<WorkNodeDetailPage> createState() => _WorkNodeDetailPageState();
}

class _WorkNodeDetailPageState extends State<WorkNodeDetailPage> {
  bool _testingLatency = false;
  bool _syncing = false;
  bool _wiping = false;
  bool _syncStatusAutoFetchedForConn = false;
  bool _gitConfigAutoFetchedForConn = false;
  bool _gitConfigLoading = false;
  bool _gitConfigUnsupported = false;
  WorkNodeGitConfig? _nodeGitConfig;

  void _maybeAutoFetch(WorkAppState work, WorkNode node, WorkConnectionState state) {
    final online = canAutoFetchNodeData(state);
    if (!online) {
      _syncStatusAutoFetchedForConn = false;
      _gitConfigAutoFetchedForConn = false;
      return;
    }
    if (!_syncStatusAutoFetchedForConn) {
      _syncStatusAutoFetchedForConn = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(work.fetchSyncStatus(node.id));
      });
    }
    if (!_gitConfigAutoFetchedForConn) {
      _gitConfigAutoFetchedForConn = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_refreshNodeGitConfig(work, node.id));
      });
    }
  }

  Future<void> _refreshNodeGitConfig(WorkAppState work, String nodeId) async {
    if (_gitConfigLoading) return;
    final transport = work.transportForNode(nodeId);
    if (transport == null) return;
    setState(() => _gitConfigLoading = true);
    try {
      final cfg = await transport.getNodeGitConfig();
      if (!mounted) return;
      setState(() {
        _nodeGitConfig = cfg;
        _gitConfigUnsupported = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (e is ApiException && (e.status == 404 || e.status == 405)) {
        setState(() => _gitConfigUnsupported = true);
      }
    } finally {
      if (mounted) setState(() => _gitConfigLoading = false);
    }
  }

  Future<void> _probe(WorkAppState work, WorkNode node) async {
    if (_testingLatency) return;
    setState(() => _testingLatency = true);
    try {
      await measureNodeLatencyAndRefresh(context, work, node);
    } finally {
      if (mounted) setState(() => _testingLatency = false);
    }
  }

  Future<void> _syncNow(WorkAppState work, WorkNode node) async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      await syncNodeNowWithFeedback(context, work, node);
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _remoteWipe(WorkAppState work, WorkNode node) async {
    if (_wiping) return;
    try {
      await showRemoteWipeDialogAndExecute(
        context,
        work,
        node,
        onConfirmed: () {
          if (mounted) setState(() => _wiping = true);
        },
      );
    } finally {
      if (mounted && _wiping) setState(() => _wiping = false);
    }
  }

  Future<void> _deleteNode(WorkAppState work, WorkNode node) async {
    final deleted = await confirmAndDeleteWorkNode(context, work, node);
    if (deleted && mounted) {
      Navigator.of(context).pop();
    }
  }

  void _pushSubPage(Widget page) {
    unawaited(Navigator.of(context).push(MewPageRoute<void>(builder: (_) => page)));
  }

  String _approvalShortLabel(WorkApprovalPolicy policy) => switch (policy) {
    WorkApprovalPolicy.plan => t('规划', 'Plan'),
    WorkApprovalPolicy.ask => t('询问', 'Ask'),
    WorkApprovalPolicy.sandboxAuto => t('沙箱自动', 'Auto'),
    WorkApprovalPolicy.fullBypass => t('完全放行', 'Full Bypass'),
  };

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final node = findWorkNode(work, widget.nodeId);

    if (work == null || node == null) {
      return const NodeNotFoundScaffold();
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final palette = NodeSettingsPalette.of(context);

    final connState = work.connectionStateFor(node.id);
    _maybeAutoFetch(work, node, connState);

    final isOnline = isWorkNodeOnline(node, connState);
    final latency = work.latencyFor(node.id) ?? node.latencyMs;
    final connError = work.connectionErrorFor(node.id);
    final metrics = work.metricsFor(node.id);
    final packStatus = work.packStatusFor(node.id);
    final updateProgress = work.updateProgressFor(node.id);
    final assessment = work.versionStatusFor(node.id);
    final conflicts = work.conflictsFor(node.id);
    final syncStatus = work.syncStatusFor(node.id);

    final syncedProviderIds = settings.work.syncedProvidersFor(node.id).toSet();
    final syncedMcpIds = settings.work.syncedMcpFor(node.id).toSet();
    final syncSearch = settings.work.syncSearchFor(node.id);
    final syncPrompts = settings.work.syncPromptsFor(node.id);

    var pendingSyncCount = 0;
    for (final provider in settings.providers) {
      final isSynced = syncedProviderIds.contains(provider.id);
      if (!isSynced) continue;
      final remoteInv = findRemoteProviderInventory(syncStatus, provider);
      final delta = computeProviderSyncDelta(provider, true, syncStatus, remoteInv);
      if (delta.needsSync) pendingSyncCount++;
    }

    final configuredKeyProviders = settings.providers.where((p) => p.keys.isNotEmpty).length;
    final syncedKeyProviders = settings.providers
        .where((p) => syncedProviderIds.contains(p.id) && p.keys.isNotEmpty)
        .length;

    final deployAgent = node.deployAgent;
    final engine = node.codingEngine;
    final effectiveEffort = WorkReasoningEffort.displayEffortForEngine(
      node.defaultReasoningEffort,
      node.defaultExecutionTier,
      engine.id,
    );
    final isMultiAgentActive = engine.supportsMultiAgentSwitch && node.defaultExecutionTier == WorkExecutionTier.ultra;

    final rawServerVer = (packStatus != null && packStatus.currentVersion.isNotEmpty)
        ? packStatus.currentVersion
        : node.packVersion;
    final currentPackVer = formatCleanNodeVersion(rawServerVer);
    final cliVer = nodeAgentCliVersion(node, packStatus);
    final hasServerUpdate = assessment.canUpgradeServer || (packStatus?.hasUpdate ?? false);
    final availVer = formatCleanNodeVersion(
      (packStatus != null && packStatus.availableVersion.isNotEmpty)
          ? packStatus.availableVersion
          : (node.availablePackVersion ?? assessment.cloudVersion),
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final isRateLimited =
        (packStatus?.rateLimitedUntilMs ?? 0) > nowMs ||
        (packStatus?.lastCheckStatus.toLowerCase().contains('rate_limit') ?? false);
    final hasActiveProgress = updateProgress != null && updateProgress.stage != 'idle';

    final proxySummary = describeNodeClientProxy(node, settings);
    final whOverride = node.webhookOverride;

    final (gitColor, gitSubtitle) = _buildGitSummary(context, isOnline);
    final (opsBadgeLabel, opsBadgeColor) = _buildOpsBadge(
      context,
      isOnline: isOnline,
      hasServerUpdate: hasServerUpdate,
      availVer: availVer,
      isRateLimited: isRateLimited,
      packStatus: packStatus,
      assessment: assessment,
    );

    final syncParts = <String>[
      'rev #${node.syncRevision}',
      t('${syncedProviderIds.length} 供应商', '${syncedProviderIds.length} providers'),
      if (syncedMcpIds.isNotEmpty) '${syncedMcpIds.length} MCP',
      if (syncSearch) t('联网搜索', 'Web search'),
      if (syncPrompts) t('技能', 'Skills'),
    ];

    final apiKeysSubtitle = syncStatus != null
        ? t(
            '已授权 $syncedKeyProviders/$configuredKeyProviders 个供应商 · 云端 ${syncStatus.totalKeyCount} 个唯一密钥',
            '$syncedKeyProviders/$configuredKeyProviders providers authorized · ${syncStatus.totalKeyCount} cloud key(s)',
          )
        : t(
            '已授权 $syncedKeyProviders/$configuredKeyProviders 个供应商 · 节点凭据与密钥池',
            '$syncedKeyProviders/$configuredKeyProviders providers authorized · credentials & key pool',
          );

    final engineSubtitle = [
      engine.shortName,
      effectiveEffort.label,
      if (isMultiAgentActive) engine.multiAgentModeName,
      _approvalShortLabel(node.defaultApprovalPolicy),
      node.sandboxNetwork ? t('联网开', 'Net on') : t('联网关', 'Net off'),
    ].join(' · ');

    final opsSubtitle = [
      currentPackVer.isNotEmpty ? 'WorkPack $currentPackVer' : t('WorkPack 版本未知', 'WorkPack unknown'),
      if (cliVer.isNotEmpty) '${deployAgent.displayName} $cliVer',
    ].join(' · ');

    final webhookSubtitle = whOverride != null
        ? t('节点专属：${whOverride.provider.toUpperCase()}', 'Node override: ${whOverride.provider.toUpperCase()}')
        : (settings.work.globalWebhook.configured
              ? t(
                  '继承全局（${settings.work.globalWebhook.provider.toUpperCase()}）',
                  'Inheriting global (${settings.work.globalWebhook.provider.toUpperCase()})',
                )
              : t('继承全局提醒（未配置）', 'Inheriting global (not set)'));

    return Scaffold(
      appBar: AppBar(
        title: Text(node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            key: const ValueKey('node-detail-rename-btn'),
            tooltip: t('重命名', 'Rename'),
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => unawaited(renameWorkNode(context, work, node)),
          ),
          IconButton(
            key: const ValueKey('node-detail-deploy-center-action'),
            tooltip: t('服务器部署中心', 'Server deployment center'),
            icon: const Icon(Icons.rocket_launch_outlined),
            onPressed: () => openNodeDeployCenter(context, node),
          ),
        ],
      ),
      body: NodeSettingsScrollView(
        children: [
          // 1. Elevated Node Hero Card
          EntranceFx(
            index: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: _NodeHeroCard(
                node: node,
                isActive: work.activeNodeId == node.id,
                connState: connState,
                isOnline: isOnline,
                latencyMs: latency,
                connError: connError,
                metrics: metrics,
                testingLatency: _testingLatency,
                syncing: _syncing,
                hasSyncBadge: pendingSyncCount > 0 || conflicts.isNotEmpty,
                onSetActive: () {
                  work.selectNode(node.id);
                  toast(context, t('已将「${node.name}」设为当前云电脑', 'Set "${node.name}" as active cloud server'));
                },
                onProbe: () => unawaited(_probe(work, node)),
                onSync: () => unawaited(_syncNow(work, node)),
                onToggleConnection: () async {
                  if (isOnline) {
                    await work.disconnectNode(node.id);
                  } else {
                    await work.connectNode(node.id);
                  }
                },
                onOpenTelemetry: () => _pushSubPage(NodeServerOpsPage(nodeId: node.id)),
              ),
            ),
          ),

          // Urgent Alerts (only shown when conflicts or live updates exist)
          if (conflicts.isNotEmpty)
            EntranceFx(
              index: 1,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                child: MewCard(
                  key: const ValueKey('node-detail-conflicts-tile'),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  borderRadius: MewRadius.rLg,
                  color: Color.alphaBlend(mew.warning.withValues(alpha: dark ? 0.16 : 0.09), mew.cardSurface),
                  borderColor: mew.warning.withValues(alpha: 0.45),
                  onTap: () => unawaited(showNodeConflictResolutionSheet(context, work, node, conflicts)),
                  child: Row(
                    children: [
                      IconBadge(Icons.sync_problem_rounded, color: mew.warning, size: 34, iconSize: 18),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t('存在 ${conflicts.length} 项多设备密钥冲突', '${conflicts.length} secret sync conflict(s)'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: mew.warning,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              t('点击对比设备掩码并选择合并或保留版本', 'Tap to inspect masked keys and resolve'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(Icons.chevron_right_rounded, size: 20, color: mew.warning),
                    ],
                  ),
                ),
              ),
            ),

          if (hasActiveProgress)
            EntranceFx(
              index: 1,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                child: MewCard(
                  key: const ValueKey('node-detail-live-update-banner'),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  borderRadius: MewRadius.rLg,
                  color: Color.alphaBlend(
                    (updateProgress.isSuccess
                            ? mew.success
                            : updateProgress.isFailure
                            ? scheme.error
                            : scheme.primary)
                        .withValues(alpha: dark ? 0.14 : 0.08),
                    mew.cardSurface,
                  ),
                  borderColor:
                      (updateProgress.isSuccess
                              ? mew.success
                              : updateProgress.isFailure
                              ? scheme.error
                              : scheme.primary)
                          .withValues(alpha: 0.35),
                  onTap: () => _pushSubPage(NodeServerOpsPage(nodeId: node.id)),
                  child: Row(
                    children: [
                      if (updateProgress.isSuccess)
                        Icon(Icons.check_circle_rounded, size: 20, color: mew.success)
                      else if (updateProgress.isFailure)
                        Icon(Icons.error_outline_rounded, size: 20, color: scheme.error)
                      else
                        const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              nodeUpdateStageLabel(updateProgress),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            if (updateProgress.message.isNotEmpty)
                              Text(
                                updateProgress.message,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      MewPillBadge(
                        label: updateProgress.isSuccess ? '100%' : '${(updateProgress.progress * 100).round()}%',
                        color: updateProgress.isSuccess ? mew.success : scheme.primary,
                        compact: true,
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // Group 1: 连接与网络 (Connection & Network)
          SettingsGroup(
            index: 2,
            title: t('连接与网络', 'Connection & Network'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-settings-nav-connection'),
                icon: Icons.verified_user_outlined,
                color: palette.primary,
                title: t('节点连接与安全', 'Connection & Security'),
                subtitle:
                    '${node.useTls ? 'HTTPS' : 'HTTP'} · ${node.endpointLabel} · ${node.securityTier.wire}'
                    '${node.shortFingerprint.isNotEmpty ? ' · ${node.shortFingerprint}' : ''}',
                onTap: () => _pushSubPage(NodeConnectionPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-settings-nav-proxy'),
                icon: Icons.vpn_lock_outlined,
                color: palette.teal,
                title: t('客户端连接代理', 'Client Connection Proxy'),
                subtitle: proxySummary.label,
                trailingBadge: proxySummary.protocolTag != null
                    ? MewPillBadge(label: proxySummary.protocolTag!, color: palette.teal, compact: true)
                    : null,
                onTap: () => _pushSubPage(NodeProxySettingsPage(nodeId: node.id)),
              ),
            ],
          ),

          // Group 2: 密钥与配置同步 (API Keys & Sync)
          SettingsGroup(
            index: 3,
            title: t('密钥与配置同步', 'API Keys & Sync'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-settings-nav-api-keys'),
                icon: Icons.key_rounded,
                color: palette.amber,
                title: t('API Key 管理', 'API Keys'),
                subtitle: apiKeysSubtitle,
                trailingBadge: conflicts.isNotEmpty
                    ? MewPillBadge(
                        label: t('${conflicts.length} 冲突', '${conflicts.length} conflict'),
                        color: scheme.error,
                        dot: true,
                        compact: true,
                      )
                    : pendingSyncCount > 0
                    ? MewPillBadge(label: t('待同步', 'Pending'), color: mew.warning, dot: true, compact: true)
                    : null,
                onTap: () => _pushSubPage(NodeApiKeysPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-settings-nav-sync'),
                icon: Icons.sync_lock_rounded,
                color: palette.violet,
                title: t('配置与能力同步', 'Config & Capability Sync'),
                subtitle: syncParts.join(' · '),
                trailingBadge: pendingSyncCount > 0
                    ? MewPillBadge(
                        label: t('$pendingSyncCount 项待同步', '$pendingSyncCount pending'),
                        color: mew.warning,
                        dot: true,
                        compact: true,
                      )
                    : null,
                onTap: () => _pushSubPage(NodeSyncConfigPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-detail-cloud-git-tile'),
                icon: Icons.account_tree_outlined,
                color: gitColor,
                title: t('云电脑 Git 与 GitHub 配置', 'Cloud Git & GitHub'),
                subtitle: gitSubtitle,
                onTap: () async {
                  await openWorkCloudGitConfigPage(context, nodeId: node.id);
                  if (mounted) unawaited(_refreshNodeGitConfig(work, node.id));
                },
              ),
            ],
          ),

          // Group 3: 运行环境与引擎 (Runtime & Operations)
          SettingsGroup(
            index: 4,
            title: t('运行环境与引擎', 'Runtime & Operations'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-settings-nav-engine'),
                icon: workDeployAgentIcon(deployAgent),
                color: workDeployAgentColor(context, deployAgent),
                title: t('引擎策略与默认档位', 'Engine & Runtime Policy'),
                subtitle: engineSubtitle,
                onTap: () => _pushSubPage(NodeEnginePolicyPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-settings-nav-server-ops'),
                icon: Icons.system_update_alt_rounded,
                color: palette.cerulean,
                title: t('版本更新、监控与运维', 'Updates, Telemetry & Ops'),
                subtitle: opsSubtitle,
                trailingBadge: opsBadgeLabel != null
                    ? MewPillBadge(
                        label: opsBadgeLabel,
                        color: opsBadgeColor,
                        dot: hasServerUpdate && isOnline,
                        compact: true,
                      )
                    : null,
                onTap: () => _pushSubPage(NodeServerOpsPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-settings-nav-webhook'),
                icon: Icons.notifications_active_outlined,
                color: palette.rose,
                title: t('后台提醒 Webhook', 'Background Alert Webhook'),
                subtitle: webhookSubtitle,
                onTap: () => _pushSubPage(NodeWebhookPage(nodeId: node.id)),
              ),
              NodeNavTile(
                key: const ValueKey('node-detail-ssh-maint-tile'),
                icon: Icons.terminal_rounded,
                color: palette.indigo,
                title: t('SSH 远程维护', 'SSH Remote Maintenance'),
                subtitle: t(
                  '状态诊断、日志查看与重启 ${deployAgent.displayName}',
                  'Status, doctor, logs & restart (${deployAgent.displayName})',
                ),
                onTap: () => unawaited(showWorkSshMaintenanceSheet(context, node, agent: deployAgent)),
              ),
            ],
          ),

          // Group 4: 存储与部署 (Storage & Deployment)
          SettingsGroup(
            index: 5,
            title: t('存储与部署', 'Storage & Deployment'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-detail-storage-tile'),
                icon: Icons.storage_rounded,
                color: palette.emerald,
                title: t('存储与缓存管理', 'Storage & Cache'),
                subtitle: t('云电脑项目占用、scratch 缓存与本机应用数据', 'Cloud workspaces, scratch files & local app data'),
                onTap: () => Navigator.of(context).pushNamed(
                  '/settings/storage',
                  arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: node.id),
                ),
              ),
              NodeNavTile(
                key: const ValueKey('node-detail-install-guide-tile'),
                icon: Icons.rocket_launch_outlined,
                color: palette.coral,
                title: t('服务器部署中心', 'Server Deployment Center'),
                subtitle: t(
                  'SSH 一键部署、手动安装脚本或并排部署其他 Agent',
                  'SSH auto-deploy, manual script, or side-by-side agent deploy',
                ),
                onTap: () => openNodeDeployCenter(context, node),
              ),
            ],
          ),

          // Group 5: 危险操作 (Danger Zone)
          SettingsGroup(
            index: 6,
            title: t('危险操作', 'Danger zone'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-detail-wipe-btn'),
                icon: Icons.cleaning_services_rounded,
                destructive: true,
                title: t('一键清空远端密钥与数据（Remote Wipe）', 'Remote wipe secrets & data'),
                subtitle: t('立刻擦除服务器上的加密密钥库，适合机器退役或疑似泄露', 'Immediately purge encrypted vault on the server'),
                trailing: _wiping
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : null,
                onTap: _wiping ? null : () => unawaited(_remoteWipe(work, node)),
              ),
              NodeNavTile(
                key: const ValueKey('node-detail-delete-btn'),
                icon: Icons.delete_outline_rounded,
                destructive: true,
                title: t('删除节点', 'Delete node'),
                subtitle: t('从本机移除节点记录与凭据（不影响远端源码仓库）', 'Removes local node entry & stored credentials'),
                onTap: () => unawaited(_deleteNode(work, node)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  (Color, String) _buildGitSummary(BuildContext context, bool isOnline) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final cfg = _nodeGitConfig;
    if (_gitConfigUnsupported) {
      return (scheme.onSurfaceVariant, t('当前服务端版本暂不支持（升级至 v2.9.3+ 可用）', 'Requires server v2.9.3+ to manage remotely'));
    }
    if (cfg == null) {
      return (
        isOnline ? mew.warning : scheme.onSurfaceVariant,
        isOnline
            ? t('配置云端 GitHub 令牌、提交身份与环境检测', 'Configure cloud GitHub token, identity & diagnostics')
            : t('连接后可配置云端 Git 与 GitHub 凭据', 'Connect to configure cloud Git & GitHub credentials'),
      );
    }
    final verMatch = RegExp(r'\d+\.\d+(?:\.\d+)*').firstMatch(cfg.gitVersion.trim());
    final gitVer = verMatch != null ? 'v${verMatch.group(0)}' : '';
    final gitPart = cfg.gitInstalled
        ? (gitVer.isNotEmpty ? 'Git $gitVer' : t('Git 已就绪', 'Git ready'))
        : t('缺少 Git', 'Git missing');
    final tokenPart = cfg.tokenValid == false
        ? t('令牌已失效/过期', 'Token invalid/expired')
        : (cfg.hasToken
              ? (cfg.effectiveLogin.isNotEmpty
                    ? t('@${cfg.effectiveLogin} 已就绪', '@${cfg.effectiveLogin} ready')
                    : t('云端令牌已保存', 'Cloud token saved'))
              : t('未配置令牌', 'No token'));
    final color = (!cfg.gitInstalled || cfg.tokenValid == false)
        ? scheme.error
        : (cfg.hasToken ? mew.success : mew.warning);
    return (color, '$gitPart · $tokenPart');
  }

  (String?, Color) _buildOpsBadge(
    BuildContext context, {
    required bool isOnline,
    required bool hasServerUpdate,
    required String availVer,
    required bool isRateLimited,
    required WorkPackStatus? packStatus,
    required WorkVersionAssessment assessment,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    if (!isOnline) return (t('离线', 'Offline'), scheme.onSurfaceVariant);
    if (packStatus?.tentative == true) return (t('试运行', 'Tentative'), mew.warning);
    if (hasServerUpdate) {
      return (availVer.isNotEmpty ? t('可更新 $availVer', 'Update $availVer') : t('可更新', 'Update'), mew.warning);
    }
    if (isRateLimited) return (t('限流中', 'Limited'), mew.warning);
    if (assessment.kind == WorkVersionMismatchKind.upToDate &&
        (assessment.hasBeenChecked || (packStatus?.hasBeenChecked ?? false))) {
      return (t('已是最新', 'Up to date'), mew.success);
    }
    return (null, scheme.onSurfaceVariant);
  }
}

class _NodeHeroCard extends StatelessWidget {
  const _NodeHeroCard({
    required this.node,
    required this.isActive,
    required this.connState,
    required this.isOnline,
    required this.latencyMs,
    required this.connError,
    required this.metrics,
    required this.testingLatency,
    required this.syncing,
    required this.hasSyncBadge,
    required this.onSetActive,
    required this.onProbe,
    required this.onSync,
    required this.onToggleConnection,
    required this.onOpenTelemetry,
  });

  final WorkNode node;
  final bool isActive;
  final WorkConnectionState connState;
  final bool isOnline;
  final int? latencyMs;
  final String? connError;
  final WorkNodeMetrics? metrics;
  final bool testingLatency;
  final bool syncing;
  final bool hasSyncBadge;
  final VoidCallback onSetActive;
  final VoidCallback onProbe;
  final VoidCallback onSync;
  final VoidCallback onToggleConnection;
  final VoidCallback onOpenTelemetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final agent = node.deployAgent;
    final agentColor = workDeployAgentColor(context, agent);
    final statusColor = nodeConnectionColor(context, connState, node.online);
    final endpointUrl = '${node.useTls ? 'https' : 'http'}://${node.endpointLabel}';

    return Container(
      key: const ValueKey('node-detail-hero-card'),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              (isActive ? scheme.primary : agentColor).withValues(alpha: dark ? 0.17 : 0.09),
              mew.cardSurface,
            ),
            mew.cardSurface,
          ],
        ),
        borderRadius: MewRadius.rLg,
        border: Border.all(
          color: isActive
              ? scheme.primary.withValues(alpha: dark ? 0.42 : 0.30)
              : mew.cardBorder.withValues(alpha: dark ? 0.90 : 0.94),
          width: 0.95,
        ),
        boxShadow: dark ? null : MewShadows.soft(context),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header: Agent icon + Name + Active badge + Status pills
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              IconBadge(workDeployAgentIcon(agent), color: agentColor, size: 44, iconSize: 22),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            node.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                        if (isActive) ...[
                          const SizedBox(width: 8),
                          MewPillBadge(label: t('当前使用', 'Active'), color: scheme.primary, dot: true, compact: true),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        MewPillBadge(
                          label: nodeConnectionLabel(connState, node.online),
                          color: statusColor,
                          dot: true,
                          compact: true,
                        ),
                        if (latencyMs != null)
                          MewPillBadge(label: '${latencyMs}ms', color: scheme.primary, compact: true),
                        MewPillBadge(label: node.codingEngine.shortName, color: agentColor, compact: true),
                        MewPillBadge(
                          label: node.securityTier.wire,
                          color: workSecurityTierColor(context, node.securityTier),
                          compact: true,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Endpoint & last-seen strip
          InkWell(
            borderRadius: MewRadius.rSm,
            onTap: () => unawaited(copyText(context, endpointUrl)),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: BoxDecoration(
                color: mew.codeSurface,
                borderRadius: MewRadius.rSm,
                border: Border.all(color: mew.subtleBorder, width: 0.8),
              ),
              child: Row(
                children: [
                  Icon(
                    node.useTls ? Icons.lock_outline_rounded : Icons.http_rounded,
                    size: 14,
                    color: node.useTls ? mew.success : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      endpointUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['Menlo', 'Courier'],
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (node.lastSeenAt != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      formatDateTime(node.lastSeenAt!),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                        fontSize: 10.5,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // Optional compact live telemetry glance (CPU / Mem / Disk)
          if (metrics != null) ...[
            const SizedBox(height: 10),
            InkWell(
              key: const ValueKey('node-hero-telemetry-glance'),
              borderRadius: MewRadius.rSm,
              onTap: onOpenTelemetry,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: mew.subtleBorder, width: 0.8),
                ),
                child: Row(
                  children: [
                    _MiniMetricItem(label: 'CPU', percent: metrics!.cpu.usagePercent),
                    _MiniMetricDivider(color: mew.subtleBorder),
                    _MiniMetricItem(label: t('内存', 'MEM'), percent: metrics!.memory.usedPercent),
                    _MiniMetricDivider(color: mew.subtleBorder),
                    _MiniMetricItem(
                      label: t('磁盘', 'DISK'),
                      percent: metrics!.disk.usedPercent,
                      extra: metrics!.disk.totalBytes > 0 ? formatStorageBytes(metrics!.disk.usedBytes) : null,
                    ),
                    Icon(Icons.chevron_right_rounded, size: 16, color: scheme.onSurfaceVariant.withValues(alpha: 0.6)),
                  ],
                ),
              ),
            ),
          ],

          if ((connError ?? '').trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: dark ? 0.34 : 0.56),
                borderRadius: MewRadius.rSm,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded, size: 15, color: scheme.error),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      connError!,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.error, height: 1.35),
                    ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 14),

          // Balanced Quick Action Bar
          LayoutBuilder(
            builder: (context, constraints) {
              final actions = <Widget>[
                if (!isActive)
                  _HeroActionButton(
                    key: const ValueKey('node-detail-set-active-btn'),
                    icon: Icons.radio_button_checked_rounded,
                    label: t('设为当前', 'Use node'),
                    primary: true,
                    onTap: onSetActive,
                  ),
                _HeroActionButton(
                  key: const ValueKey('node-detail-probe-btn'),
                  icon: Icons.speed_rounded,
                  label: t('测速刷新', 'Test'),
                  loading: testingLatency,
                  onTap: testingLatency ? null : onProbe,
                ),
                _HeroActionButton(
                  key: const ValueKey('node-detail-hero-sync-btn'),
                  icon: Icons.sync_rounded,
                  label: t('立即同步', 'Sync'),
                  loading: syncing,
                  dotColor: hasSyncBadge ? mew.warning : null,
                  onTap: syncing ? null : onSync,
                ),
                _HeroActionButton(
                  key: const ValueKey('node-detail-reconnect-btn'),
                  icon: isOnline ? Icons.link_off_rounded : Icons.refresh_rounded,
                  label: isOnline ? t('断开', 'Disconnect') : t('重连', 'Connect'),
                  onTap: onToggleConnection,
                ),
              ];

              if (constraints.maxWidth >= 340 && actions.length <= 3) {
                return Row(
                  children: [
                    for (var i = 0; i < actions.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      Expanded(child: actions[i]),
                    ],
                  ],
                );
              }
              if (constraints.maxWidth >= 460) {
                return Row(
                  children: [
                    for (var i = 0; i < actions.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      Expanded(child: actions[i]),
                    ],
                  ],
                );
              }
              // Clean 2-column grid on narrow mobile widths so buttons align evenly
              return Column(
                children: [
                  Row(
                    children: [
                      Expanded(child: actions[0]),
                      const SizedBox(width: 8),
                      Expanded(child: actions[1]),
                    ],
                  ),
                  if (actions.length > 2) ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(child: actions[2]),
                        if (actions.length > 3) ...[
                          const SizedBox(width: 8),
                          Expanded(child: actions[3]),
                        ] else
                          const Expanded(child: SizedBox.shrink()),
                      ],
                    ),
                  ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _HeroActionButton extends StatelessWidget {
  const _HeroActionButton({
    super.key,
    required this.icon,
    required this.label,
    this.primary = false,
    this.loading = false,
    this.dotColor,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final bool primary;
  final bool loading;
  final Color? dotColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final bg = primary
        ? scheme.primary
        : Color.alphaBlend(
            (dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerLow).withValues(alpha: dark ? 0.85 : 0.90),
            mew.cardSurface,
          );
    final fg = primary ? scheme.onPrimary : scheme.onSurface;
    final border = primary ? scheme.primary : mew.cardBorder;

    return Material(
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: MewRadius.rPill,
        side: BorderSide(color: border, width: 0.85),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (loading)
                SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.9, color: fg))
              else
                Icon(icon, size: 15.5, color: fg),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(color: fg, fontWeight: FontWeight.w700, height: 1.1),
                ),
              ),
              if (dotColor != null) ...[
                const SizedBox(width: 5),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniMetricItem extends StatelessWidget {
  const _MiniMetricItem({required this.label, required this.percent, this.extra});

  final String label;
  final double percent;
  final String? extra;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final clamped = percent.clamp(0.0, 100.0);
    final tone = clamped >= 85
        ? scheme.error
        : clamped >= 65
        ? mew.warning
        : mew.success;

    return Expanded(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: tone, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              '$label ${clamped.toStringAsFixed(0)}%',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniMetricDivider extends StatelessWidget {
  const _MiniMetricDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) =>
      Container(width: 1, height: 14, margin: const EdgeInsets.symmetric(horizontal: 4), color: color);
}
