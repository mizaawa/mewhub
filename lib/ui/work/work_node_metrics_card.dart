import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../data/storage_manager.dart';
import '../../work/work.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_node_detail_page.dart';

bool _isMetricsNotFoundError(String? err) {
  if (err == null) return false;
  final lower = err.toLowerCase();
  return lower.contains('404') || lower.contains('not found') || lower.contains('server outdated');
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

/// Opens a responsive modal sheet (phone) or centered dialog (desktop) showing
/// real-time telemetry for [nodeId].
Future<void> showNodeMetricsSheet(BuildContext context, {required WorkAppState work, required String nodeId}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final width = MediaQuery.sizeOf(context).width;
  final node = work.nodes.where((n) => n.id == nodeId).firstOrNull;
  final title = node != null && node.name.trim().isNotEmpty ? node.name : t('节点监控', 'Node telemetry');

  Widget body(BuildContext ctx) => ChangeNotifierProvider<WorkAppState>.value(
    value: work,
    child: _NodeMetricsModalContent(nodeId: nodeId, title: title),
  );

  if (width >= 900) {
    return showDialog<void>(
      context: context,
      builder: (dialogCtx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
        clipBehavior: Clip.antiAlias,
        shape: const RoundedRectangleBorder(borderRadius: MewRadius.rXl),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 780, maxHeight: MediaQuery.sizeOf(dialogCtx).height * 0.88),
          child: body(dialogCtx),
        ),
      ),
    );
  }

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheetCtx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      builder: (ctx, scrollController) => ChangeNotifierProvider<WorkAppState>.value(
        value: work,
        child: _NodeMetricsModalContent(nodeId: nodeId, title: title, scrollController: scrollController),
      ),
    ),
  );
}

class _NodeMetricsModalContent extends StatelessWidget {
  const _NodeMetricsModalContent({required this.nodeId, required this.title, this.scrollController});

  final String nodeId;
  final String title;
  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 8, 8),
          child: Row(
            children: [
              IconBadge(Icons.monitor_heart_outlined, size: 32, iconSize: 17, color: scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      t('实时资源与系统状态监控', 'Live host resource & daemon telemetry'),
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: t('关闭', 'Close'),
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: SingleChildScrollView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
            child: WorkNodeMetricsCard(nodeId: nodeId),
          ),
        ),
      ],
    );
  }
}

/// Visual and numerical real-time remote node telemetry card with arc gauges,
/// an interactive `fl_chart` CPU/Memory history sparkline, and system specs.
class WorkNodeMetricsCard extends StatefulWidget {
  const WorkNodeMetricsCard({super.key, required this.nodeId, this.compact = false});

  final String nodeId;
  final bool compact;

  @override
  State<WorkNodeMetricsCard> createState() => _WorkNodeMetricsCardState();
}

class _WorkNodeMetricsCardState extends State<WorkNodeMetricsCard> {
  static const _refreshInterval = Duration(seconds: 5);

  Timer? _timer;
  bool _live = true;
  bool _loading = false;
  bool _upgrading = false;
  bool? _wasAutoFetchable;
  String? _error;

  @override
  void didUpdateWidget(covariant WorkNodeMetricsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nodeId != widget.nodeId) {
      _error = null;
      _wasAutoFetchable = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  bool _canAutoFetch(WorkAppState work) {
    final connState = work.connectionStateFor(widget.nodeId);
    return connState == WorkConnectionState.connected || connState == WorkConnectionState.degradedSse;
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    final work = _maybeReadWorkState(context);
    if (_live && work != null && _canAutoFetch(work)) {
      _timer = Timer.periodic(_refreshInterval, (_) {
        if (mounted) unawaited(_refresh(silent: true));
      });
    }
  }

  Future<void> _upgradeNode() async {
    final work = _maybeReadWorkState(context);
    if (work == null || _upgrading) return;
    setState(() => _upgrading = true);
    try {
      await work.triggerNodeUpgrade(widget.nodeId, force: false);
      if (!mounted) return;
      final outcome = work.lastUpgradeOutcomeFor(widget.nodeId);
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
              ? t('服务器已更新至 $cleanVer，正在刷新监控', 'Server updated to $cleanVer — refreshing telemetry')
              : t('服务器已完成更新，正在刷新监控', 'Server update completed — refreshing telemetry'),
        );
      } else {
        toast(context, t('已下发远端热更任务，完成后将自动刷新监控', 'Remote upgrade started'));
      }
      await _refresh(force: true);
    } catch (e) {
      if (mounted) toast(context, t('触发热更失败：$e', 'Remote upgrade failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _upgrading = false);
    }
  }

  Future<void> _refresh({bool silent = false, bool force = false}) async {
    final work = _maybeReadWorkState(context);
    if (work == null || _loading) return;
    if (!force && !_canAutoFetch(work)) return;
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    } else {
      _loading = true;
    }
    try {
      await work.fetchNodeMetrics(widget.nodeId);
      if (mounted) {
        setState(() => _error = null);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = '$e');
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      } else {
        _loading = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = _maybeWatchWorkState(context);
    final canAutoFetch = work != null && _canAutoFetch(work);
    if (_wasAutoFetchable != canAutoFetch) {
      _wasAutoFetchable = canAutoFetch;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _syncTimer();
        if (canAutoFetch) unawaited(_refresh());
      });
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    final node = work?.nodes.where((n) => n.id == widget.nodeId).firstOrNull;
    final connState = work?.connectionStateFor(widget.nodeId) ?? WorkConnectionState.disconnected;
    final isOnline =
        connState == WorkConnectionState.connected ||
        connState == WorkConnectionState.degradedSse ||
        (node?.online ?? false);
    final metrics = work?.metricsFor(widget.nodeId);
    final latencyMs = work?.latencyFor(widget.nodeId);

    final statusColor = isOnline
        ? (connState == WorkConnectionState.degradedSse ? mew.warning : mew.success)
        : scheme.onSurfaceVariant.withValues(alpha: 0.65);

    return MewCard(
      key: const ValueKey('node-metrics-card'),
      borderRadius: MewRadius.rLg,
      padding: EdgeInsets.all(widget.compact ? 12 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header bar with online dot, live switch, refresh, and storage button.
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8.5,
                    height: 8.5,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                      boxShadow: isOnline
                          ? [BoxShadow(color: statusColor.withValues(alpha: 0.45), blurRadius: 6)]
                          : null,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      t('节点实时监控', 'Node Telemetry'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (latencyMs != null) ...[
                    const SizedBox(width: 6),
                    MewPillBadge(label: '${latencyMs}ms', color: scheme.primary, compact: true),
                  ],
                ],
              ),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _LiveTogglePill(
                    key: const ValueKey('node-metrics-live-switch'),
                    value: _live,
                    onChanged: (next) {
                      setState(() => _live = next);
                      _syncTimer();
                      if (next) unawaited(_refresh(silent: true));
                    },
                  ),
                  IconButton(
                    key: const ValueKey('node-metrics-refresh-btn'),
                    tooltip: t('立即刷新', 'Refresh now'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    onPressed: _loading ? null : () => unawaited(_refresh(force: true)),
                    icon: _loading
                        ? SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                          )
                        : const Icon(Icons.refresh_rounded),
                  ),
                  TextButton.icon(
                    key: const ValueKey('node-metrics-storage-btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      backgroundColor: scheme.primary.withValues(alpha: dark ? 0.16 : 0.09),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: () => Navigator.of(context).pushNamed(
                      '/settings/storage',
                      arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: widget.nodeId),
                    ),
                    icon: Icon(Icons.storage_rounded, size: 15, color: scheme.primary),
                    label: Text(
                      t('存储管理', 'Storage'),
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: scheme.primary),
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (_error != null && metrics != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: mew.warning.withValues(alpha: dark ? 0.18 : 0.12),
                borderRadius: MewRadius.rXs,
              ),
              child: Row(
                children: [
                  Icon(Icons.info_outline_rounded, size: 15, color: mew.warning),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      t('实时刷新失败，当前显示缓存数据', 'Live refresh failed — showing cached snapshot'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurface),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          if (metrics == null)
            _EmptyTelemetryState(
              loading: _loading,
              isOnline: isOnline,
              error: _error,
              upgrading: _upgrading,
              onRetry: () => unawaited(_refresh(force: true)),
              onUpgrade: work == null ? null : () => unawaited(_upgradeNode()),
              onOpenNodeDetail: work == null
                  ? null
                  : () => unawaited(
                      Navigator.of(context)
                          .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: widget.nodeId))),
                    ),
            )
          else ...[
            _GaugesSection(metrics: metrics),
            const SizedBox(height: 14),
            _HistorySparklineCard(metrics: metrics, compact: widget.compact),
            if (!widget.compact) ...[
              const SizedBox(height: 14),
              _SystemSpecsGrid(metrics: metrics, latencyMs: latencyMs),
            ] else ...[
              const SizedBox(height: 10),
              _CompactSpecsRow(metrics: metrics),
            ],
          ],
        ],
      ),
    );
  }
}

class _LiveTogglePill extends StatelessWidget {
  const _LiveTogglePill({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final activeColor = value ? mew.success : scheme.onSurfaceVariant;

    return Semantics(
      toggled: value,
      label: t('每 5 秒自动刷新', 'Auto-refresh every 5s'),
      child: InkWell(
        borderRadius: MewRadius.rPill,
        onTap: () => onChanged(!value),
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 2, 4, 2),
          decoration: BoxDecoration(
            color: value ? mew.success.withValues(alpha: dark ? 0.16 : 0.10) : scheme.surfaceContainerHighest,
            borderRadius: MewRadius.rPill,
            border: Border.all(color: value ? mew.success.withValues(alpha: 0.35) : mew.cardBorder, width: 0.8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t('5s 实时', 'Live 5s'),
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: activeColor,
                ),
              ),
              const SizedBox(width: 2),
              SizedBox(
                height: 24,
                width: 34,
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: Switch.adaptive(
                    value: value,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: onChanged,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyTelemetryState extends StatelessWidget {
  const _EmptyTelemetryState({
    required this.loading,
    required this.isOnline,
    required this.error,
    required this.onRetry,
    this.upgrading = false,
    this.onUpgrade,
    this.onOpenNodeDetail,
  });

  final bool loading;
  final bool isOnline;
  final String? error;
  final VoidCallback onRetry;
  final bool upgrading;
  final VoidCallback? onUpgrade;
  final VoidCallback? onOpenNodeDetail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    if (loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Column(
          children: [
            const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
            const SizedBox(height: 10),
            Text(
              t('正在读取远端监控指标…', 'Fetching remote metrics…'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    }

    if (_isMetricsNotFoundError(error)) {
      return Container(
        key: const ValueKey('metrics-upgrade-needed'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: mew.warning.withValues(alpha: dark ? 0.14 : 0.08),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: mew.warning.withValues(alpha: 0.42), width: 0.9),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                IconBadge(Icons.system_update_alt_rounded, size: 36, iconSize: 19, color: mew.warning),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t('需要升级远端服务器', 'Server upgrade required'),
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        t('缺少 GET /api/v1/node/metrics 接口', 'Missing GET /api/v1/node/metrics'),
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
            const SizedBox(height: 10),
            Text(
              t(
                '当前连接的云电脑运行较旧版本的 mewhubd，暂不支持实时系统监控接口（v2.2+）。请升级服务器拓展包后重试。',
                'The connected node runs an older mewhubd without live telemetry API (GET /api/v1/node/metrics, v2.2+). Upgrade the server WorkPack to enable monitoring.',
              ),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onUpgrade != null)
                  FilledButton.icon(
                    key: const ValueKey('metrics-upgrade-node-btn'),
                    style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: upgrading ? null : onUpgrade,
                    icon: upgrading
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.upgrade_rounded, size: 16),
                    label: Text(t('立即更新服务器', 'Upgrade server now')),
                  ),
                if (onOpenNodeDetail != null)
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: onOpenNodeDetail,
                    icon: const Icon(Icons.tune_rounded, size: 15),
                    label: Text(t('版本管理', 'Version & updates')),
                  ),
                OutlinedButton.icon(
                  onPressed: onRetry,
                  style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                  icon: const Icon(Icons.refresh_rounded, size: 15),
                  label: Text(t('重试', 'Retry')),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.subtleBorder, width: 0.8),
      ),
      child: Column(
        children: [
          Icon(
            isOnline ? Icons.monitor_heart_outlined : Icons.cloud_off_rounded,
            size: 28,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(height: 8),
          Text(
            error != null ? t('暂无法获取监控数据', 'Telemetry unavailable') : t('节点当前离线或暂无采样', 'Node offline — no metrics yet'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
          ),
          if (error != null) ...[
            const SizedBox(height: 4),
            Text(
              error!,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: onRetry,
            style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
            icon: const Icon(Icons.refresh_rounded, size: 15),
            label: Text(t('重试', 'Retry')),
          ),
        ],
      ),
    );
  }
}

class _GaugesSection extends StatelessWidget {
  const _GaugesSection({required this.metrics});

  final WorkNodeMetrics metrics;

  @override
  Widget build(BuildContext context) {
    final cpu = metrics.cpu;
    final mem = metrics.memory;
    final disk = metrics.disk;

    final cpuSub = '${cpu.cores > 0 ? '${cpu.cores}c · ' : ''}L1 ${cpu.load1.toStringAsFixed(2)}';
    final memSub = mem.totalBytes > 0
        ? '${formatStorageBytes(mem.usedBytes)} / ${formatStorageBytes(mem.totalBytes)}'
        : '—';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _ArcGaugeTile(label: 'CPU', percent: cpu.usagePercent, subtitle: cpuSub),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _ArcGaugeTile(label: t('内存', 'Memory'), percent: mem.usedPercent, subtitle: memSub),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _DiskUsageBarTile(disk: disk),
      ],
    );
  }
}

class _DiskUsageBarTile extends StatelessWidget {
  const _DiskUsageBarTile({required this.disk});

  final WorkDiskMetrics disk;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final reduceMotion = MewMotion.reduceMotion(context);
    final clamped = disk.usedPercent.clamp(0.0, 100.0);
    final color = _metricThresholdColor(clamped, dark);
    final fillStart = Color.lerp(color, Colors.white, dark ? 0.14 : 0.20) ?? color;
    final mount = disk.mountPath.trim();
    final usedStr = formatStorageBytes(disk.usedBytes);
    final totalStr = formatStorageBytes(disk.totalBytes);
    final freeBytes = disk.freeBytes > 0 ? disk.freeBytes : math.max(0, disk.totalBytes - disk.usedBytes);
    final freeStr = formatStorageBytes(freeBytes);

    return Container(
      key: const ValueKey('node-metrics-disk-bar'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.subtleBorder, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: dark ? 0.18 : 0.11),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(Icons.storage_rounded, size: 17, color: color),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        t('磁盘空间', 'Disk'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (mount.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: scheme.onSurface.withValues(alpha: dark ? 0.10 : 0.06),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            mount,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 10,
                              fontFamily: 'monospace',
                              color: scheme.onSurfaceVariant,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${clamped.toStringAsFixed(clamped < 10 ? 1 : 0)}%',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: color,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 10,
              color: scheme.onSurface.withValues(alpha: dark ? 0.12 : 0.08),
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(end: clamped / 100.0),
                duration: reduceMotion ? Duration.zero : MewMotion.standard,
                curve: Curves.easeOutCubic,
                builder: (context, value, _) {
                  final factor = value.clamp(0.0, 1.0);
                  if (factor <= 0.002) return const SizedBox.shrink();
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: factor,
                      heightFactor: 1.0,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          gradient: LinearGradient(colors: [fillStart, color]),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (disk.totalBytes > 0)
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 2,
              children: [
                Text(
                  t('已用 $usedStr / 共 $totalStr', '$usedStr / $totalStr used'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                Text(
                  t('可用 $freeStr', '$freeStr free'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface.withValues(alpha: 0.78),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            )
          else
            Text(
              '—',
              style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 11,
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
        ],
      ),
    );
  }
}

Color _metricThresholdColor(double percent, bool dark) {
  if (percent > 85) {
    return dark ? const Color(0xFFF07A6E) : const Color(0xFFC8463B);
  }
  if (percent >= 65) {
    return dark ? const Color(0xFFF0B44C) : const Color(0xFFC98014);
  }
  return dark ? const Color(0xFF56C995) : const Color(0xFF238A5C);
}

class _ArcGaugeTile extends StatelessWidget {
  const _ArcGaugeTile({required this.label, required this.percent, required this.subtitle});

  final String label;
  final double percent;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final clamped = percent.clamp(0.0, 100.0);
    final color = _metricThresholdColor(clamped, dark);

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.subtleBorder, width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 82,
            height: 70,
            child: CustomPaint(
              painter: _ArcGaugePainter(
                fraction: clamped / 100.0,
                activeColor: color,
                trackColor: scheme.onSurface.withValues(alpha: dark ? 0.12 : 0.08),
              ),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    '${clamped.toStringAsFixed(clamped < 10 ? 1 : 0)}%',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: color,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: 10.5,
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _ArcGaugePainter extends CustomPainter {
  const _ArcGaugePainter({required this.fraction, required this.activeColor, required this.trackColor});

  final double fraction;
  final Color activeColor;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height * 0.58);
    final radius = math.min(size.width, size.height) * 0.44;
    const strokeWidth = 7.5;
    const startAngle = math.pi * 0.78;
    const totalSweep = math.pi * 1.44;

    final rect = Rect.fromCircle(center: center, radius: radius);
    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, startAngle, totalSweep, false, trackPaint);

    if (fraction > 0.005) {
      final activePaint = Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(rect, startAngle, totalSweep * fraction.clamp(0.0, 1.0), false, activePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ArcGaugePainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.trackColor != trackColor;
}

class _HistorySparklineCard extends StatelessWidget {
  const _HistorySparklineCard({required this.metrics, required this.compact});

  final WorkNodeMetrics metrics;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cpuColor = dark ? const Color(0xFF6CB8E6) : const Color(0xFF2D82B5);
    final memColor = dark ? const Color(0xFF63BEA9) : const Color(0xFF2D8C7D);

    final samples = metrics.history;
    final hasHistory = samples.isNotEmpty;

    final cpuSpots = <FlSpot>[];
    final memSpots = <FlSpot>[];
    if (samples.length == 1) {
      final s = samples.first;
      cpuSpots.addAll([FlSpot(0, s.cpuPercent.clamp(0, 100)), FlSpot(1, s.cpuPercent.clamp(0, 100))]);
      memSpots.addAll([FlSpot(0, s.memoryPercent.clamp(0, 100)), FlSpot(1, s.memoryPercent.clamp(0, 100))]);
    } else {
      for (var i = 0; i < samples.length; i++) {
        final s = samples[i];
        cpuSpots.add(FlSpot(i.toDouble(), s.cpuPercent.clamp(0, 100)));
        memSpots.add(FlSpot(i.toDouble(), s.memoryPercent.clamp(0, 100)));
      }
    }

    final maxX = math.max(1.0, (samples.length <= 1 ? 1 : samples.length - 1).toDouble());
    final showDots = samples.length <= 2;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 14, 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.subtleBorder, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                t('负载趋势', 'Utilization Trend'),
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _LegendPill(label: 'CPU %', color: cpuColor),
                  _LegendPill(label: t('内存 %', 'RAM %'), color: memColor),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: compact ? 108 : 142,
            child: !hasHistory
                ? Center(
                    child: Text(
                      t('等待采集更多历史样本…', 'Waiting for trend samples…'),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  )
                : LineChart(
                    LineChartData(
                      minX: 0,
                      maxX: maxX,
                      minY: 0,
                      maxY: 100,
                      clipData: const FlClipData.all(),
                      gridData: FlGridData(
                        drawVerticalLine: false,
                        horizontalInterval: 50,
                        getDrawingHorizontalLine: (_) => FlLine(
                          color: scheme.outlineVariant.withValues(alpha: dark ? 0.45 : 0.65),
                          strokeWidth: 0.9,
                          dashArray: const [4, 4],
                        ),
                      ),
                      borderData: FlBorderData(show: false),
                      titlesData: FlTitlesData(
                        topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                        rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                        bottomTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                        leftTitles: AxisTitles(
                          sideTitles: SideTitles(
                            showTitles: true,
                            interval: 50,
                            reservedSize: 34,
                            getTitlesWidget: (value, meta) {
                              if (value != 0 && value != 50 && value != 100) {
                                return const SizedBox.shrink();
                              }
                              return SideTitleWidget(
                                meta: meta,
                                space: 4,
                                child: Text(
                                  '${value.round()}%',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    color: scheme.onSurfaceVariant,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      lineTouchData: LineTouchData(
                        handleBuiltInTouches: true,
                        touchTooltipData: LineTouchTooltipData(
                          getTooltipColor: (_) => scheme.onSurface,
                          fitInsideHorizontally: true,
                          fitInsideVertically: true,
                          getTooltipItems: (spots) {
                            return spots.map((spot) {
                              final isCpu = spot.barIndex == 0;
                              final sampleIdx = spot.x.round().clamp(0, samples.length - 1);
                              final tsMs = samples[sampleIdx].tsMs;
                              final timePrefix = isCpu && tsMs > 0 ? '${_formatClock(tsMs)}\n' : '';
                              return LineTooltipItem(
                                '$timePrefix${isCpu ? 'CPU' : t('内存', 'RAM')}: ${spot.y.toStringAsFixed(1)}%',
                                TextStyle(
                                  color: isCpu ? cpuColor : memColor,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              );
                            }).toList();
                          },
                        ),
                      ),
                      lineBarsData: [
                        LineChartBarData(
                          spots: cpuSpots,
                          isCurved: samples.length > 2,
                          preventCurveOverShooting: true,
                          color: cpuColor,
                          barWidth: 2.2,
                          dotData: FlDotData(show: showDots),
                          belowBarData: BarAreaData(
                            show: true,
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                cpuColor.withValues(alpha: dark ? 0.28 : 0.20),
                                cpuColor.withValues(alpha: 0),
                              ],
                            ),
                          ),
                        ),
                        LineChartBarData(
                          spots: memSpots,
                          isCurved: samples.length > 2,
                          preventCurveOverShooting: true,
                          color: memColor,
                          barWidth: 2.2,
                          dotData: FlDotData(show: showDots),
                          belowBarData: BarAreaData(
                            show: true,
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                memColor.withValues(alpha: dark ? 0.24 : 0.16),
                                memColor.withValues(alpha: 0),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _LegendPill extends StatelessWidget {
  const _LegendPill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: MewRadius.rPill),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6.5,
            height: 6.5,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(fontSize: 10.5, fontWeight: FontWeight.w700, color: color),
          ),
        ],
      ),
    );
  }
}

class _CompactSpecsRow extends StatelessWidget {
  const _CompactSpecsRow({required this.metrics});

  final WorkNodeMetrics metrics;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final parts = <String>[
      if (metrics.hostname.isNotEmpty) metrics.hostname,
      if (metrics.uptimeSec > 0) formatNodeUptime(metrics.uptimeSec),
      '${metrics.activeSessions} ${t('会话', 'sess')} · ${metrics.runningTurns} ${t('运行', 'active')}',
      if (metrics.disk.dataDirBytes > 0) '${t('数据', 'Data')} ${formatStorageBytes(metrics.disk.dataDirBytes)}',
    ];
    return Text(
      parts.join('  ·  '),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.labelSmall?.copyWith(
        color: scheme.onSurfaceVariant,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

class _SystemSpecsGrid extends StatelessWidget {
  const _SystemSpecsGrid({required this.metrics, this.latencyMs});

  final WorkNodeMetrics metrics;
  final int? latencyMs;

  @override
  Widget build(BuildContext context) {
    final cpu = metrics.cpu;
    final mem = metrics.memory;
    final disk = metrics.disk;

    final osArch = [if (metrics.os.isNotEmpty) metrics.os, if (metrics.arch.isNotEmpty) metrics.arch].join(' / ');
    final swapText = mem.swapTotalBytes > 0
        ? '${formatStorageBytes(mem.swapUsedBytes)} / ${formatStorageBytes(mem.swapTotalBytes)}'
        : t('未启用', 'None');
    final daemonText =
        '${metrics.processRssBytes > 0 ? formatStorageBytes(metrics.processRssBytes) : '—'} · ${metrics.goroutines} GR';

    final specs = <(String, String, IconData)>[
      (t('主机名', 'Hostname'), metrics.hostname.isNotEmpty ? metrics.hostname : '—', Icons.dns_outlined),
      (t('系统 / 架构', 'OS / Arch'), osArch.isNotEmpty ? osArch : '—', Icons.memory_outlined),
      (t('内核版本', 'Kernel'), metrics.kernel.isNotEmpty ? metrics.kernel : '—', Icons.layers_outlined),
      (t('运行时长', 'Uptime'), formatNodeUptime(metrics.uptimeSec), Icons.schedule_rounded),
      (
        t('负载均值', 'Load Avg'),
        '${cpu.load1.toStringAsFixed(2)} / ${cpu.load5.toStringAsFixed(2)} / ${cpu.load15.toStringAsFixed(2)}',
        Icons.show_chart_rounded,
      ),
      (t('CPU 型号', 'CPU Model'), cpu.model.isNotEmpty ? cpu.model : '—', Icons.developer_board_outlined),
      ('Swap', swapText, Icons.swap_horiz_rounded),
      (
        t('数据目录', 'Data Dir'),
        disk.dataDirBytes > 0 ? formatStorageBytes(disk.dataDirBytes) : '—',
        Icons.folder_outlined,
      ),
      ('mewhubd', daemonText, Icons.hub_outlined),
      (t('活跃会话 / 轮次', 'Sessions / Turns'), '${metrics.activeSessions} / ${metrics.runningTurns}', Icons.forum_outlined),
      (t('网络延迟', 'Latency'), latencyMs != null ? '${latencyMs}ms' : '—', Icons.speed_rounded),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 620 ? 3 : 2;
        const spacing = 8.0;
        final itemWidth = (constraints.maxWidth - spacing * (cols - 1)) / cols;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final spec in specs)
              SizedBox(
                width: itemWidth,
                child: _SpecTile(label: spec.$1, value: spec.$2, icon: spec.$3),
              ),
          ],
        );
      },
    );
  }
}

class _SpecTile extends StatelessWidget {
  const _SpecTile({required this.label, required this.value, required this.icon});

  final String label;
  final String value;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rSm,
        border: Border.all(color: mew.subtleBorder, width: 0.7),
      ),
      child: Row(
        children: [
          Icon(icon, size: 14.5, color: scheme.onSurfaceVariant),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(fontSize: 10, color: scheme.onSurfaceVariant),
                ),
                Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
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

/// Formats uptime seconds into compact `Xd Yh Zm` text.
String formatNodeUptime(int seconds) {
  if (seconds <= 0) return '—';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) return '${days}d ${hours}h ${minutes}m';
  if (hours > 0) return '${hours}h ${minutes}m';
  return '${math.max(1, minutes)}m';
}

String _formatClock(int tsMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(tsMs).toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}
