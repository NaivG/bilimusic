/**
 * 推荐流 / 热门列表条目 → 播放曲目（纯函数）
 * 丢弃广告、直播、番剧等不可用 UGC 的条目。
 */

export function parseRecommendItem(item) {
  if (!item || typeof item !== 'object') return null
  if (item.goto !== 'av') return null
  if (!item.bvid) return null
  const owner = item.owner || {}
  return {
    id: item.id !== undefined && item.id !== null ? item.id : item.aid,
    bvid: item.bvid,
    cid: Number(item.cid) > 0 ? Number(item.cid) : 0,
    title: item.title || '未知',
    artist: owner.name || '未知',
    cover: item.pic || '',
    duration: Number(item.duration) > 0 ? Number(item.duration) : 0,
  }
}

export function parsePopularItem(item) {
  if (!item || typeof item !== 'object') return null
  if (item.redirect_url) return null
  if (!item.bvid) return null
  const owner = item.owner || {}
  return {
    id: item.aid,
    bvid: item.bvid,
    cid: Number(item.cid) > 0 ? Number(item.cid) : 0,
    title: item.title || '未知',
    artist: owner.name || '未知',
    cover: item.pic || '',
    duration: Number(item.duration) > 0 ? Number(item.duration) : 0,
  }
}

export default { parseRecommendItem, parsePopularItem }
