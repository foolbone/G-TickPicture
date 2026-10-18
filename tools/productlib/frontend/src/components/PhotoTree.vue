<template>
  <div class="ptree">
    <div v-for="sec in sections" :key="sec.key" class="ptree-sec">
      <div class="ptree-t">{{ sec.title }}</div>
      <div v-if="!sec.items.length" class="ptree-empty">（没有）</div>
      <button v-for="it in sec.items" :key="sec.key + ':' + it.v"
              class="ptree-i" :class="{ on: it.v === sec.value }"
              :title="it.label + '（' + it.n + ' 张）' + (it.v === sec.value ? ' —— 再点一次取消' : '')"
              @click="pick(sec.key, it.v)">
        <span class="ptree-l">{{ it.label }}</span>
        <span class="ptree-n" :class="{ zero: !it.n }">{{ it.n }}</span>
      </button>
    </div>
    <!-- ③柜作业专用：待确认细分（监装照的细分没人工确认 / 未标用途但模型给了建议）。
         计数来自 /api/containers/{cid}/supervision-pending，与待办视图同一份集合。 -->
    <div v-if="showPending" class="ptree-sec">
      <div class="ptree-t">待办</div>
      <button class="ptree-i" :class="{ on: f.pending === 1 }"
              title="监装照片还没人工确认细分（再点一次取消）"
              @click="pick('pending', '1')">
        <span class="ptree-l">待确认细分</span>
        <span class="ptree-n" :class="{ zero: !pendingN }">{{ pendingN == null ? '—' : pendingN }}</span>
      </button>
      <div v-if="pendingN === 0" class="ptree-empty">（没有待确认）</div>
    </div>
    <div v-if="loading" class="ptree-empty">计数读取中…</div>
    <div v-else-if="error" class="ptree-empty">计数读取失败</div>
  </div>
</template>

<script setup>
/* PhotoTree.vue —— 照片页左侧「用途 → 分类」树形筛选（③柜作业也复用它）
 *
 * 为什么是树而不是又一排下拉：下拉里看不到「有哪些」，树把用途/分类全集与
 * **当前范围内各有多少张**直接摆出来。计数与列表同源（/api/photos/facets 与
 * /api/photos 共用 photo_where_sql），树上点进去的条数不会对不上。
 *
 * 交叉筛选：选了「监装」后分类计数只算监装照的；选分类后用途计数只算该分类的。
 * 再点一次已选项 = 取消。
 *
 * ⚠️ 筛选真源由 props.f 给（照片库页传默认单例，③柜作业传自己那份）——
 *    这里**直接改它**（旧版是树改隐藏下拉的值，两套状态容易漂）。 */
import { ref, watch, computed } from 'vue'
import { api } from '../api.js'
import { filters } from '../lib/photosStore.js'
import { KIND_LABELS, qs } from '../lib/core.js'

const props = defineProps({
  /* 筛选真源。默认用照片库那份单例 */
  f: { type: Object, default: () => filters },
  /* ③柜作业：显示「待确认细分」这一维 */
  showPending: { type: Boolean, default: false },
  pendingN: { type: Number, default: null },
})
const f = props.f
const emit = defineEmits(['change'])

const loading = ref(false)
const error = ref(false)
const facets = ref({ usage: {}, kind: {} })

/* 用途顺序 = 编号序（01 监装 → 02 预检 → 03 其他 → 未分类收尾），文案不带编号 */
const USAGE_ORDER = ['监装', '预检', '其他', '_unset']
const usageLabel = (u) => (!u || u === '_unset' ? '未分类' : u)
/* facets 把 NULL 归到 '_unset'（后端 IFNULL）—— 显示成「未分类」，别裸露内部键名 */
const kindLabel = (k) => (k === '_unset' ? '未分类' : KIND_LABELS[k] || k || '未识别')

async function load() {
  loading.value = true
  error.value = false
  try {
    facets.value = await api('/api/photos/facets?' + qs({
      container_id: f.container_id,
      batch: f.batch,
      state: f.state,
      q: f.q,
      unlinked: f.unlinked ? 1 : 0,
      invalid: f.invalid,
      kind: f.kind,
      usage: f.usage,
      todo: f.todo,
    }))
  } catch {
    error.value = true
  } finally {
    loading.value = false
  }
}

const sections = computed(() => {
  const usageRank = (v) => {
    const i = USAGE_ORDER.indexOf(v)
    return i < 0 ? 99 : i
  }
  const usageItems = Object.entries(facets.value.usage || {})
    .map(([v, n]) => ({ v, label: usageLabel(v), n }))
    .sort((a, b) => usageRank(a.v) - usageRank(b.v) || b.n - a.n)
  const kindItems = Object.entries(facets.value.kind || {})
    .map(([v, n]) => ({ v, label: kindLabel(v), n }))
    .sort((a, b) => b.n - a.n || a.label.localeCompare(b.label, 'zh'))
  return [
    { key: 'usage', title: '按用途', value: f.usage, items: usageItems },
    { key: 'kind', title: '按分类', value: f.kind, items: kindItems },
  ]
})

function pick(dim, v) {
  f[dim] = f[dim] === v ? '' : v
  emit('change')
}

/* 任一筛选维度变了都要重算计数（交叉筛选）；深链接初始化时也跑一次。 */
watch(() => [f.container_id, f.batch, f.state, f.q,
  f.unlinked, f.invalid, f.todo, f.usage, f.kind],
  () => { load() }, { immediate: true })

defineExpose({ load })
</script>

<style scoped>
.ptree { font-size: 13px; }
.ptree-sec + .ptree-sec { margin-top: 10px; border-top: 1px solid var(--el-border-color-lighter); padding-top: 8px; }
.ptree-t { font-size: 12px; font-weight: 600; color: var(--el-text-color-secondary); padding: 2px 8px 6px; }
.ptree-i {
  display: flex; align-items: center; gap: 6px; width: 100%; text-align: left;
  border: 0; background: none; cursor: pointer; font-size: 13px;
  color: var(--el-text-color-primary); padding: 6px 8px; border-radius: 6px; line-height: 1.3;
}
.ptree-i:hover { background: var(--el-fill-color-light); }
.ptree-i.on { background: var(--el-color-primary-light-9); color: var(--el-color-primary); font-weight: 600; }
.ptree-l { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.ptree-n {
  font-size: 11px; background: var(--el-fill-color); color: var(--el-text-color-secondary);
  border-radius: 9px; padding: 1px 7px; font-weight: 600; flex: none;
}
.ptree-i.on .ptree-n { background: var(--el-color-primary); color: #fff; }
/* 计数为 0 时要看得见（「这一类确实没有」与「还没查完」要分得开） */
.ptree-n.zero { background: transparent; color: var(--el-text-color-placeholder); border: 1px dashed var(--el-border-color); }
.ptree-empty { font-size: 12px; color: var(--el-text-color-placeholder); padding: 4px 8px; }
</style>
