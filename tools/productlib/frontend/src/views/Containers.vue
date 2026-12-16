<template>
  <div class="page-card ct-page">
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
          <span class="faint" title="按「到柜日期」（建柜时填的到柜时间）筛 —— 与列表「到柜日期」列是同一个字段。没填到柜时间的柜在带筛选时不出现。">到柜日期</span>
          <el-date-picker v-model="dateFrom" type="date" placeholder="从"
                          value-format="YYYY-MM-DD" style="width:140px" @change="load" />
          <span class="faint">至</span>
          <el-date-picker v-model="dateTo" type="date" placeholder="到"
                          value-format="YYYY-MM-DD" style="width:140px" @change="load" />
          <el-button v-if="hasFilter" size="small" text @click="clearFilter">清筛选</el-button>
          <span class="spacer"></span>
          <span v-if="delProgress" class="faint">{{ delProgress }}</span>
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
            <!-- 到柜日期（2026-10-24 老板需求 6）：建柜时填的 arrival_at，
                 与上面筛选条的「到柜日期」同一个字段，筛什么就显示什么。 -->
            <el-table-column label="到柜日期" width="118">
              <template #header>
                <el-tooltip placement="top"
                            content="建柜时填的「到柜时间」（containers.arrival_at），筛选条按它过滤">
                  <span class="th-help">到柜日期</span>
                </el-tooltip>
              </template>
              <template #default="{ row }">
                <span v-if="row.arrival_date">{{ row.arrival_date }}</span>
                <span v-else class="faint">未填</span>
              </template>
            </el-table-column>
            <el-table-column prop="photos" label="照片" width="80" align="right">
              <template #default="{ row }">{{ row.photos || 0 }}</template>
            </el-table-column>
            <el-table-column prop="supervision" label="监装" width="80" align="right">
              <template #default="{ row }">{{ row.supervision || 0 }}</template>
            </el-table-column>
            <!-- 作业时间（2026-10-23 老板）：原来叫「作业时长」，但筛选条按的是
                 「作业日期」——名字对不上，看着像没有这个字段。现在列名就叫
                 作业时间：起止（到分钟）+ 净作业时长 + 段数。
                 🔴 口径说清：这是**照片拍摄时间归并出的实际作业段**，
                    不是建柜时填的到柜/离柜时间（那两个在柜详情里）。
                 零散数据不给时长；时间不可靠挂警示图标 —— 宁可少说，
                 不能把拷贝耗时说成作业时长。 -->
            <el-table-column min-width="250">
              <template #header>
                <el-tooltip placement="top"
                            content="作业时间 = 把本柜照片的拍摄时间归并成作业段后的起止与净时长，不是建柜时填的到柜/离柜时间（那两个在柜详情里）。零散或时间不可靠的柜只给段数。">
                  <span class="th-help">作业时间</span>
                </el-tooltip>
              </template>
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
                <span v-else class="faint">未记录（没有可用拍摄时间）</span>
              </template>
            </el-table-column>
            <el-table-column label="操作" width="240" fixed="right">
              <template #default="{ row }">
                <template v-if="!row.is_uncategorized">
                  <el-button size="small" text @click="openDetail(row)">详情</el-button>
                  <el-button size="small" type="primary" plain
                             @click="enterWizard(row)">柜作业 →</el-button>
                  <!-- 2026-12-16 老板：误建 / 重复建的柜删不掉 → 删柜入口。
                       连数据一起删（确认弹窗列清删什么），照片多时后台删 + 进度。 -->
                  <el-button size="small" text type="danger"
                             :loading="deletingId === row.id"
                             @click="delContainer(row)">删除</el-button>
                </template>
                <span v-else class="faint">—</span>
              </template>
            </el-table-column>
            <template #empty>
              <el-empty :description="hasFilter ? '没有匹配的柜' : '还没有柜 —— 点右上「新建柜」开始'" />
            </template>
          </el-table>
        </div>
    </el-card>

    <!-- 建柜弹窗与柜作业空态共用唯一实现。 -->
    <NewContainerDialog v-model="newVisible" @created="onContainerCreated" />

    <!-- 柜详情抽屉：就绪度 / 柜况代表图 / 批次列表 / 清单行核对 -->
    <ContainerDetailDrawer v-if="detailCid" :cid="detailCid"
                           @close="detailCid = ''" @saved="load()"
                           @report="openReport" />
  </div>
</template>

<script setup>
/* Containers.vue —— 柜列表
 *
 * 柜作业由独立路由 /containers/:cid/:step 承载。这里只负责选择柜并进入，
 * 不再用 v-if 在同一 URL 内切视图 —— 刷新、收藏、后退都能回到具体步骤。
 */
import { ref, computed, onMounted } from 'vue'
import { useRouter } from 'vue-router'
import { ElMessage, ElMessageBox } from 'element-plus'
import { Plus, WarningFilled } from '@element-plus/icons-vue'
import { api, del } from '../api.js'
import { waitPurgeStatus } from '../lib/photosStore.js'
import { workRange, workDur } from '../lib/core.js'
import ContainerDetailDrawer from '../components/ContainerDetailDrawer.vue'
import NewContainerDialog from '../components/NewContainerDialog.vue'

const router = useRouter()
const items = ref([])
const busy = ref(false)
const q = ref('')
const dateFrom = ref('')
const dateTo = ref('')
const newVisible = ref(false)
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

/* ── 删柜（2026-12-16）──────
 * 误建 / 重复建的柜要能删掉：确认弹窗把「连什么一起删」写清楚，
 * 确认后走 DELETE /api/containers/{cid}?cascade=1。
 * 照片多时后端返回 {started:true}（文件删除被杀软拖到分钟级），
 * 再轮询 /api/photos/purge-status 显示进度（与按批次删照片同一套）。 */
const deletingId = ref('')
const delProgress = ref('')
async function delContainer(row) {
  const nPhotos = row.photos || 0
  const nRows = row.checklist_rows || 0
  const tip = '永久删除柜「' + row.container_no + '」？\n\n'
    + '将一并删除：\n'
    + '· 照片 ' + nPhotos + ' 张（记录 + 原始文件 + 缩略图 + 与产品的关联）\n'
    + '· 清单 ' + nRows + ' 行（清单快照与核对结论；产品库里的产品不删）\n'
    + '· 这个柜已生成的报告文件\n'
    + '· 柜本身（柜号 / 封条号 / 客户等信息）\n\n'
    + '不可恢复'
  try {
    await ElMessageBox.confirm(tip, '永久删除柜',
      { type: 'error', confirmButtonText: '永久删除', cancelButtonText: '取消' })
  } catch { return }
  deletingId.value = row.id
  try {
    let r = await del('/api/containers/' + encodeURIComponent(row.id) + '?cascade=1')
    if (r && r.started) {
      r = await waitPurgeStatus((done, total) => {
        delProgress.value = '正在删除照片 ' + done + ' / ' + Math.max(total, nPhotos) + '…'
      })
    }
    const n = (r && r.deleted_photos) || 0
    ElMessage.success('已删除柜「' + row.container_no + '」'
      + (n ? ('（连 ' + n + ' 张照片，释放 ' + (r.freed_mb || 0) + ' MB）') : ''))
    await load()
  } catch (e) {
    ElMessage.error('删除失败：' + e.message)
  } finally {
    deletingId.value = ''
    delProgress.value = ''
  }
}

/* ── 柜详情抽屉 ── */
function openDetail(row) {
  detailCid.value = row.id
}
/* 抽屉里「出报告」→ 直达该柜第五步（报告生成） */
function openReport(cid) {
  detailCid.value = ''
  router.push('/containers/' + encodeURIComponent(cid) + '/report')
}

/** 进柜作业：URL 带柜号；步骤由向导按进度推导后再补成规范地址。 */
function enterWizard(row) {
  if (row.is_uncategorized) return
  router.push('/containers/' + encodeURIComponent(row.id))
}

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
/* 作业时间列：起止一行（主）+ 时长一行（次），行距收紧，别把表格撑高 */
.wt { display: flex; flex-direction: column; gap: 1px; line-height: 1.35; }
.wt-r { font-size: 12px; color: var(--el-text-color-regular); }
.wt-d { font-size: 12px; color: var(--el-text-color-secondary); display: inline-flex;
  align-items: center; gap: 3px; }
.wt-warn { color: var(--el-color-warning); font-size: 13px; }
/* 列头带虚线下划线：暗示「鼠标停这里有说明」，不然工具提示没人发现 */
.th-help { border-bottom: 1px dashed var(--el-text-color-placeholder); cursor: help; }
</style>
