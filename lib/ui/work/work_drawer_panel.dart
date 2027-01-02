import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../chat/compact_popover.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/motion.dart';
import 'work_node_detail_page.dart';
import 'work_node_switcher_popover.dart';
import 'work_project_sheets.dart';

enum _WorkSessionMenuAction { markRead, pin, rename, branch, archive, delete }

enum _WorkWorkspaceMenuAction { markProjectRead, pin, newTask, rename, edit, adopt, gitWorkflow, storage, remove }

enum _WorkScratchMenuAction { markAllRead, storage, clearScratch }

SettingsStore? _maybeWatchSettingsStore(BuildContext context) {
  try {
    return Provider.of<SettingsStore>(context, listen: true);
  } on ProviderNotFoundException {
    return null;
  }
}

class _FolderGroup {
  const _FolderGroup({
    required this.id,
    required this.label,
    required this.path,
    required this.sessions,
    this.workspace,
    this.isOrphan = false,
  });

  final String id;
  final String label;
  final String path;
  final WorkWorkspaceInfo? workspace;
  final bool isOrphan;
  final List<WorkSession> sessions;

  bool get isGitRepo => workspace?.isGitRepo ?? false;
  String get gitBranch => workspace?.gitBranch ?? '';

  DateTime? get latestUpdate => sessions.isEmpty ? null : sessions.first.updatedAt;
}

/// Work Mode sidebar content rendered inside [ChatDrawer] when the user toggles
/// the dual-mode pill to Work (`⚡ 工作`).
///
/// Renders a Codex-style two-section layout scoped strictly to the single
/// active cloud computer: collapsible pinned-first project folders on top, and
/// a flat paginated list of no-project conversations directly below.
class WorkDrawerPanel extends StatefulWidget {
  const WorkDrawerPanel({super.key, this.embedded = false, required this.onClose});

  final bool embedded;
  final VoidCallback onClose;

  static const int kMobileScratchLimit = 15;
  static const int kDesktopScratchLimit = 30;

  static final Map<String, bool> _persistedExpandedOverrides = {};
  static final Set<String> _persistedShowAllFolders = {};
  static final Map<String, int> _persistedScratchVisibleCounts = {};

  @visibleForTesting
  static void resetPersistedStateForTest() {
    _persistedExpandedOverrides.clear();
    _persistedShowAllFolders.clear();
    _persistedScratchVisibleCounts.clear();
  }

  @override
  State<WorkDrawerPanel> createState() => _WorkDrawerPanelState();
}

class _WorkDrawerPanelState extends State<WorkDrawerPanel> {
  final _searchCtrl = TextEditingController();

  String? _menuOpenId;
  String? _workspaceMenuOpenId;
  bool _scratchMenuOpen = false;
  bool _refreshing = false;
  String? _lastRefreshedNodeId;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(
      Future<void>.microtask(() async {
        if (!mounted) return;
        final work = context.read<WorkAppState>();
        _lastRefreshedNodeId = work.activeNodeId ?? '';
        await _refreshAll(work, silent: true);
      }),
    );
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _stateKey(String nodeId, String folderId) => '$nodeId::$folderId';

  bool _isFolderExpanded(String nodeId, String folderId, bool defaultExpanded) =>
      WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folderId)] ?? defaultExpanded;

  void _toggleFolderExpanded(
    String nodeId,
    String folderId,
    bool currentExpanded, {
    required bool isSingleAccordion,
    required List<_FolderGroup> folders,
  }) {
    unawaited(HapticFeedback.selectionClick());
    final nextExpanded = !currentExpanded;
    final prefix = '$nodeId::';
    setState(() {
      if (nextExpanded && isSingleAccordion) {
        for (final key in WorkDrawerPanel._persistedExpandedOverrides.keys.toList()) {
          if (key.startsWith(prefix)) {
            WorkDrawerPanel._persistedExpandedOverrides[key] = false;
          }
        }
        for (final folder in folders) {
          WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folder.id)] = false;
        }
      }
      WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folderId)] = nextExpanded;
    });
  }

  void _toggleAllFolders(
    String nodeId,
    List<_FolderGroup> folders,
    bool allExpanded, {
    required bool isSingleAccordion,
  }) {
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      final target = !allExpanded;
      if (isSingleAccordion && target) {
        for (final folder in folders) {
          WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folder.id)] = false;
        }
        if (folders.isNotEmpty) {
          WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folders.first.id)] = true;
        }
        return;
      }
      for (final folder in folders) {
        WorkDrawerPanel._persistedExpandedOverrides[_stateKey(nodeId, folder.id)] = target;
      }
    });
  }

  Future<void> _refreshAll(WorkAppState work, {bool silent = false}) async {
    if (_refreshing) return;
    if (!silent && mounted) setState(() => _refreshing = true);
    try {
      await Future.wait([work.refreshAllConnectedSessions(), work.refreshActiveWorkspaces()]);
    } catch (_) {
    } finally {
      if (!silent && mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _createSession(WorkAppState work, {String? workspacePath}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final activeNode = work.activeNode;
    if (activeNode == null) {
      widget.onClose();
      unawaited(Navigator.of(context).pushNamed('/work/pair'));
      return;
    }
    final filter = workspacePath ?? work.selectedWorkspaceFilter;
    final effectiveWorkspace = (filter != null && filter.trim().isNotEmpty) ? filter.trim() : null;
    try {
      await work.createOrReuseEmptySession(nodeId: activeNode.id, workspacePath: effectiveWorkspace);
      work.setMode(AppWorkspaceMode.work);
      if (!widget.embedded) widget.onClose();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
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

  String _workspaceLabelFor(WorkSession session, List<WorkWorkspaceInfo> workspaces) {
    if (session.isNoProject) return t('无项目', 'No project');
    if (session.workspaceName.trim().isNotEmpty) return session.workspaceName.trim();
    final targetKey = _normWsKey(session.workspacePath);
    for (final ws in workspaces) {
      if ((ws.id.isNotEmpty && _normWsKey(ws.id) == targetKey) ||
          (ws.path.isNotEmpty && _normWsKey(ws.path) == targetKey)) {
        if (ws.name.trim().isNotEmpty) return ws.name.trim();
      }
    }
    return _labelFromPath(session.workspacePath);
  }

  int _compareSessions(WorkSession a, WorkSession b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
    return b.updatedAt.compareTo(a.updatedAt);
  }

  ({List<_FolderGroup> projects, List<WorkSession> scratchSessions}) _buildFolderGroups(
    String nodeId,
    WorkAppState work,
    List<WorkWorkspaceInfo> workspaces,
    List<WorkSession> nodeSessions,
  ) {
    final groups = <_FolderGroup>[];
    final assignedIds = <String>{};
    final scratch = <WorkSession>[];

    for (final session in nodeSessions) {
      if (session.isNoProject) {
        scratch.add(session);
        assignedIds.add(session.id);
      }
    }

    for (final ws in workspaces) {
      final folderId = ws.id.isNotEmpty ? ws.id : ws.path;
      final wsIdKey = _normWsKey(ws.id);
      final wsPathKey = _normWsKey(ws.path);
      final matched = <WorkSession>[];
      for (final session in nodeSessions) {
        if (session.isNoProject || assignedIds.contains(session.id)) continue;
        final sessionKey = _normWsKey(session.workspacePath);
        final matchesId = wsIdKey.isNotEmpty && sessionKey == wsIdKey;
        final matchesPath = wsPathKey.isNotEmpty && sessionKey == wsPathKey;
        if (matchesId || matchesPath) {
          matched.add(session);
          assignedIds.add(session.id);
        }
      }
      matched.sort(_compareSessions);
      final label = ws.name.trim().isNotEmpty ? ws.name.trim() : _labelFromPath(ws.path);
      groups.add(
        _FolderGroup(
          id: folderId,
          label: label.isEmpty ? folderId : label,
          path: ws.path.isNotEmpty ? ws.path : folderId,
          workspace: ws,
          sessions: matched,
        ),
      );
    }

    // Auto-group orphan session paths not matching any registered workspace.
    final orphanBuckets = <String, List<WorkSession>>{};
    for (final session in nodeSessions) {
      if (session.isNoProject || assignedIds.contains(session.id)) continue;
      final normKey = _normWsKey(session.workspacePath);
      final bucketKey = normKey.isEmpty ? session.workspacePath.trim() : normKey;
      if (bucketKey.isEmpty || bucketKey == '_none' || bucketKey == '.') {
        scratch.add(session);
        assignedIds.add(session.id);
        continue;
      }
      orphanBuckets.putIfAbsent(bucketKey, () => []).add(session);
      assignedIds.add(session.id);
    }
    final orphanGroups = <_FolderGroup>[];
    for (final entry in orphanBuckets.entries) {
      final bucket = entry.value..sort(_compareSessions);
      final label = _workspaceLabelFor(bucket.first, workspaces);
      orphanGroups.add(
        _FolderGroup(
          id: entry.key,
          label: label.isEmpty ? entry.key : label,
          path: entry.key,
          isOrphan: true,
          sessions: bucket,
        ),
      );
    }
    orphanGroups.sort((a, b) {
      final aDate = a.latestUpdate ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bDate = b.latestUpdate ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bDate.compareTo(aDate);
    });
    groups.addAll(orphanGroups);

    // Sort pinned projects first while preserving relative order within each bucket.
    final indexed = [
      for (var i = 0; i < groups.length; i++)
        (
          index: i,
          group: groups[i],
          pinned: nodeId.isNotEmpty && work.isWorkspacePinned(nodeId, groups[i].id, workspace: groups[i].workspace),
        ),
    ];
    indexed.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return a.index.compareTo(b.index);
    });

    scratch.sort(_compareSessions);
    return (projects: [for (final item in indexed) item.group], scratchSessions: scratch);
  }

  bool _isSessionUnread(WorkAppState work, WorkSession session) => work.isSessionUnread(session);

  Future<void> _folderMenu(BuildContext anchorContext, WorkAppState work, _FolderGroup folder) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(anchorContext);
    final ws = folder.workspace;
    final activeNodeId = work.activeNodeId ?? '';
    final isPinned = activeNodeId.isNotEmpty && work.isWorkspacePinned(activeNodeId, folder.id, workspace: ws);
    final unreadSessions = folder.sessions.where((s) => _isSessionUnread(work, s)).toList();
    final markProjectReadAction = CompactPopoverAction(
      key: const ValueKey('work-ws-action-mark-read'),
      value: _WorkWorkspaceMenuAction.markProjectRead,
      icon: Icons.done_all_rounded,
      label: t('此项目内已读', 'Mark project as read'),
    );
    final pinAction = CompactPopoverAction(
      key: const ValueKey('work-ws-action-pin'),
      value: _WorkWorkspaceMenuAction.pin,
      icon: isPinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
      label: isPinned ? t('取消置顶', 'Unpin') : t('置顶项目', 'Pin project'),
    );
    setState(() => _workspaceMenuOpenId = folder.id);
    _WorkWorkspaceMenuAction? action;
    try {
      final actions = ws != null
          ? [
              pinAction,
              markProjectReadAction,
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-new'),
                value: _WorkWorkspaceMenuAction.newTask,
                icon: Icons.add_task_rounded,
                label: t('在此项目新建任务', 'New task here'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-rename'),
                value: _WorkWorkspaceMenuAction.rename,
                icon: Icons.drive_file_rename_outline_rounded,
                label: t('重命名项目', 'Rename project'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-edit'),
                value: _WorkWorkspaceMenuAction.edit,
                icon: Icons.tune_rounded,
                label: t('配置项目目录与设置', 'Configure path & settings'),
              ),
              if (ws.isGitRepo)
                CompactPopoverAction(
                  key: const ValueKey('work-ws-action-git'),
                  value: _WorkWorkspaceMenuAction.gitWorkflow,
                  icon: Icons.commit_rounded,
                  label: t('Git 工作流 / 提交 PR', 'Git Workflow / PR'),
                ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-storage'),
                value: _WorkWorkspaceMenuAction.storage,
                icon: Icons.storage_rounded,
                label: t('存储与缓存', 'Storage & cache'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-remove'),
                value: _WorkWorkspaceMenuAction.remove,
                icon: Icons.delete_outline_rounded,
                label: t('删除项目', 'Delete project'),
                destructive: true,
                dividerBefore: true,
              ),
            ]
          : [
              pinAction,
              markProjectReadAction,
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-new'),
                value: _WorkWorkspaceMenuAction.newTask,
                icon: Icons.add_task_rounded,
                label: t('在此目录新建任务', 'New task here'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-adopt'),
                value: _WorkWorkspaceMenuAction.adopt,
                icon: Icons.drive_folder_upload_rounded,
                label: t('重命名并配置为项目', 'Rename & configure as project'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-storage'),
                value: _WorkWorkspaceMenuAction.storage,
                icon: Icons.storage_rounded,
                label: t('存储与缓存', 'Storage & cache'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-remove'),
                value: _WorkWorkspaceMenuAction.remove,
                icon: Icons.delete_outline_rounded,
                label: t('删除项目', 'Delete project'),
                destructive: true,
                dividerBefore: true,
              ),
            ];
      action = await showAnchoredPopoverMenu<_WorkWorkspaceMenuAction>(
        context,
        anchorRect: anchorRect,
        anchorContext: anchorContext,
        menuKey: const ValueKey('work-workspace-popover'),
        actions: actions,
      );
    } finally {
      if (mounted && _workspaceMenuOpenId == folder.id) {
        setState(() => _workspaceMenuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkWorkspaceMenuAction.markProjectRead:
        for (final s in folder.sessions) {
          final c = work.controllerForSession(s.id);
          final live = c?.session ?? s;
          final seq = math.max(live.lastCompletedSeq, live.lastAckedSeq);
          await work.markSessionRead(s.id, seq: seq > 0 ? seq : null, force: true);
        }
        if (mounted) {
          toast(
            context,
            unreadSessions.isNotEmpty
                ? t('已将本项目内 ${unreadSessions.length} 条对话标为已读', 'Marked ${unreadSessions.length} conversations as read')
                : t('本项目内对话已全部标为已读', 'All project conversations marked as read'),
          );
        }
      case _WorkWorkspaceMenuAction.pin:
        await work.togglePinWorkspace(folder.id, nodeId: activeNodeId.isEmpty ? null : activeNodeId);
      case _WorkWorkspaceMenuAction.newTask:
        await _createSession(work, workspacePath: folder.id);
      case _WorkWorkspaceMenuAction.rename:
        if (ws != null) {
          await showRenameProjectDialog(context, work, ws);
        }
      case _WorkWorkspaceMenuAction.edit:
        if (ws != null) {
          await showEditProjectSheet(context, work, ws);
        }
      case _WorkWorkspaceMenuAction.adopt:
        await showAdoptOrphanProjectSheet(
          context,
          work,
          workspaceKey: folder.id,
          initialName: folder.label,
          initialPath: _looksLikeDirectoryPath(folder.path) ? folder.path : null,
        );
      case _WorkWorkspaceMenuAction.gitWorkflow:
        if (ws != null) {
          await showGitWorkflowSheet(context, work, ws.id);
        }
      case _WorkWorkspaceMenuAction.storage:
        if (!widget.embedded) widget.onClose();
        unawaited(
          Navigator.of(context).pushNamed(
            '/settings/storage',
            arguments: DataManagementRouteArgs(scope: StorageScope.remote, initialTab: 0, nodeId: work.activeNodeId),
          ),
        );
      case _WorkWorkspaceMenuAction.remove:
        await _confirmDeleteFolder(work, folder);
    }
  }

  Future<void> _scratchMenu(
    BuildContext anchorContext,
    WorkAppState work,
    String activeNodeId,
    List<WorkSession> allScratch,
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(anchorContext);
    final unreadScratch = allScratch.where((s) => _isSessionUnread(work, s)).toList();
    setState(() => _scratchMenuOpen = true);
    _WorkScratchMenuAction? action;
    try {
      action = await showAnchoredPopoverMenu<_WorkScratchMenuAction>(
        context,
        anchorRect: anchorRect,
        anchorContext: anchorContext,
        alignRight: true,
        menuKey: const ValueKey('work-scratch-popover'),
        actions: [
          if (allScratch.isNotEmpty)
            CompactPopoverAction(
              key: const ValueKey('work-scratch-action-mark-read'),
              value: _WorkScratchMenuAction.markAllRead,
              icon: Icons.done_all_rounded,
              label: t('全部对话标为已读', 'Mark all as read'),
            ),
          CompactPopoverAction(
            key: const ValueKey('work-scratch-action-storage'),
            value: _WorkScratchMenuAction.storage,
            icon: Icons.storage_rounded,
            label: t('存储与缓存', 'Storage & cache'),
            dividerBefore: allScratch.isNotEmpty,
          ),
          if (allScratch.isNotEmpty)
            CompactPopoverAction(
              key: const ValueKey('work-scratch-action-clear'),
              value: _WorkScratchMenuAction.clearScratch,
              icon: Icons.delete_sweep_outlined,
              label: t('清空全部无项目任务', 'Clear all scratch tasks'),
              destructive: true,
              dividerBefore: true,
            ),
        ],
      );
    } finally {
      if (mounted && _scratchMenuOpen) {
        setState(() => _scratchMenuOpen = false);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkScratchMenuAction.markAllRead:
        for (final s in allScratch) {
          final c = work.controllerForSession(s.id);
          final live = c?.session ?? s;
          final seq = math.max(live.lastCompletedSeq, live.lastAckedSeq);
          await work.markSessionRead(s.id, seq: seq > 0 ? seq : null, force: true);
        }
        if (mounted) {
          toast(
            context,
            unreadScratch.isNotEmpty
                ? t('已将 ${unreadScratch.length} 条对话标为已读', 'Marked ${unreadScratch.length} conversations as read')
                : t('全部对话已标为已读', 'All conversations marked as read'),
          );
        }
      case _WorkScratchMenuAction.storage:
        if (!widget.embedded) widget.onClose();
        unawaited(
          Navigator.of(context).pushNamed(
            '/settings/storage',
            arguments: DataManagementRouteArgs(scope: StorageScope.remote, initialTab: 1, nodeId: work.activeNodeId),
          ),
        );
      case _WorkScratchMenuAction.clearScratch:
        await _confirmClearScratch(work, activeNodeId, allScratch);
    }
  }

  bool _looksLikeDirectoryPath(String rawPath) {
    final trimmed = rawPath.trim();
    return trimmed.startsWith('/') || trimmed.startsWith('~/') || trimmed.contains('/');
  }

  Future<void> _confirmDeleteFolder(WorkAppState work, _FolderGroup folder) async {
    final ws = folder.workspace;
    final showDeleteFiles = ws != null || _looksLikeDirectoryPath(folder.path);
    final sessionCount = folder.sessions.length;
    var deleteFiles = showDeleteFiles;
    var deleteSessions = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final theme = Theme.of(ctx);
          final scheme = theme.colorScheme;
          final mew = MewThemeColors.of(ctx);
          return AlertDialog(
            backgroundColor: mew.elevatedSurface,
            shape: const RoundedRectangleBorder(borderRadius: MewRadius.rLg),
            icon: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(color: scheme.errorContainer.withValues(alpha: 0.72), shape: BoxShape.circle),
              child: Icon(Icons.delete_outline_rounded, color: scheme.error, size: 22),
            ),
            title: Text(t('删除项目「${folder.label}」', 'Delete "${folder.label}"')),
            content: SingleChildScrollView(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 340),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t(
                        '请选择需要同时清理的内容，取消勾选的项目将予以保留。',
                        'Choose what to remove along with this project. Unchecked items are preserved.',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                    ),
                    const SizedBox(height: 10),
                    Material(
                      color: mew.cardSurface,
                      shape: RoundedRectangleBorder(
                        borderRadius: MewRadius.rMd,
                        side: BorderSide(color: mew.cardBorder, width: 0.85),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (showDeleteFiles) ...[
                            CheckboxListTile(
                              key: const ValueKey('work-ws-remove-delete-files'),
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                              controlAffinity: ListTileControlAffinity.leading,
                              value: deleteFiles,
                              onChanged: (v) => setDialogState(() => deleteFiles = v ?? false),
                              title: Text(
                                t('同时删除服务器上的工作目录及文件', 'Also delete workspace directory and files on server'),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: deleteFiles ? scheme.error : scheme.onSurface,
                                  fontWeight: deleteFiles ? FontWeight.w700 : FontWeight.w500,
                                ),
                              ),
                              subtitle: folder.path.trim().isNotEmpty
                                  ? Text(
                                      folder.path,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        fontFamily: 'monospace',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    )
                                  : null,
                            ),
                            Divider(height: 1, color: mew.cardBorder.withValues(alpha: 0.7)),
                          ],
                          CheckboxListTile(
                            key: const ValueKey('work-ws-remove-delete-sessions'),
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                            controlAffinity: ListTileControlAffinity.leading,
                            value: deleteSessions,
                            onChanged: (v) => setDialogState(() => deleteSessions = v ?? false),
                            title: Text(
                              t(
                                '同时删除该项目下的全部聊天与任务记录 ($sessionCount 条)',
                                'Also delete all chats & tasks in this project ($sessionCount)',
                              ),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: deleteSessions ? scheme.error : scheme.onSurface,
                                fontWeight: deleteSessions ? FontWeight.w700 : FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(dialogCtx).pop(false), child: Text(t('取消', 'Cancel'))),
              FilledButton(
                key: const ValueKey('work-ws-remove-confirm'),
                style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
                onPressed: () => Navigator.of(dialogCtx).pop(true),
                child: Text(t('删除项目', 'Delete project')),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (ws != null) {
        await work.deleteProjectWorkspace(ws.id, deleteFiles: deleteFiles, deleteSessions: deleteSessions);
      } else {
        await work.deleteOrphanProject(
          folder.id,
          folder.sessions.map((s) => s.id).toList(),
          deleteFiles: showDeleteFiles ? deleteFiles : false,
          deleteSessions: deleteSessions,
        );
      }
      if (mounted) {
        toast(
          context,
          (showDeleteFiles && deleteFiles) || deleteSessions
              ? t('已删除项目及所选内容', 'Project and selected data deleted')
              : t('已从列表移除项目', 'Project removed'),
        );
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _confirmClearScratch(WorkAppState work, String activeNodeId, List<WorkSession> scratchSessions) async {
    final activeNode = work.activeNode;
    if (activeNode == null || scratchSessions.isEmpty) return;
    final ids = scratchSessions.map((s) => s.id).toList();
    final ok = await confirm(
      context,
      t('清空全部无项目任务？', 'Clear all scratch tasks?'),
      message: t(
        '将永久删除 ${ids.length} 条无项目任务记录，此操作不可恢复。',
        'Permanently deletes ${ids.length} scratch task records. This cannot be undone.',
      ),
      ok: t('清空全部', 'Clear all'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await work.bulkDeleteSessions(activeNode.id, ids, hardDelete: true);
      WorkDrawerPanel._persistedScratchVisibleCounts.remove(activeNodeId);
      await work.refreshAllConnectedSessions();
      if (mounted) {
        toast(context, t('已清空全部无项目任务', 'All scratch tasks cleared'));
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _showArchivedWorkSheet(BuildContext context, WorkAppState work, String nodeId) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final mew = MewThemeColors.of(context);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: mew.elevatedSurface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(MewRadius.sheet))),
      builder: (_) => _ArchivedWorkSessionsSheet(
        work: work,
        nodeId: nodeId,
        workspaceLabelFor: (s) => _workspaceLabelFor(s, work.activeWorkspaces),
      ),
    );
  }

  Future<void> _sessionMenu(
    BuildContext anchorContext,
    WorkAppState work,
    WorkSession session, {
    bool alignRight = false,
  }) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(anchorContext);
    final controller = work.controllerForSession(session.id);
    setState(() => _menuOpenId = session.id);
    _WorkSessionMenuAction? action;
    try {
      action = await showAnchoredPopoverMenu<_WorkSessionMenuAction>(
        context,
        anchorRect: anchorRect,
        anchorContext: anchorContext,
        alignRight: alignRight,
        menuKey: const ValueKey('work-session-popover'),
        actions: [
          CompactPopoverAction(
            key: const ValueKey('work-action-pin'),
            value: _WorkSessionMenuAction.pin,
            icon: session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
            label: session.pinned ? MewL10n.unpinAction : MewL10n.pinAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-mark-read'),
            value: _WorkSessionMenuAction.markRead,
            icon: Icons.mark_chat_read_outlined,
            label: t('标为已读', 'Mark as read'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-rename'),
            value: _WorkSessionMenuAction.rename,
            icon: Icons.drive_file_rename_outline_rounded,
            label: MewL10n.renameAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-branch'),
            value: _WorkSessionMenuAction.branch,
            icon: Icons.call_split_rounded,
            label: t('创建新分支', 'Create branch'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-archive'),
            value: _WorkSessionMenuAction.archive,
            icon: Icons.archive_outlined,
            label: t('归档', 'Archive'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-delete'),
            value: _WorkSessionMenuAction.delete,
            icon: Icons.delete_outline_rounded,
            label: MewL10n.deleteAction,
            destructive: true,
            dividerBefore: true,
          ),
        ],
      );
    } finally {
      if (mounted && _menuOpenId == session.id) {
        setState(() => _menuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkSessionMenuAction.markRead:
        final live = (work.controllerForSession(session.id) ?? controller)?.session ?? session;
        final seq = math.max(live.lastCompletedSeq, live.lastAckedSeq);
        await work.markSessionRead(session.id, seq: seq > 0 ? seq : null, force: true);
        if (mounted) {
          toast(context, t('已标为已读', 'Marked as read'));
        }
      case _WorkSessionMenuAction.pin:
        await work.togglePinSession(session.id);
      case _WorkSessionMenuAction.rename:
        final next = await promptText(context, t('重命名工作任务', 'Rename work task'), initial: session.title);
        final trimmed = next?.trim() ?? '';
        if (trimmed.isNotEmpty && mounted) {
          try {
            final ctrl = await work.openSession(session.id);
            await ctrl.rename(trimmed);
          } catch (e) {
            if (mounted) toast(context, '$e', error: true);
          }
        }
      case _WorkSessionMenuAction.branch:
        await _promptBranchSession(work, session);
      case _WorkSessionMenuAction.archive:
        try {
          await work.archiveSession(session.id);
          if (mounted) {
            toast(context, t('已归档，可在「数据管理」中查看或彻底清理', 'Archived. Manage or purge it in Data Management.'));
          }
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case _WorkSessionMenuAction.delete:
        if (await confirm(
          context,
          t('永久删除这个工作任务？此操作不可恢复。', 'Permanently delete this work task? This cannot be undone.'),
          destructive: true,
        )) {
          try {
            await work.hardDeleteSession(session.id);
          } catch (e) {
            if (mounted) toast(context, '$e', error: true);
          }
        }
    }
  }

  Future<void> _promptBranchSession(WorkAppState work, WorkSession session) async {
    final result = await showDialog<({String title, bool createGitWorktree})>(
      context: context,
      builder: (_) => _BranchSessionDialog(isNoProject: session.isNoProject),
    );
    if (result == null || !mounted) return;
    try {
      await work.forkSession(
        session.id,
        title: result.title.isEmpty ? null : result.title,
        createGitWorktree: result.createGitWorktree,
      );
      work.setMode(AppWorkspaceMode.work);
      if (mounted) {
        toast(
          context,
          result.createGitWorktree
              ? t('已创建独立 Worktree 分支并打开', 'Branched task opened in new worktree')
              : t('已创建新分支并打开任务', 'Branched task opened'),
        );
        if (!widget.embedded) widget.onClose();
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final settingsStore = _maybeWatchSettingsStore(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final activeNode = work.activeNode;
    final workspaces = work.activeWorkspaces;
    final query = _searchCtrl.text.trim().toLowerCase();
    final isDesktop = widget.embedded || MediaQuery.sizeOf(context).width >= kDesktopSidebarBreakpoint;
    final isSingleAccordion =
        !widget.embedded && !MewDesktop.isDesktop && MediaQuery.sizeOf(context).width < kDesktopSidebarBreakpoint;
    final previewLimit = isDesktop ? 5 : 3;

    final nodeSessions = activeNode == null ? const <WorkSession>[] : work.sessionsForNode(activeNode.id);
    final historySessions = nodeSessions.where((s) => !work.isUntouchedEmptySession(s)).toList();
    final activeNodeId = activeNode?.id ?? '';
    if (widget.embedded && activeNodeId.isNotEmpty && _lastRefreshedNodeId != activeNodeId) {
      final isInitial = _lastRefreshedNodeId == null;
      _lastRefreshedNodeId = activeNodeId;
      if (!isInitial) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(_refreshAll(context.read<WorkAppState>(), silent: true));
        });
      }
    }
    final grouped = activeNode == null
        ? (projects: const <_FolderGroup>[], scratchSessions: const <WorkSession>[])
        : _buildFolderGroups(activeNodeId, work, workspaces, historySessions);
    final allProjects = grouped.projects;
    final allScratch = grouped.scratchSessions;

    final visibleProjects = <_FolderGroup>[];
    final visibleScratch = <WorkSession>[];
    if (query.isEmpty) {
      visibleProjects.addAll(allProjects);
      visibleScratch.addAll(allScratch);
    } else {
      for (final folder in allProjects) {
        final labelLower = folder.label.toLowerCase();
        final matches = folder.sessions.where((s) {
          return s.title.toLowerCase().contains(query) ||
              labelLower.contains(query) ||
              s.gitBranch.toLowerCase().contains(query) ||
              s.lastPreview.toLowerCase().contains(query);
        }).toList();
        if (matches.isNotEmpty) {
          visibleProjects.add(
            _FolderGroup(
              id: folder.id,
              label: folder.label,
              path: folder.path,
              workspace: folder.workspace,
              isOrphan: folder.isOrphan,
              sessions: matches,
            ),
          );
        }
      }
      for (final s in allScratch) {
        if (s.title.toLowerCase().contains(query) ||
            s.lastPreview.toLowerCase().contains(query) ||
            s.gitBranch.toLowerCase().contains(query)) {
          visibleScratch.add(s);
        }
      }
    }

    final allExpanded =
        allProjects.isNotEmpty && allProjects.every((f) => _isFolderExpanded(activeNodeId, f.id, false));

    final defaultScratchLimit = isDesktop ? WorkDrawerPanel.kDesktopScratchLimit : WorkDrawerPanel.kMobileScratchLimit;
    final persistedScratchLimit = WorkDrawerPanel._persistedScratchVisibleCounts[activeNodeId] ?? defaultScratchLimit;
    final effectiveScratchLimit = math.max(defaultScratchLimit, persistedScratchLimit);
    final displayedScratch = query.isEmpty ? visibleScratch.take(effectiveScratchLimit).toList() : visibleScratch;
    final remainingScratch = query.isEmpty ? math.max(0, visibleScratch.length - displayedScratch.length) : 0;
    final canCollapseScratch =
        query.isEmpty && displayedScratch.length > defaultScratchLimit && visibleScratch.length > defaultScratchLimit;

    final showProjectsSection = query.isEmpty || visibleProjects.isNotEmpty;
    final showConversationsSection = query.isEmpty || visibleScratch.isNotEmpty;
    final showSearchEmpty = query.isNotEmpty && visibleProjects.isEmpty && visibleScratch.isEmpty;

    Widget buildTopActionButton({
      required Key buttonKey,
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
      bool loading = false,
    }) => IconButton(
      key: buttonKey,
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 30, height: 30),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: scheme.surfaceContainerLow.withValues(alpha: dark ? 0.65 : 0.88),
        foregroundColor: scheme.onSurfaceVariant,
        disabledForegroundColor: scheme.onSurfaceVariant.withValues(alpha: 0.38),
        disabledBackgroundColor: scheme.surfaceContainerLow.withValues(alpha: dark ? 0.35 : 0.50),
        shape: CircleBorder(
          side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.72 : 0.82), width: 0.8),
        ),
      ),
      icon: loading
          ? RepaintBoundary(
              child: SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
              ),
            )
          : Icon(icon, size: 16.5),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top CTA row
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('work-drawer-new-session'),
                    style: FilledButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 36),
                      maximumSize: const Size(double.infinity, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => unawaited(_createSession(work, workspacePath: '_none')),
                    icon: const Icon(Icons.add_task_rounded, size: 15),
                    label: Text(
                      activeNode == null ? t('连接云电脑', 'Connect') : t('新建工作', 'New work'),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.0),
                    ),
                  ),
                ),
              ),
              if (activeNode != null) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      key: const ValueKey('work-drawer-new-project'),
                      style: OutlinedButton.styleFrom(
                        shape: const StadiumBorder(),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 36),
                        maximumSize: const Size(double.infinity, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        side: BorderSide(color: mew.cardBorder, width: 0.9),
                      ),
                      onPressed: () => unawaited(showCreateProjectSheet(context, work)),
                      icon: const Icon(Icons.create_new_folder_outlined, size: 15),
                      label: Text(
                        t('新建项目', 'Project'),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 11.8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (!isSingleAccordion) ...[
                  buildTopActionButton(
                    buttonKey: const ValueKey('work-drawer-toggle-all-folders'),
                    tooltip: allExpanded ? t('全部折起', 'Collapse all') : t('全部展开', 'Expand all'),
                    icon: allExpanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded,
                    onPressed: allProjects.isEmpty
                        ? null
                        : () => _toggleAllFolders(
                            activeNodeId,
                            allProjects,
                            allExpanded,
                            isSingleAccordion: isSingleAccordion,
                          ),
                  ),
                  const SizedBox(width: 4),
                ],
                buildTopActionButton(
                  buttonKey: const ValueKey('work-drawer-archived'),
                  tooltip: t('已归档任务', 'Archived tasks'),
                  icon: Icons.archive_outlined,
                  onPressed: () => unawaited(_showArchivedWorkSheet(context, work, activeNodeId)),
                ),
                const SizedBox(width: 4),
                buildTopActionButton(
                  buttonKey: const ValueKey('work-drawer-refresh'),
                  tooltip: t('刷新项目与历史', 'Refresh projects & history'),
                  icon: Icons.refresh_rounded,
                  loading: _refreshing,
                  onPressed: _refreshing ? null : () => unawaited(_refreshAll(work)),
                ),
              ],
            ],
          ),
        ),

        // Search filter
        if (activeNode != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
            child: SizedBox(
              height: 36,
              child: TextField(
                key: const ValueKey('work-drawer-search'),
                controller: _searchCtrl,
                autofocus: false,
                textAlignVertical: TextAlignVertical.center,
                style: theme.textTheme.bodySmall?.copyWith(fontSize: 12.6),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: scheme.surfaceContainerLow.withValues(alpha: dark ? 0.72 : 0.92),
                  hintText: t('搜索任务、项目或分支…', 'Search tasks, projects, branches…'),
                  hintStyle: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                  ),
                  prefixIcon: Icon(Icons.search_rounded, size: 17, color: scheme.onSurfaceVariant),
                  prefixIconConstraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: t('清除搜索', 'Clear'),
                          style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                          iconSize: 15,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                          onPressed: _searchCtrl.clear,
                          icon: const Icon(Icons.close_rounded),
                        ),
                  contentPadding: const EdgeInsets.fromLTRB(0, 8, 10, 8),
                  border: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: mew.cardBorder.withValues(alpha: 0.8), width: 0.8),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: mew.cardBorder.withValues(alpha: 0.78), width: 0.8),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: scheme.primary.withValues(alpha: 0.60), width: 1.0),
                  ),
                ),
              ),
            ),
          ),

        // Codex-style Two-Section Sidebar: Projects (top) + Flat Conversations (bottom)
        Expanded(
          child: activeNode == null
              ? EmptyState(
                  icon: Icons.cloud_queue_rounded,
                  title: t('尚未连接云电脑', 'No cloud computer yet'),
                  subtitle: t(
                    'SSH 一键部署或扫码配对后，即可在此查看当前云电脑的项目与历史任务。',
                    'Deploy via SSH or pair a node to browse its projects and task history.',
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => _refreshAll(work),
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                    children: [
                      if (showSearchEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 24),
                          child: EmptyState(
                            icon: Icons.search_off_rounded,
                            title: t('未找到匹配任务', 'No matching tasks'),
                            subtitle: t('试试更换关键词或清除搜索。', 'Try a different keyword or clear the search.'),
                          ),
                        )
                      else ...[
                        if (showProjectsSection) ...[
                          _buildProjectsHeader(context, work, visibleProjects.length),
                          if (query.isEmpty && visibleProjects.isEmpty)
                            _buildEmptySectionAction(
                              context,
                              actionKey: const ValueKey('work-projects-empty'),
                              icon: Icons.create_new_folder_outlined,
                              label: t('暂无项目 · 点击新建项目', 'No projects · Tap to create'),
                              onTap: () => unawaited(showCreateProjectSheet(context, work)),
                            )
                          else
                            for (var i = 0; i < visibleProjects.length; i++)
                              Padding(
                                padding: EdgeInsets.only(bottom: i == visibleProjects.length - 1 ? 2 : 8),
                                child: RepaintBoundary(
                                  child: _buildFolderCard(
                                    context,
                                    work: work,
                                    nodeId: activeNodeId,
                                    folder: visibleProjects[i],
                                    allFolders: allProjects,
                                    query: query,
                                    defaultExpanded: false,
                                    isSingleAccordion: isSingleAccordion,
                                    previewLimit: previewLimit,
                                  ),
                                ),
                              ),
                        ],
                        if (showProjectsSection && showConversationsSection)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
                            child: Divider(
                              height: 1,
                              thickness: 0.8,
                              color: scheme.outlineVariant.withValues(alpha: dark ? 0.50 : 0.65),
                            ),
                          ),
                        if (showConversationsSection) ...[
                          _buildConversationsHeader(context, work, activeNodeId, visibleScratch.length, allScratch),
                          if (query.isEmpty && visibleScratch.isEmpty)
                            _buildEmptySectionAction(
                              context,
                              actionKey: const ValueKey('work-scratch-empty'),
                              icon: Icons.chat_bubble_outline_rounded,
                              label: t('暂无无项目对话 · 点击新建', 'No conversations yet · Tap to start'),
                              onTap: () => unawaited(_createSession(work, workspacePath: '_none')),
                            )
                          else ...[
                            for (final session in displayedScratch)
                              _sessionTile(
                                context,
                                work,
                                session,
                                fallbackLabel: t('新对话', 'New conversation'),
                                selected: session.id == work.activeSessionId,
                                flat: true,
                              ),
                            if (remainingScratch > 0)
                              _buildScratchPaginationButton(
                                context,
                                buttonKey: const ValueKey('work-scratch-show-more'),
                                icon: Icons.expand_more_rounded,
                                label: t('查看更多 (还有 $remainingScratch 条)', 'Show more ($remainingScratch more)'),
                                primary: true,
                                onTap: () {
                                  unawaited(HapticFeedback.selectionClick());
                                  setState(() {
                                    final current = math.max(
                                      defaultScratchLimit,
                                      WorkDrawerPanel._persistedScratchVisibleCounts[activeNodeId] ??
                                          defaultScratchLimit,
                                    );
                                    WorkDrawerPanel._persistedScratchVisibleCounts[activeNodeId] =
                                        current + defaultScratchLimit;
                                  });
                                },
                              ),
                            if (canCollapseScratch)
                              _buildScratchPaginationButton(
                                context,
                                buttonKey: const ValueKey('work-scratch-show-less'),
                                icon: Icons.expand_less_rounded,
                                label: t('收起列表', 'Show less'),
                                primary: false,
                                onTap: () {
                                  unawaited(HapticFeedback.selectionClick());
                                  setState(() {
                                    WorkDrawerPanel._persistedScratchVisibleCounts[activeNodeId] = defaultScratchLimit;
                                  });
                                },
                              ),
                          ],
                        ],
                      ],
                    ],
                  ),
                ),
        ),

        Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
        _WorkCompactFooter(work: work, settingsStore: settingsStore, onClose: widget.onClose),
      ],
    );
  }

  Widget _buildProjectsHeader(BuildContext context, WorkAppState work, int count) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      key: const ValueKey('work-sidebar-projects-header'),
      padding: const EdgeInsets.fromLTRB(4, 2, 0, 6),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    t('项目', 'Projects'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _SectionCountPill(count: count),
              ],
            ),
          ),
          _FolderActionIcon(
            actionKey: const ValueKey('work-sidebar-projects-add'),
            icon: Icons.add_rounded,
            tooltip: t('新建项目', 'New project'),
            onTap: () => unawaited(showCreateProjectSheet(context, work)),
          ),
        ],
      ),
    );
  }

  Widget _buildConversationsHeader(
    BuildContext context,
    WorkAppState work,
    String activeNodeId,
    int visibleCount,
    List<WorkSession> allScratch,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      key: const ValueKey('work-sidebar-conversations-header'),
      padding: const EdgeInsets.fromLTRB(4, 2, 0, 4),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    t('对话', 'Conversations'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _SectionCountPill(count: visibleCount),
              ],
            ),
          ),
          _FolderActionIcon(
            actionKey: const ValueKey('work-scratch-new'),
            icon: Icons.add_rounded,
            tooltip: t('新建对话', 'New conversation'),
            onTap: () => unawaited(_createSession(work, workspacePath: '_none')),
          ),
          const SizedBox(width: 1),
          Builder(
            builder: (menuBtnCtx) => _FolderActionIcon(
              actionKey: const ValueKey('work-scratch-menu'),
              icon: Icons.more_horiz_rounded,
              tooltip: t('对话操作', 'Conversation actions'),
              active: _scratchMenuOpen,
              onTap: () => unawaited(_scratchMenu(menuBtnCtx, work, activeNodeId, allScratch)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptySectionAction(
    BuildContext context, {
    required Key actionKey,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.60 : 0.72), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: actionKey,
          hoverColor: scheme.primary.withValues(alpha: dark ? 0.09 : 0.05),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Row(
              children: [
                Icon(icon, size: 15, color: scheme.onSurfaceVariant.withValues(alpha: 0.80)),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.82),
                      fontSize: 11.4,
                      fontWeight: FontWeight.w500,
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

  Widget _buildScratchPaginationButton(
    BuildContext context, {
    required Key buttonKey,
    required IconData icon,
    required String label,
    required bool primary,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final fg = primary ? scheme.primary : scheme.onSurfaceVariant;
    final bg = primary
        ? scheme.primary.withValues(alpha: dark ? 0.12 : 0.07)
        : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.55 : 0.70);
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Material(
        color: bg,
        borderRadius: MewRadius.rPill,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          hoverColor: fg.withValues(alpha: dark ? 0.18 : 0.10),
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 12, vertical: primary ? 6.5 : 5),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: fg),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: fg,
                      fontWeight: primary ? FontWeight.w700 : FontWeight.w600,
                      fontSize: primary ? 11.2 : 10.8,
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

  Widget _buildFolderCard(
    BuildContext context, {
    required WorkAppState work,
    required String nodeId,
    required _FolderGroup folder,
    required List<_FolderGroup> allFolders,
    required String query,
    required bool defaultExpanded,
    required bool isSingleAccordion,
    required int previewLimit,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final simplifyShadows = MewPerf.shouldSimplifyShadows(context);
    final stateKey = _stateKey(nodeId, folder.id);
    final isSearching = query.isNotEmpty;
    final expanded = isSearching || _isFolderExpanded(nodeId, folder.id, defaultExpanded);
    final showAll = isSearching || WorkDrawerPanel._persistedShowAllFolders.contains(stateKey);
    final menuOpen = _workspaceMenuOpenId == folder.id;
    final isPinned = nodeId.isNotEmpty && work.isWorkspacePinned(nodeId, folder.id, workspace: folder.workspace);

    // Live folder-level status rollup.
    var runningCount = 0;
    var unreadCompletedCount = 0;
    var pendingApprovals = 0;
    for (final session in folder.sessions) {
      final controller = work.controllerForSession(session.id);
      pendingApprovals += controller != null ? controller.pendingApprovals.length : session.unreadApprovals;
      final state = work.effectiveSessionState(session);
      final isRunning = state.isActive;
      if (isRunning) {
        runningCount++;
      } else if (work.isSessionUnread(session)) {
        unreadCompletedCount++;
      }
    }

    final animDuration = MewMotion.duration(context, MewMotion.fast);
    final cardBorder = menuOpen
        ? scheme.primary.withValues(alpha: dark ? 0.65 : 0.55)
        : expanded
        ? scheme.primary.withValues(alpha: dark ? 0.42 : 0.30)
        : isPinned
        ? scheme.primary.withValues(alpha: dark ? 0.40 : 0.30)
        : mew.cardBorder.withValues(alpha: dark ? 0.85 : 0.90);
    final cardShadow = (expanded && !simplifyShadows)
        ? [
            BoxShadow(
              color: scheme.primary.withValues(alpha: dark ? 0.14 : 0.08),
              blurRadius: 12,
              offset: const Offset(0, 3),
            ),
            BoxShadow(
              color: mew.shadowColor.withValues(alpha: dark ? 0.24 : 0.05),
              blurRadius: 6,
              offset: const Offset(0, 1),
            ),
          ]
        : const <BoxShadow>[];

    final visibleSessions = showAll ? folder.sessions : folder.sessions.take(previewLimit).toList();
    final hiddenCount = folder.sessions.length - previewLimit;
    final hasSubRow = (folder.isGitRepo && folder.gitBranch.isNotEmpty) || runningCount > 0 || unreadCompletedCount > 0;

    final rawCollapsibleBody = !expanded
        ? const SizedBox.shrink()
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Divider(height: 1, thickness: 0.7, color: scheme.primary.withValues(alpha: dark ? 0.20 : 0.14)),
              if (folder.sessions.isEmpty)
                InkWell(
                  hoverColor: scheme.primary.withValues(alpha: dark ? 0.08 : 0.04),
                  onTap: () => unawaited(_createSession(work, workspacePath: folder.id)),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(34, 10, 12, 11),
                    child: Text(
                      t('暂无任务 · 点击新建', 'No tasks yet · Tap to start'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                        fontSize: 11.4,
                      ),
                    ),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 5, 6, 7),
                  child: Stack(
                    children: [
                      Positioned(
                        left: 23.25,
                        top: 6,
                        bottom: 8,
                        child: IgnorePointer(
                          child: Container(
                            width: 1.5,
                            decoration: BoxDecoration(
                              color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22),
                              borderRadius: MewRadius.rPill,
                            ),
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(left: 30),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final session in visibleSessions)
                              _sessionTile(
                                context,
                                work,
                                session,
                                fallbackLabel: folder.label,
                                selected: session.id == work.activeSessionId,
                              ),
                            if (!isSearching && folder.sessions.length > previewLimit)
                              _buildExpandLimitButton(
                                context,
                                folderId: folder.id,
                                stateKey: stateKey,
                                showAll: showAll,
                                hiddenCount: hiddenCount,
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );

    final collapsibleBody = MewMotion.reduceMotion(context)
        ? rawCollapsibleBody
        : AnimatedSize(
            duration: animDuration,
            curve: MewMotion.decelerate,
            alignment: Alignment.topCenter,
            child: rawCollapsibleBody,
          );

    return _HoverNotifierBuilder(
      child: collapsibleBody,
      builder: (context, hovered, setHovered, bodyChild) {
        final cardFill = expanded
            ? Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.08 : 0.045), mew.cardSurface)
            : (hovered
                  ? Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.05 : 0.025), mew.cardSurface)
                  : mew.cardSurface);
        final showAddInline = expanded || hovered || menuOpen;

        return AnimatedContainer(
          duration: animDuration,
          curve: MewMotion.decelerate,
          decoration: BoxDecoration(
            color: cardFill,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cardBorder, width: (expanded || menuOpen) ? 1.15 : (isPinned ? 1.0 : 0.85)),
            boxShadow: cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MouseRegion(
                onEnter: (_) => setHovered(true),
                onExit: (_) => setHovered(false),
                child: Builder(
                  builder: (headerContext) => Material(
                    color: Colors.transparent,
                    child: GestureDetector(
                      onSecondaryTapUp: (_) => unawaited(_folderMenu(headerContext, work, folder)),
                      child: InkWell(
                        key: ValueKey('work-folder-${folder.id}'),
                        hoverColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.05),
                        onTap: isSearching
                            ? null
                            : () => _toggleFolderExpanded(
                                nodeId,
                                folder.id,
                                expanded,
                                isSingleAccordion: isSingleAccordion,
                                folders: allFolders,
                              ),
                        onLongPress: () => unawaited(_folderMenu(headerContext, work, folder)),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(0, 8, 5, 8),
                          child: Row(
                            children: [
                              // Crisp 3px vertical primary accent bar when expanded
                              AnimatedContainer(
                                duration: animDuration,
                                curve: MewMotion.decelerate,
                                width: 3,
                                height: expanded ? 26 : 0,
                                margin: const EdgeInsets.only(right: 6),
                                decoration: BoxDecoration(
                                  color: expanded ? scheme.primary : Colors.transparent,
                                  borderRadius: const BorderRadius.horizontal(right: Radius.circular(3)),
                                ),
                              ),
                              // 30x30 Folder Icon Badge
                              AnimatedContainer(
                                duration: animDuration,
                                curve: MewMotion.decelerate,
                                width: 30,
                                height: 30,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(9),
                                  gradient: expanded
                                      ? LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: [
                                            scheme.primary.withValues(alpha: dark ? 0.30 : 0.20),
                                            mew.accentGlow.withValues(alpha: dark ? 0.18 : 0.22),
                                          ],
                                        )
                                      : null,
                                  color: expanded
                                      ? null
                                      : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.72 : 0.90),
                                  border: Border.all(
                                    color: expanded
                                        ? scheme.primary.withValues(alpha: dark ? 0.50 : 0.38)
                                        : mew.cardBorder.withValues(alpha: 0.75),
                                    width: expanded ? 1.0 : 0.8,
                                  ),
                                  boxShadow: (expanded && !simplifyShadows)
                                      ? [
                                          BoxShadow(
                                            color: scheme.primary.withValues(alpha: dark ? 0.28 : 0.18),
                                            blurRadius: 8,
                                            offset: const Offset(0, 2),
                                          ),
                                        ]
                                      : const <BoxShadow>[],
                                ),
                                child: Icon(
                                  expanded ? Icons.folder_open_rounded : Icons.folder_rounded,
                                  size: 16.5,
                                  color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 8),
                              // Name + git branch / running / unread rollup badges
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            folder.label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.titleSmall?.copyWith(
                                              fontSize: 13.0,
                                              fontWeight: expanded ? FontWeight.w800 : FontWeight.w700,
                                              color: expanded
                                                  ? scheme.onSurface
                                                  : scheme.onSurface.withValues(alpha: 0.90),
                                              height: 1.2,
                                            ),
                                          ),
                                        ),
                                        if (isPinned) ...[
                                          const SizedBox(width: 4),
                                          Icon(
                                            Icons.push_pin_rounded,
                                            key: ValueKey('work-folder-pin-badge-${folder.id}'),
                                            size: 12,
                                            color: scheme.primary,
                                          ),
                                        ],
                                        if (pendingApprovals > 0) ...[
                                          const SizedBox(width: 5),
                                          Container(
                                            constraints: const BoxConstraints(minWidth: 16),
                                            height: 16,
                                            padding: const EdgeInsets.symmetric(horizontal: 4),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: scheme.error,
                                              borderRadius: MewRadius.rPill,
                                            ),
                                            child: Text(
                                              pendingApprovals > 9 ? '9+' : '$pendingApprovals',
                                              style: TextStyle(
                                                color: scheme.onError,
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w800,
                                                height: 1,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (hasSubRow) ...[
                                      const SizedBox(height: 2.5),
                                      Wrap(
                                        spacing: 4,
                                        runSpacing: 2,
                                        crossAxisAlignment: WrapCrossAlignment.center,
                                        children: [
                                          if (folder.isGitRepo && folder.gitBranch.isNotEmpty)
                                            Text(
                                              '⎇ ${folder.gitBranch}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.labelSmall?.copyWith(
                                                fontSize: 10.1,
                                                color: expanded
                                                    ? scheme.primary.withValues(alpha: 0.85)
                                                    : scheme.onSurfaceVariant.withValues(alpha: 0.82),
                                                fontWeight: FontWeight.w600,
                                                height: 1.15,
                                              ),
                                            ),
                                          if (runningCount > 0)
                                            Container(
                                              key: ValueKey('work-folder-running-${folder.id}'),
                                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                              decoration: BoxDecoration(
                                                color: scheme.primary.withValues(alpha: dark ? 0.24 : 0.13),
                                                borderRadius: MewRadius.rPill,
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  RepaintBoundary(
                                                    child: SizedBox(
                                                      width: 8.5,
                                                      height: 8.5,
                                                      child: CircularProgressIndicator(
                                                        strokeWidth: 1.5,
                                                        color: scheme.primary,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 3.5),
                                                  Text(
                                                    t('运行中 $runningCount', 'Run $runningCount'),
                                                    style: TextStyle(
                                                      fontSize: 9.5,
                                                      fontWeight: FontWeight.w700,
                                                      color: scheme.primary,
                                                      height: 1.1,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          if (unreadCompletedCount > 0)
                                            Container(
                                              key: ValueKey('work-folder-unread-${folder.id}'),
                                              padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                                              decoration: BoxDecoration(
                                                color: mew.success.withValues(alpha: dark ? 0.26 : 0.15),
                                                borderRadius: MewRadius.rPill,
                                                border: Border.all(
                                                  color: mew.success.withValues(alpha: 0.35),
                                                  width: 0.6,
                                                ),
                                              ),
                                              child: Text(
                                                t('$unreadCompletedCount 未读', '$unreadCompletedCount unread'),
                                                style: TextStyle(
                                                  fontSize: 9.5,
                                                  fontWeight: FontWeight.w800,
                                                  color: dark
                                                      ? Color.lerp(mew.success, Colors.white, 0.22)!
                                                      : mew.success,
                                                  height: 1.1,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 3),
                              // Compact task count pill
                              Container(
                                constraints: const BoxConstraints(minWidth: 20),
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: expanded
                                      ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14)
                                      : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.72 : 0.85),
                                  borderRadius: MewRadius.rPill,
                                ),
                                child: Text(
                                  '${folder.sessions.length}',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 10.2,
                                    fontWeight: FontWeight.w700,
                                    color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    height: 1.1,
                                  ),
                                ),
                              ),
                              if (showAddInline) ...[
                                const SizedBox(width: 1),
                                _FolderActionIcon(
                                  actionKey: ValueKey('work-folder-new-${folder.id}'),
                                  icon: Icons.add_rounded,
                                  tooltip: t('在此新建任务', 'New task here'),
                                  onTap: () => unawaited(_createSession(work, workspacePath: folder.id)),
                                ),
                              ],
                              const SizedBox(width: 1),
                              Builder(
                                builder: (menuBtnCtx) => _FolderActionIcon(
                                  actionKey: ValueKey('work-folder-menu-${folder.id}'),
                                  icon: Icons.more_horiz_rounded,
                                  tooltip: t('项目操作', 'Folder actions'),
                                  onTap: () => unawaited(_folderMenu(menuBtnCtx, work, folder)),
                                ),
                              ),
                              AnimatedRotation(
                                turns: expanded ? 0.25 : 0.0,
                                duration: animDuration,
                                curve: MewMotion.decelerate,
                                child: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16.5,
                                  color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // Collapsible Body with vertical tree guide rail
              ?bodyChild,
            ],
          ),
        );
      },
    );
  }

  Widget _buildExpandLimitButton(
    BuildContext context, {
    required String folderId,
    required String stateKey,
    required bool showAll,
    required int hiddenCount,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Material(
        color: scheme.primary.withValues(alpha: dark ? 0.12 : 0.07),
        borderRadius: MewRadius.rPill,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey(showAll ? 'work-folder-collapse-some-$folderId' : 'work-folder-expand-all-$folderId'),
          hoverColor: scheme.primary.withValues(alpha: dark ? 0.20 : 0.12),
          onTap: () {
            unawaited(HapticFeedback.selectionClick());
            setState(() {
              if (showAll) {
                WorkDrawerPanel._persistedShowAllFolders.remove(stateKey);
              } else {
                WorkDrawerPanel._persistedShowAllFolders.add(stateKey);
              }
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(showAll ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 15, color: scheme.primary),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    showAll ? t('收起部分', 'Show less') : t('展开全部 (还有 $hiddenCount 条)', 'Show all ($hiddenCount more)'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                      fontSize: 11.0,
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

  Widget _sessionTile(
    BuildContext context,
    WorkAppState work,
    WorkSession session, {
    required String fallbackLabel,
    required bool selected,
    bool flat = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final controller = work.controllerForSession(session.id);
    final pendingApprovals = controller != null ? controller.pendingApprovals.length : session.unreadApprovals;
    final effectiveState = work.effectiveSessionState(session);
    final isRunning = effectiveState.isActive;
    final hasUnreadCompletion = work.isSessionUnread(session);
    final additions = controller != null && (controller.totalAdditions > 0 || controller.totalDeletions > 0)
        ? controller.totalAdditions
        : session.additions;
    final deletions = controller != null && (controller.totalAdditions > 0 || controller.totalDeletions > 0)
        ? controller.totalDeletions
        : session.deletions;
    final highlighted = _menuOpenId == session.id;
    final preview = session.lastPreview.replaceAll(RegExp(r'\s+'), ' ').trim();
    final String title;
    if (!session.isDefaultPlaceholderTitle) {
      title = session.title.trim();
    } else {
      final firstUserText =
          controller?.entries
              .whereType<UserPromptEntry>()
              .map((e) => e.text.trim())
              .firstWhere((text) => text.isNotEmpty, orElse: () => '') ??
          '';
      final candidate = firstUserText.isNotEmpty
          ? firstUserText
                .replaceAll(RegExp(r'```[a-zA-Z0-9_-]*'), ' ')
                .replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '')
                .replaceAll(RegExp(r'\s+'), ' ')
                .trim()
          : preview;
      if (candidate.isNotEmpty) {
        title = candidate.length > 48 ? '${candidate.substring(0, 48).trimRight()}…' : candidate;
      } else if (isRunning) {
        title = t('正在生成标题…', 'Generating title…');
      } else {
        title = fallbackLabel.isEmpty ? t('新工作任务', 'New work task') : fallbackLabel;
      }
    }
    final hasSubMeta = session.gitBranch.isNotEmpty || additions > 0 || deletions > 0;

    return KeyedSubtree(
      key: ValueKey('work-session-${session.id}'),
      child: Dismissible(
        key: ValueKey('dismiss-work-${session.id}'),
        direction: DismissDirection.endToStart,
        confirmDismiss: (_) => confirm(
          context,
          t('永久删除这个工作任务？此操作不可恢复。', 'Permanently delete this work task? This cannot be undone.'),
          destructive: true,
        ),
        onDismissed: (_) => unawaited(work.hardDeleteSession(session.id)),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 16),
          margin: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(10)),
          child: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.onErrorContainer),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: _HoverNotifierBuilder(
            builder: (context, hovered, setHovered, _) {
              final tileColor = highlighted
                  ? scheme.primaryContainer.withValues(alpha: dark ? 0.65 : 0.78)
                  : selected
                  ? scheme.secondaryContainer.withValues(alpha: dark ? 0.90 : 0.96)
                  : hovered
                  ? scheme.primary.withValues(alpha: dark ? 0.09 : 0.05)
                  : Colors.transparent;

              return MouseRegion(
                onEnter: (_) => setHovered(true),
                onExit: (_) => setHovered(false),
                child: Builder(
                  builder: (rowContext) => Material(
                    color: tileColor,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: highlighted
                          ? BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1.1)
                          : selected
                          ? BorderSide(color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22), width: 0.8)
                          : BorderSide.none,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: GestureDetector(
                      onSecondaryTapUp: (_) => unawaited(_sessionMenu(rowContext, work, session)),
                      child: InkWell(
                        hoverColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.05),
                        onTap: () {
                          FocusManager.instance.primaryFocus?.unfocus();
                          work.setMode(AppWorkspaceMode.work);
                          unawaited(work.openSession(session.id));
                          if (!widget.embedded) widget.onClose();
                        },
                        onLongPress: () => unawaited(_sessionMenu(rowContext, work, session)),
                        child: Padding(
                          padding: flat
                              ? const EdgeInsets.fromLTRB(8, 7, 4, 7)
                              : const EdgeInsets.fromLTRB(9, 6.5, 4, 6.5),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  if (session.pinned) ...[
                                    Icon(
                                      Icons.push_pin_rounded,
                                      key: ValueKey('work-session-pin-badge-${session.id}'),
                                      size: 11.5,
                                      color: scheme.primary,
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: (selected || highlighted || hasUnreadCompletion)
                                            ? FontWeight.w700
                                            : FontWeight.w600,
                                        fontSize: 12.6,
                                        height: 1.22,
                                      ),
                                    ),
                                  ),
                                  if (pendingApprovals > 0) ...[
                                    const SizedBox(width: 4),
                                    Container(
                                      constraints: const BoxConstraints(minWidth: 17),
                                      height: 17,
                                      padding: const EdgeInsets.symmetric(horizontal: 4.5),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(color: scheme.error, borderRadius: MewRadius.rPill),
                                      child: Text(
                                        pendingApprovals > 9 ? '9+' : '$pendingApprovals',
                                        style: TextStyle(
                                          color: scheme.onError,
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ] else if (isRunning) ...[
                                    const SizedBox(width: 4),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: scheme.primary.withValues(alpha: dark ? 0.24 : 0.12),
                                        borderRadius: MewRadius.rPill,
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          RepaintBoundary(
                                            child: SizedBox(
                                              width: 9,
                                              height: 9,
                                              child: CircularProgressIndicator(strokeWidth: 1.6, color: scheme.primary),
                                            ),
                                          ),
                                          const SizedBox(width: 3.5),
                                          Text(
                                            t('运行中', 'Running'),
                                            style: TextStyle(
                                              fontSize: 9.4,
                                              fontWeight: FontWeight.w700,
                                              color: scheme.primary,
                                              height: 1.05,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ] else if (hasUnreadCompletion) ...[
                                    const SizedBox(width: 4),
                                    Container(
                                      key: ValueKey('work-session-unread-${session.id}'),
                                      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: mew.success.withValues(alpha: dark ? 0.26 : 0.14),
                                        borderRadius: MewRadius.rPill,
                                        border: Border.all(color: mew.success.withValues(alpha: 0.35), width: 0.6),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Container(
                                            width: 5.5,
                                            height: 5.5,
                                            decoration: BoxDecoration(color: mew.success, shape: BoxShape.circle),
                                          ),
                                          const SizedBox(width: 3.5),
                                          Text(
                                            t('已完成', 'Done'),
                                            style: TextStyle(
                                              fontSize: 9.4,
                                              fontWeight: FontWeight.w800,
                                              color: dark ? Color.lerp(mew.success, Colors.white, 0.22)! : mew.success,
                                              height: 1.05,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                  const SizedBox(width: 2),
                                  Builder(
                                    builder: (menuBtnCtx) => _FolderActionIcon(
                                      actionKey: ValueKey('work-session-menu-${session.id}'),
                                      icon: Icons.more_horiz_rounded,
                                      tooltip: t('对话操作', 'Conversation actions'),
                                      size: 26,
                                      iconSize: 15,
                                      active: highlighted,
                                      iconColor: scheme.onSurfaceVariant.withValues(
                                        alpha: (highlighted || hovered || selected) ? 0.90 : 0.56,
                                      ),
                                      onTap: () => unawaited(_sessionMenu(menuBtnCtx, work, session, alignRight: true)),
                                    ),
                                  ),
                                ],
                              ),
                              if (hasSubMeta) ...[
                                const SizedBox(height: 2.5),
                                Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 2,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      if (session.gitBranch.isNotEmpty)
                                        Text(
                                          '⎇ ${session.gitBranch}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            fontSize: 10.0,
                                          ),
                                        ),
                                      if (additions > 0 || deletions > 0)
                                        RichText(
                                          text: TextSpan(
                                            style: theme.textTheme.labelSmall?.copyWith(
                                              fontSize: 9.8,
                                              fontWeight: FontWeight.w700,
                                              fontFeatures: const [FontFeature.tabularFigures()],
                                            ),
                                            children: [
                                              TextSpan(
                                                text: '+$additions',
                                                style: TextStyle(color: mew.success),
                                              ),
                                              const TextSpan(text: ' '),
                                              TextSpan(
                                                text: '-$deletions',
                                                style: TextStyle(color: scheme.error),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                              if (preview.isNotEmpty) ...[
                                const SizedBox(height: 2.5),
                                Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: Text(
                                    preview,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                                      fontSize: 10.8,
                                      height: 1.22,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SectionCountPill extends StatelessWidget {
  const _SectionCountPill({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Container(
      constraints: const BoxConstraints(minWidth: 18),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.68 : 0.84),
        borderRadius: MewRadius.rPill,
      ),
      child: Text(
        '$count',
        style: theme.textTheme.labelSmall?.copyWith(
          fontSize: 10.0,
          fontWeight: FontWeight.w700,
          color: scheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
          height: 1.1,
        ),
      ),
    );
  }
}

class _FolderActionIcon extends StatelessWidget {
  const _FolderActionIcon({
    required this.actionKey,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 24,
    this.iconSize = 15.5,
    this.iconColor,
    this.active = false,
  });

  final Key actionKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;
  final double iconSize;
  final Color? iconColor;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? scheme.primary.withValues(alpha: dark ? 0.22 : 0.12) : Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: actionKey,
          hoverColor: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
          onTap: onTap,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(icon, size: iconSize, color: active ? scheme.primary : (iconColor ?? scheme.onSurfaceVariant)),
          ),
        ),
      ),
    );
  }
}

class _WorkCompactFooter extends StatelessWidget {
  const _WorkCompactFooter({required this.work, required this.settingsStore, required this.onClose});

  final WorkAppState work;
  final SettingsStore? settingsStore;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final node = work.activeNode;
    final token = settingsStore?.githubToken.trim() ?? '';
    final username = settingsStore?.value.work.githubUsername.trim() ?? '';
    final githubConnected = token.isNotEmpty;
    final githubLabel = githubConnected
        ? (username.isNotEmpty ? '@$username' : t('GitHub 已连接', 'GitHub ready'))
        : t('连接 GitHub', 'Connect GitHub');
    final nodeState = node == null ? WorkConnectionState.disconnected : work.connectionStateFor(node.id);
    final dotColor = workNodeStatusColor(context, nodeState);

    return Padding(
      key: const ValueKey('work-drawer-node-footer'),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Material(
              color: Color.alphaBlend(
                (githubConnected ? mew.success : scheme.primary).withValues(alpha: dark ? 0.08 : 0.045),
                mew.cardSurface,
              ),
              shape: StadiumBorder(
                side: BorderSide(
                  color: githubConnected ? mew.success.withValues(alpha: 0.32) : mew.cardBorder.withValues(alpha: 0.85),
                  width: 0.8,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-drawer-github-badge'),
                hoverColor: (githubConnected ? mew.success : scheme.primary).withValues(alpha: dark ? 0.14 : 0.08),
                onTap: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  onClose();
                  unawaited(Navigator.of(context).pushNamed('/work/github'));
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 34),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: githubConnected ? mew.success : scheme.outline,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.hub_outlined,
                          size: 14.5,
                          color: githubConnected ? mew.success : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            githubLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 11.4,
                              fontWeight: FontWeight.w600,
                              color: githubConnected ? scheme.onSurface : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 15,
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            key: const ValueKey('work-drawer-storage'),
            tooltip: t('存储与缓存管理', 'Storage & cache'),
            style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
            padding: EdgeInsets.zero,
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              onClose();
              unawaited(
                Navigator.of(context).pushNamed(
                  '/settings/storage',
                  arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: work.activeNodeId),
                ),
              );
            },
            icon: Icon(Icons.storage_rounded, size: 18.5, color: scheme.onSurfaceVariant),
          ),
          IconButton(
            key: const ValueKey('work-drawer-node-settings'),
            tooltip: t('云电脑详情与热更', 'Node details'),
            style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
            padding: EdgeInsets.zero,
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              onClose();
              if (node != null) {
                unawaited(
                  Navigator.of(context)
                      .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id))),
                );
              } else {
                unawaited(Navigator.of(context).pushNamed('/work/nodes'));
              }
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(Icons.settings_outlined, size: 19, color: scheme.onSurfaceVariant),
                if (node != null)
                  Positioned(
                    right: -2,
                    top: -2,
                    child: IgnorePointer(
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                          border: Border.all(color: scheme.surface, width: 1.2),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BranchSessionDialog extends StatefulWidget {
  const _BranchSessionDialog({required this.isNoProject});

  final bool isNoProject;

  @override
  State<_BranchSessionDialog> createState() => _BranchSessionDialogState();
}

class _BranchSessionDialogState extends State<_BranchSessionDialog> {
  final _titleCtrl = TextEditingController();
  late bool _createWorktree;

  @override
  void initState() {
    super.initState();
    _createWorktree = !widget.isNoProject;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('创建新分支任务', 'Create branched task')),
    content: SingleChildScrollView(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-branch-title-input'),
              controller: _titleCtrl,
              autofocus: false,
              decoration: InputDecoration(
                isDense: true,
                labelText: t('新任务标题（可选）', 'Branch task title (optional)'),
                hintText: t('留空则自动生成', 'Leave blank to auto-generate'),
                prefixIcon: const Icon(Icons.call_split_rounded, size: 19),
                border: OutlineInputBorder(borderRadius: MewRadius.rSm),
              ),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('work-branch-worktree-switch'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(t('创建独立 Git Worktree 分支', 'Create isolated Git worktree branch')),
              subtitle: widget.isNoProject
                  ? Text(t('无项目会话不支持 Git Worktree', 'Scratch sessions have no Git repository'))
                  : null,
              value: _createWorktree,
              onChanged: widget.isNoProject ? null : (v) => setState(() => _createWorktree = v),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('取消', 'Cancel'))),
      FilledButton.icon(
        onPressed: () => Navigator.of(context).pop((title: _titleCtrl.text.trim(), createGitWorktree: _createWorktree)),
        icon: const Icon(Icons.call_split_rounded, size: 16),
        label: Text(t('创建分支', 'Create branch')),
      ),
    ],
  );
}

class _ArchivedWorkSessionsSheet extends StatefulWidget {
  const _ArchivedWorkSessionsSheet({required this.work, required this.nodeId, required this.workspaceLabelFor});

  final WorkAppState work;
  final String nodeId;
  final String Function(WorkSession session) workspaceLabelFor;

  @override
  State<_ArchivedWorkSessionsSheet> createState() => _ArchivedWorkSessionsSheetState();
}

class _ArchivedWorkSessionsSheetState extends State<_ArchivedWorkSessionsSheet> {
  bool _loading = true;
  String? _error;
  List<WorkSession> _sessions = const [];
  final Set<String> _busyIds = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = [...await widget.work.listArchivedRemoteSessions(widget.nodeId)]
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (!mounted) return;
      setState(() {
        _sessions = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _unarchive(WorkSession session) async {
    if (_busyIds.contains(session.id)) return;
    setState(() => _busyIds.add(session.id));
    try {
      await widget.work.unarchiveSession(session.id, nodeId: widget.nodeId);
      if (!mounted) return;
      setState(() => _sessions = _sessions.where((s) => s.id != session.id).toList());
      toast(context, t('已取消归档并恢复到项目列表', 'Restored task to project list'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busyIds.remove(session.id));
    }
  }

  Future<void> _delete(WorkSession session) async {
    if (_busyIds.contains(session.id)) return;
    final ok = await confirm(
      context,
      t('永久删除这个已归档任务？此操作不可恢复。', 'Permanently delete this archived task? This cannot be undone.'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busyIds.add(session.id));
    try {
      await widget.work.bulkDeleteSessions(widget.nodeId, [session.id], hardDelete: true);
      if (!mounted) return;
      setState(() => _sessions = _sessions.where((s) => s.id != session.id).toList());
      toast(context, t('已永久删除任务', 'Archived task deleted'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busyIds.remove(session.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.78),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.archive_outlined, size: 19, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _loading
                        ? t('已归档任务', 'Archived tasks')
                        : t('已归档任务 (${_sessions.length})', 'Archived tasks (${_sessions.length})'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                IconButton(
                  tooltip: t('刷新', 'Refresh'),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading ? null : () => unawaited(_load()),
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
                IconButton(
                  tooltip: t('关闭', 'Close'),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(child: RepaintBoundary(child: CircularProgressIndicator())),
              )
            else if (_error != null)
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.45),
                  borderRadius: MewRadius.rMd,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer)),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(_load()),
                      icon: const Icon(Icons.refresh_rounded, size: 17),
                      label: Text(t('重试', 'Retry')),
                    ),
                  ],
                ),
              )
            else if (_sessions.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: EmptyState(icon: Icons.inbox_outlined, title: t('暂无已归档任务', 'No archived tasks')),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _sessions.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (itemCtx, idx) {
                    final s = _sessions[idx];
                    final busy = _busyIds.contains(s.id);
                    final projectLabel = widget.workspaceLabelFor(s);
                    final title = s.title.trim().isEmpty ? t('未命名任务', 'Untitled task') : s.title.trim();
                    final subParts = [
                      if (projectLabel.isNotEmpty) projectLabel,
                      if (s.gitBranch.isNotEmpty) '⎇ ${s.gitBranch}',
                    ];
                    return Material(
                      color: mew.cardSurface,
                      shape: RoundedRectangleBorder(
                        borderRadius: MewRadius.rMd,
                        side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.8),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
                        title: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        subtitle: subParts.isEmpty
                            ? null
                            : Text(
                                subParts.join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextButton.icon(
                              key: ValueKey('work-unarchive-${s.id}'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                              ),
                              onPressed: busy ? null : () => unawaited(_unarchive(s)),
                              icon: busy
                                  ? RepaintBoundary(
                                      child: SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                                      ),
                                    )
                                  : const Icon(Icons.unarchive_outlined, size: 16),
                              label: Text(t('取消归档', 'Unarchive'), style: const TextStyle(fontSize: 12)),
                            ),
                            IconButton(
                              key: ValueKey('work-archived-delete-${s.id}'),
                              tooltip: t('永久删除', 'Delete permanently'),
                              style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                              padding: EdgeInsets.zero,
                              onPressed: busy ? null : () => unawaited(_delete(s)),
                              icon: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.error),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _HoverNotifierBuilder extends StatefulWidget {
  const _HoverNotifierBuilder({required this.builder, this.child});

  final Widget Function(BuildContext context, bool hovered, void Function(bool) setHovered, Widget? child) builder;
  final Widget? child;

  @override
  State<_HoverNotifierBuilder> createState() => _HoverNotifierBuilderState();
}

class _HoverNotifierBuilderState extends State<_HoverNotifierBuilder> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  void _setHovered(bool value) {
    if (_hovered.value != value) _hovered.value = value;
  }

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: _hovered,
    child: widget.child,
    builder: (ctx, hovered, child) => widget.builder(ctx, hovered, _setHovered, child),
  );
}
