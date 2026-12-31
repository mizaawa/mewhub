import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n.dart';
import '../../../core/util.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/motion.dart';
import '../work_ssh_deploy_sheet.dart';
import 'node_proxy_page.dart';
import 'node_settings_shared.dart';

/// Secondary page for node identity, endpoint details, TLS SPKI fingerprint,
/// security isolation tier, access secret re-verification, and connection tests.
class NodeConnectionPage extends StatefulWidget {
  const NodeConnectionPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeConnectionPage> createState() => _NodeConnectionPageState();
}

class _NodeConnectionPageState extends State<NodeConnectionPage> {
  bool _testingLatency = false;

  Future<void> _probe(WorkAppState work, WorkNode node) async {
    if (_testingLatency) return;
    setState(() => _testingLatency = true);
    try {
      await measureNodeLatencyAndRefresh(context, work, node);
    } finally {
      if (mounted) setState(() => _testingLatency = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final settings = context.watch<SettingsStore>().value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('节点连接与安全', 'Connection & Security'));
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final palette = NodeSettingsPalette.of(context);
    final connState = work.connectionStateFor(node.id);
    final isOnline = isWorkNodeOnline(node, connState);
    final latency = work.latencyFor(node.id) ?? node.latencyMs;
    final connError = work.connectionErrorFor(node.id);
    final statusColor = nodeConnectionColor(context, connState, node.online);
    final endpointUrl = '${node.useTls ? 'https' : 'http'}://${node.endpointLabel}';
    final proxySummary = describeNodeClientProxy(node, settings);
    final deployAgent = node.deployAgent;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('节点连接与安全', 'Connection & Security')),
        actions: [
          IconButton(
            key: const ValueKey('node-connection-rename-btn'),
            tooltip: t('重命名节点', 'Rename node'),
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => unawaited(renameWorkNode(context, work, node)),
          ),
        ],
      ),
      body: NodeSettingsScrollView(
        children: [
          // Live Connection Status & Quick Controls
          SettingsGroup(
            index: 0,
            title: t('实时连接状态', 'Live connection'),
            dividerIndent: 66,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        IconBadge(
                          isOnline ? Icons.cloud_done_outlined : Icons.cloud_off_outlined,
                          color: statusColor,
                          size: 40,
                          iconSize: 21,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                node.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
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
                                  if (work.activeNodeId == node.id)
                                    MewPillBadge(
                                      label: t('当前使用中', 'Active'),
                                      color: scheme.primary,
                                      dot: true,
                                      compact: true,
                                    ),
                                  if (latency != null)
                                    MewPillBadge(label: '${latency}ms', color: palette.cerulean, compact: true),
                                  MewPillBadge(
                                    label: node.codingEngine.shortName,
                                    icon: workDeployAgentIcon(deployAgent),
                                    color: workDeployAgentColor(context, deployAgent),
                                    compact: true,
                                  ),
                                ],
                              ),
                              if (node.lastSeenAt != null) ...[
                                const SizedBox(height: 6),
                                Text(
                                  t(
                                    '最近活跃：${formatDateTime(node.lastSeenAt!)}',
                                    'Last seen: ${formatDateTime(node.lastSeenAt!)}',
                                  ),
                                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (connError != null && connError.trim().isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          color: scheme.errorContainer.withValues(
                            alpha: theme.brightness == Brightness.dark ? 0.32 : 0.55,
                          ),
                          borderRadius: MewRadius.rSm,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                connError,
                                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error, height: 1.35),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (work.activeNodeId != node.id)
                          FilledButton.icon(
                            key: const ValueKey('node-connection-set-active-btn'),
                            onPressed: () {
                              work.selectNode(node.id);
                              toast(context, t('已将「${node.name}」设为当前云电脑', 'Set "${node.name}" as active cloud server'));
                            },
                            icon: const Icon(Icons.radio_button_checked_rounded, size: 17),
                            label: Text(t('设为当前云电脑', 'Set as active')),
                          ),
                        FilledButton.tonalIcon(
                          key: const ValueKey('node-connection-probe-btn'),
                          onPressed: _testingLatency ? null : () => unawaited(_probe(work, node)),
                          icon: _testingLatency
                              ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.speed_rounded, size: 17),
                          label: Text(t('测速并刷新', 'Test & refresh')),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('node-connection-reconnect-btn'),
                          onPressed: () async {
                            if (isOnline) {
                              await work.disconnectNode(node.id);
                            } else {
                              await work.connectNode(node.id);
                            }
                          },
                          icon: Icon(isOnline ? Icons.link_off_rounded : Icons.refresh_rounded, size: 17),
                          label: Text(isOnline ? t('断开连接', 'Disconnect') : t('重新连接', 'Reconnect')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              NodeNavTile(
                icon: Icons.badge_outlined,
                color: palette.primary,
                title: t('节点名称', 'Node name'),
                subtitle: node.name,
                onTap: () => unawaited(renameWorkNode(context, work, node)),
              ),
              NodeNavTile(
                icon: Icons.link_rounded,
                color: palette.cerulean,
                title: t('服务端点地址', 'Server endpoint'),
                subtitle: endpointUrl,
                trailing: Icon(Icons.copy_rounded, size: 18, color: scheme.onSurfaceVariant.withValues(alpha: 0.72)),
                showChevron: false,
                onTap: () => unawaited(copyText(context, endpointUrl)),
              ),
              NodeNavTile(
                key: const ValueKey('node-connection-proxy-tile'),
                icon: Icons.vpn_lock_outlined,
                color: palette.teal,
                title: t('客户端连接代理', 'Client connection proxy'),
                subtitle: proxySummary.label,
                trailingBadge: proxySummary.protocolTag != null
                    ? MewPillBadge(label: proxySummary.protocolTag!, color: palette.teal, compact: true)
                    : null,
                onTap: () => unawaited(
                  Navigator.of(context)
                      .push(MewPageRoute<void>(builder: (_) => NodeProxySettingsPage(nodeId: node.id))),
                ),
              ),
            ],
          ),

          // Security & E2EE Identity
          SettingsGroup(
            index: 1,
            title: t('端到端加密与证书校验', 'Security & TLS pinning'),
            dividerIndent: 66,
            footer: t(
              '所有控制指令与密钥同步均采用 X25519 + AES-GCM 端到端加密，并支持自签证书 SPKI 指纹固定防中间人攻击。',
              'Control streams and secret sync use X25519 + AES-GCM end-to-end encryption with optional SPKI certificate pinning.',
            ),
            children: [
              NodeNavTile(
                icon: Icons.verified_user_outlined,
                color: workSecurityTierColor(context, node.securityTier),
                title: t('安全隔离等级', 'Security isolation tier'),
                subtitle: '${workSecurityTierDescription(node.securityTier)} · Vault: ${node.vaultMode}',
                trailingBadge: MewPillBadge(
                  label: node.securityTier.wire,
                  color: workSecurityTierColor(context, node.securityTier),
                  compact: true,
                ),
                showChevron: false,
              ),
              NodeNavTile(
                key: const ValueKey('node-connection-spki-tile'),
                icon: Icons.fingerprint_rounded,
                color: palette.indigo,
                title: t('TLS SPKI 证书指纹', 'TLS SPKI fingerprint'),
                subtitle: node.shortFingerprint.isNotEmpty
                    ? node.shortFingerprint
                    : t('CA 签发证书（未固定自签指纹）', 'CA-signed certificate (no custom pin)'),
                trailing: node.spkiPin.isNotEmpty
                    ? Icon(Icons.copy_rounded, size: 18, color: scheme.onSurfaceVariant.withValues(alpha: 0.72))
                    : null,
                showChevron: false,
                onTap: node.spkiPin.isEmpty ? null : () => unawaited(copyText(context, node.spkiPin)),
              ),
              NodeNavTile(
                key: const ValueKey('node-detail-reauth-btn'),
                icon: Icons.vpn_key_outlined,
                color: palette.amber,
                title: t('重新验证访问密钥', 'Re-verify access secret'),
                subtitle: t('更换访问密钥或重新完成 TOFU 证书绑定', 'Re-bind device credentials or trust a rotated certificate'),
                onTap: () => unawaited(reauthenticateWorkNode(context, work, node)),
              ),
            ],
          ),

          // SSH Maintenance Shortcut
          SettingsGroup(
            index: 2,
            title: t('远程排障', 'Remote diagnostics'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                icon: Icons.terminal_rounded,
                color: mew.success,
                title: t('SSH 远程维护', 'SSH Remote Maintenance'),
                subtitle: deployAgent == WorkDeployAgent.codex
                    ? t(
                        '一键查看状态、诊断、日志与重启 ${deployAgent.displayName}（mewhubctl）',
                        'One-tap status, doctor, logs & restart (${deployAgent.displayName} · mewhubctl)',
                      )
                    : t(
                        '一键查看状态、诊断、日志与重启 ${deployAgent.displayName}（mewhubctl-${deployAgent.wire}）',
                        'One-tap status, doctor, logs & restart (${deployAgent.displayName} · mewhubctl-${deployAgent.wire})',
                      ),
                onTap: () => unawaited(showWorkSshMaintenanceSheet(context, node, agent: deployAgent)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
