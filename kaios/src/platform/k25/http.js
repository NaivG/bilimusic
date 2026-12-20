/**
 * KaiOS 2.5 HTTP transport (Gecko 48).
 *
 * Cross-origin requests from a packaged KaiOS 2.5 app must use a System XHR:
 * `new XMLHttpRequest({ mozSystem: true })` with the `systemXHR` manifest
 * permission. Restricted headers such as Referer / Origin / User-Agent /
 * Cookie are only honored by System XHR; plain XHR on Gecko 48 strips or
 * rejects them (Bilibili CDNs return 403 without Referer).
 *
 * This module returns raw bytes/text only: no JSON parsing, no status-code
 * policy. Only transport failures reject, with `err.name` set to
 * 'TimeoutError' (plus isTimeout = true), 'AbortError' or 'NetworkError'.
 */

const DEFAULT_TIMEOUT = 15000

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

// Probe cached per constructor identity so a test swapping global XHR still works.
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

let warnedNoSystemXhr = false

function warnIfNoSystemXhr(xhr) {
  if (warnedNoSystemXhr || !xhr || xhr.mozSystem === true) return
  warnedNoSystemXhr = true
  try {
    console.warn(
      '[k25/http] systemXHR 未生效（mozSystem=false）：Referer/Origin/Cookie 等受限请求头会被 Gecko 静默丢弃，B 站 upos CDN 会返回 403。请检查 manifest 的 systemXHR 权限与安装方式。'
    )
  } catch (e) {}
}

function createXhr() {
  const Ctor = getXhrCtor()
  if (!Ctor) return null
  // Always try the privileged constructor; fall back to plain XHR when the
  // engine rejects the options argument (e.g. desktop browser dev/testing).
  try {
    const xhr = new Ctor({ mozSystem: true })
    if (xhr) {
      warnIfNoSystemXhr(xhr)
      return xhr
    }
  } catch (e) {}
  try {
    const xhr = new Ctor()
    warnIfNoSystemXhr(xhr)
    return xhr
  } catch (e) {
    return null
  }
}

function request(options) {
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
    } catch (e) {
      // very old engines may reject some responseType values; text still works
    }

    if (opts.headers && typeof opts.headers === 'object') {
      const names = Object.keys(opts.headers)
      for (let i = 0; i < names.length; i++) {
        const name = names[i]
        const value = opts.headers[name]
        if (value === undefined || value === null) continue
        try {
          xhr.setRequestHeader(name, String(value))
        } catch (e) {
          // non-System XHR refuses forbidden headers; skip instead of failing the whole request
        }
      }
    }

    if (onProgress) {
      xhr.onprogress = (ev) => {
        if (settled) return
        const loaded = ev && typeof ev.loaded === 'number' ? ev.loaded : 0
        // lengthComputable=false surfaces as total 0 in Gecko 48; keep 0 so
        // callers treat the total as unknown.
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

function describe() {
  const systemXHR = probeSystemXhr()
  return {
    target: 'k25',
    transport: systemXHR ? 'xhr-system' : 'xhr',
    systemXHR,
  }
}

export const http = { request, describe }

export { request, describe }
export default http
