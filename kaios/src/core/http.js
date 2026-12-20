/**
 * 传输层：平台无关的请求封装 + 超时/重试 + B 站请求头装配。
 *
 * 所有跨域请求都经 `@platform` 的 http 适配器（2.5 / 3.x 各自实现），
 * 这里只做：
 *   - 拼 Referer / Origin / User-Agent / Cookie 请求头（CDN 防盗链与登录态）
 *   - 归类传输错误与 HTTP 状态码
 *   - 仅对超时 / 连接失败 / 408 / 429 / 5xx 做一次短退避重试
 *   - JSON 解析（失败抛 BiliParseException）
 *
 * 业务信封校验与 WBI 补签重试在 request.js；WBI 口令获取在 wbi.js。
 */

import { http as platformHttp } from '@platform'
import {
  CONFIG,
  MAX_ATTEMPTS,
  RETRY_BASE_DELAY,
  isRetryableStatus,
} from './config.js'
import {
  BiliNetworkException,
  BiliParseException,
} from './errors.js'
import {
  getCookieHeader,
  ready as sessionReady,
  parseCookieHeader,
} from './session.js'

const DEFAULT_TIMEOUT = 15000

function sleep(ms) {
  return new Promise(function (resolve) {
    setTimeout(resolve, ms)
  })
}

async function backoff(attempt) {
  const base = RETRY_BASE_DELAY * Math.pow(2, attempt - 1)
  const jitter = base * 0.3 * (Math.random() * 2 - 1)
  await sleep(Math.max(0, Math.min(base + jitter, 30000)))
}

/** 拼 query string（与 WBI 签名使用同一套 encodeURIComponent 语义） */
export function buildQuery(params) {
  const parts = []
  if (!params) return ''
  const keys = Object.keys(params)
  for (let i = 0; i < keys.length; i++) {
    const k = keys[i]
    const v = params[k]
    if (v === undefined || v === null) continue
    parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(v))
  }
  return parts.join('&')
}

function hasHeader(headers, name) {
  const target = name.toLowerCase()
  const keys = Object.keys(headers)
  for (let i = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === target) return keys[i]
  }
  return ''
}

/** 主站 API 请求头（Cookie 由 rawFetch 按登录态补） */
export function biliHeaders(extra) {
  const headers = {
    Referer: CONFIG.BILI_REFERER,
    Origin: CONFIG.BILI_ORIGIN,
    'User-Agent': CONFIG.USER_AGENT,
    Accept: 'application/json, text/plain, */*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
  }
  if (extra) {
    const keys = Object.keys(extra)
    for (let i = 0; i < keys.length; i++) headers[keys[i]] = extra[keys[i]]
  }
  return headers
}

/** 媒体请求基础头（同步版本；需要带登录态时用 buildMediaHeaders） */
export function mediaHeaders(extra, cookieHeader) {
  const headers = {
    Referer: CONFIG.BILI_REFERER,
    Origin: CONFIG.BILI_ORIGIN,
    'User-Agent': CONFIG.USER_AGENT,
    Accept: '*/*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
  }
  if (cookieHeader) headers.Cookie = cookieHeader
  if (extra) {
    const keys = Object.keys(extra)
    for (let i = 0; i < keys.length; i++) headers[keys[i]] = extra[keys[i]]
  }
  return headers
}

/**
 * 媒体 CDN 请求头（音频/封面）：先等 session 恢复，带全量 Cookie。
 * （B 站音频回源主站时会校验请求头与 Cookie，无法预知哪次回源。）
 */
export async function buildMediaHeaders(extra) {
  await sessionReady()
  return mediaHeaders(extra, getCookieHeader())
}

function normalizeTransportError(e) {
  if (e instanceof BiliNetworkException) return e
  const name = e && e.name
  const message = (e && e.message) || String(e)
  if (name === 'AbortError') {
    return new BiliNetworkException(null, '请求已取消', { isAborted: true })
  }
  if (name === 'TimeoutError' || (e && e.isTimeout)) {
    return new BiliNetworkException(null, '请求超时', { isTimeout: true })
  }
  return new BiliNetworkException(null, '网络错误：' + message)
}

async function normalizeResponse(res, responseType) {
  const status = res.status
  const headers = res.headers || {}
  if (responseType === 'blob') {
    return { status, headers, blob: res.blob }
  }
  if (responseType === 'arraybuffer') {
    return { status, headers, arrayBuffer: res.arrayBuffer }
  }
  const text = res.text === undefined || res.text === null ? '' : String(res.text)
  if (responseType === 'text') {
    return { status, headers, text }
  }
  // json
  if (!text) {
    throw new BiliParseException('响应为空，不是合法 JSON')
  }
  try {
    return { status, headers, json: JSON.parse(text), text }
  } catch (e) {
    const snippet = text.length > 200 ? text.slice(0, 200) + '...' : text
    throw new BiliParseException(
      '响应不是合法 JSON：' + ((e && e.message) || e),
      snippet
    )
  }
}

/**
 * 带重试的底层请求。
 *
 * @param {object} opts
 * @param {string} opts.url
 * @param {string} [opts.method]
 * @param {object} [opts.headers]
 * @param {string} [opts.body]
 * @param {'text'|'json'|'blob'|'arraybuffer'} [opts.responseType]
 * @param {boolean} [opts.retry] 默认 true
 * @param {number} [opts.timeout] 缺省 15000，0 = 不超时
 * @param {boolean} [opts.withCookie] 默认 true
 * @param {(loaded:number,total:number)=>void} [opts.onProgress]
 * @param {object} [opts.signal]
 */
export async function rawFetch(opts) {
  const responseType = opts.responseType || 'json'
  const platformType =
    responseType === 'blob' || responseType === 'arraybuffer'
      ? responseType
      : 'text'
  const retry = opts.retry !== false
  const timeout =
    opts.timeout === undefined || opts.timeout === null
      ? DEFAULT_TIMEOUT
      : opts.timeout
  const withCookie = opts.withCookie !== false
  let attempt = 1

  while (true) {
    const headers = {}
    if (opts.headers) {
      const names = Object.keys(opts.headers)
      for (let i = 0; i < names.length; i++) headers[names[i]] = opts.headers[names[i]]
    }
    if (withCookie) {
      await sessionReady()
      const cookie = getCookieHeader()
      if (cookie && !hasHeader(headers, 'cookie')) headers.Cookie = cookie
    }
    if (attempt > 1) headers['Cache-Control'] = 'no-cache'

    let failure = null
    try {
      const res = await platformHttp.request({
        url: opts.url,
        method: opts.method || 'GET',
        headers,
        body: opts.body === undefined || opts.body === null ? null : opts.body,
        responseType: platformType,
        timeout,
        onProgress: opts.onProgress,
        signal: opts.signal,
      })
      if (res && res.status >= 200 && res.status < 300) {
        return await normalizeResponse(res, responseType)
      }
      const status = res && typeof res.status === 'number' ? res.status : null
      failure = new BiliNetworkException(status, 'HTTP ' + status)
    } catch (e) {
      if (e instanceof BiliParseException) throw e
      failure = normalizeTransportError(e)
    }

    if (failure.isAborted) throw failure
    const status = failure.statusCode
    const retryable = isRetryableStatus(status, failure.isTimeout)
    if (retry && attempt < MAX_ATTEMPTS && retryable) {
      await backoff(attempt)
      attempt++
      continue
    }
    throw failure
  }
}

/** 解析一次响应并按 responseType 返回；保留给需要拆开重试策略的调用方 */
export async function requestOnce(opts) {
  return rawFetch(opts)
}

/** 给底层调用方复用的 Cookie 解析（例如诊断/退出登录） */
export function parseCookie(cookieHeader) {
  return parseCookieHeader(cookieHeader)
}

export default {
  rawFetch,
  requestOnce,
  buildQuery,
  biliHeaders,
  mediaHeaders,
  buildMediaHeaders,
  parseCookie,
}
