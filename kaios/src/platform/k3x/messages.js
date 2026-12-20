/**
 * System messages for KaiOS 3.x / 4.0.
 *
 * Gecko 84 routes system messages (alarm, push, telephony, ...) through the
 * Service Worker:
 *   - register '/sw.js' (classic script, see sw.js)
 *   - wait for navigator.serviceWorker.ready
 *   - reg.systemMessageManager.subscribe(name)
 * The worker receives `systemmessage` events and forwards them to every
 * window client as `{ type: 'systemmessage', name, data }`; on() listens for
 * those messages on navigator.serviceWorker. Everything is feature-detected
 * inside functions so importing in Node never touches navigator/window.
 */

const SW_READY_TIMEOUT = 3000

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getNavigator() {
  const win = getWindow()
  if (win && win.navigator) return win.navigator
  if (typeof navigator !== 'undefined' && navigator) return navigator
  return null
}

function getServiceWorkerContainer() {
  const nav = getNavigator()
  if (nav && nav.serviceWorker) return nav.serviceWorker
  return null
}

function isThenable(value) {
  return (
    !!value &&
    (typeof value === 'object' || typeof value === 'function') &&
    typeof value.then === 'function'
  )
}

function withTimeout(promise, ms, fallback) {
  return new Promise((resolve) => {
    let settled = false
    const timer = setTimeout(() => {
      if (settled) return
      settled = true
      resolve(fallback)
    }, ms)
    Promise.resolve(promise).then(
      (value) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        resolve(value)
      },
      () => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        resolve(fallback)
      }
    )
  })
}

async function subscribe(name) {
  if (!name) return false
  const container = getServiceWorkerContainer()
  if (!container) return false
  try {
    if (typeof container.register === 'function') {
      const registration = container.register('/sw.js')
      if (isThenable(registration)) await registration
    }
  } catch (e) {
    return false
  }
  if (!container.ready) return false
  const registration = await withTimeout(container.ready, SW_READY_TIMEOUT, null)
  if (!registration) return false
  const manager = registration.systemMessageManager || container.systemMessageManager
  if (!manager || typeof manager.subscribe !== 'function') return false
  try {
    const result = manager.subscribe(name)
    if (isThenable(result)) await withTimeout(result, SW_READY_TIMEOUT, undefined)
    return true
  } catch (e) {
    return false
  }
}

function on(name, handler) {
  const noop = () => {}
  const fireSubscribe = () => {
    try {
      const pending = subscribe(name)
      if (pending && typeof pending.catch === 'function') pending.catch(noop)
    } catch (e) {}
  }
  if (!name || typeof handler !== 'function') {
    fireSubscribe()
    return () => {}
  }
  const container = getServiceWorkerContainer()
  if (!container || typeof container.addEventListener !== 'function') {
    fireSubscribe()
    return () => {}
  }

  let cleaned = false
  const listener = (event) => {
    if (cleaned) return
    // ServiceWorker 'message' events carry the payload in event.data; tests
    // (and some bridges) may hand us the payload object directly instead.
    let message = event
    if (event && event.type !== 'systemmessage' && event.data !== undefined) {
      message = event.data
    }
    if (!message || typeof message !== 'object') return
    if (message.type !== 'systemmessage') return
    if (String(message.name) !== String(name)) return
    try {
      handler(message.data)
    } catch (e) {
      // listener errors must not break the service worker message channel
    }
  }

  try {
    container.addEventListener('message', listener)
  } catch (e) {
    fireSubscribe()
    return () => {}
  }
  // Ask the worker to subscribe for this message; the registration may be
  // slow or require an already active worker, so do not block on().
  fireSubscribe()

  return () => {
    if (cleaned) return
    cleaned = true
    try {
      if (typeof container.removeEventListener === 'function') {
        container.removeEventListener('message', listener)
      }
    } catch (e) {}
  }
}

export const systemMessages = { on, subscribe }

export default systemMessages
