import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/attachments.dart';
import '../../core/i18n.dart';
import '../../core/paths.dart';
import '../../data/assistant.dart';
import '../../data/character_card.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'assistant_edit_page.dart';

class AssistantsPage extends StatelessWidget {
  const AssistantsPage({super.key});

  Future<void> _importCard(BuildContext context) async {
    final store = context.read<SettingsStore>();
    try {
      final files = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['png', 'json']);
      if (files.isEmpty) return;
      final f = files.first;
      final bytes = await f.readAsBytes();
      String? avatar;
      if (f.name.toLowerCase().endsWith('.png')) avatar = await Attachments.storeBytes(bytes, 'png');
      final r = CharacterCardImporter.parse(bytes, avatarPath: avatar);
      store.upsertAssistant(r.assistant);
      if (r.lorebook != null) store.upsertLorebook(r.lorebook!);
      if (context.mounted) {
        toast(context, t('已导入角色「${r.assistant.name}」', 'Imported "${r.assistant.name}"'));
      }
    } catch (e) {
      if (context.mounted) toast(context, t('导入失败：$e', 'Import failed: $e'), error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final list = store.value.assistants;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        title: Text(t('助手', 'Assistants')),
        actions: [
          IconButton(
            tooltip: t('导入角色卡', 'Import character card'),
            icon: const Icon(Icons.file_download_outlined),
            onPressed: () => _importCard(context),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        shape: const StadiumBorder(),
        icon: const Icon(Icons.add_rounded),
        label: Text(t('新建', 'New')),
        onPressed: () {
          final a = Assistant(name: t('新助手', 'New assistant'), avatar: '✨');
          store.upsertAssistant(a);
          Navigator.of(context).push(MaterialPageRoute(builder: (_) => AssistantEditPage(assistantId: a.id)));
        },
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: MewRadius.rPill,
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: dark ? 0.8 : 0.9)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.face_retouching_natural_outlined, size: 18, color: scheme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        t(
                          '${list.length} 个助手 · 点按编辑，长按快速开始或复制',
                          '${list.length} assistants · tap to edit, hold for actions',
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 104),
            sliver: SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 240,
                mainAxisExtent: 182,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
              ),
              itemCount: list.length,
              itemBuilder: (context, i) => EntranceFx(
                index: i,
                child: _AssistantCard(a: list[i]),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AssistantCard extends StatelessWidget {
  const _AssistantCard({required this.a});
  final Assistant a;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final reduce = MediaQuery.of(context).disableAnimations;
    final store = context.read<SettingsStore>();
    final current = store.value.currentAssistantId == a.id;
    final model = store.value.findModel(a.chatModelId);
    final hasTools = a.enableWebSearch || a.localTools.isNotEmpty || a.mcpServerIds.isNotEmpty;

    return Pressable(
      scale: 0.97,
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => AssistantEditPage(assistantId: a.id))),
      onLongPress: () => _menu(context, store),
      child: AnimatedContainer(
        duration: reduce ? Duration.zero : const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          gradient: current
              ? LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    scheme.primaryContainer.withValues(alpha: dark ? 0.36 : 0.45),
                    scheme.surfaceContainerLowest,
                  ],
                )
              : null,
          color: current ? null : scheme.surfaceContainerLowest,
          borderRadius: MewRadius.rLg,
          border: Border.all(
            color: current ? scheme.primary.withValues(alpha: dark ? 0.72 : 0.65) : scheme.outlineVariant,
            width: current ? 1.4 : 0.9,
          ),
          boxShadow: current
              ? [
                  BoxShadow(
                    color: scheme.primary.withValues(alpha: dark ? 0.16 : 0.12),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ]
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Hero(
                  tag: 'assistant-${a.id}',
                  child: AvatarView(value: a.avatar, fallback: a.name, size: 46),
                ),
                const Spacer(),
                if (current)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                    decoration: BoxDecoration(color: scheme.primary, borderRadius: MewRadius.rPill),
                    child: Text(
                      t('当前', 'Active'),
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: scheme.onPrimary, fontWeight: FontWeight.w700, fontSize: 10),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              a.name.isEmpty ? 'MewBot' : a.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Expanded(
              child: Text(
                a.systemPrompt.isEmpty ? t('没有系统提示词', 'No system prompt') : a.systemPrompt,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    model?.model.displayName ?? t('全局默认', 'Default'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: model != null ? scheme.primary : scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (a.enableWebSearch)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(Icons.travel_explore_rounded, size: 13.5, color: scheme.primary),
                  ),
                if (hasTools)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(Icons.build_outlined, size: 13.5, color: scheme.onSurfaceVariant),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _menu(BuildContext context, SettingsStore store) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const IconBadge(Icons.chat_bubble_outline_rounded),
              title: Text(t('用它开始新对话', 'Start a chat')),
              onTap: () {
                Navigator.pop(ctx);
                context.read<AppState>().newChat(assistantId: a.id);
                Navigator.of(context).popUntil((r) => r.isFirst);
              },
            ),
            ListTile(
              leading: const IconBadge(Icons.copy_all_rounded),
              title: Text(t('复制', 'Duplicate')),
              onTap: () {
                Navigator.pop(ctx);
                store.upsertAssistant(Assistant.fromJson({...a.toJson(), 'id': null, 'name': '${a.name} (copy)'}));
              },
            ),
            if (store.value.assistants.length > 1)
              ListTile(
                leading: IconBadge(Icons.delete_outline_rounded, color: Theme.of(ctx).colorScheme.error),
                title: Text(t('删除', 'Delete'), style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
                onTap: () async {
                  Navigator.pop(ctx);
                  final ok = await confirm(
                    context,
                    t('删除助手「${a.name}」？', 'Delete "${a.name}"?'),
                    message: t('该助手下未置顶的对话也会被删除', "This assistant's unpinned chats are deleted too"),
                    destructive: true,
                  );
                  if (!ok || !context.mounted) return;
                  final app = context.read<AppState>();
                  await app.db.deleteConversationsOf(a.id);
                  store.removeAssistant(a.id);
                  if (a.avatarIsImage) {
                    try {
                      await File(AppPaths.resolve(a.avatar)).delete();
                    } catch (_) {}
                  }
                  await app.refreshList();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}
