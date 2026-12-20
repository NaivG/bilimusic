/**
 * Notifications for KaiOS 3.x / 4.0.
 *
 * Same Notification constructor as 2.5. If the global Notification is missing
 * (e.g. only a service worker context is available) we simply return false
 * instead of trying to throw or silently registering a worker; callers can
 * still use system messages / in-app UI.
 */

const DEFAULT_ICON = '/icons/icon112.png'

function getNotificationCtor() {
  if (typeof Notification !== 'undefined' && typeof Notification === 'function') return Notification
  const win = typeof window !== 'undefined' ? window : null
  if (win && typeof win.Notification === 'function') return win.Notification
  return null
}

function show(title, options) {
  try {
    const Ctor = getNotificationCtor()
    if (!Ctor) return false
    if (Ctor.permission === 'denied') return false
    const opts = Object.assign({}, options || {})
    if (!opts.icon) opts.icon = DEFAULT_ICON
    // eslint-disable-next-line no-new
    new Ctor(title === undefined || title === null ? '' : String(title), opts)
    return true
  } catch (e) {
    return false
  }
}

export const notifications = { show }

export default notifications
