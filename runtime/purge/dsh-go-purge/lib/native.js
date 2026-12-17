// dsh-go 原生界面：状态条 + 两个面板 + 输入区按钮。
// 没有 dsh-go 桥接的主机（纯终端、桌面）走不到这里，插件其余部分照常工作。
import fs from 'node:fs'
import path from 'node:path'
import { snapshot } from './view.js'
import { installDshGo, uninstallDshGo } from './dshgo.js'
import { appendDiag } from './home.js'

const T = (locale, zh, en) => (locale === 'en' ? en : zh)

/**
 * @param {any} ctx 已经 inject(['dshGo']) 的 ctx
 * @param {{ home: string, config: any, warn: (message: string) => void }} deps
 */
/** 把诊断写进文件——引擎的 stderr 指向 /dev/null，console 输出看不到。 */
/**
 * 把诊断追加进文件——引擎的 stderr 指向 /dev/null，console 输出看不到。
 * 用追加而不是覆盖：之前用 writeFileSync，后面的 stage:'done' 会把前面的
 * bridge-probe 记录整个冲掉，实验做了等于没做。
 */
// 统一走 home.js 的 appendDiag：它管大小上限、按行截断。
// 这里原来自己实现了一份（append + trimDiag 按字节砍半），
// 而另外四个地方（index/prompt/table-read/categories）各写各的、完全没上限——
// 同一个日志文件，五种写法，其中四种会把 JSON 行切成两半。
// trimDiag 那种切法还会把第一行切成半截 JSON（实测过），
// 现在按行砍，首尾都还是完整记录。
function diag(home, payload) {
  appendDiag(home, { stage: 'native', ...payload })
}

export function installNative(ctx, deps) {
  const { home, config, warn } = deps
  // 不能写 ctx.dshGo：cordis 会抛 cannot get property "dshGo" without inject。
  // ctx.get(name, false) 是唯一不声明 inject 也能拿服务的口子。
  let bridge = null
  try {
    bridge = typeof ctx?.get === 'function' ? ctx.get('dshGo', false) : null
  } catch {
    bridge = null
  }
  // 先把「拿到什么」记下来，再去判断——出问题时这行是唯一的线索
  diag(home, {
    stage: 'enter',
    hasCtx: Boolean(ctx),
    hasBridge: Boolean(bridge),
    bridgeType: typeof bridge,
    bridgeKeys: bridge && typeof bridge === 'object' ? Object.keys(bridge) : [],
    strip: bridge ? typeof bridge.strip : 'n/a',
    panel: bridge ? typeof bridge.panel : 'n/a',
    on: bridge ? typeof bridge.on : 'n/a',
    refresh: bridge ? typeof bridge.refresh : 'n/a',
  })
  if (!bridge || typeof bridge !== 'object') {
    diag(home, { stage: 'abort', reason: 'bridge 不存在或不是对象' })
    return false
  }


  const snap = () => snapshot(home, config)

  /**
   * 让 App 重新拉一次状态条。
   * 协议里的 bridge.refresh 只通知 strip（见引擎 dsh-client-bridge core.js），
   * 面板重绘走 action 返回值里的 { refresh: true }——两条通道各管一半，都要用。
   */
  const pushes = new Set()
  const bump = () => {
    try {
      bridge.refresh?.()
    } catch {
      /* 旧桥接没有 refresh，忽略 */
    }
    for (const push of [...pushes]) {
      try {
        push()
      } catch {
        /* 单个订阅坏了不影响其它 */
      }
    }
  }

  const guarded = (label, fn) => (...args) => {
    try {
      return fn(...args)
    } catch (error) {
      warn(`dsh-go ${label}: ${error?.message || error}`)
      return { toast: T(args?.[1]?.locale, '操作失败', 'Failed'), refresh: true }
    }
  }

  // 状态条还在（见 dshgo.js 里的 go.strip(ALERT_ID)：只在异常时出现，正常时发空串自己隐藏），
  // 这里只是不再额外注册它——胶囊和「正文」走 composer.actions / composer.tools。

  const on = (id, handler) => {
    try {
      if (typeof bridge.on === 'function') bridge.on(id, guarded(id, handler))
    } catch (error) {
      warn(`按钮 ${id} 注册失败：${error?.message || error}`)
    }
  }

  // 状态条 + 面板：view 只给静态骨架，数据由 data() 推（30 秒一次）。
  // 旧实现把扫盘塞进 view，App 每次重绘都会跑一遍，把手机拖死过。
  //
  // 这里不用 ctx.inject(['dshGo'], cb) 拿 scoped：那个子 fiber 会在桥接服务换代时
  // 被销毁，连带清掉我们的注册，而它未必会再跑一次回调（手机上实测过：引擎启动后
  // 注册 339 毫秒就被清空，之后再没人补，App 一直报「插件还没处理这一项」）。
  // 改成用插件自己的 ctx 注册，并每秒看一眼 dshGo 换没换实例，换了就重新注册。
  let registered = []

  let lastLive = false

  // 上一次真正注册完成的时间。
  //
  // 原来这里是 `typeof registered?.isLive === 'function' ? registered.isLive() : false`，
  // 但 registered 是 installDshGo 返回的**注册项名数组**（形如
  // ['strip:purge-alert', 'panel:status']），数组上从来没有 isLive 方法
  // ——那行恒为 false，「还活着就别动它」这条分支一次都没走过。
  //
  // 结果是启动后 1s/3s/8s/20s 那四次补注册全都变成了「拆掉重装」。
  // 拆和装之间有个空档，App 正好在那时调 /runtime/purge-alert 就报
  // 「插件已停用或找不到」（实测 native-diag.log 里 56 秒内 rearm 了 7 次，
  // wasLive 全是 false）。
  //
  // 改成按时间窗判：刚装完就别再拆。窗口 25 秒盖住那四个补注册点，
  // 真正的桥接换实例由下一轮 rearm 处理，不靠这里反复拆。
  let armedAt = 0

  // 只按时间窗判：刚装完就别再拆。窗口盖住四个补注册点，避免「拆→装」空档
  // 让 App 报「插件已停用」。isLive 在这个桥接上实测恒为 false（日志 wasLive 从来没真过），
  // 不能拿它当「还活着」的依据，否则补注册点会每次都拆装。
  const rearm = (quiet = false) => {
    const live = registered.length > 0 && Date.now() - armedAt < 25_000
    // 还活着就别动它——重注册会让 App 取消订阅再重订，状态条会闪一下
    if (live) {
      lastLive = true
      return
    }
    try {
      registered = uninstallDshGo(registered)
    } catch {
      /* 旧注册已经没了 */
    }
    try {
      registered = installDshGo(ctx, { ...deps, diag })
      armedAt = Date.now()
      // 周期补注册是常规动作，不写 diag——每 2 分钟一条会把日志刷满，
      // 真出问题时反而找不到重点。启动那次仍然记。
      if (!quiet) diag(home, { stage: 'rearm', registered, wasLive: lastLive })
    } catch (error) {
      warn(`dsh-go 原生界面注册失败：${error?.message || error}`)
    }
  }

  rearm()

  // 引擎启动那一小段时间里，桥接服务会被换掉一次，把我们先前的注册一起带走
  // （实测：注册 339 毫秒后被清空，之后再没人补，App 一直报「插件还没处理这一项」）。
  // 没法便宜地判断服务有没有换实例——ctx.dshGo 每次访问都返回新代理——所以启动后
  // 在几个时间点各补一次注册，覆盖那段窗口。之后不再重复，免得反复触发 App 重拉清单。
  //
  // 句柄要留着：插件热重载/卸载后这些定时器还会到点触发，把注册重新装回已经作废的 ctx。
  let disposed = false
  const later = []
  for (const delay of [1_000, 3_000, 8_000, 20_000]) {
    // 补注册点只让 App 重拉清单，不重新注册：25 秒窗内 rearm 会直接返回（空转），
    // 拆开重装又会让状态条闪、App 报「插件已停用」。refresh 是这两者之间最安全的动作。
    const t = setTimeout(() => {
      if (disposed) return
      try {
        const live = typeof ctx?.get === 'function' ? ctx.get('dshGo', false) : null
        if (live && typeof live.refresh === 'function') live.refresh()
      } catch { /* 没有 refresh 就跳过 */ }
    }, delay)
    if (typeof t.unref === 'function') t.unref()
    later.push(t)
  }
  // 周期补注册的句柄。声明在 effect 之前——dispose 里要清它，而 effect 先于
  // 下面那个 setInterval 执行，晚声明会撞暂时性死区。
  let rearmer = null

  // 清理回调优先挂 ctx.effect：dshGo 桥实测没有 effect（bridgeKeys 里没有它），
  // 原来挂在 bridge 上等于没挂，disposed 永远是 false——热重载后旧定时器会在已作废的
  // ctx 上重新注册，日志里就是「cannot create effect on inactive context」。
  try {
    const effectHost = typeof ctx?.effect === 'function' ? ctx : bridge
    if (typeof effectHost.effect === 'function') {
      effectHost.effect(() => () => {
        disposed = true
        for (const t of later) clearTimeout(t)
        if (rearmer) clearInterval(rearmer)
        try {
          uninstallDshGo(registered)
        } catch {
          /* 已经没了 */
        }
      }, 'dsh-go-purge: native timers')
    }
  } catch {
    /* 没有 effect 就退化成「只靠 disposed 标志」 */
  }

  // 运行中桥接换代（App 切后台再回来、引擎重连）会把我们的注册一起丢掉——
  // 原先只有启动那一次 rearm，丢了就再也没人补，表现就是胶囊和面板突然消失，
  // 只能杀进程重启才回来。
  //
  // 这里每 2 分钟补一次。注意它**不是空转**：`live` 用的是「距上次重装不到 25 秒」
  // 这个时间窗，2 分钟的周期每次都超出窗口，所以每轮都会真的拆掉重装一次。
  // 这是有意的——桥接没有「你还认不认我的注册」这种查询（isLive 实测恒 false），
  // 只能靠定期重建兜底。代价是每 2 分钟有一次很短的拆装，状态条正常时是空串、
  // 看不到闪；真丢了也能在 2 分钟内自己回来。
  rearmer = setInterval(() => {
    if (disposed) return
    try {
      rearm(true)
    } catch {
      /* 下一轮再试 */
    }
  }, 120_000)
  if (typeof rearmer.unref === 'function') rearmer.unref()

  diag(home, { stage: 'done', registered })

  return true
}
