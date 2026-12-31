import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/attachments.dart';
import '../../core/i18n.dart';
import '../../core/release_update.dart';
import '../../core/util.dart';
import '../../data/assistant.dart';
import '../../data/chat_folder.dart';
import '../../data/database.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import '../work/work_drawer_panel.dart';
import '../work/work_node_switcher_popover.dart';
import '../work/workspace_shell.dart';
import 'assistant_popover.dart';
import 'bookmarks_page.dart';
import 'compact_popover.dart';
import 'profile_header.dart';
import 'sidebar_widgets.dart';

enum _ConvMenuAction { pin, rename, branch, move, archive, delete }

/// Conversation list + navigation. Used as a Drawer on phones and as a
/// permanent side panel on tablets ([embedded]).
class ChatDrawer extends StatefulWidget {
  const ChatDrawer({super.key, this.embedded = false, this.releaseUpdate});
  final bool embedded;
  final Future<ReleaseUpdate?>? releaseUpdate;

  @override
  State<ChatDrawer> createState() => _ChatDrawerState();
}

class _ChatDrawerState extends State<ChatDrawer> {
  String? _selectedFolderId;
  String? _menuOpenId;
  AppWorkspaceMode? _browseMode;
  AppWorkspaceMode? _lastSyncedWorkMode;
  final _historyScroll = ScrollController();

  @override
  void dispose() {
    _historyScroll.dispose();
    super.dispose();
  }

  void _close() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!widget.embedded) Navigator.of(context).maybePop();
  }

  void _scrollToTop() {
    if (_historyScroll.hasClients) {
      _historyScroll.positions.last.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _navigate(String route) {
    FocusManager.instance.primaryFocus?.unfocus();
    final navigator = Navigator.of(context);
    if (!widget.embedded) {
      final scaffold = Scaffold.maybeOf(context);
      if (scaffold != null && scaffold.isDrawerOpen) {
        scaffold.closeDrawer();
      } else {
        navigator.maybePop();
      }
    }
    if (route == '/favorites') {
      navigator.push(MaterialPageRoute<void>(builder: (_) => const BookmarksPage()));
      return;
    }
    navigator.pushNamed(route);
  }

  Future<void> _createFolder(AppState app) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final name = await promptText(context, t('新建文件夹', 'Create folder'));
    if (name == null || !mounted) return;
    final folder = app.createChatFolder(name);
    if (folder == null) {
      toast(context, t('文件夹名称不能为空或已存在', 'Folder name is empty or already exists'), error: true);
      return;
    }
    setState(() => _selectedFolderId = folder.id);
  }

  Future<void> _renameFolder(AppState app, ChatFolder folder) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final name = await promptText(context, t('重命名文件夹', 'Rename folder'), initial: folder.name);
    if (name == null || !mounted) return;
    if (!app.renameChatFolder(folder, name)) {
      toast(context, t('文件夹名称不能为空或已存在', 'Folder name is empty or already exists'), error: true);
    }
  }

  Future<void> _deleteFolder(AppState app, ChatFolder folder) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!await confirm(
      context,
      t('删除文件夹？其中的对话将移回聊天列表。', 'Delete folder? Its chats will move to Chats.'),
      destructive: true,
    )) {
      return;
    }
    if (!await app.deleteChatFolder(folder)) {
      if (mounted) {
        toast(context, t('请等待当前回复完成后再删除文件夹', 'Wait for the reply to finish before deleting the folder'), error: true);
      }
      return;
    }
    if (mounted && _selectedFolderId == folder.id) setState(() => _selectedFolderId = null);
  }

  Future<void> _moveToFolder(AppState app, ConversationSummary conversation, {Rect? anchorRect}) async {
    final folders = context
        .read<SettingsStore>()
        .value
        .chatFolders
        .where((folder) => folder.assistantId == conversation.assistantId)
        .toList();
    if (anchorRect != null) {
      final selected = await showAnchoredPopoverMenu<String>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('sidebar-move-folder-popover'),
        actions: [
          CompactPopoverAction<String>(
            value: '',
            icon: conversation.folder == null ? Icons.check_rounded : Icons.chat_bubble_outline_rounded,
            label: t('聊天', 'Chats'),
          ),
          for (final folder in folders)
            CompactPopoverAction<String>(
              value: folder.id,
              icon: conversation.folder == folder.id ? Icons.check_rounded : Icons.folder_outlined,
              label: folder.name,
            ),
        ],
      );
      if (selected != null && mounted) {
        await app.moveConversationToFolder(conversation.id, selected.isEmpty ? null : selected);
      }
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(t('移动到文件夹', 'Move to folder'))),
            ListTile(
              leading: const Icon(Icons.chat_bubble_outline_rounded),
              title: Text(t('聊天', 'Chats')),
              trailing: conversation.folder == null ? const Icon(Icons.check_rounded, size: 18) : null,
              onTap: () {
                Navigator.pop(sheet);
                app.moveConversationToFolder(conversation.id, null);
              },
            ),
            for (final folder in folders)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(folder.name),
                trailing: conversation.folder == folder.id ? const Icon(Icons.check_rounded, size: 18) : null,
                onTap: () {
                  Navigator.pop(sheet);
                  app.moveConversationToFolder(conversation.id, folder.id);
                },
              ),
          ],
        ),
      ),
    );
  }

  String _bucket(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff <= 0) return t('今天', 'Today');
    if (diff == 1) return t('昨天', 'Yesterday');
    if (diff < 7) return t('最近 7 天', 'Previous 7 days');
    if (diff < 30) return t('最近 30 天', 'Previous 30 days');
    return '${d.year}-${twoDigits(d.month)}';
  }

  Future<void> _editProfile(SettingsStore store) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final display = store.value.display;
    final name = TextEditingController(text: display.userName);
    var avatar = display.userAvatar;
    try {
      await showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetContext) => StatefulBuilder(
          builder: (context, setSheetState) => Padding(
            padding: EdgeInsets.fromLTRB(20, 8, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(t('个人资料', 'Profile'), style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 18),
                Row(
                  children: [
                    ClipOval(
                      child: AvatarView(value: avatar, fallback: name.text.isEmpty ? 'Mew' : name.text, size: 68),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: TextButton.icon(
                        onPressed: () async {
                          final picked = await Attachments.pickAvatar();
                          if (picked != null && context.mounted) setSheetState(() => avatar = picked);
                        },
                        icon: const Icon(Icons.photo_camera_back_outlined),
                        label: Text(t('更换头像', 'Change photo')),
                      ),
                    ),
                    IconButton(
                      tooltip: t('恢复默认头像', 'Use default avatar'),
                      onPressed: () => setSheetState(() => avatar = ''),
                      icon: const Icon(Icons.restart_alt_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: name,
                  autofocus: false,
                  textCapitalization: TextCapitalization.words,
                  maxLength: 40,
                  decoration: InputDecoration(labelText: t('昵称', 'Name'), prefixIcon: const Icon(Icons.badge_outlined)),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: () {
                    store.update(
                      (s) => s.copyWith(
                        display: s.display.copyWith(userName: name.text.trim(), userAvatar: avatar),
                      ),
                    );
                    Navigator.of(sheetContext).pop();
                  },
                  child: Text(t('保存', 'Save')),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      FocusManager.instance.primaryFocus?.unfocus();
      name.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final drawerSettings = context
        .select<
          SettingsStore,
          ({String assistantId, bool sortByCreation, String userName, String userAvatar, List<ChatFolder> folders})
        >((store) {
          final v = store.value;
          return (
            assistantId: v.currentAssistantId,
            sortByCreation: v.display.conversationSortByCreation,
            userName: v.display.userName,
            userAvatar: v.display.userAvatar,
            folders: v.chatFolders,
          );
        });
    final work = maybeWatchWorkState(context);
    if (work != null && _lastSyncedWorkMode != work.mode) {
      _lastSyncedWorkMode = work.mode;
      _browseMode = work.mode;
    }
    final effectiveMode = work == null ? AppWorkspaceMode.chat : (_browseMode ?? work.mode);
    final isWork = effectiveMode == AppWorkspaceMode.work;
    final reduceMotion = MewMotion.reduceMotion(context);
    final scheme = Theme.of(context).colorScheme;
    final current = app.chat.conversation.id;
    final folders = drawerSettings.folders.where((f) => f.assistantId == drawerSettings.assistantId).toList();
    if (_selectedFolderId != null && !folders.any((f) => f.id == _selectedFolderId)) {
      _selectedFolderId = null;
    }
    final list = app.conversations
        .where((c) => c.assistantId == drawerSettings.assistantId)
        .where((c) => c.folder == _selectedFolderId)
        .toList();
    list.sort((a, b) {
      final aDate = drawerSettings.sortByCreation ? a.createdAt : a.updatedAt;
      final bDate = drawerSettings.sortByCreation ? b.createdAt : b.updatedAt;
      return bDate.compareTo(aDate);
    });
    final pinned = list.where((c) => c.pinned).toList();
    final rest = list.where((c) => !c.pinned).toList();
    final groups = <String, List<ConversationSummary>>{};
    for (final c in rest) {
      groups.putIfAbsent(_bucket(drawerSettings.sortByCreation ? c.createdAt : c.updatedAt), () => []).add(c);
    }

    final items = <Widget>[];
    var idx = 0;
    if (pinned.isNotEmpty) {
      items.add(_Section(icon: Icons.push_pin_rounded, label: t('置顶', 'Pinned')));
      for (final c in pinned) {
        items.add(_tile(context, app, work, c, c.id == current, idx++));
      }
    }
    for (final g in groups.entries) {
      items.add(_Section(label: g.key));
      for (final c in g.value) {
        items.add(_tile(context, app, work, c, c.id == current, idx++));
      }
    }

    final topBanner = (work != null && isWork)
        ? KeyedSubtree(
            key: const ValueKey('drawer-top-work'),
            child: SidebarQuickNodeSwitcher(work: work, onClose: _close),
          )
        : const KeyedSubtree(key: ValueKey('drawer-top-chat'), child: SidebarTodayUsage());

    final bodyContent = (work != null && isWork)
        ? KeyedSubtree(
            key: const ValueKey('drawer-body-work'),
            child: WorkDrawerPanel(embedded: widget.embedded, onClose: _close),
          )
        : KeyedSubtree(
            key: const ValueKey('drawer-body-chat'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('chat-drawer-new-chat'),
                    style: FilledButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      minimumSize: const Size(0, 38),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () {
                      FocusManager.instance.primaryFocus?.unfocus();
                      work?.setMode(AppWorkspaceMode.chat);
                      app.newChat();
                      _close();
                    },
                    icon: const Icon(Icons.add_comment_outlined, size: 17),
                    label: Text(
                      t('新建聊天', 'New chat'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        height: 1.2,
                        leadingDistribution: TextLeadingDistribution.even,
                      ),
                    ),
                  ),
                ),
                SidebarChatToolbar(
                  folders: folders,
                  selectedFolderId: _selectedFolderId,
                  sortByCreation: drawerSettings.sortByCreation,
                  onNewFolder: () => _createFolder(app),
                  onSelectFolder: (id) {
                    setState(() => _selectedFolderId = id);
                    _scrollToTop();
                  },
                  onRenameFolder: (folder) => _renameFolder(app, folder),
                  onDeleteFolder: (folder) => _deleteFolder(app, folder),
                  onSortChanged: (created) {
                    context.read<SettingsStore>().update(
                      (s) => s.copyWith(display: s.display.copyWith(conversationSortByCreation: created)),
                    );
                    _scrollToTop();
                  },
                ),
                Expanded(
                  child: items.isEmpty
                      ? EmptyState(icon: Icons.forum_outlined, title: t('还没有对话', 'No chats yet'))
                      : ListView(
                          controller: _historyScroll,
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          children: items,
                        ),
                ),
                if (app.archivedConversations.isNotEmpty)
                  _buildArchivedChatsButton(context, app, work, app.archivedConversations.length),
                Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
                _AssistantHeader(onChanged: () => setState(() {})),
              ],
            ),
          );

    final content = SafeArea(
      right: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          UserProfileHeader(
            name: drawerSettings.userName,
            avatar: drawerSettings.userAvatar,
            onTap: () => _editProfile(context.read<SettingsStore>()),
          ),
          SidebarReleaseNotice(releaseUpdate: widget.releaseUpdate),
          if (reduceMotion)
            topBanner
          else
            AnimatedSize(
              duration: MewMotion.duration(context, MewMotion.fast),
              curve: MewMotion.decelerate,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: MewMotion.duration(context, MewMotion.fast),
                reverseDuration: MewMotion.duration(context, MewMotion.fast),
                switchInCurve: MewMotion.decelerate,
                switchOutCurve: MewMotion.exit,
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  alignment: Alignment.topCenter,
                  children: [
                    for (final prev in previousChildren) IgnorePointer(child: prev),
                    ?currentChild,
                  ],
                ),
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(begin: const Offset(0, -0.08), end: Offset.zero).animate(animation),
                    child: child,
                  ),
                ),
                child: topBanner,
              ),
            ),
          if (work != null)
            SidebarModeToggle(
              mode: effectiveMode,
              runningCount: work.runningSessionCount,
              pendingApprovals: work.totalPendingApprovals,
              unreadCompletedCount: work.unreadCompletedSessionCount,
              onChanged: (next) {
                FocusManager.instance.primaryFocus?.unfocus();
                if (_browseMode == next) return;
                setState(() => _browseMode = next);
              },
            ),
          Expanded(
            child: reduceMotion
                ? bodyContent
                : ClipRect(
                    child: AnimatedSwitcher(
                      duration: MewMotion.duration(context, MewMotion.standard),
                      reverseDuration: MewMotion.duration(context, MewMotion.fast),
                      switchInCurve: MewMotion.decelerate,
                      switchOutCurve: Curves.easeInCubic,
                      layoutBuilder: (currentChild, previousChildren) => Stack(
                        fit: StackFit.expand,
                        children: [
                          for (final prev in previousChildren) IgnorePointer(child: prev),
                          ?currentChild,
                        ],
                      ),
                      transitionBuilder: (child, animation) {
                        final childIsWork = child.key == const ValueKey('drawer-body-work');
                        final slide = Tween<Offset>(
                          begin: Offset(childIsWork ? 0.16 : -0.16, 0),
                          end: Offset.zero,
                        ).animate(animation);
                        return FadeTransition(
                          opacity: animation,
                          child: SlideTransition(position: slide, child: child),
                        );
                      },
                      child: bodyContent,
                    ),
                  ),
          ),
          SidebarBottomActions(onNavigate: _navigate, bookmarksCount: app.bookmarkedCount),
        ],
      ),
    );
    final mew = MewThemeColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final gradientSurface = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.035 : 0.018), scheme.surface),
            scheme.surface,
            Color.alphaBlend(scheme.surfaceContainerLow.withValues(alpha: dark ? 0.75 : 0.65), scheme.surface),
          ],
        ),
      ),
      child: content,
    );
    if (widget.embedded) {
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            right: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92), width: 0.9),
          ),
        ),
        child: Material(color: Colors.transparent, child: gradientSurface),
      );
    }
    return Drawer(
      width: 316,
      backgroundColor: Colors.transparent,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.horizontal(right: Radius.circular(MewRadius.lg))),
      child: Material(color: scheme.surface, child: gradientSurface),
    );
  }

  Widget _tile(
    BuildContext context,
    AppState app,
    WorkAppState? work,
    ConversationSummary c,
    bool selected,
    int index,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final highlighted = _menuOpenId == c.id;
    final title = c.title.isEmpty ? (c.preview.isEmpty ? t('新对话', 'New chat') : c.preview) : c.title;
    final tileColor = highlighted
        ? scheme.primaryContainer.withValues(alpha: dark ? 0.65 : 0.78)
        : selected
        ? scheme.secondaryContainer
        : Colors.transparent;
    return EntranceFx(
      key: ValueKey('conv-${c.id}'),
      index: index,
      dy: 8,
      child: Dismissible(
        key: ValueKey('dismiss-${c.id}'),
        direction: DismissDirection.endToStart,
        confirmDismiss: (_) => confirm(context, t('删除这个对话？', 'Delete this chat?'), destructive: true),
        onDismissed: (_) => app.deleteConversation(c.id),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 20),
          margin: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: MewRadius.rPill),
          child: Icon(Icons.delete_outline_rounded, color: scheme.onErrorContainer),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          // Keep the ink on the scrolling row, inside the viewport's clip,
          // instead of painting splashes on the shared drawer Material.
          child: Builder(
            builder: (rowContext) => Material(
              color: tileColor,
              shape: RoundedRectangleBorder(
                borderRadius: MewRadius.rPill,
                side: highlighted
                    ? BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1.2)
                    : BorderSide.none,
              ),
              clipBehavior: Clip.antiAlias,
              child: GestureDetector(
                onSecondaryTapUp: (_) => unawaited(_convMenu(rowContext, app, c)),
                child: ListTile(
                  dense: true,
                  visualDensity: const VisualDensity(vertical: -2),
                  minVerticalPadding: 2,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  title: Row(
                    children: [
                      if (selected) ...[
                        Container(
                          width: 6,
                          height: 6,
                          margin: const EdgeInsets.only(right: 8),
                          decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
                        ),
                      ],
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: (selected || highlighted) ? FontWeight.w700 : FontWeight.w500,
                            fontSize: 13.8,
                            color: highlighted ? scheme.onPrimaryContainer : null,
                          ),
                        ),
                      ),
                      if (app.isGenerating(c.id)) ...[
                        const SizedBox(width: 8),
                        SizedBox(
                          key: ValueKey('conversation-generating-${c.id}'),
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        ),
                      ],
                    ],
                  ),
                  onTap: () {
                    FocusManager.instance.primaryFocus?.unfocus();
                    work?.setMode(AppWorkspaceMode.chat);
                    app.openConversation(c.id);
                    _close();
                  },
                  onLongPress: () => unawaited(_convMenu(rowContext, app, c)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _convMenu(BuildContext rowContext, AppState app, ConversationSummary c) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(rowContext);
    setState(() => _menuOpenId = c.id);
    _ConvMenuAction? action;
    try {
      action = await showAnchoredPopoverMenu<_ConvMenuAction>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('sidebar-conv-popover'),
        actions: [
          CompactPopoverAction(
            key: const ValueKey('conv-action-pin'),
            value: _ConvMenuAction.pin,
            icon: c.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
            label: c.pinned ? MewL10n.unpinAction : MewL10n.pinAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('conv-action-rename'),
            value: _ConvMenuAction.rename,
            icon: Icons.drive_file_rename_outline_rounded,
            label: MewL10n.renameAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('conv-action-branch'),
            value: _ConvMenuAction.branch,
            icon: Icons.call_split_rounded,
            label: MewL10n.branchConversation,
          ),
          CompactPopoverAction(
            key: const ValueKey('conv-action-move'),
            value: _ConvMenuAction.move,
            icon: Icons.drive_file_move_outlined,
            label: MewL10n.moveToFolderAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('conv-action-archive'),
            value: _ConvMenuAction.archive,
            icon: Icons.archive_outlined,
            label: t('归档', 'Archive'),
          ),
          CompactPopoverAction(
            key: const ValueKey('conv-action-delete'),
            value: _ConvMenuAction.delete,
            icon: Icons.delete_outline_rounded,
            label: MewL10n.deleteAction,
            destructive: true,
            dividerBefore: true,
          ),
        ],
      );
    } finally {
      if (mounted && _menuOpenId == c.id) {
        setState(() => _menuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _ConvMenuAction.pin:
        await app.togglePin(c.id, !c.pinned);
      case _ConvMenuAction.rename:
        final v = await promptText(context, t('重命名对话', 'Rename chat'), initial: c.title);
        if (v != null && mounted) await app.renameConversation(c.id, v.trim());
      case _ConvMenuAction.branch:
        final branched = await app.branchConversation(c.id);
        if (branched != null && mounted) {
          _close();
          toast(context, MewL10n.branchCreated);
        }
      case _ConvMenuAction.move:
        await _moveToFolder(app, c, anchorRect: anchorRect);
      case _ConvMenuAction.archive:
        await app.archiveConversation(c.id);
        if (mounted) {
          toast(context, t('已归档对话', 'Conversation archived'));
        }
      case _ConvMenuAction.delete:
        if (await confirm(context, t('删除这个对话？', 'Delete this chat?'), destructive: true)) {
          await app.deleteConversation(c.id);
        }
    }
  }

  Widget _buildArchivedChatsButton(BuildContext context, AppState app, WorkAppState? work, int count) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
      child: Material(
        color: Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.06 : 0.03), mew.cardSurface),
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rSm,
          side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('chat-drawer-archived-btn'),
          onTap: () => unawaited(_showArchivedChatsSheet(context, app, work)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8.5),
            child: Row(
              children: [
                Icon(Icons.archive_outlined, size: 16.5, color: scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t('已归档对话 ($count)', 'Archived chats ($count)'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 17, color: scheme.onSurfaceVariant.withValues(alpha: 0.72)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showArchivedChatsSheet(BuildContext context, AppState app, WorkAppState? work) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final mew = MewThemeColors.of(context);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: mew.elevatedSurface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(MewRadius.sheet))),
      builder: (sheetCtx) => ListenableBuilder(
        listenable: app,
        builder: (ctx, _) {
          final theme = Theme.of(ctx);
          final scheme = theme.colorScheme;
          final archived = app.archivedConversations;
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.78),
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
                          t('已归档对话 (${archived.length})', 'Archived chats (${archived.length})'),
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ),
                      IconButton(
                        tooltip: t('关闭', 'Close'),
                        onPressed: () => Navigator.of(sheetCtx).pop(),
                        icon: const Icon(Icons.close_rounded, size: 20),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (archived.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: EmptyState(icon: Icons.inbox_outlined, title: t('暂无已归档对话', 'No archived chats')),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: archived.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (itemCtx, idx) {
                          final c = archived[idx];
                          final title = c.title.isEmpty
                              ? (c.preview.isEmpty ? t('新对话', 'New chat') : c.preview)
                              : c.title;
                          return Material(
                            color: mew.cardSurface,
                            shape: RoundedRectangleBorder(
                              borderRadius: MewRadius.rMd,
                              side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.8),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
                              title: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                formatDateTime(c.updatedAt),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              onTap: () {
                                Navigator.of(sheetCtx).pop();
                                work?.setMode(AppWorkspaceMode.chat);
                                app.openConversation(c.id);
                                _close();
                              },
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TextButton.icon(
                                    key: ValueKey('chat-unarchive-${c.id}'),
                                    style: TextButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 8),
                                    ),
                                    onPressed: () async {
                                      await app.unarchiveConversation(c.id);
                                      if (ctx.mounted) {
                                        toast(ctx, t('已取消归档', 'Conversation restored'));
                                      }
                                    },
                                    icon: const Icon(Icons.unarchive_outlined, size: 16),
                                    label: Text(t('取消归档', 'Unarchive'), style: const TextStyle(fontSize: 12)),
                                  ),
                                  IconButton(
                                    key: ValueKey('chat-archived-delete-${c.id}'),
                                    tooltip: t('永久删除', 'Delete permanently'),
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () async {
                                      if (await confirm(
                                        ctx,
                                        t('永久删除这个对话？此操作不可恢复。', 'Permanently delete this chat?'),
                                        destructive: true,
                                      )) {
                                        await app.deleteConversation(c.id);
                                      }
                                    },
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
        },
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.label, this.icon});
  final String label;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.labelMedium
        ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700, letterSpacing: 0.2, height: 1.2);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (icon != null) ...[Icon(icon, size: 13, color: scheme.primary), const SizedBox(width: 5)],
          Expanded(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
          ),
        ],
      ),
    );
  }
}

class _AssistantHeader extends StatefulWidget {
  const _AssistantHeader({required this.onChanged});
  final VoidCallback onChanged;

  @override
  State<_AssistantHeader> createState() => _AssistantHeaderState();
}

class _AssistantHeaderState extends State<_AssistantHeader> {
  bool _open = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final app = context.read<AppState>();
    final a = context.select<SettingsStore, Assistant>((st) => st.value.currentAssistant);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final bg = _open
        ? mew.accentSoft.withValues(alpha: dark ? 0.90 : 0.96)
        : Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.05 : 0.025), scheme.surfaceContainerLow);
    final borderColor = _open
        ? scheme.primary.withValues(alpha: dark ? 0.45 : 0.34)
        : scheme.outlineVariant.withValues(alpha: 0.65);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      child: Builder(
        builder: (triggerContext) => AnimatedScale(
          scale: _pressed ? 0.985 : 1.0,
          duration: MewMotion.duration(context, MewMotion.instant),
          curve: MewMotion.decelerate,
          child: DecoratedBox(
            decoration: BoxDecoration(borderRadius: MewRadius.rMd, boxShadow: _open ? MewShadows.soft(context) : null),
            child: Material(
              color: Colors.transparent,
              borderRadius: MewRadius.rMd,
              clipBehavior: Clip.antiAlias,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color.alphaBlend(Colors.white.withValues(alpha: dark ? 0.04 : 0.42), bg),
                      bg,
                    ],
                  ),
                  borderRadius: MewRadius.rMd,
                  border: Border.all(color: borderColor, width: _open ? 1.0 : 0.85),
                ),
                child: InkWell(
                  key: const ValueKey('sidebar-current-assistant'),
                  hoverColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.05),
                  onHighlightChanged: (v) {
                    if (_pressed != v) setState(() => _pressed = v);
                  },
                  onTap: () => unawaited(_pick(triggerContext, context.read<SettingsStore>(), app)),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _open
                                  ? scheme.primary.withValues(alpha: dark ? 0.7 : 0.55)
                                  : scheme.primary.withValues(alpha: 0.25),
                              width: _open ? 1.4 : 1.0,
                            ),
                          ),
                          child: ClipOval(
                            child: AvatarView(value: a.avatar, fallback: a.name, size: 34),
                          ),
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                a.name.trim().isEmpty ? 'MewBot' : a.name.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600, height: 1.2),
                              ),
                              const SizedBox(height: 1.5),
                              Text(
                                t('切换助手', 'Switch assistant'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.2,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: _open
                                ? scheme.primary.withValues(alpha: dark ? 0.22 : 0.14)
                                : mew.accentSoft.withValues(alpha: dark ? 0.75 : 0.9),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _open
                                  ? scheme.primary.withValues(alpha: 0.32)
                                  : mew.cardBorder.withValues(alpha: 0.72),
                              width: 0.75,
                            ),
                          ),
                          child: AnimatedRotation(
                            turns: _open ? 0.5 : 0.0,
                            duration: MewMotion.duration(context, MewMotion.fast),
                            curve: MewMotion.decelerate,
                            child: Icon(
                              Icons.keyboard_arrow_up_rounded,
                              size: 18,
                              color: _open ? scheme.primary : scheme.onSurfaceVariant,
                            ),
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
      ),
    );
  }

  Future<void> _pick(BuildContext triggerContext, SettingsStore store, AppState app) async {
    if (_open) return;
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.selectionClick());
    final anchorRect = anchorRectOf(triggerContext);
    setState(() => _open = true);
    AssistantPickerResult? result;
    try {
      result = await showAssistantPickerPopover(
        context,
        anchorRect: anchorRect,
        assistants: store.value.assistants,
        currentAssistantId: store.value.currentAssistantId,
      );
    } finally {
      if (mounted) setState(() => _open = false);
    }
    if (!mounted || result == null) return;
    switch (result) {
      case AssistantPicked(:final assistant):
        if (assistant.id != store.value.currentAssistantId) {
          app.newChat(assistantId: assistant.id);
          widget.onChanged();
        }
      case ManageAssistantsRequested():
        unawaited(Navigator.of(context).pushNamed('/assistants'));
    }
  }
}
