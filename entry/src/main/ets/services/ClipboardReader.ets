/**
 * r891：剪贴板读取统一走华为官方流程（《申请访问剪贴板权限》，
 * developer.huawei.com）：API 12 起 getData 受权限管控，无
 * ohos.permission.READ_PASTEBOARD 授权时读回空/undefined——这正是
 * r886 自动提示一直识别不到链接的根因（此前工程未声明该权限、
 * 也未向用户申请）。
 * 官方顺序：hasData → hasDataType(纯文本) → detectPatterns(URL)
 * 先判断剪贴板里确有链接，再 requestPermissionsFromUser 申请，
 * 授权后 getData 读文本。无链接不弹权限窗；同一 changeCount
 * 被拒后不重复弹（换了复制内容才再申请）。
 */
import pasteboard from '@ohos.pasteboard';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';
import common from '@ohos.app.ability.common';
import preferences from '@ohos.data.preferences';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME: string = 'onedm_clipboard_prompt';
const KEY_PROMPTED_COUNT: string = 'perm_prompted_change_count';

export class ClipboardReader {
  /** 读剪贴板纯文本（确有链接才申请权限）；无数据/无链接/未授权回 '' */
  static async readLinkText(context: common.UIAbilityContext): Promise<string> {
    const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    let hasData: boolean = false;
    try {
      hasData = await board.hasData();
    } catch (e) {
      logWarn(`[r891] clipboard hasData failed: ${(e as Error).message}`);
      return '';
    }
    if (!hasData) {
      logInfo('[r891] clipboard empty');
      return '';
    }
    let hasText: boolean = false;
    try {
      hasText = board.hasDataType(pasteboard.MIMETYPE_TEXT_PLAIN);
    } catch (e) {
      hasText = false;
    }
    if (!hasText) {
      logInfo('[r891] clipboard no plain text');
      return '';
    }
    // 官方口径：申请权限前先 detectPatterns 判断是否所需内容，
    // 无 URL 不弹权限窗（FTP 链接 detectPatterns 不认，靠已授权直读兜底）
    let hasUrl: boolean = false;
    try {
      const found: pasteboard.Pattern[] =
        await board.detectPatterns([pasteboard.Pattern.URL]);
      hasUrl = found.includes(pasteboard.Pattern.URL);
    } catch (e) {
      logWarn(`[r891] clipboard detectPatterns failed: ${(e as Error).message}`);
    }
    const granted: boolean = await ClipboardReader.ensurePermission(context, board, hasUrl);
    if (!granted) {
      logInfo(`[r891] clipboard permission not granted hasUrl=${hasUrl}`);
      return '';
    }
    try {
      const data: pasteboard.PasteData = await board.getData();
      const rawText: string | undefined = data.getPrimaryText();
      const text: string = rawText ?? '';
      logInfo(`[r891] clipboard read ok len=${text.length} hasUrl=${hasUrl}`);
      return text;
    } catch (e) {
      logWarn(`[r891] clipboard getData failed: ${(e as Error).message}`);
      return '';
    }
  }

  /** 已授权直通；未授权且确有 URL 时弹窗申请（同一 changeCount 只弹一次） */
  private static async ensurePermission(context: common.UIAbilityContext,
    board: pasteboard.SystemPasteboard, hasUrl: boolean): Promise<boolean> {
    try {
      const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const tokenId: number = context.applicationInfo.accessTokenId;
      const status: abilityAccessCtrl.GrantStatus = atm.checkAccessTokenSync(
        tokenId, 'ohos.permission.READ_PASTEBOARD');
      if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        return true;
      }
      if (!hasUrl) {
        return false;
      }
      let changeCount: number = -1;
      try {
        changeCount = board.getChangeCount();
      } catch (e) {
        changeCount = -1;
      }
      const prefs: preferences.Preferences =
        await preferences.getPreferences(context, PREFS_NAME);
      const prompted: preferences.ValueType = await prefs.get(KEY_PROMPTED_COUNT, -2);
      if (typeof prompted === 'number' && prompted === changeCount && changeCount >= 0) {
        logInfo('[r891] clipboard permission already prompted for this content, skip');
        return false;
      }
      await prefs.put(KEY_PROMPTED_COUNT, changeCount);
      await prefs.flush();
      const res = await atm.requestPermissionsFromUser(context,
          ['ohos.permission.READ_PASTEBOARD']);
      const ok: boolean = res.authResults.length > 0 && res.authResults[0] === 0;
      logInfo(`[r891] clipboard permission request granted=${ok} ` +
        `results=${res.authResults.join(',')}`);
      return ok;
    } catch (e) {
      logWarn(`[r891] clipboard permission failed: ${(e as Error).message}`);
      return false;
    }
  }
}
