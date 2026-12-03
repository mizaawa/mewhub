import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/backup.dart';
import '../../data/models_misc.dart';
import '../../state/settings_store.dart';
import '../widgets/common.dart';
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
  final Map<String, double?> _downloads = {};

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
      await restoreBackupBytes(context, bytes);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy.remove(entry.name));
    }
  }

  Future<void> _download(BackupEntry entry) async {
    final remote = entry.remote;
    if (remote == null || _busy.contains(entry.name) || !_dav.configured) return;
    setState(() {
      _busy.add(entry.name);
      _downloads[entry.name] = null;
    });
    try {
      final bytes = await WebDavClient(_dav).download(
        remote.href,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() => _downloads[entry.name] = total > 0 ? (received / total).clamp(0.0, 1.0) : null);
        },
      );
      await BackupLibrary.save(entry.name, bytes);
      await _loadLocal();
      if (mounted) toast(context, t('已下载到本地，可直接应用', 'Downloaded — ready to apply'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy.remove(entry.name);
          _downloads.remove(entry.name);
        });
      }
    }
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final all = mergeBackups(_local, _remote);
    final entries = [
      for (final entry in all)
        if (backupMatches(entry, _query)) entry,
    ];
    final pages = backupPageCount(entries.length);
    final page = _page.clamp(0, pages - 1);
    final visible = backupPageSlice(entries, page);
    return Scaffold(
      appBar: AppBar(
        title: Text(t('备份文件', 'Backup files')),
        actions: [
          IconButton(
            tooltip: t('刷新', 'Refresh'),
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _remoteLoading ? null : _refresh,
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              key: const ValueKey('backup-search'),
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: t('搜索文件名或日期', 'Search name or date'),
                prefixIcon: const Icon(Icons.search_rounded),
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
                fillColor: scheme.surfaceContainerHighest,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                contentPadding: const EdgeInsets.symmetric(vertical: 4),
              ),
              onChanged: (value) => setState(() {
                _query = value;
                _page = 0;
              }),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    () {
                      final localLabel = _localLoading ? t('读取中', 'loading') : '${_local.length}';
                      final cloudLabel = _remoteLoading
                          ? t('读取中', 'loading')
                          : _remoteError != null
                          ? t('读取失败', 'failed')
                          : '${_remote.length}';
                      return t(
                        '本地 $localLabel · 云端 $cloudLabel · 共 ${entries.length} 项',
                        'Local $localLabel · Cloud $cloudLabel · ${entries.length} items',
                      );
                    }(),
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: _remoteError != null ? scheme.error : scheme.onSurfaceVariant),
                  ),
                ),
                if (_remoteLoading)
                  const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
          ),
          Expanded(child: _body(entries, visible, page, pages)),
        ],
      ),
    );
  }

  Widget _body(List<BackupEntry> entries, List<BackupEntry> visible, int page, int pages) {
    if (entries.isEmpty) {
      if (_remoteLoading) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 14),
              Text(t('正在读取云端备份…', 'Loading cloud backups…')),
              if (_local.isEmpty && !_localLoading) ...[
                const SizedBox(height: 6),
                Text(
                  t('本地还没有已下载的备份', 'No downloaded backups on this device yet'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        );
      }
      if (_remoteError != null) return _remoteErrorCard();
      return EmptyState(
        icon: _query.isEmpty ? Icons.cloud_off_rounded : Icons.search_off_rounded,
        title: _query.isEmpty ? t('还没有备份', 'No backups yet') : t('没有匹配的备份', 'Nothing matches'),
        subtitle: _query.isEmpty
            ? t('上传一次备份，或点右上角刷新重新读取服务器。', 'Upload a backup, or refresh to read the server again.')
            : t('换个关键词试试，文件名里带时间。', 'Try another keyword — names contain the date and time.'),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      children: [
        if (_remoteError != null) ...[_remoteErrorCard(), const SizedBox(height: 8)],
        Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (var i = 0; i < visible.length; i++) ...[
                if (i > 0) const Divider(indent: 56, height: 1),
                BackupTile(
                  entry: visible[i],
                  busy: _busy.contains(visible[i].name),
                  downloading: _downloads.containsKey(visible[i].name),
                  downloadValue: _downloads[visible[i].name],
                  onApply: () => _apply(visible[i]),
                  onDownload: () => _download(visible[i]),
                  onDeleteLocal: () => _deleteLocal(visible[i]),
                  onDeleteCloud: () => _deleteRemote(visible[i]),
                ),
              ],
            ],
          ),
        ),
        if (_remoteLoading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Text(t('正在读取云端备份…', 'Loading cloud backups…'), style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
        if (pages > 1) ...[const SizedBox(height: 4), _Pager(page: page, pages: pages, onJump: _jumpTo)],
      ],
    );
  }

  Widget _remoteErrorCard() => Card(
    margin: const EdgeInsets.only(top: 12),
    child: ListTile(
      leading: Icon(Icons.cloud_off_rounded, color: Theme.of(context).colorScheme.error),
      title: Text(t('云端列表加载失败', 'Could not load the cloud list')),
      subtitle: Text(_remoteError!, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: TextButton(onPressed: _remoteLoading ? null : _refresh, child: Text(t('重试', 'Retry'))),
    ),
  );

  void _jumpTo(int page) => setState(() => _page = page);
}

/// One archive row. Public so widget tests can pin down the action matrix.
class BackupTile extends StatelessWidget {
  const BackupTile({
    super.key,
    required this.entry,
    required this.busy,
    required this.downloading,
    this.downloadValue,
    required this.onApply,
    required this.onDownload,
    required this.onDeleteLocal,
    required this.onDeleteCloud,
  });

  final BackupEntry entry;
  final bool busy;
  final bool downloading;

  /// null while the total size is unknown.
  final double? downloadValue;
  final VoidCallback onApply;
  final VoidCallback onDownload;
  final VoidCallback onDeleteLocal;
  final VoidCallback onDeleteCloud;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final created = entry.created.toLocal();
    final local = entry.hasLocal;
    final status = [
      if (local) t('本地', 'Local'),
      if (entry.hasRemote) t('云端', 'Cloud'),
      formatBytes(entry.size),
    ].join(' · ');
    final delete = local ? onDeleteLocal : onDeleteCloud;
    final primary = local ? onApply : onDownload;
    final primaryLabel = local ? t('应用', 'Apply') : t('下载', 'Download');
    final deleteTooltip = local ? t('删除本地', 'Delete local') : t('删除云端', 'Delete cloud');
    final progressValue = downloading ? downloadValue : null;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      leading: IconBadge(Icons.archive_outlined, color: local ? scheme.primary : scheme.onSurfaceVariant),
      title: Text(formatDateTime(created), maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 2),
          Text(
            downloading
                ? progressValue == null
                      ? t('正在下载…', 'Downloading…')
                      : t('正在下载 ${(progressValue * 100).round()}%', 'Downloading ${(progressValue * 100).round()}%')
                : status,
            maxLines: 1,
            style: text.bodySmall?.copyWith(color: downloading ? scheme.primary : scheme.onSurfaceVariant),
          ),
        ],
      ),
      isThreeLine: true,
      trailing: downloading
          ? SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.6, value: progressValue))
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  key: ValueKey('backup-${entry.name}-delete'),
                  tooltip: deleteTooltip,
                  color: scheme.error,
                  icon: const Icon(Icons.delete_outline_rounded),
                  onPressed: busy ? null : delete,
                ),
                const SizedBox(width: 2),
                FilledButton.tonal(
                  key: ValueKey('backup-${entry.name}-primary'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy ? null : primary,
                  child: Text(primaryLabel),
                ),
              ],
            ),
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
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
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
                  borderRadius: BorderRadius.circular(14),
                  style: text.labelLarge?.copyWith(color: scheme.onSurface),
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
