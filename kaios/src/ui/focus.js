/**
 * D-pad 方向键焦点管理（不依赖浏览器原生 focus 顺序）。
 *
 * - 只在可见的 [data-focusable] 元素间移动；
 * - 过滤 display:none / aria-hidden="true" 的祖先（overlay 打开时主界面整体 aria-hidden）；
 * - 方向键按 bounding rect 选择当前方向上最近的可聚焦元素；
 * - 选中 INPUT 时同步原生 focus 以便输入法弹出。
 */

export function createFocusManager(root) {
  let current = null
  let currentKey = ''

  function isHidden(el) {
    let node = el
    while (node && node !== root && node.nodeType === 1) {
      if (
        node.getAttribute('aria-hidden') === 'true' ||
        node.hidden ||
        (node.classList && node.classList.contains('hidden'))
      ) {
        return true
      }
      node = node.parentNode
    }
    return false
  }

  function items() {
    const all = root.querySelectorAll('[data-focusable]')
    const out = []
    for (let i = 0; i < all.length; i++) {
      const el = all[i]
      if (el.disabled) continue
      if (isHidden(el)) continue
      const rect = el.getBoundingClientRect()
      if (
        rect.width === 0 &&
        rect.height === 0 &&
        el.offsetParent === null
      ) {
        continue
      }
      out.push(el)
    }
    return out
  }

  function setCurrent(el, scroll) {
    if (!el) return
    if (current && current !== el && current.classList) {
      current.classList.remove('focused')
    }
    if (
      current &&
      current !== el &&
      current.tagName === 'INPUT' &&
      current.blur
    ) {
      try {
        current.blur()
      } catch (e) {}
    }
    current = el
    currentKey = el.getAttribute('data-focus-key') || ''
    if (el.classList) el.classList.add('focused')
    if (el.tagName === 'INPUT' && el.focus) {
      try {
        el.focus()
      } catch (e) {}
    }
    if (scroll && el.scrollIntoView) {
      try {
        el.scrollIntoView({ block: 'nearest', inline: 'nearest' })
      } catch (e) {
        try {
          el.scrollIntoView(false)
        } catch (e2) {}
      }
    }
  }

  function refresh(preferredKey) {
    const list = items()
    if (!list.length) {
      if (current && current.classList) current.classList.remove('focused')
      current = null
      currentKey = ''
      return null
    }
    const wanted =
      preferredKey !== undefined && preferredKey !== null
        ? preferredKey
        : currentKey
    let target = null
    if (wanted) {
      for (let i = 0; i < list.length; i++) {
        if (list[i].getAttribute('data-focus-key') === wanted) {
          target = list[i]
          break
        }
      }
    }
    if (!target && current && list.indexOf(current) >= 0) target = current
    if (!target) target = list[0]
    setCurrent(target, false)
    return target
  }

  function focusKey(key, scroll) {
    const list = items()
    for (let i = 0; i < list.length; i++) {
      if (list[i].getAttribute('data-focus-key') === key) {
        setCurrent(list[i], scroll !== false)
        return true
      }
    }
    return false
  }

  function move(dir) {
    const list = items()
    if (!list.length) return false
    if (!current || list.indexOf(current) < 0) {
      setCurrent(list[0], true)
      return true
    }
    const from = current.getBoundingClientRect()
    if (!from.width && !from.height) {
      const i = list.indexOf(current)
      const step = dir === 'up' || dir === 'left' ? -1 : 1
      const next = Math.max(0, Math.min(list.length - 1, i + step))
      setCurrent(list[next], true)
      return true
    }
    const fx = from.left + from.width / 2
    const fy = from.top + from.height / 2
    let best = null
    let bestScore = Infinity
    for (let i = 0; i < list.length; i++) {
      const el = list[i]
      if (el === current) continue
      const rect = el.getBoundingClientRect()
      if (!rect.width && !rect.height) continue
      const cx = rect.left + rect.width / 2
      const cy = rect.top + rect.height / 2
      const dx = cx - fx
      const dy = cy - fy
      let primary
      let orth
      if (dir === 'down') {
        if (dy <= 2) continue
        primary = dy
        orth = Math.abs(dx)
      } else if (dir === 'up') {
        if (dy >= -2) continue
        primary = -dy
        orth = Math.abs(dx)
      } else if (dir === 'right') {
        if (dx <= 2) continue
        primary = dx
        orth = Math.abs(dy)
      } else {
        if (dx >= -2) continue
        primary = -dx
        orth = Math.abs(dy)
      }
      const score = primary + orth * 2.2
      if (score < bestScore) {
        bestScore = score
        best = el
      }
    }
    if (!best) return false
    setCurrent(best, true)
    return true
  }

  function activate() {
    if (!current || !document.body.contains(current)) {
      const first = refresh()
      if (first && first.tagName !== 'INPUT') {
        try {
          first.click()
        } catch (e) {}
        return true
      }
      return false
    }
    try {
      current.click()
      return true
    } catch (e) {
      return false
    }
  }

  return {
    refresh,
    move,
    activate,
    focusKey,
    getKey: function () {
      return currentKey
    },
    getCurrent: function () {
      return current
    },
  }
}

export default { createFocusManager }
