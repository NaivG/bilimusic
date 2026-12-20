/**
 * 封装平台持久化（appStorage）为 JSON 读写。
 * 平台存储不可用时退化为进程内 Map，保证 UI 不因存储异常白屏。
 */

import { appStorage } from '@platform'

const memory = {}
let storageBroken = false

function rawGet(key) {
  if (!storageBroken) {
    try {
      const v = appStorage.getItem(key)
      return v === undefined ? null : v
    } catch (e) {
      storageBroken = true
    }
  }
  return Object.prototype.hasOwnProperty.call(memory, key) ? memory[key] : null
}

function rawSet(key, value) {
  if (!storageBroken) {
    try {
      appStorage.setItem(key, value)
      return true
    } catch (e) {
      storageBroken = true
    }
  }
  memory[key] = value
  return true
}

function rawRemove(key) {
  delete memory[key]
  if (!storageBroken) {
    try {
      appStorage.removeItem(key)
    } catch (e) {
      storageBroken = true
    }
  }
}

export function readString(key, fallback) {
  const v = rawGet(key)
  return v === null ? (fallback === undefined ? null : fallback) : v
}

export function writeString(key, value) {
  return rawSet(key, String(value))
}

export function removeKey(key) {
  rawRemove(key)
}

export function readJson(key, fallback) {
  const raw = rawGet(key)
  if (raw === null || raw === undefined || raw === '') return fallback
  try {
    return JSON.parse(raw)
  } catch (e) {
    console.warn('[Storage] JSON 解析失败', key, e && e.message)
    return fallback
  }
}

export function writeJson(key, value) {
  try {
    return rawSet(key, JSON.stringify(value))
  } catch (e) {
    console.warn('[Storage] JSON 写入失败', key, e && e.message)
    return false
  }
}

export default {
  readString,
  writeString,
  removeKey,
  readJson,
  writeJson,
}
