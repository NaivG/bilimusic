/**
 * 曲目同一性匹配（纯函数，不 import 任何 @system.* 模块，可被 Node 单测）
 *
 * 为什么需要它：播放队列与来源列表（收藏夹 / 官方推荐）解耦之后，
 * 「列表页点一首歌」不再等于「用整份列表重建队列」：
 *   - 点的歌可能已经在队列里（比如正从这份收藏夹连播）→ 应该跳播而不是重复插入；
 *   - 来源列表页要标出「队列里正在播的是哪一行」（列表 ≠ 队列，不能按下标对齐）。
 * 两处都依赖「怎么算同一首歌」，收进这一个模块。
 *
 * 匹配规则：
 *   1. 优先 bvid（B 站稿件唯一，收藏夹与推荐流都带）；
 *   2. 没有 bvid 时退化到 avid（收藏夹条目的 id / 热门条目的 aid）。
 * 两首歌只有一方带 bvid 时按 avid 对不上就当不同 —— 宁可重复入队，
 * 不要把两首不同的歌错判成同一首。
 */

/** 曲目的匹配键：'bv:BV1xx' / 'av:12345'，取不到任何标识时为 '' */
export function trackKey(t) {
  if (!t || typeof t !== 'object') return ''
  if (t.bvid) return 'bv:' + t.bvid
  const avid = t.id !== undefined && t.id !== null ? t.id : t.aid
  if (avid === undefined || avid === null || avid === '') return ''
  return 'av:' + avid
}

/** 是否同一首歌（任一方取不到键时一律 false） */
export function sameTrack(a, b) {
  const ka = trackKey(a)
  return !!ka && ka === trackKey(b)
}

/** 在曲目列表中找同一首歌的下标，找不到返回 -1 */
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
 * 曲目上的**易变取流字段**：带时效的 CDN 地址缓存（见 biliApi.resolveTrackUrls）。
 */
export const VOLATILE_TRACK_KEYS = ['playUrl', 'streams', 'url']

/** 是否带易变取流字段（不复制、不修改原对象） */
export function hasVolatileTrackFields(track) {
  if (!track || typeof track !== 'object') return false
  for (let i = 0; i < VOLATILE_TRACK_KEYS.length; i++) {
    if (VOLATILE_TRACK_KEYS[i] in track) return true
  }
  return false
}

/**
 * 去掉易变取流字段的曲目副本；本来就没有这些字段时原样返回同一个对象
 * （不额外分配）。只用于落盘 / 跨 VM 读回，当前 VM 内存里的队列不受影响。
 */
export function stripVolatileTrackFields(track) {
  if (!hasVolatileTrackFields(track)) return track
  const copy = Object.assign({}, track)
  for (let i = 0; i < VOLATILE_TRACK_KEYS.length; i++) {
    delete copy[VOLATILE_TRACK_KEYS[i]]
  }
  return copy
}

/**
 * 队列落盘 / 从 storage 读回时使用的净化版本：
 * 所有曲目去掉易变取流字段，其余顺序与对象原样保留。
 * 没有任何曲目带易变字段时返回原数组（零分配）。
 */
export function sanitizeQueueForStorage(list) {
  const arr = Array.isArray(list) ? list : []
  let out = null
  for (let i = 0; i < arr.length; i++) {
    const track = arr[i]
    if (!hasVolatileTrackFields(track)) continue
    if (!out) out = arr.slice()
    out[i] = stripVolatileTrackFields(track)
  }
  return out || arr
}

/** 原地摘掉一条曲目的易变取流字段（用于切歌后释放旧曲目的 CDN 地址内存） */
export function dropVolatileTrackFields(track) {
  if (!track || typeof track !== 'object') return
  for (let i = 0; i < VOLATILE_TRACK_KEYS.length; i++) {
    if (VOLATILE_TRACK_KEYS[i] in track) delete track[VOLATILE_TRACK_KEYS[i]]
  }
}

export default {
  trackKey,
  sameTrack,
  findTrackIndex,
  VOLATILE_TRACK_KEYS,
  hasVolatileTrackFields,
  stripVolatileTrackFields,
  sanitizeQueueForStorage,
  dropVolatileTrackFields,
}
