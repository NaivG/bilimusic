/**
 * 本地曲库：本地收藏 + 最近播放历史（均落 appStorage）。
 * 与 B 站账号收藏夹互不相干；B 站收藏夹只读浏览，不做同步/合并。
 */

import { CONFIG } from './config.js'
import { readJson, writeJson, removeKey } from './storage.js'
import { createEmitter } from './emitter.js'
import {
  normalizeFavList,
  capFavList,
  toggleInFavList,
  isFavInList,
} from './fav_local.js'
import {
  normalizeHistoryList,
  addToHistory,
} from './history.js'

const state = {
  favorites: [],
  history: [],
}
let loaded = false
let loading = null
const emitter = createEmitter()

function persistFavorites() {
  writeJson(CONFIG.STORAGE_KEYS.LOCAL_FAVS, state.favorites)
}

function persistHistory() {
  writeJson(CONFIG.STORAGE_KEYS.HISTORY, state.history)
}

export function snapshot() {
  return {
    favorites: state.favorites.slice(),
    history: state.history.slice(),
  }
}

export function subscribe(fn) {
  return emitter.subscribe(fn)
}

function emit() {
  emitter.emit(snapshot())
}

export function ready() {
  if (loaded) return Promise.resolve(snapshot())
  if (loading) return loading
  loading = Promise.resolve().then(function () {
    state.favorites = capFavList(
      normalizeFavList(readJson(CONFIG.STORAGE_KEYS.LOCAL_FAVS, [])),
      CONFIG.LOCAL_FAV_MAX
    )
    state.history = normalizeHistoryList(
      readJson(CONFIG.STORAGE_KEYS.HISTORY, []),
      CONFIG.HISTORY_MAX
    )
    loaded = true
    emit()
    return snapshot()
  })
  return loading
}

export async function toggleFavorite(track) {
  await ready()
  const res = toggleInFavList(state.favorites, track, Date.now())
  if (!res.changed) return { added: false, changed: false }
  state.favorites = capFavList(res.list, CONFIG.LOCAL_FAV_MAX)
  persistFavorites()
  emit()
  return { added: res.added, changed: true }
}

export async function removeFavorite(track) {
  await ready()
  if (!isFavInList(state.favorites, track)) return false
  const res = toggleInFavList(state.favorites, track, Date.now())
  state.favorites = capFavList(res.list, CONFIG.LOCAL_FAV_MAX)
  persistFavorites()
  emit()
  return true
}

export function isFavorite(track) {
  return isFavInList(state.favorites, track)
}

export async function recordPlay(track) {
  await ready()
  state.history = addToHistory(
    state.history,
    track,
    Date.now(),
    CONFIG.HISTORY_MAX
  )
  persistHistory()
  emit()
}

export async function clearHistory() {
  await ready()
  state.history = []
  removeKey(CONFIG.STORAGE_KEYS.HISTORY)
  emit()
}

export function getFavorites() {
  return state.favorites.slice()
}

export function getHistory() {
  return state.history.slice()
}

export default {
  snapshot,
  subscribe,
  ready,
  toggleFavorite,
  removeFavorite,
  isFavorite,
  recordPlay,
  clearHistory,
  getFavorites,
  getHistory,
}
