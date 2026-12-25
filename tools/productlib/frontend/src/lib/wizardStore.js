/* wizardStore.js —— 柜作业五步的跨组件共享状态（Vue 版）
 *
 * 对应旧版 wizard.js 的模块级单例。状态**派生自后端**
 * /api/containers/{cid}/progress（不落 localStorage 记账），关掉浏览器回来
 * 还是那一步。④选图是唯一的客户端步骤（后端无对应），可跳过。
 *
 * 换柜时必须整份重置 —— ④的编码池/检索结果、监装候选、清单批次都是**柜的**，
 * 混着上一个柜的数据比空着更危险。
 */
import { reactive } from 'vue'
import { api } from '../api.js'
import { anchor } from './photosStore.js'
import { invalidateChecklistRows } from './checklist.js'

export const STEPS = ['container', 'checklist', 'photos', 'picks', 'report']

export const META = {
  container: {
    n: '①', name: '建柜',
    desc: '柜号是全流程主线。下面的柜信息会进报告的 General Information —— 缺项标橙，改完点保存。',
  },
  checklist: {
    n: '②', name: '导入清单',
    desc: '把货品清单（Excel）导入到本柜，并在这里查看 / 修改清单内容（品名·规格·Loading·核对）。',
  },
  photos: {
    n: '③', name: '照片',
    desc: '',
  },
  picks: {
    n: '④', name: '选图',
    desc: '为报告挑用图：每件货的核对照（Quantity check），以及监装照片（柜况④每类一张、卡车⑦多选）。都不选也能出报告 —— 那时按编码/最新照片自动取。',
  },
  report: {
    n: '⑤', name: '生成报告',
    desc: '按柜出装柜报告（Packing list + Quantity check + 柜况 / 卡车照片）。',
  },
}

/* 全局状态（单例，跨组件共享） */
export const wiz = reactive({
  active: 'container',
  prog: null,
  detail: null,
  loadErr: '',
  anchorWarn: '',
  reports: null,
  /* ② 清单表格 */
  clBatch: '',
  clRows: [],
  clPage: 0,
  clFor: '',
  clLoading: false,
  clError: '',
  /* ④ 选图 */
  picks: {},           // code_norm -> [photo_id,...]（编码采用）
  trucks: [],          // ⑦ 卡车选中的 photo_id（按点选顺序）
  conds: {},           // ④ tag -> [photo_id,...]（每类可多张）
  supAuto: { trucks: [], conds: {} }, // ④⑦ 的「自动基线」快照（2026-10-25）
  codes: [],           // 本柜清单编码池
  lastRp: null,        // 最近一次检索结果
  strategy: 'balanced',
  strategies: [],
  lpFor: '',           // 已为哪个柜自动载过编码+检索过
  genResult: null,     // ⑤ 刚生成的结果卡
})

export const CL_PAGE = 50

/* ── ④ 采用标记按柜存（与报告中心同一口径，刷新 / 切步骤不丢）── */
const PICKS_KEY = (cid) => 'wizPicks:' + cid
const SUP_KEY = (cid) => 'wizPicksSup:' + cid
const PICK_TAB_KEY = (cid) => 'wizPickTab:' + cid

export const pickCount = () =>
  Object.values(wiz.picks).reduce((a, v) => a + (Array.isArray(v) ? v.length : 0), 0)
export const condCount = () =>
  Object.values(wiz.conds).reduce((a, v) => a + (Array.isArray(v) ? v.length : 0), 0)

export function savePicks() {
  try { localStorage.setItem(PICKS_KEY(anchor.cid), JSON.stringify(wiz.picks)) } catch { /* 隐私模式 */ }
}
export function loadPicks() {
  Object.keys(wiz.picks).forEach((k) => delete wiz.picks[k])
  let raw = null
  try { raw = localStorage.getItem(PICKS_KEY(anchor.cid)) } catch { /* 隐私模式 */ }
  if (raw) {
    try { Object.assign(wiz.picks, JSON.parse(raw) || {}) } catch { /* 坏 JSON 当空 */ }
  }
}

/* 监装照片的落盘必须能区分「没动过」（= 后端自动取，不传 trucks/conds 键）
   与「选了又全取消」（= ⑦ 明确留空）：key 存在 = 人工动过。
   2026-10-18 老板规则：柜况细类**不限一张**，conds[tag] = [photo_id,...]；
   旧数据（单 photo_id）load 时归一成 list。

   2026-10-25 老板规则（自动选的基础上手动改）：trucks/conds 现在会把
   **后端自动值**呈现成「已选」，用户在其上增删。supAuto 是那一刻的自动
   基线快照，UI 靠它区分「自动来的」/「手动加的」/「自动被取消」——
   落盘仍遵守「key 存在 = 真动过」，用户什么都不点则⑤不传键、走后端
   自动，与界面呈现天然一致。 */
export function supTouched() {
  try { return !!localStorage.getItem(SUP_KEY(anchor.cid)) } catch { return false }
}
export function saveSup() {
  try {
    localStorage.setItem(SUP_KEY(anchor.cid),
      JSON.stringify({ trucks: wiz.trucks, conds: wiz.conds,
                       auto: wiz.supAuto }))
  } catch { /* 隐私模式 */ }
}
export function loadSup() {
  wiz.trucks = []
  Object.keys(wiz.conds).forEach((k) => delete wiz.conds[k])
  wiz.supAuto = { trucks: [], conds: {} }
  let raw = null
  try { raw = localStorage.getItem(SUP_KEY(anchor.cid)) } catch { /* 隐私模式 */ }
  if (!raw) return
  try {
    const d = JSON.parse(raw) || {}
    if (Array.isArray(d.trucks)) wiz.trucks = d.trucks.map(String)
    if (d.conds && typeof d.conds === 'object') {
      Object.keys(d.conds).forEach((k) => {
        const v = d.conds[k]
        // 2026-10-27 老板改口径：④ 每槽只出一张。旧 localStorage 里可能
        // 存着多张（老规则允许），读的时候截到 1 张 —— 界面立刻与新规则一致，
        // 不至于「勾了 3 张却只印 1 张」让人以为丢图。
        wiz.conds[k] = (Array.isArray(v) ? v.map(String)
          : (v ? [String(v)] : [])).slice(0, 1)
      })
    }
    /* 老数据没有 auto 键：基线留空，UI 退化成「全部算手选的」——
       诚实的降级，不把用户手选的显示成自动。 */
    if (d.auto && typeof d.auto === 'object') {
      if (Array.isArray(d.auto.trucks)) wiz.supAuto.trucks = d.auto.trucks.map(String)
      if (d.auto.conds && typeof d.auto.conds === 'object') {
        Object.keys(d.auto.conds).forEach((k) => {
          const v = d.auto.conds[k]
          wiz.supAuto.conds[k] = Array.isArray(v) ? v.map(String) : (v ? [String(v)] : [])
        })
      }
    }
  } catch { /* 坏 JSON 当空 */ }
}
export function resetSup() {
  wiz.trucks = []
  Object.keys(wiz.conds).forEach((k) => delete wiz.conds[k])
  wiz.supAuto = { trucks: [], conds: {} }
  try { localStorage.removeItem(SUP_KEY(anchor.cid)) } catch { /* 隐私模式 */ }
}

/* ── 自动基线（2026-10-27 老板口径：④每槽一张 + ⑦固定叙事顺序）──
   从 supervision-photos 的**槽位**算「不动时报告会出的那一组」，与后端
   loading_report_data 的自动组装逐一致：
     ④ cond：每槽取后端下发的 auto_pick（= 池内**最新**一张；候选自
        2026-10-28 起按 taken_at **升序**，所以它在列表末尾，不是 items[0]）；
     ⑦ truck：每槽内按 taken_at **升序**取前 cap 张（cap=null 不限）。
   ⑦ 不再「全部候选都进」—— 车头只 1 张、空柜最多 3 张，这是老板定的。 */
export function initSupAuto(sup) {
  const auto = { trucks: [], conds: {} }
  const slots = (sup && sup.slots) || []
  for (const s of slots) {
    if (!s.items || !s.items.length) continue
    if (s.section === 'cond') {
      /* 🔴 2026-10-28 起候选**按拍摄时间升序**下发（与报告⑦同一把尺子），
         所以 ④ 的「最新那张」不再是 items[0]，而是后端下发的 auto_pick
         （= 列表最后一张）。别自己数下标，两处口径会漂。 */
      const pick = s.auto_pick
        || String((s.items[s.items.length - 1] || {}).photo_id || '')
      if (pick) auto.conds[s.key] = [String(pick)]
    } else {
      /* 🔴 items[].auto === false = 人工兜底候选（老照片只标了「未分侧」，
         系统不知道它拍的是不是带柜号那一面）。自动值**必须跳过**：猜错了
         报告图注就撒谎；要让老板自己点一下（点了会写细分）。 */
      const picked = s.items.filter((p) => p.auto !== false).sort((a, b) => {
        const ta = String(a.taken_at || '')
        const tb = String(b.taken_at || '')
        if (ta !== tb) return ta < tb ? -1 : 1
        return String(a.photo_id) < String(b.photo_id) ? -1 : 1
      })
      const cap = (s.cap == null) ? picked.length : s.cap
      picked.slice(0, cap).forEach((p) => auto.trucks.push(String(p.photo_id)))
    }
  }
  wiz.supAuto = auto
  return auto
}

/* ⑦ 的选中集合按**槽位**维护（UI 渲染与 cap 都靠它）：
   从落盘的 trucks 反推每个槽位里有哪些 id。
   🔴 2026-10-28：一张照片可能同时出现在两个档的候选里（没细分哪一侧的老照片：
   「带柜号」档是兜底候选、「其他侧面」档是原生候选）。已选中的那张只能算在
   **它的原生档**里，否则同一个勾会凭空出现在两档 —— 实测「已选 3/1」、
   带柜号档明明 cap 1 却顶着 2 个勾。 */
export function buildSupSel(slots, trucks) {
  const sel = {}
  const set = new Set((trucks || []).map(String))
  const owner = {}
  for (const s of slots || []) {
    if (s.section !== 'truck') continue
    sel[s.key] = []
    for (const p of (s.items || [])) {
      const id = String(p.photo_id)
      if (!set.has(id)) continue
      const cur = owner[id]
      /* 原生候选（auto !== false）优先；同为兜底时按槽位顺序先到先得 */
      if (!cur) owner[id] = { key: s.key, native: p.auto !== false }
      else if (!cur.native && p.auto !== false) owner[id] = { key: s.key, native: true }
    }
  }
  Object.keys(owner).forEach((id) => { sel[owner[id].key].push(id) })
  return sel
}

/* 按「槽位顺序 + 槽内拍摄时间升序」拍平 —— 报告里的 ⑦ 就是按这个顺序印的。
   人工点选的先后不影响顺序（老板：装柜过程按照片时间顺序）。 */
export function flattenSupSel(slots, sel) {
  const out = []
  for (const s of slots || []) {
    if (s.section !== 'truck') continue
    const at = {}
    ;(s.items || []).forEach((p) => { at[String(p.photo_id)] = String(p.taken_at || '') })
    const ids = (sel[s.key] || []).slice()
    ids.sort((a, b) => {
      if (at[a] !== at[b]) return at[a] < at[b] ? -1 : 1
      return a < b ? -1 : 1
    })
    ids.forEach((id) => out.push(id))
  }
  return out
}

/* 把自动基线写进 trucks/conds（只写内存，**不 saveSup** —— 用户没真动过，
   ⑤ 仍不传键走后端自动，界面呈现与报告结果天然一致）。 */
export function applySupAuto() {
  wiz.trucks = wiz.supAuto.trucks.slice()
  Object.keys(wiz.conds).forEach((k) => delete wiz.conds[k])
  Object.keys(wiz.supAuto.conds).forEach((k) => {
    wiz.conds[k] = wiz.supAuto.conds[k].slice()
  })
}
/* UI 三层态判定（StepPicks 用）：section = 'cond' | 'truck'，key = 槽位键
   'auto' 选中且来自自动基线（没被手动改过）
   'mine' 选中且是手动加的
   'off'  没选中，但自动基线里有它（= 用户取消了自动） */
export function supState(section, key, pid) {
  const k = String(pid)
  const inAuto = (section === 'cond'
    ? (wiz.supAuto.conds[key] || []).map(String).includes(k)
    : wiz.supAuto.trucks.map(String).includes(k))
  const picked = (section === 'cond'
    ? (wiz.conds[key] || []).map(String).includes(k)
    : wiz.trucks.map(String).includes(k))
  if (picked) return inAuto ? 'auto' : 'mine'
  return inAuto ? 'off' : 'none'
}
export function getPickTab() {
  try { return localStorage.getItem(PICK_TAB_KEY(anchor.cid)) || 'pre' } catch { return 'pre' }
}
export function setPickTab(t) {
  try { localStorage.setItem(PICK_TAB_KEY(anchor.cid), t === 'sup' ? 'sup' : 'pre') } catch { /* 隐私模式 */ }
}

/* ── 每步状态：把后端 5 个 steps 映射到 UI 的 5 步 ── */
export function stepState(key) {
  if (!wiz.prog) return { done: false, summary: '—' }
  const P = wiz.prog.steps
  const cid = anchor.cid
  if (!cid && key !== 'container') return { done: false, summary: '未选柜', blocked: true }
  if (key === 'container') return { done: P.container.done, summary: P.container.summary }
  if (key === 'checklist') return { done: P.checklist.done, summary: P.checklist.summary }
  if (key === 'photos') {
    const ph = P.photos, gv = P.govern
    return {
      done: ph.done && gv.done,
      summary: ph.total ? (ph.total + ' 张 · 治理 ' + gv.done_cnt + '/' + gv.total) : '未导入',
    }
  }
  if (key === 'picks') {
    if (P.checklist.row_total === 0) return { done: false, summary: '先完成②', blocked: true }
    /* 🔴 done 只看「真动过」（2026-10-25）：trucks/conds 现在会把后端
       自动值呈现成已选（老板要「自动选的基础上手动改」），那不是用户
       动作 —— 拿它当完成，defaultActive 会把老板从④直接跳去⑤，反而
       没机会手动改。summary 仍显示全量（含自动呈现），信息不失真。 */
    const touched = supTouched() || pickCount() > 0
    const n = pickCount() + wiz.trucks.length + condCount()
    return { done: touched, summary: n ? ('已选 ' + n + ' 张') : '未选（可跳过）' }
  }
  if (key === 'report') return { done: P.report.done, summary: P.report.summary }
  return { done: false, summary: '—' }
}

export function defaultActive() {
  if (!wiz.prog) return 'container'
  for (const k of STEPS) if (!stepState(k).done) return k
  return 'report'
}
export const nextStepKey = (k) => {
  const i = STEPS.indexOf(k)
  return STEPS[Math.min(i + 1, STEPS.length - 1)]
}

/** 拉进度 + 柜详情。advance=true 时「这一步真的完成才跳下一步」。
 *
 * ⚠️ 自动跳步不能「导完就跳」—— v6 把「导入照片」与「跑治理」并成一步后，
 * 治理还没跑呢，跳到④等于把老板从治理面板上带走（实测 Photos 已入库
 * 但界面停在④，看不到自己刚导的照片）。
 *
 * ⚠️ 400 +「柜不存在」= **锚点脏了**：localStorage['plCid'] 按 origin 存、
 * 跨库共用，换机器/换库后还指着旧库的柜（老板 10-07 用绿色包在全新环境撞到，
 * 整页 500）。这种就地把锚点清掉并落到第一个柜，不能只弹一句报错。 */
let progressRequest = 0
export async function loadProgress(advance) {
  const request = ++progressRequest
  const cid = anchor.cid
  const current = () => request === progressRequest && anchor.cid === cid
  if (!cid) {
    wiz.prog = null
    wiz.detail = null
    wiz.loadErr = ''
    return
  }
  wiz.loadErr = ''
  let prog
  try {
    prog = await api('/api/containers/' + cid + '/progress')
    if (!current()) return
  } catch (e) {
    if (!current()) return
    const raw = (e && e.message) ? e.message : String(e)
    wiz.prog = null
    wiz.detail = null
    if (/柜不存在/.test(raw)) {
      anchor.setCid('')
      let items = []
      try {
        const d = await api('/api/containers')
        items = (d.items || []).filter((c) => c.container_no !== '_UNCATEGORIZED')
      } catch { /* 拿不到就按空处理，不挡住自愈 */ }
      if (request !== progressRequest || anchor.cid) return
      wiz.anchorWarn = items.length
        ? '上次选的柜在这个库里没有（换机器或换库后，浏览器里还留着旧柜号「' + cid +
          '」），可重新选择「' + (items[0].container_no || '（未分柜）') +
          '」。若那柜的货确实要继续做，把老版本的 data\\ 整个拷到这个版本目录即可。'
        : '上次选的柜在这个库里没有（换机器或换库后，浏览器里还留着旧柜号「' + cid +
          '」），而当前这个柜库还没有柜 —— 先到「柜」页新建一个；' +
          '若那柜的货确实要继续做，把老版本的 data\\ 整个拷到这个版本目录即可。'
      return
    }
    wiz.loadErr = /not found|404/i.test(raw)
      ? ('后端没有这个接口（' + raw + '）。多半是服务进程还是旧的 —— ' +
         '路由在进程启动时加载、页面是每次现读的，所以会「界面是新的、接口 404」。重启产品库服务即可。')
      : ('读取向导进度失败：' + raw)
    return
  }
  /* 柜详情（①②③④ 的结果详情都从它出）—— 单独 try：详情挂了不连累进度 */
  let detail
  try { detail = await api('/api/containers/' + cid) } catch (e) {
    if (current()) {
      wiz.prog = null
      wiz.detail = null
      wiz.loadErr = '读取柜详情失败：' + e.message
    }
    return
  }
  if (!current()) return
  if (!detail || String(detail.id) !== String(cid)) {
    wiz.prog = null
    wiz.detail = null
    wiz.loadErr = '柜详情与当前柜不匹配，请重试'
    return
  }
  wiz.prog = prog
  wiz.detail = detail
  if (advance && wiz.prog && stepState(wiz.active).done) wiz.active = nextStepKey(wiz.active)
  else if (!wiz.active || !wiz.prog || !wiz.prog.steps[wiz.active]) wiz.active = defaultActive()
}

export async function loadReports() {
  try { wiz.reports = await api('/api/report/loading-list') } catch { wiz.reports = { items: [] } }
}

/** 换柜：把柜相关的状态整份清掉。混着上一个柜的数据比空着更危险。 */
export function resetForContainer() {
  ++progressRequest
  invalidateChecklistRows(wiz)
  wiz.prog = null
  wiz.detail = null
  wiz.loadErr = ''
  wiz.clError = ''
  wiz.genResult = null
  wiz.reports = null
  wiz.clBatch = ''
  wiz.clRows = []
  wiz.clFor = ''
  wiz.clPage = 0
  wiz.lpFor = ''
  wiz.lastRp = null
  wiz.codes = []
  loadPicks()
  loadSup()
}

export const CL_PAGE_SIZE = CL_PAGE
