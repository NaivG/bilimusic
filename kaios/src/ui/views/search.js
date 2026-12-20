/**
 * 搜索：关键词 / BV 号 / AV 号（直查由 core/bili_api 处理），支持翻页。
 */

import { h, clear, focusable } from '../dom.js'
import { createTrackRow, errorText } from '../components/trackList.js'
import { search } from '../../core/bili_api.js'
import { dedupeTracks } from '../../core/tracks.js'
import * as player from '../../core/player.js'

function toPlayableTracks(results) {
  const raw = []
  const list = Array.isArray(results) ? results : []
  for (let i = 0; i < list.length; i++) {
    const r = list[i]
    if (!r || !r.playable || !r.bvid) continue
    raw.push({
      id: r.id || r.bvid,
      bvid: r.bvid,
      cid: 0,
      title: r.title || '未知',
      artist: r.subtitle || '未知',
      cover: r.coverUrl || '',
      duration: 0,
    })
  }
  return dedupeTracks(raw)
}

export function createSearchView(app) {
  const state = {
    query: '',
    tracks: [],
    page: 1,
    hasMore: false,
    loading: false,
    loadingMore: false,
    searched: false,
    error: '',
    requestId: 0,
  }
  let container = null

  async function submit() {
    const q = state.query.trim()
    if (!q) {
      app.toast('请输入关键词或 BV 号')
      return
    }
    const myId = ++state.requestId
    state.loading = true
    state.loadingMore = false
    state.error = ''
    state.searched = true
    state.tracks = []
    state.page = 1
    state.hasMore = false
    render()
    app.refreshFocus('search-input')
    try {
      const res = await search(q, { page: 1 })
      if (myId !== state.requestId) return
      state.tracks = toPlayableTracks(res.results)
      state.page = res.page || 1
      state.hasMore = !!res.hasMore
      state.loading = false
      render()
      app.refreshFocus(
        state.tracks.length ? 'search-playall' : 'search-input'
      )
      app.updateSoftkeys()
    } catch (e) {
      if (myId !== state.requestId) return
      state.loading = false
      state.error = errorText(e)
      render()
      app.refreshFocus('search-retry')
      app.updateSoftkeys()
    }
  }

  async function loadMore() {
    if (state.loading || state.loadingMore || !state.hasMore) return
    const q = state.query.trim()
    if (!q) return
    const myId = state.requestId
    state.loadingMore = true
    render()
    app.refreshFocus('search-more')
    try {
      const res = await search(q, { page: state.page + 1 })
      if (myId !== state.requestId) return
      const incoming = toPlayableTracks(res.results)
      state.tracks = dedupeTracks(state.tracks.concat(incoming))
      state.page = res.page || state.page + 1
      state.hasMore = !!res.hasMore
      state.loadingMore = false
      render()
      app.refreshFocus(state.tracks.length ? 'search-more' : 'search-input')
      app.updateSoftkeys()
    } catch (e) {
      if (myId !== state.requestId) return
      state.loadingMore = false
      state.error = errorText(e)
      render()
      app.refreshFocus('search-more')
    }
  }

  function render() {
    if (!container) return
    clear(container)

    const input = h('input', {
      class: 'search-input',
      type: 'search',
      placeholder: '搜歌曲 / UP主 / BV号',
      value: state.query,
      maxlength: '80',
      autocomplete: 'off',
      oninput: function (e) {
        state.query = e.target.value
      },
      onkeydown: function (e) {
        if (e.key === 'Enter') {
          e.preventDefault()
          e.stopPropagation()
          submit()
        }
      },
    })

    const bar = h('div', { class: 'search-bar' }, [
      input,
      h(
        'button',
        focusable('search-submit', {
          type: 'button',
          class: 'small-btn',
          text: '搜索',
          onClick: function (e) {
            e.preventDefault()
            submit()
          },
        })
      ),
    ])
    // 输入框也是可聚焦项：软键盘 / 输入法通过 focus 触发
    input.setAttribute('data-focusable', '')
    input.setAttribute('data-focus-key', 'search-input')
    container.appendChild(bar)

    const body = h('div', { class: 'view-body' })
    container.appendChild(body)

    if (state.loading) {
      body.appendChild(h('div', { class: 'status-box', text: '搜索中…' }))
      return
    }
    if (state.error) {
      body.appendChild(
        h('div', { class: 'status-box error' }, [
          h('div', { class: 'error-text', text: state.error }),
          h(
            'button',
            focusable('search-retry', {
              type: 'button',
              class: 'primary-btn',
              text: '重试',
              onClick: function () {
                submit()
              },
            })
          ),
        ])
      )
      return
    }
    if (!state.searched) {
      body.appendChild(
        h('div', {
          class: 'status-box',
          text: '输入关键词，或直接粘贴 BV / AV 号',
        })
      )
      return
    }
    if (!state.tracks.length) {
      body.appendChild(h('div', { class: 'status-box', text: '没有找到可播放的视频' }))
      return
    }

    body.appendChild(
      h(
        'button',
        focusable('search-playall', {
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
          'search',
          i,
          function (track) {
            player.playTrack(track)
            app.openPlayer()
          }
        )
      )
    }

    if (state.hasMore) {
      body.appendChild(
        h(
          'button',
          focusable('search-more', {
            type: 'button',
            class: 'more-btn',
            text: state.loadingMore ? '加载中…' : '加载更多',
            onClick: function () {
              loadMore()
            },
          })
        )
      )
    } else {
      body.appendChild(h('div', { class: 'list-end', text: '没有更多结果' }))
    }
  }

  return {
    mount: function (node) {
      container = node
      render()
    },
    unmount: function () {
      container = null
    },
    getInitialFocusKey: function () {
      return 'search-input'
    },
    getSoftkeys: function () {
      return {
        left: '搜索',
        center: state.tracks.length ? state.tracks.length + ' 首' : '',
        right: '播放器',
      }
    },
    softLeft: function () {
      submit()
    },
    submit: submit,
  }
}
