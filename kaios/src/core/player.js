/**
 * 播放器核心：队列、取流、音频缓冲与播放控制。
 *
 * 播放链路说明：
 *   - B 站 CDN 按 Referer/UA 防盗链，直接给 <audio src> 会 403，所以音频字节
 *     统一经平台 http（2.5 systemXHR / 3.x 适配）带请求头拉取；
 *   - 优先用 MediaSource 分片追加（DASH 音频，256 KiB Range 顺序拉取，边下边播，
 *     内存占用低）；MediaSource 不可用 / 编码不支持 / 追加失败时回退整段下载为
 *     Blob 后播放；
 *   - 切换曲目时用 generation + CancelToken 取消上一首在飞的请求，避免旧回调
 *     覆盖新状态。
 *
 * 模块顶层不触碰 document/window，init() 时才创建 <audio>。
 */

import { audioChannel, notifications } from '@platform'
import { CONFIG } from './config.js'
import { resolveStream } from './bili_api.js'
import { rawFetch, buildMediaHeaders } from './http.js'
import { audioMimeForStream, retypeAudioBlob } from './cdn.js'
import {
  normalizeTrack,
  dedupeTracks,
  findTrackIndex,
  trackKey,
} from './tracks.js'
import { createEmitter } from './emitter.js'
import { readJson, writeJson } from './storage.js'
import * as library from './library.js'
import * as settings from './settings.js'

const MSE_CHUNK_BYTES = 256 * 1024
const MSE_AHEAD_SECONDS = 25
// 候选已按「所选音质档 → 其余档」拍平排序（每档内 mcdn 优先）；
// 3 档 × 3 节点最多 9 条，留到 10 确保低音质档里的 mcdn 不会被截断
const MAX_CANDIDATES = 10
const MAX_BLOB_BYTES = 60 * 1024 * 1024

const state = {
  queue: [],
  index: -1,
  current: null,
  status: 'idle', // idle | loading | playing | paused | error
  position: 0,
  duration: 0,
  buffered: 0,
  loadingProgress: 0,
  message: '',
  error: '',
}

const emitter = createEmitter()
let audio = null
let initialized = false
let generation = 0
let cancelToken = null
let objectUrl = ''
let mediaSource = null
let sourceBuffer = null
let ignoreMediaEvents = false

/* ------------------------------------------------------------ 取消令牌 */

export function makeCancelToken() {
  let aborted = false
  let listeners = []
  return {
    get aborted() {
      return aborted
    },
    cancel() {
      if (aborted) return
      aborted = true
      const list = listeners.slice()
      listeners = []
      for (let i = 0; i < list.length; i++) {
        try {
          list[i]()
        } catch (e) {}
      }
    },
    onCancel(fn) {
      if (typeof fn !== 'function') return function () {}
      if (aborted) {
        try {
          fn()
        } catch (e) {}
        return function () {}
      }
      listeners.push(fn)
      return function () {
        const i = listeners.indexOf(fn)
        if (i >= 0) listeners.splice(i, 1)
      }
    },
  }
}

function cancelledError() {
  const e = new Error('已取消')
  e.isAborted = true
  return e
}

/* -------------------------------------------------------------- 状态读取 */

export function getSnapshot() {
  const track = state.current
  return {
    queue: state.queue.slice(),
    index: state.index,
    current: track,
    status: state.status,
    position: state.position,
    duration: state.duration || (track && track.duration) || 0,
    buffered: state.buffered,
    loadingProgress: state.loadingProgress,
    message: state.message,
    error: state.error,
    favorite: track ? library.isFavorite(track) : false,
    quality: settings.getQuality(),
    volume: audio && typeof audio.volume === 'number' ? audio.volume : 1,
  }
}

export function subscribe(fn) {
  return emitter.subscribe(fn)
}

function notify() {
  emitter.emit(getSnapshot())
}

export function getCurrentTrack() {
  return state.current
}

export function getQueue() {
  return state.queue.slice()
}

/* ------------------------------------------------------------ 队列持久化 */

function persistQueue() {
  writeJson(CONFIG.STORAGE_KEYS.QUEUE, {
    queue: state.queue,
    index: state.index,
  })
}

function loadPersistedQueue() {
  const saved = readJson(CONFIG.STORAGE_KEYS.QUEUE, null)
  if (!saved || !Array.isArray(saved.queue)) return
  const tracks = dedupeTracks(saved.queue)
  if (!tracks.length) return
  let idx = Number(saved.index)
  if (!isFinite(idx) || idx < 0 || idx >= tracks.length) idx = 0
  state.queue = tracks
  state.index = idx
  state.current = tracks[idx]
  state.duration = tracks[idx].duration || 0
  state.status = 'paused'
  state.position = 0
  state.message = ''
  state.error = ''
}

/* ---------------------------------------------------------------- 初始化 */

export function init() {
  if (initialized) return
  initialized = true
  if (typeof document !== 'undefined' && document.createElement) {
    try {
      audio = document.createElement('audio')
      audio.preload = 'auto'
      if (audio.setAttribute) audio.setAttribute('playsinline', '')
      bindAudioEvents(audio)
      audioChannel.attach(audio)
      audioChannel.setVolumeControlChannel('content')
      audioChannel.onInterrupt(audio, function (interrupted) {
        if (interrupted) {
          interruptPause()
        }
      })
    } catch (e) {
      console.warn('[Player] 音频元素初始化失败:', e && e.message)
      audio = null
    }
  }
  loadPersistedQueue()
}

function bindAudioEvents(el) {
  el.addEventListener('timeupdate', function () {
    if (ignoreMediaEvents) return
    syncFromAudio()
  })
  el.addEventListener('durationchange', function () {
    if (ignoreMediaEvents) return
    syncFromAudio()
  })
  el.addEventListener('loadedmetadata', function () {
    if (ignoreMediaEvents) return
    syncFromAudio()
  })
  el.addEventListener('progress', function () {
    if (ignoreMediaEvents) return
    const changed = refreshBuffered()
    if (changed) notify()
  })
  el.addEventListener('playing', function () {
    if (ignoreMediaEvents) return
    if (state.status !== 'playing') {
      state.status = 'playing'
      state.message = ''
      state.error = ''
      notify()
    }
    maybeShowBackgroundNotification()
  })
  el.addEventListener('play', function () {
    if (ignoreMediaEvents) return
    if (state.status === 'paused' || state.status === 'loading') {
      state.status = 'playing'
      state.message = ''
      notify()
    }
  })
  el.addEventListener('pause', function () {
    if (ignoreMediaEvents) return
    if (state.status === 'playing') {
      state.status = 'paused'
      state.message = '已暂停'
      notify()
    }
  })
  el.addEventListener('waiting', function () {
    if (ignoreMediaEvents) return
    if (state.status === 'playing') {
      state.message = '缓冲中…'
      notify()
    }
  })
  el.addEventListener('canplay', function () {
    if (ignoreMediaEvents) return
    if (state.status === 'playing' && state.message === '缓冲中…') {
      state.message = ''
      notify()
    }
  })
  el.addEventListener('ended', function () {
    if (ignoreMediaEvents) return
    next(true)
  })
  el.addEventListener('error', function () {
    if (ignoreMediaEvents) return
    if (!state.current) return
    const err = el.error
    const code = err && err.code
    if (
      state.status === 'playing' ||
      state.status === 'paused' ||
      state.status === 'loading'
    ) {
      state.status = 'error'
      state.error = '音频播放失败' + (code ? '（code ' + code + '）' : '')
      state.message = state.error
      notify()
    }
  })
}

function syncDuration() {
  if (!audio) return state.duration
  let d = 0
  try {
    if (isFinite(audio.duration) && audio.duration > 0) d = audio.duration
  } catch (e) {}
  if (!d && state.current && state.current.duration) d = state.current.duration
  if (d && d !== state.duration) state.duration = d
  return state.duration
}

function refreshBuffered() {
  if (!audio) return false
  let end = 0
  try {
    const b = audio.buffered
    if (b && b.length) end = b.end(b.length - 1)
  } catch (e) {}
  if (end > state.buffered + 0.25) {
    state.buffered = end
    return true
  }
  return false
}

function syncFromAudio() {
  if (!audio) return
  let pos = 0
  try {
    pos = Number(audio.currentTime) || 0
  } catch (e) {}
  let changed = false
  if (Math.abs(pos - state.position) > 0.05) {
    state.position = pos
    changed = true
  }
  const prevDuration = state.duration
  syncDuration()
  if (state.duration !== prevDuration) changed = true
  if (refreshBuffered()) changed = true
  if (changed) notify()
}

function maybeShowBackgroundNotification() {
  try {
    if (typeof document === 'undefined' || !document.hidden) return
    if (!state.current || typeof notifications === 'undefined') return
    notifications.show(state.current.title, {
      body: state.current.artist,
      tag: 'bilimusic-now-playing',
      icon: '/icons/icon112.png',
    })
  } catch (e) {}
}

/* ------------------------------------------------------------ 媒体清理 */

function cancelActive() {
  if (cancelToken) {
    try {
      cancelToken.cancel()
    } catch (e) {}
    cancelToken = null
  }
}

function revokeObjectUrl() {
  if (
    objectUrl &&
    typeof URL !== 'undefined' &&
    URL.revokeObjectURL
  ) {
    try {
      URL.revokeObjectURL(objectUrl)
    } catch (e) {}
  }
  objectUrl = ''
}

function teardownMedia() {
  ignoreMediaEvents = true
  if (audio) {
    try {
      audio.pause()
    } catch (e) {}
    try {
      audio.removeAttribute('src')
      audio.load()
    } catch (e) {}
  }
  revokeObjectUrl()
  mediaSource = null
  sourceBuffer = null
}

function interruptPause() {
  if (state.status === 'playing' || state.status === 'loading') {
    pause()
    state.message = '已暂停（音频被系统打断）'
    notify()
  }
}

/* ------------------------------------------------------------ 播放控制 */

export function playTracks(tracks, startIndex) {
  if (!initialized) init()
  const list = dedupeTracks(tracks)
  if (!list.length) return false
  let idx = Number(startIndex)
  if (!isFinite(idx) || idx < 0 || idx >= list.length) idx = 0
  state.queue = list
  state.index = idx
  state.current = list[idx]
  persistQueue()
  notify()
  startCurrent()
  return true
}

export function playAll(tracks) {
  return playTracks(tracks, 0)
}

export function playTrack(track) {
  if (!initialized) init()
  const t = normalizeTrack(track)
  if (!t) return false
  const idx = findTrackIndex(state.queue, t)
  if (idx >= 0) {
    const sameCurrent = idx === state.index
    if (sameCurrent) {
      if (state.status === 'playing' || state.status === 'loading') return true
      if (state.status === 'paused' && audio && audio.src) {
        resumeAudio()
        return true
      }
      state.current = state.queue[idx]
      notify()
      startCurrent()
      return true
    }
    state.index = idx
    state.current = state.queue[idx]
    persistQueue()
    notify()
    startCurrent()
    return true
  }
  let insertAt = state.queue.length
  if (state.index >= 0 && state.index < state.queue.length) {
    insertAt = state.index + 1
  }
  state.queue.splice(insertAt, 0, t)
  state.index = insertAt
  state.current = t
  persistQueue()
  notify()
  startCurrent()
  return true
}

export function jumpTo(index) {
  if (!initialized) init()
  const i = Number(index)
  if (!isFinite(i) || i < 0 || i >= state.queue.length) return false
  if (i === state.index) {
    if (state.status === 'playing' || state.status === 'loading') return true
    if (state.status === 'paused' && audio && audio.src) {
      resumeAudio()
      return true
    }
    state.current = state.queue[i]
    notify()
    startCurrent()
    return true
  }
  state.index = i
  state.current = state.queue[i]
  persistQueue()
  notify()
  startCurrent()
  return true
}

export function play() {
  if (!initialized) init()
  if (!state.current) return
  if (state.status === 'playing' || state.status === 'loading') return
  if (state.status === 'paused' && audio && audio.src) {
    resumeAudio()
    return
  }
  startCurrent()
}

export function pause() {
  if (state.status === 'loading') {
    generation++
    cancelActive()
    teardownMedia()
    state.status = 'paused'
    state.buffered = 0
    state.loadingProgress = 0
    state.position = 0
    state.message = '已暂停'
    notify()
    return
  }
  if (audio && (state.status === 'playing' || !audio.paused)) {
    try {
      audio.pause()
    } catch (e) {}
    if (state.status === 'playing') {
      state.status = 'paused'
      state.message = '已暂停'
      notify()
    }
  }
}

export function toggle() {
  if (state.status === 'playing' || state.status === 'loading') {
    pause()
  } else {
    play()
  }
}

export function next(auto) {
  if (!initialized) init()
  if (!state.queue.length) return
  if (state.index + 1 < state.queue.length) {
    state.index++
    state.current = state.queue[state.index]
    persistQueue()
    notify()
    startCurrent()
    return
  }
  if (auto) {
    generation++
    cancelActive()
    teardownMedia()
    state.status = 'paused'
    state.position = 0
    state.buffered = 0
    state.loadingProgress = 0
    state.message = '播放完毕'
    state.error = ''
    notify()
    return
  }
  state.index = 0
  state.current = state.queue[0]
  persistQueue()
  notify()
  startCurrent()
}

export function prev() {
  if (!initialized) init()
  if (!state.queue.length) return
  if (
    (state.status === 'playing' || state.status === 'paused') &&
    state.position > 3
  ) {
    if (seek(0)) return
  }
  if (state.index > 0) {
    state.index--
    state.current = state.queue[state.index]
    persistQueue()
    notify()
    startCurrent()
    return
  }
  if (state.status === 'playing' || state.status === 'paused') {
    seek(0)
  }
}

export function seek(seconds) {
  if (!state.current) return false
  let target = Number(seconds)
  if (!isFinite(target)) return false
  if (target < 0) target = 0
  const dur = state.duration || (state.current && state.current.duration) || 0
  if (dur > 0 && target > dur) target = dur
  if (target > 0 && target > state.buffered + 1) return false
  if (!audio) return false
  try {
    audio.currentTime = target
  } catch (e) {
    return false
  }
  state.position = target
  notify()
  return true
}

export function seekBy(delta) {
  return seek((Number(state.position) || 0) + (Number(delta) || 0))
}

async function handleVolume(action) {
  if (!initialized) init()
  let handled = false
  try {
    const res = audioChannel[action]()
    handled = res && typeof res.then === 'function' ? await res : !!res
  } catch (e) {
    handled = false
  }
  if (handled) return 'system'
  if (!audio) return 'none'
  if (action === 'volumeShow') {
    try {
      audio.volume = Math.max(0, Math.min(1, audio.volume))
    } catch (e) {}
    notify()
    return 'element'
  }
  const step = 0.1
  let v = typeof audio.volume === 'number' ? audio.volume : 1
  v = action === 'volumeUp' ? Math.min(1, v + step) : Math.max(0, v - step)
  try {
    audio.volume = v
  } catch (e) {}
  notify()
  return 'element'
}

export function volumeUp() {
  return handleVolume('volumeUp')
}

export function volumeDown() {
  return handleVolume('volumeDown')
}

export function volumeShow() {
  return handleVolume('volumeShow')
}

export async function toggleFavoriteCurrent() {
  const t = state.current
  if (!t) return { added: false, changed: false }
  const res = await library.toggleFavorite(t)
  notify()
  return res
}

/* ------------------------------------------------------------ 加载与播放 */

function startCurrent(opts) {
  if (!initialized) init()
  const track = state.current
  if (!track) return
  if (!audio) {
    state.status = 'error'
    state.error = '当前环境不支持音频播放'
    state.message = state.error
    notify()
    return
  }
  generation++
  const myGen = generation
  cancelActive()
  teardownMedia()
  const token = makeCancelToken()
  cancelToken = token
  state.status = 'loading'
  state.position = 0
  state.duration = track.duration || 0
  state.buffered = 0
  state.loadingProgress = 0
  state.error = ''
  state.message = '解析音源…'
  notify()

  library.recordPlay(track).catch(function () {})

  loadAndPlay(track, myGen, token, opts || {}).catch(function (e) {
    if (myGen !== generation) return
    if (e && e.isAborted) return
    state.status = 'error'
    state.error = describeError(e)
    state.message = state.error
    notify()
  })
}

function describeError(e) {
  if (!e) return '播放失败'
  if (e.message) return '播放失败：' + e.message
  return '播放失败'
}

async function loadAndPlay(track, gen, initialToken, opts) {
  const qualityId = opts.qualityId || settings.getQuality()
  let token = initialToken
  if (gen !== generation || token.aborted) return

  state.message = '解析音源…'
  notify()

  let stream
  try {
    stream = await resolveStream(track, {
      qualityId,
      force: !!opts.force,
    })
  } catch (e) {
    if (gen !== generation || token.aborted || (e && e.isAborted)) return
    if (!opts.force) {
      return loadAndPlay(track, gen, token, { force: true, qualityId })
    }
    throw e
  }
  if (gen !== generation || token.aborted) return

  if (track.duration && !state.duration) state.duration = track.duration
  state.message = '连接音源…'
  notify()

  const candidates = (stream.candidates && stream.candidates.length
    ? stream.candidates
    : [stream.url]
  ).slice(0, MAX_CANDIDATES)
  const blobMime = audioMimeForStream(stream)

  let lastError = null
  for (let i = 0; i < candidates.length; i++) {
    if (gen !== generation || token.aborted) return
    const url = candidates[i]
    try {
      const mime = stream.streamType === 'dash' ? mseMimeFor(stream) : ''
      if (mime) {
        try {
          await playWithMse(url, mime, gen, token)
          return
        } catch (e) {
          if (gen !== generation || token.aborted || (e && e.isAborted)) return
          console.warn('[Player] MSE 失败，回退整段下载:', e && e.message)
          teardownMedia()
          cancelActive()
          token = makeCancelToken()
          cancelToken = token
          if (gen !== generation || token.aborted) return
        }
      }
      await playWithBlob(url, gen, token, blobMime)
      return
    } catch (e) {
      if (gen !== generation || token.aborted || (e && e.isAborted)) return
      lastError = e
      console.warn('[Player] 候选音源失败，尝试下一条:', e && e.message)
      teardownMedia()
    }
  }

  if (!opts.force) {
    return loadAndPlay(track, gen, token, { force: true, qualityId })
  }
  throw lastError || new Error('没有可用音源')
}

function safePlay() {
  if (!audio) return Promise.resolve(false)
  ignoreMediaEvents = false
  let p
  try {
    p = audio.play()
  } catch (e) {
    return Promise.reject(e)
  }
  if (!p || typeof p.then !== 'function') {
    if (state.status === 'loading' || state.status === 'paused') {
      state.status = 'playing'
      state.message = ''
      notify()
    }
    return Promise.resolve(true)
  }
  return p.then(
    function () {
      if (state.status === 'loading' || state.status === 'paused') {
        state.status = 'playing'
        state.message = ''
        notify()
      }
      return true
    },
    function (e) {
      if (e && e.name === 'AbortError') return false
      if (e && e.name === 'NotAllowedError') {
        state.status = 'paused'
        state.message = '按确定键开始播放'
        notify()
        return false
      }
      throw e
    }
  )
}

function resumeAudio() {
  safePlay().catch(function (e) {
    if (e && e.name === 'AbortError') return
    state.status = 'error'
    state.error = '播放失败：' + ((e && e.message) || e)
    state.message = state.error
    notify()
  })
}

/* ------------------------------------------------------- MediaSource 播放 */

function getMediaSourceCtor() {
  if (typeof window === 'undefined') return null
  return window.MediaSource || window.WebKitMediaSource || null
}

function mseMimeFor(stream) {
  const Ctor = getMediaSourceCtor()
  if (!Ctor || typeof Ctor.isTypeSupported !== 'function') return ''
  if (!stream || stream.streamType !== 'dash') return ''
  const mime = audioMimeForStream(stream)
  if (mime === 'audio/flac') return ''
  const codecs = stream.codecs || 'mp4a.40.2'
  if (codecs.indexOf('flac') >= 0) return ''
  const full = mime + '; codecs="' + codecs + '"'
  try {
    return Ctor.isTypeSupported(full) ? full : ''
  } catch (e) {
    return ''
  }
}

function openSourceBuffer(ms, mime, gen, token) {
  return new Promise(function (resolve, reject) {
    let settled = false
    let offCancel = null
    function cleanup() {
      try {
        ms.removeEventListener('sourceopen', onOpen)
      } catch (e) {}
      if (offCancel) {
        offCancel()
        offCancel = null
      }
    }
    function fail(err) {
      if (settled) return
      settled = true
      cleanup()
      reject(err)
    }
    function onOpen() {
      if (settled) return
      if (gen !== generation || token.aborted) {
        fail(cancelledError())
        return
      }
      let sb
      try {
        sb = ms.addSourceBuffer(mime)
      } catch (e) {
        fail(e)
        return
      }
      settled = true
      cleanup()
      resolve(sb)
    }
    ms.addEventListener('sourceopen', onOpen)
    offCancel = token.onCancel(function () {
      fail(cancelledError())
    })
    if (ms.readyState === 'open') onOpen()
  })
}

function waitForBufferUpdate(sb, token, timeoutMs) {
  return new Promise(function (resolve, reject) {
    let settled = false
    let timer = null
    let offCancel = null
    function cleanup() {
      try {
        sb.removeEventListener('updateend', onOk)
        sb.removeEventListener('error', onErr)
      } catch (e) {}
      if (timer) {
        clearTimeout(timer)
        timer = null
      }
      if (offCancel) {
        offCancel()
        offCancel = null
      }
    }
    function finish(err) {
      if (settled) return
      settled = true
      cleanup()
      if (err) reject(err)
      else resolve()
    }
    function onOk() {
      finish(null)
    }
    function onErr() {
      finish(new Error('SourceBuffer 更新失败'))
    }
    sb.addEventListener('updateend', onOk)
    sb.addEventListener('error', onErr)
    if (timeoutMs) {
      timer = setTimeout(function () {
        finish(new Error('等待音频缓冲超时'))
      }, timeoutMs)
    }
    offCancel = token.onCancel(function () {
      finish(cancelledError())
    })
  })
}

async function appendToSourceBuffer(sb, buffer, gen, token) {
  const view = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer)
  for (let attempt = 0; attempt < 2; attempt++) {
    if (gen !== generation || token.aborted) throw cancelledError()
    try {
      if (sb.updating) await waitForBufferUpdate(sb, token, 15000)
      if (gen !== generation || token.aborted) throw cancelledError()
      sb.appendBuffer(view)
      await waitForBufferUpdate(sb, token, 20000)
      return
    } catch (e) {
      if (
        e &&
        (e.isAborted ||
          token.aborted ||
          gen !== generation ||
          sourceBuffer !== sb)
      ) {
        throw cancelledError()
      }
      const name = e && e.name
      const msg = (e && e.message) || ''
      const quota =
        name === 'QuotaExceededError' ||
        msg.toLowerCase().indexOf('quota') >= 0
      if (attempt === 0 && quota) {
        try {
          if (sb.buffered && sb.buffered.length) {
            const start = sb.buffered.start(0)
            const safeEnd =
              (audio ? audio.currentTime : 0) - 5
            const end = Math.min(
              safeEnd,
              sb.buffered.end(sb.buffered.length - 1) - 1
            )
            if (end > start + 1) {
              if (sb.updating) await waitForBufferUpdate(sb, token, 5000)
              sb.remove(start, end)
              await waitForBufferUpdate(sb, token, 10000)
            }
          }
        } catch (re) {}
        continue
      }
      throw e
    }
  }
}

async function fetchMseChunk(url, offset, token, gen) {
  const end = offset + MSE_CHUNK_BYTES - 1
  const headers = await buildMediaHeaders({
    Range: 'bytes=' + offset + '-' + end,
  })
  if (gen !== generation || token.aborted) throw cancelledError()

  let res = null
  let lastErr = null
  for (let attempt = 0; attempt < 2; attempt++) {
    if (gen !== generation || token.aborted) throw cancelledError()
    try {
      res = await rawFetch({
        url,
        method: 'GET',
        headers,
        responseType: 'arraybuffer',
        timeout: 0,
        retry: false,
        signal: token,
        withCookie: false,
      })
      lastErr = null
      break
    } catch (e) {
      if (
        (e && e.isAborted) ||
        token.aborted ||
        gen !== generation ||
        (e && e.name === 'AbortError')
      ) {
        throw cancelledError()
      }
      lastErr = e
      if (e && e.statusCode === 403) break // 地址过期换候选，不重试
    }
  }
  if (lastErr) throw lastErr
  if (!res || !res.arrayBuffer || !res.arrayBuffer.byteLength) {
    throw new Error('音频分片为空')
  }

  const bytes = res.arrayBuffer
  if (res.status === 200) {
    return {
      buffer: bytes,
      nextOffset: offset + bytes.byteLength,
      total: bytes.byteLength,
      isLast: true,
    }
  }
  if (res.status === 206) {
    const cr =
      res.headers['content-range'] || res.headers['Content-Range'] || ''
    const m = cr.match(/bytes\s+(\d+)-(\d+)\/(\d+|\*)/i)
    if (!m) throw new Error('Range 响应缺少 Content-Range')
    const start = Number(m[1])
    const endGot = Number(m[2])
    const total = m[3] === '*' ? 0 : Number(m[3])
    if (start !== offset) throw new Error('Range 响应起点不符')
    const nextOffset = offset + bytes.byteLength
    const isLast = total > 0 ? endGot >= total - 1 : bytes.byteLength < MSE_CHUNK_BYTES
    return {
      buffer: bytes,
      nextOffset,
      total,
      isLast,
    }
  }
  throw new Error('音频分片 HTTP ' + res.status)
}

function sleepOrMediaEvent(el, events, ms, token) {
  return new Promise(function (resolve, reject) {
    let settled = false
    let timer = null
    let offCancel = null
    function cleanup() {
      if (el && el.removeEventListener && events) {
        for (let i = 0; i < events.length; i++) {
          try {
            el.removeEventListener(events[i], onEvent)
          } catch (e) {}
        }
      }
      if (timer) {
        clearTimeout(timer)
        timer = null
      }
      if (offCancel) {
        offCancel()
        offCancel = null
      }
    }
    function finish(err) {
      if (settled) return
      settled = true
      cleanup()
      if (err) reject(err)
      else resolve()
    }
    function onEvent() {
      finish(null)
    }
    if (el && el.addEventListener && events) {
      for (let i = 0; i < events.length; i++) {
        el.addEventListener(events[i], onEvent)
      }
    }
    timer = setTimeout(function () {
      finish(null)
    }, ms || 1000)
    offCancel = token.onCancel(function () {
      finish(cancelledError())
    })
  })
}

async function waitForMseRoom(sb, gen, token) {
  while (gen === generation && !token.aborted) {
    if (sourceBuffer !== sb) throw cancelledError()
    if (!audio || audio.paused) {
      await sleepOrMediaEvent(audio, ['play', 'timeupdate'], 1000, token)
      continue
    }
    let ahead = 0
    try {
      const b = audio.buffered
      if (b && b.length) {
        ahead = b.end(b.length - 1) - audio.currentTime
      }
    } catch (e) {
      ahead = 0
    }
    if (ahead <= MSE_AHEAD_SECONDS) return
    await sleepOrMediaEvent(audio, ['timeupdate'], 1000, token)
  }
  throw cancelledError()
}

async function playWithMse(url, mime, gen, token) {
  const Ctor = getMediaSourceCtor()
  if (!Ctor) throw new Error('MediaSource 不可用')
  const ms = new Ctor()
  ignoreMediaEvents = true
  mediaSource = ms
  objectUrl = URL.createObjectURL(ms)
  if (!audio) throw new Error('音频元素不可用')
  audio.src = objectUrl

  const sb = await openSourceBuffer(ms, mime, gen, token)
  if (gen !== generation || token.aborted) throw cancelledError()
  sourceBuffer = sb

  state.message = '缓冲音频…'
  state.loadingProgress = 0
  notify()

  const first = await fetchMseChunk(url, 0, token, gen)
  if (gen !== generation || token.aborted) throw cancelledError()
  await appendToSourceBuffer(sb, first.buffer, gen, token)
  if (gen !== generation || token.aborted) throw cancelledError()

  let offset = first.nextOffset
  let total = first.total
  let isLast = first.isLast
  state.loadingProgress = total ? Math.min(1, offset / total) : 0
  if (isLast && ms.readyState === 'open') {
    try {
      ms.endOfStream()
    } catch (e) {}
  }
  refreshBuffered()
  notify()

  const played = await safePlay()
  if (!played) {
    // 自动播放被拦：保留已缓冲分片，等用户按播放
  }

  const myToken = token
  continueMse(
    url,
    offset,
    total,
    isLast,
    sb,
    ms,
    gen,
    myToken
  ).catch(function (e) {
    if (
      gen !== generation ||
      myToken.aborted ||
      (e && e.isAborted) ||
      sourceBuffer !== sb
    ) {
      return
    }
    console.warn('[Player] MSE 后台缓冲中断:', e && e.message)
    if (state.status === 'playing' || state.status === 'paused') {
      state.status = 'error'
      state.error = '缓冲中断，按确定键重新播放'
      state.message = state.error
      notify()
    }
  })
}

async function continueMse(url, offset, total, isLast, sb, ms, gen, token) {
  let nextOffset = offset
  let contentTotal = total
  let last = isLast
  while (!last && gen === generation && !token.aborted && sourceBuffer === sb) {
    await waitForMseRoom(sb, gen, token)
    if (gen !== generation || token.aborted || sourceBuffer !== sb) {
      throw cancelledError()
    }
    const chunk = await fetchMseChunk(url, nextOffset, token, gen)
    if (gen !== generation || token.aborted || sourceBuffer !== sb) {
      throw cancelledError()
    }
    await appendToSourceBuffer(sb, chunk.buffer, gen, token)
    if (gen !== generation || token.aborted || sourceBuffer !== sb) {
      throw cancelledError()
    }
    nextOffset = chunk.nextOffset
    if (chunk.total) contentTotal = chunk.total
    last = chunk.isLast
    state.loadingProgress = contentTotal
      ? Math.min(1, nextOffset / contentTotal)
      : state.loadingProgress
    refreshBuffered()
    if (last) {
      try {
        if (ms.readyState === 'open') ms.endOfStream()
      } catch (e) {}
    }
    notify()
  }
}

/* --------------------------------------------------------- 整段下载回退 */

async function playWithBlob(url, gen, token, audioMime) {
  state.message = '缓冲音频…'
  state.loadingProgress = 0
  notify()

  const headers = await buildMediaHeaders()
  if (gen !== generation || token.aborted) throw cancelledError()

  const res = await rawFetch({
    url,
    method: 'GET',
    headers,
    responseType: 'blob',
    timeout: 0,
    retry: false,
    signal: token,
    withCookie: false,
    onProgress: function (loaded, total) {
      if (gen !== generation || token.aborted) return
      if (total > 0) {
        state.loadingProgress = Math.min(1, loaded / total)
        state.message = '缓冲音频 ' + Math.floor(state.loadingProgress * 100) + '%'
      } else {
        state.message = '已下载 ' + Math.floor(loaded / 1024) + ' KB'
      }
      notify()
    },
  })
  if (gen !== generation || token.aborted) throw cancelledError()
  if (!res.blob || !res.blob.size) throw new Error('音频响应为空')
  if (res.blob.size > MAX_BLOB_BYTES) throw new Error('音频文件超过 60MB 上限')

  ignoreMediaEvents = true
  mediaSource = null
  sourceBuffer = null
  // CDN 常把音频 m4s 标成 video/mp4，直接 createObjectURL 会被 Gecko 48 的
  // <audio> 拒绝（HTTP "Content-Type" of "video/mp4" is not supported）。
  const blob = retypeAudioBlob(res.blob, audioMime || 'audio/mp4')
  objectUrl = URL.createObjectURL(blob)
  audio.src = objectUrl
  state.loadingProgress = 1
  state.message = '准备播放…'
  notify()

  const played = await safePlay()
  if (!played) {
    state.status = 'paused'
    state.message = '按确定键开始播放'
    notify()
  }
}

export default {
  init,
  subscribe,
  getSnapshot,
  getCurrentTrack,
  getQueue,
  playTracks,
  playAll,
  playTrack,
  jumpTo,
  play,
  pause,
  toggle,
  next,
  prev,
  seek,
  seekBy,
  volumeUp,
  volumeDown,
  volumeShow,
  toggleFavoriteCurrent,
  makeCancelToken,
}
