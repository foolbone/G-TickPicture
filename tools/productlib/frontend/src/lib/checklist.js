/* checklist.js —— ② 清单的取数与保存（Vue 版）
 *
 * 两个写落点必须分开（别混成一次调用）：
 *   品名 / 规格 → 产品库产品主记录（PATCH /api/products/{code}，唯一真源）
 *   Loading / 核对 → 本批次的**人工核对结论**（POST /api/checklist/rows/check，
 *                     端点一次写两个字段，所以要一起带）
 * 留空 = 未核对，报告沿用清单预填值，不会替你猜 PASS。
 */

/** 拉本柜清单行。默认必须挑**行数最多**的那批，不能挑「最后一个」——
 *  同柜重导会留下一个 0 行的空批次（replace 语义），挑它表格就是空的，
 *  看起来像「清单没导进来」（实测踩过：1003 行的柜默认显示 0 行）。 */
const requests = new WeakMap()
export function invalidateChecklistRows(st) {
  requests.set(st, (requests.get(st) || 0) + 1)
  st.clLoading = false
}

export async function loadChecklistRows(detail, cid, st, force = false) {
  // 拒绝旧柜的详情。每次有效请求（包括无批次/缓存命中）都使之前的请求失效。
  if (!detail || String(detail.id) !== String(cid)) return []
  invalidateChecklistRows(st)
  const request = requests.get(st)
  const bs = (detail.batches || []).filter((b) => b.kind === 'checklist')
  st.clError = ''
  if (!bs.length) {
    st.clRows = []
    st.clBatch = ''
    st.clFor = ''
    st.clPage = 0
    return []
  }
  if (!st.clBatch || !bs.some((b) => b.id === st.clBatch)) {
    const best = bs.reduce((a, b) => ((b.rows || 0) > (a.rows || 0) ? b : a), bs[0])
    st.clBatch = (best.rows || 0) > 0 ? best.id : bs[bs.length - 1].id
  }
  const batch = st.clBatch
  const key = cid + '|' + batch
  const current = () => requests.get(st) === request && st.clBatch === batch
  if (!force && st.clFor === key) return st.clRows
  if (st.clFor !== key) {
    st.clRows = []
    st.clPage = 0
  }
  st.clFor = ''
  st.clLoading = true
  try {
    const d = await fetch(
      '/api/containers/' + encodeURIComponent(cid) + '/checklist?batch=' + encodeURIComponent(batch))
    const j = await d.json()
    if (!current()) return []
    if (!d.ok) throw new Error(j.detail || ('HTTP ' + d.status))
    const items = j.items || []
    if (!Array.isArray(items) || items.some(r => r.batch_id !== batch)) {
      throw new Error('清单批次不匹配，请重试')
    }
    st.clRows = items
    st.clFor = key
    return items
  } catch (e) {
    if (!current()) return []
    st.clRows = []
    st.clError = e.message || String(e)
    if (force) throw e
    return []
  } finally {
    if (current()) st.clLoading = false
  }
}

/** 只发送实际编辑过的字段，拒绝跨批次行，保留未修改的核对值。 */
export function buildChecklistEdits(sourceRows, edits, batch) {
  if (sourceRows.some(r => r.batch_id !== batch)) throw new Error('清单批次不匹配')
  const orig = (r, f) => r[f] == null ? '' : String(r[f])
  const prods = Object.create(null)
  const rows = []
  Object.keys(edits).forEach((seq) => {
    const r = sourceRows.find((x) => String(x.seq) === seq)
    if (!r) return
    const e = edits[seq]
    /* 品名 / 规格 → 产品库 */
    ;['name', 'spec'].forEach((f) => {
      if (!(f in e) || e[f] === orig(r, f)) return
      const cn = r.code_norm || r.code
      if (!cn) return
      if (!prods[cn]) prods[cn] = {}
      prods[cn][f] = (e[f] || '').trim()
    })
    /* Loading / 核对 → 本批次（端点一次写两个，所以先建再补） */
    const lq = e.loading_qty !== undefined && e.loading_qty !== orig(r, 'loading_qty')
    const ck = e.check_result !== undefined && e.check_result !== orig(r, 'check_result')
    if (!lq && !ck) return
    let t = rows.find((x) => x.seq === r.seq)
    if (!t) {
      t = {
        batch_id: r.batch_id, seq: r.seq,
        check_result: r.check_result ?? '', loading_qty: r.loading_qty ?? '',
      }
      rows.push(t)
    }
    if (lq) t.loading_qty = (e.loading_qty || '').trim()
    if (ck) t.check_result = (e.check_result || '').trim()
  })
  return { prods, rows }
}

/** 把编辑缓冲区的改动落盘。edits: [{code_norm, name?, spec?}] + rows: [{...}] */
export async function saveChecklistEdits(productEdits, rowEdits) {
  const np = Object.keys(productEdits || {}).length
  if (!np && !(rowEdits || []).length) return { np: 0, nr: 0 }
  for (const cn in productEdits) {
    const r = await fetch('/api/products/' + encodeURIComponent(cn), {
      method: 'PATCH',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(productEdits[cn]),
    })
    if (!r.ok) {
      const j = await r.json().catch(() => ({}))
      throw new Error(j.detail || ('HTTP ' + r.status))
    }
  }
  for (const t of rowEdits || []) {
    const r = await fetch('/api/checklist/rows/check', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        batch_id: t.batch_id, seq: t.seq,
        check_result: t.check_result, loading_qty: t.loading_qty, by: 'web',
      }),
    })
    if (!r.ok) {
      const j = await r.json().catch(() => ({}))
      throw new Error(j.detail || ('HTTP ' + r.status))
    }
  }
  return { np, nr: (rowEdits || []).length }
}
