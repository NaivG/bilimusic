/**
 * KaiOS 应用入口（esbuild 打包为单文件 IIFE）。
 * 平台实现由构建时 alias 注入：@platform → src/platform/<k25|k3x>/index.js
 */

import { startApp } from './ui/app.js'
import { BUILD_TARGET } from './core/config.js'

function showFatal(error) {
  console.error('[BiliMusic] 启动失败:', error)
  const root = document.getElementById('app') || document.body
  if (!root) return
  root.innerHTML = ''
  const box = document.createElement('div')
  box.className = 'fatal-box'
  const title = document.createElement('div')
  title.className = 'fatal-title'
  title.textContent = 'BiliMusic 启动失败'
  const detail = document.createElement('div')
  detail.className = 'fatal-detail'
  detail.textContent = (error && (error.message || String(error))) || '未知错误'
  box.appendChild(title)
  box.appendChild(detail)
  root.appendChild(box)
}

function boot() {
  try {
    console.log('[BiliMusic] KaiOS target =', BUILD_TARGET)
  } catch (e) {}
  startApp(document.getElementById('app')).catch(showFatal)
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', boot)
} else {
  boot()
}
