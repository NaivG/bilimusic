/**
 * KaiOS 3.x / 4.0 (Gecko 84+) system capabilities.
 *
 * Gecko 84 dropped the old moz* WebAPIs. KaiOS 3.x replaces them with:
 *   - API daemon services (settings, contacts, power, deviceCapability) via
 *     daemon.js (localhost script injection + websocket session), and
 *   - b2g-namespaced navigator.b2g.* APIs (alarmManager, getDeviceStorage,
 *     optional getFeature, requestWakeLock on the navigator).
 *
 * Daemon calls are asynchronous and can fail (permission missing, daemon
 * offline, CSP blocking localhost scripts). Every method catches failures and
 * resolves a safe fallback (null / [] / false / no-op) so the UI layer never
 * needs platform-specific error handling and Node tests can import this file
 * without DOM globals.
 */

import { getService } from './daemon.js'

const PLATFORM_TARGET = 'k3x'
const PLATFORM_NAME = 'KaiOS 3.x / 4.0 (Gecko 84+)'
const FEATURE_TIMEOUT = 1200

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getNavigator() {
  const win = getWindow()
  if (win && win.navigator) return win.navigator
  if (typeof navigator !== 'undefined' && navigator) return navigator
  return null
}

function getB2g() {
  const nav = getNavigator()
  if (!nav) return null
  const b2g = nav.b2g
  return b2g && (typeof b2g === 'object' || typeof b2g === 'function') ? b2g : null
}

function getBareGlobal(name) {
  try {
    switch (name) {
      case 'lib_contacts':
        return typeof lib_contacts !== 'undefined' ? lib_contacts : undefined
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

/**
 * Wrap a DOMRequest / Promise / direct value into { ok, value }; never rejects.
 * Some 3.x b2g APIs still return DOMRequest while others already return
 * Promises, so all call sites go through this adapter.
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

function settingValueToString(res) {
  if (res === null || res === undefined) return null
  if (typeof res === 'object') {
    if (!Object.prototype.hasOwnProperty.call(res, 'value')) return null
    const value = res.value
    return value === null || value === undefined ? null : String(value)
  }
  return String(res)
}

async function readSetting(service, key) {
  if (!service || typeof service.get !== 'function') return null
  try {
    const raw = service.get(key)
    const res = isThenable(raw) ? await raw : raw
    return settingValueToString(res)
  } catch (e) {
    return null
  }
}

function settingsAvailable() {
  // Best effort: the daemon itself is reached asynchronously; navigator.b2g
  // is the marker of a KaiOS 3.x privileged context.
  return !!getB2g()
}

async function settingsGet(key) {
  if (key === undefined || key === null) return null
  let service = null
  try {
    service = await getService('settings')
  } catch (e) {
    return null
  }
  if (!service) return null
  return readSetting(service, String(key))
}

async function settingsSet(key, value) {
  if (key === undefined || key === null) return
  try {
    const service = await getService('settings')
    if (!service || typeof service.set !== 'function') return
    // Daemon SettingsManager.set expects an array of SettingInfo ({ name, value }).
    const pending = service.set([{ name: String(key), value }])
    if (isThenable(pending)) await pending
  } catch (e) {
    // settings failures are non-fatal for playback
  }
}

async function settingsGetBatch(keys) {
  const out = {}
  if (!Array.isArray(keys)) return out
  for (let i = 0; i < keys.length; i++) out[String(keys[i])] = null
  let service = null
  try {
    service = await getService('settings')
  } catch (e) {
    return out
  }
  if (!service) return out

  let usedBatch = false
  let batchResult = null
  if (typeof service.getBatch === 'function') {
    try {
      const raw = service.getBatch(keys.slice())
      batchResult = isThenable(raw) ? await raw : raw
      usedBatch = true
    } catch (e) {
      usedBatch = false
    }
  }
  if (usedBatch) {
    if (Array.isArray(batchResult)) {
      // [SettingInfo] form: [{ name, value }, ...]
      for (let i = 0; i < batchResult.length; i++) {
        const item = batchResult[i]
        if (!item || typeof item !== 'object' || item.name === undefined || item.name === null) continue
        const name = String(item.name)
        if (Object.prototype.hasOwnProperty.call(out, name)) out[name] = settingValueToString(item)
      }
      return out
    }
    if (batchResult && typeof batchResult === 'object') {
      // Map form: { name: { value } } or { name: value }
      for (let i = 0; i < keys.length; i++) {
        const name = String(keys[i])
        if (Object.prototype.hasOwnProperty.call(batchResult, name)) {
          out[name] = settingValueToString(batchResult[name])
        }
      }
      return out
    }
  }

  // Sequential fallback when getBatch is missing or rejected.
  for (let i = 0; i < keys.length; i++) {
    const name = String(keys[i])
    out[name] = await readSetting(service, name)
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

async function readContactCursor(cursor) {
  if (Array.isArray(cursor)) return cursor
  if (!cursor || typeof cursor.next !== 'function') return []
  try {
    // The daemon cursor returns one batch per next(); we only need one page
    // for the picker and must always release the cursor when done.
    const batch = await cursor.next()
    if (Array.isArray(batch)) return batch
    if (batch && Array.isArray(batch.contacts)) return batch.contacts
    return batch ? [batch] : []
  } finally {
    try {
      if (typeof cursor.release === 'function') cursor.release()
    } catch (e) {}
  }
}

function contactsAvailable() {
  return !!getB2g()
}

async function contactsSearch(query, limit) {
  if (typeof limit === 'number' && limit <= 0) return []
  let service = null
  try {
    service = await getService('contacts')
  } catch (e) {
    return []
  }
  if (!service) return []

  const filterValue = query === null || query === undefined ? '' : String(query)
  const lib = getGlobal('lib_contacts')
  const filterOption =
    lib && lib.FilterOption && lib.FilterOption.CONTAINS !== undefined
      ? lib.FilterOption.CONTAINS
      : 'contains'
  const filterBy =
    lib && lib.FilterByOption && lib.FilterByOption.NAME !== undefined
      ? lib.FilterByOption.NAME
      : 'name'
  const count = typeof limit === 'number' && limit > 0 ? limit : 20

  let records = []
  try {
    if (typeof service.find === 'function') {
      const cursor = await service.find(
        {
          filterValue,
          filterOption,
          filterBy: [filterBy],
          onlyMainData: false,
        },
        count
      )
      records = await readContactCursor(cursor)
    } else if (typeof service.getAll === 'function') {
      const cursor = await service.getAll({}, count, false)
      records = await readContactCursor(cursor)
    } else {
      return []
    }
  } catch (e) {
    return []
  }

  const out = []
  let max = records.length
  if (typeof limit === 'number' && limit > 0) max = Math.min(max, limit)
  for (let i = 0; i < max; i++) {
    const mapped = mapContact(records[i])
    if (mapped) out.push(mapped)
  }
  return out
}

export const contacts = {
  available: contactsAvailable,
  search: contactsSearch,
}

/* ---------------------------------- power ---------------------------------- */

let wakeLock = null
let daemonAwake = false

function powerAvailable() {
  const nav = getNavigator()
  return !!(getB2g() || (nav && typeof nav.requestWakeLock === 'function'))
}

/**
 * Keep the screen/CPU awake while music plays.
 * Prefer the native navigator.requestWakeLock('screen') when exposed; on 3.x
 * where it is absent fall back to the PowerManager daemon property
 * `cpuSleepAllowed` (set true to stay awake, false to allow sleep).
 */
async function powerKeepAwake(on) {
  const nav = getNavigator()
  const flag = !!on
  const hasWakeLockApi = !!(nav && typeof nav.requestWakeLock === 'function')

  if (flag) {
    if (wakeLock) return true
    if (hasWakeLockApi) {
      try {
        const lock = nav.requestWakeLock('screen')
        if (lock) {
          wakeLock = lock
          return true
        }
      } catch (e) {
        // fall through to daemon
      }
    }
    try {
      const service = await getService('power')
      if (!service) return false
      service.cpuSleepAllowed = true
      daemonAwake = true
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
  if (daemonAwake) {
    daemonAwake = false
    try {
      const service = await getService('power')
      if (!service) return false
      service.cpuSleepAllowed = false
      return true
    } catch (e) {
      return false
    }
  }
  return hasWakeLockApi
}

async function powerGetScreenEnabled() {
  try {
    const service = await getService('power')
    if (!service) return null
    // PowermanagerService exposes screenEnabled as a thenable property getter;
    // tolerate builds where it is a method or a plain boolean instead.
    const raw =
      typeof service.screenEnabled === 'function'
        ? service.screenEnabled()
        : service.screenEnabled
    const res = await awaitMaybe(raw, 0)
    if (!res.ok || res.value === null || res.value === undefined) return null
    return typeof res.value === 'boolean' ? res.value : !!res.value
  } catch (e) {
    return null
  }
}

async function powerSetScreenEnabled(enabled) {
  try {
    const service = await getService('power')
    if (!service) return false
    if (typeof service.setScreenEnabled === 'function') {
      const pending = service.setScreenEnabled(!!enabled)
      if (isThenable(pending)) await pending
      return true
    }
    service.screenEnabled = !!enabled
    return true
  } catch (e) {
    return false
  }
}

async function powerInvoke(method) {
  try {
    const service = await getService('power')
    if (!service || typeof service[method] !== 'function') return false
    const raw = service[method]()
    const res = await awaitMaybe(raw, 0)
    return res.ok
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

function getAlarmManager() {
  const b2g = getB2g()
  const manager = b2g && b2g.alarmManager
  return manager || null
}

function alarmsAvailable() {
  const manager = getAlarmManager()
  if (!manager) return false
  return (
    typeof manager.add === 'function' ||
    typeof manager.getAll === 'function' ||
    typeof manager.remove === 'function'
  )
}

async function alarmsAdd(date, data, honorTimezone) {
  const manager = getAlarmManager()
  if (!manager || typeof manager.add !== 'function') return null
  try {
    // 3.x AlarmManager takes a single options dictionary instead of positional
    // (date, respectTimezone, data) like mozAlarms.add on 2.5.
    const raw = manager.add({ date, data, ignoreTimezone: !honorTimezone })
    const res = await awaitMaybe(raw, 0)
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
  const manager = getAlarmManager()
  if (!manager || typeof manager.getAll !== 'function') return []
  try {
    const res = await awaitMaybe(manager.getAll(), 0)
    if (!res.ok || !Array.isArray(res.value)) return []
    return res.value
  } catch (e) {
    return []
  }
}

async function alarmsRemove(id) {
  const manager = getAlarmManager()
  if (!manager || typeof manager.remove !== 'function') return false
  try {
    const raw = manager.remove(id)
    if (raw === null) return false
    if (raw === undefined) return true
    if (typeof raw === 'boolean') return raw
    if (typeof raw === 'number' || typeof raw === 'string') return true
    const res = await awaitMaybe(raw, 0)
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
  const b2g = getB2g()
  if (!b2g || typeof b2g.getDeviceStorage !== 'function') return null
  try {
    const store = b2g.getDeviceStorage(area || 'music')
    return store || null
  } catch (e) {
    return null
  }
}

function deviceStorageAvailable() {
  const b2g = getB2g()
  return !!(b2g && typeof b2g.getDeviceStorage === 'function')
}

async function storageNumber(method, area) {
  const store = getStorage(area)
  if (!store || typeof store[method] !== 'function') return null
  try {
    // 3.x DeviceStorage methods are documented as returning DOMRequest or
    // Promise depending on build; awaitMaybe handles both plus direct values.
    const res = await awaitMaybe(store[method](), 0)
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
    const res = await awaitMaybe(store.available(), 0)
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
  const name = String(key)
  const nav = getNavigator()
  const b2g = getB2g()

  const nativeProbes = []
  if (nav && typeof nav.getFeature === 'function') {
    nativeProbes.push(() => nav.getFeature(name))
  }
  if (b2g && typeof b2g.getFeature === 'function') {
    nativeProbes.push(() => b2g.getFeature(name))
  }
  for (let i = 0; i < nativeProbes.length; i++) {
    try {
      const res = await awaitMaybe(nativeProbes[i](), FEATURE_TIMEOUT)
      if (res.ok && res.value !== undefined && res.value !== null) return res.value
    } catch (e) {}
  }

  try {
    const service = await getService('deviceCapability', { timeout: FEATURE_TIMEOUT })
    if (service && typeof service.get === 'function') {
      const res = await awaitMaybe(service.get(name), FEATURE_TIMEOUT)
      if (res.ok && res.value !== undefined) return res.value
    }
  } catch (e) {}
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
