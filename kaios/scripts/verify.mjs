/**
 * KaiOS 离线自检（纯 Node，无网络 / 无真机）。
 *
 *   cd kaios && npm run verify
 *
 * 覆盖：
 *   1. 纯逻辑：MD5 / WBI / APP 签名、AV↔BV、搜索解析、CDN 时效、
 *      曲目归一化、本地收藏 / 历史、格式工具、QR 矩阵（对照 Python qrcode 夹具）
 *   2. 平台契约：k25 / k3x 导出齐全；共享 ui/core 不出现 moz* 或 b2g 调用
 *   3. 平台适配器：mock Gecko/WebAPI 验证 2.5 与 3.x 的 activity / audio /
 *      settings / contacts / power / alarms / deviceStorage / capabilities /
 *      notifications / systemMessages / http / appStorage
 *   4. core 集成（经 @platform → k25 + mock XHR）：会话 Cookie、WBI 签名、
 *      风控补签重试、v_voucher 识别、推荐流 / 热门兜底、DASH 选流、
 *      收藏夹解析、本地曲库持久化、播放器取消令牌
 */

import { readFileSync, readdirSync, statSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { register } from 'node:module'

import {
  md5,
  deriveMixinKey,
  filterWbiValue,
  signWbi,
  signApp,
} from '../src/core/crypto.js'
import { av2bv, extractBvid, extractAid } from '../src/core/av_bv.js'
import {
  urlDeadline,
  isUrlFresh,
  filterFreshUrls,
  uniq,
  collectCandidates,
  asStreamList,
  cdnNodeClass,
  sortForPlayback,
  audioMimeForStream,
  retypeAudioBlob,
} from '../src/core/cdn.js'
import {
  mapResultType,
  cleanTitle,
  buildSubtitle,
  normalizeCover,
  parseSearchItem,
  parseSearchResults,
  emptySearchResponse,
  classifyQuery,
  RESULT_TYPES,
} from '../src/core/search.js'
import {
  trackKey,
  sameTrack,
  findTrackIndex,
  normalizeTrack,
  dedupeTracks,
} from '../src/core/tracks.js'
import {
  FAV_LIST_MAX,
  normalizeFavTrack,
  normalizeFavList,
  capFavList,
  toggleInFavList,
  isFavInList,
} from '../src/core/fav_local.js'
import {
  normalizeHistoryList,
  addToHistory,
  clearHistory,
} from '../src/core/history.js'
import { parseRecommendItem, parsePopularItem } from '../src/core/feed.js'
import {
  formatDuration,
  formatBytes,
  thumbUrl,
  errorMessage,
} from '../src/core/format.js'
import { encode, toSvg } from '../src/core/qr_encode.js'
import {
  CONFIG,
  AUDIO_QUALITY,
  QUALITY_FALLBACK,
  RISK_CODES,
  MAX_ATTEMPTS,
  isRetryableStatus,
} from '../src/core/config.js'
import {
  BiliApiException,
  BiliNetworkException,
  BiliParseException,
} from '../src/core/errors.js'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const ROOT = path.resolve(HERE, '..')

let pass = 0
let fail = 0
const failures = []

function eq(actual, expected, label) {
  const a = JSON.stringify(actual)
  const e = JSON.stringify(expected)
  if (a === e) {
    pass++
    return
  }
  fail++
  failures.push(`${label}\n    期望 ${e}\n    实际 ${a}`)
}

function ok(cond, label, detail) {
  if (cond) {
    pass++
    return
  }
  fail++
  failures.push(label + (detail ? `\n    ${detail}` : ''))
}

function section(name) {
  process.stdout.write(`\n${name}\n`)
}

async function rejects(promise, label, check) {
  try {
    await promise
  } catch (e) {
    if (check) {
      try {
        const res = check(e)
        if (res === false) {
          fail++
          failures.push(`${label}\n    异常不符合预期: ${e && (e.name || '')} ${e && e.message}`)
          return e
        }
      } catch (err) {
        fail++
        failures.push(`${label}\n    校验异常: ${err && err.message}`)
        return e
      }
    }
    pass++
    return e
  }
  fail++
  failures.push(`${label}\n    期望 reject 但 resolve 了`)
  return null
}

const savedGlobals = new Map()
function setGlobal(name, value) {
  if (!savedGlobals.has(name)) {
    savedGlobals.set(name, Object.getOwnPropertyDescriptor(globalThis, name))
  }
  Object.defineProperty(globalThis, name, {
    value,
    configurable: true,
    writable: true,
    enumerable: true,
  })
}
function restoreGlobal(name) {
  const desc = savedGlobals.get(name)
  if (desc === undefined) {
    try {
      delete globalThis[name]
    } catch (e) {}
  } else if (desc) {
    Object.defineProperty(globalThis, name, desc)
  }
}

/* ================================================================== *
 * 1. 纯逻辑
 * ================================================================== */

function runPureTests() {
  section('[1] MD5 / WBI / APP 签名')
  eq(md5(''), 'd41d8cd98f00b204e9800998ecf8427e', 'md5 空串')
  eq(md5('abc'), '900150983cd24fb0d6963f7d28e17f72', 'md5 "abc"')
  eq(md5('message digest'), 'f96b697d7cb7938d525a2f31aaf161d0', 'md5 "message digest"')
  eq(md5('中文测试'), '089b4943ea034acfa445d050c7913e55', 'md5 中文 UTF-8')
  ok(/^[0-9a-f]{32}$/.test(md5('测试')), 'md5 中文 32 位小写十六进制')

  const imgKey = '7cd084941338484aae1ad9425b84077c'
  const subKey = '4932caff0ff746eab6f01bf08b70ac45'
  const mixin = deriveMixinKey(imgKey, subKey)
  eq(mixin, 'ea1db124af3c7062474693fa704f4ff8', 'WBI mixin_key 派生')
  const signed = signWbi(
    { foo: 114, bar: 514, zab: 1919810 },
    mixin,
    1702204169
  )
  eq(
    `bar=${signed.bar}&foo=${signed.foo}&wts=${signed.wts}&zab=${signed.zab}&w_rid=${signed.w_rid}`,
    'bar=514&foo=114&wts=1702204169&zab=1919810&w_rid=8f6f2b5b3d485fe1886cec6a0be8c5d4',
    'WBI 官方向量 w_rid'
  )
  eq(filterWbiValue("a!b(c)d*e"), 'abcde', "WBI 过滤 !'()*")
  let shortThrew = false
  try {
    deriveMixinKey('short', 'also')
  } catch (e) {
    shortThrew = true
  }
  ok(shortThrew, 'WBI 口令不足 64 位抛错')

  const appSigned = signApp(
    { local_id: 0, ts: 1702204169 },
    CONFIG.LOGIN.TV_APPKEY,
    CONFIG.LOGIN.TV_APPSEC
  )
  eq(
    appSigned.sign,
    md5(
      'appkey=' +
        CONFIG.LOGIN.TV_APPKEY +
        '&local_id=0&ts=1702204169' +
        CONFIG.LOGIN.TV_APPSEC
    ),
    'APP 签名（TV 扫码）按 key 升序'
  )
  ok(appSigned.appkey === CONFIG.LOGIN.TV_APPKEY, 'APP 签名带 appkey')

  section('[2] AV → BV（无 BigInt，适配 Gecko 48）')
  eq(av2bv(1), 'BV1xx411c7mQ', 'av1')
  eq(av2bv(2), 'BV1xx411c7mD', 'av2')
  eq(av2bv(99), 'BV1xx411c7mj', 'av99')
  eq(av2bv(170001), 'BV17x411w7KC', 'av170001')
  eq(av2bv(1234567), 'BV1vx411T7HC', 'av1234567')
  eq(av2bv(888888888), 'BV14K4y1g74T', 'av888888888')
  eq(extractBvid('  https://www.bilibili.com/video/BV1xx411c7mD?spm='), 'BV1xx411c7mD', 'extractBvid URL')
  eq(extractBvid('随便一首'), '', 'extractBvid 非 BV')
  eq(extractAid('AV170001'), 170001, 'extractAid 大写')
  eq(extractAid('av170001'), 170001, 'extractAid 小写')
  eq(extractAid('170001'), 0, 'extractAid 无前缀')

  section('[3] 搜索输入分派与结果解析')
  eq(classifyQuery('BV1xx411c7mD'), { kind: 'bvid', value: 'BV1xx411c7mD' }, 'BV 直查')
  eq(classifyQuery('AV170001'), { kind: 'bvid', value: 'BV17x411w7KC' }, 'AV 转 BV')
  eq(classifyQuery('周杰伦'), { kind: 'keyword', value: '周杰伦' }, '关键词')
  eq(classifyQuery('   '), { kind: 'keyword', value: '' }, '空白输入')
  eq(mapResultType('video'), 'video', 'result_type video')
  eq(mapResultType('media_bangumi'), 'bangumi', 'result_type 番剧')
  eq(mapResultType('bili_user'), null, '未知 result_type')
  eq(cleanTitle('<em>周杰伦</em> - 晴天'), '周杰伦 - 晴天', '剥 em 标签')
  eq(cleanTitle('&quot;晴天&quot; &#x27;x&#x27; &amp; ok'), '"晴天" \'x\' & ok', '解 HTML 实体')
  eq(cleanTitle('&#x1F600;'), '😀', '解星界码点')
  ok(cleanTitle('&#xD800;') === '&#xD800;', '代理区实体原样保留')
  eq(buildSubtitle({ author: 'UP', tag: '音乐' }, 'video'), 'UP - 音乐', '视频副标题')
  eq(buildSubtitle({ fans: 1234 }, 'author'), '1234 粉丝', 'UP 主副标题')
  eq(normalizeCover('//i0.hdslb.com/a.jpg'), 'https://i0.hdslb.com/a.jpg', '协议相对封面')
  const searchParsed = parseSearchResults(
    {
      result: [
        {
          result_type: 'video',
          data: [
            {
              bvid: 'BV17x411w7KC',
              title: '<em>晴天</em>',
              author: '周杰伦',
              tag: '音乐',
              pic: '//i0.hdslb.com/a.jpg',
            },
          ],
        },
        { result_type: 'bili_user', data: [{ uname: 'skip' }] },
      ],
      page: 1,
      numPages: 2,
    },
    '晴天'
  )
  eq(searchParsed.results.length, 1, '只保留识别出的结果组')
  ok(searchParsed.results[0].playable === true, '视频结果可播放')
  eq(searchParsed.results[0].title, '晴天', '搜索结果标题已清洗')
  eq(searchParsed.hasMore, true, 'page<numPages => hasMore')
  eq(emptySearchResponse('x').page, 0, 'emptySearchResponse page=0')
  eq(RESULT_TYPES.length, 6, '六种结果类型')

  section('[4] CDN 地址时效与候选')
  const deadline = 1700000000
  const base = `https://upos.example.com/x.m4s?deadline=${deadline}&foo=1`
  eq(urlDeadline(base), deadline, 'deadline 解析')
  eq(urlDeadline('https://x/y.m4s'), 0, '无 deadline')
  eq(isUrlFresh(base, deadline * 1000 - 600 * 1000, 300), true, '余量充足')
  eq(isUrlFresh(base, deadline * 1000 - 100 * 1000, 300), false, '余量不足视为过期')
  eq(filterFreshUrls(['https://x/y.m4s', base], deadline * 1000 - 100 * 1000, 300).length, 1, '过滤过期候选')
  eq(uniq(['a', '', 'b', 'a', 'c']), ['a', 'b', 'c'], '去重保序')
  eq(
    collectCandidates({ baseUrl: 'u1', backupUrl: ['u2', 'u1'] }),
    ['u1', 'u2'],
    '主地址 + backup 去重'
  )
  eq(asStreamList({ id: 1 }).length, 1, '单对象转数组')
  eq(asStreamList(null).length, 0, 'null 转空数组')
  eq(cdnNodeClass('https://upos-sz-mirror08c.bilivideo.com/x.m4s'), 'upos', '节点类 upos')
  eq(cdnNodeClass('https://xy112x1x130x19xy.mcdn.bilivideo.cn:8082/x.m4s'), 'mcdn', '节点类 mcdn')
  eq(cdnNodeClass('https://b-baaca.edge.mountaintoys.cn:4483/x.m4s'), 'edge', '节点类 edge')
  eq(cdnNodeClass('https://cdn.example/x.m4s'), 'other', '节点类 other')
  const mcdnUrl = 'https://xy.mcdn.bilivideo.cn:8082/m.m4s'
  const uposA = 'https://upos-sz-mirror01.bilivideo.com/a.m4s'
  const uposB = 'https://upos-sz-mirror02.bilivideo.com/b.m4s'
  const edgeUrl = 'https://b-x.edge.mountaintoys.cn:4483/e.m4s'
  eq(
    sortForPlayback([uposA, mcdnUrl, edgeUrl, uposB]),
    [mcdnUrl, uposA, edgeUrl, uposB],
    '候选排序：mcdn 提前，其余保序'
  )
  eq(audioMimeForStream({ mimeType: 'audio/mp4' }), 'audio/mp4', 'Blob MIME 保留 audio/mp4')
  eq(audioMimeForStream({ mimeType: 'video/mp4' }), 'audio/mp4', 'Blob MIME 纠正 video/mp4')
  eq(audioMimeForStream({ mimeType: 'audio/m4a' }), 'audio/mp4', 'Blob MIME 归一非标准 audio/m4a')
  eq(
    audioMimeForStream({ mimeType: 'application/octet-stream' }),
    'audio/mp4',
    'Blob MIME 兜底 audio/mp4'
  )
  eq(audioMimeForStream({ mimeType: 'audio/flac' }), 'audio/flac', 'Blob MIME 保留 audio/flac')
  eq(audioMimeForStream({}), 'audio/mp4', '缺 mimeType 默认 audio/mp4')
  const videoTypedBlob = new Blob(['abcd'], { type: 'video/mp4' })
  const fixedAudioBlob = retypeAudioBlob(videoTypedBlob, 'audio/mp4')
  eq(fixedAudioBlob.type, 'audio/mp4', 'Blob 重包装为 audio/mp4')
  eq(fixedAudioBlob.size, 4, 'Blob 重包装保留字节数')
  ok(retypeAudioBlob(fixedAudioBlob, 'audio/mp4') === fixedAudioBlob, '同 MIME 不重复包装')

  section('[5] 曲目归一化 / 本地收藏 / 历史')
  const rawTrack = {
    id: 42,
    bvid: 'BV17x411w7KC',
    cid: 99,
    title: '晴天',
    artist: '周杰伦',
    cover: 'https://i0.hdslb.com/a.jpg',
    duration: 269.7,
    streams: ['https://expired.example/x.m4s'],
    qualityId: '30280',
  }
  const norm = normalizeTrack(rawTrack)
  eq(norm.cid, 99, '归一化保留 cid')
  eq(norm.duration, 269, 'duration 取整')
  ok(!('streams' in norm) && !('qualityId' in norm), '归一化剥掉易变取流字段')
  eq(trackKey(norm), 'bv:BV17x411w7KC', 'trackKey 优先 bvid')
  eq(trackKey({ id: 7 }), 'av:7', '无 bvid 退化 avid')
  ok(sameTrack(norm, rawTrack), 'sameTrack 匹配')
  eq(findTrackIndex([rawTrack], norm), 0, 'findTrackIndex')
  eq(dedupeTracks([rawTrack, { ...rawTrack }]).length, 1, 'dedupeTracks')

  const now = 1700000000000
  const fav = normalizeFavTrack(rawTrack, now)
  eq(fav.key, 'bv:BV17x411w7KC', '收藏归一化 key')
  ok(!('streams' in fav), '收藏剥掉 CDN 字段')
  const toggled = toggleInFavList([], rawTrack, now)
  ok(toggled.added === true && toggled.changed === true, '空表 toggle 收藏')
  ok(isFavInList(toggled.list, rawTrack), 'isFavInList 命中')
  const untoggled = toggleInFavList(toggled.list, rawTrack, now + 1)
  ok(untoggled.added === false && untoggled.list.length === 0, '再次 toggle 取消收藏')
  eq(normalizeFavList([rawTrack, { ...rawTrack, favTime: 1 }]).length, 1, '收藏列表去重')
  eq(capFavList([1, 2, 3], 2), [1, 2], 'capFavList 截断')
  eq(FAV_LIST_MAX, 500, 'FAV_LIST_MAX=500')

  const hist1 = addToHistory([], rawTrack, now, 100)
  eq(hist1.length, 1, '历史新增')
  eq(hist1[0].playedAt, now, '历史 playedAt')
  const hist2 = addToHistory(hist1, rawTrack, now + 10, 100)
  eq(hist2.length, 1, '历史重复曲目去重')
  const hist3 = addToHistory(hist2, { ...rawTrack, bvid: 'BV1xx411c7mD', id: 2, title: '第二首' }, now + 20, 100)
  eq(hist3.length, 2, '历史两条')
  eq(hist3[0].bvid, 'BV1xx411c7mD', '历史按时间倒序')
  eq(normalizeHistoryList(hist3, 1).length, 1, '历史截断')
  eq(clearHistory().length, 0, 'clearHistory')

  section('[6] 推荐流条目解析 / 格式工具')
  eq(
    parseRecommendItem({ goto: 'ad', bvid: 'BVx', title: 'ad' }),
    null,
    '推荐广告过滤'
  )
  const rec = parseRecommendItem({
    goto: 'av',
    id: 1,
    bvid: 'BV17x411w7KC',
    cid: 99,
    title: '晴天',
    pic: 'https://i0.hdslb.com/a.jpg',
    duration: 269,
    owner: { name: '周杰伦' },
  })
  ok(rec && rec.bvid === 'BV17x411w7KC' && rec.cid === 99, '推荐条目转曲目')
  eq(parsePopularItem({ redirect_url: '/bangumi/x', bvid: 'BV1' }), null, '热门番剧过滤')
  eq(parsePopularItem({ aid: 2, bvid: 'BV1xx411c7mD', title: 't', owner: { name: 'a' } }).artist, 'a', '热门条目转曲目')
  eq(formatDuration(0), '0:00', 'duration 0')
  eq(formatDuration(269), '4:29', 'duration 269')
  eq(formatDuration(3725), '1:02:05', 'duration 1h')
  eq(formatBytes(1024 * 1024), '1.0 MB', 'formatBytes MB')
  eq(thumbUrl('https://i0.hdslb.com/bfs/a.jpg'), 'https://i0.hdslb.com/bfs/a.jpg@160w_160h', 'hdslb 缩略图后缀')
  eq(thumbUrl('http://i0.hdslb.com/bfs/a.jpg'), 'https://i0.hdslb.com/bfs/a.jpg@160w_160h', 'http 封面升级 https')
  eq(thumbUrl('//i0.hdslb.com/bfs/a.jpg'), 'https://i0.hdslb.com/bfs/a.jpg@160w_160h', '协议相对封面补 https')
  eq(thumbUrl('https://i0.hdslb.com/bfs/a.jpg@100w.jpg'), 'https://i0.hdslb.com/bfs/a.jpg@100w.jpg', '已有后缀不重复')
  eq(errorMessage(new Error('x')), 'x', 'errorMessage')

  section('[7] QR 编码（对照 extension 的 Python qrcode 夹具）')
  const qrFixtures = JSON.parse(
    readFileSync(new URL('./fixtures/qr_matrices.json', import.meta.url), 'utf8')
  )
  const rowsOf = (qr) =>
    qr.modules.map((row) => row.map((c) => (c ? '1' : '0')).join(''))
  function checkQrMatrix(qr, expectRows, label) {
    if (qr.rows && qr.rows.length !== expectRows.length) {
      ok(false, `${label}：尺寸不符`)
      return
    }
    const actual = rowsOf(qr)
    if (actual.length !== expectRows.length) {
      ok(false, `${label}：尺寸不符 actual=${actual.length} expect=${expectRows.length}`)
      return
    }
    for (let r = 0; r < expectRows.length; r++) {
      if (actual[r] !== expectRows[r]) {
        ok(false, `${label}：第 ${r} 行不同\n    期望 ${expectRows[r]}\n    实际 ${actual[r]}`)
        return
      }
    }
    ok(true, label)
  }
  for (const f of qrFixtures.auto) {
    const qr = encode(f.text)
    eq(qr.version, f.version, `QR 版本 v${f.version}`)
    eq(qr.mask, f.mask, `QR 自动掩码 ${f.mask}`)
    eq(qr.size, f.rows.length, `QR 尺寸 ${f.version}`)
    checkQrMatrix(qr, f.rows, `QR 矩阵 auto v${f.version}`)
  }
  for (const f of qrFixtures.forced) {
    const qr = encode(f.text, { mask: f.mask_requested })
    eq(qr.mask, f.mask_requested, `QR 强制掩码 ${f.mask_requested}`)
    checkQrMatrix(qr, f.rows, `QR 矩阵 forced mask=${f.mask_requested}`)
  }
  ok(encode('abc').size === 21, 'QR 短内容 v1')
  ok(encode('哔哩哔哩').size === 21, 'QR 中文 UTF-8 计数')
  let qrTooBig = false
  try {
    encode('x'.repeat(3000))
  } catch (e) {
    qrTooBig = /超出/.test(String(e && e.message))
  }
  ok(qrTooBig, 'QR 超容量报错')
  const svg = toSvg(encode('abc'))
  ok(svg.startsWith('<svg') && svg.indexOf('<rect') >= 0, 'toSvg 产出 SVG')

  section('[8] 配置 / 错误类')
  eq(isRetryableStatus(500, false), true, '500 可重试')
  eq(isRetryableStatus(412, false), false, '412 不归传输重试')
  eq(isRetryableStatus(304, false), false, '304 不归传输重试')
  eq(isRetryableStatus(null, true), true, '超时可重试')
  eq(RISK_CODES.has(-799), true, '风控码含 -799')
  eq(MAX_ATTEMPTS, 2, 'MAX_ATTEMPTS=2')
  eq(QUALITY_FALLBACK, ['30280', '30232', '30216'], '音质回退顺序')
  const apiErr = new BiliApiException(-101, '未登录')
  ok(apiErr instanceof Error && apiErr.isNotLogin, 'BiliApiException isNotLogin')
  ok(new BiliApiException(-352, 'x').isRiskControl, 'BiliApiException isRiskControl')
  ok(new BiliNetworkException(412, 'x').isRiskControl, 'HTTP 412 isRiskControl')
  ok(new BiliNetworkException(null, 'x', { isTimeout: true }).isRetryable, '超时网络异常可重试')
  ok(new BiliParseException('bad', '<html>').snippet === '<html>', 'ParseException snippet')
}

/* ================================================================== *
 * 2. 平台契约与结构边界
 * ================================================================== */

const REQUIRED_EXPORTS = [
  'platformTarget',
  'platformName',
  'openUrl',
  'openActivity',
  'configureDevice',
  'audioChannel',
  'settings',
  'contacts',
  'power',
  'alarms',
  'deviceStorage',
  'deviceCapabilities',
  'notifications',
  'systemMessages',
  'http',
  'appStorage',
]

function walkJs(dir) {
  const out = []
  for (const name of readdirSync(dir)) {
    const abs = path.join(dir, name)
    const st = statSync(abs)
    if (st.isDirectory()) out.push(...walkJs(abs))
    else if (/\.(m?js)$/.test(name)) out.push(abs)
  }
  return out
}

function stripComments(src) {
  return src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:])\/\/.*$/gm, '$1')
}

async function runContractTests() {
  section('[9] 平台契约与边界')
  const k25 = await import('../src/platform/k25/index.js')
  const k3x = await import('../src/platform/k3x/index.js')
  for (const name of REQUIRED_EXPORTS) {
    ok(name in k25 && k25[name] !== undefined, `k25 导出 ${name}`)
    ok(name in k3x && k3x[name] !== undefined, `k3x 导出 ${name}`)
  }
  eq(k25.platformTarget, 'k25', 'k25 target')
  eq(k3x.platformTarget, 'k3x', 'k3x target')

  const nested = {
    audioChannel: [
      'attach',
      'setVolumeControlChannel',
      'isHeadphonesConnected',
      'onHeadphonesChange',
      'onInterrupt',
      'volumeUp',
      'volumeDown',
      'volumeShow',
    ],
    settings: ['available', 'get', 'set', 'getBatch'],
    contacts: ['available', 'search'],
    power: ['available', 'keepAwake', 'getScreenEnabled', 'setScreenEnabled', 'powerOff', 'reboot'],
    alarms: ['available', 'add', 'getAll', 'remove'],
    deviceStorage: ['available', 'freeSpace', 'usedSpace', 'isAvailable'],
    deviceCapabilities: ['get', 'info'],
    notifications: ['show'],
    systemMessages: ['on', 'subscribe'],
    http: ['request', 'describe'],
    appStorage: ['getItem', 'setItem', 'removeItem'],
  }
  for (const [objName, methods] of Object.entries(nested)) {
    for (const targetName of ['k25', 'k3x']) {
      const target = targetName === 'k25' ? k25 : k3x
      for (const method of methods) {
        ok(
          target[objName] && typeof target[objName][method] !== 'undefined',
          `${targetName}.${objName}.${method} 存在`
        )
      }
    }
  }

  // 共享层不得出现 B2G / moz* 专属 API
  const forbidden = /\b(MozActivity|WebActivity|moz[A-Z][A-Za-z]*|b2g\.[A-Za-z]+|mozSetMessageHandler|mozAudioChannelManager)\b/
  for (const dirName of ['ui', 'core']) {
    for (const file of walkJs(path.join(ROOT, 'src', dirName))) {
      const src = stripComments(readFileSync(file, 'utf8'))
      const m = forbidden.exec(src)
      ok(
        !m,
        `${path.relative(ROOT, file)} 不应直接调用平台专属 API`,
        m ? `命中 ${m[0]}` : ''
      )
    }
  }

  // 源码不允许 BigInt（Gecko 48 / KaiOS 2.5 无 BigInt）
  for (const file of [
    ...walkJs(path.join(ROOT, 'src', 'core')),
    ...walkJs(path.join(ROOT, 'src', 'platform', 'k25')),
  ]) {
    const src = stripComments(readFileSync(file, 'utf8'))
    ok(
      !/\bBigInt\b|\b\d+n\b/.test(src),
      `${path.relative(ROOT, file)} 不使用 BigInt（Gecko 48 不支持）`
    )
  }

  // 清单结构：两个 target 权限表必须不同、版本字段正确
  const { createManifest: createK25 } = await import('../build/manifest.k25.js')
  const { createManifest: createK3x } = await import('../build/manifest.k3x.js')
  const pkg = JSON.parse(readFileSync(path.join(ROOT, 'package.json'), 'utf8'))
  const m25 = createK25({ version: pkg.version })
  const m3x = createK3x({ version: pkg.version })
  eq(m25.version, pkg.version, 'k25 manifest 版本对齐 package.json')
  eq(m25.type, 'privileged', 'k25 manifest privileged')
  eq(m25.launch_path, '/index.html', 'k25 launch_path')
  ok(m25.permissions && m25.permissions.systemXHR, 'k25 声明 systemXHR')
  ok(m25.permissions['audio-channel-content'], 'k25 声明 audio-channel-content')
  eq(m3x.id, 'bilimusic', 'k3x manifest id')
  eq(m3x.start_url, '/index.html', 'k3x start_url')
  eq(m3x.b2g_features.version, pkg.version, 'k3x manifest 版本')
  ok(m3x.b2g_features.permissions && m3x.b2g_features.permissions.systemXHR, 'k3x 声明 systemXHR')
  ok(m3x.b2g_features.permissions.volumemanager, 'k3x 声明 volumemanager')
  ok(
    JSON.stringify(Object.keys(m25.permissions).sort()) !==
      JSON.stringify(Object.keys(m3x.b2g_features.permissions).sort()),
    'k25 / k3x 权限表不同'
  )
  for (const icon of m25.icons ? Object.values(m25.icons) : []) {
    ok(readFileSync(path.join(ROOT, 'assets', icon.replace(/^\//, ''))).length > 0, `k25 图标存在 ${icon}`)
  }
  for (const icon of m3x.icons || []) {
    ok(readFileSync(path.join(ROOT, 'assets', icon.src.replace(/^\//, ''))).length > 0, `k3x 图标存在 ${icon.src}`)
  }
}

/* ================================================================== *
 * mock 工具
 * ================================================================== */

function createLocalStorage() {
  const store = Object.create(null)
  return {
    _store: store,
    getItem(k) {
      return Object.prototype.hasOwnProperty.call(store, k) ? store[k] : null
    },
    setItem(k, v) {
      store[k] = String(v)
    },
    removeItem(k) {
      delete store[k]
    },
    clear() {
      for (const k of Object.keys(store)) delete store[k]
    },
  }
}

function createEventTarget() {
  const map = Object.create(null)
  return {
    addEventListener(type, fn) {
      if (!map[type]) map[type] = []
      map[type].push(fn)
    },
    removeEventListener(type, fn) {
      const arr = map[type]
      if (!arr) return
      const i = arr.indexOf(fn)
      if (i >= 0) arr.splice(i, 1)
    },
    dispatchEvent(type, ev) {
      const arr = (map[type] || []).slice()
      for (const fn of arr) fn(ev || { type })
    },
    _listeners: map,
  }
}

function domRequestWith(result) {
  const req = { result, error: null, onsuccess: null, onerror: null }
  setTimeout(() => {
    try {
      if (req.onsuccess) req.onsuccess({ target: req })
    } catch (e) {}
  }, 0)
  return req
}

function makeMozActivityClass() {
  const instances = []
  class MozActivity {
    constructor(options) {
      this.options = options
      this.result = undefined
      this.error = null
      this.onsuccess = null
      this.onerror = null
      instances.push(this)
    }
  }
  MozActivity.instances = instances
  return MozActivity
}

function makeXhrClass(getResponder) {
  const created = []
  class MockXHR {
    constructor(opts) {
      this.opts = opts || {}
      this.mozSystem = !!(opts && opts.mozSystem)
      this.headers = {}
      this._responseHeaders = {}
      this.status = 0
      this.readyState = 0
      this.response = null
      this.responseText = ''
      this.responseType = ''
      this.aborted = false
      this.sent = false
      created.push(this)
    }
    open(method, url, async) {
      this.method = method
      this.url = url
      this.async = async
      this.readyState = 1
    }
    setRequestHeader(name, value) {
      this.headers[name] = value
    }
    getAllResponseHeaders() {
      return Object.keys(this._responseHeaders)
        .map((k) => `${k}: ${this._responseHeaders[k]}`)
        .join('\r\n')
    }
    getResponseHeader(name) {
      const target = String(name).toLowerCase()
      for (const k of Object.keys(this._responseHeaders)) {
        if (k.toLowerCase() === target) return this._responseHeaders[k]
      }
      return null
    }
    send(body) {
      this.body = body
      this.sent = true
      const responder = getResponder()
      const out = typeof responder === 'function' ? responder(this) : responder || {}
      if (out === null) return
      setTimeout(() => {
        if (this.aborted) return
        if (out.hang) return
        if (out.timeout) {
          if (this.ontimeout) this.ontimeout({})
          return
        }
        if (out.error) {
          if (this.onerror) this.onerror({})
          return
        }
        this.status = out.status === undefined ? 200 : out.status
        this._responseHeaders = out.headers || {}
        this.readyState = 4
        if (this.responseType === 'blob') {
          this.response = out.blob
        } else if (this.responseType === 'arraybuffer') {
          this.response = out.arrayBuffer
        } else {
          this.responseText = out.text === undefined ? '' : String(out.text)
          this.response = this.responseText
        }
        if (out.progress && this.onprogress) {
          this.onprogress({ loaded: out.progress.loaded, total: out.progress.total })
        }
        if (this.onload) this.onload({})
      }, 0)
    }
    abort() {
      if (this.aborted) return
      this.aborted = true
      if (this.onabort) this.onabort({})
    }
  }
  MockXHR.created = created
  return MockXHR
}

function createPromptToken() {
  let aborted = false
  const fns = []
  return {
    get aborted() {
      return aborted
    },
    cancel() {
      if (aborted) return
      aborted = true
      fns.splice(0).forEach((fn) => {
        try {
          fn()
        } catch (e) {}
      })
    },
    onCancel(fn) {
      if (aborted) {
        try {
          fn()
        } catch (e) {}
        return () => {}
      }
      fns.push(fn)
      return () => {
        const i = fns.indexOf(fn)
        if (i >= 0) fns.splice(i, 1)
      }
    },
  }
}

/* ================================================================== *
 * 3. k25 平台适配器（mock Gecko 48 WebAPI）
 * ================================================================== */

async function runK25Tests() {
  section('[10] k25 平台适配器')

  const localStorage = createLocalStorage()
  const nav = {
    userAgent:
      'Mozilla/5.0 (Mobile; Nokia 8110 4G; rv:48.0) Gecko/48.0 Firefox/48.0 KaiOS/2.5.1',
  }
  const win = {
    navigator: nav,
    localStorage,
    location: { href: '' },
    openCalls: [],
    open(url, target) {
      this.openCalls.push([url, target])
    },
  }
  setGlobal('window', win)
  setGlobal('navigator', nav)
  setGlobal('localStorage', localStorage)

  const k25 = await import('../src/platform/k25/index.js')

  // activity
  const MozActivity = makeMozActivityClass()
  win.MozActivity = MozActivity
  const pOpen = k25.openUrl('https://www.bilibili.com/')
  const inst = MozActivity.instances[MozActivity.instances.length - 1]
  eq(inst.options.name, 'view', 'openUrl 使用 view activity')
  eq(inst.options.data, { type: 'url', url: 'https://www.bilibili.com/' }, 'openUrl data')
  inst.result = { ok: 1 }
  inst.onsuccess({ target: inst })
  eq(await pOpen, undefined, 'openUrl resolve undefined')

  const pCfg = k25.configureDevice('volume')
  const inst2 = MozActivity.instances[MozActivity.instances.length - 1]
  eq(inst2.options, { name: 'configure', data: { target: 'device', section: 'volume' } }, 'configureDevice activity')
  inst2.onsuccess({ target: inst2 })
  await pCfg

  const pAct = k25.openActivity('share', { type: 'text' })
  const inst3 = MozActivity.instances[MozActivity.instances.length - 1]
  eq(inst3.options, { name: 'share', data: { type: 'text' } }, 'openActivity 通用参数')
  inst3.onsuccess({ target: inst3 })
  await pAct
  const pFail = k25.openActivity('missing', {})
  const inst4 = MozActivity.instances[MozActivity.instances.length - 1]
  inst4.error = { name: 'NotFoundError', message: 'no handler' }
  inst4.onerror({})
  await rejects(pFail, 'openActivity 失败 reject', (e) => e.message === 'no handler')
  win.MozActivity = undefined
  await k25.openUrl('https://example.org/')
  eq(win.openCalls, [['https://example.org/', '_blank']], '无 MozActivity 时 openUrl 回退 window.open')
  await rejects(k25.openActivity('x', {}), '无 MozActivity 时通用 activity reject')

  // audio
  const audioManager = Object.assign(createEventTarget(), {
    headphones: false,
    volumeControlChannel: 'normal',
  })
  nav.mozAudioChannelManager = audioManager
  const volumeCalls = { up: 0, down: 0, show: 0 }
  nav.volumeManager = {
    requestUp() {
      volumeCalls.up++
    },
    requestDown() {
      volumeCalls.down++
    },
    requestShow() {
      volumeCalls.show++
    },
  }
  const media = Object.assign(createEventTarget(), { mozAudioChannelType: '' })
  k25.audioChannel.attach(media)
  eq(media.mozAudioChannelType, 'content', 'audioChannel.attach 设为 content')
  ok(k25.audioChannel.setVolumeControlChannel('content') === true, 'setVolumeControlChannel 生效')
  eq(audioManager.volumeControlChannel, 'content', 'volumeControlChannel 写入')
  ok(k25.audioChannel.isHeadphonesConnected() === false, 'headphones false')
  audioManager.headphones = true
  ok(k25.audioChannel.isHeadphonesConnected() === true, 'headphones true')
  const headphoneEvents = []
  const offHeadphones = k25.audioChannel.onHeadphonesChange((c) => headphoneEvents.push(c))
  audioManager.dispatchEvent('headphoneschange')
  eq(headphoneEvents, [true], 'headphoneschange 回调')
  offHeadphones()
  audioManager.dispatchEvent('headphoneschange')
  eq(headphoneEvents.length, 1, '取消 headphoneschange 监听')

  const interrupts = []
  const offInterrupt = k25.audioChannel.onInterrupt(media, (v) => interrupts.push(v))
  media.dispatchEvent('mozinterruptbegin')
  media.dispatchEvent('mozinterruptend')
  eq(interrupts, [true, false], '音频打断事件回调')
  offInterrupt()
  media.dispatchEvent('mozinterruptbegin')
  eq(interrupts.length, 2, '取消打断监听')
  eq(k25.audioChannel.volumeUp(), true, 'volumeUp 可用')
  eq(k25.audioChannel.volumeDown(), true, 'volumeDown 可用')
  eq(k25.audioChannel.volumeShow(), true, 'volumeShow 可用')
  eq(volumeCalls, { up: 1, down: 1, show: 1 }, 'volumeManager 调用次数')
  nav.volumeManager = undefined
  eq(k25.audioChannel.volumeUp(), false, '无 volumeManager 返回 false')

  // appStorage
  k25.appStorage.setItem('k1', 'v1')
  eq(k25.appStorage.getItem('k1'), 'v1', 'appStorage 写读')
  eq(localStorage.getItem('k1'), 'v1', 'appStorage 落到 localStorage')
  k25.appStorage.removeItem('k1')
  eq(k25.appStorage.getItem('k1'), null, 'appStorage 删除')

  // notifications
  const NotificationMock = function (title, opts) {
    NotificationMock.last = { title, opts }
  }
  NotificationMock.permission = 'granted'
  win.Notification = NotificationMock
  setGlobal('Notification', NotificationMock)
  eq(k25.notifications.show('标题', { body: '内容' }), true, 'notifications.show 成功')
  eq(NotificationMock.last.title, '标题', '通知标题')
  eq(NotificationMock.last.opts.body, '内容', '通知内容')
  eq(NotificationMock.last.opts.icon, '/icons/icon112.png', '通知默认图标')
  NotificationMock.permission = 'denied'
  eq(k25.notifications.show('x', {}), false, '通知权限拒绝返回 false')
  NotificationMock.permission = 'granted'
  const ThrowingNotification = function () {
    throw new Error('boom')
  }
  ThrowingNotification.permission = 'granted'
  win.Notification = ThrowingNotification
  setGlobal('Notification', ThrowingNotification)
  eq(k25.notifications.show('x', {}), false, '通知构造异常返回 false')
  win.Notification = NotificationMock
  setGlobal('Notification', NotificationMock)

  // system messages
  const messageHandlers = {}
  const messageCalls = []
  nav.mozSetMessageHandler = (name, fn) => {
    messageCalls.push([name, fn])
    if (fn) messageHandlers[name] = fn
    else delete messageHandlers[name]
  }
  const gotMessages = []
  const offMsg = k25.systemMessages.on('alarm', (data) => gotMessages.push(data))
  ok(typeof messageHandlers.alarm === 'function', 'mozSetMessageHandler 注册')
  messageHandlers.alarm({ data: 'x' })
  eq(gotMessages.length, 1, '系统消息回调')
  offMsg()
  ok(!('alarm' in messageHandlers), '取消系统消息注册')
  eq(await k25.systemMessages.subscribe('alarm'), true, 'systemMessages.subscribe')
  nav.mozSetMessageHandler = undefined
  eq(await k25.systemMessages.subscribe('alarm'), false, '无 API subscribe false')
  const offNoop = k25.systemMessages.on('alarm', () => {})
  offNoop()

  // settings
  let settingsSetPayload = null
  nav.mozSettings = {
    createLock() {
      return {
        get(key) {
          return domRequestWith({ [key]: key === 'a' ? '1' : 'other' })
        },
        set(payload) {
          settingsSetPayload = payload
          return domRequestWith(undefined)
        },
      }
    },
  }
  eq(k25.settings.available(), true, 'settings.available')
  eq(await k25.settings.get('a'), '1', 'settings.get')
  await k25.settings.set('a', '2')
  eq(settingsSetPayload, { a: '2' }, 'settings.set payload')
  eq(await k25.settings.getBatch(['a', 'b']), { a: '1', b: 'other' }, 'settings.getBatch')
  nav.mozSettings = undefined
  eq(k25.settings.available(), false, '无 mozSettings available false')
  eq(await k25.settings.get('a'), null, '无 mozSettings get null')
  await k25.settings.set('a', '3')
  eq(await k25.settings.getBatch(['a']), { a: null }, '无 mozSettings getBatch null')

  // contacts
  let contactsFindParams = null
  nav.mozContacts = {
    find(params) {
      contactsFindParams = params
      return domRequestWith([
        {
          id: 1,
          givenName: '张',
          familyName: '三',
          tel: [{ value: '123', pref: true }],
        },
        { id: 2, name: 'Bob' },
      ])
    },
  }
  eq(k25.contacts.available(), true, 'contacts.available')
  eq(
    await k25.contacts.search('张', 1),
    [{ id: '1', name: '张 三', tel: '123' }],
    'contacts.search 映射 + limit'
  )
  eq(contactsFindParams.filterOp, 'contains', 'contacts.find 过滤参数')
  nav.mozContacts = undefined
  eq(k25.contacts.available(), false, '无 mozContacts available false')
  eq(await k25.contacts.search('x'), [], '无 mozContacts search []')

  // power
  let lock = null
  nav.mozPower = {
    screenEnabled: true,
    powerOff() {},
    reboot() {},
  }
  nav.requestWakeLock = (type) => {
    lock = {
      type,
      unlocked: false,
      unlock() {
        this.unlocked = true
      },
    }
    return lock
  }
  eq(k25.power.available(), true, 'power.available')
  eq(await k25.power.getScreenEnabled(), true, 'power.getScreenEnabled')
  eq(await k25.power.setScreenEnabled(false), true, 'power.setScreenEnabled true')
  eq(nav.mozPower.screenEnabled, false, 'power.setScreenEnabled 写入')
  eq(await k25.power.keepAwake(true), true, 'power.keepAwake(true)')
  eq(lock && lock.type, 'screen', 'requestWakeLock screen')
  eq(await k25.power.keepAwake(false), true, 'power.keepAwake(false)')
  eq(lock.unlocked, true, 'keepAwake false unlock')
  eq(await k25.power.powerOff(), true, 'power.powerOff')
  eq(await k25.power.reboot(), true, 'power.reboot')
  nav.mozPower = undefined
  eq(k25.power.available(), false, '无 mozPower available false')
  eq(await k25.power.getScreenEnabled(), null, '无 mozPower get null')
  eq(await k25.power.setScreenEnabled(true), false, '无 mozPower set false')

  // alarms
  const alarmAdds = []
  nav.mozAlarms = {
    add(date, respectTimezone, data) {
      alarmAdds.push([date, respectTimezone, data])
      return domRequestWith(42)
    },
    getAll() {
      return domRequestWith([{ id: 42 }])
    },
    remove() {
      return domRequestWith(undefined)
    },
  }
  eq(k25.alarms.available(), true, 'alarms.available')
  const adate = new Date(1700000000000)
  eq(await k25.alarms.add(adate, { x: 1 }, true), 42, 'alarms.add 返回 id')
  eq(alarmAdds[0][1], 'honorTimezone', 'honorTimezone 映射')
  await k25.alarms.add(adate, { x: 2 }, false)
  eq(alarmAdds[1][1], 'ignoreTimezone', 'ignoreTimezone 映射')
  eq(await k25.alarms.getAll(), [{ id: 42 }], 'alarms.getAll')
  eq(await k25.alarms.remove(42), true, 'alarms.remove')
  nav.mozAlarms = undefined
  eq(k25.alarms.available(), false, '无 mozAlarms available false')
  eq(await k25.alarms.add(adate, {}, true), null, '无 mozAlarms add null')
  eq(await k25.alarms.getAll(), [], '无 mozAlarms getAll []')

  // deviceStorage
  const storageAreas = []
  nav.getDeviceStorage = (area) => {
    storageAreas.push(area)
    return {
      freeSpace() {
        return domRequestWith(2048)
      },
      usedSpace() {
        return domRequestWith(1024)
      },
      available() {
        return domRequestWith(true)
      },
    }
  }
  eq(k25.deviceStorage.available(), true, 'deviceStorage.available')
  eq(await k25.deviceStorage.freeSpace('music'), 2048, 'deviceStorage.freeSpace')
  eq(await k25.deviceStorage.usedSpace('sdcard'), 1024, 'deviceStorage.usedSpace')
  eq(await k25.deviceStorage.isAvailable(), true, 'deviceStorage.isAvailable')
  ok(storageAreas.includes('music') && storageAreas.includes('sdcard'), 'getDeviceStorage 区域参数')
  nav.getDeviceStorage = undefined
  eq(k25.deviceStorage.available(), false, '无 getDeviceStorage available false')
  eq(await k25.deviceStorage.freeSpace('music'), null, '无 getDeviceStorage freeSpace null')
  eq(await k25.deviceStorage.isAvailable('music'), false, '无 getDeviceStorage available false')

  // deviceCapabilities
  const featureMap = {
    'device.qwerty': false,
    'hardware.memory': 512,
    'device.storage.size': 8589934592,
    'device.capabilities.touch': false,
    'ro.product.brand': 'Nokia',
    'ro.product.name': '8110 4G',
  }
  nav.getFeature = (key) => domRequestWith(featureMap[key])
  eq(await k25.deviceCapabilities.get('device.qwerty'), false, 'deviceCapabilities.get 单键')
  const info = await k25.deviceCapabilities.info()
  eq(info.target, 'k25', 'deviceCapabilities.info target')
  eq(info.gecko, '48.0', 'UA 解析 Gecko')
  eq(info.version, '2.5.1', 'UA 解析 KaiOS 版本')
  eq(info.qwerty, false, 'info.qwerty')
  eq(info.memoryMB, 512, 'info.memoryMB')
  eq(info.brand, 'Nokia', 'info.brand')
  eq(info.model, '8110 4G', 'info.model')
  eq(info.storageBytes, 8589934592, 'info.storageBytes')
  ok(typeof info.touch === 'boolean', 'info.touch 布尔')
  nav.getFeature = (key) => domRequestWith(key === 'hardware.memory' ? 536870912 : undefined)
  nav.hasFeature = (key) => domRequestWith(key === 'device.qwerty' ? true : undefined)
  const info2 = await k25.deviceCapabilities.info()
  eq(info2.memoryMB, 512, 'memory 字节转 MB')
  eq(info2.qwerty, true, 'hasFeature 兜底')
  nav.getFeature = undefined
  nav.hasFeature = undefined
  const info3 = await k25.deviceCapabilities.info()
  eq(info3.target, 'k25', '无 feature API 仍返回兜底 info')
  eq(await k25.deviceCapabilities.get('device.qwerty'), null, '无 feature API get null')

  // http
  let xhrResponder = () => ({})
  const MockXHR = makeXhrClass(() => xhrResponder)
  win.XMLHttpRequest = MockXHR
  setGlobal('XMLHttpRequest', MockXHR)
  const desc = k25.http.describe()
  eq(desc.target, 'k25', 'http.describe target')
  eq(desc.systemXHR, true, 'http.describe systemXHR 探测')
  eq(desc.transport, 'xhr-system', 'http.describe transport')

  xhrResponder = (xhr) => {
    if (xhr.url.indexOf('/text') >= 0) {
      return {
        status: 200,
        headers: { 'Content-Type': 'application/json', 'X-Test': '1' },
        text: 'hello',
        progress: { loaded: 5, total: 10 },
      }
    }
    if (xhr.url.indexOf('/bin') >= 0) {
      const ab = new Uint8Array([1, 2, 3]).buffer
      return { status: 206, headers: { 'Content-Range': 'bytes 0-2/3' }, arrayBuffer: ab }
    }
    if (xhr.url.indexOf('/blob') >= 0) {
      return { status: 200, headers: {}, blob: new Blob(['abc'], { type: 'audio/mp4' }) }
    }
    if (xhr.url.indexOf('/timeout') >= 0) return { timeout: true }
    if (xhr.url.indexOf('/neterr') >= 0) return { error: true }
    return { hang: true }
  }
  const progressEvents = []
  const resText = await k25.http.request({
    url: 'https://api.example/text',
    method: 'GET',
    headers: { 'X-A': 'b' },
    responseType: 'text',
    timeout: 1000,
    onProgress(loaded, total) {
      progressEvents.push([loaded, total])
    },
  })
  eq(resText.status, 200, 'http text status')
  eq(resText.text, 'hello', 'http text 正文')
  eq(resText.headers['content-type'], 'application/json', 'http 响应头小写')
  eq(progressEvents, [[5, 10]], 'http onProgress')
  const xhrReq = MockXHR.created[MockXHR.created.length - 1]
  eq(xhrReq.opts.mozSystem, true, 'http 使用 mozSystem XHR')
  eq(xhrReq.headers['X-A'], 'b', 'http 请求头透传')
  eq(xhrReq.method, 'GET', 'http method')

  const resBin = await k25.http.request({
    url: 'https://cdn.example/bin',
    responseType: 'arraybuffer',
    timeout: 0,
  })
  eq(resBin.status, 206, 'http 206 原样返回')
  eq(resBin.arrayBuffer.byteLength, 3, 'http arraybuffer')
  const blob = new Blob(['abc'], { type: 'audio/mp4' })
  xhrResponder = () => ({ status: 200, headers: {}, blob })
  const resBlob = await k25.http.request({
    url: 'https://cdn.example/blob',
    responseType: 'blob',
    timeout: 0,
  })
  ok(resBlob.blob === blob, 'http blob 原样返回')

  xhrResponder = () => ({ timeout: true })
  await rejects(
    k25.http.request({ url: 'https://api.example/timeout', timeout: 10 }),
    'http 超时 reject TimeoutError',
    (e) => e.name === 'TimeoutError' && e.isTimeout === true
  )
  xhrResponder = () => ({ error: true })
  await rejects(
    k25.http.request({ url: 'https://api.example/neterr', timeout: 1000 }),
    'http 网络错误 reject NetworkError',
    (e) => e.name === 'NetworkError'
  )
  const preAborted = createPromptToken()
  preAborted.cancel()
  await rejects(
    k25.http.request({ url: 'https://api.example/never', signal: preAborted }),
    'http 预取消 token reject AbortError',
    (e) => e.name === 'AbortError'
  )
  xhrResponder = () => ({ hang: true })
  const token = createPromptToken()
  const pending = k25.http.request({ url: 'https://api.example/hang', signal: token, timeout: 0 })
  setTimeout(() => token.cancel(), 0)
  await rejects(pending, 'http 取消在飞请求 AbortError', (e) => e.name === 'AbortError')

  restoreGlobal('Notification')
  return { win, nav, localStorage }
}

/* ================================================================== *
 * 4. core 集成（@platform → k25 + mock XHR）
 * ================================================================== */

async function runCoreIntegration(env) {
  section('[11] core 集成（session / http / wbi / request / bili_api / auth / library / settings）')
  const { win, nav, localStorage } = env

  register('./test-loader.mjs', import.meta.url)

  const session = await import('../src/core/session.js')
  const http = await import('../src/core/http.js')
  const wbi = await import('../src/core/wbi.js')
  const request = await import('../src/core/request.js')
  const bili = await import('../src/core/bili_api.js')
  const auth = await import('../src/core/auth.js')
  const library = await import('../src/core/library.js')
  const settings = await import('../src/core/settings.js')
  const player = await import('../src/core/player.js')
  const errors = await import('../src/core/errors.js')

  // session 纯函数
  eq(
    session.buildCookieHeader({
      sid: 'sid1',
      DedeUserID__ckMd5: 'm',
      bili_jct: 'j',
      SESSDATA: 's',
      DedeUserID: '1',
    }),
    'SESSDATA=s; bili_jct=j; DedeUserID=1; DedeUserID__ckMd5=m; sid=sid1',
    'Cookie 头关键项固定顺序'
  )
  eq(
    session.parseCookieHeader('SESSDATA=s; bili_jct=j'),
    { SESSDATA: 's', bili_jct: 'j' },
    'parseCookieHeader'
  )
  eq(
    session.parseTvCookieInfo({
      cookies: [
        { name: 'SESSDATA', value: 's' },
        { name: 'bili_jct', value: 'j' },
      ],
    }),
    { SESSDATA: 's', bili_jct: 'j' },
    'parseTvCookieInfo'
  )

  localStorage.clear()
  await session.ready()
  eq(session.snapshot().loggedIn, false, '无存储时未登录')
  await session.setAuth({
    cookies: { SESSDATA: 's', bili_jct: 'j', DedeUserID: '9' },
    mid: 9,
    uname: 'Tester',
  })
  eq(session.isLoggedIn(), true, 'setAuth 后已登录')
  eq(session.getCsrf(), 'j', 'getCsrf 取 bili_jct')
  eq(session.getMid(), 9, 'getMid')
  ok(
    JSON.parse(localStorage.getItem(CONFIG.STORAGE_KEYS.AUTH)).cookieHeader.indexOf('SESSDATA=s') >= 0,
    '登录态写入 appStorage'
  )
  await session.clearAuth()
  eq(session.isLoggedIn(), false, 'clearAuth 清空')
  eq(localStorage.getItem(CONFIG.STORAGE_KEYS.AUTH), null, 'clearAuth 清 storage')
  await session.setAuth({
    cookies: { SESSDATA: 'sess', bili_jct: 'csrf', DedeUserID: '9' },
    mid: 9,
    uname: 'Tester',
  })

  // 统一 mock XHR：按 URL / 次数响应
  const calls = []
  let scenario = 'normal'
  const wbiNavData = {
    isLogin: true,
    mid: 9,
    uname: 'Tester',
    wbi_img: {
      img_url: 'https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png',
      sub_url: 'https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png',
    },
  }
  const jsonResp = (obj, status) => ({
    status: status === undefined ? 200 : status,
    headers: { 'Content-Type': 'application/json' },
    text: JSON.stringify(obj),
  })
  const responder = (xhr) => {
    const rawUrl = xhr.url || ''
    let u
    try {
      u = new URL(rawUrl, 'https://app.local')
    } catch (e) {
      u = { hostname: '', pathname: rawUrl, searchParams: { get: () => null } }
    }
    calls.push({ url: rawUrl, method: xhr.method, headers: xhr.headers, body: xhr.body, path: u.pathname })
    const path = u.pathname
    if (path === '/x/web-interface/nav') {
      return jsonResp({ code: 0, data: wbiNavData })
    }
    if (path === '/x/web-interface/view') {
      return jsonResp({
        code: 0,
        data: {
          bvid: 'BV17x411w7KC',
          aid: 170001,
          title: '晴天',
          pic: 'http://i0.hdslb.com/bfs/a.jpg',
          owner: { name: '周杰伦' },
          duration: 269,
          cid: 123,
          pages: [{ cid: 123, part: '正片', duration: 269 }],
        },
      })
    }
    if (path === '/x/web-interface/search/all/v2') {
      if (scenario === 'risk') {
        const hasWrid = u.searchParams.get('w_rid') !== null
        if (!hasWrid) return jsonResp({ code: -352, message: '风控校验失败' })
        return jsonResp({
          code: 0,
          data: {
            result: [
              {
                result_type: 'video',
                data: [
                  {
                    bvid: 'BV17x411w7KC',
                    title: '<em>晴天</em>',
                    author: '周杰伦',
                    tag: '音乐',
                    pic: '//i0.hdslb.com/a.jpg',
                  },
                ],
              },
            ],
            page: 1,
            numPages: 1,
          },
        })
      }
      if (scenario === 'voucher') {
        const hasWrid = u.searchParams.get('w_rid') !== null
        if (!hasWrid) {
          return jsonResp({ code: 0, data: { v_voucher: 'vv-token' } })
        }
        return jsonResp({
          code: 0,
          data: { result: [], page: 1, numPages: 1 },
        })
      }
      if (scenario === 'http412') {
        const hasWrid = u.searchParams.get('w_rid') !== null
        if (!hasWrid) return jsonResp({ code: -1, message: 'blocked' }, 412)
        return jsonResp({ code: 0, data: { result: [], page: 1, numPages: 1 } })
      }
      return jsonResp({ code: 0, data: { result: [], page: 1, numPages: 1 } })
    }
    if (path === '/x/web-interface/index/top/feed/rcmd') {
      if (scenario === 'fallback') {
        return jsonResp({ code: -404, message: 'not found' })
      }
      return jsonResp({
        code: 0,
        data: {
          item: [
            {
              goto: 'av',
              id: 1,
              bvid: 'BV17x411w7KC',
              cid: 123,
              title: '推荐曲目',
              pic: 'https://i0.hdslb.com/a.jpg',
              duration: 200,
              owner: { name: 'UP1' },
            },
            { goto: 'ad', title: '广告' },
            { goto: 'av', bvid: 'BV1xx411c7mD', title: '推荐曲目2', owner: { name: 'UP2' } },
          ],
        },
      })
    }
    if (path === '/x/web-interface/popular') {
      return jsonResp({
        code: 0,
        data: {
          no_more: false,
          list: [
            { redirect_url: '/bangumi/1', bvid: 'BV3' },
            { aid: 7, bvid: 'BV1vx411T7HC', title: '热门曲目', owner: { name: 'UP3' }, duration: 100 },
          ],
        },
      })
    }
    if (path === '/x/player/wbi/playurl' || path === '/x/player/playurl') {
      if (scenario === 'durl') {
        return jsonResp({
          code: 0,
          data: {
            durl: [{ url: 'https://cdn.example/video.mp4', backup_url: ['https://cdn2.example/video.mp4'] }],
          },
        })
      }
      if (scenario === 'emptyStream') {
        return jsonResp({ code: 0, data: {} })
      }
      if (scenario === 'crossTier') {
        return jsonResp({
          code: 0,
          data: {
            dash: {
              audio: [
                {
                  id: 30280,
                  baseUrl: 'https://upos-sz-mirror01.bilivideo.com/192.m4s',
                  backupUrl: ['https://upos-sz-mirror02.bilivideo.com/192b.m4s'],
                  bandwidth: 192000,
                  codecs: 'mp4a.40.2',
                  mimeType: 'audio/mp4',
                },
                {
                  id: 30216,
                  baseUrl: 'https://upos-sz-mirror03.bilivideo.com/64.m4s',
                  backupUrl: ['https://xy223x.mcdn.bilivideo.cn:8082/64b.m4s'],
                  bandwidth: 64000,
                  codecs: 'mp4a.40.2',
                  mimeType: 'audio/mp4',
                },
              ],
            },
          },
        })
      }
      if (scenario === 'fallbackQuality') {
        return jsonResp({
          code: 0,
          data: {
            dash: {
              audio: [
                {
                  id: 30216,
                  baseUrl: 'https://cdn.example/64.m4s',
                  backupUrl: [],
                  bandwidth: 64000,
                  codecs: 'mp4a.40.2',
                  mimeType: 'audio/mp4',
                },
              ],
            },
          },
        })
      }
      return jsonResp({
        code: 0,
        data: {
          dash: {
            audio: [
              {
                id: 30216,
                baseUrl: 'https://cdn.example/64.m4s',
                backupUrl: [],
                bandwidth: 64000,
                codecs: 'mp4a.40.2',
                mimeType: 'audio/mp4',
              },
              {
                id: 30280,
                baseUrl: 'https://cdn.example/192.m4s?deadline=9999999999',
                backupUrl: ['https://cdn2.example/192b.m4s?deadline=9999999999'],
                bandwidth: 192000,
                codecs: 'mp4a.40.2',
                mimeType: 'audio/mp4',
              },
              {
                id: 30232,
                baseUrl: 'https://cdn.example/132.m4s',
                backupUrl: [],
                bandwidth: 132000,
                codecs: 'mp4a.40.2',
                mimeType: 'audio/mp4',
              },
            ],
            flac: { audio: { id: 30251, baseUrl: 'https://cdn.example/flac.m4s', bandwidth: 900000 } },
            dolby: { audio: { id: 30250, baseUrl: 'https://cdn.example/dolby.m4s', bandwidth: 400000 } },
          },
        },
      })
    }
    if (path === '/x/v3/fav/folder/created/list-all') {
      return jsonResp({
        code: 0,
        data: {
          list: [
            { id: 100, title: '我喜欢的音乐', media_count: 2, cover: 'https://i0.hdslb.com/f.jpg' },
          ],
        },
      })
    }
    if (path === '/x/v3/fav/resource/list') {
      return jsonResp({
        code: 0,
        data: {
          has_more: true,
          info: { media_count: 3 },
          medias: [
            { id: 1, bvid: 'BV17x411w7KC', cid: 123, title: '有效稿件', duration: 200, upper: { name: 'UP' }, attr: 0 },
            { id: 2, bvid: 'BV1xx411c7mD', title: '失效稿件', attr: 1 },
          ],
        },
      })
    }
    if (path === '/x/passport-tv-login/qrcode/auth_code') {
      return jsonResp({ code: 0, data: { url: 'https://passport.bilibili.com/h5/qr?x=1', auth_code: 'auth-1' } })
    }
    if (path === '/x/passport-tv-login/qrcode/poll') {
      return jsonResp({ code: 86101, message: '未扫码' })
    }
    return jsonResp({ code: -404, message: 'unknown path ' + path })
  }
  let xhrResponder = responder
  const MockXHR = makeXhrClass(() => xhrResponder)
  win.XMLHttpRequest = MockXHR
  setGlobal('XMLHttpRequest', MockXHR)

  // WBI 口令 + 签名
  const mixinKey = await wbi.getMixinKey()
  eq(mixinKey, 'ea1db124af3c7062474693fa704f4ff8', 'WBI 从 nav 获取口令并派生')
  ok(calls.some((c) => c.path === '/x/web-interface/nav'), 'WBI 首次请求 nav')
  const signedParams = await wbi.signedParams({ foo: 1, bar: 'x' })
  ok(!!signedParams.wts && /^[0-9a-f]{32}$/.test(signedParams.w_rid), 'signedParams 产出 wts/w_rid')
  eq(await wbi.getMixinKey(), mixinKey, 'WBI 口令缓存')

  // getUserInfo + 业务信封
  const navCallsBefore = calls.filter((c) => c.path === '/x/web-interface/nav').length
  const info = await bili.getUserInfo()
  eq(info, { isLogin: true, mid: 9, uname: 'Tester', face: '' }, 'getUserInfo 登录态')
  ok(
    calls.filter((c) => c.path === '/x/web-interface/nav').length === navCallsBefore + 1,
    'getUserInfo 请求 nav'
  )
  ok(
    calls.some((c) => c.headers.Cookie && c.headers.Cookie.indexOf('SESSDATA=sess') >= 0),
    '主站请求自动附带 Cookie'
  )
  ok(
    calls.every((c) => !c.headers.Referer || c.headers.Referer === CONFIG.BILI_REFERER),
    '主站请求带 Referer'
  )

  // BV 直查
  const bvSearch = await bili.search('BV17x411w7KC')
  eq(bvSearch.results.length, 1, 'BV 直查返回一条')
  eq(bvSearch.results[0].title, '晴天', 'BV 直查标题')
  eq(bvSearch.results[0].playable, true, 'BV 直查可播放')
  const viewCall = calls.filter((c) => c.path === '/x/web-interface/view').pop()
  ok(viewCall && viewCall.url.indexOf('bvid=BV17x411w7KC') >= 0, '直查请求 view?bvid')

  // 风控业务码 -352 → 刷口令 + 补签重试
  scenario = 'risk'
  const riskBefore = calls.length
  const riskJson = await request.getJson('/x/web-interface/search/all/v2', {
    params: { keyword: '测试', page: 1 },
  })
  const riskCalls = calls.slice(riskBefore).filter((c) => c.path === '/x/web-interface/search/all/v2')
  eq(riskJson.code, 0, '风控后补签成功')
  eq(riskCalls.length, 2, '风控补签重试一次')
  ok(riskCalls[0].url.indexOf('w_rid=') < 0, '首次请求未签名')
  ok(riskCalls[1].url.indexOf('w_rid=') >= 0 && riskCalls[1].url.indexOf('wts=') >= 0, '补签请求带 w_rid/wts')
  ok(calls.some((c) => c.path === '/x/web-interface/nav'), '补签前刷新 WBI 口令')

  // v_voucher 伪成功 → 当作风控补签重试
  scenario = 'voucher'
  const voucherBefore = calls.length
  const voucherJson = await request.getJson('/x/web-interface/search/all/v2', {
    params: { keyword: 'voucher' },
  })
  const voucherCalls = calls.slice(voucherBefore).filter((c) => c.path === '/x/web-interface/search/all/v2')
  eq(voucherJson.code, 0, 'v_voucher 后补签成功')
  eq(voucherCalls.length, 2, 'v_voucher 触发一次补签')
  ok(voucherCalls[1].url.indexOf('w_rid=') >= 0, 'v_voucher 重试带 w_rid')

  // HTTP 412 也走补签
  scenario = 'http412'
  const http412Before = calls.length
  const http412Json = await request.getJson('/x/web-interface/search/all/v2', {
    params: { keyword: '412' },
  })
  const http412Calls = calls
    .slice(http412Before)
    .filter((c) => c.path === '/x/web-interface/search/all/v2')
  eq(http412Json.code, 0, 'HTTP 412 补签成功')
  eq(http412Calls.length, 2, 'HTTP 412 补签一次')
  ok(http412Calls[0].url.indexOf('w_rid=') < 0, 'HTTP 412 首次未签名')
  ok(http412Calls[1].url.indexOf('w_rid=') >= 0, 'HTTP 412 重试带签名')

  // 未登录 nav → getUserInfo 返回 isLogin false 而不是抛错
  scenario = 'normal'
  const oldResponder = xhrResponder
  xhrResponder = (xhr) => {
    if (String(xhr.url).indexOf('/x/web-interface/nav') >= 0) {
      return jsonResp({ code: -101, message: '账号未登录' })
    }
    return oldResponder(xhr)
  }
  const anon = await bili.getUserInfo()
  eq(anon, { isLogin: false, mid: 0, uname: '', face: '' }, 'nav -101 视作未登录')
  xhrResponder = oldResponder

  // 推荐流 + 热门兜底
  const rec = await bili.getRecommendResources(1)
  eq(rec.source, 'rcmd', '推荐流来源 rcmd')
  eq(rec.tracks.length, 2, '推荐流过滤广告条目')
  eq(rec.tracks[0].bvid, 'BV17x411w7KC', '推荐条目 bvid')
  eq(rec.nextIdx, 2, '推荐 nextIdx 递增')
  ok(rec.hasMore === true, '推荐 hasMore')
  scenario = 'fallback'
  const fallbackRec = await bili.getRecommendResources(2)
  eq(fallbackRec.source, 'popular', '推荐流失败改走热门')
  eq(fallbackRec.tracks.length, 1, '热门过滤 redirect_url 条目')
  eq(fallbackRec.tracks[0].bvid, 'BV1vx411T7HC', '热门条目')
  eq(fallbackRec.nextIdx, 3, '热门 nextIdx')
  scenario = 'normal'

  // 取流：DASH 选档 / 跨档候选 / 回退 / flac+dolby 收录 / durl / 空流
  const stream = await bili.getAudioStreamInfo('BV17x411w7KC', 123, '30280')
  eq(stream.qualityId, '30280', 'DASH 选中 192K')
  eq(stream.candidates.length, 6, 'DASH 候选跨音质档拍平')
  ok(stream.candidates[0].indexOf('192.m4s') >= 0, '所选音质档候选优先')
  ok(
    stream.candidates.some((u) => u.indexOf('132.m4s') >= 0) &&
      stream.candidates.some((u) => u.indexOf('64.m4s') >= 0),
    '低音质档候选进入兜底'
  )
  eq(stream.codecs, 'mp4a.40.2', 'DASH codecs')
  eq(stream.mimeType, 'audio/mp4', 'DASH mimeType')
  const playurlCall = calls.filter((c) => c.path === '/x/player/wbi/playurl').pop()
  ok(playurlCall && playurlCall.url.indexOf('w_rid=') >= 0, 'playurl 使用 WBI 签名')
  ok(playurlCall && playurlCall.url.indexOf('fnval=4048') >= 0, 'playurl fnval=4048')

  scenario = 'crossTier'
  const crossStream = await bili.getAudioStreamInfo('BV17x411w7KC', 123, '30280')
  eq(crossStream.qualityId, '30280', '跨档候选仍优先所选音质')
  eq(
    crossStream.candidates,
    [
      'https://upos-sz-mirror01.bilivideo.com/192.m4s',
      'https://upos-sz-mirror02.bilivideo.com/192b.m4s',
      'https://xy223x.mcdn.bilivideo.cn:8082/64b.m4s',
      'https://upos-sz-mirror03.bilivideo.com/64.m4s',
    ],
    '所选档全 403 时仍带出低音质档 mcdn（档内 mcdn 优先）'
  )
  scenario = 'fallbackQuality'
  const lowStream = await bili.getAudioStreamInfo('BV17x411w7KC', 123, '30280')
  eq(lowStream.qualityId, '30216', '请求 30280 缺失回退 30216')
  scenario = 'durl'
  const durl = await bili.getAudioStreamInfo('BV17x411w7KC', 123, '30280')
  eq(durl.streamType, 'durl', '无 DASH 时回退 durl')
  eq(durl.qualityId, 'durl', 'durl qualityId')
  ok(durl.candidates.length === 2, 'durl 含 backup')
  scenario = 'emptyStream'
  await rejects(
    bili.getAudioStreamInfo('BV17x411w7KC', 123, '30280'),
    '没有任何流时抛错',
    (e) => /未返回可用音频流/.test(e.message)
  )
  scenario = 'normal'

  // resolveStream 缓存与过期重取
  const track = {
    id: 170001,
    bvid: 'BV17x411w7KC',
    cid: 123,
    title: '晴天',
    artist: '周杰伦',
    cover: '',
    duration: 269,
  }
  const beforeResolveCalls = calls.length
  const resolved1 = await bili.resolveStream(track, { qualityId: '30280' })
  ok(resolved1.candidates.length === 6, 'resolveStream 首次取流（跨档候选）')
  eq(track.qualityId, '30280', 'resolveStream 把 qualityId 挂到 track')
  ok(
    calls.slice(beforeResolveCalls).some((c) => c.path === '/x/player/wbi/playurl'),
    'resolveStream 调 playurl'
  )
  const callsAfterFirst = calls.length
  const resolved2 = await bili.resolveStream(track, { qualityId: '30280' })
  eq(calls.length, callsAfterFirst, 'resolveStream 命中未过期缓存不再取流')
  eq(resolved2.candidates, resolved1.candidates, '缓存候选一致')
  track.streams = track.streams.map((u) =>
    /[?&]deadline=\d+/.test(u)
      ? u.replace(/deadline=\d+/, 'deadline=1000000000')
      : u + (u.indexOf('?') >= 0 ? '&' : '?') + 'deadline=1000000000'
  )
  const resolved3 = await bili.resolveStream(track, { qualityId: '30280' })
  ok(calls.length > callsAfterFirst, '过期缓存重新取流')
  eq(resolved3.qualityId, '30280', '过期重取后 qualityId')
  ok(resolved3.candidates[0].indexOf('deadline=9999999999') >= 0, '重取拿到新地址')

  // 收藏夹
  const folders = await bili.getCreatedFavFolders(9)
  eq(folders, [{ mediaId: 100, title: '我喜欢的音乐', count: 2, cover: 'https://i0.hdslb.com/f.jpg' }], '收藏夹列表映射')
  const favPage = await bili.getFavResources(100, 1, 20)
  eq(favPage.tracks.length, 1, '收藏夹过滤失效稿件')
  eq(favPage.tracks[0].bvid, 'BV17x411w7KC', '收藏夹曲目 bvid')
  eq(favPage.hasMore, true, '收藏夹 hasMore')
  eq(favPage.total, 3, '收藏夹 total')
  const favCall = calls.filter((c) => c.path === '/x/v3/fav/resource/list').pop()
  ok(favCall && favCall.url.indexOf('media_id=100') >= 0, '收藏夹请求 media_id')

  // TV 扫码接口：APP 签名 & 根级 code 直通
  const qr = await bili.tvGenerateQrCode()
  eq(qr, { url: 'https://passport.bilibili.com/h5/qr?x=1', authCode: 'auth-1' }, 'tvGenerateQrCode')
  const passportCall = calls.filter((c) => c.path === '/x/passport-tv-login/qrcode/auth_code').pop()
  ok(passportCall && passportCall.method === 'POST', 'passport 请求为 POST')
  ok(passportCall && passportCall.headers['Content-Type'] === 'application/x-www-form-urlencoded', 'passport 表单头')
  ok(
    passportCall &&
      passportCall.body.indexOf('appkey=' + CONFIG.LOGIN.TV_APPKEY) >= 0 &&
      passportCall.body.indexOf('sign=') >= 0,
    'passport 请求带 APP 签名'
  )
  ok(passportCall && !passportCall.headers.Cookie, 'passport 登录请求不带旧 Cookie')
  const poll = await bili.tvPollQrCode('auth-1')
  eq(poll.code, 86101, 'tvPollQrCode 返回根级 code')
  const pollCall = calls.filter((c) => c.path === '/x/passport-tv-login/qrcode/poll').pop()
  ok(pollCall && pollCall.body.indexOf('auth_code=auth-1') >= 0, 'poll 带 auth_code')

  // auth startLogin / stopLogin（不等待 2s 轮询）
  await auth.startLogin()
  const authSnap = auth.snapshot()
  eq(authSnap.status, auth.STATUS.WAITING, 'startLogin 进入等待扫码')
  ok(authSnap.qrUrl.indexOf('passport.bilibili.com') >= 0, 'startLogin 保存二维码 URL')
  auth.stopLogin(true)
  eq(auth.snapshot().status, auth.STATUS.IDLE, 'stopLogin 重置 idle')

  // 本地曲库 / 设置持久化
  localStorage.clear()
  await library.ready()
  eq(library.getFavorites().length, 0, '曲库初始为空')
  const toggle1 = await library.toggleFavorite(track)
  eq(toggle1.added, true, '收藏新增')
  eq(library.isFavorite(track), true, 'isFavorite true')
  ok(
    JSON.parse(localStorage.getItem(CONFIG.STORAGE_KEYS.LOCAL_FAVS)).length === 1,
    '收藏写入 localStorage'
  )
  const toggle2 = await library.toggleFavorite(track)
  eq(toggle2.added, false, '收藏取消')
  eq(library.isFavorite(track), false, 'isFavorite false')
  await library.recordPlay(track)
  await library.recordPlay(track)
  eq(library.getHistory().length, 1, '历史去重')
  await library.recordPlay({
    id: 2,
    bvid: 'BV1xx411c7mD',
    title: '第二首',
    artist: '某人',
  })
  eq(library.getHistory()[0].bvid, 'BV1xx411c7mD', '历史最新在前')
  ok(
    JSON.parse(localStorage.getItem(CONFIG.STORAGE_KEYS.HISTORY)).length === 2,
    '历史写入 localStorage'
  )
  await library.clearHistory()
  eq(library.getHistory().length, 0, '清空历史')
  eq(localStorage.getItem(CONFIG.STORAGE_KEYS.HISTORY), null, '清空历史移除 key')

  eq(settings.getQuality(), AUDIO_QUALITY.HIGH, '默认音质 192K')
  let settingsEvents = 0
  const offSettings = settings.subscribe(() => settingsEvents++)
  eq(settings.setQuality(AUDIO_QUALITY.MID), '30232', 'setQuality 返回新值')
  eq(settings.getQuality(), '30232', 'setQuality 生效')
  eq(await settings.getSettings().keepAwake, false, '默认不常亮')
  eq(settings.setKeepAwake(true), true, 'setKeepAwake true')
  eq(JSON.parse(localStorage.getItem(CONFIG.STORAGE_KEYS.SETTINGS)).quality, '30232', '设置持久化')
  ok(settingsEvents >= 2, '设置变更 emit')
  offSettings()
  settings.setQuality(AUDIO_QUALITY.HIGH)
  settings.setKeepAwake(false)

  // 错误类 / 传输重试
  let attempts = 0
  xhrResponder = () => {
    attempts++
    return jsonResp({ code: -1, message: 'err' }, 500)
  }
  await rejects(
    http.rawFetch({ url: 'https://api.example/retry', responseType: 'json', timeout: 1000 }),
    '5xx 重试一次后仍失败',
    (e) => e instanceof errors.BiliNetworkException && e.statusCode === 500
  )
  eq(attempts, 2, '5xx 共尝试 2 次（MAX_ATTEMPTS）')

  let badJsonAttempts = 0
  xhrResponder = () => {
    badJsonAttempts++
    return { status: 200, headers: {}, text: '<html>bad</html>' }
  }
  await rejects(
    http.rawFetch({ url: 'https://api.example/badjson', responseType: 'json' }),
    '非 JSON 抛 BiliParseException',
    (e) => e instanceof errors.BiliParseException
  )
  eq(badJsonAttempts, 1, '解析错误不重试')

  // 播放器取消令牌（不初始化音频）
  const cancelToken = player.makeCancelToken()
  let fired = 0
  const offCancel = cancelToken.onCancel(() => fired++)
  cancelToken.cancel()
  cancelToken.cancel()
  eq(fired, 1, 'CancelToken.cancel 只触发一次')
  offCancel()
  let lateFired = 0
  cancelToken.onCancel(() => lateFired++)
  eq(lateFired, 1, '取消后注册的回调立即触发')
  ok(cancelToken.aborted === true, 'CancelToken.aborted true')
  const playerSnap = player.getSnapshot()
  eq(playerSnap.queue.length, 0, 'player 初始队列为空')
  eq(playerSnap.status, 'idle', 'player 初始 idle')

  // 整段下载回退：CDN 回 video/mp4 时重包装为 audio/mp4 再播
  const fakeAudio = {
    preload: '',
    src: '',
    volume: 1,
    paused: true,
    currentTime: 0,
    duration: 120,
    mozAudioChannelType: '',
    error: null,
    buffered: { length: 0 },
    setAttribute() {},
    removeAttribute(name) {
      if (name === 'src') this.src = ''
    },
    addEventListener() {},
    removeEventListener() {},
    load() {},
    play() {
      this.paused = false
      return Promise.resolve()
    },
    pause() {
      this.paused = true
    },
  }
  setGlobal('document', {
    hidden: false,
    createElement() {
      return fakeAudio
    },
  })
  const origCreateObjectURL = URL.createObjectURL
  const origRevokeObjectURL = URL.revokeObjectURL
  let capturedBlob = null
  let blobUrlSeq = 0
  URL.createObjectURL = function (obj) {
    if (obj && typeof obj.size === 'number') {
      capturedBlob = obj
      return 'blob:test-' + ++blobUrlSeq
    }
    return origCreateObjectURL.call(URL, obj)
  }
  URL.revokeObjectURL = function (url) {
    if (String(url).indexOf('blob:test-') !== 0 && origRevokeObjectURL) {
      origRevokeObjectURL.call(URL, url)
    }
  }
  const blobFetchCalls = []
  xhrResponder = (xhr) => {
    blobFetchCalls.push({ url: xhr.url, headers: xhr.headers, responseType: xhr.responseType })
    if (
      String(xhr.url).indexOf('/x/player/wbi/playurl') >= 0 ||
      String(xhr.url).indexOf('/x/player/playurl') >= 0
    ) {
      return jsonResp({
        code: 0,
        data: {
          dash: {
            audio: [
              {
                id: 30280,
                baseUrl:
                  'https://upos-sz-mirror08c.bilivideo.com/audio/song.m4s?deadline=9999999999',
                backupUrl: [],
                bandwidth: 192000,
                codecs: 'mp4a.40.2',
                mimeType: 'audio/mp4',
              },
            ],
          },
        },
      })
    }
    if (String(xhr.url).indexOf('/audio/song.m4s') >= 0) {
      return {
        status: 200,
        headers: { 'Content-Type': 'video/mp4' },
        blob: new Blob([new Uint8Array([1, 2, 3, 4])], { type: 'video/mp4' }),
      }
    }
    return jsonResp({ code: -404, message: 'unexpected ' + xhr.url })
  }
  player.playTracks(
    [
      {
        id: 170002,
        bvid: 'BV1blobTest',
        cid: 321,
        title: 'CDN video/mp4 音频',
        artist: 'Tester',
        cover: '',
        duration: 120,
      },
    ],
    0
  )
  for (let i = 0; i < 50 && !fakeAudio.src; i++) {
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
  ok(
    capturedBlob && capturedBlob.type === 'audio/mp4',
    'CDN video/mp4 的整段 Blob 重包装为 audio/mp4'
  )
  eq(capturedBlob && capturedBlob.size, 4, 'Blob 字节数保持不变')
  eq(fakeAudio.src, 'blob:test-1', 'audio.src 指向本地 Blob URL')
  const blobFetch = blobFetchCalls.filter((c) => c.url.indexOf('/audio/song.m4s') >= 0)[0]
  ok(blobFetch && blobFetch.headers.Referer === CONFIG.BILI_REFERER, '音频 Blob 请求带 Referer')
  ok(blobFetch && blobFetch.headers.Origin === CONFIG.BILI_ORIGIN, '音频 Blob 请求带 Origin')
  ok(blobFetch && blobFetch.headers['User-Agent'] === CONFIG.USER_AGENT, '音频 Blob 请求带 UA')
  player.pause()
  URL.createObjectURL = origCreateObjectURL
  URL.revokeObjectURL = origRevokeObjectURL
}

/* ================================================================== *
 * 5. k3x 平台适配器（mock Gecko 84+ b2g / fetch / daemon）
 * ================================================================== */

async function runK3xTests() {
  section('[12] k3x 平台适配器')

  const localStorage = createLocalStorage()
  const nav = {
    userAgent:
      'Mozilla/5.0 (Mobile; Nokia 2780 Flip; rv:84.0) Gecko/84.0 Firefox/84.0 KaiOS/3.0',
    b2g: {},
  }
  const win = {
    navigator: nav,
    localStorage,
    location: { href: '' },
    openCalls: [],
    open(url, target) {
      this.openCalls.push([url, target])
    },
  }
  setGlobal('window', win)
  setGlobal('navigator', nav)
  setGlobal('localStorage', localStorage)
  setGlobal('document', undefined)
  setGlobal('location', { href: '' })

  const k3x = await import('../src/platform/k3x/index.js')
  const daemon = await import('../src/platform/k3x/daemon.js')

  // activity
  const activities = []
  class MockWebActivity {
    constructor(name, data) {
      this.name = name
      this.data = data
      this.startCalls = 0
      activities.push(this)
    }
    start() {
      this.startCalls++
      if (this.name === 'fail') return Promise.reject(new Error('activity failed'))
      return Promise.resolve({ ok: true, name: this.name })
    }
  }
  win.WebActivity = MockWebActivity
  await k3x.openUrl('https://www.bilibili.com/')
  eq(activities[activities.length - 1].name, 'view', 'WebActivity view')
  eq(
    activities[activities.length - 1].data,
    { type: 'url', url: 'https://www.bilibili.com/' },
    'WebActivity openUrl data'
  )
  await k3x.configureDevice('volume')
  eq(
    activities[activities.length - 1].data,
    { target: 'device', section: 'volume' },
    'WebActivity configureDevice data'
  )
  const actResult = await k3x.openActivity('share', { type: 'text' })
  eq(actResult, { ok: true, name: 'share' }, 'WebActivity openActivity 返回结果')
  await rejects(
    k3x.openActivity('fail', {}),
    'WebActivity start 拒绝透传',
    (e) => e.message === 'activity failed'
  )
  win.WebActivity = undefined
  await k3x.openUrl('https://example.org/')
  eq(win.openCalls, [['https://example.org/', '_blank']], '无 WebActivity 时回退 window.open')
  await rejects(k3x.openActivity('x', {}), '无 WebActivity 时 activity reject')

  // audio（无 daemon 时 volume 返回 false Promise）
  const audioManager = Object.assign(createEventTarget(), {
    headphones: false,
    volumeControlChannel: 'normal',
  })
  nav.b2g.audioChannelManager = audioManager
  const media = Object.assign(createEventTarget(), { mozAudioChannelType: '' })
  k3x.audioChannel.attach(media)
  eq(media.mozAudioChannelType, 'content', 'k3x attach content 通道')
  eq(k3x.audioChannel.setVolumeControlChannel('content'), true, 'k3x setVolumeControlChannel')
  eq(audioManager.volumeControlChannel, 'content', 'k3x volumeControlChannel 写入')
  audioManager.headphones = true
  eq(k3x.audioChannel.isHeadphonesConnected(), true, 'k3x headphones')
  const hpEvents = []
  const offHp = k3x.audioChannel.onHeadphonesChange((v) => hpEvents.push(v))
  audioManager.dispatchEvent('headphoneschange')
  eq(hpEvents, [true], 'k3x headphoneschange')
  offHp()
  const interrupts = []
  const offInt = k3x.audioChannel.onInterrupt(media, (v) => interrupts.push(v))
  media.dispatchEvent('mozinterruptbegin')
  media.dispatchEvent('mozinterruptend')
  eq(interrupts, [true, false], 'k3x audio interrupt 事件')
  offInt()
  eq(await k3x.audioChannel.volumeUp(), false, '无 daemon 时 volumeUp false')
  eq(await k3x.audioChannel.volumeDown(), false, '无 daemon 时 volumeDown false')
  eq(await k3x.audioChannel.volumeShow(), false, '无 daemon 时 volumeShow false')

  // appStorage
  k3x.appStorage.setItem('k3', 'v3')
  eq(k3x.appStorage.getItem('k3'), 'v3', 'k3x appStorage 写读')
  eq(localStorage.getItem('k3'), 'v3', 'k3x appStorage 落 localStorage')
  k3x.appStorage.removeItem('k3')
  eq(k3x.appStorage.getItem('k3'), null, 'k3x appStorage 删除')

  // notifications
  const NotificationMock = function (title, opts) {
    NotificationMock.last = { title, opts }
  }
  NotificationMock.permission = 'granted'
  win.Notification = NotificationMock
  setGlobal('Notification', NotificationMock)
  eq(k3x.notifications.show('标题', { body: '内容' }), true, 'k3x notifications.show')
  eq(NotificationMock.last.opts.icon, '/icons/icon112.png', 'k3x 通知默认图标')
  NotificationMock.permission = 'denied'
  eq(k3x.notifications.show('x', {}), false, 'k3x 通知权限拒绝 false')
  NotificationMock.permission = 'granted'

  // systemMessages（ServiceWorker 路径）
  eq(await k3x.systemMessages.subscribe('alarm'), false, '无 ServiceWorker 时 subscribe false')
  const swListeners = []
  const swSubscriptions = []
  const swRegistrations = []
  const swRegistration = {
    systemMessageManager: {
      subscribe(name) {
        swSubscriptions.push(name)
        return Promise.resolve(true)
      },
    },
  }
  nav.serviceWorker = {
    register(url) {
      swRegistrations.push(url)
      return Promise.resolve(swRegistration)
    },
    ready: Promise.resolve(swRegistration),
    addEventListener(type, fn) {
      if (type === 'message') swListeners.push(fn)
    },
    removeEventListener(type, fn) {
      if (type !== 'message') return
      const i = swListeners.indexOf(fn)
      if (i >= 0) swListeners.splice(i, 1)
    },
  }
  eq(await k3x.systemMessages.subscribe('alarm'), true, 'k3x SW subscribe')
  ok(swRegistrations.indexOf('/sw.js') >= 0, 'k3x 注册 /sw.js')
  ok(swSubscriptions.indexOf('alarm') >= 0, 'k3x systemMessageManager.subscribe alarm')
  const swGot = []
  const offSwMsg = k3x.systemMessages.on('alarm', (data) => swGot.push(data))
  await new Promise((r) => setTimeout(r, 0))
  swListeners.slice().forEach((fn) =>
    fn({ data: { type: 'systemmessage', name: 'alarm', data: { id: 1 } } })
  )
  swListeners.slice().forEach((fn) =>
    fn({ data: { type: 'systemmessage', name: 'other', data: { id: 2 } } })
  )
  eq(swGot, [{ id: 1 }], 'k3x SW systemmessage 转发回调')
  offSwMsg()
  swListeners.slice().forEach((fn) =>
    fn({ data: { type: 'systemmessage', name: 'alarm', data: { id: 3 } } })
  )
  eq(swGot.length, 1, 'k3x 取消 SW message 监听')
  nav.serviceWorker = undefined

  // daemon 服务（预置 lib_* 全局，跳过脚本注入）
  let sessionOpens = []
  class MockSession {
    constructor() {
      this.closed = false
    }
    open(mode, host, token, state, flag) {
      sessionOpens.push({ mode, host, token, flag, session: this })
      state.onsessionconnected()
    }
    close() {
      this.closed = true
    }
  }
  const settingsCalls = []
  const settingsService = {
    get(key) {
      settingsCalls.push(['get', key])
      return Promise.resolve({ name: key, value: key === 'a' ? '1' : 'v-' + key })
    },
    set(list) {
      settingsCalls.push(['set', list])
      return Promise.resolve()
    },
    getBatch(keys) {
      settingsCalls.push(['getBatch', keys.slice()])
      return Promise.resolve(keys.map((k) => ({ name: k, value: 'batch-' + k })))
    },
  }
  const audioServiceCalls = []
  const audioService = {
    requestVolumeUp() {
      audioServiceCalls.push('up')
      return Promise.resolve()
    },
    requestVolumeDown() {
      audioServiceCalls.push('down')
      return Promise.resolve()
    },
    requestVolumeShow() {
      audioServiceCalls.push('show')
      return Promise.resolve()
    },
  }
  let contactsReleased = false
  let contactsFindArgs = null
  const contactsService = {
    find(params, count) {
      contactsFindArgs = { params, count }
      return Promise.resolve({
        next() {
          return Promise.resolve([
            { id: 7, givenName: '李', familyName: '四', tel: [{ value: '999', pref: true }] },
          ])
        },
        release() {
          contactsReleased = true
        },
      })
    },
  }
  let screenEnabled = true
  let cpuSleepAllowed = false
  let powerOffCalled = false
  let rebootCalled = false
  const powerService = {
    get screenEnabled() {
      return Promise.resolve(screenEnabled)
    },
    set screenEnabled(v) {
      screenEnabled = !!v
    },
    set cpuSleepAllowed(v) {
      cpuSleepAllowed = !!v
    },
    powerOff() {
      powerOffCalled = true
      return Promise.resolve()
    },
    reboot() {
      rebootCalled = true
      return Promise.resolve()
    },
  }
  const caps = {
    'device.qwerty': true,
    'hardware.memory': 256,
    'device.storage.size': 4294967296,
    'device.capabilities.touch': true,
    'ro.product.brand': 'Nokia',
    'ro.product.name': '2780 Flip',
  }
  const capCalls = []
  const capService = {
    get(key) {
      capCalls.push(key)
      return Promise.resolve(caps[key])
    },
  }
  const libContacts = {
    FilterOption: { CONTAINS: 3 },
    FilterByOption: { NAME: 1 },
    ContactsManager: { get: () => Promise.resolve(contactsService) },
  }
  setGlobal('lib_session', { Session: MockSession })
  setGlobal('lib_settings', { SettingsManager: { get: () => Promise.resolve(settingsService) } })
  setGlobal('lib_audiovolume', { AudioVolumeManager: { get: () => Promise.resolve(audioService) } })
  setGlobal('lib_contacts', libContacts)
  setGlobal('lib_powermanager', { PowermanagerService: { get: () => Promise.resolve(powerService) } })
  setGlobal('lib_devicecapability', {
    DeviceCapabilityManager: { get: () => Promise.resolve(capService) },
  })
  nav.b2g.externalapi = {
    getToken() {
      return Promise.resolve('tok-123')
    },
  }
  daemon.resetForTest()

  // settings
  eq(k3x.settings.available(), true, 'k3x settings.available（有 b2g）')
  eq(await k3x.settings.get('a'), '1', 'k3x settings.get')
  await k3x.settings.set('a', '2')
  eq(settingsCalls.filter((c) => c[0] === 'set')[0][1], [{ name: 'a', value: '2' }], 'k3x settings.set 数组形态')
  eq(
    await k3x.settings.getBatch(['a', 'b']),
    { a: 'batch-a', b: 'batch-b' },
    'k3x settings.getBatch'
  )
  ok(sessionOpens.length > 0, 'k3x daemon session.open 调用')
  eq(sessionOpens[0].mode, 'websocket', 'k3x daemon open mode')
  eq(sessionOpens[0].host, 'localhost', 'k3x daemon device host')
  eq(sessionOpens[0].token, 'tok-123', 'k3x daemon token 来自 externalapi')
  eq(sessionOpens[0].flag, true, 'k3x daemon session.open 第 5 参数')

  // contacts
  eq(
    await k3x.contacts.search('李', 5),
    [{ id: '7', name: '李 四', tel: '999' }],
    'k3x contacts.search'
  )
  ok(contactsReleased, 'k3x contacts cursor.release 调用')
  eq(contactsFindArgs.params.filterValue, '李', 'k3x contacts find filterValue')
  eq(contactsFindArgs.params.filterOption, 3, 'k3x contacts FilterOption.CONTAINS')
  eq(contactsFindArgs.params.filterBy, [1], 'k3x contacts FilterByOption.NAME')
  eq(contactsFindArgs.count, 5, 'k3x contacts batchSize')

  // audio volume via daemon
  eq(await k3x.audioChannel.volumeUp(), true, 'k3x daemon volumeUp')
  eq(await k3x.audioChannel.volumeDown(), true, 'k3x daemon volumeDown')
  eq(await k3x.audioChannel.volumeShow(), true, 'k3x daemon volumeShow')
  eq(audioServiceCalls, ['up', 'down', 'show'], 'k3x AudioVolumeManager 方法映射')

  // power
  eq(await k3x.power.getScreenEnabled(), true, 'k3x power.getScreenEnabled')
  eq(await k3x.power.setScreenEnabled(false), true, 'k3x power.setScreenEnabled')
  eq(screenEnabled, false, 'k3x power 属性写入')
  eq(await k3x.power.keepAwake(true), true, 'k3x keepAwake daemon')
  eq(cpuSleepAllowed, true, 'k3x keepAwake 设置 cpuSleepAllowed')
  eq(await k3x.power.keepAwake(false), true, 'k3x keepAwake off')
  eq(cpuSleepAllowed, false, 'k3x keepAwake off 写回 cpuSleepAllowed false')
  eq(await k3x.power.powerOff(), true, 'k3x powerOff')
  eq(await k3x.power.reboot(), true, 'k3x reboot')
  ok(powerOffCalled && rebootCalled, 'k3x powerOff/reboot 调用')
  nav.requestWakeLock = (type) => ({
    type,
    unlocked: false,
    unlock() {
      this.unlocked = true
    },
  })
  const lock1 = await k3x.power.keepAwake(true)
  eq(lock1, true, 'k3x keepAwake 优先 requestWakeLock')
  const offLock = await k3x.power.keepAwake(false)
  eq(offLock, true, 'k3x keepAwake unlock')
  nav.requestWakeLock = undefined

  // alarms（b2g.alarmManager，Promise 与 DOMRequest 两形态）
  const alarmAdds = []
  nav.b2g.alarmManager = {
    add(options) {
      alarmAdds.push(options)
      return Promise.resolve(77)
    },
    getAll() {
      return Promise.resolve([{ id: 77 }])
    },
    remove() {
      return Promise.resolve(true)
    },
  }
  eq(k3x.alarms.available(), true, 'k3x alarms.available')
  const alarmDate = new Date(1700000000000)
  eq(await k3x.alarms.add(alarmDate, { a: 1 }, true), 77, 'k3x alarms.add Promise')
  eq(alarmAdds[0].ignoreTimezone, false, 'k3x honorTimezone -> ignoreTimezone false')
  await k3x.alarms.add(alarmDate, { a: 2 }, false)
  eq(alarmAdds[1].ignoreTimezone, true, 'k3x ignoreTimezone true')
  eq(await k3x.alarms.getAll(), [{ id: 77 }], 'k3x alarms.getAll')
  eq(await k3x.alarms.remove(77), true, 'k3x alarms.remove')
  nav.b2g.alarmManager.add = () => domRequestWith(88)
  eq(await k3x.alarms.add(alarmDate, {}, true), 88, 'k3x alarms.add DOMRequest')
  nav.b2g.alarmManager = undefined
  eq(k3x.alarms.available(), false, '无 alarmManager available false')
  eq(await k3x.alarms.add(alarmDate, {}, true), null, '无 alarmManager add null')
  eq(await k3x.alarms.getAll(), [], '无 alarmManager getAll []')

  // deviceStorage（b2g.getDeviceStorage）
  const areas = []
  nav.b2g.getDeviceStorage = (area) => {
    areas.push(area)
    return {
      freeSpace() {
        return Promise.resolve(1024)
      },
      usedSpace() {
        return domRequestWith(512)
      },
      available() {
        return true
      },
    }
  }
  eq(k3x.deviceStorage.available(), true, 'k3x deviceStorage.available')
  eq(await k3x.deviceStorage.freeSpace('music'), 1024, 'k3x deviceStorage.freeSpace Promise')
  eq(await k3x.deviceStorage.usedSpace('sdcard'), 512, 'k3x deviceStorage.usedSpace DOMRequest')
  eq(await k3x.deviceStorage.isAvailable(), true, 'k3x deviceStorage.isAvailable')
  ok(areas.includes('music') && areas.includes('sdcard'), 'k3x getDeviceStorage 区域参数')
  nav.b2g.getDeviceStorage = undefined
  eq(k3x.deviceStorage.available(), false, '无 getDeviceStorage available false')
  eq(await k3x.deviceStorage.freeSpace(), null, '无 getDeviceStorage freeSpace null')

  // deviceCapabilities via daemon
  eq(await k3x.deviceCapabilities.get('device.qwerty'), true, 'k3x deviceCapabilities.get')
  const info = await k3x.deviceCapabilities.info()
  eq(info.target, 'k3x', 'k3x info.target')
  eq(info.gecko, '84.0', 'k3x UA Gecko')
  eq(info.version, '3.0', 'k3x UA KaiOS')
  eq(info.qwerty, true, 'k3x info.qwerty')
  eq(info.memoryMB, 256, 'k3x info.memoryMB')
  eq(info.storageBytes, 4294967296, 'k3x info.storageBytes')
  eq(info.brand, 'Nokia', 'k3x info.brand')
  eq(info.model, '2780 Flip', 'k3x info.model')
  ok(capCalls.includes('device.qwerty'), 'k3x DeviceCapabilityManager.get 被调用')
  daemon.resetForTest()
  delete nav.b2g.externalapi

  // http: systemXHR 优先
  let xhrResponder = () => ({})
  const MockXHR = makeXhrClass(() => xhrResponder)
  win.XMLHttpRequest = MockXHR
  setGlobal('XMLHttpRequest', MockXHR)
  eq(k3x.http.describe(), { target: 'k3x', transport: 'xhr-system', systemXHR: true }, 'k3x http.describe systemXHR')
  xhrResponder = () => ({
    status: 200,
    headers: { 'Content-Type': 'application/json' },
    text: '{"ok":true}',
  })
  const xhrRes = await k3x.http.request({
    url: 'https://api.example/x',
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Referer: 'https://www.bilibili.com/' },
    body: '{}',
    responseType: 'text',
    timeout: 1000,
  })
  eq(xhrRes, {
    status: 200,
    headers: { 'content-type': 'application/json' },
    text: '{"ok":true}',
  }, 'k3x http XHR 响应')
  const lastXhr = MockXHR.created[MockXHR.created.length - 1]
  eq(lastXhr.opts.mozSystem, true, 'k3x XHR mozSystem')
  eq(lastXhr.headers.Referer, 'https://www.bilibili.com/', 'k3x XHR 可设 Referer')

  // http: fetch 回退（无 systemXHR / 非特权环境）
  function NoSystemXHR() {
    this.mozSystem = undefined
  }
  win.XMLHttpRequest = NoSystemXHR
  let fetchCalls = []
  let fetchHang = false
  win.fetch = (url, init) => {
    fetchCalls.push({ url, init })
    if (url.indexOf('/network-error') >= 0) {
      return Promise.reject(new Error('offline'))
    }
    if (url.indexOf('/hang') >= 0 || fetchHang) {
      return new Promise((resolve, reject) => {
        if (init && init.signal && init.signal.addEventListener) {
          init.signal.addEventListener('abort', () => reject(new Error('aborted')))
        }
      })
    }
    const chunks = [new Uint8Array([1, 2]), new Uint8Array([3])]
    const response = {
      status: 200,
      headers: {
        forEach(cb) {
          cb('text/plain', 'Content-Type')
          cb('42', 'Content-Length')
        },
      },
      text() {
        return Promise.resolve('hello-fetch')
      },
      blob() {
        return Promise.resolve(new Blob(['blob-data'], { type: 'text/plain' }))
      },
      arrayBuffer() {
        return Promise.resolve(new Uint8Array([9, 8]).buffer)
      },
    }
    if (url.indexOf('/stream') >= 0) {
      response.body = {
        getReader() {
          let i = 0
          return {
            read() {
              if (i < chunks.length) return Promise.resolve({ done: false, value: chunks[i++] })
              return Promise.resolve({ done: true })
            },
            cancel() {
              return Promise.resolve()
            },
          }
        },
      }
    }
    return Promise.resolve(response)
  }
  eq(k3x.http.describe(), { target: 'k3x', transport: 'fetch', systemXHR: false }, 'k3x http.describe fetch')
  const fetchText = await k3x.http.request({
    url: 'https://api.example/fetch-text',
    method: 'GET',
    headers: {
      Accept: 'application/json',
      Cookie: 'SESSDATA=x',
      Referer: 'https://www.bilibili.com/',
      Origin: 'https://www.bilibili.com',
      'User-Agent': 'UA',
      'X-Keep': 'yes',
    },
    responseType: 'text',
    timeout: 1000,
  })
  eq(fetchText.status, 200, 'k3x fetch status')
  eq(fetchText.text, 'hello-fetch', 'k3x fetch text')
  eq(fetchText.headers['content-type'], 'text/plain', 'k3x fetch headers 小写')
  const fetchCall = fetchCalls[fetchCalls.length - 1]
  eq(fetchCall.init.credentials, 'include', 'k3x fetch credentials include')
  eq(fetchCall.init.headers['X-Keep'], 'yes', 'k3x fetch 保留普通头')
  ok(
    fetchCall.init.headers.Cookie === undefined &&
      fetchCall.init.headers.Referer === undefined &&
      fetchCall.init.headers.Origin === undefined &&
      fetchCall.init.headers['User-Agent'] === undefined,
    'k3x fetch 过滤 forbidden 请求头'
  )

  const progress = []
  const fetchBlob = await k3x.http.request({
    url: 'https://cdn.example/stream',
    responseType: 'blob',
    timeout: 1000,
    onProgress(loaded, total) {
      progress.push([loaded, total])
    },
  })
  ok(fetchBlob.blob && fetchBlob.blob.size === 3, 'k3x fetch blob 流式读取')
  eq(progress, [[2, 42], [3, 42]], 'k3x fetch onProgress')
  const fetchAb = await k3x.http.request({
    url: 'https://cdn.example/ab',
    responseType: 'arraybuffer',
    timeout: 1000,
  })
  eq(fetchAb.arrayBuffer.byteLength, 2, 'k3x fetch arraybuffer')

  await rejects(
    k3x.http.request({ url: 'https://api.example/network-error', timeout: 1000 }),
    'k3x fetch 网络错误 NetworkError',
    (e) => e.name === 'NetworkError'
  )
  await rejects(
    k3x.http.request({ url: 'https://api.example/hang', timeout: 10 }),
    'k3x fetch 超时 TimeoutError',
    (e) => e.name === 'TimeoutError' && e.isTimeout === true
  )
  const preCancel = createPromptToken()
  preCancel.cancel()
  await rejects(
    k3x.http.request({ url: 'https://api.example/x', signal: preCancel }),
    'k3x fetch 预取消 AbortError',
    (e) => e.name === 'AbortError'
  )
  const cancelToken = createPromptToken()
  const pendingFetch = k3x.http.request({
    url: 'https://api.example/hang2',
    timeout: 0,
    signal: cancelToken,
  })
  setTimeout(() => cancelToken.cancel(), 0)
  await rejects(pendingFetch, 'k3x fetch 取消在飞请求 AbortError', (e) => e.name === 'AbortError')

  delete win.fetch
  win.XMLHttpRequest = undefined
  eq(await daemon.requestVolume('bogus'), false, 'daemon.requestVolume 非法 action false')
  daemon.resetForTest()
}

/* ================================================================== *
 * 入口
 * ================================================================== */

async function main() {
  runPureTests()
  await runContractTests()
  const env = await runK25Tests()

  // 清理 k25 测试的 mock 后运行 core 集成（仍复用同一套 k25 mock 环境与 localStorage）
  await runCoreIntegration(env)

  // k3x 适配器测试（见 runK3xTests，若存在）
  if (typeof runK3xTests === 'function') {
    await runK3xTests()
  }

  for (const name of [...savedGlobals.keys()].reverse()) restoreGlobal(name)

  console.log(`\n通过 ${pass} 项，失败 ${fail} 项`)
  if (fail > 0) {
    console.error('\n失败项：')
    for (const f of failures) console.error('  ✗ ' + f)
    process.exitCode = 1
  } else {
    console.log('全部通过 ✓')
  }
}

await main()
