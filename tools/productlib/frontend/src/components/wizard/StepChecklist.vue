<template>
  <div>
    <div v-if="!batches.length" class="faint">
      这个柜还没有清单批次 —— 在上面点「选择 Excel 导入」。
    </div>
    <template v-else>
      <div class="cl-bar">
        <el-select :disabled="busy" :model-value="wiz.clBatch" size="small" style="width:240px" @change="onBatch">
          <el-option v-for="b in batches" :key="b.id" :value="b.id"
                     :label="(b.name || b.id) + '（' + (b.rows || 0) + ' 行）'" />
        </el-select>
        <span class="faint">全柜 {{ detail.row_total || 0 }} 行 · 未核对 {{ detail.row_unchecked || 0 }}</span>
        <span class="spacer"></span>
        <el-button size="small" type="primary" :disabled="!ready || !dirtyCount || busy" :loading="saving"
                   @click="save">保存修改</el-button>
        <el-button size="small" :disabled="!ready || !dirtyCount || busy" @click="reset">还原</el-button>
        <span class="faint">{{ dirtyCount ? ('有 ' + dirtyCount + ' 处未保存') : '' }}</span>
        <!-- 2026-10-24 需求 2：导错了要能删掉重来 -->
        <el-button size="small" type="danger" text :disabled="busy || !ready" :loading="deleting" @click="delBatch">
          删除这份清单
        </el-button>
      </div>

      <div v-if="wiz.clLoading" class="faint">正在读取清单…</div>
      <div v-else-if="wiz.clError" class="faint">读取清单失败：{{ wiz.clError }}
        <el-button size="small" :disabled="busy" @click="reload">重试</el-button>
      </div>
      <el-table v-else-if="total" :data="pageRows" size="small" border stripe class="cl-table">
        <el-table-column prop="seq" label="#" width="52" />
        <el-table-column label="编码" width="170">
          <template #default="{ row }"><span class="ro" :title="row.code">{{ row.code }}</span></template>
        </el-table-column>
        <el-table-column label="品名" min-width="150">
          <template #default="{ row }">
            <el-input :disabled="busy || !ready" :model-value="cell(row, 'name')" @update:model-value="setCell(row, 'name', $event)"
                      size="small" placeholder="未填写"
                      :class="{ dirty: isDirty(row, 'name') }" />
          </template>
        </el-table-column>
        <el-table-column label="规格" width="150">
          <template #default="{ row }">
            <el-input :disabled="busy || !ready" :model-value="cell(row, 'spec')" @update:model-value="setCell(row, 'spec', $event)"
                      size="small" placeholder="—"
                      :class="{ dirty: isDirty(row, 'spec') }" />
          </template>
        </el-table-column>
        <el-table-column label="箱号" width="110">
          <template #default="{ row }"><span class="faint">{{ row.package_no || '—' }}</span></template>
        </el-table-column>
        <el-table-column label="Order" width="80">
          <template #default="{ row }"><span class="faint">{{ row.order_qty || '' }}</span></template>
        </el-table-column>
        <el-table-column label="Loading" width="96">
          <template #default="{ row }">
            <el-input :disabled="busy || !ready" :model-value="cell(row, 'loading_qty')" @update:model-value="setCell(row, 'loading_qty', $event)"
                      size="small" placeholder="—"
                      :class="{ dirty: isDirty(row, 'loading_qty') }" />
          </template>
        </el-table-column>
        <el-table-column label="核对" width="140">
          <template #default="{ row }">
            <el-input :disabled="busy || !ready" :model-value="cell(row, 'check_result')" @update:model-value="setCell(row, 'check_result', $event)"
                      size="small" :placeholder="(row.check_import || '').trim() ? '清单：' + row.check_import.trim() : '未核对'"
                      :class="{ dirty: isDirty(row, 'check_result') }" />
          </template>
        </el-table-column>
      </el-table>
      <div v-else-if="ready" class="faint">这个批次没有行快照（旧清单导入，重导一次即可生成）。</div>

      <div v-if="total" class="cl-pager">
        <el-button size="small" :disabled="wiz.clPage <= 0" @click="wiz.clPage--">‹ 上一页</el-button>
        <span class="faint">第 {{ wiz.clPage + 1 }} / {{ pages }} 页 · 本批 {{ total }} 行</span>
        <el-button size="small" :disabled="wiz.clPage >= pages - 1" @click="wiz.clPage++">下一页 ›</el-button>
      </div>

      <div class="cl-note faint">
        品名 / 规格保存后写入<b>产品库</b>的产品主记录 —— 和「产品库」页改的是同一份；
        Loading / 核对保存后写入本批次的<b>人工核对结论</b>（留空 = 未核对，
        报告沿用清单预填值，不会替你猜 PASS）。
      </div>
    </template>
  </div>
</template>

<script setup>
/* StepChecklist.vue —— ② 导入清单 / 清单内容可查看可编辑
 *
 * 每页 50 行（1000+ 行的柜不能一次渲染）。编辑缓冲 edits[seq][field]，
 * 脏判断只比当前页可见的行 —— 翻页不会丢改动（缓冲是全局的）。
 *
 * 保存时按字段分流：name/spec → 产品库（唯一真源），loading_qty/check_result
 * → 本批次人工核对结论（端点一次写两个字段，要一起带）。 */
import { ref, reactive, computed, watch, onBeforeUnmount } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { wiz, CL_PAGE } from '../../lib/wizardStore.js'
import { anchor } from '../../lib/photosStore.js'
import { invalidateChecklistRows, loadChecklistRows, saveChecklistEdits, buildChecklistEdits } from '../../lib/checklist.js'

const props = defineProps({
  detail: { type: Object, required: true },
  cid: { type: String, required: true },
})
const emit = defineEmits(['dirty-change', 'saved'])

const batches = computed(() =>
  (props.detail.batches || []).filter((b) => b.kind === 'checklist'))
const ready = computed(() => !wiz.clLoading && !wiz.clError &&
  props.detail.id === props.cid && anchor.cid === props.cid &&
  wiz.clFor === props.cid + '|' + wiz.clBatch)
const total = computed(() => ready.value ? wiz.clRows.length : 0)
const pages = computed(() => Math.max(1, Math.ceil(total.value / CL_PAGE)))
const pageRows = computed(() => {
  if (wiz.clPage > pages.value - 1) wiz.clPage = pages.value - 1
  return wiz.clRows.slice(wiz.clPage * CL_PAGE, wiz.clPage * CL_PAGE + CL_PAGE)
})

/* edits[seq] = {name, spec, loading_qty, check_result}（只存改过的） */
const edits = reactive({})
const saving = ref(false)
const deleting = ref(false)
const busy = computed(() => saving.value || deleting.value)
let alive = true
const context = () => ({ cid: props.cid, batch: wiz.clBatch, detail: props.detail })
const sameContext = c => alive && anchor.cid === c.cid && props.cid === c.cid && wiz.clBatch === c.batch
onBeforeUnmount(() => {
  alive = false
  invalidateChecklistRows(wiz)
  emit('dirty-change', 0)
})

/** 删掉当前这份已导入的清单（2026-10-24 需求 2）。
 *  ⚠️ 只删清单本身；产品库里那些编码**不会被删**（可能已被照片关联、
 *     也可能被别的柜用过），文案里必须写清，免得用户以为连带清了产品。 */
async function delBatch() {
  if (!ready.value || busy.value) return
  const ctx = context()
  const b = batches.value.find((x) => x.id === wiz.clBatch)
  if (!b) return
  const rows = b.rows || 0
  try {
    await ElMessageBox.confirm(
      '删除这份清单（' + (b.name || b.id) + '，' + rows + ' 行）？\n\n'
      + '· 本柜的清单行与核对结论会一起删掉，报告里的 Packing list 会变空\n'
      + '· 产品库里同编码的产品**不会删**（它们可能已被照片关联）\n'
      + '· 删完可以重新导入',
      '删除清单', { type: 'warning', confirmButtonText: '删除', cancelButtonText: '取消' })
  } catch { return }
  if (!sameContext(ctx) || !ready.value || busy.value) return
  deleting.value = true
  try {
    const r = await fetch('/api/checklists/' + b.id, { method: 'DELETE' })
    const d = await r.json().catch(() => ({}))
    if (!r.ok) throw new Error(d.detail || ('HTTP ' + r.status))
    if (!sameContext(ctx)) return
    invalidateChecklistRows(wiz)
    ElMessage.success('已删除清单（' + (d.deleted_rows || rows) + ' 行）')
    wiz.clBatch = ''
    wiz.clFor = ''
    wiz.clRows = []
    wiz.clPage = 0
    Object.keys(edits).forEach((k) => delete edits[k])
    emit('saved')          // 让父级重拉 detail（批次列表/行数跟着变）
  } catch (e) {
    ElMessage.error('删除失败：' + e.message)
  } finally {
    deleting.value = false
  }
}

function orig(row, f) {
  const v = row[f]
  return v == null ? '' : String(v)
}
function cell(row, f) {
  const k = String(row.seq)
  return edits[k] && f in edits[k] ? edits[k][f] : orig(row, f)
}
function setCell(row, f, v) {
  if (!ready.value || busy.value || row.batch_id !== wiz.clBatch) return
  const key = String(row.seq)
  if (!edits[key]) edits[key] = {}
  edits[key][f] = v == null ? '' : String(v)
}
function isDirty(row, f) {
  const e = edits[String(row.seq)] || {}
  return f in e && e[f] !== orig(row, f)
}
const dirtyCount = computed(() => {
  let n = 0
  Object.keys(edits).forEach((seq) => {
    const row = wiz.clRows.find((r) => String(r.seq) === seq)
    if (!row) return
    Object.keys(edits[seq]).forEach((f) => {
      if (edits[seq][f] !== orig(row, f)) n++
    })
  })
  return n
})

watch(dirtyCount, (n) => emit('dirty-change', n), { immediate: true })

async function reload() {
  if (busy.value || !alive || props.cid !== anchor.cid) return
  const before = wiz.clBatch
  if (!batches.value.some(b => b.id === before)) Object.keys(edits).forEach(k => delete edits[k])
  await loadChecklistRows(props.detail, props.cid, wiz)
}
watch(() => [props.cid, props.detail], reload, { immediate: true })

async function onBatch(batch) {
  if (busy.value || batch === wiz.clBatch) return
  const ctx = context()
  if (dirtyCount.value) {
    try { await ElMessageBox.confirm('切换批次会丢弃未保存的清单修改，继续？', '未保存的修改', { type: 'warning' }) }
    catch { return }
  }
  if (!sameContext(ctx) || busy.value) return
  wiz.clBatch = batch
  Object.keys(edits).forEach((k) => delete edits[k])
  await loadChecklistRows(props.detail, props.cid, wiz)
}

function reset() {
  Object.keys(edits).forEach((k) => delete edits[k])
  /* edits 是 reactive，delete 后 cell() 会从 orig 重新播种；这里再复制一次
     数组是为了强制 table 重算（行是同一批引用，v-model 不会自己回填）。 */
  wiz.clRows = wiz.clRows.slice()
}

async function save() {
  if (busy.value || !ready.value || !dirtyCount.value) return
  const ctx = context()
  if (wiz.clRows.some(r => r.batch_id !== ctx.batch)) return
  const { prods, rows } = buildChecklistEdits(wiz.clRows, edits, ctx.batch)
  saving.value = true
  try {
    const r = await saveChecklistEdits(prods, rows)
    if (!sameContext(ctx)) return
    Object.keys(edits).forEach((k) => delete edits[k])
    try {
      await loadChecklistRows(ctx.detail, ctx.cid, wiz, true)
    } catch (e) {
      if (sameContext(ctx)) ElMessage.warning('已保存，但清单刷新失败：' + e.message)
      return
    }
    if (!sameContext(ctx)) return
    ElMessage.success('已保存：' + r.np + ' 个产品字段 / ' + r.nr + ' 行核对')
    emit('saved')
  } catch (e) {
    ElMessage.error('保存失败：' + e.message)
  } finally {
    saving.value = false
  }
}

defineExpose({ dirtyCount, busy })
</script>

<style scoped>
.cl-bar { display: flex; align-items: center; gap: 8px; margin-bottom: 8px; flex-wrap: wrap; }
.cl-bar .spacer { flex: 1; }
.cl-table :deep(.el-input__inner) { padding: 0 6px; }
.dirty :deep(.el-input__inner) { border-color: var(--el-color-warning); }
.ro { color: var(--el-text-color-regular); }
.cl-pager { display: flex; align-items: center; gap: 10px; justify-content: center; margin: 10px 0; }
.cl-note { margin-top: 10px; line-height: 1.7; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
</style>
