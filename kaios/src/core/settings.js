/**
 * 应用设置（音质、屏幕常亮），落 appStorage。
 */

import { CONFIG, AUDIO_QUALITY } from './config.js'
import { readJson, writeJson } from './storage.js'
import { createEmitter } from './emitter.js'

const DEFAULTS = {
  quality: AUDIO_QUALITY.HIGH,
  keepAwake: false,
}

let state = Object.assign({}, DEFAULTS)
let loaded = false
const emitter = createEmitter()

function normalize(raw) {
  const out = Object.assign({}, DEFAULTS)
  if (!raw || typeof raw !== 'object') return out
  if (
    raw.quality === AUDIO_QUALITY.HIGH ||
    raw.quality === AUDIO_QUALITY.MID ||
    raw.quality === AUDIO_QUALITY.LOW
  ) {
    out.quality = raw.quality
  }
  out.keepAwake = !!raw.keepAwake
  return out
}

export function loadSettings() {
  if (loaded) return state
  state = normalize(readJson(CONFIG.STORAGE_KEYS.SETTINGS, null))
  loaded = true
  return state
}

function persist() {
  writeJson(CONFIG.STORAGE_KEYS.SETTINGS, state)
}

export function getSettings() {
  loadSettings()
  return Object.assign({}, state)
}

export function getQuality() {
  loadSettings()
  return state.quality
}

export function setQuality(quality) {
  loadSettings()
  if (
    quality !== AUDIO_QUALITY.HIGH &&
    quality !== AUDIO_QUALITY.MID &&
    quality !== AUDIO_QUALITY.LOW
  ) {
    return state.quality
  }
  state.quality = quality
  persist()
  emitter.emit(getSettings())
  return state.quality
}

export function isKeepAwake() {
  loadSettings()
  return state.keepAwake
}

export function setKeepAwake(on) {
  loadSettings()
  state.keepAwake = !!on
  persist()
  emitter.emit(getSettings())
  return state.keepAwake
}

export function subscribe(fn) {
  return emitter.subscribe(fn)
}

/** 测试用：清空加载态（不写盘） */
export function __resetForTest() {
  loaded = false
  state = Object.assign({}, DEFAULTS)
}

export default {
  loadSettings,
  getSettings,
  getQuality,
  setQuality,
  isKeepAwake,
  setKeepAwake,
  subscribe,
}
