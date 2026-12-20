/**
 * KaiOS 3.x / 4.0 Web Activities.
 *
 * Gecko 84+ replaced the old MozActivity DOMRequest constructor with the
 * standard-ish `WebActivity` class:
 *
 *   const activity = new WebActivity('view', { type: 'url', url })
 *   activity.start().then((result) => ...)
 *
 * If WebActivity is missing (desktop browser / Node) openUrl falls back to
 * window.open / location.href and generic activities reject so callers can
 * report that the action is unsupported.
 */

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getWebActivity() {
  const win = getWindow()
  if (win && typeof win.WebActivity === 'function') return win.WebActivity
  if (typeof WebActivity !== 'undefined' && typeof WebActivity === 'function') return WebActivity
  return null
}

/** Start an arbitrary Web Activity by name; resolves with its result. */
export function openActivity(name, data) {
  return new Promise((resolve, reject) => {
    const Ctor = getWebActivity()
    if (!Ctor) {
      reject(new Error('WebActivity is not available'))
      return
    }
    let activity
    try {
      activity = new Ctor(name, data || {})
    } catch (e) {
      reject(e instanceof Error ? e : new Error(String(e)))
      return
    }
    if (!activity || typeof activity.start !== 'function') {
      reject(new Error('WebActivity.start is not available'))
      return
    }
    let pending
    try {
      pending = activity.start()
    } catch (e) {
      reject(e instanceof Error ? e : new Error(String(e)))
      return
    }
    Promise.resolve(pending).then(resolve, (e) => {
      reject(e instanceof Error ? e : new Error(e && e.message ? e.message : String(e)))
    })
  })
}

/** Open a URL in the system browser. Resolves even when only a fallback ran. */
export function openUrl(url) {
  const Ctor = getWebActivity()
  if (Ctor) {
    return openActivity('view', { type: 'url', url }).then(() => undefined)
  }
  try {
    const win = getWindow()
    if (win && typeof win.open === 'function') {
      win.open(url, '_blank')
      return Promise.resolve()
    }
  } catch (e) {
    // ignore and try location below
  }
  try {
    if (typeof location !== 'undefined' && location) location.href = url
  } catch (e) {
    // no navigable context (e.g. Node tests): still resolve as a no-op
  }
  return Promise.resolve()
}

/** Open a system settings section (e.g. "volume") via the configure activity. */
export function configureDevice(section) {
  return openActivity('configure', { target: 'device', section }).then(() => undefined)
}

export default { openUrl, openActivity, configureDevice }
