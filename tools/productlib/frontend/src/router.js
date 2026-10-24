import { createRouter, createWebHistory } from 'vue-router'
import Containers from './views/Containers.vue'
import Photos from './views/Photos.vue'
import Home from './views/Home.vue'
import Wizard from './views/Wizard.vue'
import Products from './views/Products.vue'
import Review from './views/Review.vue'
import Batches from './views/Batches.vue'
import Report from './views/Report.vue'
import Settings from './views/Settings.vue'
import Suppliers from './views/Suppliers.vue'
import { anchor } from './lib/photosStore.js'

const WIZARD_STEPS = ['container', 'checklist', 'photos', 'picks', 'report']

/* 旧地址兼容：/wizard?step=photos&cid=xxx 曾同时承担「直接进向导」和深链。
   信息架构收敛后，每个柜的每一步必须有唯一地址；这里只做一次性重定向，
   错误地址也不再落到另一个内含向导的 /containers 双重视图。 */
function legacyWizardTarget(to) {
  const cid = String(to.query.cid || anchor.cid || '')
  if (!cid) return '/containers'
  const step = WIZARD_STEPS.includes(String(to.query.step || ''))
    ? String(to.query.step)
    : 'container'
  return `/containers/${encodeURIComponent(cid)}/${step}`
}

// history 模式 + /app/ base（vite base 同步）—— 服务端对 /app/* 非
// 静态路径回退 index.html（见 routes/app.py）。
export const router = createRouter({
  history: createWebHistory('/app/'),
  routes: [
    // 默认入口对齐旧版：/ 落在「柜」（干活的起点），概览在品牌区点进
    { path: '/', redirect: '/containers' },
    { path: '/photos', name: 'photos', component: Photos, meta: { title: '照片库' } },
    { path: '/containers', name: 'containers', component: Containers, meta: { title: '柜' } },
    // 柜作业不再嵌套在柜列表里切换视图：柜、步骤都由 URL 承载，
    // 刷新/收藏/后退都能精确回到同一柜的同一步。
    {
      path: '/containers/:cid/:step?',
      name: 'container-workbench',
      component: Wizard,
      meta: { title: '柜作业' },
    },
    { path: '/wizard', redirect: legacyWizardTarget },
    { path: '/products', name: 'products', component: Products, meta: { title: '产品库' } },
    { path: '/review', name: 'review', component: Review, meta: { title: '新产品确认' } },
    { path: '/batches', name: 'batches', component: Batches, meta: { title: '照片批次' } },
    { path: '/report', name: 'report', component: Report, meta: { title: '报告档案' } },
    { path: '/suppliers', name: 'suppliers', component: Suppliers, meta: { title: '供应商' } },
    { path: '/settings', name: 'settings', component: Settings, meta: { title: '设置' } },
    { path: '/home', name: 'home', component: Home, meta: { title: '首页' } },
    // 以下不进侧栏一级项（对齐旧版信息架构），从页内视图/次级入口进：
    //   /batches  照片批次 —— 照片库页内也有「批次」第二视图
    //   /review   新产品确认 —— 产品库页签
    //   /wizard   旧地址兼容 —— 重定向到 /containers/:cid/:step
    { path: '/:pathMatch(.*)*', redirect: '/containers' },
  ],
})

router.afterEach((to) => {
  document.title = (to.meta.title ? to.meta.title + ' · ' : '') + '集刻 · 产品库'
})
