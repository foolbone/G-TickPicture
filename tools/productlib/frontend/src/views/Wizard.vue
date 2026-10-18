<template>
  <div class="wizard-page">
    <!-- 脏柜锚点的持久提示：不能只靠 toast —— 自愈会清空锚点触发递归
         loadProgress 把提示冲掉，而 toast 几秒就没了。提示要具体到可操作。 -->
    <el-alert v-if="wiz.anchorWarn" type="warning" :closable="true" class="anchor-warn"
              :title="wiz.anchorWarn" @close="wiz.anchorWarn = ''" />

    <el-card shadow="never">
      <template #header>
        <div class="wiz-head">
          <el-button size="small" text @click="$router.push('/containers')">← 柜列表</el-button>
          <el-select :model-value="cid" placeholder="选择柜…" filterable size="small"
                     style="width:220px" @change="onSwitchCid">
            <el-option v-for="c in opts.containers" :key="c.id" :value="c.id" :label="c.container_no" />
          </el-select>
          <span class="pill">{{ pct }}</span>
        </div>
        <!-- 步骤条：状态派生自后端 progress，不落 localStorage 记账 -->
        <div class="wstepbar">
          <template v-for="(key, i) in STEPS" :key="key">
            <div class="wstep" :class="stepCls(key)" @click="goto(key)">
              <span class="wn">{{ META[key].n }}</span>
              <span class="wt">{{ META[key].name }}</span>
              <span class="ws">{{ stepState(key).summary }}</span>
            </div>
            <div v-if="i < STEPS.length - 1" class="wsep"></div>
          </template>
        </div>
      </template>

      <!-- 未选柜 -->
      <el-empty v-if="!cid" description="先建一个柜（或选一个已有柜），全流程都挂在它下面">
        <el-button type="primary" @click="newVisible = true">＋ 新建柜</el-button>
        <el-button @click="switching = true">选择已有柜</el-button>
      </el-empty>

      <!-- 读不到进度：「还没查完」不等于「没问题」—— 渲染成错误态 + 重试 -->
      <div v-else-if="!wiz.prog" class="wcard err">
        <div class="wcard-h"><b>读不到向导进度</b></div>
        <div class="faint">{{ wiz.loadErr || '读取中…' }}</div>
        <div class="row" style="margin-top:12px">
          <el-button size="small" @click="reload">重试</el-button>
          <el-button size="small" text @click="switching = true">换个柜</el-button>
        </div>
      </div>

      <!-- 当前步 -->
      <div v-else class="wcard">
        <div class="wcard-h">
          <span class="wnum">{{ META[active].n }}</span>
          <b>{{ META[active].name }}</b>
          <el-tag v-if="stepState(active).done" type="success" size="small">已完成</el-tag>
          <el-tag v-else size="small">待办</el-tag>
        </div>
        <p class="wdesc">{{ META[active].desc }}</p>
        <div class="wstatus">
          <template v-if="active === 'container'">
            <el-tag v-if="missingMeta.length" type="warning" size="small">
              缺：{{ missingMeta.map((m) => META_LABELS[m] || m).join('、') }}
            </el-tag>
            <el-tag v-else type="success" size="small">柜信息完整</el-tag>
          </template>
          <template v-else-if="active === 'checklist'">
            <el-tag size="small">清单行 {{ S.checklist.row_total }}</el-tag>
            <el-tag v-if="S.checklist.row_unchecked" type="warning" size="small">
              未核对 {{ S.checklist.row_unchecked }}
            </el-tag>
            <el-tag v-else type="success" size="small">已核对</el-tag>
            <span class="faint">清单批次 {{ S.checklist.batches }}</span>
          </template>
          <template v-else-if="active === 'photos'">
            <el-tag size="small">照片 {{ S.photos.total }} 张</el-tag>
            <span class="faint">批次 {{ S.photos.batches }} · 监装 {{ S.photos.supervision }}</span>
            <el-tag :type="S.govern.done ? 'success' : 'info'" size="small">
              已治理 {{ S.govern.done_cnt }}/{{ S.govern.total }}</el-tag>
            <el-tag v-if="S.govern.pending" type="warning" size="small">待治理 {{ S.govern.pending }}</el-tag>
            <el-tag v-if="S.govern.failed" type="danger" size="small">失败 {{ S.govern.failed }}</el-tag>
            <span class="faint">已关联 {{ S.govern.linked }}</span>
          </template>
          <template v-else-if="active === 'picks'">
            <el-tag v-if="pickCount()" type="success" size="small">已选 {{ pickCount() }} 张</el-tag>
            <span v-else class="faint">未选 —— 可跳过，报告会按编码自动取图</span>
            <el-tag v-if="pickStats && pickStats.codes_total"
                    :type="pickStats.missing ? 'warning' : 'success'" size="small">
              命中 {{ pickStats.with_photo }}/{{ pickStats.codes_total }}（{{ pickStats.hit_rate }}%）· 缺口 {{ pickStats.missing }}
            </el-tag>
          </template>
          <template v-else-if="active === 'report'">
            <el-tag size="small">{{ S.report.summary }}</el-tag>
          </template>
        </div>

        <div class="wdetail">
          <StepContainer v-if="active === 'container'" ref="stepContainer"
                         :detail="detail" :cid="cid" @saved="reload" />
          <StepChecklist v-else-if="active === 'checklist'" ref="stepChecklist"
                         :detail="detail" :cid="cid"
                         @dirty-change="clDirty = $event" @saved="reload" />
          <StepPhotos v-else-if="active === 'photos'" ref="stepPhotos" :cid="cid"
                      @changed="onPhotosChanged" />
          <StepPicks v-else-if="active === 'picks'" ref="stepPicks" :cid="cid"
                     :stats="pickStats" @picked="onPicked" />
          <StepReport v-else ref="stepReport" :cid="cid" :container-no="detail.container_no"
                      @generated="reload" />
        </div>

        <div class="wactions">
          <template v-if="active === 'container'">
            <el-button type="primary" @click="newVisible = true">＋ 新建柜</el-button>
            <el-button size="small" text @click="switching = true">切换柜（右上角选择器）</el-button>
            <div class="wrecent">
              <span class="faint">最近柜（点一下切换）：</span>
              <el-button v-for="c in recent" :key="c.id" size="small" text
                         @click="switchTo(c.id)">
                {{ c.container_no }}{{ c.checklist_rows ? (' · ' + c.checklist_rows + ' 行') : '' }}
              </el-button>
              <span v-if="!recent.length" class="faint">还没有其它柜。</span>
            </div>
          </template>
          <template v-else-if="active === 'checklist'">
            <el-button type="primary" @click="impClVisible = true">选择 Excel 导入</el-button>
            <el-button size="small" tag="a" href="/api/products/template" target="_blank">下载模板</el-button>
            <div class="revlink"><a href="#" @click.prevent="$router.push('/products')">查看资产 → 产品库</a></div>
          </template>
          <template v-else-if="active === 'photos'">
            <el-button type="primary" @click="impPhVisible = true">＋ 导入照片</el-button>
            <div class="revlink"><a href="#" @click.prevent="$router.push('/photos')">查看资产 → 照片库</a></div>
          </template>
          <template v-else-if="active === 'picks'">
            <el-button v-if="S.checklist.row_total === 0" disabled type="primary">先完成②导入清单</el-button>
            <el-button v-else @click="relookup">重新检索</el-button>
            <div class="revlink"><a href="#" @click.prevent="$router.push('/products')">查看资产 → 产品库</a></div>
          </template>
          <template v-else-if="active === 'report'">
            <el-button v-if="!canGen" disabled type="primary">{{ genReason }}</el-button>
            <el-button v-else type="primary" @click="doGen">生成 docx</el-button>
            <div class="revlink"><a href="#" @click.prevent="$router.push('/report')">查看资产 → 报告档案</a></div>
          </template>
        </div>
      </div>
    </el-card>

    <!-- 建柜 -->
    <el-dialog v-model="newVisible" title="新建柜" width="520px">
      <div v-if="prefillHint" class="faint" style="margin-bottom:8px">{{ prefillHint }}</div>
      <el-form label-width="90px">
        <el-form-item label="柜号 *" required>
          <el-input v-model="nc.container_no" placeholder="如 EMCU9914616" maxlength="40" />
        </el-form-item>
        <el-form-item label="封条号">
          <el-input v-model="nc.seal_no" placeholder="可后补，会进报告 General Information" />
        </el-form-item>
        <el-form-item v-for="[k, lb] in PREFILL" :key="k" :label="lb">
          <el-input v-model="nc[k]" :placeholder="recentVals[k] || '可后补'" />
        </el-form-item>
        <el-form-item label="到柜时间">
          <el-input v-model="nc.arrival_at" placeholder="2026-09-27 09:12" />
        </el-form-item>
        <el-form-item label="离柜时间">
          <el-input v-model="nc.departure_at" placeholder="2026-09-27 18:40" />
        </el-form-item>
      </el-form>
      <template #footer>
        <el-button @click="newVisible = false">取消</el-button>
        <el-button type="primary" :loading="creating" @click="createContainer">创建</el-button>
      </template>
    </el-dialog>

    <!-- 导入清单 -->
    <el-dialog v-model="impClVisible" title="导入货品清单" width="520px">
      <p class="faint">
        将导入到<b>当前所选柜</b>（右上角切换柜）。柜是流程第一步，无柜不导。
      </p>
      <el-form label-width="90px">
        <el-form-item label="Excel 文件" required>
          <input type="file" accept=".xls,.xlsx" @change="onPickCl" />
        </el-form-item>
      </el-form>
      <template #footer>
        <el-button @click="impClVisible = false">取消</el-button>
        <el-button type="primary" :loading="impClBusy" @click="doImportCl">导入</el-button>
      </template>
    </el-dialog>

    <!-- 导入照片（与照片库页共用一份实现） -->
    <ImportPhotosDialog v-model="impPhVisible" :cid="cid" @done="reload" />
  </div>
</template>

<script setup>
/* Wizard.vue —— 柜作业五步的壳（①建柜 ②清单 ③照片 ④选图 ⑤报告）
 *
 * 状态**派生自后端** /api/containers/{cid}/progress，不落 localStorage 记账 ——
 * 关掉浏览器回来还是那一步。④选图是唯一的客户端步骤，可跳过。
 *
 * 本轮迁移了 ①②⑤（依赖少、可完整交付），③照片 与 ④选图 给旧版入口：
 * 两步耦合治理面板 / 箱号分组 / 清理弹窗 / 检索策略，拆开做不如一起做。
 * 旧版整站仍可用，同库同接口，来回切无缝隙。
 *
 * ⚠️ 离开拦截：①柜信息 与 ②清单 是可编辑的，有未保存改动时切步骤要拦一下
 *   （旧版遍历 DOM 数改动，Vue 下改成子组件 expose dirtyCount —— 两套真源会漂）。 */
import { ref, reactive, computed, watch, onMounted, nextTick } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api, post } from '../api.js'
import {
  opts, anchor, bus, loadContainerOptions, loadAllOptions,
} from '../lib/photosStore.js'
import {
  wiz, STEPS, META, stepState, defaultActive, loadProgress,
  resetForContainer, pickCount,
} from '../lib/wizardStore.js'
import StepContainer from '../components/wizard/StepContainer.vue'
import StepChecklist from '../components/wizard/StepChecklist.vue'
import StepPhotos from '../components/wizard/StepPhotos.vue'
import StepPicks from '../components/wizard/StepPicks.vue'
import StepReport from '../components/wizard/StepReport.vue'
import ImportPhotosDialog from '../components/ImportPhotosDialog.vue'

const META_LABELS = { seal_no: '封条号', inspector: 'Inspector', client_name: '客户', location: 'Location' }
const PREFILL = [['client_name', '客户'], ['inspector', 'Inspector'], ['location', 'Location']]
/* 可以带入上次取值的「不常变」字段。
 * ⚠️ 柜号 / 封条号 / 到离柜时间**绝不在内** —— 每次必变，自动带入就是替用户猜。 */

const stepContainer = ref(null)
const stepChecklist = ref(null)
const stepPhotos = ref(null)
const stepPicks = ref(null)
const stepReport = ref(null)
const clDirty = ref(0)
const recent = ref([])
const recentVals = reactive({})
const switching = ref(false)
const newVisible = ref(false)
const creating = ref(false)
const impClVisible = ref(false)
const impPhVisible = ref(false)
const impClBusy = ref(false)
const clFile = ref(null)
const nc = reactive({
  container_no: '', seal_no: '', client_name: '', inspector: '',
  location: '', arrival_at: '', departure_at: '',
})
const prefillHint = ref('')

const cid = computed(() => anchor.cid)
const active = computed(() => wiz.active)
const detail = computed(() => wiz.detail || {})
const S = computed(() => (wiz.prog ? wiz.prog.steps : {}))
const pct = computed(() => (wiz.prog ? '就绪 ' + wiz.prog.ready_pct + '%' : '未选柜'))
const missingMeta = computed(() => (S.value.container && S.value.container.meta_missing) || [])
const pickStats = computed(() =>
  (S.value.picks && S.value.picks.stats) || null)
const canGen = computed(() => S.value.checklist.row_total > 0 && S.value.photos.total > 0)
const genReason = computed(() => {
  const c = S.value.checklist.row_total, p = S.value.photos.total
  if (c === 0 && p === 0) return '先完成②导入清单、③导入照片'
  if (c === 0) return '先完成②导入清单（报告要有 Packing list）'
  if (p === 0) return '先完成③导入照片（报告⑥要有图）'
  return '还不能生成'
})

function stepCls(key) {
  const s = stepState(key)
  const state = s.blocked ? 'blocked' : (s.done ? 'done' : (wiz.active === key ? 'current' : 'todo'))
  return [state, wiz.active === key ? 'cur' : '']
}

/** 未保存改动处数（①表单 + ②表格）。 */
function dirtyCount() {
  const a = stepContainer.value ? stepContainer.value.dirtyCount : 0
  return a + (clDirty.value || 0)
}

async function confirmLeave() {
  const n = dirtyCount()
  if (!n) return true
  try {
    await ElMessageBox.confirm(
      '有未保存的修改（' + n + ' 处）。\n\n离开将丢失这些修改，确定吗？',
      '未保存的修改', { type: 'warning', confirmButtonText: '确定离开', cancelButtonText: '继续编辑' })
    return true
  } catch {
    return false
  }
}

async function goto(key) {
  if (key === wiz.active) return
  if (!(await confirmLeave())) return
  wiz.active = key
  try { localStorage.setItem('plStep', key) } catch { /* 隐私模式 */ }
  await nextTick()
}

async function reload() { await loadProgress(false) }

async function onSwitchCid(id) {
  if (id === cid.value) return
  if (!(await confirmLeave())) { switching.value = false; return }
  anchor.setCid(id)
}

/** 换柜：先等确认通过再改锚点，避免把「已取消」也写进去。 */
async function switchTo(id) {
  if (id === cid.value) return
  if (!(await confirmLeave())) return
  anchor.setCid(id)
}

/* 锚点变化 → 重置柜相关状态 + 重拉（④的编码池/检索结果/监装候选都是柜的） */
let offCid = null
onMounted(async () => {
  offCid = anchor.onChange(() => {
    resetForContainer()
    loadProgress(false)
  })
  await loadAllOptions()
  await loadProgress(false)
  /* 深链：/app/wizard?step=photos 或 localStorage 里的上次步骤 */
  const q = new URLSearchParams(location.search).get('step')
  const saved = (() => { try { return localStorage.getItem('plStep') } catch { return '' } })()
  if (q && STEPS.includes(q)) wiz.active = q
  else if (saved && STEPS.includes(saved)) wiz.active = saved
  else wiz.active = defaultActive()
  await loadProgress(false)
  loadRecent()
})

async function loadRecent() {
  try {
    const d = await api('/api/containers')
    recent.value = (d.items || []).filter((c) => c.container_no !== '_UNCATEGORIZED').slice(0, 5)
  } catch { recent.value = [] }
}

/* 建柜：预填「不常变」字段，提示只列真正填上的（说「已带入客户」而实际只带了
   客户是句假话）。取不到预填值也不能挡住建柜 —— 拿不到就按空处理。 */
watch(newVisible, async (on) => {
  if (!on) return
  let d = { last: {}, recent: {} }
  try { d = await api('/api/containers/form-defaults') } catch { /* 按空处理 */ }
  const last = d.last || {}, rec = d.recent || {}
  Object.keys(nc).forEach((k) => { nc[k] = '' })
  PREFILL.forEach(([k]) => {
    nc[k] = last[k] || ''
    if (rec[k] && rec[k].length) recentVals[k] = rec[k][0]
  })
  const filled = PREFILL.filter((f) => ((last[f[0]] || '') + '').trim())
  prefillHint.value = (d.from_container && filled.length)
    ? '已带入上次建柜（' + d.from_container + '）的 ' + filled.map((f) => f[1]).join(' / ') + '，可修改'
    : ''
})

async function createContainer() {
  const no = (nc.container_no || '').trim()
  if (!no) { ElMessage.warning('柜号不能为空'); return }
  creating.value = true
  try {
    const c = await post('/api/containers', {
      container_no: no,
      seal_no: nc.seal_no.trim() || null,
      client_name: nc.client_name.trim() || null,
      inspector: nc.inspector.trim() || null,
      location: nc.location.trim() || null,
      arrival_at: nc.arrival_at.trim() || null,
      departure_at: nc.departure_at.trim() || null,
    })
    ElMessage.success('柜已创建：' + c.container_no)
    newVisible.value = false
    await loadContainerOptions()
    anchor.setCid(c.id)          // 建完自动设为当前柜，广播给全站
  } catch (e) {
    ElMessage.error('创建失败：' + e.message)
  } finally {
    creating.value = false
  }
}

function onPickCl(e) { clFile.value = (e.target.files || [])[0] || null }

async function doImportCl() {
  if (!cid.value) { ElMessage.warning('请先选择柜'); return }
  if (!clFile.value) { ElMessage.warning('请选择 Excel 文件（.xls / .xlsx）'); return }
  impClBusy.value = true
  const fd = new FormData()
  fd.append('file', clFile.value)
  fd.append('container_id', cid.value)
  try {
    // 清单导入端点只有一个（与旧版资产页共用）：POST /api/products/import
    const r = await api('/api/products/import', { method: 'POST', body: fd })
    impClVisible.value = false
    let msg = '清单导入完成：解析 ' + r.parsed + ' 条，新增 ' + r.added
      + '，合并 ' + r.updated
      + (r.errors && r.errors.length ? '，跳过 ' + r.errors.length + ' 行（编码不合规）' : '')
    if (r.relink_error) msg += '。补关联未执行：' + r.relink_error
    else if (r.relink && r.relink.written > 0) msg += '。补关联 +' + r.relink.written + ' 条'
    ElMessage.success(msg)
    bus.emit('checklist:changed')
    loadProgress(false)
  } catch (e) {
    ElMessage.error('导入失败：' + e.message)
  } finally {
    impClBusy.value = false
  }
}

/* 回旧版对照的钥匙（保留备查，当前 UI 无调用点）：
   同 origin，localStorage（plCid / plTab / plWiz / plStep）天然共享 ——
   写好这三个键再开旧版「柜」页，旧版 main.js 启动时会 enterWizard(cid, plStep)
   直达该步（只认步**键名**，不是索引）。
   function openOld(stepKey) {
     localStorage.setItem('plTab', 'containers')
     localStorage.setItem('plWiz', '1')
     localStorage.setItem('plStep', stepKey)
     window.open('/#containers', '_blank')
   } */

async function doGen() { if (stepReport.value) await stepReport.value.gen() }
function relookup() {
  if (stepPicks.value) stepPicks.value.reload()
}

/* ③里改了照片（标记无效 / 改判分类 / 导入）→ 步骤条摘要要跟着变，
   但**不跳步**：advance 语义会把③推到④（治理还没跑就带走老板）。 */
function onPhotosChanged() { loadProgress(false) }

/* ④采用/取消选图 → 只刷步骤条「已选 N 张」摘要。 */
function onPicked() { loadProgress(false) }

/* 抽屉里关联 / 改判分类后广播 photos:changed —— 刷进度摘要，不跳步。 */
bus.on('photos:changed', () => { loadProgress(false) })

watch(cid, () => { loadRecent() })
</script>

<style scoped>
.wizard-page { max-width: 1400px; margin: 0 auto; }
.anchor-warn { margin-bottom: 10px; }
.wiz-head { display: flex; align-items: center; gap: 10px; margin-bottom: 10px; }
.pill {
  font-size: 12px; background: var(--el-fill-color); color: var(--el-text-color-secondary);
  border-radius: 10px; padding: 2px 10px;
}
/* 步骤条 */
.wstepbar { display: flex; align-items: stretch; gap: 2px; flex-wrap: wrap; }
.wstep {
  display: flex; align-items: center; gap: 6px; padding: 6px 12px;
  border-radius: 6px; cursor: pointer; font-size: 13px;
  border: 1px solid transparent;
}
.wstep:hover { background: var(--el-fill-color-light); }
.wstep.cur { border-color: var(--el-color-primary); background: var(--el-color-primary-light-9); }
.wstep.done .wn { background: var(--el-color-success); color: #fff; }
.wstep.blocked { opacity: .5; }
.wn {
  width: 18px; height: 18px; border-radius: 50%; display: inline-flex;
  align-items: center; justify-content: center; font-size: 11px;
  background: var(--el-fill-color); color: var(--el-text-color-secondary);
}
.wt { font-weight: 600; }
.ws { color: var(--el-text-color-secondary); font-size: 12px; }
.wsep { width: 14px; align-self: center; height: 1px; background: var(--el-border-color); }

.wcard { padding: 4px 2px; }
.wcard.err { border: 1px solid var(--el-color-danger); border-radius: 8px; padding: 14px; }
.wcard-h { display: flex; align-items: center; gap: 8px; font-size: 16px; }
.wnum { color: var(--el-color-primary); }
.wdesc { color: var(--el-text-color-secondary); font-size: 13px; margin: 6px 0 10px; }
.wstatus { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; margin-bottom: 12px; }
.wdetail { border-top: 1px dashed var(--el-border-color); padding-top: 12px; }
.wactions { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; margin-top: 14px;
  padding-top: 12px; border-top: 1px dashed var(--el-border-color); }
.wrecent { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; width: 100%; }
.revlink { font-size: 12px; }
.wd-h { font-weight: 600; margin-bottom: 10px; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
</style>
