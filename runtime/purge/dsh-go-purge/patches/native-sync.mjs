// 只做一件事：把仓库里的原生界面目录重新拷一份到 ~/.dsh/dsh-go/plugins/dsh-go-purge/。
//
// 为什么不复用 install.sh：它会先建补丁备份，撞上「引擎里已经有补丁」就直接报错退出
// （防止把已打补丁的状态当成原始状态存起来）。而副本落后这件事跟补丁无关——
// 代码早就同步好了，缺的只是那一份拷贝。
//
// 用法：node native-sync.mjs <home> <repoRoot>
import fs from 'node:fs'
import path from 'node:path'
import { syncNative } from '../lib/sync.js'

const home = process.argv[2]
const root = process.argv[3]
const logPath = path.join(home, 'dsh-purge', 'settle.log')

function log(step, detail, extra = {}) {
  try {
    fs.appendFileSync(logPath, JSON.stringify({ at: new Date().toISOString(), step, detail, ...extra }) + String.fromCharCode(10))
  } catch { /* 写不进不影响结果 */ }
}

const statePath = path.join(home, 'dsh-purge', 'update-state.json')
function setState(obj) {
  try { fs.writeFileSync(statePath, JSON.stringify(obj)) } catch { /* 同上 */ }
}

const from = (() => {
  try { return JSON.parse(fs.readFileSync(path.join(home, 'dsh-go', 'plugins', 'dsh-go-purge', 'package.json'), 'utf8')).version || '' } catch { return '' }
})()

log('native-sync', 'start', { from, root })
let r = null
try {
  r = syncNative(root)
} catch (error) {
  r = { ok: false, error: String(error?.message || error) }
}

const ok = r && r.ok === true
log('native-sync', ok ? 'ok' : 'failed', { copied: r?.copied, skipped: r?.skipped, error: r?.error })
setState({
  status: ok ? 'done' : 'done-with-problems',
  from,
  to: ok ? (() => { try { return JSON.parse(fs.readFileSync(path.join(home, 'dsh-go', 'plugins', 'dsh-go-purge', 'package.json'), 'utf8')).version || '' } catch { return '' } })() : from,
  via: 'native-sync',
  problems: ok ? [] : ['原生副本没同步：' + String(r?.error || (r?.skipped || []).join(',') || '未知').slice(0, 60)],
  at: new Date().toISOString(),
})
process.exit(ok ? 0 : 1)