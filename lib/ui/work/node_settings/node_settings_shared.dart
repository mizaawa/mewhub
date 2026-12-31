import 'dart:async';

import 'package:flutter/material.dart';

import '../../../ai/provider_config.dart';
import '../../../core/i18n.dart';
import '../../../core/util.dart';
import '../../../data/proxy_config.dart';
import '../../../data/settings.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/desktop_layout.dart';
import '../../widgets/motion.dart';
import '../../widgets/provider_logo.dart';
import '../work_server_deploy_page.dart';

export '../work_install_guide_card.dart'
    show maybeReadWorkState, maybeWatchWorkState, workSecurityTierColor, workSecurityTierDescription;

/// Maximum content width for the redesigned Node Settings hub and sub-pages on
/// wide desktop viewports, keeping typography and controls visually balanced.
const double kNodeSettingsMaxWidth = 780.0;

/// Harmonized semantic category tints calibrated for both MewHub's warm milk
/// light theme and espresso dark theme.
class NodeSettingsPalette {
  const NodeSettingsPalette._({
    required this.primary,
    required this.teal,
    required this.indigo,
    required this.amber,
    required this.cerulean,
    required this.violet,
    required this.emerald,
    required this.rose,
    required this.coral,
    required this.slate,
  });

  factory NodeSettingsPalette.of(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    Color pick(Color light, Color night) => dark ? night : light;
    return NodeSettingsPalette._(
      primary: theme.colorScheme.primary,
      teal: pick(const Color(0xFF2D8C7D), const Color(0xFF63BEA9)),
      indigo: pick(const Color(0xFF5369C8), const Color(0xFF8CA0F2)),
      amber: pick(const Color(0xFFC47D2C), const Color(0xFFE5A95E)),
      cerulean: pick(const Color(0xFF2D82B5), const Color(0xFF6CB8E6)),
      violet: pick(const Color(0xFF7B5AC8), const Color(0xFFA78DF0)),
      emerald: pick(const Color(0xFF3A9462), const Color(0xFF6AD096)),
      rose: pick(const Color(0xFFC45B76), const Color(0xFFE0839B)),
      coral: pick(const Color(0xFFCF6448), const Color(0xFFEB8E75)),
      slate: pick(const Color(0xFF5F6D82), const Color(0xFF99A7BD)),
    );
  }

  final Color primary;
  final Color teal;
  final Color indigo;
  final Color amber;
  final Color cerulean;
  final Color violet;
  final Color emerald;
  final Color rose;
  final Color coral;
  final Color slate;
}

/// Centered, scrollable layout container for Node Settings overview and
/// secondary pages with generous breathing room and consistent desktop width.
class NodeSettingsScrollView extends StatelessWidget {
  const NodeSettingsScrollView({
    super.key,
    required this.children,
    this.padding = const EdgeInsets.fromLTRB(0, 8, 0, 44),
  });

  final List<Widget> children;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => ListView(
    padding: padding,
    children: [for (final child in children) MewReadableColumn(maxWidth: kNodeSettingsMaxWidth, child: child)],
  );
}

/// Refined navigation row used inside [SettingsGroup] across the Node Settings
/// hub and sub-pages. Uses an explicit flex layout instead of [ListTile] so
/// leading badges, multi-line subtitles, status pills, and chevrons align
/// cleanly from 320px phones to 1440px desktops without clipping or crowding.
class NodeNavTile extends StatelessWidget {
  const NodeNavTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.color,
    this.trailingBadge,
    this.trailing,
    this.onTap,
    this.destructive = false,
    this.showChevron = true,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Color? color;
  final Widget? trailingBadge;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool destructive;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = destructive ? scheme.error : (color ?? scheme.primary);
    final titleColor = destructive ? scheme.error : scheme.onSurface;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            IconBadge(icon, color: accent, size: 36, iconSize: 19),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: titleColor,
                      height: 1.25,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2.5),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ],
              ),
            ),
            if (trailingBadge != null) ...[
              const SizedBox(width: 8),
              ConstrainedBox(constraints: const BoxConstraints(maxWidth: 132), child: trailingBadge!),
            ],
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ] else if (showChevron && onTap != null) ...[
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: (destructive ? scheme.error : scheme.onSurfaceVariant).withValues(alpha: 0.65),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Responsive dropdown row that keeps label + subtitle + dropdown aligned on
/// desktop and cleanly stacks on narrow phones (< 400px) with zero clipping.
class NodeResponsiveDropdownRow extends StatelessWidget {
  const NodeResponsiveDropdownRow({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    required this.dropdown,
  });

  final Widget? leading;
  final String title;
  final String? subtitle;
  final Widget dropdown;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final isCompact = constraints.maxWidth < 400;
      if (isCompact) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (leading != null) ...[leading!, const SizedBox(width: 14)],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Padding(
                padding: EdgeInsets.only(left: leading != null ? 50 : 0),
                child: dropdown,
              ),
            ],
          ),
        );
      }

      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 14)],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: (constraints.maxWidth * 0.44).clamp(120.0, 220.0)),
              child: dropdown,
            ),
          ],
        ),
      );
    },
  );
}

/// Standard empty scaffold shown when a node has been deleted while a sub-page
/// is still mounted.
class NodeNotFoundScaffold extends StatelessWidget {
  const NodeNotFoundScaffold({super.key, this.title});

  final String? title;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title ?? t('节点详情', 'Node details'))),
    body: EmptyState(
      icon: Icons.dns_outlined,
      title: t('找不到该工作节点', 'Work node not found'),
      subtitle: t('该节点可能已被删除，请返回节点列表查看。', 'This node may have been deleted.'),
    ),
  );
}

WorkNode? findWorkNode(WorkAppState? work, String nodeId) {
  if (work == null) return null;
  for (final n in work.nodes) {
    if (n.id == nodeId) return n;
  }
  return null;
}

bool isWorkNodeOnline(WorkNode node, WorkConnectionState state) =>
    state == WorkConnectionState.connected || state == WorkConnectionState.degradedSse || node.online;

bool isWorkNodeConnecting(WorkConnectionState state) =>
    state == WorkConnectionState.connecting ||
    state == WorkConnectionState.handshaking ||
    state == WorkConnectionState.syncing ||
    state == WorkConnectionState.reconnecting;

bool canAutoFetchNodeData(WorkConnectionState state) =>
    state == WorkConnectionState.connected || state == WorkConnectionState.degradedSse;

String nodeConnectionLabel(WorkConnectionState state, bool onlineFallback) => switch (state) {
  WorkConnectionState.connected => t('在线 (WSS)', 'Online (WSS)'),
  WorkConnectionState.degradedSse => t('在线 (SSE 降级)', 'Online (SSE)'),
  WorkConnectionState.connecting => t('连接中…', 'Connecting…'),
  WorkConnectionState.handshaking => t('握手中…', 'Handshaking…'),
  WorkConnectionState.syncing => t('同步中…', 'Syncing…'),
  WorkConnectionState.reconnecting => t('重连中…', 'Reconnecting…'),
  WorkConnectionState.error => t('连接异常', 'Error'),
  WorkConnectionState.disconnected => onlineFallback ? t('在线', 'Online') : t('离线', 'Offline'),
};

Color nodeConnectionColor(BuildContext context, WorkConnectionState state, bool onlineFallback) {
  final scheme = Theme.of(context).colorScheme;
  final mew = MewThemeColors.of(context);
  if (state == WorkConnectionState.connected || state == WorkConnectionState.degradedSse || onlineFallback) {
    return mew.success;
  }
  if (isWorkNodeConnecting(state)) return mew.warning;
  if (state == WorkConnectionState.error) return scheme.error;
  return scheme.onSurfaceVariant;
}

String nodeAgentCliVersion(WorkNode node, WorkPackStatus? packStatus) {
  final deployAgent = node.deployAgent;
  final raw = switch (deployAgent) {
    WorkDeployAgent.claude =>
      (packStatus != null && packStatus.claudeVersion.isNotEmpty)
          ? packStatus.claudeVersion
          : (packStatus != null && packStatus.agentCliVersion.isNotEmpty
                ? packStatus.agentCliVersion
                : node.activeAgentCliVersion),
    WorkDeployAgent.opencode =>
      (packStatus != null && packStatus.opencodeVersion.isNotEmpty)
          ? packStatus.opencodeVersion
          : (packStatus != null && packStatus.agentCliVersion.isNotEmpty
                ? packStatus.agentCliVersion
                : node.activeAgentCliVersion),
    WorkDeployAgent.codex =>
      (packStatus != null && packStatus.codexVersion.isNotEmpty)
          ? packStatus.codexVersion
          : (node.codexVersion.isNotEmpty ? node.codexVersion : node.activeAgentCliVersion),
  };
  return formatCleanNodeVersion(raw);
}

String formatCleanNodeVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final stripped = (trimmed.startsWith('v') || trimmed.startsWith('V')) ? trimmed.substring(1) : trimmed;
  final match = RegExp(r'^(\d+\.\d+\.\d+)\.0([+-].*)?$').firstMatch(stripped);
  final normalized = match != null ? '${match.group(1)}${match.group(2) ?? ''}' : stripped;
  if (RegExp(r'^\d+\.\d+').hasMatch(normalized)) {
    return 'v$normalized';
  }
  return trimmed;
}

String formatNodeCooldown(int remainingMs) {
  final totalSec = (remainingMs / 1000).ceil().clamp(0, 86400);
  final hours = totalSec ~/ 3600;
  final minutes = (totalSec % 3600) ~/ 60;
  final seconds = totalSec % 60;
  if (hours > 0) return '${hours}h ${minutes}m';
  if (minutes > 0) return '${minutes}m ${seconds.toString().padLeft(2, '0')}s';
  return '${seconds}s';
}

bool isCheckFailureStatus(String raw) {
  final s = raw.trim().toLowerCase();
  return s == 'error' || s == 'failed' || s.contains('error') || s.contains('fail');
}

String nodeUpdateStageLabel(WorkUpdateProgress progress) {
  final ver = formatCleanNodeVersion(progress.version);
  return switch (progress.stage) {
    'checking' => t('正在检查更新…', 'Checking for updates…'),
    'downloading' => t('服务器正在下载拓展包…', 'Server downloading WorkPack…'),
    'verifying' => t('正在校验 SHA-256 与签名…', 'Verifying SHA-256 & signature…'),
    'staged' => t('新版本已就绪，准备重启…', 'Update staged, restarting…'),
    'uploading_from_phone' => t('正在从手机分片上传拓展包…', 'Uploading WorkPack chunks from phone…'),
    'installing' || 'switching' => t('正在热切换槽位并重启…', 'Switching slot & restarting…'),
    'updated' ||
    'completed' ||
    'confirmed' => ver.isNotEmpty ? t('更新完成 $ver', 'Updated $ver') : t('更新完成', 'Update complete'),
    'rolled_back' => ver.isNotEmpty ? t('已回滚 $ver', 'Rolled back $ver') : t('已回滚', 'Rolled back'),
    'failed' || 'error' => t('更新失败', 'Update failed'),
    _ => progress.stage,
  };
}

/// Summary descriptor for a node's active client connection proxy setting.
({String label, String? protocolTag, String? detail, ProxyConfig? proxy}) describeNodeClientProxy(
  WorkNode node,
  AppSettings settings,
) {
  if (node.clientProxyId == 'direct') {
    return (
      label: t('强制直连（绕过全局代理）', 'Force direct (bypass proxy)'),
      protocolTag: t('直连', 'DIRECT'),
      detail: t('不经由应用默认代理直连节点', 'Bypass global proxy'),
      proxy: null,
    );
  }
  final selected = settings.proxies.where((p) => p.id == node.clientProxyId).firstOrNull;
  if (selected != null) {
    String proto = 'PROXY';
    String addr = selected.displayAddress;
    try {
      final ep = ProxyEndpoint.parse(selected.url);
      proto = ep.schemeLabel;
      addr = ep.node;
    } catch (_) {}
    return (label: '${selected.displayName} · $addr', protocolTag: proto, detail: addr, proxy: selected);
  }
  final globalDefault = settings.proxies.where((p) => p.id == settings.defaultProxyId).firstOrNull;
  if (globalDefault != null) {
    String proto = 'PROXY';
    try {
      proto = ProxyEndpoint.parse(globalDefault.url).schemeLabel;
    } catch (_) {}
    return (
      label: t(
        '自动（跟随全局：$proto · ${globalDefault.displayName}）',
        'Auto (global: $proto · ${globalDefault.displayName})',
      ),
      protocolTag: t('自动', 'AUTO'),
      detail: globalDefault.displayAddress,
      proxy: null,
    );
  }
  return (
    label: t('自动（遵循应用默认网络）', 'Auto (follow app network)'),
    protocolTag: t('自动', 'AUTO'),
    detail: t('遵循系统/全局代理配置', 'Follows system/app proxy'),
    proxy: null,
  );
}

/// Returns a safely masked preview of an API key (never exposing the full secret).
String maskApiKeyPreview(String raw) {
  final key = raw.trim();
  if (key.isEmpty) return '';
  if (key.length <= 8) {
    return '${key.substring(0, 2)}••••';
  }
  return '${key.substring(0, 4)}••••${key.substring(key.length - 4)}';
}

WorkVaultProviderInventory? findRemoteProviderInventory(WorkVaultSyncStatus? syncStatus, ProviderConfig provider) {
  if (syncStatus == null) return null;
  for (final inv in syncStatus.providers) {
    if (inv.id == provider.id || inv.aliasIds.contains(provider.id)) return inv;
  }
  return null;
}

({String? badge, bool highlight, bool modelsModified, bool needsSync}) computeProviderSyncDelta(
  ProviderConfig provider,
  bool isSynced,
  WorkVaultSyncStatus? syncStatus,
  WorkVaultProviderInventory? remoteInv,
) {
  if (!isSynced || syncStatus == null) {
    return (badge: null, highlight: false, modelsModified: false, needsSync: false);
  }
  final localKeys = provider.keys;
  if (remoteInv == null) {
    if (localKeys.isNotEmpty) {
      return (
        badge: t('本地密钥已更新 · 待同步', 'Local key ready · pending sync'),
        highlight: true,
        modelsModified: false,
        needsSync: true,
      );
    }
    return (
      badge: t('已勾选 · 待同步', 'Enabled · pending sync'),
      highlight: provider.models.isNotEmpty,
      modelsModified: false,
      needsSync: provider.models.isNotEmpty,
    );
  }

  final modelsModified = hasProviderModelSyncChanges(local: provider, remote: remoteInv);
  final cloudFps = remoteInv.keyFingerprints.map((e) => e.trim().toLowerCase()).where((e) => e.isNotEmpty).toSet();
  final bool hasPartialNewKeys;
  final bool keyCountDiff;
  if (cloudFps.isNotEmpty) {
    final localFps = localKeys.map(workKeyFingerprint).where((e) => e.isNotEmpty).toSet();
    hasPartialNewKeys = localFps.any((fp) => !cloudFps.contains(fp));
    keyCountDiff = localKeys.length != remoteInv.keyCount;
  } else {
    hasPartialNewKeys = localKeys.length > remoteInv.keyCount;
    keyCountDiff = localKeys.length != remoteInv.keyCount;
  }
  final keysNeedSync = hasPartialNewKeys || keyCountDiff;

  if (modelsModified && keysNeedSync) {
    return (
      badge: t('密钥与模型已修改 · 待同步', 'Keys & models modified · pending sync'),
      highlight: true,
      modelsModified: true,
      needsSync: true,
    );
  }
  if (modelsModified) {
    return (
      badge: t('模型列表已修改 · 待同步', 'Models modified · pending sync'),
      highlight: true,
      modelsModified: true,
      needsSync: true,
    );
  }
  if (hasPartialNewKeys) {
    return (
      badge: t('本地密钥已更新 · 待同步', 'Local key updated · pending sync'),
      highlight: true,
      modelsModified: false,
      needsSync: true,
    );
  }
  if (keyCountDiff) {
    return (badge: t('已同步 · 可更新密钥', 'Synced · update key'), highlight: true, modelsModified: false, needsSync: true);
  }
  return (badge: t('已同步', 'Synced'), highlight: false, modelsModified: false, needsSync: false);
}

String providerSyncBaseSubtitle(ProviderConfig provider, WorkProviderOverride? override) {
  final parts = <String>[
    provider.keys.isEmpty
        ? t('无 API Key', 'No key')
        : t('${provider.keys.length} 个 Key', '${provider.keys.length} key(s)'),
    t('${provider.models.length} 模型', '${provider.models.length} models'),
  ];
  if (override != null && (override.baseUrl.isNotEmpty || override.upstreamProxy.isNotEmpty || !override.enabled)) {
    parts.add(t('已覆写', 'Overridden'));
  }
  return parts.join(' · ');
}

Future<void> renameWorkNode(BuildContext context, WorkAppState work, WorkNode node) async {
  final next = await promptText(
    context,
    t('重命名节点', 'Rename node'),
    initial: node.name,
    hint: t('例如：东京生产机', 'e.g. Tokyo VPS'),
  );
  if (next == null || next.trim().isEmpty || !context.mounted) return;
  await work.saveNode(node.copyWith(name: next.trim()));
  if (context.mounted) toast(context, t('已更新节点名称', 'Node renamed'));
}

Future<void> measureNodeLatencyAndRefresh(BuildContext context, WorkAppState work, WorkNode node) async {
  final sw = Stopwatch()..start();
  try {
    await work.connectNode(node.id);
    final caps = await work.refreshNodeCapabilities(node.id);
    if (caps != null) {
      sw.stop();
      final refreshed = findWorkNode(work, node.id) ?? node;
      await work.saveNode(
        refreshed.copyWith(online: true, latencyMs: sw.elapsedMilliseconds, lastSeenAt: DateTime.now()),
      );
      if (context.mounted) {
        toast(context, t('节点响应正常 · ${sw.elapsedMilliseconds}ms', 'Node reachable · ${sw.elapsedMilliseconds}ms'));
      }
      return;
    }
    final transport = work.transportForNode(node.id);
    if (transport != null) {
      final fallbackCaps = await transport.fetchCapabilities();
      sw.stop();
      await work.saveNode(
        node.copyWith(
          online: true,
          latencyMs: sw.elapsedMilliseconds,
          packVersion: fallbackCaps.packVersion.isNotEmpty ? fallbackCaps.packVersion : node.packVersion,
          codexVersion: fallbackCaps.codexVersion.isNotEmpty ? fallbackCaps.codexVersion : node.codexVersion,
          agentKind: fallbackCaps.agentKind.isNotEmpty ? fallbackCaps.agentKind : node.agentKind,
          claudeVersion: fallbackCaps.claudeVersion.isNotEmpty ? fallbackCaps.claudeVersion : node.claudeVersion,
          opencodeVersion: fallbackCaps.opencodeVersion.isNotEmpty
              ? fallbackCaps.opencodeVersion
              : node.opencodeVersion,
          agentCliVersion: fallbackCaps.effectiveAgentCliVersion.isNotEmpty
              ? fallbackCaps.effectiveAgentCliVersion
              : node.agentCliVersion,
          securityTier: fallbackCaps.securityTier,
          vaultMode: fallbackCaps.vaultMode,
          availablePackVersion: fallbackCaps.availablePackVersion,
          lastSeenAt: DateTime.now(),
        ),
      );
      if (context.mounted) {
        toast(context, t('节点响应正常 · ${sw.elapsedMilliseconds}ms', 'Node reachable · ${sw.elapsedMilliseconds}ms'));
      }
    } else if (context.mounted) {
      toast(context, t('节点尚未绑定凭据，请重新验证密钥', 'Node missing credentials — re-verify secret'), error: true);
    }
  } catch (e) {
    if (context.mounted) toast(context, t('测速失败：$e', 'Probe failed: $e'), error: true);
  }
}

Future<void> reauthenticateWorkNode(BuildContext context, WorkAppState work, WorkNode node) async {
  final pairCmd = node.deployAgent == WorkDeployAgent.codex
      ? 'mewhubctl pair'
      : 'mewhubctl --agent ${node.deployAgent.wire} pair';
  final secret = await promptText(
    context,
    t('重新验证访问密钥', 'Re-verify access secret'),
    hint: 'mew_live_...',
    ok: t('重新绑定', 'Re-bind'),
  );
  if (secret == null || secret.trim().isEmpty || !context.mounted) return;
  toast(context, t('正在验证密钥…', 'Verifying secret…'));
  try {
    final result = await work.probeAndAddNode(
      address: node.address,
      accessSecret: secret.trim(),
      port: node.port,
      useTls: node.useTls,
      expectedSpkiPin: node.spkiPin.isEmpty ? null : node.spkiPin,
      name: node.name,
      clientProxyId: node.clientProxyId,
    );
    if (!context.mounted) return;
    if (result.requiresTofuConfirmation) {
      final accepted = await confirm(
        context,
        t('服务器证书已变化', 'Server certificate changed'),
        message: t(
          '检测到新证书短指纹：${result.shortFingerprint}\n\n请务必在服务器终端运行 $pairCmd 核对一致后再信任。',
          'Observed new certificate fingerprint: ${result.shortFingerprint}\n\nVerify with "$pairCmd" on the server before trusting.',
        ),
        ok: t('信任新证书并绑定', 'Trust & re-bind'),
      );
      if (!accepted || !context.mounted) return;
      await work.probeAndAddNode(
        address: node.address,
        accessSecret: secret.trim(),
        port: node.port,
        useTls: node.useTls,
        expectedSpkiPin: result.observedSpkiPin,
        name: node.name,
        clientProxyId: node.clientProxyId,
      );
    }
    if (context.mounted) toast(context, t('密钥验证成功，设备绑定已更新', 'Secret verified & device re-bound'));
  } catch (e) {
    if (context.mounted) toast(context, t('验证失败：$e', 'Verification failed: $e'), error: true);
  }
}

Future<String?> syncNodeNowWithFeedback(BuildContext context, WorkAppState work, WorkNode node) async {
  try {
    final result = await work.syncNodeNow(node.id, fullSnapshot: true);
    try {
      await work.fetchSyncStatus(node.id);
    } catch (_) {}
    if (!context.mounted) return null;
    final skippedProxies = result.localOnlyProxies.length;
    final mergeDetails = formatWorkSyncMergeSummary(
      result.mergeReport,
      localDuplicatesRemoved: result.localDuplicateKeysRemoved,
    );
    final summaryParts = <String>[
      t(
        '同步成功 · rev #${result.revision} · 推送 ${result.pushedEntityCount} 项'
            '${skippedProxies > 0 ? '（自动跳过 $skippedProxies 个本机代理）' : ''}',
        'Synced · rev #${result.revision} · ${result.pushedEntityCount} items'
            '${skippedProxies > 0 ? ' ($skippedProxies local proxies skipped)' : ''}',
      ),
      if (mergeDetails.isNotEmpty) mergeDetails,
    ];
    final summary = summaryParts.join('\n');
    toast(context, summary);
    if (result.conflicts.isNotEmpty && context.mounted) {
      await showNodeConflictResolutionSheet(context, work, node, result.conflicts);
    }
    return summary;
  } catch (e) {
    if (context.mounted) toast(context, t('同步失败：$e', 'Sync failed: $e'), error: true);
    return null;
  }
}

Future<void> editAndSyncProviderApiKey({
  required BuildContext context,
  required WorkAppState work,
  required SettingsStore store,
  required WorkNode node,
  required ProviderConfig provider,
  required WorkVaultProviderInventory? remoteInventory,
  Future<void> Function()? onSyncNow,
}) async {
  final result = await showDialog<({String apiKey, bool syncNow})>(
    context: context,
    builder: (_) => ProviderApiKeyDialog(provider: provider, remoteInventory: remoteInventory, work: work, node: node),
  );
  if (result == null || !context.mounted) return;
  final nextApiKey = result.apiKey.trim();
  store.update((s) {
    final nextProviders = [
      for (final p in s.providers)
        if (p.id == provider.id) p.copyWith(apiKey: nextApiKey) else p,
    ];
    final map = Map<String, List<String>>.from(s.work.syncedProvidersByNode);
    final current = List<String>.from(map[node.id] ?? const <String>[]);
    if (!current.contains(provider.id)) current.add(provider.id);
    map[node.id] = current;
    return s.copyWith(
      providers: nextProviders,
      work: s.work.copyWith(syncedProvidersByNode: map),
    );
  });
  if (result.syncNow) {
    if (onSyncNow != null) {
      await onSyncNow();
    } else {
      await syncNodeNowWithFeedback(context, work, node);
    }
  } else if (context.mounted) {
    toast(context, t('已更新本地密钥并开启此节点同步', 'API key saved & sync enabled'));
  }
}

Future<void> editProviderNodeOverride(
  BuildContext context,
  WorkAppState work,
  WorkNode node,
  ProviderConfig provider,
) async {
  final existing = node.providerOverrides[provider.id] ?? const WorkProviderOverride();
  final updated = await showDialog<WorkProviderOverride>(
    context: context,
    builder: (_) => ProviderOverrideDialog(provider: provider, existing: existing),
  );
  if (updated == null || !context.mounted) return;
  final overrides = Map<String, WorkProviderOverride>.from(node.providerOverrides);
  if (updated.baseUrl.isEmpty && updated.upstreamProxy.isEmpty && updated.enabled) {
    overrides.remove(provider.id);
  } else {
    overrides[provider.id] = updated;
  }
  await work.saveNode(node.copyWith(providerOverrides: overrides));
  if (context.mounted) toast(context, t('已保存节点供应商覆写', 'Saved provider override'));
}

void openNodeDeployCenter(BuildContext context, WorkNode node, {WorkDeployAgent? targetAgent}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final initialAgent = targetAgent ?? WorkDeployAgent.values.firstWhere((a) => a != node.deployAgent);
  Navigator.of(context).pushNamed(
    '/work/deploy',
    arguments: WorkServerDeployArgs(initialAgent: initialAgent, prefillHost: node.address),
  );
}

Future<void> showNodeConflictResolutionSheet(
  BuildContext context,
  WorkAppState work,
  WorkNode node,
  List<WorkSyncConflict> initialConflicts,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) {
        final currentConflicts = work.conflictsFor(node.id).isNotEmpty ? work.conflictsFor(node.id) : initialConflicts;
        final scheme = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    IconBadge(Icons.sync_problem_rounded, color: MewThemeColors.of(ctx).warning),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        t('多设备密钥冲突处理', 'Resolve secret conflicts'),
                        style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (currentConflicts.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Center(child: Text(t('所有冲突已解决', 'All conflicts resolved'))),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: currentConflicts.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (ctx, index) {
                        final c = currentConflicts[index];
                        Future<void> resolve(String resolution) async {
                          try {
                            await work.resolveSyncConflict(node.id, c.entityId, resolution);
                            if (!ctx.mounted) return;
                            setSheetState(() {});
                            toast(ctx, t('已处理冲突：${c.entityId}', 'Resolved: ${c.entityId}'));
                            if (work.conflictsFor(node.id).isEmpty) {
                              Navigator.of(ctx).pop();
                            }
                          } catch (e) {
                            if (ctx.mounted) toast(ctx, t('处理失败：$e', 'Failed: $e'), error: true);
                          }
                        }

                        final hasOverlap = c.sharedKeyCount > 0 || c.newKeyCount > 0;
                        return MewCard(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${c.entityId} (${c.kind})',
                                style: Theme.of(ctx).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                t(
                                  '服务器现有：${c.existingMask}（设备 ${c.existingDevice}）',
                                  'Existing: ${c.existingMask} (device ${c.existingDevice})',
                                ),
                                style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                t(
                                  '新推送版本：${c.incomingMask}（设备 ${c.incomingDevice}）',
                                  'Incoming: ${c.incomingMask} (device ${c.incomingDevice})',
                                ),
                                style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              if (hasOverlap) ...[
                                const SizedBox(height: 6),
                                MewPillBadge(
                                  label: t(
                                    '重叠 ${c.sharedKeyCount} 个 · 新增 ${c.newKeyCount} 个',
                                    'Shared ${c.sharedKeyCount} · New ${c.newKeyCount}',
                                  ),
                                  icon: Icons.merge_type_rounded,
                                  color: scheme.primary,
                                  compact: true,
                                ),
                              ],
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  FilledButton.icon(
                                    key: ValueKey('detail-merge-${c.entityId}'),
                                    onPressed: () => resolve('merge'),
                                    icon: const Icon(Icons.merge_type_rounded, size: 17),
                                    label: Text(t('合并去重', 'Merge & dedup')),
                                  ),
                                  OutlinedButton(
                                    key: ValueKey('conflict-keep-existing-${c.entityId}'),
                                    onPressed: () => resolve('keep_existing'),
                                    child: Text(t('保留现有', 'Keep existing')),
                                  ),
                                  FilledButton.tonal(
                                    key: ValueKey('conflict-keep-incoming-${c.entityId}'),
                                    onPressed: () => resolve('keep_incoming'),
                                    child: Text(t('采用新推送', 'Use incoming')),
                                  ),
                                  TextButton(
                                    key: ValueKey('conflict-delete-${c.entityId}'),
                                    onPressed: () => resolve('delete'),
                                    style: TextButton.styleFrom(foregroundColor: scheme.error),
                                    child: Text(t('删除该密钥', 'Delete')),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

Future<bool> showRemoteWipeDialogAndExecute(
  BuildContext context,
  WorkAppState work,
  WorkNode node, {
  VoidCallback? onConfirmed,
}) async {
  var scope = 'secrets_only';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final scheme = Theme.of(ctx).colorScheme;
        return AlertDialog(
          key: const ValueKey('node-wipe-dialog'),
          icon: Icon(Icons.warning_amber_rounded, color: scheme.error, size: 32),
          title: Text(t('清空远端密钥与数据（Remote Wipe）', 'Remote Wipe')),
          content: SingleChildScrollView(
            child: RadioGroup<String>(
              groupValue: scope,
              onChanged: (v) {
                if (v != null) setDialogState(() => scope = v);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t(
                      '此操作将向「${node.name}」发送加密擦除指令，立即清除远端内存与磁盘上的加密密钥库，且不可撤销。',
                      'Sends an authenticated wipe command to "${node.name}", purging its encrypted vault immediately. This cannot be undone.',
                    ),
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(height: 1.45),
                  ),
                  const SizedBox(height: 12),
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: 'secrets_only',
                    title: Text(t('仅清空远端密钥库', 'Wipe secrets only')),
                    subtitle: Text(t('保留历史会话与工作区代码，清除所有 API Key', 'Purges all synced keys; keeps sessions')),
                  ),
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: 'all_work_data',
                    title: Text(t('清空密钥与全部远端工作数据', 'Wipe secrets & all work data')),
                    subtitle: Text(t('额外清除远端会话事件日志与缓存数据', 'Also purges daemon session ledgers & caches')),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('取消', 'Cancel'))),
            FilledButton(
              key: const ValueKey('node-wipe-confirm-btn'),
              style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t('确认立即擦除', 'Wipe now')),
            ),
          ],
        );
      },
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  onConfirmed?.call();
  try {
    final receipt = await work.remoteWipeNode(node.id, scope: scope);
    if (!context.mounted) return true;
    final cleared = asInt(receipt['entities_cleared']);
    toast(context, t('远端擦除已完成（已清除 $cleared 项凭据）', 'Remote wipe complete ($cleared entities cleared)'));
    return true;
  } catch (e) {
    if (context.mounted) toast(context, t('远端擦除失败：$e', 'Remote wipe failed: $e'), error: true);
    return false;
  }
}

Future<bool> confirmAndDeleteWorkNode(BuildContext context, WorkAppState work, WorkNode node) async {
  final ok = await confirm(
    context,
    t('删除节点「${node.name}」？', 'Delete node "${node.name}"?'),
    message: t(
      '将移除本地节点记录、已保存的设备凭据及该节点的本地缓存会话。',
      'Removes local node configuration, stored device secrets, and cached sessions for this node.',
    ),
    ok: t('删除节点', 'Delete node'),
    destructive: true,
  );
  if (!ok || !context.mounted) return false;
  await work.removeNode(node.id);
  if (context.mounted) {
    toast(context, t('已删除节点「${node.name}」', 'Deleted "${node.name}"'));
  }
  return true;
}

/// Formats a concise bilingual summary for a multi-device vault merge report.
String formatWorkSyncMergeSummary(WorkSyncMergeReport? report, {int localDuplicatesRemoved = 0}) {
  final parts = <String>[];
  if (report != null && report.hasData) {
    parts.add(
      t(
        '新增 ${report.keysAdded} 个密钥 · 去重 ${report.keysDeduplicated} 个重复密钥 · '
            '保留其他设备 ${report.providersPreservedOtherDevices} 项 · 共 ${report.keysTotal} 个唯一密钥',
        'Added ${report.keysAdded} key(s) · Deduped ${report.keysDeduplicated} · '
            'Preserved ${report.providersPreservedOtherDevices} other-device item(s) · '
            'Total ${report.keysTotal} unique key(s)',
      ),
    );
  }
  if (localDuplicatesRemoved > 0) {
    parts.add(t('本地已自动去重 $localDuplicatesRemoved 个重复密钥', 'Removed $localDuplicatesRemoved duplicate local key(s)'));
  }
  return parts.join(' · ');
}

/// Displays cloud multi-device key pool counts, local-vs-cloud fingerprint
/// overlap, and per-provider masked key chips with contributor counts.
class WorkSyncDedupCard extends StatelessWidget {
  const WorkSyncDedupCard({
    super.key,
    required this.node,
    this.status,
    this.overlap,
    this.loading = false,
    this.showNodeTitle = false,
    this.onRefresh,
  });

  final WorkNode node;
  final WorkVaultSyncStatus? status;
  final WorkCloudKeyOverlapSummary? overlap;
  final bool loading;
  final bool showNodeTitle;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final currentStatus = status;
    final currentOverlap = overlap;

    return MewCard(
      padding: const EdgeInsets.all(16),
      borderRadius: MewRadius.rLg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              IconBadge(Icons.layers_outlined, color: scheme.primary, size: 34, iconSize: 18),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      showNodeTitle
                          ? '${node.name} · ${t('云端多端密钥池与去重状态', 'Cloud key pool & dedup')}'
                          : t('云端多端密钥池与去重状态', 'Cloud key pool & dedup status'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      currentStatus != null
                          ? t(
                              '云端 ${currentStatus.totalKeyCount} 个唯一密钥 · ${currentStatus.deviceCount} 台设备 · rev #${currentStatus.revision}',
                              '${currentStatus.totalKeyCount} unique key(s) · ${currentStatus.deviceCount} device(s) · rev #${currentStatus.revision}',
                            )
                          : t('连接节点后自动拉取指纹库存，或点击刷新', 'Connect or tap refresh to load key fingerprints'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ),
              ),
              if (onRefresh != null) ...[
                const SizedBox(width: 6),
                IconButton(
                  key: ValueKey('work-sync-dedup-refresh-${node.id}'),
                  tooltip: t('刷新云端密钥库存', 'Refresh cloud key inventory'),
                  visualDensity: VisualDensity.compact,
                  onPressed: loading ? null : onRefresh,
                  icon: loading
                      ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh_rounded, size: 19),
                ),
              ],
            ],
          ),
          if (currentOverlap != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                MewPillBadge(
                  label: t(
                    '重复去重 ${currentOverlap.duplicateOnCloudKeys}',
                    'Dedup ${currentOverlap.duplicateOnCloudKeys}',
                  ),
                  color: currentOverlap.duplicateOnCloudKeys > 0 ? mew.warning : scheme.onSurfaceVariant,
                  compact: true,
                ),
                MewPillBadge(
                  label: t('待新增 ${currentOverlap.newKeysToAdd}', 'New ${currentOverlap.newKeysToAdd}'),
                  color: currentOverlap.newKeysToAdd > 0 ? mew.success : scheme.onSurfaceVariant,
                  compact: true,
                ),
                MewPillBadge(
                  label: t(
                    '其他设备保留 ${currentOverlap.otherDeviceOnlyKeys}',
                    'Others ${currentOverlap.otherDeviceOnlyKeys}',
                  ),
                  color: scheme.secondary,
                  compact: true,
                ),
                MewPillBadge(
                  label: t('合并共 ${currentOverlap.projectedTotalKeys}', 'Total ${currentOverlap.projectedTotalKeys}'),
                  color: scheme.primary,
                  compact: true,
                ),
                if (currentOverlap.localDuplicateKeys > 0)
                  MewPillBadge(
                    label: t(
                      '本地去重 ${currentOverlap.localDuplicateKeys}',
                      'Local dup ${currentOverlap.localDuplicateKeys}',
                    ),
                    color: mew.warning,
                    compact: true,
                  ),
              ],
            ),
          ],
          if (currentStatus != null && currentStatus.providers.isNotEmpty) ...[
            const SizedBox(height: 12),
            Divider(height: 1, thickness: 0.6, color: mew.subtleBorder),
            const SizedBox(height: 10),
            for (var i = 0; i < currentStatus.providers.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              _VaultProviderInventoryRow(provider: currentStatus.providers[i]),
            ],
          ],
        ],
      ),
    );
  }
}

class _VaultProviderInventoryRow extends StatelessWidget {
  const _VaultProviderInventoryRow({required this.provider});

  final WorkVaultProviderInventory provider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final title = provider.name.trim().isNotEmpty ? provider.name.trim() : provider.id;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (provider.aliasIds.isNotEmpty) ...[
              const SizedBox(width: 6),
              MewPillBadge(
                label: t('+${provider.aliasIds.length} 别名', '+${provider.aliasIds.length} alias'),
                color: scheme.secondary,
                compact: true,
              ),
            ],
            if (provider.sourceDevices.isNotEmpty) ...[
              const SizedBox(width: 6),
              MewPillBadge(
                label: t('${provider.sourceDevices.length} 台设备', '${provider.sourceDevices.length} dev'),
                color: scheme.primary,
                compact: true,
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 5,
          children: [
            if (provider.maskedKeys.isNotEmpty)
              for (final mask in provider.maskedKeys)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                    borderRadius: MewRadius.rPill,
                  ),
                  child: Text(
                    mask,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 10.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
            else
              Text(
                t('${provider.keyCount} 个唯一密钥', '${provider.keyCount} unique key(s)'),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
      ],
    );
  }
}

/// Dialog for updating a provider's local API key(s), checking cloud key masks
/// & model sync status, and immediately syncing to the target cloud node.
class ProviderApiKeyDialog extends StatefulWidget {
  const ProviderApiKeyDialog({super.key, required this.provider, this.remoteInventory, this.work, this.node});

  final ProviderConfig provider;
  final WorkVaultProviderInventory? remoteInventory;
  final WorkAppState? work;
  final WorkNode? node;

  @override
  State<ProviderApiKeyDialog> createState() => _ProviderApiKeyDialogState();
}

class _ProviderApiKeyDialogState extends State<ProviderApiKeyDialog> {
  late final TextEditingController _keyCtrl = TextEditingController(text: widget.provider.apiKey);
  late bool _multiLine = widget.provider.keys.length > 1 || widget.provider.apiKey.contains('\n');
  late WorkVaultProviderInventory? _liveRemote = widget.remoteInventory;
  bool _obscure = true;
  bool _syncImmediately = true;
  bool _syncingModels = false;
  bool _modelsSyncedOk = false;
  String? _modelsSyncError;

  @override
  void dispose() {
    _keyCtrl.dispose();
    super.dispose();
  }

  WorkVaultProviderInventory? _findRemote(WorkVaultSyncStatus? status) {
    if (status == null) return null;
    for (final inv in status.providers) {
      if (inv.id == widget.provider.id || inv.aliasIds.contains(widget.provider.id)) return inv;
    }
    return null;
  }

  Future<void> _syncModelsAndConfig() async {
    final work = widget.work;
    final node = widget.node;
    if (work == null || node == null || _syncingModels) return;
    setState(() {
      _syncingModels = true;
      _modelsSyncedOk = false;
      _modelsSyncError = null;
    });
    try {
      await work.syncNodeNow(node.id, fullSnapshot: true);
      try {
        await work.fetchSyncStatus(node.id);
      } catch (_) {}
      if (!mounted) return;
      final refreshed = _findRemote(work.syncStatusFor(node.id));
      setState(() {
        _liveRemote = refreshed ?? _liveRemote;
        _modelsSyncedOk = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _modelsSyncError = '$e');
    } finally {
      if (mounted) {
        setState(() => _syncingModels = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final remote = _liveRemote;
    final hasCloudInfo = remote != null && (remote.maskedKeys.isNotEmpty || remote.keyCount > 0);
    final localModelCount = widget.provider.models.where((m) => m.modelId.trim().isNotEmpty).length;
    final remoteModelCount = remote == null
        ? 0
        : (remote.modelEntries.isNotEmpty
              ? remote.modelEntries.length
              : (remote.models.isNotEmpty ? remote.models.length : remote.modelCount));
    final modelsModified = hasProviderModelSyncChanges(local: widget.provider, remote: remote);
    final canSyncModels = widget.work != null && widget.node != null;

    return AlertDialog(
      key: ValueKey('node-update-key-dialog-${widget.provider.id}'),
      title: Row(
        children: [
          ProviderLogo(provider: widget.provider, size: 32),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.provider.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  t('更新 API 密钥', 'Update API key'),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (hasCloudInfo) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: mew.cardSurface,
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: mew.cardBorder, width: 0.8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('云端当前已存密钥', 'Current cloud key(s)'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 5),
                    if (remote.maskedKeys.isNotEmpty)
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final mask in remote.maskedKeys)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh.withValues(alpha: 0.72),
                                borderRadius: MewRadius.rPill,
                              ),
                              child: Text(
                                mask,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontFamily: 'monospace',
                                  fontSize: 10.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      )
                    else
                      Text(
                        t('${remote.keyCount} 个唯一密钥', '${remote.keyCount} unique key(s)'),
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (remote != null || localModelCount > 0) ...[
              MewAnimatedSurface(
                key: ValueKey('node-update-key-models-status-${widget.provider.id}'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                color: modelsModified
                    ? mew.warning.withValues(alpha: dark ? 0.16 : 0.10)
                    : (_modelsSyncedOk ? mew.success.withValues(alpha: dark ? 0.16 : 0.10) : mew.cardSurface),
                borderColor: modelsModified
                    ? mew.warning.withValues(alpha: 0.50)
                    : (_modelsSyncedOk ? mew.success.withValues(alpha: 0.45) : mew.cardBorder),
                borderWidth: 0.85,
                borderRadius: MewRadius.rSm,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          modelsModified
                              ? Icons.edit_note_rounded
                              : (_modelsSyncedOk ? Icons.check_circle_rounded : Icons.view_list_rounded),
                          size: 16,
                          color: modelsModified
                              ? mew.warning
                              : (_modelsSyncedOk ? mew.success : scheme.onSurfaceVariant),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            t(
                              '本地 $localModelCount 个模型 / 云端 $remoteModelCount 个模型',
                              'Local $localModelCount model(s) / Cloud $remoteModelCount model(s)',
                            ),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ),
                    MewAnimatedSwitcher(
                      duration: MewMotion.fast,
                      alignment: Alignment.centerLeft,
                      child: modelsModified
                          ? Padding(
                              key: const ValueKey('models-status-modified'),
                              padding: const EdgeInsets.only(top: 5),
                              child: Text(
                                t(
                                  '模型或思考强度已修改，点击下方按钮立即同步至云端。',
                                  'Models or thinking levels modified. Tap below to sync to cloud.',
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: dark ? const Color(0xFFF3C382) : mew.warning,
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                              ),
                            )
                          : (_modelsSyncedOk
                                ? Padding(
                                    key: const ValueKey('models-status-synced-ok'),
                                    padding: const EdgeInsets.only(top: 5),
                                    child: Text(
                                      t('已同步最新模型与配置至云端', 'Latest models & config synced to cloud'),
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        color: mew.success,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  )
                                : const SizedBox.shrink(key: ValueKey('models-status-idle'))),
                    ),
                    if (_modelsSyncError != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        t('同步失败：$_modelsSyncError', 'Sync failed: $_modelsSyncError'),
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.error, fontSize: 10.8),
                      ),
                    ],
                    if (canSyncModels) ...[
                      const SizedBox(height: 8),
                      Semantics(
                        button: true,
                        enabled: !_syncingModels,
                        child: MewPressScale(
                          enabled: !_syncingModels,
                          scale: 0.97,
                          onTap: () => unawaited(_syncModelsAndConfig()),
                          child: Container(
                            key: const ValueKey('node-update-key-sync-models-btn'),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: modelsModified
                                  ? (_syncingModels
                                        ? const Color(0xFFB35F2C).withValues(alpha: 0.65)
                                        : const Color(0xFFB35F2C))
                                  : scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
                              borderRadius: MewRadius.rPill,
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                if (_syncingModels)
                                  SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.8,
                                      color: modelsModified ? Colors.white : scheme.primary,
                                    ),
                                  )
                                else
                                  Icon(
                                    Icons.cloud_upload_rounded,
                                    size: 15,
                                    color: modelsModified ? Colors.white : scheme.primary,
                                  ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    _syncingModels
                                        ? t('正在同步…', 'Syncing…')
                                        : t('一键同步模型与配置至云端', 'Sync models & config to cloud'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium?.copyWith(
                                      fontSize: 11.8,
                                      fontWeight: FontWeight.w700,
                                      color: modelsModified ? Colors.white : scheme.primary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: [
                Expanded(
                  child: Text(
                    t('新 API 密钥', 'API key'),
                    style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(_multiLine ? Icons.short_text_rounded : Icons.notes_rounded, size: 15),
                  label: Text(
                    _multiLine ? t('单密钥输入', 'Single line') : t('多密钥池', 'Key pool'),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                  ),
                  onPressed: () => setState(() => _multiLine = !_multiLine),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              key: const ValueKey('node-update-key-field'),
              controller: _keyCtrl,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: !_multiLine && _obscure,
              minLines: _multiLine ? 3 : 1,
              maxLines: _multiLine ? 6 : 1,
              style: theme.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace', fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: mew.cardSurface,
                hintText: _multiLine ? t('每行或逗号分隔一个 API Key', 'One API key per line or comma-separated') : 'sk-...',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: mew.cardBorder, width: 0.85),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: mew.cardBorder, width: 0.85),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: scheme.primary, width: 1.3),
                ),
                suffixIcon: _multiLine
                    ? null
                    : IconButton(
                        tooltip: _obscure ? t('显示密钥', 'Show key') : t('隐藏密钥', 'Hide key'),
                        icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 19),
                        onPressed: () => setState(() => _obscure = !_obscure),
                      ),
              ),
            ),
            if (_multiLine) ...[
              const SizedBox(height: 4),
              Text(
                t(
                  '支持换行或逗号分隔多个密钥，同步时会自动去重。',
                  'Separate multiple keys by newline or comma; duplicates are removed automatically.',
                ),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('node-update-key-sync-toggle'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                t('保存后立即加密更新到此云电脑', 'Encrypt & sync to this cloud server after saving'),
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
              ),
              value: _syncImmediately,
              onChanged: (v) => setState(() => _syncImmediately = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(t('取消', 'Cancel'))),
        FilledButton(
          key: const ValueKey('node-update-key-save-btn'),
          onPressed: () => Navigator.pop(context, (apiKey: _keyCtrl.text, syncNow: _syncImmediately)),
          child: Text(_syncImmediately ? t('保存并加密同步', 'Save & sync') : t('仅保存密钥', 'Save key')),
        ),
      ],
    );
  }
}

/// Dialog for per-node upstream Base URL and proxy overrides for a provider.
class ProviderOverrideDialog extends StatefulWidget {
  const ProviderOverrideDialog({super.key, required this.provider, required this.existing});

  final ProviderConfig provider;
  final WorkProviderOverride existing;

  @override
  State<ProviderOverrideDialog> createState() => _ProviderOverrideDialogState();
}

class _ProviderOverrideDialogState extends State<ProviderOverrideDialog> {
  late final TextEditingController _urlCtrl = TextEditingController(text: widget.existing.baseUrl);
  late final TextEditingController _proxyCtrl = TextEditingController(text: widget.existing.upstreamProxy);
  late bool _enabled = widget.existing.enabled;

  @override
  void dispose() {
    _urlCtrl.dispose();
    _proxyCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('节点专属覆写 · ${widget.provider.name}', 'Node override · ${widget.provider.name}')),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t(
              '适配手机与服务器不同网络拓扑：可为此服务器单独指定上游 Base URL 或代理地址（留空则沿用本地配置）。',
              'Override the upstream Base URL or proxy used by this server (leave empty to inherit local settings).',
            ),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('override-base-url-field'),
            controller: _urlCtrl,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: t('覆写 Base URL（可选）', 'Override Base URL (optional)'),
              hintText: widget.provider.trimmedBaseUrl,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('override-proxy-field'),
            controller: _proxyCtrl,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: t('服务器上游代理（可选）', 'Server upstream proxy (optional)'),
              hintText: 'http://proxy.internal:7890 / socks5://127.0.0.1:1080',
            ),
          ),
          const SizedBox(height: 6),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('在此节点启用此供应商', 'Enabled on this node')),
            value: _enabled,
            onChanged: (v) => setState(() => _enabled = v),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(t('取消', 'Cancel'))),
      FilledButton(
        key: const ValueKey('override-save-btn'),
        onPressed: () => Navigator.pop(
          context,
          WorkProviderOverride(baseUrl: _urlCtrl.text.trim(), upstreamProxy: _proxyCtrl.text.trim(), enabled: _enabled),
        ),
        child: Text(t('保存覆写', 'Save override')),
      ),
    ],
  );
}
