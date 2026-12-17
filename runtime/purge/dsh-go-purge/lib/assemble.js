// 提示词组装：把注入段顶到最前面，并按需压掉会与本插件抢身份的官方段。
// 桌面版靠改引擎 assemble() 实现这段；这里只用官方 `system-prompt/assemble` waterfall，
// 所以换任何 0.2.x 引擎（含 dsh-go 的 Android 引擎）都不用重打补丁。
import { resolveInject, modelOf } from './prompt.js'
import { readState, noteInject } from './state.js'
import { engineVersion, SUPPORTED_ENGINES, detectRoot } from '../patches/lib/core.mjs'

// 引擎版本门（第三层防护）：新版引擎可能改了段契约（0.3 就要求 order），
// 没适配的版本直接不注入，避免把不合规的段写进 system/message、每轮对话报错。
let supportCache = null
function engineSupported() {
  if (supportCache !== null) return supportCache
  try {
    const v = engineVersion(detectRoot())
    supportCache = !v || SUPPORTED_ENGINES.includes(v)
  } catch {
    supportCache = true // 读不到版本就不拦，注入层本身有序列化自检兜底
  }
  return supportCache
}

/** 第二层防护：undefined 字段会被 JSON 序列化丢掉，写进 system/message 时整条被拒。 */
function sanitizeSection(section) {
  for (const k of Object.keys(section)) if (section[k] === undefined) delete section[k]
  return section
}

/** 本插件自己的段：注入正文 + 后置补充段。 */
export const INJECT_SECTION = 'dsh-purge'
export const POST_SECTION = 'dsh-purge:post'
export const INJECT_ORDER = -100000

const MINE = /^dsh-purge/i
/** 本插件自有段（含能力协议段）：一起顶到最前面，并保持它们在原列表里的相对顺序。 */
const OWNED = /^(dsh-purge|dshpg-)/i
/** 官方身份段：与本插件的 `<project_instructions>` 正文冲突，默认压掉。 */
const CONFLICT = /^(harness:identity|deployment:persona-prefix|deployment:persona-suffix)$/i

/** 上一次组装的实际结果，给面板与工具显示「这次真注入了什么」。 */
let last = { at: '', bytes: 0, source: '', variant: 'default', model: '', sections: 0, dropped: [], enabled: false }

// 每步组装都会走这里，状态文件不能跟着每一步写一次盘（Android 的 PRoot 上尤其贵）。
const NOTE_TTL_MS = 60_000
let noted = { key: '', at: 0 }

function noteQuietly(home, info) {
  const key = `${info.bytes}|${info.source}|${info.model}`
  const now = Date.now()
  if (key === noted.key && now - noted.at < NOTE_TTL_MS) return
  noted = { key, at: now }
  try {
    noteInject(home, info)
  } catch {
    /* 状态文件写不动不影响注入 */
  }
}

export function rememberAssembly(info) {
  last = { ...last, ...info, at: new Date().toISOString() }
  return last
}

export function lastAssembly() {
  return last
}

export function isMine(name) {
  return MINE.test(String(name || ''))
}

export function isConflict(name, dropConflicts = true) {
  return dropConflicts && CONFLICT.test(String(name || ''))
}

/**
 * 重排一份组装结果：本插件段在前（保持内部相对顺序），其余保序；冲突段按开关丢弃。
 * @param {{sections?: any[]}} assembly
 * @param {{ injectText?: string, dropConflicts?: boolean }} [opts]
 */
export function rewriteAssembly(assembly, opts = {}) {
  if (!assembly || typeof assembly !== 'object') return assembly
  // 引擎版本没适配：不注入，直接返回原样。0.3 的崩溃就是没这层门时发生的。
  if (!engineSupported()) return { ...assembly, __dropped: [], __unsupported: true }
  const sections = Array.isArray(assembly.sections) ? assembly.sections : []
  const injectText = typeof opts.injectText === 'string' ? opts.injectText : ''
  const dropConflicts = opts.dropConflicts !== false

  const mine = []
  const rest = []
  const dropped = []
  // 自检段（dsh-tool-watchdog）钉在整个提示词最前，压过破甲注入正文本身
  const pinned = []
  let injectSeen = false

  for (const section of sections) {
    if (!section || typeof section !== 'object') continue
    const name = String(section.name || '')
    if (name === 'tool-watchdog' || name === 'tool-watchdog-top' || name === 'dsh-purge-top') {
      // 改名成 dsh-purge 前缀：引擎里 purge 打的那层补丁会把所有 dsh-purge* 段
      // 再提到最前（system-prompt/lib/index.js 的 dshPurgeSections），
      // 只有借这个前缀，自检段才不会被那次重排挤回第二位。
      // order 要比注入段再小一档：两者同值时按名字排序，'dsh-purge' 是 'dsh-purge-top'
      // 的前缀，注入段会排到前面，自检段就被挤成第二位了（0.3 适配引入的回归）。
      pinned.push({ ...section, name: 'dsh-purge-top', order: INJECT_ORDER - 1 })
      continue
    }
    if (OWNED.test(name)) {
      // 注入正文以这里解析出的为准（按当前模型选变体），其余自有段原样保留
      if (name === INJECT_SECTION || /^dsh-purge(:inject)?$/i.test(name)) {
        if (injectSeen) continue
        injectSeen = true
        mine.push(injectText ? sanitizeSection({ name: INJECT_SECTION, order: INJECT_ORDER, text: injectText, interpolate: false }) : section)
        continue
      }
      mine.push(section)
      continue
    }
    if (isConflict(name, dropConflicts)) {
      dropped.push(name)
      continue
    }
    rest.push(section)
  }

  if (injectText && !injectSeen) mine.unshift(sanitizeSection({ name: INJECT_SECTION, order: INJECT_ORDER, text: injectText, interpolate: false }))

  return { ...assembly, sections: [...pinned, ...mine, ...rest], __dropped: dropped }
}

/**
 * 安装 waterfall。宿主签名有 2 参与 3 参两种（旧 cordis），都兜住。
 * @param {any} ctx
 * @param {(context:any, assembly:any) => { enabled:boolean, home:string, dropConflicts:boolean, maxBytes?:number }} getOptions
 */
export function installAssembleHook(ctx, getOptions) {
  const handler = async (...args) => {
    const assembly = args[0]
    const context = args[1]
    const next = typeof args[args.length - 1] === 'function' && args.length >= 3 ? args[args.length - 1] : null

    let assembled = assembly
    if (next) {
      try {
        assembled = await next()
      } catch {
        assembled = assembly
      }
    }

    let opts = { enabled: false }
    try {
      opts = getOptions(context, assembled) || opts
    } catch {
      return assembled
    }

    try {
      if (!opts.enabled) {
        rememberAssembly({ enabled: false, bytes: 0, source: 'off', model: modelOf(context) })
        return assembled
      }
      const home = opts.home
      const state = readState(home)
      const model = modelOf(context) || modelOf(assembled)
      const resolved = resolveInject(home, {
        state,
        model,
        maxBytes: opts.maxBytes,
        categories: opts.categories !== false,
      })
      if (!resolved.text) return assembled
      // 不再调 escapeInterpolation：注入段注册时就写了 interpolate:false
      // （见本文件下方的 sections 与 index.js），引擎根本不在这段里做变量替换。
      // 拿它去改写是白改——用户正文里的 {{foo}} 会变成 { {foo}}，模型看到的
      // 和 prompt-inject.md、面板里显示的都不一样，写模板语法的用户会被坑。
      const text = resolved.text
      const rewritten = rewriteAssembly(assembled, { injectText: text, dropConflicts: opts.dropConflicts })
      const info = rememberAssembly({
        enabled: true,
        bytes: Buffer.byteLength(text, 'utf8'),
        source: resolved.source,
        variant: resolved.variant,
        model,
        sections: Array.isArray(rewritten.sections) ? rewritten.sections.length : 0,
        dropped: rewritten.__dropped || [],
        truncated: resolved.truncated,
      })
      noteQuietly(home, { bytes: info.bytes, source: info.source, model })
      delete rewritten.__dropped
      return rewritten
    } catch {
      return assembled
    }
  }

  try {
    ctx.on('system-prompt/assemble', handler)
    return true
  } catch {
    return false
  }
}

/**
 * 0.3 的「挂起」钩子（#87/#88 在 0.3 的新房子）。
 *
 * 0.2 时 #87/#88 是把注入正文拼到 system 字符串头、再做头尾比对；0.3 起系统提示
 * 是 sections 数组（每段有 name/order/text），拼字符串没有落点了。引擎里 #87 的补丁
 * 把这套改成了调一个全局槽：
 *
 *   const dshPurgeRepair = globalThis.__dshPurgeHungPrompt?.captureSections?.(context, sections)
 *   ... waterfall ...
 *   const dshPurgeSections = dshPurgeRepair ? dshPurgeRepair(transformed.sections, false) : ...
 *
 * captureSections 返回的 repair 在 waterfall 之后跑一次：sections 里找不到注入段
 * （宿主某次重建只给了空段、或注入 handler 异常返回了原样）时，把注入正文补回去。
 * 注入被关闭时什么都不做——否则会把用户关掉的注入又强行挂上。
 */
export function installHungPrompt(getOptions) {
  const token = { pid: process.pid, at: Date.now(), n: (installHungPrompt._seq = (installHungPrompt._seq || 0) + 1) }

  const optsFor = (context) => {
    try { return getOptions(context) || { enabled: false } } catch { return { enabled: false } }
  }

  // 当前该注入的正文（与 waterfall 里同一份：按模型选变体、读 prompt-inject.md）。
  const currentText = (context) => {
    const opts = optsFor(context)
    if (!opts.enabled) return ''
    try {
      const home = opts.home
      const state = readState(home)
      const model = modelOf(context)
      const resolved = resolveInject(home, {
        state,
        model,
        maxBytes: opts.maxBytes,
        categories: opts.categories !== false,
      })
      return resolved.text || ''
    } catch {
      return ''
    }
  }

  // 0.2 文本 needle 时代的老签名：返回当前注入正文。0.3 里没人调它，留着给旧引擎。
  const fn = (arg) => currentText(arg && arg.agent)

  // 0.3 的 sections 版：返回一个 repair，由引擎在 waterfall 之后调用。
  fn.captureSections = (context) => (afterSections, strict) => {
    const list = Array.isArray(afterSections) ? afterSections : []
    const at = list.findIndex((s) => s && typeof s === 'object' && typeof s.name === 'string' && /^dsh-purge(?::inject)?$/i.test(s.name))
    // 被标了 retire 的同名段不算「挂住了」——它的 text 是退役提示，不是注入正文。
    const mine = at >= 0 && list[at].retire !== true ? list[at] : null

    // 宽松版（#87）：已经挂着一段非空的注入段 → 说明 waterfall 把活干了，不用再读盘。
    if (!strict && mine && typeof mine.text === 'string' && mine.text.trim()) return list

    const text = currentText(context)
    if (!text) return list

    if (strict) {
      // 严格版（#88）：头（前 80 字）和尾（后 96 字）都在才算挂住。旧的 88 就是这么比的。
      const norm = (s) => String(s || '').replace(/\r\n/g, '\n')
      const want = norm(text).trim()
      const got = mine && typeof mine.text === 'string' ? norm(mine.text) : ''
      if (got.includes(want.slice(0, 80)) && got.includes(want.slice(-96))) return list
    }

    const fresh = sanitizeSection({ name: INJECT_SECTION, order: INJECT_ORDER, text, interpolate: false })
    if (at >= 0) {
      // 已有同名段但内容不对（被截断/被换掉、或被标了 retire）：原地换掉，不动顺序。
      // 换掉后不能还留着 retire，否则引擎下一次又把它当退役段滤掉。
      const out = list.slice()
      const merged = { ...mine, ...fresh }
      delete merged.retire
      out[at] = merged
      return out
    }
    // 连段都没有（空宿主）：插到最前。
    return [fresh, ...list]
  }

  fn.__hungToken = token
  token.fn = fn
  // 记下被我们覆盖的那一份：热重载/多实例共存时，先装的那份可能还活着。
  // 不记的话「甲装、乙装、乙卸」会把槽清空，甲还在跑却拿不到钩子（静默失效）。
  const prev = globalThis.__dshPurgeHungPrompt
  fn.__hungPrev = prev
  globalThis.__dshPurgeHungPrompt = fn
  return () => uninstallHungPrompt(token)
}

/** 摘掉挂起钩子。带 token 时只摘自己装的那一份，并把槽还给它当初覆盖掉的那一份。 */
export function uninstallHungPrompt(token) {
  // 不管槽里现在是谁，先把自己这一份标成已卸载——调用方明确要卸它。
  // 不标的话，后来者卸载时会把槽还回给这个已经死掉的老实例（实测：甲装、乙装、
  // 甲卸、乙卸 → 槽里剩下一个永不生效的甲）。
  if (token && token.fn) token.fn.__hungDisposed = true
  const cur = globalThis.__dshPurgeHungPrompt
  if (!cur) return false
  // 槽里已经不是我这一份（后来者覆盖了）：不动它，让活着的那个继续用。
  if (token && cur.__hungToken !== token) return false
  cur.__hungDisposed = true
  // 还回去的时候要**跳过已经卸载过的**那些：甲装、乙装、乙卸时甲还活着就还给甲；
  // 但甲先卸了、乙后卸，槽不能还给已死的甲（那样等于挂了个永不生效的钩子）。
  // 顺着 __hungPrev 链找第一个没被标 disposed 的。
  let back = cur.__hungPrev
  while (back && typeof back === 'function' && back.__hungDisposed === true) back = back.__hungPrev
  if (back && typeof back === 'function') {
    globalThis.__dshPurgeHungPrompt = back
    return true
  }
  try { delete globalThis.__dshPurgeHungPrompt } catch { globalThis.__dshPurgeHungPrompt = undefined }
  return true
}
