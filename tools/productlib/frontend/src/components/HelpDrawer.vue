<template>
  <!-- 规范与字典（只读帮助抽屉，2026-10-23 设计审查 4.4）
       这两张表原来是设置页的第③④张卡，纯静态参考说明，却常驻吃了大半屏
       纵向空间。收进顶栏的「?」按钮里：需要查的时候拉出来看，不看的时候
       一点位置都不占。数据仍走 /api/fields（与 schema 同源，不复制文案）。 -->
  <el-drawer :model-value="modelValue" title="规范与字典（只读）"
             size="min(760px, 94vw)" direction="rtl"
             @update:model-value="(v) => emit('update:modelValue', v)"
             @open="load">
    <div class="hd">产品数据规范<span class="faint">直接读自 schema</span></div>
    <el-table :data="fields" size="small">
      <el-table-column label="字段" width="140">
        <template #default="{ row }"><span class="code">{{ row.name }}</span></template>
      </el-table-column>
      <el-table-column label="中文名" width="110" prop="label" />
      <el-table-column label="必填" width="80">
        <template #default="{ row }">
          <el-tag v-if="row.required" size="small" type="danger">必填</el-tag>
          <span v-else class="faint">选填</span>
        </template>
      </el-table-column>
      <el-table-column label="说明" min-width="220" prop="desc" />
    </el-table>

    <div class="hd" style="margin-top:18px">照片分类字典</div>
    <!-- 2026-10-24 老板改口「还是分开吧」：字典恢复逐键列（6 行），
         「产品·有编码」「产品·无编码」各一行，与树上、徽标上的口径一致。 -->
    <el-table :data="kindRows" size="small">
      <el-table-column label="分类" width="180">
        <template #default="{ row }"><span class="code">{{ row.k }}</span></template>
      </el-table-column>
      <el-table-column label="含义" prop="label" />
    </el-table>
  </el-drawer>
</template>

<script setup>
import { ref } from 'vue'
import { api } from '../api.js'

defineProps({ modelValue: { type: Boolean, default: false } })
const emit = defineEmits(['update:modelValue'])

const fields = ref([])
const kindRows = ref([])

/** 打开才取（读不到就空表，不挡页面、不弹错 —— 这是帮助信息不是操作） */
async function load() {
  try {
    const d = await api('/api/fields')
    fields.value = d.fields || []
    const kinds = d.kinds || {}
    /* 逐键列（/api/fields 与 schema.PHOTO_KINDS 同源，顺序即编号序） */
    kindRows.value = Object.keys(kinds).map((k) => ({ k, label: kinds[k] }))
  } catch { fields.value = []; kindRows.value = [] }
}

defineExpose({ load })
</script>

<style scoped>
.hd { font-weight: 600; font-size: 14px; margin: 0 0 8px; display: flex; align-items: baseline; gap: 8px; }
.hd .faint { font-weight: normal; font-size: 12px; }
.code { font-family: ui-monospace, Consolas, monospace; font-size: 12px; }
</style>
