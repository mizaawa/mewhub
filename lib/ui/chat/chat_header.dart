import 'package:flutter/material.dart';

import '../../core/i18n.dart';

/// Keep the message gradient visible between the two floating controls.
class ChatHeader extends StatelessWidget implements PreferredSizeWidget {
  const ChatHeader({
    super.key,
    required this.title,
    required this.assistant,
    required this.model,
    required this.provider,
    required this.onDrawer,
    required this.onRename,
    required this.onModel,
    required this.onNew,
    required this.onMenu,
    required this.inMap,
    required this.hasMessages,
    required this.onCloseMap,
  });

  final String title, assistant;
  final String? model, provider;
  final VoidCallback? onDrawer;
  final VoidCallback onRename, onModel, onNew, onCloseMap;
  final ValueChanged<String> onMenu;
  final bool inMap, hasMessages;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight + 4);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final leading = inMap || onDrawer != null;
    final subtitle = '${assistant.isEmpty ? 'MewBot' : assistant} / ${model ?? t('选择模型', 'Pick model')}';
    final vendor = provider?.isNotEmpty == true ? ' ($provider)' : '';
    final hint = t('切换模型', 'Switch model');
    return Material(
      color: Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: preferredSize.height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (leading) ...[
                  _Capsule(
                    child: IconButton(
                      tooltip: inMap ? t('返回对话', 'Back to chat') : t('对话列表', 'Chats'),
                      icon: Icon(inMap ? Icons.arrow_back_rounded : Icons.menu_rounded),
                      onPressed: inMap ? onCloseMap : onDrawer,
                    ),
                  ),
                  const SizedBox(width: 9),
                ],
                Expanded(
                  child: MediaQuery.withClampedTextScaling(
                    maxScaleFactor: 1.25,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        InkWell(
                          onTap: hasMessages ? onRename : null,
                          borderRadius: BorderRadius.circular(6),
                          child: Text(
                            title.isEmpty ? t('新对话', 'New chat') : title,
                            key: const ValueKey('chat-title'),
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              height: 1.45,
                            ),
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                          ),
                        ),
                        Tooltip(
                          message: '$hint · $subtitle$vendor',
                          child: InkWell(
                            key: const ValueKey('chat-header-model'),
                            onTap: onModel,
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              child: DefaultTextStyle(
                                style: theme.textTheme.labelSmall!.copyWith(
                                  fontSize: 10,
                                  height: 1.35,
                                  letterSpacing: .05,
                                  color: colors.onSurfaceVariant,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                child: LayoutBuilder(
                                  builder: (context, box) => Row(
                                    children: [
                                      Flexible(child: Text(subtitle)),
                                      if (vendor.isNotEmpty)
                                        ConstrainedBox(
                                          constraints: BoxConstraints(maxWidth: box.maxWidth * .42),
                                          child: Text(vendor),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _Capsule(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: t('新对话', 'New chat'),
                        icon: const Icon(Icons.add_comment_outlined, size: 22),
                        onPressed: onNew,
                      ),
                      IconButton(
                        icon: const Icon(Icons.more_vert_rounded),
                        tooltip: t('更多', 'More'),
                        onPressed: () => _showMenu(context),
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
  }

  Future<void> _showMenu(BuildContext context) async {
    final menu = <(String, IconData, String)>[
      if (hasMessages) ...[
        (
          'map',
          inMap ? Icons.forum_outlined : Icons.map_outlined,
          inMap ? t('返回对话', 'Back to chat') : t('对话地图', 'Conversation map'),
        ),
        ('search', Icons.search_rounded, t('搜索消息', 'Search messages')),
        ('export', Icons.ios_share_rounded, t('导出对话', 'Export chat')),
      ],
      ('prompt', Icons.tune_rounded, t('本对话系统提示词', 'Chat system prompt')),
      ('usage', Icons.data_usage_rounded, t('用量统计', 'Token usage')),
      if (hasMessages) ('delete', Icons.delete_outline_rounded, t('删除对话', 'Delete chat')),
    ];
    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.transparent,
      transitionDuration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 140),
      pageBuilder: (context, _, _) => _ChatMenu(items: menu),
      transitionBuilder: (context, animation, _, child) {
        final progress = animation.drive(CurveTween(curve: Curves.easeOutCubic));
        // Match the toolbar's safe area and right inset, even after rotation.
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, preferredSize.height + 2, 12, 12),
            child: Align(
              alignment: Alignment.topRight,
              child: FadeTransition(
                opacity: progress,
                child: ScaleTransition(
                  alignment: const Alignment(.8, -1),
                  scale: progress.drive(Tween(begin: .94, end: 1.0)),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
    if (context.mounted && action != null) onMenu(action);
  }
}

class _ChatMenu extends StatelessWidget {
  const _ChatMenu({required this.items});
  final List<(String, IconData, String)> items;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final radius = BorderRadius.circular(20);
    return Semantics(
      namesRoute: true,
      label: MaterialLocalizations.of(context).popupMenuLabel,
      child: Container(
        key: const ValueKey('chat-menu'),
        width: 84 + MediaQuery.textScalerOf(context).scale(124),
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            BoxShadow(color: colors.shadow.withValues(alpha: .12), blurRadius: 22, offset: const Offset(0, 6)),
          ],
        ),
        child: Material(
          color: Color.alphaBlend(colors.primary.withValues(alpha: .045), colors.surfaceContainerLow),
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: colors.outlineVariant.withValues(alpha: .7)),
          ),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (action, icon, label) in items) ...[
                  if (action == 'delete' || (action == 'prompt' && items.first.$1 != 'prompt'))
                    Divider(height: 9, indent: 10, endIndent: 10, color: colors.outlineVariant),
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => Navigator.pop(context, action),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        child: Row(
                          children: [
                            Icon(icon, size: 20, color: action == 'delete' ? colors.error : colors.primary),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                label,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: action == 'delete' ? colors.error : colors.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Capsule extends StatelessWidget {
  const _Capsule({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .6))),
      clipBehavior: Clip.antiAlias,
      color: scheme.surfaceContainerLow.withValues(alpha: .94),
      child: IconTheme.merge(
        data: IconThemeData(color: scheme.onSurface),
        child: child,
      ),
    );
  }
}
