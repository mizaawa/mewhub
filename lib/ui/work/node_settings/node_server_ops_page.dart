import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/i18n.dart';
import '../../../core/release_update.dart';
import '../../../core/util.dart';
import '../../../work/work.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/mew_dropdown.dart';
import '../../widgets/motion.dart';
import '../work_node_metrics_card.dart';
import '../work_ssh_deploy_sheet.dart';
import 'node_settings_shared.dart';

/// Secondary sub-page for live host telemetry, WorkPack version management,
/// live/offline upgrades, rollback, auto-update policy, SSH maintenance, and
/// side-by-side agent deployment.
class NodeServerOpsPage extends StatefulWidget {
  const NodeServerOpsPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeServerOpsPage> createState() => _NodeServerOpsPageState();
}

class _NodeServerOpsPageState extends State<NodeServerOpsPage> {
  final TextEditingController _policyMirrorCtrl = TextEditingController();

  bool _checkingUpdate = false;
  bool _upgrading = false;
  bool _uploadingPack = false;
  bool _rollingBack = false;
  WorkUpdatePolicy _updatePolicy = const WorkUpdatePolicy();
  bool _policyLoading = false;
  bool _policySaving = false;
  bool _policyUnsupported = false;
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

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _policyMirrorCtrl.removeListener(_onPolicyMirrorChanged);
    _policyMirrorCtrl.dispose();
    super.dispose();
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
      final curClean = formatCleanNodeVersion(
        status.currentVersion.isNotEmpty ? status.currentVersion : node.packVersion,
      );
      final cloudClean = formatCleanNodeVersion(status.availableVersion);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final checkStatusRaw = status.lastCheckStatus.trim().toLowerCase();
      final isRateLimited = status.rateLimitedUntilMs > nowMs || checkStatusRaw.contains('rate_limit');
      final isCheckError = status.lastError.trim().isNotEmpty || isCheckFailureStatus(checkStatusRaw);
      if (status.hasUpdate && cloudClean.isNotEmpty) {
        toast(
          context,
          t(
            '发现新版本：$cloudClean（当前 ${curClean.isEmpty ? '未知' : curClean}）',
            'Update available: $cloudClean (current ${curClean.isEmpty ? 'unknown' : curClean})',
          ),
        );
      } else if (isRateLimited) {
        final remaining = status.rateLimitedUntilMs > nowMs
            ? formatNodeCooldown(status.rateLimitedUntilMs - nowMs)
            : '';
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
      final cleanVer = formatCleanNodeVersion(outcome.version.isNotEmpty ? outcome.version : node.packVersion);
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
    final cleanTarget = formatCleanNodeVersion(targetVersion);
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

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('版本更新与服务运维', 'Updates & Server Ops'));
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final palette = NodeSettingsPalette.of(context);

    final connState = work.connectionStateFor(node.id);
    final isOnline = isWorkNodeOnline(node, connState);
    final packStatus = work.packStatusFor(node.id);
    final updateProgress = work.updateProgressFor(node.id);
    final assessment = work.versionStatusFor(node.id);
    final deployAgent = node.deployAgent;
    final agentColor = workDeployAgentColor(context, deployAgent);
    final agentIcon = workDeployAgentIcon(deployAgent);

    final rawServerVer = (packStatus != null && packStatus.currentVersion.isNotEmpty)
        ? packStatus.currentVersion
        : node.packVersion;
    final rawCloudVer = (packStatus != null && packStatus.availableVersion.isNotEmpty)
        ? packStatus.availableVersion
        : (node.availablePackVersion ?? '');
    final currentPackVer = formatCleanNodeVersion(rawServerVer);
    final cloudPackVer = formatCleanNodeVersion(rawCloudVer);
    final currentCliVer = nodeAgentCliVersion(node, packStatus);
    final rawAvailBadge = (packStatus != null && packStatus.hasUpdate)
        ? formatCleanNodeVersion(packStatus.availableVersion)
        : (node.hasPackUpdate ? formatCleanNodeVersion(node.availablePackVersion ?? '') : '');
    final availPackVer = rawAvailBadge.isNotEmpty ? rawAvailBadge : null;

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
              ? formatCleanNodeVersion(assessment.cloudVersion)
              : formatCleanNodeVersion(assessment.clientVersion));

    final isPackUpgradingState =
        packStatus != null &&
        const {'downloading', 'verifying', 'installing', 'switching', 'staged', 'upgrading'}.contains(packStatus.state);
    final isProgressActive = updateProgress != null && updateProgress.stage != 'idle' && !updateProgress.isTerminal;
    final isBusy = _upgrading || _uploadingPack || _rollingBack || isPackUpgradingState || isProgressActive;
    final isTentative = packStatus?.tentative == true;
    final isRolledBack =
        (updateProgress != null && updateProgress.stage == 'rolled_back') || (packStatus?.state == 'rolled_back');
    final isSuccessProgress = updateProgress != null && updateProgress.isSuccess;
    final isErrorProgress = updateProgress != null && updateProgress.isFailure;
    final hasProgressCard = updateProgress != null && updateProgress.stage != 'idle';
    final packHasError = (packStatus?.lastError.trim().isNotEmpty ?? false) || (packStatus?.state == 'failed');
    final prevVersion = packStatus?.previousVersion.trim() ?? '';
    final canRollback = prevVersion.isNotEmpty;
    final cleanPrevVer = prevVersion.isNotEmpty ? formatCleanNodeVersion(prevVersion) : '';
    final cleanProgVer = updateProgress != null ? formatCleanNodeVersion(updateProgress.version) : '';

    final checkStatusRaw = packStatus?.lastCheckStatus.trim().toLowerCase() ?? '';
    final checkRateLimited = isRateLimited || checkStatusRaw.contains('rate_limit');
    final checkFailed = isCheckFailureStatus(checkStatusRaw) && !checkRateLimited;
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
        t('限流冷却 ${formatNodeCooldown(rateLimitedMs - nowMs)}', 'Cooldown ${formatNodeCooldown(rateLimitedMs - nowMs)}'),
      if (!effectivePolicy.autoCheckEnabled) t('定时自动检查已关闭', 'Scheduled auto-check disabled'),
    ];

    return Scaffold(
      appBar: AppBar(title: Text(t('版本更新与服务运维', 'Updates & Server Ops'))),
      body: NodeSettingsScrollView(
        children: [
          // Section 1: Live Remote Telemetry
          EntranceFx(
            index: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: WorkNodeMetricsCard(nodeId: node.id),
            ),
          ),

          // Section 2: Version Management & Hot-Swap Updates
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
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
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
                      rateLimitCooldownText: isRateLimited ? formatNodeCooldown(rateLimitedMs - nowMs) : '',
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
                          color: hasServerUpdate && assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient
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
                          return IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(child: tileServer),
                                const SizedBox(width: 8),
                                Expanded(child: tileRemote),
                                const SizedBox(width: 8),
                                Expanded(child: tileCli),
                              ],
                            ),
                          );
                        }
                        if (w >= 300) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              IntrinsicHeight(
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(child: tileServer),
                                    const SizedBox(width: 8),
                                    Expanded(child: tileRemote),
                                  ],
                                ),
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
                              ? scheme.error.withValues(alpha: theme.brightness == Brightness.dark ? 0.14 : 0.08)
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
                                        ? nodeUpdateStageLabel(updateProgress)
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
                                          : t('更新过程中发生错误，请重试。', 'An error occurred during update. Please retry.')),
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
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (hasServerUpdate) ...[
                          FilledButton.icon(
                            key: const ValueKey('node-detail-remote-upgrade-btn'),
                            onPressed: (isBusy || !isOnline)
                                ? null
                                : () => unawaited(_triggerRemoteUpgrade(work, node, force: false)),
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
                                : () => unawaited(_checkPackUpdate(work, node)),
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
                                : () => unawaited(_checkPackUpdate(work, node)),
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
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('node-detail-offline-upload-btn'),
                          style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: isBusy ? null : () => unawaited(_uploadOfflineWorkPack(work, node)),
                          icon: _uploadingPack
                              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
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
                                : () => unawaited(_rollbackPack(work, node, targetVersion: prevVersion)),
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
                              : () => unawaited(_confirmForceReinstall(work, node, currentPackVer)),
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

          // Section 3: Auto-Update Policy
          SettingsGroup(
            index: 2,
            title: t('自动更新策略', 'Auto-update policy'),
            dividerIndent: 66,
            footer: _policyUnsupported || footerParts.isEmpty ? null : footerParts.join(' · '),
            children: [
              if (_policyUnsupported)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    t(
                      '当前远端节点暂不支持自动更新策略接口，升级至新版 WorkPack 后可开启定时检查与空闲静默更新。',
                      'This node does not expose the auto-update policy API yet. Upgrade WorkPack to enable scheduled checks.',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                  ),
                )
              else ...[
                SwitchListTile(
                  key: const ValueKey('node-policy-auto-check-switch'),
                  secondary: IconBadge(Icons.schedule_rounded, color: palette.primary),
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
                  secondary: IconBadge(Icons.auto_mode_rounded, color: palette.teal),
                  title: Text(t('空闲时自动静默更新', 'Auto-apply silently when idle')),
                  subtitle: Text(t('仅在活跃任务数为 0 时自动切换并重启', 'Applies only when 0 active tasks are running')),
                  value: effectivePolicy.autoCheckEnabled && effectivePolicy.autoApplyEnabled,
                  onChanged: (_policySaving || !effectivePolicy.autoCheckEnabled)
                      ? null
                      : (enabled) =>
                            unawaited(_saveUpdatePolicy(work, effectivePolicy.copyWith(autoApplyEnabled: enabled))),
                ),
                NodeResponsiveDropdownRow(
                  leading: IconBadge(Icons.timer_outlined, color: palette.cerulean),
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
                NodeResponsiveDropdownRow(
                  leading: IconBadge(Icons.alt_route_rounded, color: palette.indigo),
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
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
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
                                  _saveUpdatePolicy(work, effectivePolicy.copyWith(mirrorPrefix: raw), notify: true),
                                );
                              },
                        child: _policySaving
                            ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                            : Text(t('保存', 'Save')),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),

          // Section 4: SSH Maintenance & Multi-Agent Deployment
          SettingsGroup(
            index: 3,
            title: t('维护与多引擎并排部署', 'Maintenance & side-by-side deploy'),
            dividerIndent: 66,
            children: [
              NodeNavTile(
                key: const ValueKey('node-ops-ssh-maint-tile'),
                icon: Icons.terminal_rounded,
                color: palette.primary,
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
              NodeNavTile(
                key: const ValueKey('node-ops-install-guide-tile'),
                icon: Icons.rocket_launch_outlined,
                color: palette.amber,
                title: t('打开服务器部署中心', 'Open server deployment center'),
                subtitle: t(
                  'SSH 一键部署、生成手动安装脚本或并排部署其他 Agent',
                  'SSH auto-deploy, manual script, or install another agent side-by-side',
                ),
                onTap: () => openNodeDeployCenter(context, node),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final other in WorkDeployAgent.values.where((a) => a != node.deployAgent))
                      FilledButton.tonalIcon(
                        key: ValueKey('node-detail-deploy-${other.wire}-btn'),
                        style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () => openNodeDeployCenter(context, node, targetAgent: other),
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
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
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
          const SizedBox(height: 6),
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
