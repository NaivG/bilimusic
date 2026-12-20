/**
 * 极简 DOM 创建工具（不依赖 innerHTML 拼接业务数据，避免 XSS / 解析开销）
 */

export function clear(node) {
  if (!node) return
  while (node.firstChild) node.removeChild(node.firstChild)
}

function appendChild(node, child) {
  if (child === undefined || child === null || child === false) return
  if (Array.isArray(child)) {
    for (let i = 0; i < child.length; i++) appendChild(node, child[i])
    return
  }
  if (typeof child === 'string' || typeof child === 'number') {
    node.appendChild(document.createTextNode(String(child)))
    return
  }
  node.appendChild(child)
}

export function h(tag, props, children) {
  const node = document.createElement(tag)
  if (props) {
    const keys = Object.keys(props)
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i]
      const val = props[key]
      if (val === undefined || val === null || val === false) continue
      if (key === 'class') {
        node.className = val
      } else if (key === 'text') {
        node.textContent = val
      } else if (key === 'style' && typeof val === 'object') {
        const styles = Object.keys(val)
        for (let j = 0; j < styles.length; j++) {
          node.style[styles[j]] = val[styles[j]]
        }
      } else if (key.indexOf('on') === 0 && typeof val === 'function') {
        node.addEventListener(key.slice(2).toLowerCase(), val)
      } else if (key === 'dataset' && typeof val === 'object') {
        const ds = Object.keys(val)
        for (let j = 0; j < ds.length; j++) {
          if (val[ds[j]] !== undefined && val[ds[j]] !== null) {
            node.setAttribute(
              'data-' + ds[j].replace(/[A-Z]/g, function (m) {
                return '-' + m.toLowerCase()
              }),
              val[ds[j]]
            )
          }
        }
      } else if (val === true) {
        node.setAttribute(key, '')
      } else {
        node.setAttribute(key, val)
      }
    }
  }
  if (children !== undefined) {
    appendChild(node, children)
  } else if (arguments.length > 2) {
    for (let i = 2; i < arguments.length; i++) appendChild(node, arguments[i])
  }
  return node
}

/** 可聚焦元素的标准属性 */
export function focusable(key, extra) {
  const attrs = {
    'data-focusable': '',
    'data-focus-key': key,
  }
  if (extra) {
    const keys = Object.keys(extra)
    for (let i = 0; i < keys.length; i++) attrs[keys[i]] = extra[keys[i]]
  }
  return attrs
}

export function setText(node, text) {
  if (!node) return
  const value = text === undefined || text === null ? '' : String(text)
  if (node.textContent !== value) node.textContent = value
}

export function show(node, visible) {
  if (!node) return
  if (visible) node.classList.remove('hidden')
  else node.classList.add('hidden')
}

export default { clear, h, focusable, setText, show }
