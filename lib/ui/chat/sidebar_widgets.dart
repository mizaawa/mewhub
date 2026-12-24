import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n.dart';
import '../../core/release_update.dart';
import '../../data/chat_folder.dart';
import '../../data/usage_statistics.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import 'compact_popover.dart';

/// A compact update card in the gap between the profile and today's usage.
class SidebarReleaseNotice extends StatefulWidget {
  const SidebarReleaseNotice({super.key, this.releaseUpdate});

  /// Allows a deterministic release result in widget tests.
  final Future<ReleaseUpdate?>? releaseUpdate;

  @override
  State<SidebarReleaseNotice> createState() => _SidebarReleaseNoticeState();
}

class _SidebarReleaseNoticeState extends State<SidebarReleaseNotice> {
  late Future<ReleaseUpdate?> _future;

  @override
  void initState() {
    super.initState();
    _future = widget.releaseUpdate ?? checkForReleaseUpdate();
  }

  @override
  void didUpdateWidget(SidebarReleaseNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.releaseUpdate != oldWidget.releaseUpdate) {
      _future = widget.releaseUpdate ?? checkForReleaseUpdate();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ReleaseUpdate?>(
    future: _future,
    builder: (context, snapshot) {
      final update = snapshot.data;
      if (update == null) return const SizedBox.shrink();
      final scheme = Theme.of(context).colorScheme;
      final version = update.version.startsWith('v') ? update.version : 'v${update.version}';
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
        child: Material(
          color: scheme.secondaryContainer,
          shape: RoundedRectangleBorder(
            borderRadius: MewRadius.rMd,
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.22), width: 0.8),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('release-update-notice'),
            borderRadius: MewRadius.rMd,
            onTap: () async {
              try {
                await launchUrl(update.url, mode: LaunchMode.externalApplication);
              } catch (_) {
                // Keep the drawer usable if no browser is available.
              }
            },
            child: SizedBox(
              height: 52,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    Icon(Icons.new_releases_rounded, size: 20, color: scheme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        t('有新版本 $version', 'New version $version'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSecondaryContainer),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      t('查看', 'View'),
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: 2),
                    Icon(Icons.chevron_right_rounded, size: 17, color: scheme.primary),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class SidebarQuickLinks extends StatelessWidget {
  const SidebarQuickLinks({
    super.key,
    required this.searchOpen,
    required this.onHistory,
    required this.onSearch,
    required this.onImages,
    required this.onTranslate,
  });

  final bool searchOpen;
  final VoidCallback onHistory;
  final VoidCallback onSearch;
  final VoidCallback onImages;
  final VoidCallback onTranslate;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      _link(
        context,
        key: const ValueKey('sidebar-history'),
        icon: Icons.history_rounded,
        label: t('聊天历史', 'Chat history'),
        onTap: onHistory,
        trailing: IconButton(
          key: const ValueKey('sidebar-history-search'),
          tooltip: searchOpen ? t('关闭搜索', 'Close search') : t('搜索对话', 'Search chats'),
          onPressed: onSearch,
          icon: Icon(searchOpen ? Icons.close_rounded : Icons.search_rounded),
        ),
      ),
      _link(
        context,
        key: const ValueKey('sidebar-media'),
        icon: Icons.photo_library_outlined,
        label: t('媒体创作', 'Media creation'),
        onTap: onImages,
      ),
      _link(
        context,
        key: const ValueKey('sidebar-translate'),
        icon: Icons.translate_rounded,
        label: t('AI 翻译', 'AI translation'),
        onTap: onTranslate,
      ),
    ],
  );

  Widget _link(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Widget? trailing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 1),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: key,
          borderRadius: MewRadius.rPill,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
            child: Row(
              children: [
                Icon(icon, size: 22, color: scheme.onSurface),
                const SizedBox(width: 14),
                Expanded(child: Text(label, style: Theme.of(context).textTheme.titleMedium)),
                ?trailing,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SidebarTodayUsage extends StatefulWidget {
  const SidebarTodayUsage({super.key});

  @override
  State<SidebarTodayUsage> createState() => _SidebarTodayUsageState();
}

class _SidebarTodayUsageState extends State<SidebarTodayUsage> {
  Future<List<Map<String, Object?>>>? _future;
  int _revision = -1;

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (_future == null || _revision != app.listRevision.value) {
      _revision = app.listRevision.value;
      _future = app.db.usageByDay(days: 1);
    }
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Material(
        color: scheme.primaryContainer.withValues(alpha: dark ? 0.34 : 0.44),
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rMd,
          side: BorderSide(color: scheme.primary.withValues(alpha: dark ? 0.2 : 0.16), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('sidebar-today-token'),
          borderRadius: MewRadius.rMd,
          onTap: () {
            FocusManager.instance.primaryFocus?.unfocus();
            Navigator.of(context).pushNamed('/settings/stats');
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
            child: FutureBuilder<List<Map<String, Object?>>>(
              future: _future,
              builder: (context, snapshot) {
                var input = 0;
                var output = 0;
                var cached = 0;
                for (final row in snapshot.data ?? const <Map<String, Object?>>[]) {
                  input += (row['input'] as num?)?.toInt() ?? 0;
                  output += (row['output'] as num?)?.toInt() ?? 0;
                  cached += (row['cached'] as num?)?.toInt() ?? 0;
                }
                final total = input + output;
                final cacheRate = input == 0 ? 0.0 : (cached / input).clamp(0.0, 1.0);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            t('今日 Token', 'Today’s tokens'),
                            style: Theme.of(context).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(alpha: 0.12),
                            borderRadius: MewRadius.rPill,
                          ),
                          child: Text(
                            t(
                              '缓存 ${(cacheRate * 100).toStringAsFixed(1)}%',
                              'Cache ${(cacheRate * 100).toStringAsFixed(1)}%',
                            ),
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600, fontSize: 10.5),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      statisticsNumber(total),
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.3),
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: MewRadius.rPill,
                      child: Row(
                        children: [
                          Expanded(
                            flex: input == 0 ? 1 : input,
                            child: Container(height: 7, color: scheme.primary),
                          ),
                          const SizedBox(width: 2),
                          Expanded(
                            flex: output == 0 ? 1 : output,
                            child: Container(height: 7, color: scheme.tertiary),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(child: _usageLabel(context, scheme.primary, t('输入', 'Input'), input)),
                        Expanded(child: _usageLabel(context, scheme.tertiary, t('输出', 'Output'), output)),
                      ],
                    ),
                    const SizedBox(height: 3),
                    _usageLabel(context, scheme.secondary, t('缓存读取', 'Cache read'), cached),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _usageLabel(BuildContext context, Color color, String label, int value) => Row(
    children: [
      Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 5),
      Text('$label  ${statisticsNumber(value)}', style: Theme.of(context).textTheme.labelSmall),
    ],
  );
}

enum _FolderMenuAction { rename, delete }

class SidebarChatToolbar extends StatelessWidget {
  const SidebarChatToolbar({
    super.key,
    required this.folders,
    required this.selectedFolderId,
    required this.sortByCreation,
    required this.onNewFolder,
    required this.onSelectFolder,
    required this.onRenameFolder,
    required this.onDeleteFolder,
    required this.onSortChanged,
  });

  final List<ChatFolder> folders;
  final String? selectedFolderId;
  final bool sortByCreation;
  final VoidCallback onNewFolder;
  final ValueChanged<String?> onSelectFolder;
  final ValueChanged<ChatFolder> onRenameFolder;
  final ValueChanged<ChatFolder> onDeleteFolder;
  final ValueChanged<bool> onSortChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 6),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _folderChip(context, null, t('聊天', 'Chats')),
                  for (final folder in folders) _folderChip(context, folder, folder.name),
                  TextButton.icon(
                    key: const ValueKey('sidebar-new-folder'),
                    style: TextButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: onNewFolder,
                    icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                    label: Text(t('新建', 'New')),
                  ),
                ],
              ),
            ),
          ),
          PopupMenuButton<bool>(
            key: const ValueKey('sidebar-sort'),
            tooltip: t('聊天记录排序', 'Sort conversations'),
            onSelected: onSortChanged,
            icon: const Icon(Icons.sort_rounded, size: 21),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: false,
                child: Row(
                  children: [
                    Expanded(child: Text(t('按更新时间', 'By update time'))),
                    if (!sortByCreation) const Icon(Icons.check_rounded, size: 18),
                  ],
                ),
              ),
              PopupMenuItem(
                value: true,
                child: Row(
                  children: [
                    Expanded(child: Text(t('按创建时间', 'By creation time'))),
                    if (sortByCreation) const Icon(Icons.check_rounded, size: 18),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _folderChip(BuildContext context, ChatFolder? folder, String label) {
    final scheme = Theme.of(context).colorScheme;
    final selected = selectedFolderId == folder?.id;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    return Padding(
      padding: const EdgeInsets.only(right: 5),
      child: Builder(
        builder: (chipContext) => InkWell(
          key: folder == null ? const ValueKey('sidebar-chat-tab') : ValueKey('sidebar-folder-${folder.id}'),
          borderRadius: MewRadius.rPill,
          onTap: () => onSelectFolder(folder?.id),
          onLongPress: folder == null ? null : () => unawaited(_folderMenu(chipContext, folder)),
          child: AnimatedContainer(
            duration: disableAnim ? Duration.zero : const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: selected ? scheme.secondaryContainer : Colors.transparent,
              borderRadius: MewRadius.rPill,
              border: Border.all(
                color: selected ? scheme.primary.withValues(alpha: 0.25) : Colors.transparent,
                width: 0.8,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                fontSize: 13.5,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _folderMenu(BuildContext chipContext, ChatFolder folder) async {
    final action = await showAnchoredPopoverMenu<_FolderMenuAction>(
      chipContext,
      anchorRect: anchorRectOf(chipContext),
      menuKey: const ValueKey('sidebar-folder-popover'),
      actions: [
        CompactPopoverAction(
          value: _FolderMenuAction.rename,
          icon: Icons.edit_outlined,
          label: t('重命名文件夹', 'Rename folder'),
        ),
        CompactPopoverAction(
          value: _FolderMenuAction.delete,
          icon: Icons.delete_outline_rounded,
          label: t('删除文件夹', 'Delete folder'),
          destructive: true,
          dividerBefore: true,
        ),
      ],
    );
    if (action == _FolderMenuAction.rename) {
      onRenameFolder(folder);
    } else if (action == _FolderMenuAction.delete) {
      onDeleteFolder(folder);
    }
  }
}

class SidebarBottomActions extends StatelessWidget {
  const SidebarBottomActions({super.key, required this.onNavigate, this.bookmarksCount = 0});

  final ValueChanged<String> onNavigate;
  final int bookmarksCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final entries = [
      (Icons.translate_rounded, t('翻译', 'Translate'), '/translator', 'translator'),
      (Icons.auto_awesome_rounded, t('绘图', 'Images'), '/imagegen', 'images'),
      (Icons.bookmarks_outlined, MewL10n.bookmarksTitle, '/favorites', 'favorites'),
      (Icons.history_rounded, t('历史', 'History'), '/history', 'history'),
      (Icons.settings_outlined, t('设置', 'Settings'), '/settings', 'settings'),
    ];
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
        child: Row(
          children: [
            for (final entry in entries)
              Expanded(
                child: Center(
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      IconButton.filledTonal(
                        key: ValueKey('sidebar-nav-${entry.$4}'),
                        tooltip: entry.$2,
                        style: IconButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: MewRadius.rPill,
                            side: BorderSide(
                              color: scheme.outlineVariant.withValues(alpha: dark ? 0.55 : 0.45),
                              width: 0.7,
                            ),
                          ),
                          backgroundColor: scheme.secondaryContainer.withValues(alpha: dark ? 0.85 : 0.92),
                        ),
                        onPressed: () => onNavigate(entry.$3),
                        icon: Icon(entry.$1, size: 20.5),
                      ),
                      if (entry.$4 == 'favorites' && bookmarksCount > 0)
                        Positioned(
                          right: 2,
                          top: 2,
                          child: IgnorePointer(
                            child: Container(
                              constraints: const BoxConstraints(minWidth: 16),
                              height: 16,
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: scheme.primary,
                                borderRadius: MewRadius.rPill,
                                border: Border.all(color: scheme.surface, width: 1.4),
                              ),
                              child: Text(
                                bookmarksCount > 99 ? '99+' : '$bookmarksCount',
                                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                  color: scheme.onPrimary,
                                  fontSize: 9.5,
                                  height: 1,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
