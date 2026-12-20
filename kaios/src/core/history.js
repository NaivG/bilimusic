/**
 * 最近播放历史（纯函数）
 */

import { normalizeFavTrack } from './fav_local.js'

export const HISTORY_MAX = 100

function toTime(value, fallback) {
  const n = Number(value)
  if (value !== undefined && value !== null && isFinite(n) && n >= 0) {
    return Math.floor(n)
  }
  const f = Number(fallback)
  return isFinite(f) ? Math.floor(f) : Date.now()
}

export function normalizeHistoryList(raw, max) {
  const limit = typeof max === 'number' && max > 0 ? max : HISTORY_MAX
  const arr = Array.isArray(raw) ? raw : []
  const seen = {}
  const out = []
  for (let i = 0; i < arr.length; i++) {
    const t = normalizeFavTrack(arr[i])
    if (!t) continue
    if (seen[t.key]) continue
    seen[t.key] = true
    t.playedAt = toTime(t.playedAt !== undefined ? t.playedAt : t.favTime)
    out.push(t)
  }
  out.sort(function (a, b) {
    return b.playedAt - a.playedAt
  })
  return out.slice(0, limit)
}

export function addToHistory(list, track, now, max) {
  const limit = typeof max === 'number' && max > 0 ? max : HISTORY_MAX
  const t = normalizeFavTrack(track, now)
  if (!t) return normalizeHistoryList(list, limit)
  const prev = normalizeHistoryList(list, limit)
  const next = [t]
  for (let i = 0; i < prev.length && next.length < limit; i++) {
    if (prev[i].key === t.key) continue
    next.push(prev[i])
  }
  // normalizeFavTrack 的 favTime 在 now 缺省时是 Date.now()，playedAt 用同一来源
  next[0].playedAt = toTime(t.favTime, now)
  return next
}

export function clearHistory() {
  return []
}

export default {
  HISTORY_MAX,
  normalizeHistoryList,
  addToHistory,
  clearHistory,
}
