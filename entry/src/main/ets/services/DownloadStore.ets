/**
 * 下载任务持久化（原创实现）
 * 基于 @ohos.data.relationalStore（SQLite），复刻原 1DM 的 downloads / threads 两张表结构，
 * 按鸿蒙 API 重新设计。任务与分段信息全部落库，应用重启后可恢复断点。
 * 任务除了 URL/文件名，还存 Referer、Cookie、原请求头、清单正文（1DM 的做法），
 * 下载时这套身份信息一起发给 CDN。
 *
 * 3.1.80 起：
 * - 新增 etag / last_modified 列，续传时做 If-Range 一致性校验；
 * - getAllTasks 默认不读 playlist_text（清单正文可能几百 KB/条，几十条任务就是几十 MB），
 *   需要时用 getTaskById 单独查，DownloadEngine 在启动 HLS 任务前会按需补读。
 */
import relationalStore from '@ohos.data.relationalStore';
import { DownloadTaskInfo, SegmentInfo, SegmentStatus, TaskStatus } from '../models/DownloadTask';
import { logError, logInfo } from '../utils/Logger';

const DB_NAME = 'onedm_lite.db';
const TABLE_TASK = 'downloads';
const TABLE_SEGMENT = 'segments';

const CREATE_TASK_TABLE: string =
  'CREATE TABLE IF NOT EXISTS downloads (' +
  'id TEXT PRIMARY KEY, url TEXT, file_name TEXT, file_path TEXT, ' +
  'total_size INTEGER, downloaded_size INTEGER, status INTEGER, speed INTEGER, ' +
  'created_at INTEGER, error_message TEXT, is_m3u8 INTEGER, is_m3u8_encrypted INTEGER, ' +
  'm3u8_key_hex TEXT, m3u8_iv_hex TEXT, fail_count INTEGER, referer TEXT, ' +
  'cookies TEXT, additional_headers TEXT, playlist_text TEXT, transcode_error TEXT, ' +
  'etag TEXT, last_modified TEXT, hls_done_segments INTEGER, ' +
  'hls_playlist_key TEXT, hls_bytes_done INTEGER, hls_total_segments INTEGER, ' +
  'speed_limit_kb INTEGER, scheduled_at INTEGER, audio_url TEXT, ' +
  "mirror_urls TEXT DEFAULT '[]', priority INTEGER DEFAULT 0, " +
  "artifact_paths TEXT DEFAULT '[]', quality_key TEXT DEFAULT '', " +
  'quality_bandwidth INTEGER DEFAULT 0, quality_height INTEGER DEFAULT 0, ' +
  "web_page_source_url TEXT DEFAULT '')";

const CREATE_SEGMENT_TABLE: string =
  'CREATE TABLE IF NOT EXISTS segments (' +
  'task_id TEXT, seg_index INTEGER, start_pos INTEGER, end_pos INTEGER, ' +
  'downloaded INTEGER, status INTEGER, fail_count INTEGER, ' +
  'PRIMARY KEY (task_id, seg_index))';

/** 分段表按 task_id 查得最多，补一条索引（老库上重复执行会报错，忽略即可） */
const CREATE_SEGMENT_INDEX: string =
  'CREATE INDEX IF NOT EXISTS idx_segments_task ON segments (task_id)';

/**
 * 列顺序即映射顺序。playlist_text 故意放在最后：
 * 列表查询用 LITE 列表（不含它），前 21 列下标完全一致，映射代码只差一个开关。
 * r392：hls_total_segments 追加在两个列表的末尾（全量下标 25 / LITE 下标 24），
 * 既有下标一个不动；映射时按列名取下标读它（见 taskFromRow）。
 * r491：speed_limit_kb / scheduled_at 同法追加在两份列表最末（在
 * hls_total_segments 之后），映射同样按列名读，老库缺列按未设置处理。
 */
const TASK_COLUMNS: string[] = ['id', 'url', 'file_name', 'file_path', 'total_size',
  'downloaded_size', 'status', 'speed', 'created_at', 'error_message',
  'is_m3u8', 'is_m3u8_encrypted', 'm3u8_key_hex', 'm3u8_iv_hex', 'fail_count', 'referer',
  'cookies', 'additional_headers', 'transcode_error', 'etag', 'last_modified',
  'hls_done_segments', 'hls_playlist_key', 'hls_bytes_done', 'playlist_text',
  'hls_total_segments', 'speed_limit_kb', 'scheduled_at', 'audio_url',
  'mirror_urls', 'priority', 'artifact_paths', 'quality_key',
  'quality_bandwidth', 'quality_height', 'web_page_source_url'];

const TASK_COLUMNS_LITE: string[] = ['id', 'url', 'file_name', 'file_path', 'total_size',
  'downloaded_size', 'status', 'speed', 'created_at', 'error_message',
  'is_m3u8', 'is_m3u8_encrypted', 'm3u8_key_hex', 'm3u8_iv_hex', 'fail_count', 'referer',
  'cookies', 'additional_headers', 'transcode_error', 'etag', 'last_modified',
  'hls_done_segments', 'hls_playlist_key', 'hls_bytes_done', 'hls_total_segments',
  'speed_limit_kb', 'scheduled_at', 'audio_url', 'mirror_urls', 'priority',
  'artifact_paths', 'quality_key', 'quality_bandwidth', 'quality_height', 'web_page_source_url'];

export class DownloadStore {
  private static instance: DownloadStore | null = null;
  private rdbStore: relationalStore.RdbStore | null = null;
  /** 正在进行的初始化（并发 init 共用同一个；成功/失败后都清空，失败可重试） */
  private initPromise: Promise<void> | undefined = undefined;
  /** 每个任务的写队列尾：同一任务的落库严格按调用顺序执行，旧进度不会盖掉新状态 */
  private taskWriteTails: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /** 全局写队列尾：所有任务的写也串行，避免事务互相嵌套/交错 */
  private globalWriteTail: Promise<void> = Promise.resolve();

  static getInstance(): DownloadStore {
    if (!DownloadStore.instance) {
      DownloadStore.instance = new DownloadStore();
    }
    return DownloadStore.instance;
  }

  /**
   * 把一次落库排进写队列：等全局上一笔、且本任务上一笔都完成后再执行。
   * 返回的 Promise 带真实成败给调用方；队列尾本身吞掉异常，
   * 一笔写失败不会毒死后续所有写入。队列排空后清掉 Map 条目防泄漏。
   */
  private enqueueTaskWrite(taskId: string, write: () => Promise<void>): Promise<void> {
    const previous: Promise<void> = this.taskWriteTails.get(taskId) ?? Promise.resolve();
    const result: Promise<void> = this.globalWriteTail.then(() => previous.then(write));
    const tail: Promise<void> = result.catch(() => undefined);
    this.taskWriteTails.set(taskId, tail);
    this.globalWriteTail = tail;
    tail.then(() => {
      if (this.taskWriteTails.get(taskId) === tail) {
        this.taskWriteTails.delete(taskId);
      }
    });
    return result;
  }

  /** 初始化数据库（应用启动时调用一次；并发调用共用同一次初始化） */
  async init(context: Context): Promise<void> {
    if (this.rdbStore) {
      return;
    }
    if (this.initPromise !== undefined) {
      await this.initPromise;
      return;
    }
    this.initPromise = this.initOnce(context);
    try {
      await this.initPromise;
    } finally {
      // 成功后靠 rdbStore 判重；失败后清掉，允许下次 init 重试
      this.initPromise = undefined;
    }
  }

  private async initOnce(context: Context): Promise<void> {
    const config: relationalStore.StoreConfig = {
      name: DB_NAME,
      securityLevel: relationalStore.SecurityLevel.S1
    };
    const store: relationalStore.RdbStore = await relationalStore.getRdbStore(context, config);
    await store.executeSql(CREATE_TASK_TABLE);
    await store.executeSql(CREATE_SEGMENT_TABLE);
    // 老库升级：先查现有列，只补缺的（不再靠“列已存在就报错忽略”猜，
    // 补列真失败时把错误抛出去，而不是带着缺列的库继续跑到查询才炸）
    const addedColumns: string[] = ['referer TEXT', 'cookies TEXT', 'additional_headers TEXT',
      'playlist_text TEXT', 'transcode_error TEXT', 'etag TEXT', 'last_modified TEXT',
      'hls_done_segments INTEGER', 'hls_playlist_key TEXT', 'hls_bytes_done INTEGER',
      'hls_total_segments INTEGER', 'speed_limit_kb INTEGER', 'scheduled_at INTEGER',
      'audio_url TEXT', "mirror_urls TEXT DEFAULT '[]'",
      'priority INTEGER DEFAULT 0', "artifact_paths TEXT DEFAULT '[]'",
      "quality_key TEXT DEFAULT ''", 'quality_bandwidth INTEGER DEFAULT 0',
      'quality_height INTEGER DEFAULT 0',
      "web_page_source_url TEXT DEFAULT ''"];
    const existingColumns: Set<string> = new Set<string>();
    const pragmaSet: relationalStore.ResultSet =
      await store.querySql('PRAGMA table_info(downloads)');
    try {
      const nameCol: number = pragmaSet.getColumnIndex('name');
      while (pragmaSet.goToNextRow()) {
        existingColumns.add(pragmaSet.getString(nameCol));
      }
    } finally {
      pragmaSet.close();
    }
    for (const col of addedColumns) {
      const colName: string = col.split(' ')[0];
      if (existingColumns.has(colName)) {
        continue;
      }
      try {
        await store.executeSql(`ALTER TABLE downloads ADD COLUMN ${col}`);
      } catch (e) {
        logError(`DownloadStore 补列 ${colName} 失败: ${String(e)}`);
        throw new Error(`DownloadStore 补列 ${colName} 失败: ${String(e)}`);
      }
    }
    try {
      await store.executeSql(CREATE_SEGMENT_INDEX);
    } catch (e) {
      logError(`DownloadStore 创建分段索引失败: ${String(e)}`);
      throw new Error(`DownloadStore 创建分段索引失败: ${String(e)}`);
    }
    // 全部就绪后才发布实例：初始化中途失败时 checkInit 仍报未初始化，
    // 不会让并发调用方拿到一个没建好表的库
    this.rdbStore = store;
    logInfo('DownloadStore 初始化完成');
  }

  private checkInit(): relationalStore.RdbStore {
    if (!this.rdbStore) {
      throw new Error('DownloadStore 未初始化，请先调用 init()');
    }
    return this.rdbStore;
  }

  // ---------------- 任务 ----------------

  private static taskValues(task: DownloadTaskInfo, includePlaylist: boolean): relationalStore.ValuesBucket {
    const values: relationalStore.ValuesBucket = {
      file_name: task.fileName,
      file_path: task.filePath,
      total_size: task.totalSize,
      downloaded_size: task.downloadedSize,
      status: task.status,
      speed: task.speed,
      error_message: task.errorMessage,
      is_m3u8: task.isM3u8 ? 1 : 0,
      is_m3u8_encrypted: task.isM3u8Encrypted ? 1 : 0,
      m3u8_key_hex: task.m3u8KeyHex,
      m3u8_iv_hex: task.m3u8IvHex,
      fail_count: task.failCount,
      referer: task.referer,
      cookies: task.cookies,
      additional_headers: task.additionalHeaders,
      transcode_error: task.transcodeError,
      etag: task.etag,
      last_modified: task.lastModified,
      hls_done_segments: task.hlsDoneSegments,
      hls_playlist_key: task.hlsPlaylistKey,
      hls_bytes_done: task.hlsBytesDone,
      hls_total_segments: task.hlsTotalSegments,
      speed_limit_kb: task.speedLimitKBps,
      scheduled_at: task.scheduledAt,
      audio_url: task.audioUrl,
      mirror_urls: task.mirrorUrlsJson,
      priority: task.priority,
      artifact_paths: task.artifactPathsJson,
      quality_key: task.qualityKey,
      quality_bandwidth: task.qualityBandwidth,
      quality_height: task.qualityHeight,
      web_page_source_url: task.webPageSourceUrl
    };
    // 清单正文只在确实持有它时才写，避免用空串覆盖库里已有的值
    if (includePlaylist) {
      values['playlist_text'] = task.playlistText;
    }
    return values;
  }

  async insertTask(task: DownloadTaskInfo): Promise<void> {
    await this.enqueueTaskWrite(task.id, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const values: relationalStore.ValuesBucket = DownloadStore.taskValues(task, true);
      values['id'] = task.id;
      values['url'] = task.url;
      values['created_at'] = task.createdAt;
      await store.insert(TABLE_TASK, values);
    });
  }

  async updateTask(task: DownloadTaskInfo): Promise<void> {
    await this.enqueueTaskWrite(task.id, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      // 清单正文未从库里加载过时不要用空串覆盖掉原有的值
      const includePlaylist: boolean = task.playlistLoaded || task.playlistText.length > 0;
      const values: relationalStore.ValuesBucket = DownloadStore.taskValues(task, includePlaylist);
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
      predicates.equalTo('id', task.id);
      await store.update(values, predicates);
    });
  }

  /**
   * HLS 分片级进度落库：只写“已完成分片数 / 已落盘字节 / 已下载字节”。
   * 不走 updateTask：那条会把 playlist_text 一起重写，清单几百 KB 时每个分片都重写一遍是纯浪费。
   * downloaded_size 写真实落盘字节，续传时以它为准。
   */
  async updateHlsProgress(taskId: string, doneSegments: number, bytesDone: number): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const values: relationalStore.ValuesBucket = {
        hls_done_segments: doneSegments,
        hls_bytes_done: bytesDone,
        downloaded_size: bytesDone
      };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
      predicates.equalTo('id', taskId);
      await store.update(values, predicates);
    });
  }

  /**
   * r717：流式下载每块数据的轻量进度落库——只写 downloaded_size 一列。
   * 供 HttpClient.streamToFile 的 onChunk 每块触发（fire-and-forget，不阻塞数据流），
   * 让暂停响应粒度从 4MB 缩小到单个数据块、进度持久化到毫秒级。
   */
  async updateProgressBytes(taskId: string, bytes: number): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const values: relationalStore.ValuesBucket = {
        downloaded_size: bytes
      };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
      predicates.equalTo('id', taskId);
      await store.update(values, predicates);
    });
  }

  async deleteTask(taskId: string): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const taskPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
      taskPredicates.equalTo('id', taskId);
      const segPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SEGMENT);
      segPredicates.equalTo('task_id', taskId);
      // 任务行与分段行一个事务删完：中途失败/被杀不会留下孤儿分段或半删任务
      store.beginTransaction();
      try {
        await store.delete(taskPredicates);
        await store.delete(segPredicates);
        store.commit();
      } catch (e) {
        store.rollBack();
        throw e instanceof Error ? e : new Error('删除任务失败');
      }
    });
  }

  /** 按 id 取单个任务（含清单正文，HLS 启动前按需补读用） */
  async getTaskById(taskId: string): Promise<DownloadTaskInfo | null> {
    const store: relationalStore.RdbStore = this.checkInit();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
    predicates.equalTo('id', taskId);
    const resultSet: relationalStore.ResultSet =
      await store.query(predicates, TASK_COLUMNS);
    try {
      if (!resultSet.goToFirstRow()) {
        return null;
      }
      return DownloadStore.taskFromRow(resultSet, true);
    } finally {
      resultSet.close();
    }
  }

  /**
   * 取全部任务。
   * @param includePlaylistText 是否连清单正文一起读（默认 false：启动时省内存）
   */
  async getAllTasks(includePlaylistText: boolean = false): Promise<DownloadTaskInfo[]> {
    const store: relationalStore.RdbStore = this.checkInit();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_TASK);
    predicates.orderByDesc('created_at');
    const columns: string[] = includePlaylistText ? TASK_COLUMNS : TASK_COLUMNS_LITE;
    const resultSet: relationalStore.ResultSet = await store.query(predicates, columns);
    const tasks: DownloadTaskInfo[] = [];
    try {
      if (resultSet.goToFirstRow()) {
        do {
          tasks.push(DownloadStore.taskFromRow(resultSet, includePlaylistText));
        } while (resultSet.goToNextRow());
      }
      return tasks;
    } finally {
      resultSet.close();
    }
  }

  // ---------------- 分段 ----------------

  /** 批量写分段（一个事务里写完，16 段不用 16 次单独提交） */
  async saveSegments(taskId: string, segments: SegmentInfo[]): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      store.beginTransaction();
      try {
        for (const seg of segments) {
          const values: relationalStore.ValuesBucket = {
            task_id: taskId,
            seg_index: seg.index,
            start_pos: seg.start,
            end_pos: seg.end,
            downloaded: seg.downloaded,
            status: seg.status,
            fail_count: seg.failCount
          };
          await store.insert(TABLE_SEGMENT, values);
        }
        store.commit();
      } catch (e) {
        store.rollBack();
        throw e instanceof Error ? e : new Error('写分段失败');
      }
    });
  }

  async updateSegment(taskId: string, seg: SegmentInfo): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const values: relationalStore.ValuesBucket = {
        downloaded: seg.downloaded,
        status: seg.status,
        fail_count: seg.failCount
      };
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SEGMENT);
      predicates.equalTo('task_id', taskId);
      predicates.equalTo('seg_index', seg.index);
      await store.update(values, predicates);
    });
  }

  /** 整任务的分段重置（远端文件变化后重下用）：删旧+写新同一事务，
   *  插入失败或进程中断不会把旧分段信息一起丢掉 */
  async resetSegments(taskId: string, segments: SegmentInfo[]): Promise<void> {
    await this.enqueueTaskWrite(taskId, async () => {
      const store: relationalStore.RdbStore = this.checkInit();
      const segPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SEGMENT);
      segPredicates.equalTo('task_id', taskId);
      store.beginTransaction();
      try {
        await store.delete(segPredicates);
        for (const seg of segments) {
          const values: relationalStore.ValuesBucket = {
            task_id: taskId,
            seg_index: seg.index,
            start_pos: seg.start,
            end_pos: seg.end,
            downloaded: seg.downloaded,
            status: seg.status,
            fail_count: seg.failCount
          };
          await store.insert(TABLE_SEGMENT, values);
        }
        store.commit();
      } catch (e) {
        store.rollBack();
        throw e instanceof Error ? e : new Error('重置分段失败');
      }
    });
  }

  async getSegments(taskId: string): Promise<SegmentInfo[]> {
    const store: relationalStore.RdbStore = this.checkInit();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SEGMENT);
    predicates.equalTo('task_id', taskId);
    predicates.orderByAsc('seg_index');
    const resultSet: relationalStore.ResultSet = await store.query(
      predicates, ['seg_index', 'start_pos', 'end_pos', 'downloaded', 'status', 'fail_count']);
    const segments: SegmentInfo[] = [];
    try {
      if (resultSet.goToFirstRow()) {
        do {
          const seg: SegmentInfo = new SegmentInfo(
            resultSet.getLong(0), resultSet.getLong(1), resultSet.getLong(2));
          seg.downloaded = resultSet.getLong(3);
          seg.status = resultSet.getLong(4) as SegmentStatus;
          seg.failCount = resultSet.getLong(5);
          segments.push(seg);
        } while (resultSet.goToNextRow());
      }
      return segments;
    } finally {
      resultSet.close();
    }
  }

  /** 一次取全部任务的分段（启动恢复用：免得几十个任务逐个查一遍），按 task_id 分组 */
  async getAllSegments(): Promise<Map<string, SegmentInfo[]>> {
    const store: relationalStore.RdbStore = this.checkInit();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SEGMENT);
    predicates.orderByAsc('task_id');
    predicates.orderByAsc('seg_index');
    const resultSet: relationalStore.ResultSet = await store.query(
      predicates, ['task_id', 'seg_index', 'start_pos', 'end_pos', 'downloaded', 'status', 'fail_count']);
    const byTask: Map<string, SegmentInfo[]> = new Map<string, SegmentInfo[]>();
    try {
      if (resultSet.goToFirstRow()) {
        do {
          const taskId: string = resultSet.getString(0);
          const seg: SegmentInfo = new SegmentInfo(
            resultSet.getLong(1), resultSet.getLong(2), resultSet.getLong(3));
          seg.downloaded = resultSet.getLong(4);
          seg.status = resultSet.getLong(5) as SegmentStatus;
          seg.failCount = resultSet.getLong(6);
          let list: SegmentInfo[] | undefined = byTask.get(taskId);
          if (list === undefined) {
            list = [];
            byTask.set(taskId, list);
          }
          list.push(seg);
        } while (resultSet.goToNextRow());
      }
      return byTask;
    } finally {
      resultSet.close();
    }
  }

  // ---------------- 行映射 ----------------

  private static taskFromRow(resultSet: relationalStore.ResultSet, withPlaylist: boolean): DownloadTaskInfo {
    const task: DownloadTaskInfo = new DownloadTaskInfo();
    task.id = resultSet.getString(0);
    task.url = resultSet.getString(1);
    task.fileName = resultSet.getString(2);
    task.filePath = resultSet.getString(3);
    task.totalSize = resultSet.getLong(4);
    task.downloadedSize = resultSet.getLong(5);
    task.status = resultSet.getLong(6) as TaskStatus;
    task.speed = resultSet.getLong(7);
    task.createdAt = resultSet.getLong(8);
    task.errorMessage = resultSet.getString(9) ?? '';
    task.isM3u8 = resultSet.getLong(10) === 1;
    task.isM3u8Encrypted = resultSet.getLong(11) === 1;
    task.m3u8KeyHex = resultSet.getString(12) ?? '';
    task.m3u8IvHex = resultSet.getString(13) ?? '';
    task.failCount = resultSet.getLong(14);
    task.referer = resultSet.getString(15) ?? '';
    task.cookies = resultSet.getString(16) ?? '';
    task.additionalHeaders = resultSet.getString(17) ?? '';
    task.transcodeError = resultSet.getString(18) ?? '';
    task.etag = resultSet.getString(19) ?? '';
    task.lastModified = resultSet.getString(20) ?? '';
    task.hlsDoneSegments = resultSet.getLong(21);
    task.hlsPlaylistKey = resultSet.getString(22) ?? '';
    task.hlsBytesDone = resultSet.getLong(23);
    // r392：hls_total_segments 追加在两份列尾（全量/LITE 下标不同），按列名取
    // 下标读，既有 0–24 下标一个不动；老库未补列时取不到下标，保持默认 0。
    const totalSegCol: number = resultSet.getColumnIndex('hls_total_segments');
    if (totalSegCol >= 0) {
      task.hlsTotalSegments = resultSet.getLong(totalSegCol);
    }
    // r491：单任务限速 / 定时开始同样按列名读（老库未补列时保持默认 0 = 未设置）
    const speedLimitCol: number = resultSet.getColumnIndex('speed_limit_kb');
    if (speedLimitCol >= 0) {
      task.speedLimitKBps = resultSet.getLong(speedLimitCol);
    }
    const scheduledCol: number = resultSet.getColumnIndex('scheduled_at');
    if (scheduledCol >= 0) {
      task.scheduledAt = resultSet.getLong(scheduledCol);
    }
    // r598：YouTube 分离流的音频地址，按列名读（老库缺列保持默认空串）
    const audioUrlCol: number = resultSet.getColumnIndex('audio_url');
    if (audioUrlCol >= 0) {
      task.audioUrl = resultSet.getString(audioUrlCol) ?? '';
    }
    // Phase 1：多镜像/优先级按列名读（老库迁移前缺列保持默认 '[]'/0）
    const mirrorCol: number = resultSet.getColumnIndex('mirror_urls');
    if (mirrorCol >= 0) {
      task.mirrorUrlsJson = resultSet.getString(mirrorCol) ?? '[]';
    }
    const priorityCol: number = resultSet.getColumnIndex('priority');
    if (priorityCol >= 0) {
      task.priority = resultSet.getLong(priorityCol);
    }
    // 成品文件路径数组 JSON（转码/合并后的产物等），按列名读，老库缺列保持默认 '[]'
    const artifactCol: number = resultSet.getColumnIndex('artifact_paths');
    if (artifactCol >= 0) {
      task.artifactPathsJson = resultSet.getString(artifactCol) ?? '[]';
    }
    // 已选画质标识/码率/高度：老库缺列或存的是 NULL 时保持默认 ''/0，不当成已选画质
    const qualityKeyCol: number = resultSet.getColumnIndex('quality_key');
    if (qualityKeyCol >= 0 && !resultSet.isColumnNull(qualityKeyCol)) {
      task.qualityKey = resultSet.getString(qualityKeyCol);
    }
    const qualityBandwidthCol: number = resultSet.getColumnIndex('quality_bandwidth');
    if (qualityBandwidthCol >= 0 && !resultSet.isColumnNull(qualityBandwidthCol)) {
      task.qualityBandwidth = resultSet.getLong(qualityBandwidthCol);
    }
    const qualityHeightCol: number = resultSet.getColumnIndex('quality_height');
    if (qualityHeightCol >= 0 && !resultSet.isColumnNull(qualityHeightCol)) {
      task.qualityHeight = resultSet.getLong(qualityHeightCol);
    }
    const sourceUrlCol: number = resultSet.getColumnIndex('web_page_source_url');
    if (sourceUrlCol >= 0 && !resultSet.isColumnNull(sourceUrlCol)) {
      task.webPageSourceUrl = resultSet.getString(sourceUrlCol);
    }
    if (withPlaylist) {
      task.playlistText = resultSet.getString(24) ?? '';
      task.playlistLoaded = true;
    }
    return task;
  }
}

export function logStoreError(e: Error): void {
  logError(`DownloadStore 错误: ${e.message}`);
}
