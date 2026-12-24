import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/conversation.dart';
import '../../data/database.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../chat/bookmarks_page.dart';
import '../chat/compact_popover.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

enum _HistoryAction { pin, rename, branch, delete }

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  final Map<String, Conversation> _undoSnapshots = {};
  String? _menuOpenId;

  List<ConversationSummary> _conversations(AppState app, String assistantId) {
    final result = app.conversations.where((item) => item.assistantId == assistantId).toList();
    result.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    return result;
  }

  Future<void> _deleteAll(AppState app, List<ConversationSummary> conversations) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!await confirm(
      context,
      t('清理当前助手的聊天记录？', 'Delete this assistant’s chats?'),
      message: t('已置顶的聊天会保留。此操作无法撤销。', 'Pinned chats will be kept. This cannot be undone.'),
      ok: t('清理', 'Delete'),
      destructive: true,
    )) {
      return;
    }
    for (final conversation in conversations.where((item) => !item.pinned).toList()) {
      await app.deleteConversation(conversation.id);
    }
  }

  Future<void> _captureForUndo(AppState app, ConversationSummary item) async {
    final active = app.chat.conversation;
    final conversation = active.id == item.id ? active : await app.db.getConversation(item.id);
    if (conversation != null) _undoSnapshots[item.id] = conversation;
  }

  Future<void> _delete(AppState app, ConversationSummary item) async {
    await app.deleteConversation(item.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t('已删除聊天', 'Chat deleted')),
        action: SnackBarAction(
          label: t('撤销', 'Undo'),
          onPressed: () {
            final snapshot = _undoSnapshots.remove(item.id);
            if (snapshot != null) unawaited(_restore(app, snapshot));
          },
        ),
      ),
    );
  }

  Future<void> _restore(AppState app, Conversation conversation) async {
    await app.db.saveConversation(conversation);
    await app.refreshList();
  }

  Future<bool> _confirmDelete(AppState app, ConversationSummary item) async {
    await _captureForUndo(app, item);
    return true;
  }

  Future<void> _branch(AppState app, ConversationSummary item) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final branched = await app.branchConversation(item.id);
    if (branched != null && mounted) {
      toast(context, MewL10n.branchCreated);
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _openRowMenu(BuildContext rowContext, AppState app, ConversationSummary item) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(rowContext);
    setState(() => _menuOpenId = item.id);
    _HistoryAction? action;
    try {
      action = await showAnchoredPopoverMenu<_HistoryAction>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('history-conv-popover'),
        actions: [
          CompactPopoverAction(
            value: _HistoryAction.pin,
            icon: item.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
            label: item.pinned ? MewL10n.unpinAction : MewL10n.pinAction,
          ),
          CompactPopoverAction(
            value: _HistoryAction.rename,
            icon: Icons.drive_file_rename_outline_rounded,
            label: MewL10n.renameAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('history-action-branch'),
            value: _HistoryAction.branch,
            icon: Icons.call_split_rounded,
            label: MewL10n.branchConversation,
          ),
          CompactPopoverAction(
            value: _HistoryAction.delete,
            icon: Icons.delete_outline_rounded,
            label: MewL10n.deleteAction,
            destructive: true,
            dividerBefore: true,
          ),
        ],
      );
    } finally {
      if (mounted && _menuOpenId == item.id) {
        setState(() => _menuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _HistoryAction.pin:
        await app.togglePin(item.id, !item.pinned);
      case _HistoryAction.rename:
        final v = await promptText(context, t('重命名对话', 'Rename chat'), initial: item.title);
        if (v != null && mounted) await app.renameConversation(item.id, v.trim());
      case _HistoryAction.branch:
        await _branch(app, item);
      case _HistoryAction.delete:
        await _captureForUndo(app, item);
        await _delete(app, item);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final assistantId = context.watch<SettingsStore>().value.currentAssistantId;
    final conversations = _conversations(app, assistantId);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('聊天历史', 'Chat history')),
        actions: [
          IconButton(
            key: const ValueKey('history-bookmarks'),
            tooltip: MewL10n.bookmarksTitle,
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const BookmarksPage()));
            },
            icon: const Icon(Icons.bookmarks_outlined),
          ),
          IconButton(
            key: const ValueKey('history-search-messages'),
            tooltip: t('搜索消息', 'Search messages'),
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              Navigator.of(context).pushNamed('/search');
            },
            icon: const Icon(Icons.travel_explore_rounded),
          ),
          IconButton(
            key: const ValueKey('history-delete-all'),
            tooltip: t('清理未置顶聊天', 'Delete unpinned chats'),
            onPressed: conversations.any((item) => !item.pinned) ? () => _deleteAll(app, conversations) : null,
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
      body: conversations.isEmpty
          ? EmptyState(icon: Icons.forum_outlined, title: t('还没有聊天记录', 'No chat history'))
          : ListView.separated(
              key: const ValueKey('history-conversation-list'),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              itemCount: conversations.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, index) => _tile(context, app, conversations[index], scheme, index),
            ),
    );
  }

  Widget _tile(BuildContext context, AppState app, ConversationSummary item, ColorScheme scheme, int index) {
    final title = item.title.trim().isEmpty
        ? (item.preview.trim().isEmpty ? t('新对话', 'New chat') : item.preview.trim())
        : item.title.trim();
    final highlighted = _menuOpenId == item.id;
    return EntranceFx(
      index: index,
      dy: 8,
      child: Dismissible(
        key: ValueKey('history-dismiss-${item.id}'),
        direction: DismissDirection.endToStart,
        confirmDismiss: (_) => _confirmDelete(app, item),
        onDismissed: (_) => unawaited(_delete(app, item)),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 20),
          decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: MewRadius.rMd),
          child: Icon(Icons.delete_outline_rounded, color: scheme.onErrorContainer),
        ),
        child: Builder(
          builder: (rowContext) => Card(
            key: ValueKey('history-item-${item.id}'),
            margin: EdgeInsets.zero,
            color: highlighted ? scheme.primaryContainer.withValues(alpha: 0.6) : scheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: MewRadius.rMd,
              side: BorderSide(
                color: highlighted
                    ? scheme.primary.withValues(alpha: 0.55)
                    : scheme.outlineVariant.withValues(alpha: 0.72),
                width: highlighted ? 1.2 : 0.8,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () async {
                FocusManager.instance.primaryFocus?.unfocus();
                await app.openConversation(item.id);
                if (context.mounted) Navigator.of(context).pop();
              },
              onLongPress: () => unawaited(_openRowMenu(rowContext, app, item)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                              if (app.isGenerating(item.id)) ...[
                                const SizedBox(width: 8),
                                SizedBox(
                                  key: ValueKey('history-generating-${item.id}'),
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            formatDateTime(item.createdAt),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: ValueKey('history-branch-${item.id}'),
                      tooltip: t('复制分支', 'Branch chat'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => unawaited(_branch(app, item)),
                      icon: Icon(Icons.call_split_rounded, size: 19, color: scheme.onSurfaceVariant),
                    ),
                    IconButton(
                      key: ValueKey('history-pin-${item.id}'),
                      tooltip: item.pinned ? t('取消置顶', 'Unpin chat') : t('置顶', 'Pin chat'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => app.togglePin(item.id, !item.pinned),
                      icon: Icon(
                        item.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                        size: 19,
                        color: item.pinned ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
