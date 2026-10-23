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
        <el-button v-else type="primary" :loading="busy" @click="gen">生成 docx</el-button>
      </div>
      <div class="faint tips">
        生成为 Word（.docx）：点了「生成 docx」才开始跑，几十秒到几分钟（看照片张数）。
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
 */
import { ref, computed, watch, onMounted } from 'vue'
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

const fmtSize = (b) => (b >= 1048576 ? (b / 1048576).toFixed(1) + ' MB'
  : Math.max(1, Math.round(b / 1024)) + ' KB')

const mine = computed(() => {
  if (!wiz.reports) return []
  return (wiz.reports.items || []).filter((f) => f.container_no === props.containerNo)
})

onMounted(() => { if (!wiz.reports) loadReports() })

async function gen() {
  if (busy.value || !props.canGen) return
  genError.value = ''
  busy.value = true
  const sup = supTouched()
  const picks = (usePicks.value && (pickCount() || sup))
    ? Object.assign(
      pickCount() ? { codes: { ...wiz.picks } } : {},
      sup ? { trucks: wiz.trucks.slice(), conds: { ...wiz.conds } } : {})
    : null
  try {
    const r = await post('/api/report/loading-docx', {
      container_id: props.cid,
      reverse: reverse.value,
      long_edge: longEdge.value || 1200,
      picks: picks || undefined,
    })
    wiz.genResult = r
    wiz.reports = null          // 让本柜历史重新拉，否则看不到刚生成的这份
    ElMessage.success('装柜报告已生成（' + r.photos + ' 图）')
    emit('generated')
  } catch (e) {
    genError.value = '生成失败：' + e.message
    ElMessage.error(genError.value)
  } finally {
    busy.value = false
  }
}

defineExpose({ gen })
watch(() => props.cid, () => { genError.value = '' })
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
