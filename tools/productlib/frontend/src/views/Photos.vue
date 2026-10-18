<template>
  <div class="photos-page">
    <!-- 标题行：导入照片是「写」，治理在柜作业③ -->
    <el-card shadow="never" class="head-card">
      <div class="phead">
        <h2>照片库<span class="sub">按柜 / 批次浏览与打标；导入与治理在「柜作业③」</span></h2>
        <span class="spacer"></span>
        <el-button size="small" @click="importVisible = true">＋ 导入照片</el-button>
        <el-button size="small" text @click="introOpen = !introOpen">
          {{ introOpen ? '收起 ▴' : '说明 ▾' }}
        </el-button>
      </div>
      <div v-if="introOpen" class="faint intro">
        导入时自动识别两种格式：① 标准采集格式 <code>.../预检/{箱号}/照片.jpg</code>
        → 记录箱号、按照片目录分批次；② 普通照片目录 → 整目录一个批次。
        两者都做 MD5 去重、按 EXIF 时间分组。
        <br /><b>柜号一律以「当前柜」为准</b>（在「柜作业」右上角切换），照片目录叫什么名字不影响归属
        （程序不会拿目录名当柜号，也不会自动建柜）。
      </div>
    </el-card>

    <!-- 左树右图：树与网格必须在同一 flex 容器里 -->
    <div class="prow">
      <el-card shadow="never" class="tree-card">
        <PhotoTree @change="reload" />
      </el-card>

      <div class="pmain">
        <el-card shadow="never">
          <template #header>
            <div class="toolbar">
              <el-select v-model="filters.container_id" placeholder="全部柜" clearable
                         style="width:160px" @change="reload">
                <el-option v-for="c in opts.containers" :key="c.id"
                           :label="c.container_no" :value="c.id" />
              </el-select>
              <el-select v-model="filters.batch" placeholder="全部批次" clearable
                         style="width:230px" @change="reload">
                <el-option v-for="b in opts.batches" :key="b.id" :value="b.id"
                           :label="(b.container_no ? '【' + b.container_no + '】' : '') + (b.name || b.id) + '（' + b.unique + '）'" />
              </el-select>
              <el-select v-model="filters.state" placeholder="全部状态" clearable
                         style="width:130px" @change="reload">
                <el-option label="待治理" value="pending" />
                <el-option label="已治理" value="done" />
                <el-option label="已跳过（场景照）" value="skipped" />
                <el-option label="失败" value="failed" />
              </el-select>
              <el-select v-model="filters.invalid" style="width:130px" @change="reload">
                <el-option label="排除无效" value="hide" />
                <el-option label="仅看无效" value="only" />
                <el-option label="含无效全部" value="all" />
              </el-select>
              <el-checkbox v-model="unlinkedBox" @change="reload">只看待关联</el-checkbox>
              <el-select v-model="filters.todo" placeholder="全部待办" clearable
                         style="width:140px" @change="reload">
                <el-option label="待确认关联" value="cand" />
                <el-option label="新产品确认" value="newprod" />
              </el-select>
              <el-input v-model="filters.q" placeholder="搜编码 / 描述 / 文件名" clearable
                        style="width:220px" @keyup.enter="reload" @clear="reload" />
              <el-button @click="reload">筛选</el-button>
              <span class="spacer"></span>
              <span class="faint">{{ totalText }}</span>
              <el-button size="small" :type="sel.on ? 'primary' : 'default'" @click="toggleSelMode">
                {{ sel.on ? '退出选择' : '批量选择' }}</el-button>
              <el-radio-group v-model="view" size="small">
                <el-radio-button label="compact">紧凑</el-radio-button>
                <el-radio-button label="full">详情</el-radio-button>
                <el-radio-button label="group">分组</el-radio-button>
                <el-radio-button label="link">关联</el-radio-button>
              </el-radio-group>
            </div>
            <!-- 关联视图才用五档选项卡（其余三档是排版差异）；徽章数字取自后端 COUNT -->
            <el-tabs v-if="view === 'link'" v-model="tab" class="ptabs"
                     @tab-change="onTabChange">
              <el-tab-pane v-for="t in TABS" :key="t.key" :name="t.key || 'all'">
                <template #label>
                  <el-tooltip v-if="t.hint" :content="t.hint" placement="top">
                    <span class="tab-label">
                      {{ t.label }}
                      <el-badge v-if="counts[t.key || 'all'] != null"
                                :value="counts[t.key || 'all']"
                                :type="counts[t.key || 'all'] ? 'primary' : 'info'" />
                      <span v-else class="faint">—</span>
                    </span>
                  </el-tooltip>
                  <span v-else class="tab-label">
                    {{ t.label }}
                    <el-badge v-if="counts[t.key || 'all'] != null"
                              :value="counts[t.key || 'all']"
                              :type="counts[t.key || 'all'] ? 'primary' : 'info'" />
                    <span v-else class="faint">—</span>
                  </span>
                </template>
              </el-tab-pane>
            </el-tabs>
          </template>
        </el-card>

        <!-- 网格 / 分组 -->
        <div v-loading="loading" class="grid-body">
          <template v-if="view !== 'group'">
            <div class="shot-grid" :class="{ compact: view === 'compact' }">
              <PhotoCard v-for="p in items" :key="p.id" :photo="p"
                        :selected="selOn && selHas(p.id)" :flags="flags[p.id] || []"
                        :prev-taken="prevTaken(p.id)" :compact="view === 'compact'"
                        @click="onCardClick" />
            </div>
          </template>
          <template v-else>
            <el-collapse v-model="openGroups">
              <el-collapse-item v-for="g in groups" :key="g.key" :name="g.key">
                <template #title>
                  <div class="ghead">
                    <img class="gcover" :src="g.cover_thumb" alt="" />
                    <div class="ginfo">
                      <div class="gtitle">
                        <span class="gcount">{{ g.count }} 张</span>
                        <span class="gtime">{{ groupTime(g) }}</span>
                      </div>
                      <div class="gsum">
                        <el-tag v-for="(n, k) in g.kinds" :key="k" size="small"
                                :class="kindCls(k)">{{ kindName(k) }}{{ n > 1 ? '×' + n : '' }}</el-tag>
                        <el-tag v-for="c in (g.codes || []).slice(0, 4)" :key="c" size="small" effect="plain">{{ c }}</el-tag>
                        <span v-if="(g.codes || []).length > 4" class="faint">+{{ g.codes.length - 4 }}</span>
                        <el-tag v-for="c in (g.linked_codes || []).slice(0, 3)" :key="'l' + c" size="small" type="success">已关联 {{ c }}</el-tag>
                      </div>
                    </div>
                  </div>
                </template>
                <div class="shot-grid compact">
                  <PhotoCard v-for="(p, i) in g.photos" :key="p.id" :photo="p"
                            :selected="selOn && selHas(p.id)" :flags="flags[p.id] || []"
                            :prev-taken="i ? g.photos[i - 1].taken_at : ''" compact
                            @click="onCardClick" />
                </div>
              </el-collapse-item>
            </el-collapse>
          </template>

          <el-empty v-if="!loading && !items.length && !groups.length"
                    description="没有符合条件的照片 —— 在左侧树里换个用途 / 分类，或放宽上面的筛选再试" />
        </div>

        <div class="more-row">
          <el-button v-if="shown < totalCount" :loading="loading" @click="loadMore">加载更多</el-button>
          <span v-else-if="shown" class="faint">已显示全部 {{ shown }} 张</span>
        </div>
      </div>
    </div>

    <!-- 批量选择操作条：只在选择模式出现 -->
    <div v-if="sel.on" class="selbar">
      <span class="faint">已选 <b>{{ selN }}</b> 张</span>
      <el-button size="small" @click="bulkInvalid(1)">标记无效</el-button>
      <el-button size="small" text @click="bulkInvalid(0)">取消无效</el-button>
      <el-button size="small" @click="bulkIgnore(1)">本次忽略</el-button>
      <el-button size="small" text @click="bulkIgnore(0)">恢复忽略</el-button>
      <el-select v-model="bulkKind" size="small" placeholder="改判分类…" style="width:160px">
        <el-option v-for="k in KIND_KEYS" :key="k" :label="KIND_LABELS[k]" :value="k" />
      </el-select>
      <el-button size="small" type="primary" :disabled="!bulkKind" @click="applyKind">应用改判</el-button>
      <el-button size="small" @click="selectAllFiltered">全选筛选结果</el-button>
      <el-button size="small" text @click="selClear()">清除已选</el-button>
      <span class="spacer"></span>
      <el-button size="small" @click="selSetMode(false)">退出选择</el-button>
    </div>

    <!-- 照片详情抽屉 -->
    <PhotoDrawer v-if="drawerPid" :pid="drawerPid" :list="drawerList"
                 @close="drawerPid = ''" @step="drawerStep" @goto="openDrawer" />

    <!-- 导入照片 -->
    <el-dialog v-model="importVisible" title="导入照片" width="580px">
      <p class="faint">
        将导入到<b>当前所选柜</b>。支持标准采集格式 <code>.../预检/{箱号}/照片.jpg</code>；
        <b>柜号以这里选的柜为准</b>，目录名不影响归属，程序不会自动建柜。
      </p>
      <el-form label-width="80px">
        <el-form-item label="柜">
          <el-select v-model="importCid" placeholder="先选柜" style="width:100%" filterable>
            <el-option v-for="c in opts.containers" :key="c.id" :label="c.container_no" :value="c.id" />
          </el-select>
        </el-form-item>
        <el-form-item label="目录">
          <el-input v-model="importFolder" placeholder="本机照片目录，如 D:/预检图片" />
        </el-form-item>
        <el-form-item label="或上传">
          <input type="file" multiple accept="image/*" @change="onPickFiles" />
        </el-form-item>
      </el-form>
      <template #footer>
        <el-button @click="importVisible = false">取消</el-button>
        <el-button type="primary" :loading="importing" @click="doImport">导入</el-button>
      </template>
    </el-dialog>
  </div>
</template>

<script setup>
/* Photos.vue —— 照片库页（对应旧版 photos.js + phototree.js + selbatch.js）
 *
 * 四种视图：
 *   紧凑 compact —— 只缩略图 + 分类角标（info 靠 hover 浮出）
 *   详情 full   —— 文件名 / 时间 / 大小常显
 *   分组 group  —— 同货品连拍聚成一组，点开看整组
 *   关联 link   —— 五档选项卡（全部/已关联/待关联/已忽略/无效图片）
 *
 * 🔴 两条铁律照搬旧版：
 *   ① **数字同源**：徽章（/api/photos/linkstate）与列表（/api/photos）传同一份
 *      filters；徽章请求**不阻塞网格**（冷算要扫全库候选，曾让首屏白等 4 秒），
 *      徽章没回来先显示「—」，不许渲染成 0。
 *   ② **请求序列守卫**：连续触发两次加载时两个响应都在飞，谁新谁赢 ——
 *      旧响应会把新结果盖掉（旧版事故：标记无效后列表卡在旧状态）。
 *
 * ⚠️ 五档的「待确认 / 新产品」角标不在列表请求里（冷缓存 6.6s），
 *    渲染后异步补 /api/photo-flags；没到之前不显示（不显示 ≠ 没有）。 */
import { ref, computed, onMounted, watch, nextTick } from 'vue'
import { ElMessage } from 'element-plus'
import { api, post } from '../api.js'
import {
  filters, opts, sel, bus, anchor,
  loadAllOptions, selIds, selSize, selHas, selToggle, selAddIds, selClear, selSetMode,
} from '../lib/photosStore.js'
import { qs, KIND_LABELS, KIND_KEYS, kindName, kindCls, fmtTaken, fmtGap, diffSec } from '../lib/core.js'
import PhotoCard from '../components/PhotoCard.vue'
import PhotoTree from '../components/PhotoTree.vue'
import PhotoDrawer from '../components/PhotoDrawer.vue'

/* 五档（照片库口径）。⚠️ 待确认/新产品是「待关联」的子集，加起来 ≠ 全部，正常。 */
const TABS = [
  { key: '', label: '全部' },
  { key: 'linked', label: '已关联' },
  { key: 'unlinked', label: '待关联', hint: '产品图片（有编码/无编码）还没关联到任何产品；包装/清单/场景等非产品照不进此列' },
  { key: 'ignored', label: '已忽略', hint: '本次忽略的照片 —— 新产品暂不入库、退出关联队列；可在这里恢复' },
  { key: 'invalid', label: '无效图片', hint: '已标记无效的照片 —— 默认退出各工作队列，可在这里查看与撤销' },
]
const PAGE = 60
const GROUP_PAGE = 30

const items = ref([])
const groups = ref([])
const totalCount = ref(0)
const loading = ref(false)
const flags = ref({})
const counts = ref({})
const view = ref('full')
const tab = ref('')
const openGroups = ref([])
const drawerPid = ref('')
const drawerList = ref([])
const introOpen = ref(false)
const importVisible = ref(false)
const importing = ref(false)
const importCid = ref(anchor.cid)
const importFolder = ref('')
const pickedFiles = ref([])
const bulkKind = ref('')
const seq = ref(0)
const off = ref(0)

try { view.value = localStorage.getItem('shotView') || 'full' } catch { view.value = 'full' }
watch(view, (v) => {
  try { localStorage.setItem('shotView', v) } catch { /* 隐私模式 */ }
  /* 换视图要重拉：分组视图打的是 /api/photos/groups（与网格不同接口），
   * 关联视图还要重置档位。不重拉的话切到分组会是一片空白。 */
  tab.value = ''
  items.value = []
  groups.value = []
  load(true)
})

const unlinkedBox = computed({
  get: () => !!filters.unlinked,
  set: (v) => { filters.unlinked = v ? 1 : 0 },
})
const shown = computed(() => (view.value === 'group' ? groups.value.length : items.value.length))
const totalText = computed(() => {
  const n = counts.value.all
  if (n == null) return '共 … 张'
  return '共 ' + n + ' 张'
})
const selN = computed(() => { sel.version; return selSize() })
const selOn = computed(() => sel.on)

/** 公共筛选参数（视图/选项卡无关，一份）。 */
function baseQs() {
  return {
    state: filters.state, kind: filters.kind, batch: filters.batch,
    usage: filters.usage, invalid: filters.invalid,
    unlinked: filters.unlinked, todo: filters.todo, q: filters.q,
    container_id: filters.container_id,
  }
}

/* 关联视图的档位参数：无效/已忽略档把「排除」翻成「只看」。 */
function tabQs() {
  const p = Object.assign({}, baseQs(), { flag: tab.value, limit: PAGE, offset: off.value })
  if (tab.value === 'invalid') p.invalid = 'only'
  if (tab.value === 'ignored') p.ignored = 'only'
  return p
}

/** 徽章：不阻塞网格（冷算曾让首屏白等 4 秒）。 */
async function loadCounts(mySeq) {
  try {
    const d = await api('/api/photos/linkstate?' + qs(Object.assign({ pending: 0 }, baseQs())))
    if (mySeq !== seq.value) return          // 已有更新的请求，旧响应丢弃
    counts.value = d || {}
  } catch { /* 徽章失败就不显示，别影响照片本身 */ }
}

/* 角标要看哪些照片：分组视图下 items 为空，要看组内照片。 */
function flagIds() {
  if (view.value !== 'group') return items.value.map((p) => p.id)
  return groups.value.flatMap((g) => (g.photos || []).map((p) => p.id))
}

async function load(reset) {
  const mySeq = ++seq.value
  if (reset) off.value = 0
  loading.value = true
  /* ① 徽章与网格并行，徽章只重排选项卡 */
  const pCounts = loadCounts(mySeq)
  let d
  try {
    const path = view.value === 'group' ? '/api/photos/groups' : '/api/photos'
    const params = view.value === 'link' ? tabQs()
      : Object.assign({}, baseQs(), {
        limit: view.value === 'group' ? GROUP_PAGE : PAGE, offset: off.value,
      })
    d = await api(path + '?' + qs(params))
  } catch (e) {
    if (mySeq === seq.value) ElMessage.error('读取失败：' + e.message)
    loading.value = false
    return
  }
  if (mySeq !== seq.value) return          // 已有更新的请求，这份旧响应丢弃
  const incoming = d.items || []
  if (view.value === 'group') {
    groups.value = reset ? incoming : groups.value.concat(incoming)
    openGroups.value = reset ? incoming.slice(0, 3).map((g) => g.key) : openGroups.value
  } else {
    items.value = reset ? incoming : items.value.concat(incoming)
    off.value += incoming.length
  }
  totalCount.value = d.total || 0
  loading.value = false
  await nextTick()
  loadFlags()
  await pCounts
}

function loadFlags() {
  const ids = flagIds()
  if (!ids.length) return
  const run = () => {
    api('/api/photo-flags?ids=' + ids.join(',')).then((d) => {
      const tags = Object.entries(d || {})
      if (!tags.length) return
      flags.value = Object.fromEntries(tags.map(([pid, tl]) => [pid, (tl || [])]))
    }).catch(() => { /* 角标失败不画 */ })
  }
  if (typeof requestIdleCallback === 'function') requestIdleCallback(run, { timeout: 2500 })
  else setTimeout(run, 1200)
}

function reload() { load(true) }
function loadMore() {
  off.value += view.value === 'group' ? GROUP_PAGE : PAGE
  load(false)
}
function onTabChange() { off.value = 0; items.value = []; groups.value = []; load(true) }

/** 相邻间隔：网格按 taken_at 排序，用上一张的时间。 */
function prevTaken(id) {
  const i = items.value.findIndex((p) => String(p.id) === String(id))
  return i > 0 ? items.value[i - 1].taken_at : ''
}

function groupTime(g) {
  const f1 = g.taken_from ? fmtTaken(g.taken_from) : ''
  const f2 = g.taken_to ? fmtTaken(g.taken_to) : ''
  if (!f1 && !f2) return ''
  if (f1 === f2) return f1
  const span = (g.taken_from && g.taken_to)
    ? fmtGap(diffSec(g.taken_from, g.taken_to)).replace(/^\+/, '') : ''
  return f1 + ' ~ ' + f2 + (span ? '（跨 ' + span + '）' : '')
}

/* ── 点击：选择模式 = 勾选；否则开详情 ── */
function onCardClick(id) {
  if (sel.on) { selToggle(String(id)); return }
  openDrawer(String(id))
}
function openDrawer(pid) {
  drawerList.value = flagIds()
  drawerPid.value = pid
}
function drawerStep(d) {
  const i = drawerList.value.indexOf(drawerPid.value)
  const n = drawerList.value[i + d]
  if (n) drawerPid.value = n
}

function toggleSelMode() { selSetMode(!sel.on) }

async function selectAllFiltered() {
  /* 全选当前筛选条件下的全部（跨页、含未加载的）—— 口径 = 筛选 + 当前档 */
  const params = Object.assign({}, baseQs(), { flag: tab.value, limit: 5000, offset: 0 })
  if (tab.value === 'invalid') params.invalid = 'only'
  if (tab.value === 'ignored') params.ignored = 'only'
  loading.value = true
  let d
  try {
    d = await api('/api/photos?' + qs(params))
  } catch (e) {
    loading.value = false
    ElMessage.error('读取失败：' + e.message)
    return
  }
  loading.value = false
  const ids = (d.items || []).map((x) => String(x.id))
  if (!ids.length) { ElMessage.warning('当前筛选条件下没有照片'); return }
  selAddIds(ids)
  ElMessage.success('已选中当前筛选结果 ' + ids.length + ' 张（含未加载的页）')
}

async function afterBulk() {
  selClear()
  bulkKind.value = ''
  reload()
  bus.emit('stats:changed')
}

async function bulkInvalid(flag) {
  if (!selSize()) { ElMessage.warning('先勾选照片'); return }
  try {
    const r = await post('/api/photos/invalid', { photo_ids: selIds(), invalid: flag, by: 'web' })
    ElMessage.success((flag ? '已标记 ' : '已取消 ') + r.updated + ' 张无效照片')
    await afterBulk()
  } catch (e) { ElMessage.error('操作失败：' + e.message) }
}

async function bulkIgnore(flag) {
  if (!selSize()) { ElMessage.warning('先勾选照片'); return }
  try {
    const r = await post('/api/photos/ignore', { photo_ids: selIds(), ignored: flag, by: 'web' })
    ElMessage.success((flag ? '已忽略 ' : '已恢复 ') + r.updated + ' 张照片')
    await afterBulk()
  } catch (e) { ElMessage.error('操作失败：' + e.message) }
}

async function applyKind() {
  if (!bulkKind.value) { ElMessage.warning('先选要改成哪个分类'); return }
  if (!selSize()) { ElMessage.warning('先勾选照片'); return }
  try {
    const r = await post('/api/photos/kind', { photo_ids: selIds(), kind: bulkKind.value })
    ElMessage.success('已把 ' + r.updated + ' 张改判为「' + kindName(bulkKind.value) + '」')
    await afterBulk()
  } catch (e) { ElMessage.error('改判失败：' + e.message) }
}

/* ── 导入照片 ── */
function onPickFiles(e) { pickedFiles.value = Array.from(e.target.files || []) }
async function doImport() {
  const cid = importCid.value || anchor.cid
  if (!cid) { ElMessage.warning('请先选择柜'); return }
  const folder = importFolder.value.trim()
  if (!folder && !pickedFiles.value.length) { ElMessage.warning('请填目录，或选择要上传的文件'); return }
  importing.value = true
  try {
    if (folder) {
      const r = await post('/api/photos/import-auto', { folder, container_id: cid })
      if (r.mode === 'standard') {
        const where = r.container_no ? '已挂到柜【' + r.container_no + '】' : ''
        const mis = (r.dir_mismatch || []).length
          ? '。注意：照片目录名 ' + r.dir_mismatch.join('、') + ' 与所选柜号不同，柜号以你选的那个为准' : ''
        ElMessage.success('标准采集格式：新增 ' + r.added + ' 张，跳过 ' + r.skipped + '。' + where + mis)
      } else if (r.all_duplicate) {
        ElMessage.warning('全部 ' + r.skipped + ' 张照片均已存在，未创建新批次')
      } else {
        ElMessage.success('导入完成：新增 ' + r.added + ' 张，重复跳过 ' + r.skipped)
      }
    } else {
      const fd = new FormData()
      pickedFiles.value.forEach((f) => fd.append('files', f))
      fd.append('container_id', cid)
      const r = await api('/api/photos/upload', { method: 'POST', body: fd })
      ElMessage.success('上传完成：落盘 ' + r.saved + '，新增 ' + r.added + '，重复跳过 ' + r.skipped)
    }
    importVisible.value = false
    importFolder.value = ''
    pickedFiles.value = []
    await loadAllOptions()
    reload()
    bus.emit('stats:changed')
  } catch (e) {
    ElMessage.error('导入失败：' + e.message)
  } finally {
    importing.value = false
  }
}

/* 抽屉里改判/关联/忽略后：列表 + 树 + 徽章统一重算（数字同源）。
 * ⚠️ 不发 wizard:refresh —— 它带 advance 语义，会把柜作业③推到④（旧版教训）。 */
bus.on('photos:changed', () => { reload() })

onMounted(async () => {
  await loadAllOptions()
  await load(true)
})
</script>

<style scoped>
.photos-page { display: flex; flex-direction: column; gap: 12px; }
.head-card :deep(.el-card__body) { padding: 12px 16px; }
.phead { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.phead h2 { margin: 0; font-size: 17px; }
.phead .sub { margin-left: 10px; font-size: 12px; font-weight: normal;
  color: var(--el-text-color-secondary); }
.phead .spacer { flex: 1; }
.intro { margin-top: 8px; font-size: 12px; line-height: 1.7; }
.prow { display: flex; gap: 12px; align-items: flex-start; }
.tree-card { flex: 0 0 210px; }
.pmain { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 10px; }
.toolbar { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
.toolbar .spacer { flex: 1; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
.grid-body { min-height: 200px; }
.shot-grid {
  display: grid; grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); gap: 10px;
}
.shot-grid.compact { grid-template-columns: repeat(auto-fill, minmax(104px, 1fr)); }
.more-row { padding: 10px 0 30px; text-align: center; }
.ptabs { margin-top: 8px; }
.ptabs :deep(.el-tabs__header) { margin-bottom: 0; }
.tab-label { display: inline-flex; align-items: center; gap: 6px; }
.ghead { display: flex; align-items: center; gap: 10px; }
.gcover { width: 56px; height: 56px; object-fit: cover; border-radius: 4px; }
.ginfo { flex: 1; min-width: 0; }
.gtitle { display: flex; gap: 10px; align-items: baseline; }
.gcount { font-weight: 600; }
.gtime { font-size: 12px; color: var(--el-text-color-secondary); }
.gsum { display: flex; gap: 4px; flex-wrap: wrap; margin-top: 2px; }

/* 批量选择操作条 */
.selbar {
  position: fixed; left: 216px; right: 16px; bottom: 12px; z-index: 100;
  display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
  padding: 8px 12px; border-radius: 8px;
  background: var(--el-bg-color-overlay); border: 1px solid var(--el-border-color);
  box-shadow: 0 -2px 10px rgba(0, 0, 0, .08);
}
.selbar .spacer { flex: 1; }
</style>
