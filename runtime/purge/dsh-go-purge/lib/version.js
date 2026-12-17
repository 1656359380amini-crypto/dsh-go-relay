// 版本号：一处读，两边用。
//
// 为什么要单独立一个文件：index.js 会 import tools.js，tools.js 再回头 import index.js
// 就成了循环依赖。版本信息两边都要，所以抽出来。
//
// 为什么需要区分「运行中」和「磁盘」：
//   面板「更新」只换磁盘代码、不重启引擎进程。正在跑的模块还是旧的，
//   但版本号读的是磁盘 package.json —— 于是界面显示新版本、行为还是旧模块。
//   平板实测过一次：更新到 0.7.5 后、重启前，recover 仍按旧逻辑把「引用」判成拒绝，
//   而界面写着 0.7.5，用户以为已经修好了。
//
// RUNNING_VERSION 在模块被 import 时求值一次，之后不再变 —— 它代表「现在真正在跑的那份代码」。
// diskVersion() 每次现读 —— 它代表「下次重启会加载的那份」。
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

function readDisk() {
  try {
    const raw = fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')
    return String(JSON.parse(raw).version || '')
  } catch { return '' }
}

/** 本模块被加载时的磁盘版本。加载之后即使磁盘变了，这个值也不动。 */
export const RUNNING_VERSION = readDisk()

/** 磁盘上的当前版本（每次现读，会随更新变化）。 */
export function diskVersion() {
  return readDisk()
}

/**
 * 运行态和磁盘是否一致。false 说明「更新了但没重启」，界面上的版本号不可信。
 */
export function versionMismatch() {
  const disk = diskVersion()
  if (!disk || !RUNNING_VERSION) return false
  return disk !== RUNNING_VERSION
}

/** 原生界面副本（胶囊、面板骨架、按钮）在手机上的位置。 */
export function nativeDir(home) {
  return home ? path.join(String(home), 'dsh-go', 'plugins', 'dsh-go-purge') : ''
}

/**
 * 原生界面副本和仓库版本是否一致。
 *
 * 为什么需要单独判：原生副本是 install.sh 复制过去的一份独立拷贝，
 * 不在 profile 的模块图里，也不受 versionMismatch 管辖。
 * 只要有人手动 git pull 之后没跑收尾（install.sh / 面板更新都会跑），
 * 就会出现「插件代码是新的、胶囊和面板还是旧的」这种混合态：
 * 重启后 versionMismatch 两边都是新版本、不报警，副本滞后被静默忽略。
 *
 * @returns {{native: string, repo: string} | null} 一致或不判时返回 null
 */
/** 比版本号，只比前三段数字；a<b 返回负数。 */
function cmpVersion(a, b) {
  const pa = String(a).replace(/^v/, '').split('.').map((n) => parseInt(n, 10) || 0)
  const pb = String(b).replace(/^v/, '').split('.').map((n) => parseInt(n, 10) || 0)
  for (let i = 0; i < 3; i++) {
    const d = (pa[i] || 0) - (pb[i] || 0)
    if (d) return d
  }
  return 0
}

export function nativeMismatch(home) {
  const dir = nativeDir(home)
  if (!dir) return null
  const repo = diskVersion()
  if (!repo) return null
  try {
    const raw = fs.readFileSync(path.join(dir, 'package.json'), 'utf8')
    const native = String(JSON.parse(raw).version || '')
    if (!native) return null
    if (native === repo) return null
    // older 表示「副本比插件旧」。
    //
    // 为什么要分开：正常路径上副本总是和插件同一个版本（装的时候在同一个目录
    // 既写 profile 又建副本）。只有 profile 指向的目录和建副本时的目录不是同一个
    // 才会错位——比如开发者手动切了软链。这时副本可能反而比插件新，
    // 统一说「落后」会把人往错误方向引（实测踩过：面板写「落后 v0.8.3 → v0.8.2」，
    // 实际是插件目录停在 0.8.2、副本已经是 0.8.3）。
    return { native, repo, older: cmpVersion(native, repo) < 0 }
  } catch {
    // 目录不存在 = 这台机器没装原生副本（iOS 就没有），不是异常，不报
    return null
  }
}

/**
 * 插件仓库根目录（不是 lib/）。
 *
 * 必须回到上一级：install.sh、package.json 都在根上，
 * 只取 import.meta.url 的目录会拿到 lib/，拼出来的 install.sh 路径不存在（实测踩过）。
 * 测试要伪造位置时传一个目录进来，同样按「那是仓库根」处理。
 */
export function pluginRootFor(rootOverride) {
  const dir = rootOverride || path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
  try { return fs.realpathSync(dir) } catch { return dir }
}

/** 这个路径是不是在内存盘上（重启就清空）。 */
export function isTempPath(p) {
  return /^\/(tmp|dev\/shm|var\/tmp|run)(\/|$)/.test(String(p || ''))
}

/**
 * 插件自身是否装在内存盘上。
 *
 * 为什么要判这个：install.sh 会把仓库路径写进 profile（link:/tmp/xxx），
 * 重启一清空那条软链就悬空，App 读不到插件、胶囊和面板一起消失。
 * 0.8.2 起 install.sh 会自己搬走，但「手动 dsh plugin add /tmp/xxx」绕过脚本时
 * 只能靠这里在**重启之前**提醒。
 *
 * 为什么放在 version.js 而不是 dshgo.js：tools.js 也要用（模型调 purge_status 时
 * 第一眼就该看到装错位置了），而 tools.js 不能 import dshgo.js——dshgo 反过来
 * import 了 tools 的 patchAdvice，会成环。version.js 两边都不依赖。
 */
export function selfInTempDir(rootOverride) {
  return isTempPath(pluginRootFor(rootOverride))
}
