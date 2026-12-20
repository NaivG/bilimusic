/**
 * KaiOS 2.5 (Gecko 48) system capabilities.
 *
 * A packaged KaiOS 2.5 app talks to Gecko's old WebAPI surface directly:
 *   - navigator.mozSettings (DOMRequest via createLock().get()/set())
 *   - navigator.mozContacts (DOMRequest via find())
 *   - navigator.mozPower (sync boolean screenEnabled, powerOff/reboot)
 *   - navigator.requestWakeLock('screen') (privileged wake lock)
 *   - navigator.mozAlarms (DOMRequest add/getAll/remove)
 *   - navigator.getDeviceStorage(area) (DOMRequest freeSpace/usedSpace/available)
 *   - navigator.getFeature / navigator.hasFeature (capability probes)
 *
 * Permissions are declared in manifest.webapp; if a permission is missing the
 * object is absent or its DOMRequest fails. Every method here is therefore
 * guarded and resolves to a safe fallback (null / [] / false / no-op) instead
 * of throwing, so UI code can run unchanged in a desktop browser or Node.
 */

const PLATFORM_TARGET = 'k25'
const PLATFORM_NAME = 'KaiOS 2.5 (Gecko 48)'
const FEATURE_TIMEOUT = 1000

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getNavigator() {
  const win = getWindow()
  if (win && win.navigator) return win.navigator
  if (typeof navigator !== 'undefined' && navigator) return navigator
  return null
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

/**
 * Wrap a DOMRequest (or Promise, or direct value) into { ok, value }.
 * Never rejects. DOMRequests fire onsuccess/onerror, possibly with a timeout
 * for capability probes that would otherwise hang info() forever.
 */
function runDomRequest(req, timeoutMs) {
  return new Promise((resolve) => {
    if (!req || (typeof req !== 'object' && typeof req !== 'function')) {
      resolve({ ok: false, value: undefined })
      return
    }
    let settled = false
    let timer = null
    const finish = (ok, value) => {
      if (settled) return
      settled = true
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      resolve({ ok, value })
    }
    if (typeof req.then === 'function') {
      if (timeoutMs > 0) timer = setTimeout(() => finish(false, undefined), timeoutMs)
      try {
        req.then(
          (value) => finish(true, value),
          () => finish(false, undefined)
        )
      } catch (e) {
        finish(false, undefined)
      }
      return
    }
    if (timeoutMs > 0) timer = setTimeout(() => finish(false, undefined), timeoutMs)
    try {
      req.onsuccess = (ev) => {
        const target = ev && ev.target ? ev.target : req
        let value = target.result
        if (value === undefined) value = req.result
        finish(true, value)
      }
      req.onerror = () => finish(false, undefined)
    } catch (e) {
      finish(false, undefined)
    }
  })
}

/** Like runDomRequest, but treats non-DOMRequest values as immediate results. */
function awaitMaybe(raw, timeoutMs) {
  if (isThenable(raw)) {
    return new Promise((resolve) => {
      let settled = false
      let timer = null
      const finish = (ok, value) => {
        if (settled) return
        settled = true
        if (timer !== null) {
          clearTimeout(timer)
          timer = null
        }
        resolve({ ok, value })
      }
      if (timeoutMs > 0) timer = setTimeout(() => finish(false, undefined), timeoutMs)
      try {
        raw.then(
          (value) => finish(true, value),
          () => finish(false, undefined)
        )
      } catch (e) {
        finish(false, undefined)
      }
    })
  }
  if (isDomRequestLike(raw)) return runDomRequest(raw, timeoutMs)
  return Promise.resolve({ ok: true, value: raw })
}

/* --------------------------------- settings -------------------------------- */

function getSettingsLock() {
  const nav = getNavigator()
  if (!nav || !nav.mozSettings) return null
  const settingsManager = nav.mozSettings
  if (typeof settingsManager.createLock !== 'function') return null
  try {
    const lock = settingsManager.createLock()
    return lock && typeof lock.get === 'function' && typeof lock.set === 'function' ? lock : null
  } catch (e) {
    return null
  }
}

function settingsAvailable() {
  const nav = getNavigator()
  return !!(nav && nav.mozSettings && typeof nav.mozSettings.createLock === 'function')
}

async function readSetting(lock, key) {
  try {
    const req = lock.get(key)
    const res = await runDomRequest(req)
    if (!res.ok) return null
    const result = res.value
    if (result === null || result === undefined) return null
    if (typeof result === 'object') {
      if (!Object.prototype.hasOwnProperty.call(result, key)) return null
      const value = result[key]
      return value === null || value === undefined ? null : String(value)
    }
    return String(result)
  } catch (e) {
    return null
  }
}

async function settingsGet(key) {
  if (key === undefined || key === null) return null
  const name = String(key)
  const lock = getSettingsLock()
  if (!lock) return null
  return readSetting(lock, name)
}

async function settingsSet(key, value) {
  if (key === undefined || key === null) return
  const lock = getSettingsLock()
  if (!lock) return
  try {
    const payload = {}
    payload[String(key)] = value
    const req = lock.set(payload)
    await runDomRequest(req)
  } catch (e) {
    // settings failures are non-fatal for playback; resolve as a no-op
  }
}

async function settingsGetBatch(keys) {
  const out = {}
  if (!Array.isArray(keys)) return out
  const lock = getSettingsLock()
  for (let i = 0; i < keys.length; i++) {
    const name = String(keys[i])
    out[name] = lock ? await readSetting(lock, name) : null
  }
  return out
}

export const settings = {
  available: settingsAvailable,
  get: settingsGet,
  set: settingsSet,
  getBatch: settingsGetBatch,
}

/* --------------------------------- contacts -------------------------------- */

function getContactsManager() {
  const nav = getNavigator()
  if (!nav || !nav.mozContacts || typeof nav.mozContacts.find !== 'function') return null
  return nav.mozContacts
}

function firstTel(tel) {
  if (!tel) return ''
  if (typeof tel === 'string') return tel
  if (Array.isArray(tel)) {
    let fallback = ''
    for (let i = 0; i < tel.length; i++) {
      const item = tel[i]
      const raw = item && typeof item === 'object' ? item.value : item
      if (raw === null || raw === undefined || raw === '') continue
      const value = String(raw)
      if (item && typeof item === 'object' && item.pref) return value
      if (!fallback) fallback = value
    }
    return fallback
  }
  if (typeof tel === 'object' && tel.value !== null && tel.value !== undefined) {
    return String(tel.value)
  }
  return ''
}

function mapContact(record) {
  if (!record || typeof record !== 'object') return null
  const id = record.id === null || record.id === undefined ? '' : String(record.id)
  let name = typeof record.name === 'string' ? record.name.trim() : ''
  if (!name) {
    const parts = []
    if (record.givenName) parts.push(String(record.givenName))
    if (record.familyName) parts.push(String(record.familyName))
    name = parts.join(' ').trim()
  }
  const out = { id, name }
  const tel = firstTel(record.tel)
  if (tel) out.tel = tel
  return out
}

function contactsAvailable() {
  return !!getContactsManager()
}

async function contactsSearch(query, limit) {
  const manager = getContactsManager()
  if (!manager) return []
  if (typeof limit === 'number' && limit <= 0) return []
  const filterValue = query === null || query === undefined ? '' : String(query)
  try {
    const req = manager.find({
      filterBy: ['givenName', 'familyName'],
      filterValue,
      filterOp: 'contains',
    })
    const res = await runDomRequest(req)
    if (!res.ok || !Array.isArray(res.value)) return []
    const list = res.value
    const max = typeof limit === 'number' && limit > 0 ? Math.min(limit, list.length) : list.length
    const out = []
    for (let i = 0; i < max; i++) {
      const mapped = mapContact(list[i])
      if (mapped) out.push(mapped)
    }
    return out
  } catch (e) {
    return []
  }
}

export const contacts = {
  available: contactsAvailable,
  search: contactsSearch,
}

/* ---------------------------------- power ---------------------------------- */

function getPowerManager() {
  const nav = getNavigator()
  if (!nav || !nav.mozPower) return null
  return nav.mozPower
}

function powerAvailable() {
  return !!getPowerManager()
}

let wakeLock = null

/**
 * Keep the screen (and thus the CPU) awake while music plays.
 * Gecko 48's privileged navigator.requestWakeLock('screen') returns a lock
 * object; it must be unlocked when playback stops to let the screen sleep.
 */
async function powerKeepAwake(on) {
  const nav = getNavigator()
  const flag = !!on
  if (flag) {
    if (wakeLock) return true
    if (!nav || typeof nav.requestWakeLock !== 'function') return false
    try {
      const lock = nav.requestWakeLock('screen')
      if (!lock) return false
      wakeLock = lock
      return true
    } catch (e) {
      return false
    }
  }
  if (wakeLock) {
    const lock = wakeLock
    wakeLock = null
    try {
      if (typeof lock.unlock === 'function') lock.unlock()
      return true
    } catch (e) {
      return false
    }
  }
  // Turning keep-awake off with nothing held is a successful no-op when the
  // wake lock API exists, and unavailable (false) when it does not.
  return !!(nav && typeof nav.requestWakeLock === 'function')
}

async function powerGetScreenEnabled() {
  const manager = getPowerManager()
  if (!manager) return null
  try {
    let value = manager.screenEnabled
    if (typeof value === 'function') value = value.call(manager)
    if (isThenable(value)) value = await value
    if (typeof value === 'boolean') return value
    if (value === null || value === undefined) return null
    return !!value
  } catch (e) {
    return null
  }
}

async function powerSetScreenEnabled(enabled) {
  const manager = getPowerManager()
  if (!manager) return false
  try {
    manager.screenEnabled = !!enabled
    return true
  } catch (e) {
    return false
  }
}

async function powerInvoke(method) {
  const manager = getPowerManager()
  if (!manager || typeof manager[method] !== 'function') return false
  try {
    const result = manager[method]()
    if (isThenable(result)) await result
    return true
  } catch (e) {
    return false
  }
}

function powerOff() {
  return powerInvoke('powerOff')
}

function reboot() {
  return powerInvoke('reboot')
}

export const power = {
  available: powerAvailable,
  keepAwake: powerKeepAwake,
  getScreenEnabled: powerGetScreenEnabled,
  setScreenEnabled: powerSetScreenEnabled,
  powerOff,
  reboot,
}

/* ---------------------------------- alarms --------------------------------- */

function getAlarmsManager() {
  const nav = getNavigator()
  if (!nav || !nav.mozAlarms) return null
  const manager = nav.mozAlarms
  if (typeof manager !== 'object' && typeof manager !== 'function') return null
  return manager
}

function alarmsAvailable() {
  const manager = getAlarmsManager()
  if (!manager) return false
  return (
    typeof manager.add === 'function' ||
    typeof manager.getAll === 'function' ||
    typeof manager.remove === 'function'
  )
}

async function alarmsAdd(date, data, honorTimezone) {
  const manager = getAlarmsManager()
  if (!manager || typeof manager.add !== 'function') return null
  try {
    const req = manager.add(date, honorTimezone ? 'honorTimezone' : 'ignoreTimezone', data)
    if (typeof req === 'number' || typeof req === 'string') return req
    const res = await runDomRequest(req)
    if (!res.ok) return null
    const value = res.value
    if (value === null || value === undefined) return null
    if (typeof value === 'number' || typeof value === 'string') return value
    if (typeof value === 'object' && value.id !== null && value.id !== undefined) return value.id
    return null
  } catch (e) {
    return null
  }
}

async function alarmsGetAll() {
  const manager = getAlarmsManager()
  if (!manager || typeof manager.getAll !== 'function') return []
  try {
    const req = manager.getAll()
    if (Array.isArray(req)) return req
    const res = await runDomRequest(req)
    return res.ok && Array.isArray(res.value) ? res.value : []
  } catch (e) {
    return []
  }
}

async function alarmsRemove(id) {
  const manager = getAlarmsManager()
  if (!manager || typeof manager.remove !== 'function') return false
  try {
    const req = manager.remove(id)
    if (typeof req === 'boolean') return req
    if (req === null || req === undefined) return true
    const res = await runDomRequest(req)
    return res.ok
  } catch (e) {
    return false
  }
}

export const alarms = {
  available: alarmsAvailable,
  add: alarmsAdd,
  getAll: alarmsGetAll,
  remove: alarmsRemove,
}

/* ------------------------------- deviceStorage ------------------------------ */

function getStorage(area) {
  const nav = getNavigator()
  if (!nav || typeof nav.getDeviceStorage !== 'function') return null
  try {
    const store = nav.getDeviceStorage(area || 'music')
    return store || null
  } catch (e) {
    return null
  }
}

function deviceStorageAvailable() {
  const nav = getNavigator()
  return !!(nav && typeof nav.getDeviceStorage === 'function')
}

async function storageNumber(method, area) {
  const store = getStorage(area)
  if (!store || typeof store[method] !== 'function') return null
  try {
    const req = store[method]()
    if (typeof req === 'number') return isFinite(req) ? req : null
    const res = await runDomRequest(req)
    if (!res.ok) return null
    const value = res.value
    if (typeof value === 'number' && isFinite(value)) return value
    if (typeof value === 'string' && value !== '' && isFinite(Number(value))) return Number(value)
    return null
  } catch (e) {
    return null
  }
}

function freeSpace(area) {
  return storageNumber('freeSpace', area)
}

function usedSpace(area) {
  return storageNumber('usedSpace', area)
}

async function storageIsAvailable(area) {
  const store = getStorage(area)
  if (!store || typeof store.available !== 'function') return false
  try {
    const req = store.available()
    if (typeof req === 'boolean') return req
    const res = await runDomRequest(req)
    return res.ok ? !!res.value : false
  } catch (e) {
    return false
  }
}

export const deviceStorage = {
  available: deviceStorageAvailable,
  freeSpace,
  usedSpace,
  isAvailable: storageIsAvailable,
}

/* ----------------------------- deviceCapabilities --------------------------- */

const PROBE_KEYS = [
  'device.qwerty',
  'device.capabilities.qwerty',
  'hardware.memory',
  'device.storage.size',
  'device.capabilities.touch',
  'device.touch',
  'ro.product.brand',
  'ro.product.name',
  'ro.product.model',
]

async function capabilityGet(key) {
  if (key === undefined || key === null || key === '') return null
  const nav = getNavigator()
  if (!nav) return null
  const name = String(key)
  if (typeof nav.getFeature === 'function') {
    try {
      const res = await awaitMaybe(nav.getFeature(name), FEATURE_TIMEOUT)
      if (res.ok && res.value !== undefined && res.value !== null) return res.value
    } catch (e) {}
  }
  if (typeof nav.hasFeature === 'function') {
    try {
      const res = await awaitMaybe(nav.hasFeature(name), FEATURE_TIMEOUT)
      if (res.ok && res.value !== undefined && res.value !== null) return res.value
    } catch (e) {}
  }
  return null
}

function toFiniteNumber(value) {
  if (typeof value === 'number') return isFinite(value) ? value : null
  if (typeof value === 'string' && value.trim() !== '') {
    const n = Number(value)
    return isFinite(n) ? n : null
  }
  return null
}

function toBoolOrNull(value) {
  if (typeof value === 'boolean') return value
  if (value === 1 || value === '1' || value === 'true') return true
  if (value === 0 || value === '0' || value === 'false') return false
  return null
}

function toStringValue(value) {
  if (typeof value === 'string') return value
  if (typeof value === 'number' && isFinite(value)) return String(value)
  return ''
}

// Values above 1e6 are raw bytes (e.g. 1073741824 -> 1024 MB); smaller values
// are already megabytes as reported by hardware.memory.
function normalizeMemoryMB(value) {
  const n = toFiniteNumber(value)
  if (n === null || n <= 0) return null
  if (n > 1000000) return Math.round(n / (1024 * 1024))
  return Math.round(n)
}

function normalizeStorageBytes(value) {
  const n = toFiniteNumber(value)
  if (n === null || n <= 0) return null
  return n
}

function firstBool(values) {
  for (let i = 0; i < values.length; i++) {
    const b = toBoolOrNull(values[i])
    if (b !== null) return b
  }
  return null
}

function firstString(values) {
  for (let i = 0; i < values.length; i++) {
    const s = toStringValue(values[i])
    if (s) return s
  }
  return ''
}

function parseUserAgent(ua) {
  const text = String(ua || '')
  const geckoMatch = text.match(/Gecko\/([0-9]+(?:\.[0-9]+)?)/i)
  const kaiosMatch = text.match(/KaiOS\/([0-9]+(?:\.[0-9]+)*)/i)
  return {
    gecko: geckoMatch ? geckoMatch[1] : '',
    version: kaiosMatch ? kaiosMatch[1] : '',
  }
}

function hasTouchDom() {
  const win = getWindow()
  if (!win) return false
  try {
    return 'ontouchstart' in win
  } catch (e) {
    return false
  }
}

async function capabilityInfo() {
  const nav = getNavigator()
  const userAgent = nav && typeof nav.userAgent === 'string' ? nav.userAgent : ''
  const parsed = parseUserAgent(userAgent)
  const info = {
    target: PLATFORM_TARGET,
    platformName: PLATFORM_NAME,
    gecko: parsed.gecko,
    version: parsed.version,
    userAgent,
    qwerty: null,
    touch: hasTouchDom(),
    memoryMB: null,
    brand: '',
    model: '',
    storageBytes: null,
  }
  try {
    const values = await Promise.all(PROBE_KEYS.map((key) => capabilityGet(key)))
    const qwerty = firstBool([values[0], values[1]])
    if (qwerty !== null) info.qwerty = qwerty
    info.memoryMB = normalizeMemoryMB(values[2])
    info.storageBytes = normalizeStorageBytes(values[3])
    const touch = firstBool([values[4], values[5]])
    info.touch = touch !== null ? touch : hasTouchDom()
    info.brand = firstString([values[6]])
    const model = firstString([values[8], values[7]])
    if (model) info.model = model
  } catch (e) {
    // capability probes must never break UI; keep UA/DOM fallbacks
  }
  return info
}

export const deviceCapabilities = {
  get: capabilityGet,
  info: capabilityInfo,
}

export const platformTarget = PLATFORM_TARGET
export const platformName = PLATFORM_NAME

export default {
  settings,
  contacts,
  power,
  alarms,
  deviceStorage,
  deviceCapabilities,
}
