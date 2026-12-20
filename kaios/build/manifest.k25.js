/**
 * KaiOS 2.5（Firefox 48 / Gecko 48）清单：manifest.webapp。
 *
 * 由 build.mjs 调用并写入 dist/k25/manifest.webapp，同时打进 bilimusic-2.5.zip 根部。
 */
import {
  APP_NAME,
  BACKGROUND_COLOR,
  DEFAULT_LOCALE,
  THEME_COLOR,
  createDeveloper,
  createK25Icons,
  createLocales,
  resolveVersion,
} from './manifest.helpers.js'

export function createManifest(options = {}) {
  const version = resolveVersion(options)

  return {
    name: APP_NAME,
    description: 'B站音乐播放器 · KaiOS 2.5',
    version,
    launch_path: '/index.html',
    type: 'privileged',
    origin: 'app://bilimusic.kaios',
    icons: createK25Icons(),
    developer: createDeveloper(),
    locales: createLocales(),
    default_locale: DEFAULT_LOCALE,
    theme_color: THEME_COLOR,
    background_color: BACKGROUND_COLOR,
    orientation: 'portrait',
    fullscreen: false,
    ime_default_softkey_bar: true,
    permissions: {
      systemXHR: { description: '跨域请求 B 站接口与音频 CDN' },
      'audio-channel-content': { description: 'content 音频通道，支持后台播放与音量键控制' },
      'desktop-notification': { description: '后台播放时显示当前曲目通知' },
      'feature-detection': { description: '读取内存、键盘等设备能力以适配界面' },
      'device-storage:music': { description: '读取音乐存储可用空间', access: 'readonly' },
    },
  }
}

export default createManifest
