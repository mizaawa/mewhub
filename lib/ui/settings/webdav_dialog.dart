import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../data/backup.dart';
import '../../data/models_misc.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// One dialog for the whole WebDAV server: URL, account, password and folder.
/// Returns null when dismissed; otherwise a trimmed config ready to store.
Future<WebDavConfig?> showWebDavDialog(BuildContext context, WebDavConfig current) => showDialog<WebDavConfig>(
  context: context,
  builder: (_) => _WebDavDialog(initial: current),
);

enum _ProbeState { idle, testing, connected, failed }

class _WebDavDialog extends StatefulWidget {
  const _WebDavDialog({required this.initial});
  final WebDavConfig initial;

  @override
  State<_WebDavDialog> createState() => _WebDavDialogState();
}

class _WebDavDialogState extends State<_WebDavDialog> {
  late final TextEditingController _url = TextEditingController(text: widget.initial.url);
  late final TextEditingController _user = TextEditingController(text: widget.initial.username);
  late final TextEditingController _pass = TextEditingController(text: widget.initial.password);
  late final TextEditingController _path = TextEditingController(text: widget.initial.path);
  bool _obscure = true;
  String? _error;
  _ProbeState _probe = _ProbeState.idle;
  CancelToken? _probeCancel;

  @override
  void dispose() {
    _probeCancel?.cancel();
    _url.dispose();
    _user.dispose();
    _pass.dispose();
    _path.dispose();
    super.dispose();
  }

  WebDavConfig? _buildValidatedConfig() {
    final url = _url.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) {
      setState(() {
        _error = t('请填写完整的 http(s):// 服务器地址', 'Enter a full http(s):// server URL');
        _probe = _ProbeState.idle;
      });
      return null;
    }
    final path = _path.text.trim();
    return widget.initial.copyWith(
      url: url,
      username: _user.text.trim(),
      password: _pass.text,
      path: path.isEmpty ? 'mewhub_backups' : path,
    );
  }

  void _resetProbe() {
    if (_probe != _ProbeState.idle || _error != null) {
      setState(() {
        _probe = _ProbeState.idle;
        _error = null;
      });
    }
  }

  Future<void> _testConnection() async {
    final cfg = _buildValidatedConfig();
    if (cfg == null) return;
    _probeCancel?.cancel();
    final cancel = CancelToken();
    _probeCancel = cancel;
    setState(() {
      _probe = _ProbeState.testing;
      _error = null;
    });
    try {
      await WebDavClient(cfg).testConnection(cancel: cancel);
      if (!mounted || cancel.isCancelled) return;
      setState(() => _probe = _ProbeState.connected);
    } on http.RequestAbortedException {
      return;
    } catch (e) {
      if (!mounted || cancel.isCancelled) return;
      setState(() {
        _probe = _ProbeState.failed;
        _error = '$e';
      });
    }
  }

  void _save() {
    final cfg = _buildValidatedConfig();
    if (cfg == null) return;
    _probeCancel?.cancel();
    Navigator.pop(context, cfg);
  }

  Widget _statusBadge(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    return MewAnimatedSwitcher(
      duration: MewMotion.fast,
      slideOffset: 3,
      child: switch (_probe) {
        _ProbeState.testing => MewPillBadge(
          key: const ValueKey('probe-testing'),
          label: t('测试中…', 'Testing…'),
          icon: Icons.sync_rounded,
          color: scheme.primary,
          compact: true,
        ),
        _ProbeState.connected => MewPillBadge(
          key: const ValueKey('probe-ok'),
          label: MewL10n.webdavConnected,
          color: mew.success,
          dot: true,
          compact: true,
        ),
        _ProbeState.failed => MewPillBadge(
          key: const ValueKey('probe-fail'),
          label: t('连接失败', 'Failed'),
          color: scheme.error,
          dot: true,
          compact: true,
        ),
        _ProbeState.idle => MewPillBadge(
          key: ValueKey(widget.initial.configured ? 'probe-configured' : 'probe-empty'),
          label: widget.initial.configured ? MewL10n.providerConfigured : MewL10n.webdavNotConfigured,
          color: widget.initial.configured ? mew.accentPartner : scheme.onSurfaceVariant,
          dot: widget.initial.configured,
          compact: true,
        ),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final text = theme.textTheme;
    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(22, 20, 20, 8),
      contentPadding: const EdgeInsets.fromLTRB(22, 8, 22, 12),
      title: Row(
        children: [
          IconBadge(Icons.cloud_sync_rounded, color: scheme.primary, size: 36, iconSize: 19, radius: 11),
          const SizedBox(width: 12),
          Expanded(child: Text(t('WebDAV 服务器', 'WebDAV server'), maxLines: 1, overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 8),
          _statusBadge(context),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('webdav-url'),
                controller: _url,
                autofocus: widget.initial.url.isEmpty,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                onChanged: (_) => _resetProbe(),
                decoration: const InputDecoration(
                  labelText: 'URL',
                  hintText: 'https://dav.jianguoyun.com/dav/',
                  prefixIcon: Icon(Icons.link_rounded, size: 19),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('webdav-username'),
                controller: _user,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                onChanged: (_) => _resetProbe(),
                decoration: InputDecoration(
                  labelText: t('账号', 'Account'),
                  prefixIcon: const Icon(Icons.person_outline_rounded, size: 19),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('webdav-password'),
                controller: _pass,
                obscureText: _obscure,
                onChanged: (_) => _resetProbe(),
                decoration: InputDecoration(
                  labelText: t('密码 / 应用密码', 'Password / app password'),
                  prefixIcon: const Icon(Icons.key_rounded, size: 19),
                  suffixIcon: IconButton(
                    tooltip: _obscure ? t('显示密码', 'Show password') : t('隐藏密码', 'Hide password'),
                    icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
                onSubmitted: (_) => _save(),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('webdav-path'),
                controller: _path,
                autocorrect: false,
                onChanged: (_) => _resetProbe(),
                decoration: InputDecoration(
                  labelText: t('远程目录', 'Remote folder'),
                  hintText: 'mewhub_backups',
                  prefixIcon: const Icon(Icons.folder_outlined, size: 19),
                  helperText: t('备份会放在这个文件夹里，不存在时会自动创建', 'Backups go here; the folder is created when missing'),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.55),
                    borderRadius: MewRadius.rSm,
                    border: Border.all(color: scheme.error.withValues(alpha: 0.28)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _error!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(color: scheme.error),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: mew.subtleBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(Icons.lock_outline_rounded, size: 15, color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        t(
                          '密码保存在系统钥匙串；导出备份时若勾选「包含密钥」，它会一起写进文件',
                          'The password is stored in the system keychain; an export that includes secrets contains it',
                        ),
                        style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 18, 16),
      actions: [
        TextButton.icon(
          key: const ValueKey('webdav-test'),
          onPressed: _probe == _ProbeState.testing ? null : _testConnection,
          icon: _probe == _ProbeState.testing
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.wifi_tethering_rounded, size: 17),
          label: Text(t('测试连接', 'Test')),
        ),
        TextButton(onPressed: () => Navigator.pop(context), child: Text(t('取消', 'Cancel'))),
        FilledButton(onPressed: _save, child: Text(t('保存', 'Save'))),
      ],
    );
  }
}
