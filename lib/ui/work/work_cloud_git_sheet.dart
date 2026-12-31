import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/motion.dart';
import 'github_settings_page.dart';
import 'work_install_guide_card.dart';
import 'work_ssh_deploy_sheet.dart';

/// Opens the full-screen Cloud PC Git & GitHub configuration page for [nodeId].
Future<void> openWorkCloudGitConfigPage(BuildContext context, {required String nodeId}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => WorkCloudGitConfigPage(nodeId: nodeId)));
}

/// Full-screen page for inspecting cloud `git` / `gh` availability, importing
/// local GitHub PATs, persisting encrypted cloud Git credentials, and running
/// live 4-stage connectivity diagnostics.
class WorkCloudGitConfigPage extends StatefulWidget {
  const WorkCloudGitConfigPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<WorkCloudGitConfigPage> createState() => _WorkCloudGitConfigPageState();
}

class _WorkCloudGitConfigPageState extends State<WorkCloudGitConfigPage> {
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _authorCtrl = TextEditingController();
  final TextEditingController _emailCtrl = TextEditingController();

  WorkNodeGitConfig? _config;
  WorkNodeGitCheckResult? _checkResult;

  bool _hydratedForm = false;
  bool _loading = false;
  bool _unsupported = false;
  bool _offline = false;
  bool _checking = false;
  bool _installing = false;
  bool _saving = false;
  bool _importing = false;
  bool _clearing = false;
  bool _upgrading = false;
  bool _obscureToken = true;
  bool _preferHttps = true;
  bool _configureGhCli = true;

  String _localToken = '';
  String? _loadError;
  String? _saveError;
  String? _installError;
  String? _installOutput;
  String? _installManualCmd;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_loadLocalToken());
      unawaited(_loadConfig());
    });
  }

  @override
  void dispose() {
    _tokenCtrl.dispose();
    _authorCtrl.dispose();
    _emailCtrl.dispose();
    super.dispose();
  }

  WorkNode? _findNode(WorkAppState? work) {
    if (work == null) return null;
    for (final n in work.nodes) {
      if (n.id == widget.nodeId) return n;
    }
    return null;
  }

  bool _isNotFoundError(Object err) => err is ApiException && (err.status == 404 || err.status == 405);

  Future<void> _loadLocalToken() async {
    final store = maybeReadSettingsStore(context);
    if (store == null) return;
    final token = (await store.getGithubToken()).trim();
    if (!mounted) return;
    setState(() => _localToken = token);
  }

  void _applyConfigToForm(WorkNodeGitConfig cfg, {bool force = false}) {
    if (!_hydratedForm || force) {
      _hydratedForm = true;
      _authorCtrl.text = cfg.authorName;
      _emailCtrl.text = cfg.email;
      _preferHttps = cfg.preferHttps;
      _configureGhCli = cfg.configureGhCli;
    }
  }

  Future<WorkTransportClient?> _resolveTransport({bool reconnectIfMissing = false}) async {
    final work = maybeReadWorkState(context);
    if (work == null) return null;
    var transport = work.transportForNode(widget.nodeId);
    if (transport == null && reconnectIfMissing) {
      await work.connectNode(widget.nodeId);
      transport = work.transportForNode(widget.nodeId);
    }
    return transport;
  }

  Future<void> _loadConfig({bool reconnectIfMissing = false, bool forceForm = false}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _loadError = null;
      _unsupported = false;
      _offline = false;
    });
    try {
      final transport = await _resolveTransport(reconnectIfMissing: reconnectIfMissing);
      if (!mounted) return;
      if (transport == null) {
        setState(() => _offline = true);
        return;
      }
      final cfg = await transport.getNodeGitConfig();
      if (!mounted) return;
      setState(() {
        _config = cfg;
        _unsupported = false;
        _offline = false;
        _applyConfigToForm(cfg, force: forceForm);
      });
    } catch (e) {
      if (!mounted) return;
      if (_isNotFoundError(e)) {
        setState(() => _unsupported = true);
      } else {
        setState(() => _loadError = '$e');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _upgradeServer() async {
    final work = maybeReadWorkState(context);
    if (work == null || _upgrading) return;
    setState(() => _upgrading = true);
    try {
      await work.triggerNodeUpgrade(widget.nodeId, force: false);
      if (!mounted) return;
      final outcome = work.lastUpgradeOutcomeFor(widget.nodeId);
      if (outcome?.status == WorkUpgradeOutcomeStatus.alreadyUpToDate) {
        final ver = formatCleanWorkVersion(outcome?.version ?? '');
        toast(
          context,
          ver.isNotEmpty
              ? t('当前服务端已是最新版本 ($ver)', 'Server is already up to date ($ver)')
              : t('当前服务端已是最新版本', 'Server is already up to date'),
        );
      } else if (outcome?.status == WorkUpgradeOutcomeStatus.failed) {
        final msg = outcome!.error.isNotEmpty ? outcome.error : outcome.message;
        toast(context, t('更新服务器失败：$msg', 'Upgrade failed: $msg'), error: true);
      } else {
        toast(context, t('已下发服务器更新，完成后将自动重试加载', 'Server upgrade started — retrying'));
      }
      await _loadConfig(reconnectIfMissing: true, forceForm: true);
    } catch (e) {
      if (mounted) toast(context, t('更新服务器失败：$e', 'Upgrade failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _upgrading = false);
    }
  }

  Future<void> _runCheck({String? candidateToken}) async {
    if (_checking) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _checking = true;
      if (candidateToken == null) _saveError = null;
    });
    try {
      final transport = await _resolveTransport();
      if (!mounted) return;
      if (transport == null) {
        toast(context, t('当前节点尚未连接', 'Node is not connected'), error: true);
        return;
      }
      final trimmed = candidateToken?.trim();
      final result = await transport.checkNodeGitConfig(
        candidateToken: (trimmed != null && trimmed.isNotEmpty) ? trimmed : null,
      );
      if (!mounted) return;
      setState(() {
        _checkResult = result;
        if (result.config != null) {
          _config = result.config;
        }
      });
      toast(
        context,
        result.summary.trim().isNotEmpty
            ? result.summary
            : (result.ok ? t('全面检测通过', 'All checks passed') : t('检测发现需要处理的项', 'Diagnostics found issues')),
        error: !result.ok,
      );
    } catch (e) {
      if (!mounted) return;
      if (_isNotFoundError(e)) {
        setState(() => _unsupported = true);
      } else {
        toast(context, t('检测失败：$e', 'Check failed: $e'), error: true);
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _installGit() async {
    if (_installing) return;
    setState(() {
      _installing = true;
      _installError = null;
      _installOutput = null;
      _installManualCmd = null;
    });
    try {
      final transport = await _resolveTransport();
      if (!mounted) return;
      if (transport == null) {
        toast(context, t('当前节点尚未连接', 'Node is not connected'), error: true);
        return;
      }
      final res = await transport.installNodeGit();
      if (!mounted) return;
      final ok = asBool(res['ok']);
      final output = asStr(res['output']).trim();
      final manualCmd = asStr(res['manual_command']).trim();
      final rawCfg = asMapOrNull(res['config']);
      setState(() {
        if (rawCfg != null && rawCfg.isNotEmpty) {
          _config = WorkNodeGitConfig.fromJson(rawCfg);
        }
        _installOutput = output.isNotEmpty ? output : null;
        _installManualCmd = manualCmd.isNotEmpty ? manualCmd : null;
        if (!ok) {
          _installError = output.isNotEmpty ? output : t('未能自动安装 Git，请查看下方手动命令', 'Could not auto-install Git.');
        }
      });
      if (ok) {
        final ver = asStr(res['git_version']).trim();
        toast(
          context,
          ver.isNotEmpty
              ? t('云电脑 Git 已就绪（$ver）', 'Git is ready ($ver)')
              : t('云电脑 Git 已安装成功', 'Git installed successfully'),
        );
        if (rawCfg == null || rawCfg.isEmpty) {
          await _loadConfig();
        }
      } else {
        toast(context, t('自动安装 Git 未成功', 'Git auto-install did not complete'), error: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _installError = '$e');
      toast(context, t('安装 Git 失败：$e', 'Failed to install Git: $e'), error: true);
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _pasteToken() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      toast(context, t('剪贴板为空', 'Clipboard is empty'), error: true);
      return;
    }
    setState(() {
      _tokenCtrl.text = raw;
      _saveError = null;
    });
    toast(context, t('已粘贴 GitHub Token', 'Pasted GitHub token'));
  }

  Future<void> _importLocalToken() async {
    if (_importing || _localToken.isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _importing = true;
      _saveError = null;
    });
    try {
      final transport = await _resolveTransport();
      if (!mounted) return;
      if (transport == null) {
        toast(context, t('当前节点尚未连接', 'Node is not connected'), error: true);
        return;
      }
      final author = _authorCtrl.text.trim();
      final email = _emailCtrl.text.trim();
      final updated = await transport.updateNodeGitConfig(
        token: _localToken,
        authorName: author.isNotEmpty ? author : null,
        email: email.isNotEmpty ? email : null,
        preferHttps: _preferHttps,
        configureGhCli: _configureGhCli,
        verify: true,
        allowUnverified: false,
      );
      if (!mounted) return;
      setState(() {
        _config = updated;
        _applyConfigToForm(updated, force: true);
        _saveError = null;
      });
      unawaited(HapticFeedback.mediumImpact());
      toast(
        context,
        updated.effectiveLogin.isNotEmpty
            ? t('已导入并验证 @${updated.effectiveLogin}', 'Imported & verified @${updated.effectiveLogin}')
            : t('已导入并写入云电脑', 'Imported & saved to cloud server'),
      );
    } catch (e) {
      if (!mounted) return;
      final msg = e is ApiException ? e.message : '$e';
      setState(() => _saveError = msg);
      toast(context, t('导入失败：$msg', 'Import failed: $msg'), error: true);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _saveForm() async {
    if (_saving) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final tokenInput = _tokenCtrl.text.trim();
    final hasExisting = _config?.hasToken ?? false;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final transport = await _resolveTransport();
      if (!mounted) return;
      if (transport == null) {
        toast(context, t('当前节点尚未连接', 'Node is not connected'), error: true);
        return;
      }
      final updated = await transport.updateNodeGitConfig(
        token: tokenInput.isNotEmpty ? tokenInput : null,
        keepExistingToken: tokenInput.isEmpty && hasExisting,
        authorName: _authorCtrl.text.trim(),
        email: _emailCtrl.text.trim(),
        preferHttps: _preferHttps,
        configureGhCli: _configureGhCli,
        verify: tokenInput.isNotEmpty,
        allowUnverified: false,
      );
      if (!mounted) return;
      setState(() {
        _config = updated;
        _applyConfigToForm(updated, force: true);
        if (tokenInput.isNotEmpty) {
          _tokenCtrl.clear();
        }
        _saveError = null;
      });
      unawaited(HapticFeedback.mediumImpact());
      toast(
        context,
        tokenInput.isNotEmpty
            ? (updated.effectiveLogin.isNotEmpty
                  ? t('已验证并保存：@${updated.effectiveLogin}', 'Verified & saved: @${updated.effectiveLogin}')
                  : t('已验证并保存至云电脑', 'Verified & saved to cloud server'))
            : t('云端 Git 配置已更新', 'Cloud Git config updated'),
      );
    } catch (e) {
      if (!mounted) return;
      if (_isNotFoundError(e)) {
        setState(() => _unsupported = true);
      } else {
        final msg = e is ApiException ? e.message : '$e';
        setState(() => _saveError = msg);
        toast(context, t('保存失败：$msg', 'Save failed: $msg'), error: true);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearCloudCredentials() async {
    if (_clearing) return;
    final ok = await confirm(
      context,
      t('清除云端 GitHub 凭据？', 'Clear cloud GitHub credentials?'),
      message: t(
        '将从云电脑 Vault 及所有设备同步桶中清除 GitHub Token，并移除隔离目录中的凭据文件，确保不会自动恢复。',
        'Removes the GitHub PAT from the cloud vault and all device sync buckets so it will not resurrect.',
      ),
      ok: t('清除凭据', 'Clear credentials'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _clearing = true;
      _saveError = null;
    });
    try {
      final transport = await _resolveTransport();
      if (!mounted) return;
      if (transport == null) {
        toast(context, t('当前节点尚未连接', 'Node is not connected'), error: true);
        return;
      }
      final updated = await transport.clearNodeGitConfig();
      if (!mounted) return;
      setState(() {
        _config = updated;
        _checkResult = null;
        _tokenCtrl.clear();
        _applyConfigToForm(updated, force: true);
      });
      toast(context, t('已清除云端 GitHub 凭据', 'Cloud GitHub credentials cleared'));
    } catch (e) {
      if (mounted) toast(context, t('清除失败：$e', 'Clear failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  Future<void> _openLocalGitHubSettings() async {
    await Navigator.of(context).pushNamed('/work/github');
    if (mounted) {
      unawaited(_loadLocalToken());
    }
  }

  String _cleanVersion(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final match = RegExp(r'\d+\.\d+(?:\.\d+)*').firstMatch(trimmed);
    return match != null ? 'v${match.group(0)}' : trimmed;
  }

  String _tokenKindLabel(String kind) => switch (kind.trim().toLowerCase()) {
    'fine_grained' => 'Fine-grained',
    'classic' => 'Classic',
    'oauth' => 'OAuth',
    'server' => 'App/Server',
    'custom' => t('自定义', 'Custom'),
    _ => kind,
  };

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = maybeReadSettingsStore(context);
    final node = _findNode(work);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final localUsername = (store?.value.work.githubUsername ?? '').trim();

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('云电脑 Git 与 GitHub', 'Cloud Git & GitHub'), maxLines: 1, overflow: TextOverflow.ellipsis),
            if (node != null && node.name.trim().isNotEmpty)
              Text(
                node.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: t('刷新', 'Refresh'),
            icon: _loading
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded),
            onPressed: _loading ? null : () => unawaited(_loadConfig()),
          ),
        ],
      ),
      body: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.fromLTRB(16, 10, 16, 36 + MediaQuery.paddingOf(context).bottom),
        children: [
          MewReadableColumn(
            maxWidth: 720,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_loading && _config == null && !_unsupported && !_offline && _loadError == null)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 64),
                    child: Center(child: CircularProgressIndicator(strokeWidth: 2.2)),
                  )
                else if (_unsupported)
                  _buildUnsupportedCard(context, scheme, mew, theme)
                else if (_offline)
                  _buildOfflineCard(context, scheme, theme)
                else if (_loadError != null && _config == null)
                  _buildLoadErrorCard(context, scheme, theme)
                else ...[
                  EntranceFx(index: 0, child: _buildInfoBanner(context, scheme, mew, theme, dark)),
                  const SizedBox(height: 12),
                  EntranceFx(index: 1, child: _buildHealthCard(context, scheme, mew, theme, dark)),
                  const SizedBox(height: 12),
                  EntranceFx(index: 2, child: _buildLocalImportCard(context, scheme, mew, theme, dark, localUsername)),
                  const SizedBox(height: 12),
                  EntranceFx(index: 3, child: _buildCredentialsCard(context, scheme, mew, theme, dark)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUnsupportedCard(BuildContext context, ColorScheme scheme, MewThemeColors mew, ThemeData theme) {
    return MewCard(
      padding: const EdgeInsets.all(18),
      borderRadius: MewRadius.rLg,
      borderColor: mew.warning.withValues(alpha: 0.45),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconBadge(Icons.upgrade_rounded, color: mew.warning),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  t('当前服务端暂不支持云端 Git 管理', 'Server upgrade required for Cloud Git'),
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            t(
              '该云电脑运行的是旧版 mewhubd（未提供 /api/v1/node/git 接口）。升级至 v2.9.3 及以上版本后，即可在此统一管理云端 GitHub 令牌、提交身份、自动安装 Git 与四阶段连通性检测。',
              'This server runs an older mewhubd without /api/v1/node/git. Upgrade to v2.9.3+ to manage cloud GitHub tokens, commit identity, automatic Git installation, and diagnostics here.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.48),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: _upgrading ? null : () => unawaited(_upgradeServer()),
                icon: _upgrading
                    ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.upgrade_rounded, size: 17),
                label: Text(_upgrading ? t('正在更新…', 'Upgrading…') : t('立即更新服务器', 'Upgrade server now')),
              ),
              OutlinedButton.icon(
                onPressed: () => unawaited(_loadConfig(reconnectIfMissing: true)),
                icon: const Icon(Icons.refresh_rounded, size: 17),
                label: Text(t('重试检测', 'Retry')),
              ),
              TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('返回', 'Go back'))),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineCard(BuildContext context, ColorScheme scheme, ThemeData theme) {
    return MewCard(
      padding: const EdgeInsets.all(18),
      borderRadius: MewRadius.rLg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconBadge(Icons.cloud_off_rounded, color: scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  t('尚未连接到云电脑节点', 'Cloud node not connected'),
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            t(
              '建立连接后即可读取云端 Git 环境状态与保存 GitHub 凭据。',
              'Connect to this node to inspect Git status and manage credentials.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: _loading ? null : () => unawaited(_loadConfig(reconnectIfMissing: true)),
            icon: const Icon(Icons.refresh_rounded, size: 17),
            label: Text(t('连接并加载', 'Connect & load')),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadErrorCard(BuildContext context, ColorScheme scheme, ThemeData theme) {
    return MewCard(
      padding: const EdgeInsets.all(18),
      borderRadius: MewRadius.rLg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconBadge(Icons.error_outline_rounded, color: scheme.error),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  t('加载云端 Git 配置失败', 'Failed to load Cloud Git config'),
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          WorkDeployErrorBox(message: _loadError ?? ''),
          const SizedBox(height: 14),
          OutlinedButton.icon(
            onPressed: () => unawaited(_loadConfig(reconnectIfMissing: true)),
            icon: const Icon(Icons.refresh_rounded, size: 17),
            label: Text(t('重试', 'Retry')),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoBanner(BuildContext context, ColorScheme scheme, MewThemeColors mew, ThemeData theme, bool dark) {
    final isolationDir = _config?.isolationDir.trim() ?? '';
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: mew.accentSoft,
        borderRadius: MewRadius.rLg,
        border: Border.all(color: scheme.primary.withValues(alpha: dark ? 0.28 : 0.18), width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.enhanced_encryption_outlined, size: 18, color: scheme.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('云端加密共享 · 实例级隔离', 'Encrypted cloud vault · Instance-isolated'),
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      t(
                        '令牌与提交身份加密保存在云电脑 Vault 中，所有登录该云电脑的手机与桌面端自动共享。凭据仅写入当前 Agent 的隔离目录，不会污染全局 ~/.gitconfig，多个 Agent 同机运行互不干扰。',
                        'Stored encrypted in the Cloud PC vault and shared across every paired phone and desktop. Credentials stay inside this agent instance directory without touching ~/.gitconfig, so multiple agents on one server never collide.',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.46),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (isolationDir.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: mew.cardSurface.withValues(alpha: dark ? 0.7 : 0.85),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: mew.subtleBorder, width: 0.8),
              ),
              child: Row(
                children: [
                  Icon(Icons.folder_outlined, size: 14, color: scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      isolationDir,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHealthCard(BuildContext context, ColorScheme scheme, MewThemeColors mew, ThemeData theme, bool dark) {
    final cfg = _config;
    final gitReady = cfg?.gitInstalled ?? false;
    final gitVer = _cleanVersion(cfg?.gitVersion ?? '');
    final ghReady = cfg?.ghInstalled ?? false;
    final ghVer = _cleanVersion(cfg?.ghVersion ?? '');
    final hasIdentity = (cfg != null && (cfg.authorName.trim().isNotEmpty || cfg.email.trim().isNotEmpty));
    final identityValue = hasIdentity
        ? [
            if (cfg.authorName.trim().isNotEmpty) cfg.authorName.trim(),
            if (cfg.email.trim().isNotEmpty) '<${cfg.email.trim()}>',
          ].join(' ')
        : t('未配置', 'Not set');

    final Color tokenColor;
    final String tokenValue;
    if (cfg == null || !cfg.hasToken) {
      tokenColor = scheme.onSurfaceVariant;
      tokenValue = t('未配置', 'Not configured');
    } else if (cfg.tokenValid == false) {
      tokenColor = scheme.error;
      tokenValue = t('已失效 / 过期', 'Invalid / expired');
    } else if (cfg.tokenValid == true) {
      tokenColor = mew.success;
      tokenValue = cfg.tokenExpiresAt.trim().isNotEmpty
          ? t('有效 · 至 ${cfg.tokenExpiresAt.trim()}', 'Valid · exp ${cfg.tokenExpiresAt.trim()}')
          : t('验证有效', 'Verified valid');
    } else {
      tokenColor = mew.warning;
      tokenValue = t('已保存（待检测）', 'Saved (unverified)');
    }

    final tiles = [
      _EnvStatusTile(
        icon: Icons.account_tree_outlined,
        label: 'Git',
        value: gitReady
            ? (gitVer.isNotEmpty ? t('Git 已就绪 $gitVer', 'Ready $gitVer') : t('Git 已就绪', 'Ready'))
            : t('未检测到 Git', 'Not installed'),
        color: gitReady ? mew.success : scheme.error,
      ),
      _EnvStatusTile(
        icon: Icons.terminal_rounded,
        label: 'gh CLI',
        value: ghReady
            ? (ghVer.isNotEmpty ? t('已安装 $ghVer', 'Installed $ghVer') : t('已安装', 'Installed'))
            : t('未安装（可选）', 'Not installed'),
        color: ghReady ? mew.success : scheme.onSurfaceVariant,
      ),
      _EnvStatusTile(
        icon: Icons.badge_outlined,
        label: t('Git 身份', 'Identity'),
        value: identityValue,
        color: hasIdentity ? scheme.primary : scheme.onSurfaceVariant,
      ),
      _EnvStatusTile(
        icon: cfg?.tokenValid == false ? Icons.gpp_bad_outlined : Icons.verified_user_outlined,
        label: t('Token 状态', 'Token status'),
        value: tokenValue,
        color: tokenColor,
      ),
    ];

    return MewCard(
      padding: const EdgeInsets.all(16),
      borderRadius: MewRadius.rLg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(
                gitReady && (cfg?.tokenValid != false) ? Icons.health_and_safety_outlined : Icons.warning_amber_rounded,
                color: gitReady && (cfg?.tokenValid != false) ? mew.success : mew.warning,
                size: 34,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Text(
                  t('云电脑 Git 环境与可用性检测', 'Cloud Git Health & Diagnostics'),
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 290) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < tiles.length; i++) ...[if (i > 0) const SizedBox(height: 8), tiles[i]],
                  ],
                );
              }
              return Column(
                children: [
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: tiles[0]),
                        const SizedBox(width: 8),
                        Expanded(child: tiles[1]),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: tiles[2]),
                        const SizedBox(width: 8),
                        Expanded(child: tiles[3]),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
          if (cfg != null && !cfg.gitInstalled) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: dark ? 0.35 : 0.45),
                borderRadius: MewRadius.rMd,
                border: Border.all(color: scheme.error.withValues(alpha: 0.3), width: 0.8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    t(
                      '未在云电脑检测到 Git，仓库克隆、Diff、提交和 Pull Request 功能将无法运行。',
                      'Git was not found on this server. Cloning, diffs, commits, and PR workflows require Git.',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer, height: 1.4),
                  ),
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    key: const ValueKey('cloud-git-install-btn'),
                    style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
                    onPressed: _installing ? null : () => unawaited(_installGit()),
                    icon: _installing
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.download_for_offline_outlined, size: 18),
                    label: Text(
                      _installing
                          ? t('正在云电脑安装 Git…', 'Installing Git…')
                          : t('在云电脑自动安装 Git', 'Auto-install Git on server'),
                    ),
                  ),
                  if (_installError != null) ...[
                    const SizedBox(height: 8),
                    WorkDeployErrorBox(message: _installError!),
                  ],
                  if (_installManualCmd != null && _installManualCmd!.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                      decoration: BoxDecoration(
                        color: mew.codeSurface,
                        borderRadius: MewRadius.rSm,
                        border: Border.all(color: mew.subtleBorder, width: 0.8),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: SelectableText(
                              _installManualCmd!,
                              style: theme.textTheme.labelSmall?.copyWith(fontFamily: 'monospace'),
                            ),
                          ),
                          IconButton(
                            tooltip: t('复制命令', 'Copy command'),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            onPressed: () => unawaited(copyText(context, _installManualCmd!)),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ] else if (_installOutput != null && _installOutput!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              _installOutput!,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(fontFamily: 'monospace', color: scheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 12),
          FilledButton.tonalIcon(
            key: const ValueKey('cloud-git-check-btn'),
            onPressed: _checking ? null : () => unawaited(_runCheck()),
            icon: _checking
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.radar_rounded, size: 18),
            label: Text(_checking ? t('正在执行全面检测…', 'Running diagnostics…') : t('立即全面检测', 'Run full diagnostics')),
          ),
          if (_checkResult != null) ...[
            const SizedBox(height: 12),
            _buildCheckResultsPanel(context, _checkResult!, scheme, mew, theme, dark),
          ],
        ],
      ),
    );
  }

  Widget _buildCheckResultsPanel(
    BuildContext context,
    WorkNodeGitCheckResult result,
    ColorScheme scheme,
    MewThemeColors mew,
    ThemeData theme,
    bool dark,
  ) {
    final summaryColor = result.ok ? mew.success : scheme.error;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(scheme.onSurface.withValues(alpha: dark ? 0.03 : 0.015), mew.cardSurface),
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.cardBorder, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (result.summary.trim().isNotEmpty) ...[
            Row(
              children: [
                Icon(
                  result.ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                  size: 16,
                  color: summaryColor,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    result.summary,
                    style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700, color: summaryColor),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          for (var i = 0; i < result.checks.length; i++) ...[
            if (i > 0) Divider(height: 14, thickness: 0.6, color: mew.subtleBorder),
            _CheckItemRow(item: result.checks[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildLocalImportCard(
    BuildContext context,
    ColorScheme scheme,
    MewThemeColors mew,
    ThemeData theme,
    bool dark,
    String localUsername,
  ) {
    final hasLocal = _localToken.isNotEmpty;
    final localFp = hasLocal ? workKeyFingerprint(_localToken).toLowerCase() : '';
    final cloudFp = (_config?.tokenFingerprint ?? '').trim().toLowerCase();
    final matchesCloud = hasLocal && localFp.isNotEmpty && cloudFp.isNotEmpty && localFp == cloudFp;

    return MewCard(
      padding: const EdgeInsets.all(16),
      borderRadius: MewRadius.rLg,
      borderColor: matchesCloud ? mew.success.withValues(alpha: 0.42) : mew.cardBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(
                matchesCloud ? Icons.cloud_done_outlined : Icons.file_download_outlined,
                color: matchesCloud ? mew.success : scheme.primary,
                size: 34,
                iconSize: 18,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('快捷导入本地 GitHub 集成令牌', 'Import from local GitHub Integration'),
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    if (hasLocal && localUsername.isNotEmpty)
                      Text(
                        '@$localUsername',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (hasLocal) ...[
            if (matchesCloud) ...[
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: MewPillBadge(
                  label: t('已与本地「GitHub 集成」一致', 'Synced with local GitHub Integration'),
                  icon: Icons.check_rounded,
                  color: mew.success,
                  compact: true,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Text(
              matchesCloud
                  ? t(
                      '当前云电脑与本机保存的 GitHub PAT 指纹完全一致；如需重新验证或覆盖开关配置，可再次一键同步。',
                      'This server already holds the exact same PAT fingerprint as your local GitHub Integration.',
                    )
                  : t(
                      '检测到本机「GitHub 集成」已保存可用令牌，可一键加密写入云电脑并立即校验。',
                      'A saved token was found in local GitHub Integration. Import it directly to this server with live verification.',
                    ),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              key: const ValueKey('cloud-git-import-local-btn'),
              onPressed: _importing ? null : () => unawaited(_importLocalToken()),
              icon: _importing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.bolt_rounded, size: 18),
              label: Text(
                _importing ? t('正在导入并验证…', 'Importing & verifying…') : t('一键导入并写入云电脑', 'Import & save to server'),
              ),
            ),
          ] else ...[
            const SizedBox(height: 8),
            Text(
              t(
                '当前设备尚未在「GitHub 集成」中保存令牌。你可以直接前往配置，或在下方手动粘贴令牌写入云电脑。',
                'No local GitHub token found on this device. You can set one up in GitHub Integration or paste a token below.',
              ),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: () => unawaited(_openLocalGitHubSettings()),
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: Text(t('打开 GitHub 集成', 'Open GitHub Integration')),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCredentialsCard(
    BuildContext context,
    ColorScheme scheme,
    MewThemeColors mew,
    ThemeData theme,
    bool dark,
  ) {
    final cfg = _config;
    final hasSavedToken = cfg?.hasToken ?? false;
    final login = cfg?.effectiveLogin ?? '';
    final isTokenInvalid = cfg?.tokenValid == false;
    final tokenExpiredMsg = cfg?.lastCheckError.trim() ?? '';
    final hasUpdatedAt = (cfg?.updatedAt ?? 0) > 0;

    return MewCard(
      padding: const EdgeInsets.all(16),
      borderRadius: MewRadius.rLg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(Icons.vpn_key_outlined, color: scheme.primary, size: 34, iconSize: 18),
              const SizedBox(width: 11),
              Expanded(
                child: Text(
                  t('GitHub 令牌与提交身份', 'GitHub Token & Commit Identity'),
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (hasSavedToken) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isTokenInvalid
                    ? scheme.errorContainer.withValues(alpha: dark ? 0.35 : 0.45)
                    : Color.alphaBlend(mew.success.withValues(alpha: dark ? 0.12 : 0.06), mew.cardSurface),
                borderRadius: MewRadius.rMd,
                border: Border.all(
                  color: isTokenInvalid ? scheme.error.withValues(alpha: 0.4) : mew.success.withValues(alpha: 0.32),
                  width: 0.85,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      MewPillBadge(
                        label: isTokenInvalid ? t('令牌失效', 'Invalid') : t('云端已保存', 'Saved'),
                        color: isTokenInvalid ? scheme.error : mew.success,
                        dot: true,
                        compact: true,
                      ),
                      if (login.isNotEmpty)
                        Text('@$login', style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700)),
                      if (cfg!.tokenKind.trim().isNotEmpty)
                        MewPillBadge(
                          label: _tokenKindLabel(cfg.tokenKind),
                          color: scheme.onSurfaceVariant,
                          compact: true,
                        ),
                    ],
                  ),
                  if (cfg.maskedToken.trim().isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      cfg.maskedToken,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (cfg.tokenExpiresAt.trim().isNotEmpty || hasUpdatedAt) ...[
                    const SizedBox(height: 4),
                    Text(
                      [
                        if (cfg.tokenExpiresAt.trim().isNotEmpty)
                          t('过期时间：${cfg.tokenExpiresAt.trim()}', 'Expires: ${cfg.tokenExpiresAt.trim()}'),
                        if (hasUpdatedAt)
                          t(
                            '更新于 ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(cfg.updatedAt))}',
                            'Updated ${formatDateTime(DateTime.fromMillisecondsSinceEpoch(cfg.updatedAt))}',
                          ),
                      ].join(' · '),
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (isTokenInvalid || tokenExpiredMsg.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      tokenExpiredMsg.isNotEmpty
                          ? tokenExpiredMsg
                          : t('云端校验未通过，请重新填入有效令牌。', 'Token verification failed — please paste a fresh token.'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: isTokenInvalid ? scheme.error : mew.warning,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          Text(
            t(
              '留空令牌输入框可仅修改下方提交身份与开关，不会覆盖已有云端令牌。',
              'Leave token blank to update identity and options without overwriting the saved cloud token.',
            ),
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.42),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('cloud-git-token-field'),
            controller: _tokenCtrl,
            obscureText: _obscureToken,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: t('GitHub PAT（可选更新）', 'GitHub PAT (optional to replace)'),
              hintText: 'github_pat_... / ghp_...',
              prefixIcon: const Icon(Icons.vpn_key_outlined, size: 19),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: t('粘贴', 'Paste'),
                    icon: const Icon(Icons.content_paste_rounded, size: 19),
                    onPressed: _pasteToken,
                  ),
                  IconButton(
                    tooltip: _obscureToken ? t('显示', 'Show') : t('隐藏', 'Hide'),
                    icon: Icon(_obscureToken ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 19),
                    onPressed: () => setState(() => _obscureToken = !_obscureToken),
                  ),
                ],
              ),
            ),
            onChanged: (_) {
              if (_saveError != null) setState(() => _saveError = null);
            },
          ),
          const SizedBox(height: 10),
          const GitHubTokenCreationCards(),
          const SizedBox(height: 14),
          TextField(
            key: const ValueKey('cloud-git-author-field'),
            controller: _authorCtrl,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              labelText: t('Git 提交名称 (user.name)', 'Git commit name (user.name)'),
              hintText: 'Mizaawa',
              prefixIcon: const Icon(Icons.person_outline_rounded, size: 19),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('cloud-git-email-field'),
            controller: _emailCtrl,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: t('Git 提交邮箱 (user.email)', 'Git commit email (user.email)'),
              hintText: 'you@users.noreply.github.com',
              prefixIcon: const Icon(Icons.alternate_email_rounded, size: 19),
            ),
          ),
          const SizedBox(height: 8),
          Material(
            color: Color.alphaBlend(scheme.onSurface.withValues(alpha: dark ? 0.03 : 0.015), mew.cardSurface),
            shape: RoundedRectangleBorder(
              borderRadius: MewRadius.rMd,
              side: BorderSide(color: mew.subtleBorder, width: 0.8),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                  value: _preferHttps,
                  onChanged: (v) => setState(() => _preferHttps = v),
                  title: Text(
                    t('优先使用 HTTPS 访问仓库', 'Prefer HTTPS remotes'),
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    t(
                      '自动将 git@github.com 地址改写为 HTTPS 并复用此令牌',
                      'Rewrites git@github.com URLs to HTTPS using this token',
                    ),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                Divider(height: 1, thickness: 0.6, color: mew.subtleBorder),
                SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                  value: _configureGhCli,
                  onChanged: (v) => setState(() => _configureGhCli = v),
                  title: Text(
                    t('同步配置 gh CLI', 'Configure gh CLI'),
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    t('在隔离目录写入 gh/hosts.yml 并向会话注入 GH_TOKEN', 'Writes isolated gh/hosts.yml and injects GH_TOKEN'),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          if (_saveError != null) ...[const SizedBox(height: 12), WorkDeployErrorBox(message: _saveError!)],
          const SizedBox(height: 14),
          FilledButton.icon(
            key: const ValueKey('cloud-git-save-btn'),
            onPressed: _saving ? null : () => unawaited(_saveForm()),
            icon: _saving
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.verified_user_outlined, size: 18),
            label: Text(_saving ? t('正在验证并保存…', 'Verifying & saving…') : t('验证并保存至云电脑', 'Verify & save to server')),
          ),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('cloud-git-test-input-btn'),
                onPressed: _checking ? null : () => unawaited(_runCheck(candidateToken: _tokenCtrl.text.trim())),
                icon: const Icon(Icons.fact_check_outlined, size: 17),
                label: Text(t('仅测试当前输入', 'Test current input')),
              ),
              if (hasSavedToken)
                TextButton.icon(
                  key: const ValueKey('cloud-git-clear-btn'),
                  style: TextButton.styleFrom(foregroundColor: scheme.error),
                  onPressed: _clearing ? null : () => unawaited(_clearCloudCredentials()),
                  icon: _clearing
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.delete_outline_rounded, size: 17),
                  label: Text(t('清除云端凭据', 'Clear cloud token')),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EnvStatusTile extends StatelessWidget {
  const _EnvStatusTile({required this.icon, required this.label, required this.value, required this.color});

  final IconData icon;
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Container(
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
      decoration: BoxDecoration(
        color: Color.alphaBlend(scheme.onSurface.withValues(alpha: dark ? 0.03 : 0.015), mew.cardSurface),
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.subtleBorder, width: 0.8),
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
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            value,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700, color: color, height: 1.25),
          ),
        ],
      ),
    );
  }
}

class _CheckItemRow extends StatelessWidget {
  const _CheckItemRow({required this.item});

  final WorkNodeGitCheckItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    final (icon, color, badgeLabel) = switch (item.status) {
      'ok' => (Icons.check_circle_rounded, mew.success, t('正常', 'OK')),
      'warning' => (Icons.warning_amber_rounded, mew.warning, t('提醒', 'Warn')),
      'error' => (Icons.error_rounded, scheme.error, t('异常', 'Error')),
      _ => (Icons.remove_circle_outline_rounded, scheme.onSurfaceVariant, t('跳过', 'Skip')),
    };

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 18, color: color),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.label.isNotEmpty ? item.label : item.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(width: 6),
                  MewPillBadge(label: badgeLabel, color: color, compact: true),
                ],
              ),
              if (item.detail.trim().isNotEmpty) ...[
                const SizedBox(height: 3),
                SelectableText(
                  item.detail.trim(),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                ),
              ],
              if (item.hint.trim().isNotEmpty) ...[
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.09),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    item.hint.trim(),
                    style: theme.textTheme.labelSmall?.copyWith(color: color, height: 1.38),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
