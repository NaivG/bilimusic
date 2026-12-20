/**
 * App key/value storage for KaiOS 3.x / 4.0.
 *
 * Same contract as the 2.5 implementation: localStorage when usable, with a
 * lazy probe on first access and a transparent in-memory Map fallback for
 * security errors, quota failures or Node (no DOM globals at module load).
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
  } catch (e) {}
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
