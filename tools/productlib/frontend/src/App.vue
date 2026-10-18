<template>
  <el-container class="app-layout">
    <el-aside width="216px" class="app-aside">
      <!-- 品牌区兼首页入口：旧版首页 section 也不在导航里，
           概览是「进哪个都能看到的东西」，不值得占一个一级项 -->
      <router-link to="/home" class="app-logo">集刻 · 产品库</router-link>
      <!-- 五项，与旧版导航逐项对齐（柜/产品库/照片库/报告档案/设置）。
           「柜作业」是柜页内的第二视图、「批次」是照片库页内的第二视图、
           「新产品确认」从向导④进 —— 都不占一级项。 -->
      <el-menu class="app-menu" :default-active="active" router>
        <el-menu-item index="/containers">
          <el-icon><Box /></el-icon><span>柜</span>
        </el-menu-item>
        <el-menu-item index="/products">
          <el-icon><Goods /></el-icon><span>产品库</span>
        </el-menu-item>
        <el-menu-item index="/photos">
          <el-icon><Picture /></el-icon><span>照片库</span>
        </el-menu-item>
        <el-menu-item index="/report">
          <el-icon><Document /></el-icon><span>报告档案</span>
        </el-menu-item>
        <el-menu-item index="/settings">
          <el-icon><Setting /></el-icon><span>设置</span>
        </el-menu-item>
      </el-menu>

      <!-- 次级入口：不是导航项（页内视图的伴生入口 / 不该占一级的功能），
           用更轻的样式区分，避免被当成第 6、7 个一级项 -->
      <div class="app-sub">
        <div class="sub-h">常用入口</div>
        <router-link to="/batches" class="sub-i" :class="{ on: route.path === '/batches' }">
          照片批次
        </router-link>
        <router-link to="/review" class="sub-i" :class="{ on: route.path === '/review' }">
          新产品确认
        </router-link>
        <router-link to="/wizard" class="sub-i" :class="{ on: route.path === '/wizard' }">
          柜作业（直接进）
        </router-link>
      </div>

      <div class="app-foot">
        Vue 3 改造分支 · 旧版仍可用<br />
        <a href="/" style="color:var(--el-color-primary)">返回旧版 →</a>
      </div>
    </el-aside>
    <el-main class="app-main">
      <div class="app-scroll">
        <router-view />
      </div>
    </el-main>
  </el-container>
</template>

<script setup>
import { computed } from 'vue'
import { Box, Goods, Picture, Document, Setting } from '@element-plus/icons-vue'
import { useRoute } from 'vue-router'
const route = useRoute()
const active = computed(() => route.path)
</script>

<style scoped>
.app-foot { padding: 12px 20px; font-size: 11px; color: var(--pl-faint); line-height: 1.7;
  border-top: 1px solid var(--pl-line-2); margin-top: auto; }
.app-sub { border-top: 1px solid var(--pl-line-2); padding: 8px 0; }
.app-sub .sub-h { font-size: 11px; color: var(--pl-faint);
  padding: 4px 20px 6px; }
.app-sub .sub-i { display: block; padding: 6px 20px; font-size: 13px;
  color: var(--pl-muted); text-decoration: none; }
.app-sub .sub-i:hover { background: var(--pl-line-2); color: var(--pl-text); }
.app-sub .sub-i.on { background: var(--pl-brand-soft); color: var(--pl-brand-ink);
  font-weight: 600; }
</style>
