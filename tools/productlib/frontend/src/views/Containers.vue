<template>
  <div class="page-card">
    <el-card shadow="never">
      <template #header>
        <div style="display:flex;align-items:center;gap:12px;flex-wrap:wrap">
          <span style="font-weight:600">柜列表</span>
          <el-input v-model="q" placeholder="搜柜号 / 封条号" clearable
                    style="width:220px" @keyup.enter="load" @clear="load" />
          <el-date-picker v-model="dateFrom" type="date" placeholder="作业日期从"
                          value-format="YYYY-MM-DD" style="width:150px" @change="load" />
          <span style="color:var(--el-text-color-secondary)">至</span>
          <el-date-picker v-model="dateTo" type="date" placeholder="作业日期到"
                          value-format="YYYY-MM-DD" style="width:150px" @change="load" />
          <el-button :icon="'Refresh'" @click="load">刷新</el-button>
          <el-button type="primary" @click="newVisible = true">
            <el-icon><Plus /></el-icon>&nbsp;建柜
          </el-button>
        </div>
      </template>

      <el-table :data="items" v-loading="busy" stripe
                :default-sort="{ prop: 'container_no', order: 'ascending' }">
        <el-table-column prop="container_no" label="柜号" min-width="150">
          <template #default="{ row }">
            <span v-if="row.is_uncategorized" style="color:var(--el-text-color-secondary)">（未分柜）</span>
            <b v-else>{{ row.container_no }}</b>
          </template>
        </el-table-column>
        <el-table-column prop="seal_no" label="封条号" min-width="110" />
        <el-table-column prop="checklist_rows" label="清单行" width="90" align="right" />
        <el-table-column prop="photos" label="照片" width="80" align="right" />
        <el-table-column prop="supervision" label="监装" width="80" align="right" />
        <el-table-column label="操作" width="200" fixed="right">
          <template #default="{ row }">
            <el-button size="small" type="primary" plain
                       @click="openWizard(row)">柜作业 →</el-button>
            <el-button size="small" @click="openOld(row)">详情</el-button>
          </template>
        </el-table-column>
        <template #empty>
          <el-empty description="还没有柜 —— 点右上「建柜」开始" />
        </template>
      </el-table>
    </el-card>

    <el-dialog v-model="newVisible" title="建柜" width="420px">
      <el-form label-width="80px">
        <el-form-item label="柜号">
          <el-input v-model="newNo" placeholder="集装箱号，如 EMCU9914616" />
        </el-form-item>
      </el-form>
      <template #footer>
        <el-button @click="newVisible = false">取消</el-button>
        <el-button type="primary" :loading="creating" @click="createContainer">创建</el-button>
      </template>
    </el-dialog>
  </div>
</template>

<script setup>
import { ref, onMounted } from 'vue'
import { api, post } from '../api.js'

const items = ref([])
const busy = ref(false)
const q = ref('')
const dateFrom = ref('')
const dateTo = ref('')
const newVisible = ref(false)
const newNo = ref('')
const creating = ref(false)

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

async function createContainer() {
  if (!newNo.value.trim()) return
  creating.value = true
  try {
    await post('/api/containers', { container_no: newNo.value.trim() })
    newVisible.value = false
    newNo.value = ''
    await load()
  } finally {
    creating.value = false
  }
}

/* 柜作业五步向导体量大，本阶段先跳旧版页面（同库同接口，无缝衔接） */
function openWizard(row) {
  window.open('/#containers?cid=' + row.id, '_blank')
}
function openOld(row) {
  window.open('/#containers', '_blank')
}

onMounted(load)
</script>
