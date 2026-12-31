import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/provider_config.dart';
import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/release_update.dart';
import '../../core/util.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import '../widgets/provider_logo.dart';
import 'work_cloud_git_sheet.dart';
import 'work_composer.dart';
import 'work_install_guide_card.dart';
import 'work_node_metrics_card.dart';
import 'work_server_deploy_page.dart';
import 'work_ssh_deploy_sheet.dart';

/// Detailed configuration, E2EE sync controls, WorkPack live/offline updates,
/// defaults, webhook override, and remote wipe for a single [WorkNode].
class WorkNodeDetailPage extends StatefulWidget {
  const WorkNodeDetailPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<WorkNodeDetailPage> createState() => _WorkNodeDetailPageState();
}

class _WorkNodeDetailPageState extends State<WorkNodeDetailPage> {
  final TextEditingController _workspaceCtrl = TextEditingController();
  final TextEditingController _webhookUrlCtrl = TextEditingController();
  final TextEditingController _webhookTokenCtrl = TextEditingController();
  final TextEditingController _webhookChatIdCtrl = TextEditingController();
  final TextEditingController _policyMirrorCtrl = TextEditingController();

  bool _hydrated = false;
  bool _obscureWebhookToken = true;
  bool _testingLatency = false;
  bool _syncing = false;
  bool _checkingUpdate = false;
  bool _upgrading = false;
  bool _uploadingPack = false;
  bool _rollingBack = false;
  bool _testingWebhook = false;
  bool _wiping = false;
  bool _syncStatusLoading = false;
  bool _syncStatusAutoFetchedForConn = false;
  String? _lastSyncSummary;

  WorkUpdatePolicy _updatePolicy = const WorkUpdatePolicy();
  bool _policyLoading = false;
  bool _policySaving = false;
  bool _policyUnsupported = false;
  WorkNodeGitConfig? _nodeGitConfig;
  bool _gitConfigLoading = false;
  bool _gitConfigUnsupported = false;
  bool _gitConfigAutoFetchedForConn = false;
  bool _savingSandboxNetwork = false;
  bool _lastMirrorDirty = false;
  Timer? _cooldownTimer;

  @override
  void initState() {
    super.initState();
    _policyMirrorCtrl.addListener(_onPolicyMirrorChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadUpdatePolicy());
    });
  }

  void _onPolicyMirrorChanged() {
    final dirty = _policyMirrorCtrl.text.trim() != _updatePolicy.mirrorPrefix.trim();
    if (dirty != _lastMirrorDirty && mounted) {
      setState(() => _lastMirrorDirty = dirty);
    }
  }

  void _syncMirrorController(String value) {
    _lastMirrorDirty = false;
    if (_policyMirrorCtrl.text != value) {
      _policyMirrorCtrl.removeListener(_onPolicyMirrorChanged);
      _policyMirrorCtrl.text = value;
      _policyMirrorCtrl.addListener(_onPolicyMirrorChanged);
    }
  }

  bool _canAutoFetchSyncStatus(WorkConnectionState state) =>
      state == WorkConnectionState.connected || state == WorkConnectionState.degradedSse;

  void _maybeAutoFetchSyncStatus(WorkAppState work, WorkNode node, WorkConnectionState state) {
    final online = _canAutoFetchSyncStatus(state);
    if (!online) {
      _syncStatusAutoFetchedForConn = false;
      _gitConfigAutoFetchedForConn = false;
      return;
    }
    if (!_syncStatusAutoFetchedForConn) {
      _syncStatusAutoFetchedForConn = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_refreshSyncStatus(work, node.id));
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

  Future<void> _refreshSyncStatus(WorkAppState work, String nodeId) async {
    if (_syncStatusLoading) return;
    setState(() => _syncStatusLoading = true);
    try {
      await work.fetchSyncStatus(nodeId);
    } finally {
      if (mounted) setState(() => _syncStatusLoading = false);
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

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _policyMirrorCtrl.removeListener(_onPolicyMirrorChanged);
    _workspaceCtrl.dispose();
    _webhookUrlCtrl.dispose();
    _webhookTokenCtrl.dispose();
    _webhookChatIdCtrl.dispose();
    _policyMirrorCtrl.dispose();
    super.dispose();
  }

  void _ensureCooldownTicker(int rateLimitedUntilMs) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (rateLimitedUntilMs > now) {
      _cooldownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) {
          _cooldownTimer?.cancel();
          _cooldownTimer = null;
          return;
        }
        final status = maybeReadWorkState(context)?.packStatusFor(widget.nodeId);
        if (status == null || status.rateLimitedUntilMs <= DateTime.now().millisecondsSinceEpoch) {
          _cooldownTimer?.cancel();
          _cooldownTimer = null;
        }
        setState(() {});
      });
    } else {
      _cooldownTimer?.cancel();
      _cooldownTimer = null;
    }
  }

  Future<void> _loadUpdatePolicy() async {
    final work = maybeReadWorkState(context);
    if (work == null || _policyLoading) return;
    final cached = work.packStatusFor(widget.nodeId)?.policy;
    if (cached != null) {
      setState(() {
        _updatePolicy = cached;
        _syncMirrorController(cached.mirrorPrefix);
      });
    }
    setState(() {
      _policyLoading = true;
      _policyUnsupported = false;
    });
    try {
      final res = await work.fetchUpdatePolicy(widget.nodeId);
      if (!mounted) return;
      setState(() {
        _updatePolicy = res.policy;
        _syncMirrorController(res.policy.mirrorPrefix);
        _policyUnsupported = false;
      });
      _ensureCooldownTicker(res.status.rateLimitedUntilMs);
    } catch (e) {
      if (!mounted) return;
      if ('$e'.contains('404')) {
        setState(() => _policyUnsupported = true);
      }
    } finally {
      if (mounted) setState(() => _policyLoading = false);
    }
  }

  Future<void> _saveUpdatePolicy(WorkAppState work, WorkUpdatePolicy next, {bool notify = false}) async {
    if (_policySaving) return;
    setState(() {
      _updatePolicy = next;
      _lastMirrorDirty = _policyMirrorCtrl.text.trim() != next.mirrorPrefix.trim();
      _policySaving = true;
    });
    try {
      final res = await work.saveUpdatePolicy(widget.nodeId, next);
      if (!mounted) return;
      setState(() {
        _updatePolicy = res.policy;
        _syncMirrorController(res.policy.mirrorPrefix);
        _policyUnsupported = false;
      });
      _ensureCooldownTicker(res.status.rateLimitedUntilMs);
      if (notify) toast(context, t('自动更新策略已保存', 'Auto-update policy saved'));
    } catch (e) {
      if (mounted) toast(context, t('保存更新策略失败：$e', 'Failed to save policy: $e'), error: true);
    } finally {
      if (mounted) setState(() => _policySaving = false);
    }
  }

  WorkNode? _findNode(WorkAppState? work) {
    if (work == null) return null;
    for (final n in work.nodes) {
      if (n.id == widget.nodeId) return n;
    }
    return null;
  }

  void _hydrateFromNode(WorkNode node) {
    if (_hydrated) return;
    _hydrated = true;
    _workspaceCtrl.text = node.defaultWorkspace;
    final wh = node.webhookOverride;
    if (wh != null) {
      _webhookUrlCtrl.text = wh.url;
      _webhookTokenCtrl.text = wh.token;
      _webhookChatIdCtrl.text = wh.chatId;
    }
  }

  Future<void> _saveNode(WorkAppState work, WorkNode updated) async {
    await work.saveNode(updated);
  }

  Future<void> _toggleSandboxNetwork(WorkAppState work, WorkNode node, bool enabled) async {
    if (_savingSandboxNetwork) return;
    setState(() => _savingSandboxNetwork = true);
    try {
      await work.setNodeSandboxNetwork(node.id, enabled);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _savingSandboxNetwork = false);
    }
  }

  Future<void> _renameNode(WorkAppState work, WorkNode node) async {
    final next = await promptText(
      context,
      t('重命名节点', 'Rename node'),
      initial: node.name,
      hint: t('例如：东京生产机', 'e.g. Tokyo VPS'),
    );
    if (next == null || next.trim().isEmpty || !mounted) return;
    await _saveNode(work, node.copyWith(name: next.trim()));
    if (mounted) toast(context, t('已更新节点名称', 'Node renamed'));
  }

  Future<void> _measureLatencyAndRefresh(WorkAppState work, WorkNode node) async {
    if (_testingLatency) return;
    setState(() => _testingLatency = true);
    final sw = Stopwatch()..start();
    try {
      await work.connectNode(node.id);
      final caps = await work.refreshNodeCapabilities(node.id);
      if (caps != null) {
        sw.stop();
        final refreshed = _findNode(work) ?? node;
        await work.saveNode(
          refreshed.copyWith(online: true, latencyMs: sw.elapsedMilliseconds, lastSeenAt: DateTime.now()),
        );
        if (mounted) {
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
        if (mounted) {
          toast(context, t('节点响应正常 · ${sw.elapsedMilliseconds}ms', 'Node reachable · ${sw.elapsedMilliseconds}ms'));
        }
      } else if (mounted) {
        toast(context, t('节点尚未绑定凭据，请重新验证密钥', 'Node missing credentials — re-verify secret'), error: true);
      }
    } catch (e) {
      if (mounted) toast(context, t('测速失败：$e', 'Probe failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _testingLatency = false);
    }
  }

  Future<void> _reauthenticateNode(WorkAppState work, WorkNode node) async {
    final pairCmd = node.deployAgent == WorkDeployAgent.codex
        ? 'mewhubctl pair'
        : 'mewhubctl --agent ${node.deployAgent.wire} pair';
    final secret = await promptText(
      context,
      t('重新验证访问密钥', 'Re-verify access secret'),
      hint: 'mew_live_...',
      ok: t('重新绑定', 'Re-bind'),
    );
    if (secret == null || secret.trim().isEmpty || !mounted) return;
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
      if (!mounted) return;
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
        if (!accepted || !mounted) return;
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
      if (mounted) toast(context, t('密钥验证成功，设备绑定已更新', 'Secret verified & device re-bound'));
    } catch (e) {
      if (mounted) toast(context, t('验证失败：$e', 'Verification failed: $e'), error: true);
    }
  }

  Future<void> _selectClientProxy(WorkAppState work, WorkNode node, AppSettings settings) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.auto_mode_rounded),
            title: Text(t('自动（遵循应用默认网络）', 'Auto (follow app network)')),
            trailing: node.clientProxyId.isEmpty ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(ctx, ''),
          ),
          ListTile(
            leading: const Icon(Icons.bolt_rounded),
            title: Text(t('强制直连（绕过全局代理）', 'Force direct (bypass proxy)')),
            trailing: node.clientProxyId == 'direct' ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(ctx, 'direct'),
          ),
          for (final proxy in settings.proxies)
            ListTile(
              leading: const Icon(Icons.vpn_lock_outlined),
              title: Text(proxy.displayName),
              subtitle: Text(proxy.displayAddress, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: node.clientProxyId == proxy.id ? const Icon(Icons.check_rounded) : null,
              onTap: () => Navigator.pop(ctx, proxy.id),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _saveNode(work, node.copyWith(clientProxyId: picked));
    if (mounted) toast(context, t('已更新节点连接代理', 'Updated node connection proxy'));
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

  Future<void> _editProviderOverride(WorkAppState work, WorkNode node, ProviderConfig provider) async {
    final existing = node.providerOverrides[provider.id] ?? const WorkProviderOverride();
    final updated = await showDialog<WorkProviderOverride>(
      context: context,
      builder: (_) => _ProviderOverrideDialog(provider: provider, existing: existing),
    );
    if (updated == null || !mounted) return;
    final overrides = Map<String, WorkProviderOverride>.from(node.providerOverrides);
    if (updated.baseUrl.isEmpty && updated.upstreamProxy.isEmpty && updated.enabled) {
      overrides.remove(provider.id);
    } else {
      overrides[provider.id] = updated;
    }
    await _saveNode(work, node.copyWith(providerOverrides: overrides));
    if (mounted) toast(context, t('已保存节点供应商覆写', 'Saved provider override'));
  }

  WorkVaultProviderInventory? _findRemoteProviderInventory(WorkVaultSyncStatus? syncStatus, ProviderConfig provider) {
    if (syncStatus == null) return null;
    for (final inv in syncStatus.providers) {
      if (inv.id == provider.id || inv.aliasIds.contains(provider.id)) return inv;
    }
    return null;
  }

  ({String? badge, bool highlight, bool modelsModified, bool needsSync}) _providerSyncDelta(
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

  Future<void> _editAndSyncProviderApiKey(
    WorkAppState work,
    SettingsStore store,
    WorkNode node,
    ProviderConfig provider,
    WorkVaultProviderInventory? remoteInventory,
  ) async {
    final result = await showDialog<({String apiKey, bool syncNow})>(
      context: context,
      builder: (_) =>
          _ProviderApiKeyDialog(provider: provider, remoteInventory: remoteInventory, work: work, node: node),
    );
    if (result == null || !mounted) return;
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
      await _syncNow(work, node);
    } else if (mounted) {
      toast(context, t('已更新本地密钥并开启此节点同步', 'API key saved & sync enabled'));
    }
  }

  Future<void> _syncNow(WorkAppState work, WorkNode node) async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final result = await work.syncNodeNow(node.id, fullSnapshot: true);
      try {
        await work.fetchSyncStatus(node.id);
      } catch (_) {}
      if (!mounted) return;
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
      setState(() => _lastSyncSummary = summary);
      toast(context, summary);
      if (result.conflicts.isNotEmpty) {
        await _showConflictResolutionSheet(work, node, result.conflicts);
      }
    } catch (e) {
      if (mounted) toast(context, t('同步失败：$e', 'Sync failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _showConflictResolutionSheet(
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
          final currentConflicts = work.conflictsFor(node.id).isNotEmpty
              ? work.conflictsFor(node.id)
              : initialConflicts;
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

  Future<void> _checkPackUpdate(WorkAppState work, WorkNode node) async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    try {
      try {
        await work.connectNode(node.id);
      } catch (_) {}
      final status = await work.checkNodeUpdate(node.id, force: true);
      if (!mounted) return;
      _ensureCooldownTicker(status.rateLimitedUntilMs);
      final curClean = _formatCleanVersion(status.currentVersion.isNotEmpty ? status.currentVersion : node.packVersion);
      final cloudClean = _formatCleanVersion(status.availableVersion);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final checkStatusRaw = status.lastCheckStatus.trim().toLowerCase();
      final isRateLimited = status.rateLimitedUntilMs > nowMs || checkStatusRaw.contains('rate_limit');
      final isCheckError = status.lastError.trim().isNotEmpty || _isCheckFailureStatus(checkStatusRaw);
      if (status.hasUpdate && cloudClean.isNotEmpty) {
        toast(
          context,
          t(
            '发现新版本：$cloudClean（当前 ${curClean.isEmpty ? '未知' : curClean}）',
            'Update available: $cloudClean (current ${curClean.isEmpty ? 'unknown' : curClean})',
          ),
        );
      } else if (isRateLimited) {
        final remaining = status.rateLimitedUntilMs > nowMs ? _formatCooldown(status.rateLimitedUntilMs - nowMs) : '';
        toast(
          context,
          remaining.isNotEmpty
              ? t('远端检查触发限流，请于 $remaining 后重试', 'Update check rate-limited — retry in $remaining')
              : t('远端检查触发限流，请稍后重试', 'Update check rate-limited — please retry later'),
          error: true,
        );
      } else if (isCheckError) {
        final detail = status.lastError.trim().isNotEmpty ? status.lastError.trim() : status.lastCheckStatus.trim();
        toast(
          context,
          detail.isNotEmpty
              ? t('检查更新异常：$detail', 'Update check error: $detail')
              : t('检查更新失败，请稍后重试', 'Update check failed — please retry later'),
          error: true,
        );
      } else if (curClean.isNotEmpty) {
        toast(context, t('当前服务端已是最新版本 ($curClean)', 'Server is up to date ($curClean)'));
      } else if (cloudClean.isNotEmpty) {
        toast(context, t('当前服务端已是最新版本 ($cloudClean)', 'Server is up to date ($cloudClean)'));
      } else {
        toast(context, t('当前服务端版本：未知', 'Current server version: unknown'));
      }
    } catch (e) {
      if (mounted) toast(context, t('检查更新失败：$e', 'Update check failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _triggerRemoteUpgrade(WorkAppState work, WorkNode node, {bool force = false}) async {
    if (_upgrading) return;
    setState(() => _upgrading = true);
    try {
      final outcome = await work.triggerNodeUpgradeDetailed(node.id, force: force);
      if (!mounted) return;
      final cleanVer = _formatCleanVersion(outcome.version.isNotEmpty ? outcome.version : node.packVersion);
      switch (outcome.status) {
        case WorkUpgradeOutcomeStatus.upgraded:
          toast(
            context,
            cleanVer.isNotEmpty
                ? t('服务器已更新至 $cleanVer', 'Server updated to $cleanVer')
                : t('服务器已完成更新', 'Server update completed'),
          );
        case WorkUpgradeOutcomeStatus.alreadyUpToDate:
          toast(
            context,
            cleanVer.isNotEmpty
                ? t('当前服务端已是最新版本 ($cleanVer)', 'Server is already up to date ($cleanVer)')
                : t('当前服务端已是最新版本', 'Server is already up to date'),
          );
        case WorkUpgradeOutcomeStatus.skippedRestart:
          toast(context, outcome.message.isNotEmpty ? outcome.message : t('当前无需重启切换', 'No restart needed'));
        case WorkUpgradeOutcomeStatus.failed:
          toast(
            context,
            t(
              '触发热更失败：${outcome.error.isNotEmpty ? outcome.error : outcome.message}',
              'Remote upgrade failed: ${outcome.error.isNotEmpty ? outcome.error : outcome.message}',
            ),
            error: true,
          );
      }
    } catch (e) {
      if (mounted) toast(context, t('触发热更失败：$e', 'Remote upgrade failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _upgrading = false);
    }
  }

  Future<void> _confirmForceReinstall(WorkAppState work, WorkNode node, String currentCleanVer) async {
    final verLabel = currentCleanVer.isNotEmpty ? currentCleanVer : t('当前版本', 'the current version');
    final ok = await confirm(
      context,
      t('强制重新安装服务端？', 'Force reinstall server?'),
      message: t(
        '当前服务端已是 $verLabel，强制重装将重新下载并重启守护进程，确认继续？',
        'The server is already on $verLabel. Force reinstalling will re-download and restart the daemon. Continue?',
      ),
      ok: t('确认强制重装', 'Force reinstall'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _triggerRemoteUpgrade(work, node, force: true);
  }

  Future<void> _uploadOfflineWorkPack(WorkAppState work, WorkNode node) async {
    if (_uploadingPack) return;
    final picked = await FilePicker.pickFiles(type: FileType.any);
    if (picked.isEmpty || !mounted) return;
    final selected = picked.first;
    final path = selected.path;
    if (path == null || path.isEmpty) {
      toast(context, t('无法读取所选本地文件路径', 'Could not read selected file path'), error: true);
      return;
    }
    final file = File(path);
    if (!await file.exists()) {
      if (mounted) toast(context, t('所选文件不存在', 'Selected file does not exist'), error: true);
      return;
    }

    if (!path.toLowerCase().endsWith('.tar.gz') && !path.toLowerCase().endsWith('.tgz')) {
      if (!mounted) return;
      final proceed = await confirm(
        context,
        t('文件名不是 .tar.gz，仍要推送吗？', 'File is not .tar.gz — continue?'),
        message: selected.name,
      );
      if (!proceed || !mounted) return;
    }

    setState(() => _uploadingPack = true);
    try {
      final totalSize = await file.length();
      final sha256 = await _computeFileSha256(file);
      final status = await work.uploadNodePackChunked(
        node.id,
        file.openRead(),
        totalSize: totalSize,
        expectedSha256: sha256,
      );
      if (!mounted) return;
      toast(
        context,
        t(
          '离线分片热更完成 · 当前版本 ${status.currentVersion}',
          'Offline pack upload complete · version ${status.currentVersion}',
        ),
      );
    } catch (e) {
      if (mounted) toast(context, t('离线推送失败：$e', 'Offline upload failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _uploadingPack = false);
    }
  }

  Future<String> _computeFileSha256(File file) async {
    final sink = Sha256().newHashSink();
    try {
      await for (final chunk in file.openRead()) {
        sink.add(chunk);
      }
    } finally {
      sink.close();
    }
    final digest = await sink.hash();
    final out = StringBuffer();
    for (final byte in digest.bytes) {
      out.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }

  Future<void> _rollbackPack(WorkAppState work, WorkNode node, {String targetVersion = ''}) async {
    if (_rollingBack) return;
    final cleanTarget = _formatCleanVersion(targetVersion);
    final agentName = node.deployAgent.displayName;
    final ok = await confirm(
      context,
      cleanTarget.isNotEmpty
          ? t('回滚拓展包至 $cleanTarget？', 'Roll back WorkPack to $cleanTarget?')
          : t('回滚拓展包到上一版本？', 'Roll back WorkPack?'),
      message: t(
        '将立即切换远端 mewhubd 与 $agentName 回上一可用槽位并重启守护进程。',
        'Switches remote mewhubd & $agentName back to the previous A/B slot and restarts the daemon.',
      ),
      ok: t('确认回滚', 'Roll back'),
    );
    if (!ok || !mounted) return;
    setState(() => _rollingBack = true);
    try {
      final status = await work.rollbackNodePack(node.id);
      if (mounted) {
        toast(context, t('已回滚至版本 ${status.currentVersion}', 'Rolled back to ${status.currentVersion}'));
      }
    } catch (e) {
      if (mounted) toast(context, t('回滚失败：$e', 'Rollback failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _rollingBack = false);
    }
  }

  Future<void> _saveDefaults(WorkAppState work, WorkNode node) async {
    await _saveNode(work, node.copyWith(defaultWorkspace: _workspaceCtrl.text.trim()));
  }

  Future<void> _saveWebhookOverride(WorkAppState work, WorkNode node, {WorkWebhookConfig? override}) async {
    final next =
        override ??
        (node.webhookOverride ?? const WorkWebhookConfig(enabled: true)).copyWith(
          url: _webhookUrlCtrl.text.trim(),
          token: _webhookTokenCtrl.text.trim(),
          chatId: _webhookChatIdCtrl.text.trim(),
        );
    await _saveNode(work, node.copyWith(webhookOverride: next));
  }

  Future<void> _sendTestWebhook(WorkAppState work, WorkNode node) async {
    if (_testingWebhook) return;
    setState(() => _testingWebhook = true);
    try {
      if (node.webhookOverride != null) {
        await _saveWebhookOverride(work, node);
      }
      await work.sendTestWebhook(node.id);
      if (mounted) toast(context, t('测试提醒已发送', 'Test webhook sent'));
    } catch (e) {
      if (mounted) toast(context, t('发送测试提醒失败：$e', 'Test webhook failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _testingWebhook = false);
    }
  }

  Future<void> _remoteWipe(WorkAppState work, WorkNode node) async {
    if (_wiping) return;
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
    if (confirmed != true || !mounted) return;

    setState(() => _wiping = true);
    try {
      final receipt = await work.remoteWipeNode(node.id, scope: scope);
      if (!mounted) return;
      final cleared = asInt(receipt['entities_cleared']);
      toast(context, t('远端擦除已完成（已清除 $cleared 项凭据）', 'Remote wipe complete ($cleared entities cleared)'));
    } catch (e) {
      if (mounted) toast(context, t('远端擦除失败：$e', 'Remote wipe failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _wiping = false);
    }
  }

  Future<void> _deleteNode(WorkAppState work, WorkNode node) async {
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
    if (!ok || !mounted) return;
    await work.removeNode(node.id);
    if (mounted) {
      toast(context, t('已删除节点「${node.name}」', 'Deleted "${node.name}"'));
      Navigator.of(context).pop();
    }
  }

  void _openDeployCenter(BuildContext context, WorkNode node, {WorkDeployAgent? targetAgent}) {
    FocusManager.instance.primaryFocus?.unfocus();
    final initialAgent = targetAgent ?? WorkDeployAgent.values.firstWhere((a) => a != node.deployAgent);
    Navigator.of(context).pushNamed(
      '/work/deploy',
      arguments: WorkServerDeployArgs(initialAgent: initialAgent, prefillHost: node.address),
    );
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final node = _findNode(work);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    if (work == null || node == null) {
      return Scaffold(
        appBar: AppBar(title: Text(t('节点详情', 'Node details'))),
        body: EmptyState(
          icon: Icons.dns_outlined,
          title: t('找不到该工作节点', 'Work node not found'),
          subtitle: t('该节点可能已被删除，请返回节点列表查看。', 'This node may have been deleted.'),
        ),
      );
    }

    _hydrateFromNode(node);

    final connState = work.connectionStateFor(node.id);
    _maybeAutoFetchSyncStatus(work, node, connState);
    final isOnline =
        connState == WorkConnectionState.connected || connState == WorkConnectionState.degradedSse || node.online;
    final latency = work.latencyFor(node.id);
    final connError = work.connectionErrorFor(node.id);
    final packStatus = work.packStatusFor(node.id);
    final updateProgress = work.updateProgressFor(node.id);
    final conflicts = work.conflictsFor(node.id);
    final syncStatus = work.syncStatusFor(node.id);
    final keyOverlap = work.cloudKeyOverlapFor(node.id);
    final syncedProviderIds = settings.work.syncedProvidersFor(node.id).toSet();
    final syncedMcpIds = settings.work.syncedMcpFor(node.id).toSet();
    final syncSearch = settings.work.syncSearchFor(node.id);
    final syncPrompts = settings.work.syncPromptsFor(node.id);

    final rawServerVer = (packStatus != null && packStatus.currentVersion.isNotEmpty)
        ? packStatus.currentVersion
        : node.packVersion;
    final rawCloudVer = (packStatus != null && packStatus.availableVersion.isNotEmpty)
        ? packStatus.availableVersion
        : (node.availablePackVersion ?? '');
    final deployAgent = node.deployAgent;
    final rawCliVer = switch (deployAgent) {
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
    final currentPackVer = _formatCleanVersion(rawServerVer);
    final cloudPackVer = _formatCleanVersion(rawCloudVer);
    final currentCliVer = _formatCleanVersion(rawCliVer);
    final agentColor = workDeployAgentColor(context, deployAgent);
    final agentIcon = workDeployAgentIcon(deployAgent);
    final rawAvailBadge = (packStatus != null && packStatus.hasUpdate)
        ? _formatCleanVersion(packStatus.availableVersion)
        : (node.hasPackUpdate ? _formatCleanVersion(node.availablePackVersion ?? '') : '');
    final availPackVer = rawAvailBadge.isNotEmpty ? rawAvailBadge : null;

    final selectedClientProxy = settings.proxies.where((p) => p.id == node.clientProxyId).firstOrNull;
    final clientProxyLabel = node.clientProxyId == 'direct'
        ? t('强制直连', 'Force direct')
        : selectedClientProxy?.displayName ?? t('自动（遵循应用默认网络）', 'Auto (app default)');

    final whOverride = node.webhookOverride;

    return Scaffold(
      appBar: AppBar(
        title: Text(node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: t('重命名', 'Rename'),
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => _renameNode(work, node),
          ),
          IconButton(
            tooltip: t('服务器部署中心', 'Server deployment center'),
            icon: const Icon(Icons.rocket_launch_outlined),
            onPressed: () => _openDeployCenter(context, node),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 44),
        children: [
          // Section 1: Connection & Security
          SettingsGroup(
            index: 0,
            title: t('连接与安全', 'Connection & security'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        IconBadge(
                          isOnline ? Icons.cloud_done_outlined : Icons.cloud_off_outlined,
                          color: isOnline ? mew.success : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  MewPillBadge(
                                    label: node.codingEngine.shortName,
                                    icon: agentIcon,
                                    color: agentColor,
                                    compact: true,
                                  ),
                                  if (work.activeNodeId == node.id)
                                    MewPillBadge(
                                      label: t('当前使用中', 'Active'),
                                      color: scheme.primary,
                                      dot: true,
                                      compact: true,
                                    ),
                                  MewPillBadge(
                                    label: _connectionLabel(connState, node.online),
                                    color: isOnline
                                        ? mew.success
                                        : (connState == WorkConnectionState.error
                                              ? scheme.error
                                              : scheme.onSurfaceVariant),
                                    dot: true,
                                    compact: true,
                                  ),
                                  if (latency != null)
                                    MewPillBadge(label: '${latency}ms', color: scheme.primary, compact: true),
                                  MewPillBadge(
                                    label: node.securityTier.wire,
                                    color: workSecurityTierColor(context, node.securityTier),
                                    compact: true,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              Text(
                                '${node.useTls ? 'https' : 'http'}://${node.endpointLabel}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontFamily: 'monospace',
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              if (node.lastSeenAt != null)
                                Text(
                                  t(
                                    '最近活跃：${formatDateTime(node.lastSeenAt!)}',
                                    'Last seen: ${formatDateTime(node.lastSeenAt!)}',
                                  ),
                                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (connError != null && connError.trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(connError, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (work.activeNodeId != node.id)
                          FilledButton.icon(
                            key: const ValueKey('node-detail-set-active-btn'),
                            onPressed: () {
                              work.selectNode(node.id);
                              toast(context, t('已将「${node.name}」设为当前云电脑', 'Set "${node.name}" as active cloud server'));
                            },
                            icon: const Icon(Icons.radio_button_checked_rounded, size: 17),
                            label: Text(t('设为当前云电脑', 'Set as active')),
                          ),
                        FilledButton.tonalIcon(
                          key: const ValueKey('node-detail-probe-btn'),
                          onPressed: _testingLatency ? null : () => _measureLatencyAndRefresh(work, node),
                          icon: _testingLatency
                              ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.speed_rounded, size: 17),
                          label: Text(t('测速并刷新', 'Test & refresh')),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('node-detail-reconnect-btn'),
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
                        OutlinedButton.icon(
                          key: const ValueKey('node-detail-reauth-btn'),
                          onPressed: () => _reauthenticateNode(work, node),
                          icon: const Icon(Icons.vpn_key_outlined, size: 17),
                          label: Text(t('重新验证密钥', 'Re-verify secret')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              ListTile(
                key: const ValueKey('node-detail-ssh-maint-tile'),
                leading: IconBadge(Icons.terminal_rounded, color: scheme.primary),
                title: Text(t('SSH 远程维护', 'SSH Remote Maintenance')),
                subtitle: Text(
                  deployAgent == WorkDeployAgent.codex
                      ? t(
                          '一键查看状态、诊断、日志与重启 ${deployAgent.displayName}（mewhubctl）',
                          'One-tap status, doctor, logs & restart (${deployAgent.displayName} · mewhubctl)',
                        )
                      : t(
                          '一键查看状态、诊断、日志与重启 ${deployAgent.displayName}（mewhubctl-${deployAgent.wire} / --agent ${deployAgent.wire}）',
                          'One-tap status, doctor, logs & restart (${deployAgent.displayName} · mewhubctl-${deployAgent.wire})',
                        ),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => unawaited(showWorkSshMaintenanceSheet(context, node, agent: deployAgent)),
              ),
              Builder(
                builder: (context) {
                  final cfg = _nodeGitConfig;
                  final Color badgeColor;
                  final String subtitle;
                  if (_gitConfigUnsupported) {
                    badgeColor = scheme.onSurfaceVariant;
                    subtitle = t('当前服务端版本暂不支持（升级至 v2.9.3+ 可用）', 'Requires server v2.9.3+ to manage remotely');
                  } else if (cfg == null) {
                    badgeColor = isOnline ? mew.warning : scheme.onSurfaceVariant;
                    subtitle = isOnline
                        ? t('配置云端 GitHub 令牌、提交身份与环境检测', 'Configure cloud GitHub token, identity & diagnostics')
                        : t('连接后可配置云端 Git 与 GitHub 凭据', 'Connect to configure cloud Git & GitHub credentials');
                  } else {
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
                    badgeColor = (!cfg.gitInstalled || cfg.tokenValid == false)
                        ? scheme.error
                        : (cfg.hasToken ? mew.success : mew.warning);
                    subtitle = '$gitPart · $tokenPart';
                  }
                  return ListTile(
                    key: const ValueKey('node-detail-cloud-git-tile'),
                    leading: IconBadge(Icons.account_tree_outlined, color: badgeColor),
                    title: Text(t('云电脑 Git 与 GitHub 配置', 'Cloud Git & GitHub Config')),
                    subtitle: Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      await openWorkCloudGitConfigPage(context, nodeId: node.id);
                      if (mounted) unawaited(_refreshNodeGitConfig(work, node.id));
                    },
                  );
                },
              ),
              ListTile(
                leading: IconBadge(
                  Icons.verified_user_outlined,
                  color: workSecurityTierColor(context, node.securityTier),
                ),
                title: Text(t('安全隔离等级', 'Security isolation tier')),
                subtitle: Text(
                  '${workSecurityTierDescription(node.securityTier)} · Vault: ${node.vaultMode}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ListTile(
                leading: const IconBadge(Icons.fingerprint_rounded),
                title: Text(t('TLS SPKI 证书指纹', 'TLS SPKI fingerprint')),
                subtitle: Text(
                  node.shortFingerprint.isNotEmpty
                      ? node.shortFingerprint
                      : t('CA 签发证书（未固定自签指纹）', 'CA-signed certificate (no custom pin)'),
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                trailing: node.spkiPin.isNotEmpty ? const Icon(Icons.copy_rounded, size: 18) : null,
                onTap: node.spkiPin.isEmpty ? null : () => copyText(context, node.spkiPin),
              ),
              ListTile(
                leading: const IconBadge(Icons.vpn_lock_outlined),
                title: Text(t('客户端连接代理', 'Client connection proxy')),
                subtitle: Text(clientProxyLabel, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _selectClientProxy(work, node, settings),
              ),
              ListTile(
                key: const ValueKey('node-detail-storage-tile'),
                leading: IconBadge(Icons.storage_rounded, color: mew.success),
                title: Text(t('存储与缓存管理', 'Storage & cache')),
                subtitle: Text(t('项目占用、scratch 缓存与会话管理', 'Workspaces, scratch files & sessions')),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).pushNamed(
                  '/settings/storage',
                  arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: node.id),
                ),
              ),
            ],
          ),

          // Live Remote Node Telemetry Card
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: WorkNodeMetricsCard(nodeId: node.id),
          ),

          // Section 2: Version & Update Management (Block A + Block B)
          Builder(
            builder: (context) {
              final assessment = work.versionStatusFor(node.id);
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              final rateLimitedMs = packStatus?.rateLimitedUntilMs ?? 0;
              final isRateLimited = rateLimitedMs > nowMs;
              final effectivePolicy = _updatePolicy;
              const intervalOptions = <int>[6, 12, 24, 72, 168];
              final selectedInterval = intervalOptions.contains(effectivePolicy.checkIntervalHours)
                  ? effectivePolicy.checkIntervalHours
                  : 24;
              final selectedChannel = effectivePolicy.channel == 'beta' ? 'beta' : 'stable';
              final mirrorDirty = _policyMirrorCtrl.text.trim() != effectivePolicy.mirrorPrefix.trim();

              final hasChecked = assessment.hasBeenChecked || (packStatus?.hasBeenChecked ?? false);
              final hasServerUpdate = assessment.canUpgradeServer || (packStatus?.hasUpdate ?? false);
              final targetVerDisplay = cloudPackVer.isNotEmpty
                  ? cloudPackVer
                  : (assessment.cloudVersion.isNotEmpty
                        ? _formatCleanVersion(assessment.cloudVersion)
                        : _formatCleanVersion(assessment.clientVersion));

              final isPackUpgradingState =
                  packStatus != null &&
                  const {
                    'downloading',
                    'verifying',
                    'installing',
                    'switching',
                    'staged',
                    'upgrading',
                  }.contains(packStatus.state);
              final isProgressActive =
                  updateProgress != null && updateProgress.stage != 'idle' && !updateProgress.isTerminal;
              final isBusy = _upgrading || _uploadingPack || _rollingBack || isPackUpgradingState || isProgressActive;
              final isTentative = packStatus?.tentative == true;
              final isRolledBack =
                  (updateProgress != null && updateProgress.stage == 'rolled_back') ||
                  (packStatus?.state == 'rolled_back');
              final isSuccessProgress = updateProgress != null && updateProgress.isSuccess;
              final isErrorProgress = updateProgress != null && updateProgress.isFailure;
              final hasProgressCard = updateProgress != null && updateProgress.stage != 'idle';
              final packHasError =
                  (packStatus?.lastError.trim().isNotEmpty ?? false) || (packStatus?.state == 'failed');
              final prevVersion = packStatus?.previousVersion.trim() ?? '';
              final canRollback = prevVersion.isNotEmpty;
              final cleanPrevVer = prevVersion.isNotEmpty ? _formatCleanVersion(prevVersion) : '';
              final cleanProgVer = updateProgress != null ? _formatCleanVersion(updateProgress.version) : '';

              final checkStatusRaw = packStatus?.lastCheckStatus.trim().toLowerCase() ?? '';
              final checkRateLimited = isRateLimited || checkStatusRaw.contains('rate_limit');
              final checkFailed = _isCheckFailureStatus(checkStatusRaw) && !checkRateLimited;
              final hasCleanCheck = hasChecked && !checkRateLimited && !checkFailed && !packHasError;

              final (headerBadgeLabel, headerBadgeColor, headerBadgeIcon) = !isOnline
                  ? (t('离线', 'Offline'), scheme.onSurfaceVariant, Icons.cloud_off_rounded)
                  : isTentative
                  ? (t('试运行', 'Tentative'), mew.warning, Icons.hourglass_top_rounded)
                  : isRolledBack
                  ? (t('已回滚', 'Rolled back'), mew.warning, Icons.history_rounded)
                  : hasServerUpdate
                  ? (
                      availPackVer != null && availPackVer.isNotEmpty
                          ? t('可更新 $availPackVer', 'Update $availPackVer')
                          : t('可更新', 'Update'),
                      mew.warning,
                      Icons.system_update_alt_rounded,
                    )
                  : assessment.kind == WorkVersionMismatchKind.clientOutdatedForServer
                  ? (t('客户端较旧', 'App outdated'), scheme.primary, Icons.info_outline_rounded)
                  : (packHasError || checkFailed)
                  ? (t('检查异常', 'Check error'), scheme.error, Icons.error_outline_rounded)
                  : checkRateLimited
                  ? (t('限流中', 'Rate limited'), mew.warning, Icons.hourglass_bottom_rounded)
                  : (assessment.isUnchecked && !hasChecked)
                  ? (t('待检查', 'Unchecked'), scheme.onSurfaceVariant, Icons.info_outline_rounded)
                  : (assessment.kind == WorkVersionMismatchKind.upToDate && hasCleanCheck)
                  ? (t('已是最新', 'Up to date'), mew.success, Icons.check_circle_outline_rounded)
                  : (t('待检查', 'Unchecked'), scheme.onSurfaceVariant, Icons.help_outline_rounded);

              final serverStateChip = isTentative
                  ? (label: t('试运行确认中', 'Tentative'), color: mew.warning)
                  : isRolledBack
                  ? (label: t('已回滚', 'Rolled back'), color: mew.warning)
                  : packHasError
                  ? (label: t('异常', 'Error'), color: scheme.error)
                  : currentPackVer.isNotEmpty
                  ? (label: t('稳定运行', 'Stable'), color: mew.success)
                  : null;

              final remoteDisplayVal = cloudPackVer.isNotEmpty
                  ? cloudPackVer
                  : (checkRateLimited
                        ? t('限流中', 'Limited')
                        : (checkFailed || packHasError)
                        ? t('异常', 'Error')
                        : (hasCleanCheck && currentPackVer.isNotEmpty ? currentPackVer : t('待检查', 'Pending')));
              final remoteTileColor = hasServerUpdate
                  ? mew.warning
                  : (checkFailed || packHasError)
                  ? scheme.error
                  : checkRateLimited
                  ? mew.warning
                  : (hasCleanCheck && currentPackVer.isNotEmpty ? mew.success : scheme.onSurfaceVariant);

              final nextCheckMs = packStatus?.nextCheckAtMs ?? 0;
              final footerParts = <String>[
                if (effectivePolicy.autoCheckEnabled && nextCheckMs > 0)
                  t(
                    '下次自动检查：${formatDateTime(DateTime.fromMillisecondsSinceEpoch(nextCheckMs))}',
                    'Next check: ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(nextCheckMs))}',
                  ),
                if (isRateLimited)
                  t(
                    '限流冷却 ${_formatCooldown(rateLimitedMs - nowMs)}',
                    'Cooldown ${_formatCooldown(rateLimitedMs - nowMs)}',
                  ),
                if (!effectivePolicy.autoCheckEnabled) t('定时自动检查已关闭', 'Scheduled auto-check disabled'),
              ];

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Block A: Version Status Hero & Comparison Matrix
                  SettingsGroup(
                    index: 1,
                    title: t('版本管理与更新', 'Version & updates'),
                    trailing: MewPillBadge(
                      label: headerBadgeLabel,
                      icon: headerBadgeIcon,
                      color: headerBadgeColor,
                      dot: hasServerUpdate && isOnline,
                      compact: true,
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _VersionStatusHeroBanner(
                              assessment: assessment,
                              isOnline: isOnline,
                              hasChecked: hasCleanCheck,
                              hasServerUpdate: hasServerUpdate,
                              targetVersion: targetVerDisplay,
                              currentVersion: currentPackVer,
                              isTentative: isTentative,
                              isRolledBack: isRolledBack,
                              packError: (packStatus?.lastError.trim() ?? '').isNotEmpty
                                  ? (packStatus?.lastError.trim() ?? '')
                                  : (checkFailed ? (packStatus?.lastCheckStatus.trim() ?? '') : ''),
                              isRateLimited: checkRateLimited,
                              rateLimitCooldownText: isRateLimited ? _formatCooldown(rateLimitedMs - nowMs) : '',
                              lastCheckAtMs: packStatus?.lastCheckAtMs ?? 0,
                              showCooldownInline: _policyUnsupported,
                              onOpenRelease: assessment.kind == WorkVersionMismatchKind.clientOutdatedForServer
                                  ? () => unawaited(
                                      launchUrl(Uri.parse(latestReleaseWebUrl), mode: LaunchMode.externalApplication),
                                    )
                                  : null,
                            ),
                            const SizedBox(height: 12),
                            LayoutBuilder(
                              builder: (context, constraints) {
                                final w = constraints.maxWidth;
                                final tileServer = _VersionComparisonTile(
                                  label: t('当前服务端', 'Server'),
                                  value: currentPackVer.isNotEmpty ? currentPackVer : t('未知', 'Unknown'),
                                  icon: Icons.dns_outlined,
                                  color:
                                      hasServerUpdate &&
                                          assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient
                                      ? mew.warning
                                      : scheme.primary,
                                  badgeLabel: serverStateChip?.label,
                                  badgeColor: serverStateChip?.color,
                                );
                                final tileRemote = _VersionComparisonTile(
                                  label: t('远端最新版', 'Latest'),
                                  value: remoteDisplayVal,
                                  icon: Icons.cloud_outlined,
                                  color: remoteTileColor,
                                );
                                final tileCli = _VersionComparisonTile(
                                  label: deployAgent.displayName,
                                  value: currentCliVer.isNotEmpty ? currentCliVer : t('已内置', 'Built-in'),
                                  icon: agentIcon,
                                  color: agentColor,
                                );

                                if (w >= 480) {
                                  return Row(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Expanded(child: tileServer),
                                      const SizedBox(width: 8),
                                      Expanded(child: tileRemote),
                                      const SizedBox(width: 8),
                                      Expanded(child: tileCli),
                                    ],
                                  );
                                }
                                if (w >= 300) {
                                  return Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Expanded(child: tileServer),
                                          const SizedBox(width: 8),
                                          Expanded(child: tileRemote),
                                        ],
                                      ),
                                      const SizedBox(height: 8),
                                      tileCli,
                                    ],
                                  );
                                }
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    tileServer,
                                    const SizedBox(height: 8),
                                    tileRemote,
                                    const SizedBox(height: 8),
                                    tileCli,
                                  ],
                                );
                              },
                            ),
                            if (hasProgressCard || isBusy) ...[
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: isSuccessProgress
                                      ? mew.success.withValues(alpha: theme.brightness == Brightness.dark ? 0.14 : 0.08)
                                      : isErrorProgress
                                      ? scheme.error.withValues(
                                          alpha: theme.brightness == Brightness.dark ? 0.14 : 0.08,
                                        )
                                      : scheme.surfaceContainerLow,
                                  borderRadius: MewRadius.rMd,
                                  border: Border.all(
                                    color: isSuccessProgress
                                        ? mew.success.withValues(alpha: 0.4)
                                        : isErrorProgress
                                        ? scheme.error.withValues(alpha: 0.4)
                                        : mew.subtleBorder,
                                    width: 0.85,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        if (isSuccessProgress) ...[
                                          Icon(Icons.check_circle_rounded, size: 17, color: mew.success),
                                          const SizedBox(width: 6),
                                        ] else if (isErrorProgress) ...[
                                          Icon(Icons.error_outline_rounded, size: 17, color: scheme.error),
                                          const SizedBox(width: 6),
                                        ] else if (isRolledBack) ...[
                                          Icon(Icons.history_rounded, size: 17, color: mew.warning),
                                          const SizedBox(width: 6),
                                        ] else ...[
                                          const SizedBox(
                                            width: 14,
                                            height: 14,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Expanded(
                                          child: Text(
                                            hasProgressCard
                                                ? _updateStageLabel(updateProgress)
                                                : (_uploadingPack
                                                      ? t('正在上传离线拓展包…', 'Uploading offline WorkPack…')
                                                      : _rollingBack
                                                      ? t('正在回滚至上一版本…', 'Rolling back to previous slot…')
                                                      : t('正在执行更新操作…', 'Applying update…')),
                                            style: theme.textTheme.labelMedium?.copyWith(
                                              fontWeight: FontWeight.w700,
                                              color: isSuccessProgress
                                                  ? mew.success
                                                  : isErrorProgress
                                                  ? scheme.error
                                                  : scheme.onSurface,
                                            ),
                                          ),
                                        ),
                                        if (hasProgressCard)
                                          Text(
                                            isSuccessProgress ? '100%' : '${(updateProgress.progress * 100).round()}%',
                                            style: theme.textTheme.labelSmall?.copyWith(
                                              color: isSuccessProgress
                                                  ? mew.success
                                                  : isErrorProgress
                                                  ? scheme.error
                                                  : scheme.onSurfaceVariant,
                                              fontWeight: FontWeight.w600,
                                              fontFeatures: const [FontFeature.tabularFigures()],
                                            ),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    ClipRRect(
                                      borderRadius: MewRadius.rPill,
                                      child: LinearProgressIndicator(
                                        value: hasProgressCard
                                            ? (isSuccessProgress || isErrorProgress || isRolledBack
                                                  ? 1.0
                                                  : (updateProgress.progress > 0 ? updateProgress.progress : null))
                                            : null,
                                        color: isSuccessProgress
                                            ? mew.success
                                            : isErrorProgress
                                            ? scheme.error
                                            : isRolledBack
                                            ? mew.warning
                                            : scheme.primary,
                                        minHeight: 6,
                                      ),
                                    ),
                                    if (isSuccessProgress) ...[
                                      const SizedBox(height: 5),
                                      Text(
                                        cleanProgVer.isNotEmpty
                                            ? t('服务器已更新至 $cleanProgVer', 'Server updated to $cleanProgVer')
                                            : t('服务器已完成更新', 'Server update completed'),
                                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                      ),
                                    ] else if (isErrorProgress) ...[
                                      const SizedBox(height: 5),
                                      Text(
                                        updateProgress.error.isNotEmpty
                                            ? updateProgress.error
                                            : (updateProgress.message.isNotEmpty
                                                  ? updateProgress.message
                                                  : t(
                                                      '更新过程中发生错误，请重试。',
                                                      'An error occurred during update. Please retry.',
                                                    )),
                                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                                      ),
                                    ] else if (hasProgressCard && updateProgress.message.isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        updateProgress.message,
                                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: 12),
                            // State-driven primary action row
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                if (hasServerUpdate) ...[
                                  FilledButton.icon(
                                    key: const ValueKey('node-detail-remote-upgrade-btn'),
                                    onPressed: (isBusy || !isOnline)
                                        ? null
                                        : () => _triggerRemoteUpgrade(work, node, force: false),
                                    icon: _upgrading
                                        ? const SizedBox(
                                            width: 15,
                                            height: 15,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.system_update_alt_rounded, size: 17),
                                    label: Text(
                                      targetVerDisplay.isNotEmpty
                                          ? t('立即更新至 $targetVerDisplay', 'Update to $targetVerDisplay')
                                          : t('立即更新', 'Update now'),
                                    ),
                                  ),
                                  OutlinedButton.icon(
                                    key: const ValueKey('node-detail-check-update-btn'),
                                    onPressed: (isBusy || _checkingUpdate || isRateLimited || !isOnline)
                                        ? null
                                        : () => _checkPackUpdate(work, node),
                                    icon: _checkingUpdate
                                        ? const SizedBox(
                                            width: 15,
                                            height: 15,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.refresh_rounded, size: 17),
                                    label: Text(t('重新检查', 'Re-check')),
                                  ),
                                ] else ...[
                                  FilledButton.tonalIcon(
                                    key: const ValueKey('node-detail-check-update-btn'),
                                    onPressed: (isBusy || _checkingUpdate || isRateLimited || !isOnline)
                                        ? null
                                        : () => _checkPackUpdate(work, node),
                                    icon: _checkingUpdate
                                        ? const SizedBox(
                                            width: 15,
                                            height: 15,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.manage_search_rounded, size: 17),
                                    label: Text(t('检查更新', 'Check for updates')),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 12),
                            Divider(height: 1, thickness: 0.6, color: mew.subtleBorder),
                            const SizedBox(height: 10),
                            // Secondary maintenance row
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                OutlinedButton.icon(
                                  key: const ValueKey('node-detail-offline-upload-btn'),
                                  style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                                  onPressed: isBusy ? null : () => _uploadOfflineWorkPack(work, node),
                                  icon: _uploadingPack
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(strokeWidth: 2),
                                        )
                                      : const Icon(Icons.upload_file_rounded, size: 16),
                                  label: Text(t('离线包升级 (.tar.gz)', 'Offline .tar.gz')),
                                ),
                                Tooltip(
                                  message: canRollback
                                      ? t('回滚至上一可用槽位', 'Roll back to previous A/B slot')
                                      : t('暂无可回滚的历史版本', 'No previous version available to roll back'),
                                  child: OutlinedButton.icon(
                                    key: const ValueKey('node-detail-rollback-btn'),
                                    style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                                    onPressed: (isBusy || !canRollback)
                                        ? null
                                        : () => _rollbackPack(work, node, targetVersion: prevVersion),
                                    icon: _rollingBack
                                        ? const SizedBox(
                                            width: 14,
                                            height: 14,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.history_rounded, size: 16),
                                    label: Text(
                                      canRollback && cleanPrevVer.isNotEmpty
                                          ? t('回滚至 $cleanPrevVer', 'Roll back to $cleanPrevVer')
                                          : t('回滚上一版', 'Roll back'),
                                    ),
                                  ),
                                ),
                                TextButton.icon(
                                  key: const ValueKey('node-detail-force-reinstall-btn'),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    foregroundColor: scheme.onSurfaceVariant,
                                  ),
                                  onPressed: (isBusy || !isOnline)
                                      ? null
                                      : () => _confirmForceReinstall(work, node, currentPackVer),
                                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                                  label: Text(t('强制重新安装', 'Force reinstall')),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),

                  // Block B: Auto-Update Policy Card
                  SettingsGroup(
                    index: 2,
                    title: t('自动更新策略', 'Auto-update policy'),
                    footer: _policyUnsupported || footerParts.isEmpty ? null : footerParts.join(' · '),
                    children: [
                      if (_policyUnsupported)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                          child: Text(
                            t(
                              '当前远端节点暂不支持自动更新策略接口，升级至新版 WorkPack 后可开启定时检查与空闲静默更新。',
                              'This node does not expose the auto-update policy API yet. Upgrade WorkPack to enable scheduled checks.',
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        )
                      else ...[
                        SwitchListTile(
                          key: const ValueKey('node-policy-auto-check-switch'),
                          secondary: const IconBadge(Icons.schedule_rounded),
                          title: Text(t('定时自动检查更新', 'Auto-check for updates')),
                          subtitle: Text(
                            t('通过 ETag 304 条件请求避免触发 API 限流', 'Uses ETag 304 conditional requests to avoid rate limits'),
                          ),
                          value: effectivePolicy.autoCheckEnabled,
                          onChanged: _policySaving
                              ? null
                              : (enabled) => unawaited(
                                  _saveUpdatePolicy(
                                    work,
                                    effectivePolicy.copyWith(
                                      autoCheckEnabled: enabled,
                                      autoApplyEnabled: enabled ? effectivePolicy.autoApplyEnabled : false,
                                    ),
                                  ),
                                ),
                        ),
                        SwitchListTile(
                          key: const ValueKey('node-policy-auto-apply-switch'),
                          secondary: const IconBadge(Icons.auto_mode_rounded),
                          title: Text(t('空闲时自动静默更新', 'Auto-apply silently when idle')),
                          subtitle: Text(t('仅在活跃任务数为 0 时自动切换并重启', 'Applies only when 0 active tasks are running')),
                          value: effectivePolicy.autoCheckEnabled && effectivePolicy.autoApplyEnabled,
                          onChanged: (_policySaving || !effectivePolicy.autoCheckEnabled)
                              ? null
                              : (enabled) => unawaited(
                                  _saveUpdatePolicy(work, effectivePolicy.copyWith(autoApplyEnabled: enabled)),
                                ),
                        ),
                        _buildResponsiveDropdownTile(
                          leading: const IconBadge(Icons.timer_outlined),
                          title: t('检查频率', 'Check interval'),
                          dropdown: MewDropdownButton<int>(
                            key: const ValueKey('node-policy-interval-dropdown'),
                            compact: true,
                            title: null,
                            value: selectedInterval,
                            enabled: !_policySaving,
                            options: [
                              MewDropdownOption<int>(value: 6, label: t('6 小时', '6h')),
                              MewDropdownOption<int>(value: 12, label: t('12 小时', '12h')),
                              MewDropdownOption<int>(value: 24, label: t('24 小时', '24h')),
                              MewDropdownOption<int>(value: 72, label: t('3 天', '3d')),
                              MewDropdownOption<int>(value: 168, label: t('每周', 'Weekly')),
                            ],
                            onChanged: (hours) =>
                                unawaited(_saveUpdatePolicy(work, effectivePolicy.copyWith(checkIntervalHours: hours))),
                          ),
                        ),
                        _buildResponsiveDropdownTile(
                          leading: const IconBadge(Icons.alt_route_rounded),
                          title: t('更新通道', 'Update channel'),
                          dropdown: MewDropdownButton<String>(
                            key: const ValueKey('node-policy-channel-dropdown'),
                            compact: true,
                            title: null,
                            value: selectedChannel,
                            enabled: !_policySaving,
                            options: const [
                              MewDropdownOption<String>(value: 'stable', label: 'Stable'),
                              MewDropdownOption<String>(value: 'beta', label: 'Beta'),
                            ],
                            onChanged: (channel) =>
                                unawaited(_saveUpdatePolicy(work, effectivePolicy.copyWith(channel: channel))),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                          child: Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  key: const ValueKey('node-policy-mirror-field'),
                                  controller: _policyMirrorCtrl,
                                  autocorrect: false,
                                  keyboardType: TextInputType.url,
                                  decoration: InputDecoration(
                                    isDense: true,
                                    labelText: t('GitHub 镜像加速前缀', 'GitHub mirror prefix'),
                                    hintText: 'https://mirror.example.com/',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton.tonal(
                                key: const ValueKey('node-policy-save-btn'),
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                ),
                                onPressed: (_policySaving || !mirrorDirty)
                                    ? null
                                    : () {
                                        final raw = _policyMirrorCtrl.text.trim();
                                        if (raw.isNotEmpty) {
                                          final uri = Uri.tryParse(raw);
                                          final valid =
                                              uri != null &&
                                              (uri.scheme == 'http' || uri.scheme == 'https') &&
                                              uri.host.isNotEmpty;
                                          if (!valid) {
                                            toast(
                                              context,
                                              t(
                                                '镜像前缀需以 http:// 或 https:// 开头',
                                                'Mirror prefix must start with http:// or https://',
                                              ),
                                              error: true,
                                            );
                                            return;
                                          }
                                        }
                                        unawaited(
                                          _saveUpdatePolicy(
                                            work,
                                            effectivePolicy.copyWith(mirrorPrefix: raw),
                                            notify: true,
                                          ),
                                        );
                                      },
                                child: _policySaving
                                    ? const SizedBox(
                                        width: 15,
                                        height: 15,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : Text(t('保存', 'Save')),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              );
            },
          ),

          // Multi-device cloud key pool & deduplication card
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: WorkSyncDedupCard(
              key: ValueKey('work-sync-dedup-card-${node.id}'),
              node: node,
              status: syncStatus,
              overlap: keyOverlap,
              loading: _syncStatusLoading,
              onRefresh: () => unawaited(_refreshSyncStatus(work, node.id)),
            ),
          ),

          // Section 3: Synced Config & Secrets
          Builder(
            builder: (context) {
              final providerRows = [
                for (final provider in settings.providers)
                  (
                    provider: provider,
                    isSynced: syncedProviderIds.contains(provider.id),
                    remoteInv: _findRemoteProviderInventory(syncStatus, provider),
                  ),
              ];
              final rowDeltas = [
                for (final row in providerRows)
                  (row: row, delta: _providerSyncDelta(row.provider, row.isSynced, syncStatus, row.remoteInv)),
              ];
              final pendingSyncProviders = [
                for (final item in rowDeltas)
                  if (item.delta.needsSync) item.row.provider,
              ];
              final hasModelsModified = rowDeltas.any((item) => item.delta.modelsModified);
              final calloutTitle = hasModelsModified
                  ? t('检测到已绑定供应商的模型列表或思考强度有修改', 'Bound provider models or thinking levels modified')
                  : t(
                      '检测到 ${pendingSyncProviders.length} 个已绑定供应商待同步至云端',
                      '${pendingSyncProviders.length} bound provider(s) pending cloud sync',
                    );
              return SettingsGroup(
                index: 3,
                title: t('同步到此节点的配置', 'Config & secrets synced to node'),
                trailing: MewPillBadge(label: 'rev #${node.syncRevision}', compact: true, color: scheme.primary),
                footer:
                    _lastSyncSummary ??
                    t(
                      '仅勾选的供应商、MCP、搜索与技能会以 X25519 + AES-GCM 端到端加密同步到本节点，手机端本机回环代理会被自动过滤。',
                      'Only checked items are E2EE-synced to this node. Local loopback proxies are filtered automatically.',
                    ),
                children: [
                  if (conflicts.isNotEmpty)
                    ListTile(
                      key: const ValueKey('node-detail-conflicts-tile'),
                      leading: IconBadge(Icons.sync_problem_rounded, color: mew.warning),
                      title: Text(
                        t('存在 ${conflicts.length} 项多设备密钥冲突', '${conflicts.length} secret sync conflict(s)'),
                        style: TextStyle(color: mew.warning, fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(t('点击对比设备掩码并选择保留版本', 'Tap to inspect masked keys and choose resolution')),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _showConflictResolutionSheet(work, node, conflicts),
                    ),
                  AnimatedSize(
                    duration: MewMotion.duration(context, MewMotion.standard),
                    curve: MewMotion.decelerate,
                    alignment: Alignment.topCenter,
                    child: pendingSyncProviders.isEmpty
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                            child: MewAnimatedSurface(
                              key: const ValueKey('node-detail-models-modified-callout'),
                              padding: const EdgeInsets.all(12),
                              color: mew.warning.withValues(alpha: theme.brightness == Brightness.dark ? 0.16 : 0.10),
                              borderColor: mew.warning.withValues(alpha: 0.48),
                              borderWidth: 0.9,
                              borderRadius: MewRadius.rMd,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      IconBadge(Icons.cloud_upload_rounded, color: mew.warning, size: 32, iconSize: 17),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              calloutTitle,
                                              style: theme.textTheme.labelLarge?.copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: scheme.onSurface,
                                                height: 1.28,
                                              ),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              pendingSyncProviders.map((p) => p.name).join('、'),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.bodySmall?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                                height: 1.32,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  Semantics(
                                    button: true,
                                    enabled: !_syncing,
                                    child: MewPressScale(
                                      enabled: !_syncing,
                                      scale: 0.98,
                                      onTap: () => unawaited(_syncNow(work, node)),
                                      child: Container(
                                        key: const ValueKey('node-detail-callout-sync-btn'),
                                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9.5),
                                        decoration: BoxDecoration(
                                          color: _syncing
                                              ? const Color(0xFFB35F2C).withValues(alpha: 0.65)
                                              : const Color(0xFFB35F2C),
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
                  ),
                  for (final item in rowDeltas)
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final provider = item.row.provider;
                        final isSynced = item.row.isSynced;
                        final remoteInv = item.row.remoteInv;
                        final delta = item.delta;
                        final hasOverride = node.providerOverrides.containsKey(provider.id);
                        final isNarrow = constraints.maxWidth < 340;
                        final inlineSyncPill = delta.needsSync
                            ? MewPressScale(
                                enabled: !_syncing,
                                scale: 0.93,
                                onTap: () => unawaited(_syncNow(work, node)),
                                child: Container(
                                  key: ValueKey('node-provider-sync-btn-${provider.id}'),
                                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: mew.warning.withValues(
                                      alpha: theme.brightness == Brightness.dark ? 0.22 : 0.14,
                                    ),
                                    borderRadius: MewRadius.rPill,
                                    border: Border.all(color: mew.warning.withValues(alpha: 0.50), width: 0.85),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (_syncing)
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
                                          color: theme.brightness == Brightness.dark
                                              ? const Color(0xFFF3C382)
                                              : mew.warning,
                                          fontWeight: FontWeight.w700,
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )
                            : null;
                        if (isNarrow) {
                          return Padding(
                            padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    ProviderLogo(provider: provider, size: 32, showStatusDot: true),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            provider.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                          ),
                                          _buildProviderSyncSubtitle(
                                            context,
                                            provider,
                                            node.providerOverrides[provider.id],
                                            deltaBadge: delta.badge,
                                            highlight: delta.highlight,
                                          ),
                                        ],
                                      ),
                                    ),
                                    Switch(
                                      key: ValueKey('node-provider-switch-${provider.id}'),
                                      value: isSynced,
                                      onChanged: (v) => _toggleProviderSync(store, node, provider.id, v),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Padding(
                                  padding: const EdgeInsets.only(left: 42),
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      ?inlineSyncPill,
                                      TextButton.icon(
                                        key: ValueKey('node-provider-update-key-${provider.id}'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                          foregroundColor: delta.highlight ? mew.warning : scheme.onSurfaceVariant,
                                        ),
                                        icon: const Icon(Icons.key_rounded, size: 15),
                                        label: Text(
                                          t('更新密钥', 'Key'),
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: delta.highlight ? mew.warning : scheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        onPressed: () => unawaited(
                                          _editAndSyncProviderApiKey(work, store, node, provider, remoteInv),
                                        ),
                                      ),
                                      TextButton.icon(
                                        key: ValueKey('node-provider-override-${provider.id}'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                          foregroundColor: hasOverride ? scheme.primary : scheme.onSurfaceVariant,
                                        ),
                                        icon: const Icon(Icons.tune_rounded, size: 15),
                                        label: Text(
                                          t('覆写参数', 'Override'),
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: hasOverride ? scheme.primary : scheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        onPressed: () => _editProviderOverride(work, node, provider),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ListTile(
                              leading: ProviderLogo(provider: provider, size: 34, showStatusDot: true),
                              title: Text(provider.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: _buildProviderSyncSubtitle(
                                context,
                                provider,
                                node.providerOverrides[provider.id],
                                deltaBadge: delta.badge,
                                highlight: delta.highlight,
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    key: ValueKey('node-provider-update-key-${provider.id}'),
                                    tooltip: t('更新 API 密钥并同步', 'Update API key & sync'),
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.all(6),
                                    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                                    icon: Icon(
                                      Icons.key_rounded,
                                      size: 19,
                                      color: delta.highlight ? mew.warning : scheme.onSurfaceVariant,
                                    ),
                                    onPressed: () =>
                                        unawaited(_editAndSyncProviderApiKey(work, store, node, provider, remoteInv)),
                                  ),
                                  IconButton(
                                    key: ValueKey('node-provider-override-${provider.id}'),
                                    tooltip: t('覆写 Base URL / 代理', 'Override Base URL / proxy'),
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.all(6),
                                    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                                    icon: Icon(
                                      Icons.tune_rounded,
                                      size: 19,
                                      color: hasOverride ? scheme.primary : scheme.onSurfaceVariant,
                                    ),
                                    onPressed: () => _editProviderOverride(work, node, provider),
                                  ),
                                  Switch(
                                    key: ValueKey('node-provider-switch-${provider.id}'),
                                    value: isSynced,
                                    onChanged: (v) => _toggleProviderSync(store, node, provider.id, v),
                                  ),
                                ],
                              ),
                            ),
                            if (inlineSyncPill != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(60, 0, 16, 8),
                                child: Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    if (delta.modelsModified)
                                      MewPillBadge(
                                        label: t('模型或思考强度已修改', 'Models or levels modified'),
                                        icon: Icons.edit_note_rounded,
                                        color: mew.warning,
                                        compact: true,
                                      ),
                                    inlineSyncPill,
                                  ],
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  for (final mcp in settings.mcpServers)
                    SwitchListTile(
                      key: ValueKey('node-mcp-switch-${mcp.id}'),
                      secondary: const IconBadge(Icons.extension_outlined),
                      title: Text('MCP · ${mcp.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(mcp.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                      value: syncedMcpIds.contains(mcp.id),
                      onChanged: (v) => _toggleMcpSync(store, node, mcp.id, v),
                    ),
                  SwitchListTile(
                    key: const ValueKey('node-search-switch'),
                    secondary: const IconBadge(Icons.travel_explore_rounded),
                    title: Text(t('同步联网搜索配置', 'Sync web search config')),
                    subtitle: Text(settings.currentSearch?.label ?? t('当前未配置搜索服务', 'No search service configured')),
                    value: syncSearch,
                    onChanged: (v) => _toggleSearchSync(store, node, v),
                  ),
                  SwitchListTile(
                    key: const ValueKey('node-prompts-switch'),
                    secondary: const IconBadge(Icons.auto_stories_outlined),
                    title: Text(t('同步快捷指令与助手技能', 'Sync prompts & assistant skills')),
                    subtitle: Text(
                      t(
                        '${settings.customPromptTemplates.length} 条自定义指令 · 当前助手系统提示词',
                        '${settings.customPromptTemplates.length} custom prompts · active assistant prompt',
                      ),
                    ),
                    value: syncPrompts,
                    onChanged: (v) => _togglePromptsSync(store, node, v),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const ValueKey('node-detail-sync-now-btn'),
                        onPressed: _syncing ? null : () => _syncNow(work, node),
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
              );
            },
          ),

          // Section 4: Engine Built-in Policy, Engine-adapted Effort & Sandbox Network
          Builder(
            builder: (context) {
              final engine = node.codingEngine;
              final modelSpec = resolveWorkModelReasoningSpec(
                settings: settings,
                modelRef: node.defaultModelRef,
                syncStatus: syncStatus,
                syncedProviderIds: syncedProviderIds,
              );
              final availableEfforts = WorkReasoningEffort.availableEffortsFor(
                engineId: engine.id,
                modelId: modelSpec.modelId,
                modelDisplayName: modelSpec.displayName,
                configuredModelLevels: modelSpec.reasoningLevels,
              );
              final effectiveEffort = WorkReasoningEffort.displayEffortForEngine(
                node.defaultReasoningEffort,
                node.defaultExecutionTier,
                engine.id,
              );
              final isMultiAgentActive =
                  engine.supportsMultiAgentSwitch && node.defaultExecutionTier == WorkExecutionTier.ultra;
              final showUltraAccent = effectiveEffort.isUltra || isMultiAgentActive;
              return SettingsGroup(
                index: 4,
                title: t('${engine.shortName} 策略与默认档位', '${engine.shortName} policy & defaults'),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Focus(
                      onFocusChange: (focused) {
                        if (!focused) unawaited(_saveDefaults(work, node));
                      },
                      child: TextField(
                        key: const ValueKey('node-detail-workspace-field'),
                        controller: _workspaceCtrl,
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText: t('默认工作目录', 'Default working directory'),
                          hintText: '/srv/workspace',
                          prefixIcon: const Icon(Icons.folder_open_rounded),
                        ),
                        onSubmitted: (_) => unawaited(_saveDefaults(work, node)),
                      ),
                    ),
                  ),
                  _buildResponsiveDropdownTile(
                    leading: IconBadge(
                      showUltraAccent ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                      color: showUltraAccent ? const Color(0xFFB35F2C) : null,
                    ),
                    title: t('默认模式档位', 'Default level'),
                    subtitle: isMultiAgentActive
                        ? '${t(effectiveEffort.descZh, effectiveEffort.descEn)} · ${engine.multiAgentModeName}'
                        : t(effectiveEffort.descZh, effectiveEffort.descEn),
                    dropdown: MewDropdownButton<WorkReasoningEffort>(
                      key: const ValueKey('node-detail-reasoning-dropdown'),
                      compact: true,
                      title: null,
                      tint: showUltraAccent ? const Color(0xFFB35F2C) : null,
                      value: effectiveEffort,
                      labelOverride: availableEfforts.contains(effectiveEffort) ? null : effectiveEffort.label,
                      options: [
                        for (final effort in availableEfforts)
                          MewDropdownOption<WorkReasoningEffort>(
                            value: effort,
                            label: effort.label,
                            subtitle: t(effort.descZh, effort.descEn),
                            accentColor: effort.isUltra ? const Color(0xFFB35F2C) : null,
                            icon: effort.isUltra ? Icons.auto_awesome_rounded : Icons.bolt_outlined,
                          ),
                      ],
                      onChanged: (effort) => unawaited(
                        _saveNode(
                          work,
                          node.copyWith(
                            defaultReasoningEffort: effort,
                            defaultExecutionTier: engine.supportsMultiAgentSwitch
                                ? node.defaultExecutionTier
                                : effort.impliedExecutionTier,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (engine.supportsMultiAgentSwitch)
                    SwitchListTile(
                      key: const ValueKey('node-detail-ultracode-switch'),
                      secondary: IconBadge(
                        isMultiAgentActive ? Icons.auto_awesome_rounded : Icons.hub_outlined,
                        color: isMultiAgentActive ? const Color(0xFFB35F2C) : null,
                      ),
                      title: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            engine.multiAgentModeName,
                            style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          MewPillBadge(
                            label: engine.isOpenCode ? 'OPENCODE SWARM' : 'MULTI-AGENT',
                            color: isMultiAgentActive ? const Color(0xFFB35F2C) : scheme.onSurfaceVariant,
                            compact: true,
                          ),
                        ],
                      ),
                      subtitle: Text(engine.multiAgentSubtitle(zh: I18n.isZh)),
                      value: isMultiAgentActive,
                      onChanged: (enabled) => unawaited(
                        _saveNode(
                          work,
                          node.copyWith(
                            defaultExecutionTier: enabled ? WorkExecutionTier.ultra : WorkExecutionTier.standard,
                            defaultReasoningEffort: effectiveEffort,
                          ),
                        ),
                      ),
                    ),
                  SwitchListTile(
                    key: const ValueKey('node-detail-sandbox-network-switch'),
                    secondary: const IconBadge(Icons.public_rounded),
                    title: Text(t('允许沙盒联网与实时网页搜索', 'Sandbox network & live web search')),
                    subtitle: Text(
                      t(
                        '默认开启；允许云电脑任务与沙盒命令访问外网及联网搜索',
                        'Enabled by default; allows cloud tasks and sandbox commands to access the network and live web search',
                      ),
                    ),
                    value: node.sandboxNetwork,
                    onChanged: _savingSandboxNetwork ? null : (v) => unawaited(_toggleSandboxNetwork(work, node, v)),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('默认审批策略', 'Default approval policy'),
                          style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        _NodeApprovalPolicyGrid(
                          key: const ValueKey('node-detail-policy-segment'),
                          selected: node.defaultApprovalPolicy,
                          onSelected: (policy) =>
                              unawaited(_saveNode(work, node.copyWith(defaultApprovalPolicy: policy))),
                        ),
                        if (node.defaultApprovalPolicy == WorkApprovalPolicy.fullBypass) ...[
                          const SizedBox(height: 8),
                          Container(
                            key: const ValueKey('node-detail-fullbypass-warning'),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                            decoration: BoxDecoration(
                              color: mew.warning.withValues(alpha: 0.14),
                              borderRadius: MewRadius.rSm,
                              border: Border.all(color: mew.warning.withValues(alpha: 0.45)),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(Icons.warning_amber_rounded, size: 17, color: mew.warning),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    t(
                                      '安全警告：完全放行下所有 L0–L3 操作都将自动执行且不再弹窗确认，请确保该云电脑已做好隔离备份。',
                                      'Warning: Full Bypass executes all L0–L3 actions automatically without prompting. Use only on isolated servers.',
                                    ),
                                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurface, height: 1.38),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),

          // Section 5: Background Notification Webhook Override
          SettingsGroup(
            index: 5,
            title: t('后台提醒 Webhook', 'Background alert webhook'),
            children: [
              SwitchListTile(
                key: const ValueKey('node-detail-webhook-override-switch'),
                secondary: const IconBadge(Icons.notifications_active_outlined),
                title: Text(t('为此节点单独配置 Webhook', 'Override global webhook for this node')),
                subtitle: Text(
                  whOverride != null
                      ? t('当前使用节点专属通道：${whOverride.provider}', 'Using node override: ${whOverride.provider}')
                      : t(
                          settings.work.globalWebhook.configured
                              ? '继承全局提醒（${settings.work.globalWebhook.provider}）'
                              : '继承全局提醒（未配置）',
                          settings.work.globalWebhook.configured
                              ? 'Inheriting global webhook (${settings.work.globalWebhook.provider})'
                              : 'Inheriting global webhook (not configured)',
                        ),
                ),
                value: whOverride != null,
                onChanged: (enabled) {
                  if (enabled) {
                    final base = WorkWebhookConfig.fromSettings(settings.work.globalWebhook).copyWith(enabled: true);
                    _webhookUrlCtrl.text = base.url;
                    _webhookTokenCtrl.text = base.token;
                    _webhookChatIdCtrl.text = base.chatId;
                    unawaited(_saveNode(work, node.copyWith(webhookOverride: base)));
                  } else {
                    unawaited(_saveNode(work, node.copyWith(webhookOverride: null)));
                  }
                },
              ),
              if (whOverride != null) ...[
                _buildResponsiveDropdownTile(
                  title: t('推送通道类型', 'Channel provider'),
                  dropdown: MewDropdownButton<String>(
                    key: const ValueKey('node-detail-webhook-provider-dropdown'),
                    compact: true,
                    title: t('推送通道类型', 'Channel provider'),
                    value: WorkWebhookSettings.supportedProviders.contains(whOverride.provider)
                        ? whOverride.provider
                        : 'bark',
                    options: [
                      for (final p in WorkWebhookSettings.supportedProviders)
                        MewDropdownOption<String>(value: p, label: p.toUpperCase()),
                    ],
                    onChanged: (v) =>
                        unawaited(_saveWebhookOverride(work, node, override: whOverride.copyWith(provider: v))),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) unawaited(_saveWebhookOverride(work, node));
                    },
                    child: TextField(
                      controller: _webhookUrlCtrl,
                      autocorrect: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('Webhook URL', 'Webhook URL'),
                        hintText: 'https://api.day.app/YOUR_KEY',
                      ),
                      onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) unawaited(_saveWebhookOverride(work, node));
                    },
                    child: TextField(
                      controller: _webhookTokenCtrl,
                      obscureText: _obscureWebhookToken,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('密钥 / Bot Token（可选）', 'Secret / Bot Token (optional)'),
                        suffixIcon: IconButton(
                          icon: Icon(_obscureWebhookToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                          onPressed: () => setState(() => _obscureWebhookToken = !_obscureWebhookToken),
                        ),
                      ),
                      onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                    ),
                  ),
                ),
                if (whOverride.provider == 'telegram')
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Focus(
                      onFocusChange: (focused) {
                        if (!focused) unawaited(_saveWebhookOverride(work, node));
                      },
                      child: TextField(
                        controller: _webhookChatIdCtrl,
                        autocorrect: false,
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: 'Telegram Chat ID',
                          hintText: '-1001234567890',
                        ),
                        onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                      ),
                    ),
                  ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('node-detail-test-webhook-btn'),
                    onPressed: _testingWebhook ? null : () => _sendTestWebhook(work, node),
                    icon: _testingWebhook
                        ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.send_rounded, size: 17),
                    label: Text(t('发送测试提醒', 'Send test notification')),
                  ),
                ),
              ),
            ],
          ),

          // Section 6: Danger Zone
          SettingsGroup(
            index: 6,
            title: t('危险区', 'Danger zone'),
            children: [
              ListTile(
                key: const ValueKey('node-detail-wipe-btn'),
                leading: IconBadge(Icons.cleaning_services_rounded, color: scheme.error),
                title: Text(
                  t('一键清空远端密钥与数据（Remote Wipe）', 'Remote wipe secrets & data'),
                  style: TextStyle(color: scheme.error, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(t('立刻擦除服务器上的加密密钥库，适合机器退役或疑似泄露', 'Immediately purge encrypted vault on the server')),
                trailing: _wiping
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.chevron_right_rounded, color: scheme.error),
                onTap: _wiping ? null : () => _remoteWipe(work, node),
              ),
              ListTile(
                key: const ValueKey('node-detail-delete-btn'),
                leading: IconBadge(Icons.delete_outline_rounded, color: scheme.error),
                title: Text(
                  t('删除节点', 'Delete node'),
                  style: TextStyle(color: scheme.error, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(t('从本机移除节点记录与凭据（不影响远端源码仓库）', 'Removes local node entry & stored credentials')),
                onTap: () => _deleteNode(work, node),
              ),
            ],
          ),

          // Footer: Server Deployment Center shortcut
          SettingsGroup(
            index: 7,
            children: [
              ListTile(
                key: const ValueKey('node-detail-install-guide-tile'),
                leading: const IconBadge(Icons.rocket_launch_outlined),
                title: Text(t('打开服务器部署中心', 'Open server deployment center')),
                subtitle: Text(
                  t(
                    'SSH 一键部署、生成手动安装脚本或并排部署其他 Agent',
                    'SSH auto-deploy, manual script, or install another agent side-by-side',
                  ),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openDeployCenter(context, node),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final other in WorkDeployAgent.values.where((a) => a != node.deployAgent))
                      FilledButton.tonalIcon(
                        key: ValueKey('node-detail-deploy-${other.wire}-btn'),
                        style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () => _openDeployCenter(context, node, targetAgent: other),
                        icon: Icon(workDeployAgentIcon(other), size: 15, color: workDeployAgentColor(context, other)),
                        label: Text(
                          t(
                            '并排部署 ${other.displayName} (:${other.defaultPort})',
                            'Deploy ${other.displayName} (:${other.defaultPort})',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildResponsiveDropdownTile({
    Widget? leading,
    required String title,
    String? subtitle,
    required Widget dropdown,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final isNarrow = constraints.maxWidth < 340;
      if (isNarrow) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (leading != null) ...[leading, const SizedBox(width: 12)],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15)),
                        if (subtitle != null && subtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Padding(
                padding: EdgeInsets.only(left: leading != null ? 48 : 0),
                child: dropdown,
              ),
            ],
          ),
        );
      }
      return ListTile(
        leading: leading,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: subtitle != null && subtitle.isNotEmpty
            ? Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis)
            : null,
        trailing: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.50),
          child: dropdown,
        ),
      );
    },
  );

  Widget _buildProviderSyncSubtitle(
    BuildContext context,
    ProviderConfig provider,
    WorkProviderOverride? override, {
    String? deltaBadge,
    bool highlight = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final base = _providerSyncSubtitle(provider, override);
    if (deltaBadge == null || deltaBadge.isEmpty) {
      return Text(base, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    final accent = highlight ? mew.warning : mew.success;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: '$base · '),
          TextSpan(
            text: deltaBadge,
            style: theme.textTheme.bodySmall?.copyWith(color: accent, fontWeight: FontWeight.w600),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
    );
  }

  String _providerSyncSubtitle(ProviderConfig provider, WorkProviderOverride? override) {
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

  String _connectionLabel(WorkConnectionState state, bool onlineFallback) => switch (state) {
    WorkConnectionState.connected => t('在线 (WSS)', 'Online (WSS)'),
    WorkConnectionState.degradedSse => t('在线 (SSE 降级)', 'Online (SSE)'),
    WorkConnectionState.connecting => t('连接中…', 'Connecting…'),
    WorkConnectionState.handshaking => t('握手中…', 'Handshaking…'),
    WorkConnectionState.syncing => t('同步中…', 'Syncing…'),
    WorkConnectionState.reconnecting => t('重连中…', 'Reconnecting…'),
    WorkConnectionState.error => t('连接异常', 'Error'),
    WorkConnectionState.disconnected => onlineFallback ? t('在线', 'Online') : t('离线', 'Offline'),
  };

  String _updateStageLabel(WorkUpdateProgress progress) {
    final ver = _formatCleanVersion(progress.version);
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
}

class _ProviderApiKeyDialog extends StatefulWidget {
  const _ProviderApiKeyDialog({required this.provider, this.remoteInventory, this.work, this.node});

  final ProviderConfig provider;
  final WorkVaultProviderInventory? remoteInventory;
  final WorkAppState? work;
  final WorkNode? node;

  @override
  State<_ProviderApiKeyDialog> createState() => _ProviderApiKeyDialogState();
}

class _ProviderApiKeyDialogState extends State<_ProviderApiKeyDialog> {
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

class _ProviderOverrideDialog extends StatefulWidget {
  const _ProviderOverrideDialog({required this.provider, required this.existing});

  final ProviderConfig provider;
  final WorkProviderOverride existing;

  @override
  State<_ProviderOverrideDialog> createState() => _ProviderOverrideDialogState();
}

class _ProviderOverrideDialogState extends State<_ProviderOverrideDialog> {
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
              hintText: 'http://proxy.internal:7890',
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

class _NodeApprovalPolicyGrid extends StatelessWidget {
  const _NodeApprovalPolicyGrid({super.key, required this.selected, required this.onSelected});

  final WorkApprovalPolicy selected;
  final ValueChanged<WorkApprovalPolicy> onSelected;

  @override
  Widget build(BuildContext context) {
    final items = <(WorkApprovalPolicy, String, IconData, bool)>[
      (WorkApprovalPolicy.plan, t('规划', 'Plan'), Icons.map_outlined, false),
      (WorkApprovalPolicy.ask, t('询问', 'Ask'), Icons.help_outline_rounded, false),
      (WorkApprovalPolicy.sandboxAuto, t('沙箱自动', 'Auto'), Icons.shield_outlined, false),
      (WorkApprovalPolicy.fullBypass, t('完全放行', 'Full Bypass'), Icons.warning_amber_rounded, true),
    ];

    Widget chip((WorkApprovalPolicy, String, IconData, bool) item) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final mew = MewThemeColors.of(context);
      final isSelected = selected == item.$1;
      final accent = item.$4 ? mew.warning : scheme.primary;
      return Expanded(
        child: Material(
          color: isSelected ? accent.withValues(alpha: item.$4 ? 0.16 : 0.12) : scheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: MewRadius.rSm,
            side: BorderSide(color: isSelected ? accent : mew.cardBorder, width: isSelected ? 1.3 : 0.85),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onSelected(item.$1),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(item.$3, size: 16, color: isSelected ? accent : scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      item.$2,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                        color: isSelected ? accent : scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        Row(children: [chip(items[0]), const SizedBox(width: 8), chip(items[1])]),
        const SizedBox(height: 8),
        Row(children: [chip(items[2]), const SizedBox(width: 8), chip(items[3])]),
      ],
    );
  }
}

bool _isCheckFailureStatus(String raw) {
  final s = raw.trim().toLowerCase();
  return s == 'error' || s == 'failed' || s.contains('error') || s.contains('fail');
}

class _VersionStatusHeroBanner extends StatelessWidget {
  const _VersionStatusHeroBanner({
    required this.assessment,
    required this.isOnline,
    required this.hasChecked,
    required this.hasServerUpdate,
    required this.targetVersion,
    required this.currentVersion,
    required this.isTentative,
    required this.isRolledBack,
    required this.packError,
    required this.isRateLimited,
    required this.rateLimitCooldownText,
    required this.lastCheckAtMs,
    required this.showCooldownInline,
    this.onOpenRelease,
  });

  final WorkVersionAssessment assessment;
  final bool isOnline;
  final bool hasChecked;
  final bool hasServerUpdate;
  final String targetVersion;
  final String currentVersion;
  final bool isTentative;
  final bool isRolledBack;
  final String packError;
  final bool isRateLimited;
  final String rateLimitCooldownText;
  final int lastCheckAtMs;
  final bool showCooldownInline;
  final VoidCallback? onOpenRelease;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    final String title;
    final String subtitle;
    final IconData icon;
    final Color accent;
    var showReleaseAction = false;

    if (!isOnline) {
      accent = scheme.onSurfaceVariant;
      icon = Icons.cloud_off_rounded;
      title = t('节点当前离线', 'Node is offline');
      subtitle = t(
        '在线检查、云端热更与 HTTP 离线包 (.tar.gz) 上传均需 mewhubd 可访问；若节点不可达，请使用 SSH 远程维护排查或重启。',
        'Live check, cloud updates, and HTTP .tar.gz upload all require a reachable mewhubd. Use SSH Remote Maintenance when the server is unreachable.',
      );
    } else if (isTentative) {
      accent = mew.warning;
      icon = Icons.hourglass_top_rounded;
      title = t('新版本试运行确认中', 'New version awaiting confirmation');
      subtitle = currentVersion.isNotEmpty
          ? t(
              '当前运行 $currentVersion，守护进程健康检查通过后将自动转为稳定运行。',
              'Running $currentVersion; it will be marked stable once health checks pass.',
            )
          : t('守护进程正在验证新版本稳定性。', 'Daemon is verifying the new release.');
    } else if (isRolledBack) {
      accent = mew.warning;
      icon = Icons.history_rounded;
      title = t('已自动回滚至上一版本', 'Rolled back to previous version');
      subtitle = packError.isNotEmpty
          ? packError
          : (currentVersion.isNotEmpty
                ? t('当前运行 $currentVersion，可检查日志或重新尝试升级。', 'Running $currentVersion. Inspect logs before retrying.')
                : t('上次升级未通过健康检查，已恢复上一可用槽位。', 'Previous slot restored after health check failure.'));
    } else if (hasServerUpdate) {
      accent = mew.warning;
      icon = Icons.system_update_alt_rounded;
      title = targetVersion.isNotEmpty
          ? t('发现新版本 $targetVersion', 'Update available: $targetVersion')
          : t('发现可用更新', 'Update available');
      subtitle = t(
        '支持 A/B 槽位平滑热更，若启动异常将自动回滚至当前版本。',
        'Uses A/B slot hot-swap with automatic rollback if startup health checks fail.',
      );
    } else if (assessment.kind == WorkVersionMismatchKind.clientOutdatedForServer) {
      accent = scheme.primary;
      icon = Icons.info_outline_rounded;
      title = t('建议更新本地 MewHub 客户端', 'Update local MewHub app');
      subtitle = t(assessment.summaryZh, assessment.summaryEn);
      showReleaseAction = onOpenRelease != null;
    } else if (packError.isNotEmpty) {
      accent = scheme.error;
      icon = Icons.error_outline_rounded;
      title = t('上次检查或更新异常', 'Last check or update failed');
      subtitle = packError;
    } else if (isRateLimited) {
      accent = mew.warning;
      icon = Icons.hourglass_bottom_rounded;
      title = t('远端检查暂时受限', 'Remote update check temporarily rate-limited');
      subtitle = showCooldownInline
          ? t('限流冷却 $rateLimitCooldownText 后恢复检查。', 'Cooldown: $rateLimitCooldownText remaining.')
          : t('请稍后重试，或配置 GitHub 镜像加速前缀。', 'Please retry later or configure a mirror prefix.');
    } else if (assessment.isUnchecked && !hasChecked) {
      accent = scheme.onSurfaceVariant;
      icon = Icons.info_outline_rounded;
      title = t('尚未检查远端更新', 'Remote version not checked yet');
      subtitle = t('点击下方“检查更新”获取远端最新发布版本。', 'Tap "Check for updates" below to query the latest release.');
    } else if (assessment.kind == WorkVersionMismatchKind.upToDate && hasChecked) {
      accent = mew.success;
      icon = Icons.check_circle_outline_rounded;
      title = t('当前已是最新版本', 'Server is up to date');
      subtitle = lastCheckAtMs > 0
          ? t(
              '上次检查：${formatDateTime(DateTime.fromMillisecondsSinceEpoch(lastCheckAtMs))}',
              'Last checked: ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(lastCheckAtMs))}',
            )
          : t('服务端已与远端最新版本保持一致。', 'Server matches the latest remote release.');
    } else {
      accent = scheme.onSurfaceVariant;
      icon = Icons.help_outline_rounded;
      title = t('尚未获取服务端版本', 'Server version unavailable');
      subtitle = t('连接节点后点击“检查更新”读取版本状态。', 'Connect and tap "Check for updates" to read version details.');
    }

    return Container(
      key: const ValueKey('node-detail-version-mismatch-banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: dark ? 0.14 : 0.08),
        borderRadius: MewRadius.rMd,
        border: Border.all(color: accent.withValues(alpha: 0.36), width: 0.85),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 19, color: accent),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                        height: 1.25,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                    ),
                    if (showCooldownInline && isRateLimited && hasServerUpdate) ...[
                      const SizedBox(height: 4),
                      Text(
                        t('限流冷却 $rateLimitCooldownText', 'Cooldown $rateLimitCooldownText'),
                        style: theme.textTheme.labelSmall?.copyWith(color: mew.warning, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (showReleaseAction) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: onOpenRelease,
                icon: const Icon(Icons.open_in_new_rounded, size: 15),
                label: Text(t('前往下载新版客户端', 'Download client update')),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _VersionComparisonTile extends StatelessWidget {
  const _VersionComparisonTile({
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
    this.badgeLabel,
    this.badgeColor,
  });

  final String label;
  final String value;
  final IconData icon;
  final Color color;
  final String? badgeLabel;
  final Color? badgeColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: dark ? 0.12 : 0.06),
        borderRadius: MewRadius.rMd,
        border: Border.all(color: color.withValues(alpha: 0.25), width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 11),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'monospace',
                  fontSize: 13,
                ),
              ),
              if (badgeLabel != null && badgeLabel!.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: (badgeColor ?? color).withValues(alpha: dark ? 0.20 : 0.12),
                    borderRadius: MewRadius.rPill,
                  ),
                  child: Text(
                    badgeLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: badgeColor ?? color,
                      fontWeight: FontWeight.w600,
                      fontSize: 10,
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

String _formatCleanVersion(String raw) {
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

String _formatCooldown(int remainingMs) {
  final totalSec = (remainingMs / 1000).ceil().clamp(0, 86400);
  final hours = totalSec ~/ 3600;
  final minutes = (totalSec % 3600) ~/ 60;
  final seconds = totalSec % 60;
  if (hours > 0) return '${hours}h ${minutes}m';
  if (minutes > 0) return '${minutes}m ${seconds.toString().padLeft(2, '0')}s';
  return '${seconds}s';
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

/// Displays cloud multi-device key pool counts, local-vs-cloud fingerprint overlap,
/// and per-provider masked key chips with contributor counts.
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
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconBadge(Icons.layers_outlined, color: scheme.primary, size: 32, iconSize: 17),
              const SizedBox(width: 10),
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
                    Text(
                      currentStatus != null
                          ? t(
                              '云端 ${currentStatus.totalKeyCount} 个唯一密钥 · ${currentStatus.deviceCount} 台设备 · rev #${currentStatus.revision}',
                              '${currentStatus.totalKeyCount} unique key(s) · ${currentStatus.deviceCount} device(s) · rev #${currentStatus.revision}',
                            )
                          : t('连接节点后自动拉取指纹库存，或点击刷新', 'Connect or tap refresh to load key fingerprints'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (onRefresh != null)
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
          ),
          if (currentOverlap != null) ...[
            const SizedBox(height: 10),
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
            const SizedBox(height: 6),
            Text(
              t(
                '重复去重 ${currentOverlap.duplicateOnCloudKeys} · 待新增 ${currentOverlap.newKeysToAdd} · '
                    '其他设备保留 ${currentOverlap.otherDeviceOnlyKeys} · 合并共 ${currentOverlap.projectedTotalKeys}',
                'Dedup ${currentOverlap.duplicateOnCloudKeys} · New ${currentOverlap.newKeysToAdd} · '
                    'Others ${currentOverlap.otherDeviceOnlyKeys} · Total ${currentOverlap.projectedTotalKeys}',
              ),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          if (currentStatus != null && currentStatus.providers.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Divider(height: 1),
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
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (provider.aliasIds.isNotEmpty)
              MewPillBadge(
                label: t('+${provider.aliasIds.length} 别名', '+${provider.aliasIds.length} alias'),
                color: scheme.secondary,
                compact: true,
              ),
            if (provider.sourceDevices.isNotEmpty)
              MewPillBadge(
                label: t('${provider.sourceDevices.length} 台设备贡献', '${provider.sourceDevices.length} dev'),
                color: scheme.primary,
                compact: true,
              ),
          ],
        ),
        const SizedBox(height: 5),
        Wrap(
          spacing: 6,
          runSpacing: 5,
          children: [
            if (provider.maskedKeys.isNotEmpty)
              for (final mask in provider.maskedKeys)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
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
