import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../ai/message.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/database.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// Lush large-R browser for starred/bookmarked messages across conversations.
/// Supports search, one-tap copy, unbookmarking, and jumping straight back to
/// the original conversation & message node.
class BookmarksPage extends StatefulWidget {
  const BookmarksPage({super.key});

  @override
  State<BookmarksPage> createState() => _BookmarksPageState();
}

class _BookmarksPageState extends State<BookmarksPage> {
  final _search = TextEditingController();
  List<BookmarkedMessageEntry>? _items;
  String _query = '';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    final items = await app.listBookmarkedMessages(query: _query);
    if (mounted) setState(() => _items = items);
  }

  Future<void> _unbookmark(BookmarkedMessageEntry entry) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final app = context.read<AppState>();
    await app.removeBookmarkByMessageId(entry.conversationId, entry.message.id);
    if (!mounted) return;
    setState(() {
      _items = _items?.where((e) => e.message.id != entry.message.id).toList();
    });
    toast(context, MewL10n.unbookmarkedToast);
  }

  Future<void> _jumpTo(BookmarkedMessageEntry entry) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final app = context.read<AppState>();
    await app.openConversationAtMessage(
      entry.conversationId,
      nodeId: entry.nodeId.isEmpty ? null : entry.nodeId,
      messageId: entry.message.id,
    );
    if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final items = _items;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Flexible(child: Text(MewL10n.bookmarksTitle, overflow: TextOverflow.ellipsis)),
            if (items != null && items.isNotEmpty) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(color: mew.accentSoft, borderRadius: MewRadius.rPill),
                child: Text(
                  MewL10n.bookmarksCount(items.length),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: TextField(
              key: const ValueKey('bookmarks-search'),
              controller: _search,
              autofocus: false,
              onChanged: (value) {
                setState(() => _query = value);
                unawaited(_load());
              },
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded),
                hintText: t('搜索收藏的消息或对话标题', 'Search bookmarked messages or titles'),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          _search.clear();
                          setState(() => _query = '');
                          unawaited(_load());
                        },
                      ),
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
              ),
            ),
          ),
          Expanded(
            child: items == null
                ? const Center(child: CircularProgressIndicator())
                : items.isEmpty
                ? EmptyState(
                    icon: Icons.bookmark_border_rounded,
                    title: _query.trim().isEmpty ? MewL10n.bookmarksEmpty : t('没有找到匹配的收藏', 'No matching bookmarks'),
                    subtitle: _query.trim().isEmpty ? MewL10n.bookmarksEmptyHint : null,
                  )
                : ListView.separated(
                    key: const ValueKey('bookmarks-list'),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 24 + MediaQuery.paddingOf(context).bottom),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) => EntranceFx(
                      index: index,
                      dy: 8,
                      child: _BookmarkCard(
                        entry: items[index],
                        onJump: () => _jumpTo(items[index]),
                        onCopy: () => copyText(context, items[index].message.text),
                        onRemove: () => _unbookmark(items[index]),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _BookmarkCard extends StatelessWidget {
  const _BookmarkCard({required this.entry, required this.onJump, required this.onCopy, required this.onRemove});

  final BookmarkedMessageEntry entry;
  final VoidCallback onJump;
  final VoidCallback onCopy;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final isUser = entry.message.role == Role.user;
    final title = entry.conversationTitle.trim().isEmpty ? t('对话', 'Chat') : entry.conversationTitle.trim();
    final roleLabel = isUser
        ? t('我', 'You')
        : (entry.message.modelName?.trim().isNotEmpty == true ? entry.message.modelName!.trim() : 'MewBot');
    final preview = entry.message.text.trim().isEmpty
        ? t('[非文本消息]', '[Attachment message]')
        : entry.message.text.trim();

    return Material(
      key: ValueKey('bookmark-card-${entry.message.id}'),
      color: mew.cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: MewRadius.rMd,
        side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.88), width: 0.85),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onJump,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: isUser ? scheme.secondaryContainer : mew.accentSoft,
                      borderRadius: MewRadius.rPill,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isUser ? Icons.person_outline_rounded : Icons.auto_awesome_rounded,
                          size: 13,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          roleLabel,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    formatDateTime(entry.bookmarkedAt),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                preview,
                maxLines: 5,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  _CardPillAction(
                    key: ValueKey('bookmark-jump-${entry.message.id}'),
                    icon: Icons.open_in_new_rounded,
                    label: MewL10n.jumpToMessage,
                    primary: true,
                    onTap: onJump,
                  ),
                  const SizedBox(width: 8),
                  _CardPillAction(
                    key: ValueKey('bookmark-copy-${entry.message.id}'),
                    icon: Icons.copy_rounded,
                    label: t('复制', 'Copy'),
                    onTap: onCopy,
                  ),
                  const Spacer(),
                  IconButton(
                    key: ValueKey('bookmark-remove-${entry.message.id}'),
                    tooltip: MewL10n.unbookmarkAction,
                    visualDensity: VisualDensity.compact,
                    onPressed: onRemove,
                    icon: Icon(Icons.bookmark_rounded, size: 20, color: scheme.primary),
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

class _CardPillAction extends StatelessWidget {
  const _CardPillAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Pressable(
      onTap: onTap,
      scale: 0.95,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: primary ? mew.accentSoft : scheme.surfaceContainerHigh.withValues(alpha: 0.8),
          borderRadius: MewRadius.rPill,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: primary ? scheme.primary : scheme.onSurfaceVariant),
            const SizedBox(width: 5),
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: primary ? scheme.primary : scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
