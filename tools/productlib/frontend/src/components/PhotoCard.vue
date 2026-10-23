<template>
  <div class="shot" :data-id="photo.id"
       :class="{ inval: photo.is_invalid, 'sel-on': selected, compact }"
       @click="$emit('click', photo.id)">
    <img loading="lazy" :src="photo.thumb" :alt="photo.file" />
    <!-- 分类角标：紧凑模式只留一个字（标/产/包/单/其/景），title 里给全称。
         原来是整条「产品·有编码」压到 9px 才塞得下，Windows 屏上笔画粘连。 -->
    <span class="badge" :class="kindCls(photo.photo_kind || 'unknown')"
          :title="'分类：' + kindName(photo.photo_kind)">{{ compact ? kindShort(photo.photo_kind) : kindName(photo.photo_kind) }}</span>
    <span v-if="photo.is_invalid" class="badge invalb"
          title="已标记无效：默认不出现在列表/候选/选图等工作队列">无效</span>
    <span v-for="t in flagBadges" :key="t"
          class="fbadge" :class="t === 'cand' ? 'cand' : 'newp'"
          :title="t === 'cand' ? FLAG_TIP.cand : FLAG_TIP.newprod">{{ t === 'cand' ? '待确认' : '新产品' }}</span>
    <div v-if="codes.length" class="codes">
      编码：<b v-for="(c, i) in codes.slice(0, 3)" :key="i">{{ c }}</b>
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
 * 由父级在渲染后异步调 /api/photo-flags 补 flagBadges（没到之前不显示，
 * 不是显示 0；两次都没算完就放弃 —— 不显示 ≠ 没有）。 */
import { computed } from 'vue'
import { kindCls, kindName, kindShort, fmtTaken, fmtGap, diffSec, jparse } from '../lib/core.js'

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

const codes = computed(() => jparse(props.photo.vision_codes, []))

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
   对比度跌破 2.5:1，等于隐形 —— 恰恰是最该被看见的那一个。 */
.shot .badge.invalb { background: var(--pl-invalid); left: auto; right: 6px; }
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
/* 「待确认 / 新产品」角标放右上：分类角标在左上，两个叠一起就都看不清。
   两轨分开后，新产品用亮紫（--k-newprod）不再和选中态的蓝撞。 */
.fbadge {
  position: absolute; right: 6px; top: 6px; z-index: 2;
  font-size: 11px; font-weight: 700; padding: 1px 6px;
  border-radius: 4px; pointer-events: none;
}
.fbadge.cand { background: var(--pl-warn); color: #fff; }
.fbadge.newp { background: var(--k-newprod); color: #fff; }
</style>
