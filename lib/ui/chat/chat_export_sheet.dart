import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';

import '../../ai/message.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/assistant.dart';
import '../../data/conversation.dart';
import '../export.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/image_viewer.dart';
import '../widgets/markdown_view.dart';
import 'conversation_map.dart';

Future<void> showChatExportSheet(BuildContext context, Conversation chat, Assistant assistant) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (_) => _ExportSheet(chat: chat, assistant: assistant),
  );
}

class _ExportSheet extends StatefulWidget {
  const _ExportSheet({required this.chat, required this.assistant});
  final Conversation chat;
  final Assistant assistant;
  @override
  State<_ExportSheet> createState() => _ExportSheetState();
}

class _ExportSheetState extends State<_ExportSheet> {
  late final _selected = {for (final node in widget.chat.nodes) node.id};
  final _boundary = GlobalKey();
  bool _preview = false;
  bool _image = false;
  bool _thinking = false;
  bool _expanded = true;
  bool _busy = false;

  Conversation get _chat => widget.chat.copyWith(
    nodes: [
      for (final node in widget.chat.nodes)
        if (_selected.contains(node.id)) node,
    ],
  );

  Future<Uint8List> _png(Conversation chat) async {
    for (final m in chat.currentMessages) {
      for (final image in m.parts.whereType<ImagePart>()) {
        if (!mounted) throw StateError('Closed');
        await precacheImage(_attachment(image), context, onError: (_, _) {});
      }
    }
    await WidgetsBinding.instance.endOfFrame;
    final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final size = boundary.size;
    // Bound both the longest texture dimension and the RGBA buffer (~40 MB).
    final scale = math.min(2.5, math.min(12000 / size.height, math.sqrt(10000000 / size.width / size.height)));
    if (scale < 1) {
      throw StateError(t('图片太长，请减少消息或改用 Markdown', 'Image too tall. Select fewer messages or use Markdown.'));
    }
    final image = await boundary.toImage(pixelRatio: scale);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('PNG');
      return Uint8List.sublistView(data);
    } finally {
      image.dispose();
    }
  }

  Future<void> _export(bool share) async {
    setState(() => _busy = true);
    try {
      final chat = _chat;
      final mime = _image ? 'image/png' : 'text/markdown';
      final name = '${ConversationExport.fileName(chat).characters.take(48)}.${_image ? 'png' : 'md'}';
      final bytes = _image
          ? await _png(chat)
          : utf8.encode(ConversationExport.markdown(chat, includeReasoning: _thinking));
      if (!mounted) return;
      if (share) {
        final box = context.findRenderObject()! as RenderBox;
        final result = await SharePlus.instance.share(
          ShareParams(
            files: [XFile.fromData(bytes, mimeType: mime, name: name)],
            fileNameOverrides: [name],
            sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size,
          ),
        );
        if (result.status == ShareResultStatus.dismissed) return;
      } else if (!await saveBytes(bytes, name, mime: mime)) {
        return;
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) toast(context, '${t('导出失败', 'Export failed')}: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _picker() {
    final nodes = widget.chat.nodes;
    final all = _selected.length == nodes.length;
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: Text(t('选择消息', 'Select messages'), style: Theme.of(context).textTheme.titleSmall)),
            TextButton(
              onPressed: () => setState(() {
                if (all) {
                  _selected.clear();
                } else {
                  _selected.addAll(nodes.map((n) => n.id));
                }
              }),
              child: Text(all ? t('取消全选', 'Deselect all') : t('全选', 'Select all')),
            ),
          ],
        ),
        Expanded(
          child: ListView.builder(
            itemCount: nodes.length,
            itemBuilder: (context, i) {
              final node = nodes[i];
              final m = node.current;
              final preview = messagePreview(m, widget.assistant);
              return CheckboxListTile(
                key: ValueKey('export-${node.id}'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                value: _selected.contains(node.id),
                contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                title: Text(
                  m.role == Role.user ? t('我', 'You') : m.modelName ?? widget.assistant.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  preview.isEmpty ? t('[无正文]', '[No text]') : preview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onChanged: (v) => setState(() {
                  if (v == true) {
                    _selected.add(node.id);
                  } else {
                    _selected.remove(node.id);
                  }
                }),
              );
            },
          ),
        ),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _selected.isEmpty ? null : () => setState(() => _preview = true),
            child: Text(t('下一步', 'Next')),
          ),
        ),
      ],
    );
  }

  Widget _options() {
    final chat = _chat;
    final hasThinking = chat.currentMessages.any((m) => m.reasoningText.isNotEmpty);
    final canRender =
        chat.nodes.length <= 150 &&
        chat.currentMessages.fold<int>(
              0,
              (count, m) => count + m.text.length + (_thinking && _expanded ? m.reasoningText.length : 0),
            ) <
            50000;
    final tooLong = _image && !canRender;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          segments: [
            const ButtonSegment(value: false, icon: Icon(Icons.description_outlined), label: Text('Markdown')),
            ButtonSegment(value: true, icon: const Icon(Icons.image_outlined), label: Text(t('图片', 'Image'))),
          ],
          selected: {_image},
          showSelectedIcon: false,
          onSelectionChanged: (v) => setState(() => _image = v.first),
        ),
        if (hasThinking)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(t('包含思考过程', 'Include reasoning')),
            value: _thinking,
            onChanged: (v) => setState(() => _thinking = v),
          ),
        if (_image && _thinking && hasThinking)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(t('展开思考过程', 'Expand reasoning')),
            value: _expanded,
            onChanged: (v) => setState(() => _expanded = v),
          ),
        const SizedBox(height: 8),
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(_image),
            child: tooLong
                ? Text(t('图片太长，请减少消息或改用 Markdown', 'Image too tall. Select fewer messages or use Markdown.'))
                : _image
                ? RepaintBoundary(
                    key: _boundary,
                    child: ExportTranscript(
                      chat: chat,
                      assistant: widget.assistant,
                      thinking: _thinking,
                      expanded: _expanded,
                    ),
                  )
                : Text(
                    ConversationExport.markdown(chat, includeReasoning: _thinking),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: tooLong ? null : () => _export(false),
                icon: const Icon(Icons.save_alt_rounded),
                label: Text(t('保存', 'Save')),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                onPressed: tooLong ? null : () => _export(true),
                icon: const Icon(Icons.ios_share_rounded),
                label: Text(t('分享', 'Share')),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: FractionallySizedBox(
      heightFactor: .86,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        child: AbsorbPointer(
          absorbing: _busy,
          child: Column(
            children: [
              Row(
                children: [
                  if (_preview)
                    IconButton(
                      onPressed: () => setState(() => _preview = false),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                  Expanded(child: Text(t('导出对话', 'Export chat'), style: Theme.of(context).textTheme.titleLarge)),
                  Text('${_selected.length}/${widget.chat.nodes.length}'),
                  IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
                ],
              ),
              if (_busy) const LinearProgressIndicator(),
              Expanded(child: _preview ? _options() : _picker()),
            ],
          ),
        ),
      ),
    ),
  );
}

ImageProvider _attachment(ImagePart image) => ResizeImage.resizeIfNeeded(1000, null, imageProviderFor(image.url));

/// The PNG comes from this same full, scrollable preview, never a screenshot
/// of the chat viewport (which could leak unrelated messages or controls).
class ExportTranscript extends StatelessWidget {
  const ExportTranscript({
    super.key,
    required this.chat,
    required this.assistant,
    required this.thinking,
    required this.expanded,
  });
  final Conversation chat;
  final Assistant assistant;
  final bool thinking, expanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return ColoredBox(
      color: colors.surface,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(chat.title.isEmpty ? 'MewHub' : chat.title, style: theme.textTheme.titleLarge),
            for (final m in chat.currentMessages) ...[
              const SizedBox(height: 18),
              Text(
                '${m.role == Role.user ? t('我', 'You') : m.modelName ?? assistant.name} · ${formatTime(m.createdAt)}',
                style: theme.textTheme.labelLarge?.copyWith(color: colors.primary),
              ),
              const SizedBox(height: 6),
              for (final part in m.parts)
                switch (part) {
                  TextPart(:final text) => m.role == Role.user ? Text(text) : MarkdownView(data: text, forExport: true),
                  ReasoningPart(:final text) when thinking && text.isNotEmpty => Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: colors.surfaceContainerHigh, borderRadius: MewRadius.rSm),
                    child: Text(
                      expanded ? text : t('思考过程已折叠', 'Reasoning collapsed'),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  DocumentPart() => Text('📎 ${part.fileName}'),
                  ImagePart() => Image(
                    image: _attachment(part),
                    fit: BoxFit.contain,
                    height: 210,
                    errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
                  ),
                  CitationsPart() => Text(part.items.map((c) => c.title).join(' · '), style: theme.textTheme.bodySmall),
                  ToolPart() => Text('↳ ${part.name}', style: theme.textTheme.bodySmall),
                  _ => const SizedBox.shrink(),
                },
            ],
            const SizedBox(height: 20),
            Text(
              'MewHub  ·  ${formatDate(chat.createdAt)}',
              style: theme.textTheme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
