/**
 * 搜索：输入分派 + 结果解析（纯函数）
 * 与 extension/src/core/search.js 同源。
 */

import { av2bv, extractAid, extractBvid } from './av_bv.js'

export const COVER_THUMB_SUFFIX = '@672w_378h'

export const RESULT_TYPES = ['video', 'album', 'author', 'bangumi', 'topic', 'upuser']

export const RESULT_TYPE_LABELS = {
  video: '视频',
  album: '专辑',
  author: 'UP主',
  bangumi: '番剧',
  topic: '话题',
  upuser: '用户',
}

export function mapResultType(raw) {
  switch (raw) {
    case 'video':
    case 'album':
    case 'author':
    case 'media_bangumi':
    case 'topic':
    case 'upuser':
      return raw === 'media_bangumi' ? 'bangumi' : raw
    default:
      return null
  }
}

const NAMED_ENTITIES = {
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  nbsp: ' ',
}

function decodeEntities(raw) {
  if (raw.indexOf('&') < 0) return raw
  const entityPattern = /&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|[a-zA-Z][a-zA-Z0-9]*);/g
  return raw.replace(entityPattern, function (match, body) {
    if (body.charAt(0) !== '#') {
      const named = NAMED_ENTITIES[body]
      return named === undefined ? match : named
    }
    const hex = body.length > 1 && (body.charAt(1) === 'x' || body.charAt(1) === 'X')
    const code = Number.parseInt(body.slice(hex ? 2 : 1), hex ? 16 : 10)
    if (!isFinite(code) || code <= 0 || code > 0x10ffff) return match
    if (code >= 0xd800 && code <= 0xdfff) return match
    return String.fromCodePoint(code)
  })
}

export function cleanTitle(raw) {
  if (raw === undefined || raw === null) return ''
  let title = String(raw)
  if (title.indexOf('<em') >= 0 && title.indexOf('</em>') >= 0) {
    title = title.replace(/<[^>]*>/g, '')
  }
  return decodeEntities(title)
}

export function buildSubtitle(json, type) {
  switch (type) {
    case 'video': {
      const author = json.author === undefined ? '未知作者' : json.author
      const tag = json.tag === undefined ? '' : json.tag
      return decodeEntities(author + ' - ' + tag)
    }
    case 'author':
      return (json.fans === undefined ? '' : json.fans) + ' 粉丝'
    case 'album':
      return decodeEntities(String(json.author === undefined ? '未知作者' : json.author))
    case 'bangumi':
      return decodeEntities(String(json.desc === undefined ? '' : json.desc))
    case 'topic':
      return (json.thread === undefined ? 0 : json.thread) + ' 讨论'
    case 'upuser':
      return decodeEntities(String(json.uname === undefined ? '' : json.uname))
    default:
      return ''
  }
}

export function normalizeCover(raw) {
  const cover = String(raw || '')
  if (!cover) return ''
  if (cover.indexOf('http') === 0) return cover
  if (cover.slice(0, 2) === '//') return 'https:' + cover
  return cover
}

function firstNonNull(vals) {
  for (let i = 0; i < vals.length; i++) {
    const v = vals[i]
    if (v !== undefined && v !== null) return v
  }
  return ''
}

export function parseSearchItem(json, type) {
  if (!json || typeof json !== 'object') return null
  const id = firstNonNull([json.bvid, json.mid, json.season_id])
  const bvid = json.bvid || ''
  return {
    id: String(id),
    title: cleanTitle(json.title),
    subtitle: buildSubtitle(json, type),
    coverUrl: normalizeCover(json.pic),
    type,
    bvid,
    playable: type === 'video' && !!bvid,
  }
}

export function parseSearchResults(data, query) {
  const groups = data && Array.isArray(data.result) ? data.result : []
  const results = []
  let total = 0
  for (let i = 0; i < groups.length; i++) {
    const group = groups[i]
    if (!group || typeof group !== 'object') continue
    const mapped = mapResultType(group.result_type)
    if (!mapped) continue
    const items = Array.isArray(group.data) ? group.data : []
    for (let j = 0; j < items.length; j++) {
      const parsed = parseSearchItem(items[j], mapped)
      if (parsed) results.push(parsed)
    }
    total += items.length
  }
  const page = data && Number.isInteger(data.page) ? data.page : 1
  const numPages = data && Number.isInteger(data.numPages) ? data.numPages : 1
  return {
    keyword: query,
    results,
    hasMore: page < numPages,
    page,
    totalResults: total,
  }
}

export function emptySearchResponse(query) {
  return { keyword: query, results: [], hasMore: false, page: 0, totalResults: 0 }
}

export function classifyQuery(raw) {
  const trimmed = String(raw || '').trim()
  if (!trimmed) return { kind: 'keyword', value: '' }
  const bvid = extractBvid(trimmed)
  if (bvid) return { kind: 'bvid', value: bvid }
  const aid = extractAid(trimmed)
  if (aid > 0) return { kind: 'bvid', value: av2bv(aid) }
  return { kind: 'keyword', value: trimmed }
}

export default {
  COVER_THUMB_SUFFIX,
  RESULT_TYPES,
  RESULT_TYPE_LABELS,
  mapResultType,
  cleanTitle,
  buildSubtitle,
  normalizeCover,
  parseSearchItem,
  parseSearchResults,
  emptySearchResponse,
  classifyQuery,
}
