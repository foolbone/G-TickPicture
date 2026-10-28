/* core.js —— 旧版 web/static/js/core.js 中与页面无关的纯函数部分（Vue 版）
 *
 * 只搬「纯逻辑」：分类文案/格式化/ID 构造。
 * DOM 相关（$ / $$ / toast / busy / tab 调度）在 Vue 版由组件与 router 承担。
 * ⚠️ 文案与旧版保持逐字一致 —— 报告、CDP 断言、老板的习惯都按这套字面跑。
 */

/* 分类文案（老板分类表 2026-10-17）：键序 = 编号序（预检 0201→0205）。
 * 编号只定顺序/枚举，UI 文案不带编号。
 *
 * ⚠️ 2026-10-24 老板先要求「产品·有编码/产品·无编码」展示层合并成「产品」，
 * 当天改口「还是分开吧」—— 两键**展示也分开**：各自徽标、各自配色、
 * 树上各自一项。存储侧本来也合不了：label/product 在 4 处有实质分流
 *（OCR_WORTHY_KINDS、pipeline expect_codes、缺全景判定、候选池白名单），
 * 两个分支都在生产使用。
 * 展示组机制保留但退成 1:1（见下）—— 它的价值是**单一出口**：所有显示
 * 分类徽标的地方（柜作业照片、照片库、产品抽屉、报告取材）统一走
 * kindName / kindShort / kindCls；树与计数统一走 treeGroupOf 一族。 */
export const KIND_LABELS = {
  label: '产品·有编码',
  product: '产品·无编码',
  packaging: '包装',
  packing_list: '清单',
  unknown: '其他预检',
  scene: '场景（监装照）',
}
export const KIND_KEYS = Object.keys(KIND_LABELS)

/** 紧凑网格用的**单字**分类标（2026-10-23 设计审查 2.3）：
 *  紧凑卡片只有 96px 高、角标宽度有限，原来靠把字号压到 9px 塞下
 *  「产品·有编码」，Windows 屏上笔画直接粘连。改成一个字 + 11px 字号，
 *  hover 的 title 里仍给全称。
 *
 *  🔴 2026-10-23 老板：「标」容易被读成「标准图」，换字。
 *     label（产品·有编码）→ 「码」：这一档的定义就是**读出了编码**。
 *     另一档 product（产品·无编码）保持「产」不动 —— 老板只点了「标」，
 *     一次只改一个字，别顺手把别人的肌肉记忆全打乱。 */
export const KIND_SHORT = {
  label: '码',
  product: '产',
  packaging: '包',
  packing_list: '单',
  unknown: '其',
  scene: '景',
}

/* ── 展示层分组口径（2026-10-24，老板改口后 1:1）──────────────────
 * 「产品·有编码 / 产品·无编码」**展示也分开**（老板原话：「还是分开吧」）
 * —— 各自徽标、各自配色（松石青 / 深靛蓝）、树上各自一项。
 * 分组机制保留但每个存储键自成一组，价值在**单一出口**：
 *   · 所有徽标位置统一走 kindName / kindShort / kindCls
 *   · 树、计数、筛选用同一套分组键（treeGroupOf 一族），字典外脏键
 *     单独成项不并进 unknown，保证「树上显示几个 = 点进去几个」（铁律 23）
 * 文案 / 单字标 / 配色 class 全部从 KIND_LABELS / KIND_SHORT 派生，
 * 不维护第二套字典。以后若要再合并，只改 KIND_GROUPS 一处。 */
export const KIND_GROUPS = {
  /* 展示组 → 该组包含的存储键（1:1，顺序即展示优先级） */
  label: ['label'],
  product: ['product'],
  packaging: ['packaging'],
  packing_list: ['packing_list'],
  unknown: ['unknown'],
  scene: ['scene'],
}
/** 展示组 → 文案（UI 上唯一露出的分类名；1:1 下与 KIND_LABELS 同值） */
export const GROUP_LABELS = Object.fromEntries(
  Object.keys(KIND_GROUPS).map((g) => [g, KIND_LABELS[g] || g]))
/** 展示组 → 紧凑网格单字标（派生自 KIND_SHORT，防两套字典漂移） */
export const GROUP_SHORT = Object.fromEntries(
  Object.keys(KIND_GROUPS).map((g) => [g, KIND_SHORT[g] || '?']))
/** 展示组 → 徽标配色 class（label 松石青 / product 深靛蓝，两键各一色） */
export const GROUP_CLS = Object.fromEntries(
  Object.keys(KIND_GROUPS).map((g) => [g, 'k-' + g]))
/** 展示组顺序（= 编号序：0201有编码 → 0202无编码 → 0203包装 → 0204清单 → 0205其他） */
export const GROUP_KEYS = Object.keys(KIND_GROUPS)

/* ── 人工改判下拉 ─────────────────────────────────────────────────
 * 2026-10-24 老板改口「还是分开吧」：下拉恢复 6 项逐键改判，各组件直接
 * 用 KIND_KEYS + KIND_LABELS 渲染（与合并前一致）。合并期短暂存在过的
 * 聚合写入标记 '__product__'（PRODUCT_WRITE）已删除，后端
 * schema.PRODUCT_WRITE / store.set_photo_kinds 的特殊分支同步移除。 */

/** 存储键 → 展示组。字典外脏键兜底归 'unknown'（徽标场景要给个说法）；
 *  树/计数场景用 treeGroupOf（脏键保留原键名，不兜底）。 */
export const kindGroup = (k) => {
  for (const g of GROUP_KEYS) {
    if (KIND_GROUPS[g].includes(k)) return g
  }
  return 'unknown'
}

/** 树/筛选里的**分组键**（用于计数、高亮、清空）——
 *  · '_unset'（NULL 分类）单独一档
 *  · 已知存储键 → 它所属的展示组
 *  · 字典外的脏数据键 → **保留原键名**，不并进 unknown
 *
 * ⚠️ 为什么脏键不兜底进 unknown（2026-10-24）：树上的计数和点进去的
 * 条数必须同源同集合（铁律 23）。脏键若并进 unknown，树上看「其他预检 4」，
 * 点进去按 kind=unknown 查却是 0 行 —— 数字直接漂了。单独成项（显示原键名）
 * 才能保证「显示几个 = 点进去几个」。 */
export const treeGroupOf = (k) => {
  if (k === '_unset') return '_unset'
  for (const g of GROUP_KEYS) {
    if (KIND_GROUPS[g].includes(k)) return g
  }
  return k
}

/** 一组存储键 → 去重后的分组键列表（保持首次出现顺序） */
export const treeGroups = (keys) => {
  const out = []
  for (const k of keys || []) {
    const g = treeGroupOf(k)
    if (!out.includes(g)) out.push(g)
  }
  return out
}

/** 分组键 → 展示文案（树与筛选 chip 共用）：
 *  '_unset' → 未分类；已知组 → 组名（1:1 即「产品·有编码」等）；
 *  字典外脏键 → 原键名（GROUP_LABELS 里没有它）。 */
export const treeLabel = (g) => {
  if (g === '_unset') return '未分类'
  return GROUP_LABELS[g] || g
}

/** 把后端返回的 {label:n, product:m, ...} 计数合并成展示组计数。
 *  1:1 分组下是恒等映射，但仍走这个漏斗 —— 树上看到的数字与点进去的
 *  列表必须同源同集合（铁律 23）。
 *  ⚠️ '_unset'（NULL 分类，后端 IFNULL 出来的）**不并入任何组** ——
 *  它是「还没分类」，和 'unknown'（识别了但认不出）是两回事，必须分开，
 *  合并了老板就看不到「未分类」这一档了。
 *  ⚠️ 字典外的脏键也不并入 —— 并进去树上的数字会与点进去的条数对不上
 *  （铁律 23：数字与列表同源）。脏键单独成项。 */
export function mergeKindCounts(counts) {
  const out = {}
  for (const [k, n] of Object.entries(counts || {})) {
    const g = treeGroupOf(k)
    out[g] = (out[g] || 0) + (n || 0)
  }
  return out
}

/** 展示组 → 逗号分隔的筛选值（后端 photo_where_sql 支持逗号→IN）。
 *  1:1 下就是组名本身；'_unset' → '_unset'（NULL 档）；
 *  字典外的脏键 → 原样（点进去能查到它自己那几张）。 */
export const groupFilterValue = (g) => {
  if (g === '_unset') return '_unset'
  const ks = KIND_GROUPS[g] || []
  return ks.length ? ks.join(',') : g
}

/** 监装细分（键序 = 编号序 0101→0107），文案不带编号。
 *  ⚠️ 键必须与 schema.SUPERVISION_TAGS 完全一致：这里少一个键，图片详情的
 *  「监装细分」下拉就选不到它（2026-10-28 老板：container_side_no 显示成
 *  原文、下拉里没有 —— 就是这份字典漏了新加的两档柜侧细分）。
 *  柜侧三档同属 0102，顺序固定「带柜号 → 其他侧面 → 未分侧」。 */
export const SUPTAGS = {
  empty_container: '空柜',
  container_side_no: '柜侧·带柜号',
  container_side_other: '柜侧·其他侧面',
  container_side: '柜侧（未分哪一侧）',
  container_seal: '封条',
  container_lock: '锁门',
  truck_head: '卡车头/车牌号',
  loading_process: '装柜过程',
  other: '其他监装照片',
}
export const SUPTAG_KEYS = Object.keys(SUPTAGS)

/** 用途三档（01 监装 / 02 预检 / 03 其他），顺序即编号序。 */
export const USAGES = ['监装', '预检', '其他']

/* ── 统一出口：所有 UI 展示分类的地方都走这三个函数 ──────────────
 * 2026-10-24：kindName/kindShort/kindCls 是**单一真源** —— 柜作业照片、
 * 照片库、产品抽屉、分组汇总等所有显示分类徽标的位置都用它们，措辞与
 * 配色不会这里一个说法那里一个说法。当前是 1:1 分组（老板改口「还是
 * 分开吧」），label/product 各自显示「产品·有编码」「产品·无编码」、
 * 各自配色（松石青 / 深靛蓝）。
 * 存储键判定（isProductKind / LINKABLE_KINDS）不受展示影响。 */

/** 已知存储键 → 所属展示组；字典外脏键 → null（不兜底进 unknown，
 *  免得徽标上冒出「其他预检」冒充 —— 与树上的口径一致）。 */
const groupOf = (k) => {
  for (const g of GROUP_KEYS) {
    if (KIND_GROUPS[g].includes(k)) return g
  }
  return null
}

/** 分类展示文案。label → 「产品·有编码」，product → 「产品·无编码」；
 *  脏键 → 原键名（与合并前 kindName 的行为一致）。 */
export const kindName = (k) => {
  const g = groupOf(k)
  return g ? GROUP_LABELS[g] : (KIND_LABELS[k] || k || '未分类')
}

/** 分类展示单字标（紧凑网格角标）。label → 「标」，product → 「产」。 */
export const kindShort = (k) => {
  const g = groupOf(k)
  return g ? GROUP_SHORT[g] : (KIND_SHORT[k] || '?')
}

/** 分类展示配色 class。label → 'k-label'（松石青），
 *  product → 'k-product'（深靛蓝）。 */
export const kindCls = (k) => {
  const g = groupOf(k)
  return g ? GROUP_CLS[g] : ('k-' + (KIND_LABELS[k] ? k : 'unknown'))
}

/** 徽标悬停 title：分类全称。 */
export const kindTip = (k) => '分类：' + kindName(k)

/** 只有这些分类需要关联产品（后端 schema.LINKABLE_KINDS 白名单同源）。
 *  包装 / 清单 / 其他预检 / 场景 / 未识别 一律不进待关联。 */
export const LINKABLE_KINDS = ['label', 'product']

export const isProductKind = (k) => LINKABLE_KINDS.includes(k)

/** 拍照时间：必须到秒（现场连拍 0~2 秒一张，只到分钟等于没显示）；
 *  缺时间显示「时间未知」而不是留空（留空会被读成"没这信息"）。 */
export function fmtTaken(taken, opt) {
  const o = opt || {}
  const s = String(taken == null ? '' : taken).trim()
  if (!s) return o.blank || '时间未知'
  const m = s.match(/(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2}))?/)
  if (!m) return s.replace('T', ' ')
  const d = m[1] + '-' + m[2] + '-' + m[3]
  const t = m[4] + ':' + m[5] + ':' + (m[6] || '00')
  if (o.date) return d
  if (o.full) return d + ' ' + t
  if (o.clock) return t
  /* hm（2026-10-23）：作业时间这类**区间展示**到秒没必要 —— 柜列表一格里
     两行时间挤到换行，秒位纯属噪音（作业段粒度本来就是分钟）。 */
  if (o.hm) return m[2] + '-' + m[3] + ' ' + m[4] + ':' + m[5]
  return m[2] + '-' + m[3] + ' ' + t
}

/** 相邻两张的间隔（秒）：3s = 真的连拍，2min = 其实停过。 */
export function fmtGap(sec) {
  if (sec == null || !isFinite(sec)) return ''
  const s = Math.max(0, Math.round(sec))
  if (s < 60) return '+' + s + 's'
  const m = Math.floor(s / 60)
  if (m < 60) return '+' + m + 'm' + (s % 60 ? s % 60 + 's' : '')
  const h = Math.floor(m / 60)
  return '+' + h + 'h' + (m % 60 ? m % 60 + 'm' : '')
}

/** 时长（秒）→ 人话。作业耗时用：跨天出「2天3小时」，不到 1 分钟出秒。
 *  与 fmtGap 的分工：fmtGap 是「相邻两张的间隔」带 + 号，fmtDur 是
 *  「一整段作业的时长」不带号。 */
export function fmtDur(sec) {
  if (sec == null || !isFinite(sec)) return ''
  const s = Math.max(0, Math.round(sec))
  if (s < 60) return s + '秒'
  const m = Math.floor(s / 60)
  if (m < 60) return m + '分' + (s % 60 ? s % 60 + '秒' : '')
  const h = Math.floor(m / 60)
  if (h < 24) return h + '小时' + (m % 60 ? m % 60 + '分' : '')
  const d = Math.floor(h / 24)
  return d + '天' + (h % 24 ? h % 24 + '小时' : '')
}

/** 柜作业时长（后端 work 汇总）→ 起止区间，如「09-15 20:40 ~ 09-29 19:24」。
 *  两端共用一份，别在各组件里各写一遍。 */
export function workRange(w) {
  if (!w || !w.from || !w.to) return ''
  // 🔴 跨年必须带年份：只显示 MM-DD 会把「2021-08-31 → 2026-10-13」读成
  //    同一年的 8 月到 10 月（真实库那柜跨 5 年，验收时才发现）。
  const y1 = String(w.from).slice(0, 4), y2 = String(w.to).slice(0, 4)
  const o = y1 !== y2 ? { date: true } : { hm: true }
  return fmtTaken(w.from, o) + ' ~ ' + fmtTaken(w.to, o)
}

/** 柜作业时长（后端 work 汇总）→ 时长文案。
 *  🔴 零散数据（后端 scattered：含跨度异常的段）只给段数不给时长 ——
 *     「历史图片」那种兜底柜能算出 44855 小时，宁可少说也不能把数据
 *     问题说成作业强度。 */
export function workDur(w) {
  if (!w) return ''
  if (w.scattered) return w.segments + ' 段（数据零散，不计时长）'
  const d = fmtDur(w.active_sec)
  return d ? '净作业 ' + d : '时长未知'
}

export function diffSec(a, b) {
  const ta = Date.parse(String(a || '').replace(' ', 'T'))
  const tb = Date.parse(String(b || '').replace(' ', 'T'))
  return isFinite(ta) && isFinite(tb) ? (tb - ta) / 1000 : NaN
}

/** 把可能是 JSON 串的字段解成数组（后端部分字段存文本）。 */
export function jparse(v, dflt) {
  if (v == null || v === '') return dflt
  if (Array.isArray(v)) return v
  if (typeof v === 'object') return v
  try {
    const j = JSON.parse(v)
    return j == null ? dflt : j
  } catch {
    return dflt
  }
}

/** URLSearchParams → 纯对象（fetch 的 query 用；空串键保留，方便后端收 ''）。 */
export function qs(obj) {
  const p = new URLSearchParams()
  Object.keys(obj || {}).forEach((k) => {
    const v = obj[k]
    p.set(k, v == null ? '' : String(v))
  })
  return p.toString()
}
