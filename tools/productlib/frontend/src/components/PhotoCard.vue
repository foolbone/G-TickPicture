<template>
  <div class="shot" :data-id="photo.id"
       :class="{ inval: photo.is_invalid, 'sel-on': selected, compact }"
       @click="$emit('click', photo.id)">
    <img loading="lazy" :src="photo.thumb" :alt="photo.file" />
    <!-- 分类角标：紧凑模式只留一个字（标/产/包/单/其/景），title 里给全称。
         原来是整条「产品·有编码」压到 9px 才塞得下，Windows 屏上笔画粘连。
         2026-10-24：老板先要求「产品·有编码/产品·无编码」展示层归一为
         「产品」，当天改口「还是分开吧」—— 两键各自显示全称、各自配色
         （k-label 松石青 / k-product 深靛蓝），title 给「分类：全称」。 -->
    <span class="badge" :class="kindCls(photo.photo_kind || 'unknown')"
          :title="kindTip(photo.photo_kind)">{{ compact ? kindShort(photo.photo_kind) : kindName(photo.photo_kind) }}</span>
    <!-- 右侧角标栈（2026-10-24）：关联徽标 + 无效章 + 待确认/新产品竖排。
         原来这几个都各自绝对定位在 right/top 6，同时出现就互相盖住——
         「未关联」和「待确认」是最常见的组合（待关联的产品图大概率
         同时带待确认角标），叠在一起两个都看不清。 -->
    <div class="bstk">
      <span v-if="linkState" class="lbadge" :class="linkState"
            :title="linkTip">{{ linkState === 'linked' ? '已关联' : '未关联' }}</span>
      <span v-if="photo.is_invalid" class="badge invalb"
            title="已标记无效：默认不出现在列表/候选/选图等工作队列">无效</span>
      <!-- 🔴 2026-10-24 修：这里原来写 v-for="t in flagBadges"，而 script 里
           只有 prop flags —— 遍历 undefined 静默不渲染，「待确认 / 新产品」
           角标自 Vue 移植起就没显示过（无异常、无告警链路，CDP 抓不到）。
           教训：模板标识符与 prop 名必须同名，或干脆别起两个名字。 -->
      <span v-for="t in flags" :key="t"
            class="fbadge" :class="t === 'cand' ? 'cand' : 'newp'"
            :title="t === 'cand' ? FLAG_TIP.cand : FLAG_TIP.newprod">{{ t === 'cand' ? '待确认' : '新产品' }}</span>
    </div>
    <div v-if="codes.length" class="codes">
      {{ photo.linked_codes?.length ? '关联' : '识别' }}：<b v-for="(c, i) in codes.slice(0, 3)" :key="i">{{ c }}</b>
      <span v-if="codes.length > 3"> +{{ codes.length - 3 }}</span>
    </div>
    <!-- 紧凑模式下 hover 才浮出：文件名 / 时间 / 大小 -->
    <div class="hinfo">
      <b>{{ photo.file }}</b>
      <i>{{ metaLine(photo) }}</i>
    </div>
    <div class="meta" :title="photo.file">{{ photo.file }}</div>
    <div class="meta faint">{{ metaLine(photo) }}</div>
  </div>
</template>

<script setup>
/* PhotoCard.vue —— 一张照片卡片（对应旧版 photos.js shotCard）
 *
 * ⚠️ 「待确认 / 新产品」角标**不在这里算**：那两个集合要全库模糊匹配 + OCR 聚合，
 * 冷缓存实测 6.6 秒（2738 张）。挂在列表主查询上会把首屏从 0.3s 拖成 6.6s。
 * 由父级在渲染后异步调 /api/photo-flags 补 flags（没到之前不显示，
 * 不是显示 0；两次都没算完就放弃 —— 不显示 ≠ 没有）。 */
import { computed } from 'vue'
import { kindCls, kindName, kindShort, kindTip, fmtTaken, fmtGap, diffSec, jparse,
         LINKABLE_KINDS } from '../lib/core.js'

const FLAG_TIP = {
  cand: '读出了像产品库里某个编码，但还没关联 —— 需要你判断要不要关联',
  newprod: '读出的编码产品库里没有 —— 需要你确认是不是新产品并入库',
}

const props = defineProps({
  photo: { type: Object, required: true },
  selected: { type: Boolean, default: false },
  flags: { type: Array, default: () => [] },   // ['cand'|'newprod']
  prevTaken: { type: String, default: '' },    // 传入则多显示「与上一张间隔」
  compact: { type: Boolean, default: false },  // 紧凑视图：隐藏常显信息，hover 才浮出
})
defineEmits(['click'])

const codes = computed(() => props.photo.linked_codes?.length ? props.photo.linked_codes : jparse(props.photo.vision_codes, []))

/* ── 关联状态徽标（2026-10-24 老板要求「③照片和照片库的缩略图上显示
   已关联和未关联徽标」）──
   口径与待关联队列同源（schema.LINKABLE_KINDS 白名单 + usage<>'监装'，
   与 /api/photos flag=unlinked 同一把筛子）：
   · 无效照片不挂 —— 整卡已降透明 + 无效章，它不在任何工作队列里
   · 非产品照不挂 —— 包装/清单/场景照本来就不关联产品（旧端同口径）
   · 未关联的监装照 / 已忽略照不挂「未关联」—— 它们不进待关联队列，
     挂了会把人引去找一张队列里根本没有的照片
   · 「已关联」是事实陈述（nlink>0），与用途/忽略无关 */
const linkState = computed(() => {
  const p = props.photo
  if (p.is_invalid) return null
  if (!LINKABLE_KINDS.includes(p.photo_kind || 'unknown')) return null
  if ((p.nlink || 0) > 0) return 'linked'
  if ((p.photo_usage || '') === '监装') return null
  if (p.photo_ignored) return null
  return 'unlinked'
})
const linkTip = computed(() => (linkState.value === 'linked'
  ? '已关联 ' + (props.photo.nlink || 0) + ' 个产品编码'
  : '产品图但还没关联编码 —— 待关联队列'))

function metaLine(p) {
  const tail = p.govern_state !== 'done'
    ? ' · ' + p.govern_state : ''
  const gap = props.prevTaken ? fmtGap(diffSec(props.prevTaken, p.taken_at)) : ''
  return fmtTaken(p.taken_at)
    + (gap ? ' · ' + gap : '')
    + ' · ' + p.size_mb + 'MB'
    + (p.nlink ? ' · 关联 ' + p.nlink : '')
    + tail
}
</script>

<style scoped>
/* 卡片样式对齐旧版 app.css（.shot 系列）：角标压在图上、紧凑模式 hover 浮出信息 */
.shot {
  position: relative; cursor: pointer; overflow: hidden;
  border: 1px solid var(--el-border-color-light); border-radius: 8px;
  background: var(--el-bg-color);
}
.shot img {
  width: 100%; height: 160px; object-fit: cover; display: block;
  background: var(--el-fill-color);
}
.shot .meta {
  padding: 6px 8px; font-size: 11px; color: var(--el-text-color-secondary);
  white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
}
.shot .badge {
  position: absolute; left: 6px; top: 6px; color: #fff;
  font-size: 11px; padding: 1px 6px; border-radius: 4px;
  background: rgba(0, 0, 0, .6);
}
/* 无效章：深岩灰实底。原来用 --el-color-info（浅灰）叠在整卡 opacity:.45 上，
   对比度跌破 2.5:1，等于隐形 —— 恰恰是最该被看见的那一个。
   2026-10-24：定位交给 .bstk 竖排栈（position 覆盖回 static），
   不再和右上角的关联徽标/待确认角标抢同一个坐标。 */
.shot .badge.invalb { position: static; background: var(--pl-invalid); }
/* 分类色走「第二轨」变量：松石青 / 深靛蓝 / 赤陶褐 / 皇家紫 / 钢青蓝 / 石板灰。
   都是深色实底，白字直接压得住，不用再加 .92 透明度。 */
.shot .badge.k-label { background: var(--k-label); }
.shot .badge.k-product { background: var(--k-product); }
.shot .badge.k-packaging { background: var(--k-packaging); }
.shot .badge.k-packing_list { background: var(--k-packing_list); }
.shot .badge.k-scene { background: var(--k-scene); }
.shot .badge.k-unknown { background: var(--k-unknown); }
/* 无效照片：整卡降透明 + 去色 —— 一眼看出「不在工作队列里」 */
.shot.inval { opacity: .45; }
.shot.inval img { filter: grayscale(.7); }
/* 选择模式：描边 + 左上角勾角 */
.shot.sel-on { outline: 2px solid var(--el-color-primary); outline-offset: -2px; }
.shot.sel-on::after {
  content: '✓'; position: absolute; left: 6px; top: 6px; z-index: 3;
  width: 20px; height: 20px; border-radius: 50%;
  background: var(--el-color-primary); color: #fff;
  font-size: 13px; line-height: 20px; text-align: center;
}
/* 编码条：图底部半透深底，编码用等宽高亮（字号跟全站 11px 下限一致） */
.shot .codes {
  position: absolute; left: 0; right: 0; bottom: 0;
  background: rgba(15, 18, 22, .74); color: #fff; font-size: 11px;
  padding: 2px 6px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
}
.shot .codes b { color: #ffd479; font-family: ui-monospace, Consolas, monospace; }
/* 紧凑模式：默认只留缩略图 + 单字分类角标 */
.shot.compact img { height: 96px; }
.shot.compact .meta, .shot.compact .codes { display: none; }
.shot.compact .badge { font-size: 11px; padding: 0 5px; line-height: 16px; left: 4px; top: 4px; }
/* 悬停浮层：**深色毛玻璃**，不是白雾。
   ⚠️ 原来常驻编码条是深黑底、hover 浮层却是 rgba(255,255,255,.97) 白底：
      鼠标在照片网格上快速划过时，卡片底部在「黑条」和「白雾」之间反复跳，
      像频闪。现在两层同色系（深底 + 白字），只是浮层加一层模糊，过渡才顺。 */
.shot .hinfo { display: none; }
.shot:hover .hinfo, .shot.compact:hover .hinfo {
  display: block; position: absolute; left: 0; right: 0; bottom: 0;
  padding: 14px 7px 6px; pointer-events: none; z-index: 2;
  background: linear-gradient(180deg, rgba(15, 23, 42, 0), rgba(15, 23, 42, .90) 35%);
  backdrop-filter: blur(2px);
  color: #f1f5f9;
  font-size: 11px; line-height: 1.45;
}
.shot .hinfo b { display: block; font-weight: 600; font-size: 11px; word-break: break-all; }
.shot .hinfo i { font-style: normal; color: #cbd5e1; font-size: 11px; }
/* 「待确认 / 新产品」角标：走 .bstk 竖排栈（定位在栈上，2026-10-24 起
   不再各自绝对定位 —— 与关联徽标同坐标会互叠）。
   两轨分开后，新产品用亮紫（--k-newprod）不再和选中态的蓝撞。 */
.fbadge {
  font-size: 11px; font-weight: 700; padding: 1px 6px;
  border-radius: 4px;
}
.fbadge.cand { background: var(--pl-warn); color: #fff; }
.fbadge.newp { background: var(--k-newprod); color: #fff; }

/* ── 右侧角标栈 + 关联徽标（2026-10-24）── */
.shot .bstk {
  position: absolute; right: 6px; top: 6px; z-index: 2;
  display: flex; flex-direction: column; align-items: flex-end; gap: 3px;
  pointer-events: none;
}
.shot.compact .bstk { right: 4px; top: 4px; }
/* 关联徽标：绿=已关联 / 琥珀=未关联。走第一轨状态色（--pl-ok / --pl-warn），
   与「待确认」的琥珀同轨 —— 未关联和待确认本来就是同一件事的两种说法。 */
.shot .lbadge {
  font-size: 11px; font-weight: 700; padding: 1px 6px;
  border-radius: 4px; color: #fff;
}
.shot .lbadge.linked { background: var(--pl-ok); }
.shot .lbadge.unlinked { background: var(--pl-warn); }
.shot.compact .lbadge { font-size: 11px; padding: 0 5px; line-height: 16px; }
</style>
