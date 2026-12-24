import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../ai/provider_config.dart';
import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../data/defaults.dart';
import '../../data/models_misc.dart';
import '../../data/proxy_config.dart';
import '../../data/settings.dart';
import '../../state/notifications.dart';
import '../../state/settings_store.dart';
import '../chat/model_picker.dart';
import '../settings/accent_color_picker.dart';
import '../settings/network_options.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// Default model assignments for each background task.
class DefaultModelsPage extends StatelessWidget {
  const DefaultModelsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    Color tint(Color light, Color night) => dark ? night : light;

    Widget row(
      IconData icon,
      String title,
      String sub,
      String? id,
      AppSettings Function(String?) set, {
      ModelType type = ModelType.chat,
      bool allowNone = true,
      Color? color,
    }) {
      final m = s.findModel(id);
      return ListTile(
        leading: IconBadge(icon, color: color),
        title: Text(title),
        subtitle: Text(
          m == null ? sub : '${m.model.displayName} · ${m.provider.name}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: m == null ? scheme.onSurfaceVariant : scheme.primary),
        ),
        trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
        onTap: () async {
          final v = await pickModel(context, selected: id, type: type, allowNone: allowNone);
          if (v == null) return;
          store.replace(set(v.isEmpty ? null : v));
        },
      );
    }

    Widget promptRow(String title, String value, String def, AppSettings Function(String) set) => ListTile(
      leading: IconBadge(Icons.edit_note_rounded, color: tint(const Color(0xFF7B5AC8), const Color(0xFFA78DF0))),
      title: Text(title),
      subtitle: Text(value, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
      onTap: () async {
        final v = await promptText(context, title, initial: value, maxLines: 14);
        if (v == null) return;
        store.replace(set(v.trim().isEmpty ? def : v));
      },
    );

    return Scaffold(
      appBar: AppBar(title: Text(t('默认模型', 'Default models'))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: [
          SettingsGroup(
            title: t('模型', 'Models'),
            children: [
              row(
                Icons.chat_bubble_outline_rounded,
                t('对话模型', 'Chat model'),
                t('未设置', 'Not set'),
                s.chatModelId,
                (v) => s.copyWith(chatModelId: v, lastChatModelId: null),
                allowNone: false,
                color: scheme.primary,
              ),
              row(
                Icons.title_rounded,
                t('标题 / 建议模型', 'Title & suggestions'),
                t('跟随对话模型', 'Same as chat model'),
                s.titleModelId,
                (v) => s.copyWith(titleModelId: v),
                color: tint(const Color(0xFF5369C8), const Color(0xFF8CA0F2)),
              ),
              row(
                Icons.translate_rounded,
                t('翻译模型', 'Translation'),
                t('跟随标题模型', 'Same as title model'),
                s.translateModelId,
                (v) => s.copyWith(translateModelId: v),
                color: tint(const Color(0xFF2D8C7D), const Color(0xFF63BEA9)),
              ),
              row(
                Icons.document_scanner_outlined,
                t('OCR 模型', 'OCR'),
                t('跟随对话模型', 'Same as chat model'),
                s.ocrModelId,
                (v) => s.copyWith(ocrModelId: v),
                color: tint(const Color(0xFFC47D2C), const Color(0xFFE5A95E)),
              ),
              row(
                Icons.compress_rounded,
                t('上下文压缩模型', 'Context compression'),
                t('跟随当前对话模型', 'Same as current chat model'),
                s.compressModelId,
                (v) => s.copyWith(compressModelId: v),
                color: tint(const Color(0xFF2D82B5), const Color(0xFF6CB8E6)),
              ),
              row(
                Icons.brush_outlined,
                t('绘图模型', 'Image generation'),
                t('未设置', 'Not set'),
                s.imageModelId,
                (v) => s.copyWith(imageModelId: v),
                type: ModelType.image,
                color: tint(const Color(0xFFC45B76), const Color(0xFFE0839B)),
              ),
            ],
          ),
          SettingsGroup(
            index: 1,
            title: t('自动化', 'Automation'),
            children: [
              SwitchListTile(
                secondary: IconBadge(
                  Icons.compress_rounded,
                  color: tint(const Color(0xFF2D82B5), const Color(0xFF6CB8E6)),
                ),
                title: Text(t('自动压缩上下文', 'Auto-compress context')),
                subtitle: Text(t('达到设定比例后总结旧消息', 'Summarize old messages at the chosen threshold')),
                value: s.autoCompress,
                onChanged: (v) => store.update((x) => x.copyWith(autoCompress: v)),
              ),
              ListTile(
                leading: const IconBadge(Icons.tune_rounded),
                title: Text(t('自动压缩触发比例', 'Auto-compression threshold')),
                trailing: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
                  decoration: BoxDecoration(
                    color: (s.autoCompress ? scheme.primary : scheme.onSurfaceVariant).withValues(
                      alpha: dark ? 0.18 : 0.10,
                    ),
                    borderRadius: MewRadius.rPill,
                  ),
                  child: Text(
                    '${s.autoCompressThreshold}%',
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: s.autoCompress ? scheme.primary : scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                enabled: s.autoCompress,
                onTap: () async {
                  final value = await promptText(
                    context,
                    t('输入模型上下文使用比例（1–100）', 'Model context usage percentage (1–100)'),
                    initial: '${s.autoCompressThreshold}',
                    maxLines: 1,
                  );
                  if (value == null) return;
                  final percentage = int.tryParse(value.trim());
                  if (percentage == null || percentage < 1 || percentage > 100) {
                    if (context.mounted) {
                      toast(context, t('请输入 1–100 的整数', 'Enter an integer from 1 to 100'), error: true);
                    }
                    return;
                  }
                  store.update((x) => x.copyWith(autoCompressThreshold: percentage));
                },
              ),
              SwitchListTile(
                secondary: IconBadge(
                  Icons.auto_fix_high_rounded,
                  color: tint(const Color(0xFFC47D2C), const Color(0xFFE5A95E)),
                ),
                title: Text(t('自动生成标题', 'Auto title')),
                value: s.autoTitle,
                onChanged: (v) => store.update((x) => x.copyWith(autoTitle: v)),
              ),
              SwitchListTile(
                secondary: IconBadge(
                  Icons.tips_and_updates_outlined,
                  color: tint(const Color(0xFF3A9462), const Color(0xFF6AD096)),
                ),
                title: Text(t('回复后给出追问建议', 'Follow-up suggestions')),
                value: s.suggestions,
                onChanged: (v) => store.update((x) => x.copyWith(suggestions: v)),
              ),
            ],
          ),
          SettingsGroup(
            index: 2,
            title: t('提示词', 'Prompts'),
            children: [
              promptRow(
                t('标题提示词', 'Title prompt'),
                s.titlePrompt,
                defaultTitlePrompt,
                (v) => s.copyWith(titlePrompt: v),
              ),
              promptRow(
                t('建议提示词', 'Suggestion prompt'),
                s.suggestionPrompt,
                defaultSuggestionPrompt,
                (v) => s.copyWith(suggestionPrompt: v),
              ),
              promptRow(
                t('翻译提示词', 'Translation prompt'),
                s.translatePrompt,
                defaultTranslatePrompt,
                (v) => s.copyWith(translatePrompt: v),
              ),
              promptRow(t('OCR 提示词', 'OCR prompt'), s.ocrPrompt, defaultOcrPrompt, (v) => s.copyWith(ocrPrompt: v)),
              promptRow(
                t('压缩提示词', 'Compression prompt'),
                s.compressPrompt,
                defaultCompressPrompt,
                (v) => s.copyWith(compressPrompt: v),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class DisplaySettingsPage extends StatelessWidget {
  const DisplaySettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final d = s.display;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    void set(DisplaySettings Function(DisplaySettings) f) => store.update((s) => s.copyWith(display: f(s.display)));
    Widget sw(IconData icon, String title, bool v, ValueChanged<bool> f, {String? sub, Color? color}) => SwitchListTile(
      secondary: IconBadge(icon, color: color),
      title: Text(title),
      subtitle: sub == null ? null : Text(sub),
      value: v,
      onChanged: f,
    );
    return Scaffold(
      appBar: AppBar(title: Text(t('聊天显示', 'Chat display'))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: [
          EntranceFx(
            index: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: _LiveChatPreviewCard(display: d),
            ),
          ),
          SettingsGroup(
            index: 1,
            title: t('主题色', 'Accent color'),
            children: [
              CollapsibleAccentColorPicker(
                selectedIndex: s.accentIndex,
                onSelected: (index) => store.update((x) => x.copyWith(accentIndex: index)),
              ),
            ],
          ),
          SettingsGroup(
            index: 2,
            title: t('个人', 'You'),
            children: [
              ListTile(
                leading: const IconBadge(Icons.badge_outlined),
                title: Text(t('昵称', 'Nickname')),
                subtitle: Text(d.userName.isEmpty ? t('未设置（用于 {{user}}）', 'Not set (used by {{user}})') : d.userName),
                trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
                onTap: () async {
                  final v = await promptText(context, t('昵称', 'Nickname'), initial: d.userName);
                  if (v != null) set((x) => x.copyWith(userName: v.trim()));
                },
              ),
            ],
          ),
          SettingsGroup(
            index: 3,
            title: t('文字', 'Text'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(
                  children: [
                    const IconBadge(Icons.format_size_rounded),
                    const SizedBox(width: 16),
                    Expanded(child: Text(t('字号', 'Font size'))),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 3.5),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: dark ? 0.20 : 0.12),
                        borderRadius: MewRadius.rPill,
                      ),
                      child: Text(
                        '${(d.fontScale * 100).round()}%',
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Slider(
                value: d.fontScale,
                min: 0.8,
                max: 1.4,
                divisions: 12,
                onChanged: (v) => set((x) => x.copyWith(fontScale: v)),
              ),
              ListTile(
                leading: const IconBadge(Icons.font_download_outlined),
                title: Text(t('字体', 'Font')),
                trailing: DropdownButton<ChatFont>(
                  value: d.chatFont,
                  underline: const SizedBox.shrink(),
                  borderRadius: MewRadius.rMd,
                  items: [
                    DropdownMenuItem(value: ChatFont.system, child: Text(t('系统', 'System'))),
                    DropdownMenuItem(value: ChatFont.serif, child: Text(t('衬线', 'Serif'))),
                    DropdownMenuItem(value: ChatFont.mono, child: Text(t('等宽', 'Mono'))),
                  ],
                  onChanged: (v) => set((x) => x.copyWith(chatFont: v)),
                ),
              ),
              sw(
                Icons.functions_rounded,
                t('LaTeX 公式', 'LaTeX math'),
                d.latex,
                (v) => set((x) => x.copyWith(latex: v)),
              ),
              sw(
                Icons.wrap_text_rounded,
                t('代码自动换行', 'Wrap code'),
                d.codeWrap,
                (v) => set((x) => x.copyWith(codeWrap: v)),
              ),
              sw(
                Icons.format_list_numbered_rounded,
                t('代码行号', 'Code line numbers'),
                d.codeLineNumbers,
                (v) => set((x) => x.copyWith(codeLineNumbers: v)),
              ),
            ],
          ),
          SettingsGroup(
            index: 4,
            title: t('消息', 'Messages'),
            children: [
              sw(
                Icons.chat_outlined,
                t('助手气泡', 'Assistant bubble'),
                d.bubbleAssistant,
                (v) => set((x) => x.copyWith(bubbleAssistant: v)),
              ),
              sw(
                Icons.label_outline_rounded,
                t('显示模型名称', 'Show model name'),
                d.showModelName,
                (v) => set((x) => x.copyWith(showModelName: v)),
              ),
              sw(
                Icons.data_usage_rounded,
                t('显示 Token 用量', 'Show token usage'),
                d.showTokenUsage,
                (v) => set((x) => x.copyWith(showTokenUsage: v)),
              ),
              sw(
                Icons.schedule_rounded,
                t('显示时间', 'Show time'),
                d.showTimestamps,
                (v) => set((x) => x.copyWith(showTimestamps: v)),
              ),
              sw(
                Icons.psychology_alt_outlined,
                t('显示思考过程', 'Show reasoning'),
                d.showThinking,
                (v) => set((x) => x.copyWith(showThinking: v)),
              ),
              sw(
                Icons.unfold_less_rounded,
                t('思考完成后自动折叠', 'Collapse reasoning when done'),
                d.autoCollapseThinking,
                (v) => set((x) => x.copyWith(autoCollapseThinking: v)),
              ),
            ],
          ),
          SettingsGroup(
            index: 5,
            title: t('输入', 'Input'),
            children: [
              sw(
                Icons.keyboard_return_rounded,
                t('回车发送', 'Enter to send'),
                d.sendOnEnter,
                (v) => set((x) => x.copyWith(sendOnEnter: v)),
              ),
              sw(Icons.vibration_rounded, t('触感反馈', 'Haptics'), d.haptics, (v) => set((x) => x.copyWith(haptics: v))),
              sw(
                Icons.text_snippet_outlined,
                t('长文本粘贴为文件', 'Send long text as a file'),
                d.pasteLongTextAsFile,
                (v) => set((x) => x.copyWith(pasteLongTextAsFile: v)),
                sub: t('超过 ${d.longTextThreshold} 字时', 'Over ${d.longTextThreshold} characters'),
              ),
              sw(Icons.notifications_active_outlined, t('回复完成通知', 'Notify when reply finishes'), d.notifyOnFinish, (
                v,
              ) async {
                if (v && !await Notifier.requestPermission()) {
                  if (context.mounted) toast(context, t('通知权限被拒绝', 'Notification permission denied'), error: true);
                  return;
                }
                set((x) => x.copyWith(notifyOnFinish: v));
              }),
            ],
          ),
        ],
      ),
    );
  }
}

class _LiveChatPreviewCard extends StatelessWidget {
  const _LiveChatPreviewCard({required this.display});
  final DisplaySettings display;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final reduce = MediaQuery.of(context).disableAnimations;
    final fontFamily = switch (display.chatFont) {
      ChatFont.system => null,
      ChatFont.serif => 'serif',
      ChatFont.mono => 'monospace',
    };
    final msgStyle = TextStyle(
      fontSize: 13.5 * display.fontScale,
      fontFamily: fontFamily,
      height: 1.45,
      color: scheme.onSurface,
    );
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rLg,
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.visibility_outlined, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Text(
                t('实时预览', 'Live preview'),
                style: Theme.of(context).textTheme.labelMedium
                    ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [scheme.primary, Color.lerp(scheme.primary, mew.accentGlow, 0.35)!],
                ),
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(22),
                  topRight: Radius.circular(22),
                  bottomLeft: Radius.circular(22),
                  bottomRight: Radius.circular(7),
                ),
              ),
              child: Text(
                t('用一句话介绍 MewHub', 'Describe MewHub in one line'),
                style: msgStyle.copyWith(color: scheme.onPrimary),
              ),
            ),
          ),
          const SizedBox(height: 8),
          AnimatedContainer(
            duration: reduce ? Duration.zero : const Duration(milliseconds: 220),
            padding: EdgeInsets.symmetric(
              horizontal: display.bubbleAssistant ? 14 : 4,
              vertical: display.bubbleAssistant ? 10 : 4,
            ),
            decoration: BoxDecoration(
              color: display.bubbleAssistant ? scheme.surfaceContainerLowest : Colors.transparent,
              borderRadius: MewRadius.rMd,
              border: display.bubbleAssistant ? Border.all(color: scheme.outlineVariant) : null,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (display.showModelName || display.showTimestamps)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        if (display.showModelName)
                          Text(
                            'MewBot · GPT-5',
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                          ),
                        if (display.showTimestamps)
                          Text(
                            '14:20',
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                      ],
                    ),
                  ),
                Text(
                  t('轻盈优雅的多供应商 AI 聊天工作台。', 'A refined multi-provider AI workspace crafted for speed and clarity.'),
                  style: msgStyle,
                ),
                if (display.showTokenUsage)
                  Padding(
                    padding: const EdgeInsets.only(top: 5),
                    child: Text(
                      '↑ 24  ↓ 48 tokens',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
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

class SearchSettingsPage extends StatelessWidget {
  const SearchSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    return Scaffold(
      appBar: AppBar(title: Text(t('联网搜索', 'Web search'))),
      floatingActionButton: FloatingActionButton.extended(
        shape: const StadiumBorder(),
        icon: const Icon(Icons.add_rounded),
        label: Text(t('添加', 'Add')),
        onPressed: () async {
          final type = await showModalBottomSheet<SearchServiceType>(
            context: context,
            builder: (ctx) => SafeArea(
              child: ListView(
                shrinkWrap: true,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: Text(
                      t('添加搜索服务', 'Add search service'),
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  for (final ty in SearchServiceType.values)
                    ListTile(
                      leading: const IconBadge(Icons.travel_explore_rounded),
                      title: Text(SearchServiceConfig(type: ty).label),
                      subtitle: Text(
                        SearchServiceConfig(type: ty).needsKey
                            ? t('需要 API Key', 'API key required')
                            : ty == SearchServiceType.searxng
                            ? t('需要自建实例地址', 'Self-hosted instance URL')
                            : t('开箱即用，无需 Key', 'Ready to use, no key needed'),
                      ),
                      onTap: () => Navigator.pop(ctx, ty),
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          );
          if (type == null) return;
          store.update(
            (x) => x.copyWith(
              searchServices: [
                ...x.searchServices,
                SearchServiceConfig(type: type),
              ],
            ),
          );
        },
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 100),
        children: [
          SettingsGroup(
            title: t('搜索服务', 'Services'),
            footer: t(
              '点选设为当前服务。Bing 无需 Key；其它服务需要在官网申请 Key。启用"内置联网搜索"的模型会直接使用模型自带搜索。',
              'Tap to make current. Bing needs no key; others need an API key. Models with native search use their own.',
            ),
            children: [
              for (var i = 0; i < s.searchServices.length; i++)
                _SearchTile(index: i, cfg: s.searchServices[i], selected: i == s.searchServiceIndex),
            ],
          ),
        ],
      ),
    );
  }
}

class _SearchTile extends StatelessWidget {
  const _SearchTile({required this.index, required this.cfg, required this.selected});
  final int index;
  final SearchServiceConfig cfg;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final store = context.read<SettingsStore>();
    final scheme = Theme.of(context).colorScheme;
    void save(SearchServiceConfig c) => store.update((x) {
      final l = [...x.searchServices];
      l[index] = c;
      return x.copyWith(searchServices: l);
    });
    return ListTile(
      leading: Icon(
        selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
        color: selected ? scheme.primary : null,
      ),
      title: Row(
        children: [
          Expanded(child: Text(cfg.label, maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (selected)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2.5),
              decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: MewRadius.rPill),
              child: Text(
                t('当前', 'Active'),
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(color: scheme.onPrimaryContainer, fontWeight: FontWeight.w700),
              ),
            ),
        ],
      ),
      subtitle: Text(
        cfg.needsKey
            ? (cfg.apiKey.isEmpty
                  ? t('未填写 Key', 'No key')
                  : '••••${cfg.apiKey.length > 4 ? cfg.apiKey.substring(cfg.apiKey.length - 4) : ''}')
            : (cfg.type == SearchServiceType.searxng
                  ? (cfg.url.isEmpty ? t('未填写地址', 'No URL') : cfg.url)
                  : t('无需配置', 'No setup')),
      ),
      onTap: () => store.update((x) => x.copyWith(searchServiceIndex: index)),
      trailing: PopupMenuButton<String>(
        onSelected: (v) async {
          if (v == 'key') {
            final k = await promptText(context, 'API Key', initial: cfg.apiKey);
            if (k != null) save(cfg.copyWith(apiKey: k.trim()));
          } else if (v == 'url') {
            final u = await promptText(context, 'URL', initial: cfg.url, hint: 'https://searx.example.com');
            if (u != null) save(cfg.copyWith(url: u.trim()));
          } else if (v == 'n') {
            final n = await promptText(context, t('结果数量', 'Max results'), initial: '${cfg.maxResults}');
            if (n != null) save(cfg.copyWith(maxResults: (int.tryParse(n) ?? 5).clamp(1, 20)));
          } else if (v == 'del') {
            store.update((x) {
              final l = [...x.searchServices]..removeAt(index);
              return x.copyWith(searchServices: l, searchServiceIndex: 0);
            });
          }
        },
        itemBuilder: (context) => [
          if (cfg.needsKey) PopupMenuItem(value: 'key', child: Text(t('设置 Key', 'Set key'))),
          if (cfg.type == SearchServiceType.searxng) PopupMenuItem(value: 'url', child: Text(t('设置地址', 'Set URL'))),
          PopupMenuItem(value: 'n', child: Text(t('结果数量', 'Max results'))),
          PopupMenuItem(value: 'del', child: Text(t('删除', 'Delete'))),
        ],
      ),
    );
  }
}

class TtsSettingsPage extends StatelessWidget {
  const TtsSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final tts = store.value.tts;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    void set(TtsSettings v) => store.update((x) => x.copyWith(tts: v));

    Widget badge(String value) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 3.5),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: dark ? 0.20 : 0.12),
        borderRadius: MewRadius.rPill,
      ),
      child: Text(
        value,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
          color: scheme.primary,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );

    return Scaffold(
      appBar: AppBar(title: Text(t('语音朗读', 'Text to speech'))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: [
          SettingsGroup(
            title: t('系统语音', 'System voice'),
            footer: t(
              '使用设备自带的文字转语音引擎朗读助手回复。',
              'Uses your device text-to-speech engine to read assistant replies aloud.',
            ),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Row(
                  children: [
                    const IconBadge(Icons.speed_rounded),
                    const SizedBox(width: 16),
                    Expanded(child: Text(t('语速', 'Rate'))),
                    badge(tts.rate.toStringAsFixed(2)),
                  ],
                ),
              ),
              Slider(
                value: tts.rate,
                min: 0.1,
                max: 1.0,
                divisions: 18,
                onChanged: (v) => set(tts.copyWith(rate: v)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Row(
                  children: [
                    const IconBadge(Icons.graphic_eq_rounded),
                    const SizedBox(width: 16),
                    Expanded(child: Text(t('音调', 'Pitch'))),
                    badge(tts.pitch.toStringAsFixed(2)),
                  ],
                ),
              ),
              Slider(
                value: tts.pitch,
                min: 0.5,
                max: 2.0,
                divisions: 15,
                onChanged: (v) => set(tts.copyWith(pitch: v)),
              ),
              ListTile(
                leading: const IconBadge(Icons.language_rounded),
                title: Text(t('语言', 'Language')),
                subtitle: Text(tts.language.isEmpty ? t('自动', 'Auto') : tts.language),
                trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
                onTap: () async {
                  final v = await promptText(
                    context,
                    t('语言代码', 'Language code'),
                    initial: tts.language,
                    hint: 'zh-CN / en-US / ja-JP',
                  );
                  if (v != null) set(tts.copyWith(language: v.trim()));
                },
              ),
              SwitchListTile(
                secondary: const IconBadge(Icons.format_quote_rounded),
                title: Text(t('只朗读引号内的内容', 'Only read quoted text')),
                value: tts.onlyQuoted,
                onChanged: (v) => set(tts.copyWith(onlyQuoted: v)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class NetworkSettingsPage extends StatelessWidget {
  const NetworkSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final s = store.value;
    final scheme = Theme.of(context).colorScheme;
    final defaultProxy = s.proxies.where((e) => e.id == s.defaultProxyId).firstOrNull;
    return Scaffold(
      appBar: AppBar(title: Text(t('网络', 'Network'))),
      body: ListView(
        children: [
          SettingsGroup(
            title: t('连接', 'Connection'),
            children: [
              ListTile(
                leading: const IconBadge(Icons.vpn_lock_outlined),
                title: Text(t('HTTP 代理', 'HTTP proxy')),
                subtitle: Text(
                  defaultProxy?.displayName ??
                      (s.proxies.isEmpty
                          ? t('未设置 · 使用系统网络', 'Not set · Use system network')
                          : t('${s.proxies.length} 个已保存，未设置默认代理', '${s.proxies.length} saved · No default proxy')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
                onTap: () => Navigator.of(context).pushNamed('/settings/network/proxies'),
              ),
              ListTile(
                leading: const IconBadge(Icons.badge_outlined),
                title: const Text('User-Agent'),
                subtitle: Text(
                  s.userAgent.isEmpty ? t('默认', 'Default') : s.userAgent,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.65)),
                onTap: () async {
                  final v = await promptText(context, 'User-Agent', initial: s.userAgent);
                  if (v != null) store.update((x) => x.copyWith(userAgent: v.trim()));
                },
              ),
            ],
          ),
          const NetworkOptions(),
        ],
      ),
    );
  }
}

class ProxyManagerPage extends StatelessWidget {
  const ProxyManagerPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    return Scaffold(
      appBar: AppBar(
        title: Text(t('HTTP 代理', 'HTTP proxy')),
        actions: [
          IconButton(
            tooltip: t('添加代理', 'Add proxy'),
            icon: const Icon(Icons.add_rounded),
            onPressed: () async {
              final proxy = await _showProxyEditor(context);
              if (proxy != null) store.upsertProxy(proxy);
            },
          ),
        ],
      ),
      body: ListView(
        children: [
          SettingsGroup(
            title: t('已保存的代理', 'Saved proxies'),
            footer: t(
              '支持 host:port、http:// 和 socks5:// 地址。代理地址与认证信息保存在系统安全存储中。点击代理可设为默认，供应商也可单独选择。',
              'Accepts host:port, http:// and socks5:// addresses. URLs and credentials are stored securely. Tap a proxy to make it the default; providers can also choose one individually.',
            ),
            children: [
              if (settings.proxies.isEmpty)
                ListTile(
                  leading: Icon(Icons.info_outline_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
                  title: Text(t('还没有代理', 'No proxies yet')),
                  subtitle: Text(t('点击右上角 + 添加一个代理', 'Tap + to add a proxy')),
                ),
              for (final proxy in settings.proxies)
                _ProxyListTile(
                  proxy: proxy,
                  isDefault: settings.defaultProxyId == proxy.id,
                  onToggleDefault: () =>
                      store.update((x) => x.copyWith(defaultProxyId: x.defaultProxyId == proxy.id ? '' : proxy.id)),
                  onEdit: () async {
                    final updated = await _showProxyEditor(context, existing: proxy);
                    if (updated != null) store.upsertProxy(updated);
                  },
                  onDelete: () async {
                    if (await confirm(
                      context,
                      t('删除「${proxy.displayName}」？', 'Delete "${proxy.displayName}"?'),
                      destructive: true,
                    )) {
                      store.removeProxy(proxy.id);
                    }
                  },
                  onProbe: (latency) => _probeProxy(context, proxy, latency: latency),
                ),
            ],
          ),
        ],
      ),
      floatingActionButton: settings.proxies.isEmpty
          ? FloatingActionButton.extended(
              shape: const StadiumBorder(),
              onPressed: () async {
                final proxy = await _showProxyEditor(context);
                if (proxy != null) store.upsertProxy(proxy);
              },
              icon: const Icon(Icons.add_rounded),
              label: Text(t('添加代理', 'Add proxy')),
            )
          : null,
    );
  }
}

Future<void> _probeProxy(BuildContext context, ProxyConfig proxy, {required bool latency}) async {
  toast(context, latency ? t('正在测量延迟…', 'Measuring latency…') : t('正在测试代理…', 'Testing proxy…'));
  try {
    final elapsed = await Net.probeProxy(proxy.url);
    if (!context.mounted) return;
    toast(
      context,
      latency
          ? t('代理可用 · ${elapsed.inMilliseconds} ms', 'Proxy is alive · ${elapsed.inMilliseconds} ms')
          : t('代理可用', 'Proxy is alive'),
    );
  } catch (error) {
    if (context.mounted) toast(context, t('代理连接失败：$error', 'Proxy check failed: $error'), error: true);
  }
}

Future<ProxyConfig?> _showProxyEditor(BuildContext context, {ProxyConfig? existing}) =>
    showModalBottomSheet<ProxyConfig>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ProxyEditorSheet(existing: existing),
    );

class _ProxyListTile extends StatelessWidget {
  const _ProxyListTile({
    required this.proxy,
    required this.isDefault,
    required this.onToggleDefault,
    required this.onEdit,
    required this.onDelete,
    required this.onProbe,
  });

  final ProxyConfig proxy;
  final bool isDefault;
  final VoidCallback onToggleDefault;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final void Function(bool latency) onProbe;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final protocol = () {
      try {
        return ProxyEndpoint.parse(proxy.url).protocol;
      } catch (_) {
        return ProxyProtocol.http;
      }
    }();
    return ListTile(
      leading: IconBadge(isDefault ? Icons.check_circle_outline_rounded : Icons.vpn_lock_outlined),
      title: Row(
        children: [
          Expanded(child: Text(proxy.displayName, maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (isDefault)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: MewRadius.rPill),
              child: Text(
                t('默认', 'Default'),
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(color: scheme.onPrimaryContainer, fontWeight: FontWeight.w700),
              ),
            ),
        ],
      ),
      subtitle: Text(
        '${protocol == ProxyProtocol.socks5 ? 'SOCKS5' : 'HTTP'} · ${proxy.displayAddress}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: onToggleDefault,
      trailing: PopupMenuButton<String>(
        tooltip: t('管理代理', 'Manage proxy'),
        onSelected: (action) {
          switch (action) {
            case 'alive':
              onProbe(false);
            case 'latency':
              onProbe(true);
            case 'default':
              onToggleDefault();
            case 'edit':
              onEdit();
            case 'delete':
              onDelete();
          }
        },
        itemBuilder: (_) => [
          PopupMenuItem(value: 'alive', child: Text(t('测活', 'Test connection'))),
          PopupMenuItem(value: 'latency', child: Text(t('测延迟', 'Measure latency'))),
          PopupMenuItem(
            value: 'default',
            child: Text(isDefault ? t('取消默认', 'Clear default') : t('设为默认', 'Set as default')),
          ),
          PopupMenuItem(value: 'edit', child: Text(t('编辑', 'Edit'))),
          PopupMenuItem(value: 'delete', child: Text(t('删除', 'Delete'))),
        ],
      ),
    );
  }
}

class _ProxyEditorSheet extends StatefulWidget {
  const _ProxyEditorSheet({this.existing});
  final ProxyConfig? existing;

  @override
  State<_ProxyEditorSheet> createState() => _ProxyEditorSheetState();
}

class _ProxyEditorSheetState extends State<_ProxyEditorSheet> {
  late final TextEditingController _name = TextEditingController(text: widget.existing?.name ?? '');
  late final TextEditingController _url = TextEditingController(text: widget.existing?.url ?? '');
  final _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.viewInsetsOf(context).bottom + 20),
    child: Form(
      key: _formKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.existing == null ? t('添加代理', 'Add proxy') : t('编辑代理', 'Edit proxy'),
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _name,
            textCapitalization: TextCapitalization.words,
            decoration: InputDecoration(
              labelText: t('名称（可选）', 'Name (optional)'),
              hintText: t('例如：东京节点', 'For example, Tokyo'),
            ),
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _url,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: t('代理地址', 'Proxy URL'),
              hintText: 'socks5://user:pass@127.0.0.1:1080',
              helperText: 'http://、socks5://、host:port',
            ),
            validator: (value) {
              try {
                ProxyEndpoint.parse(value ?? '');
                return null;
              } catch (error) {
                return '$error'.replaceFirst('FormatException: ', '');
              }
            },
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: () {
                if (!_formKey.currentState!.validate()) return;
                Navigator.pop(
                  context,
                  widget.existing?.copyWith(name: _name.text.trim(), url: _url.text.trim()) ??
                      ProxyConfig(name: _name.text.trim(), url: _url.text.trim()),
                );
              },
              child: Text(t('保存', 'Save')),
            ),
          ),
        ],
      ),
    ),
  );
}
