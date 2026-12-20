/**
 * 曲目形状归一化与同一性匹配（纯函数）
 *
 * 队列/收藏/历史存盘时只留稳定字段，剥掉带时效的取流地址
 * （streams / url / playUrl / qualityId 等），避免下次启动拿到死链 403。
 */

/** 曲目匹配键：'bv:BV...' 或 'av:12345'；取不到返回 '' */
export function trackKey(t) {
  if (!t || typeof t !== 'object') return ''
  if (t.bvid) return 'bv:' + t.bvid
  const avid = t.id !== undefined && t.id !== null ? t.id : t.aid
  if (avid === undefined || avid === null || avid === '') return ''
  return 'av:' + avid
}

export function sameTrack(a, b) {
  const ka = trackKey(a)
  return !!ka && ka === trackKey(b)
}

export function findTrackIndex(list, track) {
  const key = trackKey(track)
  if (!key) return -1
  const arr = list || []
  for (let i = 0; i < arr.length; i++) {
    if (trackKey(arr[i]) === key) return i
  }
  return -1
}

/**
 * 把任意来源（推荐/搜索/收藏/队列）的曲目统一成白名单形状。
 * 无法确定同一性的条目返回 null。
 */
export function normalizeTrack(raw) {
  if (!raw || typeof raw !== 'object') return null
  const bvid = String(raw.bvid || '')
  let id = raw.id
  if ((id === undefined || id === null || id === '') && raw.aid !== undefined) {
    id = raw.aid
  }
  if ((id === undefined || id === null || id === '') && !bvid) return null
  if ((id === undefined || id === null || id === '') && bvid) id = bvid
  return {
    id,
    bvid,
    cid: Number(raw.cid) > 0 ? Number(raw.cid) : 0,
    title: String(raw.title || raw.name || '未知'),
    artist: String(raw.artist || raw.owner || '未知'),
    cover: String(raw.cover || raw.pic || ''),
    duration: Number(raw.duration) > 0 ? Math.floor(Number(raw.duration)) : 0,
  }
}

/** 批量归一化并剔除无效项（保留顺序，允许重复，由调用方决定是否去重） */
export function normalizeTrackList(rawList) {
  const arr = Array.isArray(rawList) ? rawList : []
  const out = []
  for (let i = 0; i < arr.length; i++) {
    const t = normalizeTrack(arr[i])
    if (t) out.push(t)
  }
  return out
}

/** 去重（按 trackKey 保留首次出现） */
export function dedupeTracks(rawList) {
  const list = normalizeTrackList(rawList)
  const seen = {}
  const out = []
  for (let i = 0; i < list.length; i++) {
    const key = trackKey(list[i])
    if (!key || seen[key]) continue
    seen[key] = true
    out.push(list[i])
  }
  return out
}

export default {
  trackKey,
  sameTrack,
  findTrackIndex,
  normalizeTrack,
  normalizeTrackList,
  dedupeTracks,
}
