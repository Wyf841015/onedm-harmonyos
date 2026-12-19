/**
 * Google Drive 文件夹下载（原创实现）
 * 对应原 1DM 18.0 新增的 Google Drive 文件夹下载：Web OAuth 授权 + Drive REST API。
 * 原版用自己的 OAuth 客户端；鸿蒙无 GMS，授权流程走浏览器：
 * 用户在 Google Cloud Console 建一个“桌面应用”OAuth 客户端，把 Client ID 填进来，
 * 点“授权”后在浏览器里登录 Google 并复制授权码回来，换 access_token 后即可浏览文件夹并下载。
 * 授权码流程用 PKCE（不用 client_secret），redirect_uri 用 http://127.0.0.1:8080，
 * 授权后谷歌会跳到这个地址，地址栏里的 code 参数就是授权码，复制回来粘贴即可。
 */
import http from '@ohos.net.http';
import cryptoFramework from '@ohos.security.cryptoFramework';
import util from '@ohos.util';
import { SettingsStore } from './SettingsStore';
import { logInfo, logWarn } from '../utils/Logger';

/** Drive 里的一个文件/文件夹 */
export class DriveFile {
  id: string = '';
  name: string = '';
  mimeType: string = '';
  size: number = -1;
  isFolder: boolean = false;

  constructor(id: string, name: string, mimeType: string, size: number) {
    this.id = id;
    this.name = name;
    this.mimeType = mimeType;
    this.size = size;
    this.isFolder = mimeType === 'application/vnd.google-apps.folder';
  }
}

/** Drive files.list 响应里单个文件的 JSON 形（size 是字符串数字） */
interface DriveFileJson {
  id?: string;
  name?: string;
  mimeType?: string;
  size?: string;
}

/** Drive files.list 响应形（r751 分页：nextPageToken 为空即最后一页） */
interface DriveListResponse {
  files?: DriveFileJson[];
  nextPageToken?: string;
}

const AUTH_URL = 'https://accounts.google.com/o/oauth2/v2/auth';
const TOKEN_URL = 'https://oauth2.googleapis.com/token';
const FILES_URL = 'https://www.googleapis.com/drive/v3/files';
const REDIRECT_URI = 'http://127.0.0.1:8080';
const SCOPE = 'https://www.googleapis.com/auth/drive.readonly';

export class DriveClient {
  private static instance: DriveClient | null = null;
  /**
   * r751（审查表 DriveClient:98 ✅）：授权代次。每次新授权/退出登录自增；
   * 异步换令牌/刷新回来时若代次已变（期间换了账号或已退出），响应直接
   * 丢弃，旧账号的令牌绝不写回设置。
   */
  private static authGeneration: number = 0;

  static getInstance(): DriveClient {
    if (!DriveClient.instance) {
      DriveClient.instance = new DriveClient();
    }
    return DriveClient.instance;
  }

  /** 生成 PKCE code_verifier（43-128 位 URL 安全随机串） */
  static async generateCodeVerifier(): Promise<string> {
    const random: cryptoFramework.DataBlob =
      await cryptoFramework.createRandom().generateRandom(32);
    return DriveClient.base64UrlEncode(new Uint8Array(random.data));
  }

  /** code_challenge = base64url(SHA256(code_verifier)) */
  static async generateCodeChallenge(verifier: string): Promise<string> {
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: new util.TextEncoder().encodeInto(verifier) });
    const digest = await md.digest();
    return DriveClient.base64UrlEncode(new Uint8Array(digest.data));
  }

  /** 拼授权地址（在浏览器里打开） */
  static buildAuthUrl(clientId: string, codeChallenge: string): string {
    const params: string = [
      `client_id=${encodeURIComponent(clientId)}`,
      `redirect_uri=${encodeURIComponent(REDIRECT_URI)}`,
      'response_type=code',
      `scope=${encodeURIComponent(SCOPE)}`,
      `code_challenge=${codeChallenge}`,
      'code_challenge_method=S256',
      'access_type=offline',
      'prompt=consent'
    ].join('&');
    return `${AUTH_URL}?${params}`;
  }

  /**
   * 用授权码换 access_token + refresh_token（保存到设置里）。
   * r751（审查表 DriveClient:98 ✅）：refresh_token 无条件覆写——重新授权
   * 没返回 refresh_token 时清掉旧的，切换账号后不会再刷出旧账号权限；
   * 同时把 clientId 一并绑定保存，刷新时核对（见 refreshAccessToken）。
   * 授权代次在发请求前自增并捕获，响应回来代次已变则丢弃。
   */
  static async exchangeCode(clientId: string, code: string, codeVerifier: string): Promise<boolean> {
    const generation: number = ++DriveClient.authGeneration;
    const body: string = [
      'grant_type=authorization_code',
      `code=${encodeURIComponent(code)}`,
      `redirect_uri=${encodeURIComponent(REDIRECT_URI)}`,
      `client_id=${encodeURIComponent(clientId)}`,
      `code_verifier=${encodeURIComponent(codeVerifier)}`
    ].join('&');
    try {
      const resp = await DriveClient.postForm(TOKEN_URL, body);
      if (DriveClient.authGeneration !== generation) {
        logWarn('Drive 授权响应已过期，丢弃');
        return false;
      }
      const accessToken: string = (resp.access_token ?? '') as string;
      const refreshToken: string = (resp.refresh_token ?? '') as string;
      if (accessToken.length === 0) {
        logWarn('Drive 授权失败：未拿到 access_token');
        return false;
      }
      const settings: SettingsStore = SettingsStore.getInstance();
      settings.driveAccessToken = accessToken;
      // 无条件覆写（含空串清旧）：令牌只属于本次授权主体
      settings.driveRefreshToken = refreshToken;
      settings.driveClientId = clientId.trim();
      await settings.save();
      if (DriveClient.authGeneration === generation) {
        logInfo('Drive 授权成功');
      }
      return DriveClient.authGeneration === generation;
    } catch (e) {
      logWarn(`Drive 授权失败: ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * 用 refresh_token 换新的 access_token。
   * r751（审查表 DriveClient:98 ✅）：发请求前捕获代次/refresh_token；
   * 响应回来逐项核对代次未变、保存的 refresh_token 未被换掉、保存的
   * clientId 与本次一致，任一对不上说明授权主体已变，响应丢弃不写回。
   * 旧版授权没绑 clientId（driveClientId 为空）时核对必然失败，须重新授权。
   */
  static async refreshAccessToken(clientId: string): Promise<boolean> {
    const generation: number = DriveClient.authGeneration;
    const settings: SettingsStore = SettingsStore.getInstance();
    const refreshToken: string = settings.driveRefreshToken;
    if (refreshToken.length === 0) {
      return false;
    }
    const body: string = [
      'grant_type=refresh_token',
      `refresh_token=${encodeURIComponent(refreshToken)}`,
      `client_id=${encodeURIComponent(clientId)}`
    ].join('&');
    try {
      const resp = await DriveClient.postForm(TOKEN_URL, body);
      if (DriveClient.authGeneration !== generation ||
        settings.driveRefreshToken !== refreshToken ||
        settings.driveClientId.trim() !== clientId.trim()) {
        logWarn('Drive 刷新令牌响应已过期，丢弃');
        return false;
      }
      const accessToken: string = (resp.access_token ?? '') as string;
      if (accessToken.length === 0) {
        return false;
      }
      settings.driveAccessToken = accessToken;
      await settings.save();
      return DriveClient.authGeneration === generation &&
        settings.driveRefreshToken === refreshToken &&
        settings.driveClientId.trim() === clientId.trim();
    } catch (e) {
      logWarn(`Drive 刷新令牌失败: ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * 列出某文件夹里的全部文件（folderId 为空 = 根目录 "root"）。
   * r751（审查表 DriveClient:141 ✅）：fields 带 nextPageToken 循环翻页
   * （pageSize=1000）直至无下一页；nextPageToken 重复或超过 1000 页
   * 直接抛错中止，绝不静默漏文件冒充完整列表。
   */
  static async listFolder(accessToken: string, folderId: string): Promise<DriveFile[]> {
    const parent: string = folderId.length > 0 ? folderId : 'root';
    const q: string = `'${parent}' in parents and trashed = false`;
    const baseUrl: string = `${FILES_URL}?q=${encodeURIComponent(q)}` +
      '&fields=nextPageToken,files(id,name,mimeType,size)&pageSize=1000&orderBy=folder,name';
    const all: DriveFile[] = [];
    const seenPageTokens: Set<string> = new Set<string>();
    const maxPages: number = 1000;
    let pageToken: string = '';
    for (let page: number = 0; page < maxPages; page++) {
      const url: string = pageToken.length > 0 ?
        `${baseUrl}&pageToken=${encodeURIComponent(pageToken)}` : baseUrl;
      const request: http.HttpRequest = http.createHttp();
      try {
        const response: http.HttpResponse = await request.request(url, {
          method: http.RequestMethod.GET,
          header: { 'Authorization': `Bearer ${accessToken}` },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 30000
        });
        if (response.responseCode !== 200) {
          throw new Error(`HTTP ${response.responseCode}`);
        }
        const obj = JSON.parse(response.result as string) as DriveListResponse;
        const files: DriveFileJson[] = obj.files ?? [];
        for (const f of files) {
          all.push(new DriveFile(
            (f.id ?? '') as string,
            (f.name ?? '') as string,
            (f.mimeType ?? '') as string,
            f.size ? parseInt(f.size as string, 10) : -1));
        }
        const nextPageToken: string = (obj.nextPageToken ?? '') as string;
        if (nextPageToken.length === 0) {
          return all;
        }
        if (seenPageTokens.has(nextPageToken)) {
          throw new Error('Drive 分页 nextPageToken 重复，已中止');
        }
        seenPageTokens.add(nextPageToken);
        pageToken = nextPageToken;
      } finally {
        request.destroy();
      }
    }
    throw new Error(`Drive 分页超过 ${maxPages} 页，已中止`);
  }

  /** 某文件的下载地址（Drive REST API alt=media） */
  static downloadUrl(fileId: string): string {
    return `${FILES_URL}/${fileId}?alt=media`;
  }

  /** 清除已保存的 Drive 授权（代次自增，在途的换令牌/刷新响应回来会被丢弃） */
  static async clearAuth(): Promise<void> {
    DriveClient.authGeneration++;
    const settings: SettingsStore = SettingsStore.getInstance();
    settings.driveAccessToken = '';
    settings.driveRefreshToken = '';
    await settings.save();
  }

  /** POST 表单，返回解析后的 JSON */
  private static async postForm(url: string, body: string): Promise<Record<string, string>> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.POST,
        header: { 'Content-Type': 'application/x-www-form-urlencoded' },
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}: ${response.result as string}`);
      }
      return JSON.parse(response.result as string) as Record<string, string>;
    } finally {
      request.destroy();
    }
  }

  /** base64url 编码（+ → -，/ → _，去掉末尾 =） */
  private static base64UrlEncode(bytes: Uint8Array): string {
    const b64: string = new util.Base64Helper().encodeToStringSync(bytes);
    return b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }
}
