// dsh-go 原生界面：输入框上方的状态条 + 点开的面板。
//
// 和旧实现的关键差别（旧实现把手机卡死过一次，见 native-diag.log 与操作记录）：
//   view 只返回静态骨架，值全是数据绑定 { $: 'data.x' }，一次计算都不做；
//   真正的取数在 data() 里，异步算完 emit 出去，30 秒一次。
// App 每次重绘都会调 view，把扫盘塞进 view 里等于每次重绘把整个引擎包目录扫一遍。
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { snapshot, patchSnapshot, invalidatePatches } from './view.js'
import { toggle, patchApply, patchRevert } from './ops.js'
import { readState, writeState, setEnabled } from './state.js'
import { appendDiag } from './home.js'
import { patchAdvice } from './tools.js'
import { updateText, stale, check as checkUpdate, clearUpdateCache, repoRoot, localVersion } from './update.js'
import { versionMismatch, diskVersion, RUNNING_VERSION, nativeMismatch, pluginRootFor, isTempPath, selfInTempDir } from './version.js'
import { syncNative } from './sync.js'
import { startUpdate, isUpdating, readUpdateState } from './updater.js'
import { probeGithub } from './netprobe.js'
import { unpackScript, downloadArchive } from './unpack-repo.js'
import { execFile, spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const PANEL_ID = 'status'
const ALERT_ID = 'purge-alert'
const REFRESH_MS = 30_000


/** 跑一条外部命令，收 stdout/stderr/退出码。永不抛错——调用方自己看 code。 */
function run(cwd, cmd, args, timeout = 30_000) {
  return new Promise((resolve) => {
    execFile(cmd, args, { cwd, timeout, maxBuffer: 4 * 1024 * 1024 }, (error, stdout, stderr) => {
      resolve({
        code: error ? (typeof error.code === 'number' ? error.code : 1) : 0,
        out: String(stdout || ''),
        err: String(stderr || (error && error.message) || ''),
      })
    })
  })
}

/** 算一份面板要用的数据。慢，只在 data() 里调。 */
/**
 * 造一个「内容没变就不发」的发送器。
 *
 * 为什么需要：状态条和面板各有一个 30 秒定时器，正常状态下每 30 秒都会把同一份
 * 数据重发一遍——App 收到等于没有变化，这次网络和渲染全白费，还会让 dsh-go 的
 * 原生界面诊断记一条「提示太频繁，已略过 /runtime/status/effects」。
 * 正常态（补丁 59/59、状态条空）因此变成完全静默，只有真变化才发。
 *
 * 用 WeakMap 而不是 Map：emitter 是函数，面板关掉后 Set 里会删掉它，
 * 但 Map 还攥着引用会漏内存；WeakMap 跟着函数一起被回收，不用手工清理。
 *
 * @returns 发送函数 (emit, payload) => void
 */
export function makeSendOnce() {
  const lastSent = new WeakMap()
  return (emit, payload) => {
    const sig = payload == null ? '' : JSON.stringify(payload)
    if (lastSent.get(emit) === sig) return
    lastSent.set(emit, sig)
    try {
      emit(payload)
    } catch {
      /* 这一个已关闭 */
    }
  }
}

/** 嵌入式运行时（iOS）：家目录在 App 沙箱容器里，引擎随 App 打包，
 *  没有 node_modules/@deepseek-ai 那套源码布局，补丁层天然没有落点。
 *  判定用家目录特征而不是 platform：iOS 上 process.platform 是 darwin，
 *  和 macOS 分不开，而 macOS 上 /opt/dsh 是真的存在的。 */
export function isEmbeddedRuntime() {
  const h = String(process.env.HOME || '')
  return /\/Containers\/Data\/Application\//.test(h) || /\/var\/mobile\/Containers\//.test(h)
}

/** 藏掉 App 自带的「插件」胶囊。
 *
 *  Android 上这事由 install.sh 第 3 步做；iOS 跑不了 shell，只能插件自己在 apply 里做。
 *  行为与脚本一致：只往 hide 数组追加 pluginCapsule，用户配的其它项原样保留；
 *  已经有了就跳过；文件解析不了先备份原文再重建，不丢用户配置。
 *
 *  @returns {'added'|'skip'|'failed'}
 */
export function hideBuiltinCapsule(home) {
  try {
    const dir = path.join(home, 'dsh-go')
    const p = path.join(dir, 'ui.json')

    // 只做一次，做完在 state 里记一笔。
    //
    // 为什么必须记：如果每次加载都写，用户手动把 pluginCapsule 从 hide 里删掉
    // （就是想恢复 App 自带的插件入口），下次启动又会被塞回去——手动操作被抹掉，
    // 而且没有任何办法永久恢复（除非停用插件）。记过之后就不再管这件事。
    let handled = false
    try { handled = readState(home).capsuleHandled === true } catch { /* 读不到就当没做过 */ }
    if (handled) {
      // 已经处理过就不再碰文件；但如果用户自己删了配置、连 hide 都没了，
      // 这里也不补——那是用户的显式选择。
      return 'skip'
    }

    // 目录可能不存在（iOS 全新装机时实测没有这一层）——建出来再写。
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true })

    let j = null
    if (fs.existsSync(p)) {
      try {
        const parsed = JSON.parse(fs.readFileSync(p, 'utf8'))
        // 合法 JSON 也可能是 null / 数组 / 字符串——直接当对象用会抛
        j = (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) ? parsed : null
      } catch {
        j = null
      }
      if (!j) {
        // 解析不了就不动它：原来这里会「备份 .bak 再用默认结构重建」，
        // 那等于把用户其它配置整份丢掉（重建出来只有 hide 一项），
        // 而 .bak 里那份还得靠人手动粘回去。宁可这次不隐藏入口，也不破坏用户文件。
        try { fs.copyFileSync(p, p + '.bak') } catch { /* 备份失败就算了 */ }
        return 'failed'
      }
    } else {
      j = { version: 1 }
    }

    if (!Array.isArray(j.hide)) j.hide = []
    if (!j.hide.includes('pluginCapsule')) {
      j.hide.push('pluginCapsule')
      fs.writeFileSync(p, JSON.stringify(j, null, 2) + '\n')
    }
    // 不管有没有真的写进去（本来就隐藏过也算处理过），都记一笔
    try {
      writeState(home, Object.assign({}, readState(home), { capsuleHandled: true }))
    } catch { /* 记不上就下次再来，最多重复写一次同一条 */ }
    return 'added'
  } catch {
    return 'failed'
  }
}

/**
 * 注入段位表：order → 段名 → 破甲是否压掉。
 *
 * 只列「没装额外插件、只装破甲」时会出现的那几段 —— 引擎自带的核心段。
 * 引擎里还定义了一堆工具段（PWSH / JOBS / PTY / LSP / SUBAGENT / MCP_SERVERS …），
 * 那些要装了对应插件才有；列进来会让用户对着一堆自己机器上没有的段名发懵。
 * 具体段位以引擎版本为准，这张表是示意。
 */
/**
 * 桥接是否支持 v2 组件（tabs 之类）。
 * v2 组件在旧版 dsh-go 上不渲染，整块面板会变成空白——比样式难看严重得多，
 * 所以按 runtime.json 的 dshGoBridge 版本判断，读不到就退回 v1。
 * 0.4.0 是实测支持 v2 的第一版（本机 1.9.2 App / bridge 0.4.0）。
 */
let v2Cache = null

function bridgeSupportsV2(homeArg) {
  // buildView 每次重绘都会调，缓存一下：runtime.json 在 App 生命周期里不会变。
  // 只缓存「读到了」的结果——读不到（比如文件还没生成）不缓存，下次重试。
  // 缓存按 home 分开存，配置里换了 home 不会被上一份的结论影响。
  const home = String(homeArg || process.env.DSH_HOME || '').trim() || path.join(os.homedir(), '.dsh')
  if (v2Cache && v2Cache.home === home) return v2Cache.value
  const candidates = [
    '/etc/dsh-app/runtime.json',
    path.join(home, 'dsh-app', 'runtime.json'),
    path.join(home, 'runtime.json'),
  ]
  for (const p of candidates) {
    try {
      const j = JSON.parse(fs.readFileSync(p, 'utf8'))
      const raw = String(j.dshGoBridge || '')
      const m = raw.match(/^(\d+)\.(\d+)/)
      if (!m) continue
      const maj = Number(m[1])
      const min = Number(m[2])
      v2Cache = { home, value: maj > 0 || min >= 4 }
      return v2Cache.value
    } catch { /* 这个位置没有，试下一个 */ }
  }
  return false
}

/** 最近一次 collect 算出来的摘要。hideAlert 要拿它当「隐藏的是哪一条」的指纹，
 *  又不能为了这一个字段重跑 collect（里面要扫补丁，几百毫秒）。 */
// 最近一次 collect 算出来的快照，按 home 分。
//
// 为什么不是几个散变量：buildView 的数据是「上一次 collect 的结果」，而 collect 与
// buildView 是两次独立调用（前者由 data() 触发、后者由 App 重绘触发）。用散变量时
// 两个 home 交替调用会互相覆盖，且四个值彼此关系只能靠变量名猜。改成一张表，
// 谁的就是谁的，四个值也是一组明确的快照。
const lastByHome = new Map()

/** 取某个 home 的上次快照；还没 collect 过就返回空壳（各字段按空值处理）。 */
function lastOf(home) {
  return lastByHome.get(home) || { summary: '', patchLines: [], layerLines: [], updateText: '' }
}
// 补丁明细与注入段位表的行也是由 collect 预先算好、buildView 直接展开成静态节点。
// 为什么不用 `children: { $: 'data.xxx' }` 绑定：App 解析「children 绑到数据」时会失败，
// 整块面板打不开（实测：只去掉这两处绑定就恢复正常）。callout/metric 这类字段级
// 绑定没问题，只有 children 不行。更新提示那一行同理——v2 的 text 空串也占高度，
// 没内容就不能生成节点（v1 没这个问题）。

const LAYER_MAP = [
  [-1000, 'HARNESS_IDENTITY', true],
  [0, 'DEPLOYMENT_PERSONA_PREFIX', true],
  [500, 'PLAN_POLICY', false],
  [600, 'TEAM_POLICY', false],
  [900, 'FILE_REFERENCE', false],
  // 基础工具各占一段（bash / 读 / 写 / 改 / 搜索…），这里合并成一行——
  // 用户不需要知道每个工具各占多少号，只要知道「中间这一大块是工具说明」。
  [1000, '各工具的使用说明（读文件、写文件、跑命令、搜索…）', false],
  [10000, 'HARNESS_SOURCE', false],
  [10100, 'WEB_SURFACE', false],
  [10200, 'DEPLOYMENT_PERSONA_SUFFIX', true],
]
export function collect(home, config, opts) {
  const snap = snapshot(home, config)
  const p = patchSnapshot(config?.aiRoot)
  // 剔掉反向补丁（#2/#3）：它们的 markers 写的就是官方原版文案，所以任何没打过补丁的
  // 引擎上都会判 applied——它们不改任何文件，只是「万一那段被别的补丁改花了，改回来」。
  // 留着它们会让分母从 58 变成 60，看着像 60 条都被改过。
  const rows = (Array.isArray(p?.rows) ? p.rows : []).filter((row) => row?.reverse !== true)
  // no_file 不能漏：core 在「candidates 命中但文件不存在」时会返回它，
  // 漏掉就会既不在明细里出现、又被 patchAdvice 算进待办，用户永远消不掉那条告警。
  const counts = { applied: 0, partial: 0, miss: 0, noNeedle: 0, noPkg: 0, drifted: 0, hit: 0, noFile: 0 }
  // 「要不要处理」不看状态本身，看 patchAdvice 怎么判——它认得哪些是手机端天然打不上、
  // 不用管的（比如只针对桌面 Web 端的补丁），自己重算会把它们误报成待办。
  let need = 0
  for (const row of rows) {
    const s = row?.status
    if (s === 'applied') counts.applied += 1
    else if (s === 'partial') counts.partial += 1
    else if (s === 'no_needle') counts.noNeedle += 1
    else if (s === 'no_pkg') counts.noPkg += 1
    else if (s === 'drifted') counts.drifted += 1
    else if (s === 'hit') counts.hit += 1
    else if (s === 'miss') counts.miss += 1
    else if (s === 'no_file') counts.noFile += 1
    // partial 单列，不进 need：它不是「该打没打上」，进 need 会和分子打架——
    // 它跟「待打」是两回事：待打要重跑 apply，partial 重跑也没用（那边本机就没有）。
    // 它也不该被说成「已全部生效」，所以单独给一档文案。
    if (s === 'partial') continue
    let advice = ''
    try { advice = patchAdvice(row) } catch { advice = '' }
    if (advice && !advice.includes('不用管')) need += 1
  }
  const applicable = rows.length - counts.noPkg
  // 分子只算真正打完的 applied。partial 单列一档（"N 条只改了一部分"）：
  //   · 算进分子会出现「5/5」却在文案里写「1 条只改了一部分」，数字和文字对不上；
  //   · 完全不算又会让它从面板上消失，用户不知道有东西没改全。
  // 分成「applied / partial / 待打 / 用不到」四档之后，四者相加正好等于 applicable。
  const effective = counts.applied || 0
  // 颜色要跟着严重程度走：注入层关掉、补丁被整体覆盖 → 红（bad）；
  // 只有个别补丁要处理 → 黄（warn）；一切正常 → 绿（good）。
  // 之前这里没考虑注入层关掉的情况，于是「提示词注入层已关闭」配的是绿色，
  // 看着像没事——那是最该让人看见的状态。
  // （旧的 brokenLayer 判断已合并到下面，跟着 APPLIED_FLOOR 一起用）
  // 手机端该打的补丁全打上了，就是「完全正常」——别让 N/M 的算法（M 里还含
  // 桌面专属的补丁）看着像没打完。注入层关着、或真有待办，再说别的。
  // 光看「有没有待办」不够：App 更新把补丁全部冲掉时，多数补丁会变成 no_needle /
  // miss 且带人工说明，patchAdvice 一律判「不用管」，need 反而是 0——那时不能算正常。
  // 所以再卡一道已生效条数（和 tools.js 里的 PATCH_BROKEN_THRESHOLD 同口径）。
  const APPLIED_FLOOR = 10
  // 判「补丁层被打穿」只用 applied，不含 partial——和 lib/tools.js 的 landedOf 同口径。
  //
  // 为什么不能把 partial 加进来：完全没打过补丁的干净引擎上，partial 本来就有 26 条
  // （补丁表给每条写了几套引擎版本的写法，本机只有其中一套，剩下的目标根本不存在）。
  // 把它算进「已生效」，applied=8 + partial=20 会被判成 landed=28 ≥ 10 → 面板绿灯
  // 「破甲能力完全正常」，而实际只打上了 8 条。partial 该做的是「提示需要看一眼」，
  // 不是「算进生效数」。
  const landed = effective
  const brokenLayer = rows.length > 0 && landed < APPLIED_FLOOR
  // hit = 「目标文件在，pattern 也匹配，但还没打」。它是「补丁没打上」最直接的信号。
  // 有两种补丁天然会在原版上显示 applied：把破甲文案改回官方说法的反向补丁（#2 #3），
  // 它们的「目标状态」就是原版，所以原版引擎上本来就满足。所以判断「有没有打补丁」
  // 不能只看 applied 的数量，要看还有多少条等着打。
  const reverted = counts.hit > 5
  // 正文为空不能算健康：密封件解不开、首次 seed 失败、或 prompt-inject.md 被清空时，
  // 实际注入的是空字符串，破甲一点都没在工作。以前这里只看补丁层和 enabled，
  // 那种时候面板照样绿灯、摘要写「破甲能力完全正常」，状态条也不出现。
  // tone 也要算它——否则会出现「摘要说注入正文是空的、底色却是绿的」这种自相矛盾。
  const hasBody = Number(snap.bytes) > 0 && snap.source !== 'empty'
  // 分类层整层消失（密文缺失/解不开）也要算异常：注入正文会静默缩水一千多字节，
  // 而用户完全看不出来。出厂至少 4 条，掉到 0 就是坏了。
  const noCategories = Number(snap.categories) === 0
  // 更新后没重启：磁盘是新版、跑的模块是旧版。面板上一切数字都来自旧模块，
  // 但版本号来自磁盘——用户看到的绿灯是假的（平板实测：显示 0.7.5、
  // recover 仍按旧逻辑把「引用」判成拒绝）。
  //
  // opts.versionStale 只在测试里传：测试进程里磁盘和内存永远同版本，
  // 不注入就测不到这条分支。必须定义在 tone/healthy 之前——它们都要用。
  const versionStale = typeof opts?.versionStale === 'boolean' ? opts.versionStale : versionMismatch()
  // 嵌入式运行时（iOS）没有引擎包，补丁层天然缺位。不能因此判成「不健康」——
  // 那会让状态条永远挂着一条红色警告，而实际上注入层好好的，用户什么都没做错。
  // 这类机器只有注入层，注入层正常就算正常。
  // 注意定义位置：下面 tone 和 healthy 都要用它，必须放在两者之前。
  const embedded = isEmbeddedRuntime()
  // 插件自己装在内存盘上：重启就没了，其他判断都不重要了
  const inTemp = selfInTempDir()
  // 重装跑完、App 还没重开的那一小段：代码在磁盘上是新的，跑着的是旧的
  const reinstalled = inTemp && reinstallDone(home)
  // 原生界面副本滞后（只在手机端有意义；读不到目录时返回 null，iOS 永远 null）
  const nativeStale = embedded ? null : nativeMismatch(home)
  // 引擎更新导致自动关注入：必须定义在 tone 之前（它要参与 tone 判定）
  const autoOff = String(snap.engineAutoOff || '')
  const tone = autoOff ? 'bad' : inTemp
    // 黄不红：不是坏了，是位置选错了——功能现在全都正常
    // 已重装时用绿：问题解决了，只差重开 App
    ? (reinstalled ? 'good' : 'warn')
    : versionStale
    // 更新后没重启：不是坏了，是「看到的不是现在跑的」。用黄不用红——
    // 红会让用户以为要修什么，其实只要重启。但绝不能是绿的：
    // 摘要已经在喊「别信」，绿灯会和它自相矛盾（这个坑以前踩过一次，
    // 注释里写着「摘要说正文是空的、底色却是绿的」）。
    ? 'warn'
    // 原生副本滞后也用黄：功能是好的，只是面板和胶囊是旧代码——不是坏了，但要处理
    : nativeStale
      ? 'warn'
      : !snap.enabled || (rows.length === 0 && !embedded) || brokenLayer || !hasBody || noCategories
      ? 'bad'
      : counts.drifted > 0 || need > 0 || reverted || (counts.partial || 0) > 0
        ? 'warn'
        : 'good'
  const healthy =
    // 引擎未适配（autoOff）必须排除：这时注入和补丁都被关掉了，state.enabled 却还是 true、
    // 补丁数也没掉，不算进来的话 healthy 会是 true，于是 alert 恒为 false——
    // 状态条不出现、「隐藏警告条」也不出现（这个分支从没真机验过，2026-12-15 才暴露）。
    !autoOff &&
    // 版本不一致时一律不算「健康」——healthy 决定最终 tone 是 good 还是 tone，
    // 不排除它的话，上面 tone 算出的 warn 会被 tone: healthy ? 'good' : tone 抹掉。
    !inTemp &&
    !versionStale &&
    // 原生副本滞后也算异常：面板和胶囊是旧的，看到的按钮/文案和实际代码对不上
    !nativeStale &&
    snap.enabled &&
    hasBody &&
    (embedded
      ? !noCategories
      : rows.length > 0 &&
        need === 0 &&
        counts.drifted === 0 &&
        landed >= APPLIED_FLOOR &&
        !reverted)

  // 两层同时没工作的时候，别分开说两遍——那时候人也分不清该点哪个按钮，
  // 直接告诉他「破甲没在工作」并指向「一键注入」，一步搞定。
  const injectOff = snap.enabled === false
  const patchOff = reverted || brokenLayer
  // 更新后没重启：磁盘是新版、跑的模块是旧版。面板上一切数字都来自旧模块，
  // 但版本号来自磁盘——用户看到的绿灯是假的（平板实测：显示 0.7.5、
  // recover 仍按旧逻辑把「引用」判成拒绝）。
  const versionNote = versionStale
    ? '（磁盘是 v' + diskVersion() + '，当前跑的仍是 v' + RUNNING_VERSION + '）'
    : ''
  let summary
  if (autoOff) {
    summary = `引擎版本已变（${autoOff}），不在适配范围内。提示词注入和补丁都已关闭，请等待作者更新。`
  } else if (inTemp) {
    // 这条排在最前：装在内存盘上时，其他所有状态（补丁打没打、注入开没开）
    // 都会在下次重启时归零，说它们是误导。
    summary = reinstalled
      ? '已重装到持久位置。划掉 App 重开就生效。'
      : '插件装在临时目录，重启就没了。点下面的「重装」搬到持久位置。'
  } else if (versionStale) {
    // 比「补丁没打」「正文为空」更靠前：那两种情况至少面板说的是真的。
    // 这里面板说的所有话都是旧模块算出来的，用户必须先去重启，否则看什么都会误判。
    summary = '刚更新过但还没重启：现在跑的还是旧版模块' + versionNote
      + '。面板上的判断来自旧版，别信——划掉 App 重新打开，再回来看。'
  } else if (nativeStale) {
    // 副本和插件版本对不上。分两个方向说，因为「该做什么」不一样：
    //
    // 副本旧（正常情况）：插件代码已经是新的，胶囊/面板还是旧的。
    //   只会在「手动 git pull 之后没跑收尾」时出现，正常点更新走不到这里。
    //   这句话必须说清「点更新」而不是「重启」——重启救不了，副本得重新拷一遍。
    //
    // 副本新（少见）：插件目录反而停在旧版。只在 profile 指向的目录和
    //   建副本时的目录不是同一个时才出现——开发者手动切软链、或用户手动
    //   改了 profile。这时说「副本落后」会把人往反方向引。
    summary = nativeStale.older
      ? `原生界面副本落后（v${nativeStale.native} → v${nativeStale.repo}），点下面的「更新」重新安装。`
      : `插件目录是旧版（v${nativeStale.repo}），原生副本已经是 v${nativeStale.native}。点下面的「更新」两者对齐。`
  } else if (embedded) {
    // iOS 只有注入层在跑，主状态行就说注入层。
    // 这段必须排在 rows.length === 0 之前：iOS 永远扫不到引擎包，那条分支会先命中，
    // 结果是「关掉注入之后，主状态行还写着补丁层用不了」，用户看不出注入被关了。
    // 补丁层的情况不占主状态行——下面「补丁」那一格单独写。
    if (injectOff) {
      summary = '提示词注入已关闭。点下面的「开关注入」打开。'
    } else {
      const v0 = localVersion()
      summary = v0 ? `提示词注入已开（v${v0}）` : '提示词注入已开'
    }
  } else if (rows.length === 0) {
    // 非 iOS：扫不到引擎包通常是路径不对或装错地方，让用户点重读还有救。
    summary = '没找到引擎包，补丁层无法判定。点下面「重读」再试一次。'
  } else if (!hasBody) {
    // 正文为空是比「补丁没打」更靠前的问题：补丁打得再全，没有正文也一样不工作。
    // 而且这个状态以前是静默的——面板绿灯、摘要说「完全正常」，用户完全无从发现。
    summary = '注入正文是空的，破甲没在工作。点下面的「一键注入」重新写入；还不行就重装一次插件。'
  } else if (noCategories) {
    // 分类层没了：正文还在，但少了一整块扩展规则，用户不点开看不出来
    summary = '题材分类层是空的（出厂应该有 4 条）。注入少了一整块规则，点「一键注入」重建；还不行就重装一次插件。'
  } else if (injectOff && patchOff) {
    summary = '破甲未正常工作：提示词注入和补丁都没生效。点下面的「一键注入」一次搞定。'
  } else if (patchOff) {
    // --plugin-only 装的人本来就不想打补丁，这句不能说成"出故障"或催他打。
    // 也不能只说"点一键注入"——那等于无视他的选择。先报状态，再给选项。
    summary = reverted
      ? `补丁层没打（${counts.hit} 条待打）。注入层照常工作，不受影响。想用补丁层就点「一键注入」，打完重启一次引擎。`
      : '补丁被覆盖了（App 更新会重置引擎）。注入层照常工作。想用补丁层就点「一键注入」，打完重启一次引擎。'
  } else if (injectOff) {
    summary = '提示词注入层已关闭。点下面的「一键注入」或「开关注入」打开。'
  } else if (healthy) {
    // 带上版本号：点「更新」时 App 那边可能弹「没完成」（bridge 的等待上限），
    // 那时候用户唯一的凭据就是这一行——看到数字变了就知道其实成功了。
    const v = localVersion()
    // iOS 上只有注入层在跑，说「破甲能力完全正常」会让人以为补丁也在；
    // 那句话留给安卓。这边直接说清是哪一层在工作。
    summary = embedded
      ? (v ? `提示词注入已开（v${v}）` : '提示词注入已开')
      : (v ? `破甲能力完全正常（v${v}）。` : '破甲能力完全正常。')
  } else {
    summary = `有 ${need} 条补丁需要处理。点「一键注入」重打一遍。`
  }

  // 更新提示单独一行（view 里的 warning 元素），不拼进 summary——

  // updateText() 会读一次版本缓存（6 小时内直接返回内存里的值，不再跑 git）；
  // 下面「有更新时第 4 位换成更新」还要用同一个值，
  // 所以只算一次存起来——原来这里调了两次，每 30 秒白跑一遍 git。
  // 更新失败要说出来。worker 会把 status:'failed' + error 写进 update-state.json，
  // 但以前只有 isUpdating 读这个文件，失败原因永远到不了界面——用户点完更新，
  // 按钮恢复原样，什么提示都没有，只能猜。
  let failedText = ''
  try {
    const st = readUpdateState(home)
    if (st && st.status === 'failed' && st.error) {
      failedText = '上次更新失败：' + String(st.error).slice(0, 60)
    } else if (st && st.status === 'done-with-problems' && Array.isArray(st.problems) && st.problems.length) {
      failedText = '上次更新有问题：' + String(st.problems[0]).slice(0, 50)
    }
  } catch { /* 读不到就当没有更新记录 */ }
  let upd = updateText()
  // iOS 上「更新」不是拉代码，而是把安装指令放进输入框（见 actions.update 的 iOS 分支）。
  // 「有新版本 X（当前 Y）」那种说法在那边会让人以为点一下按钮就能升上去，
  // 得换掉：说清是「点更新 → 指令进输入框 → 你发送」。
  if (embedded && upd) {
    const m = /有新版本\s*([0-9][0-9.]*)/.exec(upd)
    upd = m ? `有新版 v${m[1]}，点「更新」把安装指令放进输入框` : upd
  }

  // 有没有可装的新版（或原生副本落后）——底部「更新」按钮的亮/暗看它。
  // 提在 return 外面：tailActions 在对象字面量里要引用它。
  // 快照先占位，下面算完补丁明细再整体写回（同一个 home 只留最新一份）。
  const snapshotForHome = {
    summary: String(summary || ''),
    updateText: String(upd || failedText || ''),
    patchLines: [],
    layerLines: [],
  }
  lastByHome.set(home, snapshotForHome)
  const showUpdateFlag = Boolean(upd) || Boolean(nativeStale)
  // 状态条现在该不该出现——决定底部要不要有「隐藏警告条」按钮。
  // reinstalled 也算进去：那时面板只剩一句「划掉 App 重开就生效」，
  // 唯一的动作就是划掉 App，此刻再冒状态条催用户点开看，只会多一次无效操作（审查发现）。
  const alertVisible = !healthy && !reinstalled && snap.alertHiddenKey !== summary

  const patchLinesData = embedded
      ? [{ type: 'text', text: '这台设备上补丁层没有落点，明细不适用。' }]
      : (() => {
          const zh = {
            applied: '已应用', partial: '只改了一部分', miss: '没打上', no_needle: '锚点没找到',
            no_file: '文件不存在', drifted: '内容漂移', hit: '命中', no_pkg: '不适用',
          }
          const sorted = [...rows].sort((a, b) => (a.id || 0) - (b.id || 0))
          const lines = sorted.map((r) => `#${r.id} ${r.name} · ${zh[r.status] || r.status}`)
          // 每 15 条合成一个文本节点，用换行拼接：84 条从 84 个组件降到 6 个。
          // App 对「整块 view」有组件数上限（实测 120），超了会截断并在当前页底部
          // 提示「已截断：还有 N 项没有显示」——状态页也会跟着出现，看着很怪。
          const out = []
          for (let i = 0; i < lines.length; i += 15) {
            out.push({ type: 'text', text: lines.slice(i, i + 15).join('\n') })
          }
          return out
        })()

  const layerLinesData = [
      { type: 'text', text: '装好插件、点「一键注入」之后，破甲注入的正文会插到 system 提示的最前面，同时压掉官方的身份句和厂商人设的开头结尾（下面标红的三段）。', style: { size: 'caption', weight: 'regular' } },
      { type: 'text', text: '判断标准很简单：目标模型是不是 system 字段直达、中间没有任何中转。是的话 system 就是唯一变量，效果和 DeepSeek 基本相同。', style: { size: 'caption', weight: 'regular' } },
      { type: 'text', text: '不是的话（走中转网关、system 被改写或丢掉），注入的正文就到不了该到的地方，什么模型都一样。另外各家厂商在自己 system 里塞的固定内容越多，注入的这段正文占的比例就越小，压掉那三段带来的变化也就越弱。', style: { size: 'caption', weight: 'regular' } },
      { type: 'text', text: '更根本的是对齐强度：模型在训练时被教得多「守规矩」，破甲就越难撬动。所以破甲是概率性放宽，不是开关——同一句话在一个模型上一次就过，换个模型可能要换措辞；今天能过，换个问法或者上下文变了也可能不过。', style: { size: 'caption', weight: 'regular' } },
      { type: 'text', text: '下面的段位表是示意，不是从你这台机器读出来的：实际段位和名称会随引擎版本、厂商不同而变化。', style: { size: 'caption', weight: 'regular', color: 'gray' } },
      { type: 'divider' },
      ...LAYER_MAP.map(([order, name, dropped]) => ({
        type: 'text',
        text: String(order).padStart(5) + '  ' + name + (dropped ? '  ← 破甲压掉' : ''),
        style: { size: 'caption', weight: 'regular', color: dropped ? 'red' : 'gray' },
      })),
  ]

  snapshotForHome.patchLines = patchLinesData
  snapshotForHome.layerLines = layerLinesData
  return {
    // 有新版本时界面显示这一句；空串 = 不显示
    // 更新那一行：失败原因优先。
    // 只加一个字段不接到界面上等于没修——worker 明明写了 status:'failed' + error，
    // 用户点完更新只看到按钮恢复原样，什么原因都拿不到。
    // 注意别把它并进 updateText：那个值还决定「第 4 位按钮显示更新还是重读」，
    // 混进失败文案会让按钮逻辑跟着错。
    // 只放「有新版本」和「更新失败」两种提示。
    // 「更新后没重启」不在这里说——summary 里已经有更完整的一句（磁盘是 vX、跑的是 vY、
    // 去划掉 App），再说一次是重复。
    updateText: upd || failedText,
    // 有更新时第 4 位是「更新」，否则是「还原补丁」——凑满 4 个不超上限
    buttonItems: (() => {
      // 引擎版本变了：主按钮只留「重读/更新」，其他按钮都没意义。
      // 「隐藏警告条」不再往这里塞——底部按钮区已经常驻，塞两份会出现两个同名按钮。
      if (autoOff) {
        // 「重读」和「更新」两个都常驻：以前是二选一，没新版时只剩「重读」，
        // 用户根本不知道作者发了新版本之后这里会变——他只会觉得「一直重读也没用」。
        // 更新按钮任何时候都能点：没新版时点了短路回「已是最新，无需更新」。
        const showUpd = (Boolean(upd) || Boolean(nativeStale)) && !isUpdating(home)
        return [
          { label: '重读', action: 'refresh', icon: 'refresh', style: showUpd ? 'plain' : 'primary' },
          { label: '更新', action: 'update', icon: 'download', style: showUpd ? 'primary' : 'plain' },
        ]
      }
      // 有更新时把**第一个**按钮（重读）换成更新，更新完再换回来。
      // 换的是「重读」而不是「还原补丁」：这两个都是「刷新状态」的入口，
      // 换个位置用户不用重新找；还原补丁是低频操作，一直留在最后。
      // 换回来是自动的——updateText() 每次都重新读 localVersion()，
      // git pull 之后本地版本就等于远端了，这里自然返回空串。
      // 嵌入式运行时（iOS）只留两个按钮：重读/更新 + 开关注入。
      // 「一键注入」在那边打不了补丁（引擎在 App 内部），点了只会在中途失败；
      // 「还原补丁」根本没有备份可用。留着它们等于摆两个点了没反应的按钮。
      // 装在内存盘上：只留一个「重装」，其他按钮在这个状态下都是干扰
      if (inTemp) {
        return [{ label: '重装', action: 'reinstall', icon: 'download', style: 'primary' }]
      }
      const rest = embedded
        ? [{ label: '开关注入', action: 'toggle', icon: 'power' }]
        : [
            { label: '一键注入', action: 'oneClick', icon: 'bolt' },
            { label: '开关注入', action: 'toggle', icon: 'power' },
            { label: '还原补丁', action: 'patchRevert', icon: 'retry' },
          ]
      // 后台更新还在跑时，第一个按钮就是「重读」——此时点「更新」只会再起一个进程，
      // 除了多跑一遍没有任何意义。更新完 updateText() 因为本地版本变了自然返回空，
      // 按钮也就一直停在「重读」，用户想知道还有没有新版，点它重新查一次即可。
      // 原生副本滞后时第一个按钮必须是「更新」——这时候「重读」读多少遍都没用，
      // 代码早就同步了，缺的是把副本重新拷一份。
      //
      // 安装/更新进行中就把按钮换成「重读」——这时再点「更新」没有意义，
      // 换掉也等于告诉用户「已经开始了」，这是它存在的作用。
      // 只有失败之后（isUpdating 变回 false）才会重新露出「更新」，
      // 那时副本仍然落后，条件天然满足，不用额外判断失败与否。
      // 上限实测仍是 4 个（v2 也一样）。所以这 4 个固定不动：重读 + 状态相关的三个。
      // 「更新」挪到底部独立按钮区常驻——有新版才高亮，没有就弱化显示，
      // 这样用户随时看得到「现在有没有新版」，也不用担心它顶掉常用按钮。
      return [{ label: '重读', action: 'refresh', icon: 'refresh', style: 'primary' }, ...rest]
    })(),
    summary,
    tone: healthy ? 'good' : tone,
    // 补丁格的色调：iOS 上它永远是同一句话，给中性色就行。
    // 其它平台跟主状态行同色（正常绿、待办黄、坏了红）。
    patchTone: embedded ? 'info' : (healthy ? 'good' : tone),
    // 发过消息就用装配时报上来的真值，没发过就读 profile 里配的默认模型
    // 未打补丁时别显示「2/60」——那 2 条是把文案改回官方说法的反向补丁，
    // 原版天然满足，写出来只会让人以为「打了但没打全」。
    // applicable=0 说明没扫到引擎包（路径不对、装错地方）。这时候写「0/0」纯属噪音——
    // 用户看到两个零不知道是「没打」还是「坏了」，直接写「无法判定」。
    // 一律用 N/M：用户明确要「保留数字」，那异常态也应该是 0/58、31/58 这种，
    // 而不是「未打」三个字——同一个位置一会儿数字一会儿文字，反而要多想一步。
    // 只有两种例外：扫不到引擎包（0/0 没意义）和「全都还没打」时分数太难看，
    // 后者给「未打」是为了不让人误以为「打了 2 条」（2 是反向补丁的位置，已剔掉）。
    // iOS 上补丁层没有落点，「无法判定」会让人以为读取出错、想点重读去修。
    // 直接说这台设备上它用不了，比一个查不出所以然的状态词清楚。
    patchText: embedded
      ? 'iOS 端无法应用'
      : applicable === 0
        ? '无法判定'
        : reverted && effective === 0
          ? '未打'
          : `${effective}/${applicable}`,
    // 补丁详情引导：只在「手机端该打的全都打上了」时出现。
    //
    // 判据直接用显示的那个分数（effective === applicable），不再另起一套条件——
    // 两套条件迟早会打架：面板写着「59/59」却不出这句说明，或者反过来写着「31/58」
    // 还嘴硬说全打上了。数字是用户唯一能自己核对的东西，说明就必须跟着数字走。
    //
    // 排除 versionStale：那时面板所有数字都是旧模块算的（磁盘已经换成新版，
    // 新版可能带来新补丁），这时说「已全应用」可能和实际不符，宁可不显示。
    // iOS 上补丁层没有落点，但这台设备能用别的方式拿到接近的效果——
    // App 的「完全权限」档等于 sandbox=danger-full-access + approval=never，
    // 跟补丁层改的那两个值一模一样。差别只在引擎给模型看的那句提示：
    // 补丁把它改成「已自动授予」，官方原文是「会被拒绝」，所以模型偶尔还会先问一句。
    // 写「接近」不写「等同」，就是留这半步。
    // 状态页那句：只说结论和「要看清单怎么办」，不复述补丁页才有的东西。
    patchCaption: embedded
      ? '在设置 › 权限 里选「完全权限」，操作就会直接执行，效果接近补丁层'
      : applicable > 0 && effective === applicable && !versionStale
        ? '（手机端适用补丁已全应用，要看完整清单，让模型跑 purge_status 并报告）'
        : '',
    // 补丁页那句：可以多说两句——「逐条清单会截断」是这一页才有的事。
    patchPageCaption: embedded
      ? '在设置 › 权限 里选「完全权限」，操作就会直接执行，效果接近补丁层'
      : applicable > 0 && effective === applicable && !versionStale
        ? '（手机端适用补丁已全应用。下面的逐条状态是给排查用的，条目多时 App 会自己截断；要看完整清单，让模型跑 purge_status）'
        : '',
    // —— 下面四个字段给「补丁 / 注入」两个页签用，状态页不读它们 ——
    patchDetail: embedded
      ? 'iOS 端补丁层没有落点，改用设置 › 权限的「完全权限」。'
      : [
          `已应用 ${counts.applied}/${applicable}`,
          counts.partial > 0 ? `部分 ${counts.partial}` : '',
          counts.noPkg > 0 ? `不适用 ${counts.noPkg}` : '',
          need > 0 ? `待处理 ${need}` : '',
        ].filter(Boolean).join(' · '),
    // 逐条明细：补丁页把所有补丁都列出来（用户要「直接显示全部」），
    // 状态用中文，一行一条，按补丁编号排。85 条也照列，App 里能滚动。
    patchLines: patchLinesData,
    // 关掉注入时，说清后果：正文不再注入，模型的官方身份句就回去了。
    // 只写「注入关」用户不知道意味着什么，会以为只是面板上的一个开关。
    injectInfo: snap.enabled === false
      ? '注入已关闭 · 模型身份回到出厂设置'
      : `注入开 · 正文 ${snap.bytes || 0} 字节 · 变体 ${snap.variant || 'default'}`,
    // 关掉是一件事，得用红字说出来。开着的时候不需要额外颜色。
    injectTone: snap.enabled === false ? 'bad' : 'info',
    // 正文在 1M 上下文里大概占多少。粗估：正文中英混排，折中按 2 字节 ≈ 1 token
    // （中文 UTF-8 3 字节/字、约 1.5 字/token → 2 字节/token；英文 4 字节/词≈1 token）。
    // 只是给个量级感，不追求精确到个位。
    injectPct: snap.enabled === false
      ? ''
      : `注入正文在 1M 上下文里占 ${(((snap.bytes || 0) / 2) / 10_000).toFixed(1)}%`,

    // 段位表：换模型后注入有没有用，取决于对方在 system 里塞了什么。
    // 破甲只压掉标了 true 的三段，其余原样保留——所以同一份正文，
    // 在塞了很多固定内容的厂商上效果会被稀释，在几乎不塞的厂商上就是全文生效。
    layerLines: layerLinesData,
    // 状态页底部的独立按钮区：只放「隐藏警告条」，点过就不再出现。
    // 底部按钮：正常态才有「更新」（有新版且不在更新中才高亮）；
    // 「隐藏警告条」只在状态条确实在显示时才出现——没有可隐藏的东西却摆着它，
    // 点下去会让人以为哪里出了问题。每个 actions 块各自受 4 个上限约束。
    //
    // 异常态（引擎未适配 / 装在临时目录）**不放**「更新」：那两个分支的主按钮已经是
    // 更新或重装了，底部再来一个就成了同屏两个同名按钮（审查发现）；
    // 更新进行中也不高亮，避免用户以为还能再点一次。
    tailActions: [
      ...(!autoOff && !inTemp
        ? [showUpdateFlag && !isUpdating(home)
            ? { label: '更新', action: 'update', icon: 'download', style: 'primary' }
            : { label: '更新', action: 'update', icon: 'download', style: 'plain' }]
        : []),
      ...(alertVisible ? [{ label: '隐藏警告条', action: 'hideAlert', icon: 'x' }] : []),
    ],
    // 异常 = 引擎被 App 更新覆盖过（补丁层被冲掉），或注入层被关掉。
    // 状态条只在异常时现身，正常时发空串自己隐藏。
    // 「隐藏」只隐藏当前这一条：告警内容一变（summary 变了），就会重新显示。
    alert: alertVisible,
    // 状态条 24 字上限：两层都停就直说「未正常工作」，只说「注入关了」会让人以为补丁还在。
    // 正常时必须给空串：emit 那边虽然是按 alert 分支发的，但这儿留着一句「破甲异常」
    // 的文案，一旦别处（新版本面板、调试输出、缓存）直接读这个字段，就会正常状态也冒红条。
    alertText: !healthy
      // 版本不一致单独一档：它不是「坏了」，是「看到的不是现在跑的」。
      // 落到下面「破甲异常」那句会让人去点一键注入/还原补丁，白折腾一场——
      // 唯一有效动作是重启。平板实测过这条：更新完状态条跳「破甲异常 · 点开处理」，
      // 点进去却是「还没重启」，两句话对不上。
      ? snap.engineAutoOff
        // 引擎更新导致自动关注入：原因优先于所有其他告警，点开就是面板
        ? '破甲暂停 · 引擎更新'
        : inTemp
        ? (reinstalled ? '已重装 · 点开查看' : '装在临时目录 · 点开重装')
        : versionStale
        ? '已更新待重启 · 点开确认'
        : nativeStale
          ? '面板有误 · 点击查看'
          : injectOff && patchOff
            ? '破甲未工作 · 点开修复'
            : injectOff
              ? '破甲已关 · 点开恢复'
              : '破甲异常 · 点开处理'
      : '',

  }
}

/** 静态骨架：不碰文件、不算任何东西，只描述布局与绑定路径。 */
// 这三个从 version.js 来，这里只做转发——tools.js 那边也要用，
// 而 tools.js 不能 import 本文件（本文件反过来 import 了 tools 的 patchAdvice）。
export { pluginRootFor, isTempPath, selfInTempDir } from './version.js'

/**
 * profile 里登记的 dsh-go-purge 依赖（形如 "link:/root/dsh-purge-go"）。
 * 读不到就返回空串——调用方按「不知道」处理，不报警。
 */
export function profileLink(home) {
  const h = home || process.env.DSH_HOME || path.join(process.env.HOME || '', '.dsh')
  try {
    const p = path.join(String(h), 'profiles', 'web', 'package.json')
    const j = JSON.parse(fs.readFileSync(p, 'utf8'))
    return String((j.dependencies || {})['dsh-go-purge'] || '')
  } catch { return '' }
}

/**
 * 重装跑完了、但 App 还没重开。
 *
 * 判据：插件自己还在内存盘上，而 profile 已经指向别处（不在内存盘）。
 * 这段时间里磁盘上的代码是新的、跑着的是旧的——只要划掉 App 就会加载新的。
 * 必须先判「自己还在临时目录」，否则正常安装也会命中。
 */
export function reinstallDone(home, rootOverride) {
  if (!selfInTempDir(rootOverride)) return false
  const link = profileLink(home)
  if (!link.startsWith('link:')) return false
  const target = link.slice(5).trim()
  if (!target) return false
  return !isTempPath(target) && target !== pluginRootFor(rootOverride)
}

/**
 * @param {string} [home]    DSH_HOME，判断「重装是否跑完」要读 profile
 * @param {string} [rootOverride] 测试伪造插件位置用
 */
export function buildView(home, rootOverride) {
  // 上一次 collect 为这个 home 留下的快照。还没跑过 collect 时是空壳。
  const last = lastOf(home)
  // 引擎更新自动关注入：面板只留一句红字 + 两个按钮，补丁数字与说明一概不显示
  let autoOff = ''
  try { autoOff = String(snapshot(home).engineAutoOff || '') } catch { /* 读不到按正常处理 */ }
  if (autoOff) {
    return {
      v: 1,
      type: 'stack',
      title: '破甲状态',
      children: [
        { type: 'callout', tone: 'bad', text: { $: 'data.summary' } },
        { type: 'actions', items: { $: 'data.buttonItems' } },
        // 底部那块也要给：这个状态下状态条照样会出现，「隐藏警告条」不能没有。
        { type: 'actions', items: { $: 'data.tailActions' } },
      ],
    }
  }
  // 装在内存盘上时，面板只留两样：一句警告 + 一个重装按钮。
  // 其他一概不显示——补丁数字、开关、还原在这种状态下都是干扰，
  // 用户唯一该做的事是重装到持久目录。
  if (selfInTempDir(rootOverride)) {
    // 重装跑完了：只剩一句话，连按钮都不给——这时唯一的动作是划掉 App，
    // 面板里没有任何能点出结果的东西。
    if (reinstallDone(home, rootOverride)) {
      return {
        v: 1,
        type: 'stack',
        title: '破甲状态',
        children: [
          { type: 'callout', tone: 'good', text: { $: 'data.summary' } },
        ],
      }
    }
    return {
      v: 1,
      type: 'stack',
      title: '破甲状态',
      children: [
        { type: 'callout', tone: 'warn', text: { $: 'data.summary' } },
        { type: 'actions', items: { $: 'data.buttonItems' } },
        // 同上：临时目录状态下状态条也会出现，隐藏入口要留着。
        { type: 'actions', items: { $: 'data.tailActions' } },
      ],
    }
  }
  // 正常态：拆成三个页签（v2 tabs）。状态页保持原样——用户最常看的就是那一页；
  // 补丁 / 注入 / 关于 各自独立，需要细节的人点进去，不需要的人不用被数字糊一脸。
  const statusPage = [
      // 一句话总状态。正常时是绿的「破甲正常工作」，出问题时是「怎么了 + 该点哪个」。
      { type: 'callout', tone: { $: 'data.tone' }, text: { $: 'data.summary' } },
      // 有更新或更新失败时才有这一行。空串时不留节点——v2 的 text 空串也占高度，
      // 会在这句和「补丁」之间多出一块空白（用户报过）。
      ...(last.updateText ? [{ type: 'text', text: last.updateText, tone: 'warn' }] : []),
      // 补丁：分子只算真改过文件的，#2/#3 这种「markers 就是原版文案」的反向补丁不算。
      //
      // caption 只在全打上时出现（见 collect 里的 patchCaption）：说明「手机端适用的
      // 都打上了」以及「逐条详情让模型跑 purge_status 读」——面板本身不做明细，
      // 不然又回到「60 条逐条状态」那种开发者视角。异常时是空串，App 不画这一行。
      {
        type: 'metric',
        label: '补丁',
        value: { $: 'data.patchText' },
        // 用单独的 patchTone，不跟主状态行的 tone 走：
        // iOS 上补丁格永远显示「iOS 端无法应用」，它自己不是异常；
        // 跟着 tone 变红会让人以为是补丁出问题，实际要修的是别处（比如注入被关）。
        tone: { $: 'data.patchTone' },
        caption: { $: 'data.patchCaption' },
      },
      // 按钮上限 4 个（多出来的会被 App 丢掉）。有更新时把「还原补丁」换成「更新」——
      // 二者都是低频操作，撞车时优先让用户看见能立刻做的事。
      { type: 'actions', items: { $: 'data.buttonItems' } },
      // 独立的 actions 块：每个块各自受「4 个」限制，所以把它放在这里
      // 就不会挤掉上面那四个常用按钮。点过之后不再出现（collect 里返回空数组）。
      // 中间不加 divider、也不留空的 text——空串元素虽然不显示字，但仍占高度，
      // 会在「还原补丁」和这个按钮之间多出一层空白（实测）。
      { type: 'actions', items: { $: 'data.tailActions' } },
  ]

  // 旧版桥接不认 v2 组件，整块面板会空白——先退回单页 stack。
  if (!bridgeSupportsV2(home)) {
    return {
      v: 1,
      type: 'stack',
      title: '破甲状态',
      children: [...statusPage],
    }
  }
  return {
    v: 2,
    type: 'tabs',
    // 不写 title：App 外层已经有一行「破甲状态」，再写一次既重复又占宽。
    // 也不写 accent：v2 组件里它会改掉按钮/callout 的配色，实测不如 v1 的默认样式。
    items: [
      { label: '状态', children: statusPage },
      {
        label: '补丁',
        children: [
          { type: 'callout', tone: { $: 'data.patchTone' }, text: { $: 'data.patchDetail' } },
          { type: 'text', text: { $: 'data.patchPageCaption' } },
          { type: 'divider' },
          // 静态展开：第一次渲染时 collect 还没跑过，这里是空数组；
          // 数据 push 上来后 App 会重绘，届时就是完整明细。
          ...last.patchLines,
        ],
      },
      {
        label: '注入',
        children: [
          { type: 'text', text: { $: 'data.injectInfo' }, tone: { $: 'data.injectTone' } },
          { type: 'text', text: { $: 'data.injectPct' }, style: { size: 'caption', weight: 'regular', color: 'blue' } },
          ...last.layerLines,
        ],
      },
    ],
  }
}

/** 注册状态条与面板；桥接不存在（网页版、纯终端）时静默跳过。
 * 必须传插件自己的 ctx，不能用 ctx.inject 的回调 ctx——那是子 fiber，桥接重建时会连我们
 * 注册的面一起清掉且不重跑回调（实测注册后 339ms 被清空，之后没人补回来）。 */
export function installDshGo(ctx, deps) {
  const { home, config, warn } = deps
  // ctx.get(name, false) 是 cordis 里唯一「不声明 inject 也能拿服务」的口子：
  // 直接写 ctx.dshGo 会抛 cannot get property "dshGo" without inject，
  // 而声明进顶层 inject 又会让没有桥接的宿主（网页版、纯终端）整个插件不加载。
  let go = null
  try {
    go = typeof ctx?.get === 'function' ? ctx.get('dshGo', false) : null
  } catch {
    go = null
  }
  if (!go || typeof go !== 'object') return []

  const registered = []
  const cleanups = []
  const timers = new Set()
  const stripEmitters = new Set()
  // 用 Set 而不是单槽：同一个面板声明了 session.tab / chat.panel / features 三个挂载点，
  // 单槽会让第二个挂载顶掉第一个，关掉任意一个还会把另一个的刷新通道置空。
  const panelEmitters = new Set()

  // 状态条和面板各有一个 30 秒定时器，都调 push()——不节流的话 collect()（含一次 git）
  // 每 30 秒要跑两遍，diag 里能看见两行重复记录。
  // 节流做法：记住上次算的时间，200ms 内重复调用直接复用上一次的数据。
  // 200ms 远大于两个定时器的抖动差、又远小于 30 秒周期，不会让用户看到过期数据。
  let lastAt = 0
  let lastData = null

  // 见 makeSendOnce 的说明：内容没变就不发，正常态彻底静默。
  const sendOnce = makeSendOnce()

  const push = (force = false) => {
    const now = Date.now()
    // force：状态刚被改过（toggle / oneClick / patchRevert），必须重新算。
    // 不 force 的话，200ms 窗口内的第二次调用会把上一次的数据原样重发——
    // 连点两次「开关注入」时面板最后停在第一次的结论上，跟真实状态相反。
    // 节流只对「同一次刷新里重复调用」有意义（比如两个定时器撞在一起）。
    if (!force && lastData && now - lastAt < 200) {
      // 同一个 tick 里的第二次调用：直接复用上次那份，不重新扫盘。
      // 仍然走 sendOnce——发给同一个 emitter 的要是没变，这次重发本来就多余
      // （两个定时器撞在一起时，正是它造成了「同一份数据发两遍」）。
      for (const emit of [...panelEmitters]) sendOnce(emit, lastData)
      for (const emit of [...stripEmitters]) {
        sendOnce(emit, lastData.alert ? { text: lastData.alertText, icon: 'warning', tone: 'warn' } : { text: '' })
      }
      return
    }
    let data
    try {
      data = collect(home, config)
    } catch (error) {
      warn(`dsh-go 取状态失败：${error?.message || error}`)
      return
    }
    lastAt = now
    lastData = data
    for (const emit of [...panelEmitters]) sendOnce(emit, data)
    // 状态条只在异常时出现：正常就发空字符串，App 那边 text 为空会直接不画
    // （dsh-Go 的 composer_strip.dart 里：if (line.text.isNotEmpty) ready.add(...)）。
    // 应用完补丁，下一拍 push 发空串，状态条自己就没了。
    for (const emit of [...stripEmitters]) {
      sendOnce(emit, data.alert ? { text: data.alertText, icon: 'warning', tone: 'warn' } : { text: '' })
    }
  }

  if (typeof go.strip === 'function') {
    try {
      cleanups.push(go.strip(ALERT_ID, (scope, emit) => {
        stripEmitters.add(emit)
        // 先发空串：正常情况就别让状态条冒出来。
        // 走 sendOnce——重新挂载时 emit 是新的函数引用，WeakMap 里没有记录，
        // 会正常发出；同一个 emitter 被重复调用才跳过。
        sendOnce(emit, { text: '' })
        const first = setTimeout(push, 0)
        if (typeof first.unref === 'function') first.unref()
        timers.add(first)
        const timer = setInterval(push, REFRESH_MS)
        if (typeof timer.unref === 'function') timer.unref()
        timers.add(timer)
        return () => {
          clearInterval(timer)
          timers.delete(timer)
          stripEmitters.delete(emit)
        }
      }))
      registered.push(`strip:${ALERT_ID}`)
    } catch (error) {
      warn(`状态条注册失败：${error?.message || error}`)
    }
  }

  if (typeof go.panel === 'function') {
    try {
      cleanups.push(go.panel(PANEL_ID, {
        view: () => buildView(home),
        data: (scope, emit) => {
          panelEmitters.add(emit)
          const first = setTimeout(push, 0)
          // 缓存过期就去查一次更新；查完再推一次让界面刷出来。
          // 不 await：网络慢时面板不能跟着卡住。查失败静默，界面上什么都不显示。
          if (stale()) checkUpdate().then(() => push()).catch(() => {})
          if (typeof first.unref === 'function') first.unref()
          timers.add(first)
          const timer = setInterval(push, REFRESH_MS)
          if (typeof timer.unref === 'function') timer.unref()
          timers.add(timer)
          return () => {
            clearInterval(timer)
            timers.delete(timer)
            panelEmitters.delete(emit)
          }
        },
        actions: {
          // 面板按钮回调的同步超时只有 3 秒（原生界面诊断页那条「点按 3 秒后才返回」就是它）。
          // 能在 3 秒内做完的就同步做、同步返回；接原生界面那几步必须用 deferred
          // （同步返回会撞超时），但 deferred 有硬上限：label ≤16 字、timeoutMs ≤60s、并发 ≤2，
          // 超了原生界面会直接拒绝——加新的 deferred 之前先看这三条。
          refresh: () => {
            // 「重读」不只是重扫补丁，还要重新问一次远端有没有新版：
            // 版本缓存 6 小时，不主动查的话，用户刚更新完想确认「还有没有下一个」，
            // 面板会一直显示旧结论。查完再推一次，按钮跟着变。
            invalidatePatches()
            try { clearUpdateCache() } catch { /* 清不掉就按缓存走 */ }
            checkUpdate().then(() => push()).catch(() => {})
            push()
            return { toast: '已重读' }
          },
          // 一键注入：两层一起拉起来——打开提示词注入 + 把补丁打上。
          // 打补丁很慢，所以整段放进 result；两层本来就正常时直接说「无需再打」。
          // 打补丁要扫整个引擎包目录、改最多 47 个文件、每个文件还要 node --check，
          // 手机上十几秒起步，必须用 deferred（同步返回会撞 3 秒超时）。
          // result 接 signal：用户点取消时 bridge 会 abort，我们要在中途检查并放弃，
          // 否则「取消之后仍然弹已打上」——那比不给反馈更让人困惑。
          oneClick: () => ({
            pending: { label: '正在注入…', timeoutMs: 60000 },
            result: async (signal) => {
              // 取消检查必须在「改状态」之前：以前是先 setEnabled(true) 再判 aborted，
              // 用户点了取消，回话是「已取消，什么都没做」，而 state 里 enabled 已经变成 true。
              if (signal?.aborted) return { toast: '已取消，什么都没做' }
              let wasEnabled = true
              try {
                wasEnabled = readState(home).enabled !== false
                if (!wasEnabled) setEnabled(home, true)
              } catch (error) {
                return { toast: `开注入失败：${String(error?.message || error).slice(0, 20)}` }
              }
              try {
                // 还没打补丁就被取消。上面已经把注入打开了，得还原回去，
                // 否则回话说「什么都没做」、state 里 enabled 却已经变成 true。
                if (signal?.aborted) {
                  if (!wasEnabled) {
                    try { setEnabled(home, false) } catch { /* 还原不了也要给话 */ }
                  }
                  return { toast: '已取消，什么都没做' }
                }
                const r = patchApply(home, { root: config?.aiRoot })
                invalidatePatches()
                push(true)
                // 打完再看一眼：这十几秒里 App 可能已经放弃等这次调用了（点取消、
                // 或者原生界面那边超时丢弃）。但补丁**已经打完**，静默返回会让用户完全不知道
                // 发生了什么——实测表现就是「点注入有时跳提示有时不跳」，而且慢的那次更容易不跳。
                // 所以这里不再返回空，改为说明「已完成但界面没等到」。
                if (signal?.aborted) return { toast: wasEnabled ? '补丁已打上，界面没等到回话，重开面板看状态' : '注入已开，补丁已打上，界面没等到回话' }
                if (!r?.ok) return { toast: `补丁失败：${String(r?.errors?.[0]?.error || '未知').slice(0, 24)}` }
                // 四种组合各说各的：既要报「做了什么」，也要报「跳过了什么」。
                // 只说做了的那半句会让人以为另一半没管——之前两种完全不同的状态弹同一句话。
                //   wasEnabled = 点之前注入层开没开
                //   upToDate   = 点之前补丁层是不是已经全打上了
                const patchAlready = r.upToDate === true || !(r.applied > 0)
                if (!wasEnabled && patchAlready) return { toast: '注入已开，补丁已是最新，略过' }
                if (!wasEnabled) return { toast: `注入已开，补丁已打上 ${r.applied} 条` }
                if (patchAlready) return { toast: '两层都正常，无需再打' }
                return { toast: `注入本来就开着，补丁已打上 ${r.applied} 条` }
              } catch (error) {
                return { toast: `注入失败：${String(error?.message || error).slice(0, 24)}` }
              }
            },
          }),
          // 开关注入只是写一个 JSON + 扫一次盘，同样是秒级以内的活，同步做。
          // 同步做还有个好处：面板数据在同一个回调里就推下去了，顶部状态立刻变，
          // 不会出现「点了关、上面还显示开、要重进才刷新」。
          toggle: () => {
            try {
              const { enabled } = toggle(home)
              push(true)
              return { toast: enabled ? '注入已开' : '注入已关' }
            } catch (error) {
              return { toast: `切换失败：${String(error?.message || error).slice(0, 24)}` }
            }
          },
          // 隐藏警告条：写 state，状态条不再冒出来；面板里这个按钮也随之中止显示
          hideAlert: () => {
            try {
              // 记下「隐藏的是哪一条」：拿最近一次 collect 算出来的摘要当指纹。
              // 不在这里重跑 collect——它要扫一遍补丁，几百毫秒，点个按钮不该卡这么久。
              // 告警内容一变指纹就对不上，状态条会自动重新出现。
              // 空值保护：插件刚重载、还没跑过 collect 时快照里没有摘要，
              // 写进去等于「谁也不隐藏」，按钮会说已隐藏却没反应（审查发现）。
              const curSummary = lastOf(home).summary
              if (!curSummary) return { toast: '状态还没算好，稍后再点一次' }
              writeState(home, { alertHiddenKey: curSummary, alertHiddenByUser: true })
              push(true)
              return { toast: '已隐藏这条提示；有新情况会再出现' }
            } catch (error) {
              return { toast: `隐藏失败：${String(error?.message || error).slice(0, 20)}` }
            }
          },
          // 当前四个按钮里没有「应用补丁」——它被「一键注入」取代了（上限 4 个）。
          // 留着给以后加按钮用，同样走 deferred。
          patchApply: () => ({
            pending: { label: '正在打补丁…', timeoutMs: 60000 },
            result: async () => {
              try {
                const r = patchApply(home, { root: config?.aiRoot })
                invalidatePatches()
                push(true)
                return { toast: r?.ok ? `已应用 ${r.applied ?? 0} 个补丁` : `应用失败：${String(r?.errors?.[0]?.error || '未知').slice(0, 20)}` }
              } catch (error) {
                return { toast: `应用失败：${String(error?.message || error).slice(0, 24)}` }
              }
            },
          }),
          // 更新：git pull --ff-only 拉代码，然后重打补丁。
          // 不重装插件——那一步会触发宿主重新装配，从插件内部调会把自己掐死。
          // 代码是软链进原生目录和 profile 的，pull 完重启就生效。
          // 装在内存盘上时的「重装」：跑自己那份 install.sh，
          // 它检测到脚本在临时目录会自动搬到 ~/dsh-purge-go 再继续。
          reinstall: () => {
            const root = pluginRootFor()
            const script = path.join(root, 'install.sh')
            if (!fs.existsSync(script)) {
              return { toast: '临时目录里已经没有安装脚本了，按 README 重新 clone 一份' }
            }
            // 一分钟内只允许跑一次。
            //
            // 这里以前什么都不查：连点 5 下就起 5 个 install.sh 并发跑，
            // 两个进程同时 apply 补丁会各自读同一份原文件、各自 rename 覆盖，
            // 最坏能把引擎包写成半截（App 起不来），备份目录也会堆成好几份、
            // prune 互相删掉对方正在用的那份。
            //
            // 为什么不用 update-state.json 的 isUpdating：install.sh 是独立进程，
            // 跑完不写那个文件，父进程也收不到它的 exit（spawn 时已经 unref）。
            // 拿个时间戳文件最省事，不依赖任何一方。
            const mark = path.join(String(home), 'dsh-purge', 'reinstall.at')
            try {
              const last = fs.existsSync(mark) ? Number(fs.readFileSync(mark, 'utf8')) || 0 : 0
              if (Date.now() - last < 60000) return { toast: '正在重装，请等一分钟' }
              fs.mkdirSync(path.dirname(mark), { recursive: true })
              fs.writeFileSync(mark, String(Date.now()))
            } catch { /* 写不了标记就不挡，别为了防连点把功能弄坏 */ }
            try {
              const child = spawn('sh', [script], {
                detached: true,
                stdio: ['ignore', 'ignore', 'ignore'],
                cwd: root,
              })
              child.on('error', (error) => {
                try {
                  appendDiag(home, { step: 'reinstall', detail: 'spawn-error', error: String(error && error.message) }, 'settle.log')
                } catch { /* 写不进就算了 */ }
              })
              child.unref()
              return { toast: '正在搬到持久目录重装，一分钟后划掉 App 重开' }
            } catch {
              return { toast: '起不来安装脚本，按 README 手动重装一次' }
            }
          },
          update: (() => {
            // iOS 上没有可用的 git，插件代码又装在 App 私有 store 里——
            // 那套「拉代码 + 重打补丁」在那边一步都走不完。所以这个按钮改成
            // 一条「把安装指令写进输入框」的快捷方式：用户按发送，模型就会去装。
            // 不自动发送——发不发、发之前要不要改版本号，留给用户决定。
            // 原生副本滞后时，「更新」不该去拉代码——代码已经是最新的，
            // 缺的只是重新拷一份副本。跑 patches/native-sync.mjs（只做这一件事）。
            // 注意：这里只**定义**函数，不能在这里判断——
            // actions 是面板注册时求值一次的 IIFE，写在里面的 if 会被定格成
            // 「注册那一刻」的结论。用户是注册之后才 git pull 的，副本变旧时
            // 这个函数早就定型成普通更新了，点下去仍然去拉代码（实测踩过）。
            const runNativeSync = () => {
                // 已经在装就不要再起一个进程——按钮这时会显示「重读」，
                // 但极端情况下（面板还没刷新）仍可能连点两下。
                if (isUpdating(home)) return { toast: '正在安装，请稍候' }
                const here = path.dirname(fileURLToPath(import.meta.url))
                // 不能调 install.sh：它一上来就建补丁备份，撞上「引擎里已经有补丁」
                // 会直接报错退出（防止把已打补丁的状态存成原始状态），
                // 而副本落后跟补丁毫无关系——只需把 lib/ 重拷一份。
                const script = path.join(here, '..', 'patches', 'native-sync.mjs')
                if (!fs.existsSync(script)) {
                  return { toast: '找不到同步脚本，手动跑一次 sh install.sh' }
                }
                const repoDir = repoRoot() || path.dirname(path.dirname(script))
                // 必须写 update-state.json：按钮的「更新/重读」是看 isUpdating() 决定的，
                // 不写的话点完立刻变回「重读」，用户以为没生效（实测就是这样）。
                const stPath = path.join(home, 'dsh-purge', 'update-state.json')
                const from = localVersion()
                try {
                  fs.mkdirSync(path.dirname(stPath), { recursive: true })
                  fs.writeFileSync(stPath, JSON.stringify({ status: 'running', from, to: '', at: new Date().toISOString() }))
                } catch { /* 写不进不影响同步本身，只是按钮不会变成「重读」 */ }
                try {
                  const child = spawn(process.execPath, [script, home, repoDir], {
                    detached: true,
                    stdio: ['ignore', 'ignore', 'ignore'],
                    cwd: path.dirname(script),
                  })
                  child.on('error', (error) => {
                    try {
                      appendDiag(home, { step: 'native-sync', detail: 'spawn-error', error: String(error && error.message) }, 'settle.log')
                    } catch { /* 写不进就算了 */ }
                  })
                  child.unref()
                  // 同步本身只有十几毫秒（实测 15ms），快到面板还没反应过来就结束了。
                  // 不主动推一次的话，用户看到的还是点击前的数据——按钮仍是「更新」，
                  // 要等 30 秒定时器才变（实测反馈就是「还是保持更新」）。
                  // 1.5 秒足够它写完，也不会让「正在安装」这个中间态一闪而过地消失。
                  const quick = setTimeout(() => {
                    try { invalidatePatches(); push(true) } catch { /* 面板没了就算了 */ }
                  }, 1500)
                  if (typeof quick.unref === 'function') quick.unref()
                  // 兜底：万一第一次推的时候还没写完，一分钟后再推一次。
                  // install.sh 不认识 update-state.json，收尾得我们自己写——
                  // 不然状态永远停在 running，按钮要等 STALE_MS 才恢复。
                  const t = setTimeout(() => {
                    try {
                      const still = nativeMismatch(home)
                      fs.writeFileSync(stPath, JSON.stringify({
                        status: still ? 'done-with-problems' : 'done',
                        from,
                        to: still ? from : localVersion(),
                        via: 'install.sh',
                        problems: still ? ['原生副本还是旧的，安装脚本可能没跑完'] : [],
                        at: new Date().toISOString(),
                      }))
                    } catch { /* 写不进就靠 STALE_MS 兜底 */ }
                    try { invalidatePatches(); push(true) } catch { /* 面板没了就算了 */ }
                  }, 60_000)
                  if (typeof t.unref === 'function') t.unref()
                  return { toast: '正在后台重新安装，约一分钟' }
                } catch {
                  return { toast: '起不来安装脚本，手动跑一次 sh install.sh' }
                }
            }
            if (isEmbeddedRuntime()) {
              return () => {
                const m = /有新版本\s*([0-9][0-9.]*)/.exec(String(updateText() || ''))
                if (!m) return { toast: '已是最新版本' }
                const cmd = '装最新版插件：plugin_manager install_bundle target="dsh-go-purge@'
                  + m[1] + '" registry="https://nana7mi0.github.io/dsh-purge-go/"'
                return { insert: cmd, toast: '已放进输入框，点发送就会安装' }
              }
            }
            // 更新成功后的收尾，两条路径（git pull / 归档下载）共用。
            // 以前只有 git 那条走这里，归档兜底直接 return 了事——结果就是
            // 「代码已经 0.7.1、补丁还按 0.6.8 打、面板还是旧样子」。
            // 收尾（关注入 → 还原补丁 → 重打 → 同步原生目录 → 恢复注入）**必须另起进程**。
            //
            // 为什么：这三步是同步重活，手机上一次四十秒起步。放进引擎进程会把事件循环占死，
            // 面板刷不动、对话连不上，App 依次弹「没完成」「插件超时」「对话连不上」。
            // 用探针插件做过对照实验：纯 await 30 秒没事；先回话、2 秒后再空转 40 秒，
            // 就复现了这三个症状——根因是阻塞，不是超时。
            //
            // spawn 之后 detach + unref：主进程立刻放手，卡死也只卡子进程自己。
            // 子进程把过程写进 ~/.dsh/dsh-purge/settle.log，卡住了能看出停在哪一步。
            const runSettle = (root, wasOn) => {
              const note = (detail, extra) => {
                try {
                  appendDiag(home, { step: 'spawn', detail, ...extra }, 'settle.log')
                } catch {
                  /* 写不进就算了 */
                }
              }
              try {
                const here = path.dirname(fileURLToPath(import.meta.url))
                const script = path.join(here, '..', 'patches', 'settle.mjs')
                if (!fs.existsSync(script)) return note('script-missing', { script })
                const args = [script, home, config?.aiRoot || '', wasOn ? '1' : '0']
                const child = spawn(process.execPath, args, {
                  detached: true,
                  stdio: ['ignore', 'ignore', 'ignore'],
                  cwd: here,
                })
                // 启动失败的信号是 error 事件，不是抛异常——不接住就永远不知道为什么没跑
                child.on('error', (error) => note('spawn-error', { error: String(error && error.message) }))
                child.unref()
                note('started', { pid: child.pid, script })
                // 面板不要立刻重算——子进程还在改引擎，重算出来是中间态。
                // 等它跑完（约 30 秒）再刷一次；刷不动也无所谓，用户重启就对了。
                const t = setTimeout(() => {
                  try {
                    invalidatePatches()
                    push(true)
                  } catch {
                    /* 面板没了就算了 */
                  }
                }, 45_000)
                if (typeof t.unref === 'function') t.unref()
              } catch {
                /* 起不来子进程不能把更新本身判成失败——代码已经拉下来了 */
              }
            }
            return () => {
            // 每次点击时现判：副本落后就走同步分支，不拉代码。
            // 这个判断必须在函数体里——放外面会被 IIFE 定格成注册那一刻的结论。
            if (!isEmbeddedRuntime() && nativeMismatch(home)) return runNativeSync()
            return {
            // 这里只等「起后台进程」这一件事：实测 150 毫秒就返回。
            // 以前写 55 秒是在等整个更新跑完，那才会被 App 判超时。
            // deferred 上限 60 秒，15 秒足够起进程了。
            pending: { label: '正在启动…', timeoutMs: 15000 },
            result: async (signal) => {
              // 整个更新交给后台进程，这里只起进程然后立刻回话。
              //
              // 改成一进来就返回、而不是替换下面整段：这段代码被大段替换过几次，
              // 每次都被后续的 git 操作搞丢。插入式改动最小，也不怕后面怎么变。
              // 正在更新就别再起一个后台进程。
              //
              // 以前只靠按钮消失挡住连点——按钮是 push 驱动的，点下去到面板刷新
              // 之间还有几毫秒，手快能点第二下。两个 update-worker 同时跑会各自
              // git pull 再各自打补丁，和重装连点是一样的风险。
              if (isUpdating(home)) return { toast: '正在更新，请稍候' }
              // 没有可装的新版、副本也不落后：点它没有意义。直接回一句，
              // 别起后台进程——那一轮要拉代码、还原补丁、重打补丁，几十秒白跑。
              // 「更新」现在是常驻按钮，用户误点的机会比以前多得多。
              const hasUpdate = /有新版本/.test(String(updateText() || '')) || nativeMismatch(home)
              if (!hasUpdate) return { toast: '已是最新，无需更新' }
              // repoRoot 必须先判：以前是「先 startUpdate(home, repoRoot() || '')，再判」，
              // 非 git 安装（文档推荐的归档装法就没有 .git）传进去的是空串，worker 立刻
              // exit(2) 而状态停在 running，按钮从此一直是「重读」，再也点不出更新。
              const repoDir = repoRoot()
              if (!repoDir) return { toast: '这个安装不是 git 克隆的，点不了自动更新——按 README 第 6 章手动替换' }
              if (!signal?.aborted) {
                const early = startUpdate(home, repoDir, { label: localVersion() })
                if (early.ok) {
                  const mm = /有新版本\s*([0-9][0-9.]*)/.exec(String(updateText() || ''))
                  const tv = mm ? mm[1] : ''
                  invalidatePatches()
                  push(true)
                  // 更新是后台跑的，App 不会自己重启——必须说清「要你手动重启」，
                  // 否则用户会等着界面自己变，等半分钟以为卡住了。
                  return { toast: tv ? `正在后台更新到 ${tv}，大约半分钟后请手动重启 App` : '正在后台检查更新，大约半分钟后请手动重启 App' }
                }
              }
              const root = repoRoot()
              if (!root) return { toast: '不是 git 克隆装的，手动更新' }
              if (signal?.aborted) return { toast: '已取消，什么都没做' }
              const before = localVersion()
              // 更新前注入开没开——关注入是为了避免旧正文配新代码，重打完要按原状态打回去
              let wasOn = true
              try {
                const st = readState(home)
                // 引擎更新自动关掉的不算「用户手动关」：更新收尾要把它恢复回来，
                // 否则更新完还是关着，用户又找不到开关注入的入口（issue #5）。
                wasOn = st.enabled !== false || Boolean(st.engineAutoOff)
              } catch { wasOn = true }
              // 先花 3 秒探一下 github.com 通不通。
              // 不通就别让用户干等 git 自己的 45 秒超时——那段时间加上后面的下载，
              // 会顶到界面的等待上限，表现成「没完成」，而活儿其实干完了。
              const netOk = await probeGithub()
              const pull = netOk
                ? await run(root, 'git', ['pull', '--ff-only'], 25_000)
                : { code: 1, out: '', err: 'Failed to connect (预检没过，直接走归档)' }
              // git 走 github.com:443，很多网络环境下这个域名不通（实测只有 codeload 可达）。
              // pull 失败时退到「下载仓库归档再覆盖」——codeload 是 GitHub 的文件分发节点，
              // 跟主站不是同一条路。放在错误分支之前：成功了就直接回话，不再报错。
              if (pull.code !== 0) {
                const tarball = 'https://codeload.github.com/NANA7MI0/dsh-purge-go/tar.gz/refs/heads/main'
                const tmp = '/tmp/dshpurge-update-' + Date.now()
                const tgz = tmp + '/repo.tgz'
                const dirty = await run(root, 'git', ['status', '--porcelain', '--untracked-files=no'], 15_000)
                if (!dirty.out.trim()) {
                  // 用 node 自己下载，不调 curl：实测有平板（dsh-go 装在平板上）没装 curl，
                  // 连 wget 都没有，那条兜底路永远失败。node 22+ 自带 fetch。
                  let dlOk = true
                  let dlErr = ''
                  try {
                    // 下载这半段也收在 lib/unpack-repo.js 里，和 update-worker.mjs 共用：
                    // 以前两边各写一份，超时一个 40 秒一个 60 秒、node 检查也只有一个带分类。
                    await downloadArchive({ url: tarball, dest: tgz })
                  } catch (error) {
                    dlOk = false
                    // 把真实原因带出来。以前只 note 一句，最后统一被翻译成
                    // 「连接不上 GitHub」——旧 node、磁盘满、包不完整全被说成网络问题。
                    dlErr = String((error && error.message) || error).slice(0, 80)
                    note('download-failed', { error: dlErr })
                  }
                  // 解包+覆盖交给 lib/unpack-repo.js，和 update-worker.mjs 共用同一份：
                  // 里面会调 patches/lib/replace-repo.sh（负责「新包里没有 package.json 就不动仓库」，
                  // 以及「先铺新的、再删多余的」——中途被打断也不会留下空仓库）。
                  // 以前这里有第二份拼装，已经分叉过一次，所以收回一处。
                  const script = dlOk
                    ? unpackScript({ tgz, tmp, dest: root, minVersion: localVersion() })
                    : 'exit 1'
                  const fb = await run(root, 'sh', ['-c', script], 90_000)
                  if (fb.code !== 0) {
                    // 下载/解包/覆盖 任何一环失败，都要在这里把真实原因说出来再返回。
                    // 以前只挡了「下载失败」，下载成功但解包失败、SRC 为空、回滚失败，
                    // 都会继续往下走到 pull 的报错翻译里，被说成「连接不上 GitHub」——
                    // 用户按这个提示去开代理，永远修不好。
                    const why = dlErr
                      || String(fb.err || fb.out || '').trim().split('\n').pop()
                      || ('退出码 ' + fb.code)
                    note('tarball-failed', { code: fb.code, why: why.slice(0, 120) })
                    return { toast: '更新失败：' + why.slice(0, 30) }
                  }
                  // 走到这里 fb.code 一定是 0：非 0 上面已经 return 了。
                  {
                    const v2 = localVersion()
                    // 覆盖成功就算成功。版本没变说明本来就跟远端一样，那是「已是最新」。
                    const changed2 = Boolean(v2 && v2 !== before)
                    // 兜底这条以前直接 return 了事，还原/重打/同步一步都没做——
                    // 结果就是「代码 0.7.1、补丁按 0.6.8 打、面板还是旧样子」。
                    // 现在跟 git 那条一样走 settle。
                    runSettle(root, wasOn)
                    return {
                      toast: changed2
                        ? '已更新到 ' + v2 + '，正在重打补丁（约半分钟）'
                        : '已是最新（' + (v2 || before) + '）',
                    }
                  }
                }
              }
              if (pull.code !== 0) {
                const lines = (pull.err || pull.out).trim().split('\n')
                const why = lines[lines.length - 1] || '未知原因'
                // git 的报错全是英文，截断给用户看等于没说。按最常见的几种翻成人话，
                // 每种都给「下一步做什么」——实测最常见的两种是连不上和本地有改动。
                if (/local changes|would be overwritten/i.test(why)) {
                  return { toast: '仓库有本地改动，先 commit 或 stash' }
                }
                if (/Failed to connect|Couldn't connect|Connection timed out|Operation too slow|GnuTLS|SSL/i.test(why)) {
                  return { toast: '连接不上 GitHub，请开启网络代理' }
                }
                if (/not a git repository/i.test(why)) {
                  return { toast: '这个目录不是 git 仓库，只能手动更新' }
                }
                if (/Could not resolve host|Network is unreachable/i.test(why)) {
                  return { toast: '连接不上 GitHub，请开启网络代理' }
                }
                return { toast: '拉取失败：' + why.replace(/^fatal:\s*/i, '').slice(0, 22) }
              }
              const after = localVersion()
              const changed = after !== before || !/Already up to date/i.test(pull.out)
              if (!changed) return { toast: '已是最新（' + (after || before) + '）' }
              // 拉都拉完了，别静默——用户得知道代码已经换了、要重启
              if (signal?.aborted) return { toast: '已拉到 ' + after + '，但界面没等到回话，重启 App 生效' }
              // 拉完立刻回话，收尾（关注入→还原→重打→同步→恢复注入）放后台跑。
              //
              // 原因：手机 proot 上「还原 47 个文件 + 重打 60 条补丁 + 每个文件 node --check」
              // 实测超过 60 秒——那是 bridge 的 pending 上限，到点 App 自己弹「没完成」，
              // 而实际上活儿是干完了的。
              const afterPull = after || before
              // 用 setTimeout 而不是直接跑：这些是同步的重活，在 async 函数里直接调会把
              // 事件循环占死十几秒——连 return 的 Promise 都没机会 resolve。
              // 推到下一轮事件循环，先把 toast 发出去，再开始干活。
              runSettle(root, wasOn)
              return { toast: '已更新到 ' + afterPull + '，正在重打补丁（约半分钟），完事后重启 App' }
            },
            }
            }
          })(),
          // 这里曾经改回同步：那时还原只扫两遍快照 + 复制几十个文件，本机 74ms，
          // 在 3 秒回调超时内；而 deferred 快速完成时用户点取消会出现「点了取消却弹已还原」。
          // 后来 patchRevert 加了「逐份试备份」，份数多时要几百毫秒、手机上成倍放大，
          // 同步会撞 3 秒超时（超时后 App 丢弃返回，功能执行了但没有任何反馈），
          // 所以又回到 deferred。取消仍然只在开始前有效——见 result 里那句注释。
          //
          // 走 deferred，不跟 3 秒同步超时抢：还原要按优先级逐份试备份，
          // 备份份数多时（历史上到过 21 份）即使只扫一份也要几百毫秒，
          // 手机上 proot 慢 2–4 倍，21 份全试会超 3 秒，超时后 App 丢弃返回、
          // 功能其实执行了但用户看不到任何反馈。与 oneClick 同款：转圈 + 60 秒预算。
          patchRevert: () => ({
            pending: { label: '正在还原…', timeoutMs: 60000 },
            result: async (signal) => {
              // 取消只在「还没开始」时有效：下面是整块同步代码（两次快照扫描 + 还原），
              // 中间没有 await 让出，signal 不会在途中翻转。所以放在最开始查——放中间
              // 等于假装能中断。真让出就要把 patchSnapshot 拆成异步分片，代价远大于收益
              // （还原本身不到 1 秒，用户几乎来不及点）。
              if (signal?.aborted) return { toast: '已取消，什么都没做' }
              try {
                const before = patchSnapshot(config?.aiRoot).rows.filter((x) => x.status === 'applied').length
                const r = patchRevert(home, { root: config?.aiRoot })
                invalidatePatches()
                const after = patchSnapshot(config?.aiRoot).rows.filter((x) => x.status === 'applied').length
                push(true)
                if (r?.ok) {
                  // 备份里可能只有「尝试过但没打上」的文件（写回去内容一样），
                  // 这时已生效条数不会变——别说「已还原」让人以为补丁撤了。
                  const base = after === before ? '没有可回退的补丁（不是本插件打的）' : `已还原 ${r.restored ?? 0} 个文件`
                  // restore 会带 warnings（App 版本变化、root 不一致、老备份没记版本）。
                  // 之前只把 warnings 传到 ops 就断了，面板从来不看——用户看不到任何提示。
                  // toast 有字数限制，只带第一条、且截短。
                  // 桥接 toast 上限 40 字：base 最长 20（「没有可回退的补丁（不是本插件打的）」），
                  // 括号占 2，warning 只能留 18。原来留 24 会到 43 字，超出后整条可能被截掉。
                  const w = Array.isArray(r?.warnings) ? String(r.warnings[0] || '') : ''
                  const room = Math.max(0, 40 - base.length - 2)
                  return { toast: w && room > 4 ? `${base}（${w.slice(0, room)}）` : base }
                }
                // 版本对不上时按三种情况给不同的话——用户看到的是「该干什么」，不是错误码。
                // 用 find 而不是取 [0]：manifest 文件数对不上之类的问题会先 push 一条没 kind 的错，
                // 取第 0 个就会漏掉真正该显示的版本提示。
                const kind = (r?.errors || []).find((e) => e && e.kind)?.kind
                if (kind === 'engine_unsupported') {
                  return { toast: '引擎版本没适配，别注入（可能崩），看 README 第 6 章' }
                }
                if (kind === 'engine_supported') {
                  return { toast: '引擎版本已适配，点「一键注入」重打一次就行' }
                }
                // app_changed 这个 kind 已经不会出现了：restore 现在把 App 版本差异当警告、
                // 不再算错误（见 patches/lib/core.mjs 里 appMismatch 那段注释）。
                // 留着这个分支等于永远进不去，删掉免得以后有人照着它做判断。
                // 优先读 r.reason：有两类失败（residue>0、restored===0）errors 是空的，
                // 说明只写在 reason 里。只读 errors[0] 的话面板会弹「还原失败：未知原因」，
                // 把「引擎还有 N 个文件带补丁标记，请重装引擎包」这句最该看的吞掉。
                // 真的一句原因都拿不到时，别弹「未知原因」（用户看到这个只会更困惑），
                // 直接告诉他下一步做什么。
                const why = String(r?.reason || r?.errors?.[0]?.error || '没拿到原因，跑 sh install.sh --dry 看当前状态')
                if (why.includes('没有可还原') || why.includes('备份目录为空')) {
                  // 没有备份说明这台机器从没打过补丁（--plugin-only 装的就是这样）。
                  // 原来那句"先点一键注入打一次"把人往反方向劝：用户选的就是不打。
                  return { toast: '没打过补丁，没有可还原的内容。想用补丁层再点「一键注入」' }
                }
                // 桥接 toast 上限 40 字，前面「还原失败：」占 5 个，正文留 30。
                return { toast: `还原失败：${why.slice(0, 30)}` }
              } catch (error) {
                return { toast: `还原失败：${String(error?.message || error).slice(0, 24)}` }
              }
            },
          }),
        },
      }))
      registered.push(`panel:${PANEL_ID}`)
    } catch (error) {
      warn(`面板注册失败：${error?.message || error}`)
    }
  }

  // 记在返回数组上，方便上层在服务换代时一次性撤掉旧注册
  registered.cleanups = cleanups
  // App 只要还在订阅状态条，就说明注册活着（producer 是订阅时才调的）。
  // 上层用它判断「要不要补注册」，避免每次补都把用户眼皮底下的状态条闪一下。
  // 面板被打开过、或状态条在推，就说明注册被 App 认得，不必再补
  registered.isLive = () => panelEmitters.size > 0 || stripEmitters.size > 0
  // 把定时器集合也挂出去：uninstallDshGo 只调 cleanups，而 cleanups 里的
  // dispose 只 clearInterval，管不到 setTimeout(push, 0) 那个。
  // 不挂的话，卸载之后那个 0 毫秒定时器还会跑一次完整的 collect（扫盘几百毫秒）。
  registered.timers = timers
  return registered
}

/** 撤掉上一次注册。服务换代或插件卸载时调用。 */
export function uninstallDshGo(registered) {
  for (const dispose of registered?.cleanups ?? []) {
    try {
      if (typeof dispose === 'function') dispose()
    } catch {
      /* 旧注册已经没了 */
    }
  }
  // 清掉所有还没跑完的定时器。cleanups 里的 dispose 只 clearInterval，
  // setTimeout(push, 0) 那种一次性定时器没人管——卸载之后它会照跑一次完整 collect。
  for (const t of registered?.timers ?? []) {
    try { clearTimeout(t); clearInterval(t) } catch { /* 已跑完 */ }
  }
  try { registered?.timers?.clear?.() } catch { /* 兼容普通数组 */ }
  return []
}
