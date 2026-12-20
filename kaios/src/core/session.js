/**
 * 登录态会话（内存态 + appStorage 持久化）
 *
 * 唯一事实来源是本模块保存的 cookies 对象（TV 扫码登录响应体 cookie_info 提取），
 * Cookie 头由 buildCookieHeader 统一拼装；请求层经 getCookieHeader() 取用。
 */

import { CONFIG } from './config.js'
import { readJson, writeJson, removeKey } from './storage.js'
import { createEmitter } from './emitter.js'

const COOKIE_ORDER = ['SESSDATA', 'bili_jct', 'DedeUserID', 'DedeUserID__ckMd5']

const state = {
  cookies: null,
  cookieHeader: '',
  mode: '',
  timestamp: 0,
  mid: 0,
  uname: '',
  face: '',
  loaded: false,
}

const emitter = createEmitter()
let restorePromise = null

export function buildCookieHeader(cookies) {
  if (!cookies || typeof cookies !== 'object') return ''
  const keys = []
  for (let i = 0; i < COOKIE_ORDER.length; i++) {
    const k = COOKIE_ORDER[i]
    if (cookies[k]) keys.push(k)
  }
  const names = Object.keys(cookies)
  for (let i = 0; i < names.length; i++) {
    const k = names[i]
    if (keys.indexOf(k) < 0 && cookies[k]) keys.push(k)
  }
  return keys
    .map(function (k) {
      return k + '=' + cookies[k]
    })
    .join('; ')
}

export function parseCookieHeader(raw) {
  const out = {}
  if (!raw || typeof raw !== 'string') return out
  const parts = raw.split(';')
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]
    const eq = part.indexOf('=')
    if (eq <= 0) continue
    const k = part.slice(0, eq).trim()
    const v = part.slice(eq + 1).trim()
    if (k) out[k] = v
  }
  return out
}

/** 从 TV 扫码响应体的 cookie_info.cookies[] 提取键值对 */
export function parseTvCookieInfo(cookieInfo) {
  const out = {}
  if (!cookieInfo || !Array.isArray(cookieInfo.cookies)) return out
  for (let i = 0; i < cookieInfo.cookies.length; i++) {
    const c = cookieInfo.cookies[i]
    if (c && c.name && c.value !== undefined && c.value !== null) {
      out[c.name] = String(c.value)
    }
  }
  return out
}

function cleanCookies(cookies) {
  const out = {}
  if (!cookies || typeof cookies !== 'object') return out
  const names = Object.keys(cookies)
  for (let i = 0; i < names.length; i++) {
    const k = names[i]
    const v = cookies[k]
    if (k && v !== undefined && v !== null && v !== '') out[k] = String(v)
  }
  return out
}

export function snapshot() {
  return {
    loggedIn: !!state.cookieHeader,
    mode: state.mode,
    mid: state.mid,
    uname: state.uname,
    face: state.face,
    timestamp: state.timestamp,
  }
}

export function subscribe(fn) {
  return emitter.subscribe(fn)
}

function emit() {
  emitter.emit(snapshot())
}

function persist() {
  writeJson(CONFIG.STORAGE_KEYS.AUTH, {
    cookieHeader: state.cookieHeader,
    cookies: state.cookies,
    mode: state.mode,
    timestamp: state.timestamp,
    mid: state.mid,
    uname: state.uname,
    face: state.face,
  })
}

export function restore() {
  if (restorePromise) return restorePromise
  restorePromise = (async function () {
    try {
      const saved = readJson(CONFIG.STORAGE_KEYS.AUTH, null)
      if (saved && saved.cookieHeader && saved.cookies) {
        state.cookies = cleanCookies(saved.cookies)
        state.cookieHeader = buildCookieHeader(state.cookies)
        state.mode = saved.mode || ''
        state.timestamp = Number(saved.timestamp) || 0
        state.mid = Number(saved.mid) || 0
        state.uname = saved.uname || ''
        state.face = saved.face || ''
      }
    } catch (e) {
      console.error('[Session] restore failed:', e)
    }
    state.loaded = true
    emit()
    return snapshot()
  })()
  return restorePromise
}

export function ready() {
  if (state.loaded) return Promise.resolve(snapshot())
  return restore().then(function () {
    return snapshot()
  })
}

export async function setAuth(auth) {
  await ready()
  const a = auth || {}
  const cookies = cleanCookies(a.cookies || {})
  state.cookies = cookies
  state.cookieHeader = buildCookieHeader(cookies)
  state.mode = a.mode || 'qr'
  state.timestamp = a.timestamp || Date.now()
  state.mid = Number(a.mid) || 0
  state.uname = a.uname || ''
  state.face = a.face || ''
  persist()
  emit()
  return snapshot()
}

export async function updateProfile(profile) {
  await ready()
  if (!profile) return snapshot()
  if (profile.mid) state.mid = Number(profile.mid) || state.mid
  if (profile.uname) state.uname = profile.uname
  if (profile.face) state.face = profile.face
  persist()
  emit()
  return snapshot()
}

export async function clearAuth() {
  await ready()
  state.cookies = null
  state.cookieHeader = ''
  state.mode = ''
  state.timestamp = 0
  state.mid = 0
  state.uname = ''
  state.face = ''
  removeKey(CONFIG.STORAGE_KEYS.AUTH)
  emit()
  return snapshot()
}

export function getCookieHeader() {
  return state.cookieHeader
}

export function getMid() {
  return state.mid
}

export function isLoggedIn() {
  return !!state.cookieHeader
}

export function getCsrf() {
  const header = state.cookieHeader
  if (!header) return ''
  const m = header.match(/(?:^|;\s*)bili_jct=([^;]+)/)
  return m ? m[1] : ''
}

export default {
  COOKIE_ORDER,
  buildCookieHeader,
  parseCookieHeader,
  parseTvCookieInfo,
  snapshot,
  subscribe,
  restore,
  ready,
  setAuth,
  updateProfile,
  clearAuth,
  getCookieHeader,
  getMid,
  isLoggedIn,
  getCsrf,
}
