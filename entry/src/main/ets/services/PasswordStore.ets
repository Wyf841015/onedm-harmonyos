/**
 * 密码保存（原创实现）
 * 对应原 1DM 的 SavedPasswords：浏览器里登录过的账号密码，加密存起来，
 * 下次打开同一网站时自动填。密码用 AES-128-CBC 加密，密钥随机生成后存在应用私有偏好里，
 * 每条密码用独立的随机 IV。
 */
import preferences from '@ohos.data.preferences';
import cryptoFramework from '@ohos.security.cryptoFramework';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_passwords';

/** 存盘用的密码条目（JSON 序列化格式） */
interface StoredPasswordEntry {
  host: string;
  username: string;
  passwordEnc: string;
  ivHex: string;
}

/** 一条保存的密码 */
export class SavedPassword {
  host: string = '';
  username: string = '';
  /** 加密后的密码（Base64） */
  passwordEnc: string = '';
  /** 加密 IV（十六进制） */
  ivHex: string = '';

  constructor(host: string, username: string, passwordEnc: string, ivHex: string) {
    this.host = host;
    this.username = username;
    this.passwordEnc = passwordEnc;
    this.ivHex = ivHex;
  }
}

export class PasswordStore {
  private static instance: PasswordStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private entries: SavedPassword[] = [];
  private keyBytes: Uint8Array | null = null;
  // r692子任务C C-H25：共享初始化任务，区分加载中与加载成功
  private initPromise: Promise<void> | null = null;
  private loaded: boolean = false;
  // r751：写操作串行队列尾（保存/删除排队执行，避免并发改 entries
  // 后落盘顺序与内存不一致）；失败不毒化队列，调用方仍收到原错误
  private mutationTail: Promise<void> = Promise.resolve();

  static getInstance(): PasswordStore {
    if (!PasswordStore.instance) {
      PasswordStore.instance = new PasswordStore();
    }
    return PasswordStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.loaded) {
      return;
    }
    // r692子任务C C-H25：并发调用等待同一任务，失败后允许重试
    if (this.initPromise !== null) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.load(context);
    try {
      await this.initPromise;
    } finally {
      this.initPromise = null;
    }
  }

  // r692子任务C C-H26：密钥与密码条目全部读取校验成功后统一提交
  private async load(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const keyB64: string = (await prefs.get('enc_key', '')) as string;
      const text: string = (await prefs.get('entries', '[]')) as string;
      if (typeof keyB64 !== 'string' || typeof text !== 'string') {
        throw new Error('密码存储键类型异常');
      }
      const arr: Array<StoredPasswordEntry | null> = JSON.parse(text) as Array<StoredPasswordEntry | null>;
      if (!Array.isArray(arr)) {
        throw new Error('密码条目不是数组');
      }
      const entries: SavedPassword[] = [];
      for (const o of arr) {
        if (o === null || typeof o !== 'object' || Array.isArray(o) ||
          typeof o.host !== 'string' || typeof o.username !== 'string' ||
          typeof o.passwordEnc !== 'string' || typeof o.ivHex !== 'string') {
          throw new Error('密码条目格式异常');
        }
        entries.push(new SavedPassword(o.host, o.username, o.passwordEnc, o.ivHex));
      }

      let keyBytes: Uint8Array;
      if (keyB64.length > 0) {
        keyBytes = new Uint8Array(new util.Base64Helper().decodeSync(keyB64));
        if (keyBytes.byteLength !== 16) {
          throw new Error('密码密钥长度异常');
        }
      } else {
        // r751：enc_key 键存在但值为空（曾写入/被清）时禁止生成新密钥
        // 覆盖，否则存量密文再也解不开
        if (await prefs.has('enc_key')) {
          throw new Error('已有密码密钥为空，禁止覆盖');
        }
        if (entries.length > 0) {
          throw new Error('已有密码条目但密钥缺失');
        }
        const random: cryptoFramework.DataBlob =
          await cryptoFramework.createRandom().generateRandom(16);
        keyBytes = new Uint8Array(random.data);
        await prefs.put('enc_key', new util.Base64Helper().encodeToStringSync(keyBytes));
        await prefs.flush();
      }
      this.entries = entries;
      this.keyBytes = keyBytes;
      this.prefs = prefs;
      this.loaded = true;
    } catch (e) {
      logWarn(`PasswordStore 初始化失败: ${(e as Error).message}`);
      return;
    }
    logInfo(`PasswordStore 初始化完成，已存 ${this.entries.length} 条密码`);
  }

  private async saveEntries(): Promise<void> {
    // r692子任务C C-H26：读取失败时禁止覆盖存量密码
    if (!this.loaded || !this.prefs) {
      return;
    }
    const arr: StoredPasswordEntry[] = [];
    for (const e of this.entries) {
      const item: StoredPasswordEntry = {
        host: e.host, username: e.username, passwordEnc: e.passwordEnc, ivHex: e.ivHex
      };
      arr.push(item);
    }
    await this.prefs.put('entries', JSON.stringify(arr));
    await this.prefs.flush();
  }

  // r751：把一次写操作接到串行队列尾，返回该操作自身的 Promise
  private enqueueMutation(op: () => Promise<void>): Promise<void> {
    const run: Promise<void> = this.mutationTail.then(op);
    this.mutationTail = run.catch(() => {
      // 队列尾吞掉错误保证后续操作继续，run 本身仍向调用方抛错
    });
    return run;
  }

  /** 保存/更新一条密码（r751：经串行队列执行） */
  async savePassword(host: string, username: string, password: string): Promise<void> {
    await this.enqueueMutation(() => this.savePasswordInternal(host, username, password));
  }

  private async savePasswordInternal(host: string, username: string, password: string): Promise<void> {
    // r692子任务C C-H25/C-H26：等待初始化成功后才允许修改密码
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    if (!this.keyBytes) {
      return;
    }
    const iv: Uint8Array = new Uint8Array(
      (await cryptoFramework.createRandom().generateRandom(16)).data);
    const symKey = await cryptoFramework.createSymKeyGenerator('AES128')
      .convertKey({ data: this.keyBytes } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher('AES128|CBC|PKCS7');
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, symKey, ivParams);
    const plain: Uint8Array = new util.TextEncoder().encodeInto(password);
    const out = await cipher.doFinal({ data: plain } as cryptoFramework.DataBlob);
    const encB64: string = new util.Base64Helper().encodeToStringSync(new Uint8Array(out.data));
    const ivHex: string = PasswordStore.bytesToHex(iv);
    const idx: number = this.entries.findIndex((e) => e.host === host && e.username === username);
    if (idx >= 0) {
      this.entries[idx].passwordEnc = encB64;
      this.entries[idx].ivHex = ivHex;
    } else {
      this.entries.push(new SavedPassword(host, username, encB64, ivHex));
    }
    await this.saveEntries();
  }

  /** 取某站某账号的明文密码（没有返回空） */
  async getPassword(host: string, username: string): Promise<string> {
    // r692子任务C C-H25/C-H26：等待初始化，未成功加载时不读取密码
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return '';
    }
    const entry: SavedPassword | undefined =
      this.entries.find((e) => e.host === host && e.username === username);
    if (!entry || !this.keyBytes) {
      return '';
    }
    try {
      const iv: Uint8Array = PasswordStore.hexToBytes(entry.ivHex);
      const symKey = await cryptoFramework.createSymKeyGenerator('AES128')
        .convertKey({ data: this.keyBytes } as cryptoFramework.DataBlob);
      const cipher = cryptoFramework.createCipher('AES128|CBC|PKCS7');
      const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
      await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
      const enc: Uint8Array = new Uint8Array(new util.Base64Helper().decodeSync(entry.passwordEnc));
      const out = await cipher.doFinal({ data: enc } as cryptoFramework.DataBlob);
      return new util.TextDecoder().decodeToString(new Uint8Array(out.data));
    } catch (e) {
      logWarn(`密码解密失败: ${(e as Error).message}`);
      return '';
    }
  }

  /** 某站保存过的所有账号名 */
  getUsernames(host: string): string[] {
    return this.entries.filter((e) => e.host === host).map((e) => e.username);
  }

  /** 某站是否保存过密码 */
  hasPassword(host: string, username: string): boolean {
    return this.entries.some((e) => e.host === host && e.username === username);
  }

  /** 删除一条密码（r751：经串行队列执行） */
  async deletePassword(host: string, username: string): Promise<void> {
    await this.enqueueMutation(() => this.deletePasswordInternal(host, username));
  }

  private async deletePasswordInternal(host: string, username: string): Promise<void> {
    // r692子任务C C-H25/C-H26：等待初始化成功后才允许删除密码
    if (!this.loaded && this.initPromise !== null) {
      await this.initPromise;
    }
    if (!this.loaded) {
      return;
    }
    this.entries = this.entries.filter((e) => !(e.host === host && e.username === username));
    await this.saveEntries();
  }

  getAllEntries(): SavedPassword[] {
    return this.entries.slice();
  }

  private static bytesToHex(bytes: Uint8Array): string {
    let hex = '';
    for (let i = 0; i < bytes.length; i++) {
      hex += bytes[i].toString(16).padStart(2, '0');
    }
    return hex;
  }

  private static hexToBytes(hex: string): Uint8Array {
    const clean: string = hex.replace(/^0x/, '');
    const len: number = Math.floor(clean.length / 2);
    const out: Uint8Array = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
    }
    return out;
  }
}
