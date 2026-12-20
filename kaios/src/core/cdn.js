/**
 * 取流地址（CDN）纯逻辑：deadline 时效、候选去重与排序、DASH 流规整、
 * 音频 Blob MIME 归一。
 */

export function urlDeadline(url) {
  const m = String(url || '').match(/[?&]deadline=(\d{6,})/)
  if (!m) return 0
  const n = Number(m[1])
  return isFinite(n) && n > 0 ? Math.floor(n) : 0
}

/**
 * @param {string} url
 * @param {number} [now] 毫秒时间戳（测试注入）
 * @param {number} [marginSec]
 */
export function isUrlFresh(url, now, marginSec) {
  const deadline = urlDeadline(url)
  if (!deadline) return true
  const t = typeof now === 'number' && now > 0 ? now : Date.now()
  const margin =
    typeof marginSec === 'number' && marginSec >= 0 ? marginSec : 300
  return deadline - t / 1000 > margin
}

export function filterFreshUrls(urls, now, marginSec) {
  const list = Array.isArray(urls) ? urls : []
  return list.filter(function (u) {
    return isUrlFresh(u, now, marginSec)
  })
}

export function uniq(list) {
  const seen = new Set()
  const out = []
  for (let i = 0; i < (list || []).length; i++) {
    const u = list[i]
    if (!u || seen.has(u)) continue
    seen.add(u)
    out.push(u)
  }
  return out
}

/** 主地址 + backupUrl/backup_url，去重且保持顺序 */
export function collectCandidates(stream) {
  if (!stream) return []
  const primary = stream.baseUrl || stream.base_url || ''
  const backups = stream.backupUrl || stream.backup_url || []
  return uniq([primary].concat(backups).filter(Boolean))
}

/** 把 DASH 流字段统一成数组（兼容单对象与数组两种形态） */
export function asStreamList(raw) {
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) return [raw]
  if (Array.isArray(raw)) {
    return raw.filter(function (x) {
      return x && typeof x === 'object'
    })
  }
  return []
}

/** 主机名（去掉协议与路径）；取不到返回 '' */
export function hostOfUrl(url) {
  const m = String(url || '').match(/^https?:\/\/([^/]+)/i)
  return m ? m[1].toLowerCase() : ''
}

/**
 * CDN 节点类别：'mcdn' | 'upos' | 'edge' | 'other'
 */
export function cdnNodeClass(url) {
  const host = hostOfUrl(url)
  if (!host) return 'other'
  if (host.indexOf('mcdn') >= 0) return 'mcdn'
  if (host.indexOf('upos') >= 0) return 'upos'
  if (host.indexOf('edge') >= 0) return 'edge'
  return 'other'
}

/**
 * 候选播放顺序：mcdn 排最前，其余保持原序。不丢任何候选 ——
 * 某个节点 403 时仍会落到后面的 upos / edge / other。
 */
export function sortForPlayback(urls) {
  const list = Array.isArray(urls) ? urls : []
  const mcdn = []
  const rest = []
  for (let i = 0; i < list.length; i++) {
    const u = list[i]
    if (!u) continue
    if (cdnNodeClass(u) === 'mcdn') mcdn.push(u)
    else rest.push(u)
  }
  return mcdn.concat(rest)
}

/**
 * 音频流 → Blob 应答的 MIME。
 *
 * 非 FLAC 一律归一成 audio/mp4：Gecko 48 的 MP4 白名单只认 audio/mp4 /
 * audio/x-m4a，接口或 CDN 偶尔回 `audio/m4a` 等非标准子类型时若原样透传，
 * 会再次落到「Content-Type 不支持」并退回未重包装的原始 Blob。
 */
export function audioMimeForStream(stream) {
  const raw = String((stream && stream.mimeType) || '').toLowerCase()
  const type = raw.split(';')[0].trim()
  if (type === 'audio/flac') return 'audio/flac'
  return 'audio/mp4'
}

/**
 * 重新包装 Blob 的 MIME。用 slice 共享底层字节，不复制整段音频；
 * 已是目标类型时直接返回原 Blob。
 */
export function retypeAudioBlob(blob, mime) {
  const type = String(mime || 'audio/mp4').toLowerCase()
  if (!blob) return blob
  if (String(blob.type || '').toLowerCase() === type) return blob
  try {
    if (typeof blob.slice === 'function') {
      const sliced = blob.slice(0, blob.size, type)
      if (sliced && String(sliced.type || '').toLowerCase() === type) return sliced
    }
  } catch (e) {}
  try {
    if (typeof Blob === 'function') return new Blob([blob], { type: type })
  } catch (e) {}
  return blob
}

export default {
  urlDeadline,
  isUrlFresh,
  filterFreshUrls,
  uniq,
  collectCandidates,
  asStreamList,
  hostOfUrl,
  cdnNodeClass,
  sortForPlayback,
  audioMimeForStream,
  retypeAudioBlob,
}
