/**
 * 设置备份与恢复 / 主题文件导入导出（原创实现）
 * 对应原 1DM 的 export_settings / import_settings / import_backup / restore /
 * import_theme / export_theme：
 * - 设置备份：把全部设置导成一个 JSON 文件（settings_backup.json），放进下载目录；
 *   恢复时读这个文件，把设置写回去。
 * - 主题文件：把当前主题（模式 + 强调色）导成 .idmtheme（JSON），或从文件导入。
 *
 * 备份字段以 snapshotSettings 的统一清单为准（导出与恢复回滚共用同一份清单，
 * 凭据类字段如 Drive 令牌不进备份）。恢复时逐字段做运行时类型 / 枚举 / 范围
 * 校验，非法字段跳过保留现值；整体失败（解析或保存抛错）时用导入前的快照
 * 回滚内存与偏好。旧版备份只有字段子集，缺失字段不触碰，可直接导入。
 */
import { SettingsStore, ThemeMode } from './SettingsStore';
import { MediaHelper } from './MediaHelper';
import { logWarn } from '../utils/Logger';

/** 备份文件里单个设置值的类型（字符串 / 数字 / 布尔 / 字符串列表 / 站点限速表） */
type BackupValue = string | number | boolean | string[] | Record<string, number>;

export class SettingsBackup {
  /** 导出全部设置到 settings_backup.json，返回路径 */
  static exportSettings(context: Context): string {
    const obj: Record<string, BackupValue> = SettingsBackup.snapshotSettings();
    return MediaHelper.writeTextFile(context, 'settings_backup.json', JSON.stringify(obj, null, 2));
  }

  /** 全部可备份设置的快照（导出与恢复回滚共用；不含凭据类字段） */
  private static snapshotSettings(): Record<string, BackupValue> {
    const s: SettingsStore = SettingsStore.getInstance();
    const obj: Record<string, BackupValue> = {};
    obj['customUserAgent'] = s.customUserAgent;
    obj['desktopModeDefault'] = s.desktopModeDefault;
    obj['incognitoDefault'] = s.incognitoDefault;
    obj['savePasswords'] = s.savePasswords;
    obj['sniffEnabled'] = s.sniffEnabled;
    obj['cloudflareFix'] = s.cloudflareFix;
    obj['maxThreads'] = s.maxThreads;
    obj['maxParallelTasks'] = s.maxParallelTasks;
    obj['wifiOnly'] = s.wifiOnly;
    obj['speedLimitKBps'] = s.speedLimitKBps;
    obj['siteSpeedLimits'] = s.siteSpeedLimits;
    obj['autoResumeOnStart'] = s.autoResumeOnStart;
    obj['backgroundKeepAlive'] = s.backgroundKeepAlive;
    obj['adblockEnabled'] = s.adblockEnabled;
    obj['blockPopups'] = s.blockPopups;
    obj['adblockWhitelist'] = s.adblockWhitelist;
    obj['themeMode'] = s.themeMode;
    obj['accentColor'] = s.accentColor;
    obj['materialStrength'] = s.materialStrength;
    obj['clipboardCheck'] = s.clipboardCheck;
    obj['checkUpdatesOnStart'] = s.checkUpdatesOnStart;
    obj['searchEngineName'] = s.searchEngineName;
    obj['homepageUrl'] = s.homepageUrl;
    obj['searchSuggestions'] = s.searchSuggestions;
    obj['javascriptEnabled'] = s.javascriptEnabled;
    obj['imagesEnabled'] = s.imagesEnabled;
    obj['cookiesEnabled'] = s.cookiesEnabled;
    obj['textSizePercent'] = s.textSizePercent;
    obj['forceZoom'] = s.forceZoom;
    obj['webDarkMode'] = s.webDarkMode;
    obj['doNotTrack'] = s.doNotTrack;
    obj['restoreTabsOnStart'] = s.restoreTabsOnStart;
    obj['bottomAddressBar'] = s.bottomAddressBar;
    obj['clearCookiesOnExit'] = s.clearCookiesOnExit;
    obj['clearHistoryOnExit'] = s.clearHistoryOnExit;
    obj['clearWebStorageOnExit'] = s.clearWebStorageOnExit;
    obj['autoRetry'] = s.autoRetry;
    obj['retryCount'] = s.retryCount;
    obj['retryIntervalSec'] = s.retryIntervalSec;
    obj['downloadTimeoutSec'] = s.downloadTimeoutSec;
    obj['deleteLinksAfterDays'] = s.deleteLinksAfterDays;
    obj['deleteOnlyFinished'] = s.deleteOnlyFinished;
    obj['notificationsEnabled'] = s.notificationsEnabled;
    obj['showPersistentNotification'] = s.showPersistentNotification;
    obj['showProgressbarNotification'] = s.showProgressbarNotification;
    obj['showActionButtonsNotification'] = s.showActionButtonsNotification;
    obj['combineNotifications'] = s.combineNotifications;
    obj['playSoundOnComplete'] = s.playSoundOnComplete;
    obj['vibrateOnComplete'] = s.vibrateOnComplete;
    obj['sniffExtraTypes'] = s.sniffExtraTypes;
    obj['closeTabAfterCapture'] = s.closeTabAfterCapture;
    obj['capturePageTitle'] = s.capturePageTitle;
    obj['smartDownload'] = s.smartDownload;
    obj['browserRealUa'] = s.browserRealUa;
    obj['secureDns'] = s.secureDns;
    obj['browserReturnChain'] = s.browserReturnChain;
    obj['clearCacheOnExit'] = s.clearCacheOnExit;
    obj['textReflow'] = s.textReflow;
    obj['allowSelectionCopyPaste'] = s.allowSelectionCopyPaste;
    obj['allowNewWindow'] = s.allowNewWindow;
    obj['takeoverConcurrency'] = s.takeoverConcurrency;
    obj['downloadDir'] = s.downloadDir;
    obj['downloadLocation'] = s.downloadLocation;
    obj['keepFolderStructure'] = s.keepFolderStructure;
    obj['advanceDownloadMethod'] = s.advanceDownloadMethod;
    obj['autoMoveOnComplete'] = s.autoMoveOnComplete;
    obj['autoDownloadSubtitles'] = s.autoDownloadSubtitles;
    obj['networkSwitchReconnect'] = s.networkSwitchReconnect;
    obj['categorizeByType'] = s.categorizeByType;
    obj['autoUnzipZip'] = s.autoUnzipZip;
    obj['cosmeticFilterEnabled'] = s.cosmeticFilterEnabled;
    obj['customCosmeticRules'] = s.customCosmeticRules;
    obj['dataSaver'] = s.dataSaver;
    obj['previewVideo'] = s.previewVideo;
    obj['playVideoLandscape'] = s.playVideoLandscape;
    obj['immersive'] = s.immersive;
    obj['followLightSensor'] = s.followLightSensor;
    obj['sniffEarlyInject'] = s.sniffEarlyInject;
    obj['sniffBodyMine'] = s.sniffBodyMine;
    obj['sniffProbeOnEnqueue'] = s.sniffProbeOnEnqueue;
    obj['sniffAdSourceBlock'] = s.sniffAdSourceBlock;
    obj['sniffMseHint'] = s.sniffMseHint;
    obj['autoTranscodeMp4'] = s.autoTranscodeMp4;
    obj['aria2MaxConcurrent'] = s.aria2MaxConcurrent;
    obj['aria2MaxConnectionPerServer'] = s.aria2MaxConnectionPerServer;
    obj['aria2Split'] = s.aria2Split;
    obj['aria2MinSplitSizeMB'] = s.aria2MinSplitSizeMB;
    obj['aria2MaxOverallDownloadLimitKBps'] = s.aria2MaxOverallDownloadLimitKBps;
    obj['aria2MaxDownloadLimitKBps'] = s.aria2MaxDownloadLimitKBps;
    obj['aria2Continue'] = s.aria2Continue;
    obj['aria2FileAllocation'] = s.aria2FileAllocation;
    obj['aria2DiskCacheMB'] = s.aria2DiskCacheMB;
    obj['aria2UserAgent'] = s.aria2UserAgent;
    obj['aria2ConnectTimeoutSec'] = s.aria2ConnectTimeoutSec;
    obj['aria2TimeoutSec'] = s.aria2TimeoutSec;
    obj['aria2MaxTries'] = s.aria2MaxTries;
    obj['aria2RetryWaitSec'] = s.aria2RetryWaitSec;
    return obj;
  }

  /** 从 settings_backup.json 恢复设置，返回是否成功 */
  static async importSettings(context: Context): Promise<boolean> {
    const text: string = MediaHelper.readTextFile(context, 'settings_backup.json');
    if (text.length === 0) {
      return false;
    }
    const s: SettingsStore = SettingsStore.getInstance();
    const previous: Record<string, BackupValue> = SettingsBackup.snapshotSettings();
    try {
      const obj = JSON.parse(text) as Record<string, Object>;
      SettingsBackup.applyIfPresent(obj, 'customUserAgent', (v: Object) => {
        if (typeof v === 'string') {
          s.customUserAgent = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'desktopModeDefault', (v: Object) => {
        if (typeof v === 'boolean') {
          s.desktopModeDefault = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'incognitoDefault', (v: Object) => {
        if (typeof v === 'boolean') {
          s.incognitoDefault = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'savePasswords', (v: Object) => {
        if (typeof v === 'boolean') {
          s.savePasswords = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'cloudflareFix', (v: Object) => {
        if (typeof v === 'boolean') {
          s.cloudflareFix = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'maxThreads', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.maxThreads = Math.trunc(Math.max(1, Math.min(64, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'maxParallelTasks', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.maxParallelTasks = Math.trunc(Math.max(1, Math.min(16, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'wifiOnly', (v: Object) => {
        if (typeof v === 'boolean') {
          s.wifiOnly = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'speedLimitKBps', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.speedLimitKBps = Math.trunc(Math.max(0, Math.min(1000000, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoResumeOnStart', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoResumeOnStart = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'backgroundKeepAlive', (v: Object) => {
        if (typeof v === 'boolean') {
          s.backgroundKeepAlive = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'adblockEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.adblockEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'blockPopups', (v: Object) => {
        if (typeof v === 'boolean') {
          s.blockPopups = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'themeMode', (v: Object) => {
        if (typeof v === 'string' && (v === 'light' || v === 'dark' || v === 'system')) {
          s.themeMode = v as ThemeMode;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'accentColor', (v: Object) => {
        if (typeof v === 'string' && new RegExp('^#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').test(v as string)) {
          s.accentColor = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'materialStrength', (v: Object) => {
        if (typeof v === 'string' && (v as string).trim().length > 0) {
          s.materialStrength = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'clipboardCheck', (v: Object) => {
        if (typeof v === 'boolean') {
          s.clipboardCheck = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'searchEngineName', (v: Object) => {
        if (typeof v === 'string') {
          s.searchEngineName = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'homepageUrl', (v: Object) => {
        if (typeof v === 'string') {
          s.homepageUrl = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'searchSuggestions', (v: Object) => {
        if (typeof v === 'boolean') {
          s.searchSuggestions = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'javascriptEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.javascriptEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'imagesEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.imagesEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'cookiesEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.cookiesEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'textSizePercent', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.textSizePercent = Math.trunc(Math.max(50, Math.min(300, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'forceZoom', (v: Object) => {
        if (typeof v === 'boolean') {
          s.forceZoom = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'webDarkMode', (v: Object) => {
        if (typeof v === 'boolean') {
          s.webDarkMode = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'doNotTrack', (v: Object) => {
        if (typeof v === 'boolean') {
          s.doNotTrack = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'restoreTabsOnStart', (v: Object) => {
        if (typeof v === 'boolean') {
          s.restoreTabsOnStart = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'bottomAddressBar', (v: Object) => {
        if (typeof v === 'boolean') {
          s.bottomAddressBar = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'clearCookiesOnExit', (v: Object) => {
        if (typeof v === 'boolean') {
          s.clearCookiesOnExit = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'clearHistoryOnExit', (v: Object) => {
        if (typeof v === 'boolean') {
          s.clearHistoryOnExit = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'clearWebStorageOnExit', (v: Object) => {
        if (typeof v === 'boolean') {
          s.clearWebStorageOnExit = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoRetry', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoRetry = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'retryCount', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.retryCount = Math.trunc(Math.max(-1, Math.min(100, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'retryIntervalSec', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.retryIntervalSec = Math.trunc(Math.max(0, Math.min(3600, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'downloadTimeoutSec', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.downloadTimeoutSec = Math.trunc(Math.max(1, Math.min(3600, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'deleteLinksAfterDays', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          s.deleteLinksAfterDays = Math.trunc(Math.max(0, Math.min(3650, v as number)));
        }
      });
      SettingsBackup.applyIfPresent(obj, 'deleteOnlyFinished', (v: Object) => {
        if (typeof v === 'boolean') {
          s.deleteOnlyFinished = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'notificationsEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.notificationsEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'showPersistentNotification', (v: Object) => {
        if (typeof v === 'boolean') {
          s.showPersistentNotification = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'showProgressbarNotification', (v: Object) => {
        if (typeof v === 'boolean') {
          s.showProgressbarNotification = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'showActionButtonsNotification', (v: Object) => {
        if (typeof v === 'boolean') {
          s.showActionButtonsNotification = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'combineNotifications', (v: Object) => {
        if (typeof v === 'boolean') {
          s.combineNotifications = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'playSoundOnComplete', (v: Object) => {
        if (typeof v === 'boolean') {
          s.playSoundOnComplete = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'vibrateOnComplete', (v: Object) => {
        if (typeof v === 'boolean') {
          s.vibrateOnComplete = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffExtraTypes', (v: Object) => {
        if (typeof v === 'string') {
          s.sniffExtraTypes = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'closeTabAfterCapture', (v: Object) => {
        if (typeof v === 'boolean') {
          s.closeTabAfterCapture = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'capturePageTitle', (v: Object) => {
        if (typeof v === 'boolean') {
          s.capturePageTitle = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'smartDownload', (v: Object) => {
        if (typeof v === 'boolean') {
          s.smartDownload = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'checkUpdatesOnStart', (v: Object) => {
        if (typeof v === 'boolean') {
          s.checkUpdatesOnStart = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'browserRealUa', (v: Object) => {
        if (typeof v === 'boolean') {
          s.browserRealUa = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'secureDns', (v: Object) => {
        if (typeof v === 'boolean') {
          s.secureDns = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'browserReturnChain', (v: Object) => {
        if (typeof v === 'boolean') {
          s.browserReturnChain = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'clearCacheOnExit', (v: Object) => {
        if (typeof v === 'boolean') {
          s.clearCacheOnExit = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'textReflow', (v: Object) => {
        if (typeof v === 'boolean') {
          s.textReflow = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'allowSelectionCopyPaste', (v: Object) => {
        if (typeof v === 'boolean') {
          s.allowSelectionCopyPaste = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'allowNewWindow', (v: Object) => {
        if (typeof v === 'boolean') {
          s.allowNewWindow = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'keepFolderStructure', (v: Object) => {
        if (typeof v === 'boolean') {
          s.keepFolderStructure = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'advanceDownloadMethod', (v: Object) => {
        if (typeof v === 'boolean') {
          s.advanceDownloadMethod = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoMoveOnComplete', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoMoveOnComplete = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoDownloadSubtitles', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoDownloadSubtitles = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'networkSwitchReconnect', (v: Object) => {
        if (typeof v === 'boolean') {
          s.networkSwitchReconnect = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'categorizeByType', (v: Object) => {
        if (typeof v === 'boolean') {
          s.categorizeByType = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoUnzipZip', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoUnzipZip = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'cosmeticFilterEnabled', (v: Object) => {
        if (typeof v === 'boolean') {
          s.cosmeticFilterEnabled = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'dataSaver', (v: Object) => {
        if (typeof v === 'boolean') {
          s.dataSaver = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'previewVideo', (v: Object) => {
        if (typeof v === 'boolean') {
          s.previewVideo = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'playVideoLandscape', (v: Object) => {
        if (typeof v === 'boolean') {
          s.playVideoLandscape = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'immersive', (v: Object) => {
        if (typeof v === 'boolean') {
          s.immersive = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'followLightSensor', (v: Object) => {
        if (typeof v === 'boolean') {
          s.followLightSensor = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffEarlyInject', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffEarlyInject = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffBodyMine', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffBodyMine = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffProbeOnEnqueue', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffProbeOnEnqueue = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffAdSourceBlock', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffAdSourceBlock = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'sniffMseHint', (v: Object) => {
        if (typeof v === 'boolean') {
          s.sniffMseHint = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'autoTranscodeMp4', (v: Object) => {
        if (typeof v === 'boolean') {
          s.autoTranscodeMp4 = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2Continue', (v: Object) => {
        if (typeof v === 'boolean') {
          s.aria2Continue = v as boolean;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'takeoverConcurrency', (v: Object) => {
        if (typeof v === 'number' && (v === 2 || v === 4 || v === 8 || v === 12)) {
          s.takeoverConcurrency = v as number;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'downloadDir', (v: Object) => {
        if (typeof v === 'string' && (v as string).trim().length > 0) {
          s.downloadDir = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'downloadLocation', (v: Object) => {
        if (typeof v === 'string' && v === 'public') {
          s.downloadLocation = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MaxConcurrent', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 1 ? 1 : ((v as number) > 10 ? 10 : v as number);
          s.aria2MaxConcurrent = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MaxConnectionPerServer', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 1 ? 1 : ((v as number) > 16 ? 16 : v as number);
          s.aria2MaxConnectionPerServer = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2Split', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 1 ? 1 : ((v as number) > 16 ? 16 : v as number);
          s.aria2Split = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MinSplitSizeMB', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 1 ? 1 : ((v as number) > 100 ? 100 : v as number);
          s.aria2MinSplitSizeMB = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MaxOverallDownloadLimitKBps', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 0 ? 0 : ((v as number) > 1000000 ? 1000000 : v as number);
          s.aria2MaxOverallDownloadLimitKBps = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MaxDownloadLimitKBps', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 0 ? 0 : ((v as number) > 1000000 ? 1000000 : v as number);
          s.aria2MaxDownloadLimitKBps = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2DiskCacheMB', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 0 ? 0 : ((v as number) > 64 ? 64 : v as number);
          s.aria2DiskCacheMB = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2ConnectTimeoutSec', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 10 ? 10 : ((v as number) > 300 ? 300 : v as number);
          s.aria2ConnectTimeoutSec = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2TimeoutSec', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 10 ? 10 : ((v as number) > 600 ? 600 : v as number);
          s.aria2TimeoutSec = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2MaxTries', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 0 ? 0 : ((v as number) > 20 ? 20 : v as number);
          s.aria2MaxTries = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2RetryWaitSec', (v: Object) => {
        if (typeof v === 'number' && Number.isFinite(v as number)) {
          const clamped: number = (v as number) < 0 ? 0 : ((v as number) > 60 ? 60 : v as number);
          s.aria2RetryWaitSec = clamped - clamped % 1;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2FileAllocation', (v: Object) => {
        if (typeof v === 'string' && (v === 'none' || v === 'prealloc' || v === 'falloc')) {
          s.aria2FileAllocation = v as string;
        }
      });
      SettingsBackup.applyIfPresent(obj, 'aria2UserAgent', (v: Object) => {
        if (typeof v === 'string' && (v as string).trim().length > 0) {
          s.aria2UserAgent = v as string;
        }
      });
      const customCosmeticRules: Object = obj['customCosmeticRules'];
      if (Array.isArray(customCosmeticRules)) {
        const filtered: string[] = (customCosmeticRules as Object[])
          .filter((item: Object): boolean => typeof item === 'string') as string[];
        if (filtered.length === (customCosmeticRules as Object[]).length) {
          s.customCosmeticRules = filtered;
        }
      }
      const whitelist: Object = obj['adblockWhitelist'];
      if (Array.isArray(whitelist)) {
        const cleaned: string[] = [];
        for (const item of whitelist as Object[]) {
          if (typeof item === 'string') {
            cleaned.push(item as string);
          }
        }
        s.adblockWhitelist = cleaned;
      }
      const siteLimits: Object = obj['siteSpeedLimits'];
      if (siteLimits !== null && typeof siteLimits === 'object' && !Array.isArray(siteLimits)) {
        const entries: string[] = [];
        for (const key of Object.keys(siteLimits as Record<string, Object>)) {
          if (key.trim().length === 0) {
            continue;
          }
          const value: Object = (siteLimits as Record<string, Object>)[key];
          if (typeof value !== 'number' || !Number.isFinite(value as number) ||
            (value as number) < 0) {
            continue;
          }
          entries.push(`${JSON.stringify(key)}:${JSON.stringify(value)}`);
        }
        s.siteSpeedLimits = JSON.parse(`{${entries.join(',')}}`) as Record<string, number>;
      }
      await s.save();
      return true;
    } catch (e) {
      logWarn(`恢复设置失败: ${(e as Error).message}`);
      try {
        SettingsBackup.applySnapshot(previous);
        await s.save();
      } catch (rollbackError) {
        logWarn(`回滚设置失败: ${(rollbackError as Error).message}`);
      }
      return false;
    }
  }

  /** 导出当前主题到 theme.idmtheme（JSON），返回路径 */
  static exportTheme(context: Context): string {
    const s: SettingsStore = SettingsStore.getInstance();
    const obj: Record<string, string> = {};
    obj['themeMode'] = s.themeMode;
    obj['accentColor'] = s.accentColor;
    obj['name'] = '1DM 主题';
    return MediaHelper.writeTextFile(context, 'theme.idmtheme', JSON.stringify(obj, null, 2));
  }

  /** 从 theme.idmtheme 导入主题，返回是否成功 */
  static async importTheme(context: Context): Promise<boolean> {
    try {
      const text: string = MediaHelper.readTextFile(context, 'theme.idmtheme');
      if (text.length === 0) {
        return false;
      }
      const obj = JSON.parse(text) as Record<string, Object>;
      if (obj === null || typeof obj !== 'object' || Array.isArray(obj)) {
        return false;
      }
      const mode: Object = obj['themeMode'];
      const accent: Object = obj['accentColor'];
      const modeOk: boolean = mode === 'light' || mode === 'dark' || mode === 'system';
      const accentOk: boolean = typeof accent === 'string' &&
        ((accent as string).length === 4 || (accent as string).length === 7 ||
          (accent as string).length === 9) &&
        new RegExp('^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').test(accent as string);
      if (!modeOk && !accentOk) {
        return false;
      }
      const s: SettingsStore = SettingsStore.getInstance();
      if (modeOk) {
        s.themeMode = mode as ThemeMode;
      }
      if (accentOk) {
        s.accentColor = accent as string;
      }
      await s.save();
      return true;
    } catch (e) {
      logWarn(`导入主题失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 快照值按当前字段类型取回（快照由 snapshotSettings 生成，类型与字段一致） */
  private static snapshotValue<T>(value: BackupValue, _current: T): T {
    return value as T;
  }

  /** 把快照写回设置单例（恢复失败时回滚用） */
  private static applySnapshot(snapshot: Record<string, BackupValue>): void {
    const s: SettingsStore = SettingsStore.getInstance();
    s.customUserAgent = snapshot['customUserAgent'] as string;
    s.desktopModeDefault = snapshot['desktopModeDefault'] as boolean;
    s.incognitoDefault = snapshot['incognitoDefault'] as boolean;
    s.savePasswords = snapshot['savePasswords'] as boolean;
    s.sniffEnabled = snapshot['sniffEnabled'] as boolean;
    s.cloudflareFix = snapshot['cloudflareFix'] as boolean;
    s.maxThreads = snapshot['maxThreads'] as number;
    s.maxParallelTasks = snapshot['maxParallelTasks'] as number;
    s.wifiOnly = SettingsBackup.snapshotValue(snapshot['wifiOnly'], s.wifiOnly);
    s.speedLimitKBps = snapshot['speedLimitKBps'] as number;
    s.siteSpeedLimits = snapshot['siteSpeedLimits'] as Record<string, number>;
    s.autoResumeOnStart = snapshot['autoResumeOnStart'] as boolean;
    s.backgroundKeepAlive = snapshot['backgroundKeepAlive'] as boolean;
    s.adblockEnabled = snapshot['adblockEnabled'] as boolean;
    s.blockPopups = snapshot['blockPopups'] as boolean;
    s.adblockWhitelist = SettingsBackup.snapshotValue(snapshot['adblockWhitelist'], s.adblockWhitelist);
    s.themeMode = SettingsBackup.snapshotValue(snapshot['themeMode'], s.themeMode);
    s.accentColor = SettingsBackup.snapshotValue(snapshot['accentColor'], s.accentColor);
    s.materialStrength = SettingsBackup.snapshotValue(snapshot['materialStrength'], s.materialStrength);
    s.clipboardCheck = snapshot['clipboardCheck'] as boolean;
    s.checkUpdatesOnStart = snapshot['checkUpdatesOnStart'] as boolean;
    s.searchEngineName = snapshot['searchEngineName'] as string;
    s.homepageUrl = snapshot['homepageUrl'] as string;
    s.searchSuggestions = snapshot['searchSuggestions'] as boolean;
    s.javascriptEnabled = snapshot['javascriptEnabled'] as boolean;
    s.imagesEnabled = snapshot['imagesEnabled'] as boolean;
    s.cookiesEnabled = snapshot['cookiesEnabled'] as boolean;
    s.textSizePercent = snapshot['textSizePercent'] as number;
    s.forceZoom = snapshot['forceZoom'] as boolean;
    s.webDarkMode = SettingsBackup.snapshotValue(snapshot['webDarkMode'], s.webDarkMode);
    s.doNotTrack = snapshot['doNotTrack'] as boolean;
    s.restoreTabsOnStart = snapshot['restoreTabsOnStart'] as boolean;
    s.bottomAddressBar = snapshot['bottomAddressBar'] as boolean;
    s.clearCookiesOnExit = snapshot['clearCookiesOnExit'] as boolean;
    s.clearHistoryOnExit = snapshot['clearHistoryOnExit'] as boolean;
    s.clearWebStorageOnExit = snapshot['clearWebStorageOnExit'] as boolean;
    s.autoRetry = snapshot['autoRetry'] as boolean;
    s.retryCount = snapshot['retryCount'] as number;
    s.retryIntervalSec = snapshot['retryIntervalSec'] as number;
    s.downloadTimeoutSec = snapshot['downloadTimeoutSec'] as number;
    s.deleteLinksAfterDays = snapshot['deleteLinksAfterDays'] as number;
    s.deleteOnlyFinished = snapshot['deleteOnlyFinished'] as boolean;
    s.notificationsEnabled = snapshot['notificationsEnabled'] as boolean;
    s.showPersistentNotification = snapshot['showPersistentNotification'] as boolean;
    s.showProgressbarNotification = snapshot['showProgressbarNotification'] as boolean;
    s.showActionButtonsNotification = snapshot['showActionButtonsNotification'] as boolean;
    s.combineNotifications = snapshot['combineNotifications'] as boolean;
    s.playSoundOnComplete = snapshot['playSoundOnComplete'] as boolean;
    s.vibrateOnComplete = snapshot['vibrateOnComplete'] as boolean;
    s.sniffExtraTypes = SettingsBackup.snapshotValue(snapshot['sniffExtraTypes'], s.sniffExtraTypes);
    s.closeTabAfterCapture = snapshot['closeTabAfterCapture'] as boolean;
    s.capturePageTitle = snapshot['capturePageTitle'] as boolean;
    s.smartDownload = snapshot['smartDownload'] as boolean;
    s.browserRealUa = snapshot['browserRealUa'] as boolean;
    s.secureDns = SettingsBackup.snapshotValue(snapshot['secureDns'], s.secureDns);
    s.browserReturnChain = SettingsBackup.snapshotValue(snapshot['browserReturnChain'], s.browserReturnChain);
    s.clearCacheOnExit = snapshot['clearCacheOnExit'] as boolean;
    s.textReflow = snapshot['textReflow'] as boolean;
    s.allowSelectionCopyPaste = snapshot['allowSelectionCopyPaste'] as boolean;
    s.allowNewWindow = snapshot['allowNewWindow'] as boolean;
    s.takeoverConcurrency = SettingsBackup.snapshotValue(snapshot['takeoverConcurrency'], s.takeoverConcurrency);
    s.downloadDir = snapshot['downloadDir'] as string;
    s.downloadLocation = SettingsBackup.snapshotValue(snapshot['downloadLocation'], s.downloadLocation);
    s.keepFolderStructure = snapshot['keepFolderStructure'] as boolean;
    s.advanceDownloadMethod = SettingsBackup.snapshotValue(snapshot['advanceDownloadMethod'], s.advanceDownloadMethod);
    s.autoMoveOnComplete = snapshot['autoMoveOnComplete'] as boolean;
    s.autoDownloadSubtitles = snapshot['autoDownloadSubtitles'] as boolean;
    s.networkSwitchReconnect = snapshot['networkSwitchReconnect'] as boolean;
    s.categorizeByType = snapshot['categorizeByType'] as boolean;
    s.autoUnzipZip = snapshot['autoUnzipZip'] as boolean;
    s.cosmeticFilterEnabled = snapshot['cosmeticFilterEnabled'] as boolean;
    s.customCosmeticRules = SettingsBackup.snapshotValue(snapshot['customCosmeticRules'], s.customCosmeticRules);
    s.dataSaver = snapshot['dataSaver'] as boolean;
    s.previewVideo = snapshot['previewVideo'] as boolean;
    s.playVideoLandscape = snapshot['playVideoLandscape'] as boolean;
    s.immersive = snapshot['immersive'] as boolean;
    s.followLightSensor = snapshot['followLightSensor'] as boolean;
    s.sniffEarlyInject = snapshot['sniffEarlyInject'] as boolean;
    s.sniffBodyMine = snapshot['sniffBodyMine'] as boolean;
    s.sniffProbeOnEnqueue = snapshot['sniffProbeOnEnqueue'] as boolean;
    s.sniffAdSourceBlock = snapshot['sniffAdSourceBlock'] as boolean;
    s.sniffMseHint = snapshot['sniffMseHint'] as boolean;
    s.autoTranscodeMp4 = snapshot['autoTranscodeMp4'] as boolean;
    s.aria2MaxConcurrent = snapshot['aria2MaxConcurrent'] as number;
    s.aria2MaxConnectionPerServer = snapshot['aria2MaxConnectionPerServer'] as number;
    s.aria2Split = snapshot['aria2Split'] as number;
    s.aria2MinSplitSizeMB = snapshot['aria2MinSplitSizeMB'] as number;
    s.aria2MaxOverallDownloadLimitKBps = snapshot['aria2MaxOverallDownloadLimitKBps'] as number;
    s.aria2MaxDownloadLimitKBps = snapshot['aria2MaxDownloadLimitKBps'] as number;
    s.aria2Continue = snapshot['aria2Continue'] as boolean;
    s.aria2FileAllocation = SettingsBackup.snapshotValue(snapshot['aria2FileAllocation'], s.aria2FileAllocation);
    s.aria2DiskCacheMB = snapshot['aria2DiskCacheMB'] as number;
    s.aria2UserAgent = snapshot['aria2UserAgent'] as string;
    s.aria2ConnectTimeoutSec = snapshot['aria2ConnectTimeoutSec'] as number;
    s.aria2TimeoutSec = snapshot['aria2TimeoutSec'] as number;
    s.aria2MaxTries = snapshot['aria2MaxTries'] as number;
    s.aria2RetryWaitSec = snapshot['aria2RetryWaitSec'] as number;
  }

  private static applyIfPresent<T>(
    obj: Record<string, Object>,
    key: string, apply: (v: T) => void): void {
    if (obj[key] !== undefined && obj[key] !== null) {
      apply(obj[key] as T);
    }
  }
}
