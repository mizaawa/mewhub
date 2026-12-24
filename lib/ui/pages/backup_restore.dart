import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../data/backup.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../export.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// Confirms, then restores [bytes] into the running app with live phase
/// progress. Returns whether the backup was applied. Shared by the local file
/// picker and the backup browser.
Future<bool> restoreBackupBytes(BuildContext context, Uint8List bytes, {String? fileName}) async {
  final app = context.read<AppState>();
  final store = context.read<SettingsStore>();
  final ok = await confirm(
    context,
    t('从备份恢复？', 'Restore from backup?'),
    message: t('设置会被替换，对话会按 ID 合并。', 'Settings are replaced; chats are merged by id.'),
    ok: t('恢复', 'Restore'),
  );
  if (!ok || !context.mounted) return false;

  final progress = ValueNotifier<BackupTransferProgress>(
    BackupTransferProgress(
      phase: BackupTransferPhase.extracting,
      totalBytes: bytes.length,
      fraction: 0.05,
      detail: fileName,
    ),
  );
  return _runTransferWithDialog<void>(
    context: context,
    kind: BackupTransferKind.restore,
    progress: progress,
    fileName: fileName,
    task: () async {
      final restored = await BackupService(app.db).restore(
        bytes,
        store.value,
        onProgress: (p) => progress.value = fileName == null || p.detail != null ? p : p.copyWith(detail: fileName),
      );
      store.replace(restored);
      await store.flush();
      app.favoriteIds = await app.db.favoriteMessageIds();
      await app.refreshList();
      app.newChat();
    },
    successMessage: (_) => t('恢复完成', 'Restored'),
  );
}

/// Packages a backup archive and uploads it to the configured WebDAV server
/// with real-time chunked transfer progress, atomic finalization, and cancel
/// support. Returns whether the upload succeeded.
Future<bool> runWebDavBackupUpload(BuildContext context, {required bool includeSecrets}) async {
  final store = context.read<SettingsStore>();
  final app = context.read<AppState>();
  final dav = store.value.webDav;
  if (!dav.configured) return false;

  final name = BackupService.fileName();
  final cancel = CancelToken();
  final progress = ValueNotifier<BackupTransferProgress>(
    BackupTransferProgress(phase: BackupTransferPhase.preparing, indeterminate: true, detail: name),
  );

  return _runTransferWithDialog<int>(
    context: context,
    kind: BackupTransferKind.upload,
    progress: progress,
    fileName: name,
    cancel: cancel,
    task: () async {
      final bytes = await BackupService(app.db).build(
        store.value,
        includeSecrets: includeSecrets,
        onProgress: (p) => progress.value = p.copyWith(detail: name),
      );
      if (cancel.isCancelled) throw http.RequestAbortedException();
      await WebDavClient(dav).upload(
        name,
        bytes,
        cancel: cancel,
        onTransferProgress: (p) => progress.value = p.copyWith(detail: name),
      );
      // The local copy only feeds the browser; a disk error must not turn a
      // completed upload into a failure message.
      try {
        await BackupLibrary.save(name, bytes);
      } catch (_) {}
      store.update((x) => x.copyWith(lastBackupAt: DateTime.now()));
      return bytes.length;
    },
    successMessage: (size) => t('已上传 ${MewL10n.formatBytes(size)}', 'Uploaded ${MewL10n.formatBytes(size)}'),
  );
}

/// Packages a local backup archive with live progress and hands it to the
/// platform save dialog. Returns whether a file was saved.
Future<bool> runLocalBackupExport(BuildContext context, {required bool includeSecrets}) async {
  final store = context.read<SettingsStore>();
  final app = context.read<AppState>();
  final name = BackupService.fileName();
  final progress = ValueNotifier<BackupTransferProgress>(
    BackupTransferProgress(phase: BackupTransferPhase.preparing, indeterminate: true, detail: name),
  );

  Uint8List? archiveBytes;
  final built = await _runTransferWithDialog<Uint8List>(
    context: context,
    kind: BackupTransferKind.exportLocal,
    progress: progress,
    fileName: name,
    task: () async {
      final bytes = await BackupService(app.db).build(
        store.value,
        includeSecrets: includeSecrets,
        onProgress: (p) => progress.value = p.copyWith(detail: name),
      );
      progress.value = BackupTransferProgress(
        phase: BackupTransferPhase.completed,
        transferredBytes: bytes.length,
        totalBytes: bytes.length,
        fraction: 1.0,
        detail: name,
      );
      return bytes;
    },
    onCompleted: (bytes) => archiveBytes = bytes,
  );
  if (!built || archiveBytes == null || !context.mounted) return false;
  try {
    final saved = await saveBytes(archiveBytes!, name, mime: 'application/zip');
    if (saved) {
      store.update((s) => s.copyWith(lastBackupAt: DateTime.now()));
      if (context.mounted) {
        final size = MewL10n.formatBytes(archiveBytes!.length);
        toast(context, t('已导出 $size', 'Exported $size'));
      }
      return true;
    }
    return false;
  } catch (e) {
    if (context.mounted) toast(context, '$e', error: true);
    return false;
  }
}

Future<bool> _runTransferWithDialog<T>({
  required BuildContext context,
  required BackupTransferKind kind,
  required ValueNotifier<BackupTransferProgress> progress,
  required Future<T> Function() task,
  CancelToken? cancel,
  String? fileName,
  void Function(T result)? onCompleted,
  String Function(T result)? successMessage,
}) async {
  final reduceMotion = MewMotion.reduceMotion(context);
  final navigator = Navigator.of(context, rootNavigator: true);
  var dialogOpen = true;
  var taskDone = false;

  void maybeDispose() {
    if (taskDone && !dialogOpen) progress.dispose();
  }

  final dialogFuture = showDialog<void>(
    context: context,
    barrierDismissible: false,
    useRootNavigator: true,
    builder: (dialogContext) => BackupTransferDialog(
      progress: progress,
      kind: kind,
      fileName: fileName,
      onCancel: cancel?.cancel,
      onClose: () => Navigator.of(dialogContext).pop(),
    ),
  );
  unawaited(
    dialogFuture.whenComplete(() {
      dialogOpen = false;
      maybeDispose();
    }),
  );

  try {
    final result = await task();
    onCompleted?.call(result);
    if (progress.value.phase != BackupTransferPhase.completed) {
      progress.value = progress.value.copyWith(
        phase: BackupTransferPhase.completed,
        fraction: 1.0,
        indeterminate: false,
      );
    }
    if (!reduceMotion) {
      await Future<void>.delayed(const Duration(milliseconds: 420));
    }
    if (dialogOpen && navigator.mounted) {
      navigator.pop();
    }
    await dialogFuture;
    if (successMessage != null && context.mounted) {
      toast(context, successMessage(result));
    }
    return true;
  } on http.RequestAbortedException {
    if (dialogOpen && navigator.mounted) {
      navigator.pop();
    }
    await dialogFuture;
    if (context.mounted) toast(context, t('已取消传输', 'Transfer cancelled'));
    return false;
  } catch (e) {
    if (dialogOpen) {
      progress.value = progress.value.copyWith(
        phase: BackupTransferPhase.failed,
        detail: '$e',
        clearSpeed: true,
        indeterminate: false,
      );
      await dialogFuture;
    } else if (context.mounted) {
      toast(context, '$e', error: true);
    }
    return false;
  } finally {
    taskDone = true;
    maybeDispose();
  }
}

/// Modal dialog presenting a live [BackupTransferProgressCard] with phase steps,
/// smooth progress animation, optional cancel action, and failure dismissal.
class BackupTransferDialog extends StatelessWidget {
  const BackupTransferDialog({
    super.key,
    required this.progress,
    required this.kind,
    this.title,
    this.fileName,
    this.onCancel,
    this.onClose,
  });

  final ValueNotifier<BackupTransferProgress> progress;
  final BackupTransferKind kind;
  final String? title;
  final String? fileName;
  final VoidCallback? onCancel;
  final VoidCallback? onClose;

  String _defaultTitle() => switch (kind) {
    BackupTransferKind.upload => MewL10n.backupUploadingTitle,
    BackupTransferKind.download => MewL10n.backupDownloadingTitle,
    BackupTransferKind.exportLocal => MewL10n.backupLocalExportTitle,
    BackupTransferKind.restore => MewL10n.backupLocalRestoreTitle,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final text = theme.textTheme;
    return ValueListenableBuilder<BackupTransferProgress>(
      valueListenable: progress,
      builder: (context, snapshot, _) {
        final canCancel =
            onCancel != null &&
            !snapshot.isTerminal &&
            snapshot.phase != BackupTransferPhase.finalizing &&
            snapshot.phase != BackupTransferPhase.restoring;
        final isFailed = snapshot.phase == BackupTransferPhase.failed;
        return PopScope(
          canPop: snapshot.isTerminal,
          child: Dialog(
            backgroundColor: mew.elevatedSurface,
            surfaceTintColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            shape: RoundedRectangleBorder(
              borderRadius: MewRadius.rXl,
              side: BorderSide(color: mew.cardBorder),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title ?? _defaultTitle(),
                            style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isFailed && onClose != null)
                          IconButton(
                            tooltip: t('关闭', 'Close'),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.close_rounded, size: 20),
                            onPressed: onClose,
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    BackupTransferProgressCard(progress: snapshot, kind: kind, fileName: fileName, embedded: true),
                    if (canCancel || isFailed) ...[
                      const SizedBox(height: 14),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (canCancel)
                            TextButton(
                              key: const ValueKey('backup-transfer-cancel'),
                              onPressed: onCancel,
                              child: Text(t('取消', 'Cancel')),
                            ),
                          if (isFailed)
                            FilledButton.tonal(
                              key: const ValueKey('backup-transfer-close'),
                              onPressed: onClose ?? () => Navigator.of(context).maybePop(),
                              child: Text(t('关闭', 'Close')),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Sleek animated card rendering real-time backup upload, download, export, or
/// restore progress: phase pills, animated bar, tabular percentage, byte counts,
/// smoothed speed, and completion/error states.
class BackupTransferProgressCard extends StatelessWidget {
  const BackupTransferProgressCard({
    super.key,
    required this.progress,
    required this.kind,
    this.fileName,
    this.compact = false,
    this.embedded = false,
    this.onCancel,
  });

  final BackupTransferProgress progress;
  final BackupTransferKind kind;
  final String? fileName;
  final bool compact;
  final bool embedded;
  final VoidCallback? onCancel;

  static String phaseLabel(BackupTransferPhase phase) => switch (phase) {
    BackupTransferPhase.preparing => MewL10n.backupPhasePreparing,
    BackupTransferPhase.archiving => MewL10n.backupPhaseArchiving,
    BackupTransferPhase.uploading => MewL10n.backupPhaseUploading,
    BackupTransferPhase.finalizing => MewL10n.backupPhaseFinalizing,
    BackupTransferPhase.downloading => MewL10n.backupPhaseDownloading,
    BackupTransferPhase.extracting => MewL10n.backupPhaseExtracting,
    BackupTransferPhase.restoring => MewL10n.backupPhaseRestoring,
    BackupTransferPhase.completed => MewL10n.backupPhaseCompleted,
    BackupTransferPhase.failed => MewL10n.backupPhaseFailed,
  };

  static IconData phaseIcon(BackupTransferPhase phase) => switch (phase) {
    BackupTransferPhase.preparing => Icons.tune_rounded,
    BackupTransferPhase.archiving => Icons.inventory_2_outlined,
    BackupTransferPhase.uploading => Icons.cloud_upload_rounded,
    BackupTransferPhase.finalizing => Icons.verified_outlined,
    BackupTransferPhase.downloading => Icons.cloud_download_rounded,
    BackupTransferPhase.extracting => Icons.unarchive_outlined,
    BackupTransferPhase.restoring => Icons.settings_backup_restore_rounded,
    BackupTransferPhase.completed => Icons.check_circle_rounded,
    BackupTransferPhase.failed => Icons.error_outline_rounded,
  };

  List<({String label, Set<BackupTransferPhase> phases})> _steps() => switch (kind) {
    BackupTransferKind.upload => [
      (label: t('打包', 'Pack'), phases: {BackupTransferPhase.preparing, BackupTransferPhase.archiving}),
      (label: t('上传', 'Upload'), phases: {BackupTransferPhase.uploading}),
      (label: t('确认', 'Finalize'), phases: {BackupTransferPhase.finalizing}),
    ],
    BackupTransferKind.download => [
      (label: t('连接', 'Connect'), phases: {BackupTransferPhase.preparing}),
      (label: t('下载', 'Download'), phases: {BackupTransferPhase.downloading}),
      (label: t('完成', 'Done'), phases: {BackupTransferPhase.completed}),
    ],
    BackupTransferKind.exportLocal => [
      (label: t('准备', 'Prepare'), phases: {BackupTransferPhase.preparing}),
      (label: t('打包', 'Pack'), phases: {BackupTransferPhase.archiving}),
    ],
    BackupTransferKind.restore => [
      (label: t('解压', 'Extract'), phases: {BackupTransferPhase.preparing, BackupTransferPhase.extracting}),
      (label: t('恢复', 'Restore'), phases: {BackupTransferPhase.restoring}),
    ],
  };

  int _activeStepIndex(List<({String label, Set<BackupTransferPhase> phases})> steps) {
    if (progress.phase == BackupTransferPhase.completed) return steps.length;
    for (var i = 0; i < steps.length; i++) {
      if (steps[i].phases.contains(progress.phase)) return i;
    }
    return 0;
  }

  String? _bytesText() {
    final total = progress.totalBytes;
    if (total != null && total > 0) {
      return '${MewL10n.formatBytes(progress.transferredBytes)} / ${MewL10n.formatBytes(total)}';
    }
    if (progress.transferredBytes > 0) {
      return '${MewL10n.transferTransferredLabel} ${MewL10n.formatBytes(progress.transferredBytes)}';
    }
    return null;
  }

  String? _itemsText() {
    final total = progress.totalItems;
    if (total == null || total <= 0) return null;
    final done = (progress.completedItems ?? 0).clamp(0, total);
    return t('$done / $total 项', '$done / $total items');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final text = theme.textTheme;
    final reduceMotion = MewMotion.reduceMotion(context);
    final animDuration = MewMotion.duration(context, MewMotion.fast);

    final isCompleted = progress.phase == BackupTransferPhase.completed;
    final isFailed = progress.phase == BackupTransferPhase.failed;
    final accent = isFailed
        ? scheme.error
        : isCompleted
        ? mew.success
        : scheme.primary;
    final fraction = progress.effectiveFraction;
    final speed = (!progress.isTerminal && progress.bytesPerSecond != null && progress.bytesPerSecond! > 0)
        ? MewL10n.formatTransferSpeed(progress.bytesPerSecond!)
        : '';
    final bytesLabel = _bytesText();
    final itemsLabel = _itemsText();
    final caption = isFailed
        ? null
        : (fileName ?? (progress.detail != null && progress.detail!.isNotEmpty ? progress.detail : null));
    final steps = _steps();
    final activeIndex = _activeStepIndex(steps);

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!compact && steps.length > 1) ...[
          _PhaseStepper(
            steps: [for (final s in steps) s.label],
            activeIndex: activeIndex,
            failed: isFailed,
            completed: isCompleted,
            accent: accent,
            duration: animDuration,
          ),
          const SizedBox(height: 14),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            MewAnimatedSurface(
              width: compact ? 34 : 40,
              height: compact ? 34 : 40,
              alignment: Alignment.center,
              color: accent.withValues(alpha: 0.14),
              borderColor: accent.withValues(alpha: 0.26),
              borderRadius: BorderRadius.circular(compact ? 11 : 13),
              child: MewAnimatedSwitcher(
                duration: MewMotion.fast,
                slideOffset: 4,
                child: Icon(
                  phaseIcon(progress.phase),
                  key: ValueKey(progress.phase),
                  size: compact ? 18 : 21,
                  color: accent,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  MewAnimatedSwitcher(
                    duration: MewMotion.fast,
                    slideOffset: 4,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      phaseLabel(progress.phase),
                      key: ValueKey(progress.phase),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: (compact ? text.bodyMedium : text.titleSmall)?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: isFailed ? scheme.error : scheme.onSurface,
                      ),
                    ),
                  ),
                  if (caption != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      caption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            _PercentReadout(fraction: fraction, phase: progress.phase, accent: accent, reduceMotion: reduceMotion),
            if (compact && onCancel != null && !progress.isTerminal) ...[
              const SizedBox(width: 4),
              IconButton(
                tooltip: t('取消', 'Cancel'),
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close_rounded, size: 18, color: scheme.onSurfaceVariant),
                onPressed: onCancel,
              ),
            ],
          ],
        ),
        SizedBox(height: compact ? 10 : 14),
        BackupTransferProgressBar(
          fraction: isFailed ? (fraction ?? 1.0) : fraction,
          phase: progress.phase,
          height: compact ? 6 : 8,
        ),
        if (bytesLabel != null || itemsLabel != null || speed.isNotEmpty) ...[
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (bytesLabel != null)
                  Text(
                    bytesLabel,
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                if (itemsLabel != null)
                  Text(
                    itemsLabel,
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                if (speed.isNotEmpty && speed != '—')
                  MewPillBadge(label: speed, icon: Icons.speed_rounded, color: scheme.primary, compact: true),
              ],
            ),
          ),
        ],
        if (isFailed && progress.detail != null && progress.detail!.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: scheme.errorContainer.withValues(alpha: 0.55),
              borderRadius: MewRadius.rSm,
              border: Border.all(color: scheme.error.withValues(alpha: 0.25)),
            ),
            child: Text(
              progress.detail!,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(color: scheme.onErrorContainer),
            ),
          ),
        ],
      ],
    );

    if (embedded) return content;

    return MewAnimatedSurface(
      padding: EdgeInsets.all(compact ? 12 : 16),
      color: mew.cardSurface,
      borderColor: isFailed ? scheme.error.withValues(alpha: 0.35) : mew.cardBorder,
      borderRadius: compact ? MewRadius.rMd : MewRadius.rLg,
      boxShadow: theme.brightness == Brightness.dark ? null : MewShadows.soft(context),
      child: content,
    );
  }
}

/// Smoothly animated progress bar wrapping [MewAnimatedProgressBar] with
/// phase-semantic colors (primary active gradient, success green, error red).
class BackupTransferProgressBar extends StatelessWidget {
  const BackupTransferProgressBar({super.key, required this.fraction, required this.phase, this.height = 8});

  final double? fraction;
  final BackupTransferPhase phase;
  final double height;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final isCompleted = phase == BackupTransferPhase.completed;
    final isFailed = phase == BackupTransferPhase.failed;
    final color = isFailed
        ? scheme.error
        : isCompleted
        ? mew.success
        : scheme.primary;
    final glowColor = isFailed
        ? scheme.error
        : isCompleted
        ? Color.lerp(mew.success, Colors.white, 0.2)!
        : Color.lerp(scheme.primary, mew.accentGlow, 0.55)!;
    return MewAnimatedProgressBar(value: fraction, height: height, color: color, glowColor: glowColor);
  }
}

class _PercentReadout extends StatelessWidget {
  const _PercentReadout({
    required this.fraction,
    required this.phase,
    required this.accent,
    required this.reduceMotion,
  });

  final double? fraction;
  final BackupTransferPhase phase;
  final Color accent;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    if (phase == BackupTransferPhase.failed) {
      return Icon(Icons.warning_amber_rounded, size: 20, color: scheme.error);
    }
    if (fraction == null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: MewRadius.rPill),
        child: Text(
          '…',
          style: text.labelMedium?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w700),
        ),
      );
    }
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: fraction!.clamp(0.0, 1.0)),
      duration: reduceMotion ? Duration.zero : MewMotion.fast,
      curve: MewMotion.decelerate,
      builder: (context, value, _) => Text(
        '${(value * 100).round()}%',
        style: text.titleSmall?.copyWith(
          color: accent,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _PhaseStepper extends StatelessWidget {
  const _PhaseStepper({
    required this.steps,
    required this.activeIndex,
    required this.failed,
    required this.completed,
    required this.accent,
    required this.duration,
  });

  final List<String> steps;
  final int activeIndex;
  final bool failed;
  final bool completed;
  final Color accent;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        for (var i = 0; i < steps.length; i++) ...[
          if (i > 0)
            Expanded(
              child: AnimatedContainer(
                duration: duration,
                height: 2,
                margin: const EdgeInsets.symmetric(horizontal: 6),
                decoration: BoxDecoration(
                  color: i <= activeIndex ? accent.withValues(alpha: 0.55) : scheme.outlineVariant,
                  borderRadius: MewRadius.rPill,
                ),
              ),
            ),
          Flexible(
            flex: 0,
            child: _StepPill(
              label: steps[i],
              done: completed || i < activeIndex,
              active: !completed && !failed && i == activeIndex,
              failed: failed && i == activeIndex.clamp(0, steps.length - 1),
              accent: accent,
              duration: duration,
              textStyle: text.labelSmall,
            ),
          ),
        ],
      ],
    );
  }
}

class _StepPill extends StatelessWidget {
  const _StepPill({
    required this.label,
    required this.done,
    required this.active,
    required this.failed,
    required this.accent,
    required this.duration,
    required this.textStyle,
  });

  final String label;
  final bool done;
  final bool active;
  final bool failed;
  final Color accent;
  final Duration duration;
  final TextStyle? textStyle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = failed
        ? scheme.errorContainer.withValues(alpha: 0.7)
        : active
        ? accent.withValues(alpha: 0.14)
        : done
        ? accent.withValues(alpha: 0.1)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.7);
    final fg = failed
        ? scheme.error
        : (active || done)
        ? accent
        : scheme.onSurfaceVariant;
    return AnimatedContainer(
      duration: duration,
      curve: MewMotion.decelerate,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: MewRadius.rPill,
        border: Border.all(
          color: failed
              ? scheme.error.withValues(alpha: 0.35)
              : active
              ? accent.withValues(alpha: 0.4)
              : Colors.transparent,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (done) ...[
            Icon(Icons.check_rounded, size: 12, color: fg),
            const SizedBox(width: 3),
          ] else if (failed) ...[
            Icon(Icons.close_rounded, size: 12, color: fg),
            const SizedBox(width: 3),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textStyle?.copyWith(color: fg, fontWeight: active || done ? FontWeight.w600 : FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}
