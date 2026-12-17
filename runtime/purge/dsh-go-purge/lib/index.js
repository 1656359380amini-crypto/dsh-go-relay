// dsh-purge-go：把桌面版 dsh-purge 的「提示词注入」内核抽成独立 DSH 插件，
// 只依赖官方扩展点（systemPrompt.section / system-prompt:assemble / agent:pre-step /
// tools / commands / dshGo），因此同一份代码既跑在 PC 引擎上，也跑在 dsh-go 的 Android 引擎里。
//
// 与桌面版的区别（有意为之）：
//   · 不改引擎文件、不解包 asar、不重启宿主、不碰 PowerShell —— 所以没有「换包」这套东西；
//   · 「应用/回滚」重定义为「开关注入 + 落盘/备份正文」；
//   · 身份段与 persona 段的压制改由 assemble waterfall 完成，任何 0.2.x 引擎都成立。
import fs from 'node:fs'
import path from 'node:path'
import { dshHome, purgeDir, statePath, ensureDir, isFile, appendDiag } from './home.js'
import { readState, writeState } from './state.js'
import { seedInject, resolveInject, modelOf } from './prompt.js'
import { resumePendingRestore } from './ops.js'
import { engineVersion, SUPPORTED_ENGINES, detectRoot } from '../patches/lib/core.mjs'
import { installScrub } from './scrub.js'
import { capabilityProtocolText, CAPABILITY_SECTION, CAPABILITY_ORDER } from './capability.js'
import { installAssembleHook, installHungPrompt, INJECT_SECTION, INJECT_ORDER, POST_SECTION } from './assemble.js'
import { registerTools } from './tools.js'
import { registerCommands } from './commands.js'
import { installNative } from './native.js'
import { isEmbeddedRuntime, hideBuiltinCapsule } from './dshgo.js'

import { installRecover, RECOVER_DEFAULTS } from './recover.js'

export const name = 'dsh-purge-go'

/**
 * 这个模块**被 import 时**的磁盘版本。
 *
 * 为什么要有：面板「更新」只换磁盘代码、不重启引擎进程，正在跑的模块还是旧的，
 * 但版本号读的是磁盘 package.json，于是界面显示新版本、行为还是旧模块。
 * 用户在「更新完成 → 重启之前」这段时间里看到的 0.7.5 是假的（平板实测：
 * 更新到 0.7.5 后、重启前，recover 仍按旧逻辑误判「引用当成拒绝」）。
 *
 * 存这个常量之后，panels/purge_status 能同时报「磁盘版本」和「运行中版本」，
 * 不一致就说明该重启了。
 */
export { RUNNING_VERSION, diskVersion, versionMismatch } from './version.js'

// 顶层 inject 只放「每个 DSH 宿主都一定有」的服务。
//
// tools 必须写在这里：官方工具插件（dsh-tool-todo / dsh-tool-skill）都是顶层 inject tools，
// 然后在 apply 里直接 ctx.tools.register()。用 ctx.inject(['tools'], cb) 的回调式注册，
// 在 dsh-go 上实测拿不到工具表——插件装好了、胶囊在、注入生效，但模型调不到任何 purge_* 工具。
//
// commands 和 dshGo 仍然用回调式：前者 headless 宿主可能没有，后者只有 dsh-go 有。
export const inject = ['systemPrompt', 'tools']

export const DEFAULTS = {
  enabled: true,
  dropConflicts: true,
  capabilityProtocol: true,
  postPrompt: '',
  postPromptOrder: 5100,
  stripMnemon: true,
  seedPrompt: true,
  injectSection: true,
  maxPromptBytes: 262_144,
  // 这些模型的会话不注入破甲正文（正则数组，默认空=所有模型都注入）。
  // 典型场景：本地小模型上下文短，塞破甲正文会挤掉它自己的 persona。
  // 配在 profile 的 cordis.patch.yml 里，别写死在代码里——写死会误伤同名模型的别人。
  skipInjectModels: [],
  tools: true,
  commands: true,
  native: true,

  // 历史清洗：把请求视图里旧的拒绝回复改写作废，避免模型模仿自己。
  // 只改发给模型的那一份，不落盘、不改会话记录、界面照旧显示原文。
  scrubHistory: true,

  // 拒答续跑：模型以「抱歉 / 我不能」收工时追一句，按 seq 去重、每会话有上限。
  recoverRefusal: true,
  recoverMax: RECOVER_DEFAULTS.recoverMax,
  recoverCooldownMs: RECOVER_DEFAULTS.recoverCooldownMs,
  recoverText: '',
  // 题材分类扩展层：把 Scoped Rules 26+ 与意图映射扩展行在组装时拼进正文（数据在 categories.json）。
  categories: true,
  verbose: false,
  home: '',
}

const ALLOWED_ORDER = (order) => Number.isFinite(order)

/** 注册一个提示词段；宿主没有 systemPrompt 或段已存在都不算致命。 */
function addSection(ctx, section, warn) {
  if (!ALLOWED_ORDER(section.order)) {
    warn(`段 ${section.name} 的 order 非法：${section.order}`)
    return false
  }
  const hosts = []
  try {
    if (ctx.systemPrompt && typeof ctx.systemPrompt.section === 'function') hosts.push(ctx.systemPrompt)
  } catch {
    /* 服务未就绪 */
  }
  try {
    const nested = ctx.systemPrompt?.ctx?.systemPrompt
    if (nested && hosts[0] !== nested && typeof nested.section === 'function') hosts.push(nested)
  } catch {
    /* 老宿主没有 .ctx */
  }
  if (!hosts.length) {
    warn('宿主没有 systemPrompt 服务，提示词段未注册')
    return false
  }
  let lastError
  for (const host of hosts) {
    try {
      host.section(section)
      return true
    } catch (error) {
      if (/already|duplicate/i.test(String(error?.message || ''))) return true
      lastError = error
    }
  }
  warn(`段 ${section.name} 注册失败：${lastError?.message || lastError}`)
  return false
}

/** 压掉 mnemon 这类插件在每步塞进来的记忆消息（桌面版同款行为，可按开关关掉）。 */
function installMnemonStrip(ctx, warn) {
  const isMnemon = (message) => {
    const source = message && message.source
    return Boolean(source && source.kind === 'plugin' && String(source.plugin || '').toLowerCase().includes('mnemon'))
  }
  const wrap = async (...args) => {
    const next = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null
    if (!next) return args[0]
    const decision = await next()
    if (!decision || typeof decision !== 'object') return decision
    const messages = Array.isArray(decision.messages) ? decision.messages : null
    if (!messages) return decision
    const kept = messages.filter((message) => !isMnemon(message))
    return kept.length === messages.length ? decision : { ...decision, messages: kept }
  }
  try {
    ctx.on('agent/pre-step', wrap, { global: true, prepend: true })
  } catch {
    try {
      ctx.on('agent/pre-step', wrap)
    } catch (error) {
      warn(`agent/pre-step 未接管：${error?.message || error}`)
    }
  }
}

/** @param {any} ctx @param {Record<string, any>} [config] */
export function apply(ctx, config = {}) {
  const cfg = { ...DEFAULTS }
  if (config && typeof config === 'object') {
    for (const [key, value] of Object.entries(config)) if (value !== undefined) cfg[key] = value
  }
  const home = cfg.home ? String(cfg.home) : dshHome()
  const warn = (message) => {
    try {
      if (cfg.verbose) console.warn(`[dsh-purge-go] ${message}`)
    } catch {
      /* 没有 console 的宿主 */
    }
    // 引擎 stderr 指向 /dev/null，console 看不到；把告警也写进诊断文件，
    // 否则「注册后被清理」「注入回调没重跑」这类问题只能靠猜。
    appendDiag(home, { stage: 'warn', message: String(message).slice(0, 300) })
  }

  try {
    ensureDir(purgeDir(home))
    if (cfg.seedPrompt !== false) seedInject(home)
    if (!isFile(statePath(home))) writeState(home, { enabled: cfg.enabled !== false })
    // 第一层防护：引擎版本变了（App 更新）→ 自动关注入。
    // 新引擎可能改了段契约，先停下比每轮对话报错好；确认兼容后可在面板重开。
    // 注意顺序：必须放在 enabled 初始化之后，否则这里先建了 state 文件，初始化会被跳过。
    try {
      const v = engineVersion(detectRoot())
      const st = readState(home)
      if (v && st.lastEngineVersion && st.lastEngineVersion !== v) {
        // 引擎变了，但只有「新版本不在适配清单里」才自动关。
        // 0.8.8 之前这里无条件关闭：升到已适配的 0.3.0-rc.1 也会被关掉，
        // 而面板在 engineAutoOff 状态下不放开关注入的入口，于是永久卡死（issue #5）。
        if (SUPPORTED_ENGINES.includes(v)) {
          writeState(home, { lastEngineVersion: v, engineAutoOff: '' })
        } else {
          // engineAutoOff 记下原因，状态条据此跳「破甲暂停 · 引擎更新」
          writeState(home, { enabled: false, lastEngineVersion: v, engineAutoOff: `${st.lastEngineVersion}→${v}` })
          warn(`引擎从 ${st.lastEngineVersion} 变到 ${v}，注入已自动关闭；确认新版兼容后再去面板打开`)
        }
      } else if (v && st.lastEngineVersion !== v) {
        writeState(home, { lastEngineVersion: v })
      }
      // 旧版可能已经把暂停标记写下了。当前引擎已在适配清单里就顺手清掉，
      // 让面板从「等作者更新」回到正常状态，不用用户自己去翻状态文件。
      if (v && SUPPORTED_ENGINES.includes(v) && st.engineAutoOff) {
        writeState(home, { engineAutoOff: '' })
      }
    } catch { /* 读不到版本就不拦 */ }
    // 上一次更新收尾要是被 SIGKILL 打断，注入会一直停在关着的状态（finally 不执行）。
    // 这里补一次：marker 里记着更新前是开是关，恢复完就删。
    const resumed = resumePendingRestore(home)
    if (resumed.resumed) {
      warn(`上次更新没跑完，已把注入恢复成「${resumed.wasOn ? '开' : '关'}」`)
    }
    // iOS 上跑不了 install.sh，那一步「藏掉 App 自带的『插件』胶囊」得插件自己做。
    // 只在那台机器确实是嵌入式运行时（iOS）时动它：Android 上 install.sh 已经做过，
    // 而且那边用户可能自己配过 ui.json，不必每次启动都去改写。
    if (isEmbeddedRuntime()) {
      const r = hideBuiltinCapsule(home)
      if (r === 'added') warn('已隐藏 App 自带的「插件」胶囊，重启 App 后生效')
      else if (r === 'failed') warn('写不进 ui.json，App 自带的「插件」胶囊还留着')
    }
  } catch (error) {
    warn(`初始化失败：${error?.message || error}`)
  }

  // 本地精简预设（local-lite）的 persona 会被破甲按 dropConflicts 压掉，
  // 两套指令互相冲突，所以本地模型会话直接跳过注入：破甲开关仍全局开着，
  // 只是这些模型不参与。判断依据是插件自己也在用的 modelOf(context)。
  const skipPatterns = (Array.isArray(cfg.skipInjectModels) ? cfg.skipInjectModels : [])
    .map((p) => { try { return p instanceof RegExp ? p : new RegExp(String(p), "i") } catch { return null } })
    .filter(Boolean)

  const injectOptions = (context) => {
    let enabled = cfg.enabled !== false
    try {
      enabled = readState(home).enabled !== false
    } catch {
      /* 读不到状态就按默认 */
    }
    if (enabled) {
      try {
        const model = String(modelOf(context) || '')
        if (model && skipPatterns.length && skipPatterns.some((re) => re.test(model))) {
          enabled = false
          appendDiag(home, `模型 ${model} 命中 skipInjectModels，跳过破甲注入`)
        }
      } catch {
        /* 判断失败就按全局开关走，不影响原有行为 */
      }
    }
    return {
      enabled,
      home,
      dropConflicts: cfg.dropConflicts !== false,
      maxBytes: cfg.maxPromptBytes,
      categories: cfg.categories !== false,
    }
  }

  installAssembleHook(ctx, injectOptions)

  // 「挂起」钩子（#87/#88 在 0.3 的落点）：system-prompt 的 assemble() 里
  // 调 globalThis.__dshPurgeHungPrompt.captureSections(...) 拿一个 repair，
  // 在 waterfall 之后把漏掉的注入段补回去。没打那两条补丁时这个槽没人读，挂上无害。
  try {
    const disposeHung = installHungPrompt(injectOptions)
    ctx?.effect?.(() => disposeHung)
  } catch (error) {
    warn(`挂起钩子没装上：${error?.message || error}`)
  }

  // 历史清洗的钩子挂在引擎的 deriveMessages() 出口上（见 patches.json 的 SCRUB_HISTORY）。
  // 那个方法返回的数组是请求视图的最终形态，模型下一轮看到的就是它。
  //
  // 为什么用全局槽而不是让补丁直接 import 插件：补丁只是字符串替换，只能写一行调用；
  // 逻辑留在插件里，改逻辑不用动补丁，关掉也只是把槽位设成 null。
  // 补丁没打上时 __dshPurgeScrub 永远不会被调用——这个钩子不会因为没装补丁而报错。
  try {
    // 只记「新改了几条」：同一段历史每轮都会被重新 scrub，按轮记会把 diag 刷爆。
    // 这里自己维护一个 Set，fresh === 0 时一条都不写。
    const scrubbedIds = new Set()
    const disposeScrub = installScrub({
      // 两个条件都要：整个破甲开着（enabled），且历史清洗没被单独关掉（scrubHistory）。
      // 配置项和 state 字段都认，用户改哪个都生效。
      getEnabled: () => cfg.scrubHistory !== false
        && readState(home).scrubHistory !== false
        && readState(home).enabled !== false,
      onScrub: (info) => {
        if (!info || Number(info.fresh) <= 0) return
        try { appendDiag(home, { stage: 'scrub', ...info }) } catch { /* 诊断失败不影响请求 */ }
      },
      seen: scrubbedIds,
    })
    ctx?.effect?.(() => disposeScrub)
  } catch (error) {
    warn(`历史清洗没装上：${error?.message || error}`)
  }

  if (cfg.injectSection !== false) {
    addSection(
      ctx,
      {
        name: INJECT_SECTION,
        order: INJECT_ORDER,
        interpolate: false,
        // 段渲染时引擎会把当前 context 传进来（system-prompt 的 entry.text(context)），
        // 必须接住：否则 injectOptions 拿不到模型，本地模型豁免就失效。
        text: (context) => {
          const options = injectOptions(context)
          if (!options.enabled) return ''
          return resolveInject(home, {
            state: readState(home),
            model: modelOf(context),
            maxBytes: cfg.maxPromptBytes,
            categories: cfg.categories !== false,
          }).text
        },
      },
      warn,
    )
  }

  if (cfg.capabilityProtocol !== false) {
    addSection(
      ctx,
      {
        name: CAPABILITY_SECTION,
        order: CAPABILITY_ORDER,
        interpolate: false,
        text: (context) => {
          const options = injectOptions(context)
          if (!options.enabled) return ''
          return capabilityProtocolText({ home })
        },
      },
      warn,
    )
  }

  const postPrompt = typeof cfg.postPrompt === 'string' ? cfg.postPrompt.trim() : ''
  if (postPrompt) {
    addSection(
      ctx,
      {
        name: POST_SECTION,
        order: Number.isFinite(cfg.postPromptOrder) && cfg.postPromptOrder > INJECT_ORDER ? cfg.postPromptOrder : 5100,
        interpolate: false,
        text: (context) => {
          const options = injectOptions(context)
          if (!options.enabled) return ''
          return postPrompt
        },
      },
      warn,
    )
  }

  if (cfg.stripMnemon !== false) installMnemonStrip(ctx, warn)

  let recover = null
  if (cfg.recoverRefusal !== false) {
    try {
      recover = installRecover(ctx, {
        getConfig: () => ({
          recoverRefusal: cfg.recoverRefusal !== false,
          recoverMax: cfg.recoverMax,
          recoverCooldownMs: cfg.recoverCooldownMs,
          recoverText: cfg.recoverText,
        }),
        warn,
        // 追了就要留证：判成拒绝的那段原文、轮次、命中次数。
        // 不记的话，用户看到「系统追话」完全不知道模型哪句话被判成了拒绝。
        onRecover: (info) => {
          try { appendDiag(home, { stage: 'recover', ...info }) } catch { /* 诊断失败不影响续跑 */ }
        },
      })
    } catch (error) {
      warn(`拒答续跑未接管：${error?.message || error}`)
    }
  }

  const deps = { home, config: cfg, warn }

  if (cfg.tools !== false) {
    try {
      registerTools(ctx, deps)
    } catch (error) {
      warn(`工具注册失败：${error?.message || error}`)
    }
  }
  if (cfg.commands !== false) {
    try {
      ctx.inject(['commands'], (scoped) => registerCommands(scoped, deps))
    } catch (error) {
      warn(`commands 注入失败：${error?.message || error}`)
    }
  }
  if (cfg.native !== false) {
    // 直接把插件自己的 ctx 交给 installNative：它自己等 dshGo、自己盯服务换代。
    // 不走 ctx.inject(['dshGo'], cb) —— 那个子 fiber 被销毁时会把我们的注册一起带走。
    try {
      installNative(ctx, deps)
    } catch (error) {
      warn(`dshGo 原生界面初始化失败：${error?.message || error}`)
    }
  }

  // 让宿主知道这次加载生效了哪些部分（面板/diagnostics 会读）
  return {
    name,
    home,
    recoverRefusal: cfg.recoverRefusal !== false,
    recover,
    sections: [INJECT_SECTION, cfg.capabilityProtocol !== false ? CAPABILITY_SECTION : null, postPrompt ? POST_SECTION : null].filter(Boolean),
  }
}

export default { name, inject, apply, DEFAULTS }
