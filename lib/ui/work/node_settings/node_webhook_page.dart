import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n.dart';
import '../../../data/settings.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../widgets/common.dart';
import '../../widgets/mew_dropdown.dart';
import 'node_settings_shared.dart';

/// Secondary sub-page for per-node background notification webhook overrides
/// and live test delivery.
class NodeWebhookPage extends StatefulWidget {
  const NodeWebhookPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeWebhookPage> createState() => _NodeWebhookPageState();
}

class _NodeWebhookPageState extends State<NodeWebhookPage> {
  final TextEditingController _webhookUrlCtrl = TextEditingController();
  final TextEditingController _webhookTokenCtrl = TextEditingController();
  final TextEditingController _webhookChatIdCtrl = TextEditingController();

  bool _hydrated = false;
  bool _obscureWebhookToken = true;
  bool _testingWebhook = false;

  @override
  void dispose() {
    _webhookUrlCtrl.dispose();
    _webhookTokenCtrl.dispose();
    _webhookChatIdCtrl.dispose();
    super.dispose();
  }

  void _hydrateOnce(WorkNode node) {
    if (_hydrated) return;
    _hydrated = true;
    final wh = node.webhookOverride;
    if (wh != null) {
      _webhookUrlCtrl.text = wh.url;
      _webhookTokenCtrl.text = wh.token;
      _webhookChatIdCtrl.text = wh.chatId;
    }
  }

  Future<void> _saveWebhookOverride(WorkAppState work, WorkNode node, {WorkWebhookConfig? override}) async {
    final next =
        override ??
        (node.webhookOverride ?? const WorkWebhookConfig(enabled: true)).copyWith(
          url: _webhookUrlCtrl.text.trim(),
          token: _webhookTokenCtrl.text.trim(),
          chatId: _webhookChatIdCtrl.text.trim(),
        );
    await work.saveNode(node.copyWith(webhookOverride: next));
  }

  Future<void> _sendTestWebhook(WorkAppState work, WorkNode node) async {
    if (_testingWebhook) return;
    setState(() => _testingWebhook = true);
    try {
      if (node.webhookOverride != null) {
        await _saveWebhookOverride(work, node);
      }
      await work.sendTestWebhook(node.id);
      if (mounted) toast(context, t('测试提醒已发送', 'Test webhook sent'));
    } catch (e) {
      if (mounted) toast(context, t('发送测试提醒失败：$e', 'Test webhook failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _testingWebhook = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final settings = context.watch<SettingsStore>().value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('后台提醒 Webhook', 'Background Alert Webhook'));
    }

    _hydrateOnce(node);

    final palette = NodeSettingsPalette.of(context);
    final whOverride = node.webhookOverride;

    return Scaffold(
      appBar: AppBar(title: Text(t('后台提醒 Webhook', 'Background Alert Webhook'))),
      body: NodeSettingsScrollView(
        children: [
          SettingsGroup(
            index: 0,
            title: t('节点提醒通道', 'Node alert channel'),
            dividerIndent: 66,
            footer: t(
              '开启节点专属 Webhook 后，该云电脑上的审批等待与任务完成通知将优先发送到下方通道；关闭则自动继承全局设置。',
              'When enabled, approval requests and completion alerts from this node use this override instead of the global webhook.',
            ),
            children: [
              SwitchListTile(
                key: const ValueKey('node-detail-webhook-override-switch'),
                secondary: IconBadge(Icons.notifications_active_outlined, color: palette.rose),
                title: Text(t('为此节点单独配置 Webhook', 'Override global webhook for this node')),
                subtitle: Text(
                  whOverride != null
                      ? t('当前使用节点专属通道：${whOverride.provider}', 'Using node override: ${whOverride.provider}')
                      : t(
                          settings.work.globalWebhook.configured
                              ? '继承全局提醒（${settings.work.globalWebhook.provider}）'
                              : '继承全局提醒（未配置）',
                          settings.work.globalWebhook.configured
                              ? 'Inheriting global webhook (${settings.work.globalWebhook.provider})'
                              : 'Inheriting global webhook (not configured)',
                        ),
                ),
                value: whOverride != null,
                onChanged: (enabled) {
                  if (enabled) {
                    final base = WorkWebhookConfig.fromSettings(settings.work.globalWebhook).copyWith(enabled: true);
                    _webhookUrlCtrl.text = base.url;
                    _webhookTokenCtrl.text = base.token;
                    _webhookChatIdCtrl.text = base.chatId;
                    unawaited(work.saveNode(node.copyWith(webhookOverride: base)));
                  } else {
                    unawaited(work.saveNode(node.copyWith(webhookOverride: null)));
                  }
                },
              ),
              if (whOverride != null) ...[
                NodeResponsiveDropdownRow(
                  leading: IconBadge(Icons.hub_outlined, color: palette.indigo),
                  title: t('推送通道类型', 'Channel provider'),
                  dropdown: MewDropdownButton<String>(
                    key: const ValueKey('node-detail-webhook-provider-dropdown'),
                    compact: true,
                    title: t('推送通道类型', 'Channel provider'),
                    value: WorkWebhookSettings.supportedProviders.contains(whOverride.provider)
                        ? whOverride.provider
                        : 'bark',
                    options: [
                      for (final p in WorkWebhookSettings.supportedProviders)
                        MewDropdownOption<String>(value: p, label: p.toUpperCase()),
                    ],
                    onChanged: (v) =>
                        unawaited(_saveWebhookOverride(work, node, override: whOverride.copyWith(provider: v))),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) unawaited(_saveWebhookOverride(work, node));
                    },
                    child: TextField(
                      controller: _webhookUrlCtrl,
                      autocorrect: false,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('Webhook URL', 'Webhook URL'),
                        hintText: 'https://api.day.app/YOUR_KEY',
                      ),
                      onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) unawaited(_saveWebhookOverride(work, node));
                    },
                    child: TextField(
                      controller: _webhookTokenCtrl,
                      obscureText: _obscureWebhookToken,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('密钥 / Bot Token（可选）', 'Secret / Bot Token (optional)'),
                        suffixIcon: IconButton(
                          icon: Icon(_obscureWebhookToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                          onPressed: () => setState(() => _obscureWebhookToken = !_obscureWebhookToken),
                        ),
                      ),
                      onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                    ),
                  ),
                ),
                if (whOverride.provider == 'telegram')
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Focus(
                      onFocusChange: (focused) {
                        if (!focused) unawaited(_saveWebhookOverride(work, node));
                      },
                      child: TextField(
                        controller: _webhookChatIdCtrl,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          isDense: true,
                          labelText: 'Telegram Chat ID',
                          hintText: '-1001234567890',
                        ),
                        onSubmitted: (_) => unawaited(_saveWebhookOverride(work, node)),
                      ),
                    ),
                  ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('node-detail-test-webhook-btn'),
                    onPressed: _testingWebhook ? null : () => unawaited(_sendTestWebhook(work, node)),
                    icon: _testingWebhook
                        ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.send_rounded, size: 17),
                    label: Text(t('发送测试提醒', 'Send test notification')),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
