import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_install_guide_card.dart';

const _githubFineGrainedTokenUrl = 'https://github.com/settings/personal-access-tokens/new';
const _githubClassicTokenUrl = 'https://github.com/settings/tokens/new?scopes=repo,read:org';

/// Balanced two-column card selector linking directly to GitHub's Fine-grained
/// and Classic Personal Access Token creation pages.
///
/// Stacks cleanly into a single column when available width drops below `290px`
/// so narrow phones never experience `RenderFlex` overflow.
class GitHubTokenCreationCards extends StatelessWidget {
  const GitHubTokenCreationCards({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;

    final fineCard = _TokenCreationCard(
      key: const ValueKey('github-create-fine-token-btn'),
      icon: Icons.verified_user_outlined,
      iconColor: scheme.primary,
      iconBg: scheme.primary.withValues(alpha: dark ? 0.18 : 0.11),
      title: 'Fine-grained Token',
      badgeLabel: t('推荐', 'Recommended'),
      badgeColor: mew.success,
      subtitle: t('按仓库精细授权', 'Scoped per repo'),
      borderColor: scheme.primary.withValues(alpha: dark ? 0.34 : 0.24),
      onTap: () => unawaited(openWorkExternalUrl(context, _githubFineGrainedTokenUrl)),
    );

    final classicCard = _TokenCreationCard(
      key: const ValueKey('github-create-classic-token-btn'),
      icon: Icons.vpn_key_outlined,
      iconColor: scheme.onSurfaceVariant,
      iconBg: scheme.onSurface.withValues(alpha: dark ? 0.10 : 0.06),
      title: 'Classic Token',
      badgeLabel: 'repo',
      badgeColor: mew.warning,
      subtitle: t('传统全局仓库授权', 'Legacy broad access'),
      borderColor: mew.cardBorder,
      onTap: () => unawaited(openWorkExternalUrl(context, _githubClassicTokenUrl)),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 290) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [fineCard, const SizedBox(height: 10), classicCard],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: fineCard),
              const SizedBox(width: 10),
              Expanded(child: classicCard),
            ],
          ),
        );
      },
    );
  }
}

class _TokenCreationCard extends StatelessWidget {
  const _TokenCreationCard({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.iconBg,
    required this.title,
    required this.badgeLabel,
    required this.badgeColor,
    required this.subtitle,
    required this.borderColor,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final Color iconBg;
  final String title;
  final String badgeLabel;
  final Color badgeColor;
  final String subtitle;
  final Color borderColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Material(
      color: Color.alphaBlend(scheme.onSurface.withValues(alpha: dark ? 0.03 : 0.012), mew.cardSurface),
      shape: RoundedRectangleBorder(
        borderRadius: MewRadius.rMd,
        side: BorderSide(color: borderColor, width: 0.9),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 11, 11, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(8)),
                    child: Icon(icon, size: 17, color: iconColor),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: badgeColor.withValues(alpha: dark ? 0.20 : 0.12),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badgeLabel,
                            maxLines: 1,
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: badgeColor,
                              height: 1.2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.open_in_new_rounded, size: 14, color: scheme.onSurfaceVariant.withValues(alpha: 0.8)),
                ],
              ),
              const SizedBox(height: 9),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      height: 1.22,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                      height: 1.28,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// GitHub Personal Access Token configuration, E2EE node credential sync,
/// default clone directory, and live searchable repository browser.
class GitHubSettingsPage extends StatefulWidget {
  const GitHubSettingsPage({super.key, this.service});

  final GitHubService? service;

  @override
  State<GitHubSettingsPage> createState() => _GitHubSettingsPageState();
}

class _GitHubSettingsPageState extends State<GitHubSettingsPage> {
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _cloneDirCtrl = TextEditingController();
  final TextEditingController _repoSearchCtrl = TextEditingController();

  GitHubService get _service => widget.service ?? const GitHubService();

  bool _hydrated = false;
  bool _obscureToken = true;
  bool _verifying = false;
  bool _syncingNode = false;
  bool _loadingRepos = false;
  bool _hasSavedToken = false;
  String? _authError;
  String? _repoError;
  List<String> _scopes = const [];
  List<GitHubRepo> _repos = const [];
  Timer? _searchDebounce;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hydrated) {
      _hydrated = true;
      final store = context.read<SettingsStore>();
      _cloneDirCtrl.text = store.value.work.githubDefaultCloneDir;
      unawaited(_loadInitialToken(store));
    }
  }

  Future<void> _loadInitialToken(SettingsStore store) async {
    final saved = await store.getGithubToken();
    if (!mounted) return;
    if (saved.isNotEmpty) {
      setState(() {
        _hasSavedToken = true;
        _tokenCtrl.text = saved;
      });
      unawaited(_loadRepos(saved));
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _tokenCtrl.dispose();
    _cloneDirCtrl.dispose();
    _repoSearchCtrl.dispose();
    super.dispose();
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
      _authError = null;
    });
    toast(context, t('已粘贴 GitHub Token', 'Pasted GitHub token'));
  }

  Future<void> _verifyAndSave(SettingsStore store) async {
    if (_verifying) return;
    final token = _tokenCtrl.text.trim();
    if (token.isEmpty) {
      setState(() => _authError = t('请先输入 GitHub Personal Access Token', 'Enter a GitHub Personal Access Token'));
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _verifying = true;
      _authError = null;
    });
    try {
      final user = await _service.verifyToken(token);
      await store.saveGithubToken(token);
      store.update(
        (s) => s.copyWith(
          work: s.work.copyWith(githubUsername: user.login, githubAvatarUrl: user.avatarUrl),
        ),
      );
      if (!mounted) return;
      setState(() {
        _hasSavedToken = true;
        _scopes = user.scopes;
      });
      unawaited(HapticFeedback.mediumImpact());
      toast(context, t('已连接 GitHub：@${user.login}', 'Connected GitHub: @${user.login}'));
      unawaited(_loadRepos(token));
    } catch (e) {
      if (mounted) {
        setState(() => _authError = '$e');
        toast(context, t('验证失败：$e', 'Verification failed: $e'), error: true);
      }
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  Future<void> _disconnect(SettingsStore store) async {
    final ok = await confirm(
      context,
      t('断开 GitHub 账号并清除凭据？', 'Disconnect GitHub & clear token?'),
      message: t(
        '将从安全存储中删除本地 GitHub PAT，并清除当前缓存的用户名与头像。',
        'Removes the stored GitHub PAT from secure storage and clears cached profile info.',
      ),
      ok: t('清除并断开', 'Disconnect'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await store.saveGithubToken('');
    store.update(
      (s) => s.copyWith(
        work: s.work.copyWith(githubUsername: '', githubAvatarUrl: ''),
      ),
    );
    if (!mounted) return;
    setState(() {
      _hasSavedToken = false;
      _tokenCtrl.clear();
      _scopes = const [];
      _repos = const [];
      _authError = null;
      _repoError = null;
    });
    toast(context, t('已断开 GitHub 凭据', 'GitHub credentials cleared'));
  }

  Future<void> _syncNowToActiveNode(WorkAppState work) async {
    final active = work.activeNode;
    if (active == null || _syncingNode) return;
    setState(() => _syncingNode = true);
    try {
      final result = await work.syncNodeNow(active.id, fullSnapshot: true);
      if (mounted) {
        toast(
          context,
          t('已同步至「${active.name}」（rev #${result.revision}）', 'Synced to "${active.name}" (rev #${result.revision})'),
        );
      }
    } catch (e) {
      if (mounted) toast(context, t('同步失败：$e', 'Sync failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _syncingNode = false);
    }
  }

  void _saveCloneDir(SettingsStore store) {
    final trimmed = _cloneDirCtrl.text.trim();
    final value = trimmed.isEmpty ? '~/projects' : trimmed;
    if (_cloneDirCtrl.text != value) {
      _cloneDirCtrl.text = value;
    }
    store.update((s) => s.copyWith(work: s.work.copyWith(githubDefaultCloneDir: value)));
  }

  void _onRepoSearchChanged(String raw) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), () {
      final token = _tokenCtrl.text.trim();
      if (mounted && _hasSavedToken && token.isNotEmpty) {
        unawaited(_loadRepos(token, query: raw.trim()));
      }
    });
  }

  Future<void> _loadRepos(String token, {String? query}) async {
    if (token.trim().isEmpty) return;
    setState(() {
      _loadingRepos = true;
      _repoError = null;
    });
    try {
      final list = await _service.listRepos(token.trim(), query: query, perPage: 30);
      if (!mounted) return;
      setState(() => _repos = list);
    } catch (e) {
      if (mounted) setState(() => _repoError = '$e');
    } finally {
      if (mounted) setState(() => _loadingRepos = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final workPrefs = store.value.work;
    final work = maybeWatchWorkState(context);
    final activeNode = work?.activeNode;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final username = workPrefs.githubUsername.trim();
    final avatarUrl = workPrefs.githubAvatarUrl.trim();
    final connected = _hasSavedToken && username.isNotEmpty;

    return Scaffold(
      appBar: AppBar(title: Text(t('GitHub 集成', 'GitHub Integration'))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 44),
        children: [
          // Authenticated Profile Banner (shown once verified)
          if (connected)
            EntranceFx(
              index: 0,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: MewCard(
                  padding: const EdgeInsets.all(15),
                  borderRadius: MewRadius.rLg,
                  borderColor: mew.success.withValues(alpha: 0.4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          CircleAvatar(
                            radius: 22,
                            backgroundColor: scheme.primaryContainer,
                            foregroundImage: avatarUrl.isNotEmpty ? NetworkImage(avatarUrl) : null,
                            onForegroundImageError: avatarUrl.isNotEmpty ? (_, _) {} : null,
                            child: Text(
                              username.substring(0, 1).toUpperCase(),
                              style: TextStyle(fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '@$username',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    MewPillBadge(
                                      label: t('已连接', 'Connected'),
                                      color: mew.success,
                                      dot: true,
                                      compact: true,
                                    ),
                                    if (workPrefs.syncGithubTokenToNodes) ...[
                                      const SizedBox(width: 6),
                                      MewPillBadge(
                                        label: t('E2EE 同步开启', 'E2EE sync'),
                                        color: scheme.primary,
                                        compact: true,
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                          TextButton.icon(
                            key: const ValueKey('github-disconnect-btn'),
                            style: TextButton.styleFrom(
                              foregroundColor: scheme.error,
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () => _disconnect(store),
                            icon: const Icon(Icons.link_off_rounded, size: 17),
                            label: Text(t('断开', 'Clear')),
                          ),
                        ],
                      ),
                      if (_scopes.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final scope in _scopes)
                              MewPillBadge(label: scope, color: scheme.onSurfaceVariant, compact: true),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),

          // Section 1: PAT Credentials
          SettingsGroup(
            index: 1,
            title: t('访问令牌（Personal Access Token）', 'Personal Access Token (PAT)'),
            footer: t(
              'PAT 仅加密写入独立工作安全存储（mewhub.work.secrets.v1），不会写入明文 settings.json。',
              'PAT is stored strictly in isolated secure storage (mewhub.work.secrets.v1), never plaintext JSON.',
            ),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: TextField(
                  key: const ValueKey('github-token-field'),
                  controller: _tokenCtrl,
                  obscureText: _obscureToken,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: t('GitHub PAT', 'GitHub PAT'),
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
                          icon: Icon(
                            _obscureToken ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                            size: 19,
                          ),
                          onPressed: () => setState(() => _obscureToken = !_obscureToken),
                        ),
                      ],
                    ),
                  ),
                  onSubmitted: (_) => unawaited(_verifyAndSave(store)),
                ),
              ),
              if (_authError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(_authError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('github-verify-btn'),
                    onPressed: _verifying ? null : () => _verifyAndSave(store),
                    icon: _verifying
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.verified_user_outlined, size: 18),
                    label: Text(_verifying ? t('正在验证…', 'Verifying…') : t('验证并保存', 'Verify & save')),
                  ),
                ),
              ),
              const Padding(padding: EdgeInsets.fromLTRB(16, 0, 16, 14), child: GitHubTokenCreationCards()),
            ],
          ),

          // Section 2: Cloud Node Sync & Clone Directory
          SettingsGroup(
            index: 2,
            title: t('云电脑同步与默认目录', 'Cloud sync & clone directory'),
            children: [
              SwitchListTile(
                key: const ValueKey('github-sync-toggle'),
                secondary: const IconBadge(Icons.enhanced_encryption_outlined),
                title: Text(t('端到端加密同步至云电脑节点', 'E2EE sync token to cloud nodes')),
                subtitle: Text(
                  t('启用后，云电脑可直接克隆私有仓库与创建 Pull Request', 'Allows your cloud server to clone private repos and open PRs'),
                ),
                value: workPrefs.syncGithubTokenToNodes,
                onChanged: (v) => store.update((s) => s.copyWith(work: s.work.copyWith(syncGithubTokenToNodes: v))),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                child: Focus(
                  onFocusChange: (focused) {
                    if (!focused) _saveCloneDir(store);
                  },
                  child: TextField(
                    key: const ValueKey('github-clone-dir-field'),
                    controller: _cloneDirCtrl,
                    autocorrect: false,
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: t('默认远端克隆目录', 'Default remote clone directory'),
                      hintText: '~/projects',
                      prefixIcon: const Icon(Icons.folder_copy_outlined, size: 19),
                    ),
                    onSubmitted: (_) => _saveCloneDir(store),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('github-sync-now-btn'),
                    onPressed: (activeNode == null || _syncingNode || work == null)
                        ? null
                        : () => _syncNowToActiveNode(work),
                    icon: _syncingNode
                        ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync_rounded, size: 18),
                    label: Text(
                      activeNode != null
                          ? t('立即同步到当前云电脑（${activeNode.name}）', 'Sync now to "${activeNode.name}"')
                          : t('尚未连接云电脑节点', 'No active cloud server'),
                    ),
                  ),
                ),
              ),
            ],
          ),

          // Section 3: Live Searchable Repo Preview
          SettingsGroup(
            index: 3,
            title: t('仓库预览', 'Repositories preview'),
            trailing: _hasSavedToken
                ? IconButton(
                    tooltip: t('刷新仓库列表', 'Refresh repositories'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.refresh_rounded, size: 19),
                    onPressed: _loadingRepos
                        ? null
                        : () => unawaited(_loadRepos(_tokenCtrl.text.trim(), query: _repoSearchCtrl.text.trim())),
                  )
                : null,
            children: [
              if (!_hasSavedToken)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    t(
                      '验证并保存 GitHub PAT 后，即可在此实时搜索你的仓库。',
                      'Verify a GitHub PAT above to browse and search repositories.',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                )
              else ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: TextField(
                    key: const ValueKey('github-repo-search-field'),
                    controller: _repoSearchCtrl,
                    autocorrect: false,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: t('搜索你的 GitHub 仓库…', 'Search GitHub repositories…'),
                      prefixIcon: const Icon(Icons.search_rounded, size: 19),
                      suffixIcon: _repoSearchCtrl.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear_rounded, size: 18),
                              onPressed: () {
                                _repoSearchCtrl.clear();
                                setState(() {});
                                unawaited(_loadRepos(_tokenCtrl.text.trim()));
                              },
                            )
                          : null,
                    ),
                    onChanged: (v) {
                      setState(() {});
                      _onRepoSearchChanged(v);
                    },
                  ),
                ),
                if (_loadingRepos)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                else if (_repoError != null)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(_repoError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                  )
                else if (_repos.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      t('未找到匹配的仓库', 'No matching repositories'),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  )
                else
                  for (final repo in _repos)
                    ListTile(
                      leading: IconBadge(
                        repo.isPrivate ? Icons.lock_outline_rounded : Icons.book_outlined,
                        color: repo.isPrivate ? mew.warning : scheme.primary,
                        size: 34,
                        iconSize: 17,
                      ),
                      title: Row(
                        children: [
                          Expanded(
                            child: Text(
                              repo.fullName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (repo.isPrivate) ...[
                            const SizedBox(width: 6),
                            MewPillBadge(label: t('私有', 'Private'), color: mew.warning, compact: true),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        [
                          if (repo.language.isNotEmpty) repo.language,
                          repo.defaultBranch,
                          if (repo.description.isNotEmpty) repo.description,
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      trailing: IconButton(
                        tooltip: t('复制克隆地址', 'Copy clone URL'),
                        icon: const Icon(Icons.copy_rounded, size: 17),
                        onPressed: repo.cloneUrl.isEmpty ? null : () => unawaited(copyText(context, repo.cloneUrl)),
                      ),
                      onTap: repo.htmlUrl.isEmpty ? null : () => unawaited(openWorkExternalUrl(context, repo.htmlUrl)),
                    ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
