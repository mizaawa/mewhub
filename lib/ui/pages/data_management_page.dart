import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/util.dart';
import '../../data/database.dart';
import '../../data/storage_manager.dart';
import '../../state/app_state.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../work/work_node_detail_page.dart';
import '../work/work_project_sheets.dart';

/// Top-level storage scope separating remote cloud computer storage from local
/// device storage.
enum StorageScope { remote, local }

/// Optional route arguments accepted by `/settings/storage`.
class DataManagementRouteArgs {
  const DataManagementRouteArgs({this.scope, this.initialTab = 0, this.nodeId});

  final StorageScope? scope;
  final int initialTab;
  final String? nodeId;
}

const _kCacheCategoryPresets = <String>[
  'node_modules',
  'build',
  '.dart_tool',
  'target',
  '__pycache__',
  'dist',
  '.gradle',
];

bool _isRemoteNotFoundError(String? err) {
  if (err == null) return false;
  final lower = err.toLowerCase();
  return lower.contains('404') || lower.contains('not found') || lower.contains('server outdated');
}

String _normWsKey(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (RegExp(r'^/+$').hasMatch(trimmed)) return '/';
  return trimmed.replaceAll(RegExp(r'/+$'), '');
}

String _labelFromPath(String rawPath) {
  final last = rawPath.split('/').where((e) => e.isNotEmpty).lastOrNull;
  return (last != null && last.isNotEmpty) ? last : rawPath;
}

bool _looksLikeDirectoryPath(String rawPath) {
  final trimmed = rawPath.trim();
  return trimmed.startsWith('/') || trimmed.startsWith('~/') || trimmed.contains('/');
}

AppState? _maybeReadAppState(BuildContext context) {
  try {
    return context.read<AppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

WorkAppState? _maybeWatchWorkState(BuildContext context) {
  try {
    return context.watch<WorkAppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

WorkAppState? _maybeReadWorkState(BuildContext context) {
  try {
    return context.read<WorkAppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

ButtonStyle _compactTonalButtonStyle(BuildContext context) => FilledButton.styleFrom(
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  minimumSize: const Size(0, 34),
  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
  shape: const StadiumBorder(),
  textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
);

ButtonStyle _compactOutlinedButtonStyle(BuildContext context) => OutlinedButton.styleFrom(
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  minimumSize: const Size(0, 34),
  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
  shape: const StadiumBorder(),
  textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
);

ButtonStyle _compactTextButtonStyle(BuildContext context, {Color? foregroundColor}) => TextButton.styleFrom(
  foregroundColor: foregroundColor,
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  minimumSize: const Size(0, 34),
  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
  shape: const StadiumBorder(),
  textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
);

/// Storage and data management console strictly separating local device storage
/// (SQLite DB, attachments, exports, backups, chat history) from remote cloud
/// computer storage (workspaces, scratch cache, remote sessions).
class DataManagementPage extends StatefulWidget {
  const DataManagementPage({super.key, this.initialScope, this.initialTab = 0, this.initialNodeId});

  final StorageScope? initialScope;
  final int initialTab;
  final String? initialNodeId;

  @override
  State<DataManagementPage> createState() => _DataManagementPageState();
}

class _DataManagementPageState extends State<DataManagementPage> with SingleTickerProviderStateMixin {
  static StorageScope _resolveInitialScope(StorageScope? initialScope, int initialTab) {
    if (initialScope != null) return initialScope;
    // Legacy int route argument `1` targets the remote scratch tab; default to
    // local device storage whenever opened without an explicit cloud scope.
    if (initialTab == 1) return StorageScope.remote;
    return StorageScope.local;
  }

  late StorageScope _scope = _resolveInitialScope(widget.initialScope, widget.initialTab);
  late final TabController _tabController = TabController(
    length: 3,
    vsync: this,
    initialIndex: _resolveInitialScope(widget.initialScope, widget.initialTab) == StorageScope.local
        ? 0
        : widget.initialTab.clamp(0, 2),
  );
  final TextEditingController _chatSearchCtrl = TextEditingController();

  String? _selectedNodeId;
  bool _loadingRemote = false;
  String? _remoteError;
  WorkStorageOverview? _overview;
  List<WorkScratchFile> _scratchFiles = const [];

  bool _loadingLocal = false;
  String? _localError;
  LocalStorageBreakdown? _localBreakdown;
  List<ConversationStorageEntry> _localChats = const [];

  String _chatSort = 'size'; // 'size' | 'time'
  final Set<String> _selectedChatIds = <String>{};
  final Set<String> _selectedSessionIds = <String>{};
  bool _busyAction = false;
  bool _upgradingRemote = false;
  final Set<String> _downloadingScratchPaths = <String>{};

  @override
  void initState() {
    super.initState();
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });
    _chatSearchCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final work = _maybeReadWorkState(context);
      if (work != null && work.nodes.isNotEmpty) {
        final preferred = widget.initialNodeId;
        if (preferred != null && work.nodes.any((n) => n.id == preferred)) {
          _selectedNodeId = preferred;
        } else {
          _selectedNodeId = work.activeNodeId ?? work.nodes.first.id;
        }
      }
      unawaited(_refreshAll());
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _chatSearchCtrl.dispose();
    super.dispose();
  }

  String? _effectiveNodeId(WorkAppState? work) {
    if (work == null || work.nodes.isEmpty) return null;
    if (_selectedNodeId != null && work.nodes.any((n) => n.id == _selectedNodeId)) {
      return _selectedNodeId;
    }
    return work.activeNodeId ?? work.nodes.first.id;
  }

  Future<void> _refreshAll() async {
    await Future.wait([_loadRemote(), _loadLocal()]);
  }

  Future<void> _loadRemote() async {
    final work = _maybeReadWorkState(context);
    final nodeId = _effectiveNodeId(work);
    if (work == null || nodeId == null) {
      if (mounted) {
        setState(() {
          _overview = null;
          _scratchFiles = const [];
          _remoteError = null;
          _loadingRemote = false;
        });
      }
      return;
    }
    setState(() {
      _loadingRemote = true;
      _remoteError = null;
    });
    try {
      final overview = await work.fetchStorageOverview(nodeId);
      final files = overview.scratchFiles.isNotEmpty ? overview.scratchFiles : await _tryListScratch(work, nodeId);
      if (!mounted) return;
      setState(() {
        _overview = overview;
        _scratchFiles = files;
        _selectedSessionIds.removeWhere((id) => !overview.sessions.any((s) => s.sessionId == id));
      });
    } catch (e) {
      if (mounted) setState(() => _remoteError = '$e');
    } finally {
      if (mounted) setState(() => _loadingRemote = false);
    }
  }

  Future<List<WorkScratchFile>> _tryListScratch(WorkAppState work, String nodeId) async {
    try {
      return await work.listScratchFiles(nodeId);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _loadLocal() async {
    final app = _maybeReadAppState(context);
    if (app == null) return;
    setState(() {
      _loadingLocal = true;
      _localError = null;
    });
    try {
      final breakdown = await LocalStorageManager.inspect(app.db);
      final chats = await app.db.conversationStorageEntries();
      if (!mounted) return;
      setState(() {
        _localBreakdown = breakdown;
        _localChats = chats;
        _selectedChatIds.removeWhere((id) => !chats.any((c) => c.id == id));
      });
    } catch (e) {
      if (mounted) setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _loadingLocal = false);
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      await action();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _upgradeRemoteNode(WorkAppState work, String nodeId) async {
    if (_upgradingRemote) return;
    setState(() => _upgradingRemote = true);
    try {
      await work.triggerNodeUpgrade(nodeId, force: false);
      if (!mounted) return;
      final outcome = work.lastUpgradeOutcomeFor(nodeId);
      if (outcome?.status == WorkUpgradeOutcomeStatus.alreadyUpToDate) {
        final cleanVer = formatCleanWorkVersion(outcome?.version ?? '');
        toast(
          context,
          cleanVer.isNotEmpty
              ? t('当前服务端已是最新版本 ($cleanVer)', 'Server is already up to date ($cleanVer)')
              : t('当前服务端已是最新版本', 'Server is already up to date'),
        );
      } else if (outcome?.status == WorkUpgradeOutcomeStatus.skippedRestart) {
        toast(context, outcome!.message.isNotEmpty ? outcome.message : t('当前无需重启切换', 'No restart needed'));
      } else if (outcome?.status == WorkUpgradeOutcomeStatus.failed) {
        toast(
          context,
          t(
            '触发热更失败：${outcome!.error.isNotEmpty ? outcome.error : outcome.message}',
            'Remote upgrade failed: ${outcome.error.isNotEmpty ? outcome.error : outcome.message}',
          ),
          error: true,
        );
      } else if (outcome?.status == WorkUpgradeOutcomeStatus.upgraded) {
        final cleanVer = formatCleanWorkVersion(outcome?.version ?? '');
        toast(
          context,
          cleanVer.isNotEmpty
              ? t('服务器已更新至 $cleanVer，正在刷新存储状态', 'Server updated to $cleanVer — refreshing storage')
              : t('服务器已完成更新，正在刷新存储状态', 'Server update completed — refreshing storage'),
        );
      } else {
        toast(context, t('已下发远端热更任务，完成后正在刷新存储状态', 'Remote upgrade started'));
      }
      await _loadRemote();
    } catch (e) {
      if (mounted) toast(context, t('触发热更失败：$e', 'Remote upgrade failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _upgradingRemote = false);
    }
  }

  Future<void> _cleanWorkspaceCache(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final detected = ws.cacheDirs.where((d) => d.trim().isNotEmpty).toSet();
    final categories = <String>{..._kCacheCategoryPresets, ...detected}.toList();
    final selected = await showDialog<List<String>>(
      context: context,
      builder: (_) => _CacheCategoryDialog(workspaceName: ws.name, categories: categories, detected: detected),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    await _runAction(() async {
      final res = await work.cleanWorkspaceCache(nodeId, ws.id, categories: selected);
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理「${ws.name}」缓存，释放 ${formatStorageBytes(res.freedBytes)}',
          'Cleaned "${ws.name}" cache — freed ${formatStorageBytes(res.freedBytes)}',
        ),
      );
      await _loadRemote();
    });
  }

  Future<void> _removeWorkspaceRecord(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final ok = await confirm(
      context,
      t('移除工作区记录「${ws.name}」？', 'Remove workspace record "${ws.name}"?'),
      message: t(
        '仅从节点注册列表中移除该记录，不会删除服务器磁盘上的源代码文件。',
        'Removes only the registry entry on the node. Files on disk are kept.',
      ),
      ok: t('移除记录', 'Remove record'),
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      await _deleteWorkspace(work, nodeId, ws.id, deleteFiles: false);
      if (!mounted) return;
      toast(context, t('已移除工作区记录「${ws.name}」', 'Removed workspace "${ws.name}"'));
      await _loadRemote();
    });
  }

  Future<void> _createProject(WorkAppState work, String nodeId) async {
    if (work.activeNodeId != nodeId) {
      work.selectNode(nodeId);
    }
    await showCreateProjectSheet(context, work);
    if (mounted) await _loadRemote();
  }

  Future<void> _editWorkspace(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    if (work.activeNodeId != nodeId) {
      work.selectNode(nodeId);
    }
    final wsIdKey = _normWsKey(ws.id);
    final wsPathKey = _normWsKey(ws.path);
    WorkWorkspaceInfo? existing;
    for (final item in work.activeWorkspaces) {
      final matchesId = wsIdKey.isNotEmpty && _normWsKey(item.id) == wsIdKey;
      final matchesPath = wsPathKey.isNotEmpty && _normWsKey(item.path) == wsPathKey;
      if (matchesId || matchesPath) {
        existing = item;
        break;
      }
    }
    final target =
        existing ??
        WorkWorkspaceInfo(
          id: ws.id,
          name: ws.name.isNotEmpty ? ws.name : _labelFromPath(ws.path.isNotEmpty ? ws.path : ws.id),
          path: ws.path,
          isGitRepo: ws.isGitRepo,
        );
    await showEditProjectSheet(context, work, target);
    if (mounted) await _loadRemote();
  }

  Future<void> _adoptOrphanWorkspace(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    if (work.activeNodeId != nodeId) {
      work.selectNode(nodeId);
    }
    final initialName = ws.name.isNotEmpty ? ws.name : _labelFromPath(ws.path.isNotEmpty ? ws.path : ws.id);
    final initialPath = ws.path.isNotEmpty ? ws.path : (_looksLikeDirectoryPath(ws.id) ? ws.id : null);
    final adopted = await showAdoptOrphanProjectSheet(
      context,
      work,
      workspaceKey: ws.id,
      initialName: initialName,
      initialPath: initialPath,
    );
    if (adopted && mounted) {
      await _loadRemote();
    }
  }

  Future<void> _purgeOrphanWorkspace(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final targetPath = ws.path.isNotEmpty ? ws.path : (_looksLikeDirectoryPath(ws.id) ? ws.id : '');
    final hasPath = targetPath.isNotEmpty;
    final label = ws.name.isNotEmpty ? ws.name : _labelFromPath(targetPath.isNotEmpty ? targetPath : ws.id);
    final ok = await confirm(
      context,
      t('删除目录与会话「$label」？', 'Delete directory & sessions for "$label"?'),
      message: hasPath
          ? t(
              '将永久删除未登记目录 $targetPath 下的文件以及关联的 ${ws.sessionCount} 条会话记录，此操作不可恢复。',
              'Permanently deletes files under $targetPath and ${ws.sessionCount} associated sessions. This cannot be undone.',
            )
          : t(
              '将永久删除该孤立项目下的 ${ws.sessionCount} 条会话记录，此操作不可恢复。',
              'Permanently deletes ${ws.sessionCount} orphaned sessions. This cannot be undone.',
            ),
      ok: t('删除目录与会话', 'Delete all'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    final normId = _normWsKey(ws.id);
    final normPath = _normWsKey(ws.path);
    final matchingIds = <String>{
      for (final s in work.sessionsForNode(nodeId))
        if (!s.isNoProject &&
            ((normId.isNotEmpty && _normWsKey(s.workspacePath) == normId) ||
                (normPath.isNotEmpty && _normWsKey(s.workspacePath) == normPath)))
          s.id,
      for (final s in _overview?.sessions ?? const <WorkRemoteSessionStorageInfo>[])
        if ((normId.isNotEmpty && _normWsKey(s.workspaceId) == normId) ||
            (normPath.isNotEmpty && _normWsKey(s.workspaceId) == normPath))
          s.sessionId,
    }.toList();

    await _runAction(() async {
      if (work.activeNodeId == nodeId) {
        await work.deleteOrphanProject(ws.id, matchingIds, deleteFiles: hasPath, deleteSessions: true);
      } else {
        final transport = work.transportForNode(nodeId);
        if (transport == null) {
          throw StateError(t('节点未连接', 'Node is not connected'));
        }
        try {
          await transport.purgeOrphanWorkspace(ws.id, deleteFiles: hasPath, deleteSessions: true);
        } on ApiException catch (e) {
          if (e.status != 404 && e.status != 405) rethrow;
          if (matchingIds.isNotEmpty) {
            await transport.bulkDeleteSessions(matchingIds, hardDelete: true);
          }
        }
      }
      if (!mounted) return;
      toast(context, t('已删除「$label」的目录与会话', 'Deleted "$label" directory & sessions'));
      await _loadRemote();
    });
  }

  Future<void> _unarchiveRemoteSession(WorkAppState work, String nodeId, WorkRemoteSessionStorageInfo session) async {
    await _runAction(() async {
      await work.unarchiveSession(session.sessionId, nodeId: nodeId);
      if (!mounted) return;
      toast(context, t('已恢复会话：${session.title.isNotEmpty ? session.title : session.sessionId}', 'Session restored'));
      await _loadRemote();
    });
  }

  List<WorkWorkspaceStorageInfo> _mergeWorkspacesWithOrphans(
    WorkAppState work,
    String nodeId,
    List<WorkWorkspaceStorageInfo> remoteWorkspaces,
  ) {
    final seenKeys = <String>{};
    for (final ws in remoteWorkspaces) {
      final idKey = _normWsKey(ws.id);
      final pathKey = _normWsKey(ws.path);
      if (idKey.isNotEmpty) seenKeys.add(idKey);
      if (pathKey.isNotEmpty) seenKeys.add(pathKey);
    }

    final orphanBuckets = <String, List<WorkSession>>{};
    for (final session in work.sessionsForNode(nodeId)) {
      if (session.isNoProject) continue;
      final norm = _normWsKey(session.workspacePath);
      if (norm.isEmpty || norm == '_none' || norm == '.' || seenKeys.contains(norm)) continue;
      orphanBuckets.putIfAbsent(norm, () => []).add(session);
    }

    if (orphanBuckets.isEmpty) return remoteWorkspaces;
    final merged = [...remoteWorkspaces];
    for (final entry in orphanBuckets.entries) {
      final bucket = entry.value;
      final first = bucket.first;
      final rawPath = first.workspacePath.trim();
      final isDir = _looksLikeDirectoryPath(entry.key);
      final name = first.workspaceName.trim().isNotEmpty ? first.workspaceName.trim() : _labelFromPath(entry.key);
      merged.add(
        WorkWorkspaceStorageInfo(
          id: rawPath.isNotEmpty ? rawPath : entry.key,
          name: name.isNotEmpty ? name : entry.key,
          path: isDir ? entry.key : '',
          exists: false,
          sessionCount: bucket.length,
          registered: false,
          source: 'orphan_session',
        ),
      );
    }
    return merged;
  }

  Future<void> _deleteWorkspaceAndFiles(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final step1 = await confirm(
      context,
      t('删除项目、文件及会话？', 'Delete project, files, and sessions?'),
      message: t(
        '将移除「${ws.name}」，永久删除服务器目录 ${ws.path} 下的所有文件，并删除关联的 ${ws.sessionCount} 条会话记录。',
        'Removes "${ws.name}", permanently deletes all files under ${ws.path}, and deletes ${ws.sessionCount} associated sessions.',
      ),
      ok: t('继续确认', 'Continue'),
      destructive: true,
    );
    if (!step1 || !mounted) return;

    final step2 = await showDialog<bool>(
      context: context,
      builder: (_) =>
          _DoubleConfirmDeleteDialog(workspaceName: ws.name, workspacePath: ws.path, sessionCount: ws.sessionCount),
    );
    if (step2 != true || !mounted) return;

    await _runAction(() async {
      await _deleteWorkspace(work, nodeId, ws.id, deleteFiles: true, deleteSessions: true);
      if (!mounted) return;
      toast(context, t('已永久删除「${ws.name}」及磁盘文件与会话', 'Permanently deleted "${ws.name}", files, and sessions'));
      await _loadRemote();
    });
  }

  Future<void> _deleteWorkspace(
    WorkAppState work,
    String nodeId,
    String workspaceId, {
    required bool deleteFiles,
    bool deleteSessions = false,
  }) async {
    if (work.activeNodeId == nodeId) {
      await work.deleteProjectWorkspace(workspaceId, deleteFiles: deleteFiles, deleteSessions: deleteSessions);
      return;
    }
    final transport = work.transportForNode(nodeId);
    if (transport != null) {
      await transport.deleteWorkspace(workspaceId, deleteFiles: deleteFiles, deleteSessions: deleteSessions);
      return;
    }
    await work.deleteProjectWorkspace(workspaceId, deleteFiles: deleteFiles, deleteSessions: deleteSessions);
  }

  Future<void> _downloadScratchFile(
    WorkAppState work,
    String nodeId,
    WorkScratchFile file, {
    bool share = false,
  }) async {
    if (file.isDir) return;
    if (!share && _downloadingScratchPaths.contains(file.relPath)) return;
    if (!share && mounted) setState(() => _downloadingScratchPaths.add(file.relPath));
    try {
      final downloaded = await work.downloadScratchFile(nodeId, file.relPath);
      if (!mounted) return;
      if (share) {
        await WorkFileDownloader.shareBytes(
          context,
          filename: downloaded.filename,
          bytes: downloaded.bytes,
          mimeType: downloaded.mimeType,
        );
      } else {
        await WorkFileDownloader.saveBytes(
          context,
          filename: downloaded.filename,
          bytes: downloaded.bytes,
          mimeType: downloaded.mimeType,
        );
      }
    } catch (e) {
      if (mounted) toast(context, t('下载文件失败：$e', 'Failed to download file: $e'), error: true);
    } finally {
      if (!share && mounted) setState(() => _downloadingScratchPaths.remove(file.relPath));
    }
  }

  Future<void> _previewScratchFile(WorkAppState work, String nodeId, WorkScratchFile file) async {
    if (file.isDir) return;
    try {
      final content = await work.readScratchFile(nodeId, file.relPath);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => _ScratchPreviewDialog(
          file: file,
          content: content,
          onDownload: () => _downloadScratchFile(work, nodeId, file),
          onShare: () => _downloadScratchFile(work, nodeId, file, share: true),
        ),
      );
    } catch (e) {
      if (mounted) toast(context, t('读取文件失败：$e', 'Failed to read file: $e'), error: true);
    }
  }

  Future<void> _deleteScratchFile(WorkAppState work, String nodeId, WorkScratchFile file) async {
    final ok = await confirm(
      context,
      t('删除缓存文件「${file.name}」？', 'Delete scratch file "${file.name}"?'),
      message: file.relPath,
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      await work.deleteScratchFile(nodeId, file.relPath);
      if (!mounted) return;
      toast(context, t('已删除 ${file.name}', 'Deleted ${file.name}'));
      await _loadRemote();
    });
  }

  Future<void> _clearAllScratch(WorkAppState work, String nodeId) async {
    final ok = await confirm(
      context,
      t('清空无项目缓存？', 'Clear all scratch files?'),
      message: t('将删除远端 scratch 目录中的所有临时文件与目录。', 'Deletes all temporary files in the remote scratch directory.'),
      ok: t('清空', 'Clear all'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.clearAllScratchFiles(nodeId);
      if (!mounted) return;
      final freed = asInt(res['freed_bytes'] ?? res['freedBytes']);
      toast(context, t('已清空无项目缓存，释放 ${formatStorageBytes(freed)}', 'Cleared scratch (${formatStorageBytes(freed)})'));
      await _loadRemote();
    });
  }

  Future<void> _pruneRemote(
    WorkAppState work,
    String nodeId, {
    bool blobs = false,
    bool staging = false,
    bool archivedSessions = false,
    bool vacuumDb = false,
    required String title,
    required String message,
  }) async {
    final ok = await confirm(context, title, message: message, ok: t('执行', 'Proceed'));
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.pruneNodeStorage(
        nodeId,
        blobs: blobs,
        staging: staging,
        archivedSessions: archivedSessions,
        vacuumDb: vacuumDb,
      );
      if (!mounted) return;
      final parts = <String>[
        if (res.freedBytes > 0)
          t('释放 ${formatStorageBytes(res.freedBytes)}', 'freed ${formatStorageBytes(res.freedBytes)}'),
        if (res.removedBlobs > 0) t('清理 ${res.removedBlobs} 个 Blob', '${res.removedBlobs} blobs'),
        if (res.purgedSessions > 0) t('删除 ${res.purgedSessions} 个会话', '${res.purgedSessions} sessions'),
        if (res.vacuumed) t('已完成 VACUUM', 'VACUUM complete'),
      ];
      toast(context, parts.isEmpty ? t('维护操作已完成', 'Maintenance complete') : parts.join(' · '));
      await _loadRemote();
    });
  }

  Future<void> _cleanOrphanAttachments(AppState app) async {
    await _runAction(() async {
      final res = await LocalStorageManager.cleanOrphanAttachments(app.db);
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理 ${res.removedFiles} 个孤立附件，释放 ${formatStorageBytes(res.freedBytes)}',
          'Removed ${res.removedFiles} orphan files (${formatStorageBytes(res.freedBytes)})',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _clearExports() async {
    await _runAction(() async {
      final res = await LocalStorageManager.clearExports();
      if (!mounted) return;
      toast(
        context,
        t(
          '已清空 ${res.removedFiles} 个导出文件，释放 ${formatStorageBytes(res.freedBytes)}',
          'Cleared ${res.removedFiles} export files (${formatStorageBytes(res.freedBytes)})',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _clearLocalWorkCache(AppState app, WorkAppState? work) async {
    final ok = await confirm(
      context,
      t('清空本地 Work 缓存？', 'Clear local Work cache?'),
      message: t(
        '清除本地缓存的工作事件与未置顶会话，不影响已配对节点及远端数据。',
        'Clears cached work events and unpinned sessions. Paired nodes and remote data stay intact.',
      ),
      ok: t('清空缓存', 'Clear cache'),
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = work != null ? await work.clearLocalWorkCache() : await app.db.clearLocalWorkEventsCache();
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理 ${res.clearedEvents} 条事件与 ${res.clearedSessions} 个缓存会话',
          'Cleared ${res.clearedEvents} events & ${res.clearedSessions} cached sessions',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _vacuumLocalDb(AppState app) async {
    await _runAction(() async {
      final res = await LocalStorageManager.vacuumDatabase(app.db);
      if (!mounted) return;
      toast(
        context,
        t(
          '本地数据库已压缩：${formatStorageBytes(res.beforeBytes)} → ${formatStorageBytes(res.afterBytes)}',
          'DB vacuumed: ${formatStorageBytes(res.beforeBytes)} → ${formatStorageBytes(res.afterBytes)}',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _deleteSelectedChats(AppState app) async {
    final ids = _selectedChatIds.toList();
    if (ids.isEmpty) return;
    final ok = await confirm(
      context,
      t('批量删除 ${ids.length} 条对话？', 'Delete ${ids.length} conversations?'),
      message: t('删除后无法恢复。', 'This action cannot be undone.'),
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final deleted = await app.db.deleteConversationsBulk(ids);
      await app.refreshList();
      if (!mounted) return;
      setState(() => _selectedChatIds.clear());
      toast(context, t('已删除 $deleted 条对话', 'Deleted $deleted conversations'));
      await _loadLocal();
    });
  }

  Future<void> _deleteEmptyChats(AppState app) async {
    await _runAction(() async {
      final deleted = await app.db.deleteEmptyConversations();
      await app.refreshList();
      if (!mounted) return;
      toast(context, t('已清理 $deleted 条空对话', 'Removed $deleted empty conversations'));
      await _loadLocal();
    });
  }

  Future<void> _deleteOldChats(AppState app) async {
    final ok = await confirm(
      context,
      t('清理 30 天前未置顶对话？', 'Delete unpinned chats older than 30 days?'),
      message: t('已置顶的对话将被保留。', 'Pinned conversations will be preserved.'),
      ok: t('清理', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final cutoff = DateTime.now().subtract(const Duration(days: 30));
      final deleted = await app.db.deleteConversationsOlderThan(cutoff, keepPinned: true);
      await app.refreshList();
      if (!mounted) return;
      toast(context, t('已清理 $deleted 条历史对话', 'Deleted $deleted old conversations'));
      await _loadLocal();
    });
  }

  Future<void> _bulkRemoteSessions(WorkAppState work, String nodeId, {required bool hardDelete}) async {
    final ids = _selectedSessionIds.toList();
    if (ids.isEmpty) return;
    final ok = await confirm(
      context,
      hardDelete
          ? t('彻底删除 ${ids.length} 个远端会话？', 'Permanently delete ${ids.length} sessions?')
          : t('归档 ${ids.length} 个远端会话？', 'Archive ${ids.length} sessions?'),
      message: hardDelete
          ? t('将永久移除远端事件日志与本地缓存，无法恢复。', 'Permanently deletes remote ledgers and local cache.')
          : t('会话将移入已归档列表，可稍后彻底清理。', 'Moves selected sessions to archived state.'),
      ok: hardDelete ? t('彻底删除', 'Delete') : t('归档', 'Archive'),
      destructive: hardDelete,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.bulkDeleteSessions(nodeId, ids, hardDelete: hardDelete);
      if (!mounted) return;
      setState(() => _selectedSessionIds.clear());
      toast(
        context,
        hardDelete
            ? t(
                '已删除 ${res.deletedCount} 个会话（${res.freedEvents} 条事件）',
                'Deleted ${res.deletedCount} sessions (${res.freedEvents} events)',
              )
            : t('已归档 ${res.deletedCount} 个会话', 'Archived ${res.deletedCount} sessions'),
      );
      await _loadRemote();
    });
  }

  List<ConversationStorageEntry> get _filteredChats {
    final q = _chatSearchCtrl.text.trim().toLowerCase();
    final filtered = _localChats.where((c) {
      if (q.isEmpty) return true;
      return c.title.toLowerCase().contains(q) || c.id.toLowerCase().contains(q);
    }).toList();
    filtered.sort((a, b) {
      if (_chatSort == 'time') {
        return b.updatedAt.compareTo(a.updatedAt);
      }
      final cmp = b.bytes.compareTo(a.bytes);
      return cmp != 0 ? cmp : b.updatedAt.compareTo(a.updatedAt);
    });
    return filtered;
  }

  WorkNode? _effectiveNode(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) return null;
    for (final n in work.nodes) {
      if (n.id == nodeId) return n;
    }
    return null;
  }

  int? _remoteTotalBytes() {
    final ov = _overview;
    if (ov == null) return null;
    return ov.workspacesTotalBytes +
        ov.scratchBytes +
        ov.blobsBytes +
        ov.dbBytes +
        ov.runtimesBytes +
        ov.releasesBytes +
        ov.stagingBytes;
  }

  void _selectScope(StorageScope next) {
    if (next == _scope) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _scope = next);
    if (next == StorageScope.remote && _overview == null && !_loadingRemote) {
      unawaited(_loadRemote());
    } else if (next == StorageScope.local && _localBreakdown == null && !_loadingLocal) {
      unawaited(_loadLocal());
    }
  }

  Widget _buildScrollableEmptyState({
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? action,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: math.max(0, constraints.maxHeight - 28)),
          child: Center(
            child: EmptyState(icon: icon, title: title, subtitle: subtitle, action: action),
          ),
        ),
      ),
    );
  }

  Widget _buildNoCloudNodeAction() {
    return FilledButton.tonalIcon(
      key: const ValueKey('storage-switch-to-local-cta'),
      style: _compactTonalButtonStyle(context),
      onPressed: () => _selectScope(StorageScope.local),
      icon: const Icon(Icons.smartphone_rounded, size: 16),
      label: Text(t('管理本机存储', 'Open local storage')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final work = _maybeWatchWorkState(context);
    final app = _maybeReadAppState(context);
    final nodeId = _effectiveNodeId(work);
    final activeNode = _effectiveNode(work, nodeId);
    final activeNodeState = (work != null && nodeId != null) ? work.connectionStateFor(nodeId) : null;
    final remoteOnline =
        activeNode != null &&
        (activeNodeState == WorkConnectionState.connected ||
            activeNodeState == WorkConnectionState.degradedSse ||
            activeNode.online);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isRemote = _scope == StorageScope.remote;
    final isRefreshing = isRemote ? _loadingRemote : _loadingLocal;
    final remoteTotal = _remoteTotalBytes();
    final localSummary = _localBreakdown != null
        ? formatStorageBytes(_localBreakdown!.totalBytes)
        : t('应用数据与缓存', 'App data & cache');
    final remoteSummary = (work == null || work.nodes.isEmpty)
        ? t('未连接节点', 'No nodes')
        : remoteTotal != null
        ? (work.nodes.length > 1
              ? '${formatStorageBytes(remoteTotal)} · ${t('${work.nodes.length} 节点', '${work.nodes.length} nodes')}'
              : formatStorageBytes(remoteTotal))
        : (work.nodes.length > 1
              ? t('${work.nodes.length} 台云电脑', '${work.nodes.length} nodes')
              : (activeNode?.name ?? t('远端节点', 'Cloud node')));
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final tabsHeaderHeight = 44.0 + (16.0 * textScale).clamp(16.0, 28.0);

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite ? constraints.maxWidth : MediaQuery.sizeOf(context).width;
        final isNarrow = width < 480;
        return Scaffold(
          appBar: AppBar(
            title: Text(t('存储与数据管理', 'Storage & Data'), maxLines: 1, overflow: TextOverflow.ellipsis),
            actions: [
              if (isRemote && work != null && work.nodes.length > 1 && nodeId != null)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: isNarrow ? 128 : 220),
                    child: MewDropdownButton<String>(
                      key: const ValueKey('storage-node-selector'),
                      compact: true,
                      title: null,
                      leadingIcon: Icons.dns_outlined,
                      value: nodeId,
                      options: [
                        for (final n in work.nodes)
                          MewDropdownOption<String>(
                            value: n.id,
                            label: n.name,
                            subtitle: n.address,
                            icon: Icons.dns_outlined,
                          ),
                      ],
                      onChanged: (nextId) {
                        setState(() {
                          _selectedNodeId = nextId;
                          _selectedSessionIds.clear();
                        });
                        unawaited(_loadRemote());
                      },
                    ),
                  ),
                ),
              IconButton(
                key: const ValueKey('storage-refresh-btn'),
                tooltip: t('刷新', 'Refresh'),
                onPressed: (isRefreshing || _busyAction)
                    ? null
                    : () => unawaited(isRemote ? _loadRemote() : _loadLocal()),
                icon: isRefreshing
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                      )
                    : const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
                    child: _StorageScopeSwitcher(
                      key: const ValueKey('storage-scope-switcher'),
                      scope: _scope,
                      localSummary: localSummary,
                      remoteSummary: remoteSummary,
                      remoteOnline: remoteOnline,
                      onChanged: _selectScope,
                    ),
                  ),
                  Expanded(
                    child: isRemote
                        ? NestedScrollView(
                            headerSliverBuilder: (context, _) => [
                              SliverToBoxAdapter(
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                                  child: _RemoteStorageHeroCard(
                                    overview: _overview,
                                    hasNode: work != null && nodeId != null,
                                    nodeName: activeNode?.name,
                                    loading: _loadingRemote,
                                    error: _remoteError,
                                  ),
                                ),
                              ),
                              SliverPersistentHeader(
                                pinned: true,
                                delegate: _PinnedStorageTabsDelegate(
                                  height: tabsHeaderHeight,
                                  backgroundColor: theme.scaffoldBackgroundColor,
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                                    child: Align(
                                      alignment: Alignment.center,
                                      child: _StorageSegmentedTabs(
                                        key: const ValueKey('storage-segmented-tabs'),
                                        controller: _tabController,
                                        tabs: [
                                          (Icons.folder_outlined, t('项目工作区', 'Workspaces')),
                                          (Icons.auto_awesome_outlined, t('无项目缓存', 'Scratch')),
                                          (Icons.terminal_rounded, t('远端工作会话', 'Remote Sessions')),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            body: TabBarView(
                              controller: _tabController,
                              children: [
                                _buildWorkspacesTab(work, nodeId),
                                _buildScratchTab(work, nodeId),
                                _buildRemoteSessionsTab(work, nodeId),
                              ],
                            ),
                          )
                        : _buildLocalStorageBody(app, work),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildRemoteUpgradeView(WorkAppState work, String nodeId, {required bool isScratch}) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: _RemoteStorageUpgradeCard(
            endpointHint: isScratch ? '/api/v1/storage/scratch' : '/api/v1/storage/overview',
            upgrading: _upgradingRemote,
            onUpgrade: () => unawaited(_upgradeRemoteNode(work, nodeId)),
            onOpenNodeDetail: () => unawaited(
              Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: nodeId))),
            ),
            onRetry: () => unawaited(_loadRemote()),
          ),
        ),
      ),
    );
  }

  Widget _buildWorkspacesTab(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) {
      return _buildScrollableEmptyState(
        icon: Icons.dns_outlined,
        title: t('暂无云电脑节点', 'No cloud nodes connected'),
        subtitle: t('连接远程工作节点后即可查看与清理项目工作区缓存。', 'Connect a remote node to inspect and clean workspaces.'),
        action: _buildNoCloudNodeAction(),
      );
    }
    if (_loadingRemote && _overview == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null && _overview == null) {
      if (_isRemoteNotFoundError(_remoteError)) {
        return _buildRemoteUpgradeView(work, nodeId, isScratch: false);
      }
      return _buildScrollableEmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('无法读取远端存储信息', 'Remote storage unavailable'),
        subtitle: _remoteError!,
        action: OutlinedButton.icon(
          style: _compactOutlinedButtonStyle(context),
          onPressed: () => unawaited(_loadRemote()),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(t('重试', 'Retry')),
        ),
      );
    }

    final overview = _overview;
    final workspaces = _mergeWorkspacesWithOrphans(
      work,
      nodeId,
      overview?.workspaces ?? const <WorkWorkspaceStorageInfo>[],
    );
    final maxWsBytes = workspaces.fold<int>(1, (acc, w) => math.max(acc, w.sizeBytes));
    final totalWs = overview?.workspacesTotalBytes ?? workspaces.fold<int>(0, (acc, w) => acc + w.sizeBytes);
    final freeDisk = overview?.diskFreeBytes ?? 0;
    final diskTotal = overview?.diskTotalBytes ?? 0;
    final usedRatio = diskTotal > 0 ? (totalWs / diskTotal).clamp(0.0, 1.0) : 0.0;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        MewCard(
          borderRadius: MewRadius.rLg,
          borderColor: mew.cardBorder,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          t('工作区总占用 ${formatStorageBytes(totalWs)}', 'Workspaces: ${formatStorageBytes(totalWs)}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          t(
                            '远端磁盘可用 ${formatStorageBytes(freeDisk)}',
                            'Remote free disk: ${formatStorageBytes(freeDisk)}',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.tonalIcon(
                    key: const ValueKey('storage-new-project-btn'),
                    style: _compactTonalButtonStyle(context),
                    onPressed: _busyAction ? null : () => unawaited(_createProject(work, nodeId)),
                    icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                    label: Text(t('新建项目', 'New project')),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: MewRadius.rPill,
                child: LinearProgressIndicator(value: usedRatio, minHeight: 7),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (workspaces.isEmpty)
          EmptyState(
            icon: Icons.folder_open_rounded,
            title: t('还没有项目工作区', 'No project workspaces'),
            subtitle: t('新建项目或从 GitHub 拉取仓库后将在此显示占用详情。', 'Projects created or cloned on this node appear here.'),
          )
        else
          for (final ws in workspaces) ...[
            _WorkspaceStorageCard(
              workspace: ws,
              maxBytes: maxWsBytes,
              busy: _busyAction,
              onEdit: () => unawaited(_editWorkspace(work, nodeId, ws)),
              onCleanCache: () => unawaited(_cleanWorkspaceCache(work, nodeId, ws)),
              onRemoveRecord: () => unawaited(_removeWorkspaceRecord(work, nodeId, ws)),
              onDeleteFiles: () => unawaited(_deleteWorkspaceAndFiles(work, nodeId, ws)),
              onAdopt: () => unawaited(_adoptOrphanWorkspace(work, nodeId, ws)),
              onPurgeOrphan: () => unawaited(_purgeOrphanWorkspace(work, nodeId, ws)),
            ),
            const SizedBox(height: 12),
          ],
      ],
    );
  }

  Widget _buildScratchTab(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) {
      return _buildScrollableEmptyState(
        icon: Icons.cleaning_services_outlined,
        title: t('暂无云电脑节点', 'No cloud nodes connected'),
        subtitle: t('连接远程节点后即可管理无项目临时文件与服务端缓存。', 'Connect a remote node to manage scratch files and caches.'),
        action: _buildNoCloudNodeAction(),
      );
    }
    if (_loadingRemote && _overview == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null && _overview == null) {
      if (_isRemoteNotFoundError(_remoteError)) {
        return _buildRemoteUpgradeView(work, nodeId, isScratch: true);
      }
      return _buildScrollableEmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('无法读取无项目缓存', 'Scratch cache unavailable'),
        subtitle: _remoteError!,
        action: OutlinedButton.icon(
          style: _compactOutlinedButtonStyle(context),
          onPressed: () => unawaited(_loadRemote()),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(t('重试', 'Retry')),
        ),
      );
    }

    final overview = _overview;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final scratchDir = (overview != null && overview.scratchDir.isNotEmpty)
        ? overview.scratchDir
        : r'$MEWHUB_HOME/data/scratch';

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        MewCard(
          borderRadius: MewRadius.rLg,
          borderColor: mew.cardBorder,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  IconBadge(Icons.folder_special_outlined, color: scheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('无项目缓存 (_none)', 'No-Project Cache (_none)'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          scratchDir,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    formatStorageBytes(overview?.scratchBytes ?? 0),
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: scheme.primary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  MewPillBadge(
                    label: t(
                      '文件 ${overview?.scratchFileCount ?? _scratchFiles.length}',
                      '${overview?.scratchFileCount ?? _scratchFiles.length} files',
                    ),
                    color: scheme.primary,
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'Blobs ${formatStorageBytes(overview?.blobsBytes ?? 0)} (${overview?.blobsCount ?? 0})',
                    color: const Color(0xFF2D82B5),
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'Staging ${formatStorageBytes(overview?.stagingBytes ?? 0)}',
                    color: mew.warning,
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'SQLite DB ${formatStorageBytes(overview?.dbBytes ?? 0)}',
                    color: mew.success,
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    key: const ValueKey('scratch-clear-all-btn'),
                    style: _compactTonalButtonStyle(context),
                    onPressed: _busyAction ? null : () => unawaited(_clearAllScratch(work, nodeId)),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                    label: Text(t('清空无项目缓存', 'Clear scratch')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-prune-blobs-btn'),
                    style: _compactOutlinedButtonStyle(context),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              blobs: true,
                              title: t('清理无引用 Blobs？', 'Prune unused blobs?'),
                              message: t('仅删除不再被任何会话引用的附件对象。', 'Removes unreferenced blob objects only.'),
                            ),
                          ),
                    icon: const Icon(Icons.auto_delete_outlined, size: 16),
                    label: Text(t('清理 Blobs', 'Prune Blobs')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-prune-staging-btn'),
                    style: _compactOutlinedButtonStyle(context),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              staging: true,
                              title: t('清理 Staging 暂存目录？', 'Clean staging cache?'),
                              message: t('删除中断上传或热更残留的临时包文件。', 'Removes leftover staging upload packages.'),
                            ),
                          ),
                    icon: const Icon(Icons.layers_clear_outlined, size: 16),
                    label: Text(t('清理 Staging', 'Clean Staging')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-vacuum-db-btn'),
                    style: _compactOutlinedButtonStyle(context),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              vacuumDb: true,
                              title: t('压缩远端数据库？', 'VACUUM remote database?'),
                              message: t('整理 SQLite 空闲页以回收磁盘空间。', 'Reclaims unused SQLite pages on the remote node.'),
                            ),
                          ),
                    icon: const Icon(Icons.compress_rounded, size: 16),
                    label: Text(t('压缩远端数据库 (VACUUM)', 'VACUUM Remote DB')),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (_scratchFiles.isEmpty)
          EmptyState(
            icon: Icons.check_circle_outline_rounded,
            title: t('无项目缓存很干净', 'Scratch directory is empty'),
            subtitle: t('当前没有临时生成的 scratch 文件。', 'No temporary scratch files found.'),
          )
        else
          MewCard(
            borderRadius: MewRadius.rLg,
            borderColor: mew.cardBorder,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                for (var i = 0; i < _scratchFiles.length; i++) ...[
                  if (i > 0) const Divider(height: 1, indent: 52, endIndent: 12),
                  _ScratchFileTile(
                    file: _scratchFiles[i],
                    downloading: _downloadingScratchPaths.contains(_scratchFiles[i].relPath),
                    onTap: () => unawaited(_previewScratchFile(work, nodeId, _scratchFiles[i])),
                    onDownload: () => unawaited(_downloadScratchFile(work, nodeId, _scratchFiles[i])),
                    onDelete: () => unawaited(_deleteScratchFile(work, nodeId, _scratchFiles[i])),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildLocalStorageBody(AppState? app, WorkAppState? work) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final b = _localBreakdown;
    final chats = _filteredChats;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 28),
      children: [
        _LocalStorageHeroCard(breakdown: b, loading: _loadingLocal, error: _localError),
        const SizedBox(height: 12),
        if (b != null)
          MewCard(
            borderRadius: MewRadius.rLg,
            borderColor: mew.cardBorder,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        t('本机存储明细', 'Local Storage Breakdown'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: 8),
                    MewPillBadge(
                      label: t('${b.conversationCount} 对话', '${b.conversationCount} chats'),
                      color: scheme.primary,
                      compact: true,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                SizedBox(height: 150, child: _LocalBarChart(breakdown: b)),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    MewPillBadge(label: 'DB ${formatStorageBytes(b.dbBytes)}', color: scheme.primary, compact: true),
                    MewPillBadge(
                      label: t(
                        '附件 ${formatStorageBytes(b.filesBytes)} (${b.filesCount})',
                        'Files ${formatStorageBytes(b.filesBytes)} (${b.filesCount})',
                      ),
                      color: const Color(0xFF2D82B5),
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '头像 ${formatStorageBytes(b.avatarsBytes + b.backgroundsBytes)}',
                        'Avatars ${formatStorageBytes(b.avatarsBytes + b.backgroundsBytes)}',
                      ),
                      color: const Color(0xFF7B5AC8),
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '导出 ${formatStorageBytes(b.exportsBytes)}',
                        'Exports ${formatStorageBytes(b.exportsBytes)}',
                      ),
                      color: mew.warning,
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '备份 ${formatStorageBytes(b.backupsBytes)}',
                        'Backups ${formatStorageBytes(b.backupsBytes)}',
                      ),
                      color: mew.success,
                      compact: true,
                    ),
                  ],
                ),
                if (app != null) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('local-clean-orphans-btn'),
                        style: _compactOutlinedButtonStyle(context),
                        onPressed: _busyAction ? null : () => unawaited(_cleanOrphanAttachments(app)),
                        icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                        label: Text(t('清理孤立附件', 'Clean orphans')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-clear-exports-btn'),
                        style: _compactOutlinedButtonStyle(context),
                        onPressed: _busyAction ? null : () => unawaited(_clearExports()),
                        icon: const Icon(Icons.folder_delete_outlined, size: 16),
                        label: Text(t('清空导出缓存', 'Clear exports')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-clear-work-cache-btn'),
                        style: _compactOutlinedButtonStyle(context),
                        onPressed: _busyAction ? null : () => unawaited(_clearLocalWorkCache(app, work)),
                        icon: const Icon(Icons.layers_clear_outlined, size: 16),
                        label: Text(t('清空本地 Work 缓存', 'Clear Work cache')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-vacuum-db-btn'),
                        style: _compactOutlinedButtonStyle(context),
                        onPressed: _busyAction ? null : () => unawaited(_vacuumLocalDb(app)),
                        icon: const Icon(Icons.compress_rounded, size: 16),
                        label: Text(t('压缩本地数据库 (VACUUM)', 'VACUUM Local DB')),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          )
        else if (_loadingLocal)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_localError != null)
          MewCard(
            borderRadius: MewRadius.rLg,
            borderColor: scheme.error.withValues(alpha: 0.35),
            padding: const EdgeInsets.all(14),
            child: Text(_localError!, style: TextStyle(color: scheme.error)),
          ),
        const SizedBox(height: 12),
        _buildLocalChatsSection(app, chats),
      ],
    );
  }

  Widget _buildRemoteSessionsTab(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) {
      return _buildScrollableEmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('暂无云电脑节点', 'No remote node connected'),
        subtitle: t('连接远端节点后可批量归档、恢复或删除工作会话。', 'Connect a remote node to manage sessions.'),
        action: _buildNoCloudNodeAction(),
      );
    }
    if (_loadingRemote && _overview == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null && _overview == null) {
      if (_isRemoteNotFoundError(_remoteError)) {
        return _buildRemoteUpgradeView(work, nodeId, isScratch: false);
      }
      return _buildScrollableEmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('无法读取远端工作会话', 'Remote sessions unavailable'),
        subtitle: _remoteError!,
        action: OutlinedButton.icon(
          style: _compactOutlinedButtonStyle(context),
          onPressed: () => unawaited(_loadRemote()),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(t('重试', 'Retry')),
        ),
      );
    }
    final remoteSessions = _overview?.sessions ?? const <WorkRemoteSessionStorageInfo>[];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [_buildRemoteSessionsSection(work, nodeId, remoteSessions)],
    );
  }

  Widget _buildLocalChatsSection(AppState? app, List<ConversationStorageEntry> chats) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    if (app == null) {
      return EmptyState(
        icon: Icons.chat_bubble_outline_rounded,
        title: t('无法访问本地数据库', 'Local database unavailable'),
        subtitle: t('请在主应用打开此页面管理本地对话。', 'Open from the main app to manage chats.'),
      );
    }
    return MewCard(
      borderRadius: MewRadius.rLg,
      borderColor: mew.cardBorder,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('本机对话管理', 'Local Conversations'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              MewPillBadge(
                label: chats.length == _localChats.length
                    ? t('${chats.length} 条', '${chats.length}')
                    : '${chats.length}/${_localChats.length}',
                color: scheme.onSurfaceVariant,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('storage-chat-search'),
                  controller: _chatSearchCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: scheme.surfaceContainerLow,
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                    suffixIcon: _chatSearchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: t('清空搜索', 'Clear search'),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                            icon: const Icon(Icons.close_rounded, size: 16),
                            onPressed: _chatSearchCtrl.clear,
                          ),
                    hintText: t('搜索对话标题…', 'Search chats…'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    border: OutlineInputBorder(
                      borderRadius: MewRadius.rPill,
                      borderSide: BorderSide(color: mew.cardBorder, width: 0.85),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: MewRadius.rPill,
                      borderSide: BorderSide(color: mew.cardBorder, width: 0.85),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              MewDropdownButton<String>(
                key: const ValueKey('storage-chat-sort'),
                compact: true,
                title: null,
                value: _chatSort,
                options: [
                  MewDropdownOption<String>(value: 'size', label: t('按大小', 'Size'), icon: Icons.data_usage_rounded),
                  MewDropdownOption<String>(value: 'time', label: t('按时间', 'Recent'), icon: Icons.schedule_rounded),
                ],
                onChanged: (v) => setState(() => _chatSort = v),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                style: _compactTextButtonStyle(context),
                onPressed: () {
                  setState(() {
                    for (final c in chats) {
                      if (!c.pinned) _selectedChatIds.add(c.id);
                    }
                  });
                },
                icon: const Icon(Icons.select_all_rounded, size: 16),
                label: Text(t('全选未置顶', 'Select unpinned')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('storage-chat-delete-selected-btn'),
                style: _compactTonalButtonStyle(context),
                onPressed: (_selectedChatIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_deleteSelectedChats(app)),
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: Text(
                  _selectedChatIds.isEmpty
                      ? t('批量删除', 'Delete selected')
                      : t('删除 (${_selectedChatIds.length})', 'Delete (${_selectedChatIds.length})'),
                ),
              ),
              OutlinedButton(
                style: _compactOutlinedButtonStyle(context),
                onPressed: _busyAction ? null : () => unawaited(_deleteEmptyChats(app)),
                child: Text(t('清理空对话', 'Empty chats')),
              ),
              OutlinedButton(
                style: _compactOutlinedButtonStyle(context),
                onPressed: _busyAction ? null : () => unawaited(_deleteOldChats(app)),
                child: Text(t('清理 30 天前未置顶', 'Older than 30d')),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Divider(height: 1),
          if (chats.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 22),
              child: Center(
                child: Text(
                  t('没有匹配的本地对话', 'No matching local conversations'),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            )
          else
            for (var i = 0; i < chats.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 46, endIndent: 8),
              CheckboxListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                controlAffinity: ListTileControlAffinity.leading,
                value: _selectedChatIds.contains(chats[i].id),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedChatIds.add(chats[i].id);
                    } else {
                      _selectedChatIds.remove(chats[i].id);
                    }
                  });
                },
                title: Row(
                  children: [
                    if (chats[i].pinned) ...[
                      Icon(Icons.push_pin_rounded, size: 14, color: scheme.primary),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      child: Text(
                        chats[i].title.trim().isEmpty ? t('未命名对话', 'Untitled') : chats[i].title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                subtitle: Text(
                  t(
                    '${chats[i].messageCount} 条消息 · ${formatDateTime(chats[i].updatedAt)}',
                    '${chats[i].messageCount} msgs · ${formatDateTime(chats[i].updatedAt)}',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: Text(
                  formatStorageBytes(chats[i].bytes),
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
        ],
      ),
    );
  }

  Widget _buildRemoteSessionsSection(WorkAppState? work, String? nodeId, List<WorkRemoteSessionStorageInfo> sessions) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    if (work == null || nodeId == null) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('暂无云电脑节点', 'No remote node connected'),
        subtitle: t('连接远端节点后可批量归档或删除工作会话。', 'Connect a remote node to manage sessions.'),
      );
    }
    final archivedCount = sessions.where((s) => s.archived).length;
    return MewCard(
      borderRadius: MewRadius.rLg,
      borderColor: mew.cardBorder,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  t('远端工作会话列表', 'Remote Work Sessions'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              MewPillBadge(
                label: t('${sessions.length} 会话', '${sessions.length} sessions'),
                color: scheme.primary,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                style: _compactTextButtonStyle(context),
                onPressed: () {
                  setState(() {
                    for (final s in sessions) {
                      _selectedSessionIds.add(s.sessionId);
                    }
                  });
                },
                icon: const Icon(Icons.select_all_rounded, size: 16),
                label: Text(t('全选', 'Select all')),
              ),
              OutlinedButton.icon(
                key: const ValueKey('remote-sessions-archive-btn'),
                style: _compactOutlinedButtonStyle(context),
                onPressed: (_selectedSessionIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_bulkRemoteSessions(work, nodeId, hardDelete: false)),
                icon: const Icon(Icons.archive_outlined, size: 16),
                label: Text(t('批量归档', 'Archive')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('remote-sessions-delete-btn'),
                style: _compactTonalButtonStyle(context),
                onPressed: (_selectedSessionIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_bulkRemoteSessions(work, nodeId, hardDelete: true)),
                icon: const Icon(Icons.delete_forever_outlined, size: 16),
                label: Text(
                  _selectedSessionIds.isEmpty
                      ? t('彻底删除', 'Delete')
                      : t('删除 (${_selectedSessionIds.length})', 'Delete (${_selectedSessionIds.length})'),
                ),
              ),
              OutlinedButton.icon(
                key: const ValueKey('remote-sessions-purge-archived-btn'),
                style: _compactOutlinedButtonStyle(context),
                onPressed: (_busyAction || archivedCount == 0)
                    ? null
                    : () => unawaited(
                        _pruneRemote(
                          work,
                          nodeId,
                          archivedSessions: true,
                          title: t('彻底清理 $archivedCount 个已归档会话？', 'Purge $archivedCount archived sessions?'),
                          message: t(
                            '此操作将从远端数据库中永久删除所有已归档会话及事件。',
                            'Permanently purges all archived sessions on the node.',
                          ),
                        ),
                      ),
                icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                label: Text(t('彻底清理已归档 ($archivedCount)', 'Purge archived ($archivedCount)')),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Divider(height: 1),
          if (sessions.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 22),
              child: Center(
                child: Text(
                  t('暂无远端工作会话', 'No remote work sessions'),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            )
          else
            for (var i = 0; i < sessions.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 46, endIndent: 8),
              CheckboxListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                controlAffinity: ListTileControlAffinity.leading,
                value: _selectedSessionIds.contains(sessions[i].sessionId),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedSessionIds.add(sessions[i].sessionId);
                    } else {
                      _selectedSessionIds.remove(sessions[i].sessionId);
                    }
                  });
                },
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        sessions[i].title.trim().isEmpty ? sessions[i].sessionId : sessions[i].title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (sessions[i].archived) ...[
                      const SizedBox(width: 6),
                      MewPillBadge(label: t('已归档', 'Archived'), color: scheme.onSurfaceVariant, compact: true),
                    ],
                  ],
                ),
                subtitle: Text(
                  [
                    if (sessions[i].workspaceName.isNotEmpty) sessions[i].workspaceName,
                    t('${sessions[i].eventCount} 条事件', '${sessions[i].eventCount} events'),
                    if (sessions[i].updatedAtMs > 0)
                      formatDateTime(DateTime.fromMillisecondsSinceEpoch(sessions[i].updatedAtMs)),
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (sessions[i].archived) ...[
                      IconButton(
                        key: ValueKey('remote-session-unarchive-${sessions[i].sessionId}'),
                        tooltip: t('取消归档', 'Unarchive'),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        visualDensity: VisualDensity.compact,
                        onPressed: _busyAction
                            ? null
                            : () => unawaited(_unarchiveRemoteSession(work, nodeId, sessions[i])),
                        icon: const Icon(Icons.unarchive_outlined, size: 18),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      formatStorageBytes(sessions[i].approxBytes),
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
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
}

class _PinnedStorageTabsDelegate extends SliverPersistentHeaderDelegate {
  const _PinnedStorageTabsDelegate({required this.height, required this.backgroundColor, required this.child});

  final double height;
  final Color backgroundColor;
  final Widget child;

  @override
  double get minExtent => height;

  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    return ColoredBox(
      color: backgroundColor,
      child: SizedBox.expand(child: child),
    );
  }

  @override
  bool shouldRebuild(covariant _PinnedStorageTabsDelegate oldDelegate) =>
      oldDelegate.height != height || oldDelegate.backgroundColor != backgroundColor || oldDelegate.child != child;
}

class _StorageScopeSwitcher extends StatelessWidget {
  const _StorageScopeSwitcher({
    super.key,
    required this.scope,
    required this.localSummary,
    required this.remoteSummary,
    required this.remoteOnline,
    required this.onChanged,
  });

  final StorageScope scope;
  final String localSummary;
  final String remoteSummary;
  final bool remoteOnline;
  final ValueChanged<StorageScope> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const outerRadius = BorderRadius.all(Radius.circular(18));
    const segmentRadius = BorderRadius.all(Radius.circular(14));

    final items = <(StorageScope, Key, IconData, String, String, bool)>[
      (
        StorageScope.local,
        const ValueKey('storage-scope-local'),
        Icons.smartphone_rounded,
        t('本机存储', 'Local Storage'),
        localSummary,
        false,
      ),
      (
        StorageScope.remote,
        const ValueKey('storage-scope-remote'),
        Icons.cloud_outlined,
        t('云电脑存储', 'Cloud Storage'),
        remoteSummary,
        remoteOnline,
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 340;
        final badgeSize = compact ? 24.0 : 28.0;
        final iconSize = compact ? 14.0 : 16.0;
        return Container(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.62 : 0.76),
            borderRadius: outerRadius,
            border: Border.all(color: mew.cardBorder.withValues(alpha: 0.88), width: 0.9),
          ),
          child: ClipRRect(
            borderRadius: outerRadius,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Row(
                children: [
                  for (var idx = 0; idx < items.length; idx++) ...[
                    if (idx > 0) const SizedBox(width: 4),
                    Expanded(
                      child: Builder(
                        builder: (context) {
                          final item = items[idx];
                          final selected = scope == item.$1;
                          return Semantics(
                            button: true,
                            selected: selected,
                            label: '${item.$4}, ${item.$5}',
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                key: item.$2,
                                borderRadius: segmentRadius,
                                onTap: () => onChanged(item.$1),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOutCubic,
                                  padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 11, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: selected ? mew.elevatedSurface : Colors.transparent,
                                    borderRadius: segmentRadius,
                                    border: Border.all(
                                      color: selected
                                          ? scheme.primary.withValues(alpha: dark ? 0.44 : 0.28)
                                          : Colors.transparent,
                                      width: 1.0,
                                    ),
                                    boxShadow: selected ? MewShadows.soft(context) : null,
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: badgeSize,
                                        height: badgeSize,
                                        decoration: BoxDecoration(
                                          color: selected
                                              ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14)
                                              : scheme.onSurfaceVariant.withValues(alpha: dark ? 0.14 : 0.09),
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(
                                          item.$3,
                                          size: iconSize,
                                          color: selected ? scheme.primary : scheme.onSurfaceVariant,
                                        ),
                                      ),
                                      SizedBox(width: compact ? 6 : 8),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              item.$4,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: compact ? 12.2 : 13,
                                                height: 1.2,
                                                fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                                                color: selected
                                                    ? scheme.primary
                                                    : scheme.onSurface.withValues(alpha: 0.82),
                                              ),
                                            ),
                                            const SizedBox(height: 1.5),
                                            Row(
                                              children: [
                                                if (item.$6) ...[
                                                  Container(
                                                    width: 6,
                                                    height: 6,
                                                    decoration: BoxDecoration(
                                                      color: mew.success,
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 4),
                                                ],
                                                Expanded(
                                                  child: Text(
                                                    item.$5,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: theme.textTheme.labelSmall?.copyWith(
                                                      fontSize: compact ? 10 : 10.6,
                                                      height: 1.2,
                                                      color: selected
                                                          ? scheme.onSurfaceVariant
                                                          : scheme.onSurfaceVariant.withValues(alpha: 0.82),
                                                      fontFeatures: const [FontFeature.tabularFigures()],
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
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _RemoteStorageHeroCard extends StatelessWidget {
  const _RemoteStorageHeroCard({
    required this.overview,
    required this.hasNode,
    this.nodeName,
    required this.loading,
    required this.error,
  });

  final WorkStorageOverview? overview;
  final bool hasNode;
  final String? nodeName;
  final bool loading;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final ov = overview;

    if (ov == null) {
      final subtitle = !hasNode
          ? t('未连接云电脑节点，连接后显示远端磁盘与项目占用', 'Connect a cloud computer to inspect remote usage')
          : loading
          ? t('正在读取远端云电脑存储信息…', 'Loading remote cloud computer storage…')
          : _isRemoteNotFoundError(error)
          ? t('当前节点版本较旧，需要升级后查看远端存储明细', 'Upgrade the node daemon to view remote storage breakdown')
          : t('暂无法获取远端存储数据，可点击右上角刷新重试', 'Remote storage data unavailable. Tap refresh to retry.');
      return _HeroCardShell(
        badgeLabel: t('云电脑', 'Remote'),
        secondaryBadgeLabel: nodeName,
        headline: '--',
        subtitle: subtitle,
        segments: const [],
        loading: loading,
      );
    }

    final segments = <(String, int, Color)>[
      (t('工作区', 'Workspaces'), ov.workspacesTotalBytes, scheme.primary),
      (t('无项目缓存', 'Scratch'), ov.scratchBytes, mew.warning),
      ('Blobs', ov.blobsBytes, const Color(0xFF2D82B5)),
      ('SQLite DB', ov.dbBytes, mew.success),
      (t('运行时/暂存', 'Runtime'), ov.runtimesBytes + ov.releasesBytes + ov.stagingBytes, const Color(0xFF7B5AC8)),
    ];
    final totalBytes = segments.fold<int>(0, (sum, seg) => sum + seg.$2);
    return _HeroCardShell(
      badgeLabel: t('云电脑', 'Remote'),
      secondaryBadgeLabel: nodeName,
      headline: formatStorageBytes(totalBytes),
      subtitle: t(
        '远端磁盘可用 ${formatStorageBytes(ov.diskFreeBytes)} / ${formatStorageBytes(ov.diskTotalBytes)}',
        'Remote free ${formatStorageBytes(ov.diskFreeBytes)} / ${formatStorageBytes(ov.diskTotalBytes)}',
      ),
      segments: segments,
      loading: loading,
    );
  }
}

class _LocalStorageHeroCard extends StatelessWidget {
  const _LocalStorageHeroCard({required this.breakdown, required this.loading, required this.error});

  final LocalStorageBreakdown? breakdown;
  final bool loading;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final b = breakdown;

    if (b == null) {
      return _HeroCardShell(
        badgeLabel: t('本机', 'Local'),
        headline: '--',
        subtitle: loading
            ? t('正在统计本机应用存储占用…', 'Calculating local app storage usage…')
            : (error != null ? error! : t('暂无法读取本机应用数据', 'Local storage data unavailable')),
        segments: const [],
        loading: loading,
      );
    }

    final segments = <(String, int, Color)>[
      ('DB', b.dbBytes, scheme.primary),
      (t('附件', 'Files'), b.filesBytes, const Color(0xFF2D82B5)),
      (t('头像/背景', 'Media'), b.avatarsBytes + b.backgroundsBytes, const Color(0xFF7B5AC8)),
      (t('导出', 'Exports'), b.exportsBytes, mew.warning),
      (t('备份', 'Backups'), b.backupsBytes, mew.success),
    ];
    final totalBytes = segments.fold<int>(0, (sum, seg) => sum + seg.$2);
    return _HeroCardShell(
      badgeLabel: t('本机', 'Local'),
      headline: formatStorageBytes(totalBytes),
      subtitle: t('本机应用总占用（DB / 附件 / 头像/背景 / 导出 / 备份）', 'Local app footprint (DB, files, media, exports & backups)'),
      segments: segments,
      loading: loading,
    );
  }
}

class _HeroCardShell extends StatelessWidget {
  const _HeroCardShell({
    required this.badgeLabel,
    this.secondaryBadgeLabel,
    required this.headline,
    required this.subtitle,
    required this.segments,
    required this.loading,
  });

  final String badgeLabel;
  final String? secondaryBadgeLabel;
  final String headline;
  final String subtitle;
  final List<(String, int, Color)> segments;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final totalBytes = segments.fold<int>(0, (sum, seg) => sum + seg.$2);

    Widget buildDonut({required double size, required double centerRadius, required double ringRadius}) => SizedBox(
      width: size,
      height: size,
      child: PieChart(
        PieChartData(
          centerSpaceRadius: centerRadius,
          sectionsSpace: 2,
          sections: totalBytes <= 0
              ? [
                  PieChartSectionData(
                    value: 1,
                    radius: ringRadius - 2,
                    showTitle: false,
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ]
              : [
                  for (final seg in segments)
                    if (seg.$2 > 0)
                      PieChartSectionData(
                        value: seg.$2.toDouble(),
                        radius: ringRadius,
                        showTitle: false,
                        color: seg.$3,
                      ),
                ],
        ),
      ),
    );

    final hasSecondary = secondaryBadgeLabel != null && secondaryBadgeLabel!.trim().isNotEmpty;

    Widget buildSummaryHeader({required bool compact}) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              headline,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (compact ? theme.textTheme.titleLarge : theme.textTheme.headlineSmall)?.copyWith(
                fontWeight: FontWeight.w800,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            MewPillBadge(label: badgeLabel, color: scheme.primary, compact: true),
            if (hasSecondary)
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: compact ? 116 : 180),
                child: MewPillBadge(label: secondaryBadgeLabel!.trim(), color: scheme.onSurfaceVariant, compact: true),
              ),
            if (loading) const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
        ),
      ],
    );

    Widget buildLegendWrap() => Wrap(
      spacing: 10,
      runSpacing: 5,
      children: [
        for (final seg in segments)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: seg.$3, shape: BoxShape.circle),
              ),
              const SizedBox(width: 4),
              Text(
                '${seg.$1} ${formatStorageBytes(seg.$2)}',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
      ],
    );

    return MewCard(
      padding: const EdgeInsets.all(14),
      borderRadius: MewRadius.rLg,
      borderColor: mew.cardBorder,
      elevated: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isCompact = constraints.maxWidth < 460;
          if (isCompact) {
            final donutSize = constraints.maxWidth < 300 ? 70.0 : 80.0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    buildDonut(size: donutSize, centerRadius: donutSize * 0.28, ringRadius: 12.5),
                    const SizedBox(width: 14),
                    Expanded(child: buildSummaryHeader(compact: true)),
                  ],
                ),
                if (segments.isNotEmpty) ...[
                  const SizedBox(height: 11),
                  const Divider(height: 1),
                  const SizedBox(height: 9),
                  buildLegendWrap(),
                ],
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              buildDonut(size: 104, centerRadius: 31, ringRadius: 15.5),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    buildSummaryHeader(compact: false),
                    if (segments.isNotEmpty) ...[const SizedBox(height: 9), buildLegendWrap()],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _LocalBarChart extends StatelessWidget {
  const _LocalBarChart({required this.breakdown});

  final LocalStorageBreakdown breakdown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final items = <(String, int, Color)>[
      ('DB', breakdown.dbBytes, scheme.primary),
      (t('附件', 'Files'), breakdown.filesBytes, const Color(0xFF2D82B5)),
      (t('头像', 'Avatars'), breakdown.avatarsBytes + breakdown.backgroundsBytes, const Color(0xFF7B5AC8)),
      (t('导出', 'Exports'), breakdown.exportsBytes, mew.warning),
      (t('备份', 'Backups'), breakdown.backupsBytes, mew.success),
    ];
    final maxBytes = items.fold<int>(1024, (acc, e) => math.max(acc, e.$2));
    return BarChart(
      BarChartData(
        maxY: maxBytes * 1.18,
        alignment: BarChartAlignment.spaceAround,
        gridData: FlGridData(
          drawVerticalLine: false,
          horizontalInterval: math.max(1.0, maxBytes / 2),
          getDrawingHorizontalLine: (_) =>
              FlLine(color: scheme.outlineVariant.withValues(alpha: 0.45), strokeWidth: 0.8, dashArray: const [4, 4]),
        ),
        borderData: FlBorderData(show: false),
        barTouchData: BarTouchData(
          touchTooltipData: BarTouchTooltipData(
            getTooltipColor: (_) => scheme.onSurface,
            getTooltipItem: (group, groupIndex, rod, rodIndex) {
              final item = items[group.x];
              return BarTooltipItem(
                '${item.$1}\n${formatStorageBytes(item.$2)}',
                TextStyle(color: scheme.surface, fontSize: 11.5, fontWeight: FontWeight.w600),
              );
            },
          ),
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 26,
              getTitlesWidget: (value, meta) {
                final idx = value.toInt();
                if (idx < 0 || idx >= items.length) return const SizedBox.shrink();
                return SideTitleWidget(
                  meta: meta,
                  child: Text(
                    items[idx].$1,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(fontSize: 10.5, color: scheme.onSurfaceVariant),
                  ),
                );
              },
            ),
          ),
        ),
        barGroups: [
          for (var i = 0; i < items.length; i++)
            BarChartGroupData(
              x: i,
              barRods: [
                BarChartRodData(
                  toY: items[i].$2.toDouble(),
                  width: 22,
                  color: items[i].$3,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _WorkspaceStorageCard extends StatelessWidget {
  const _WorkspaceStorageCard({
    required this.workspace,
    required this.maxBytes,
    required this.busy,
    required this.onEdit,
    required this.onCleanCache,
    required this.onRemoveRecord,
    required this.onDeleteFiles,
    required this.onAdopt,
    required this.onPurgeOrphan,
  });

  final WorkWorkspaceStorageInfo workspace;
  final int maxBytes;
  final bool busy;
  final VoidCallback onEdit;
  final VoidCallback onCleanCache;
  final VoidCallback onRemoveRecord;
  final VoidCallback onDeleteFiles;
  final VoidCallback onAdopt;
  final VoidCallback onPurgeOrphan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final ratio = maxBytes > 0 ? (workspace.sizeBytes / maxBytes).clamp(0.0, 1.0) : 0.0;
    final isRegistered = workspace.registered;
    final isOrphanSession = !isRegistered && workspace.source == 'orphan_session';

    return MewCard(
      key: ValueKey('workspace-storage-card-${workspace.id}'),
      borderRadius: MewRadius.rLg,
      borderColor: isRegistered ? mew.cardBorder : mew.warning.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: IconBadge(
                  isRegistered ? Icons.folder_rounded : Icons.folder_off_outlined,
                  size: 34,
                  iconSize: 18,
                  color: isRegistered ? scheme.primary : mew.warning,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          workspace.name.isNotEmpty ? workspace.name : workspace.id,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        if (!isRegistered)
                          MewPillBadge(
                            label: isOrphanSession ? t('孤立会话', 'Orphan session') : t('未登记目录', 'Unregistered dir'),
                            color: mew.warning,
                            compact: true,
                          ),
                        if (workspace.isGitRepo) MewPillBadge(label: 'Git', color: mew.success, compact: true),
                      ],
                    ),
                    if (workspace.path.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        workspace.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontFamily: 'monospace',
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  formatStorageBytes(workspace.sizeBytes),
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: MewRadius.rPill,
            child: LinearProgressIndicator(value: ratio, minHeight: 6, color: isRegistered ? null : mew.warning),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MewPillBadge(
                label: t('${workspace.fileCount} 文件', '${workspace.fileCount} files'),
                color: scheme.onSurfaceVariant,
                compact: true,
              ),
              MewPillBadge(
                label: t('${workspace.sessionCount} 会话', '${workspace.sessionCount} sessions'),
                color: scheme.primary,
                compact: true,
              ),
              if (workspace.cacheBytes > 0 || workspace.cacheDirs.isNotEmpty)
                MewPillBadge(
                  label: t(
                    '缓存 ${formatStorageBytes(workspace.cacheBytes)} (${workspace.cacheDirs.length})',
                    'Cache ${formatStorageBytes(workspace.cacheBytes)} (${workspace.cacheDirs.length})',
                  ),
                  color: mew.warning,
                  compact: true,
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (isRegistered)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  key: ValueKey('ws-edit-${workspace.id}'),
                  style: _compactOutlinedButtonStyle(context),
                  onPressed: busy ? null : onEdit,
                  icon: const Icon(Icons.tune_rounded, size: 16),
                  label: Text(t('重命名 / 配置目录', 'Rename / Path')),
                ),
                FilledButton.tonalIcon(
                  key: ValueKey('ws-clean-cache-${workspace.id}'),
                  style: _compactTonalButtonStyle(context),
                  onPressed: busy ? null : onCleanCache,
                  icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                  label: Text(t('清理缓存', 'Clean cache')),
                ),
                OutlinedButton.icon(
                  key: ValueKey('ws-remove-record-${workspace.id}'),
                  style: _compactOutlinedButtonStyle(context),
                  onPressed: busy ? null : onRemoveRecord,
                  icon: const Icon(Icons.link_off_rounded, size: 16),
                  label: Text(t('移除记录', 'Remove record')),
                ),
                TextButton.icon(
                  key: ValueKey('ws-delete-files-${workspace.id}'),
                  style: _compactTextButtonStyle(context, foregroundColor: scheme.error),
                  onPressed: busy ? null : onDeleteFiles,
                  icon: const Icon(Icons.delete_forever_outlined, size: 16),
                  label: Text(t('删除项目及文件', 'Delete w/ files')),
                ),
              ],
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  key: ValueKey('ws-adopt-${workspace.id}'),
                  style: _compactTonalButtonStyle(context),
                  onPressed: busy ? null : onAdopt,
                  icon: const Icon(Icons.drive_folder_upload_rounded, size: 16),
                  label: Text(t('纳入项目列表', 'Adopt project')),
                ),
                TextButton.icon(
                  key: ValueKey('ws-purge-orphan-${workspace.id}'),
                  style: _compactTextButtonStyle(context, foregroundColor: scheme.error),
                  onPressed: busy ? null : onPurgeOrphan,
                  icon: const Icon(Icons.delete_forever_outlined, size: 16),
                  label: Text(t('删除目录与会话', 'Delete dir & sessions')),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ScratchFileTile extends StatelessWidget {
  const _ScratchFileTile({
    required this.file,
    required this.downloading,
    required this.onTap,
    required this.onDownload,
    required this.onDelete,
  });

  final WorkScratchFile file;
  final bool downloading;
  final VoidCallback onTap;
  final VoidCallback onDownload;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final icon = file.isDir ? Icons.folder_outlined : Icons.description_outlined;
    final modText = file.modifiedMs > 0 ? formatDateTime(DateTime.fromMillisecondsSinceEpoch(file.modifiedMs)) : '';

    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
      leading: Icon(icon, size: 20, color: file.isDir ? scheme.primary : scheme.onSurfaceVariant),
      title: Text(
        file.relPath.isNotEmpty ? file.relPath : file.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        [formatStorageBytes(file.sizeBytes), if (modText.isNotEmpty) modText].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!file.isDir)
            IconButton(
              key: ValueKey('scratch-download-${file.relPath}'),
              tooltip: t('下载文件', 'Download file'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              visualDensity: VisualDensity.compact,
              onPressed: downloading ? null : onDownload,
              icon: downloading
                  ? SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                    )
                  : Icon(Icons.download_rounded, size: 18, color: scheme.onSurfaceVariant),
            ),
          IconButton(
            tooltip: t('删除', 'Delete'),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.error),
            onPressed: onDelete,
          ),
        ],
      ),
      onTap: file.isDir ? null : onTap,
    );
  }
}

class _CacheCategoryDialog extends StatefulWidget {
  const _CacheCategoryDialog({required this.workspaceName, required this.categories, required this.detected});

  final String workspaceName;
  final List<String> categories;
  final Set<String> detected;

  @override
  State<_CacheCategoryDialog> createState() => _CacheCategoryDialogState();
}

class _CacheCategoryDialogState extends State<_CacheCategoryDialog> {
  late final Set<String> _selected = widget.detected.isNotEmpty
      ? Set<String>.from(widget.detected)
      : Set<String>.from(_kCacheCategoryPresets);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        t('清理缓存 · ${widget.workspaceName}', 'Clean cache · ${widget.workspaceName}'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t('勾选需要移除的构建/依赖缓存目录：', 'Select cache directories to remove:'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                for (final cat in widget.categories)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: _selected.contains(cat),
                    title: Text(cat, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
                    subtitle: widget.detected.contains(cat)
                        ? Text(t('已检测到', 'Detected'), style: const TextStyle(fontSize: 11))
                        : null,
                    onChanged: (v) {
                      setState(() {
                        if (v == true) {
                          _selected.add(cat);
                        } else {
                          _selected.remove(cat);
                        }
                      });
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('取消', 'Cancel'))),
        FilledButton(
          onPressed: _selected.isEmpty ? null : () => Navigator.of(context).pop(_selected.toList()),
          child: Text(t('立即清理', 'Clean now')),
        ),
      ],
    );
  }
}

class _DoubleConfirmDeleteDialog extends StatefulWidget {
  const _DoubleConfirmDeleteDialog({required this.workspaceName, required this.workspacePath, this.sessionCount = 0});

  final String workspaceName;
  final String workspacePath;
  final int sessionCount;

  @override
  State<_DoubleConfirmDeleteDialog> createState() => _DoubleConfirmDeleteDialogState();
}

class _DoubleConfirmDeleteDialogState extends State<_DoubleConfirmDeleteDialog> {
  bool _ack = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: scheme.error, size: 30),
      title: Text(t('二次确认：永久删除文件与会话', 'Confirm permanent deletion')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t(
                '目录 ${widget.workspacePath} 将被递归删除，且关联的 ${widget.sessionCount} 条会话记录将被彻底清空，均无法恢复。',
                'Directory ${widget.workspacePath} will be deleted recursively and ${widget.sessionCount} associated sessions will be permanently purged. Neither can be recovered.',
              ),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.4),
            ),
            const SizedBox(height: 10),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              value: _ack,
              onChanged: (v) => setState(() => _ack = v == true),
              title: Text(
                t(
                  '我确认永久删除「${widget.workspaceName}」的全部文件与会话',
                  'I understand all files and sessions in "${widget.workspaceName}" will be lost',
                ),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t('取消', 'Cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
          onPressed: _ack ? () => Navigator.of(context).pop(true) : null,
          child: Text(t('永久删除', 'Delete forever')),
        ),
      ],
    );
  }
}

class _ScratchPreviewDialog extends StatefulWidget {
  const _ScratchPreviewDialog({required this.file, required this.content, this.onDownload, this.onShare});

  final WorkScratchFile file;
  final WorkFileContent content;
  final Future<void> Function()? onDownload;
  final Future<void> Function()? onShare;

  @override
  State<_ScratchPreviewDialog> createState() => _ScratchPreviewDialogState();
}

class _ScratchPreviewDialogState extends State<_ScratchPreviewDialog> {
  bool _downloading = false;
  bool _sharing = false;

  Future<void> _run({required bool share}) async {
    final cb = share ? widget.onShare : widget.onDownload;
    if (cb == null || _downloading || _sharing) return;
    setState(() {
      if (share) {
        _sharing = true;
      } else {
        _downloading = true;
      }
    });
    try {
      await cb();
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _sharing = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final file = widget.file;
    final content = widget.content;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      shape: const RoundedRectangleBorder(borderRadius: MewRadius.rLg),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 720, maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      file.relPath.isNotEmpty ? file.relPath : file.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (widget.onDownload != null)
                    IconButton(
                      key: const ValueKey('scratch-preview-download'),
                      tooltip: t('下载文件', 'Download'),
                      visualDensity: VisualDensity.compact,
                      onPressed: (_downloading || _sharing) ? null : () => unawaited(_run(share: false)),
                      icon: _downloading
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                            )
                          : const Icon(Icons.download_rounded, size: 18),
                    ),
                  if (widget.onShare != null)
                    IconButton(
                      key: const ValueKey('scratch-preview-share'),
                      tooltip: t('分享文件', 'Share'),
                      visualDensity: VisualDensity.compact,
                      onPressed: (_downloading || _sharing) ? null : () => unawaited(_run(share: true)),
                      icon: _sharing
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                            )
                          : const Icon(Icons.ios_share_rounded, size: 18),
                    ),
                  if (!content.isBinary && content.content.isNotEmpty)
                    IconButton(
                      tooltip: t('复制内容', 'Copy'),
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      onPressed: () => unawaited(copyText(context, content.content)),
                    ),
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: content.isBinary
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.all(24),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.all(20),
                          constraints: const BoxConstraints(maxWidth: 360),
                          decoration: BoxDecoration(
                            color: mew.cardSurface,
                            borderRadius: MewRadius.rLg,
                            border: Border.all(color: mew.cardBorder, width: 0.9),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.insert_drive_file_outlined, size: 30, color: scheme.primary),
                              const SizedBox(height: 10),
                              Text(
                                file.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              const SizedBox(height: 6),
                              MewPillBadge(
                                label: formatStorageBytes(content.size > 0 ? content.size : file.sizeBytes),
                                color: scheme.onSurfaceVariant,
                                compact: true,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                t(
                                  '二进制文件无法以文本方式预览，可直接下载或分享。',
                                  'Binary files cannot be previewed as text. Download or share it to open locally.',
                                ),
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.45,
                                ),
                              ),
                              if (widget.onDownload != null || widget.onShare != null) ...[
                                const SizedBox(height: 16),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 8,
                                  alignment: WrapAlignment.center,
                                  children: [
                                    if (widget.onDownload != null)
                                      FilledButton.icon(
                                        onPressed: (_downloading || _sharing)
                                            ? null
                                            : () => unawaited(_run(share: false)),
                                        icon: const Icon(Icons.download_rounded, size: 17),
                                        label: Text(t('下载到本机', 'Download')),
                                      ),
                                    if (widget.onShare != null)
                                      OutlinedButton.icon(
                                        onPressed: (_downloading || _sharing)
                                            ? null
                                            : () => unawaited(_run(share: true)),
                                        icon: const Icon(Icons.ios_share_rounded, size: 17),
                                        label: Text(t('分享文件', 'Share')),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(color: mew.codeSurface, borderRadius: MewRadius.rSm),
                        child: SelectableText(
                          content.content.isEmpty ? t('（空文件）', '(empty file)') : content.content,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontFamilyFallback: const ['Menlo', 'Courier'],
                            fontSize: 12,
                            height: 1.45,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ),
            ),
            if (content.truncated)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                color: mew.warning.withValues(alpha: 0.14),
                child: Text(
                  t('文件过大，仅显示部分内容', 'Content truncated for preview'),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurface),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StorageSegmentedTabs extends StatelessWidget {
  const _StorageSegmentedTabs({super.key, required this.controller, required this.tabs});

  final TabController controller;
  final List<(IconData, String)> tabs;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final listenable = controller.animation ?? controller;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 380;
        return Container(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: MewRadius.rPill,
            border: Border.all(color: mew.subtleBorder, width: 0.9),
          ),
          child: ClipRRect(
            borderRadius: MewRadius.rPill,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: AnimatedBuilder(
                animation: listenable,
                builder: (context, _) {
                  final rawValue = controller.animation?.value ?? controller.index.toDouble();
                  final activeIndex = rawValue.round().clamp(0, tabs.length - 1);
                  return Row(
                    children: [
                      for (var i = 0; i < tabs.length; i++)
                        Expanded(
                          child: Material(
                            color: Colors.transparent,
                            child: InkWell(
                              borderRadius: MewRadius.rPill,
                              onTap: () => controller.animateTo(i),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 220),
                                curve: Curves.easeOutCubic,
                                padding: EdgeInsets.symmetric(
                                  horizontal: compact ? 4 : 8,
                                  vertical: compact ? 7.5 : 8.5,
                                ),
                                decoration: BoxDecoration(
                                  color: i == activeIndex ? mew.elevatedSurface : Colors.transparent,
                                  borderRadius: MewRadius.rPill,
                                  border: Border.all(
                                    color: i == activeIndex
                                        ? (dark ? mew.cardBorder : mew.subtleBorder)
                                        : Colors.transparent,
                                    width: 0.8,
                                  ),
                                  boxShadow: i == activeIndex ? MewShadows.soft(context) : null,
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      tabs[i].$1,
                                      size: compact ? 13.5 : 15.5,
                                      color: i == activeIndex ? scheme.primary : scheme.onSurfaceVariant,
                                    ),
                                    SizedBox(width: compact ? 3 : 5),
                                    Flexible(
                                      child: Text(
                                        tabs[i].$2,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: compact ? 11.4 : 12.4,
                                          fontWeight: i == activeIndex ? FontWeight.w700 : FontWeight.w500,
                                          color: i == activeIndex ? scheme.primary : scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

class _RemoteStorageUpgradeCard extends StatelessWidget {
  const _RemoteStorageUpgradeCard({
    required this.endpointHint,
    required this.upgrading,
    required this.onUpgrade,
    required this.onOpenNodeDetail,
    required this.onRetry,
  });

  final String endpointHint;
  final bool upgrading;
  final VoidCallback onUpgrade;
  final VoidCallback onOpenNodeDetail;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return MewCard(
      key: const ValueKey('storage-remote-upgrade-card'),
      borderRadius: MewRadius.rLg,
      borderColor: mew.warning.withValues(alpha: 0.45),
      elevated: true,
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(Icons.system_update_alt_rounded, size: 40, iconSize: 21, color: mew.warning),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('需要升级远端服务器', 'Server upgrade required'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      t('缺少 $endpointHint 接口', 'Missing $endpointHint endpoint'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        color: mew.warning,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            t(
              '当前连接的云电脑运行较旧版本的 mewhubd，暂不支持工作区存储分析与无项目缓存接口（v2.2+）。请立即更新服务器拓展包后再重试。',
              'The connected cloud computer is running an older mewhubd version that lacks storage and scratch APIs (v2.2+). Upgrade the server WorkPack and retry.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('storage-upgrade-node-btn'),
                onPressed: upgrading ? null : onUpgrade,
                icon: upgrading
                    ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.upgrade_rounded, size: 17),
                label: Text(t('立即更新服务器', 'Upgrade server now')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('storage-open-node-detail-btn'),
                style: _compactTonalButtonStyle(context),
                onPressed: onOpenNodeDetail,
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: Text(t('版本管理', 'Version & updates')),
              ),
              OutlinedButton.icon(
                style: _compactOutlinedButtonStyle(context),
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(t('重试', 'Retry')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
