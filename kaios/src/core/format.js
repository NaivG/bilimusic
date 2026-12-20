/**
 * 展示格式化小工具（纯函数）
 */

export function formatDuration(seconds) {
  const total = Math.max(0, Math.floor(Number(seconds) || 0))
  const s = total % 60
  const m = Math.floor(total / 60) % 60
  const h = Math.floor(total / 3600)
  const mm = h > 0 && m < 10 ? '0' + m : String(m)
  const ss = s < 10 ? '0' + s : String(s)
  return h > 0 ? h + ':' + mm + ':' + ss : mm + ':' + ss
}

export function formatBytes(bytes) {
  const n = Number(bytes)
  if (!isFinite(n) || n < 0) return '未知'
  if (n < 1024) return Math.floor(n) + ' B'
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB'
  if (n < 1024 * 1024 * 1024) return (n / (1024 * 1024)).toFixed(1) + ' MB'
  return (n / (1024 * 1024 * 1024)).toFixed(2) + ' GB'
}

/**
 * B 站图片缩略图：hdslb 图片支持 `@宽w_高h` 后缀；非 hdslb / 已有后缀 / 非 http 地址原样返回。
 */
export function thumbUrl(url, suffix) {
  let s = String(url || '')
  if (!s) return ''
  if (s.indexOf('http://') === 0) s = 'https://' + s.slice(7)
  else if (s.slice(0, 2) === '//') s = 'https:' + s
  if (!/^https?:/i.test(s)) return s
  if (s.indexOf('hdslb.com') < 0) return s
  if (s.indexOf('@') >= 0) return s
  const q = s.indexOf('?')
  const base = q >= 0 ? s.slice(0, q) : s
  const query = q >= 0 ? s.slice(q) : ''
  return base + (suffix || '@160w_160h') + query
}

export function errorMessage(e) {
  if (!e) return '未知错误'
  if (typeof e === 'string') return e
  if (e.message) return e.message
  if (e.code !== undefined) return 'code=' + e.code
  return String(e)
}

export default { formatDuration, formatBytes, thumbUrl, errorMessage }
