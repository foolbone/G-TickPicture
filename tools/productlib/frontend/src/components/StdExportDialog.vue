<template>
  <!-- 导出标准库（2026-10-23 设计审查 4.4）：
       这块原来是「设置页」的第②张卡 —— 但它不是系统配置，而是**产品库资产的
       交付动作**（把已确认产品的照片按命名规范复制到标准产品库目录）。
       迁到产品库顶栏，跟它真正属于的资产放在一起。 -->
  <el-dialog :model-value="modelValue" title="导出标准库" width="620px"
             :close-on-click-modal="false"
             @update:model-value="(v) => emit('update:modelValue', v)"
             @open="onOpen">
    <div class="row">
      <el-input v-model="dir" placeholder="落盘目录" />
      <el-button @click="pickOpen = true">选择目录</el-button>
      <el-button type="primary" :loading="exporting" @click="exportStd">立即落盘</el-button>
    </div>
    <div class="msg faint">
      <template v-if="msg">
        已落盘 <b>{{ msg.products }}</b> 个产品 / <b>{{ msg.photos }}</b> 张照片 →
        <b>{{ msg.dir }}</b>
        <template v-if="msg.missing">（{{ msg.missing }} 张源文件缺失已跳过）</template>
      </template>
    </div>
    <div class="tip faint">
      每次治理完成后系统自动把已确认产品的照片复制到上方目录，命名
      {产品编码}_{标识卡|产品|包装}[_n].jpg，并附 standard_index.csv 对照表。
      做过标准图的产品导出标准图。目录记在本机（换浏览器不丢）。
    </div>
    <DirPicker :model-value="pickOpen" @update:model-value="pickOpen = $event"
               @pick="onPicked" />
  </el-dialog>
</template>

<script setup>
/* 目录存 localStorage：这是**本机**偏好（每台机器盘符不一样），不是业务数据 */
import { ref } from 'vue'
import { ElMessage } from 'element-plus'
import { post } from '../api.js'
import DirPicker from './DirPicker.vue'

const STD_EXP_DEFAULT = 'D:\\G-TickPicture\\标准产品库'
const emit = defineEmits(['update:modelValue'])

const dir = ref('')
const msg = ref(null)
const exporting = ref(false)
const pickOpen = ref(false)

function loadDir() {
  try { return localStorage.getItem('stdExpDir') || STD_EXP_DEFAULT } catch { return STD_EXP_DEFAULT }
}
function saveDir() {
  try { localStorage.setItem('stdExpDir', dir.value) } catch { /* 隐私模式 */ }
}
function onOpen() { dir.value = loadDir() }
function onPicked(p) { dir.value = p; saveDir() }

async function exportStd() {
  const d = (dir.value || '').trim()
  if (!d) { ElMessage.warning('先填落盘目录'); return }
  saveDir()
  exporting.value = true
  try {
    const r = await post('/api/export/standard', { dir: d })
    msg.value = r
    ElMessage.success('落盘完成：' + r.photos + ' 张照片')
  } catch (e) {
    ElMessage.error('落盘失败：' + e.message)
  } finally { exporting.value = false }
}
</script>

<style scoped>
.row { display: flex; gap: 8px; align-items: center; }
.msg { margin-top: 10px; min-height: 18px; }
.tip { margin-top: 6px; line-height: 1.7; font-size: 12px; }
</style>
