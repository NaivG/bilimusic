/**
 * B 站接口语义层。
 * 信封校验、WBI 补签、传输重试在 request.js / http.js。
 */

import {
  CONFIG,
  AUDIO_QUALITY,
  QUALITY_FALLBACK,
} from './config.js'
import {
  asStreamList,
  collectCandidates,
  filterFreshUrls,
  sortForPlayback,
  uniq,
} from './cdn.js'
import { signApp } from './crypto.js'
import { BiliApiException } from './errors.js'
import { buildQuery, rawFetch, biliHeaders } from './http.js'
import { getJson, getData } from './request.js'
import { classifyQuery, parseSearchResults, emptySearchResponse } from './search.js'
import { parseRecommendItem, parsePopularItem } from './feed.js'
import { getMid } from './session.js'

/* ------------------------------------------------------------ 用户资料 */

export async function getUserInfo() {
  try {
    const json = await getJson('/x/web-interface/nav')
    const data = (json && json.data) || {}
    return {
      isLogin: !!(data.isLogin || data.is_login),
      mid: Number(data.mid) || 0,
      uname: data.uname || '',
      face: data.face || '',
    }
  } catch (e) {
    if (
      e &&
      (e.isNotLogin ||
        e.code === -101 ||
        e.code === -111 ||
        (e instanceof BiliApiException && e.isNotLogin))
    ) {
      return { isLogin: false, mid: 0, uname: '', face: '' }
    }
    throw e
  }
}

/* ---------------------------------------------------------------- 稿件详情 */

export async function getVideoInfo(bvid) {
  try {
    const data = await getData('/x/web-interface/view', { params: { bvid } })
    if (!data || typeof data !== 'object') return null
    const owner = data.owner || {}
    const pages = (Array.isArray(data.pages) ? data.pages : []).map(function (p) {
      return {
        cid: String(p.cid || ''),
        part: p.part || '',
        duration: Number(p.duration) || 0,
      }
    })
    return {
      bvid: data.bvid || bvid,
      aid: Number(data.aid) || 0,
      title: data.title || '',
      cover: data.pic || '',
      artist: owner.name || '未知作者',
      duration: Number(data.duration) || 0,
      cid: pages[0] ? pages[0].cid : String(data.cid || ''),
      pages,
    }
  } catch (e) {
    console.warn('[BiliAPI] getVideoInfo 失败', bvid, e && e.message)
    return null
  }
}

/* ------------------------------------------------------------------- 搜索 */

export async function search(query, opts) {
  const o = opts || {}
  const q = classifyQuery(query)
  if (!q.value) return emptySearchResponse(query)

  if (q.kind === 'bvid') {
    const info = await getVideoInfo(q.value)
    if (!info) return emptySearchResponse(q.value)
    return {
      keyword: q.value,
      results: [
        {
          id: info.bvid,
          title: info.title,
          subtitle: info.artist,
          coverUrl: info.cover,
          type: 'video',
          bvid: info.bvid,
          playable: true,
        },
      ],
      hasMore: false,
      page: 1,
      totalResults: 1,
    }
  }

  const json = await getJson('/x/web-interface/search/all/v2', {
    params: { keyword: q.value, page: o.page || 1 },
  })
  return parseSearchResults(json.data, q.value)
}

/* --------------------------------------------------------------- 推荐/热门 */

export async function getRecommendResources(freshIdx, force) {
  const idx = freshIdx || 1
  const ps = CONFIG.RECOMMEND_PAGE_SIZE

  if (force !== 'popular') {
    try {
      const data = await getData('/x/web-interface/index/top/feed/rcmd', {
        params: { ps, fresh_idx: idx, fresh_idx_1h: idx },
      })
      const items = (data && data.item) || []
      return {
        tracks: items.map(parseRecommendItem).filter(Boolean),
        hasMore: items.length > 0,
        nextIdx: idx + 1,
        source: 'rcmd',
      }
    } catch (e) {
      if (force === 'rcmd') throw e
      console.warn('[BiliAPI] 推荐流失败，改走热门兜底:', e && e.message)
    }
  }

  const data = await getData('/x/web-interface/popular', {
    params: { ps, pn: idx },
  })
  const list = (data && data.list) || []
  return {
    tracks: list.map(parsePopularItem).filter(Boolean),
    hasMore: !(data && data.no_more),
    nextIdx: idx + 1,
    source: 'popular',
  }
}

/* ------------------------------------------------------------------- 取流 */

function pickDashStream(data, qualityId) {
  const dash = data && data.dash
  if (!dash || typeof dash !== 'object') return null

  const all = []
  const audioTiers = new Set()
  const pushList = function (list, isAudioTier) {
    const arr = asStreamList(list)
    for (let i = 0; i < arr.length; i++) {
      all.push(arr[i])
      if (isAudioTier) audioTiers.add(arr[i])
    }
  }
  pushList(dash.audio, true)
  const flac = dash.flac
  if (flac && typeof flac === 'object') {
    pushList(flac.dash || flac.audio, false)
  }
  const dolby = dash.dolby
  if (dolby && typeof dolby === 'object') {
    pushList(dolby.audio || dolby.dash, false)
  }

  const usable = all.filter(function (s) {
    return collectCandidates(s).length > 0
  })
  if (!usable.length) return null

  const requested = String(qualityId || AUDIO_QUALITY.HIGH)
  const order = [requested].concat(QUALITY_FALLBACK)
  let picked = null
  for (let i = 0; i < order.length && !picked; i++) {
    const q = order[i]
    for (let j = 0; j < usable.length; j++) {
      const s = usable[j]
      if (String(s.id) === q) {
        picked = s
        break
      }
    }
  }
  if (!picked) {
    const byBandwidth = usable.slice().sort(function (a, b) {
      return (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0)
    })
    picked = byBandwidth[0]
  }

  // 候选跨音质档拍平：所选档的候选排最前，其余档按「常规音质档（dash.audio）
  // 优先、带宽从高到低，flac/dolby 垫底」补齐。只取单档时，一旦该档全是
  // 403 的 upos/edge，另一档里能用的 mcdn 就永远轮不到。
  const others = usable.filter(function (s) {
    return s !== picked
  })
  others.sort(function (a, b) {
    const pa = audioTiers.has(a) ? 1 : 0
    const pb = audioTiers.has(b) ? 1 : 0
    if (pa !== pb) return pb - pa
    return (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0)
  })
  const tiers = [picked].concat(others)
  let flat = []
  for (let i = 0; i < tiers.length; i++) {
    flat = flat.concat(sortForPlayback(collectCandidates(tiers[i])))
  }
  const candidates = uniq(flat)

  const qid = String(picked.id)
  return {
    url: candidates[0],
    candidates,
    qualityId: qid,
    codecs: picked.codecs || (qid === '30251' ? '' : 'mp4a.40.2'),
    mimeType: picked.mimeType || (qid === '30251' ? 'audio/flac' : 'audio/mp4'),
    streamType: 'dash',
    bandwidth: Number(picked.bandwidth) || 0,
  }
}

export async function getAudioStreamInfo(bvid, cid, qualityId) {
  const params = {
    bvid,
    cid,
    fnval: '4048',
    fnver: 0,
    fourk: 1,
    platform: 'pc',
    high_quality: 1,
  }
  let data
  try {
    data = await getData('/x/player/wbi/playurl', { params, signed: true })
  } catch (e) {
    // 旧路径兜底：个别稿件/节点 wbi 入口异常时仍可用非 wbi 入口取流。
    if (
      e instanceof BiliApiException &&
      (e.code === -404 || e.code === -400 || e.code === -326 || e.isNotFound)
    ) {
      data = await getData('/x/player/playurl', { params })
    } else {
      throw e
    }
  }

  const stream = pickDashStream(data, qualityId)
  if (stream) return stream

  // 回退：少数稿件没有独立音轨，用合流文件（音轨可正常出声）
  if (data && Array.isArray(data.durl) && data.durl.length) {
    const seg = data.durl[0]
    const urls = sortForPlayback(
      uniq([seg.url].concat(seg.backup_url || seg.backupUrl || []).filter(Boolean))
    )
    if (urls.length) {
      return {
        url: urls[0],
        candidates: urls,
        qualityId: 'durl',
        codecs: '',
        mimeType: '',
        streamType: 'durl',
        bandwidth: 0,
      }
    }
  }
  throw new Error('接口未返回可用音频流')
}

export async function resolveStream(track, opts) {
  const o = opts || {}
  if (!track || !track.bvid) throw new Error('曲目缺少 bvid，无法取流')
  const qualityId = o.qualityId || AUDIO_QUALITY.HIGH

  if (!o.force && Array.isArray(track.streams) && track.streams.length) {
    const margin =
      typeof o.marginSec === 'number' ? o.marginSec : CONFIG.URL_TTL_MARGIN
    const fresh = filterFreshUrls(track.streams, Date.now(), margin)
    if (fresh.length) {
      track.streams = fresh
      return {
        url: fresh[0],
        candidates: fresh,
        qualityId: track.qualityId || qualityId,
        codecs: track.codecs || 'mp4a.40.2',
        mimeType: track.mimeType || 'audio/mp4',
        streamType: track.streamType || 'dash',
        bandwidth: Number(track.bandwidth) || 0,
      }
    }
  }

  let cid = Number(track.cid) || 0
  if (!cid) {
    const info = await getVideoInfo(track.bvid)
    if (!info || !info.cid) throw new Error('拿不到稿件 cid，无法取流')
    cid = Number(info.cid) || info.cid
    track.cid = cid
    if (!track.duration && info.duration) track.duration = info.duration
    if (!track.cover && info.cover) track.cover = info.cover
    if ((!track.artist || track.artist === '未知') && info.artist) {
      track.artist = info.artist
    }
    if (!track.title && info.title) track.title = info.title
  }

  const stream = await getAudioStreamInfo(track.bvid, cid, qualityId)
  track.streams = stream.candidates
  track.qualityId = stream.qualityId
  track.codecs = stream.codecs
  track.mimeType = stream.mimeType
  track.streamType = stream.streamType
  track.bandwidth = stream.bandwidth
  return stream
}

/* --------------------------------------------------------------- 收藏夹 */

export async function getCreatedFavFolders(mid) {
  const uid = mid || getMid()
  if (!uid) throw new Error('未登录，无法获取收藏夹')
  const data = await getData('/x/v3/fav/folder/created/list-all', {
    params: { up_mid: uid },
  })
  const list = data && Array.isArray(data.list) ? data.list : []
  return list.map(function (f) {
    return {
      mediaId: Number(f.id),
      title: f.title || '默认收藏夹',
      count: Number(f.media_count) || 0,
      cover: f.cover || '',
    }
  })
}

export function toTrack(m) {
  const upper = (m && m.upper) || {}
  return {
    id: m.id,
    bvid: m.bvid || m.bv_id || '',
    cid: Number(m.cid) || 0,
    title: m.title || '未知',
    artist: upper.name || '未知',
    cover: m.cover || '',
    duration: Number(m.duration) || 0,
  }
}

export async function getFavResources(mediaId, pn, ps) {
  const page = pn || 1
  const pageSize = ps || CONFIG.FAV_PAGE_SIZE
  const data = await getData('/x/v3/fav/resource/list', {
    params: { media_id: mediaId, pn: page, ps: pageSize, platform: 'web' },
  })
  const medias = data && Array.isArray(data.medias) ? data.medias : []
  return {
    tracks: medias
      .filter(function (m) {
        return m && m.attr !== 1
      })
      .map(toTrack),
    hasMore: !!(data && data.has_more),
    total: (data && data.info && data.info.media_count) || 0,
  }
}

/* --------------------------------------------------- TV 端扫码（passport） */

async function passportPost(path, params) {
  const signed = signApp(
    params,
    CONFIG.LOGIN.TV_APPKEY,
    CONFIG.LOGIN.TV_APPSEC
  )
  const res = await rawFetch({
    url: CONFIG.BILI_PASSPORT + path,
    method: 'POST',
    headers: biliHeaders({
      'Content-Type': 'application/x-www-form-urlencoded',
    }),
    body: buildQuery(signed),
    responseType: 'json',
    withCookie: false,
    retry: true,
    timeout: 15000,
  })
  return res.json || {}
}

export async function tvGenerateQrCode() {
  const body = await passportPost('/x/passport-tv-login/qrcode/auth_code', {
    local_id: CONFIG.LOGIN.TV_LOCAL_ID,
    ts: Math.floor(Date.now() / 1000),
  })
  if (body.code !== 0 || !body.data) {
    throw new Error(
      '申请二维码失败：code=' + body.code + ' ' + (body.message || '')
    )
  }
  const url = body.data.url
  const authCode = body.data.auth_code
  if (!url || !authCode) throw new Error('申请二维码失败：返回缺少 url/auth_code')
  return { url, authCode }
}

export function tvPollQrCode(authCode) {
  return passportPost('/x/passport-tv-login/qrcode/poll', {
    auth_code: authCode,
    local_id: CONFIG.LOGIN.TV_LOCAL_ID,
    ts: Math.floor(Date.now() / 1000),
  })
}

export default {
  getUserInfo,
  getVideoInfo,
  search,
  getRecommendResources,
  getAudioStreamInfo,
  resolveStream,
  getCreatedFavFolders,
  getFavResources,
  toTrack,
  tvGenerateQrCode,
  tvPollQrCode,
}
