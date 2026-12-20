/**
 * 极简事件订阅器（替代框架，控制 KaiOS 2.5 上的启动开销）
 */
export function createEmitter() {
  let listeners = []
  return {
    subscribe(fn) {
      if (typeof fn !== 'function') return function () {}
      listeners.push(fn)
      return function unsubscribe() {
        const i = listeners.indexOf(fn)
        if (i >= 0) listeners.splice(i, 1)
      }
    },
    emit(payload) {
      const list = listeners.slice()
      for (let i = 0; i < list.length; i++) {
        try {
          list[i](payload)
        } catch (e) {
          console.error('[Emitter] listener error:', e)
        }
      }
    },
    clear() {
      listeners = []
    },
  }
}

export default { createEmitter }
