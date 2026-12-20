/**
 * Lazy client for the KaiOS 3.x API daemon ("daemon-apis").
 *
 * Gecko 84 removed most of the 2.5 WebAPIs (mozSettings, mozContacts,
 * mozAlarms, mozPower, feature detection, ...). Signed KaiOS 3.x apps with the
 * matching `b2g_features.permissions` entries talk to a local daemon instead:
 *
 *   1. Inject classic scripts from the local daemon:
 *        http://127.0.0.1/api/v1/shared/core.js
 *        http://127.0.0.1/api/v1/shared/session.js
 *        http://127.0.0.1/api/v1/<service>/service.js
 *      On the desktop simulator the daemon listens on port 8081 instead, so we
 *      try port 80 first and fall back to 8081.
 *   2. Open a websocket session:
 *        session.open('websocket', host, token, sessionstate, true)
 *      `host` is 'localhost' (port 80) or 'localhost:8081' (simulator). The
 *      token comes from navigator.b2g.externalapi.getToken() when available;
 *      the simulator/desktop token is 'secrettoken'.
 *   3. On `onsessionconnected`, ask the service factory for an instance:
 *        lib_settings.SettingsManager.get(session).then(service => ...)
 *
 * Loading is lazy because the scripts only exist on real KaiOS 3.x hardware
 * or the simulator. If document/window is absent (Node verify script), script
 * injection is blocked by CSP, or the daemon is offline, getService resolves
 * null and failures are cached for a short cooldown so callers never stall.
 * Host apps/tests can also predefine the globals (lib_session + lib_<service>)
 * to skip script injection entirely.
 */

const BASES = ['http://127.0.0.1/api/v1', 'http://127.0.0.1:8081/api/v1']
const DEFAULT_TIMEOUT = 1500
const FAILURE_COOLDOWN_MS = 30000
const FALLBACK_TOKEN = 'secrettoken'

const SERVICES = {
  settings: {
    script: 'settings/service.js',
    globalName: 'lib_settings',
    factoryName: 'SettingsManager',
  },
  audioVolume: {
    script: 'audiovolumemanager/service.js',
    globalName: 'lib_audiovolume',
    factoryName: 'AudioVolumeManager',
  },
  contacts: {
    script: 'contacts/service.js',
    globalName: 'lib_contacts',
    factoryName: 'ContactsManager',
  },
  power: {
    script: 'powermanager/service.js',
    globalName: 'lib_powermanager',
    factoryName: 'PowermanagerService',
  },
  deviceCapability: {
    script: 'devicecapability/service.js',
    globalName: 'lib_devicecapability',
    factoryName: 'DeviceCapabilityManager',
  },
}

const VOLUME_METHODS = {
  up: 'requestVolumeUp',
  requestup: 'requestVolumeUp',
  volumeup: 'requestVolumeUp',
  requestvolumeup: 'requestVolumeUp',
  down: 'requestVolumeDown',
  requestdown: 'requestVolumeDown',
  volumedown: 'requestVolumeDown',
  requestvolumedown: 'requestVolumeDown',
  show: 'requestVolumeShow',
  requestshow: 'requestVolumeShow',
  volumeshow: 'requestVolumeShow',
  requestvolumeshow: 'requestVolumeShow',
}

let resolvedBase = null
let failureUntil = 0
let scriptLock = Promise.resolve()

const loadedScripts = new Set()
const servicePromises = new Map()
const activeSessions = new Set()

/* ------------------------------- environment ------------------------------- */

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getNavigator() {
  const win = getWindow()
  if (win && win.navigator) return win.navigator
  if (typeof navigator !== 'undefined' && navigator) return navigator
  return null
}

function getDocument() {
  const win = getWindow()
  if (win && win.document) return win.document
  if (typeof document !== 'undefined' && document) return document
  return null
}

// Daemon scripts may attach to window/globalThis (var / window.foo) or, in
// some builds, declare a top-level lexical binding. Check all three.
function getBareGlobal(name) {
  try {
    switch (name) {
      case 'lib_session':
        return typeof lib_session !== 'undefined' ? lib_session : undefined
      case 'lib_settings':
        return typeof lib_settings !== 'undefined' ? lib_settings : undefined
      case 'lib_audiovolume':
        return typeof lib_audiovolume !== 'undefined' ? lib_audiovolume : undefined
      case 'lib_contacts':
        return typeof lib_contacts !== 'undefined' ? lib_contacts : undefined
      case 'lib_powermanager':
        return typeof lib_powermanager !== 'undefined' ? lib_powermanager : undefined
      case 'lib_devicecapability':
        return typeof lib_devicecapability !== 'undefined' ? lib_devicecapability : undefined
      default:
        return undefined
    }
  } catch (e) {
    return undefined
  }
}

function getGlobal(name) {
  if (typeof globalThis !== 'undefined' && globalThis) {
    try {
      if (globalThis[name] !== undefined) return globalThis[name]
    } catch (e) {}
  }
  const win = getWindow()
  if (win) {
    try {
      if (win[name] !== undefined) return win[name]
    } catch (e) {}
  }
  return getBareGlobal(name)
}

function isThenable(value) {
  return (
    !!value &&
    (typeof value === 'object' || typeof value === 'function') &&
    typeof value.then === 'function'
  )
}

function isDomRequestLike(value) {
  if (!value || typeof value !== 'object') return false
  try {
    if ('onsuccess' in value || 'onerror' in value) return true
    if ('result' in value && typeof value.addEventListener === 'function') return true
  } catch (e) {}
  return false
}

function normalizeTimeout(value) {
  const n = Number(value)
  if (!isFinite(n) || n <= 0) return DEFAULT_TIMEOUT
  return n
}

/* ------------------------------ script loading ------------------------------ */

function hasSessionLib() {
  const lib = getGlobal('lib_session')
  return !!(lib && typeof lib.Session === 'function')
}

function getFactory(def) {
  const lib = getGlobal(def.globalName)
  const factory = lib && lib[def.factoryName]
  return factory && typeof factory.get === 'function' ? factory : null
}

function removeScript(script) {
  try {
    const parent = script.parentNode
    if (parent && typeof parent.removeChild === 'function') parent.removeChild(script)
  } catch (e) {}
}

/** Dynamically inject one classic script with onload/onerror + timeout. */
function loadScript(url, timeoutMs) {
  return new Promise((resolve) => {
    const doc = getDocument()
    if (!doc || typeof doc.createElement !== 'function') {
      resolve(false)
      return
    }
    let script
    try {
      script = doc.createElement('script')
    } catch (e) {
      resolve(false)
      return
    }
    if (!script) {
      resolve(false)
      return
    }
    let settled = false
    let timer = null
    const finish = (ok) => {
      if (settled) return
      settled = true
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      try {
        script.onload = null
        script.onerror = null
      } catch (e) {}
      if (!ok) removeScript(script)
      resolve(ok)
    }
    script.onload = () => finish(true)
    script.onerror = () => finish(false)
    try {
      script.async = true
      script.src = url
    } catch (e) {
      finish(false)
      return
    }
    if (settled) return
    timer = setTimeout(() => finish(false), timeoutMs)
    try {
      const parent = doc.head || doc.documentElement || doc.body || (typeof doc.appendChild === 'function' ? doc : null)
      if (parent && typeof parent.appendChild === 'function') parent.appendChild(script)
    } catch (e) {
      finish(false)
    }
  })
}

function locked(task) {
  const run = scriptLock.then(task, task)
  scriptLock = run.then(
    () => undefined,
    () => undefined
  )
  return run
}

async function ensureBase(base, def, timeoutMs) {
  if (!hasSessionLib()) {
    const coreUrl = base + '/shared/core.js'
    if (!loadedScripts.has(coreUrl)) {
      const ok = await loadScript(coreUrl, timeoutMs)
      if (!ok) return false
      loadedScripts.add(coreUrl)
    }
    const sessionUrl = base + '/shared/session.js'
    if (!loadedScripts.has(sessionUrl)) {
      const ok = await loadScript(sessionUrl, timeoutMs)
      if (!ok) return false
      loadedScripts.add(sessionUrl)
    }
    if (!hasSessionLib()) return false
  }
  if (!getFactory(def)) {
    const serviceUrl = base + '/' + def.script
    if (!loadedScripts.has(serviceUrl)) {
      const ok = await loadScript(serviceUrl, timeoutMs)
      if (!ok) return false
      loadedScripts.add(serviceUrl)
    }
    if (!getFactory(def)) return false
  }
  return true
}

async function ensureScripts(def, timeoutMs) {
  if (Date.now() < failureUntil) return null
  const bases = resolvedBase ? [resolvedBase] : BASES
  for (let i = 0; i < bases.length; i++) {
    const ok = await ensureBase(bases[i], def, timeoutMs)
    if (ok) {
      resolvedBase = bases[i]
      return bases[i]
    }
  }
  // CSP / offline / daemon stopped: remember the failure so subsequent calls
  // return null immediately instead of injecting scripts again.
  failureUntil = Date.now() + FAILURE_COOLDOWN_MS
  return null
}

/* --------------------------------- session --------------------------------- */

function tokenWithTimeout(raw, timeoutMs) {
  return new Promise((resolve) => {
    if (!isDomRequestLike(raw)) {
      let done = false
      let timer = null
      const finish = (value) => {
        if (done) return
        done = true
        if (timer !== null) {
          clearTimeout(timer)
          timer = null
        }
        resolve(value ? String(value) : FALLBACK_TOKEN)
      }
      timer = setTimeout(() => finish(null), timeoutMs > 0 ? timeoutMs : DEFAULT_TIMEOUT)
      try {
        raw.then(
          (value) => finish(value),
          () => finish(null)
        )
      } catch (e) {
        finish(null)
      }
      return
    }
    let settled = false
    let timer = null
    const finish = (value) => {
      if (settled) return
      settled = true
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      resolve(value ? String(value) : FALLBACK_TOKEN)
    }
    timer = setTimeout(() => finish(null), timeoutMs > 0 ? timeoutMs : DEFAULT_TIMEOUT)
    try {
      raw.onsuccess = () => {
        const value = raw.result
        finish(value)
      }
      raw.onerror = () => finish(null)
    } catch (e) {
      finish(null)
    }
  })
}

function getToken(timeoutMs) {
  let nav = null
  try {
    nav = getNavigator()
  } catch (e) {}
  let ext = null
  try {
    ext = nav && nav.b2g && nav.b2g.externalapi
  } catch (e) {}
  if (!ext || typeof ext.getToken !== 'function') return Promise.resolve(FALLBACK_TOKEN)
  let raw
  try {
    raw = ext.getToken()
  } catch (e) {
    return Promise.resolve(FALLBACK_TOKEN)
  }
  if (raw === undefined || raw === null) return Promise.resolve(FALLBACK_TOKEN)
  if (isThenable(raw)) return tokenWithTimeout(raw, timeoutMs)
  if (isDomRequestLike(raw)) return tokenWithTimeout(raw, timeoutMs)
  if (typeof raw === 'object') return Promise.resolve(FALLBACK_TOKEN)
  return Promise.resolve(String(raw) || FALLBACK_TOKEN)
}

function connectService(key, def, base, timeoutMs, onDisconnect) {
  const sessionLib = getGlobal('lib_session')
  const Session = sessionLib && sessionLib.Session
  const factory = getFactory(def)
  if (typeof Session !== 'function' || !factory) return Promise.resolve(null)
  const host = base && base.indexOf(':8081') >= 0 ? 'localhost:8081' : 'localhost'
  return getToken(timeoutMs).then((token) => {
    return new Promise((resolve) => {
      let settled = false
      let timer = null
      let session = null
      let service = null

      const finish = (svc) => {
        if (settled) return
        settled = true
        if (timer !== null) {
          clearTimeout(timer)
          timer = null
        }
        if (!svc) {
          try {
            if (session) {
              activeSessions.delete(session)
              if (typeof session.close === 'function') session.close()
            }
          } catch (e) {}
        }
        resolve(svc || null)
      }

      const state = {
        onsessionconnected() {
          if (settled) return
          try {
            const pending = factory.get(session)
            Promise.resolve(pending).then(
              (svc) => {
                if (settled) return
                if (svc) {
                  service = svc
                  finish(svc)
                } else {
                  finish(null)
                }
              },
              () => finish(null)
            )
          } catch (e) {
            finish(null)
          }
        },
        onsessiondisconnected() {
          if (!settled) {
            finish(null)
            return
          }
          // The daemon crashed after the service was handed out: drop the
          // cached entry so the next call reconnects.
          if (service) {
            service = null
            if (typeof onDisconnect === 'function') {
              try {
                onDisconnect()
              } catch (e) {}
            }
          }
        },
      }

      timer = setTimeout(() => finish(null), timeoutMs)
      try {
        session = new Session()
        activeSessions.add(session)
        const opened = session.open('websocket', host, token, state, true)
        if (isThenable(opened)) {
          opened.then(null, () => finish(null))
        }
      } catch (e) {
        finish(null)
      }
    })
  })
}

async function resolveService(key, def, timeoutMs, onDisconnect) {
  let base = resolvedBase
  if (!hasSessionLib() || !getFactory(def)) {
    if (!getDocument()) return null
    // PWA / 普通 HTTPS 页面既没有 API daemon 也没有 localhost 脚本权限，
    // 跳过脚本注入，避免混合内容拦截与无意义的等待。
    try {
      if (typeof location !== 'undefined' && location && location.protocol === 'https:') {
        return null
      }
    } catch (e) {}
    if (Date.now() < failureUntil) return null
    base = await locked(() => ensureScripts(def, timeoutMs))
    if (!base) return null
  }
  if (!base) base = BASES[0]
  return connectService(key, def, base, timeoutMs, onDisconnect)
}

/**
 * Resolve a daemon service instance for `key`:
 * 'settings' | 'audioVolume' | 'contacts' | 'power' | 'deviceCapability'.
 * Caches the connection promise per key; resolves null (never rejects) when
 * the daemon, permission or DOM is unavailable.
 */
export function getService(key, options) {
  const def = SERVICES[key]
  if (!def) return Promise.resolve(null)
  const opts = options && typeof options === 'object' ? options : {}
  const timeoutMs = normalizeTimeout(opts.timeout)
  const cached = servicePromises.get(key)
  if (cached) return cached

  // Cache the in-flight/connected promise per key; failed connections are
  // evicted so a later call can retry once the daemon (or test globals) appear.
  // Script-injection failures are separately throttled by failureUntil.
  const holder = { promise: null }
  const invalidate = () => {
    if (servicePromises.get(key) === holder.promise) servicePromises.delete(key)
  }
  const promise = resolveService(key, def, timeoutMs, invalidate)
    .then((svc) => svc || null, () => null)
    .then((svc) => {
      if (!svc && servicePromises.get(key) === holder.promise) servicePromises.delete(key)
      return svc
    })
  holder.promise = promise
  servicePromises.set(key, promise)
  return promise
}

/**
 * Drive the system volume HUD through AudioVolumeManager.
 * action: 'up' | 'down' | 'show' (method names like 'requestVolumeUp' also work).
 * Resolves false when the daemon/service/method is unavailable.
 */
export async function requestVolume(action, options) {
  const raw = String(action === undefined || action === null ? '' : action)
  const method = VOLUME_METHODS[raw] || VOLUME_METHODS[raw.toLowerCase()]
  if (!method) return false
  let service = null
  try {
    service = await getService('audioVolume', options)
  } catch (e) {
    return false
  }
  if (!service || typeof service[method] !== 'function') return false
  try {
    const result = service[method]()
    if (isThenable(result)) await result
    return true
  } catch (e) {
    return false
  }
}

/** Clear all caches, cooldown and active sessions (for tests / teardown). */
export function resetForTest() {
  resolvedBase = null
  failureUntil = 0
  loadedScripts.clear()
  servicePromises.clear()
  scriptLock = Promise.resolve()
  activeSessions.forEach((session) => {
    try {
      if (session && typeof session.close === 'function') session.close()
    } catch (e) {}
  })
  activeSessions.clear()
}

export const daemon = { getService, requestVolume, resetForTest }

export default daemon
