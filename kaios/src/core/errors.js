/**
 * 异常体系（纯类定义，无任何依赖）
 *
 *   BiliApiException     HTTP 200 但业务 code != 0
 *   BiliNetworkException 传输层：超时、连接失败、非 2xx 状态码、取消
 *   BiliParseException   响应不是预期 JSON / 结构
 */

export class BiliApiException extends Error {
  constructor(code, message, extra) {
    super(message)
    const e = extra || {}
    this.name = 'BiliApiException'
    this.code = code
    this.vVoucher = e.vVoucher || null
    this.traceId = e.traceId || null
  }

  get isNotLogin() {
    return this.code === -101 || this.code === -111
  }

  get isRiskControl() {
    return this.code === -352 || this.code === -412 || this.code === -799
  }

  get isNotFound() {
    return this.code === -404 || this.code === 62002 || this.code === 62004
  }

  toString() {
    return 'BiliApiException(code: ' + this.code + ', message: ' + this.message + ')'
  }
}

export class BiliNetworkException extends Error {
  constructor(statusCode, message, extra) {
    super(message)
    const e = extra || {}
    this.name = 'BiliNetworkException'
    this.statusCode = statusCode == null ? null : statusCode
    this.isTimeout = !!e.isTimeout
    this.isAborted = !!e.isAborted
  }

  get isRiskControl() {
    return this.statusCode === 412
  }

  get isRetryable() {
    if (this.isAborted) return false
    const s = this.statusCode
    if (this.isTimeout) return true
    if (s == null) return true
    return s === 408 || s === 429 || s >= 500
  }

  toString() {
    return (
      'BiliNetworkException(statusCode: ' +
      this.statusCode +
      ', message: ' +
      this.message +
      ', timeout: ' +
      this.isTimeout +
      ')'
    )
  }
}

export class BiliParseException extends Error {
  constructor(message, snippet) {
    super(message)
    this.name = 'BiliParseException'
    this.snippet = snippet == null ? null : snippet
  }

  toString() {
    return 'BiliParseException(message: ' + this.message + ')'
  }
}

export default { BiliApiException, BiliNetworkException, BiliParseException }
