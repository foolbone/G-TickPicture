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

    <!-- 供应商（2026-10-24 老板需求 1）：建柜时选一个，报告封面那块
         「Supplier / 联系人 / 邮箱 / 网站 / 地址」按它印。 -->
    <el-card shadow="never">
      <template #header>
        <div class="phead">
          <h3>供应商<span class="sub">建柜时选一个 —— 报告封面的供货方信息按它印</span></h3>
          <span class="spacer"></span>
          <el-button size="small" type="primary" @click="startSup()">新增供应商</el-button>
        </div>
      </template>
      <el-table :data="sups" size="small" empty-text="还没有供应商 —— 不选也不影响出报告（用默认抬头）">
        <el-table-column prop="name" label="名称" min-width="190" />
        <el-table-column prop="contact" label="联系人" width="100" />
        <el-table-column prop="phone" label="电话" width="130" />
        <el-table-column prop="email" label="邮箱" min-width="170" />
        <el-table-column label="在用柜" width="80">
          <template #default="{ row }">
            <span :class="{ faint: !row.used_by }">{{ row.used_by || 0 }}</span>
          </template>
        </el-table-column>
        <el-table-column label="操作" width="118">
          <template #default="{ row }">
            <el-button size="small" text @click="startSup(row)">编辑</el-button>
            <el-button size="small" text type="danger" @click="delSup(row)">删除</el-button>
          </template>
        </el-table-column>
      </el-table>
    </el-card>

    <el-dialog v-model="supVisible" :title="supForm.id ? '编辑供应商' : '新增供应商'"
               width="480px" :close-on-click-modal="false">
      <el-form label-width="72px" @submit.prevent>
        <el-form-item label="名称" required>
          <el-input v-model="supForm.name" placeholder="报告首行印这个名字" />
        </el-form-item>
        <el-form-item label="联系人"><el-input v-model="supForm.contact" /></el-form-item>
        <el-form-item label="电话"><el-input v-model="supForm.phone" /></el-form-item>
        <el-form-item label="邮箱"><el-input v-model="supForm.email" /></el-form-item>
        <el-form-item label="网站"><el-input v-model="supForm.website" /></el-form-item>
        <el-form-item label="地址">
          <el-input v-model="supForm.address" type="textarea" :rows="3"
                    placeholder="可多行，报告里逐行印" />
        </el-form-item>
      </el-form>
      <template #footer>
        <el-button @click="supVisible = false">取消</el-button>
        <el-button type="primary" :loading="supSaving" @click="saveSup">保存</el-button>
      </template>
    </el-dialog>
  </div>
</template>

<script setup>
/* Settings.vue —— 系统设置（只剩「配置」这一类东西）
 *
 * 判断标准：**改这里会改变系统的行为**（模型、路径、开关）才进设置页；
 * 一次性的业务动作（导出标准库）、可随时查的静态说明（字段规范/分类字典）、
 * 日常纠错（撤销跳过）都不该在这里 —— 它们各自归到被操作的对象旁边。
 */
import { ref, reactive, onMounted } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api, post } from '../api.js'

const vBase = ref('')
const vModel = ref('')
const vKey = ref('')
const vMsg = ref('')
const saving = ref(false)
const testing = ref(false)
const dataDir = ref('')
const mode = ref('')

/* ── 供应商 ── */
const sups = ref([])
const supVisible = ref(false)
const supSaving = ref(false)
const supForm = reactive({
  id: '', name: '', contact: '', phone: '', email: '', website: '', address: '',
})

async function loadSups() {
  try {
    const d = await api('/api/suppliers')
    sups.value = (d && d.items) || []
  } catch { sups.value = [] }
}
function startSup(row) {
  Object.assign(supForm, {
    id: '', name: '', contact: '', phone: '', email: '', website: '', address: '',
  })
  if (row) Object.keys(supForm).forEach((k) => { supForm[k] = row[k] || '' })
  supVisible.value = true
}
async function saveSup() {
  if (!(supForm.name || '').trim()) { ElMessage.warning('名称不能为空'); return }
  supSaving.value = true
  try {
    const body = JSON.stringify({ ...supForm })
    const r = await fetch('/api/suppliers' + (supForm.id ? '/' + supForm.id : ''), {
      method: supForm.id ? 'PUT' : 'POST',
      headers: { 'Content-Type': 'application/json' },
      body,
    })
    if (!r.ok) throw new Error((await r.json().catch(() => ({}))).detail || ('HTTP ' + r.status))
    ElMessage.success(supForm.id ? '已保存' : '已新增')
    supVisible.value = false
    await loadSups()
  } catch (e) {
    ElMessage.error('保存失败：' + e.message)
  } finally {
    supSaving.value = false
  }
}
async function delSup(row) {
  try {
    await ElMessageBox.confirm(
      '删除供应商「' + row.name + '」？\n\n'
      + (row.used_by ? '还有 ' + row.used_by + ' 个柜在用它，需先把这些柜改到别的供应商。' : '它还没被任何柜使用。'),
      '删除供应商', { type: 'warning', confirmButtonText: '删除', cancelButtonText: '取消' })
  } catch { return }
  try {
    const r = await fetch('/api/suppliers/' + row.id, { method: 'DELETE' })
    const d = await r.json().catch(() => ({}))
    if (!r.ok) throw new Error(d.detail || ('HTTP ' + r.status))
    ElMessage.success('已删除')
    await loadSups()
  } catch (e) {
    ElMessage.error('删除失败：' + e.message)
  }
}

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
    ElMessage.success('调用成功（' + r.seconds + 's）：' + JSON.stringify(r.classify))
  } catch (e) {
    ElMessage.error('调用失败：' + e.message)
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
  await loadSups()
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
