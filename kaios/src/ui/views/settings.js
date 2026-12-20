/**
 * 设置页：账号、音质、音量、屏幕常亮、设备信息、关于。
 */

import { h, clear, focusable } from '../dom.js'
import { APP_VERSION, QUALITY_OPTIONS, QUALITY_LABELS } from '../../core/config.js'
import { formatBytes } from '../../core/format.js'
import { errorText } from '../components/trackList.js'
import * as session from '../../core/session.js'
import * as auth from '../../core/auth.js'
import * as settings from '../../core/settings.js'
import * as player from '../../core/player.js'
import {
  power,
  deviceCapabilities,
  deviceStorage,
  http,
  platformName,
  platformTarget,
} from '@platform'

export function createSettingsView(app) {
  const state = {
    info: null,
    freeSpace: null,
    infoLoading: false,
    infoError: '',
  }
  let container = null
  let infoRequestId = 0

  async function loadDeviceInfo(force) {
    if (state.infoLoading) return
    if (state.info && !force) return
    const myId = ++infoRequestId
    const startKey = app.getFocusedKey()
    state.infoLoading = true
    state.infoError = ''
    if (container) {
      render()
      app.refreshFocus(startKey)
    }
    try {
      const results = await Promise.all([
        deviceCapabilities.info().catch(function (e) {
          return null
        }),
        deviceStorage.freeSpace('music').catch(function () {
          return null
        }),
      ])
      if (myId !== infoRequestId) return
      state.info = results[0]
      state.freeSpace = results[1]
      state.infoLoading = false
      if (container) {
        const currentKey = app.getFocusedKey()
        render()
        app.refreshFocus(currentKey || startKey)
      }
    } catch (e) {
      if (myId !== infoRequestId) return
      state.infoLoading = false
      state.infoError = errorText(e)
      if (container) {
        const currentKey = app.getFocusedKey()
        render()
        app.refreshFocus(currentKey || startKey)
      }
    }
  }

  async function doVolume(action, label) {
    let result = ''
    try {
      result = await player[action]()
    } catch (e) {
      result = 'none'
    }
    if (result === 'system') {
      app.toast('已触发系统' + label)
    } else if (result === 'element' || result === 'shown') {
      const snap = player.getSnapshot()
      app.toast(
        action === 'volumeShow'
          ? '应用内音量 ' + Math.round((snap.volume || 0) * 100) + '%'
          : '应用内音量已调整至 ' + Math.round((snap.volume || 0) * 100) + '%'
      )
    } else {
      app.toast('当前设备不支持音量控制')
    }
  }

  function section(title, children) {
    return h('section', { class: 'card' }, [
      h('div', { class: 'card-title', text: title }),
      h('div', { class: 'card-body' }, children),
    ])
  }

  function render() {
    if (!container) return
    clear(container)
    const body = h('div', { class: 'view-body settings-body' })
    container.appendChild(body)

    const snap = session.snapshot()
    const loggedIn = session.isLoggedIn()

    // 账号
    if (loggedIn) {
      body.appendChild(
        section('B 站账号', [
          h('div', {
            class: 'info-line strong',
            text: '已登录：' + (snap.uname || 'B站用户'),
          }),
          h('div', {
            class: 'info-line',
            text: 'UID ' + (snap.mid || '未知') + ' · 登录态仅保存在本机',
          }),
          h(
            'button',
            focusable('settings-logout', {
              type: 'button',
              class: 'small-btn',
              text: '退出登录',
              onClick: async function () {
                await auth.logout()
                app.toast('已退出登录')
              },
            })
          ),
        ])
      )
    } else {
      body.appendChild(
        section('B 站账号', [
          h('div', {
            class: 'info-line',
            text: '登录后可查看 B 站收藏夹；本地收藏与推荐无需登录',
          }),
          h(
            'button',
            focusable('settings-login', {
              type: 'button',
              class: 'primary-btn',
              text: '扫码登录 B 站账号',
              onClick: function () {
                app.openLogin()
              },
            })
          ),
        ])
      )
    }

    // 音质
    const quality = settings.getQuality()
    const qualityRow = h('div', { class: 'btn-row' })
    for (let i = 0; i < QUALITY_OPTIONS.length; i++) {
      const q = QUALITY_OPTIONS[i]
      qualityRow.appendChild(
        h(
          'button',
          focusable('settings-quality-' + q.id, {
            type: 'button',
            class:
              'mode-btn' + (quality === q.id ? ' active' : ''),
            text: q.label,
            onClick: function () {
              settings.setQuality(q.id)
              app.toast('已切换音质：' + QUALITY_LABELS[q.id] + '（下一首生效）')
            },
          })
        )
      )
    }
    body.appendChild(
      section('播放音质', [
        qualityRow,
        h('div', {
          class: 'info-line dim',
          text: '当前：' + (QUALITY_LABELS[quality] || quality) + ' · 下一首开始生效',
        }),
      ])
    )

    // 音量
    body.appendChild(
      section('音量', [
        h('div', { class: 'btn-row' }, [
          h(
            'button',
            focusable('settings-vol-down', {
              type: 'button',
              class: 'small-btn',
              text: '音量 −',
              onClick: function () {
                doVolume('volumeDown', '音量降低')
              },
            })
          ),
          h(
            'button',
            focusable('settings-vol-up', {
              type: 'button',
              class: 'small-btn',
              text: '音量 +',
              onClick: function () {
                doVolume('volumeUp', '音量升高')
              },
            })
          ),
        ]),
        h(
          'button',
          focusable('settings-vol-show', {
            type: 'button',
            class: 'small-btn wide',
            text: '显示音量面板',
            onClick: function () {
              doVolume('volumeShow', '音量面板')
            },
          })
        ),
      ])
    )

    // 屏幕常亮
    const keepAwake = settings.isKeepAwake()
    body.appendChild(
      section('屏幕', [
        h(
          'button',
          focusable('settings-keepawake', {
            type: 'button',
            class: 'mode-btn wide' + (keepAwake ? ' active' : ''),
            text: '保持屏幕常亮：' + (keepAwake ? '开' : '关'),
            onClick: async function () {
              const next = !settings.isKeepAwake()
              settings.setKeepAwake(next)
              const ok = await power.keepAwake(next)
              if (next && !ok) {
                settings.setKeepAwake(false)
                app.toast('当前设备不支持屏幕常亮')
              } else {
                app.toast(next ? '已开启屏幕常亮' : '已关闭屏幕常亮')
              }
            },
          })
        ),
      ])
    )

    // 设备信息
    const infoChildren = []
    if (state.infoLoading && !state.info) {
      infoChildren.push(h('div', { class: 'info-line', text: '正在读取设备信息…' }))
    }
    if (state.info) {
      const info = state.info
      const transport = http.describe()
      const keyboard =
        info.qwerty === true
          ? '全键盘'
          : info.qwerty === false
            ? '九宫格'
            : '未知'
      const memory =
        info.memoryMB != null ? info.memoryMB + ' MB' : '未知'
      let deviceText = info.brand || info.model ? [info.brand, info.model].filter(Boolean).join(' ') : '未知'
      infoChildren.push(
        h('div', { class: 'info-line', text: '平台：' + platformName }),
        h('div', { class: 'info-line', text: '目标：' + platformTarget }),
        h('div', { class: 'info-line', text: '键盘：' + keyboard + ' · 内存：' + memory }),
        h('div', { class: 'info-line', text: '设备：' + deviceText }),
        h('div', {
          class: 'info-line',
          text:
            '音乐存储剩余：' +
            (state.freeSpace != null ? formatBytes(state.freeSpace) : '未知'),
        }),
        h('div', {
          class: 'info-line',
          text:
            '网络：' +
            transport.transport +
            (transport.systemXHR ? '（systemXHR）' : '（CORS/fetch）'),
        })
      )
    }
    if (state.infoError) {
      infoChildren.push(
        h('div', { class: 'info-line error', text: state.infoError })
      )
    }
    infoChildren.push(
      h(
        'button',
        focusable('settings-refresh-info', {
          type: 'button',
          class: 'small-btn',
          text: state.infoLoading ? '刷新中…' : '刷新设备信息',
          onClick: function () {
            loadDeviceInfo(true)
          },
        })
      )
    )
    body.appendChild(section('设备信息', infoChildren))

    // 关于
    body.appendChild(
      section('关于', [
        h('div', {
          class: 'info-line strong',
          text: 'BiliMusic ' + APP_VERSION,
        }),
        h('div', {
          class: 'info-line dim',
          text: 'B 站音频播放器 · KaiOS 适配版',
        }),
        h('div', {
          class: 'info-line dim',
          text: '无应用内更新；升级请通过 KaiStore 或重新安装',
        }),
        h(
          'button',
          focusable('settings-github', {
            type: 'button',
            class: 'small-btn',
            text: '打开项目主页',
            onClick: function () {
              app.openUrl('https://github.com/NaivG/bilimusic')
            },
          })
        ),
      ])
    )
  }

  function refresh() {
    if (!container) return
    const prevKey = app.getFocusedKey()
    render()
    const got = app.refreshFocus(prevKey)
    if (got !== prevKey) {
      app.refreshFocus(session.isLoggedIn() ? 'settings-logout' : 'settings-login')
    }
    app.updateSoftkeys()
  }

  return {
    mount: function (node) {
      container = node
      render()
      if (!state.info && !state.infoLoading) loadDeviceInfo(false)
    },
    unmount: function () {
      container = null
    },
    refresh: refresh,
    getInitialFocusKey: function () {
      return session.isLoggedIn() ? 'settings-logout' : 'settings-login'
    },
    getSoftkeys: function () {
      return {
        left: '刷新',
        center: '设置',
        right: '播放器',
      }
    },
    softLeft: function () {
      loadDeviceInfo(true)
      app.toast('正在刷新设备信息')
    },
  }
}
