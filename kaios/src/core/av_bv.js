/**
 * AV 号转 BV 号（纯 Number 运算，不用 BigInt）
 *
 * KaiOS 2.5 的 Gecko 48 没有 BigInt（Firefox 68+ 功能），
 * 所以用高低 32 位拆分完成 XOR 与 58 进制展开；所有中间值都小于 2^53。
 */

const XOR_CODE = 23442827791579
const BASE = 58
const DATA = 'FcwAPNKTMug3GV5Lj7EJnHpWsx4tb8haYeviqBz6rkCy12mUSDQX9RdoZf'
const POW2_32 = 4294967296
const BIT_51 = 2251799813685248 // 2^51

function xorNumbers(a, b) {
  const aHi = Math.floor(a / POW2_32)
  const aLo = a - aHi * POW2_32
  const bHi = Math.floor(b / POW2_32)
  const bLo = b - bHi * POW2_32
  const hi = (aHi ^ bHi) >>> 0
  const lo = (aLo ^ bLo) >>> 0
  return hi * POW2_32 + lo
}

function swap(list, i, j) {
  const temp = list[i]
  list[i] = list[j]
  list[j] = temp
}

/** @param {number} aid @returns {string} 12 位 BV 号 */
export function av2bv(aid) {
  const n = Number(aid)
  if (!isFinite(n) || n < 0 || Math.floor(n) !== n) {
    throw new Error('非法 av 号：' + aid)
  }
  const bytes = ['B', 'V', '1', '0', '0', '0', '0', '0', '0', '0', '0', '0']
  let bvIndex = bytes.length - 1
  let tmp = xorNumbers(BIT_51 + n, XOR_CODE)
  while (tmp > 0) {
    const remainder = tmp % BASE
    bytes[bvIndex] = DATA.charAt(remainder)
    tmp = Math.floor(tmp / BASE)
    bvIndex--
  }
  swap(bytes, 3, 9)
  swap(bytes, 4, 7)
  return bytes.join('')
}

/** 从任意输入里抠出 BV 号，抠不到返回空串 */
export function extractBvid(raw) {
  const m = String(raw || '').match(/BV1[a-zA-Z0-9]{9}/)
  if (!m) return ''
  const s = m[0]
  return s.slice(0, 2) === 'BV' ? s : 'BV' + s.slice(2)
}

/** 抠出 AV 号的数字部分；不是 AV 号返回 0 */
export function extractAid(raw) {
  const m = String(raw || '')
    .trim()
    .match(/^av(\d+)/i)
  if (!m) return 0
  return Number(m[1]) || 0
}

export default { av2bv, extractBvid, extractAid }
