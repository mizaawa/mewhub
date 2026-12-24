import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

import '../../ai/message.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/assistant.dart';
import '../../data/conversation.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// A checkpoint stands alone. A greeting before the first prompt is a round too.
List<(int, int)> conversationRounds(List<MessageNode> nodes) {
  final rounds = <(int, int)>[];
  var afterSummary = false;
  for (final (i, node) in nodes.indexed) {
    final summary = node.current.parts.any((p) => p is TextPart && p.meta?['summary'] == true);
    if (rounds.isEmpty || node.role == Role.user || summary || afterSummary) {
      rounds.add((i, i));
    } else {
      rounds.last = (rounds.last.$1, i);
    }
    afterSummary = summary;
  }
  return rounds;
}

String messagePreview(ChatMessage message, Assistant assistant) {
  final user = message.role == Role.user;
  final text = applyRegexes(
    message.text,
    assistant.regexes,
    user ? RegexScope.user : RegexScope.assistant,
    visual: true,
  );
  final shown = user
      ? text
      : md.Document(
          extensionSet: md.ExtensionSet.gitHubFlavored,
          encodeHtml: false,
        ).parseLines(text.split('\n')).map((block) => block.textContent).join(' ');
  return [
    shown,
    for (final part in message.parts) ...[
      if (part is DocumentPart) '📎 ${part.fileName}',
      if (part is ImagePart) t('[图片]', '[Image]'),
      if (part is ToolPart) part.name,
    ],
  ].join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
}

class ConversationMap extends StatefulWidget {
  const ConversationMap({
    super.key,
    required this.conversation,
    required this.assistant,
    required this.focus,
    required this.readingPosition,
    required this.favorites,
    required this.onJump,
  });
  final Conversation conversation;
  final Assistant assistant;
  final FocusNode focus;
  final ValueGetter<int> readingPosition;
  final Set<String> favorites;
  final ValueChanged<int> onJump;

  @override
  State<ConversationMap> createState() => _ConversationMapState();
}

class _ConversationMapState extends State<ConversationMap> {
  final _input = TextEditingController();
  ScrollController? _list;
  late final int _current;
  late List<(int, int)> _rounds;
  // A streamed update creates a new message. Do not reparse all old answers
  // for each token or each keystroke; previews are computed on demand.
  var _previews = Expando<String>();
  RegExp? _match;

  @override
  void initState() {
    super.initState();
    // A preview can mount well after the chat's last build. Read the actual
    // viewport now, once per visit, not on every token or search edit.
    _current = widget.readingPosition();
    _rounds = conversationRounds(widget.conversation.nodes);
  }

  @override
  void didUpdateWidget(ConversationMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversation.nodes != widget.conversation.nodes) {
      _rounds = conversationRounds(widget.conversation.nodes);
    }
    if (oldWidget.assistant.regexes != widget.assistant.regexes) _previews = Expando<String>();
  }

  @override
  void dispose() {
    _input.dispose();
    _list?.dispose();
    super.dispose();
  }

  ScrollController _createController(double height, double viewport) {
    final index = _rounds.indexWhere((r) => _current >= r.$1 && _current <= r.$2);
    final maxOffset = (_rounds.length * height - viewport).clamp(0.0, double.infinity);
    return ScrollController(initialScrollOffset: (index * height).clamp(0.0, maxOffset), keepScrollOffset: false);
  }

  String _preview(int i) {
    final m = widget.conversation.nodes[i].current;
    return _previews[m] ??= messagePreview(m, widget.assistant);
  }

  int? _target((int, int) round) {
    if (_match == null) return round.$1;
    for (int i = round.$1; i <= round.$2; i++) {
      if (_match!.hasMatch(_preview(i))) return i;
    }
    return null;
  }

  void _search(String text) {
    final q = text.trim();
    setState(() => _match = q.isEmpty ? null : RegExp(RegExp.escape(q), caseSensitive: false));
    if (_list?.hasClients == true) _list!.jumpTo(0);
  }

  Widget _snippet(String text, TextStyle style, int lines) {
    final hit = _match?.firstMatch(text);
    if (hit == null) return Text(text, maxLines: lines, overflow: TextOverflow.ellipsis, style: style);
    final before = text.substring(0, hit.start);
    final lead = before.characters.takeLast(lines == 1 ? 4 : 10).toString();
    final colors = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: lead.length == before.length ? lead : '…$lead'),
          TextSpan(
            text: hit[0],
            style: TextStyle(
              color: colors.onPrimaryContainer,
              backgroundColor: colors.primaryContainer,
              fontWeight: FontWeight.bold,
            ),
          ),
          TextSpan(text: text.substring(hit.end)),
        ],
      ),
      maxLines: lines,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final nodes = widget.conversation.nodes;
    final height = 58 + MediaQuery.textScalerOf(context).scale(52);
    final results = [
      for (final round in _rounds)
        if (_target(round) case final int target) (round, target),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(borderRadius: MewRadius.rPill, boxShadow: MewShadows.soft(context)),
            child: Material(
              color: mew.cardSurface,
              shape: StadiumBorder(side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.9), width: 0.85)),
              clipBehavior: Clip.antiAlias,
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  Icon(Icons.search_rounded, size: 20, color: colors.onSurfaceVariant),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('map-search'),
                      controller: _input,
                      focusNode: widget.focus,
                      autofocus: false,
                      textInputAction: TextInputAction.search,
                      onChanged: _search,
                      onSubmitted: (_) {
                        if (results.isNotEmpty) widget.onJump(results.first.$2);
                      },
                      decoration: InputDecoration(
                        hintText: t('搜索消息', 'Search messages'),
                        isCollapsed: true,
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                      ),
                    ),
                  ),
                  if (_input.text.isNotEmpty)
                    IconButton(
                      tooltip: t('清空', 'Clear'),
                      icon: const Icon(Icons.close_rounded, size: 19),
                      onPressed: () {
                        _input.clear();
                        _search('');
                      },
                    ),
                  SizedBox(
                    height: 50,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                        decoration: BoxDecoration(color: mew.accentSoft, borderRadius: MewRadius.rPill),
                        child: Text(
                          '${results.length}',
                          key: const ValueKey('map-count'),
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (results.isEmpty)
                  Center(child: Text(t('没有找到匹配的消息', 'No matching messages'), style: theme.textTheme.bodyMedium)),
                LayoutBuilder(
                  builder: (context, box) {
                    _list ??= _createController(height, box.maxHeight);
                    return ListView.builder(
                      key: const ValueKey('map-list'),
                      // The header and SafeArea have already handled system insets.
                      padding: EdgeInsets.zero,
                      controller: _list,
                      itemCount: results.length,
                      itemExtent: height,
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      itemBuilder: (context, index) {
                        final ((first, last), target) = results[index];
                        final current = first <= _current && last >= _current;
                        final favorite = nodes
                            .getRange(first, last + 1)
                            .any((n) => widget.favorites.contains(n.current.id));
                        final question = nodes[first].role == Role.user;
                        final heading = question ? _preview(first) : widget.assistant.name;
                        final reply = [for (var i = first + (question ? 1 : 0); i <= last; i++) _preview(i)].join(' ');
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Material(
                            color: current ? mew.accentSoft : mew.cardSurface,
                            shape: RoundedRectangleBorder(
                              borderRadius: MewRadius.rMd,
                              side: current
                                  ? BorderSide(color: colors.primary, width: 1.5)
                                  : BorderSide(color: mew.cardBorder.withValues(alpha: 0.78), width: 0.8),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              key: ValueKey('map-round-${nodes[first].id}'),
                              onTap: () => widget.onJump(target),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Row(
                                      children: [
                                        if (favorite)
                                          Padding(
                                            padding: const EdgeInsets.only(right: 4),
                                            child: Icon(Icons.bookmark_rounded, size: 14, color: colors.primary),
                                          ),
                                        Expanded(
                                          child: _snippet(
                                            heading.isEmpty ? t('消息', 'Message') : heading,
                                            theme.textTheme.titleSmall!.copyWith(fontWeight: FontWeight.w600),
                                            1,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        ConstrainedBox(
                                          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .36),
                                          child: Text(
                                            formatDateTime(nodes[first].current.createdAt).replaceAll('-', '/'),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (reply.isNotEmpty) ...[
                                      const SizedBox(height: 6),
                                      Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          AvatarView(
                                            value: widget.assistant.avatar,
                                            fallback: widget.assistant.name,
                                            size: 18,
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: _snippet(
                                              reply,
                                              theme.textTheme.bodyMedium!.copyWith(
                                                color: colors.onSurfaceVariant,
                                                height: 1.4,
                                              ),
                                              2,
                                            ),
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
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
