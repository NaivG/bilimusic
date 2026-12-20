/**
 * 首页：官方推荐流 / 热门（可切换），支持翻页。
 */

import { h, clear, focusable } from '../dom.js'
import { createTrackRow, errorText } from '../components/trackList.js'
import { getRecommendResources } from '../../core/bili_api.js'
import * as player from '../../core/player.js'

export function createHomeView(app) {
  const state = {
    mode: 'rcmd', // rcmd | popular
    source: '',
    tracks: [],
    freshIdx: 1,
    hasMore: true,
    loading: false,
    loaded: false,
    error: '',
    requestId: 0,
  }
  let container = null

  function setMode(mode) {
    if (state.mode === mode) return
    state.requestId++
    state.loading = false
    state.mode = mode
    state.source = ''
    state.tracks = []
    state.freshIdx = 1
    state.hasMore = true
    state.loaded = false
    state.error = ''
    render()
    app.updateSoftkeys()
    load(true, 'home-mode-' + mode)
  }

  async function load(reset, focusKey) {
    if (state.loading) return
    const myId = ++state.requestId
    const prevKey = focusKey || app.getFocusedKey()
    state.loading = true
    state.error = ''
    if (reset) {
      state.tracks = []
      state.freshIdx = 1
      state.source = ''
      state.hasMore = true
    }
    render()
    app.refreshFocus(prevKey)
    try {
      let force
      if (state.mode === 'popular') force = 'popular'
      else if (state.source === 'popular') force = 'popular'
      const res = await getRecommendResources(state.freshIdx, force)
      if (myId !== state.requestId) return
      const incoming = res.tracks || []
      state.tracks = reset ? incoming : state.tracks.concat(incoming)
      state.source = res.source || state.source
      state.freshIdx = res.nextIdx || state.freshIdx + 1
      state.hasMore = !!res.hasMore
      state.loaded = true
      state.loading = false
      render()
      let nextKey = prevKey
      const currentFocus = app.getFocusedKey()
      if (
        reset &&
        state.tracks.length &&
        ((prevKey && prevKey.indexOf('home-mode-') === 0) ||
          (currentFocus && currentFocus.indexOf('home-mode-') === 0))
      ) {
        nextKey = 'home-playall'
      }
      app.refreshFocus(nextKey)
      app.updateSoftkeys()
    } catch (e) {
      if (myId !== state.requestId) return
      state.loading = false
      state.loaded = true
      state.error = errorText(e)
      render()
      app.refreshFocus(prevKey && prevKey !== 'home-more' ? prevKey : 'home-retry')
      app.updateSoftkeys()
    }
  }

  function render() {
    if (!container) return
    clear(container)

    const modeRow = h('div', { class: 'mode-row' }, [
      h(
        'button',
        focusable('home-mode-rcmd', {
          type: 'button',
          class: 'mode-btn' + (state.mode === 'rcmd' ? ' active' : ''),
          text: '推荐',
          onClick: function () {
            setMode('rcmd')
          },
        })
      ),
      h(
        'button',
        focusable('home-mode-popular', {
          type: 'button',
          class: 'mode-btn' + (state.mode === 'popular' ? ' active' : ''),
          text: '热门',
          onClick: function () {
            setMode('popular')
          },
        })
      ),
    ])
    container.appendChild(modeRow)

    const body = h('div', { class: 'view-body' })
    container.appendChild(body)

    if (state.loading && !state.tracks.length) {
      body.appendChild(
        h('div', { class: 'status-box', text: '正在加载推荐…' })
      )
      return
    }
    if (state.error && !state.tracks.length) {
      body.appendChild(
        h('div', { class: 'status-box error' }, [
          h('div', { class: 'error-text', text: state.error }),
          h(
            'button',
            focusable('home-retry', {
              type: 'button',
              class: 'primary-btn',
              text: '重试',
              onClick: function () {
                load(true, 'home-retry')
              },
            })
          ),
        ])
      )
      return
    }
    if (!state.tracks.length) {
      body.appendChild(h('div', { class: 'status-box', text: '暂时没有可播放的内容' }))
      return
    }

    body.appendChild(
      h(
        'button',
        focusable('home-playall', {
          type: 'button',
          class: 'primary-btn playall-btn',
          text: '▶ 播放全部（' + state.tracks.length + ' 首）',
          onClick: function () {
            player.playTracks(state.tracks, 0)
            app.openPlayer()
          },
        })
      )
    )

    for (let i = 0; i < state.tracks.length; i++) {
      body.appendChild(
        createTrackRow(
          state.tracks[i],
          'home',
          i,
          function (track) {
            player.playTrack(track)
            app.openPlayer()
          }
        )
      )
    }

    if (state.error) {
      body.appendChild(
        h('div', { class: 'inline-error', text: '加载失败：' + state.error })
      )
    }

    if (state.hasMore) {
      body.appendChild(
        h(
          'button',
          focusable('home-more', {
            type: 'button',
            class: 'more-btn',
            text: state.loading ? '加载中…' : '加载更多',
            onClick: function () {
              load(false, 'home-more')
            },
          })
        )
      )
    } else {
      body.appendChild(h('div', { class: 'list-end', text: '没有更多了' }))
    }
  }

  return {
    mount: function (node) {
      container = node
      render()
      if (!state.loaded && !state.loading) load(true)
    },
    unmount: function () {
      container = null
    },
    getInitialFocusKey: function () {
      return state.tracks.length ? 'home-playall' : 'home-mode-' + state.mode
    },
    getSoftkeys: function () {
      let center = ''
      if (state.loading) center = '加载中'
      else if (state.tracks.length) center = state.tracks.length + ' 首'
      return {
        left: state.mode === 'rcmd' ? '热门' : '推荐',
        center: center,
        right: '播放器',
      }
    },
    softLeft: function () {
      setMode(state.mode === 'rcmd' ? 'popular' : 'rcmd')
    },
  }
}
