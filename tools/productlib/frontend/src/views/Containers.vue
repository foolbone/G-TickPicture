<template>
  <div class="page-card ct-page">
    <!-- ① 柜列表视图 -->
    <template v-if="!wizView">
      <el-card shadow="never">
        <template #header>
          <div class="phead">
            <h2>柜<span class="sub">从柜进入「柜作业」—— 建柜 → 清单 → 照片 → 选图 → 报告，五步走完一柜</span></h2>
            <span class="spacer"></span>
            <el-button size="small" @click="load">刷新</el-button>
            <el-button size="small" type="primary" @click="newVisible = true">
              <el-icon><Plus /></el-icon><span>新建柜</span>
            </el-button>
          </div>
        </template>

        <!-- 筛选条：只改显示，不动数据；有独立底色与分隔线 -->
        <div class="toolbar">
          <el-input v-model="q" placeholder="搜柜号 / 封条号" clearable
                    style="width:200px" @keyup.enter="load" @clear="load" />
          <span class="faint">作业日期</span>
          <el-date-picker v-model="dateFrom" type="date" placeholder="从"
                          value-format="YYYY-MM-DD" style="width:140px" @change="load" />
          <span class="faint">至</span>
          <el-date-picker v-model="dateTo" type="date" placeholder="到"
                          value-format="YYYY-MM-DD" style="width:140px" @change="load" />
          <el-button v-if="hasFilter" size="small" text @click="clearFilter">清筛选</el-button>
          <span class="spacer"></span>
          <span class="faint">{{ countText }}</span>
        </div>

        <!-- 筛选结果标签行：条件可单独摘掉（点 × 只清那一个） -->
        <div v-if="chips.length" class="chips">
          <span class="faint">已按</span>
          <el-tag v-for="c in chips" :key="c.k" closable size="small" type="info"
                  @close="dropChip(c.k)">{{ c.t }}</el-tag>
        </div>

        <div v-loading="busy">
          <el-table :data="items" stripe
                    :default-sort="{ prop: 'container_no', order: 'ascending' }">
            <!-- 序号（2026-10-20 老板）：跟随当前排序与筛选，纯视觉定位用 -->
            <el-table-column type="index" label="序号" width="64" align="center" />
            <el-table-column prop="container_no" label="柜号" min-width="150">
              <template #default="{ row }">
                <a v-if="!row.is_uncategorized" class="clink" @click="enterWizard(row)">
                  {{ row.container_no }}
                </a>
                <span v-else class="faint">（未分柜）</span>
              </template>
            </el-table-column>
            <el-table-column prop="seal_no" label="封条号" min-width="110">
              <template #default="{ row }">
                <span :class="{ faint: !row.seal_no }">{{ row.seal_no || '未填' }}</span>
              </template>
            </el-table-column>
            <el-table-column prop="checklist_rows" label="清单行" width="90" align="right">
              <template #default="{ row }">
                <span :class="{ faint: !row.checklist_rows }">{{ row.checklist_rows || 0 }}</span>
              </template>
            </el-table-column>
            <el-table-column prop="photos" label="照片" width="80" align="right">
              <template #default="{ row }">{{ row.photos || 0 }}</template>
            </el-table-column>
            <el-table-column prop="supervision" label="监装" width="80" align="right">
              <template #default="{ row }">{{ row.supervision || 0 }}</template>
            </el-table-column>
            <!-- 作业时长（2026-10-20）：起止 + 净作业时长。零散数据不给时长，
                 时间不可靠的挂个警示图标 —— 宁可少说，不能把拷贝耗时说成作业时长。 -->
            <el-table-column label="作业时长" min-width="240">
              <template #default="{ row }">
                <div v-if="row.work" class="wt">
                  <span class="wt-r">{{ workRange(row.work) }}</span>
                  <span class="wt-d">
                    {{ workDur(row.work) }}<template
                      v-if="!row.work.scattered"> · {{ row.work.segments }} 段</template>
                    <el-tooltip v-if="!row.work.trusted" placement="top"
                                content="这个柜的照片时间取自文件写入时刻，不是快门时刻 —— 时长可能只是拷贝耗时">
                      <el-icon class="wt-warn"><WarningFilled /></el-icon>
                    </el-tooltip>
                  </span>
                </div>
                <span v-else class="faint">—</span>
              </template>
            </el-table-column>
            <el-table-column label="操作" width="190" fixed="right">
              <template #default="{ row }">
                <el-button v-if="!row.is_uncategorized" size="small" text @click="openDetail(row)">详情</el-button>
                <el-button v-if="!row.is_uncategorized" size="small" type="primary" plain
                           @click="enterWizard(row)">柜作业 →</el-button>
                <span v-else class="faint">—</span>
              </template>
            </el-table-column>
            <template #empty>
              <el-empty :description="hasFilter ? '没有匹配的柜' : '还没有柜 —— 点右上「新建柜」开始'" />
            </template>
          </el-table>
        </div>
      </el-card>
    </template>

    <!-- ② 柜作业视图（同页第二视图，对齐旧版 ctWizView） -->
    <Wizard v-else ref="wizRef" :show-back="true" @back-to-list="exitWizard" />

    <!-- 建柜弹窗：挂在**两个视图之外**，作业视图下也能建柜。
         🔴 实现只有一份（components/NewContainerDialog.vue），与「柜作业」空态入口共用 ——
         原来这里自己写了一套，把封条号/到离柜时间也预填了上次的值（替用户猜，
         用户直接点「创建」就带着上一个柜的封条号建错了），而柜作业那套有安全带入
         却没有历史联想。两边行为必须一致，以后改建柜就改那一个组件。 -->
    <NewContainerDialog v-model="newVisible" @created="onContainerCreated" />

    <!-- 柜详情抽屉：就绪度 / 柜况代表图 / 批次列表 / 清单行核对 -->
    <ContainerDetailDrawer v-if="detailCid" :cid="detailCid"
                           @close="detailCid = ''" @saved="load()"
                           @report="openReport" />
  </div>
</template>

<script setup>
/* Containers.vue —— 柜页：柜列表 + 柜作业**同页双视图**
 *
 * ⚠️ 信息架构对齐旧版（2026-10-08 老板要求「作业向导并进柜」）：
 * 五步（建柜→清单→照片→选图→报告）本来就都是一个柜的活，
 * 单独在导航占一项等于让人先猜「我该进哪个 tab 才能干活」。
 * 所以「柜作业」不是侧栏一级项，点柜号即进作业视图。
 */
import { ref, computed, onMounted } from 'vue'
import { Plus, WarningFilled } from '@element-plus/icons-vue'
import { api } from '../api.js'
import { anchor } from '../lib/photosStore.js'
import { fmtDur, fmtTaken, workRange, workDur } from '../lib/core.js'
import Wizard from './Wizard.vue'
import ContainerDetailDrawer from '../components/ContainerDetailDrawer.vue'
import NewContainerDialog from '../components/NewContainerDialog.vue'

const items = ref([])
const busy = ref(false)
const q = ref('')
const dateFrom = ref('')
const dateTo = ref('')
const newVisible = ref(false)
const wizView = ref(false)
const wizRef = ref(null)
/* 柜详情抽屉 */
const detailCid = ref('')

const hasFilter = computed(() => !!(q.value.trim() || dateFrom.value || dateTo.value))
const countText = computed(() => {
  if (!hasFilter.value) return '共 ' + items.value.length + ' 个柜'
  return '匹配 ' + items.value.length + ' 个柜'
})

/* 筛选标签行：把「当前按什么筛」显式摊开，每个都能单独摘掉。
   旧版筛选是「点了才生效且看不见条件」，这里改成常显可撤。 */
const chips = computed(() => {
  const out = []
  if (q.value.trim()) out.push({ k: 'q', t: '关键词：' + q.value.trim() })
  if (dateFrom.value) out.push({ k: 'from', t: '从 ' + dateFrom.value })
  if (dateTo.value) out.push({ k: 'to', t: '至 ' + dateTo.value })
  return out
})
function dropChip(k) {
  if (k === 'q') q.value = ''
  if (k === 'from') dateFrom.value = ''
  if (k === 'to') dateTo.value = ''
  load()
}
function clearFilter() {
  q.value = ''; dateFrom.value = ''; dateTo.value = ''
  load()
}

async function load() {
  busy.value = true
  try {
    const ps = new URLSearchParams()
    if (q.value.trim()) ps.set('q', q.value.trim())
    if (dateFrom.value) ps.set('date_from', dateFrom.value)
    if (dateTo.value) ps.set('date_to', dateTo.value)
    const s = ps.toString()
    const d = await api('/api/containers' + (s ? '?' + s : ''))
    items.value = d.items || []
  } finally {
    busy.value = false
  }
}

/* 建柜组件回传建好的柜（预填、校验、POST 都在组件里，这里只管后续动作）。
   建完直接进作业 —— 旧版也是这个手势，让人手动再点一次柜号是白走一趟。 */
async function onContainerCreated(c) {
  await load()
  const row = items.value.find((x) => x.container_no === (c && c.container_no))
  if (row) enterWizard(row)
}

/* ── 柜详情抽屉 ── */
function openDetail(row) {
  detailCid.value = row.id
}
/* 抽屉里「出报告」→ 设锚点进柜作业第五步（报告生成） */
function openReport(cid) {
  anchor.setCid(cid)
  detailCid.value = ''
  wizView.value = true
}

/** 进柜作业：先设锚点（Wizard 靠 anchor.cid 认柜），再切视图。 */
function enterWizard(row) {
  if (row.is_uncategorized) return
  anchor.setCid(row.id)
  wizView.value = true
}

/** 切回列表：作业页有未保存改动时先问一次（口径复用 Wizard 的 dirtyCount）。 */
async function exitWizard() {
  if (wizRef.value) {
    const ok = await wizRef.value.confirmLeave()
    if (!ok) return
  }
  wizView.value = false
  await load()
}

/* 别的页面（照片库/批次/向导）改了柜锚点后回到本页 —— 刷新一次列表，
   让「照片/监装」两列跟上后端 recount。 */
anchor.onChange(() => { if (!wizView.value) load() })

onMounted(load)
</script>

<style scoped>
.ct-page { max-width: 100%; margin: 0 auto; }
.phead { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.phead h2 { margin: 0; font-size: 18px; font-weight: 700; }
.phead .sub { margin-left: 10px; font-size: 12px; font-weight: normal;
  color: var(--el-text-color-secondary); }
.phead .spacer, .toolbar .spacer { flex: 1; }
.toolbar { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin-bottom: 10px;
  padding-bottom: 10px; border-bottom: 1px solid var(--el-border-color-lighter); }
.chips { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin-bottom: 10px; }
.clink { color: var(--el-color-primary); cursor: pointer; font-weight: 600; }
.clink:hover { text-decoration: underline; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
/* 作业时长列：起止一行（主）+ 时长一行（次），行距收紧，别把表格撑高 */
.wt { display: flex; flex-direction: column; gap: 1px; line-height: 1.35; }
.wt-r { font-size: 12px; color: var(--el-text-color-regular); }
.wt-d { font-size: 12px; color: var(--el-text-color-secondary); display: inline-flex;
  align-items: center; gap: 3px; }
.wt-warn { color: var(--el-color-warning); font-size: 13px; }
</style>
