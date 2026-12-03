import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../data/backup.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../widgets/common.dart';

/// Confirms, then restores [bytes] into the running app. Returns whether the
/// backup was applied. Shared by the local file picker and the backup browser.
Future<bool> restoreBackupBytes(BuildContext context, Uint8List bytes) async {
  final app = context.read<AppState>();
  final store = context.read<SettingsStore>();
  final ok = await confirm(
    context,
    t('从备份恢复？', 'Restore from backup?'),
    message: t('设置会被替换，对话会按 ID 合并。', 'Settings are replaced; chats are merged by id.'),
    ok: t('恢复', 'Restore'),
  );
  if (!ok || !context.mounted) return false;
  try {
    final restored = await BackupService(app.db).restore(bytes, store.value);
    store.replace(restored);
    await store.flush();
    app.favoriteIds = await app.db.favoriteMessageIds();
    await app.refreshList();
    app.newChat();
    if (context.mounted) toast(context, t('恢复完成', 'Restored'));
    return true;
  } catch (e) {
    if (context.mounted) toast(context, '$e', error: true);
    return false;
  }
}
