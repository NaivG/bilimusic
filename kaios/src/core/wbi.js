/**
 * WBI 口令获取与签名
 *
 * 口令来自 `/x/web-interface/nav` 的 wbi_img.img_url / sub_url，派生 mixin_key
 * 后缓存 6 小时；撞风控时由 request.js 调 invalidate() 刷新并补签一次。
 * 只依赖 http.js，不 import request.js（request → wbi 单向）。
 */

import { CONFIG } from './config.js'
import { deriveMixinKey, signWbi } from './crypto.js'
import { BiliApiException } from './errors.js'
import { rawFetch, biliHeaders } from './http.js'

let cache = { mixinKey: '', ts: 0 }
let inflight = null

export function invalidate() {
  cache = { mixinKey: '', ts: 0 }
}

function extractWbiKey(url) {
  const file = String(url || '').split('/').pop() || ''
  return file.split('.')[0]
}

export function getMixinKey(force) {
  if (!force && cache.mixinKey && Date.now() - cache.ts < CONFIG.WBI_CACHE_TTL) {
    return Promise.resolve(cache.mixinKey)
  }
  if (inflight) return inflight

  inflight = (async function () {
    try {
      const res = await rawFetch({
        url: CONFIG.BILI_API + '/x/web-interface/nav',
        method: 'GET',
        headers: biliHeaders(),
        responseType: 'json',
        timeout: 15000,
      })
      const data = res.json && res.json.data
      if (!data || !data.wbi_img) {
        const code = res.json && typeof res.json.code === 'number' ? res.json.code : -1
        throw new BiliApiException(code, 'nav 未返回 wbi_img，无法取 WBI 口令')
      }
      const mixinKey = deriveMixinKey(
        extractWbiKey(data.wbi_img.img_url),
        extractWbiKey(data.wbi_img.sub_url)
      )
      cache = { mixinKey, ts: Date.now() }
      return mixinKey
    } finally {
      inflight = null
    }
  })()

  return inflight
}

export async function signedParams(params, force) {
  const mixinKey = await getMixinKey(force)
  return signWbi(params, mixinKey)
}

export default { getMixinKey, signedParams, invalidate }
