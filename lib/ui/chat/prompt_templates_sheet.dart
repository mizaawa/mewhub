import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// Curated icon options for custom and built-in [PromptTemplate] items.
const List<(String, IconData)> promptTemplateIconChoices = [
  ('auto_awesome', Icons.auto_awesome_rounded),
  ('edit_note', Icons.edit_note_rounded),
  ('translate', Icons.translate_rounded),
  ('code', Icons.code_rounded),
  ('summarize', Icons.summarize_outlined),
  ('school', Icons.school_outlined),
  ('format_list_bulleted', Icons.format_list_bulleted_rounded),
  ('lightbulb', Icons.lightbulb_outline_rounded),
  ('terminal', Icons.terminal_rounded),
  ('psychology', Icons.psychology_alt_outlined),
];

/// Resolves a stored [PromptTemplate.icon] key into a Material [IconData].
IconData promptTemplateIcon(String key) {
  for (final choice in promptTemplateIconChoices) {
    if (choice.$1 == key) return choice.$2;
  }
  return Icons.auto_awesome_rounded;
}

/// Opens the large-R Quick Prompts bottom sheet and returns the selected
/// template's prompt content (or null if dismissed).
Future<String?> showPromptTemplatesSheet(BuildContext context) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.42,
      maxChildSize: 0.94,
      builder: (ctx, scroll) => _PromptTemplatesContent(scroll: scroll, pickMode: true),
    ),
  );
}

/// Full-screen Prompt Templates manager page (also linkable from Settings).
class PromptTemplatesPage extends StatelessWidget {
  const PromptTemplatesPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(MewL10n.quickPromptsTitle),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: FilledButton.tonalIcon(
              key: const ValueKey('prompt-page-add'),
              onPressed: () => _openPromptEditor(context),
              style: FilledButton.styleFrom(
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                minimumSize: const Size(0, 38),
              ),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(MewL10n.addPromptTemplate),
            ),
          ),
        ],
      ),
      body: const _PromptTemplatesContent(pickMode: false),
    );
  }
}

/// Compact large-R floating quick-prompt bar revealed subtly above the composer
/// when the user types `/` at the start of an empty input. Never forces focus.
class SlashPromptBar extends StatelessWidget {
  const SlashPromptBar({
    super.key,
    required this.templates,
    required this.query,
    required this.onSelect,
    required this.onManage,
  });

  final List<PromptTemplate> templates;
  final String query;
  final ValueChanged<PromptTemplate> onSelect;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final q = query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? templates
        : templates
              .where((item) => item.title.toLowerCase().contains(q) || item.content.toLowerCase().contains(q))
              .toList();

    return Container(
      key: const ValueKey('slash-prompt-bar'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: mew.elevatedSurface,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.92), width: 0.9),
        boxShadow: MewShadows.floating(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 2, 6),
            child: Row(
              children: [
                Icon(Icons.bolt_rounded, size: 15, color: scheme.primary),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    MewL10n.quickPromptsTitle,
                    style: theme.textTheme.labelMedium?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                  ),
                ),
                InkWell(
                  key: const ValueKey('slash-prompt-manage'),
                  borderRadius: MewRadius.rPill,
                  onTap: onManage,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    child: Text(
                      MewL10n.managePrompts,
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (filtered.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              child: Text(
                t('没有匹配的快捷指令', 'No matching quick prompts'),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            )
          else
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, index) {
                  final item = filtered[index];
                  return Pressable(
                    onTap: () => onSelect(item),
                    scale: 0.95,
                    child: Container(
                      key: ValueKey('slash-prompt-${item.id}'),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                      decoration: BoxDecoration(
                        color: item.isBuiltIn ? scheme.surfaceContainerHigh : mew.accentSoft,
                        borderRadius: MewRadius.rPill,
                        border: Border.all(
                          color: item.isBuiltIn ? mew.subtleBorder : scheme.primary.withValues(alpha: 0.28),
                          width: 0.8,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(promptTemplateIcon(item.icon), size: 15, color: scheme.primary),
                          const SizedBox(width: 6),
                          Text(
                            item.title,
                            style: theme.textTheme.labelLarge?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _PromptTemplatesContent extends StatefulWidget {
  const _PromptTemplatesContent({this.scroll, required this.pickMode});

  final ScrollController? scroll;
  final bool pickMode;

  @override
  State<_PromptTemplatesContent> createState() => _PromptTemplatesContentState();
}

class _PromptTemplatesContentState extends State<_PromptTemplatesContent> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _matches(PromptTemplate item) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    return item.title.toLowerCase().contains(q) || item.content.toLowerCase().contains(q);
  }

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    final custom = store.value.customPromptTemplates.where(_matches).toList();
    final builtIn = builtInPromptTemplates().where(_matches).toList();

    return Column(
      children: [
        if (widget.pickMode)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 14, 12),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(color: scheme.primary.withValues(alpha: 0.14), shape: BoxShape.circle),
                  child: Icon(Icons.bolt_rounded, size: 21, color: scheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        MewL10n.quickPromptsTitle,
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        MewL10n.quickPromptsHint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: const ValueKey('prompt-sheet-add'),
                  onPressed: () => _openPromptEditor(context),
                  style: FilledButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    minimumSize: const Size(0, 36),
                  ),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: Text(MewL10n.addPromptTemplate),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: TextField(
            key: const ValueKey('prompt-templates-search'),
            controller: _search,
            autofocus: false,
            onChanged: (v) => setState(() => _query = v),
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search_rounded),
              hintText: t('搜索快捷指令', 'Search quick prompts'),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _search.clear();
                        setState(() => _query = '');
                      },
                    ),
              border: OutlineInputBorder(
                borderRadius: MewRadius.rPill,
                borderSide: BorderSide(color: mew.cardBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: MewRadius.rPill,
                borderSide: BorderSide(color: mew.cardBorder),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: MewRadius.rPill,
                borderSide: BorderSide(color: scheme.primary, width: 1.4),
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView(
            controller: widget.scroll,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: EdgeInsets.fromLTRB(16, 4, 16, 24 + MediaQuery.paddingOf(context).bottom),
            children: [
              _sectionHeader(context, MewL10n.customPrompts, custom.length),
              if (custom.isEmpty)
                Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
                  decoration: BoxDecoration(
                    color: mew.cardSurface,
                    borderRadius: MewRadius.rMd,
                    border: Border.all(color: mew.cardBorder.withValues(alpha: 0.8), width: 0.85),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(color: mew.accentSoft, shape: BoxShape.circle),
                        child: Icon(Icons.add_circle_outline_rounded, size: 20, color: scheme.primary),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          MewL10n.noPromptTemplates,
                          style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                      TextButton(onPressed: () => _openPromptEditor(context), child: Text(MewL10n.addPromptTemplate)),
                    ],
                  ),
                )
              else
                for (var i = 0; i < custom.length; i++)
                  EntranceFx(
                    index: i,
                    dy: 6,
                    child: _PromptTemplateCard(
                      template: custom[i],
                      pickMode: widget.pickMode,
                      onTap: () => _handleTap(context, custom[i]),
                      onEdit: () => _openPromptEditor(context, initial: custom[i]),
                      onDelete: () => _deleteTemplate(context, store, custom[i]),
                    ),
                  ),
              const SizedBox(height: 6),
              _sectionHeader(context, MewL10n.builtInPrompts, builtIn.length),
              for (var i = 0; i < builtIn.length; i++)
                EntranceFx(
                  index: i + custom.length,
                  dy: 6,
                  child: _PromptTemplateCard(
                    template: builtIn[i],
                    pickMode: widget.pickMode,
                    onTap: () => _handleTap(context, builtIn[i]),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sectionHeader(BuildContext context, String label, int count) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      child: Row(
        children: [
          Text(
            label,
            style: theme.textTheme.labelLarge?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(color: mew.accentSoft, borderRadius: MewRadius.rPill),
            child: Text(
              '$count',
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  void _handleTap(BuildContext context, PromptTemplate template) {
    FocusManager.instance.primaryFocus?.unfocus();
    HapticFeedback.selectionClick();
    if (widget.pickMode) {
      Navigator.of(context).pop(template.content);
    } else if (!template.isBuiltIn) {
      _openPromptEditor(context, initial: template);
    } else {
      copyText(context, template.content);
    }
  }

  Future<void> _deleteTemplate(BuildContext context, SettingsStore store, PromptTemplate template) async {
    FocusManager.instance.primaryFocus?.unfocus();
    store.removePromptTemplate(template.id);
    if (context.mounted) toast(context, MewL10n.promptDeleted);
  }
}

class _PromptTemplateCard extends StatelessWidget {
  const _PromptTemplateCard({
    required this.template,
    required this.pickMode,
    required this.onTap,
    this.onEdit,
    this.onDelete,
  });

  final PromptTemplate template;
  final bool pickMode;
  final VoidCallback onTap;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Material(
        key: ValueKey('prompt-card-${template.id}'),
        color: mew.cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rMd,
          side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.88), width: 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: template.isBuiltIn ? mew.accentSoft : scheme.primary.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(promptTemplateIcon(template.icon), size: 19, color: scheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        template.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        template.content.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                if (onEdit != null)
                  IconButton(
                    key: ValueKey('prompt-edit-${template.id}'),
                    tooltip: MewL10n.editPromptTemplate,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.edit_outlined, size: 18, color: scheme.onSurfaceVariant),
                    onPressed: onEdit,
                  ),
                if (onDelete != null)
                  IconButton(
                    key: ValueKey('prompt-delete-${template.id}'),
                    tooltip: MewL10n.deleteAction,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.error),
                    onPressed: onDelete,
                  ),
                if (pickMode && onEdit == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 9, right: 4),
                    child: Icon(Icons.north_west_rounded, size: 18, color: scheme.primary),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _openPromptEditor(BuildContext context, {PromptTemplate? initial}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  final store = context.read<SettingsStore>();
  final result = await showModalBottomSheet<PromptTemplate>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => _PromptTemplateEditorSheet(initial: initial),
  );
  FocusManager.instance.primaryFocus?.unfocus();
  if (result == null) return;
  store.upsertPromptTemplate(result);
  if (context.mounted) toast(context, MewL10n.promptSaved);
}

class _PromptTemplateEditorSheet extends StatefulWidget {
  const _PromptTemplateEditorSheet({this.initial});
  final PromptTemplate? initial;

  @override
  State<_PromptTemplateEditorSheet> createState() => _PromptTemplateEditorSheetState();
}

class _PromptTemplateEditorSheetState extends State<_PromptTemplateEditorSheet> {
  late final _title = TextEditingController(text: widget.initial?.title ?? '');
  late final _content = TextEditingController(text: widget.initial?.content ?? '');
  late String _icon = widget.initial?.icon ?? promptTemplateIconChoices.first.$1;

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    super.dispose();
  }

  void _save() {
    final title = _title.text.trim();
    final content = _content.text.trim();
    if (title.isEmpty || content.isEmpty) {
      toast(context, t('请填写指令名称和提示词内容', 'Please enter both name and content'), error: true);
      return;
    }
    Navigator.of(context)
        .pop(PromptTemplate(id: widget.initial?.id, title: title, content: _content.text, icon: _icon));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return SafeArea(
      child: SingleChildScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.initial == null ? MewL10n.addPromptTemplate : MewL10n.editPromptTemplate,
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: promptTemplateIconChoices.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final (key, iconData) = promptTemplateIconChoices[index];
                  final selected = _icon == key;
                  return Pressable(
                    onTap: () => setState(() => _icon = key),
                    scale: 0.92,
                    child: AnimatedContainer(
                      duration: MewMotion.duration(context, MewMotion.fast),
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: selected ? scheme.primary : mew.cardSurface,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: selected ? scheme.primary : mew.cardBorder,
                          width: selected ? 1.4 : 0.9,
                        ),
                      ),
                      child: Icon(iconData, size: 20, color: selected ? scheme.onPrimary : scheme.onSurfaceVariant),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('prompt-editor-title'),
              controller: _title,
              autofocus: false,
              maxLength: 36,
              decoration: InputDecoration(labelText: MewL10n.promptTitleLabel),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('prompt-editor-content'),
              controller: _content,
              autofocus: false,
              minLines: 4,
              maxLines: 8,
              decoration: InputDecoration(labelText: MewL10n.promptContentLabel, alignLabelWithHint: true),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('取消', 'Cancel'))),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('prompt-editor-save'),
                    onPressed: _save,
                    child: Text(t('保存', 'Save')),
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
