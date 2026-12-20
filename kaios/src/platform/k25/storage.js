/**
 * App key/value storage for KaiOS 2.5.
 *
 * Packaged Gecko 48 apps keep localStorage available, but the getter can still
 * throw (SecurityError / disabled storage / private contexts) and Node has no
 * localStorage at all. We probe lazily on first use and transparently fall
 * back to an in-memory Map so the app never crashes on a failed read/write.
 *
 * The probe and every access stay inside functions: the offline verify script
 * imports this module in Node without any DOM globals.
 */

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function readLocalStorage() {
  const win = getWindow()
  if (win) {
    try {
      const ls = win.localStorage
      if (ls) return ls
    } catch (e) {
      // accessing window.localStorage itself can throw; treat as unavailable
      return null
    }
  }
  try {
    if (typeof localStorage !== 'undefined' && localStorage) return localStorage
  } catch (e) {}
  return null
}

function isUsableStorage(candidate) {
  if (!candidate) return false
  return (
    typeof candidate.getItem === 'function' &&
    typeof candidate.setItem === 'function' &&
    typeof candidate.removeItem === 'function'
  )
}

const memory = new Map()
let storage = null
let probed = false
let available = false

function probe() {
  probed = true
  const candidate = readLocalStorage()
  if (isUsableStorage(candidate)) {
    storage = candidate
    available = true
  } else {
    storage = null
    available = false
  }
}

function ensureProbe() {
  if (!probed) probe()
}

function getItem(key) {
  ensureProbe()
  const name = String(key)
  if (storage) {
    try {
      const value = storage.getItem(name)
      if (value !== null && value !== undefined) return String(value)
    } catch (e) {
      // fall through to the memory mirror
    }
  }
  return memory.has(name) ? memory.get(name) : null
}

function setItem(key, value) {
  ensureProbe()
  const name = String(key)
  const text = String(value)
  if (storage) {
    try {
      storage.setItem(name, text)
      memory.delete(name)
      return
    } catch (e) {
      // quota / disabled storage: keep the value in the memory fallback
    }
  }
  memory.set(name, text)
}

function removeItem(key) {
  ensureProbe()
  const name = String(key)
  memory.delete(name)
  if (!storage) return
  try {
    storage.removeItem(name)
  } catch (e) {
    // ignore removal failures on a broken localStorage
  }
}

export const appStorage = {
  get available() {
    ensureProbe()
    return available
  },
  getItem,
  setItem,
  removeItem,
}

export default appStorage
