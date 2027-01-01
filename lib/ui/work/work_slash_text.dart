import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../work/work_slash_commands.dart';

// Keep the original text offsets for selection, clipboard and IME. A WidgetSpan
// would replace the command with a single placeholder in the editable text.
final _slashToken = RegExp(r'^/[a-zA-Z][a-zA-Z0-9_:-]*(?=\s|$)');

class WorkSlashSpaceFormatter extends TextInputFormatter {
  const WorkSlashSpaceFormatter(this.engineId);

  final String engineId;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final text = newValue.text;
    if (!text.startsWith('/') ||
        !newValue.selection.isCollapsed ||
        newValue.selection.end != text.length ||
        !newValue.composing.isCollapsed ||
        (oldValue.text.startsWith(text) && oldValue.composing.isCollapsed)) {
      return newValue;
    }
    // A space typed out of habit immediately after the inserted separator.
    if (text.endsWith('  ') &&
        text == '${oldValue.text} ' &&
        isCompleteWorkSlashCommand(text.substring(0, text.length - 2), engineId: engineId)) {
      return oldValue;
    }
    if (_slashToken.firstMatch(text)?.end != text.length || !isCompleteWorkSlashCommand(text, engineId: engineId)) {
      return newValue;
    }
    return TextEditingValue(
      text: '$text ',
      selection: TextSelection.collapsed(offset: text.length + 1),
    );
  }
}

TextSpan? workSlashSpan(
  String text,
  ColorScheme colors, {
  TextStyle? style,
  String? engineId,
  TextRange composing = TextRange.empty,
}) {
  final match = _slashToken.firstMatch(text);
  if (match == null || (composing.isValid && composing.start < match.end)) return null;
  final command = match.group(0)!;
  final complete =
      match.end < text.length || engineId == null || isCompleteWorkSlashCommand(command, engineId: engineId);
  final (accent, onAccent) = switch (command.toLowerCase()) {
    '/plan' => (colors.tertiary, colors.onTertiary),
    '/review' => (colors.secondary, colors.onSecondary),
    _ => (colors.primary, colors.onPrimary),
  };
  final end = composing.isValid ? composing.start : text.length;
  return TextSpan(
    style: style,
    children: [
      TextSpan(
        text: command,
        style: TextStyle(
          color: complete ? onAccent : accent,
          backgroundColor: complete ? accent : null,
          fontWeight: FontWeight.w800,
          letterSpacing: complete ? 0.6 : null,
        ),
      ),
      if (match.end < end) TextSpan(text: text.substring(match.end, end)),
      if (composing.isValid) ...[
        TextSpan(
          text: composing.textInside(text),
          style: const TextStyle(decoration: TextDecoration.underline),
        ),
        TextSpan(text: composing.textAfter(text)),
      ],
    ],
  );
}

class WorkPromptEditingController extends TextEditingController {
  WorkPromptEditingController({this.engineId = 'codex-appserver'});

  String engineId;

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final composing = withComposing && value.isComposingRangeValid && !value.composing.isCollapsed
        ? value.composing
        : TextRange.empty;
    return workSlashSpan(text, Theme.of(context).colorScheme, style: style, engineId: engineId, composing: composing) ??
        super.buildTextSpan(context: context, style: style, withComposing: withComposing);
  }
}
