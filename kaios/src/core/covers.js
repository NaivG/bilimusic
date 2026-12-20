/**
 * 远程封面 / 头像加载（B 站图床按需通过平台 http 下载为 Blob）。
 *
 * 这里复用平台 http（2.5 systemXHR / 3.x 适配）带 Referer/UA/Cookie 拉取；
 * 最多 3 个并发，按 URL 缓存 Blob URL，淘汰时 revokeObjectURL。
 */

import { rawFetch, buildMediaHeaders } from './http.js'
import { thumbUrl } from './format.js'

const MAX_CACHE = 60
const MAX_CONCURRENCY = 3
const MAX_IMAGE_BYTES = 4 * 1024 * 1024

const cache = new Map()
const inflight = new Map()
const queue = []
let active = 0

function evictIfNeeded() {
  if (cache.size <= MAX_CACHE) return
  let oldestKey = ''
  let oldestTs = Infinity
  cache.forEach(function (val, key) {
    if (val.ts < oldestTs) {
      oldestTs = val.ts
      oldestKey = key
    }
  })
  if (!oldestKey) return
  const old = cache.get(oldestKey)
  cache.delete(oldestKey)
  if (old && old.url && typeof URL !== 'undefined' && URL.revokeObjectURL) {
    try {
      URL.revokeObjectURL(old.url)
    } catch (e) {}
  }
}

async function fetchCoverBlob(src) {
  try {
    const headers = await buildMediaHeaders()
    const res = await rawFetch({
      url: src,
      method: 'GET',
      headers,
      responseType: 'blob',
      timeout: 15000,
      retry: false,
      withCookie: false,
    })
    const blob = res.blob
    if (
      !blob ||
      !blob.size ||
      blob.size > MAX_IMAGE_BYTES ||
      typeof URL === 'undefined' ||
      !URL.createObjectURL
    ) {
      return ''
    }
    const objectUrl = URL.createObjectURL(blob)
    cache.set(src, { url: objectUrl, ts: Date.now() })
    evictIfNeeded()
    return objectUrl
  } catch (e) {
    console.warn('[Cover] 加载失败', src, e && e.message)
    return ''
  }
}

function pump() {
  while (active < MAX_CONCURRENCY && queue.length) {
    const job = queue.shift()
    active++
    fetchCoverBlob(job.src).then(
      function (url) {
        active--
        inflight.delete(job.src)
        job.resolve(url)
        pump()
      },
      function () {
        active--
        inflight.delete(job.src)
        job.resolve('')
        pump()
      }
    )
  }
}

/**
 * 解析封面 URL → 可直接给 <img src> 的值（Blob URL 或原样返回的本地/data URL）。
 * 失败返回空串，由 UI 显示占位。
 */
export function resolveCover(rawUrl, suffix) {
  const src = thumbUrl(rawUrl, suffix)
  if (!src) return Promise.resolve('')
  if (!/^https?:/i.test(src)) return Promise.resolve(src)
  const hit = cache.get(src)
  if (hit) {
    hit.ts = Date.now()
    return Promise.resolve(hit.url)
  }
  if (inflight.has(src)) return inflight.get(src)
  const promise = new Promise(function (resolve) {
    queue.push({ src, resolve })
    pump()
  })
  inflight.set(src, promise)
  return promise
}

/** 测试/切换账号时清空封面缓存 */
export function clearCoverCache() {
  cache.forEach(function (val) {
    if (val && val.url && typeof URL !== 'undefined' && URL.revokeObjectURL) {
      try {
        URL.revokeObjectURL(val.url)
      } catch (e) {}
    }
  })
  cache.clear()
  inflight.clear()
  queue.length = 0
}

export default { resolveCover, clearCoverCache }
