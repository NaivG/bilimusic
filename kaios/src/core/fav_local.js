/**
 * 本地收藏数据形状（纯函数，与 extension/src/core/fav_local.js 同源）
 *
 * 只留稳定字段，按收藏时间倒序（最新在最前），超限丢最旧。
 */

import { trackKey } from './tracks.js'

export const FAV_LIST_MAX = 500

function toFavTime(value, fallback) {
  const n = Number(value)
  if (value !== undefined && value !== null && isFinite(n) && n >= 0) {
    return Math.floor(n)
  }
  const f = Number(fallback)
  return isFinite(f) ? Math.floor(f) : Date.now()
}

export function normalizeFavTrack(track, now) {
  if (!track || typeof track !== 'object') return null
  const key = trackKey(track)
  if (!key) return null
  let id = track.id
  if ((id === undefined || id === null) && track.aid !== undefined) id = track.aid
  return {
    key,
    bvid: track.bvid || '',
    id: id === undefined || id === null ? '' : id,
    cid: Number(track.cid) > 0 ? Number(track.cid) : 0,
    title: String(track.title || track.name || '未知'),
    artist: String(track.artist || track.owner || '未知'),
    cover: track.cover || '',
    duration: Number(track.duration) > 0 ? Math.floor(Number(track.duration)) : 0,
    favTime: toFavTime(track.favTime, now),
  }
}

export function normalizeFavList(raw) {
  const arr = Array.isArray(raw) ? raw : []
  const seen = {}
  const out = []
  for (let i = 0; i < arr.length; i++) {
    const t = normalizeFavTrack(arr[i])
    if (!t) continue
    const prev = seen[t.key]
    if (prev) {
      if (t.favTime > prev.favTime) {
        Object.assign(prev, {
          title: t.title,
          artist: t.artist,
          cover: t.cover,
          duration: t.duration,
          cid: t.cid,
          bvid: t.bvid,
          id: t.id,
          favTime: t.favTime,
        })
      }
      continue
    }
    seen[t.key] = t
    out.push(t)
  }
  out.sort(function (a, b) {
    return b.favTime - a.favTime
  })
  return out
}

export function capFavList(list, max) {
  const limit = typeof max === 'number' && max > 0 ? max : FAV_LIST_MAX
  const arr = Array.isArray(list) ? list : []
  if (arr.length <= limit) return arr
  return arr.slice(0, limit)
}

export function isFavInList(list, track) {
  const key = trackKey(track)
  if (!key) return false
  const arr = Array.isArray(list) ? list : []
  for (let i = 0; i < arr.length; i++) {
    if (trackKey(arr[i]) === key) return true
  }
  return false
}

export function toggleInFavList(list, track, now) {
  const cur = normalizeFavList(list)
  const key = trackKey(track)
  if (!key) return { list: cur, added: false, changed: false }
  let idx = -1
  for (let i = 0; i < cur.length; i++) {
    if (cur[i].key === key) {
      idx = i
      break
    }
  }
  if (idx >= 0) {
    cur.splice(idx, 1)
    return { list: cur, added: false, changed: true }
  }
  cur.unshift(normalizeFavTrack(track, now))
  return { list: cur, added: true, changed: true }
}

export default {
  FAV_LIST_MAX,
  normalizeFavTrack,
  normalizeFavList,
  capFavList,
  isFavInList,
  toggleInFavList,
}
