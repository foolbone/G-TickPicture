<template>
  <!-- 供应商（2026-10-24 老板需求 1/2）：建柜时选一个，报告封面那块
       「Supplier / 联系人 / 邮箱 / 网站 / 地址」按它印。
       原来藏在设置页里 —— 建柜要选供应商还得绕去设置，现独立成一级功能。 -->
  <div class="sup-page">
    <el-card shadow="never">
      <template #header>
        <div class="phead">
          <h3>供应商<span class="sub">建柜时选一个 —— 报告封面的供货方信息按它印</span></h3>
          <span class="spacer"></span>
          <el-button size="small" type="primary" @click="startSup()">新增供应商</el-button>
        </div>
      </template>
      <el-table v-loading="loading" :data="sups" size="small"
                empty-text="还没有供应商 —— 不选也不影响出报告（用默认抬头）">
        <el-table-column prop="name" label="名称" min-width="200" />
        <el-table-column prop="contact" label="联系人" width="110" />
        <el-table-column prop="phone" label="电话" width="140" />
        <el-table-column prop="email" label="邮箱" min-width="180" />
        <el-table-column label="在用柜" width="90" align="center">
          <template #default="{ row }">
            <span :class="{ faint: !row.used_by }">{{ row.used_by || 0 }}</span>
          </template>
        </el-table-column>
        <el-table-column label="操作" width="130">
          <template #default="{ row }">
            <el-button size="small" text @click="startSup(row)">编辑</el-button>
            <el-button size="small" text type="danger" @click="delSup(row)">删除</el-button>
          </template>
        </el-table-column>
      </el-table>
      <div class="faint" style="margin-top:8px">
        「在用柜」= 有多少个柜选了它；被引用的供应商要先把这些柜改到别的供应商才能删。
      </div>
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
import { ref, reactive, onMounted } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api } from '../api.js'

const sups = ref([])
const loading = ref(false)
const supVisible = ref(false)
const supSaving = ref(false)
const supForm = reactive({
  id: '', name: '', contact: '', phone: '', email: '', website: '', address: '',
})

async function loadSups() {
  loading.value = true
  try {
    const d = await api('/api/suppliers')
    sups.value = (d && d.items) || []
  } catch {
    sups.value = []
  } finally {
    loading.value = false
  }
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
    const r = await fetch('/api/suppliers' + (supForm.id ? '/' + supForm.id : ''), {
      method: supForm.id ? 'PUT' : 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ...supForm }),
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
      + (row.used_by ? '还有 ' + row.used_by + ' 个柜在用它，需先把这些柜改到别的供应商。'
                     : '它还没被任何柜使用。'),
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
onMounted(loadSups)
</script>

<style scoped>
/* 表单型页面居中收窄（与设置页同一节奏） */
.sup-page { max-width: 1240px; margin: 0 auto; display: flex; flex-direction: column; gap: 12px; }
.phead { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.phead h3 { margin: 0; font-size: 15px; }
.phead h3 .sub { margin-left: 8px; font-size: 12px; font-weight: 400;
  color: var(--el-text-color-secondary); }
.phead .spacer { flex: 1; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
</style>
