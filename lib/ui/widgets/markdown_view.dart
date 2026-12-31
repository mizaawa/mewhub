import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_math_fork/ast.dart' as ast;
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';

import '../theme.dart';
import 'code_block.dart';
import 'image_viewer.dart';

/// Markdown with code highlighting, LaTeX and tables.
class MarkdownView extends StatefulWidget {
  const MarkdownView({
    super.key,
    required this.data,
    this.latex = true,
    this.codeWrap = false,
    this.forExport = false,
    this.lineNumbers = false,
    this.selectable = false,
    this.fontScale = 1.0,
    this.fontFamily,
  });

  final String data;
  final bool latex;
  final bool codeWrap;
  final bool forExport;
  final bool lineNumbers;
  final bool selectable;
  final double fontScale;
  final String? fontFamily;

  static final String _bs = String.fromCharCode(92);
  static final RegExp _displayParen = RegExp('${RegExp.escape('$_bs[')}([\\s\\S]+?)${RegExp.escape('$_bs]')}');
  static final RegExp _inlineParen = RegExp('${RegExp.escape('$_bs(')}([\\s\\S]+?)${RegExp.escape('$_bs)')}');

  /// Normalises backslash-bracket math delimiters to dollar signs.
  static String normalizeMath(String s) {
    if (!s.contains(r'\[') && !s.contains(r'\(')) return s;
    var out = s;
    if (out.contains(r'\[')) {
      out = out.replaceAllMapped(_displayParen, (m) => '\n\$\$${m.group(1)}\$\$\n');
    }
    if (out.contains(r'\(')) {
      out = out.replaceAllMapped(_inlineParen, (m) => '\$${m.group(1)}\$');
    }
    return out;
  }

  @override
  State<MarkdownView> createState() => _MarkdownViewState();
}

class _MarkdownViewState extends State<MarkdownView> {
  static final md.ExtensionSet _extWithLatex = md.ExtensionSet(
    [...md.ExtensionSet.gitHubFlavored.blockSyntaxes, BlockMathSyntax()],
    [...md.ExtensionSet.gitHubFlavored.inlineSyntaxes, InlineMathSyntax()],
  );
  static final md.ExtensionSet _extPlain = md.ExtensionSet(
    md.ExtensionSet.gitHubFlavored.blockSyntaxes,
    md.ExtensionSet.gitHubFlavored.inlineSyntaxes,
  );
  static final Map<(Brightness, int, int, int, int, int, double, String?), MarkdownStyleSheet> _sheetCache = {};

  String? _cachedData;
  bool? _cachedLatex;
  bool? _cachedCodeWrap;
  bool? _cachedForExport;
  bool? _cachedLineNumbers;
  bool? _cachedSelectable;
  double? _cachedFontScale;
  String? _cachedFontFamily;
  Brightness? _cachedBrightness;
  Color? _cachedPrimary;

  String? _cachedText;
  bool _cachedHasMath = false;
  md.ExtensionSet? _cachedExt;
  MarkdownStyleSheet? _cachedSheet;
  Widget? _cachedBody;

  MarkdownStyleSheet _sheet(ThemeData theme) {
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final key = (
      theme.brightness,
      scheme.primary.toARGB32(),
      scheme.onSurface.toARGB32(),
      scheme.surfaceContainerHigh.toARGB32(),
      scheme.outlineVariant.toARGB32(),
      mew.inlineCode.toARGB32(),
      widget.fontScale,
      widget.fontFamily,
    );
    final existing = _sheetCache[key];
    if (existing != null) return existing;

    final dark = theme.brightness == Brightness.dark;
    final fontScale = widget.fontScale;
    final body = theme.textTheme.bodyLarge!.copyWith(
      fontSize: 15.5 * fontScale,
      height: 1.62,
      fontFamily: widget.fontFamily,
    );
    final created = MarkdownStyleSheet.fromTheme(theme).copyWith(
      p: body,
      listBullet: body,
      h1: theme.textTheme.titleLarge?.copyWith(fontSize: 22 * fontScale, fontWeight: FontWeight.w700),
      h2: theme.textTheme.titleLarge?.copyWith(fontSize: 19 * fontScale, fontWeight: FontWeight.w700),
      h3: theme.textTheme.titleMedium?.copyWith(fontSize: 17 * fontScale, fontWeight: FontWeight.w700),
      h4: theme.textTheme.titleMedium?.copyWith(fontSize: 15.5 * fontScale),
      code: body.copyWith(
        fontFamily: 'monospace',
        fontFamilyFallback: const ['Menlo', 'Courier'],
        fontSize: 13.5 * fontScale,
        backgroundColor: scheme.primary.withValues(alpha: dark ? 0.18 : 0.10),
        color: mew.inlineCode,
      ),
      // The custom CodeBlock owns its surface and clipping. The markdown
      // package still decorates `pre`, which otherwise leaves a square halo.
      codeblockPadding: EdgeInsets.zero,
      codeblockDecoration: const BoxDecoration(),
      blockquoteDecoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.06),
        border: Border(left: BorderSide(color: scheme.primary.withValues(alpha: 0.6), width: 3)),
        borderRadius: const BorderRadius.horizontal(right: Radius.circular(10)),
      ),
      blockquotePadding: const EdgeInsets.fromLTRB(14, 8, 12, 8),
      tableBorder: TableBorder.all(color: scheme.outlineVariant, borderRadius: BorderRadius.circular(10)),
      tableHead: body.copyWith(fontWeight: FontWeight.w700),
      tableBody: body,
      tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      tableHeadCellsDecoration: BoxDecoration(color: scheme.surfaceContainerHigh),
      tableColumnWidth: const IntrinsicColumnWidth(),
      tableScrollbarThumbVisibility: false,
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
      a: body.copyWith(
        color: scheme.primary,
        decoration: TextDecoration.underline,
        decorationColor: scheme.primary.withValues(alpha: 0.4),
      ),
      blockSpacing: 10,
    );
    if (_sheetCache.length >= 16) {
      _sheetCache.clear();
    }
    _sheetCache[key] = created;
    return created;
  }

  static void _handleTapLink(String text, String? href, String title) {
    final u = href == null ? null : Uri.tryParse(href);
    if (u != null && (u.scheme == 'http' || u.scheme == 'https' || u.scheme == 'mailto')) {
      launchUrl(u, mode: LaunchMode.externalApplication);
    }
  }

  static Widget _buildImage(Uri uri, String? title, String? alt) => NetworkImageTile(url: uri.toString());

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final brightness = theme.brightness;
    final primary = theme.colorScheme.primary;

    final dataChanged = _cachedData != widget.data || _cachedLatex != widget.latex;
    final styleChanged =
        _cachedBrightness != brightness ||
        _cachedPrimary != primary ||
        _cachedFontScale != widget.fontScale ||
        _cachedFontFamily != widget.fontFamily;
    final optionsChanged =
        _cachedCodeWrap != widget.codeWrap ||
        _cachedForExport != widget.forExport ||
        _cachedLineNumbers != widget.lineNumbers ||
        _cachedSelectable != widget.selectable;

    if (_cachedBody != null && !dataChanged && !styleChanged && !optionsChanged) {
      return _cachedBody!;
    }

    if (dataChanged || _cachedText == null || _cachedExt == null) {
      _cachedData = widget.data;
      _cachedLatex = widget.latex;
      final normalized = widget.latex ? MarkdownView.normalizeMath(widget.data) : widget.data;
      _cachedText = normalized;
      // Avoid running LaTeX block/inline regex parsers on prose that contains no `$`.
      _cachedHasMath = widget.latex && normalized.contains(r'$');
      _cachedExt = _cachedHasMath ? _extWithLatex : _extPlain;
    }

    if (styleChanged || _cachedSheet == null) {
      _cachedBrightness = brightness;
      _cachedPrimary = primary;
      _cachedFontScale = widget.fontScale;
      _cachedFontFamily = widget.fontFamily;
      _cachedSheet = _sheet(theme);
    }

    _cachedCodeWrap = widget.codeWrap;
    _cachedForExport = widget.forExport;
    _cachedLineNumbers = widget.lineNumbers;
    _cachedSelectable = widget.selectable;

    final sheet = _cachedSheet!;
    final Widget body = MarkdownBody(
      data: _cachedText!,
      selectable: widget.selectable,
      softLineBreak: true,
      styleSheet: sheet,
      extensionSet: _cachedExt!,
      builders: {
        'pre': _CodeBuilder(wrap: widget.codeWrap, lineNumbers: widget.lineNumbers, forExport: widget.forExport),
        if (_cachedHasMath) 'math': _MathBuilder(sheet.p!),
      },
      onTapLink: _handleTapLink,
      imageBuilder: _buildImage,
    );
    _cachedBody = widget.forExport ? body : RepaintBoundary(child: body);
    return _cachedBody!;
  }
}

class _CodeBuilder extends MarkdownElementBuilder {
  _CodeBuilder({required this.wrap, required this.lineNumbers, required this.forExport});
  final bool forExport;
  final bool wrap;
  final bool lineNumbers;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final codeEl = element.children?.whereType<md.Element>().where((e) => e.tag == 'code').firstOrNull;
    final cls = codeEl?.attributes['class'] ?? '';
    final lang = cls.startsWith('language-') ? cls.substring(9) : null;
    var code = (codeEl ?? element).textContent;
    if (code.endsWith('\n')) code = code.substring(0, code.length - 1);
    if (forExport) {
      return Container(
        padding: const EdgeInsets.all(12),
        color: MewThemeColors.of(context).codeSurface,
        child: Text(code, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
      );
    }
    return CodeBlock(code: code, language: lang, wrap: wrap, lineNumbers: lineNumbers);
  }
}

class _MathBuilder extends MarkdownElementBuilder {
  _MathBuilder(this.style);
  final TextStyle style;

  @override
  bool isBlockElement() => false;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final tex = element.textContent;
    final display = element.attributes['display'] == 'true';
    final math = Math.tex(
      tex,
      mathStyle: display ? MathStyle.display : MathStyle.text,
      textStyle: (parentStyle ?? style).copyWith(fontSize: (style.fontSize ?? 15) * (display ? 1.08 : 1.0)),
      onErrorFallback: (e) => Text(display ? '\$\$$tex\$\$' : '\$$tex\$', style: style),
    );
    Widget result = math;
    // Math paints glyphs rather than selectable text. Give the same bounds a
    // linear reading of its parsed tree, without changing layout or the TeX.
    if (math.ast != null && SelectionContainer.maybeOf(context) != null) {
      final plain = _linearMath(math.ast!.greenRoot);
      if (plain.isNotEmpty) {
        result = Stack(
          children: [
            SelectionContainer.disabled(child: math),
            Positioned.fill(
              child: ExcludeSemantics(
                child: FittedBox(
                  fit: BoxFit.fill,
                  child: Text(plain, style: const TextStyle(inherit: false, color: Colors.transparent)),
                ),
              ),
            ),
          ],
        );
      }
    }
    if (!display) return result;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: result),
    );
  }
}

final RegExp _asciiDigitsOnly = RegExp(r'^[0-9]+$');

String _linearMath(ast.GreenNode? node) {
  String grouped(ast.GreenNode? n) {
    final value = _linearMath(n);
    return value.runes.length > 1 ? '($value)' : value;
  }

  String scripts(ast.GreenNode? sub, ast.GreenNode? sup) {
    String digits(ast.GreenNode? n, String alphabet, String prefix) {
      if (n == null) return '';
      final value = _linearMath(n);
      if (!_asciiDigitsOnly.hasMatch(value)) return '$prefix${grouped(n)}';
      return value.codeUnits.map((d) => alphabet[d - 48]).join();
    }

    return digits(sub, '₀₁₂₃₄₅₆₇₈₉', '_') + digits(sup, '⁰¹²³⁴⁵⁶⁷⁸⁹', '^');
  }

  return switch (node) {
    null => '',
    ast.SymbolNode() => node.symbol,
    ast.SpaceNode() => ' ',
    ast.FracNode() => '${grouped(node.numerator)}/${grouped(node.denominator)}',
    ast.SqrtNode() => '${_linearMath(node.index)}√${grouped(node.base)}',
    ast.MultiscriptsNode() =>
      '${scripts(node.presub, node.presup)}${_linearMath(node.base)}${scripts(node.sub, node.sup)}',
    ast.NaryOperatorNode() =>
      '${node.operator}${scripts(node.lowerLimit, node.upperLimit)}${_linearMath(node.naryand)}',
    ast.LeftRightNode() => '${node.leftDelim ?? ''}${node.body.map(_linearMath).join()}${node.rightDelim ?? ''}',
    _ => node.children.map(_linearMath).join(),
  };
}

/// `$$ ... $$` on its own line(s).
class BlockMathSyntax extends md.BlockSyntax {
  @override
  RegExp get pattern => RegExp(r'^\s*\$\$');

  @override
  md.Node? parse(md.BlockParser parser) {
    final first = parser.current.content.trim();
    final buf = StringBuffer();
    final rest = first.substring(2);
    if (rest.endsWith(r'$$') && rest.length >= 2) {
      parser.advance();
      buf.write(rest.substring(0, rest.length - 2));
    } else {
      buf.writeln(rest);
      parser.advance();
      while (!parser.isDone) {
        final line = parser.current.content;
        final idx = line.indexOf(r'$$');
        if (idx >= 0) {
          buf.write(line.substring(0, idx));
          parser.advance();
          break;
        }
        buf.writeln(line);
        parser.advance();
      }
    }
    final el = md.Element('math', [md.Text(buf.toString().trim())]);
    el.attributes['display'] = 'true';
    return md.Element('p', [el]);
  }
}

/// Inline `$...$` (no leading/trailing space) and `$$...$$`.
class InlineMathSyntax extends md.InlineSyntax {
  InlineMathSyntax()
    : super(r'\$\$([^\$]+?)\$\$|\$(?!\s)((?:[^\$\n]|\\\$)+?)(?<![\s\\])\$(?!\d)', startCharacter: 0x24);

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final display = match.group(1) != null;
    final el = md.Element('math', [md.Text((match.group(1) ?? match.group(2) ?? '').trim())]);
    if (display) el.attributes['display'] = 'true';
    parser.addNode(el);
    return true;
  }
}
