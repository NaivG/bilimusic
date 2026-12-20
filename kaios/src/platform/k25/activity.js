/**
 * KaiOS 2.5 Web Activities (MozActivity).
 *
 * A packaged Gecko 48 app opens other apps (browser, settings panels, share
 * targets) through the privileged `MozActivity` constructor. Each call returns
 * a DOMRequest: `onsuccess` carries `req.result`, `onerror` carries `req.error`.
 *
 * When `MozActivity` is missing (desktop browser testing / stripped build) we
 * degrade gracefully: openUrl falls back to window.open / location.href while
 * generic activities reject so callers can show a friendly message.
 */

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getMozActivity() {
  const win = getWindow()
  if (win && typeof win.MozActivity === 'function') return win.MozActivity
  if (typeof MozActivity !== 'undefined' && typeof MozActivity === 'function') return MozActivity
  return null
}

function activityError(error, fallbackMessage) {
  const name = error && error.name ? String(error.name) : 'ActivityError'
  const message = error && error.message ? String(error.message) : fallbackMessage || name
  const err = new Error(message)
  if (name) err.name = name
  return err
}

function runActivity(Ctor, payload) {
  return new Promise((resolve, reject) => {
    let req
    try {
      req = new Ctor(payload)
    } catch (e) {
      reject(activityError(e, 'Failed to start activity'))
      return
    }
    // Some mocks/tests return a thenable directly; real DOMRequests are not.
    if (req && typeof req.then === 'function') {
      try {
        req.then((value) => resolve(value), (e) => reject(activityError(e, 'Activity failed')))
      } catch (e) {
        reject(activityError(e, 'Activity failed'))
      }
      return
    }
    if (!req || (typeof req !== 'object' && typeof req !== 'function')) {
      resolve(undefined)
      return
    }
    let settled = false
    const finish = (ok) => {
      if (settled) return
      settled = true
      if (ok) resolve(req.result)
      else reject(activityError(req.error, 'Activity failed'))
    }
    try {
      req.onsuccess = () => finish(true)
      req.onerror = () => finish(false)
    } catch (e) {
      if (!settled) {
        settled = true
        reject(activityError(e, 'Activity failed'))
      }
    }
  })
}

/** Start an arbitrary Web Activity by name. */
export function openActivity(name, data) {
  const Ctor = getMozActivity()
  if (!Ctor) return Promise.reject(new Error('MozActivity is not available'))
  return runActivity(Ctor, { name, data: data || {} })
}

/** Open a URL in the system browser. Resolves even when only a fallback ran. */
export function openUrl(url) {
  const Ctor = getMozActivity()
  if (Ctor) {
    return runActivity(Ctor, {
      name: 'view',
      data: { type: 'url', url },
    }).then(() => undefined)
  }
  // Fallback: no Web Activity API. Prefer a new window, then same-window nav.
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
