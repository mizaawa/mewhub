import 'dart:async';

import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

import '../../ai/message.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/assistant.dart';
import '../../data/conversation.dart';
import '../../data/settings.dart';
import '../../tools/cartesian_plot.dart';
import '../theme.dart';
import '../widgets/cartesian_plot_view.dart';
import '../widgets/common.dart';
import '../widgets/image_viewer.dart';
import '../widgets/markdown_view.dart';
import '../widgets/motion.dart';
import '../widgets/streaming_reveal.dart';
import 'message_selection.dart';
import 'reasoning_card.dart';
import 'tool_card.dart';

enum MessageAction {
  copy,
  copyPlainText,
  edit,
  regenerate,
  branchPrev,
  branchNext,
  branchFromHere,
  delete,
  fork,
  translate,
  speak,
  favorite,
  share,
}

/// Converts Markdown text into clean, readable plain text while preserving
/// paragraph breaks and list structure.
String markdownToPlainText(String source) {
  final trimmed = source.trim();
  if (trimmed.isEmpty) return '';
  final doc = md.Document(extensionSet: md.ExtensionSet.gitHubFlavored, encodeHtml: false);
  final nodes = doc.parseLines(trimmed.split('\n'));
  final blocks = <String>[];
  for (final node in nodes) {
    final text = node.textContent.trim();
    if (text.isNotEmpty) blocks.add(text);
  }
  return blocks.isEmpty ? trimmed : blocks.join('\n\n');
}

String? fontFamilyFor(ChatFont f) => switch (f) {
  ChatFont.system => null,
  ChatFont.serif => 'serif',
  ChatFont.mono => 'monospace',
};

/// Renders one message node (with branch switcher and actions).
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.node,
    required this.index,
    required this.assistant,
    required this.display,
    required this.streaming,
    required this.isLast,
    required this.favorite,
    required this.onAction,
    required this.onApprove,
    this.error,
  });

  final MessageNode node;
  final int index;
  final Assistant assistant;
  final DisplaySettings display;
  final bool streaming;
  final bool isLast;
  final bool favorite;
  final void Function(MessageAction a) onAction;
  final void Function(String callId, bool approved) onApprove;
  final String? error;

  ChatMessage get m => node.current;

  Widget _image(ImagePart part, {bool thumbnail = false}) {
    final json = part.meta?['cartesian_plot'];
    if (json is Map<String, dynamic>) {
      try {
        return ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: CartesianPlotCard(plot: CartesianPlot.fromJson(json)),
        );
      } on FormatException {
        // Malformed imported metadata must not prevent viewing the image.
      }
    }
    return thumbnail ? _Thumb(url: part.url) : NetworkImageTile(url: part.url);
  }

  @override
  Widget build(BuildContext context) {
    final isUser = m.role == Role.user;
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
        child: isUser ? _user(context) : _assistant(context),
      ),
    );
  }

  Widget _user(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final simplifyShadow = MewPerf.shouldSimplifyShadows(context);
    final text = applyRegexes(m.text, assistant.regexes, RegexScope.user, visual: true);
    final images = m.parts.whereType<ImagePart>().toList();
    final docs = m.parts.whereType<DocumentPart>().toList();
    final bubble = Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.82),
      padding: const EdgeInsets.fromLTRB(16, 11, 16, 11),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            scheme.primary.withValues(alpha: 0.95),
            Color.lerp(scheme.primary, MewThemeColors.of(context).accentGlow, 0.35)!,
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(MewRadius.md),
          topRight: Radius.circular(MewRadius.md),
          bottomLeft: Radius.circular(MewRadius.md),
          bottomRight: Radius.circular(8),
        ),
        boxShadow: [
          BoxShadow(
            color: scheme.primary.withValues(alpha: simplifyShadow ? 0.14 : 0.18),
            blurRadius: simplifyShadow ? 8 : 14,
            offset: Offset(0, simplifyShadow ? 3 : 5),
          ),
        ],
      ),
      child: Text(
        text,
        style: TextStyle(
          color: Colors.white,
          fontSize: 15.5 * display.fontScale,
          height: 1.5,
          fontFamily: fontFamilyFor(display.chatFont),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [for (final img in images) _image(img, thumbnail: true)],
            ),
          ),
        if (docs.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [for (final d in docs) _DocChip(doc: d)],
            ),
          ),
        if (text.trim().isNotEmpty) MessageSelection(key: ValueKey(m.id), source: m.text, child: bubble),
        _footer(context, alignEnd: true),
      ],
    );
  }

  Widget _assistant(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final children = <Widget>[];
    final parts = m.parts;
    final hasVisible = parts.any(
      (p) => switch (p) {
        TextPart(:final text) => text.trim().isNotEmpty,
        ReasoningPart(:final text) => text.trim().isNotEmpty || !p.finished,
        _ => true,
      },
    );
    for (final p in parts) {
      final start = children.length;
      switch (p) {
        case ReasoningPart():
          if (display.showThinking && (p.text.trim().isNotEmpty || (streaming && !p.finished))) {
            children.add(
              ReasoningCard(
                key: ValueKey('r-${m.id}-${p.startedAt?.microsecondsSinceEpoch}'),
                part: streaming ? p : p.copyWith(finishedAt: p.finishedAt ?? DateTime.now()),
                streaming: streaming,
                autoCollapse: display.autoCollapseThinking,
                fontScale: display.fontScale,
              ),
            );
          }
        case TextPart(:final text):
          final shown = applyRegexes(text, assistant.regexes, RegexScope.assistant, visual: true);
          if (shown.trim().isEmpty) continue;
          children.add(
            StreamingReveal(
              text: shown,
              streaming: streaming,
              latex: display.latex,
              codeWrap: display.codeWrap,
              lineNumbers: display.codeLineNumbers,
              fontScale: display.fontScale,
              fontFamily: fontFamilyFor(display.chatFont),
            ),
          );
        case ToolPart():
          children.add(
            ToolCard(
              key: ValueKey('t-${p.callId}'),
              part: p,
              onApprove: () => onApprove(p.callId, true),
              onDeny: () => onApprove(p.callId, false),
            ),
          );
        case ServerToolPart():
          if (p.name != 'web_search_result') {
            children.add(_ServerToolChip(key: ValueKey('s-${p.callId}'), part: p));
          }
        case ImagePart():
          children.add(_image(p));
        case CitationsPart(:final items):
          children.add(CitationChips(items: items));
        case DocumentPart():
          children.add(_DocChip(doc: p));
      }
      // Controls, attachment names and tool metadata are not reply text.
      if (p is! TextPart && children.length > start) {
        final child = children.removeLast();
        children.add(SelectionContainer.disabled(key: child.key, child: child));
      }
    }
    if (streaming && (!hasVisible || _waitingAfterTool)) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: TypingDots(color: scheme.primary),
        ),
      );
    }
    final bodyCount = children.length;
    if (m.translation != null && m.translation!.isNotEmpty) {
      children.add(
        Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.translate_rounded, size: 14, color: scheme.primary),
                  const SizedBox(width: 6),
                  Text(
                    t('译文', 'Translation'),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.primary),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              MessageSelection(
                source: m.translation!,
                child: MarkdownView(data: m.translation!, latex: display.latex, fontScale: display.fontScale * 0.95),
              ),
            ],
          ),
        ),
      );
    }
    final err = m.error ?? (isLast ? error : null);
    if (err != null && !streaming) {
      children.add(_ErrorCard(message: err, onRetry: () => onAction(MessageAction.regenerate)));
    }
    if (m.interrupted && !streaming) {
      children.add(_InterruptedMark(onRetry: () => onAction(MessageAction.regenerate)));
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...children.take(bodyCount),
        for (final extra in children.skip(bodyCount)) SelectionContainer.disabled(child: extra),
      ],
    );
    final body = display.bubbleAssistant
        ? Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(8),
                topRight: Radius.circular(MewRadius.md),
                bottomLeft: Radius.circular(MewRadius.md),
                bottomRight: Radius.circular(MewRadius.md),
              ),
            ),
            child: content,
          )
        : content;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _assistantHeader(context),
        const SizedBox(height: 6),
        MessageSelection(key: ValueKey(m.id), source: m.text, child: body),
        _footer(context, alignEnd: false),
      ],
    );
  }

  bool get _waitingAfterTool {
    if (m.parts.isEmpty) return true;
    final last = m.parts.last;
    return last is ToolPart && last.executed;
  }

  Widget _assistantHeader(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final name = assistant.name.trim().isEmpty ? 'MewBot' : assistant.name.trim();
    final model = m.modelName?.trim() ?? '';
    final showModel = display.showModelName && model.isNotEmpty && model != name;
    final time = display.showTimestamps ? formatTime(m.createdAt) : '';
    final sub = [if (showModel) model, if (time.isNotEmpty) time].join(' · ');
    return Row(
      key: const ValueKey('assistant-header'),
      children: [
        AvatarView(value: assistant.avatar, fallback: model.isEmpty ? name : model, size: sub.isEmpty ? 28 : 34),
        const SizedBox(width: 9),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700, height: 1.2),
              ),
              if (sub.isNotEmpty)
                Text(
                  sub,
                  key: const ValueKey('assistant-header-model'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                    fontSize: 11,
                    height: 1.25,
                    letterSpacing: 0.1,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _footer(BuildContext context, {required bool alignEnd}) {
    final scheme = Theme.of(context).colorScheme;
    if (streaming) return const _FooterReveal(child: null);
    final branches = node.messages.length;
    final usage = m.usage;
    final mute = Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final items = <Widget>[
      if (branches > 1) ...[
        _MiniButton(
          icon: Icons.chevron_left_rounded,
          onTap: node.selected > 0 ? () => onAction(MessageAction.branchPrev) : null,
        ),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          child: Text('${node.selected + 1}/$branches', key: ValueKey(node.selected), style: mute),
        ),
        _MiniButton(
          icon: Icons.chevron_right_rounded,
          onTap: node.selected < branches - 1 ? () => onAction(MessageAction.branchNext) : null,
        ),
        const SizedBox(width: 4),
      ],
      _MiniButton(icon: Icons.copy_rounded, tooltip: MewL10n.copyMarkdown, onTap: () => onAction(MessageAction.copy)),
      if (m.role == Role.assistant) ...[
        _MiniButton(
          icon: Icons.refresh_rounded,
          tooltip: t('重新生成', 'Regenerate'),
          onTap: () => onAction(MessageAction.regenerate),
        ),
        _MiniButton(
          icon: Icons.volume_up_outlined,
          tooltip: t('朗读', 'Read aloud'),
          onTap: () => onAction(MessageAction.speak),
        ),
      ] else
        _MiniButton(icon: Icons.edit_outlined, tooltip: t('编辑', 'Edit'), onTap: () => onAction(MessageAction.edit)),
      _MiniButton(
        key: ValueKey('message-bookmark-${m.id}'),
        icon: favorite ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
        color: favorite ? scheme.primary : null,
        tooltip: favorite ? MewL10n.unbookmarkAction : MewL10n.bookmarkAction,
        animateIconChange: true,
        onTap: () => onAction(MessageAction.favorite),
      ),
      _MiniButton(
        key: ValueKey('message-branch-${node.id}'),
        icon: Icons.call_split_rounded,
        tooltip: MewL10n.branchFromHere,
        onTap: () => onAction(MessageAction.branchFromHere),
      ),
      _MiniButton(icon: Icons.more_horiz_rounded, tooltip: MewL10n.moreActions, onTap: () => _menu(context)),
      if (display.showTokenUsage && usage != null && !usage.isEmpty) ...[
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            '↑${formatTokens(usage.input)} ↓${formatTokens(usage.output)}'
            '${usage.cached > 0 ? ' · ${t('缓存', 'cache')} ${formatTokens(usage.cached)}' : ''}',
            style: mute,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ];
    return _FooterReveal(
      child: Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Row(mainAxisAlignment: alignEnd ? MainAxisAlignment.end : MainAxisAlignment.start, children: items),
      ),
    );
  }

  void _menu(BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    final isAssistant = m.role == Role.assistant;
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        builder: (ctx) {
          final scheme = Theme.of(ctx).colorScheme;
          Widget tile(IconData i, String label, MessageAction a, {String? subtitle, bool danger = false, Key? key}) {
            final color = danger ? scheme.error : scheme.primary;
            final textColor = danger ? scheme.error : null;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              child: ListTile(
                key: key,
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(color: color.withValues(alpha: 0.12), shape: BoxShape.circle),
                  child: Icon(i, size: 18, color: color),
                ),
                title: Text(
                  label,
                  style: TextStyle(color: textColor, fontWeight: FontWeight.w600),
                ),
                subtitle: subtitle == null ? null : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () {
                  Navigator.pop(ctx);
                  onAction(a);
                },
              ),
            );
          }

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  tile(Icons.copy_rounded, MewL10n.copyMarkdown, MessageAction.copy),
                  tile(
                    Icons.notes_rounded,
                    MewL10n.copyPlainText,
                    MessageAction.copyPlainText,
                    key: const ValueKey('message-menu-copy-plain'),
                  ),
                  tile(
                    favorite ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                    favorite ? MewL10n.unbookmarkAction : MewL10n.bookmarkAction,
                    MessageAction.favorite,
                    key: const ValueKey('message-menu-bookmark'),
                  ),
                  tile(Icons.edit_outlined, t('编辑', 'Edit'), MessageAction.edit),
                  if (isAssistant) tile(Icons.refresh_rounded, t('重新生成', 'Regenerate'), MessageAction.regenerate),
                  tile(Icons.translate_rounded, t('翻译', 'Translate'), MessageAction.translate),
                  if (isAssistant) tile(Icons.volume_up_outlined, t('朗读', 'Read aloud'), MessageAction.speak),
                  tile(
                    Icons.call_split_rounded,
                    MewL10n.branchFromHere,
                    MessageAction.branchFromHere,
                    subtitle: MewL10n.branchFromHereSubtitle,
                    key: const ValueKey('message-menu-branch-here'),
                  ),
                  tile(Icons.ios_share_rounded, t('分享', 'Share'), MessageAction.share),
                  tile(Icons.delete_outline_rounded, t('删除', 'Delete'), MessageAction.delete, danger: true),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Message actions under a bubble. They fade up once, at the moment a reply
/// finishes streaming; messages that scroll back into view (or are opened
/// from history) show them straight away with zero AnimationController or
/// Opacity layer overhead.
class _FooterReveal extends StatefulWidget {
  const _FooterReveal({required this.child});

  /// Null while the reply is still streaming: a small gap is kept instead.
  final Widget? child;

  @override
  State<_FooterReveal> createState() => _FooterRevealState();
}

class _FooterRevealState extends State<_FooterReveal> with SingleTickerProviderStateMixin {
  AnimationController? _c;
  bool _animating = false;

  void _startReveal() {
    final c = _c ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 380))
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted && _animating) {
          setState(() => _animating = false);
        }
      });
    _animating = true;
    unawaited(c.forward(from: 0));
  }

  @override
  void didUpdateWidget(_FooterReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.child == null && widget.child != null) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _animating = false;
      } else {
        _startReveal();
      }
    } else if (widget.child == null) {
      _animating = false;
      _c?.stop();
    }
  }

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.child;
    if (child == null) return const SizedBox(height: 4);
    final controller = _c;
    if (!_animating || controller == null || controller.isCompleted) {
      return child;
    }
    return AnimatedBuilder(
      animation: controller,
      builder: (context, inner) {
        final v = Curves.easeOutCubic.transform(controller.value);
        return Opacity(
          opacity: v,
          child: Transform.translate(offset: Offset(0, (1 - v) * 4), child: inner),
        );
      },
      child: child,
    );
  }
}

class _MiniButton extends StatelessWidget {
  const _MiniButton({
    super.key,
    required this.icon,
    this.onTap,
    this.color,
    this.tooltip,
    this.animateIconChange = false,
  });
  final IconData icon;
  final VoidCallback? onTap;
  final Color? color;
  final String? tooltip;
  final bool animateIconChange;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = color ?? scheme.onSurfaceVariant.withValues(alpha: onTap == null ? 0.3 : 0.78);
    final iconWidget = Icon(icon, key: animateIconChange ? ValueKey('$icon$color') : null, size: 17, color: c);
    final btn = Pressable(
      onTap: onTap,
      scale: 0.85,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: animateIconChange
            ? AnimatedSwitcher(
                duration: MewMotion.duration(context, MewMotion.fast),
                transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
                child: iconWidget,
              )
            : iconWidget,
      ),
    );
    return tooltip == null ? btn : Tooltip(message: tooltip!, child: btn);
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb({required this.url});
  final String url;

  @override
  Widget build(BuildContext context) {
    final cachePx = (110 * MediaQuery.devicePixelRatioOf(context)).round().clamp(110, 440);
    return GestureDetector(
      onTap: () => openImageViewer(context, url),
      child: ClipRRect(
        borderRadius: MewRadius.rSm,
        child: Image(
          image: ResizeImage.resizeIfNeeded(cachePx, cachePx, imageProviderFor(url)),
          width: 110,
          height: 110,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
        ),
      ),
    );
  }
}

class _DocChip extends StatelessWidget {
  const _DocChip({required this.doc});
  final DocumentPart doc;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = doc.extractedText == null ? '' : ' · ${formatTokens(doc.extractedText!.length)} chars';
    return Container(
      constraints: const BoxConstraints(maxWidth: 240),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(color: scheme.surfaceContainerLow, borderRadius: MewRadius.rPill),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.description_outlined, size: 17, color: scheme.primary),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              '${doc.fileName}$size',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _ServerToolChip extends StatefulWidget {
  const _ServerToolChip({super.key, required this.part});
  final ServerToolPart part;

  @override
  State<_ServerToolChip> createState() => _ServerToolChipState();
}

class _ServerToolChipState extends State<_ServerToolChip> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    if (!widget.part.done) _startTicker();
  }

  @override
  void didUpdateWidget(_ServerToolChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.part.done && widget.part.done) {
      _ticker?.cancel();
    } else if (oldWidget.part.done && !widget.part.done) {
      _startTicker();
    }
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final part = widget.part;
    final input = asMap(part.input);
    final q = input['query'] ?? asMap(input['action'])['query'] ?? '';
    final seconds = part.startedAt == null
        ? ''
        : ' · ${((part.finishedAt ?? DateTime.now()).difference(part.startedAt!).inMilliseconds / 1000).toStringAsFixed(1)}s';
    final status = asStr(part.meta?['status']);
    final label = part.name == 'web_search'
        ? '${toolLabel(part.name)} · ${switch (status) {
            'completed' => t('搜索完成', 'Search complete'),
            'searching' => t('正在搜索', 'Searching'),
            _ => t('搜索已启动', 'Starting search'),
          }}$seconds${q.toString().isEmpty ? '' : ': $q'}'
        : '${toolLabel(part.name)}${q.toString().isEmpty ? '' : ': $q'}';
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          children: [
            Icon(toolIcon(part.name), size: 16, color: scheme.primary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Marks a reply the user stopped, with a one-tap way to ask again.
class _InterruptedMark extends StatelessWidget {
  const _InterruptedMark({required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.pause_circle_outline_rounded, size: 14, color: scheme.onSurfaceVariant.withValues(alpha: 0.8)),
          const SizedBox(width: 5),
          Text(
            t('已停止生成', 'Stopped'),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(width: 2),
          Pressable(
            onTap: onRetry,
            scale: 0.9,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              child: Text(
                t('继续', 'Retry'),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.primary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return EntranceFx(
      child: Container(
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline_rounded, size: 18, color: scheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: SelectableText(
                message,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer),
              ),
            ),
            TextButton(onPressed: onRetry, child: Text(t('重试', 'Retry'))),
          ],
        ),
      ),
    );
  }
}
