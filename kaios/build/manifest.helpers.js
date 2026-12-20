/**
 * KaiOS 清单（manifest）共用的常量与工厂函数。
 *
 * k25 / k3x 两份清单分别由 manifest.k25.js / manifest.k3x.js 导出
 * `createManifest({ version })` 生成，方便离线单测直接调用而无需跑完整构建。
 */
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const PACKAGE_JSON_PATH = path.resolve(HERE, '..', 'package.json')

export const APP_NAME = 'BiliMusic'
export const APP_ID = 'bilimusic'
export const DEFAULT_LOCALE = 'zh-CN'
export const THEME_COLOR = '#fb7299'
export const BACKGROUND_COLOR = '#0f1115'
export const DEVELOPER_NAME = 'NaivG'
export const DEVELOPER_URL = 'https://github.com/NaivG/bilimusic'

export const ICON_FILES = Object.freeze([
  Object.freeze({ key: '56', fileName: 'icon56.png', size: '56x56' }),
  Object.freeze({ key: '112', fileName: 'icon112.png', size: '112x112' }),
  Object.freeze({ key: '128', fileName: 'icon128.png', size: '128x128' }),
  Object.freeze({ key: '256', fileName: 'icon256.png', size: '256x256' }),
])

/** 从 kaios/package.json 读取版本号（相对本模块定位，不依赖 cwd）。 */
export function readPackageVersion() {
  const pkg = JSON.parse(readFileSync(PACKAGE_JSON_PATH, 'utf8'))
  const version = typeof pkg.version === 'string' ? pkg.version.trim() : ''
  if (!version) {
    throw new Error(`package.json 缺少有效的 version: ${PACKAGE_JSON_PATH}`)
  }
  return version
}

/**
 * 解析清单版本：优先使用调用方传入的 version，缺省时回退到 package.json。
 * 传入空字符串 / 非字符串会直接抛错，避免生成 version 为空的坏清单。
 */
export function resolveVersion(options) {
  let raw
  if (typeof options === 'string') raw = options
  else if (options && typeof options === 'object') raw = options.version
  if (raw === undefined || raw === null) return readPackageVersion()
  if (typeof raw !== 'string' || raw.trim() === '') {
    throw new TypeError(`createManifest 需要非空字符串 version，收到: ${String(raw)}`)
  }
  return raw.trim()
}

export function createDeveloper() {
  return { name: DEVELOPER_NAME, url: DEVELOPER_URL }
}

export function createLocales() {
  return {
    'zh-CN': {
      name: APP_NAME,
      subtitle: 'B站音乐播放器',
      description: 'B站音乐播放器，支持搜索、播放与后台听歌。',
    },
    'en-US': {
      name: APP_NAME,
      subtitle: 'Bilibili music player',
      description: 'Bilibili music player for KaiOS with search, playback and background audio.',
    },
  }
}

export function iconPath(fileName) {
  return `/icons/${fileName}`
}

/** KaiOS 2.5 manifest.webapp 的 icons 映射：尺寸键 -> 绝对路径。 */
export function createK25Icons() {
  const icons = {}
  for (const icon of ICON_FILES) icons[icon.key] = iconPath(icon.fileName)
  return icons
}

/** W3C web app manifest 的 icons 数组（KaiOS 3.x / 4.0）。 */
export function createWebManifestIcons() {
  return ICON_FILES.map((icon) => ({
    src: iconPath(icon.fileName),
    type: 'image/png',
    sizes: icon.size,
  }))
}
