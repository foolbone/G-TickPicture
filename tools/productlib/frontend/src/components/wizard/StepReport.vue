<template>
  <div class="view-read rep-page">
    <!-- ①生成设置：一行选项 + 一句「这份报告里有什么」。
         2026-10-23 老板反馈「排版有问题」——根因是宽度被 flex 收缩居中
         （见 Wizard.vue .wdetail > .view-read），这里顺带把信息分块：
         设置 / 结果 / 历史三块各自有标题，不再是一条线上散着三个控件。 -->
    <section class="blk">
      <div class="blk-h">
        <b>生成设置</b>
        <span class="faint">报告含：柜况信息 · 清单核对 · 装柜照片（按编码取图）</span>
      </div>
      <div class="gen-opts">
        <el-checkbox v-model="reverse">倒序排列（与报告第⑥章一致）</el-checkbox>
        <label class="opt">
          <span class="faint">画质</span>
          <el-select v-model="longEdge" size="small" style="width:132px">
            <el-option label="1200px（推荐）" :value="1200" />
            <el-option label="1600px" :value="1600" />
          </el-select>
        </label>
        <el-checkbox v-model="usePicks"
                     title="④选了图就用它；没选则按编码自动取一张">用④选定的照片</el-checkbox>
        <span class="spacer"></span>
        <!-- 主按钮跟着设置走：设置完就地生成，不用滚到页脚再找一次
             （原来在 wactions，历史报告一长就得往下翻，2026-10-23 重排）。 -->
        <el-button v-if="!canGen" disabled type="primary">{{ genReason }}</el-button>
        <el-button v-else type="primary" :loading="busy" :disabled="busy" @click="gen">
          {{ busy ? '生成中…' : '生成 docx' }}
        </el-button>
      </div>

      <!-- 进度反馈（2026-10-24 老板：「生成报告没有进度反馈」）。
           几百张图的柜要几十秒到几分钟，只有一个按钮转圈等于没反馈。
           done/total 是**真数字**（生成器每压缩一张图回调一次），
           total 还没算出来时用不定长条（不要假装 0% 卡住）。 -->
      <div v-if="busy || progress.error" class="rprog">
        <el-progress :percentage="pct" :stroke-width="8" :show-text="false"
                     :indeterminate="!progress.total"
                     :status="progress.error ? 'exception' : ''" />
        <div class="faint rprog-t">{{ progressText }}</div>
      </div>

      <div class="faint tips">
        生成期间可以留在本页看进度；切到别的步骤也不会中断（服务端在跑）。
      </div>
    </section>

    <!-- ②结果卡由**状态**渲染（旧版塞 DOM 会被重绘冲掉，这里天然不冲）。
         类名 gen-result 保留：检查脚本按它判断「生成成功」（别为了好看改钩子）。 -->
    <section v-if="wiz.genResult" class="blk ok gen-result">
      <div class="blk-h">
        <b>已生成 {{ wiz.genResult.container_no }}</b>
        <span class="faint">清单 {{ wiz.genResult.summary?.row_total ?? '—' }} 行 ·
          嵌入图片 {{ wiz.genResult.photos }} 张 ·
          {{ (wiz.genResult.bytes / 1048576).toFixed(1) }} MB</span>
      </div>
      <el-button size="small" type="primary" tag="a"
                 :href="wiz.genResult.download" target="_blank">下载 docx</el-button>
    </section>
    <el-alert v-else-if="genError" type="error" :closable="false" class="blk-alert"
              :title="genError" />

    <!-- ③历史报告：带表头的三列（文件名 / 大小 / 时间 / 操作），
         原来是一串裸行，长度一多就分不清哪列是什么。
         类名 rep-list 同样保留（检查脚本/截图工具按它取区块）。 -->
    <section class="blk rep-list">
      <div class="blk-h">
        <b>本柜历史报告</b>
        <span class="faint">共 {{ mine.length }} 份</span>
      </div>
      <div v-if="!wiz.reports" class="faint">读取报告…</div>
      <div v-else-if="!mine.length" class="faint">这个柜还没生成过报告。</div>
      <template v-else>
        <div class="rep-head faint">
          <span class="c-nm">文件名</span>
          <span class="c-sz">大小</span>
          <span class="c-tm">生成时间</span>
          <span class="c-op"></span>
        </div>
        <div v-for="f in mine.slice(0, 5)" :key="f.name" class="rep-row">
          <span class="c-nm" :title="f.name">{{ f.name }}</span>
          <span class="c-sz faint">{{ fmtSize(f.bytes) }}</span>
          <span class="c-tm faint">{{ (f.mtime || '').replace('T', ' ').slice(0, 16) }}</span>
          <span class="c-op">
            <el-button size="small" tag="a" :href="f.download" target="_blank">下载</el-button>
          </span>
        </div>
        <div v-if="mine.length > 5" class="faint tips">
          仅显示最近 5 份，全部见「报告档案」
        </div>
      </template>
    </section>
  </div>
</template>

<script setup>
/* StepReport.vue —— ⑤ 生成报告（不含取材）
 *
 * ⚠️ picks 新格式 {codes, trucks, conds}：**只在「真动过」时才带对应键** ——
 *   trucks: [] 是「明确一张都不要」（⑦ 留空），没动过则不带键（后端自动取）。
 *   监装照没动过但编码选了 → 只带 codes，监装照照旧自动。
 *   这套三态语义是 10-11 定的，写错会让老板的「⑦不要卡车照片」变成自动全选。
 *
 * 排版（2026-10-23 老板「⑤页面排版有问题」）：设置 / 结果 / 历史三块，
 * 每块一个标题行；宽度由 Wizard.vue 的 .wdetail > .view-read 撑满，
 * 本组件不再自己居中收缩。
 *
 * 进度（2026-10-24 老板「生成报告没有进度反馈」）：生成改成服务端任务，
 * 这里 POST 启动 + 每秒轮询 /api/report/loading-status，进度是真数字。
 */
import { ref, reactive, computed, watch, onMounted, onBeforeUnmount } from 'vue'
import { ElMessage } from 'element-plus'
import { post } from '../../api.js'
import { wiz, pickCount, supTouched, loadReports } from '../../lib/wizardStore.js'

const props = defineProps({
  cid: { type: String, required: true },
  containerNo: { type: String, default: '' },
  /* 能不能生成由 Wizard 按后端 progress 派生（清单行数 + 照片数），
     这里只负责渲染 —— 两套判定必然漂，所以从外面传进来。 */
  canGen: { type: Boolean, default: false },
  genReason: { type: String, default: '' },
})
const emit = defineEmits(['generated'])

const reverse = ref(true)
const longEdge = ref(1200)
const usePicks = ref(true)
const genError = ref('')
const busy = ref(false)
const progress = reactive({ running: false, phase: '', done: 0, total: 0,
                            error: '', elapsed: 0 })
let timer = null

const fmtSize = (b) => (b >= 1048576 ? (b / 1048576).toFixed(1) + ' MB'
  : Math.max(1, Math.round(b / 1024)) + ' KB')

const pct = computed(() => {
  if (progress.error) return 100
  if (!progress.total) return 0
  return Math.min(99, Math.round((progress.done / progress.total) * 100))
})
const progressText = computed(() => {
  if (progress.error) return progress.error
  const parts = [progress.phase || '生成中…']
  if (progress.total) parts.push('照片 ' + progress.done + ' / ' + progress.total)
  else if (progress.done) parts.push('已处理 ' + progress.done + ' 张')
  if (progress.elapsed) parts.push('用时 ' + progress.elapsed + ' 秒')
  return parts.join(' · ')
})

const mine = computed(() => {
  if (!wiz.reports) return []
  return (wiz.reports.items || []).filter((f) => f.container_no === props.containerNo)
})

function stopPoll() {
  if (timer) { clearInterval(timer); timer = null }
}

/** 读进度（**静默**）：旧后端没有这个端点，404 不能弹「HTTP 404」吓人。
 *  用原生 fetch 而不是 api()，就是为了不进统一的错误弹窗。 */
async function fetchStatus() {
  try {
    const r = await fetch('/api/report/loading-status', { cache: 'no-store' })
    if (!r.ok) return null
    return await r.json()
  } catch {
    return null
  }
}

/** 轮询进度；完成/失败都收口（busy 必须复位，否则按钮永远转圈）。 */
let epoch = 0
let taskId = ''
async function tick() {
  const current = epoch
  const s = await fetchStatus()
  if (current !== epoch || !busy.value) return
  if (s && (s.cid !== props.cid || (taskId && taskId !== s.task_id))) {
    stopPoll()
    busy.value = false
    genError.value = '任务已切换，请查看本柜报告档案'
    wiz.reports = null
    return
  }
  if (!s) {                       // 旧后端 / 接口不可用：直接收口，别转个没完
    stopPoll()
    busy.value = false
    return
  }
  Object.assign(progress, s)
  if (s.running) return
  stopPoll()
  busy.value = false
  if (s.error) {
    genError.value = s.error
    ElMessage.error(s.error)
    return
  }
  if (s.result) {
    wiz.genResult = s.result
    wiz.reports = null          // 让本柜历史重新拉，否则看不到刚生成的这份
    genError.value = ''
    ElMessage.success('装柜报告已生成（' + s.result.photos + ' 图）')
    emit('generated')
  }
}

async function gen() {
  if (busy.value || !props.canGen) return
  genError.value = ''
  const current = ++epoch
  const sup = supTouched()
  const picks = (usePicks.value && (pickCount() || sup))
    ? Object.assign(
      pickCount() ? { codes: { ...wiz.picks } } : {},
      sup ? { trucks: wiz.trucks.slice(), conds: { ...wiz.conds } } : {})
    : null
  busy.value = true
  Object.assign(progress, { running: true, phase: '准备…', done: 0, total: 0,
                            error: '', elapsed: 0 })
  try {
    const r = await post('/api/report/loading-docx', {
      container_id: props.cid,
      reverse: reverse.value,
      long_edge: longEdge.value || 1200,
      picks: picks || undefined,
      async: true,          // 新前端要进度：起后台任务 + 轮询；旧版页面不传=同步
    })
    if (current !== epoch) return
    taskId = r?.task_id || ''
    if (r && r.started === false) {
      busy.value = false
      genError.value = r.reason || '无法启动'
      ElMessage.error(genError.value)
      return
    }
    if (!r || !r.started) {
      /* 旧后端（没有异步任务）：POST 会同步等到生成完、直接回结果。
         这里就地收口，不启动轮询（轮询那个端点旧版是 404）。 */
      busy.value = false
      if (r && r.photos !== undefined) {
        wiz.genResult = r
        wiz.reports = null
        genError.value = ''
        ElMessage.success('装柜报告已生成（' + r.photos + ' 图）')
        emit('generated')
      }
      return
    }
    stopPoll()
    timer = setInterval(tick, 1000)
    tick()
  } catch (e) {
    if (current !== epoch) return
    busy.value = false
    genError.value = '生成失败：' + e.message
    ElMessage.error(genError.value)
  }
}

defineExpose({ gen })
watch(() => props.cid, () => {
  epoch++
  stopPoll()
  busy.value = false
  taskId = ''
  progress.error = genError.value = ''
})

/* 进来时如果服务端有一份正在跑，接上进度（切步骤/刷新都不丢反馈） */
onMounted(async () => {
  const current = epoch
  if (!wiz.reports) loadReports()
  const s = await fetchStatus()
  if (current === epoch && s?.running && s.cid === props.cid) {
    taskId = s.task_id || ''
    Object.assign(progress, s)
    busy.value = true
    stopPoll()
    timer = setInterval(tick, 1000)
  }
})
onBeforeUnmount(() => { epoch++; stopPoll() })
</script>

<style scoped>
.rep-page { display: flex; flex-direction: column; gap: 12px; }

/* 每块一张白底卡：标题行 + 内容，块之间 12px，扫一眼就知道有几件事 */
.blk { border: 1px solid var(--el-border-color-lighter); border-radius: 8px;
  padding: 10px 14px 12px; background: #fff; }
.blk.ok { border-color: var(--el-color-success-light-5);
  background: var(--el-color-success-light-9); }
.blk-h { display: flex; align-items: baseline; gap: 10px; flex-wrap: wrap;
  margin-bottom: 8px; }
.blk-h b { font-size: 14px; }
.blk-h .faint { font-size: 12px; }
.blk-alert { margin: 0; }

.gen-opts { display: flex; align-items: center; gap: 18px; flex-wrap: wrap; }
.opt { display: inline-flex; align-items: center; gap: 6px; }
.gen-opts .spacer { flex: 1; min-width: 12px; }
.tips { margin-top: 8px; line-height: 1.7; }

/* 进度块：条 + 一行文案，别抢设置的视觉重心 */
.rprog { margin-top: 10px; }
.rprog-t { margin-top: 4px; }

/* 历史报告：三列定宽 + 文件名自适应，表头与行用同一套 grid（列不会错位） */
.rep-head, .rep-row {
  display: grid; grid-template-columns: 1fr 88px 128px 72px;
  align-items: center; gap: 10px; padding: 4px 0;
}
.rep-head { border-bottom: 1px solid var(--el-border-color-lighter);
  padding-bottom: 6px; margin-bottom: 2px; }
.rep-row + .rep-row { border-top: 1px dashed var(--el-border-color-lighter); }
.c-nm { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  font-family: ui-monospace, Menlo, Consolas, monospace; font-size: 12.5px; }
.c-sz, .c-tm { text-align: right; }
.c-op { text-align: right; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
</style>
