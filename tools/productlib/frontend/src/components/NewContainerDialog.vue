<template>
  <!-- 新建柜弹窗 —— **全局唯一实现**。
       原来「柜列表」与「柜作业」各写了一套（Containers.vue / Wizard.vue），行为劈叉：
       柜列表那套把封条号、到柜时间、离柜时间也预填了上次的值（替用户猜，最危险）；
       柜作业那套预填是对的，但客户/Inspector/Location 没有历史联想，纯手打。
       现在两处入口共用这一个组件：4 项不常变字段带历史联想 + 严格预填，
       柜号/封条号/到离柜时间**永远空白**。

       用法：
         <NewContainerDialog v-model="newVisible" @created="onCreated" />
       created 只回传建好的柜对象，后续动作（进作业 / 切当前柜）由父页面决定 ——
       两个入口要的后续不一样，别塞进组件里分叉。 -->
  <el-dialog :model-value="modelValue" title="新建柜" width="460px"
             :close-on-click-modal="false"
             @update:model-value="(v) => emit('update:modelValue', v)"
             @open="loadDefaults" @opened="focusNo">
    <div v-if="prefillHint" class="prefill-hint">{{ prefillHint }}</div>
    <el-form label-width="84px" @submit.prevent>
      <el-form-item label="柜号" required>
        <el-input ref="noRef" v-model="nc.container_no" placeholder="集装箱号，如 EMCU9914616"
                  maxlength="40" @keyup.enter="create" />
      </el-form-item>
      <el-form-item label="封条号">
        <el-input v-model="nc.seal_no" placeholder="可后补，会进报告的柜况信息"
                  @keyup.enter="create" />
      </el-form-item>
      <!-- 供应商（2026-10-24 需求1）：报告封面供货方信息按它印 -->
      <el-form-item label="供应商">
        <el-select v-model="nc.supplier_id" clearable filterable
                   placeholder="可后补（不选则报告用默认抬头）" style="width:100%">
          <el-option v-for="sp in suppliers" :key="sp.id" :label="sp.name" :value="sp.id" />
        </el-select>
      </el-form-item>
      <!-- 4 项不常变字段：带历史联想（form-defaults.recent）+ 上次取值预填 -->
      <el-form-item v-for="f in PREFILL" :key="f.key" :label="f.label">
        <el-autocomplete v-model="nc[f.key]" :fetch-suggestions="(q, cb) => cb(sugg(f.key, q))"
                         clearable style="width:100%"
                         :placeholder="'可后补' + (recent[f.key] && recent[f.key].length ? '，可选历史' + f.label : '')" />
      </el-form-item>
      <!-- ⚠️ 这两个每次必变：只做控件不预填（预填 = 替用户猜）。
           2026-10-24 老板需求 1：改用标准日期时间选择控件，杜绝非法输入 ——
           value-format 与库里的文本格式一致（YYYY-MM-DD HH:mm）。 -->
      <el-form-item label="到柜时间">
        <el-date-picker v-model="nc.arrival_at" type="datetime" clearable
                        placeholder="选择到柜时间" style="width:100%"
                        value-format="YYYY-MM-DD HH:mm" format="YYYY-MM-DD HH:mm" />
      </el-form-item>
      <el-form-item label="离柜时间">
        <el-date-picker v-model="nc.departure_at" type="datetime" clearable
                        placeholder="选择离柜时间" style="width:100%"
                        value-format="YYYY-MM-DD HH:mm" format="YYYY-MM-DD HH:mm" />
      </el-form-item>
    </el-form>
    <template #footer>
      <el-button @click="emit('update:modelValue', false)">取消</el-button>
      <el-button type="primary" :loading="creating" @click="create">创建</el-button>
    </template>
  </el-dialog>
</template>

<script setup>
/* NewContainerDialog.vue —— 建柜的唯一入口
 *
 * 🔴 预填口径（2026-10-09 定，2026-10-23 收回到一处）：
 *   只带 **跨柜常复用的 4 项**：客户 / Inspector / Location / Product。
 *   柜号 / 封条号 / 到柜时间 / 离柜时间**绝不在内** —— 每次必变，
 *   自动带入就是替用户猜（曾经把上一个柜的封条号带进来，用户直接点创建就错了）。
 *   数据源固定是后端 /api/containers/form-defaults（containers 表最近一条 + 去重历史），
 *   前端不自己记 localStorage：两套真源必然漂。
 *   带入必须**明示来源柜号**，让人知道这是哪来的、随时能改。
 */
import { ref, reactive, nextTick } from 'vue'
import { ElMessage } from 'element-plus'
import { api, post } from '../api.js'

const props = defineProps({
  modelValue: { type: Boolean, default: false },
})
const emit = defineEmits(['update:modelValue', 'created'])

/* 可预填的字段（顺序即表单顺序）。key 与后端 containers 列名一致。
 * 🔴 2026-10-23 老板：「建柜相关字段存在英文，改成中文」——
 *    标签全中文；key/json 字段名仍是英文（那是库列名，不能动）。 */
const PREFILL = [
  { key: 'client_name', label: '客户' },
  { key: 'inspector', label: '检查员' },
  { key: 'location', label: '地点' },
  { key: 'product_name', label: '货物名称' },
]
/* 全部可提交字段（PREFILL + 每次必变的那几个 + 柜号）。 */
const ALL_FIELDS = ['seal_no', 'arrival_at', 'departure_at', ...PREFILL.map((f) => f.key)]

const nc = reactive({
  container_no: '', seal_no: '', client_name: '', inspector: '',
  location: '', product_name: '', arrival_at: '', departure_at: '',
  supplier_id: '',
})
const suppliers = ref([])
const recent = reactive({ client_name: [], inspector: [], location: [], product_name: [] })
const prefillHint = ref('')
const creating = ref(false)
const noRef = ref(null)

function reset() {
  Object.keys(nc).forEach((k) => { nc[k] = '' })
  prefillHint.value = ''
}

/** 历史联想：空查询给全量（最多 8 条），有输入按包含匹配（不分大小写）。 */
function sugg(field, q) {
  const list = recent[field] || []
  const w = (q || '').trim().toLowerCase()
  const hit = w ? list.filter((v) => v.toLowerCase().includes(w)) : list
  return hit.map((v) => ({ value: v }))
}

/** 打开时预填：只动 4 项，其余清空。取不到就按空处理，**不许挡住建柜**。 */
async function loadDefaults() {
  reset()
  try {
    const sp = await api('/api/suppliers')
    suppliers.value = (sp && sp.items) || []
  } catch { suppliers.value = [] }
  try {
    const d = await api('/api/containers/form-defaults')
    const last = d.last || {}, rec = d.recent || {}
    Object.keys(recent).forEach((k) => { recent[k] = rec[k] || [] })
    PREFILL.forEach((f) => { nc[f.key] = last[f.key] || '' })
    /* 提示只列**真正填上**的字段：说「已带入客户」而实际没带，是句假话。 */
    const filled = PREFILL.filter((f) => (nc[f.key] || '').trim())
    if (filled.length) {
      prefillHint.value = '已带入上次建柜'
        + (d.from_container ? '（' + d.from_container + '）' : '')
        + '的 ' + filled.map((f) => f.label).join(' / ') + '，可修改'
    }
  } catch {
    /* 预填失败不阻塞建柜：表单照常可用，只是空着 */
  }
}

function focusNo() {
  nextTick(() => { try { noRef.value && noRef.value.focus() } catch { /* 忽略 */ } })
}

async function create() {
  const no = (nc.container_no || '').trim()
  if (!no) { ElMessage.warning('柜号不能为空'); return }
  creating.value = true
  try {
    const payload = { container_no: no }
    ALL_FIELDS.forEach((k) => { payload[k] = (nc[k] || '').trim() || null })
    const c = await post('/api/containers', payload)
    ElMessage.success('柜已创建：' + (c.container_no || no))
    emit('update:modelValue', false)
    emit('created', c)
  } catch {
    /* api.js 的 request 已经弹过具体原因（如「柜号已存在」），这里不再重复弹 */
  } finally {
    creating.value = false
  }
}
</script>

<style scoped>
.prefill-hint {
  margin: -6px 0 10px; font-size: 12px; line-height: 1.5;
  color: var(--el-text-color-secondary);
  background: var(--pl-panel-2, #f5f7fa); border-radius: 6px; padding: 6px 10px;
}
</style>
