/**
 * KaiOS 3.x / 4.0 audio channels (Gecko 84+ b2g Audio Channel API).
 *
 * Gecko 84 moved the old navigator.mozAudioChannelManager under
 * `navigator.b2g.audioChannelManager`. Marking the media element with
 * `mozAudioChannelType = 'content'` keeps playback alive in the background;
 * the hardware volume keys are bound to the content channel through
 * `volumeControlChannel = 'content'`, and interruptions arrive as
 * `mozinterruptbegin` / `mozinterruptend` events on the media element.
 *
 * On 3.x the system volume HUD lives behind the API daemon's
 * AudioVolumeManager (see daemon.js): there is no navigator.volumeManager, so
 * volumeUp/Down/Show return a Promise<boolean> and resolve false when the
 * daemon or permission is unavailable.
 */

import { requestVolume } from './daemon.js'

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getNavigator() {
  const win = getWindow()
  if (win && win.navigator) return win.navigator
  if (typeof navigator !== 'undefined' && navigator) return navigator
  return null
}

function getAudioChannelManager() {
  const nav = getNavigator()
  const b2g = nav && nav.b2g
  const mgr = b2g && b2g.audioChannelManager
  return mgr || null
}

/** Tag the media element with the content channel for background playback. */
function attach(media) {
  if (!media) return
  try {
    media.mozAudioChannelType = 'content'
  } catch (e) {
    // read-only element or non-Gecko media stub
  }
}

/**
 * Route hardware volume keys to `channel` (default "content").
 * Returns whether the assignment took effect.
 */
function setVolumeControlChannel(channel) {
  const name = channel || 'content'
  const mgr = getAudioChannelManager()
  if (!mgr) return false
  try {
    mgr.volumeControlChannel = name
    if (mgr.volumeControlChannel == null) return true
    return mgr.volumeControlChannel === name
  } catch (e) {
    return false
  }
}

function isHeadphonesConnected() {
  const mgr = getAudioChannelManager()
  if (!mgr) return false
  try {
    return mgr.headphones === true
  } catch (e) {
    return false
  }
}

/**
 * Subscribe to headphone plug/unplug. Prefers addEventListener and falls back
 * to the `onheadphoneschange` handler slot when the manager lacks it.
 */
function onHeadphonesChange(listener) {
  if (typeof listener !== 'function') return () => {}
  const mgr = getAudioChannelManager()
  if (!mgr) return () => {}
  const handler = (event) => {
    let connected
    try {
      connected = typeof mgr.headphones === 'boolean'
        ? mgr.headphones
        : !!(event && event.headphones)
    } catch (e) {
      connected = !!(event && event.headphones)
    }
    try {
      listener(connected)
    } catch (e) {}
  }
  if (typeof mgr.addEventListener === 'function') {
    try {
      mgr.addEventListener('headphoneschange', handler)
    } catch (e) {
      return () => {}
    }
    return () => {
      try {
        if (typeof mgr.removeEventListener === 'function') {
          mgr.removeEventListener('headphoneschange', handler)
        }
      } catch (e) {}
    }
  }
  try {
    const previous = mgr.onheadphoneschange
    mgr.onheadphoneschange = handler
    return () => {
      try {
        if (mgr.onheadphoneschange === handler) mgr.onheadphoneschange = previous || null
      } catch (e) {}
    }
  } catch (e) {
    return () => {}
  }
}

/**
 * Listen for audio-channel interruption on a media element.
 * listener(true) = preempted (pause), listener(false) = interruption ended.
 */
function onInterrupt(media, listener) {
  if (!media || typeof media.addEventListener !== 'function' || typeof listener !== 'function') {
    return () => {}
  }
  const onBegin = () => {
    try {
      listener(true)
    } catch (e) {}
  }
  const onEnd = () => {
    try {
      listener(false)
    } catch (e) {}
  }
  try {
    media.addEventListener('mozinterruptbegin', onBegin)
    media.addEventListener('mozinterruptend', onEnd)
  } catch (e) {
    return () => {}
  }
  return () => {
    try {
      if (typeof media.removeEventListener === 'function') {
        media.removeEventListener('mozinterruptbegin', onBegin)
        media.removeEventListener('mozinterruptend', onEnd)
      }
    } catch (e) {}
  }
}

function volumeUp() {
  return requestVolume('up')
}

function volumeDown() {
  return requestVolume('down')
}

function volumeShow() {
  return requestVolume('show')
}

export const audioChannel = {
  attach,
  setVolumeControlChannel,
  isHeadphonesConnected,
  onHeadphonesChange,
  onInterrupt,
  volumeUp,
  volumeDown,
  volumeShow,
}

export default audioChannel
