/**
 * 曲目列表行与封面的可复用渲染。
 */

import { h, focusable } from '../dom.js'
import { resolveCover } from '../../core/covers.js'
import { formatDuration, thumbUrl, errorMessage } from '../../core/format.js'

export function createCover(url, className) {
  const placeholder = h('span', {
    class: 'cover-placeholder',
    text: '♪',
  })
  const img = h('img', {
    class: 'cover-img',
    alt: '',
    'aria-hidden': 'true',
  })
  const wrap = h(
    'span',
    { class: 'cover ' + (className || '') },
    [placeholder, img]
  )
  if (url) {
    resolveCover(url).then(function (resolved) {
      if (!resolved) return
      img.onload = function () {
        img.classList.add('loaded')
      }
      img.onerror = function () {
        img.classList.remove('loaded')
      }
      img.src = resolved
    })
  }
  return wrap
}

export function createTrackRow(track, keyPrefix, index, onSelect, tag) {
  const durationText = track.duration > 0 ? formatDuration(track.duration) : ''
  const key =
    keyPrefix +
    '-track-' +
    (track.bvid || track.id || 'i' + index) +
    (tag ? '-' + tag : '')
  const titleNode = h('div', { class: 'track-title', text: track.title || '未知' })
  const subNode = h('div', {
    class: 'track-sub',
    text: (track.artist || '未知') + (durationText ? ' · ' + durationText : ''),
  })
  return h(
    'button',
    focusable(key, {
      type: 'button',
      class: 'track-item',
      onClick: function () {
        onSelect(track, index)
      },
    }),
    [
      createCover(track.cover, 'cover-sm'),
      h('div', { class: 'track-meta' }, [titleNode, subNode]),
    ]
  )
}

export function errorText(e) {
  return errorMessage(e)
}

export function normalizeListHint(prefix, tracks, onPlayTrack) {
  const nodes = []
  for (let i = 0; i < tracks.length; i++) {
    nodes.push(
      createTrackRow(tracks[i], prefix, i, function (track) {
        onPlayTrack(track, i)
      })
    )
  }
  return nodes
}

export { thumbUrl }
