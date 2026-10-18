<template>
  <el-container class="app-layout">
    <el-aside width="200px" class="app-aside">
      <div class="app-logo">集刻 · 产品库</div>
      <el-menu :default-active="active" router>
        <el-menu-item index="/photos">
          <el-icon><Picture /></el-icon><span>照片库</span>
        </el-menu-item>
        <el-menu-item index="/containers">
          <el-icon><Box /></el-icon><span>柜</span>
        </el-menu-item>
        <el-menu-item index="/wizard">
          <el-icon><Tickets /></el-icon><span>柜作业</span>
        </el-menu-item>
        <el-menu-item index="/products">
          <el-icon><Goods /></el-icon><span>产品库</span>
        </el-menu-item>
        <el-menu-item index="/batches">
          <el-icon><Files /></el-icon><span>照片批次</span>
        </el-menu-item>
        <el-menu-item index="/report">
          <el-icon><Document /></el-icon><span>报告档案</span>
        </el-menu-item>
        <el-menu-item index="/review">
          <el-icon><Select /></el-icon><span>新产品确认</span>
        </el-menu-item>
        <el-menu-item index="/settings">
          <el-icon><Setting /></el-icon><span>设置</span>
        </el-menu-item>
        <el-menu-item index="/home" disabled>
          <el-icon><HomeFilled /></el-icon><span>首页（待迁移）</span>
        </el-menu-item>
      </el-menu>
      <div style="padding:12px;font-size:12px;color:var(--el-text-color-secondary)">
        Vue 3 改造分支 · 旧版仍可用<br />
        <a href="/" style="color:var(--el-color-primary)">返回旧版 →</a>
      </div>
    </el-aside>
    <el-main class="app-main">
      <router-view />
    </el-main>
  </el-container>
</template>

<script setup>
import { computed } from 'vue'
import {
  Picture, Box, Tickets, Goods, Select, Files, Document, Setting, HomeFilled,
} from '@element-plus/icons-vue'
import { useRoute } from 'vue-router'
const route = useRoute()
const active = computed(() => route.path)
</script>
