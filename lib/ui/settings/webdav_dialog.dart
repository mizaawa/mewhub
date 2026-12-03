import 'package:flutter/material.dart';

import '../../core/i18n.dart';
import '../../data/models_misc.dart';

/// One dialog for the whole WebDAV server: URL, account, password and folder.
/// Returns null when dismissed; otherwise a trimmed config ready to store.
Future<WebDavConfig?> showWebDavDialog(BuildContext context, WebDavConfig current) => showDialog<WebDavConfig>(
  context: context,
  builder: (_) => _WebDavDialog(initial: current),
);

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

  @override
  void dispose() {
    _url.dispose();
    _user.dispose();
    _pass.dispose();
    _path.dispose();
    super.dispose();
  }

  void _save() {
    final url = _url.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) {
      setState(() => _error = t('请填写完整的 http(s):// 服务器地址', 'Enter a full http(s):// server URL'));
      return;
    }
    final path = _path.text.trim();
    Navigator.pop(
      context,
      widget.initial.copyWith(
        url: url,
        username: _user.text.trim(),
        password: _pass.text,
        path: path.isEmpty ? 'mewhub_backups' : path,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text(t('WebDAV 服务器', 'WebDAV server')),
      content: SingleChildScrollView(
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
              decoration: const InputDecoration(labelText: 'URL', hintText: 'https://dav.jianguoyun.com/dav/'),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('webdav-username'),
              controller: _user,
              textInputAction: TextInputAction.next,
              autocorrect: false,
              decoration: InputDecoration(labelText: t('账号', 'Account')),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('webdav-password'),
              controller: _pass,
              obscureText: _obscure,
              decoration: InputDecoration(
                labelText: t('密码 / 应用密码', 'Password / app password'),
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
              decoration: InputDecoration(
                labelText: t('远程目录', 'Remote folder'),
                hintText: 'mewhub_backups',
                helperText: t('备份会放在这个文件夹里，不存在时会自动创建', 'Backups go here; the folder is created when missing'),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, style: text.bodySmall?.copyWith(color: scheme.error)),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(Icons.lock_outline_rounded, size: 15, color: scheme.onSurfaceVariant),
                const SizedBox(width: 6),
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
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(t('取消', 'Cancel'))),
        FilledButton(onPressed: _save, child: Text(t('保存', 'Save'))),
      ],
    );
  }
}
