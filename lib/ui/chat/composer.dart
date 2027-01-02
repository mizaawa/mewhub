import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ai/message.dart';
import '../../ai/provider_config.dart';
import '../../core/attachments.dart';
import '../../core/i18n.dart';
import '../../data/settings.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/image_viewer.dart';
import '../widgets/motion.dart';
import 'image_editor.dart';
import 'prompt_templates_sheet.dart';

/// Chat input area. Holds draft text + attachments and reports a send.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.settings,
    required this.generating,
    required this.onSend,
    required this.onStop,
    required this.modelLabel,
    this.providerLabel = '',
    required this.onPickModel,
    required this.searchEnabled,
    required this.onToggleSearch,
    required this.reasoning,
    required this.onReasoning,
    this.availableReasoningLevels,
    required this.supportsReasoning,
    required this.supportsVision,
    required this.onCompress,
    this.controller,
    this.mcpLabel,
    this.mcpDot,
    this.mcpActive = false,
    this.onOpenMcp,
    this.extensionsLabel,
    this.extensionsActive = 0,
    this.onOpenExtensions,
  });

  final AppSettings settings;
  final bool generating;
  final Future<void> Function(List<Part> parts) onSend;
  final VoidCallback onStop;
  final String modelLabel;
  final String providerLabel;
  final VoidCallback onPickModel;
  final bool searchEnabled;
  final VoidCallback onToggleSearch;
  final ReasoningLevel reasoning;
  final ValueChanged<ReasoningLevel> onReasoning;

  /// Reasoning levels selectable for the active model. Defaults to [ReasoningLevel.selectable].
  final List<ReasoningLevel>? availableReasoningLevels;
  final bool supportsReasoning;
  final bool supportsVision;
  final VoidCallback onCompress;
  final TextEditingController? controller;

  /// Summary for the MCP entry ("2 on · 67 tools"). Null hides the entry.
  final String? mcpLabel;
  final Color? mcpDot;
  final bool mcpActive;
  final VoidCallback? onOpenMcp;

  /// Summary for the extensions entry. Null hides the entry.
  final String? extensionsLabel;
  final int extensionsActive;
  final VoidCallback? onOpenExtensions;

  @override
  State<Composer> createState() => ComposerState();
}

class ComposerState extends State<Composer> {
  late final TextEditingController _text = widget.controller ?? TextEditingController();
  late final FocusNode _focus = FocusNode(onKeyEvent: _handleKeyEvent);
  final List<Part> _attachments = [];
  bool _busy = false;
  bool _toolsOpen = false;

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (!MewDesktop.isDesktop && !widget.settings.display.sendOnEnter) {
      return KeyEventResult.ignored;
    }
    return handleDesktopComposerKeyEvent(_text, event, () {
      if (!widget.generating && _canSend) unawaited(_send());
    });
  }

  @override
  void initState() {
    super.initState();
    _text.addListener(_onChanged);
    _focus.addListener(_onChanged);
    _attachments.addAll(Attachments.takeRecoveredChatPhotos());
    if (_attachments.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) toast(context, t('已恢复中断前尚未发送的照片', 'Recovered photos from your interrupted chat'));
      });
    }
  }

  void _onChanged() => setState(() {});

  /// Dismisses composer input focus without disturbing draft content.
  void unfocus() {
    _focus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  /// Prefills the composer (used by edit / quick messages / suggestions / prompts).
  /// Never requests IME focus programmatically; the keyboard opens only when
  /// the user explicitly taps the text field.
  void setText(String s, {bool focus = false}) {
    _text.text = s;
    _text.selection = TextSelection.collapsed(offset: s.length);
  }

  void addAttachments(List<Part> parts) => setState(() => _attachments.addAll(parts));

  @override
  void dispose() {
    _text.removeListener(_onChanged);
    if (widget.controller == null) _text.dispose();
    _focus.removeListener(_onChanged);
    _focus.dispose();
    super.dispose();
  }

  bool get _canSend => !_busy && (_text.text.trim().isNotEmpty || _attachments.isNotEmpty);

  bool get _showSlashPrompts => !_toolsOpen && _text.text.startsWith('/') && !_text.text.contains('\n');

  Future<void> _send() async {
    if (widget.generating) {
      widget.onStop();
      return;
    }
    if (!_canSend) return;
    final text = _text.text.trim();
    final parts = <Part>[..._attachments];
    final d = widget.settings.display;
    if (text.isNotEmpty) {
      if (d.pasteLongTextAsFile && text.length > d.longTextThreshold) {
        parts.add(await Attachments.textAsFile(text));
      } else {
        parts.add(TextPart(text));
      }
    }
    _text.clear();
    setState(() {
      _attachments.clear();
      _toolsOpen = false;
    });
    if (d.haptics) unawaited(HapticFeedback.lightImpact());
    await widget.onSend(parts);
  }

  Future<void> _pick(Future<List<Part>> Function() picker) async {
    if (_busy) return;
    unfocus();
    setState(() => _busy = true);
    try {
      final parts = await picker();
      if (mounted && parts.isNotEmpty) setState(() => _attachments.addAll(parts));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _takePhotoAndEdit() => _editPickedPhotos(() async {
    final photo = await Attachments.takePhoto();
    return photo == null ? const [] : [photo];
  });

  Future<void> _pickPhotosAndEdit() => _editPickedPhotos(Attachments.pickImages);

  Future<void> _editPickedPhotos(Future<List<ImagePart>> Function() picker) async {
    if (_busy) return;
    unfocus();
    setState(() {
      _busy = true;
      _toolsOpen = false;
    });
    var photos = <ImagePart>[];
    final kept = <String>{};
    try {
      photos = await picker();
      if (photos.isEmpty || !mounted) return;
      if (photos.length == 1) {
        final edited = await Navigator.of(context).push<String>(
          MaterialPageRoute(
            // A dialog route: no edge back-swipe while a corner is dragged.
            fullscreenDialog: true,
            builder: (_) => ImageEditorPage(key: const ValueKey('composer-photo-editor-0'), imageUrl: photos.first.url),
          ),
        );
        if (edited != null) {
          if (mounted) {
            setState(() => _attachments.add(ImagePart(edited)));
            kept.add(edited);
          } else {
            await Attachments.deleteStored(edited);
          }
        }
      } else {
        final editedList = await Navigator.of(context).push<List<String>>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => ImageBatchEditorPage(
              key: const ValueKey('composer-batch-photo-editor'),
              imageUrls: [for (final photo in photos) photo.url],
            ),
          ),
        );
        if (editedList != null && editedList.isNotEmpty) {
          if (mounted) {
            setState(() {
              for (final url in editedList) {
                _attachments.add(ImagePart(url));
              }
            });
            kept.addAll(editedList);
          } else {
            for (final url in editedList) {
              await Attachments.deleteStored(url);
            }
          }
        }
      }
    } catch (e) {
      if (mounted) {
        final message = e is PlatformException && e.code == 'camera_access_denied'
            ? t(
                '相机权限被拒绝。请在系统设置的 MewHub 权限中允许相机，然后重试。',
                'Camera access was denied. Allow Camera in MewHub’s system settings, then try again.',
              )
            : '$e';
        toast(context, message, error: true);
      }
    } finally {
      try {
        final toDelete = <String>{
          for (final photo in photos)
            if (!mounted || !kept.contains(photo.url)) photo.url,
          if (!mounted) ...kept,
        };
        for (final path in toDelete) {
          await Attachments.deleteStored(path);
        }
      } catch (e) {
        debugPrint('Unable to remove temporary photo: $e');
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _reeditAttachedImages(int tappedAttachmentIndex) async {
    if (_busy || !mounted) return;
    final imageIndices = <int>[
      for (var i = 0; i < _attachments.length; i++)
        if (_attachments[i] is ImagePart) i,
    ];
    final initialImagePos = imageIndices.indexOf(tappedAttachmentIndex);
    if (initialImagePos < 0) return;

    final originalUrls = [for (final idx in imageIndices) (_attachments[idx] as ImagePart).url];
    unfocus();
    setState(() => _busy = true);
    List<String>? updated;
    try {
      if (originalUrls.length == 1) {
        final edited = await Navigator.of(context).push<String>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) =>
                ImageEditorPage(key: const ValueKey('composer-photo-editor-0'), imageUrl: originalUrls.first),
          ),
        );
        if (edited != null) updated = [edited];
      } else {
        updated = await Navigator.of(context).push<List<String>>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => ImageBatchEditorPage(
              key: const ValueKey('composer-batch-photo-editor'),
              imageUrls: originalUrls,
              initialIndex: initialImagePos,
            ),
          ),
        );
      }
      if (updated == null) return;
      if (!mounted) {
        for (final url in updated) {
          if (!originalUrls.contains(url)) await Attachments.deleteStored(url);
        }
        return;
      }
      final updatedList = updated;
      final keptSet = updatedList.toSet();
      setState(() {
        var nextImg = 0;
        final rebuilt = <Part>[];
        for (final part in _attachments) {
          if (part is ImagePart) {
            if (nextImg < updatedList.length) {
              rebuilt.add(ImagePart(updatedList[nextImg++]));
            }
          } else {
            rebuilt.add(part);
          }
        }
        while (nextImg < updatedList.length) {
          rebuilt.add(ImagePart(updatedList[nextImg++]));
        }
        _attachments
          ..clear()
          ..addAll(rebuilt);
      });
      for (final oldUrl in originalUrls) {
        if (!keptSet.contains(oldUrl)) {
          await Attachments.deleteStored(oldUrl);
        }
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openFullEditor() async {
    unfocus();
    final send = await Navigator.of(context).push<bool>(
      PageRouteBuilder(
        opaque: false,
        barrierColor: Colors.black26,
        transitionDuration: const Duration(milliseconds: 380),
        reverseTransitionDuration: const Duration(milliseconds: 260),
        pageBuilder: (context, a, b) => FullScreenEditor(
          controller: _text,
          fontScale: widget.settings.display.fontScale,
          canSend: !widget.generating,
        ),
        transitionsBuilder: (context, a, b, child) {
          final c = a.drive(CurveTween(curve: MewMotion.decelerate));
          return FadeTransition(
            opacity: c,
            child: SlideTransition(
              position: c.drive(Tween(begin: const Offset(0, 0.06), end: Offset.zero)),
              child: child,
            ),
          );
        },
      ),
    );
    if (!mounted) return;
    unfocus();
    if (send == true) {
      await _send();
    }
  }

  Future<void> _openPromptTemplates() async {
    unfocus();
    if (_toolsOpen) setState(() => _toolsOpen = false);
    final selected = await showPromptTemplatesSheet(context);
    if (!mounted) return;
    unfocus();
    if (selected != null && selected.isNotEmpty) {
      setText(selected);
    }
  }

  void _applySlashTemplate(PromptTemplate template) {
    HapticFeedback.selectionClick();
    setText(template.content);
  }

  void _reasoningSheet() {
    unfocus();
    final levels = widget.availableReasoningLevels;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => ReasoningSheet(
        initial: widget.reasoning,
        onChanged: widget.onReasoning,
        levels: (levels == null || levels.isEmpty) ? ReasoningLevel.selectable : levels,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final s = widget.settings;
    final bottom = MediaQuery.paddingOf(context).bottom;
    final focused = _focus.hasFocus;
    final slashQuery = _showSlashPrompts ? _text.text.substring(1) : '';
    final reduceMotion = MewMotion.reduceMotion(context);
    Widget maybeAnimateSize({
      required Duration duration,
      AlignmentGeometry alignment = Alignment.center,
      required Widget child,
    }) => reduceMotion
        ? child
        : AnimatedSize(duration: duration, curve: MewMotion.decelerate, alignment: alignment, child: child);

    // The chat list runs behind the composer (as in RikkaHub): it fades out
    // over the input card and is solid only under its lower half and the
    // gesture bar, instead of a solid band that used to eat a third of the
    // screen.
    return RepaintBoundary(
      child: CustomPaint(
        painter: _ComposerScrim(color: scheme.surface, solidHeight: bottom + 8 + 46),
        child: Padding(
          padding: EdgeInsets.fromLTRB(10, 6, 10, 8 + bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              maybeAnimateSize(
                duration: MewMotion.fast,
                child: _showSlashPrompts
                    ? SlashPromptBar(
                        templates: s.allPromptTemplates,
                        query: slashQuery,
                        onSelect: _applySlashTemplate,
                        onManage: _openPromptTemplates,
                      )
                    : const SizedBox(width: double.infinity),
              ),
              maybeAnimateSize(
                duration: MewMotion.standard,
                child: _toolsOpen ? _toolsPanel(context) : const SizedBox(width: double.infinity),
              ),
              AnimatedContainer(
                key: const ValueKey('composer-input'),
                duration: MewMotion.duration(context, MewMotion.fast),
                curve: MewMotion.decelerate,
                decoration: BoxDecoration(
                  color: mew.elevatedSurface,
                  borderRadius: MewRadius.rLg,
                  border: Border.all(
                    color: focused ? scheme.primary.withValues(alpha: 0.48) : mew.cardBorder.withValues(alpha: 0.92),
                    width: focused ? 1.15 : 0.9,
                  ),
                  boxShadow: focused ? MewShadows.floating(context) : MewShadows.soft(context),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    maybeAnimateSize(
                      duration: MewMotion.standard,
                      alignment: Alignment.topCenter,
                      child: _attachments.isEmpty ? const SizedBox(width: double.infinity) : _attachmentTray(context),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 3, 12, 0),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _text,
                              focusNode: _focus,
                              autofocus: false,
                              minLines: 1,
                              maxLines: 7,
                              textInputAction: (s.display.sendOnEnter && !MewDesktop.isDesktop)
                                  ? TextInputAction.send
                                  : TextInputAction.newline,
                              onSubmitted: (s.display.sendOnEnter && !MewDesktop.isDesktop) ? (_) => _send() : null,
                              style: TextStyle(fontSize: 15.5 * s.display.fontScale, height: 1.45),
                              decoration: InputDecoration(
                                hintText: t('和 MewBot 说点什么…', 'Message MewBot…'),
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                contentPadding: const EdgeInsets.symmetric(vertical: 12),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: _ExpandButton(onTap: _openFullEditor),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(7, 0, 7, 7),
                      child: LayoutBuilder(
                        builder: (context, rowBox) {
                          final compact = rowBox.maxWidth < (widget.supportsReasoning ? 360 : 330);
                          final iconGap = compact ? 0.0 : 2.0;
                          return Row(
                            children: [
                              _RoundIcon(
                                icon: Icons.add_rounded,
                                compact: compact,
                                onTap: () {
                                  unfocus();
                                  setState(() => _toolsOpen = !_toolsOpen);
                                },
                                rotate: _toolsOpen,
                                tooltip: _toolsOpen ? t('收起工具', 'Close tools') : t('展开工具', 'Open tools'),
                              ),
                              if (iconGap > 0) SizedBox(width: iconGap),
                              _RoundIcon(
                                icon: Icons.travel_explore_rounded,
                                compact: compact,
                                active: widget.searchEnabled,
                                onTap: () {
                                  unfocus();
                                  widget.onToggleSearch();
                                },
                                tooltip: t('联网搜索', 'Web search'),
                              ),
                              if (iconGap > 0) SizedBox(width: iconGap),
                              _RoundIcon(
                                key: const ValueKey('composer-prompts-btn'),
                                icon: Icons.bolt_rounded,
                                compact: compact,
                                active: _showSlashPrompts,
                                onTap: _openPromptTemplates,
                                tooltip: MewL10n.quickPromptsTitle,
                              ),
                              SizedBox(width: compact ? 3 : 4),
                              // Model and reasoning live in the input's own action
                              // row now, so they no longer cost a separate line.
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: _ModelChip(
                                        model: widget.modelLabel,
                                        provider: widget.providerLabel,
                                        compact: compact,
                                        onTap: () {
                                          unfocus();
                                          widget.onPickModel();
                                        },
                                      ),
                                    ),
                                    if (widget.supportsReasoning) ...[
                                      SizedBox(width: compact ? 4 : 6),
                                      _ReasoningChip(level: widget.reasoning, compact: compact, onTap: _reasoningSheet),
                                    ],
                                  ],
                                ),
                              ),
                              SizedBox(width: compact ? 4 : 6),
                              _SendButton(
                                generating: widget.generating,
                                enabled: widget.generating || _canSend,
                                busy: _busy,
                                compact: compact,
                                onTap: _send,
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Pending attachments, shown inside the input card above the text.
  Widget _attachmentTray(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final totalImages = _attachments.whereType<ImagePart>().length;
    var imageOrdinal = 0;
    final imageOrdinals = <int, int>{
      for (var i = 0; i < _attachments.length; i++)
        if (_attachments[i] is ImagePart) i: ++imageOrdinal,
    };

    return SizedBox(
      height: 84,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
        itemCount: _attachments.length,
        separatorBuilder: (context, i) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final a = _attachments[i];
          final Widget content;
          if (a is ImagePart) {
            final order = imageOrdinals[i] ?? 1;
            content = Tooltip(
              message: t('点击编辑图片', 'Tap to edit photo'),
              child: Pressable(
                key: ValueKey('composer-attachment-image-$i'),
                onTap: () => _reeditAttachedImages(i),
                scale: 0.95,
                child: Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    borderRadius: MewRadius.rSm,
                    border: Border.all(color: mew.cardBorder.withValues(alpha: 0.92), width: 0.9),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(MewRadius.sm - 0.8),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image(image: imageProviderFor(a.url), width: 64, height: 64, fit: BoxFit.cover),
                        if (totalImages > 1)
                          Positioned(
                            left: 4,
                            bottom: 4,
                            child: Container(
                              constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.62),
                                borderRadius: MewRadius.rPill,
                              ),
                              child: Text(
                                '$order',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 9.5,
                                  height: 1.0,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          } else {
            final name = a is DocumentPart ? a.fileName : 'file';
            content = Container(
              width: 128,
              height: 64,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: MewRadius.rSm,
                border: Border.all(color: mew.subtleBorder, width: 0.8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.description_outlined, size: 18, color: scheme.primary),
                  const Spacer(),
                  Text(
                    name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(height: 1.2),
                  ),
                ],
              ),
            );
          }
          return EntranceFx(
            index: i,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                content,
                Positioned(
                  right: -4,
                  top: -4,
                  child: Tooltip(
                    message: t('移除附件', 'Remove attachment'),
                    child: Pressable(
                      onTap: () => setState(() => _attachments.removeAt(i)),
                      child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          color: scheme.inverseSurface,
                          shape: BoxShape.circle,
                          border: Border.all(color: scheme.surfaceContainerLowest, width: 1.5),
                        ),
                        child: Icon(Icons.close_rounded, size: 12, color: scheme.onInverseSurface),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// Collapses the panel, then opens one of the chat drawers.
  void _openDrawer(VoidCallback open) {
    unfocus();
    setState(() => _toolsOpen = false);
    open();
  }

  /// "+" panel: drawer entries and attachment actions. Plotting is invoked by the model.
  Widget _toolsPanel(BuildContext context) {
    final entries = <Widget>[
      if (widget.onOpenMcp != null)
        _EntryCard(
          key: const ValueKey('composer-mcp-entry'),
          icon: Icons.extension_rounded,
          title: 'MCP',
          subtitle: widget.mcpLabel ?? '',
          active: widget.mcpActive,
          dot: widget.mcpDot,
          onTap: () => _openDrawer(widget.onOpenMcp!),
        ),
      if (widget.onOpenExtensions != null)
        _EntryCard(
          key: const ValueKey('composer-extensions-entry'),
          icon: Icons.auto_awesome_mosaic_outlined,
          title: t('扩展', 'Extensions'),
          subtitle: widget.extensionsLabel ?? '',
          active: widget.extensionsActive > 0,
          count: widget.extensionsActive,
          onTap: () => _openDrawer(widget.onOpenExtensions!),
        ),
    ];
    final actions = <Widget>[
      _ActionPill(
        key: const ValueKey('composer-action-photos'),
        icon: Icons.photo_library_outlined,
        label: t('相册', 'Photos'),
        enabled: widget.supportsVision,
        onTap: _pickPhotosAndEdit,
      ),
      if (!MewDesktop.isDesktop)
        _ActionPill(
          key: const ValueKey('composer-action-camera'),
          icon: Icons.photo_camera_outlined,
          label: t('拍照', 'Camera'),
          enabled: widget.supportsVision,
          onTap: _takePhotoAndEdit,
        ),
      _ActionPill(
        key: const ValueKey('composer-action-files'),
        icon: Icons.attach_file_rounded,
        label: t('文件', 'Files'),
        onTap: () => _pick(Attachments.pickFiles),
      ),
      _ActionPill(
        key: const ValueKey('composer-action-compress'),
        icon: Icons.compress_rounded,
        label: t('压缩', 'Compress'),
        onTap: () {
          unfocus();
          widget.onCompress();
        },
      ),
    ];
    List<Widget> spaced(List<Widget> items, double gap, int offset) => [
      for (var i = 0; i < items.length; i++) ...[
        if (i > 0) SizedBox(width: gap),
        Expanded(
          child: EntranceFx(index: offset + i, dy: 8, child: items[i]),
        ),
      ],
    ];
    final mew = MewThemeColors.of(context);
    return Container(
      key: const ValueKey('composer-tools-panel'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: mew.elevatedSurface,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.9), width: 0.9),
        boxShadow: MewShadows.soft(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (entries.isNotEmpty) ...[Row(children: spaced(entries, 8, 0)), const SizedBox(height: 8)],
          Row(children: spaced(actions, 6, entries.length)),
        ],
      ),
    );
  }
}

/// Fades the conversation out behind the composer: clear at the top, then
/// solid for the bottom [solidHeight], so nothing shows through around the
/// lower half of the input card or under the gesture bar.
class _ComposerScrim extends CustomPainter {
  const _ComposerScrim({required this.color, required this.solidHeight});
  final Color color;
  final double solidHeight;

  static const _fade = 64.0;

  @override
  void paint(Canvas canvas, Size size) {
    final solidTop = (size.height - solidHeight).clamp(0.0, size.height);
    final fadeTop = math.max(0.0, solidTop - _fade);
    canvas.drawRect(
      Rect.fromLTRB(0, fadeTop, size.width, size.height),
      Paint()
        // Clamped: everything below solidTop takes the solid end colour.
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0), color.withValues(alpha: 0.9), color],
          stops: const [0, 0.6, 1],
        ).createShader(Rect.fromLTRB(0, fadeTop, size.width, math.max(solidTop, fadeTop + 1))),
    );
  }

  @override
  bool shouldRepaint(_ComposerScrim oldDelegate) =>
      oldDelegate.color != color || oldDelegate.solidHeight != solidHeight;
}

class _RoundIcon extends StatelessWidget {
  const _RoundIcon({
    super.key,
    required this.icon,
    required this.onTap,
    this.active = false,
    this.tooltip,
    this.rotate = false,
    this.compact = false,
  });
  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final String? tooltip;
  final bool rotate;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final boxSize = compact ? 31.0 : 36.0;
    final child = Pressable(
      onTap: onTap,
      scale: 0.88,
      child: AnimatedContainer(
        duration: MewMotion.duration(context, MewMotion.fast),
        curve: MewMotion.decelerate,
        width: boxSize,
        height: boxSize,
        decoration: BoxDecoration(
          color: active ? scheme.primary.withValues(alpha: 0.15) : Colors.transparent,
          shape: BoxShape.circle,
        ),
        child: AnimatedRotation(
          turns: rotate ? 0.125 : 0,
          duration: MewMotion.duration(context, MewMotion.standard),
          curve: MewMotion.decelerate,
          child: AnimatedSwitcher(
            duration: MewMotion.duration(context, MewMotion.fast),
            transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
            child: Icon(
              icon,
              key: ValueKey(icon),
              size: compact ? 19.5 : 21,
              color: active ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
    return tooltip == null ? child : Tooltip(message: tooltip!, child: child);
  }
}

/// Current model, a compact pill in the input's action row. The provider is
/// added when there is room; very long ids scale down a little before they
/// are ellipsized (the app bar still shows the full name).
class _ModelChip extends StatelessWidget {
  const _ModelChip({required this.model, required this.provider, required this.onTap, this.compact = false});
  final String model;
  final String provider;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final tt = Theme.of(context).textTheme;
    return Semantics(
      button: true,
      label: t('切换模型', 'Switch model'),
      child: Pressable(
        onTap: onTap,
        scale: 0.95,
        child: Container(
          key: const ValueKey('composer-model-chip'),
          height: compact ? 32 : 34,
          padding: compact ? const EdgeInsets.fromLTRB(9, 0, 5, 0) : const EdgeInsets.fromLTRB(5, 0, 7, 0),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh.withValues(alpha: 0.85),
            borderRadius: MewRadius.rPill,
            border: Border.all(color: mew.subtleBorder, width: 0.75),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!compact) ...[AvatarView(value: '', fallback: model, size: 22), const SizedBox(width: 6)],
              Flexible(
                child: AnimatedSwitcher(
                  duration: MewMotion.duration(context, MewMotion.fast),
                  child: LayoutBuilder(
                    key: ValueKey('$model|$provider'),
                    builder: (context, box) {
                      final style = tt.labelLarge?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface);
                      final providerStyle = tt.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
                      double width(String text, TextStyle? style) {
                        final painter = TextPainter(
                          text: TextSpan(text: text, style: style),
                          maxLines: 1,
                          textDirection: TextDirection.ltr,
                          textScaler: MediaQuery.textScalerOf(context),
                        )..layout();
                        final w = painter.width;
                        painter.dispose();
                        return w;
                      }

                      final modelWidth = width(model, style);
                      final shrink = compact || modelWidth > box.maxWidth;
                      final withProvider =
                          !compact &&
                          provider.isNotEmpty &&
                          modelWidth + width('  $provider', providerStyle) <= box.maxWidth;
                      return Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: model,
                              style: shrink ? style?.copyWith(fontSize: compact ? 12 : 12.5) : style,
                            ),
                            if (withProvider) TextSpan(text: '  $provider', style: providerStyle),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Icon(Icons.unfold_more_rounded, size: compact ? 14 : 15, color: scheme.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReasoningChip extends StatelessWidget {
  const _ReasoningChip({required this.level, required this.onTap, this.compact = false});
  final ReasoningLevel level;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mc = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isPersistent = level == ReasoningLevel.persistent;
    final accent = isPersistent ? Color.lerp(scheme.primary, mc.warning, 0.32)! : scheme.primary;
    final iconData = isPersistent ? Icons.all_inclusive_rounded : Icons.psychology_alt_rounded;

    final labelSwitcher = AnimatedSwitcher(
      duration: MewMotion.duration(context, MewMotion.fast),
      child: Text(
        reasoningLabel(level),
        key: ValueKey(level),
        maxLines: 1,
        style: theme.textTheme.labelMedium?.copyWith(
          color: isPersistent ? accent : scheme.onSecondaryContainer,
          fontWeight: isPersistent ? FontWeight.w700 : FontWeight.w600,
          fontSize: compact ? 11.5 : null,
        ),
      ),
    );
    return Tooltip(
      message: t('思考强度', 'Reasoning effort'),
      child: Pressable(
        onTap: onTap,
        scale: 0.95,
        child: AnimatedContainer(
          duration: MewMotion.duration(context, MewMotion.fast),
          curve: MewMotion.decelerate,
          height: compact ? 32 : 34,
          padding: compact ? const EdgeInsets.fromLTRB(6, 0, 8, 0) : const EdgeInsets.fromLTRB(8, 0, 11, 0),
          decoration: BoxDecoration(
            color: isPersistent ? accent.withValues(alpha: dark ? 0.22 : 0.12) : scheme.secondaryContainer,
            borderRadius: MewRadius.rPill,
            border: Border.all(
              color: isPersistent
                  ? accent.withValues(alpha: dark ? 0.56 : 0.45)
                  : scheme.primary.withValues(alpha: 0.2),
              width: isPersistent ? 0.95 : 0.75,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: MewMotion.duration(context, MewMotion.fast),
                transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
                child: Icon(iconData, key: ValueKey(iconData), size: compact ? 14.5 : 16, color: accent),
              ),
              SizedBox(width: compact ? 3 : 4),
              // The pill eases to the new label's width while the labels fade.
              if (MewMotion.reduceMotion(context))
                labelSwitcher
              else
                AnimatedSize(duration: MewMotion.fast, curve: MewMotion.decelerate, child: labelSwitcher),
            ],
          ),
        ),
      ),
    );
  }
}

String reasoningLabel(ReasoningLevel l) => switch (l) {
  ReasoningLevel.off => t('关闭', 'Off'),
  ReasoningLevel.auto => t('自动', 'Auto'),
  ReasoningLevel.low => t('轻度', 'Low'),
  ReasoningLevel.medium => t('中等', 'Medium'),
  ReasoningLevel.high => t('深度', 'High'),
  ReasoningLevel.xhigh => t('超深', 'XHigh'),
  ReasoningLevel.max => t('极限', 'Max'),
  ReasoningLevel.persistent => 'Persistent',
};

String _reasoningHint(ReasoningLevel l) => switch (l) {
  ReasoningLevel.off || ReasoningLevel.auto => t('交给模型自己决定想多久', 'Let the model decide how long to think'),
  ReasoningLevel.low => t('快速回答，少量思考', 'Quick answers, light thinking'),
  ReasoningLevel.medium => t('速度和质量的平衡', 'Balanced speed and quality'),
  ReasoningLevel.high => t('复杂问题，认真推理', 'Careful reasoning for hard problems'),
  ReasoningLevel.xhigh => t('长任务、难题，耗时更久', 'Long, hard tasks; takes longer'),
  ReasoningLevel.max => t('不计成本的最强推理', 'Strongest reasoning, no token limit'),
  ReasoningLevel.persistent => t('持久推理 — 超长时域自主深度思考（GPT 专属）', 'Persistent — Long-horizon autonomous reasoning (GPT)'),
};

/// Dynamic multi-stop slider for the reasoning level. Applies on every change
/// so the chip under the sheet updates live.
class ReasoningSheet extends StatefulWidget {
  const ReasoningSheet({
    super.key,
    required this.initial,
    required this.onChanged,
    this.levels = ReasoningLevel.selectable,
  });
  final ReasoningLevel initial;
  final ValueChanged<ReasoningLevel> onChanged;
  final List<ReasoningLevel> levels;

  @override
  State<ReasoningSheet> createState() => _ReasoningSheetState();
}

class _ReasoningSheetState extends State<ReasoningSheet> {
  List<ReasoningLevel> get _levels => widget.levels.isEmpty ? ReasoningLevel.selectable : widget.levels;

  int _resolveIndex(ReasoningLevel target, List<ReasoningLevel> levels) {
    final exact = levels.indexOf(target);
    if (exact >= 0) return exact;
    var best = 0;
    for (var i = 0; i < levels.length; i++) {
      if (levels[i].index <= target.index) best = i;
    }
    return best;
  }

  late int _i = _resolveIndex(widget.initial, _levels);

  @override
  void didUpdateWidget(ReasoningSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    final levels = _levels;
    if (oldWidget.levels != widget.levels || _i >= levels.length) {
      final oldLevels = oldWidget.levels.isEmpty ? ReasoningLevel.selectable : oldWidget.levels;
      final currentLevel = oldLevels[_i.clamp(0, oldLevels.length - 1)];
      _i = _resolveIndex(currentLevel, levels).clamp(0, levels.length - 1);
    } else if (oldWidget.initial != widget.initial) {
      _i = _resolveIndex(widget.initial, levels).clamp(0, levels.length - 1);
    }
  }

  void _set(int i) {
    final levels = _levels;
    final clamped = i.clamp(0, levels.length - 1);
    if (clamped == _i) return;
    HapticFeedback.selectionClick();
    setState(() => _i = clamped);
    widget.onChanged(levels[clamped]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mc = MewThemeColors.of(context);
    final tt = theme.textTheme;
    final dark = theme.brightness == Brightness.dark;
    final levels = _levels;
    final safeIndex = _i.clamp(0, levels.length - 1);
    final level = levels[safeIndex];
    final isPersistent = level == ReasoningLevel.persistent;
    final persistentAccent = Color.lerp(scheme.primary, mc.warning, 0.32)!;
    final activeAccent = isPersistent ? persistentAccent : scheme.primary;
    final animDuration = MewMotion.duration(context, MewMotion.fast);

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(t('思考强度', 'Reasoning effort'), style: tt.titleMedium),
                const Spacer(),
                AnimatedSwitcher(
                  duration: animDuration,
                  transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
                  child: Row(
                    key: ValueKey(level),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isPersistent) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: persistentAccent.withValues(alpha: dark ? 0.22 : 0.13),
                            borderRadius: MewRadius.rPill,
                            border: Border.all(
                              color: persistentAccent.withValues(alpha: dark ? 0.48 : 0.36),
                              width: 0.8,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.all_inclusive_rounded, size: 13, color: persistentAccent),
                              const SizedBox(width: 3),
                              Text(
                                'GPT',
                                style: tt.labelSmall?.copyWith(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: persistentAccent,
                                  height: 1.1,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Text(
                        reasoningLabel(level),
                        style: tt.titleMedium?.copyWith(color: activeAccent, fontWeight: FontWeight.w800),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            AnimatedSwitcher(
              duration: animDuration,
              layoutBuilder: (current, previous) =>
                  Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
              child: Text(
                _reasoningHint(level),
                key: ValueKey(level),
                style: tt.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 10),
            // Track ends sit at the centre of the first and last label cell.
            if (levels.length >= 2)
              LayoutBuilder(
                builder: (context, box) => SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 6,
                    activeTrackColor: activeAccent,
                    thumbColor: activeAccent,
                    showValueIndicator: ShowValueIndicator.never,
                    activeTickMarkColor: scheme.onPrimary.withValues(alpha: 0.7),
                    inactiveTickMarkColor: activeAccent.withValues(alpha: 0.35),
                  ),
                  child: Slider(
                    value: safeIndex.toDouble(),
                    min: 0,
                    max: (levels.length - 1).toDouble(),
                    divisions: levels.length - 1,
                    padding: EdgeInsets.symmetric(horizontal: box.maxWidth / levels.length / 2, vertical: 12),
                    onChanged: (v) => _set(v.round()),
                  ),
                ),
              ),
            Row(
              children: [
                for (var i = 0; i < levels.length; i++)
                  Expanded(
                    child: _ReasoningStopButton(
                      level: levels[i],
                      selected: i == safeIndex,
                      accent: levels[i] == ReasoningLevel.persistent ? persistentAccent : scheme.primary,
                      onTap: () => _set(i),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              t('模型不支持的档位会自动降到它支持的最高档', 'Levels a model does not support fall back to its highest one'),
              style: tt.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReasoningStopButton extends StatelessWidget {
  const _ReasoningStopButton({required this.level, required this.selected, required this.accent, required this.onTap});

  final ReasoningLevel level;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final isPersistent = level == ReasoningLevel.persistent;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: MewMotion.duration(context, MewMotion.fast),
        curve: MewMotion.decelerate,
        margin: const EdgeInsets.symmetric(horizontal: 2),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: dark ? 0.20 : 0.11) : Colors.transparent,
          borderRadius: MewRadius.rPill,
          border: Border.all(
            color: selected ? accent.withValues(alpha: dark ? 0.44 : 0.30) : Colors.transparent,
            width: 0.85,
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isPersistent) ...[
                Icon(
                  Icons.all_inclusive_rounded,
                  size: 12.5,
                  color: selected ? accent : accent.withValues(alpha: 0.78),
                ),
                const SizedBox(width: 2.5),
              ],
              Text(
                level.displayName,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: selected ? accent : (isPersistent ? accent.withValues(alpha: 0.85) : scheme.onSurfaceVariant),
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({
    required this.generating,
    required this.enabled,
    required this.busy,
    required this.onTap,
    this.compact = false,
  });
  final bool generating;
  final bool enabled;
  final bool busy;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = compact ? 36.0 : 40.0;
    final Widget icon;
    if (busy) {
      icon = const SizedBox(
        key: ValueKey('busy'),
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
      );
    } else if (generating) {
      icon = Icon(Icons.stop_rounded, key: const ValueKey('stop'), color: Colors.white, size: compact ? 20 : 22);
    } else {
      icon = Icon(
        Icons.arrow_upward_rounded,
        key: const ValueKey('send'),
        color: Colors.white,
        size: compact ? 20 : 22,
      );
    }
    return Pressable(
      onTap: enabled ? onTap : null,
      scale: 0.86,
      // No overshooting curve here: lerping the shadow past 1 gives a negative blur.
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        width: size,
        height: size,
        decoration: BoxDecoration(
          gradient: enabled
              ? LinearGradient(
                  colors: [scheme.primary, Color.lerp(scheme.primary, MewThemeColors.of(context).accentGlow, 0.4)!],
                )
              : null,
          color: enabled ? null : scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(generating ? (compact ? 13 : 15) : size / 2),
          boxShadow: enabled && !MewPerf.shouldSimplifyShadows(context)
              ? [BoxShadow(color: scheme.primary.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4))]
              : null,
        ),
        child: Center(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            transitionBuilder: (c, a) => RotationTransition(
              turns: Tween(begin: 0.75, end: 1.0).animate(a),
              child: ScaleTransition(scale: a, child: c),
            ),
            child: icon,
          ),
        ),
      ),
    );
  }
}

/// One of the two drawer entries at the top of the "+" panel.
class _EntryCard extends StatelessWidget {
  const _EntryCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.active = false,
    this.dot,
    this.count = 0,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool active;
  final Color? dot;
  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Pressable(
      onTap: onTap,
      scale: 0.97,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        constraints: const BoxConstraints(minHeight: 54),
        padding: const EdgeInsets.fromLTRB(8, 7, 6, 7),
        decoration: BoxDecoration(
          color: active ? scheme.primary.withValues(alpha: 0.10) : scheme.secondaryContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: active ? scheme.primary.withValues(alpha: 0.32) : Colors.transparent),
        ),
        child: Row(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: active ? scheme.primary : scheme.surfaceContainerLowest,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, size: 18, color: active ? scheme.onPrimary : scheme.primary),
                ),
                if (dot != null)
                  Positioned(
                    right: -2,
                    top: -2,
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: dot,
                        shape: BoxShape.circle,
                        border: Border.all(color: scheme.surfaceContainerLowest, width: 1.6),
                      ),
                    ),
                  )
                else if (count > 0)
                  Positioned(
                    right: -5,
                    top: -5,
                    child: Container(
                      constraints: const BoxConstraints(minWidth: 16),
                      height: 16,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        borderRadius: MewRadius.rPill,
                        border: Border.all(color: scheme.surfaceContainerLowest, width: 1.4),
                      ),
                      child: Text(
                        '$count',
                        style: tt.labelSmall?.copyWith(color: scheme.onPrimary, fontSize: 9.5, height: 1),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700, height: 1.15),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.25),
                  ),
                ],
              ),
            ),
            Icon(Icons.keyboard_arrow_up_rounded, size: 18, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// Compact icon-over-label action used for photos, camera, files and compress.
class _ActionPill extends StatelessWidget {
  const _ActionPill({super.key, required this.icon, required this.label, required this.onTap, this.enabled = true});
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Pressable(
        onTap: enabled ? onTap : null,
        scale: 0.94,
        child: Container(
          constraints: const BoxConstraints(minHeight: 50),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(color: scheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(20)),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 19, color: scheme.primary),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(height: 1.1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small circular corner button in the input that opens the full-screen editor.
class _ExpandButton extends StatelessWidget {
  const _ExpandButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: t('全屏编辑', 'Full-screen editor'),
      child: Pressable(
        onTap: onTap,
        scale: 0.85,
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(color: scheme.surfaceContainerHigh, shape: BoxShape.circle),
          child: Icon(Icons.open_in_full_rounded, size: 15, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// Full-screen draft editor sharing the composer's controller. Pops `true`
/// when the user taps send, `false`/null when they just close it.
class FullScreenEditor extends StatefulWidget {
  const FullScreenEditor({super.key, required this.controller, this.fontScale = 1.0, this.canSend = true});
  final TextEditingController controller;
  final double fontScale;
  final bool canSend;

  @override
  State<FullScreenEditor> createState() => _FullScreenEditorState();
}

class _FullScreenEditorState extends State<FullScreenEditor> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  void _changed() => setState(() {});

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final text = widget.controller.text;
    final lines = text.isEmpty ? 0 : '\n'.allMatches(text).length + 1;
    final canSend = widget.canSend && text.trim().isNotEmpty;
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    return Scaffold(
      backgroundColor: Colors.transparent,
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(10, 8, 10, 10 + insets),
          child: Container(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLowest,
              borderRadius: MewRadius.rXl,
              border: Border.all(color: scheme.outlineVariant),
              boxShadow: MewPerf.shouldSimplifyShadows(context)
                  ? [BoxShadow(color: scheme.shadow.withValues(alpha: 0.12), blurRadius: 8, offset: const Offset(0, 4))]
                  : [
                      BoxShadow(
                        color: scheme.shadow.withValues(alpha: 0.12),
                        blurRadius: 30,
                        offset: const Offset(0, 10),
                      ),
                    ],
            ),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 6, 8, 0),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: t('收起', 'Collapse'),
                        icon: const Icon(Icons.close_fullscreen_rounded, size: 20),
                        onPressed: () {
                          FocusManager.instance.primaryFocus?.unfocus();
                          Navigator.pop(context, false);
                        },
                      ),
                      const SizedBox(width: 2),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(t('全屏编辑', 'Editor'), style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                            Text(
                              t(
                                '$lines 行 · ${text.characters.length} 字',
                                '$lines lines · ${text.characters.length} chars',
                              ),
                              style: tt.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 200),
                        opacity: text.isEmpty ? 0 : 1,
                        child: IconButton(
                          tooltip: t('清空', 'Clear'),
                          icon: Icon(Icons.backspace_outlined, size: 19, color: scheme.onSurfaceVariant),
                          onPressed: text.isEmpty ? null : widget.controller.clear,
                        ),
                      ),
                      const SizedBox(width: 4),
                      AnimatedScale(
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOutBack,
                        scale: canSend ? 1 : 0.92,
                        child: FilledButton.icon(
                          onPressed: canSend ? () => Navigator.pop(context, true) : null,
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            minimumSize: const Size(0, 38),
                            shape: const StadiumBorder(),
                          ),
                          icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                          label: Text(t('发送', 'Send')),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Divider(height: 12, color: scheme.outlineVariant.withValues(alpha: 0.6)),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: TextField(
                      controller: widget.controller,
                      focusNode: _focus,
                      autofocus: false,
                      expands: true,
                      maxLines: null,
                      minLines: null,
                      keyboardType: TextInputType.multiline,
                      textAlignVertical: TextAlignVertical.top,
                      style: TextStyle(fontSize: 16.5 * widget.fontScale, height: 1.6),
                      decoration: InputDecoration(
                        hintText: t('慢慢写，想写多长都可以…', 'Take your time, write as much as you like…'),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
