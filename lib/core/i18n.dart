import 'dart:ui' as ui;

enum AppLang { system, zh, en }

class I18n {
  static bool isZh = true;

  static void apply(AppLang lang) {
    isZh = switch (lang) {
      AppLang.zh => true,
      AppLang.en => false,
      AppLang.system => ui.PlatformDispatcher.instance.locale.languageCode == 'zh',
    };
  }

  static String get localeName => isZh ? '简体中文' : 'English';
}

/// Inline bilingual string. Chinese first, English second.
String t(String zh, String en) => I18n.isZh ? zh : en;

/// Shared localized copy and transfer formatters used across MewHub UI modules.
class MewL10n {
  const MewL10n._();

  // Conversation branching & compact popover actions
  static String get branchAction => t('创建分支', 'Branch');
  static String get branchConversation => t('复制对话分支', 'Branch conversation');
  static String get branchCopySuffix => t('分支', 'Branch');
  static String branchedTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return t('新对话（分支）', 'New chat (Branch)');
    return t('$trimmed（分支）', '$trimmed (Branch)');
  }

  static String get branchCreated => t('已创建对话分支', 'Conversation branched');
  static String get pinAction => t('置顶', 'Pin');
  static String get unpinAction => t('取消置顶', 'Unpin');
  static String get renameAction => t('重命名', 'Rename');
  static String get moveToFolderAction => t('移至文件夹', 'Move to folder');
  static String get exportAction => t('导出', 'Export');
  static String get deleteAction => t('删除', 'Delete');
  static String get moreActions => t('更多操作', 'More actions');

  // Providers direct setup & redesigned settings
  static String get addProvider => t('添加供应商', 'Add provider');
  static String get quickSetupHint =>
      t('选择预设模板，或直接填写接口与 API Key', 'Pick a preset or enter endpoint & API key directly');
  static String get presetTemplates => t('快速预设', 'Quick presets');
  static String get customEndpoint => t('自定义接口', 'Custom endpoint');
  static String get importConfigAction => t('导入配置', 'Import config');
  static String get scanQrAction => t('扫码导入', 'Scan QR');
  static String get providerConfigured => t('已配置', 'Configured');
  static String get providerNotConfigured => t('未配置', 'Not configured');
  static String get providerReady => t('就绪', 'Ready');
  static String get providerDisabled => t('已停用', 'Disabled');
  static String modelsCount(int count) => t('$count 个模型', '$count ${count == 1 ? 'model' : 'models'}');
  static String activeProvidersCount(int count) => t('$count 个已启用', '$count active');
  static String assistantsCount(int count) => t('$count 位助手', '$count ${count == 1 ? 'assistant' : 'assistants'}');
  static String get settingsOverviewTitle => t('工作区概览', 'Workspace');
  static String get settingsSectionAi => t('模型与智能体', 'Models & Agents');
  static String get settingsSectionAppearance => t('外观与交互', 'Appearance & Feel');
  static String get settingsSectionCapabilities => t('能力与工具', 'Capabilities & Tools');
  static String get settingsSectionData => t('数据与同步', 'Data & Sync');
  static String get settingsSectionApp => t('关于与诊断', 'About & Info');
  static String get providersSubtitleEmpty => t('添加 API Key 以开始对话', 'Add an API key to get started');
  static String get webdavConnected => t('已连接', 'Connected');
  static String get webdavNotConfigured => t('未配置', 'Not set up');
  static String get noProvidersYet => t('还没有配置模型供应商', 'No providers configured yet');
  static String get noProvidersHint =>
      t('点击右上角添加，直接填入 API Key 即可开始使用。', 'Tap add to enter your API key and start chatting.');

  // Backup & Restore transfer phases and live metrics
  static String get backupPhasePreparing => t('正在准备数据…', 'Preparing data…');
  static String get backupPhaseArchiving => t('正在打包备份…', 'Packaging archive…');
  static String get backupPhaseUploading => t('正在上传到服务器…', 'Uploading to server…');
  static String get backupPhaseFinalizing => t('正在完成写入…', 'Finalizing on server…');
  static String get backupPhaseDownloading => t('正在从服务器下载…', 'Downloading from server…');
  static String get backupPhaseVerifying => t('正在校验备份…', 'Verifying archive…');
  static String get backupPhaseExtracting => t('正在解压文件…', 'Extracting files…');
  static String get backupPhaseRestoring => t('正在恢复数据…', 'Restoring data…');
  static String get backupPhaseCompleted => t('传输完成', 'Transfer complete');
  static String get backupPhaseFailed => t('传输失败', 'Transfer failed');
  static String get backupUploadingTitle => t('正在上传备份', 'Uploading backup');
  static String get backupDownloadingTitle => t('正在下载并恢复', 'Downloading & restoring');
  static String get backupLocalExportTitle => t('正在导出本地备份', 'Exporting local backup');
  static String get backupLocalRestoreTitle => t('正在恢复本地备份', 'Restoring local backup');
  static String get transferProgressCalculating => t('计算中…', 'Calculating…');
  static String get transferIndeterminate => t('正在传输…', 'Transferring…');
  static String get transferSpeedLabel => t('速度', 'Speed');
  static String get transferTransferredLabel => t('已传输', 'Transferred');
  static String transferElapsed(String formatted) => t('已用时 $formatted', 'Elapsed $formatted');

  /// Formats a byte count cleanly for transfer progress readouts (e.g. `12.4 MB`).
  static String formatBytes(int bytes) {
    if (bytes < 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes / 1024;
    var unitIndex = 0;
    while (value >= 1024 && unitIndex < units.length - 1) {
      value /= 1024;
      unitIndex++;
    }
    final decimals = value >= 100 ? 0 : (value >= 10 ? 1 : 2);
    return '${value.toStringAsFixed(decimals)} ${units[unitIndex]}';
  }

  /// Formats a transfer rate in bytes/sec (e.g. `3.2 MB/s`).
  static String formatTransferSpeed(double bytesPerSecond) {
    if (bytesPerSecond <= 0 || !bytesPerSecond.isFinite) return '—';
    return '${formatBytes(bytesPerSecond.round())}/s';
  }

  /// Formats elapsed transfer duration (e.g. `0:12` or `1:05`).
  static String formatElapsed(Duration duration) {
    final totalSeconds = duration.inSeconds.clamp(0, 86400);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}
