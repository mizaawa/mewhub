import 'package:flutter/material.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../chat/compact_popover.dart';
import '../theme.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/motion.dart';

/// Visually isomorphic with [ChatHeader] for the Antigravity Work Mode stage.
///
/// Features left sidebar/back button, center task title + Node/Engine/Repo/Branch
/// context capsule, and right desktop quick actions, Cloud computer picker
/// (`work-header-node-picker`), New Work (`work-header-new`), and More overflow
/// (`work-header-more`) controls.
class WorkHeader extends StatelessWidget implements PreferredSizeWidget {
  const WorkHeader({
    super.key,
    required this.title,
    required this.nodeName,
    required this.workspaceLabel,
    required this.gitBranch,
    required this.connectionState,
    required this.hasSession,
    required this.inInspector,
    required this.onNewSession,
    required this.onMenu,
    this.onPickNode,
    this.engineLabel = 'Codex CLI',
    this.onDrawer,
    this.onToggleSidebar,
    this.sidebarOpen = true,
    this.onToggleInspector,
    this.inspectorVisible = true,
    this.onCloseInspector,
    this.onRename,
    this.onContextTap,
    this.diffCount = 0,
    this.isRunning = false,
    this.executionTier = WorkExecutionTier.standard,
    this.activeAgentCount = 0,
    this.sidebarBadgeCount = 0,
    this.onExport,
    this.onFork,
  });

  final String title;
  final String nodeName;
  final String engineLabel;
  final String workspaceLabel;
  final String gitBranch;
  final WorkConnectionState connectionState;
  final bool hasSession;
  final bool inInspector;
  final VoidCallback? onDrawer;
  final VoidCallback? onToggleSidebar;
  final bool sidebarOpen;
  final VoidCallback? onToggleInspector;
  final bool inspectorVisible;
  final VoidCallback? onCloseInspector;
  final VoidCallback? onRename;
  final VoidCallback? onContextTap;
  final void Function(Rect anchorRect)? onPickNode;
  final VoidCallback onNewSession;
  final ValueChanged<String> onMenu;
  final int diffCount;
  final bool isRunning;
  final WorkExecutionTier executionTier;
  final int activeAgentCount;
  final int sidebarBadgeCount;
  final VoidCallback? onExport;
  final VoidCallback? onFork;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight + 4);

  void _unfocusAnd(VoidCallback? callback) {
    FocusManager.instance.primaryFocus?.unfocus();
    callback?.call();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isWideDesktop = MediaQuery.sizeOf(context).width >= kDesktopInspectorBreakpoint;
    final leading = inInspector || onDrawer != null || onToggleSidebar != null;
    final disableAnim = MewMotion.reduceMotion(context);
    final isUltra = executionTier == WorkExecutionTier.ultra;

    final dotColor = switch (connectionState) {
      WorkConnectionState.connected => mew.success,
      WorkConnectionState.degradedSse ||
      WorkConnectionState.connecting ||
      WorkConnectionState.handshaking ||
      WorkConnectionState.syncing ||
      WorkConnectionState.reconnecting => mew.warning,
      WorkConnectionState.error => colors.error,
      WorkConnectionState.disconnected => colors.outline,
    };

    final displayWorkspace = (workspaceLabel.trim().isEmpty || workspaceLabel.trim() == '_none')
        ? t('无项目', 'No Project')
        : workspaceLabel.trim();

    final contextSummary = [
      if (nodeName.isNotEmpty) nodeName else t('未连接节点', 'No server'),
      if (engineLabel.trim().isNotEmpty) engineLabel.trim(),
      displayWorkspace,
      if (gitBranch.isNotEmpty) '⎇ $gitBranch',
    ].join(' · ');

    return Material(
      color: Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: preferredSize.height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < 400;
              final actionGap = narrow ? 5.0 : 6.0;
              return Padding(
                padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 12),
                child: Row(
                  children: [
                    if (leading) ...[
                      if (inInspector)
                        _WorkHeaderActionButton(
                          key: const ValueKey('work-header-back'),
                          tooltip: t('返回任务时间轴', 'Back to timeline'),
                          compact: narrow,
                          onTap: () => _unfocusAnd(onCloseInspector),
                          child: AnimatedSwitcher(
                            duration: disableAnim ? Duration.zero : MewMotion.fast,
                            child: Icon(
                              Icons.arrow_back_rounded,
                              key: const ValueKey('work-back'),
                              size: narrow ? 19 : 20,
                              color: colors.onSurface,
                            ),
                          ),
                        )
                      else if (onDrawer != null)
                        _WorkHeaderActionButton(
                          key: const ValueKey('work-header-drawer'),
                          tooltip: t('工作区侧栏', 'Workspace sidebar'),
                          compact: narrow,
                          onTap: () => _unfocusAnd(onDrawer),
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(
                                Icons.menu_open_rounded,
                                key: const ValueKey('work-drawer'),
                                size: narrow ? 19 : 20,
                                color: colors.onSurface,
                              ),
                              if (sidebarBadgeCount > 0)
                                Positioned(
                                  key: const ValueKey('work-header-drawer-badge'),
                                  right: -2,
                                  top: -2,
                                  child: Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      color: mew.success,
                                      shape: BoxShape.circle,
                                      border: Border.all(color: mew.glassSurface, width: 1.3),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        )
                      else
                        _WorkHeaderActionButton(
                          key: const ValueKey('work-header-toggle-sidebar'),
                          tooltip: sidebarOpen ? t('收起侧栏', 'Hide sidebar') : t('展开侧栏', 'Show sidebar'),
                          compact: narrow,
                          onTap: () => _unfocusAnd(onToggleSidebar),
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(
                                sidebarOpen ? Icons.menu_open_rounded : Icons.view_sidebar_outlined,
                                size: narrow ? 18.5 : 19.5,
                                color: colors.onSurface,
                              ),
                              if (sidebarBadgeCount > 0 && !sidebarOpen)
                                Positioned(
                                  key: const ValueKey('work-header-sidebar-badge'),
                                  right: -2,
                                  top: -2,
                                  child: Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      color: mew.success,
                                      shape: BoxShape.circle,
                                      border: Border.all(color: mew.glassSurface, width: 1.3),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      SizedBox(width: narrow ? 6 : 10),
                    ],
                    Expanded(
                      child: MediaQuery.withClampedTextScaling(
                        maxScaleFactor: 1.25,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: InkWell(
                                    onTap: hasSession && onRename != null ? () => _unfocusAnd(onRename) : null,
                                    borderRadius: MewRadius.rXs,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                                      child: Text(
                                        () {
                                          final trimmedTitle = title.trim();
                                          if (trimmedTitle.isNotEmpty &&
                                              !WorkSession.isPlaceholderTitle(trimmedTitle)) {
                                            return trimmedTitle;
                                          }
                                          if (hasSession) {
                                            final isLocalizedNoProject =
                                                displayWorkspace == t('无项目', 'No Project') ||
                                                displayWorkspace == '无项目' ||
                                                displayWorkspace == 'No Project';
                                            if (displayWorkspace.trim().isNotEmpty && !isLocalizedNoProject) {
                                              return displayWorkspace;
                                            }
                                            return t('新对话', 'New conversation');
                                          }
                                          return t('工作区', 'Work Mode');
                                        }(),
                                        key: const ValueKey('work-title'),
                                        style: theme.textTheme.titleSmall?.copyWith(
                                          fontSize: 15.5,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: -0.25,
                                          height: 1.25,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                        maxLines: 1,
                                      ),
                                    ),
                                  ),
                                ),
                                if (isUltra) ...[
                                  const SizedBox(width: 5),
                                  Container(
                                    key: const ValueKey('work-header-ultra-chip'),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        colors: [
                                          colors.primary.withValues(alpha: dark ? 0.34 : 0.18),
                                          const Color(0xFFB35F2C).withValues(alpha: dark ? 0.34 : 0.16),
                                        ],
                                      ),
                                      borderRadius: MewRadius.rPill,
                                      border: Border.all(
                                        color: colors.primary.withValues(alpha: dark ? 0.55 : 0.38),
                                        width: 0.7,
                                      ),
                                    ),
                                    child: Text(
                                      activeAgentCount > 0 ? 'ULTRA · $activeAgentCount' : 'ULTRA',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 0.4,
                                        color: colors.primary,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Tooltip(
                              message: contextSummary,
                              child: Material(
                                color: mew.glassSurface.withValues(alpha: dark ? 0.82 : 0.90),
                                shape: StadiumBorder(
                                  side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.82), width: 0.75),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  key: const ValueKey('work-header-context'),
                                  onTap: onContextTap == null ? null : () => _unfocusAnd(onContextTap),
                                  child: Padding(
                                    padding: EdgeInsets.fromLTRB(9, 3, onContextTap != null ? 6 : 9, 3),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 6.5,
                                          height: 6.5,
                                          decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(
                                          child: Text(
                                            contextSummary,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.labelSmall?.copyWith(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w500,
                                              height: 1.25,
                                              color: colors.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                        if (onContextTap != null) ...[
                                          const SizedBox(width: 2),
                                          Icon(
                                            Icons.keyboard_arrow_down_rounded,
                                            size: 13,
                                            color: colors.onSurfaceVariant.withValues(alpha: 0.8),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    SizedBox(width: narrow ? 6 : 8),
                    if (isWideDesktop) ...[
                      _WorkHeaderActionButton(
                        key: const ValueKey('work-header-metrics'),
                        tooltip: t('节点监控', 'Node metrics'),
                        compact: narrow,
                        onTap: () => _unfocusAnd(() => onMenu('metrics')),
                        child: Icon(Icons.analytics_outlined, size: narrow ? 17.5 : 18.5, color: colors.onSurface),
                      ),
                      SizedBox(width: actionGap),
                      _WorkHeaderActionButton(
                        key: const ValueKey('work-header-storage'),
                        tooltip: t('存储管理', 'Storage manager'),
                        compact: narrow,
                        onTap: () => _unfocusAnd(() => onMenu('storage')),
                        child: Icon(Icons.storage_rounded, size: narrow ? 17.5 : 18.5, color: colors.onSurface),
                      ),
                      SizedBox(width: actionGap),
                      if (onToggleInspector != null) ...[
                        _WorkHeaderActionButton(
                          key: const ValueKey('work-header-toggle-inspector'),
                          tooltip: inspectorVisible ? t('收起检视器', 'Hide inspector') : t('展开检视器', 'Show inspector'),
                          compact: narrow,
                          onTap: () => _unfocusAnd(onToggleInspector),
                          child: Icon(
                            inspectorVisible ? Icons.vertical_split_rounded : Icons.vertical_split_outlined,
                            size: narrow ? 17.5 : 18.5,
                            color: inspectorVisible ? colors.primary : colors.onSurface,
                          ),
                        ),
                        SizedBox(width: actionGap),
                      ],
                    ],
                    if (onPickNode != null) ...[
                      Builder(
                        builder: (btnContext) => _WorkHeaderActionButton(
                          key: const ValueKey('work-header-node-picker'),
                          tooltip: t('选择云电脑', 'Select cloud computer'),
                          compact: narrow,
                          onTap: () {
                            FocusManager.instance.primaryFocus?.unfocus();
                            onPickNode!(anchorRectOf(btnContext));
                          },
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(Icons.dns_outlined, size: narrow ? 17.5 : 18.5, color: colors.onSurface),
                              Positioned(
                                right: -2,
                                top: -2,
                                child: Container(
                                  width: 7.5,
                                  height: 7.5,
                                  decoration: BoxDecoration(
                                    color: dotColor,
                                    shape: BoxShape.circle,
                                    border: Border.all(color: mew.glassSurface, width: 1.2),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      SizedBox(width: actionGap),
                    ],
                    _WorkHeaderActionButton(
                      key: const ValueKey('work-header-new'),
                      tooltip: t('新建工作', 'New work'),
                      compact: narrow,
                      onTap: () => _unfocusAnd(onNewSession),
                      child: Icon(Icons.add_task_rounded, size: narrow ? 18 : 19, color: colors.primary),
                    ),
                    SizedBox(width: actionGap),
                    _WorkHeaderActionButton(
                      key: const ValueKey('work-header-more'),
                      tooltip: t('更多操作', 'More'),
                      compact: narrow,
                      onTap: () {
                        FocusManager.instance.primaryFocus?.unfocus();
                        _showMenu(context);
                      },
                      child: Icon(Icons.more_horiz_rounded, size: narrow ? 19 : 20, color: colors.onSurface),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Future<void> _showMenu(BuildContext context) async {
    final menu = <(String, IconData, String, bool)>[
      ('agents', Icons.hub_outlined, t('子智能体', 'Sub-agents'), false),
      if (hasSession) ('fork', Icons.call_split_rounded, t('分叉任务 (Fork)', 'Fork task'), false),
      ('sync', Icons.sync_rounded, t('刷新同步', 'Refresh sync'), false),
      if (hasSession) ('checkpoints', Icons.history_rounded, t('回滚检查点', 'Rollback checkpoint'), false),
      if (hasSession && onExport != null) ('export', Icons.ios_share_rounded, t('导出记录', 'Export'), false),
      if (hasSession || isRunning) ('kill_switch', Icons.gpp_maybe_rounded, t('紧急急停', 'Kill Switch'), true),
    ];

    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.transparent,
      transitionDuration: MewMotion.duration(context, MewMotion.fast),
      pageBuilder: (ctx, _, _) => _WorkHeaderMenu(items: menu, activeAgentCount: activeAgentCount),
      transitionBuilder: (ctx, animation, _, child) {
        final progress = animation.drive(CurveTween(curve: MewMotion.decelerate));
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, preferredSize.height + 2, 12, 12),
            child: Align(
              alignment: Alignment.topRight,
              child: FadeTransition(
                opacity: progress,
                child: ScaleTransition(
                  alignment: const Alignment(0.84, -1),
                  scale: progress.drive(Tween(begin: 0.92, end: 1.0)),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
    if (!context.mounted || action == null) return;
    if (action == 'fork' && onFork != null) {
      onFork!();
    } else if (action == 'export' && onExport != null) {
      onExport!();
    } else {
      onMenu(action);
    }
  }
}

class _WorkHeaderActionButton extends StatelessWidget {
  const _WorkHeaderActionButton({
    super.key,
    required this.tooltip,
    required this.onTap,
    required this.child,
    this.compact = false,
  });

  final String tooltip;
  final VoidCallback? onTap;
  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final size = compact ? 36.0 : 39.0;

    return Semantics(
      button: true,
      enabled: onTap != null,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: MewPressScale(
          onTap: onTap,
          scale: 0.90,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: mew.glassSurface.withValues(alpha: dark ? 0.9 : 0.95),
              shape: BoxShape.circle,
              border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92), width: 0.85),
              boxShadow: MewShadows.soft(context),
            ),
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

class _WorkHeaderMenu extends StatelessWidget {
  const _WorkHeaderMenu({required this.items, required this.activeAgentCount});

  final List<(String, IconData, String, bool)> items;
  final int activeAgentCount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const radius = BorderRadius.all(Radius.circular(26));
    final maxWidth = (MediaQuery.sizeOf(context).width - 24).clamp(180.0, 340.0);
    final menuWidth = (96 + MediaQuery.textScalerOf(context).scale(148)).clamp(180.0, maxWidth);

    return Semantics(
      namesRoute: true,
      label: MaterialLocalizations.of(context).popupMenuLabel,
      child: Container(
        key: const ValueKey('work-menu'),
        width: menuWidth,
        decoration: BoxDecoration(borderRadius: radius, boxShadow: MewShadows.popover(context)),
        child: Material(
          color: mew.elevatedSurface,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(7),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (items[i].$4 && i > 0 && items[i - 1].$1 != 'agents')
                    Divider(height: 9, indent: 10, endIndent: 10, color: mew.cardBorder.withValues(alpha: 0.8)),
                  InkWell(
                    borderRadius: MewRadius.rSm,
                    onTap: () => Navigator.pop(context, items[i].$1),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 42),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(
                          children: [
                            Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: (items[i].$4 ? colors.error : colors.primary).withValues(alpha: 0.11),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(items[i].$2, size: 16.5, color: items[i].$4 ? colors.error : colors.primary),
                            ),
                            const SizedBox(width: 11),
                            Expanded(
                              child: Text(
                                items[i].$3,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 13.5,
                                  color: items[i].$4 ? colors.error : colors.onSurface,
                                  fontWeight: items[i].$1 == 'agents' ? FontWeight.w600 : FontWeight.w500,
                                ),
                              ),
                            ),
                            if (items[i].$1 == 'agents' && activeAgentCount > 0) ...[
                              const SizedBox(width: 8),
                              Container(
                                key: const ValueKey('work-menu-agents-count'),
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: mew.success.withValues(alpha: dark ? 0.22 : 0.14),
                                  borderRadius: MewRadius.rPill,
                                  border: Border.all(
                                    color: mew.success.withValues(alpha: dark ? 0.45 : 0.30),
                                    width: 0.7,
                                  ),
                                ),
                                child: Text(
                                  '$activeAgentCount',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: mew.success,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                    height: 1.15,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (items[i].$1 == 'agents' && i < items.length - 1)
                    _DashedMenuDivider(color: mew.cardBorder.withValues(alpha: dark ? 0.90 : 0.95)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedMenuDivider extends StatelessWidget {
  const _DashedMenuDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
    child: SizedBox(
      height: 1,
      width: double.infinity,
      child: CustomPaint(painter: _DashedLinePainter(color: color)),
    ),
  );
}

class _DashedLinePainter extends CustomPainter {
  const _DashedLinePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round;
    const dash = 4.0;
    const gap = 3.0;
    final y = size.height / 2;
    var x = 0.0;
    while (x < size.width) {
      final end = (x + dash).clamp(0.0, size.width);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
      x += dash + gap;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedLinePainter oldDelegate) => oldDelegate.color != color;
}
