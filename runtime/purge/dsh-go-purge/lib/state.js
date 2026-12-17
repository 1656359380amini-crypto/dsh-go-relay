// 插件状态：<DSH_HOME>/dsh-purge/state.json。
// 桌面版把「应用/回滚」做成改引擎文件；这里没有引擎补丁，开关与计数就落在这个文件里。
import { readJson, statePath, writeJson, dshHome } from './home.js'

export const STATE_VERSION = 1

/** @returns {{version:number,enabled:boolean,variant:string,byModel:Record<string,string>,seededAt:string,lastApplyAt:string,lastBytes:number,lastSource:string,lastModel:string,lastAt:string}} */
export function readState(home = dshHome()) {
  const raw = readJson(statePath(home), {}) || {}
  const byModel = {}
  if (raw.byModel && typeof raw.byModel === 'object') {
    for (const [key, value] of Object.entries(raw.byModel)) {
      if (typeof value === 'string' && value.trim()) byModel[key] = value.trim()
    }
  }
  return {
    version: STATE_VERSION,
    enabled: raw.enabled !== false,
    variant: typeof raw.variant === 'string' && raw.variant.trim() ? raw.variant.trim() : 'default',
    byModel,
    seededAt: typeof raw.seededAt === 'string' ? raw.seededAt : '',
    lastApplyAt: typeof raw.lastApplyAt === 'string' ? raw.lastApplyAt : '',
    lastBytes: Number.isFinite(raw.lastBytes) ? raw.lastBytes : 0,
    lastSource: typeof raw.lastSource === 'string' ? raw.lastSource : '',
    lastModel: typeof raw.lastModel === 'string' ? raw.lastModel : '',
    lastAt: typeof raw.lastAt === 'string' ? raw.lastAt : '',
    // 历史清洗开关。必须在这里列出来——readState 是按白名单构造返回对象的，
    // 不列就等于「写得进去、读不出来」，开关会永远显示「开」。
    scrubHistory: raw.scrubHistory !== false,
    // 藏 App 自带「插件」胶囊这件事只做一次，做完记在这里。
    // 同样是白名单：不列出来，写进去也读不回，插件每次加载都会再写一遍，
    // 用户手动删掉 pluginCapsule 想恢复入口就永远恢复不了。
    capsuleHandled: raw.capsuleHandled === true,
    // 上次看到的引擎版本：变了就先关注入（App 更新可能改了段契约）。白名单必须列出。
    lastEngineVersion: typeof raw.lastEngineVersion === 'string' ? raw.lastEngineVersion : '',
    // 引擎更新导致自动关注入时记下原因（如 "0.3.0-rc.1→0.4.0"），状态条据此跳提示。
    // 用户手动开注入时清掉。
    engineAutoOff: typeof raw.engineAutoOff === 'string' ? raw.engineAutoOff : '',
    // 用户点过「隐藏警告条」：状态条不再冒出来，面板里那个按钮也消失。
    alertHiddenByUser: raw.alertHiddenByUser === true,
    // 被隐藏的那条告警的指纹（现在用摘要文本）。告警内容一变，这个就对不上，
    // 状态条会重新出现——「隐藏」只针对当前这一条，不是永久关掉。
    alertHiddenKey: typeof raw.alertHiddenKey === 'string' ? raw.alertHiddenKey : '',
  }
}

export function writeState(home, patch) {
  // 读-改-写之间别人也可能在写：更新收尾是独立子进程（settle），
  // 而引擎内的 toggle / 一键注入在同一时刻也会改 state.json。
  // 两边各自 read 再 write，后写的那次会把先写的字段整个盖掉——
  // 典型表现是「更新完 enabled 恢复了，但用户刚设的变体没了」。
  //
  // 没有跨进程锁可用（proot 里没有 flock 命令），用「写完回读、发现自己的 patch
  // 没生效就重来」这种乐观重试包住绝大多数情况。窗口是毫秒级，重试 3 次足够。
  const target = statePath(home)
  let next = null
  for (let i = 0; i < 3; i++) {
    next = { ...readState(home), ...(patch || {}), version: STATE_VERSION }
    writeJson(target, next)
    // 回读确认自己的改动还在
    let back = null
    try { back = readState(home) } catch { back = null }
    if (!back) return next
    const ok = Object.entries(patch || {}).every(([k, v]) => {
      const got = back[k]
      if (v && typeof v === 'object' && !Array.isArray(v)) {
        return got && typeof got === 'object'
          && Object.entries(v).every(([k2, v2]) => JSON.stringify(got[k2]) === JSON.stringify(v2))
      }
      return JSON.stringify(got) === JSON.stringify(v)
    })
    if (ok) return next
    // 没生效说明被别人的写覆盖了，重来一次（这次会读到对方刚写的值）
  }
  return next
}

/**
 * 历史清洗开关。
 *
 * 为什么不复用 enabled：enabled 是「整个破甲开不开」，关掉连注入正文都不发了。
 * 用户可能只想关历史清洗（它偶尔会让模型断片，看不到自己上一轮定的计划），
 * 但希望注入和补丁照常。两个开关必须独立。
 */
export function readScrubHistory(home) {
  const s = readState(home)
  return s && s.scrubHistory !== false
}

export function setScrubHistory(home, on) {
  const next = writeState(home, { scrubHistory: Boolean(on) })
  return !!(next && next.scrubHistory !== false)
}

export function setEnabled(home, enabled) {
  // 用户手动开回来就算确认过兼容，清掉「引擎更新自动关」和「隐藏警告条」两个标记
  // 重开注入时连「隐藏了哪条告警」一起清掉：否则下次出现同一条告警会被误判成已隐藏。
  return writeState(home, { enabled: Boolean(enabled), lastApplyAt: new Date().toISOString(), ...(enabled ? { engineAutoOff: '', alertHiddenByUser: false, alertHiddenKey: '' } : {}) })
}

export function setVariant(home, variant) {
  return writeState(home, { variant: String(variant || 'default') })
}

export function setModelVariant(home, modelKey, variant) {
  const state = readState(home)
  const byModel = { ...state.byModel }
  if (variant && variant !== 'default') byModel[modelKey] = variant
  else delete byModel[modelKey]
  return writeState(home, { byModel })
}

/** 记录一次真实注入（只留最后一次，够面板显示就行）。 */
export function noteInject(home, { bytes, source, model }) {
  return writeState(home, {
    lastBytes: Number.isFinite(bytes) ? bytes : 0,
    lastSource: String(source || ''),
    lastModel: String(model || ''),
    lastAt: new Date().toISOString(),
  })
}
