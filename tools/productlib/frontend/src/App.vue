<template>
  <el-container class="app-layout">
    <!-- 侧栏可收起：照片库网格一屏放十几张时，216px 常驻侧栏把可视宽度吃掉一截，
         现场又要往右看表格。收起后只留图标（56px），悬停出中文提示。
         状态落 localStorage —— 收起是个人偏好，不是业务数据。 -->
    <el-aside :width="collapsed ? '56px' : '216px'" class="app-aside"
              :class="{ folded: collapsed }">
      <!-- 品牌区兼首页入口。折叠态只留「集」字，hover 出全名。 -->
      <router-link to="/home" class="app-logo" :class="{ folded: collapsed }"
                   :title="collapsed ? '集刻 · 产品库' : ''">
        <template v-if="collapsed">集</template>
        <template v-else>集刻 · 产品库</template>
      </router-link>

      <!-- 2026-10-23 信息架构收敛（设计审查 4.2）：
           原来 5 个一级项 + 底部「常用入口」3 个子项 = 8 个入口，其中
           照片批次/新产品确认/柜作业 都是**页内第二视图**的重复地址
           （/batches 是照片库的「批次」页签、/review 是产品确认、/wizard 是
           柜列表点柜号后的作业视图）。同一个功能两个地址，刷新和后退行为
           还各不相同。
           现在：三个次级入口全部下线 —— 批次在照片库的「批次」页签、
           新产品在「产品库」页签、柜作业由柜列表点进去；概览升为一级项
           （原来只能点左上角静态标题，等于隐形入口）。
           留下的 6 项每一项都对应唯一地址。 -->
      <el-menu class="app-menu" :default-active="active" :collapse="collapsed"
               :collapse-transition="false" router>
        <el-menu-item index="/home" title="概览">
          <el-icon><Odometer /></el-icon><template #title>概览</template>
        </el-menu-item>
        <el-menu-item index="/containers" title="柜">
          <el-icon><Box /></el-icon><template #title>柜</template>
        </el-menu-item>
        <el-menu-item index="/products" title="产品库">
          <el-icon><Goods /></el-icon>
          <template #title>
            产品库
            <span v-if="discovery.count != null" class="nav-count"
                  :class="{ zero: discovery.count === 0 }"
                  title="新产品确认待审数量">{{ discovery.count }}</span>
          </template>
        </el-menu-item>
        <el-menu-item index="/photos" title="照片库">
          <el-icon><Picture /></el-icon><template #title>照片库</template>
        </el-menu-item>
        <el-menu-item index="/report" title="报告档案">
          <el-icon><Document /></el-icon><template #title>报告档案</template>
        </el-menu-item>
        <!-- 2026-10-24 老板需求 2：供应商独立成一级功能（原来藏在设置页里，
             建柜要选供应商还得跑到设置页去找）。 -->
        <el-menu-item index="/suppliers" title="供应商">
          <el-icon><OfficeBuilding /></el-icon><template #title>供应商</template>
        </el-menu-item>
        <el-menu-item index="/settings" title="设置">
          <el-icon><Setting /></el-icon><template #title>设置</template>
        </el-menu-item>
      </el-menu>

      <div class="app-foot">
        <template v-if="!collapsed">
          Vue 3 改造分支 · 旧版仍可用<br />
          <a href="/">返回旧版 →</a>
        </template>
      </div>

      <!-- 收起/展开按钮：放侧栏底边常驻，收起后也能再展开回来 -->
      <button class="fold-btn" type="button" @click="toggle"
              :title="collapsed ? '展开侧栏' : '收起侧栏'"
              :aria-label="collapsed ? '展开侧栏' : '收起侧栏'">
        <el-icon><component :is="collapsed ? 'DArrowRight' : 'DArrowLeft'" /></el-icon>
      </button>
    </el-aside>
    <el-main class="app-main">
      <div class="app-scroll">
        <router-view />
      </div>
    </el-main>
  </el-container>
</template>

<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import {
  Odometer, Box, Goods, Picture, Document, Setting, OfficeBuilding,
  DArrowLeft, DArrowRight,
} from '@element-plus/icons-vue'
import { useRoute } from 'vue-router'
import { discovery, loadDiscoveryCount } from './lib/productsStore.js'
import { bus } from './lib/photosStore.js'

const route = useRoute()
/* 菜单高亮：/containers/:cid/:step 仍归到「柜」这一项。 */
const active = computed(() => (
  route.path === '/containers' || route.path.startsWith('/containers/')
    ? '/containers'
    : route.path
))

/* 收起状态：存localStorage（个人视图偏好，不上后端） */
const FOLD_KEY = 'plSideFold'
const collapsed = ref(false)
try { collapsed.value = localStorage.getItem(FOLD_KEY) === '1' } catch { collapsed.value = false }
watch(collapsed, (v) => {
  try { localStorage.setItem(FOLD_KEY, v ? '1' : '0') } catch { /* 隐私模式 */ }
})
function toggle() { collapsed.value = !collapsed.value }

/* 待审角标不阻塞首屏：/api/discover 冷聚合较慢，放到挂载后后台取；
   产品变更时再刷新。数字只用于导航提示，打开页签仍以列表接口为准。 */
let offProductsChanged = null
let countTimer = null
onMounted(() => {
  countTimer = setTimeout(loadDiscoveryCount, 400)
  offProductsChanged = bus.on('products:changed', () => loadDiscoveryCount(true))
})
onBeforeUnmount(() => {
  if (countTimer) clearTimeout(countTimer)
  if (offProductsChanged) offProductsChanged()
})
</script>

<style scoped>
/* 侧栏是深色（--pl-navy，见 styles.css），所以这一层所有文字/分隔线都得
   按暗底配色走；边框一律用半透明白，别用浅灰线（在深蓝上会发脏）。 */
.app-foot { padding: 12px 20px; font-size: 11px; color: var(--pl-navy-muted); line-height: 1.7;
  border-top: 1px solid rgba(255, 255, 255, .08); margin-top: auto; }
.app-foot a { color: #7dd3fc; }
.nav-count { display: inline-flex; align-items: center; justify-content: center;
  min-width: 18px; height: 18px; padding: 0 5px; margin-left: 6px;
  border-radius: 999px; background: var(--pl-warn); color: #fff;
  font-size: 11px; line-height: 18px; font-weight: 700; }
.nav-count.zero { background: rgba(255, 255, 255, .14); color: #cbd5e1; }
/* 收起/展开按钮：底边常驻，收起后仍能展开回来 */
.fold-btn {
  flex: 0 0 auto; width: 100%; height: 34px; cursor: pointer;
  display: flex; align-items: center; justify-content: center;
  background: transparent; color: var(--pl-navy-muted);
  border: 0; border-top: 1px solid rgba(255, 255, 255, .08);
}
.fold-btn:hover { background: rgba(255, 255, 255, .07); color: #fff; }
</style>
