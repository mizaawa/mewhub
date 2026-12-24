import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/util.dart';
import '../../data/backup.dart';
import '../../data/models_misc.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'backup_restore.dart';

/// Browses backup archives from this device and the WebDAV folder in one list.
///
/// Local copies are read first, so the page opens instantly; the remote
/// directory is fetched in the background and merged in by file name. Rows
/// show Apply / Delete local when a local copy exists, and Download / Delete
/// cloud when the archive is only on the server. A completed download turns
/// the row into the local state.
class BackupBrowserPage extends StatefulWidget {
  const BackupBrowserPage({super.key});

  @override
  State<BackupBrowserPage> createState() => _BackupBrowserPageState();
}

class _BackupBrowserPageState extends State<BackupBrowserPage> {
  late final SettingsStore _store = context.read<SettingsStore>();
  final TextEditingController _search = TextEditingController();
  final Set<String> _busy = {};
  final Map<String, BackupTransferProgress> _downloads = {};
  final Map<String, CancelToken> _downloadCancels = {};

  List<LocalBackup> _local = const [];
  List<WebDavFile> _remote = const [];
  bool _localLoading = true;
  bool _remoteLoading = true;
  String? _remoteError;
  String _query = '';
  int _page = 0;

  WebDavConfig get _dav => _store.value.webDav;

  @override
  void initState() {
    super.initState();
    unawaited(_loadLocal());
    unawaited(_fetchRemote());
  }

  @override
  void dispose() {
    for (final token in _downloadCancels.values) {
      token.cancel();
    }
    _downloadCancels.clear();
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadLocal() async {
    try {
      final local = await BackupLibrary.list();
      if (!mounted) return;
      setState(() {
        _local = local;
        _localLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _localLoading = false);
      toast(context, '$e', error: true);
    }
  }

  Future<void> _fetchRemote() async {
    if (!_dav.configured) {
      if (mounted) setState(() => _remoteLoading = false);
      return;
    }
    try {
      final remote = await WebDavClient(_dav).list();
      if (!mounted) return;
      setState(() {
        _remote = remote;
        _remoteError = null;
        _remoteLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _remoteError = '$e';
        _remoteLoading = false;
      });
    }
  }

  Future<void> _refresh() async {
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
    });
    await Future.wait([_loadLocal(), _fetchRemote()]);
  }

  Future<void> _apply(BackupEntry entry) async {
    if (_busy.contains(entry.name)) return;
    setState(() => _busy.add(entry.name));
    try {
      final bytes = await BackupLibrary.read(entry.name);
      if (!mounted) return;
      await restoreBackupBytes(context, bytes, fileName: entry.name);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy.remove(entry.name));
    }
  }

  Future<void> _download(BackupEntry entry) async {
    final remote = entry.remote;
    if (remote == null || _busy.contains(entry.name) || !_dav.configured) return;
    final cancel = CancelToken();
    final expectedSize = remote.size > 0 ? remote.size : null;
    setState(() {
      _busy.add(entry.name);
      _downloadCancels[entry.name] = cancel;
      _downloads[entry.name] = BackupTransferProgress(
        phase: BackupTransferPhase.preparing,
        totalBytes: expectedSize,
        indeterminate: true,
        detail: entry.name,
      );
    });
    try {
      final bytes = await WebDavClient(_dav).download(
        remote.href,
        expectedSize: expectedSize,
        fileName: entry.name,
        cancel: cancel,
        onTransferProgress: (progress) {
          if (!mounted) return;
          setState(() => _downloads[entry.name] = progress);
        },
      );
      await BackupLibrary.save(entry.name, bytes);
      await _loadLocal();
      if (mounted) toast(context, t('已下载到本地，可直接应用', 'Downloaded — ready to apply'));
    } on http.RequestAbortedException {
      if (mounted) toast(context, t('已取消下载', 'Download cancelled'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      _downloadCancels.remove(entry.name);
      if (mounted) {
        setState(() {
          _busy.remove(entry.name);
          _downloads.remove(entry.name);
        });
      }
    }
  }

  void _cancelDownload(String name) {
    _downloadCancels[name]?.cancel();
  }

  Future<void> _deleteLocal(BackupEntry entry) async {
    if (_busy.contains(entry.name)) return;
    final ok = await confirm(
      context,
      t('删除本地备份？', 'Delete the local backup?'),
      message: t('只删除这台设备上的副本，云端文件不受影响。', 'Only the copy on this device is removed.'),
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy.add(entry.name));
    try {
      await BackupLibrary.delete(entry.name);
      await _loadLocal();
      if (mounted) toast(context, t('已删除本地副本', 'Local copy deleted'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy.remove(entry.name));
    }
  }

  Future<void> _deleteRemote(BackupEntry entry) async {
    final remote = entry.remote;
    if (remote == null || _busy.contains(entry.name) || !_dav.configured) return;
    final ok = await confirm(
      context,
      t('删除云端备份？', 'Delete the cloud backup?'),
      message: t('服务器上的这个文件会被永久删除。', 'This file is removed from the server permanently.'),
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy.add(entry.name));
    try {
      await WebDavClient(_dav).delete(remote.href);
      if (!mounted) return;
      setState(
        () => _remote = [
          for (final file in _remote)
            if (file.name != entry.name) file,
        ],
      );
      if (mounted) toast(context, t('已删除云端备份', 'Cloud backup deleted'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy.remove(entry.name));
    }
  }

  String _serverHost(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? MewL10n.webdavConnected : host;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final all = mergeBackups(_local, _remote);
    final entries = [
      for (final entry in all)
        if (backupMatches(entry, _query)) entry,
    ];
    final pages = backupPageCount(entries.length);
    final page = _page.clamp(0, pages - 1);
    final visible = backupPageSlice(entries, page);
    final localLabel = _localLoading ? t('读取中', 'loading') : '${_local.length}';
    final cloudLabel = _remoteLoading
        ? t('读取中', 'loading')
        : _remoteError != null
        ? t('异常', 'error')
        : '${_remote.length}';

    return Scaffold(
      appBar: AppBar(
        title: Text(t('备份文件', 'Backup files')),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: MewIconButton(
              tooltip: t('刷新', 'Refresh'),
              icon: Icons.refresh_rounded,
              onTap: _remoteLoading ? null : _refresh,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              key: const ValueKey('backup-search'),
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: t('搜索文件名或日期', 'Search name or date'),
                prefixIcon: Icon(Icons.search_rounded, color: scheme.onSurfaceVariant),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: t('清除', 'Clear'),
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _search.clear();
                          setState(() {
                            _query = '';
                            _page = 0;
                          });
                        },
                      ),
                filled: true,
                fillColor: mew.cardSurface,
                border: OutlineInputBorder(
                  borderRadius: MewRadius.rPill,
                  borderSide: BorderSide(color: mew.cardBorder),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: MewRadius.rPill,
                  borderSide: BorderSide(color: mew.cardBorder),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: MewRadius.rPill,
                  borderSide: BorderSide(color: scheme.primary, width: 1.4),
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onChanged: (value) => setState(() {
                _query = value;
                _page = 0;
              }),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      if (!_dav.configured)
                        MewPillBadge(
                          label: MewL10n.webdavNotConfigured,
                          icon: Icons.cloud_off_outlined,
                          color: scheme.onSurfaceVariant,
                          compact: true,
                        )
                      else if (_remoteLoading)
                        MewPillBadge(
                          label: t('同步云端中…', 'Syncing cloud…'),
                          icon: Icons.sync_rounded,
                          color: scheme.primary,
                          compact: true,
                        )
                      else if (_remoteError != null)
                        MewPillBadge(label: t('云端连接失败', 'Cloud error'), color: scheme.error, dot: true, compact: true)
                      else
                        MewPillBadge(label: _serverHost(_dav.url), color: mew.success, dot: true, compact: true),
                      MewPillBadge(
                        label: t('本地 $localLabel', 'Local $localLabel'),
                        icon: Icons.smartphone_rounded,
                        color: scheme.primary,
                        compact: true,
                      ),
                      if (_dav.configured)
                        MewPillBadge(
                          label: t('云端 $cloudLabel', 'Cloud $cloudLabel'),
                          icon: Icons.cloud_outlined,
                          color: mew.accentPartner,
                          compact: true,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (_remoteLoading)
                  const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Text(
                    t('共 ${entries.length} 项', '${entries.length} items'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
              ],
            ),
          ),
          Expanded(child: _body(entries, visible, page, pages)),
        ],
      ),
    );
  }

  Widget _body(List<BackupEntry> entries, List<BackupEntry> visible, int page, int pages) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    if (entries.isEmpty) {
      if (_remoteLoading) {
        return Center(
          child: EntranceFx(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(width: 30, height: 30, child: CircularProgressIndicator(strokeWidth: 2.8)),
                const SizedBox(height: 16),
                Text(t('正在读取云端备份…', 'Loading cloud backups…'), style: theme.textTheme.titleSmall),
                if (_local.isEmpty && !_localLoading) ...[
                  const SizedBox(height: 6),
                  Text(
                    t('本地还没有已下载的备份', 'No downloaded backups on this device yet'),
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        );
      }
      if (_remoteError != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Align(alignment: Alignment.topCenter, child: _remoteErrorCard()),
        );
      }
      return EmptyState(
        icon: _query.isEmpty ? Icons.cloud_off_rounded : Icons.search_off_rounded,
        title: _query.isEmpty ? t('还没有备份', 'No backups yet') : t('没有匹配的备份', 'Nothing matches'),
        subtitle: _query.isEmpty
            ? t('上传一次备份，或点右上角刷新重新读取服务器。', 'Upload a backup, or refresh to read the server again.')
            : t('换个关键词试试，文件名里带时间。', 'Try another keyword — names contain the date and time.'),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
      children: [
        if (_remoteError != null) ...[_remoteErrorCard(), const SizedBox(height: 10)],
        DecoratedBox(
          decoration: BoxDecoration(borderRadius: MewRadius.rLg, boxShadow: dark ? null : MewShadows.soft(context)),
          child: Card(
            color: mew.cardSurface,
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < visible.length; i++) ...[
                  if (i > 0) const Divider(indent: 64, endIndent: 16, height: 1, thickness: 0.55),
                  BackupTile(
                    entry: visible[i],
                    busy: _busy.contains(visible[i].name),
                    downloading: _downloads.containsKey(visible[i].name),
                    downloadValue: _downloads[visible[i].name]?.effectiveFraction,
                    transferProgress: _downloads[visible[i].name],
                    onApply: () => _apply(visible[i]),
                    onDownload: () => _download(visible[i]),
                    onCancelDownload: _downloadCancels.containsKey(visible[i].name)
                        ? () => _cancelDownload(visible[i].name)
                        : null,
                    onDeleteLocal: () => _deleteLocal(visible[i]),
                    onDeleteCloud: () => _deleteRemote(visible[i]),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (_remoteLoading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Text(
                  t('正在读取云端备份…', 'Loading cloud backups…'),
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        if (pages > 1) ...[const SizedBox(height: 10), _Pager(page: page, pages: pages, onJump: _jumpTo)],
      ],
    );
  }

  Widget _remoteErrorCard() {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.45),
        borderRadius: MewRadius.rLg,
        border: Border.all(color: scheme.error.withValues(alpha: 0.3)),
      ),
      child: ListTile(
        leading: IconBadge(Icons.cloud_off_rounded, color: scheme.error),
        title: Text(t('云端列表加载失败', 'Could not load the cloud list')),
        subtitle: Text(_remoteError!, maxLines: 2, overflow: TextOverflow.ellipsis),
        trailing: FilledButton.tonal(
          onPressed: _remoteLoading ? null : _refresh,
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
          child: Text(t('重试', 'Retry')),
        ),
      ),
    );
  }

  void _jumpTo(int page) => setState(() => _page = page);
}

/// One archive row. Public so widget tests can pin down the action matrix and
/// live download progress rendering.
class BackupTile extends StatelessWidget {
  const BackupTile({
    super.key,
    required this.entry,
    required this.busy,
    required this.downloading,
    this.downloadValue,
    this.transferProgress,
    required this.onApply,
    required this.onDownload,
    this.onCancelDownload,
    required this.onDeleteLocal,
    required this.onDeleteCloud,
  });

  final BackupEntry entry;
  final bool busy;
  final bool downloading;

  /// Normalized 0.0..1.0 download fraction, or null while total size is unknown.
  final double? downloadValue;

  /// Rich real-time transfer progress (phase, transferred bytes, total, speed).
  final BackupTransferProgress? transferProgress;

  final VoidCallback onApply;
  final VoidCallback onDownload;
  final VoidCallback? onCancelDownload;
  final VoidCallback onDeleteLocal;
  final VoidCallback onDeleteCloud;

  String _downloadingLabel(double? progressValue) {
    final tp = transferProgress;
    if (tp != null && tp.phase == BackupTransferPhase.preparing) {
      return MewL10n.backupPhasePreparing;
    }
    if (progressValue == null) return t('正在下载…', 'Downloading…');
    return t('正在下载 ${(progressValue * 100).round()}%', 'Downloading ${(progressValue * 100).round()}%');
  }

  String? _bytesSummary(BackupTransferProgress tp) {
    final total = tp.totalBytes;
    if (total != null && total > 0) {
      return '${MewL10n.formatBytes(tp.transferredBytes)} / ${MewL10n.formatBytes(total)}';
    }
    if (tp.transferredBytes > 0) {
      return '${MewL10n.transferTransferredLabel} ${MewL10n.formatBytes(tp.transferredBytes)}';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final text = theme.textTheme;
    final created = entry.created.toLocal();
    final local = entry.hasLocal;
    final delete = local ? onDeleteLocal : onDeleteCloud;
    final primary = local ? onApply : onDownload;
    final primaryLabel = local ? t('应用', 'Apply') : t('下载', 'Download');
    final deleteTooltip = local ? t('删除本地', 'Delete local') : t('删除云端', 'Delete cloud');
    final progressValue = downloading ? (transferProgress?.effectiveFraction ?? downloadValue) : null;
    final tp = downloading ? transferProgress : null;
    final speedText = (tp != null && !tp.isTerminal && (tp.bytesPerSecond ?? 0) > 0)
        ? MewL10n.formatTransferSpeed(tp.bytesPerSecond!)
        : '';
    final bytesText = tp != null ? _bytesSummary(tp) : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow = constraints.maxWidth < 320;
        final subIndent = narrow ? 0.0 : 50.0;
        return Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  IconBadge(
                    downloading
                        ? Icons.cloud_download_rounded
                        : local
                        ? Icons.inventory_2_rounded
                        : Icons.cloud_outlined,
                    color: downloading
                        ? scheme.primary
                        : local
                        ? scheme.primary
                        : mew.accentPartner,
                    size: 38,
                    iconSize: 19,
                    radius: MewRadius.pill,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          formatDateTime(created),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (downloading)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 26,
                          height: 26,
                          child: CircularProgressIndicator(strokeWidth: 2.6, value: progressValue),
                        ),
                        if (onCancelDownload != null) ...[
                          const SizedBox(width: 2),
                          IconButton(
                            key: ValueKey('backup-${entry.name}-cancel'),
                            tooltip: t('取消下载', 'Cancel download'),
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.close_rounded, size: 18, color: scheme.onSurfaceVariant),
                            onPressed: onCancelDownload,
                          ),
                        ],
                      ],
                    )
                  else
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          key: ValueKey('backup-${entry.name}-delete'),
                          tooltip: deleteTooltip,
                          color: scheme.error,
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: busy ? null : delete,
                        ),
                        const SizedBox(width: 2),
                        FilledButton.tonal(
                          key: ValueKey('backup-${entry.name}-primary'),
                          style: FilledButton.styleFrom(
                            shape: const StadiumBorder(),
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 15),
                          ),
                          onPressed: busy ? null : primary,
                          child: Text(primaryLabel),
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Padding(
                padding: EdgeInsets.only(left: subIndent, right: 4),
                child: downloading
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _downloadingLabel(progressValue),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.labelMedium?.copyWith(
                                    color: scheme.primary,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                              if (speedText.isNotEmpty && speedText != '—') ...[
                                const SizedBox(width: 8),
                                MewPillBadge(
                                  label: speedText,
                                  icon: Icons.speed_rounded,
                                  color: scheme.primary,
                                  compact: true,
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 6),
                          BackupTransferProgressBar(
                            fraction: progressValue,
                            phase: tp?.phase ?? BackupTransferPhase.downloading,
                            height: 6,
                          ),
                          if (bytesText != null) ...[
                            const SizedBox(height: 5),
                            Text(
                              bytesText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ],
                      )
                    : Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (local)
                            MewPillBadge(
                              label: t('本地', 'Local'),
                              icon: Icons.smartphone_rounded,
                              color: scheme.primary,
                              compact: true,
                            ),
                          if (entry.hasRemote)
                            MewPillBadge(
                              label: t('云端', 'Cloud'),
                              icon: Icons.cloud_outlined,
                              color: mew.accentPartner,
                              compact: true,
                            ),
                          MewPillBadge(label: formatBytes(entry.size), color: scheme.onSurfaceVariant, compact: true),
                        ],
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Prev / jump / next controls under the list.
class _Pager extends StatelessWidget {
  const _Pager({required this.page, required this.pages, required this.onJump});
  final int page;
  final int pages;
  final ValueChanged<int> onJump;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: mew.cardSurface,
        borderRadius: MewRadius.rPill,
        border: Border.all(color: mew.cardBorder),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: t('第一页', 'First page'),
            icon: const Icon(Icons.first_page_rounded),
            onPressed: page > 0 ? () => onJump(0) : null,
          ),
          IconButton(
            tooltip: t('上一页', 'Previous page'),
            icon: const Icon(Icons.chevron_left_rounded),
            onPressed: page > 0 ? () => onJump(page - 1) : null,
          ),
          Expanded(
            child: Center(
              child: DropdownButtonHideUnderline(
                child: DropdownButton<int>(
                  value: page,
                  isDense: true,
                  borderRadius: MewRadius.rMd,
                  style: text.labelLarge?.copyWith(
                    color: scheme.onSurface,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                  selectedItemBuilder: (_) => [
                    for (var i = 0; i < pages; i++)
                      Center(child: Text(t('第 ${i + 1} / $pages 页', 'Page ${i + 1} of $pages'))),
                  ],
                  items: [
                    for (var i = 0; i < pages; i++)
                      DropdownMenuItem(value: i, child: Text(t('第 ${i + 1} 页', 'Page ${i + 1}'))),
                  ],
                  onChanged: (value) {
                    if (value != null) onJump(value);
                  },
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: t('下一页', 'Next page'),
            icon: const Icon(Icons.chevron_right_rounded),
            onPressed: page < pages - 1 ? () => onJump(page + 1) : null,
          ),
          IconButton(
            tooltip: t('最后一页', 'Last page'),
            icon: const Icon(Icons.last_page_rounded),
            onPressed: page < pages - 1 ? () => onJump(pages - 1) : null,
          ),
        ],
      ),
    );
  }
}
