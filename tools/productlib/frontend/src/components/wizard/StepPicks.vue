<template>
  <div class="w-picks">
    <div class="wd-h">
      给报告挑用图
      <span class="faint">一个编码可多张；不选则按编码自动取一张</span>
    </div>

    <el-radio-group v-model="tab" size="small" class="ptab-seg" @change="onTab">
      <el-radio-button label="pre">预检照片（编码核对）</el-radio-button>
      <el-radio-button label="sup">监装照片（柜况④ / 卡车⑦）</el-radio-button>
    </el-radio-group>

    <!-- ⚠️ 两块用 v-show（保留检索结果，切回来不重跑）。代价：隐藏块仍在 DOM 里，
         自动化按 .wcai-shot 取元素会命中看不见的那块 —— 所以各带一个块级 class。 -->
    <div v-show="tab === 'pre'" class="wpane-pre">
      <!-- 柜级统计条：数字全部由后端 progress.steps.picks.stats 下发，
           前端只显示、不在本地另算一套（算两套必然漂移）。 -->
      <div v-if="!stats" class="faint">这个柜还没有清单编码 —— 先到②导入清单。</div>
      <div v-else class="wpstat">
        <div class="wpstat-row">
          <span class="wpstat-c"><b>{{ stats.codes_total }}</b><em>清单编码（种）</em></span>
          <span class="wpstat-c ok"><b>{{ stats.with_photo }}</b><em>有照片·命中（种）</em></span>
          <span class="wpstat-c clickable" :class="stats.missing ? 'warn' : 'ok'"
                :title="stats.missing ? '点开看缺哪几个编码' : '没有缺口'"
                @click="stats.missing && (missOn = true)">
            <b>{{ stats.missing }}</b><em>缺口（种）<template v-if="stats.missing"> · 查看</template></em></span>
          <span class="wpstat-rate">命中占比 <b>{{ stats.hit_rate }}%</b></span>
          <!-- 「已采用」是唯一客户端状态，单独一格，采用/清空后要跟着变 -->
          <span class="wpstat-c"><b :class="{ ok: pickN }">{{ codeN }}</b><em>已采用（{{ pickN }} 张）</em></span>
          <span class="spacer"></span>
          <el-button size="small" text @click="moreOn = !moreOn">
            {{ moreOn ? '其他指标 ▴' : '其他指标 ▾' }}
          </el-button>
        </div>
        <div class="wpstat-bar" :title="'命中 ' + stats.with_photo + ' / 清单 ' + stats.codes_total">
          <i :style="{ width: stats.hit_rate + '%' }"></i>
        </div>
        <div v-if="moreOn" class="wpstat-row">
          <span class="wpstat-c"><b>{{ stats.in_lib }}</b><em>产品库已有（种）</em></span>
          <span class="wpstat-c"><b>{{ stats.photo_total }}</b><em>本柜照片（张）</em></span>
          <span class="wpstat-c ok"><b>{{ stats.photo_linked }}</b><em>其中已关联·命中（张）</em></span>
          <span class="wpstat-c std"><b>{{ stats.std_photos }}</b><em>其中标准图（张）</em></span>
          <span class="faint">本柜全量口径；下面列表是本次检索的范围，两者可能不同。</span>
        </div>
      </div>

      <div class="row">
        <span class="faint">{{ pickTip }}</span>
        <el-tag v-if="stats && !codes.length" type="warning" size="small">
          先完成②导入清单，才能挑核对照
        </el-tag>
      </div>

      <div class="wclbar" v-if="rp">
        <span class="faint">
          命中 {{ hitN }} · <a href="#" class="misslink" @click.prevent="missOn = true">缺口 {{ missN }}</a>
          · 已采用 {{ pickN }} 张
        </span>
        <span class="spacer"></span>
        <span class="faint">自动选图</span>
        <el-select v-model="strategy" size="small" style="width:260px" @change="onStrategy">
          <el-option v-for="s in strategies" :key="s.key" :label="s.label" :value="s.key" />
        </el-select>
        <el-button size="small" :disabled="!recN" @click="adoptAll">
          全部采用建议图{{ recN ? '（' + recN + '）' : '' }}
        </el-button>
        <el-button size="small" text :disabled="!pickN" @click="clearPicks">清空采用</el-button>
      </div>

      <div v-loading="looking" class="wcai-list">
        <div v-for="it in hitItems" :key="it.code_norm" class="wcai-item">
          <div class="wcai-head">
            <b class="code">{{ it.code }}</b>
            <span class="faint">{{ grpTip(it) }}</span>
            <el-button size="small" text :disabled="!recOf(it)" @click="adoptOne(it)">采用建议图</el-button>
          </div>
          <!-- 每个码命中的照片按「当前柜 / 标准图 / 历史柜」分档（grp 由后端
               随每张照片下发，前端只分组渲染，不本地重算哪批属于本柜） -->
          <template v-for="g in groupsOf(it)" :key="g.key">
            <div v-if="g.items.length" class="wcai-grp">
              <span class="wcai-grp-tag" :class="'g-' + g.key">
                {{ g.label }} · {{ g.items.length }} 张
              </span>
              <div class="wcai-shots">
                <div v-for="p in g.items" :key="p.photo_id"
                     class="wcai-shot" :class="{ pick: isPick(it.code_norm, p.photo_id) }"
                     :title="shotTitle(it, p)"
                     @click="togglePick(it.code_norm, p.photo_id)">
                  <img loading="lazy" :src="'/thumb/' + p.photo_id" :alt="it.code" />
                  <!-- 「看大图」独立角标：点图片本身仍是采用/取消（肌肉记忆不能改） -->
                  <span class="wcai-zoom" title="看大图"
                        @click.stop="zoom(p.photo_id, it.code || it.code_norm, p.taken_at)">⤢</span>
                  <button type="button" style="display:block;margin:2px auto;color:var(--el-color-primary);background:none;border:0;cursor:pointer"
                          @click.stop="pickOnly(it.code_norm, p.photo_id)">只用这张</button>
                  <span v-if="isPick(it.code_norm, p.photo_id)" class="rec mine">✓</span>
                  <span v-else-if="p.recommended" class="rec"
                        title="后端按当前策略推荐的这一张">建议</span>
                </div>
              </div>
            </div>
          </template>
        </div>
        <el-empty v-if="!looking && !hitItems.length"
                  description="没有命中的编码 —— 先在③导入照片，或换个自动选图策略再试" />
      </div>
    </div>

    <!-- ════ 监装照片（柜况④ / 卡车⑦）════ -->
    <div v-show="tab === 'sup'" class="wpane-sup">
      <div class="wd-h">
        监装照片
        <!-- 2026-10-25 老板：自动选的基础上手动改 —— 不再是「不动=自动取、
             一动=只剩手选的」二选一。自动值直接呈现成已选，增删都在其上。 -->
        <span class="faint">已按自动选好（④每类一张 · ⑦按固定顺序）—— 可再增删</span>
        <span class="spacer"></span>
        <el-button size="small" :disabled="!supTouched()" @click="resetSupAll">恢复自动</el-button>
      </div>
      <div class="faint" v-if="supErr">{{ supErr }}</div>
      <div v-else-if="supGroups && !supGroups.total" class="faint">
        本柜还没有已确认细分的监装照片。到<b>③照片</b>的「待确认细分」里给监装照打细分
        （或采用模型建议），确认完这里就能按柜况④ / 卡车⑦挑图。
      </div>
      <div v-else-if="!supGroups" class="faint">读取监装照片…</div>
      <div v-else class="wcai-list">
        <div class="supsec">
          ④ 柜况 —— 每类只选一张（点已选的那张 = 这一类不要）
        </div>
        <div v-for="s in condSlots" :key="'c-' + s.key" class="wcai-item">
          <div class="wcai-head">
            <b class="code">{{ s.label }}</b>
            <span class="faint">
              报告④ · 已选 {{ (wiz.conds[s.key] || []).length }}/1 ·
              候选 {{ s.items.length }} 张
            </span>
          </div>
          <div class="wcai-shots">
            <div v-for="p in s.items" :key="p.photo_id"
                 class="wcai-shot"
                 :class="{ pick: supPicked(s, p.photo_id),
                           off: supOff(s, p.photo_id) }"
                 :title="supTitle(s, p)"
                 @click="toggleSlot(s, p.photo_id)">
              <img loading="lazy" :src="'/thumb/' + p.photo_id" :alt="s.label" />
              <span class="wcai-zoom" title="看大图"
                    @click.stop="zoom(p.photo_id, s.label, p.taken_at)">⤢</span>
              <span v-if="supState(s.section, s.key, p.photo_id) === 'auto'" class="rec"
                    title="自动选的这张在报告里；点一下取消">自动</span>
              <span v-else-if="supState(s.section, s.key, p.photo_id) === 'mine'"
                    class="rec mine">✓④</span>
              <span v-else-if="supState(s.section, s.key, p.photo_id) === 'off'"
                    class="rec off" title="自动会选它，你已取消；点一下恢复">已取消</span>
            </div>
          </div>
        </div>

        <div class="supsec">
          ⑦ 卡车照片 —— 按下面的顺序印进报告（缺的档自动跳过）
        </div>
        <div v-for="s in truckSlots" :key="'t-' + s.key" class="wcai-item">
          <div class="wcai-head">
            <b class="code">{{ s.label }}</b>
            <span class="faint">
              报告⑦ 第 {{ slotNo(s) }} 档 ·
              已选 {{ (supSel[s.key] || []).length }}/{{ s.cap == null ? '不限' : s.cap }}
              · 候选 {{ s.items.length }} 张
            </span>
            <span v-if="undecidedN(s)" class="faint hint">
              · 其中 {{ undecidedN(s) }} 张标的是别的档：点一张 = 确认它属于本档
              （改标成「{{ tagName(s.confirm_tag) }}」）
            </span>
          </div>
          <div class="wcai-shots">
            <div v-for="p in s.items" :key="p.photo_id"
                 class="wcai-shot"
                 :class="{ pick: supPicked(s, p.photo_id),
                           off: supOff(s, p.photo_id),
                           undecided: p.auto === false }"
                 :title="supTitle(s, p)"
                 @click="onSupClick(s, p)">
              <img loading="lazy" :src="'/thumb/' + p.photo_id" :alt="s.label" />
              <span class="wcai-zoom" title="看大图"
                    @click.stop="zoom(p.photo_id, s.label, p.taken_at)">⤢</span>
              <span v-if="p.auto === false" class="rec undecided"
                    :title="'现在标的是「' + tagName(p.tag) + '」；点它 = 改标成「'
                            + tagName(s.confirm_tag) + '」并放进报告'">
                {{ undecidedBadge(p) }}</span>
              <span v-else-if="supState(s.section, s.key, p.photo_id) === 'auto'" class="rec"
                    title="自动选的这张在报告里；点一下取消">自动</span>
              <span v-else-if="supState(s.section, s.key, p.photo_id) === 'mine'"
                    class="rec mine">✓⑦</span>
              <span v-else-if="supState(s.section, s.key, p.photo_id) === 'off'"
                    class="rec off" title="自动会选它，你已取消；点一下恢复">已取消</span>
            </div>
          </div>
        </div>
      </div>
    </div>

    <!-- 缺口清单（2026-10-24 老板需求 7）：不能只给一个数字，要说清缺哪个编码、
         缺在哪（库内没这个码 / 有码但没照片 / 照片在别的批次）。数据源就是
         下面列表用的同一份 rp.items（found=false 的那些），不另算一套。 -->
    <el-dialog v-model="missOn" title="缺口清单" width="720px">
      <div class="faint" style="margin-bottom:8px">
        共 {{ missItems.length }} 个清单编码在本次检索范围里没有可用照片。
        按「原因」列处理：库内没这个码 → 先导入产品；有码没照片 → 去③拍/导；
        照片在别的批次 → 换自动选图策略或把批次加上。
      </div>
      <el-table :data="missItems" size="small" border max-height="420">
        <el-table-column prop="code" label="编码" width="180" />
        <el-table-column prop="name" label="品名" min-width="150">
          <template #default="{ row }"><span class="faint">{{ row.name || '—' }}</span></template>
        </el-table-column>
        <el-table-column prop="reason" label="原因" min-width="220" />
        <el-table-column label="库内照片" width="96" align="right">
          <template #default="{ row }">{{ row.in_container == null ? '—' : row.in_container }}</template>
        </el-table-column>
      </el-table>
      <template #footer>
        <el-button @click="missOn = false">关闭</el-button>
      </template>
    </el-dialog>

    <!-- ⚠️ 属性名必须是 taken-at（PhotoViewer 的 prop 是 takenAt）。
         写成 :taken 不会报错、只是**静默不生效** —— ④里放大照片顶栏永远没有时间。 -->
    <PhotoViewer v-if="viewerSrc" :src="viewerSrc" :cap="viewerCap" :taken-at="viewerTaken"
                 :pid="viewerPid" @close="viewerSrc = ''" @detail="openDrawer" />
    <PhotoDrawer v-if="drawerPid" :pid="drawerPid" @close="drawerPid = ''" />
  </div>
</template>

<script setup>
/* StepPicks.vue —— ④选图：给报告挑用图
 *
 * 两块：预检照片（编码核对照）与监装照片（④ 每槽一张 / ⑦ 按槽位分档）。
 *
 * 🔴 编码池全自动：进④自动载清单编码并检索（老板 10-11 去掉了手动按钮）。
 * 🔴 三态语义（10-11 定，写错会让「⑦不要卡车照片」变成自动全选）：
 *   trucks: [] 是「明确一张都不要」，**没动过则不带键**（后端自动取）。
 *   这个「动过没有」由 supTouched()（localStorage 有键）判定，不靠数组空不空。
 * 🔴 监装 = 自动选的基础上手动改（2026-10-25 老板）：进④没动过时把后端
 *   自动值**呈现成已选**（initSupAuto + applySupAuto，不落盘），用户在其上
 *   增删；真动了才 saveSup（⑤ 传显式）。UI 三层态 supState：
 *   auto=自动来的还在 / mine=手动加的 / off=自动被取消（半透明）。
 * 🔴 2026-10-27 老板改口径：④ 四槽**每槽只选一张**（原「不限一张」作废）；
 *   ⑦ 固定叙事顺序（车头1 / 带柜号侧面1 / 其他侧面2 / 空柜≤3 / 装柜过程
 *   不限 / 其他 / 锁门1）。槽位定义由后端下发（schema.CONDITION_SLOTS /
 *   TRUCK_SLOTS 唯一真源），前端按 slots 渲染、按 cap 限张数，不抄第二份。
 * 🔴 统计条数字全部来自后端 progress.steps.picks.stats，前端不重算。
 * 🔴 分组口径（哪些 tag 算柜况、哪些进⑦、tag 中文名）由后端下发，不抄第二份。
 * 🔴 预检候选按「当前柜 / 标准图 / 历史柜」分档（2026-10-24）：档位键 grp
 *    由 report_lookup 随每张照片下发，前端只分组渲染、不本地重算。 */
import { ref, computed, watch, onMounted } from 'vue'
import { ElMessage, ElMessageBox } from 'element-plus'
import { post, api } from '../../api.js'
import { SUPTAGS } from '../../lib/core.js'
import {
  wiz, pickCount, condCount, supTouched, savePicks, loadPicks,
  saveSup, loadSup, resetSup, initSupAuto, applySupAuto, supState,
  buildSupSel, flattenSupSel, getPickTab, setPickTab,
} from '../../lib/wizardStore.js'
import PhotoViewer from '../PhotoViewer.vue'
import PhotoDrawer from '../PhotoDrawer.vue'

const props = defineProps({
  cid: { type: String, required: true },
  stats: { type: Object, default: null },
})
const emit = defineEmits(['picked'])

const tab = ref(getPickTab())
const rp = ref(null)
const looking = ref(false)
const moreOn = ref(false)
const strategy = ref(wiz.strategy || 'balanced')
const codes = ref([])
const supGroups = ref(null)
/* ⑦ 的槽位选中集合 {槽位键: [photo_id,...]}：UI 渲染与 cap 都靠它；
   wiz.trucks 由它按「槽位顺序 + 槽内时间升序」拍平（保存/传后端的就是那份） */
const supSel = ref({})
const supErr = ref('')
const viewerSrc = ref('')
const viewerCap = ref('')
const viewerTaken = ref('')
const viewerPid = ref('')
const drawerPid = ref('')

/* 策略清单由后端下发（lookup 返回的 strategies）—— 不在前端抄一份 */
const strategies = computed(() => {
  const l = (rp.value && rp.value.strategies) || wiz.strategies
  return (l && l.length) ? l : [{ key: 'balanced', label: '均衡（标准图 / 最新 / 高清 综合打分）' }]
})
/* 预检 tab 的「已采用」只算编码采用（pickCount）—— trucks/conds 现在会把
   监装自动值呈现成已选（2026-10-25），混进来会让「我没采用啊」的困惑。 */
const pickN = computed(() => pickCount())
const codeN = computed(() => Object.keys(wiz.picks).length)
const hitItems = computed(() => ((rp.value && rp.value.items) || []).filter((x) => x.found))
const missOn = ref(false)
const missItems = computed(() => ((rp.value && rp.value.items) || []).filter((x) => !x.found))
const hitN = computed(() => hitItems.value.length)
const missN = computed(() => ((rp.value && rp.value.items) || []).filter((x) => !x.found).length)
const recN = computed(() => hitItems.value.filter((it) => recOf(it)).length)
const pickTip = computed(() => (pickN.value
  ? '已采用 ' + pickN.value + ' 张，会作为报告⑥的用图'
  : '还没标记采用 —— 不标记也能出报告（按编码自动取图）'))

const isPick = (code, pid) => (wiz.picks[code] || []).map(String).includes(String(pid))
const recOf = (it) => ((it.photos || []).find((p) => p.recommended) || null)

/* ── 分档（2026-10-24 老板要求）：每个码命中的照片按
   「当前柜 / 标准图 / 历史柜」分开展示 ──
   grp 由后端 report_lookup 随每张照片下发（cur/std/his）—— 前端只按键
   分组渲染，**不本地重算**「哪个批次属于本柜」：本地算一套必然与后端
   stats/列表漂移（同源铁律）。顺序即展示优先级：本柜 → 标准图 → 历史柜。 */
const PICK_GROUPS = [
  { key: 'cur', label: '当前柜' },
  { key: 'std', label: '标准图' },
  { key: 'his', label: '历史柜' },
]
const groupsOf = (it) => PICK_GROUPS.map((g) => ({
  key: g.key, label: g.label,
  items: (it.photos || []).filter((p) => p.grp === g.key),
}))
const grpCount = (it, k) => (it.photos || []).filter((p) => p.grp === k).length
/* 头部一行扫描用：总数 + 非空档位概览（哪个件本柜没拍，一眼看到） */
const grpTip = (it) => {
  const parts = []
  if (grpCount(it, 'cur')) parts.push('本柜 ' + grpCount(it, 'cur'))
  if (grpCount(it, 'std')) parts.push('标准图 ' + grpCount(it, 'std'))
  if (grpCount(it, 'his')) parts.push('历史柜 ' + grpCount(it, 'his'))
  return (it.photo_count || (it.photos || []).length) + ' 张可用'
    + (parts.length ? '（' + parts.join(' / ') + '）' : '')
    + ' · 本编码已选 ' + (wiz.picks[it.code_norm] || []).length + ' 张'
}
function shotTitle(it, p) {
  const base = isPick(it.code_norm, p.photo_id) ? '取消采用' : '设为报告用图'
  return base + (p.reasons && p.reasons.length ? '：' + p.reasons[0] : '')
}

function pickOnly(code, pid) {
  wiz.picks[code] = [String(pid)]
  savePicks()
  emit('picked')
}

function togglePick(code, pid) {
  const arr = wiz.picks[code] || (wiz.picks[code] = [])
  const i = arr.map(String).indexOf(String(pid))
  if (i >= 0) arr.splice(i, 1)
  else arr.push(String(pid))
  if (!arr.length) delete wiz.picks[code]
  savePicks()
  emit('picked')
}

function adoptOne(it) {
  const rec = recOf(it)
  if (!rec) return
  wiz.picks[it.code_norm] = [String(rec.photo_id)]
  savePicks()
  emit('picked')
}

async function adoptAll() {
  const withRec = hitItems.value.filter((it) => recOf(it))
  if (!withRec.length) { ElMessage.warning('这次检索没有带「建议采用」的结果'); return }
  /* 覆盖前必须确认：手动挑过的往往是老板特意选的 */
  if (pickN.value) {
    try {
      await ElMessageBox.confirm(
        '把 ' + withRec.length + ' 个编码全部设为建议图？\n\n会覆盖你已手动指定的 '
        + pickN.value + ' 张用图。', '全部采用建议图', { type: 'warning' })
    } catch { return }
  }
  withRec.forEach((x) => {
    const rec = recOf(x)
    if (rec) wiz.picks[x.code_norm] = [String(rec.photo_id)]
  })
  savePicks()
  emit('picked')
  ElMessage.success('已批量采用 ' + withRec.length + ' 个编码的建议图')
}

async function clearPicks() {
  if (pickN.value) {
    try {
      await ElMessageBox.confirm('清空本柜已选的全部用图？', '清空采用', { type: 'warning' })
    } catch { return }
  }
  Object.keys(wiz.picks).forEach((k) => delete wiz.picks[k])
  savePicks()
  emit('picked')
  ElMessage.success('已清空采用')
}

/* ── 监装候选：④ 每槽单选 / ⑦ 按槽位分档（2026-10-27 老板口径）
   槽位定义（顺序、张数、来源标签）全部由后端 /supervision-photos 的
   slots 下发 —— 前端不抄第二份，改口径只改 schema.**
   ④：每槽只选一张，点已选那张 = 这一类不要（conds[key] = []）。
   ⑦：每槽有 cap（车头/带柜号侧面/锁门 1 张、其他侧面 2 张、空柜最多 3 张、
   装柜过程不限）；
      满员再点新的会**挤掉最早加的那张**（勾新的自动替换旧的）。
      wiz.trucks 按「槽位顺序 + 槽内拍摄时间升序」拍平，报告照这个顺序印。 */
const condSlots = computed(() => (supGroups.value?.slots || [])
  .filter((s) => s.section === 'cond'))
/* ⑦ 只渲染有候选的档：报告里缺档本来就不出现（老板口径），界面上摆一排
   「候选 0 张」只会让人以为漏标了。档号仍按完整槽位顺序算（第 N 档不变）。 */
const truckSlotsAll = computed(() => (supGroups.value?.slots || [])
  .filter((s) => s.section === 'truck'))
const truckSlots = computed(() => truckSlotsAll.value
  .filter((s) => (s.items || []).length))
const slotNo = (s) => {
  const i = truckSlotsAll.value.findIndex((x) => x.key === s.key)
  return i < 0 ? '' : i + 1
}
const supPicked = (s, pid) => (s.section === 'cond'
  ? (wiz.conds[s.key] || []).map(String).includes(String(pid))
  : (supSel.value[s.key] || []).map(String).includes(String(pid)))
const supOff = (s, pid) => supState(s.section, s.key, pid) === 'off'
/* 兜底候选：细分不属于本档（后端 items[].auto === false）—— 未分侧的老照片、
   或者一张面拍了多张全标成「带柜号」时另一档的候选。系统不猜它属于哪一档，
   要让老板点一下确认。 */
const undecidedN = (s) => (s.items || []).filter((p) => p.auto === false).length
const tagName = (k) => SUPTAGS[k] || k || '未标注'
const undecidedBadge = (p) => (p.tag === 'container_side' ? '未分侧' : '待指认')

function supTitle(s, p) {
  const pid = p.photo_id
  const st = supState(s.section, s.key, pid)
  if (st === 'auto') return '自动选的这张在报告里；点一下取消'
  if (st === 'mine') return '手动挑的这张在报告里；点一下取消'
  if (st === 'off') return '自动会选它，你已取消；点一下恢复'
  if (s.section === 'cond') return '选这张当报告④「' + s.label + '」'
  if (p.auto === false) {
    return '这张现在标的是「' + tagName(p.tag) + '」。点它 = 确认它属于本档'
      + '（会把照片细分改成「' + tagName(s.confirm_tag) + '」，并放进报告⑦「'
      + s.label + '」）'
  }
  const cap = s.cap == null ? '' : '（该档最多 ' + s.cap + ' 张）'
  return '加进报告⑦「' + s.label + '」' + cap
}

/* 侧面照两档互为兜底：点别档的照片 = 人工确认它其实属于本档。
   🔴 2026-10-28 老板两次现场：
   · M 柜 3 张侧面照全标 container_side（未分侧）→「带柜号」档没候选，
     点一张确认它是拍到柜号那面，其余 2 张继续待「其他侧面」；
   · MRSU2065286 4 张全标 container_side_no →「其他侧面」档没候选，
     反着点 2 张确认它们是另一面。
   系统绝不猜，只把「老板点了」翻译成 supervision_tag 写入。 */
async function designateSlot(s, p) {
  const pid = String(p.photo_id)
  const target = s.confirm_tag
  if (!target) { toggleSlot(s, pid); return }
  if (supPicked(s, pid)) { toggleSlot(s, pid); return }   // 已选 → 只是取消，不动细分
  try {
    await post('/api/photos/supervision-tag',
      { photo_ids: [pid], tag: target })
  } catch (e) {
    ElMessage.error('改标注为「' + tagName(target) + '」失败：' + e.message)
    return
  }
  ElMessage.success('已标为「' + tagName(target) + '」并放进报告⑦')
  await loadSupPhotos()          // 细分变了 → 它从别档挪到本档
  const cur = (supSel.value[s.key] || []).map(String)
  if (!cur.includes(pid)) {
    if (s.cap != null && cur.length >= s.cap) cur.shift()
    cur.push(pid)
    supSel.value = { ...supSel.value, [s.key]: cur }
    wiz.trucks = flattenSupSel(truckSlots.value, supSel.value)
    saveSup()
  }
  emit('picked')
}

function onSupClick(s, p) {
  if (s.section === 'truck' && p.auto === false) { designateSlot(s, p); return }
  toggleSlot(s, p.photo_id)
}

function toggleSlot(s, pid) {
  const k = String(pid)
  if (s.section === 'cond') {
    const cur = (wiz.conds[s.key] || []).map(String)
    /* 单选：点已选的 = 这一类留空（明确不要），点别的 = 直接替换 */
    wiz.conds[s.key] = cur.includes(k) ? [] : [k]
  } else {
    const cur = (supSel.value[s.key] || []).map(String)
    const i = cur.indexOf(k)
    if (i >= 0) cur.splice(i, 1)
    else {
      if (s.cap != null && cur.length >= s.cap) cur.shift()   // 挤掉最早加的
      cur.push(k)
    }
    supSel.value = { ...supSel.value, [s.key]: cur }
    wiz.trucks = flattenSupSel(truckSlots.value, supSel.value)
  }
  saveSup()          /* 写键 = 「动过」，⑤ 靠它决定传不传 trucks/conds */
  emit('picked')
}

async function resetSupAll() {
  try {
    await ElMessageBox.confirm(
      '清掉监装照片的人工指定？\n\n报告④回到每类一张、⑦回到固定顺序的自动选图。',
      '恢复自动', { type: 'warning' })
  } catch { return }
  resetSup()
  loadSupPhotos()
  emit('picked')
  ElMessage.success('监装照片已恢复自动取图')
}

async function loadSupPhotos() {
  if (!props.cid) { supGroups.value = null; return }
  supErr.value = ''
  try {
    supGroups.value = await api('/api/containers/' + props.cid + '/supervision-photos')
    /* 2026-10-25 老板：自动选的基础上手动改 —— 没动过就把后端自动值
       （④每槽一张 / ⑦按槽位顺序）呈现成「已选」，用户在其上增删。
       ⚠️ 只 initSupAuto + applySupAuto，**不 saveSup**：用户什么都不点，
       ⑤ 仍不传 trucks/conds 键、走后端自动，界面呈现与报告结果同源。 */
    if (supGroups.value && !supTouched()) {
      initSupAuto(supGroups.value)
      applySupAuto()
    }
    /* ⑦ 的分槽选中集合从 wiz.trucks 反推（落盘的、自动的都走这条）
       —— 渲染与 cap 都按槽位，wiz.trucks 始终是拍平后的最终顺序 */
    supSel.value = buildSupSel(supGroups.value?.slots || [], wiz.trucks)
  } catch (e) {
    supGroups.value = null
    supErr.value = '读取监装照片失败：' + e.message
  }
}

async function loadCodes() {
  try {
    const d = await api('/api/containers/' + props.cid + '/checklist')
    const seen = new Set()
    codes.value = (d.items || [])
      .filter((r) => r.code_norm && !seen.has(r.code_norm) && seen.add(r.code_norm))
      .map((r) => r.code_norm)
  } catch {
    codes.value = []
  }
}

async function lookup(quiet) {
  if (!codes.value.length) {
    if (!quiet) ElMessage.warning('还没有清单编码 —— 先到②导入清单')
    rp.value = null
    return
  }
  looking.value = true
  try {
    const r = await post('/api/report/lookup', {
      codes: codes.value, container_id: props.cid,
      std_only: false, std_prefer: true, strategy: strategy.value,
    })
    rp.value = r
    if (r.strategies && r.strategies.length) wiz.strategies = r.strategies
    wiz.strategy = strategy.value
    emit('picked')
    if (!quiet) ElMessage.success('命中 ' + r.matched + ' · 缺口 ' + r.missing)
  } catch (e) {
    if (!quiet) ElMessage.error('检索失败：' + e.message)
  } finally {
    looking.value = false
  }
}

/* 切策略 → 按新策略重算「建议采用」的那一张 */
async function onStrategy(v) {
  strategy.value = v
  await lookup(true)
  const lb = (strategies.value.find((s) => s.key === v) || {}).label || v
  ElMessage.success('已切换为「' + lb + '」，建议图已重算')
}

function onTab(t) {
  setPickTab(t)
  /* 切到监装时顺手重拉候选（③里可能刚确认过细分，候选分组会变） */
  if (t === 'sup') loadSupPhotos()
}

function zoom(pid, cap, taken) {
  viewerPid.value = String(pid)
  viewerSrc.value = '/img/' + pid
  viewerCap.value = cap || ''
  viewerTaken.value = taken || ''
}
function openDrawer(pid) {
  viewerSrc.value = ''
  drawerPid.value = pid
}

/* 每个柜只自动载一次编码池 + 检索一次（避免每次进④都重跑） */
watch(() => props.cid, async (id) => {
  rp.value = null
  supGroups.value = null
  loadPicks()
  loadSup()
  wiz.lpFor = ''
  if (!id) return
  await loadCodes()
  await loadSupPhotos()
  if (wiz.lpFor !== id) {
    wiz.lpFor = id
    await lookup(true)
  }
})

onMounted(async () => {
  loadPicks()
  loadSup()
  await loadCodes()
  await loadSupPhotos()
  wiz.lpFor = props.cid
  await lookup(true)
})

/* 父组件的「重新检索」按钮 */
defineExpose({
  reload: async () => {
    await loadCodes()
    await loadSupPhotos()
    await lookup(true)
  },
})
</script>

<style scoped>
.w-picks { display: flex; flex-direction: column; gap: 8px; }
.wd-h { display: flex; align-items: center; gap: 8px; font-weight: 600; }
.wd-h .spacer { flex: 1; }
.faint { color: var(--el-text-color-secondary); font-size: 12px; font-weight: normal; }
.row { display: flex; align-items: center; gap: 8px; }
.ptab-seg { margin-bottom: 6px; }
/* 柜级统计条 */
.wpstat { margin-bottom: 8px; }
.wpstat-row { display: flex; align-items: center; gap: 14px; flex-wrap: wrap; }
.wpstat-row .spacer { flex: 1; }
.wpstat-c { display: inline-flex; align-items: baseline; gap: 4px; }
.wpstat-c b { font-size: 17px; }
.wpstat-c em { font-style: normal; font-size: 12px; color: var(--el-text-color-secondary); }
.wpstat-c.ok b { color: var(--el-color-success); }
.wpstat-c.warn b { color: var(--el-color-warning); }
.wpstat-c.std b { color: var(--el-color-primary); }
.wpstat-rate { font-size: 12px; color: var(--el-text-color-secondary); }
.wpstat-bar { height: 6px; background: var(--el-fill-color); border-radius: 3px; margin: 6px 0; }
.wpstat-bar i { display: block; height: 100%; background: var(--el-color-primary); border-radius: 3px; }
.wclbar { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; margin: 6px 0; }
.wclbar .spacer { flex: 1; }
.wcai-list { margin-top: 6px; }
.wcai-item { padding: 8px 0; border-bottom: 1px solid var(--el-border-color-lighter); }
/* ④/⑦ 分段小标题：两章口径不同（每槽一张 vs 有张数上限的固定顺序），
   不加分隔线时连着十几档看下去会分不清哪档属于哪一章。 */
.supsec { margin: 14px 0 6px; font-size: 12px; font-weight: 600;
  color: var(--el-text-color-regular); }
.supsec:first-child { margin-top: 4px; }
.wcai-head { display: flex; align-items: center; gap: 8px; margin-bottom: 6px; }
.wcai-head .code { font-family: ui-monospace, Menlo, Consolas, monospace; }
.wcai-shots { display: flex; gap: 8px; flex-wrap: wrap; }
/* 分档标签：当前柜（主色，报告⑥的主角）/ 标准图（琥珀）/ 历史柜（中性灰） */
.wcai-grp { margin-bottom: 6px; }
.wcai-grp-tag {
  display: inline-block; font-size: 11px; line-height: 18px;
  padding: 0 7px; border-radius: 3px; margin-bottom: 4px;
  background: var(--el-fill-color); color: var(--el-text-color-regular);
}
.wcai-grp-tag.g-cur { background: var(--el-color-primary-light-8); color: var(--el-color-primary); }
.wcai-grp-tag.g-std { background: var(--el-color-warning-light-8); color: var(--el-color-warning); }
.wcai-grp-tag.g-his { background: var(--el-fill-color); color: var(--el-text-color-secondary); }
.wcai-shot { position: relative; cursor: pointer; }
.wcai-shot img {
  width: 110px; height: 82px; object-fit: cover; border-radius: 4px;
  border: 2px solid transparent;
}
.wcai-shot.pick img { border-color: var(--el-color-primary); }
/* off = 自动会选它、用户取消了（2026-10-25）：半透明 + 「已取消」角标，
   一眼看到「不动时会进报告、我把它撤了」，点一下恢复。 */
.wcai-shot.off img { opacity: .45; }
.wcai-zoom {
  position: absolute; top: 2px; right: 4px; color: #fff; font-size: 13px;
  text-shadow: 0 1px 3px rgba(0, 0, 0, .7); cursor: zoom-in;
}
.rec {
  position: absolute; left: 2px; bottom: 2px; font-size: 11px;
  background: rgba(0, 0, 0, .6); color: #fff; padding: 0 5px; border-radius: 3px;
}
.rec.mine { background: var(--el-color-primary); }
.rec.off { background: rgba(0, 0, 0, .6); color: #ffd29a; }
/* 未分侧的老照片：虚线框 + 角标，暗示「点它才算表态」 */
.wcai-shot.undecided img { border-style: dashed; }
.rec.undecided { background: rgba(230, 162, 60, .9); color: #2b1a00; }
.hint { color: var(--el-color-warning); }
</style>
<style scoped>
/* 缺口可点：统计条那格 + 工具栏里的小链接 */
.wpstat-c.clickable { cursor: pointer; }
.wpstat-c.clickable:hover b { text-decoration: underline; }
.misslink { color: var(--el-color-warning); text-decoration: none; }
.misslink:hover { text-decoration: underline; }
</style>
