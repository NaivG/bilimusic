/**
 * BiliMusic KaiOS 3.x / 4.0 Service Worker (classic script, Gecko 84+).
 *
 * System messages on KaiOS 3.x are delivered to the Service Worker as
 * `systemmessage` events (with `event.name` and `event.data`). This worker
 * resolves the payload and rebroadcasts it to every controlled/uncontrolled
 * window client as `{ type: 'systemmessage', name, data }`, which is what
 * platform/k3x/messages.js listens for. It also keeps install/activate lean
 * (no asset precache, to stay small on KaiOS storage) and handles
 * notification clicks and optional push payloads.
 *
 * Standalone by design: no imports, works as a classic worker script.
 */

function wait(event, task) {
  try {
    if (event && typeof event.waitUntil === 'function') event.waitUntil(task)
  } catch (e) {}
  return task
}

async function resolveSystemMessageData(event) {
  let raw
  if (event && event.data !== undefined) raw = event.data
  else if (event && event.message && event.message.data !== undefined) raw = event.message.data
  if (raw === undefined || raw === null) return null
  if (typeof raw === 'object' && typeof raw.json === 'function') {
    try {
      const parsed = await raw.json()
      return parsed === undefined ? null : parsed
    } catch (e) {
      return null
    }
  }
  if (typeof raw === 'object' && typeof raw.text === 'function' && typeof raw.json !== 'function') {
    // Some builds hand over a Response-like body without json(); try text.
    try {
      const text = await raw.text()
      if (typeof text === 'string') {
        try {
          return JSON.parse(text)
        } catch (e) {
          return text
        }
      }
      return null
    } catch (e) {
      return null
    }
  }
  return raw
}

function resolveSystemMessageName(event) {
  if (event && event.name !== undefined && event.name !== null) return String(event.name)
  if (event && event.message && event.message.name !== undefined && event.message.name !== null) {
    return String(event.message.name)
  }
  return ''
}

async function broadcastSystemMessage(event) {
  try {
    const name = resolveSystemMessageName(event)
    const data = await resolveSystemMessageData(event)
    const clientsApi = self.clients
    if (!clientsApi || typeof clientsApi.matchAll !== 'function') return
    const list = await clientsApi.matchAll({ includeUncontrolled: true, type: 'window' })
    if (!list) return
    for (let i = 0; i < list.length; i++) {
      const client = list[i]
      if (!client || typeof client.postMessage !== 'function') continue
      try {
        client.postMessage({ type: 'systemmessage', name, data })
      } catch (e) {}
    }
  } catch (e) {
    // A failing system message must never tear down the worker.
  }
}

self.addEventListener('install', (event) => {
  return wait(event, Promise.resolve(self.skipWaiting ? self.skipWaiting() : undefined))
})

self.addEventListener('activate', (event) => {
  return wait(event, Promise.resolve(self.clients && self.clients.claim ? self.clients.claim() : undefined))
})

self.addEventListener('systemmessage', (event) => {
  return wait(event, broadcastSystemMessage(event))
})

self.addEventListener('notificationclick', (event) => {
  const task = (async () => {
    try {
      const notification = event && event.notification
      if (notification && typeof notification.close === 'function') {
        try {
          notification.close()
        } catch (e) {}
      }
      const clientsApi = self.clients
      if (!clientsApi || typeof clientsApi.matchAll !== 'function') return
      const list = await clientsApi.matchAll({ includeUncontrolled: true, type: 'window' })
      if (list && list.length) {
        for (let i = 0; i < list.length; i++) {
          const client = list[i]
          if (client && typeof client.focus === 'function') {
            try {
              const pending = client.focus()
              const focused = pending && typeof pending.then === 'function' ? await pending : pending
              if (focused !== null) return
            } catch (e) {}
          }
        }
      }
      if (typeof clientsApi.openWindow === 'function') {
        try {
          await clientsApi.openWindow('/')
        } catch (e) {}
      }
    } catch (e) {}
  })()
  return wait(event, task)
})

self.addEventListener('push', (event) => {
  let task
  try {
    const raw = event && event.data
    let payload = null
    if (raw) {
      if (typeof raw.json === 'function') payload = raw.json()
      else if (typeof raw.text === 'function') payload = raw.text()
      else payload = raw
    }
    task = Promise.resolve(payload)
      .then((value) => {
        let obj = value
        if (typeof obj === 'string') {
          try {
            obj = JSON.parse(obj)
          } catch (e) {
            obj = null
          }
        }
        if (!obj || typeof obj !== 'object') return
        const nested = obj.notification && typeof obj.notification === 'object' ? obj.notification : null
        const title = obj.title || (nested && nested.title) || ''
        const body = obj.body || (nested && nested.body) || ''
        if (!title && !body) return
        const registration = self.registration
        if (!registration || typeof registration.showNotification !== 'function') return
        const options = {}
        if (body) options.body = body
        if (obj.icon) options.icon = obj.icon
        return registration.showNotification(String(title || 'BiliMusic'), options)
      })
      .catch(() => {})
  } catch (e) {
    return
  }
  return wait(event, task)
})
