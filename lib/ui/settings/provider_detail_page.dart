import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/factory.dart';
import '../../ai/message.dart';
import '../../ai/model_registry.dart';
import '../../ai/provider.dart';
import '../../ai/provider_config.dart';
import '../../ai/share_codec.dart';
import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../core/util.dart';
import '../../data/provider_branding.dart';
import '../../data/proxy_config.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import '../widgets/provider_logo.dart';
import 'model_edit_sheet.dart';
import 'providers_page.dart';
import 'qr_pages.dart';

class ProviderDetailPage extends StatefulWidget {
  const ProviderDetailPage({super.key, required this.providerId, this.initialProvider});

  final String providerId;

  /// When provided, opens directly in creation/setup mode for a new provider
  /// draft without requiring an intermediate chooser step.
  final ProviderConfig? initialProvider;

  @override
  State<ProviderDetailPage> createState() => _ProviderDetailPageState();
}

class _QuickPreset {
  const _QuickPreset({
    required this.label,
    required this.name,
    required this.kind,
    required this.baseUrl,
    this.useResponsesApi = false,
    this.promptCaching = false,
    this.balanceUrl = '',
    this.balancePath = '',
  });

  final String label;
  final String name;
  final ProviderKind kind;
  final String baseUrl;
  final bool useResponsesApi;
  final bool promptCaching;
  final String balanceUrl;
  final String balancePath;
}

const _quickPresets = <_QuickPreset>[
  _QuickPreset(
    label: 'OpenAI',
    name: 'OpenAI',
    kind: ProviderKind.openai,
    baseUrl: 'https://api.openai.com/v1',
    useResponsesApi: true,
  ),
  _QuickPreset(
    label: 'Anthropic',
    name: 'Anthropic',
    kind: ProviderKind.anthropic,
    baseUrl: 'https://api.anthropic.com/v1',
    promptCaching: true,
  ),
  _QuickPreset(
    label: 'Gemini',
    name: 'Gemini',
    kind: ProviderKind.google,
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
  ),
  _QuickPreset(
    label: 'DeepSeek',
    name: 'DeepSeek',
    kind: ProviderKind.openai,
    baseUrl: 'https://api.deepseek.com/v1',
    balanceUrl: '{{baseUrl}}/user/balance',
    balancePath: 'balance_infos.0.total_balance',
  ),
  _QuickPreset(
    label: 'OpenRouter',
    name: 'OpenRouter',
    kind: ProviderKind.openai,
    baseUrl: 'https://openrouter.ai/api/v1',
    balanceUrl: '{{baseUrl}}/credits',
    balancePath: 'data.total_credits',
  ),
  _QuickPreset(
    label: 'SiliconFlow',
    name: '硅基流动 SiliconFlow',
    kind: ProviderKind.openai,
    baseUrl: 'https://api.siliconflow.cn/v1',
    balanceUrl: '{{baseUrl}}/user/info',
    balancePath: 'data.totalBalance',
  ),
  _QuickPreset(
    label: 'Moonshot',
    name: '月之暗面 Moonshot',
    kind: ProviderKind.openai,
    baseUrl: 'https://api.moonshot.cn/v1',
    balanceUrl: '{{baseUrl}}/users/me/balance',
    balancePath: 'data.available_balance',
  ),
  _QuickPreset(label: 'xAI', name: 'xAI', kind: ProviderKind.openai, baseUrl: 'https://api.x.ai/v1'),
];

class _ProviderDetailPageState extends State<ProviderDetailPage> {
  late final SettingsStore _store = context.read<SettingsStore>();
  late final bool _isNew =
      widget.initialProvider != null && !_store.value.providers.any((e) => e.id == widget.providerId);
  late ProviderConfig _p =
      widget.initialProvider ?? _store.value.providers.firstWhere((e) => e.id == widget.providerId);
  late bool _persisted = !_isNew;
  late final _name = TextEditingController(text: _p.name);
  late final _url = TextEditingController(text: _p.baseUrl);
  late final _key = TextEditingController(text: _p.apiKey);
  late final _chatPath = TextEditingController(text: _p.chatPath);
  late final _respPath = TextEditingController(text: _p.responsesPath);
  late final _balUrl = TextEditingController(text: _p.balanceUrl);
  late final _balPath = TextEditingController(text: _p.balancePath);
  bool _obscure = true;
  bool _fetching = false;
  bool _deleted = false;
  String? _balance;
  String? _activePreset;

  bool get _hasDraftEdits {
    final init = widget.initialProvider;
    if (init == null) return true;
    return _persisted ||
        _key.text.trim().isNotEmpty ||
        _name.text.trim() != init.name ||
        _url.text.trim() != init.baseUrl ||
        _p.kind != init.kind ||
        _p.useResponsesApi != init.useResponsesApi ||
        _p.models.isNotEmpty ||
        _p.proxyId.isNotEmpty;
  }

  @override
  void dispose() {
    for (final c in [_name, _url, _key, _chatPath, _respPath, _balUrl, _balPath]) {
      c.dispose();
    }
    super.dispose();
  }

  void _save(ProviderConfig p) {
    _persisted = true;
    setState(() => _p = p);
    _store.upsertProvider(p);
  }

  ProviderConfig _collectFields() => _p.copyWith(
    name: _name.text.trim().isEmpty ? _p.name : _name.text.trim(),
    baseUrl: _url.text.trim(),
    apiKey: _key.text.trim(),
    chatPath: _chatPath.text.trim().isEmpty ? '/chat/completions' : _chatPath.text.trim(),
    responsesPath: _respPath.text.trim().isEmpty ? '/responses' : _respPath.text.trim(),
    balanceUrl: _balUrl.text.trim(),
    balancePath: _balPath.text.trim(),
  );

  void _saveFields() => _save(_collectFields());

  void _applyPreset(_QuickPreset preset) {
    HapticFeedback.selectionClick();
    _name.text = preset.name;
    _url.text = preset.baseUrl;
    _balUrl.text = preset.balanceUrl;
    _balPath.text = preset.balancePath;
    _activePreset = preset.label;
    _save(
      _p.copyWith(
        name: preset.name,
        kind: preset.kind,
        baseUrl: preset.baseUrl,
        useResponsesApi: preset.useResponsesApi,
        promptCaching: preset.promptCaching,
        balanceUrl: preset.balanceUrl,
        balancePath: preset.balancePath,
      ),
    );
  }

  void _changeProtocol(String? value) {
    if (value == null) return;
    final kind = switch (value) {
      'anthropic' => ProviderKind.anthropic,
      'google' => ProviderKind.google,
      _ => ProviderKind.openai,
    };
    final currentUrl = _url.text.trim().replaceAll(RegExp(r'/+$'), '');
    if (kind != _p.kind && currentUrl == _p.kind.defaultBaseUrl) {
      _url.text = kind.defaultBaseUrl;
    }
    _save(_p.copyWith(kind: kind, useResponsesApi: value == 'responses', baseUrl: _url.text.trim()));
  }

  Future<void> _pasteApiKey() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final pasted = data?.text?.trim() ?? '';
    if (pasted.isEmpty) {
      if (mounted) toast(context, t('剪贴板为空', 'Clipboard is empty'), error: true);
      return;
    }
    await HapticFeedback.selectionClick();
    _key.text = pasted;
    _saveFields();
    if (mounted) toast(context, t('已粘贴 API Key', 'Pasted API key'));
  }

  Future<void> _importFromQr() async {
    final code = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const QrScanPage()));
    if (code == null || !mounted) return;
    final imported = await importProviderCode(context, code);
    if (imported && mounted && _isNew && !_persisted) {
      _deleted = true;
      Navigator.of(context).pop();
    }
  }

  Future<void> _importFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text == null || !mounted) return;
    final imported = await importProviderCode(context, data!.text!);
    if (imported && mounted && _isNew && !_persisted) {
      _deleted = true;
      Navigator.of(context).pop();
    }
  }

  Future<void> _fetchModels() async {
    _saveFields();
    setState(() => _fetching = true);
    try {
      final remote = await providerFor(_p).listModels();
      if (!mounted) return;
      final picked = await showModalBottomSheet<List<RemoteModel>>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) => _RemoteModelSheet(remote: remote, existing: _p.models.map((m) => m.modelId).toSet()),
      );
      if (picked == null || picked.isEmpty) return;
      final existing = _p.models.map((m) => m.modelId).toSet();
      final add = [
        for (final r in picked)
          if (!existing.contains(r.id)) ModelRegistry.guess(r.id, displayName: r.name),
      ];
      _save(_p.copyWith(models: [..._p.models, ...add]));
      if (mounted) toast(context, t('已添加 ${add.length} 个模型', 'Added ${add.length} models'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  Future<void> _test() async {
    _saveFields();
    final chat = _p.models.where((m) => m.type == ModelType.chat).toList();
    if (chat.isEmpty) {
      toast(context, t('先添加一个对话模型', 'Add a chat model first'), error: true);
      return;
    }
    final model = chat.length == 1
        ? chat.first
        : await showModalBottomSheet<ModelConfig>(
            context: context,
            builder: (ctx) => ListView(
              shrinkWrap: true,
              children: [
                for (final m in chat) ListTile(title: Text(m.displayName), onTap: () => Navigator.pop(ctx, m)),
              ],
            ),
          );
    if (model == null || !mounted) return;
    final sw = Stopwatch()..start();
    toast(context, t('测试中…', 'Testing…'));
    try {
      final buf = StringBuffer();
      await for (final c in providerFor(_p).stream([
        ChatMessage.text(Role.user, 'Reply with the single word: pong'),
      ], GenerationParams(model: model, maxTokens: 64, reasoning: ReasoningLevel.off))) {
        if (c is TextDelta) buf.write(c.text);
      }
      if (!mounted) return;
      toast(
        context,
        t(
          '连接成功 ${sw.elapsedMilliseconds}ms：${truncate(buf.toString().trim(), 40)}',
          'OK in ${sw.elapsedMilliseconds}ms: ${truncate(buf.toString().trim(), 40)}',
        ),
      );
    } catch (e) {
      if (mounted) toast(context, t('连接失败：$e', 'Failed: $e'), error: true);
    }
  }

  Future<void> _queryBalance() async {
    _saveFields();
    if (_p.balanceUrl.isEmpty) return;
    try {
      final url = _p.balanceUrl.replaceAll('{{baseUrl}}', _p.trimmedBaseUrl);
      final j = await Net.json(
        'GET',
        Uri.parse(url),
        headers: {'Authorization': 'Bearer ${_p.keys.firstOrNull ?? ''}', 'x-api-key': _p.keys.firstOrNull ?? ''},
        providerId: _p.id,
      );
      dynamic cur = j;
      for (final seg in _p.balancePath.split('.').where((e) => e.isNotEmpty)) {
        final i = int.tryParse(seg);
        cur = i != null && cur is List ? (i < cur.length ? cur[i] : null) : (cur is Map ? cur[seg] : null);
      }
      if (!mounted) return;
      setState(() => _balance = cur is Map || cur is List ? jsonEncode(cur) : cur?.toString() ?? jsonEncode(j));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  void _share() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _ShareSheet(provider: _p),
    );
  }

  Future<void> _openZako() async {
    try {
      final opened = await launchUrl(Uri.parse(zakoWebsite), mode: LaunchMode.externalApplication);
      if (!opened && mounted) toast(context, t('无法打开官网', 'Could not open the website'), error: true);
    } catch (_) {
      if (mounted) toast(context, t('无法打开官网', 'Could not open the website'), error: true);
    }
  }

  Future<void> _selectProxy(List<ProxyConfig> proxies) async {
    if (proxies.isEmpty) {
      final openSettings = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('还没有代理', 'No proxies configured')),
          content: Text(t('请先到「设置 → 网络 → HTTP 代理」添加代理。', 'Add a proxy first in Settings → Network → HTTP proxy.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('取消', 'Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(t('去设置', 'Open settings'))),
          ],
        ),
      );
      if (openSettings == true && mounted) await Navigator.of(context).pushNamed('/settings/network/proxies');
      return;
    }
    final selected = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.settings_ethernet_rounded),
            title: Text(t('使用网络默认代理', 'Use network default')),
            subtitle: Text(t('跟随设置 → 网络', 'Follow Settings → Network')),
            trailing: _p.proxyId.isEmpty ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(ctx, ''),
          ),
          for (final proxy in proxies)
            ListTile(
              leading: const Icon(Icons.vpn_lock_outlined),
              title: Text(proxy.displayName),
              subtitle: Text(proxy.displayAddress, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: _p.proxyId == proxy.id ? const Icon(Icons.check_rounded) : null,
              onTap: () => Navigator.pop(ctx, proxy.id),
            ),
        ],
      ),
    );
    if (selected != null && mounted) _save(_p.copyWith(proxyId: selected));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final settings = context.watch<SettingsStore>().value;
    final selectedProxy = settings.proxies.where((e) => e.id == _p.proxyId).firstOrNull;
    final defaultProxy = settings.proxies.where((e) => e.id == settings.defaultProxyId).firstOrNull;
    final isOpenAi = _p.kind == ProviderKind.openai;
    final livePreview = _p.copyWith(
      name: _name.text.trim().isEmpty ? _p.name : _name.text.trim(),
      apiKey: _key.text.trim(),
    );

    return PopScope(
      // Saving on pop would re-add a deleted provider or persist an untouched new draft.
      onPopInvokedWithResult: (didPop, _) {
        if (_deleted) return;
        if (_isNew && !_hasDraftEdits) return;
        _saveFields();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              if (!_p.isZako) ...[
                ProviderLogo(provider: livePreview, size: 30, showStatusDot: true),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  _isNew && !_persisted ? t('添加供应商', 'Add provider') : livePreview.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          actions: [
            if (_isNew) ...[
              IconButton(
                tooltip: t('扫码导入', 'Scan QR'),
                icon: const Icon(Icons.qr_code_scanner_rounded),
                onPressed: _importFromQr,
              ),
              IconButton(
                tooltip: t('从剪贴板导入', 'Import from clipboard'),
                icon: const Icon(Icons.content_paste_go_rounded),
                onPressed: _importFromClipboard,
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    shape: const StadiumBorder(),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  ),
                  onPressed: () {
                    _saveFields();
                    Navigator.of(context).pop();
                  },
                  child: Text(t('保存', 'Save')),
                ),
              ),
            ] else ...[
              IconButton(tooltip: t('分享', 'Share'), icon: const Icon(Icons.qr_code_2_rounded), onPressed: _share),
              if (!_p.isZako)
                IconButton(
                  tooltip: t('删除', 'Delete'),
                  icon: Icon(Icons.delete_outline_rounded, color: scheme.error),
                  onPressed: () async {
                    if (await confirm(context, t('删除「${_p.name}」？', 'Delete "${_p.name}"?'), destructive: true)) {
                      _deleted = true;
                      _store.removeProvider(_p.id);
                      if (context.mounted) Navigator.pop(context);
                    }
                  },
                ),
            ],
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.only(bottom: 44),
          children: [
            if (_p.isZako)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Pressable(
                  scale: 0.985,
                  onTap: _openZako,
                  child: Container(
                    padding: const EdgeInsets.all(15),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          scheme.primaryContainer.withValues(alpha: dark ? 0.55 : 0.72),
                          scheme.secondaryContainer.withValues(alpha: dark ? 0.35 : 0.55),
                        ],
                      ),
                      borderRadius: MewRadius.rLg,
                      border: Border.all(color: scheme.primary.withValues(alpha: dark ? 0.32 : 0.24)),
                    ),
                    child: Row(
                      children: [
                        ProviderLogo(provider: _p, size: 42),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t('前往 Zako AI', 'Visit Zako AI'),
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                zakoWebsiteHost,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onPrimaryContainer.withValues(alpha: 0.78),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const OfficialProviderTag(),
                        const SizedBox(width: 8),
                        Icon(Icons.open_in_new_rounded, size: 19, color: scheme.onPrimaryContainer),
                      ],
                    ),
                  ),
                ),
              ),
            if (_isNew) _quickPresetStrip(context),
            SettingsGroup(
              title: t('基本', 'Basics'),
              children: [
                if (!_p.isZako && !_isNew)
                  SwitchListTile(
                    secondary: const IconBadge(Icons.power_settings_new_rounded),
                    title: Text(t('启用', 'Enabled')),
                    value: _p.enabled,
                    onChanged: (v) => _save(_p.copyWith(enabled: v)),
                  ),
                if (_isNew) _apiKeyField(context),
                _Field(
                  controller: _name,
                  label: t('名称', 'Name'),
                  onChanged: (_) => setState(() {}),
                  onDone: _saveFields,
                  enabled: !_p.isZako,
                  suffix: _p.isZako ? const Icon(Icons.lock_outline_rounded) : null,
                ),
                _Field(
                  controller: _url,
                  label: 'Base URL',
                  hint: 'https://api.example.com/v1',
                  onDone: _saveFields,
                  enabled: !_p.isZako,
                  suffix: _p.isZako ? const Icon(Icons.lock_outline_rounded) : null,
                ),
                if (!_isNew) _apiKeyField(context),
                if (!_p.isZako && _isNew)
                  SwitchListTile(
                    secondary: const IconBadge(Icons.power_settings_new_rounded),
                    title: Text(t('启用', 'Enabled')),
                    value: _p.enabled,
                    onChanged: (v) => _save(_p.copyWith(enabled: v)),
                  ),
              ],
            ),
            SettingsGroup(
              index: 1,
              title: t('网络', 'Network'),
              children: [
                ListTile(
                  leading: const IconBadge(Icons.vpn_lock_outlined),
                  title: Text(t('HTTP 代理', 'HTTP proxy')),
                  subtitle: Text(
                    selectedProxy?.displayName ??
                        (defaultProxy == null
                            ? t('使用网络默认设置（直连）', 'Use network default (direct)')
                            : t('网络默认：${defaultProxy.displayName}', 'Network default: ${defaultProxy.displayName}')),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _selectProxy(settings.proxies),
                ),
              ],
            ),
            SettingsGroup(
              index: 2,
              title: t('协议', 'Protocol'),
              children: [
                ListTile(
                  leading: const IconBadge(Icons.swap_horiz_rounded),
                  title: Text(t('接口类型', 'API type')),
                  trailing: DropdownButton<String>(
                    value: _p.kind == ProviderKind.openai ? (_p.useResponsesApi ? 'responses' : 'chat') : _p.kind.name,
                    underline: const SizedBox.shrink(),
                    borderRadius: MewRadius.rMd,
                    items: const [
                      DropdownMenuItem(value: 'chat', child: Text('OpenAI Chat')),
                      DropdownMenuItem(value: 'responses', child: Text('OpenAI Responses')),
                      DropdownMenuItem(value: 'anthropic', child: Text('Anthropic')),
                      DropdownMenuItem(value: 'google', child: Text('Gemini')),
                    ],
                    onChanged: _changeProtocol,
                  ),
                ),
                if (isOpenAi && !_p.useResponsesApi)
                  _Field(controller: _chatPath, label: t('对话路径', 'Chat path'), onDone: _saveFields),
                if (isOpenAi && _p.useResponsesApi)
                  _Field(controller: _respPath, label: t('Responses 路径', 'Responses path'), onDone: _saveFields),
                if (isOpenAi)
                  SwitchListTile(
                    secondary: const IconBadge(Icons.history_toggle_off_rounded),
                    title: Text(t('回传历史推理内容', 'Send back reasoning history')),
                    subtitle: Text(t('DeepSeek / Kimi 工具调用需要开启', 'Needed for tool calls on some reasoning models')),
                    value: _p.includeHistoryReasoning,
                    onChanged: (v) => _save(_p.copyWith(includeHistoryReasoning: v)),
                  ),
                if (_p.kind == ProviderKind.anthropic)
                  SwitchListTile(
                    secondary: const IconBadge(Icons.savings_outlined),
                    title: Text(t('提示词缓存', 'Prompt caching')),
                    subtitle: Text(t('长对话可大幅降低费用', 'Cuts cost on long chats')),
                    value: _p.promptCaching,
                    onChanged: (v) => _save(_p.copyWith(promptCaching: v)),
                  ),
              ],
            ),
            _modelsSection(context),
            SettingsGroup(
              index: 3,
              title: t('工具', 'Tools'),
              children: [
                ListTile(
                  leading: const IconBadge(Icons.network_check_rounded),
                  title: Text(t('测试连接', 'Test connection')),
                  subtitle: Text(t('发送一次短请求验证配置与延迟', 'Send a quick ping to verify access and latency')),
                  trailing: const Icon(Icons.play_arrow_rounded),
                  onTap: _test,
                ),
                _Field(
                  controller: _balUrl,
                  label: t('余额查询 URL', 'Balance URL'),
                  hint: '{{baseUrl}}/user/balance',
                  onDone: _saveFields,
                ),
                _Field(
                  controller: _balPath,
                  label: t('余额 JSON 路径', 'Balance JSON path'),
                  hint: 'data.total_balance',
                  onDone: _saveFields,
                ),
                ListTile(
                  leading: const IconBadge(Icons.account_balance_wallet_outlined),
                  title: Text(t('查询余额', 'Query balance')),
                  subtitle: _balance == null ? null : Text(_balance!),
                  enabled: _p.balanceUrl.isNotEmpty || _balUrl.text.isNotEmpty,
                  onTap: _queryBalance,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _apiKeyField(BuildContext context) => _Field(
    controller: _key,
    label: 'API Key',
    hint: t('多个 Key 用逗号或换行分隔，自动轮询', 'Separate multiple keys with commas; rotated per request'),
    obscure: _obscure,
    onChanged: (_) => setState(() {}),
    onDone: _saveFields,
    suffix: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: t('粘贴', 'Paste'),
          icon: const Icon(Icons.content_paste_rounded, size: 20),
          onPressed: _pasteApiKey,
        ),
        IconButton(
          tooltip: _obscure ? t('显示', 'Show') : t('隐藏', 'Hide'),
          icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 20),
          onPressed: () => setState(() => _obscure = !_obscure),
        ),
      ],
    ),
  );

  Widget _quickPresetStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(
              t('快速预设', 'Quick presets'),
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final preset in _quickPresets)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      shape: const StadiumBorder(),
                      label: Text(preset.label),
                      selected: _activePreset == preset.label,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => _applyPreset(preset),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _modelsSection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final models = _p.models;
    return EntranceFx(
      index: 2,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 0, 4),
              child: Row(
                children: [
                  Text(
                    t('模型', 'Models'),
                    style: Theme.of(context).textTheme.labelLarge
                        ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.12),
                      borderRadius: MewRadius.rPill,
                    ),
                    child: Text(
                      '${models.length}',
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                    ),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: _fetching ? null : _fetchModels,
                    icon: _fetching
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.cloud_download_outlined, size: 18),
                    label: Text(t('获取', 'Fetch')),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      final m = await editModel(context, null);
                      if (m != null) _save(_p.copyWith(models: [..._p.models, m]));
                    },
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: Text(t('添加', 'Add')),
                  ),
                ],
              ),
            ),
            Card(
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: MewRadius.rLg,
                side: BorderSide(color: MewThemeColors.of(context).cardBorder, width: 0.85),
              ),
              child: models.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                      child: Column(
                        children: [
                          Icon(Icons.auto_awesome_outlined, size: 28, color: scheme.primary.withValues(alpha: 0.7)),
                          const SizedBox(height: 8),
                          Text(
                            t('点「获取」从接口拉取模型列表', 'Tap "Fetch" to load models from the API'),
                            textAlign: TextAlign.center,
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                          const SizedBox(height: 12),
                          FilledButton.tonalIcon(
                            onPressed: _fetching ? null : _fetchModels,
                            icon: const Icon(Icons.cloud_download_outlined, size: 18),
                            label: Text(t('获取模型列表', 'Fetch models')),
                          ),
                        ],
                      ),
                    )
                  : Column(
                      children: [
                        for (var i = 0; i < models.length; i++) ...[
                          if (i > 0) const Divider(indent: 64, height: 1),
                          _modelTile(context, models[i]),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modelTile(BuildContext context, ModelConfig m) {
    final scheme = Theme.of(context).colorScheme;
    final caps = [
      if (m.vision) Icons.image_outlined,
      if (m.tools) Icons.build_outlined,
      if (m.reasoning) Icons.psychology_alt_outlined,
      if (m.imageOutput) Icons.brush_outlined,
    ];
    final ctxLabel = m.contextLength >= 1000000
        ? '${(m.contextLength / 1000000).toStringAsFixed(m.contextLength % 1000000 == 0 ? 0 : 1)}M'
        : '${(m.contextLength / 1000).round()}K';
    return Dismissible(
      key: ValueKey('m-${m.id}'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: scheme.errorContainer,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: Icon(Icons.delete_outline_rounded, color: scheme.onErrorContainer),
      ),
      onDismissed: (_) => _save(_p.copyWith(models: _p.models.where((e) => e.id != m.id).toList())),
      child: ListTile(
        leading: AvatarView(value: '', fallback: m.modelId, size: 36),
        title: Text(m.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('${m.modelId} · $ctxLabel', maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final c in caps)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(color: scheme.primary.withValues(alpha: 0.10), shape: BoxShape.circle),
                  child: Icon(c, size: 13.5, color: scheme.primary),
                ),
              ),
          ],
        ),
        onTap: () async {
          final edited = await editModel(context, m);
          if (edited != null) {
            _save(_p.copyWith(models: [for (final e in _p.models) e.id == m.id ? edited : e]));
          }
        },
      ),
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    this.hint,
    this.obscure = false,
    this.suffix,
    this.enabled = true,
    this.onChanged,
    required this.onDone,
  });
  final TextEditingController controller;
  final String label;
  final String? hint;
  final bool obscure;
  final Widget? suffix;
  final bool enabled;
  final ValueChanged<String>? onChanged;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
    child: Focus(
      onFocusChange: (f) {
        if (!f) onDone();
      },
      child: TextField(
        controller: controller,
        enabled: enabled,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: !obscure,
        maxLines: 1,
        decoration: InputDecoration(labelText: label, hintText: hint, suffixIcon: suffix),
        onChanged: onChanged,
        onSubmitted: (_) => onDone(),
      ),
    ),
  );
}

class _RemoteModelSheet extends StatefulWidget {
  const _RemoteModelSheet({required this.remote, required this.existing});
  final List<RemoteModel> remote;
  final Set<String> existing;

  @override
  State<_RemoteModelSheet> createState() => _RemoteModelSheetState();
}

class _RemoteModelSheetState extends State<_RemoteModelSheet> {
  final Set<String> _sel = {};
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final list = widget.remote.where((r) => _q.isEmpty || r.id.toLowerCase().contains(_q.toLowerCase())).toList();
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.8,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(
              children: [
                Text(
                  t('选择模型', 'Select models'),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2.5),
                  decoration: BoxDecoration(color: scheme.secondaryContainer, borderRadius: MewRadius.rPill),
                  child: Text(
                    '${list.length}',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSecondaryContainer),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(() {
                    final ids = list.map((e) => e.id).where((e) => !widget.existing.contains(e));
                    if (ids.every(_sel.contains)) {
                      _sel.removeAll(ids);
                    } else {
                      _sel.addAll(ids);
                    }
                  }),
                  child: Text(t('全选', 'All')),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              decoration: InputDecoration(prefixIcon: const Icon(Icons.search_rounded), hintText: t('筛选', 'Filter')),
              onChanged: (v) => setState(() => _q = v),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: list.length,
              itemBuilder: (context, i) {
                final r = list[i];
                final have = widget.existing.contains(r.id);
                return CheckboxListTile(
                  value: have || _sel.contains(r.id),
                  onChanged: have ? null : (v) => setState(() => v == true ? _sel.add(r.id) : _sel.remove(r.id)),
                  title: Text(r.name ?? r.id, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: r.name != null && r.name != r.id
                      ? Text(r.id, maxLines: 1, overflow: TextOverflow.ellipsis)
                      : null,
                  secondary: AvatarView(value: '', fallback: r.id, size: 32),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _sel.isEmpty
                      ? null
                      : () => Navigator.pop(context, widget.remote.where((r) => _sel.contains(r.id)).toList()),
                  child: Text(t('添加 ${_sel.length} 个', 'Add ${_sel.length}')),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ShareSheet extends StatefulWidget {
  const _ShareSheet({required this.provider});
  final ProviderConfig provider;

  @override
  State<_ShareSheet> createState() => _ShareSheetState();
}

class _ShareSheetState extends State<_ShareSheet> {
  bool _withKey = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final code = ProviderShareCodec.encode(widget.provider, includeKey: _withKey);
    final tooBig = code.length > 2800;
    final reduce = MediaQuery.of(context).disableAnimations;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ProviderLogo(provider: widget.provider, size: 34),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.provider.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        widget.provider.protocolLabel,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            AnimatedSwitcher(
              duration: reduce ? Duration.zero : const Duration(milliseconds: 280),
              child: tooBig
                  ? SizedBox(
                      key: const ValueKey('big'),
                      height: 120,
                      child: Center(
                        child: Text(t('配置太大，无法生成二维码，请复制文本', 'Too large for a QR code, copy the text instead')),
                      ),
                    )
                  : Container(
                      key: ValueKey(_withKey),
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: MewRadius.rLg,
                        border: Border.all(color: scheme.outlineVariant),
                      ),
                      child: QrImageView(data: code, size: 224, backgroundColor: Colors.white),
                    ),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              title: Text(t('包含 API Key', 'Include API key')),
              subtitle: Text(t('只分享给信任的人', 'Only share with people you trust')),
              value: _withKey,
              onChanged: (v) => setState(() => _withKey = v),
            ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => copyText(context, code),
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(t('复制', 'Copy')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () => SharePlus.instance.share(ShareParams(text: code)),
                    icon: const Icon(Icons.ios_share_rounded),
                    label: Text(t('分享', 'Share')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
