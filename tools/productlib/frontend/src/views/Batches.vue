<template>
  <div class="bat-page">
    <el-card shadow="never">
      <template #header>
        <div class="phead">
          <h2>照片批次<span class="sub">一次导入 = 一个批次；治理与检索都以批次为单位</span></h2>
          <span class="spacer"></span>
          <el-select v-model="cid" placeholder="全部柜" clearable style="width:170px"
                     @change="load">
            <el-option v-for="c in containers" :key="c.id" :value="c.id"
                       :label="c.container_no" />
          </el-select>
          <el-button size="small" @click="load">刷新</el-button>
          <el-button size="small" type="primary" @click="$router.push('/wizard')">
            去导入照片 →
          </el-button>
        </div>
        <div class="toolbar">
          <el-input v-model="q" placeholder="搜批次名 / 批次 ID" clearable style="width:240px"
                    @keyup.enter="load" @clear="load" />
          <el-select v-model="state" style="width:140px" @change="render">
            <el-option label="全部状态" value="" />
            <el-option label="待治理" value="pending" />
            <el-option label="已完成" value="done" />
            <el-option label="有失败" value="failed" />
          </el-select>
          <span class="spacer"></span>
          <span class="faint">{{ filtered.length }} / {{ rows.length }} 个批次</span>
        </div>
      </template>

      <div v-loading="loading">
        <el-table :data="filtered" size="small">
          <el-table-column label="批次" min-width="200">
            <template #default="{ row }">
              <div>{{ row.name || row.id }}</div>
              <div class="faint mono">{{ row.id }}</div>
            </template>
          </el-table-column>
          <el-table-column label="柜号" width="100">
            <template #default="{ row }">
              <span v-if="row.container_no">{{ row.container_no }}</span>
              <span v-else class="faint dim">—</span>
            </template>
          </el-table-column>
          <el-table-column label="导入时间" width="150">
            <template #default="{ row }">
              <span class="faint">{{ (row.created_at || '').replace('T', ' ').slice(0, 16) }}</span>
            </template>
          </el-table-column>
          <el-table-column label="照片（唯一/重复）" width="130">
            <template #default="{ row }">
              {{ row.unique }} <span class="faint">/ {{ row.total }}</span>
            </template>
          </el-table-column>
          <el-table-column label="治理进度" width="190">
            <template #default="{ row }">
              <el-tag v-if="isDone(row)" size="small" type="success">完成</el-tag>
              <el-tag v-else size="small" :type="row.pending ? 'warning' : 'info'">
                {{ doneOf(row) }}/{{ row.unique }}
              </el-tag>
              <el-tag v-if="row.failed" size="small" type="danger">失败 {{ row.failed }}</el-tag>
              <el-progress :percentage="pctOf(row)" :stroke-width="6"
                           :show-text="false" style="margin-top:4px" />
            </template>
          </el-table-column>
          <el-table-column label="已关联" width="80" align="center">
            <template #default="{ row }">
              <span v-if="row.linked">{{ row.linked }}</span>
              <span v-else class="faint dim">—</span>
            </template>
          </el-table-column>
          <el-table-column label="操作" width="240">
            <template #default="{ row }">
              <el-button size="small" text @click="viewBatch(row)">查看</el-button>
              <el-button size="small" :disabled="!row.pending" @click="gov(row, 'gov')">
                治理
              </el-button>
              <el-button v-if="row.failed" size="small" text @click="gov(row, 'retry')">
                重试失败
              </el-button>
              <el-button size="small" text @click="gov(row, 'reset')">重跑</el-button>
            </template>
          </el-table-column>
        </el-table>

        <el-empty v-if="!loading && !rows.length"
                  description="还没有照片批次 —— 一次导入即成为一个批次">
          <el-button size="small" type="primary" @click="$router.push('/wizard')">
            去导入照片
          </el-button>
        </el-empty>
        <div v-else-if="!loading && rows.length && !filtered.length" class="faint none">没有匹配的批次</div>
      </div>
    </el-card>
  </div>
</template>

<script setup>
/* Batches.vue —— 照片批次页（对应旧版 batches.js + #bDrawer 批次抽屉）
 *
 * 治理面板本体在「柜作业③」（GovPanel.vue），这里**不复制第二份**：
 * 行内点「治理 / 重试失败 / 重跑」= 发同一个 /api/govern，然后跳到向导③，
 * 让进度条在用户眼前 —— 进度藏在看不见的地方，主观上等于卡死。
 *
 * 🔴 状态筛选（待治理/已完成/有失败）是**前端**过滤：批次数量是几十级别，
 *    全量拉回来本地筛比让后端多一套 SQL 更不容易出错，且与「数字同源」不冲突
 *    （每一列数字都直接来自 /api/batches 同一份返回）。
 */
import { ref, computed, onMounted } from 'vue'
import { useRouter } from 'vue-router'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api, post } from '../api.js'
import { qs } from '../lib/core.js'
import { filters } from '../lib/photosStore.js'

const router = useRouter()
const rows = ref([])
const containers = ref([])
const cid = ref('')
const q = ref('')
const state = ref('')
const loading = ref(false)

const isDone = (b) => b.unique > 0 && !b.pending && !b.failed
const doneOf = (b) => b.unique - b.pending - b.failed
const pctOf = (b) => (b.unique ? Math.round((doneOf(b) / b.unique) * 100) : 0)

const filtered = computed(() => {
  const kw = q.value.trim().toLowerCase()
  return rows.value.filter((b) => {
    if (state.value === 'pending' && !b.pending) return false
    if (state.value === 'done' && !isDone(b)) return false
    if (state.value === 'failed' && !b.failed) return false
    if (!kw) return true
    return ((b.name || '') + ' ' + b.id).toLowerCase().includes(kw)
  })
})

async function load() {
  loading.value = true
  try {
    const d = await api('/api/batches' + (cid.value ? '?' + qs({ container_id: cid.value }) : ''))
    rows.value = d.items || []
  } catch { rows.value = [] } finally { loading.value = false }
}
function render() { /* 筛选是 computed，改值即重算；这里留个语义锚点 */ }

async function loadContainers() {
  try {
    const d = await api('/api/containers')
    containers.value = d.items || []
  } catch { containers.value = [] }
}

/* 「查看」= 跳照片库并把这个批次设成筛选条件（照片库的筛选真源在 photosStore） */
function viewBatch(b) {
  filters.batch = b.id                 // photosStore 是单例，照片库页直接受益
  router.push('/photos')
}

/* 行内治理：三种动作共用一个端点，只是三个布尔位不同 */
async function gov(b, mode) {
  const n = mode === 'reset' ? b.unique : (mode === 'retry' ? b.failed : b.pending)
  if (!n) {
    ElMessage.warning(mode === 'reset' ? '该批次没有照片'
      : (mode === 'retry' ? '该批次没有失败的照片' : '该批次没有待治理照片'))
    return
  }
  const nm = '批次「' + (b.name || b.id) + '」'
  if (mode === 'reset') {
    try {
      await ElMessageBox.confirm('把' + nm + '的 ' + n + ' 张照片重置为待治理并重跑？\n'
        + '该批次的自动关联会清掉重算；人工关联不受影响。', '重跑', { type: 'warning' })
    } catch { return }
  } else if (mode === 'retry') {
    try {
      await ElMessageBox.confirm('重试' + nm + '的 ' + n + ' 张失败照片？\n'
        + '只重跑失败的，已完成 / 已跳过的不动；不会清掉任何关联。', '重试失败',
        { type: 'warning' })
    } catch { return }
  }
  try {
    const r = await post('/api/govern', {
      batch_id: b.id,
      reset: mode === 'reset',
      retry_failed: mode === 'retry',
      use_vision: true,
      use_ocr: true,
    })
    if (!r.started) { ElMessage.error(r.reason || '无法启动'); return }
    ElMessage.success((mode === 'reset' ? '重新治理' : mode === 'retry' ? '重试失败' : '治理')
      + '已启动：' + nm + '（' + n + ' 张）')
    router.push('/wizard')          // 治理面板在向导③
  } catch (e) { ElMessage.error('启动失败：' + e.message) }
}

onMounted(async () => {
  await loadContainers()
  await load()
})
</script>

<style scoped>
.bat-page { max-width: 1500px; margin: 0 auto; }
.phead { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.phead h2 { margin: 0; font-size: 17px; }
.phead .sub { margin-left: 10px; font-size: 12px; font-weight: normal;
  color: var(--el-text-color-secondary); }
.phead .spacer, .toolbar .spacer { flex: 1; }
.toolbar { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin-top: 8px; }
.mono { font-family: ui-monospace, Menlo, Consolas, monospace; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
.dim { opacity: .45; }
.none { padding: 18px; text-align: center; }
</style>