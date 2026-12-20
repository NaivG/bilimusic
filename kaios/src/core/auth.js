/**
 * TV 端扫码登录状态机（唯一登录路径）
 *
 *   POST /x/passport-tv-login/qrcode/auth_code  → { url, auth_code }（APP 签名）
 *   POST /x/passport-tv-login/qrcode/poll       → 根级 code 为状态
 *
 * 成功时 data.cookie_info.cookies[] 直接给出登录票据，不依赖 Set-Cookie。
 * 除 0（成功）与 86038（失效）外一律按等待处理。
 */

import { CONFIG } from './config.js'
import { tvGenerateQrCode, tvPollQrCode, getUserInfo } from './bili_api.js'
import { rawFetch, biliHeaders } from './http.js'
import { createEmitter } from './emitter.js'
import * as session from './session.js'

export const STATUS = {
  IDLE: 'idle',
  LOADING: 'loading',
  WAITING: 'waiting',
  SUCCESS: 'success',
  EXPIRED: 'expired',
  ERROR: 'error',
}

const state = {
  status: STATUS.IDLE,
  message: '',
  qrUrl: '',
  authCode: '',
  deadline: 0,
  profile: null,
}

const emitter = createEmitter()
let polling = false
let timer = null
let pollDeadline = 0
let startGeneration = 0

function describe(e) {
  if (!e) return '未知错误'
  if (typeof e === 'string') return e
  if (e.message) return e.message
  if (e.code !== undefined) return 'code=' + e.code
  return String(e)
}

export function snapshot() {
  return {
    status: state.status,
    message: state.message,
    qrUrl: state.qrUrl,
    remaining: Math.max(0, Math.ceil((state.deadline - Date.now()) / 1000)),
    profile: state.profile,
    loggedIn: session.isLoggedIn(),
  }
}

export function subscribe(fn) {
  return emitter.subscribe(fn)
}

function notify() {
  emitter.emit(snapshot())
}

function setStatus(status, message) {
  state.status = status
  state.message = message || ''
  notify()
}

function scheduleNext(delay) {
  if (!polling) return
  timer = setTimeout(function () {
    timer = null
    pollOnce()
  }, delay)
}

export function stopLogin(reset) {
  startGeneration++
  polling = false
  if (timer) {
    clearTimeout(timer)
    timer = null
  }
  if (reset !== false && state.status !== STATUS.SUCCESS) {
    state.qrUrl = ''
    state.authCode = ''
    state.deadline = 0
    state.status = STATUS.IDLE
    state.message = ''
    notify()
  }
}

export async function startLogin() {
  stopLogin(true)
  const myGeneration = startGeneration
  state.qrUrl = ''
  state.authCode = ''
  state.deadline = 0
  setStatus(STATUS.LOADING, '正在申请二维码…')
  try {
    const res = await tvGenerateQrCode()
    if (myGeneration !== startGeneration) return null
    state.qrUrl = res.url
    state.authCode = res.authCode
    state.deadline = Date.now() + CONFIG.QR_TIMEOUT
    pollDeadline = state.deadline
    polling = true
    setStatus(STATUS.WAITING, '请用哔哩哔哩 App 扫码')
    scheduleNext(CONFIG.QR_POLL_INTERVAL)
    return res.url
  } catch (e) {
    if (myGeneration !== startGeneration) return null
    console.error('[Auth] 申请二维码失败:', e)
    setStatus(STATUS.ERROR, describe(e))
    throw e
  }
}

async function pollOnce() {
  if (!polling) return
  if (Date.now() > pollDeadline) {
    stopLogin(false)
    state.deadline = 0
    setStatus(STATUS.EXPIRED, '二维码已超时，请重新获取')
    return
  }

  let res
  try {
    res = await tvPollQrCode(state.authCode)
  } catch (e) {
    console.warn('[Auth] 轮询失败，稍后重试:', describe(e))
    scheduleNext(CONFIG.QR_POLL_INTERVAL)
    return
  }

  const code = res && res.code
  const apiMessage = (res && res.message) || ''

  if (code === 0) {
    stopLogin(false)
    try {
      await completeLogin(res)
    } catch (e) {
      console.error('[Auth] 登录收尾失败:', e)
      setStatus(STATUS.ERROR, describe(e))
    }
    return
  }

  if (code === 86038) {
    stopLogin(false)
    state.deadline = 0
    setStatus(STATUS.EXPIRED, '二维码已失效，请重新获取')
    return
  }

  // 86013 等待扫码 / 其余状态（含标称已扫码）：统一保持等待
  if (state.status !== STATUS.WAITING) {
    setStatus(STATUS.WAITING, apiMessage || '请用哔哩哔哩 App 扫码')
  }
  scheduleNext(CONFIG.QR_POLL_INTERVAL)
}

async function completeLogin(res) {
  const data = (res && res.data) || {}
  const cookies = session.parseTvCookieInfo(data.cookie_info)
  if (!cookies.SESSDATA) {
    const missing = ['SESSDATA', 'bili_jct', 'DedeUserID'].filter(function (k) {
      return !cookies[k]
    })
    setStatus(STATUS.ERROR, '登录成功但未取到 SESSDATA（缺 ' + missing.join(',') + '）')
    return
  }

  await session.setAuth({
    mode: 'qr',
    cookies,
    timestamp: Date.now(),
    mid: Number(data.mid) || 0,
  })

  try {
    const info = await getUserInfo()
    if (info.isLogin) {
      await session.updateProfile(info)
      state.profile = info
      state.qrUrl = ''
      state.authCode = ''
      setStatus(STATUS.SUCCESS, '已登录：' + info.uname)
    } else {
      state.qrUrl = ''
      state.authCode = ''
      setStatus(STATUS.SUCCESS, '已登录')
    }
  } catch (e) {
    console.warn('[Auth] 拉取用户资料失败:', describe(e))
    state.qrUrl = ''
    state.authCode = ''
    setStatus(STATUS.SUCCESS, '已登录')
  }
}

export async function logout() {
  stopLogin()
  const cookie = session.getCookieHeader()
  const csrf = session.getCsrf()
  if (cookie && csrf) {
    try {
      await rawFetch({
        url: CONFIG.BILI_PASSPORT + '/login/exit/v2',
        method: 'POST',
        headers: biliHeaders({
          'Content-Type': 'application/x-www-form-urlencoded',
        }),
        body: 'biliCSRF=' + encodeURIComponent(csrf),
        responseType: 'text',
        withCookie: true,
        retry: false,
        timeout: 5000,
      })
    } catch (e) {
      console.warn('[Auth] 服务端退出失败（忽略）:', describe(e))
    }
  }
  await session.clearAuth()
  state.profile = null
  state.qrUrl = ''
  state.authCode = ''
  state.deadline = 0
  setStatus(STATUS.IDLE, '已退出登录')
  return true
}

export default {
  STATUS,
  startLogin,
  stopLogin,
  logout,
  subscribe,
  snapshot,
}
