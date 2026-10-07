// main.js —— 应用入口 / 组合根
//
// 职责只有两件：
//   1. 把各业务模块「装载进来」（侧效应 import）——它们各自用 onTab() 注册
//      「切到我这页要跑什么」，所以不 import 就等于该页永远空白。
//   2. 做一次性的启动动作（首屏数据、偏好恢复、全局快捷键）。
//
// ⚠️ 新增页面模块时，必须在这里补一行 import './xxx.js';
import { $, $$, go } from './core.js';
import { openModal } from './modal.js';

/* ── 装载业务模块（顺序无关，依赖由各模块内部 import 决定） ── */
import './wizard.js';     // 作业向导：五步主线（默认首页）
import './home.js';       // 概览
import './containers.js'; // 柜：流程主线第一步（建柜 → 导清单/照片 → 报告）
import './batches.js';    // 预检照片入库：治理 + 批次
import './photos.js';     // 预检照片入库：照片浏览（挂在 batches 页内）
import './products.js';   // 标准产品库
import './drawer.js';     // 照片抽屉
import './standard.js';   // 标准图编辑器
import './discover.js';   // 新产品确认：发现新产品
import './report.js';     // 预检照片检索
import './settings.js';   // 设置
import { attachDirPicker } from './dirpicker.js';  // 目录选择器

import { loadStats } from './home.js';
import { loadBatches, loadGovernInfo, openBatches, closeBatches } from './batches.js';
import { loadContainers, openContainer, loadContainerOptions } from './containers.js';
import { loadShots, setShotView } from './photos.js';
import { loadProducts } from './products.js';
import { openDrawer } from './drawer.js';
import { loadDiscover } from './discover.js';
import { loadReportBatches } from './report.js';

/* ── 调试 / 端到端出口 ──
   ES module 作用域外（浏览器控制台、CDP 自动化脚本）拿不到模块内函数，
   这里集中挂一个命名空间，避免为每个函数单独 window.xxx = 污染全局。 */
window.PL = {
  go, loadStats, loadBatches, loadGovernInfo, openBatches, closeBatches,
  loadShots, setShotView, loadProducts, openDrawer,
  loadDiscover, loadReportBatches,
  loadContainers, openContainer, loadContainerOptions,
  openModal,                                     // 统一模态（e2e / 控制台用）
};

/* ── 启动 ── */
loadStats();
loadBatches();
loadGovernInfo();
loadContainerOptions();   // 所有 .ctnSel 柜下拉（导入 / 清单 / 报告页共用）

// 目录选择器：标准格式导入 / 检索导出 / 标准库落盘
// （照片导入的目录选择已随模态移到 photos.js 的 openImportPhotosModal 里，
//   模态元素是要时才建的，不能在启动时 attach）
attachDirPicker('stdFolder', 'stdPickDir');
attachDirPicker('rpDir', 'rpPickDir');
attachDirPicker('stdExpDir', 'stdPickDir');

// 报告导出目录记忆
try{ const d = localStorage.getItem('rpDir'); if(d) $('#rpDir').value = d; }catch(e){}

// `/` 聚焦当前页搜索框
document.addEventListener('keydown', e=>{
  if(e.key==='/' && document.activeElement.tagName!=='INPUT' && document.activeElement.tagName!=='TEXTAREA'){
    const t = $('section.on #pQ') || $('section.on #rpText');
    if(t){ e.preventDefault(); t.focus(); }
  }
});

// 默认落在「作业向导」—— 主线入口：进来就知道下一步是什么、还差什么。
// 柜号由顶栏全局锚点贯穿全流程（getCid / setCid / onCidChange），
// 向导状态派生自 /api/containers/{cid}/progress，不落 localStorage 记账。
go('wizard');
