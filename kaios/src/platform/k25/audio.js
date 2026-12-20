/**
 * KaiOS 2.5 audio channels (Gecko 48 b2g Audio Channel API).
 *
 * Why this exists: Gecko 48 pauses media elements that use the default
 * "normal" audio channel as soon as the app is sent to the background. An app
 * holding the `audio-channel-content` permission can mark its media element
 * with `mozAudioChannelType = 'content'`; the content channel keeps playing
 * in the background and receives `mozinterruptbegin` / `mozinterruptend`
 * events when a phone call, alarm or another content app preempts it.
 *
 * The volume rocker is routed to the content channel through
 * `navigator.mozAudioChannelManager.volumeControlChannel`, and the system
 * volume HUD is driven by `navigator.volumeManager` (privileged `volume` API).
 * Every call is feature-detected and returns a safe fallback boolean/no-op when
 * the app lacks the permission or runs outside Gecko.
 */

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
  const mgr = nav && nav.mozAudioChannelManager
  return mgr || null
}

function getVolumeManager() {
  const nav = getNavigator()
  const mgr = nav && nav.volumeManager
  return mgr || null
}

/** Tag the media element with the content channel so background playback is allowed. */
function attach(media) {
  if (!media) return
  try {
    media.mozAudioChannelType = 'content'
  } catch (e) {
    // read-only element or non-Gecko media stub: nothing else to do
  }
}

/**
 * Route hardware volume keys to `channel` (default "content").
 * Returns whether the assignment took effect; false means the caller should
 * fall back to adjusting media.volume itself.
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
 * Subscribe to headphone plug/unplug. Uses addEventListener when the manager
 * exposes it and falls back to the `onheadphoneschange` event handler slot.
 * Returns an idempotent cleanup function.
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
    } catch (e) {
      // listener errors must not break the event dispatcher
    }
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
      } catch (e) {
        // ignore cleanup failures
      }
    }
  }
  try {
    const previous = mgr.onheadphoneschange
    mgr.onheadphoneschange = handler
    return () => {
      try {
        if (mgr.onheadphoneschange === handler) mgr.onheadphoneschange = previous || null
      } catch (e) {
        // ignore cleanup failures
      }
    }
  } catch (e) {
    return () => {}
  }
}

/**
 * Listen for audio-channel interruption on a media element.
 * listener(true) = another channel preempted us (pause), listener(false) =
 * interruption ended (may resume).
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

/** Trigger a system volume HUD action through navigator.volumeManager. */
function requestVolume(method) {
  const mgr = getVolumeManager()
  if (!mgr || typeof mgr[method] !== 'function') return false
  try {
    const result = mgr[method]()
    return result === false ? false : true
  } catch (e) {
    return false
  }
}

function volumeUp() {
  return requestVolume('requestUp')
}

function volumeDown() {
  return requestVolume('requestDown')
}

function volumeShow() {
  return requestVolume('requestShow')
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
