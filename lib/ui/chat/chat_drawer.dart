import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/attachments.dart';
import '../../core/i18n.dart';
import '../../core/release_update.dart';
import '../../core/util.dart';
import '../../data/chat_folder.dart';
import '../../data/database.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'bookmarks_page.dart';
import 'compact_popover.dart';
import 'profile_header.dart';
import 'sidebar_widgets.dart';

enum _ConvMenuAction { pin, rename, branch, move, delete }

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
      _historyScroll.animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic);
    }
  }

  void _navigate(String route) {
    _close();
    if (route == '/favorites') {
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const BookmarksPage()));
      return;
    }
    Navigator.of(context).pushNamed(route);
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
    final s = context.watch<SettingsStore>().value;
    final scheme = Theme.of(context).colorScheme;
    final current = app.chat.conversation.id;
    final folders = s.chatFolders.where((f) => f.assistantId == s.currentAssistantId).toList();
    if (_selectedFolderId != null && !folders.any((f) => f.id == _selectedFolderId)) {
      _selectedFolderId = null;
    }
    final list = app.conversations
        .where((c) => c.assistantId == s.currentAssistantId)
        .where((c) => c.folder == _selectedFolderId)
        .toList();
    list.sort((a, b) {
      final aDate = s.display.conversationSortByCreation ? a.createdAt : a.updatedAt;
      final bDate = s.display.conversationSortByCreation ? b.createdAt : b.updatedAt;
      return bDate.compareTo(aDate);
    });
    final pinned = list.where((c) => c.pinned).toList();
    final rest = list.where((c) => !c.pinned).toList();
    final groups = <String, List<ConversationSummary>>{};
    for (final c in rest) {
      groups.putIfAbsent(_bucket(s.display.conversationSortByCreation ? c.createdAt : c.updatedAt), () => []).add(c);
    }

    final items = <Widget>[];
    var idx = 0;
    if (pinned.isNotEmpty) {
      items.add(_Section(icon: Icons.push_pin_rounded, label: t('置顶', 'Pinned')));
      for (final c in pinned) {
        items.add(_tile(context, app, c, c.id == current, idx++));
      }
    }
    for (final g in groups.entries) {
      items.add(_Section(label: g.key));
      for (final c in g.value) {
        items.add(_tile(context, app, c, c.id == current, idx++));
      }
    }

    final content = SafeArea(
      right: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          UserProfileHeader(
            name: s.display.userName,
            avatar: s.display.userAvatar,
            onTap: () => _editProfile(context.read<SettingsStore>()),
          ),
          SidebarReleaseNotice(releaseUpdate: widget.releaseUpdate),
          const SidebarTodayUsage(),
          SidebarChatToolbar(
            folders: folders,
            selectedFolderId: _selectedFolderId,
            sortByCreation: s.display.conversationSortByCreation,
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
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    children: items,
                  ),
          ),
          Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
          _AssistantHeader(onChanged: () => setState(() {})),
          SidebarBottomActions(onNavigate: _navigate, bookmarksCount: app.bookmarkedCount),
        ],
      ),
    );
    if (widget.embedded) return Material(color: scheme.surface, child: content);
    return Drawer(
      width: 316,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.horizontal(right: Radius.circular(MewRadius.lg))),
      child: content,
    );
  }

  Widget _tile(BuildContext context, AppState app, ConversationSummary c, bool selected, int index) {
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
              child: ListTile(
                dense: true,
                visualDensity: const VisualDensity(vertical: -2),
                minVerticalPadding: 2,
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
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
                  app.openConversation(c.id);
                  _close();
                },
                onLongPress: () => unawaited(_convMenu(rowContext, app, c)),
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
      case _ConvMenuAction.delete:
        if (await confirm(context, t('删除这个对话？', 'Delete this chat?'), destructive: true)) {
          await app.deleteConversation(c.id);
        }
    }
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
        ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700, letterSpacing: 0.2);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 11, 14, 4),
      child: Row(
        children: [
          if (icon != null) ...[Icon(icon, size: 13, color: scheme.primary), const SizedBox(width: 5)],
          Text(label, style: style),
        ],
      ),
    );
  }
}

class _AssistantHeader extends StatelessWidget {
  const _AssistantHeader({required this.onChanged});
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final app = context.read<AppState>();
    final s = store.value;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final a = s.currentAssistant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      child: Material(
        color: Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.05 : 0.025), scheme.surfaceContainerLow),
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rMd,
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.65), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('sidebar-current-assistant'),
          onTap: () => _pick(context, store, app),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
            child: Row(
              children: [
                AvatarView(value: a.avatar, fallback: a.name, size: 34),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        a.name.isEmpty ? 'MewBot' : a.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      Text(
                        t('切换助手', 'Switch assistant'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.unfold_more_rounded, size: 18, color: scheme.onSurfaceVariant),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _pick(BuildContext context, SettingsStore store, AppState app) {
    FocusManager.instance.primaryFocus?.unfocus();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) {
        final list = store.value.assistants;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 16),
            children: [
              for (var i = 0; i < list.length; i++)
                EntranceFx(
                  index: i,
                  child: ListTile(
                    leading: AvatarView(value: list[i].avatar, fallback: list[i].name),
                    title: Text(list[i].name.isEmpty ? 'MewBot' : list[i].name),
                    subtitle: list[i].systemPrompt.isEmpty
                        ? null
                        : Text(list[i].systemPrompt, maxLines: 1, overflow: TextOverflow.ellipsis),
                    selected: list[i].id == store.value.currentAssistantId,
                    onTap: () {
                      Navigator.pop(ctx);
                      app.newChat(assistantId: list[i].id);
                      onChanged();
                    },
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.manage_accounts_outlined),
                title: Text(t('管理助手', 'Manage assistants')),
                onTap: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).pushNamed('/assistants');
                },
              ),
            ],
          ),
        );
      },
    );
  }
}
