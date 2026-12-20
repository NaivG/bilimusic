#!/usr/bin/env node
/**
 * BiliMusic KaiOS 离线构建脚本。
 *
 * 用法（在 kaios/ 目录下）：
 *   node build/build.mjs [k25|k3x|all]
 *   KAIOS_TARGET=k25 npm run build
 *
 * 未传 CLI 参数时读取 KAIOS_TARGET；两者都未指定或为 all 时依次构建 k25、k3x。
 * 目标说明：
 *   k25  KaiOS 2.5（Firefox 48 / Gecko 48）
 *        esbuild 打包 + Babel preset-env（targets firefox 48，core-js 按用量注入），产出 zip。
 *   k3x  KaiOS 3.x / 4.0（Firefox 84+）
 *        esbuild 直接降级语法（不跑 Babel），产出 zip + 可部署静态目录 + sw.js。
 */
import { existsSync, readFileSync, realpathSync } from 'node:fs'
import { copyFile, mkdir, readFile, readdir, rm, stat, writeFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import babel from '@babel/core'
import * as acorn from 'acorn'
import AdmZip from 'adm-zip'
import autoprefixer from 'autoprefixer'
import * as esbuild from 'esbuild'
import postcss from 'postcss'

import { ICON_FILES, readPackageVersion } from './manifest.helpers.js'
import createK3xManifest from './manifest.k3x.js'
import createK25Manifest from './manifest.k25.js'

const MODULE_FILE = fileURLToPath(import.meta.url)
const BUILD_DIR = path.dirname(MODULE_FILE)
const ROOT = path.resolve(BUILD_DIR, '..')
const SRC_DIR = path.join(ROOT, 'src')
const UI_DIR = path.join(SRC_DIR, 'ui')
const PLATFORM_DIR = path.join(SRC_DIR, 'platform')
const ICONS_SRC_DIR = path.join(ROOT, 'assets', 'icons')
const DIST_DIR = path.join(ROOT, 'dist')
const VALID_TARGETS = ['k25', 'k3x']
const K25_ZIP_NAME = 'bilimusic-2.5.zip'
const K3X_ZIP_NAME = 'bilimusic-3.x.zip'

const require = createRequire(import.meta.url)

/** k25 zip 根目录的必需条目（顺序即打包顺序）。 */
export const K25_ZIP_REQUIRED_ENTRIES = Object.freeze([
  'manifest.webapp',
  'index.html',
  'app.js',
  'app.css',
  ...ICON_FILES.map((icon) => `icons/${icon.fileName}`),
])

/** k3x zip 根目录的必需条目（顺序即打包顺序）。 */
export const K3X_ZIP_REQUIRED_ENTRIES = Object.freeze([
  'manifest.webmanifest',
  'index.html',
  'app.js',
  'app.css',
  'sw.js',
  ...ICON_FILES.map((icon) => `icons/${icon.fileName}`),
])

/** Firefox 48 不支持的 CSS 特性（在压缩后的 app.css 上扫描）。 */
export const K25_FORBIDDEN_CSS = Object.freeze([
  { name: 'display: grid', pattern: /display\s*:\s*grid\b/i },
  { name: 'display: inline-grid', pattern: /display\s*:\s*inline-grid\b/i },
  { name: 'grid-template-*', pattern: /\bgrid-template/i },
  { name: 'grid-gap', pattern: /\bgrid-gap/i },
  { name: 'column-gap', pattern: /\bcolumn-gap/i },
  { name: 'row-gap', pattern: /\brow-gap/i },
  { name: 'gap', pattern: /(?<![-\w])gap\s*:/i },
  { name: 'aspect-ratio', pattern: /aspect-ratio\s*:/i },
  { name: ':is()', pattern: /:is\(/i },
  { name: ':where()', pattern: /:where\(/i },
  { name: 'clamp()', pattern: /\bclamp\(/i },
  { name: 'min()', pattern: /\bmin\(/i },
  { name: 'max()', pattern: /\bmax\(/i },
  { name: 'backdrop-filter', pattern: /\bbackdrop-filter/i },
  { name: 'inset', pattern: /\binset\s*:/i },
])

/* ------------------------------------------------------------------ 小工具 */

function toPosix(filePath) {
  return filePath.split(path.sep).join('/')
}

function isInside(parent, candidate) {
  const rel = path.relative(parent, candidate)
  return rel !== '' && !rel.startsWith('..') && !path.isAbsolute(rel)
}

function formatBytes(bytes) {
  if (bytes < 1024) return `${bytes} B`
  return `${(bytes / 1024).toFixed(1)} KB (${bytes} bytes)`
}

function normalizeManifestPath(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  if (!trimmed) return null
  const withoutQuery = trimmed.split(/[?#]/)[0]
  const rel = withoutQuery.replace(/^\/+/, '')
  if (!rel) return null
  const segments = rel.split('/')
  if (segments.some((seg) => seg === '' || seg === '.' || seg === '..')) return null
  return rel
}

async function collectRelativeFiles(dir) {
  const result = []
  const entries = await readdir(dir, { withFileTypes: true })
  for (const entry of entries) {
    const abs = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      const nested = await collectRelativeFiles(abs)
      for (const rel of nested) result.push(`${entry.name}/${rel}`)
    } else if (entry.isFile()) {
      result.push(entry.name)
    }
  }
  return result.sort()
}

/** 读取已安装 core-js 的 major.minor（Babel useBuiltIns usage 需要精确到主次版本）。 */
function resolveCoreJsVersion() {
  let pkgPath = null
  try {
    pkgPath = require.resolve('core-js/package.json')
  } catch {
    const candidates = [
      path.join(ROOT, 'node_modules', 'core-js', 'package.json'),
      path.join(ROOT, '..', 'node_modules', 'core-js', 'package.json'),
    ]
    pkgPath = candidates.find((candidate) => existsSync(candidate)) ?? null
  }
  if (!pkgPath) {
    throw new Error('未找到 core-js，请先在 kaios/ 目录执行 npm install')
  }
  const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))
  const match = /^(\d+)\.(\d+)/.exec(String(pkg.version ?? ''))
  if (!match) {
    throw new Error(`无法从 ${pkgPath} 解析 core-js 主次版本（version=${pkg.version}）`)
  }
  return `${match[1]}.${match[2]}`
}

/* ------------------------------------------------------------------ 校验 */

/**
 * k25 app.js 校验：
 * 1. 不能含动态 import()（IIFE 单文件包不允许分包）。
 * 2. 用 acorn 以 ES2015 / script 模式解析必须成功——任何残留的 async/await、
 *    对象展开、可选链、空值合并、顶层 import/export 等都会在这里直接报错。
 */
export function validateK25Js(code) {
  if (typeof code !== 'string' || code.trim() === '') {
    throw new Error('k25 app.js 为空')
  }

  const dynamicImport = /\bimport\s*\(/.exec(code)
  if (dynamicImport) {
    const index = dynamicImport.index
    const snippet = code
      .slice(Math.max(0, index - 40), Math.min(code.length, index + 60))
      .replace(/\s+/g, ' ')
    throw new Error(`k25 app.js 含动态 import()，IIFE 单文件包不允许分包: …${snippet}…`)
  }

  let ast
  try {
    ast = acorn.parse(code, { ecmaVersion: 2015, sourceType: 'script' })
  } catch (error) {
    const pos = typeof error.pos === 'number' ? error.pos : 0
    const snippet = code
      .slice(Math.max(0, pos - 60), Math.min(code.length, pos + 60))
      .replace(/\s+/g, ' ')
    throw new Error(
      `k25 app.js 未通过 ES2015 语法校验（存在未转译的新语法或模块语句）: ${error.message}\n  附近代码: …${snippet}…`
    )
  }

  for (const node of ast.body) {
    if (
      node.type === 'ImportDeclaration' ||
      node.type === 'ExportNamedDeclaration' ||
      node.type === 'ExportDefaultDeclaration' ||
      node.type === 'ExportAllDeclaration'
    ) {
      throw new Error(`k25 app.js 残留顶层 import/export 语句: ${node.type}`)
    }
  }

  return true
}

/** k25 app.css 校验：扫描 Firefox 48 不支持的 CSS 特性。 */
export function validateK25Css(css) {
  if (typeof css !== 'string') {
    throw new TypeError('k25 app.css 内容必须是字符串')
  }
  const violations = []
  for (const rule of K25_FORBIDDEN_CSS) {
    const match = rule.pattern.exec(css)
    if (!match) continue
    const start = Math.max(0, match.index - 36)
    const end = Math.min(css.length, match.index + match[0].length + 36)
    violations.push({
      name: rule.name,
      match: match[0],
      snippet: css.slice(start, end).replace(/\s+/g, ' '),
    })
  }
  if (violations.length > 0) {
    const details = violations
      .map((v) => `  - ${v.name}（命中 "${v.match}"）: …${v.snippet}…`)
      .join('\n')
    throw new Error(`k25 app.css 含 Firefox 48 不支持的 CSS 特性（KaiOS 2.5 会忽略或渲染错乱）:\n${details}`)
  }
  return true
}

/**
 * 读取 zip 内的文件条目并校验路径合法性（禁止绝对路径、..、node_modules 等）。
 * 返回 Map<相对路径, AdmZip.IZipEntry>。
 */
function readZipFiles(zipPath, label) {
  if (!existsSync(zipPath)) {
    throw new Error(`${label} 安装包不存在: ${toPosix(path.relative(ROOT, zipPath))}`)
  }
  const zip = new AdmZip(zipPath)
  const files = new Map()
  const badPaths = []

  for (const entry of zip.getEntries()) {
    const rawName = entry.entryName
    if (
      rawName.includes('\\') ||
      rawName.startsWith('/') ||
      /^[A-Za-z]:/.test(rawName)
    ) {
      badPaths.push(rawName)
      continue
    }
    const segments = rawName.split('/')
    if (segments.some((seg) => seg === '' || seg === '.' || seg === '..')) {
      badPaths.push(rawName)
      continue
    }
    if (segments.includes('node_modules')) {
      badPaths.push(rawName)
      continue
    }
    if (!entry.isDirectory) files.set(rawName, entry)
  }

  if (badPaths.length > 0) {
    throw new Error(`${label} zip 含非法或禁止的条目路径: ${badPaths.join(', ')}`)
  }
  return files
}

/**
 * k25 zip 校验：manifest.webapp 在根目录、清单声明的图标齐全、
 * 不含 node_modules/源码/非法路径等禁止条目。
 */
export function validateK25Zip(zipPath, manifest, options = {}) {
  const { version } = options
  const files = readZipFiles(zipPath, 'k25')

  const missing = K25_ZIP_REQUIRED_ENTRIES.filter((name) => !files.has(name))
  if (missing.length > 0) {
    throw new Error(`k25 zip 缺少必需条目: ${missing.join(', ')}`)
  }
  if (!files.has('manifest.webapp')) {
    throw new Error('k25 zip 根目录缺少 manifest.webapp')
  }

  let zipManifest
  try {
    zipManifest = JSON.parse(files.get('manifest.webapp').getData().toString('utf8'))
  } catch (error) {
    throw new Error(`k25 zip 内 manifest.webapp 不是合法 JSON: ${error.message}`)
  }

  if (version && zipManifest.version !== version) {
    throw new Error(
      `k25 manifest.webapp 版本 (${zipManifest.version}) 与 package.json (${version}) 不一致`
    )
  }
  const launchPath = normalizeManifestPath(zipManifest.launch_path)
  if (!launchPath || !files.has(launchPath)) {
    throw new Error(`k25 zip 缺少 manifest.webapp 的 launch_path: ${zipManifest.launch_path}`)
  }
  if (!zipManifest.icons || typeof zipManifest.icons !== 'object') {
    throw new Error('k25 manifest.webapp 缺少 icons')
  }

  const allowed = new Set(K25_ZIP_REQUIRED_ENTRIES)
  for (const [size, iconPath] of Object.entries(zipManifest.icons)) {
    if (typeof iconPath !== 'string' || !iconPath.startsWith('/')) {
      throw new Error(`k25 manifest.webapp icons["${size}"] 路径非法: ${String(iconPath)}`)
    }
    const rel = normalizeManifestPath(iconPath)
    if (!rel || !files.has(rel)) {
      throw new Error(`k25 zip 缺少 manifest.webapp 声明的图标: ${iconPath}`)
    }
    allowed.add(rel)
  }

  const unexpected = [...files.keys()].filter((name) => !allowed.has(name))
  if (unexpected.length > 0) {
    throw new Error(`k25 zip 含未预期条目（可能混入源码或依赖）: ${unexpected.join(', ')}`)
  }

  return { entries: [...files.keys()] }
}

/** k3x 产物校验：manifest.webmanifest 合法、sw.js 原样复制、无 k25 残留。 */
export async function validateK3xOutput(distDir, options = {}) {
  const { version, swSource } = options
  const files = await collectRelativeFiles(distDir)
  const fileSet = new Set(files)

  if (!fileSet.has('manifest.webmanifest')) {
    throw new Error('k3x 缺少 manifest.webmanifest')
  }
  if (fileSet.has('manifest.webapp')) {
    throw new Error('k3x 产物目录不应包含 manifest.webapp（KaiOS 2.5 清单）')
  }
  if (fileSet.has(K25_ZIP_NAME)) {
    throw new Error(`k3x 产物目录不应包含 ${K25_ZIP_NAME}`)
  }
  const polluted = files.filter((rel) => rel.split('/').includes('node_modules'))
  if (polluted.length > 0) {
    throw new Error(`k3x 产物目录混入 node_modules: ${polluted.join(', ')}`)
  }

  let manifest
  try {
    manifest = JSON.parse(await readFile(path.join(distDir, 'manifest.webmanifest'), 'utf8'))
  } catch (error) {
    throw new Error(`k3x manifest.webmanifest 不是合法 JSON: ${error.message}`)
  }

  const actualVersion = manifest?.b2g_features?.version
  if (version && actualVersion !== version) {
    throw new Error(
      `k3x manifest.webmanifest 版本 (${actualVersion}) 与 package.json (${version}) 不一致`
    )
  }
  if (!Array.isArray(manifest.icons) || manifest.icons.length === 0) {
    throw new Error('k3x manifest.webmanifest 缺少 icons')
  }

  for (const rel of ['index.html', 'app.js', 'app.css', 'sw.js']) {
    if (!fileSet.has(rel)) throw new Error(`k3x 缺少产物文件: ${rel}`)
    const info = await stat(path.join(distDir, rel))
    if (!info.isFile() || info.size === 0) {
      throw new Error(`k3x 产物文件为空或不是普通文件: ${rel}`)
    }
  }

  for (const icon of manifest.icons) {
    const rel = normalizeManifestPath(icon?.src)
    if (!rel || !fileSet.has(rel)) {
      throw new Error(`k3x 缺少 manifest.webmanifest 声明的图标: ${String(icon?.src)}`)
    }
  }
  const startUrl = normalizeManifestPath(manifest.start_url)
  if (startUrl && !fileSet.has(startUrl)) {
    throw new Error(`k3x 缺少 manifest.webmanifest 的 start_url: ${manifest.start_url}`)
  }
  if (!manifest.b2g_features || typeof manifest.b2g_features !== 'object') {
    throw new Error('k3x manifest.webmanifest 缺少 b2g_features')
  }
  if (swSource !== undefined) {
    const swOut = await readFile(path.join(distDir, 'sw.js'), 'utf8')
    if (swOut !== swSource) {
      throw new Error('k3x sw.js 必须与 src/platform/k3x/sw.js 逐字一致')
    }
  }

  return { manifest, files }
}

/**
 * k3x zip 校验：manifest.webmanifest 在根目录、清单声明的图标与 sw.js 齐全、
 * 不含 manifest.webapp / node_modules / 源码 / 非法路径等禁止条目。
 */
export function validateK3xZip(zipPath, manifest, options = {}) {
  const { version, swSource } = options
  const files = readZipFiles(zipPath, 'k3x')

  const missing = K3X_ZIP_REQUIRED_ENTRIES.filter((name) => !files.has(name))
  if (missing.length > 0) {
    throw new Error(`k3x zip 缺少必需条目: ${missing.join(', ')}`)
  }
  if (files.has('manifest.webapp')) {
    throw new Error('k3x zip 不应包含 manifest.webapp（KaiOS 2.5 清单）')
  }

  let zipManifest
  try {
    zipManifest = JSON.parse(files.get('manifest.webmanifest').getData().toString('utf8'))
  } catch (error) {
    throw new Error(`k3x zip 内 manifest.webmanifest 不是合法 JSON: ${error.message}`)
  }

  const actualVersion = zipManifest?.b2g_features?.version
  if (version && actualVersion !== version) {
    throw new Error(
      `k3x manifest.webmanifest 版本 (${actualVersion}) 与 package.json (${version}) 不一致`
    )
  }
  if (!zipManifest.b2g_features || typeof zipManifest.b2g_features !== 'object') {
    throw new Error('k3x manifest.webmanifest 缺少 b2g_features')
  }
  if (!Array.isArray(zipManifest.icons) || zipManifest.icons.length === 0) {
    throw new Error('k3x manifest.webmanifest 缺少 icons')
  }

  const allowed = new Set(K3X_ZIP_REQUIRED_ENTRIES)
  for (const icon of zipManifest.icons) {
    const rel = normalizeManifestPath(icon?.src)
    if (!rel || !files.has(rel)) {
      throw new Error(`k3x zip 缺少 manifest.webmanifest 声明的图标: ${String(icon?.src)}`)
    }
    allowed.add(rel)
  }
  const startUrl = normalizeManifestPath(zipManifest.start_url)
  if (startUrl && !files.has(startUrl)) {
    throw new Error(`k3x zip 缺少 manifest.webmanifest 的 start_url: ${zipManifest.start_url}`)
  }
  if (swSource !== undefined) {
    const swOut = files.get('sw.js').getData().toString('utf8')
    if (swOut !== swSource) {
      throw new Error('k3x zip 内 sw.js 必须与 src/platform/k3x/sw.js 逐字一致')
    }
  }

  const unexpected = [...files.keys()].filter((name) => !allowed.has(name))
  if (unexpected.length > 0) {
    throw new Error(`k3x zip 含未预期条目（可能混入源码或依赖）: ${unexpected.join(', ')}`)
  }

  return { entries: [...files.keys()] }
}

/* ------------------------------------------------------------------ esbuild 插件 */

/** 把 `@platform` 解析到 src/platform/<target>/index.js。 */
function createPlatformPlugin(target) {
  const platformEntry = path.join(PLATFORM_DIR, target, 'index.js')
  return {
    name: 'kaios-platform-alias',
    setup(build) {
      build.onResolve({ filter: /^@platform$/ }, () => {
        if (!existsSync(platformEntry)) {
          return {
            errors: [
              {
                text: `未找到 @platform 实现: ${toPosix(path.relative(ROOT, platformEntry))}`,
              },
            ],
          }
        }
        return { path: platformEntry }
      })
    },
  }
}

/**
 * k25 专用：对自己 src/ 下的每个 JS 先用 Babel preset-env 转译（targets firefox 48，
 * useBuiltIns usage 自动注入 core-js），再交给 esbuild 打包压缩。
 * node_modules（core-js 等）不经过 Babel——它们本身就是 ES5 友好代码。
 */
function createBabelPlugin({ presetEnvPath, coreJsVersion }) {
  const transformAsync = babel.transformAsync ?? babel.default?.transformAsync
  if (typeof transformAsync !== 'function') {
    throw new Error('@babel/core 未导出 transformAsync，无法为 k25 转译源码')
  }

  return {
    name: 'kaios-babel-firefox48',
    setup(build) {
      build.onLoad({ filter: /\.m?js$/ }, async (args) => {
        if (!isInside(SRC_DIR, args.path)) return null
        const source = await readFile(args.path, 'utf8')
        let result
        try {
          result = await transformAsync(source, {
            filename: args.path,
            cwd: ROOT,
            babelrc: false,
            configFile: false,
            sourceMaps: false,
            compact: false,
            presets: [
              [
                presetEnvPath,
                {
                  targets: { firefox: '48' },
                  bugfixes: true,
                  modules: false,
                  useBuiltIns: 'usage',
                  corejs: { version: coreJsVersion, proposals: false },
                },
              ],
            ],
          })
        } catch (error) {
          throw new Error(
            `Babel 转译失败 ${toPosix(path.relative(ROOT, args.path))}: ${error.message}`
          )
        }
        if (!result || typeof result.code !== 'string') {
          throw new Error(`Babel 未返回代码: ${toPosix(path.relative(ROOT, args.path))}`)
        }
        return {
          contents: result.code,
          loader: 'js',
          resolveDir: path.dirname(args.path),
        }
      })
    },
  }
}

/* ------------------------------------------------------------------ 构建步骤 */

async function ensureSourceInputs(target) {
  const required = [
    path.join(SRC_DIR, 'main.js'),
    path.join(UI_DIR, 'index.html'),
    path.join(UI_DIR, 'styles.css'),
    path.join(PLATFORM_DIR, target, 'index.js'),
  ]
  if (target === 'k3x') {
    required.push(path.join(PLATFORM_DIR, 'k3x', 'sw.js'))
  }
  for (const icon of ICON_FILES) {
    required.push(path.join(ICONS_SRC_DIR, icon.fileName))
  }
  const missing = required.filter((file) => !existsSync(file))
  if (missing.length > 0) {
    throw new Error(
      `缺少构建输入文件:\n${missing
        .map((file) => `  - ${toPosix(path.relative(ROOT, file))}`)
        .join('\n')}`
    )
  }
}

async function copyIcons(distDir) {
  const destDir = path.join(distDir, 'icons')
  await mkdir(destDir, { recursive: true })
  const entries = await readdir(ICONS_SRC_DIR, { withFileTypes: true })
  const copied = new Set()
  for (const entry of entries) {
    if (!entry.isFile()) continue
    await copyFile(path.join(ICONS_SRC_DIR, entry.name), path.join(destDir, entry.name))
    copied.add(entry.name)
  }
  for (const icon of ICON_FILES) {
    if (!copied.has(icon.fileName)) {
      throw new Error(`assets/icons 缺少图标: ${icon.fileName}`)
    }
  }
}

async function buildCss(target, distDir) {
  const from = path.join(UI_DIR, 'styles.css')
  const to = path.join(distDir, 'app.css')
  const source = await readFile(from, 'utf8')
  const browserslist = target === 'k25' ? ['Firefox 48'] : ['Firefox 84']

  const processed = await postcss([
    autoprefixer({ overrideBrowserslist: browserslist }),
  ]).process(source, { from, to, map: false })
  for (const warning of processed.warnings()) {
    console.warn(`[kaios] PostCSS (${target}): ${warning.toString()}`)
  }

  const minified = await esbuild.transform(processed.css, {
    loader: 'css',
    minify: true,
    target: target === 'k25' ? 'firefox48' : 'firefox84',
    charset: 'utf8',
    legalComments: 'none',
    sourcemap: false,
    logLevel: 'warning',
  })
  await writeFile(to, minified.code, 'utf8')
  return to
}

async function bundleJs(target, distDir, version) {
  const entryPoint = path.join(SRC_DIR, 'main.js')
  const outfile = path.join(distDir, 'app.js')
  const plugins = [createPlatformPlugin(target)]

  if (target === 'k25') {
    const coreJsVersion = resolveCoreJsVersion()
    let presetEnvPath
    try {
      presetEnvPath = require.resolve('@babel/preset-env')
    } catch {
      throw new Error('未找到 @babel/preset-env，请先在 kaios/ 目录执行 npm install')
    }
    plugins.push(createBabelPlugin({ presetEnvPath, coreJsVersion }))
  }

  await esbuild.build({
    absWorkingDir: ROOT,
    entryPoints: [entryPoint],
    outfile,
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: target === 'k25' ? 'firefox48' : 'firefox84',
    minify: true,
    charset: 'utf8',
    legalComments: 'none',
    sourcemap: false,
    treeShaking: true,
    logLevel: 'warning',
    define: {
      __KAIOS_TARGET__: JSON.stringify(target),
      __APP_VERSION__: JSON.stringify(version),
    },
    plugins,
  })
  return outfile
}

async function createTargetZip(distDir, zipName, entryNames, label) {
  const zipPath = path.join(distDir, zipName)
  await rm(zipPath, { force: true })
  const zip = new AdmZip()
  for (const entryName of entryNames) {
    const content = await readFile(path.join(distDir, ...entryName.split('/')))
    zip.addFile(entryName, content)
  }
  zip.writeZip(zipPath)
  if (!existsSync(zipPath)) {
    throw new Error(`写入 ${label} 安装包失败: ${toPosix(path.relative(ROOT, zipPath))}`)
  }
  return zipPath
}

async function createK25Zip(distDir) {
  return createTargetZip(distDir, K25_ZIP_NAME, K25_ZIP_REQUIRED_ENTRIES, 'k25')
}

async function createK3xZip(distDir) {
  return createTargetZip(distDir, K3X_ZIP_NAME, K3X_ZIP_REQUIRED_ENTRIES, 'k3x')
}

async function printSummary(target, version, distDir) {
  const files = await collectRelativeFiles(distDir)
  const rows = []
  for (const rel of files) {
    const info = await stat(path.join(distDir, ...rel.split('/')))
    rows.push({ rel: `${target}/${rel}`, size: info.size })
  }
  const width = rows.reduce((max, row) => Math.max(max, row.rel.length), 0)
  const lines = [
    `[kaios] ✓ ${target} 构建完成（v${version}）→ ${toPosix(path.relative(ROOT, distDir))}/`,
  ]
  for (const row of rows) {
    lines.push(`  dist/${row.rel.padEnd(width)}  ${formatBytes(row.size)}`)
  }
  console.log(lines.join('\n'))
}

/* ------------------------------------------------------------------ 入口 */

/**
 * 构建单个目标。
 * @param {'k25'|'k3x'} target
 * @param {{ version?: string }} [options]
 */
export async function buildTarget(target, options = {}) {
  if (!VALID_TARGETS.includes(target)) {
    throw new Error(`不支持的构建目标: ${target}（可选: k25 | k3x）`)
  }
  const version = options.version ?? readPackageVersion()
  const distDir = path.join(DIST_DIR, target)

  await ensureSourceInputs(target)
  await rm(distDir, { recursive: true, force: true })
  await mkdir(distDir, { recursive: true })

  await copyIcons(distDir)
  await copyFile(path.join(UI_DIR, 'index.html'), path.join(distDir, 'index.html'))
  await buildCss(target, distDir)
  await bundleJs(target, distDir, version)

  let manifestPath
  let zipPath
  if (target === 'k25') {
    const manifest = createK25Manifest({ version })
    manifestPath = path.join(distDir, 'manifest.webapp')
    await writeFile(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8')

    validateK25Js(await readFile(path.join(distDir, 'app.js'), 'utf8'))
    validateK25Css(await readFile(path.join(distDir, 'app.css'), 'utf8'))

    zipPath = await createK25Zip(distDir)
    validateK25Zip(zipPath, manifest, { version })
  } else {
    const manifest = createK3xManifest({ version })
    manifestPath = path.join(distDir, 'manifest.webmanifest')
    await writeFile(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8')

    const swFrom = path.join(PLATFORM_DIR, 'k3x', 'sw.js')
    const swSource = await readFile(swFrom, 'utf8')
    await copyFile(swFrom, path.join(distDir, 'sw.js'))
    await validateK3xOutput(distDir, { version, swSource })

    zipPath = await createK3xZip(distDir)
    validateK3xZip(zipPath, manifest, { version, swSource })
  }

  await printSummary(target, version, distDir)
  return { target, version, distDir, manifestPath, zipPath }
}

/**
 * 解析本次要构建的目标列表。
 * CLI 参数优先；没有 CLI 参数才读 KAIOS_TARGET；均为空或 all 时构建全部（k25 → k3x）。
 */
export function parseTargets(argv = process.argv.slice(2), env = process.env) {
  const cliValue = Array.isArray(argv)
    ? argv.find((arg) => typeof arg === 'string' && arg.trim() !== '')
    : undefined
  const raw = cliValue !== undefined ? cliValue : env?.KAIOS_TARGET
  const value =
    raw === undefined || raw === null || String(raw).trim() === ''
      ? 'all'
      : String(raw).trim().toLowerCase()

  if (value === 'all') return ['k25', 'k3x']
  if (VALID_TARGETS.includes(value)) return [value]
  throw new Error(`未知的构建目标 "${String(raw)}"，可选值为: k25 | k3x | all`)
}

function isMainModule() {
  if (!process.argv[1]) return false
  try {
    return realpathSync(process.argv[1]) === realpathSync(MODULE_FILE)
  } catch {
    return path.resolve(process.argv[1]) === MODULE_FILE
  }
}

async function main() {
  const startedAt = Date.now()
  let targets
  try {
    targets = parseTargets(process.argv.slice(2), process.env)
  } catch (error) {
    console.error(`[kaios] ${error.message}`)
    process.exitCode = 1
    return
  }

  try {
    const version = readPackageVersion()
    console.log(`[kaios] BiliMusic KaiOS v${version} 构建: ${targets.join(' → ')}`)
    for (const target of targets) {
      await buildTarget(target, { version })
    }
    console.log(`[kaios] 全部完成，用时 ${((Date.now() - startedAt) / 1000).toFixed(2)}s`)
  } catch (error) {
    const message = error && error.message ? error.message : String(error)
    console.error(`\n[kaios] 构建失败: ${message}`)
    if (process.env.KAIOS_DEBUG && error && error.stack) console.error(error.stack)
    process.exitCode = 1
  }
}

if (isMainModule()) {
  await main()
}
