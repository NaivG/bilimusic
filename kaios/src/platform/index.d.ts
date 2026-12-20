/**
 * KaiOS 平台能力契约。
 *
 * 共享 UI / core 只从 `@platform` 引入本文件声明的具名导出；构建时按
 * KAIOS_TARGET 把 `@platform` 指向 `src/platform/k25` 或 `src/platform/k3x`。
 * 两份实现都必须完整导出这里的运行时值（不只是类型）。
 */

export type KaiosTarget = 'k25' | 'k3x'

export type StorageArea = 'music' | 'sdcard' | 'pictures' | 'videos'

export type AudioChannelName =
  | 'normal'
  | 'content'
  | 'notification'
  | 'alarm'
  | 'system'

export interface CancelToken {
  readonly aborted: boolean
  cancel(): void
  /** 返回取消订阅函数 */
  onCancel(fn: () => void): () => void
}

export interface HttpRequestOptions {
  url: string
  method?: string
  headers?: Record<string, string>
  body?: string | null
  /**
   * 平台只负责取回原始字节/文本，不做 JSON.parse、不校验 HTTP 状态码。
   * `text` 返回 text；`blob` 返回 blob；`arraybuffer` 返回 arrayBuffer。
   */
  responseType?: 'text' | 'blob' | 'arraybuffer'
  /** 毫秒；缺省 15000，传 0 表示不设超时（大文件下载用） */
  timeout?: number
  /** loaded/total 单位字节；total 未知时为 0 */
  onProgress?: (loaded: number, total: number) => void
  signal?: CancelToken
}

export interface HttpResponse {
  /** HTTP 状态码（206 等原样返回） */
  status: number
  /** 响应头键统一为小写 */
  headers: Record<string, string>
  text?: string
  blob?: Blob
  arrayBuffer?: ArrayBuffer
}

export interface HttpApi {
  /**
   * 传输层失败（网络错误 / 超时 / 主动取消）才 reject，错误对象带：
   * - name: 'TimeoutError' | 'AbortError' | 'NetworkError'
   * - isTimeout?: boolean
   * 非 2xx 状态码原样 resolve，由 core/http.js 归类。
   */
  request(options: HttpRequestOptions): Promise<HttpResponse>
  describe(): {
    target: KaiosTarget
    transport: 'xhr-system' | 'xhr' | 'fetch'
    systemXHR: boolean
  }
}

export interface AppStorageApi {
  readonly available: boolean
  getItem(key: string): string | null
  setItem(key: string, value: string): void
  removeItem(key: string): void
}

export interface SettingsApi {
  available(): boolean
  get(key: string): Promise<string | null>
  set(key: string, value: string): Promise<void>
  getBatch(keys: string[]): Promise<Record<string, string | null>>
}

export interface ContactRecord {
  id: string
  name: string
  tel?: string
}

export interface ContactsApi {
  available(): boolean
  search(query: string, limit?: number): Promise<ContactRecord[]>
}

export interface PowerApi {
  available(): boolean
  /** 保持屏幕/CPU 唤醒；返回是否成功拿到对应能力 */
  keepAwake(on: boolean): Promise<boolean>
  getScreenEnabled(): Promise<boolean | null>
  setScreenEnabled(enabled: boolean): Promise<boolean>
  powerOff(): Promise<boolean>
  reboot(): Promise<boolean>
}

export interface AlarmRecord {
  id?: number | string
  date?: string | number | Date
  data?: unknown
}

export interface AlarmsApi {
  available(): boolean
  /** honorTimezone=false 对应 ignoreTimezone；返回 alarm id，失败返回 null */
  add(
    date: Date,
    data?: unknown,
    honorTimezone?: boolean
  ): Promise<number | string | null>
  getAll(): Promise<AlarmRecord[]>
  remove(id: number | string): Promise<boolean>
}

export interface DeviceStorageApi {
  available(): boolean
  freeSpace(area?: StorageArea): Promise<number | null>
  usedSpace(area?: StorageArea): Promise<number | null>
  isAvailable(area?: StorageArea): Promise<boolean>
}

export interface DeviceInfo {
  target: KaiosTarget
  platformName: string
  gecko: string
  /** 系统/UA 中解析出的版本，解析不到为空串 */
  version: string
  userAgent: string
  qwerty: boolean | null
  touch: boolean
  memoryMB: number | null
  brand: string
  model: string
  storageBytes: number | null
}

export interface DeviceCapabilitiesApi {
  /** 查询单个能力键（如 hardware.memory / device.qwerty / device.capabilities.touch） */
  get(key: string): Promise<unknown>
  /** 汇总平台信息；任何底层能力不可用时用 UA / DOM 兜底，不 reject */
  info(): Promise<DeviceInfo>
}

export interface NotificationOptions {
  body?: string
  tag?: string
  silent?: boolean
  icon?: string
}

export interface NotificationsApi {
  /** 权限不足或 API 不存在时返回 false，不抛错 */
  show(title: string, options?: NotificationOptions): boolean
}

export interface SystemMessagesApi {
  /** 订阅系统消息；返回取消订阅函数。底层不可用时静默降级 */
  on(name: string, handler: (data: unknown) => void): () => void
  /** 显式注册系统消息订阅（2.5 走 mozSetMessageHandler，3.x 走 ServiceWorker） */
  subscribe(name: string): Promise<boolean>
}

export interface AudioChannelApi {
  /** 给 media 元素指定 content 通道，使 2.5 / 3.x 支持后台播放 */
  attach(media: HTMLMediaElement): void
  /** 把实体音量键绑定到 content 通道；返回是否设置成功 */
  setVolumeControlChannel(channel?: AudioChannelName): boolean
  isHeadphonesConnected(): boolean
  onHeadphonesChange(listener: (connected: boolean) => void): () => void
  /**
   * 监听系统打断（来电 / 闹钟 / 其他应用抢占）。
   * listener(true) 表示被打断暂停，listener(false) 表示可以恢复。
   */
  onInterrupt(
    media: HTMLMediaElement,
    listener: (interrupted: boolean) => void
  ): () => void
  /** 触发系统音量 HUD；返回 false 表示平台不支持，由调用方回退到元素音量 */
  volumeUp(): boolean | Promise<boolean>
  volumeDown(): boolean | Promise<boolean>
  volumeShow(): boolean | Promise<boolean>
}

/* ------------------------------------------------------------------ 导出值 */

export const platformTarget: KaiosTarget
export const platformName: string

/** 用系统浏览器/其他应用打开 URL */
export function openUrl(url: string): Promise<void>
/** 发起任意 Web Activity（view / configure / share...） */
export function openActivity(
  name: string,
  data?: Record<string, unknown>
): Promise<unknown>
/** 打开系统设置对应分区（如 volume） */
export function configureDevice(section: string): Promise<void>

export const audioChannel: AudioChannelApi
export const settings: SettingsApi
export const contacts: ContactsApi
export const power: PowerApi
export const alarms: AlarmsApi
export const deviceStorage: DeviceStorageApi
export const deviceCapabilities: DeviceCapabilitiesApi
export const notifications: NotificationsApi
export const systemMessages: SystemMessagesApi
export const http: HttpApi
export const appStorage: AppStorageApi
