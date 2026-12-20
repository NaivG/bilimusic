/**
 * B 站 API 业务信封层：
 *   - 组装 URL（按需 WBI 签名）
 *   - POST 表单自动带 csrf=bili_jct
 *   - 校验业务信封 code == 0
 *   - 撞风控（业务码 -352/-412/-799 或 HTTP 412）自动刷新口令并补签重试一次
 *   - 识别 gaia 伪成功形态（code=0 但 data 只有 v_voucher）
 */

import {
  CONFIG,
  RISK_CODES,
  CODE_NOT_LOGIN,
} from './config.js'
import {
  BiliApiException,
  BiliNetworkException,
  BiliParseException,
} from './errors.js'
import { rawFetch, biliHeaders, buildQuery } from './http.js'
import { signedParams, invalidate } from './wbi.js'
import {
  getCsrf,
  ready as sessionReady,
} from './session.js'

export async function buildUrl(path, params, opts) {
  const o = opts || {}
  const base = o.baseUrl || CONFIG.BILI_API
  const signed = o.signed ? await signedParams(params || {}) : params || {}
  const qs = buildQuery(signed)
  if (!qs) return base + path
  return base + path + (path.indexOf('?') >= 0 ? '&' : '?') + qs
}

function isVoucherOnly(json) {
  if (!json || json.code !== 0) return false
  const data = json.data
  if (!data || typeof data !== 'object' || Array.isArray(data)) return false
  const voucher = data.v_voucher
  if (typeof voucher !== 'string' || !voucher) return false
  return Object.keys(data).length <= 1
}

function envelopeError(json, response) {
  const headers = (response && response.headers) || {}
  if (isVoucherOnly(json)) {
    return new BiliApiException(-352, '风控校验失败（v_voucher）', {
      vVoucher: json.data.v_voucher,
      traceId: headers['bili-trace-id'] || null,
    })
  }
  const code = typeof json.code === 'number' ? json.code : -1
  const data = json.data
  const voucher =
    data && typeof data === 'object' && typeof data.v_voucher === 'string'
      ? data.v_voucher
      : headers['x-bili-gaia-vvoucher'] || null
  return new BiliApiException(code, json.message || '未知错误', {
    vVoucher: voucher,
    traceId: headers['bili-trace-id'] || null,
  })
}

/**
 * @param {'GET'|'POST'} method
 * @param {string} path
 * @param {object} [opts]
 */
export async function send(method, path, opts) {
  const o = opts || {}
  await sessionReady()

  let useSignature = !!o.signed
  let signatureRetried = false
  let attemptPath = path

  while (true) {
    const url = await buildUrl(attemptPath, o.params, {
      signed: useSignature,
    })
    const headers = biliHeaders(o.headers)
    let body
    if (method === 'POST') {
      if (typeof o.form === 'string') {
        body = o.form
      } else {
        const form = {}
        if (o.form) {
          const keys = Object.keys(o.form)
          for (let i = 0; i < keys.length; i++) form[keys[i]] = o.form[keys[i]]
        }
        if (o.includeCsrf !== false) {
          const csrf = getCsrf()
          if (csrf) form.csrf = csrf
        }
        body = buildQuery(form)
      }
      headers['Content-Type'] = 'application/x-www-form-urlencoded'
    }

    let response
    try {
      response = await rawFetch({
        url,
        method,
        headers,
        body,
        responseType: 'json',
        retry: o.retry !== false,
        timeout: o.timeout,
        withCookie: o.withCookie !== false,
      })
    } catch (e) {
      if (
        e instanceof BiliNetworkException &&
        e.isRiskControl &&
        !signatureRetried
      ) {
        signatureRetried = true
        useSignature = true
        invalidate()
        attemptPath = o.signedPath || path
        continue
      }
      throw e
    }

    const json = response.json
    if (!json || typeof json !== 'object' || Array.isArray(json)) {
      throw new BiliParseException('响应根节点不是 JSON 对象')
    }
    if (json.code === 0 && !isVoucherOnly(json)) return json

    const error = envelopeError(json, response)
    if (error.isRiskControl && !signatureRetried) {
      signatureRetried = true
      useSignature = true
      invalidate()
      attemptPath = o.signedPath || path
      continue
    }
    throw error
  }
}

export function getJson(path, opts) {
  return send('GET', path, opts || {})
}

export async function getData(path, opts) {
  const json = await getJson(path, opts)
  return json.data
}

export function postForm(path, opts) {
  return send('POST', path, opts || {})
}

export function isNotLogin(e) {
  return e instanceof BiliApiException && e.code === CODE_NOT_LOGIN
}

export function isRiskControl(e) {
  if (e instanceof BiliApiException) return RISK_CODES.has(e.code)
  if (e instanceof BiliNetworkException) return e.isRiskControl
  return false
}

export default {
  buildQuery,
  buildUrl,
  send,
  getJson,
  getData,
  postForm,
  isNotLogin,
  isRiskControl,
}
