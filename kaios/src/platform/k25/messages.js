/**
 * System messages for KaiOS 2.5 (Gecko 48).
 *
 * A packaged 2.5 app subscribes to Gecko system messages (alarm, push,
 * telephony, ...) with `navigator.mozSetMessageHandler(name, handler)`.
 * Passing `null` as the handler clears the registration. The API only exists
 * in privileged apps; when absent every call silently degrades to a no-op so
 * the same UI works in browser/Node tests.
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

function getMessageHandlerSetter() {
  const nav = getNavigator()
  if (nav && typeof nav.mozSetMessageHandler === 'function') return nav.mozSetMessageHandler.bind(nav)
  return null
}

// Track which names currently have a live handler so subscribe() never
// overwrites a real handler registered through on() with its no-op handler.
const activeHandlers = new Map()
const subscribedNames = new Set()

function noop() {}

function on(name, handler) {
  if (!name || typeof handler !== 'function') return () => {}
  const setHandler = getMessageHandlerSetter()
  if (!setHandler) return () => {}
  try {
    setHandler(name, handler)
  } catch (e) {
    return () => {}
  }
  activeHandlers.set(name, handler)
  subscribedNames.add(name)

  let cleaned = false
  return () => {
    if (cleaned) return
    cleaned = true
    if (activeHandlers.get(name) !== handler) return
    activeHandlers.delete(name)
    subscribedNames.delete(name)
    try {
      const current = getMessageHandlerSetter()
      if (current) current(name, null)
    } catch (e) {
      // unregistering after teardown can throw; ignore
    }
  }
}

async function subscribe(name) {
  if (!name) return false
  const setHandler = getMessageHandlerSetter()
  if (!setHandler) return false
  if (subscribedNames.has(name)) return true
  try {
    setHandler(name, noop)
    subscribedNames.add(name)
    return true
  } catch (e) {
    return false
  }
}

export const systemMessages = { on, subscribe }

export default systemMessages
