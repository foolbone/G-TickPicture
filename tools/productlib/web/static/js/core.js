// core.js —— 由 index.html 内联脚本拆分而来，逻辑未改
const KIND_LABELS = {label:'标识卡', product:'产品', packaging:'包装',
                     packing_list:'清单', scene:'场景', unknown:'照片'};
const $ = s => document.querySelector(s);
const $$ = s => Array.from(document.querySelectorAll(s));

function toast(msg, kind){
  const d = document.createElement('div');
  d.textContent = msg;
  if(kind) d.className = kind;
  $('#toast').appendChild(d);
  setTimeout(()=>d.remove(), kind==='err'?6000:3200);
}
async function api(path, opt){
  const r = await fetch(path, opt);
  const t = await r.text();
  let j; try{ j = JSON.parse(t); }catch(e){ j = {detail:t}; }
  if(!r.ok){ throw new Error(j.detail || ('HTTP '+r.status)); }
  return j;
}
const post   = (p,b) => api(p,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b||{})});
const patch  = (p,b) => api(p,{method:'PATCH',headers:{'Content-Type':'application/json'},body:JSON.stringify(b||{})});

/* 统一空态：图标 + 一句话 + 下一步动作按钮（避免各处灰字风格不一） */
function emptyHtml(icon, title, sub, actionHtml, cls){
  return '<div class="empty'+(cls? ' '+cls : '')+'"><div class="ec">'+icon+'</div>'
    + '<div class="et">'+esc(title)+'</div>'
    + (sub? '<div class="es">'+esc(sub)+'</div>' : '')
    + (actionHtml? '<div class="eb">'+actionHtml+'</div>' : '')
    + '</div>';
}
const del    = (p,b) => api(p,{method:'DELETE',headers:{'Content-Type':'application/json'},body:JSON.stringify(b||{})});
const esc    = s => String(s==null?'':s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));

/* 分类：一处定义颜色与中文名，全站共用（KIND_LABELS 见「标准图编辑器」段） */
function kindCls(kind){ return 'k-' + (KIND_LABELS[kind] ? kind : 'unknown'); }
function kindName(kind){ return KIND_LABELS[kind] || (kind || '未分类'); }
function kindChip(kind, cls){
  return '<span class="tag ' + kindCls(kind) + (cls? ' '+cls : '') + '">' + esc(kindName(kind)) + '</span>';
}
function kindBadge(kind, cls){
  return '<span class="badge ' + kindCls(kind) + (cls? ' '+cls : '') + '" title="分类：'
    + esc(kindName(kind)) + '">' + esc(kindName(kind)) + '</span>';
}

/* ── tab ── */
// 各页面模块自己注册「切到我这页要跑什么」，core 不反向依赖它们
const TAB_LOADERS = {};
export function onTab(t, fn){ (TAB_LOADERS[t] = TAB_LOADERS[t] || []).push(fn); }
$$('nav button').forEach(b=>b.onclick=()=>go(b.dataset.tab));
$$('[data-go]').forEach(a=>a.onclick=e=>{e.preventDefault();go(a.dataset.go)});
export function go(t){
  $$('nav button').forEach(b=>b.classList.toggle('on', b.dataset.tab===t));
  $$('section').forEach(s=>s.classList.toggle('on', s.id==='tab-'+t));
  window.scrollTo(0,0);
  (TAB_LOADERS[t] || []).forEach(fn=>{ try{ fn(); }catch(e){ console.error(e); } });
}
// 调试/自动化用：模块作用域外的脚本（控制台、e2e）也能切页
if(typeof window!=='undefined'){ window.go = go; }

/* ── 审核页子标签：一次只看一段，徽章常显三段待办 ── */
function revTab(key){
  $$('#revTabs .rt').forEach(el=>el.classList.toggle('on', el.dataset.rt===key));
  ['wb','dc','mg'].forEach(k=>{
    const w = $('#rt-'+k);
    if(w) w.style.display = (k===key)? '':'none';
  });
}
$$('#revTabs .rt').forEach(el=>el.onclick=()=>revTab(el.dataset.rt));
function setRevCount(id, n){
  const el = $(id);
  if(el){ el.textContent = n; el.className = 'n' + (n>0? ' hot':''); }
}

/* Esc 关闭钩子：各层自己注册「我怎么关」，避免 drawer 反向依赖 batches 成环。
   ⚠️ 两条规矩（10-04）：
     1) **逆序执行** —— 后注册的通常是更上层的浮层，先关它；
     2) 处理器 **return true 表示「这次 Esc 我消费了」**，后面的层不再关。
   没有这两条时一次 Esc 会把照片详情和它下面的产品抽屉一起关掉 ——
   老板在抽屉里看照片按一下 Esc，产品详情也没了，得重新点开。 */
const ESC_HANDLERS = [];
/* prio 越大越先关（= 越上层的浮层）。⚠️ 别指望注册顺序：photos.js 与
   drawer.js 互相 import，模块真正执行的先后跟 main.js 里的 import 写法不是
   一回事 —— 实测 drawer 的钩子会排在 products 前面，光靠「逆序执行」会把
   产品抽屉先关掉、照片详情留在屏幕上。所以上层浮层必须显式给高 prio。 */
export function onEscape(fn, prio=10){ ESC_HANDLERS.push({fn, prio}); }
document.addEventListener('keydown', e=>{
  if(e.key !== 'Escape') return;
  const layers = [...ESC_HANDLERS].sort((a, b)=> b.prio - a.prio);
  for(const h of layers){
    try{ if(h.fn() === true) break; }catch(err){ console.error(err); }
  }
});

/* 导入 / 长任务进度覆盖层（通用，从 photos 段提到 core） */
function busy(on, title, detail){
  $('#busy').classList.toggle('on', !!on);
  if(title) $('#busyT').textContent = title;
  if(detail!==undefined) $('#busyD').textContent = detail||'';
}

// go / onTab 已在定义处 export，这里导出其余工具
// go / onTab / onEscape 已在定义处 export（重复列进下面的列表会报 Duplicate export）
export { $, $$, toast, api, post, patch, del, esc, emptyHtml, busy,
         kindCls, kindName, kindChip, kindBadge, KIND_LABELS, revTab, setRevCount };