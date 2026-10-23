<template>
  <!-- 标题两态都成立：从「照片体检」进来看到「源文件缺失」会以为点错了，
       从「⚠ 源文件缺失 N 张」进来看到不带缺失字样又会以为没对上。 -->
  <el-dialog :model-value="modelValue" title="照片体检 · 缺失诊断与补拷" width="880px"
             top="6vh" :close-on-click-modal="false"
             @update:model-value="$emit('update:modelValue', $event)">
    <div v-loading="busy" :element-loading-text="busyText" class="rmwrap">

      <!-- ① 现状：四个数字。缺失是「问题」，其余是「能不能自动好」。
           底色只在**真有问题**时上——0 张也跟着泛红/泛黄，等于没有强调。 -->
      <div class="kpi">
        <div class="k"><div class="kn">{{ snap.total ?? '—' }}</div><div class="kl">照片总数</div></div>
        <div class="k" :class="{ bad: snap.missing > 0 }">
          <div class="kn">{{ snap.missing ?? '—' }}</div><div class="kl">源文件缺失</div>
        </div>
        <div class="k" :class="{ warn: snap.repairable > 0 }">
          <div class="kn">{{ snap.repairable ?? '—' }}</div><div class="kl">改库即可修好</div>
        </div>
        <div class="k"><div class="kn">{{ snap.needs_copy ?? '—' }}</div><div class="kl">要补文件</div></div>
      </div>

      <!-- 全好：给个明确结论，别让用户在一堆 0 里猜 -->
      <el-result v-if="snap.missing === 0" icon="success" title="照片都在"
                 sub-title="当前库里每一张照片的源文件都能找到，不需要处理。以后想复查，点照片库标题栏的「照片体检」就行。">
        <template #extra>
          <el-button size="small" @click="refresh(true)">重新体检</el-button>
        </template>
      </el-result>

      <template v-else>
        <!-- ② 缺在哪：按目录聚合。「origin/<柜号>」这类键就是原照片目录 -->
        <div class="sec">
          <div class="sect">
            <span class="st">缺在哪些目录</span>
            <span class="faint">共 {{ snap.missing }} 张，下面是数量最多的 {{ (snap.by_dir || []).length }} 组</span>
          </div>
          <el-table :data="snap.by_dir || []" size="small" max-height="220" border
                    :empty-text="'没有可聚合的目录（缺失照片的 path 为空）'">
            <el-table-column prop="dir" label="目录（data 内相对位置）" min-width="250">
              <template #default="{ row }"><span class="mono">{{ row.dir }}</span></template>
            </el-table-column>
            <el-table-column prop="count" label="张数" width="72" align="center">
              <template #default="{ row }"><b class="bad-t">{{ row.count }}</b></template>
            </el-table-column>
            <el-table-column label="样例文件名" min-width="230">
              <template #default="{ row }">
                <span class="faint mono">{{ (row.samples || []).join('、') }}</span>
              </template>
            </el-table-column>
          </el-table>
        </div>

        <!-- ③ 照片现在在哪：这一步是整个功能的入口 -->
        <div class="sec">
          <div class="sect">
            <span class="st"><i class="n">1</i>照片现在放在哪</span>
            <span class="faint">原电脑的图片目录、U 盘、移动硬盘都行，可加多个</span>
          </div>
          <div class="srcrow">
            <el-tag v-for="d in srcdirs" :key="d" closable type="info" class="src-tag"
                    @close="rmSrc(d)">{{ d }}</el-tag>
            <el-button size="small" @click="pickerOpen = true">＋ 添加目录…</el-button>
          </div>

          <!-- 扫描结果：把「有可能找回多少」先摊开，别让用户盲点。
               ⚠️ 这里的三种状态都必须**有话说**：统计中 / 统计失败 / 统计结果。
               原来只在成功时渲染一行，扫描慢或报错时页面上一片空白，
               用户只看到主按钮灰着 ——「选了目录，一键补拷点不了」。 -->
          <div v-if="srcDirty" class="faint hint">
            正在统计这些目录里的照片… 目录很大时要等一会儿。
            <b>不想等可以直接点「一键补拷」</b>，规则完全一样（会逐张校验 md5）。
          </div>
          <div v-else-if="scanErr" class="hint warnline">
            统计没成功：{{ scanErr }}<br />
            不影响补拷 —— 直接点「一键补拷」照样会逐张尝试。
          </div>
          <div v-else-if="scan" class="hintbox">
            <template v-if="scan.name_hit">
              这些目录里按文件名能对上 <b class="good">{{ scan.name_hit }}</b> 张
              （共索引 {{ scan.indexed_names }} 个文件名）
              <span class="faint">· 补拷时会逐张校验 md5，内容不对的一律不覆盖</span>
            </template>
            <template v-else>
              这些目录里一张都没对上文件名 —— 照片可能还在别的盘，换个目录再试
              <span class="faint">（已索引 {{ scan.indexed_names }} 个文件名）</span>
              <br /><span class="faint">
                也可以直接点「一键补拷」硬试一遍：统计只按文件名比对，补拷还会核 md5，
                万一统计有偏差也不会写错东西。
              </span>
            </template>
          </div>
          <div v-else-if="!srcdirs.length" class="faint hint">
            先加一个目录，我才能知道照片在哪。加完会自动统计能找回多少张。
          </div>
        </div>

        <!-- ④ 已能靠改库修好的那批：不用找文件，单独一条提示 -->
        <el-alert v-if="snap.repairable > 0" type="warning" :closable="false" show-icon
                  class="fixbar">
          <template #title>
            另有 {{ snap.repairable }} 张其实文件还在，只是库里的路径写成了旧机器的绝对路径 ——
            点「更多处理 → 改库修复路径」就能好，不用补文件。
          </template>
        </el-alert>
      </template>

      <!-- ⑤ 上一次动作的结果。
           ⚠️ 必须放在「缺失=0」分支**外面**：补拷成功的瞬间缺失就归零，
           放里面会被成功态整块替换掉 —— 用户点完就再也看不到补了几张、
           跳过了几张，等于不知道自己刚干了什么。 -->
      <div v-if="result && resultRows.length" class="sec res">
        <div class="sect"><span class="st">上一次操作结果</span></div>
        <div class="resgrid">
          <div v-for="r in resultRows" :key="r.k" class="rk" :class="r.cls">
            <span class="rv">{{ r.v }}</span><span class="rl">{{ r.k }}</span>
          </div>
        </div>
        <div v-if="(result.detail || []).length" class="detail">
          <div class="faint det-t">前 {{ result.detail.length }} 条明细（跳过的都在这里说明原因）：</div>
          <div v-for="(d, i) in result.detail" :key="i" class="mono faint dline">{{ d }}</div>
        </div>
        <div v-if="result.conflict || result.ambiguous" class="faint dline warnline">
          跳过的那些别急着删：同一张图在库里通常有唯一文件名，
          跳过说明「源目录里那份和库里记录的不是同一张」——
          先把它的原始目录找对再补，比覆盖安全。
        </div>
      </div>
    </div>

    <template #footer>
      <div class="foot">
        <!-- 次要动作收进下拉：整页只留一个主操作，避免「四个按钮不知道点哪个」 -->
        <el-dropdown trigger="click" @command="onMore">
          <el-button size="small" text :disabled="busy">更多处理 ▾</el-button>
          <template #dropdown>
            <el-dropdown-menu>
              <el-dropdown-item command="fix" :disabled="!snap.repairable">
                改库修复路径（{{ snap.repairable || 0 }} 张，不动文件）
              </el-dropdown-item>
              <el-dropdown-item command="retry" divided>
                放回待治理队列（让界面重跑识别）
              </el-dropdown-item>
              <el-dropdown-item command="mark_skip">
                标记跳过（文件确实找不到，别再报失败）
              </el-dropdown-item>
            </el-dropdown-menu>
          </template>
        </el-dropdown>
        <span class="spacer"></span>
        <el-button size="small" @click="$emit('update:modelValue', false)">关闭</el-button>
        <!-- 🔴 禁用条件只看「有没有目录 / 是不是正忙」。
             绝不能要求「扫描完成且有命中才给点」——2026-10-23 现场反馈
             「选了目录，一键补拷按钮不能点击」就是这条造成的：
             扫描大目录要几十秒（这期间 srcDirty）、扫不出结果时 name_hit=0，
             两种情况下按钮都是灰的，用户没有任何办法推进。
             补拷本来就不依赖这个统计（后端 do_copy 自己建索引逐张核 md5），
             统计只是「让你心里有数」，不该当闸门。 -->
        <el-button v-if="snap.missing !== 0" size="small" type="primary"
                   :disabled="busy || !srcdirs.length"
                   @click="doCopy">
          {{ copyLabel }}
        </el-button>
      </div>
    </template>

    <DirPicker v-model="pickerOpen" @pick="addSrc" />
  </el-dialog>
</template>

<script setup>
/* RepairMissingDialog.vue —— 照片源文件缺失：诊断 + 一键补拷（2026-10-22）
 *
 * 现场来由：便携式改造之前，导入走的 import_standard_folder 只记「原地绝对
 * 路径」不复制文件；换台机器（或原目录被挪走）之后整屏照片变灰，界面上只看到
 * 一片「failed」。原来只能人工对着目录逐个拷 —— 这里把它做成一件事：
 *   ① 看清缺多少、缺在哪个目录；
 *   ② 指出照片现在在哪（可以多个目录）；
 *   ③ 一键按文件名 + md5 校验补回 data 根，落回原目录结构。
 *
 * 🔴 判定与落位规则**全在后端 repair_photos.py**（单一真源），这里只做展示与
 *    触发，绝不在这里另写一套「什么算缺失」。
 *
 * 三档数字的含义（别混）：
 *   missing      源文件确实找不到（含路径指向 data 外、path 为空）
 *   repairable   文件其实在，只是库里路径是旧机器绝对路径 —— 改库就好
 *   needs_copy   要真从别处把文件拷进来
 */
import { ref, computed, watch, onMounted } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { api, post } from '../api.js'
import DirPicker from './DirPicker.vue'

const props = defineProps({ modelValue: { type: Boolean, default: false } })
const emit = defineEmits(['update:modelValue', 'done'])

/* 源目录存 localStorage：现场可能隔几天再处理一次，路径不该每次重敲 */
const SRC_KEY = 'plMissSrcDirs'
function loadSrc() {
  try {
    const a = JSON.parse(localStorage.getItem(SRC_KEY) || '[]')
    return Array.isArray(a) ? a.filter((x) => typeof x === 'string' && x) : []
  } catch { return [] }
}
function saveSrc(a) {
  try { localStorage.setItem(SRC_KEY, JSON.stringify(a)) } catch { /* 隐私模式 */ }
}

const snap = ref({})
const srcdirs = ref(loadSrc())
const scan = ref(null)
const result = ref(null)
const pickerOpen = ref(false)
const busy = ref(false)
const busyText = ref('处理中…')
const srcDirty = ref(false)
/* 统计失败的原因。原来是 catch 里直接 scan=null，界面上什么都不显示 ——
 * 用户只看到按钮灰着，不知道是「还在算」还是「算挂了」。 */
const scanErr = ref('')

const copyLabel = computed(() => {
  const n = scan.value && scan.value.name_hit
  return n ? '一键补拷 ' + n + ' 张' : '一键补拷'
})

const resultRows = computed(() => {
  const r = result.value
  if (!r) return []
  const out = []
  // 只留有数字的项：「已补拷 2 / 4 个 0」这种排版等于没有信息量。
  // 「已补拷」永远显示 —— 用户点完最关心的就是这个数，哪怕是 0。
  const push = (k, v, cls, keepZero) => {
    if (v == null) return
    if (!v && !keepZero) return
    out.push({ k, v, cls: v ? (cls || '') : '' })
  }
  push('已补拷', r.copied, 'good', true)
  push('本来就在库里', r.already)
  push('源目录没这张', r.not_found)
  push('同名多份·内容不符', r.ambiguous, 'warn')
  push('目标已存在·不覆盖', r.conflict, 'warn')
  push('复制失败', r.failed, 'bad')
  push('已修复路径', r.repaired, 'good', true)
  push('已标记跳过', r.updated)
  return out
})

async function refresh(force) {
  busy.value = true
  busyText.value = '正在体检全部照片…'
  try {
    snap.value = await api('/api/photos/missing' + (force ? '?refresh=1' : ''))
  } catch { /* api.js 已弹错 */ } finally {
    busy.value = false
  }
}

function addSrc(p) {
  if (!p) return
  if (srcdirs.value.includes(p)) { ElMessage.info('这个目录已经加过了'); return }
  srcdirs.value = [...srcdirs.value, p]
  saveSrc(srcdirs.value)
}
function rmSrc(p) {
  srcdirs.value = srcdirs.value.filter((x) => x !== p)
  saveSrc(srcdirs.value)
  if (!srcdirs.value.length) scan.value = null
}

let scanTimer = 0
/* 目录一变就自动统计：让「能找回多少」一直在眼前，
 * 用户不需要先理解「扫描」是个什么动作才敢点补拷。 */
function autoScan() {
  clearTimeout(scanTimer)
  if (!srcdirs.value.length) { scan.value = null; srcDirty.value = false; return }
  srcDirty.value = true
  scanErr.value = ''
  scanTimer = setTimeout(async () => {
    try {
      scan.value = await post('/api/photos/repair-missing', {
        action: 'scan', search: srcdirs.value,
      })
    } catch (e) {
      scan.value = null
      scanErr.value = (e && e.message) ? String(e.message) : '目录打不开'
    } finally { srcDirty.value = false }
  }, 450)
}

async function doCopy() {
  const hit = scan.value ? (scan.value.name_hit || 0) : null
  const head = hit
    ? '将把「' + hit + ' 张」照片从上面这些目录复制进本机 data 目录，并按原目录结构落位。'
    : (srcDirty.value ? '统计还没跑完，' : '统计没对上文件名，')
      + '仍会逐张去这些目录里按「文件名 + md5」找，能找到几张贴几张。'
  try {
    await ElMessageBox.confirm(
      head + '\n\n'
      // ⚠️ 没开 dangerouslyUseHTMLString，这里写 markdown 星号会原样显示出来
      + '安全规则：只有「文件名相同 + md5 与库里记录一致」才会复制；'
      + '目标位置已有文件且大小不同的，一律跳过不覆盖。\n\n'
      + '复制进库以后，这些照片就跟着 data 目录走，换机器不会再丢。',
      '确认补拷', {
        confirmButtonText: '开始补拷', cancelButtonText: '再想想',
        type: 'warning', dangerouslyUseHTMLString: false,
      })
  } catch { return }
  busyText.value = '正在补拷，照片多的话要等一会儿，别关窗口…'
  busy.value = true
  try {
    result.value = await post('/api/photos/repair-missing', {
      action: 'copy', search: srcdirs.value,
    })
    // 0 张时不能说「完成」——那是「跑完了但一张没找到」，两者的下一步完全不同
    const n = result.value.copied || 0
    if (n) ElMessage.success('补拷完成：' + n + ' 张已进库')
    else ElMessage.warning('一张都没补上 —— 看下面的明细：多是源目录里没有同名文件，或同名但内容对不上')
    emit('done')
    await refresh(true)
    autoScan()
  } catch { /* api.js 已弹错 */ } finally {
    busy.value = false
  }
}

async function onMore(cmd) {
  const label = { fix: '改库修复路径', retry: '放回待治理队列', mark_skip: '标记跳过' }[cmd]
  try {
    await ElMessageBox.confirm(
      cmd === 'fix' ? '会把能定位到的照片路径改写成相对路径（不改文件、不删文件）。'
        : cmd === 'retry' ? '会把已能读到文件的失败照片放回「待治理」，之后到批次页点治理重跑识别。'
          : '会把「文件确实找不到」的失败照片标成已跳过，列表里不再显示为失败。',
      '确认' + label, { confirmButtonText: '确认', cancelButtonText: '取消', type: 'warning' })
  } catch { return }
  busyText.value = '正在' + label + '…'
  busy.value = true
  try {
    const r = await post('/api/photos/repair-missing', { action: cmd })
    result.value = r
    const n = r.repaired != null ? r.repaired : (r.updated || 0)
    if (n) ElMessage.success(label + '：处理了 ' + n + ' 张')
    else ElMessage.info(label + '：没有需要处理的照片')
    emit('done')
    await refresh(true)
  } catch { /* api.js 已弹错 */ } finally {
    busy.value = false
  }
}

/* 打开就刷新一次；关闭时不清理，下次打开还能看到上次的结论（省一次 0.3s 全库体检） */
watch(() => props.modelValue, (v) => {
  if (v) { refresh(false); autoScan() }
})

onMounted(() => {
  if (props.modelValue) { refresh(false); autoScan() }
})
</script>

<style scoped>
.rmwrap { min-height: 120px; }
.kpi { display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px; margin-bottom: 14px; }
.k { background: var(--pl-panel, #fafafa); border: 1px solid var(--pl-line, #e5e7eb);
  border-radius: 8px; padding: 10px 12px; }
.k .kn { font-size: 22px; font-weight: 600; line-height: 1.2; }
.k .kl { font-size: 12px; color: var(--el-text-color-secondary); margin-top: 2px; }
.k.bad { border-color: #f0b8b8; background: #fdf4f4; }
.k.bad .kn { color: #c0392b; }
.k.warn { border-color: #f3dcaa; background: #fdf9ee; }
.k.warn .kn { color: #b7791f; }

.sec { margin-bottom: 14px; }
.sect { display: flex; align-items: baseline; gap: 10px; margin-bottom: 6px; }
.sect .st { font-size: 13px; font-weight: 600; }
.sect .st .n { display: inline-block; width: 16px; height: 16px; line-height: 16px;
  text-align: center; font-style: normal; font-size: 11px; border-radius: 50%;
  background: var(--el-color-primary); color: #fff; margin-right: 6px; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; }
.mono { font-family: ui-monospace, Consolas, monospace; font-size: 12px; word-break: break-all; }
.bad-t { color: #c0392b; }
.good { color: #2f855a; }

.srcrow { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.src-tag { max-width: 100%; }
.src-tag :deep(.el-tag__content) { word-break: break-all; }
.hint { margin-top: 8px; line-height: 1.6; }
.hintbox { margin-top: 8px; padding: 8px 10px; border-radius: 6px; font-size: 13px;
  background: var(--el-color-success-light-9, #f0f9eb); border: 1px solid var(--el-color-success-light-7, #d1eddc); }
.fixbar { margin-bottom: 14px; }

.res { border-top: 1px dashed var(--pl-line, #e5e7eb); padding-top: 10px; }
.resgrid { display: flex; gap: 18px; flex-wrap: wrap; }
.rk { display: flex; flex-direction: column; align-items: flex-start; min-width: 74px; }
.rk .rv { font-size: 19px; font-weight: 600; }
.rk .rl { font-size: 11px; color: var(--el-text-color-secondary); }
.rk.good .rv { color: #2f855a; }
.rk.warn .rv { color: #b7791f; }
.rk.bad .rv { color: #c0392b; }
.detail { margin-top: 8px; }
.det-t { margin-bottom: 2px; }
.dline { line-height: 1.6; }
.warnline { margin-top: 6px; color: #b7791f; }

.foot { display: flex; align-items: center; gap: 8px; }
.foot .spacer { flex: 1; }
</style>
