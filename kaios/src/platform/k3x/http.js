/**
 * KaiOS 3.x / 4.0 HTTP transport (Gecko 84+).
 *
 * Signed KaiOS 3.x apps still ship the old privileged System XHR
 * (`new XMLHttpRequest({ mozSystem: true })` + `systemXHR` permission). When
 * the probe confirms it, we prefer XHR because it can send Referer / Origin /
 * User-Agent / Cookie headers (Bilibili CDNs require Referer) and behaves like
 * the 2.5 path. When System XHR is unavailable (desktop browser, unsigned
 * build, some 4.0 builds) we fall back to `fetch` with `credentials: 'include'`
 * and drop forbidden headers that browser fetch refuses to transmit.
 *
 * The module returns raw bytes/text only; transport failures use
 * err.name = 'TimeoutError' (isTimeout = true) | 'AbortError' | 'NetworkError'.
 */

const DEFAULT_TIMEOUT = 15000

const FORBIDDEN_FETCH_HEADERS = {
  cookie: true,
  referer: true,
  origin: true,
  'user-agent': true,
  host: true,
  'content-length': true,
  connection: true,
  'accept-encoding': true,
}

function makeError(name, message) {
  const err = new Error(message || name)
  err.name = name
  if (name === 'TimeoutError') err.isTimeout = true
  return err
}

function getWindow() {
  return typeof window !== 'undefined' ? window : null
}

function getXhrCtor() {
  const win = getWindow()
  if (win && typeof win.XMLHttpRequest === 'function') return win.XMLHttpRequest
  if (typeof XMLHttpRequest !== 'undefined' && typeof XMLHttpRequest === 'function') return XMLHttpRequest
  return null
}

function getFetch() {
  const win = getWindow()
  if (win && typeof win.fetch === 'function') return (url, init) => win.fetch(url, init)
  if (typeof fetch === 'function') return (url, init) => fetch(url, init)
  return null
}

function getAbortControllerCtor() {
  const win = getWindow()
  if (win && typeof win.AbortController === 'function') return win.AbortController
  if (typeof AbortController !== 'undefined' && typeof AbortController === 'function') return AbortController
  return null
}

function normalizeTimeout(value) {
  if (value === undefined || value === null) return DEFAULT_TIMEOUT
  const n = Number(value)
  if (!isFinite(n) || n < 0) return DEFAULT_TIMEOUT
  return n
}

function normalizeResponseType(value) {
  const rt = String(value || 'text').toLowerCase()
  if (rt === 'blob' || rt === 'arraybuffer') return rt
  return 'text'
}

function parseResponseHeaders(raw) {
  const out = {}
  if (typeof raw !== 'string' || !raw) return out
  const lines = raw.split(/\r?\n/)
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    const idx = line.indexOf(':')
    if (idx <= 0) continue
    const key = line.slice(0, idx).trim().toLowerCase()
    const value = line.slice(idx + 1).trim()
    if (!key) continue
    if (out[key] !== undefined) out[key] = out[key] + ', ' + value
    else out[key] = value
  }
  return out
}

function headersToObject(headers) {
  const out = {}
  if (!headers) return out
  try {
    if (typeof headers.forEach === 'function') {
      headers.forEach((value, key) => {
        out[String(key).toLowerCase()] = String(value)
      })
      return out
    }
    if (typeof headers.entries === 'function') {
      const iter = headers.entries()
      let step = iter.next()
      while (!step.done) {
        const pair = step.value
        if (pair && pair.length >= 2) out[String(pair[0]).toLowerCase()] = String(pair[1])
        step = iter.next()
      }
      return out
    }
    if (typeof headers === 'object') {
      const keys = Object.keys(headers)
      for (let i = 0; i < keys.length; i++) {
        out[String(keys[i]).toLowerCase()] = String(headers[keys[i]])
      }
    }
  } catch (e) {
    return out
  }
  return out
}

function filterFetchHeaders(headers) {
  const out = {}
  if (!headers || typeof headers !== 'object') return out
  const names = Object.keys(headers)
  for (let i = 0; i < names.length; i++) {
    const name = names[i]
    if (FORBIDDEN_FETCH_HEADERS[String(name).toLowerCase()]) continue
    const value = headers[name]
    if (value === undefined || value === null) continue
    out[name] = String(value)
  }
  return out
}

function toUint8Array(value) {
  if (!value) return null
  if (typeof Uint8Array !== 'undefined' && value instanceof Uint8Array) return value
  if (typeof ArrayBuffer !== 'undefined' && value instanceof ArrayBuffer) return new Uint8Array(value)
  if (typeof ArrayBuffer !== 'undefined' && typeof ArrayBuffer.isView === 'function' && ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer, value.byteOffset || 0, value.byteLength || 0)
  }
  if (typeof value === 'string') {
    const out = new Uint8Array(value.length)
    for (let i = 0; i < value.length; i++) out[i] = value.charCodeAt(i) & 0xff
    return out
  }
  try {
    return new Uint8Array(value)
  } catch (e) {
    return null
  }
}

function concatChunks(chunks, loaded) {
  const out = new Uint8Array(loaded)
  let offset = 0
  for (let i = 0; i < chunks.length; i++) {
    out.set(chunks[i], offset)
    offset += chunks[i].byteLength
  }
  return out.buffer
}

async function readBodyWithProgress(body, headers, onProgress, setReader, isSettled) {
  const reader = body.getReader()
  if (typeof setReader === 'function') setReader(reader)
  const chunks = []
  let loaded = 0
  let total = 0
  const len = headers['content-length']
  if (len !== undefined && len !== null && len !== '') {
    const n = Number(len)
    if (isFinite(n) && n > 0) total = n
  }
  while (true) {
    const step = await reader.read()
    if (!step || step.done) break
    const chunk = toUint8Array(step.value)
    if (chunk && chunk.byteLength > 0) {
      chunks.push(chunk)
      loaded += chunk.byteLength
      if (!isSettled()) {
        try {
          onProgress(loaded, total)
        } catch (e) {}
      }
    }
  }
  return concatChunks(chunks, loaded)
}

function requestViaFetch(options) {
  return new Promise((resolve, reject) => {
    const opts = options || {}
    const signal = opts.signal || null
    if (signal && signal.aborted) {
      reject(makeError('AbortError', 'Request aborted'))
      return
    }
    const fetchFn = getFetch()
    if (!fetchFn) {
      reject(makeError('NetworkError', 'fetch is not available'))
      return
    }

    const method = String(opts.method || 'GET').toUpperCase()
    const rt = normalizeResponseType(opts.responseType)
    const onProgress = typeof opts.onProgress === 'function' ? opts.onProgress : null
    const timeout = normalizeTimeout(opts.timeout)
    const Controller = getAbortControllerCtor()
    let controller = null
    if (Controller) {
      try {
        controller = new Controller()
      } catch (e) {
        controller = null
      }
    }

    let settled = false
    let timer = null
    let removeCancel = null
    let activeReader = null

    const cleanup = () => {
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      if (removeCancel) {
        try {
          removeCancel()
        } catch (e) {}
        removeCancel = null
      }
    }

    const abortUnderlying = () => {
      if (controller) {
        try {
          controller.abort()
        } catch (e) {}
      }
      if (activeReader) {
        try {
          const pending = activeReader.cancel()
          if (pending && typeof pending.catch === 'function') pending.catch(() => {})
        } catch (e) {}
        activeReader = null
      }
    }

    const finish = (fn, value) => {
      if (settled) return
      settled = true
      cleanup()
      fn(value)
    }

    const fail = (name, message) => {
      if (settled) return
      finish(reject, makeError(name, message))
      abortUnderlying()
    }

    if (timeout > 0) {
      timer = setTimeout(() => fail('TimeoutError', 'Request timed out'), timeout)
    }

    if (signal && typeof signal.onCancel === 'function') {
      try {
        const off = signal.onCancel(() => fail('AbortError', 'Request aborted'))
        if (typeof off === 'function') {
          if (settled) {
            try {
              off()
            } catch (e) {}
          } else {
            removeCancel = off
          }
        }
      } catch (e) {}
      if (settled) return
      if (signal.aborted) {
        fail('AbortError', 'Request aborted')
        return
      }
    }

    const init = {
      method,
      headers: filterFetchHeaders(opts.headers),
      credentials: 'include',
      redirect: 'follow',
    }
    if (opts.body !== undefined && opts.body !== null && method !== 'GET' && method !== 'HEAD') {
      init.body = opts.body
    }
    if (controller) init.signal = controller.signal

    const run = async () => {
      let response
      try {
        response = await fetchFn(opts.url, init)
      } catch (e) {
        if (settled) return
        finish(reject, makeError('NetworkError', (e && e.message) || 'Network error'))
        return
      }
      if (settled) return
      try {
        const status = response && typeof response.status === 'number' ? response.status : 0
        const headers = headersToObject(response && response.headers)
        const result = { status, headers }
        if (rt === 'text') {
          const text = await response.text()
          if (settled) return
          result.text = typeof text === 'string' ? text : text === null || text === undefined ? '' : String(text)
          finish(resolve, result)
          return
        }
        const canReadStream = !!(onProgress && response.body && typeof response.body.getReader === 'function')
        if (rt === 'blob') {
          if (canReadStream && typeof Blob !== 'undefined') {
            const buffer = await readBodyWithProgress(
              response.body,
              headers,
              onProgress,
              (reader) => {
                activeReader = reader
              },
              () => settled
            )
            if (settled) return
            const type = headers['content-type'] || ''
            try {
              result.blob = new Blob([buffer], { type })
            } catch (e) {
              result.blob = new Blob([buffer])
            }
            finish(resolve, result)
            return
          }
          const blob = await response.blob()
          if (settled) return
          result.blob = blob
          finish(resolve, result)
          return
        }
        // arraybuffer
        if (canReadStream) {
          const buffer = await readBodyWithProgress(
            response.body,
            headers,
            onProgress,
            (reader) => {
              activeReader = reader
            },
            () => settled
          )
          if (settled) return
          result.arrayBuffer = buffer
          finish(resolve, result)
          return
        }
        const buffer = await response.arrayBuffer()
        if (settled) return
        result.arrayBuffer = buffer
        finish(resolve, result)
      } catch (e) {
        if (settled) return
        finish(reject, makeError('NetworkError', (e && e.message) || 'Failed to read response'))
      }
    }

    run()
  })
}

// Probe cached per constructor identity so tests swapping global XHR still work.
let probeCache = { ctor: null, value: false }

function probeSystemXhr() {
  const Ctor = getXhrCtor()
  if (!Ctor) return false
  if (probeCache.ctor === Ctor) return probeCache.value
  let value = false
  try {
    value = new Ctor({ mozSystem: true }).mozSystem === true
  } catch (e) {
    value = false
  }
  probeCache = { ctor: Ctor, value }
  return value
}

function createXhr() {
  const Ctor = getXhrCtor()
  if (!Ctor) return null
  try {
    const xhr = new Ctor({ mozSystem: true })
    if (xhr) return xhr
  } catch (e) {}
  try {
    return new Ctor()
  } catch (e) {
    return null
  }
}

function requestViaXhr(options) {
  const opts = options || {}
  return new Promise((resolve, reject) => {
    const signal = opts.signal || null
    if (signal && signal.aborted) {
      reject(makeError('AbortError', 'Request aborted'))
      return
    }
    const xhr = createXhr()
    if (!xhr) {
      reject(makeError('NetworkError', 'XMLHttpRequest is not available'))
      return
    }

    const method = String(opts.method || 'GET').toUpperCase()
    const rt = normalizeResponseType(opts.responseType)
    const onProgress = typeof opts.onProgress === 'function' ? opts.onProgress : null
    const timeout = normalizeTimeout(opts.timeout)

    let settled = false
    let timer = null
    let removeCancel = null

    const cleanup = () => {
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      if (removeCancel) {
        try {
          removeCancel()
        } catch (e) {}
        removeCancel = null
      }
      try {
        xhr.onload = null
        xhr.onerror = null
        xhr.onabort = null
        xhr.ontimeout = null
        xhr.onprogress = null
      } catch (e) {}
    }

    const finish = (fn, value) => {
      if (settled) return
      settled = true
      cleanup()
      fn(value)
    }

    const fail = (name, message) => {
      if (settled) return
      finish(reject, makeError(name, message))
    }

    const abortRequest = () => {
      if (settled) return
      fail('AbortError', 'Request aborted')
      try {
        xhr.abort()
      } catch (e) {}
    }

    try {
      xhr.open(method, opts.url, true)
    } catch (e) {
      finish(reject, makeError('NetworkError', 'Failed to open request'))
      return
    }

    try {
      xhr.responseType = rt
    } catch (e) {}

    if (opts.headers && typeof opts.headers === 'object') {
      const names = Object.keys(opts.headers)
      for (let i = 0; i < names.length; i++) {
        const name = names[i]
        const value = opts.headers[name]
        if (value === undefined || value === null) continue
        try {
          xhr.setRequestHeader(name, String(value))
        } catch (e) {}
      }
    }

    if (onProgress) {
      xhr.onprogress = (ev) => {
        if (settled) return
        const loaded = ev && typeof ev.loaded === 'number' ? ev.loaded : 0
        const total = ev && typeof ev.total === 'number' && ev.total > 0 ? ev.total : 0
        try {
          onProgress(loaded, total)
        } catch (e) {}
      }
    }

    xhr.onload = () => {
      if (settled) return
      let headers = {}
      try {
        headers = parseResponseHeaders(typeof xhr.getAllResponseHeaders === 'function' ? xhr.getAllResponseHeaders() : '')
      } catch (e) {
        headers = {}
      }
      const status = typeof xhr.status === 'number' ? xhr.status : 0
      const result = { status, headers }
      try {
        if (rt === 'blob') {
          result.blob = xhr.response
        } else if (rt === 'arraybuffer') {
          result.arrayBuffer = xhr.response
        } else {
          const response = xhr.response
          if (typeof response === 'string') result.text = response
          else if (typeof xhr.responseText === 'string') result.text = xhr.responseText
          else result.text = response == null ? '' : String(response)
        }
      } catch (e) {
        finish(reject, makeError('NetworkError', 'Failed to read response'))
        return
      }
      finish(resolve, result)
    }

    xhr.onerror = () => fail('NetworkError', 'Network error')
    xhr.onabort = () => fail('AbortError', 'Request aborted')
    xhr.ontimeout = () => fail('TimeoutError', 'Request timed out')

    if (timeout > 0) {
      timer = setTimeout(() => {
        if (settled) return
        fail('TimeoutError', 'Request timed out')
        try {
          xhr.abort()
        } catch (e) {}
      }, timeout)
    }

    if (signal && typeof signal.onCancel === 'function') {
      try {
        const off = signal.onCancel(abortRequest)
        if (typeof off === 'function') {
          if (settled) {
            try {
              off()
            } catch (e) {}
          } else {
            removeCancel = off
          }
        }
      } catch (e) {}
      if (settled) return
      if (signal.aborted) {
        abortRequest()
        return
      }
    }

    try {
      xhr.send(opts.body === undefined ? null : opts.body)
    } catch (e) {
      if (!settled) finish(reject, makeError('NetworkError', 'Failed to send request'))
    }
  })
}

function request(options) {
  // System XHR is preferred on 3.x: it shares the 2.5 header/credential
  // behaviour and works with Bilibili endpoints that mirror Referer checks.
  return probeSystemXhr() ? requestViaXhr(options) : requestViaFetch(options)
}

function describe() {
  const systemXHR = probeSystemXhr()
  return {
    target: 'k3x',
    transport: systemXHR ? 'xhr-system' : 'fetch',
    systemXHR,
  }
}

export const http = { request, describe }

export { request, describe }
export default http
