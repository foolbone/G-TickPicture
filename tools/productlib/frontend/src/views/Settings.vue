<template>
  <div class="set-page">
    <!-- 2026-10-23 设计审查 4.4：设置页只留**系统级配置**。
         原来这里塞了 5 张性质不同的卡，其中 4 张不是设置：
           ② 标准库落盘  → 产品库资产交付动作，已迁到「产品库」顶栏按钮
           ③ 产品数据规范 ↘
           ④ 照片分类字典 ↗ 纯静态参考，已收进顶栏「? 规范与字典」抽屉
           ⑤ 已跳过的照片 → 日常纠错入口，已迁回「照片库」的筛选档位
         （那张表只有文件名、没有缩略图，操作员根本认不出哪行是哪张照片。） -->
    <el-card shadow="never">
      <template #header>
        <div class="phead">
          <h3>多模态大模型<span class="sub">选配 —— 没配也能用，只是分类退化为启发式</span></h3>
        </div>
      </template>
      <div class="row">
        <el-input v-model="vBase" placeholder="API Base，如 https://api.openai.com/v1" />
        <el-input v-model="vModel" placeholder="模型名，如 gpt-4o-mini" style="width:260px" />
      </div>
      <div class="row" style="margin-top:8px">
        <el-input v-model="vKey" type="password" placeholder="API Key" show-password />
        <el-button type="primary" :loading="saving" @click="saveVision">保存</el-button>
        <el-button :loading="testing" @click="testVision">拿一张照片试调</el-button>
      </div>
      <div class="faint" style="margin-top:8px">{{ vMsg }}</div>
      <div class="faint warn">
        ⚠ 本机没有视觉模型 API key，这条调用路径<b>未经真实 API 验证</b>。配好 key 后请先点「试调」。
      </div>
    </el-card>

    <!-- 数据位置：换机器 / 排查「照片存哪了」时的第一手信息（只读） -->
    <el-card shadow="never">
      <template #header>
        <div class="phead">
          <h3>数据位置<span class="sub">只读 —— 换电脑时把这个目录一起拷走</span></h3>
        </div>
      </template>
      <div class="kv">
        <span class="faint">数据目录</span>
        <span class="mono">{{ dataDir || '读取中…' }}</span>
      </div>
      <div class="kv">
        <span class="faint">程序模式</span>
        <span>{{ mode === 'frozen' ? '打包版（exe）' : mode === 'dev' ? '源码运行' : mode || '未知' }}</span>
      </div>
    </el-card>

  </div>
</template>

<script setup>
/* Settings.vue —— 系统设置（只剩「配置」这一类东西）
 *
 * 判断标准：**改这里会改变系统的行为**（模型、路径、开关）才进设置页；
 * 一次性的业务动作（导出标准库）、可随时查的静态说明（字段规范/分类字典）、
 * 日常纠错（撤销跳过）都不该在这里 —— 它们各自归到被操作的对象旁边。
 */
import { ref, onMounted } from 'vue'
import { ElMessage } from 'element-plus'
import { api, post } from '../api.js'

const vBase = ref('')
const vModel = ref('')
const vKey = ref('')
const vMsg = ref('')
const saving = ref(false)
const testing = ref(false)
const dataDir = ref('')
const mode = ref('')

async function loadVision() {
  try {
    const v = await api('/api/vision/config')
    vBase.value = v.api_base
    vModel.value = v.model
    vMsg.value = v.enabled
      ? '已配置' + (v.has_key ? '（key 已保存）' : '')
      : '未配置 —— 治理会降级运行'
  } catch { /* 读不到就留空，不挡页面 */ }
}

async function saveVision() {
  saving.value = true
  try {
    const r = await post('/api/vision/config', {
      api_base: vBase.value.trim(), api_key: vKey.value.trim(), model: vModel.value.trim(),
    })
    ElMessage.success('已保存')
    vMsg.value = r.enabled ? '已配置，多模态已启用' : '未配置 —— 治理会降级运行'
    vKey.value = ''                      // key 不留在明文输入框里
  } catch { /* api() 已弹错 */ } finally { saving.value = false }
}

async function testVision() {
  testing.value = true
  ElMessage.info('调用中…')
  try {
    const r = await post('/api/vision/test', {})
    /* 弹模型的原话 —— 只有它真答了话才说明 key/地址都通（2026-10-26：
       原来弹的是 classify，而 classify 会吞异常返回 null，key 填错也
       显示「调用成功」）。 */
    ElMessage.success('调用成功（' + r.seconds + 's）：模型回答「' +
      (r.reply || '（空）') + '」')
  } catch {
    /* 🔴 别再弹第二遍（2026-10-26 现场截图）：api.js 在 !r.ok 时已经
       ElMessage.error(detail)，后端 detail 本身就是「调用失败：xxx」，
       这里再拼一次前缀变成「调用失败：调用失败：xxx」两块红条叠在屏幕上。
       错误提示统一交给 api.js，这里只负责复位按钮状态。 */
  } finally { testing.value = false }
}

async function loadPing() {
  try {
    const d = await api('/api/ping')
    dataDir.value = d.data_dir || ''
    mode.value = d.mode || ''
  } catch { /* 读不到就留空 */ }
}

onMounted(async () => {
  await loadVision()
  await loadPing()
})
</script>

<style scoped>
/* 表单型页面居中收窄（设计审查 2.2）：1240px 是「标签到控件」一眼能扫完的上限。
   原来 1400px 被全局 !important 击穿成全宽，大屏上输入框被拉到 2200px。 */
.set-page { max-width: 1240px; margin: 0 auto; display: flex; flex-direction: column; gap: 12px; }
.phead { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.phead h3 { margin: 0; font-size: 15px; }
.phead .sub { margin-left: 10px; font-size: 12px; font-weight: normal;
  color: var(--el-text-color-secondary); }
.phead .spacer { flex: 1; }
.row { display: flex; gap: 8px; align-items: center; flex-wrap: wrap; }
.warn { color: var(--pl-warn-ink); }
.kv { display: flex; gap: 12px; align-items: baseline; padding: 3px 0; }
.kv .faint { min-width: 72px; }
.mono { font-family: ui-monospace, Consolas, monospace; font-size: 13px; word-break: break-all; }
</style>
