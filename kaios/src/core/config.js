/**
 * KaiOS 客户端全局配置与常量。
 *
 * 这里不读取 window / navigator：Node 离线自检与构建脚本会直接 import。
 * 构建时通过 define 注入 __KAIOS_TARGET__ / __APP_VERSION__。
 */

export const APP_VERSION =
  typeof __APP_VERSION__ !== 'undefined' ? __APP_VERSION__ : '1.12.1'
export const BUILD_TARGET =
  typeof __KAIOS_TARGET__ !== 'undefined' ? __KAIOS_TARGET__ : 'k25'

export const CONFIG = {
  // B 站主站 API 与通行证
  BILI_API: 'https://api.bilibili.com',
  BILI_PASSPORT: 'https://passport.bilibili.com',

  // B 站 CDN 防盗链校验需要的请求头（通过 systemXHR / 平台 http 注入）
  BILI_REFERER: 'https://www.bilibili.com/',
  BILI_ORIGIN: 'https://www.bilibili.com',
  USER_AGENT:
    'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',

  // TV 端扫码登录（登录票据在响应体 cookie_info.cookies[] 中，不依赖 Set-Cookie）
  LOGIN: {
    TV_APPKEY: '4409e2ce8ffd12b8',
    TV_APPSEC: '59b43e04ad6965f34319062b478f83dd',
    TV_LOCAL_ID: 0,
  },

  QR_POLL_INTERVAL: 2000,
  QR_TIMEOUT: 175000,

  // WBI 口令缓存 6 小时（官方每日更替）
  WBI_CACHE_TTL: 6 * 60 * 60 * 1000,
  // 取流地址 deadline 余量（秒），剩余不足即视为过期重新取流
  URL_TTL_MARGIN: 300,

  FAV_PAGE_SIZE: 20,
  RECOMMEND_PAGE_SIZE: 12,
  LOCAL_FAV_MAX: 500,
  HISTORY_MAX: 100,
  PROGRESS_SAVE_INTERVAL: 5000,

  STORAGE_KEYS: {
    AUTH: 'bilimusic_kaios_auth',
    LOCAL_FAVS: 'bilimusic_kaios_local_favs',
    HISTORY: 'bilimusic_kaios_history',
    SETTINGS: 'bilimusic_kaios_settings',
    QUEUE: 'bilimusic_kaios_queue',
  },
}

/** 音质档位：30280=192K / 30232=132K / 30216=64K */
export const AUDIO_QUALITY = {
  HIGH: '30280',
  MID: '30232',
  LOW: '30216',
}

export const QUALITY_FALLBACK = ['30280', '30232', '30216']

export const QUALITY_LABELS = {
  30280: '192K',
  30232: '132K',
  30216: '64K',
}

export const QUALITY_OPTIONS = [
  { id: '30280', label: '192K 高品' },
  { id: '30232', label: '132K 标准' },
  { id: '30216', label: '64K 省流' },
]

/** 风控错误码（-799 也属于风控） */
export const RISK_CODES = new Set([-352, -412, -799])

export const CODE_NOT_LOGIN = -101

export const MAX_ATTEMPTS = 2
export const RETRY_BASE_DELAY = 300

export function isRetryableStatus(statusCode, isTimeout) {
  if (isTimeout) return true
  if (statusCode == null) return true
  return statusCode === 408 || statusCode === 429 || statusCode >= 500
}

export default {
  APP_VERSION,
  BUILD_TARGET,
  CONFIG,
  AUDIO_QUALITY,
  QUALITY_FALLBACK,
  QUALITY_LABELS,
  QUALITY_OPTIONS,
  RISK_CODES,
  CODE_NOT_LOGIN,
  MAX_ATTEMPTS,
  RETRY_BASE_DELAY,
  isRetryableStatus,
}
