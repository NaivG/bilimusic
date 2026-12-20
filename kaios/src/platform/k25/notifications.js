/**
 * Notifications for KaiOS 2.5 packaged apps.
 *
 * Gecko 48 exposes the standard Notification constructor to privileged
 * packaged apps. Permission can be denied by the user or the constructor may
 * be missing (desktop browser / Node), so show() catches everything and
 * returns a boolean instead of throwing.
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
    // 'default' is worth attempting (privileged packaged apps are usually
    // granted automatically); only an explicit 'denied' is a hard stop.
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
