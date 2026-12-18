import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/i18n.dart';
import '../widgets/common.dart';
import 'map_swipe.dart';

/// One region per reply, not one editable field per Markdown paragraph.
/// The full source is deliberately independent of the rendered selection.
class MessageSelection extends StatefulWidget {
  const MessageSelection({super.key, required this.source, required this.child});

  final String source;
  final Widget child;

  @override
  State<MessageSelection> createState() => _MessageSelectionState();
}

class _MessageSelectionState extends State<MessageSelection> {
  final _blocks = _MessageBlocks();

  @override
  void dispose() {
    _blocks.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionArea(
    contextMenuBuilder: (context, region) {
      void copy(String? text) {
        region.hideToolbar();
        region.clearSelection();
        if (text != null && text.isNotEmpty) unawaited(copyText(this.context, text));
      }

      return AdaptiveTextSelectionToolbar.buttonItems(
        anchors: region.contextMenuAnchors,
        buttonItems: [
          ContextMenuButtonItem(label: t('复制', 'Copy'), onPressed: () => copy(_blocks.getSelectedContent()?.plainText)),
          ContextMenuButtonItem(label: t('复制全部', 'Copy all'), onPressed: () => copy(widget.source)),
          ContextMenuButtonItem(
            label: t('全选', 'Select all'),
            onPressed: () => region.selectAll(SelectionChangedCause.toolbar),
          ),
        ],
      );
    },
    child: MapSwipe.selectableContent(context, SelectionContainer(delegate: _blocks, child: widget.child)),
  );
}

/// Flutter normally concatenates independent Text widgets with no separator.
/// Preserve paragraph boundaries and separate columns without changing the
/// selected characters (notably whitespace and punctuation in code blocks).
class _MessageBlocks extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final text = StringBuffer();
    Rect? previous;
    for (final child in selectables) {
      final part = child.getSelectedContent()?.plainText;
      if (part == null || part.isEmpty) continue;
      final boxes = child.boundingBoxes;
      if (boxes.isNotEmpty) {
        final transform = getTransformFrom(child);
        final first = MatrixUtils.transformRect(transform, boxes.first);
        if (previous != null) {
          if (first.top >= previous.bottom - 1) {
            text.write('\n');
          } else if (first.left > previous.right + 4) {
            text.write(' ');
          }
        }
        previous = MatrixUtils.transformRect(transform, boxes.last);
      }
      text.write(part);
    }
    return text.isEmpty ? null : SelectedContent(plainText: text.toString());
  }
}
