/**
 * AIoT Toolkit 编译配置（aiot build / release / server 都会读取本文件）
 *
 * 主要目的：压住开发构建的 JS 体积，避免 Vela 模拟器 / 手表上的 JS 引擎 OOM。
 *
 * 两道开关：
 *   1. devtool: false —— 默认不生成内联 source map；
 *   2. postHook 把开发模式的 minimizer 换成会 minify + mangle 的一档。
 *
 * 需要断点调试源码映射时，用环境变量显式打开：
 *   PowerShell: $env:VELA_DEV_SOURCEMAP='1'; npm run start
 *   bash:       VELA_DEV_SOURCEMAP=1 npm run start
 * 打开后仍会压缩（只额外附带 inline source map）；source map 期间产物会明显变大。
 */

const { rspack } = require('@rspack/core')

const KEEP_DEV_SOURCEMAP = process.env.VELA_DEV_SOURCEMAP === '1'

module.exports = {
  devtool: KEEP_DEV_SOURCEMAP ? 'inline-source-map' : false,

  /**
   * 开发构建也做压缩/混淆（与生产构建同款 SwcJsMinimizer，只是保留 console）。
   * 只改 development：release 构建的 minimizer 由工具链按生产参数创建，不重复处理。
   */
  postHook(config) {
    if (config.mode !== 'development') return
    config.optimization = config.optimization || {}
    config.optimization.minimize = true
    config.optimization.minimizer = [
      new rspack.SwcJsMinimizerRspackPlugin({
        minimizerOptions: {
          module: true,
          minify: true,
          mangle: true,
          compress: {},
        },
      }),
    ]
  },
}
