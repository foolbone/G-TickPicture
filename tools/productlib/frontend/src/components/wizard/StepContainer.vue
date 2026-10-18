<template>
  <div>
    <div class="wd-h">柜信息<span class="faint">（柜号是身份标识，不可改）</span></div>
    <el-form label-width="120px" label-position="left">
      <el-form-item label="柜号">
        <el-input :model-value="detail.container_no" readonly />
      </el-form-item>
      <el-form-item v-for="[k, lb] in META_FIELDS" :key="k" :label="lb">
        <el-input v-model="draft[k]" :placeholder="'未填（会进报告 General Information）'"
                  :class="{ dirty: dirtyOf(k) }" />
      </el-form-item>
      <el-form-item label="备注（REMARKS）">
        <el-input v-model="draft.remark" type="textarea" :rows="2" placeholder="可后补" />
      </el-form-item>
    </el-form>
    <div class="wd-act">
      <el-button size="small" type="primary" :disabled="!dirtyCount" :loading="saving"
                 @click="save">保存修改</el-button>
      <el-button size="small" :disabled="!dirtyCount" @click="reset">还原</el-button>
      <span class="faint">{{ dirtyCount ? ('有 ' + dirtyCount + ' 处未保存') : '' }}</span>
    </div>
  </div>
</template>

<script setup>
/* StepContainer.vue —— ① 建柜 / 柜信息（可编辑）
 *
 * 快照语义：draft 是「进页面时的已保存值」。只有跟快照不同的字段才进 payload，
 * 空串映射成 null（清空）。这样「把某字段清空」也能正确落库。
 *
 * ⚠️ dirtyCount 要暴露给父组件 —— 切步骤时用它决定是否弹离开确认
 *   （旧版是遍历 DOM 数，改成 Vue 后两套真源会漂）。 */
import { ref, reactive, computed, watch } from 'vue'
import { ElMessage } from 'element-plus'
import { api } from '../../api.js'

const props = defineProps({
  detail: { type: Object, required: true },
  cid: { type: String, required: true },
})
const emit = defineEmits(['saved'])

const META_FIELDS = [
  ['seal_no', '封条号'], ['client_name', '客户'], ['inspector', 'Inspector'],
  ['location', 'Location'], ['product_name', 'Product'],
  ['arrival_at', '到达日期（Arrival time）'], ['departure_at', '完成日期（Departure time）'],
]

const draft = reactive({})
const snapshot = ref({})
const saving = ref(false)

function fill() {
  const s = {}
  META_FIELDS.forEach(([k]) => { s[k] = props.detail[k] || '' })
  s.remark = props.detail.remark || ''
  snapshot.value = { ...s }
  Object.keys(draft).forEach((k) => delete draft[k])
  Object.assign(draft, s)
}
watch(() => props.detail, fill, { immediate: true, deep: false })

const dirtyOf = (k) => (draft[k] || '') !== String(snapshot.value[k] || '')
const dirtyCount = computed(() => META_FIELDS.filter(([k]) => dirtyOf(k)).length
  + (dirtyOf('remark') ? 1 : 0))

function reset() { Object.assign(draft, snapshot.value) }

async function save() {
  const payload = {}
  META_FIELDS.forEach(([k]) => {
    const v = (draft[k] || '').trim()
    if (v !== String(snapshot.value[k] || '')) payload[k] = v || null   // 空串 = 清空
  })
  if ((draft.remark || '').trim() !== String(snapshot.value.remark || '')) {
    payload.remark = (draft.remark || '').trim() || null
  }
  if (!Object.keys(payload).length) return
  saving.value = true
  try {
    const r = await fetch('/api/containers/' + props.cid, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    })
    if (!r.ok) throw new Error((await r.json().catch(() => ({}))).detail || ('HTTP ' + r.status))
    ElMessage.success('柜信息已保存')
    snapshot.value = JSON.parse(JSON.stringify(draft))
    emit('saved')
  } catch (e) {
    ElMessage.error('保存失败：' + e.message)
  } finally {
    saving.value = false
  }
}

/* 暴露给父组件的「未保存处数」，切步骤时做离开拦截 */
defineExpose({ dirtyCount })
</script>

<style scoped>
.dirty :deep(.el-input__inner) { border-color: var(--el-color-warning); }
.wd-act { display: flex; align-items: center; gap: 8px; margin-top: 6px; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
</style>
