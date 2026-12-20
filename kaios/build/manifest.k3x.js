/**
 * KaiOS 3.x / 4.0（Firefox 84+，签名应用）清单：manifest.webmanifest。
 *
 * 根对象遵循 W3C web app manifest，KaiOS 专有字段放在 b2g_features 下。
 * 由 build.mjs 调用并写入 dist/k3x/manifest.webmanifest，同时打进 bilimusic-3.x.zip 根部。
 */
import {
  APP_ID,
  APP_NAME,
  BACKGROUND_COLOR,
  DEFAULT_LOCALE,
  THEME_COLOR,
  createDeveloper,
  createLocales,
  createWebManifestIcons,
  resolveVersion,
} from './manifest.helpers.js'

export function createManifest(options = {}) {
  const version = resolveVersion(options)

  return {
    lang: 'zh-CN',
    dir: 'ltr',
    id: APP_ID,
    name: APP_NAME,
    short_name: APP_NAME,
    description: 'B站音乐播放器 · KaiOS 3.x / 4.0',
    start_url: '/index.html',
    scope: '/',
    display: 'standalone',
    orientation: 'portrait',
    theme_color: THEME_COLOR,
    background_color: BACKGROUND_COLOR,
    categories: ['music', 'entertainment'],
    icons: createWebManifestIcons(),
    // 注意：这里故意不写 serviceworker 字段。
    // KaiOS 3.0 对 webmanifest 中 serviceworker 字段的支持不稳定，声明有误会导致安装被拒；
    // sw.js 仍由构建脚本原样复制到 dist/k3x/sw.js，并由应用在运行时注册。
    b2g_features: {
      version,
      type: 'privileged',
      subtitle: 'B站音乐播放器',
      default_locale: DEFAULT_LOCALE,
      developer: createDeveloper(),
      locales: createLocales(),
      origin: APP_ID,
      cursor: false,
      permissions: {
        systemXHR: { description: '跨域请求 B 站接口与音频 CDN' },
        'audio-channel-content': { description: 'content 音频通道，支持后台播放与音量键控制' },
        'desktop-notification': { description: '后台播放时显示当前曲目通知' },
        volumemanager: { description: '通过系统音量管理器调节 content 音频通道音量' },
        'feature-detection': { description: '读取内存、键盘等设备能力以适配界面' },
        'device-storage:music': { description: '读取音乐存储可用空间', access: 'readonly' },
      },
    },
  }
}

export default createManifest
