/**
 * 登录浮层：TV 端扫码登录二维码 + 登录态资料。
 */

import { h, clear, focusable, setText } from '../dom.js'
import { encode as qrEncode } from '../../core/qr_encode.js'
import { errorMessage } from '../../core/format.js'
import * as auth from '../../core/auth.js'
import * as session from '../../core/session.js'

function drawQr(canvas, text) {
  let qr
  try {
    qr = qrEncode(text)
  } catch (e) {
    console.warn('[Login] 二维码编码失败:', e && e.message)
    return false
  }
  const quiet = 4
  const target = 150
  const scale = Math.max(1, Math.floor(target / (qr.size + quiet * 2)))
  const dim = (qr.size + quiet * 2) * scale
  canvas.width = dim
  canvas.height = dim
  const ctx = canvas.getContext('2d')
  if (!ctx) return false
  ctx.fillStyle = '#ffffff'
  ctx.fillRect(0, 0, dim, dim)
  ctx.fillStyle = '#000000'
  for (let r = 0; r < qr.size; r++) {
    const row = qr.modules[r]
    for (let c = 0; c < qr.size; c++) {
      if (row[c]) {
        ctx.fillRect(
          (c + quiet) * scale,
          (r + quiet) * scale,
          scale,
          scale
        )
      }
    }
  }
  return true
}

export function createLoginView(app) {
  let container = null
  let unsubAuth = null
  let countdownTimer = null
  let countdownNode = null

  function restartQr() {
    auth.startLogin().catch(function () {
      // 失败状态由 auth.subscribe 驱动的 render 展示
    })
  }

  function updateCountdown() {
    if (!countdownNode) return
    const snap = auth.snapshot()
    if (snap.status === 'waiting' && snap.remaining > 0) {
      setText(countdownNode, '有效期约 ' + snap.remaining + ' 秒')
    } else {
      setText(countdownNode, '')
    }
    app.updateSoftkeys()
  }

  function renderProfile(snap) {
    clear(container)
    countdownNode = null
    const user = session.snapshot()
    container.appendChild(
      h('div', { class: 'login-view' }, [
        h('div', { class: 'login-title', text: 'B 站账号' }),
        h('div', { class: 'login-card' }, [
          h('div', { class: 'login-avatar', text: '♪' }),
          h('div', {
            class: 'login-name',
            text: user.uname || 'B站用户',
          }),
          h('div', {
            class: 'login-mid',
            text: 'UID ' + (user.mid || '未知'),
          }),
          h('div', {
            class: 'login-hint',
            text: '已登录；Cookie 过期后需重新扫码',
          }),
        ]),
        h(
          'button',
          focusable('login-logout', {
            type: 'button',
            class: 'small-btn danger wide',
            text: '退出登录',
            onClick: async function () {
              await auth.logout()
              app.toast('已退出登录')
              restartQr()
            },
          })
        ),
      ])
    )
    app.refreshFocus('login-logout')
  }

  function render(snap) {
    if (!container) return
    if (session.isLoggedIn()) {
      renderProfile(snap)
      app.updateSoftkeys()
      return
    }
    clear(container)
    countdownNode = null
    const children = []
    children.push(h('div', { class: 'login-title', text: '扫码登录 B 站' }))

    if (snap.qrUrl && snap.status !== 'error' && snap.status !== 'expired') {
      const canvas = h('canvas', {
        class: 'qr-canvas',
        'aria-label': '登录二维码',
      })
      const ok = drawQr(canvas, snap.qrUrl)
      if (ok) {
        children.push(h('div', { class: 'qr-wrap' }, canvas))
      } else {
        children.push(
          h('div', { class: 'status-box error', text: '二维码生成失败' })
        )
      }
    } else if (snap.status === 'loading') {
      children.push(
        h('div', { class: 'qr-placeholder', text: '正在获取二维码…' })
      )
    } else {
      children.push(
        h('div', {
          class: 'qr-placeholder',
          text:
            snap.status === 'expired'
              ? '二维码已失效'
              : snap.status === 'error'
                ? '无法获取二维码'
                : '准备获取二维码…',
        })
      )
    }

    const statusLine = h('div', {
      class: 'login-status' + (snap.status === 'error' ? ' error' : ''),
      text: snap.message || '',
    })
    children.push(statusLine)
    countdownNode = h('div', { class: 'login-countdown', text: '' })
    children.push(countdownNode)
    children.push(
      h('div', {
        class: 'login-hint',
        text: '手机哔哩哔哩 → 我的 → 扫一扫',
      })
    )
    children.push(
      h(
        'button',
        focusable('login-retry', {
          type: 'button',
          class: 'primary-btn',
          text:
            snap.status === 'waiting' || snap.qrUrl
              ? '刷新二维码'
              : '重新获取二维码',
          onClick: restartQr,
        })
      )
    )
    container.appendChild(h('div', { class: 'login-view' }, children))
    updateCountdown()
    app.refreshFocus('login-retry')
    app.updateSoftkeys()
  }

  return {
    mount: function (node) {
      container = node
      unsubAuth = auth.subscribe(render)
      const snap = auth.snapshot()
      render(snap)
      if (
        !session.isLoggedIn() &&
        (snap.status === 'idle' ||
          snap.status === 'expired' ||
          snap.status === 'error')
      ) {
        restartQr()
      }
      countdownTimer = setInterval(updateCountdown, 1000)
    },
    unmount: function () {
      if (unsubAuth) unsubAuth()
      unsubAuth = null
      if (countdownTimer) {
        clearInterval(countdownTimer)
        countdownTimer = null
      }
      if (!session.isLoggedIn()) {
        auth.stopLogin(true)
      }
      countdownNode = null
      container = null
    },
    getInitialFocusKey: function () {
      return session.isLoggedIn() ? 'login-logout' : 'login-retry'
    },
    getSoftkeys: function () {
      const snap = auth.snapshot()
      if (session.isLoggedIn()) {
        return { left: '退出', center: '已登录', right: '返回' }
      }
      const center =
        snap.status === 'waiting' && snap.remaining > 0
          ? snap.remaining + 's'
          : ''
      return { left: '刷新', center: center, right: '返回' }
    },
    softLeft: function () {
      if (session.isLoggedIn()) {
        auth
          .logout()
          .then(function () {
            app.toast('已退出登录')
            restartQr()
          })
          .catch(function (e) {
            app.toast('退出登录失败：' + errorMessage(e))
          })
      } else {
        restartQr()
      }
    },
  }
}
