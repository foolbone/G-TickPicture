<template>
  <el-dialog :model-value="modelValue" title="导入照片" width="600px"
             @update:model-value="$emit('update:modelValue', $event)">
    <p class="faint">
      将导入到<b>当前所选柜</b>。支持标准采集格式 <code>.../预检/{箱号}/照片.jpg</code>；
      <b>柜号以这里选的柜为准</b>，目录名不影响归属，程序不会自动建柜。
    </p>
    <el-form label-width="86px">
      <el-form-item label="柜">
        <el-select v-model="cid" placeholder="先选柜" style="width:100%" filterable>
          <el-option v-for="c in opts.containers" :key="c.id"
                     :label="c.container_no" :value="c.id" />
        </el-select>
      </el-form-item>

      <!-- 导入方式三选一（2026-10-27 老板反馈：原来「目录」和两个文件格同时
           摆着，选了 zip 之后既取消不掉也删不掉，还搞不清到底会走哪条路）。
           改成互斥单选：选了哪种就只显示哪一种，切换即清空另一种的选择。 -->
      <el-form-item label="从哪里导">
        <el-radio-group v-model="mode">
          <el-radio-button label="folder">本机目录</el-radio-button>
          <el-radio-button label="files">选择图片</el-radio-button>
          <el-radio-button label="zip">压缩包</el-radio-button>
        </el-radio-group>
      </el-form-item>

      <el-form-item v-if="mode === 'folder'" label="目录">
        <div class="frow">
          <el-input v-model="folder" placeholder="本机照片目录，如 D:/预检图片" />
          <!-- 2026-10-24 老板：「目录要可以选择」——绿色包里没有系统文件夹对话框，
               只能走后端 /api/browse 逐级进入（与设置页/导出用的是同一个 DirPicker）。 -->
          <el-button size="default" @click="pickerOpen = true">选择…</el-button>
        </div>
      </el-form-item>

      <el-form-item v-else-if="mode === 'files'" label="图片">
        <div class="upstack">
          <div class="frow">
            <el-button size="default" @click="filesEl && filesEl.click()">选择图片…</el-button>
            <span class="faint">可多选</span>
          </div>
          <input ref="filesEl" class="hid" type="file" multiple accept="image/*"
                 @change="onPickFiles" />
          <div v-if="files.length" class="chip">
            <span class="cname">已选 {{ files.length }} 张：{{ filesPreview }}</span>
            <el-button link type="danger" @click="clearFiles">清除</el-button>
          </div>
        </div>
      </el-form-item>

      <el-form-item v-else label="压缩包">
        <div class="upstack">
          <div class="frow">
            <el-button size="default" @click="zipEl && zipEl.click()">选择 .zip…</el-button>
            <span class="faint">App 交付包 / 普通图片包都行</span>
          </div>
          <input ref="zipEl" class="hid" type="file" accept=".zip" @change="onPickZip" />
          <div v-if="zipFile" class="chip">
            <span class="cname">{{ zipFile.name }}（{{ humanSize(zipFile.size) }}）</span>
            <el-button link type="danger" @click="clearZip">移除</el-button>
          </div>
          <span class="faint">照片会解压并<b>复制进产品库</b>，压缩包与临时目录不留。</span>
        </div>
      </el-form-item>
    </el-form>
    <DirPicker :model-value="pickerOpen" @update:model-value="pickerOpen = $event"
               @pick="(p) => (folder = p)" />
    <template #footer>
      <span v-if="busy" class="faint running">正在导入，包大时需要一会儿…</span>
      <el-button @click="$emit('update:modelValue', false)">取消</el-button>
      <el-button type="primary" :loading="busy" @click="run">导入</el-button>
    </template>
  </el-dialog>
</template>

<script setup>
/* ImportPhotosDialog.vue —— 导入照片对话框（照片库页与柜作业③共用一份）
 *
 * 三条导入路径（三者互斥，由「从哪里导」单选决定，不再按填写顺序猜）：
 *   目录  → /api/photos/import-auto（能识别标准采集格式，会报「目录名与柜号不符」）
 *   图片  → /api/photos/upload（多文件 FormData）
 *   压缩包 → /api/photos/import-zip（标准包解压后复制进 origin/，普通包同样复制）
 *
 * ⚠️ 柜号以对话框里选的柜为准 —— 目录名叫什么不影响归属，程序不会拿目录名当柜号。
 * ⚠️ 报错只由请求层（api.js）弹一次；这里 catch 只复位状态，别再弹第二个红条。
 * 🔴 选择件（图片/压缩包）必须能**清除**，且重开对话框不留上一次的选择：
 *    原生 file input 的显示值不受 v-model 控制，不清 DOM 的 value 会一直挂着，
 *    而且同一个文件再选一次不会触发 change（值没变）—— 现场就是「怎么点都没反应」。
 */
import { ref, watch, nextTick, computed } from 'vue'
import { ElMessage } from 'element-plus'
import { post, upload } from '../api.js'
import { opts, loadContainerOptions } from '../lib/photosStore.js'
import DirPicker from './DirPicker.vue'

const props = defineProps({
  modelValue: { type: Boolean, default: false },
  cid: { type: String, default: '' },
})
const emit = defineEmits(['update:modelValue', 'done'])

const mode = ref('folder')
const folder = ref('')
const files = ref([])
const zipFile = ref(null)
const busy = ref(false)
const cid = ref('')
const pickerOpen = ref(false)
const filesEl = ref(null)
const zipEl = ref(null)

const filesPreview = computed(() => {
  const names = files.value.slice(0, 3).map((f) => f.name)
  return names.join('、') + (files.value.length > 3 ? ' 等' : '')
})

function humanSize(n) {
  const v = Number(n) || 0
  if (v >= 1073741824) return (v / 1073741824).toFixed(1) + ' GB'
  if (v >= 1048576) return (v / 1048576).toFixed(1) + ' MB'
  if (v >= 1024) return Math.round(v / 1024) + ' KB'
  return v + ' B'
}

/* 清 DOM 上的文件选择（见文件头说明：不清就「一直挂着」且选同一个文件无反应） */
function clearFiles() {
  files.value = []
  if (filesEl.value) filesEl.value.value = ''
}

function clearZip() {
  zipFile.value = null
  if (zipEl.value) zipEl.value.value = ''
}

function onPickFiles(e) {
  files.value = Array.from((e.target && e.target.files) || [])
}

function onPickZip(e) {
  zipFile.value = ((e.target && e.target.files) || [])[0] || null
}

/* 每次打开：把上一次的选择全部清干净（含原生 input 的显示值） */
watch(() => props.modelValue, async (on) => {
  if (!on) return
  cid.value = props.cid || ''
  mode.value = 'folder'
  folder.value = ''
  clearFiles()
  clearZip()
  pickerOpen.value = false
  if (!opts.containers.length) loadContainerOptions()
  await nextTick()
  clearFiles()
  clearZip()
})

async function run() {
  const c = cid.value
  if (!c) { ElMessage.warning('请先选择柜'); return }
  if (mode.value === 'folder' && !folder.value.trim()) {
    ElMessage.warning('请选择或填写照片目录')
    return
  }
  if (mode.value === 'files' && !files.value.length) {
    ElMessage.warning('请先选择图片文件')
    return
  }
  if (mode.value === 'zip' && !zipFile.value) {
    ElMessage.warning('请先选择一个 .zip 压缩包')
    return
  }
  busy.value = true
  try {
    if (mode.value === 'folder') {
      const r = await post('/api/photos/import-auto',
                           { folder: folder.value.trim(), container_id: c })
      if (r.mode === 'standard') {
        const where = r.container_no ? '已挂到柜【' + r.container_no + '】' : ''
        const mis = (r.dir_mismatch || []).length
          ? '。注意：照片目录名 ' + r.dir_mismatch.join('、') + ' 与所选柜号不同，柜号以你选的那个为准'
          : ''
        ElMessage.success('标准采集格式：新增 ' + r.added + ' 张，跳过 ' + r.skipped + '。' + where + mis)
      } else if (r.all_duplicate) {
        ElMessage.warning('全部 ' + r.skipped + ' 张照片均已存在，未创建新批次')
      } else {
        ElMessage.success('导入完成：新增 ' + r.added + ' 张，重复跳过 ' + r.skipped)
      }
    } else if (mode.value === 'zip') {
      const fd = new FormData()
      fd.append('file', zipFile.value)
      fd.append('container_id', c)
      const r = await upload('/api/photos/import-zip', fd)
      if (r.warn) {
        // 复制进库有失败（磁盘/权限）：照片可能指向临时目录，必须说出来
        ElMessage.warning(r.warn)
      } else if (r.mode === 'standard') {
        ElMessage.success('标准包导入：新增 ' + r.added + ' 张，跳过 ' + r.skipped
          + '（压缩包内 ' + (r.zip_files || 0) + ' 个文件）')
      } else if (r.all_duplicate) {
        ElMessage.warning('包内 ' + r.skipped + ' 张照片均已存在，未创建新批次')
      } else {
        ElMessage.success('压缩包导入：新增 ' + r.added + ' 张，重复跳过 ' + r.skipped)
      }
    } else {
      const fd = new FormData()
      files.value.forEach((x) => fd.append('files', x))
      fd.append('container_id', c)
      const r = await upload('/api/photos/upload', fd)
      ElMessage.success('上传完成：落盘 ' + r.saved + '，新增 ' + r.added + '，重复跳过 ' + r.skipped)
    }
    clearFiles()
    clearZip()
    emit('update:modelValue', false)
    emit('done')
  } catch (e) {
    // 请求层已经弹过错误，这里只复位（重复弹会叠两条红条，2026-10-26 修过同款）
  } finally {
    busy.value = false
  }
}
</script>

<style scoped>
.faint { color: var(--el-text-color-secondary); font-size: 12px; line-height: 1.7; }
/* 目录输入 + 「选择…」并排：按钮不吃 el-form-item 的整行宽 */
.frow { display: flex; align-items: center; gap: 8px; width: 100%; }
.frow .el-input { flex: 1; min-width: 0; }
.upstack { display: flex; flex-direction: column; gap: 6px; width: 100%; }
/* 原生 file input 只做「被按钮点」，不占版面 */
.hid { display: none; }
/* 已选文件的胶囊：名字过长省略，右侧是清除 */
.chip {
  display: flex; align-items: center; gap: 8px;
  background: var(--el-fill-color-light);
  border: 1px solid var(--el-border-color-lighter);
  border-radius: 6px; padding: 4px 8px; max-width: 100%;
}
.chip .cname {
  flex: 1; min-width: 0; font-size: 12px;
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
}
.running { margin-right: 12px; }
</style>
