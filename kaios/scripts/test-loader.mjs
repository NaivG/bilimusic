/**
 * Node 测试加载器：把 `@platform` 映射到真实平台实现（默认 k25，可用 KAIOS_TEST_TARGET 覆盖）。
 * 用于离线自检 core 的网络/会话/曲库与平台适配器的组合行为。
 */
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const DIR = path.dirname(fileURLToPath(import.meta.url))

export async function resolve(specifier, context, nextResolve) {
  if (specifier === '@platform') {
    const target = process.env.KAIOS_TEST_TARGET || 'k25'
    const file = path.resolve(DIR, '..', 'src', 'platform', target, 'index.js')
    return { url: pathToFileURL(file).href, shortCircuit: true }
  }
  return nextResolve(specifier, context)
}
