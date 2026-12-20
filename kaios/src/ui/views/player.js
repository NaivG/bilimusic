/**
 * 全屏播放器浮层：封面、进度、播放控制、收藏、±10s、队列。
 *
 * 性能注意：timeupdate 每秒 4 次，不重建 DOM；只在曲目/队列/收藏状态变化时
 * 全量 render，其余时间只更新进度条、时间、状态与按钮文案。
 */

import { h, clear, focusable, setText } from '../dom.js'
import { createCover } from '../components/trackList.js'
import { formatDuration } from '../../core/format.js'
import { QUALITY_LABELS } from '../../core/config.js'
import { trackKey } from '../../core/tracks.js'
import * as player from '../../core/player.js'
import * as library from '../../core/library.js'

function fullKeyOf(snap, isQueueOpen) {
  return (
    (snap.current ? trackKey(snap.current) : '') +
    '|' +
    snap.queue.length +
    '|' +
    (isQueueOpen ? '1' : '0') +
    '|' +
    (snap.favorite ? '1' : '0') +
    '|' +
    (snap.quality || '')
  )
}

function statusTextOf(snap) {
  if (snap.error) return snap.error
  if (snap.status === 'loading') {
    return (
      snap.message ||
      '缓冲 ' + Math.floor((snap.loadingProgress || 0) * 100) + '%'
    )
  }
  if (snap.status === 'playing') return snap.message || '正在播放'
  if (snap.status === 'paused') return snap.message || '已暂停'
  return snap.message || ''
}

export function createPlayerView(app) {
  let container = null
  let queueOpen = false
  let unsubPlayer = null
  let unsubLibrary = null
  let renderedFullKey = ''
  let refs = {}
  let pendingFocus = null

  function toggleFavorite() {
    player.toggleFavoriteCurrent().then(function (res) {
      if (!res.changed) {
        app.toast('当前曲目无法收藏')
        return
      }
      app.toast(res.added ? '已收藏到本地' : '已取消本地收藏')
    })
  }

  function toggleQueue() {
    const snap = player.getSnapshot()
    queueOpen = !queueOpen
    pendingFocus = queueOpen
      ? 'player-q-' + Math.max(0, snap.index)
      : 'player-queue'
    handleSnapshot(player.getSnapshot())
  }

  function jumpQueue(i) {
    queueOpen = false
    pendingFocus = 'player-play'
    player.jumpTo(i)
    handleSnapshot(player.getSnapshot())
  }

  function handleSnapshot(snap) {
    if (!container) return
    const key = fullKeyOf(snap, queueOpen)
    if (key !== renderedFullKey) {
      const prev = pendingFocus || app.getFocusedKey()
      pendingFocus = null
      render(snap, prev)
    } else {
      updateDynamic(snap)
    }
  }

  function render(snap, focusKey) {
    if (!container) return
    clear(container)
    refs = {}
    renderedFullKey = fullKeyOf(snap, queueOpen)
    const track = snap.current
    if (!track) {
      container.appendChild(
        h('div', { class: 'player-view' }, [
          h('div', { class: 'status-box', text: '还没有正在播放的歌曲' }),
        ])
      )
      return
    }

    const qualityLabel = h('span', {
      class: 'quality-tag',
      text: QUALITY_LABELS[snap.quality] || '',
    })
    const header = h('div', { class: 'player-head' }, [
      h('span', { class: 'player-head-title', text: '正在播放' }),
      qualityLabel,
    ])
    refs.quality = qualityLabel

    const nodes = [header]

    const title = h('div', { class: 'player-title', text: track.title })
    const artist = h('div', { class: 'player-artist', text: track.artist })
    refs.title = title
    refs.artist = artist

    if (!queueOpen) {
      nodes.push(createCover(track.cover, 'cover-lg'))
      nodes.push(title)
      nodes.push(artist)

      const bufferedFill = h('div', { class: 'progress-buffered' })
      const progressFill = h('div', { class: 'progress-fill' })
      const progressBar = h(
        'div',
        {
          class: 'progress-bar',
          onClick: function (e) {
            if (!progressBar.getBoundingClientRect) return
            const rect = progressBar.getBoundingClientRect()
            if (!rect.width) return
            const ratio = Math.max(
              0,
              Math.min(1, (e.clientX - rect.left) / rect.width)
            )
            const dur = player.getSnapshot().duration || 0
            if (dur > 0) {
              if (!player.seek(ratio * dur)) {
                app.toast('只能跳到已缓冲的位置')
              }
            }
          },
        },
        [bufferedFill, progressFill]
      )
      const timeNow = h('span', { class: 'time', text: '0:00' })
      const timeDur = h('span', {
        class: 'time',
        text: formatDuration(snap.duration || track.duration || 0),
      })
      const timeRow = h('div', { class: 'time-row' }, [timeNow, timeDur])
      const statusNode = h('div', { class: 'player-status', text: '' })
      refs.progressFill = progressFill
      refs.bufferedFill = bufferedFill
      refs.timeNow = timeNow
      refs.timeDur = timeDur
      refs.status = statusNode
      refs.progressBar = progressBar

      nodes.push(progressBar)
      nodes.push(timeRow)
      nodes.push(statusNode)

      const playBtn = h(
        'button',
        focusable('player-play', {
          type: 'button',
          class: 'ctrl-btn ctrl-main',
          text: '播放',
          onClick: function () {
            player.toggle()
          },
        })
      )
      refs.playBtn = playBtn
      const controls = h('div', { class: 'player-controls' }, [
        h(
          'button',
          focusable('player-prev', {
            type: 'button',
            class: 'ctrl-btn',
            text: '上一首',
            onClick: function () {
              player.prev()
            },
          })
        ),
        playBtn,
        h(
          'button',
          focusable('player-next', {
            type: 'button',
            class: 'ctrl-btn',
            text: '下一首',
            onClick: function () {
              player.next(false)
            },
          })
        ),
      ])
      nodes.push(controls)
    } else {
      const queueNodes = []
      queueNodes.push(
        h('div', {
          class: 'queue-now',
          text: '当前：' + track.title + ' - ' + track.artist,
        })
      )
      for (let i = 0; i < snap.queue.length; i++) {
        const t = snap.queue[i]
        queueNodes.push(
          h(
            'button',
            focusable('player-q-' + i, {
              type: 'button',
              class: 'queue-item' + (i === snap.index ? ' active' : ''),
              onClick: (function (idx) {
                return function () {
                  jumpQueue(idx)
                }
              })(i),
            }),
            [
              h('span', {
                class: 'queue-index',
                text: i === snap.index ? '♪' : String(i + 1),
              }),
              h('span', { class: 'queue-meta' }, [
                h('span', { class: 'queue-title', text: t.title }),
                h('span', { class: 'queue-artist', text: t.artist }),
              ]),
            ]
          )
        )
      }
      nodes.push(h('div', { class: 'queue-list' }, queueNodes))
    }

    const favBtn = h(
      'button',
      focusable('player-fav', {
        type: 'button',
        class: 'pill-btn' + (snap.favorite ? ' active' : ''),
        text: snap.favorite ? '♥ 收藏' : '♡ 收藏',
        onClick: toggleFavorite,
      })
    )
    refs.favBtn = favBtn
    const queueBtn = h(
      'button',
      focusable('player-queue', {
        type: 'button',
        class: 'pill-btn',
        text: queueOpen ? '收起队列' : '队列',
        onClick: toggleQueue,
      })
    )
    refs.queueBtn = queueBtn
    const pills = h('div', { class: 'player-pills' }, [
      favBtn,
      h(
        'button',
        focusable('player-back10', {
          type: 'button',
          class: 'pill-btn',
          text: '-10s',
          onClick: function () {
            if (queueOpen) return
            if (!player.seekBy(-10)) app.toast('只能跳到已缓冲的位置')
          },
        })
      ),
      h(
        'button',
        focusable('player-fwd10', {
          type: 'button',
          class: 'pill-btn',
          text: '+10s',
          onClick: function () {
            if (queueOpen) return
            if (!player.seekBy(10)) app.toast('只能跳到已缓冲的位置')
          },
        })
      ),
      queueBtn,
    ])
    nodes.push(pills)

    container.appendChild(h('div', { class: 'player-view' }, nodes))
    updateDynamic(snap)
    app.refreshFocus(focusKey || 'player-play')
    app.updateSoftkeys()
  }

  function updateDynamic(snap) {
    const track = snap.current
    if (!track || !refs.title) return
    setText(refs.title, track.title)
    setText(refs.artist, track.artist)
    const dur = snap.duration || track.duration || 0
    const rawPos = snap.position || 0
    const pos =
      dur > 0
        ? Math.max(0, Math.min(dur, rawPos))
        : Math.max(0, rawPos)
    const rawBuffered = snap.buffered || 0
    const buf = Math.max(
      pos,
      Math.min(dur > 0 ? dur : rawBuffered, rawBuffered)
    )
    if (refs.progressFill) {
      refs.progressFill.style.width =
        (dur > 0 ? Math.min(100, (pos / dur) * 100) : 0) + '%'
    }
    if (refs.bufferedFill) {
      refs.bufferedFill.style.width =
        (dur > 0 ? Math.min(100, (buf / dur) * 100) : 0) + '%'
    }
    setText(refs.timeNow, formatDuration(pos))
    setText(refs.timeDur, formatDuration(dur))
    if (refs.status) {
      setText(refs.status, statusTextOf(snap))
      refs.status.className =
        'player-status' + (snap.status === 'error' ? ' error' : '')
    }
    if (refs.playBtn) {
      setText(
        refs.playBtn,
        snap.status === 'playing'
          ? '暂停'
          : snap.status === 'loading'
            ? '取消'
            : '播放'
      )
      if (snap.status === 'playing') refs.playBtn.classList.add('playing')
      else refs.playBtn.classList.remove('playing')
    }
    if (refs.favBtn) {
      setText(refs.favBtn, snap.favorite ? '♥ 收藏' : '♡ 收藏')
      if (snap.favorite) refs.favBtn.classList.add('active')
      else refs.favBtn.classList.remove('active')
    }
    if (refs.queueBtn) {
      setText(refs.queueBtn, queueOpen ? '收起队列' : '队列')
    }
    setText(refs.quality, QUALITY_LABELS[snap.quality] || '')
  }

  return {
    mount: function (node) {
      container = node
      queueOpen = false
      renderedFullKey = ''
      unsubPlayer = player.subscribe(handleSnapshot)
      unsubLibrary = library.subscribe(function () {
        handleSnapshot(player.getSnapshot())
      })
      render(player.getSnapshot(), 'player-play')
    },
    unmount: function () {
      if (unsubPlayer) unsubPlayer()
      if (unsubLibrary) unsubLibrary()
      unsubPlayer = null
      unsubLibrary = null
      container = null
      refs = {}
      renderedFullKey = ''
      queueOpen = false
    },
    getInitialFocusKey: function () {
      return 'player-play'
    },
    getSoftkeys: function () {
      const snap = player.getSnapshot()
      return {
        left: snap.current && snap.favorite ? '已收藏' : '收藏',
        center: QUALITY_LABELS[snap.quality] || '',
        right: '返回',
      }
    },
    softLeft: function () {
      toggleFavorite()
    },
  }
}
