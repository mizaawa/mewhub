import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/mew_dropdown.dart';
import '../../widgets/motion.dart';
import '../work_composer.dart';
import '../work_ssh_deploy_sheet.dart';
import 'node_settings_shared.dart';

/// Secondary sub-page for coding engine runtime defaults, workspace path,
/// reasoning level / UltraCode mode, sandbox network toggle, and approval policy.
class NodeEnginePolicyPage extends StatefulWidget {
  const NodeEnginePolicyPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeEnginePolicyPage> createState() => _NodeEnginePolicyPageState();
}

class _NodeEnginePolicyPageState extends State<NodeEnginePolicyPage> {
  final TextEditingController _workspaceCtrl = TextEditingController();
  bool _hydrated = false;
  bool _savingSandboxNetwork = false;

  @override
  void dispose() {
    _workspaceCtrl.dispose();
    super.dispose();
  }

  void _hydrateOnce(WorkNode node) {
    if (_hydrated) return;
    _hydrated = true;
    _workspaceCtrl.text = node.defaultWorkspace;
  }

  Future<void> _saveWorkspace(WorkAppState work, WorkNode node) async {
    final trimmed = _workspaceCtrl.text.trim();
    if (trimmed == node.defaultWorkspace) return;
    await work.saveNode(node.copyWith(defaultWorkspace: trimmed));
  }

  Future<void> _toggleSandboxNetwork(WorkAppState work, WorkNode node, bool enabled) async {
    if (_savingSandboxNetwork) return;
    setState(() => _savingSandboxNetwork = true);
    try {
      await work.setNodeSandboxNetwork(node.id, enabled);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _savingSandboxNetwork = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final settings = context.watch<SettingsStore>().value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('引擎与运行策略', 'Engine & Runtime Policy'));
    }

    _hydrateOnce(node);

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final palette = NodeSettingsPalette.of(context);

    final engine = node.codingEngine;
    final deployAgent = node.deployAgent;
    final agentColor = workDeployAgentColor(context, deployAgent);
    final agentIcon = workDeployAgentIcon(deployAgent);
    final packStatus = work.packStatusFor(node.id);
    final cliVer = nodeAgentCliVersion(node, packStatus);
    final syncStatus = work.syncStatusFor(node.id);
    final syncedProviderIds = settings.work.syncedProvidersFor(node.id).toSet();

    final modelSpec = resolveWorkModelReasoningSpec(
      settings: settings,
      modelRef: node.defaultModelRef,
      syncStatus: syncStatus,
      syncedProviderIds: syncedProviderIds,
    );
    final availableEfforts = WorkReasoningEffort.availableEffortsFor(
      engineId: engine.id,
      modelId: modelSpec.modelId,
      modelDisplayName: modelSpec.displayName,
      configuredModelLevels: modelSpec.reasoningLevels,
    );
    final effectiveEffort = WorkReasoningEffort.displayEffortForEngine(
      node.defaultReasoningEffort,
      node.defaultExecutionTier,
      engine.id,
    );
    final isMultiAgentActive = engine.supportsMultiAgentSwitch && node.defaultExecutionTier == WorkExecutionTier.ultra;
    final showUltraAccent = effectiveEffort.isUltra || isMultiAgentActive;

    return Scaffold(
      appBar: AppBar(title: Text(t('引擎与运行策略', 'Engine & Runtime Policy'))),
      body: NodeSettingsScrollView(
        children: [
          // Active Agent Instance Card
          EntranceFx(
            index: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: MewCard(
                padding: const EdgeInsets.all(16),
                borderRadius: MewRadius.rLg,
                color: Color.alphaBlend(agentColor.withValues(alpha: dark ? 0.14 : 0.06), mew.cardSurface),
                borderColor: agentColor.withValues(alpha: dark ? 0.30 : 0.22),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    IconBadge(agentIcon, color: agentColor, size: 42, iconSize: 21),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                engine.displayName,
                                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              if (cliVer.isNotEmpty) MewPillBadge(label: cliVer, color: agentColor, compact: true),
                              MewPillBadge(label: ':${node.port}', color: scheme.onSurfaceVariant, compact: true),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            t(engine.descZh, engine.descEn),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Section 1: Engine Policy, Workspace & Defaults
          SettingsGroup(
            index: 1,
            title: t('${engine.shortName} 策略与默认档位', '${engine.shortName} policy & defaults'),
            dividerIndent: 66,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                child: Focus(
                  onFocusChange: (focused) {
                    if (!focused) unawaited(_saveWorkspace(work, node));
                  },
                  child: TextField(
                    key: const ValueKey('node-detail-workspace-field'),
                    controller: _workspaceCtrl,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: t('默认工作目录', 'Default working directory'),
                      hintText: '/srv/workspace',
                      prefixIcon: const Icon(Icons.folder_open_rounded),
                    ),
                    onSubmitted: (_) => unawaited(_saveWorkspace(work, node)),
                  ),
                ),
              ),
              NodeResponsiveDropdownRow(
                leading: IconBadge(
                  showUltraAccent ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                  color: showUltraAccent ? const Color(0xFFB35F2C) : palette.indigo,
                ),
                title: t('默认模式档位', 'Default level'),
                subtitle: isMultiAgentActive
                    ? '${t(effectiveEffort.descZh, effectiveEffort.descEn)} · ${engine.multiAgentModeName}'
                    : t(effectiveEffort.descZh, effectiveEffort.descEn),
                dropdown: MewDropdownButton<WorkReasoningEffort>(
                  key: const ValueKey('node-detail-reasoning-dropdown'),
                  compact: true,
                  title: null,
                  tint: showUltraAccent ? const Color(0xFFB35F2C) : null,
                  value: effectiveEffort,
                  labelOverride: availableEfforts.contains(effectiveEffort) ? null : effectiveEffort.label,
                  options: [
                    for (final effort in availableEfforts)
                      MewDropdownOption<WorkReasoningEffort>(
                        value: effort,
                        label: effort.label,
                        subtitle: t(effort.descZh, effort.descEn),
                        accentColor: effort.isUltra ? const Color(0xFFB35F2C) : null,
                        icon: effort.isUltra ? Icons.auto_awesome_rounded : Icons.bolt_outlined,
                      ),
                  ],
                  onChanged: (effort) => unawaited(
                    work.saveNode(
                      node.copyWith(
                        defaultReasoningEffort: effort,
                        defaultExecutionTier: engine.supportsMultiAgentSwitch
                            ? node.defaultExecutionTier
                            : effort.impliedExecutionTier,
                      ),
                    ),
                  ),
                ),
              ),
              if (engine.supportsMultiAgentSwitch)
                SwitchListTile(
                  key: const ValueKey('node-detail-ultracode-switch'),
                  secondary: IconBadge(
                    isMultiAgentActive ? Icons.auto_awesome_rounded : Icons.hub_outlined,
                    color: isMultiAgentActive ? const Color(0xFFB35F2C) : palette.violet,
                  ),
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(
                          engine.multiAgentModeName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 8),
                      MewPillBadge(
                        label: engine.isOpenCode ? 'SWARM' : 'MULTI-AGENT',
                        color: isMultiAgentActive ? const Color(0xFFB35F2C) : scheme.onSurfaceVariant,
                        compact: true,
                      ),
                    ],
                  ),
                  subtitle: Text(
                    engine.multiAgentSubtitle(zh: I18n.isZh),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  value: isMultiAgentActive,
                  onChanged: (enabled) => unawaited(
                    work.saveNode(
                      node.copyWith(
                        defaultExecutionTier: enabled ? WorkExecutionTier.ultra : WorkExecutionTier.standard,
                        defaultReasoningEffort: effectiveEffort,
                      ),
                    ),
                  ),
                ),
              SwitchListTile(
                key: const ValueKey('node-detail-sandbox-network-switch'),
                secondary: IconBadge(Icons.public_rounded, color: palette.cerulean),
                title: Text(t('允许沙盒联网与实时网页搜索', 'Sandbox network & live web search')),
                subtitle: Text(
                  t(
                    '默认开启；允许云电脑任务与沙盒命令访问外网及联网搜索',
                    'Enabled by default; allows cloud tasks and sandbox commands to access the network and live web search',
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                value: node.sandboxNetwork,
                onChanged: _savingSandboxNetwork ? null : (v) => unawaited(_toggleSandboxNetwork(work, node, v)),
              ),
            ],
          ),

          // Section 2: Default Approval Policy
          SettingsGroup(
            index: 2,
            title: t('默认审批策略', 'Default approval policy'),
            footer: t(
              '控制 Agent 在远端执行命令、修改文件或发起网络操作时的确认策略。每个项目也可以单独覆写。',
              'Controls when the remote agent prompts before running commands or modifying files. Individual projects can override this.',
            ),
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _NodeApprovalPolicyGrid(
                      key: const ValueKey('node-detail-policy-segment'),
                      selected: node.defaultApprovalPolicy,
                      onSelected: (policy) => unawaited(work.saveNode(node.copyWith(defaultApprovalPolicy: policy))),
                    ),
                    if (node.defaultApprovalPolicy == WorkApprovalPolicy.fullBypass) ...[
                      const SizedBox(height: 12),
                      Container(
                        key: const ValueKey('node-detail-fullbypass-warning'),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: mew.warning.withValues(alpha: dark ? 0.16 : 0.11),
                          borderRadius: MewRadius.rSm,
                          border: Border.all(color: mew.warning.withValues(alpha: 0.45)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(Icons.warning_amber_rounded, size: 17, color: mew.warning),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                t(
                                  '安全警告：完全放行下所有 L0–L3 操作都将自动执行且不再弹窗确认，请确保该云电脑已做好隔离备份。',
                                  'Warning: Full Bypass executes all L0–L3 actions automatically without prompting. Use only on isolated servers.',
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurface, height: 1.4),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _NodeApprovalPolicyGrid extends StatelessWidget {
  const _NodeApprovalPolicyGrid({super.key, required this.selected, required this.onSelected});

  final WorkApprovalPolicy selected;
  final ValueChanged<WorkApprovalPolicy> onSelected;

  @override
  Widget build(BuildContext context) {
    final items = <(WorkApprovalPolicy, String, IconData, bool)>[
      (WorkApprovalPolicy.plan, t('规划', 'Plan'), Icons.map_outlined, false),
      (WorkApprovalPolicy.ask, t('询问', 'Ask'), Icons.help_outline_rounded, false),
      (WorkApprovalPolicy.sandboxAuto, t('沙箱自动', 'Auto'), Icons.shield_outlined, false),
      (WorkApprovalPolicy.fullBypass, t('完全放行', 'Full Bypass'), Icons.warning_amber_rounded, true),
    ];

    Widget chip((WorkApprovalPolicy, String, IconData, bool) item) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final mew = MewThemeColors.of(context);
      final dark = theme.brightness == Brightness.dark;
      final isSelected = selected == item.$1;
      final accent = item.$4 ? mew.warning : scheme.primary;
      return Expanded(
        child: Material(
          color: isSelected
              ? accent.withValues(alpha: dark ? (item.$4 ? 0.22 : 0.18) : (item.$4 ? 0.15 : 0.11))
              : scheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: MewRadius.rSm,
            side: BorderSide(color: isSelected ? accent : mew.cardBorder, width: isSelected ? 1.35 : 0.85),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onSelected(item.$1),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(item.$3, size: 16, color: isSelected ? accent : scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      item.$2,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                        color: isSelected ? accent : scheme.onSurface,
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

    return Column(
      children: [
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [chip(items[0]), const SizedBox(width: 10), chip(items[1])],
          ),
        ),
        const SizedBox(height: 10),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [chip(items[2]), const SizedBox(width: 10), chip(items[3])],
          ),
        ),
      ],
    );
  }
}
