/**
 * 收藏页：本地收藏 / 最近播放 / B 站收藏夹（只读浏览，不做同步合并）。
 */

import { h, clear, focusable } from '../dom.js'
import { createTrackRow, createCover, errorText } from '../components/trackList.js'
import {
  getCreatedFavFolders,
  getFavResources,
} from '../../core/bili_api.js'
import { dedupeTracks, normalizeTrackList } from '../../core/tracks.js'
import * as library from '../../core/library.js'
import * as session from '../../core/session.js'
import * as player from '../../core/player.js'

const MODES = ['local', 'history', 'bili']
const MODE_LABELS = { local: '本地', history: '最近', bili: 'B站' }

export function createLibraryView(app) {
  const state = {
    mode: 'local',
    selectedFolder: null,
    folders: [],
    foldersLoaded: false,
    foldersLoading: false,
    foldersError: '',
    foldersRequestId: 0,
    resources: [],
    resourcesPage: 1,
    resourcesHasMore: false,
    resourcesLoading: false,
    resourcesError: '',
    resourcesRequestId: 0,
  }
  let container = null

  function setMode(mode) {
    if (MODES.indexOf(mode) < 0) return
    if (state.mode === mode && !state.selectedFolder) return
    state.mode = mode
    state.selectedFolder = null
    state.resources = []
    state.resourcesError = ''
    render()
    app.updateSoftkeys()
    app.refreshFocus('lib-mode-' + mode)
    if (mode === 'bili' && session.isLoggedIn()) {
      loadFolders(false)
    }
  }

  async function loadFolders(force) {
    if (state.foldersLoading) return
    if (!session.isLoggedIn()) {
      state.folders = []
      state.foldersLoaded = false
      state.foldersError = ''
      render()
      return
    }
    if (state.foldersLoaded && !force) return
    const myId = ++state.foldersRequestId
    const startKey = app.getFocusedKey()
    state.foldersLoading = true
    state.foldersError = ''
    render()
    app.refreshFocus(
      startKey && startKey.indexOf('lib-') === 0 ? startKey : 'lib-mode-bili'
    )
    try {
      const folders = await getCreatedFavFolders()
      if (myId !== state.foldersRequestId) return
      state.folders = folders
      state.foldersLoaded = true
      state.foldersLoading = false
      const currentKey = app.getFocusedKey()
      render()
      app.refreshFocus(
        currentKey &&
          currentKey.indexOf('lib-') === 0 &&
          currentKey !== 'lib-fav-retry'
          ? currentKey
          : 'lib-mode-bili'
      )
      app.updateSoftkeys()
    } catch (e) {
      if (myId !== state.foldersRequestId) return
      state.foldersLoading = false
      state.foldersLoaded = true
      state.foldersError = errorText(e)
      render()
      app.refreshFocus('lib-fav-retry')
      app.updateSoftkeys()
    }
  }

  async function loadResources(reset) {
    const folder = state.selectedFolder
    if (!folder || state.resourcesLoading) return
    const myId = ++state.resourcesRequestId
    const page = reset ? 1 : state.resourcesPage + 1
    const startKey = reset ? 'lib-folder-back' : app.getFocusedKey()
    state.resourcesLoading = true
    state.resourcesError = ''
    if (reset) {
      state.resources = []
      state.resourcesPage = 1
      state.resourcesHasMore = false
    }
    render()
    app.refreshFocus(startKey)
    try {
      const res = await getFavResources(folder.mediaId, page)
      if (
        myId !== state.resourcesRequestId ||
        !state.selectedFolder ||
        state.selectedFolder.mediaId !== folder.mediaId
      ) {
        return
      }
      const incoming = normalizeTrackList(res.tracks)
      state.resources = reset
        ? dedupeTracks(incoming)
        : dedupeTracks(state.resources.concat(incoming))
      state.resourcesPage = page
      state.resourcesHasMore = !!res.hasMore
      state.resourcesLoading = false
      const currentKey = app.getFocusedKey()
      render()
      let focusKey
      if (reset) {
        focusKey = state.resources.length ? 'lib-playall' : 'lib-folder-back'
      } else {
        focusKey =
          currentKey && currentKey.indexOf('lib-') === 0
            ? currentKey
            : 'lib-res-more'
      }
      app.refreshFocus(focusKey)
      app.updateSoftkeys()
    } catch (e) {
      if (myId !== state.resourcesRequestId) return
      state.resourcesLoading = false
      state.resourcesError = errorText(e)
      render()
      app.refreshFocus(reset ? 'lib-res-retry' : 'lib-res-more')
      app.updateSoftkeys()
    }
  }

  function selectFolder(folder) {
    state.selectedFolder = folder
    state.resources = []
    state.resourcesPage = 1
    state.resourcesHasMore = false
    state.resourcesError = ''
    state.resourcesLoading = false
    render()
    app.updateSoftkeys()
    loadResources(true)
  }

  function backToFolders() {
    state.selectedFolder = null
    state.resources = []
    state.resourcesError = ''
    state.resourcesRequestId++
    render()
    app.updateSoftkeys()
    let focusKey = 'lib-mode-bili'
    if (state.folders.length) focusKey = 'lib-folder-' + state.folders[0].mediaId
    app.refreshFocus(focusKey)
  }

  function renderModeRow() {
    const row = h('div', { class: 'mode-row' })
    for (let i = 0; i < MODES.length; i++) {
      const mode = MODES[i]
      row.appendChild(
        h(
          'button',
          focusable('lib-mode-' + mode, {
            type: 'button',
            class: 'mode-btn' + (state.mode === mode ? ' active' : ''),
            text: MODE_LABELS[mode],
            onClick: function () {
              setMode(mode)
            },
          })
        )
      )
    }
    return row
  }

  function renderPlayAll(prefix, tracks, label) {
    return h(
      'button',
      focusable(prefix + '-playall', {
        type: 'button',
        class: 'primary-btn playall-btn',
        text: label || '▶ 播放全部（' + tracks.length + ' 首）',
        onClick: function () {
          player.playTracks(tracks, 0)
          app.openPlayer()
        },
      })
    )
  }

  function renderEmpty(text) {
    return h('div', { class: 'status-box', text: text })
  }

  function renderLocal(body) {
    const favs = library.getFavorites()
    if (!favs.length) {
      body.appendChild(renderEmpty('还没有本地收藏\n在播放页按左软键或 * 键收藏'))
      return
    }
    body.appendChild(renderPlayAll('lib', favs))
    for (let i = 0; i < favs.length; i++) {
      body.appendChild(
        createTrackRow(favs[i], 'lib', i, function (track) {
          player.playTrack(track)
          app.openPlayer()
        })
      )
    }
  }

  function renderHistory(body) {
    const hist = library.getHistory()
    if (!hist.length) {
      body.appendChild(renderEmpty('还没有播放记录'))
      return
    }
    body.appendChild(renderPlayAll('lib', hist))
    body.appendChild(
      h(
        'button',
        focusable('lib-clear-history', {
          type: 'button',
          class: 'more-btn danger',
          text: '清空播放记录',
          onClick: function () {
            library.clearHistory()
            app.toast('已清空播放记录')
          },
        })
      )
    )
    for (let i = 0; i < hist.length; i++) {
      body.appendChild(
        createTrackRow(hist[i], 'lib-hist', i, function (track) {
          player.playTrack(track)
          app.openPlayer()
        })
      )
    }
  }

  function renderBili(body) {
    if (!session.isLoggedIn()) {
      body.appendChild(
        h('div', { class: 'status-box' }, [
          h('div', { text: '登录后可查看 B 站收藏夹（只读）' }),
          h(
            'button',
            focusable('lib-login', {
              type: 'button',
              class: 'primary-btn',
              text: '扫码登录',
              onClick: function () {
                app.openLogin()
              },
            })
          ),
        ])
      )
      return
    }

    if (state.selectedFolder) {
      const folder = state.selectedFolder
      body.appendChild(
        h('div', { class: 'folder-head' }, [
          h(
            'button',
            focusable('lib-folder-back', {
              type: 'button',
              class: 'small-btn',
              text: '‹ 收藏夹',
              onClick: function () {
                backToFolders()
              },
            })
          ),
          h('span', {
            class: 'folder-title',
            text: folder.title + '（' + (folder.count || 0) + '）',
          }),
        ])
      )

      if (state.resourcesLoading && !state.resources.length) {
        body.appendChild(renderEmpty('正在读取收藏夹…'))
        return
      }
      if (state.resourcesError && !state.resources.length) {
        body.appendChild(
          h('div', { class: 'status-box error' }, [
            h('div', { class: 'error-text', text: state.resourcesError }),
            h(
              'button',
              focusable('lib-res-retry', {
                type: 'button',
                class: 'primary-btn',
                text: '重试',
                onClick: function () {
                  loadResources(true)
                },
              })
            ),
          ])
        )
        return
      }
      if (!state.resources.length) {
        body.appendChild(renderEmpty('这个收藏夹里没有可播放的视频'))
        return
      }

      body.appendChild(renderPlayAll('lib', state.resources))
      for (let i = 0; i < state.resources.length; i++) {
        body.appendChild(
          createTrackRow(state.resources[i], 'lib-res', i, function (track) {
            player.playTrack(track)
            app.openPlayer()
          })
        )
      }
      if (state.resourcesError) {
        body.appendChild(
          h('div', { class: 'inline-error', text: state.resourcesError })
        )
      }
      if (state.resourcesHasMore) {
        body.appendChild(
          h(
            'button',
            focusable('lib-res-more', {
              type: 'button',
              class: 'more-btn',
              text: state.resourcesLoading ? '加载中…' : '加载更多',
              onClick: function () {
                loadResources(false)
              },
            })
          )
        )
      } else {
        body.appendChild(h('div', { class: 'list-end', text: '没有更多了' }))
      }
      return
    }

    // 收藏夹列表
    if (state.foldersLoading && !state.folders.length) {
      body.appendChild(renderEmpty('正在读取收藏夹列表…'))
      return
    }
    if (state.foldersError && !state.folders.length) {
      body.appendChild(
        h('div', { class: 'status-box error' }, [
          h('div', { class: 'error-text', text: state.foldersError }),
          h(
            'button',
            focusable('lib-fav-retry', {
              type: 'button',
              class: 'primary-btn',
              text: '重试',
              onClick: function () {
                loadFolders(true)
              },
            })
          ),
        ])
      )
      return
    }
    if (!state.foldersLoaded) {
      body.appendChild(renderEmpty('正在读取收藏夹列表…'))
      return
    }
    if (!state.folders.length) {
      body.appendChild(renderEmpty('这个账号还没有创建收藏夹'))
      return
    }
    for (let i = 0; i < state.folders.length; i++) {
      const folder = state.folders[i]
      body.appendChild(
        h(
          'button',
          focusable('lib-folder-' + folder.mediaId, {
            type: 'button',
            class: 'folder-item',
            onClick: function () {
              selectFolder(folder)
            },
          }),
          [
            createCover(folder.cover, 'cover-sm'),
            h('span', { class: 'folder-meta' }, [
              h('span', { class: 'folder-name', text: folder.title }),
              h('span', {
                class: 'folder-count',
                text: (folder.count || 0) + ' 首',
              }),
            ]),
          ]
        )
      )
    }
    if (state.foldersError) {
      body.appendChild(
        h('div', { class: 'inline-error', text: state.foldersError })
      )
    }
  }

  function render() {
    if (!container) return
    clear(container)
    container.appendChild(renderModeRow())
    const body = h('div', { class: 'view-body' })
    container.appendChild(body)
    if (state.mode === 'local') renderLocal(body)
    else if (state.mode === 'history') renderHistory(body)
    else renderBili(body)
  }

  function refresh() {
    if (!container) return
    const prevKey = app.getFocusedKey()
    if (!session.isLoggedIn() && state.mode === 'bili') {
      state.folders = []
      state.foldersLoaded = false
      state.foldersError = ''
      state.selectedFolder = null
      state.resources = []
    }
    render()
    const got = app.refreshFocus(prevKey)
    if (got !== prevKey) {
      let fallback = 'lib-mode-' + state.mode
      if (state.mode === 'bili' && session.isLoggedIn()) {
        if (state.selectedFolder) fallback = 'lib-folder-back'
        else if (state.folders.length) {
          fallback = 'lib-folder-' + state.folders[0].mediaId
        }
      }
      app.refreshFocus(fallback)
    }
    app.updateSoftkeys()
    if (state.mode === 'bili' && session.isLoggedIn()) {
      if (state.selectedFolder && !state.resources.length && !state.resourcesLoading) {
        // 保持当前文件夹视图；不自动重载，除非错误状态由按钮触发
      } else if (!state.selectedFolder && !state.foldersLoaded && !state.foldersLoading) {
        loadFolders(false)
      }
    }
  }

  return {
    mount: function (node) {
      container = node
      render()
      if (state.mode === 'bili' && session.isLoggedIn() && !state.foldersLoaded) {
        loadFolders(false)
      }
    },
    unmount: function () {
      container = null
    },
    refresh: refresh,
    getInitialFocusKey: function () {
      return 'lib-mode-' + state.mode
    },
    getSoftkeys: function () {
      let center = ''
      if (state.mode === 'local') center = library.getFavorites().length + ' 首'
      else if (state.mode === 'history') center = library.getHistory().length + ' 首'
      else if (!session.isLoggedIn()) center = '未登录'
      else if (state.selectedFolder) center = state.resources.length + ' 首'
      else center = state.folders.length + ' 个'
      return {
        left: state.selectedFolder ? '返回' : '切页',
        center: center,
        right: '播放器',
      }
    },
    softLeft: function () {
      if (state.selectedFolder) {
        backToFolders()
        return
      }
      const idx = MODES.indexOf(state.mode)
      setMode(MODES[(idx + 1) % MODES.length])
    },
    onBack: function () {
      if (state.selectedFolder) {
        backToFolders()
        return true
      }
      return false
    },
  }
}
