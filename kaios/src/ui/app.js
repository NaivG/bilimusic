/**
 * UI 应用外壳：页签、软键、焦点、迷你播放条、浮层与全局按键。
 *
 * 共享 UI 不直接调用任何 moz* / b2g* API；需要平台能力时只经 `@platform`
 * （这里只用到 openUrl / power，其余业务能力经 core 层）。
 */

import { h, clear, setText, focusable } from './dom.js'
import { createFocusManager } from './focus.js'
import { createCover } from './components/trackList.js'
import { createHomeView } from './views/home.js'
import { createSearchView } from './views/search.js'
import { createLibraryView } from './views/library.js'
import { createSettingsView } from './views/settings.js'
import { createPlayerView } from './views/player.js'
import { createLoginView } from './views/login.js'
import { openUrl, power } from '@platform'
import * as player from '../core/player.js'
import * as library from '../core/library.js'
import * as session from '../core/session.js'
import * as settings from '../core/settings.js'
import { getUserInfo } from '../core/bili_api.js'
import { trackKey } from '../core/tracks.js'
import { formatDuration, errorMessage } from '../core/format.js'

const TABS = [
  { id: 'home', label: '推荐' },
  { id: 'search', label: '搜索' },
  { id: 'library', label: '收藏' },
  { id: 'settings', label: '设置' },
]

export async function startApp(root) {
  if (!root) throw new Error('缺少应用根节点')

  await session.ready()
  await library.ready()
  settings.loadSettings()
  player.init()

  if (settings.isKeepAwake()) {
    try {
      power.keepAwake(true).catch(function () {})
    } catch (e) {}
  }

  if (session.isLoggedIn() && !session.snapshot().uname) {
    getUserInfo()
      .then(function (info) {
        if (info && info.isLogin) session.updateProfile(info)
      })
      .catch(function () {})
  }

  clear(root)

  /* ------------------------------------------------------------ DOM 骨架 */

  const tabButtons = {}
  const tabbar = h('header', { class: 'tabbar' })
  for (let i = 0; i < TABS.length; i++) {
    const tab = TABS[i]
    const btn = h(
      'button',
      focusable('tab-' + tab.id, {
        type: 'button',
        class: 'tab',
        text: tab.label,
        onClick: function () {
          onTabClick(tab.id)
        },
      })
    )
    tabButtons[tab.id] = btn
    tabbar.appendChild(btn)
  }

  const content = h('main', { id: 'content', class: 'content' })

  const miniCoverHost = h('span', { class: 'mini-cover-host' })
  const miniTitle = h('div', { class: 'mini-title', text: '' })
  const miniSub = h('div', { class: 'mini-sub', text: '' })
  const miniStatus = h('div', { class: 'mini-status', text: '' })
  const miniProgressFill = h('div', { class: 'mini-progress-fill' })
  const miniProgressBar = h('div', { class: 'mini-progress' }, [miniProgressFill])
  const mini = h(
    'div',
    {
      class: 'mini hidden',
      'aria-hidden': 'true',
      role: 'button',
      'data-focusable': '',
      'data-focus-key': 'mini-player',
      onClick: function () {
        openPlayer()
      },
    },
    [
      miniCoverHost,
      h('div', { class: 'mini-meta' }, [miniTitle, miniSub]),
      miniStatus,
      miniProgressBar,
    ]
  )

  const shell = h('div', { id: 'shell', class: 'shell' }, [
    tabbar,
    content,
    mini,
  ])
  const overlay = h('div', {
    id: 'overlay',
    class: 'overlay hidden',
    'aria-hidden': 'true',
  })
  const softLeftEl = h('span', {
    id: 'soft-left',
    class: 'soft-label',
    text: '',
  })
  const softCenterEl = h('span', {
    id: 'soft-center',
    class: 'soft-center',
    text: '',
  })
  const softRightEl = h('span', {
    id: 'soft-right',
    class: 'soft-label right',
    text: '',
  })
  const softkeys = h('div', { id: 'softkeys', class: 'softkeys' }, [
    softLeftEl,
    softCenterEl,
    softRightEl,
  ])
  const toast = h('div', {
    id: 'toast',
    class: 'toast hidden',
    role: 'status',
  })

  root.appendChild(shell)
  root.appendChild(overlay)
  root.appendChild(softkeys)
  root.appendChild(toast)

  const focusManager = createFocusManager(root)

  /* -------------------------------------------------------------- 状态 */

  let activeTab = 'home'
  let currentView = null
  let openedOverlay = null
  let lastShellFocusKey = 'tab-home'
  let softkeyCache = ''
  let toastTimer = null
  let miniKey = ''

  /* ------------------------------------------------------------- 视图 */

  const app = {
    openPlayer: function () {
      openPlayer()
    },
    openLogin: function () {
      openLogin()
    },
    closeOverlay: function () {
      return closeOverlay()
    },
    switchTab: function (tab, opts) {
      switchTab(tab, opts)
    },
    toast: function (message) {
      showToast(message)
    },
    refreshFocus: function (key) {
      focusManager.refresh(key)
      return focusManager.getKey()
    },
    getFocusedKey: function () {
      return focusManager.getKey()
    },
    updateSoftkeys: function () {
      updateSoftkeys()
    },
    openUrl: function (url) {
      try {
        openUrl(url).catch(function (e) {
          showToast('无法打开链接：' + errorMessage(e))
        })
      } catch (e) {
        showToast('无法打开链接')
      }
    },
  }

  const views = {
    home: createHomeView(app),
    search: createSearchView(app),
    library: createLibraryView(app),
    settings: createSettingsView(app),
  }

  /* ---------------------------------------------------------- 外壳渲染 */

  function updateTabs() {
    for (let i = 0; i < TABS.length; i++) {
      const id = TABS[i].id
      const btn = tabButtons[id]
      if (id === activeTab) btn.classList.add('active')
      else btn.classList.remove('active')
    }
  }

  function showToast(message) {
    setText(toast, message || '')
    toast.classList.remove('hidden')
    if (toastTimer) clearTimeout(toastTimer)
    toastTimer = setTimeout(function () {
      toast.classList.add('hidden')
      toastTimer = null
    }, 2000)
  }

  function updateMini(snap) {
    const track = snap.current
    if (!track) {
      mini.classList.add('hidden')
      mini.setAttribute('aria-hidden', 'true')
      miniKey = ''
      return
    }
    mini.classList.remove('hidden')
    mini.removeAttribute('aria-hidden')
    const key = trackKey(track)
    if (key !== miniKey) {
      miniKey = key
      clear(miniCoverHost)
      miniCoverHost.appendChild(createCover(track.cover, 'cover-mini'))
    }
    setText(miniTitle, track.title)
    setText(miniSub, track.artist)
    const dur = snap.duration || track.duration || 0
    const rawPos = snap.position || 0
    const pos = dur > 0 ? Math.max(0, Math.min(dur, rawPos)) : Math.max(0, rawPos)
    miniProgressFill.style.width =
      (dur > 0 ? Math.min(100, (pos / dur) * 100) : 0) + '%'
    let status = ''
    if (snap.status === 'loading') {
      status = Math.floor((snap.loadingProgress || 0) * 100) + '%'
    } else if (snap.status === 'playing') {
      status = '▶'
    } else if (snap.status === 'paused') {
      status = '❚❚'
    } else if (snap.status === 'error') {
      status = '!'
    }
    setText(miniStatus, status)
    mini.setAttribute(
      'aria-label',
      '正在播放 ' + track.title + ' - ' + track.artist
    )
  }

  function updateSoftkeys() {
    let labels
    if (openedOverlay) {
      labels = openedOverlay.instance.getSoftkeys
        ? openedOverlay.instance.getSoftkeys()
        : { left: '返回', center: '', right: '返回' }
    } else if (currentView && currentView.getSoftkeys) {
      labels = currentView.getSoftkeys()
    } else {
      labels = { left: '', center: '', right: '' }
    }
    const left = labels.left || ''
    const center = labels.center || ''
    const right = labels.right || ''
    const key = left + '|' + center + '|' + right
    if (key === softkeyCache) return
    softkeyCache = key
    setText(softLeftEl, left)
    setText(softCenterEl, center)
    setText(softRightEl, right)
  }

  /* -------------------------------------------------------------- 页签 */

  function onTabClick(id) {
    if (openedOverlay) closeOverlay()
    if (id === activeTab && currentView) {
      focusManager.refresh('tab-' + id)
      updateSoftkeys()
      return
    }
    switchTab(id)
  }

  function switchTab(tab, opts) {
    if (!views[tab]) return
    if (openedOverlay) closeOverlay()
    if (currentView && currentView !== views[tab] && currentView.unmount) {
      currentView.unmount()
    }
    activeTab = tab
    currentView = views[tab]
    updateTabs()
    clear(content)
    currentView.mount(content)
    const focusKey =
      (opts && opts.focusKey) ||
      (currentView.getInitialFocusKey
        ? currentView.getInitialFocusKey()
        : 'tab-' + tab)
    lastShellFocusKey = focusKey
    focusManager.refresh(focusKey)
    updateSoftkeys()
  }

  /* -------------------------------------------------------------- 浮层 */

  function openOverlay(type) {
    if (openedOverlay) return
    lastShellFocusKey = focusManager.getKey() || lastShellFocusKey
    const instance =
      type === 'player' ? createPlayerView(app) : createLoginView(app)
    openedOverlay = { type: type, instance: instance }
    clear(overlay)
    overlay.classList.remove('hidden')
    overlay.setAttribute('aria-hidden', 'false')
    shell.setAttribute('aria-hidden', 'true')
    instance.mount(overlay)
    const key = instance.getInitialFocusKey
      ? instance.getInitialFocusKey()
      : null
    focusManager.refresh(key)
    updateSoftkeys()
  }

  function openPlayer() {
    const snap = player.getSnapshot()
    if (!snap.current) {
      showToast('还没有播放中的歌曲')
      return
    }
    openOverlay('player')
  }

  function openLogin() {
    openOverlay('login')
  }

  function closeOverlay() {
    if (!openedOverlay) return false
    const inst = openedOverlay.instance
    openedOverlay = null
    if (inst && inst.unmount) inst.unmount()
    clear(overlay)
    overlay.classList.add('hidden')
    overlay.setAttribute('aria-hidden', 'true')
    shell.removeAttribute('aria-hidden')
    if (currentView && currentView.refresh) currentView.refresh()
    const targetKey = lastShellFocusKey || 'tab-' + activeTab
    const got = focusManager.refresh(targetKey) && focusManager.getKey()
    if (
      got !== targetKey &&
      currentView &&
      currentView.getInitialFocusKey
    ) {
      focusManager.refresh(currentView.getInitialFocusKey())
    }
    updateSoftkeys()
    return true
  }

  /* ------------------------------------------------------------ 按键动作 */

  function handleSoftLeft() {
    if (openedOverlay && openedOverlay.instance.softLeft) {
      openedOverlay.instance.softLeft()
    } else if (currentView && currentView.softLeft) {
      currentView.softLeft()
    }
    updateSoftkeys()
  }

  function handleSoftRight() {
    if (openedOverlay) {
      closeOverlay()
    } else {
      openPlayer()
    }
  }

  function handleBack() {
    if (openedOverlay) {
      closeOverlay()
      return true
    }
    if (currentView && currentView.onBack && currentView.onBack()) {
      return true
    }
    if (activeTab !== 'home') {
      switchTab('home')
      return true
    }
    return false
  }

  function handleFavoriteShortcut() {
    if (!player.getSnapshot().current) {
      showToast('还没有播放中的歌曲')
      return
    }
    player
      .toggleFavoriteCurrent()
      .then(function (res) {
        if (!res.changed) {
          showToast('当前曲目无法收藏')
          return
        }
        showToast(res.added ? '已收藏到本地' : '已取消本地收藏')
      })
      .catch(function (e) {
        showToast('收藏失败：' + errorMessage(e))
      })
  }

  function handleVolumeShortcut() {
    Promise.resolve(player.volumeShow())
      .then(function (result) {
        if (result === 'system') {
          showToast('已显示系统音量')
        } else if (result === 'element' || result === 'shown') {
          const vol = Math.round((player.getSnapshot().volume || 0) * 100)
          showToast('应用内音量 ' + vol + '%')
        } else {
          showToast('当前设备不支持音量控制')
        }
      })
      .catch(function () {
        showToast('音量控制不可用')
      })
  }

  function handleKeydown(e) {
    const key = e.key
    const target = e.target
    const tag = target && target.tagName ? target.tagName : ''
    const isInput = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT'

    if (key === 'SoftLeft') {
      e.preventDefault()
      handleSoftLeft()
      return
    }
    if (key === 'SoftRight') {
      e.preventDefault()
      handleSoftRight()
      return
    }
    if (key === 'Backspace' || key === 'Escape') {
      if (isInput) {
        if (key === 'Escape') {
          try {
            target.blur()
          } catch (err) {}
          e.preventDefault()
        }
        return
      }
      if (handleBack()) e.preventDefault()
      return
    }
    if (key === 'EndCall') {
      // 交给系统退出应用
      return
    }
    if (isInput) {
      if (key === 'Enter' && activeTab === 'search' && !openedOverlay) {
        e.preventDefault()
        views.search.submit()
      }
      return
    }
    if (
      key === 'ArrowUp' ||
      key === 'ArrowDown' ||
      key === 'ArrowLeft' ||
      key === 'ArrowRight'
    ) {
      e.preventDefault()
      const dir =
        key === 'ArrowUp'
          ? 'up'
          : key === 'ArrowDown'
            ? 'down'
            : key === 'ArrowLeft'
              ? 'left'
              : 'right'
      focusManager.move(dir)
      return
    }
    if (key === 'Enter') {
      e.preventDefault()
      focusManager.activate()
      return
    }
    if (key === '5') {
      e.preventDefault()
      player.toggle()
      return
    }
    if (key === '4') {
      e.preventDefault()
      player.prev()
      return
    }
    if (key === '6') {
      e.preventDefault()
      player.next(false)
      return
    }
    if (key === '*' || key === 'Star') {
      e.preventDefault()
      handleFavoriteShortcut()
      return
    }
    if (key === '#' || key === 'Hash') {
      e.preventDefault()
      handleVolumeShortcut()
    }
  }

  /* ---------------------------------------------------------- 订阅接线 */

  player.subscribe(function (snap) {
    updateMini(snap)
    updateSoftkeys()
  })

  library.subscribe(function () {
    updateMini(player.getSnapshot())
    if (!openedOverlay && currentView && currentView.refresh) {
      currentView.refresh()
    }
  })

  session.subscribe(function () {
    updateMini(player.getSnapshot())
    if (!openedOverlay && currentView && currentView.refresh) {
      currentView.refresh()
    }
  })

  settings.subscribe(function () {
    if (!openedOverlay && currentView && currentView.refresh) {
      currentView.refresh()
    }
    updateMini(player.getSnapshot())
    updateSoftkeys()
  })

  /* -------------------------------------------------------------- 事件 */

  document.addEventListener('keydown', handleKeydown)
  root.addEventListener('click', function (e) {
    const target = e.target
    if (!target || !target.closest) return
    const el = target.closest('[data-focusable]')
    if (!el) return
    const key = el.getAttribute('data-focus-key')
    // 页签点击后焦点应落到新页面内容，而不是弹回 tab 按钮
    if (key && key.indexOf('tab-') === 0) return
    if (key) focusManager.focusKey(key, false)
  })

  /* -------------------------------------------------------------- 启动 */

  updateMini(player.getSnapshot())
  switchTab('home')
  updateSoftkeys()
}

export default { startApp }
