// photos.js —— 由 index.html 内联脚本拆分而来，逻辑未改
import { $, $$, api, post, patch, del, esc, toast, emptyHtml, busy, go, onTab, revTab, setRevCount, kindCls, kindName, kindChip, kindBadge, KIND_LABELS, fmtTaken, fmtGap, diffSec, getCid } from './core.js';
import { openModal } from './modal.js';
import { attachDirPicker } from './dirpicker.js';
import { openDrawer, setDrawerList } from './drawer.js';
import { loadStats } from './home.js';
// 不导入 batches.js —— 批次刷新由 batches.js 自行注册 onTab('batches') 完成

/* ── 照片 ── */
/** 一张照片卡片。prevTaken 传入时多显示「与上一张间隔 +3s」——
 *  同组连拍最该看的就是这个数（0~2s = 真的连拍，2min = 中间停过）。 */
function shotCard(p, showLink, stdSet, prevTaken){
  const kind = p.photo_kind || 'unknown';
  const st = p.govern_state==='done' ? 'ok' : (p.govern_state==='failed'?'err':'');
  let codes = [];
  try { codes = (p.vision_codes && p.vision_codes!=='[]') ? JSON.parse(p.vision_codes||'[]') : []; } catch(e){}
  const codeLine = codes.length
    ? '<div class="codes">编码：'+codes.slice(0,3).map(c=>'<b>'+esc(c)+'</b>').join(' ') +
      (codes.length>3?(' +'+(codes.length-3)):'')+'</div>'
    : '';
  const tail = (p.govern_state!=='done')
    ? ' · <span class="tag '+st+'">'+esc(p.govern_state)+'</span>' : '';
  const gap = prevTaken ? fmtGap(diffSec(prevTaken, p.taken_at)) : '';
  const metaLine = fmtTaken(p.taken_at)
      + (gap? (' · '+gap) : '')
      + ' · '+p.size_mb+'MB'+(p.nlink?' · 关联 '+p.nlink:'')+tail;
  return '<div class="shot" data-id="'+p.id+'">'+
    '<img loading="lazy" src="'+p.thumb+'" alt="">'+
    kindBadge(kind)+
    (stdSet && stdSet.has(p.id) ? '<span class="badge stdb" title="已用此图制作标准图，导出时优先">标</span>':'')+
    (codeLine || '')+
    // 紧凑模式下 hover 才浮出：文件名 / 时间 / 大小
    '<div class="hinfo"><b>'+esc(p.file)+'</b><i>'+metaLine+'</i></div>'+
    '<div class="meta" title="'+esc(p.file)+'">'+esc(p.file)+'</div>'+
    '<div class="meta faint">'+metaLine+'</div></div>';
}
function bindShots(sel){
  const cards = $$(sel+' .shot');
  // 抽屉左右切换要依据「当前网格的顺序」—— 记下序列，切换时不重新请求整个列表
  setDrawerList(cards.map(c=>c.dataset.id));
  cards.forEach(card=>card.onclick=()=>openDrawer(card.dataset.id));
}
$('#mask .close').onclick = ()=>{ $('#mask').classList.remove('on'); resetViewer(); };
$('#mask').onclick = e=>{ if(e.target.id==='mask'){ $('#mask').classList.remove('on'); resetViewer(); } };

/* ── 照片查看器：旋转 / 缩放 ── */
let _vAngle = 0, _vScale = 1;
const _V_SCALES = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4];
function _applyViewer(){
  const img = $('#maskImg');
  if(img) img.style.transform = 'rotate('+_vAngle+'deg) scale('+_vScale+')';
  const info = $('#maskInfo');
  if(info) info.textContent = _vAngle+'° · '+Math.round(_vScale*100)+'%';
}
function resetViewer(){ _vAngle=0; _vScale=1; _applyViewer(); }
function _vStepScale(dir){
  let i = _V_SCALES.indexOf(_vScale);
  if(i<0) i = _V_SCALES.indexOf(1);
  i = Math.max(0, Math.min(_V_SCALES.length-1, i+dir));
  _vScale = _V_SCALES[i]; _applyViewer();
}
$('#maskRotL').onclick  = ()=>{ _vAngle=(_vAngle-90+360)%360; _applyViewer(); };
$('#maskRotR').onclick  = ()=>{ _vAngle=(_vAngle+90)%360; _applyViewer(); };
$('#maskZoomIn').onclick= ()=>_vStepScale(1);
$('#maskZoomOut').onclick=()=>_vStepScale(-1);
$('#maskReset').onclick = resetViewer;
$('#maskImg').addEventListener('wheel', e=>{
  if(!$('#mask').classList.contains('on')) return;
  e.preventDefault();
  _vStepScale(e.deltaY<0 ? 1 : -1);
}, {passive:false});

let fOffset = 0;
let _curView = 'full';   // compact / full / group

async function loadShots(reset){
  if(reset) fOffset = 0;
  const qs = new URLSearchParams({
    state:$('#fState').value, kind:$('#fKind').value,
    batch:$('#fBatch').value, usage:$('#fUsage').value,
    unlinked:$('#fUnlinked').checked?1:0, q:$('#fQ').value.trim(),
    container_id:(($('#fContainer') && $('#fContainer').value) || ''),
    limit:60, offset:fOffset});
  const d = await api('/api/photos?'+qs);
  $('#fTotal').textContent = '共 '+d.total+' 张';
  const box = $('#shots');
  box.innerHTML = reset? d.items.map(p=>shotCard(p)).join('')
                       : box.innerHTML + d.items.map(p=>shotCard(p)).join('');
  $('#shotsEmpty').style.display = d.total? 'none':'block';
  $('#moreBtn').style.display = (fOffset+60 < d.total)? 'block':'none';
  bindShots('#shots');
}

/* ── 分组视图：同货品连拍聚成一组卡片，点开看整组 ── */
function groupCard(g){
  const kindsHtml = Object.entries(g.kinds||{}).map(([k,n])=>
    '<span class="chip k-'+k+'">'+kindName(k)+(n>1?'×'+n:'')+'</span>').join('');
  const codesHtml = (g.codes||[]).slice(0,4).map(c=>
    '<span class="code">'+esc(c)+'</span>').join('')
    + ((g.codes||[]).length>4?'<span class="faint">+'+(g.codes.length-4)+'</span>':'');
  const linkedHtml = (g.linked_codes||[]).slice(0,3).map(c=>
    '<span class="linked">已关联 '+esc(c)+'</span>').join('');
  const t1 = g.taken_from, t2 = g.taken_to;
  const f1 = t1? fmtTaken(t1) : '', f2 = t2? fmtTaken(t2) : '';
  // 跨多久 = 这一组连拍了多长时间（组就是按时间聚的，跨度是它的直接体现）
  const span = (t1 && t2) ? fmtGap(diffSec(t1, t2)).replace(/^\+/, '') : '';
  const timeRange = (f1 && f2) ? (f1===f2 ? f1 : f1+' ~ '+f2+(span? '（跨 '+span+'）' : ''))
                                : (f1||f2);
  // 组内照片（展开后显示）—— 复用 shotCard，但点击要阻止冒泡避免收起组
  const shotsHtml = g.photos.map((p,i)=>
    shotCard(p, null, null, i? g.photos[i-1].taken_at : null)).join('');
  return '<div class="gcard" data-key="'+esc(g.key)+'">'+
    '<div class="ghead">'+
      '<img class="gcover" loading="lazy" src="'+g.cover_thumb+'" alt="">'+
      '<div class="ginfo">'+
        '<div class="gtitle"><span class="gcount">'+g.count+' 张</span>'+
          '<span class="gtime">'+esc(timeRange)+'</span></div>'+
        '<div class="gsum">'+kindsHtml+codesHtml+linkedHtml+'</div>'+
      '</div>'+
      '<span class="garrow">›</span>'+
    '</div>'+
    '<div class="gbody"><div class="gshots">'+shotsHtml+'</div></div>'+
  '</div>';
}

async function loadGroups(reset){
  if(reset) fOffset = 0;
  const qs = new URLSearchParams({
    state:$('#fState').value, kind:$('#fKind').value,
    batch:$('#fBatch').value, usage:$('#fUsage').value,
    unlinked:$('#fUnlinked').checked?1:0, q:$('#fQ').value.trim(),
    container_id:(($('#fContainer') && $('#fContainer').value) || ''),
    limit:30, offset:fOffset});
  const d = await api('/api/photos/groups?'+qs);
  $('#fTotal').textContent = '共 '+d.total+' 组';
  const box = $('#shots');
  box.innerHTML = reset? d.items.map(groupCard).join('')
                       : box.innerHTML + d.items.map(groupCard).join('');
  $('#shotsEmpty').style.display = d.total? 'none':'block';
  $('#moreBtn').style.display = (fOffset+30 < d.total)? 'block':'none';
  // 组卡片点击展开/收起；组内照片点击走 openDrawer（阻止冒泡）
  $$('#shots .gcard').forEach(card=>{
    card.onclick = e=>{
      // 点到照片卡 → 不收起组
      if(e.target.closest('.shot')) return;
      card.classList.toggle('open');
      if(card.classList.contains('open')) bindShots('#shots');
    };
  });
  bindShots('#shots');
}

/* ── 已关联 / 未关联 分组视图（10-07 老板：本柜照片按关联状态分组看）──
   ⚠️ 两组**各发一次请求、各自独立分页** —— 不能「取一页再在内存里分」：
   一屏 60 张可能全是已关联，未关联组就被渲染成 0 张，看着像「没有未关联的」，
   其实是没取到（铁律 17：「还没查完」≠「没问题」，这里就是它的具体形态）。
   两组各自带 `x / 总数 张`，总数取自后端 COUNT，不是已取到的条数。 */
const LK_PAGE = 60;
export function lkInit(){
  return {linked:{off:0, html:'', n:0, total:0},
          unlinked:{off:0, html:'', n:0, total:0}};
}
function linkSecHtml(st, kind, label){
  const g = st[kind];
  return '<div class="lsec lsec-'+kind+'">'+
    '<div class="lhead"><span class="ldot"></span><b>'+label+'</b>'+
      '<span class="faint">'+g.n+' / '+g.total+' 张</span>'+
      (g.n < g.total
        ? '<button class="btn ghost sm" data-lmore="'+kind+'">加载更多</button>' : '')+
    '</div>'+
    '<div class="grid">'+
      (g.html || '<span class="faint">这一组没有符合条件的照片</span>')+
    '</div></div>';
}

/** 通用：把「已关联 / 未关联」两组渲染进 boxSel。
 *  [st]      调用方持有的状态对象（换柜/改筛选时传 reset=true 重建）
 *  [baseQs]  公共筛选（不含 linked/unlinked —— 那两个由本函数按组给）
 *  [onInfo]  拿到 (已关联总数, 未关联总数) 后回调，调用方自己更新计数文案
 * 照片页与向导③共用这一份实现，避免两处各写一套分页口径。 */
export async function loadLinkGroups(boxSel, baseQs, st, reset, onInfo){
  const box = $(boxSel);
  if(!box) return;
  if(reset || !st.linked){
    st.linked = {off:0, html:'', n:0, total:0};
    st.unlinked = {off:0, html:'', n:0, total:0};
  }
  if(reset) box.innerHTML = '<span class="faint">读取中…</span>';
  const qs = (kind, flag) => new URLSearchParams(Object.assign({}, baseQs,
    flag, {limit:LK_PAGE, offset:st[kind].off}));
  let a, b;
  try{
    [a, b] = await Promise.all([
      api('/api/photos?'+qs('linked', {linked:1})),
      api('/api/photos?'+qs('unlinked', {unlinked:1})),
    ]);
  }catch(e){
    box.innerHTML = '<span class="faint">读取失败：'+esc(e.message)+'</span>';
    return;
  }
  for(const pair of [['linked', a], ['unlinked', b]]){
    const g = st[pair[0]], items = pair[1].items || [];
    g.total = pair[1].total || 0;
    g.html += items.map(p=>shotCard(p)).join('');
    g.n += items.length;
  }
  box.innerHTML = linkSecHtml(st, 'linked', '已关联')
                + linkSecHtml(st, 'unlinked', '未关联');
  $$(boxSel+' [data-lmore]').forEach(btn=>{
    btn.onclick = ()=>{ st[btn.dataset.lmore].off += LK_PAGE;
                        loadLinkGroups(boxSel, baseQs, st, false, onInfo); };
  });
  bindShots(boxSel);
  if(onInfo) onInfo(st.linked.total, st.unlinked.total);
}

let _lk = lkInit();
function loadLinkView(reset){
  const base = {
    state:$('#fState').value, kind:$('#fKind').value,
    batch:$('#fBatch').value, usage:$('#fUsage').value,
    q:$('#fQ').value.trim(),
    container_id:(($('#fContainer') && $('#fContainer').value) || '')};
  return loadLinkGroups('#shots', base, _lk, reset, (a, b)=>{
    $('#fTotal').textContent = '共 '+(a + b)+' 张（已关联 '+a+' · 未关联 '+b+'）';
    $('#shotsEmpty').style.display = (a + b) ? 'none' : 'block';
    $('#moreBtn').style.display = 'none';   // 分组视图由各组自己的按钮翻页
  });
}

/* 统一加载入口：按当前视图分发 */
function loadCurrent(reset){
  if(_curView==='link') loadLinkView(reset);
  else if(_curView==='group') loadGroups(reset);
  else loadShots(reset);
}

$('#fSearch').onclick = ()=>loadCurrent(true);
$('#moreBtn').onclick = ()=>{ fOffset += (_curView==='group'?30:60); loadCurrent(false); };

/* 网格视图：紧凑 / 详情 / 分组 —— 选择记在本地 */
// 关联视图（link）里 #shots 装的是两段（每段自带 .grid），容器本身不能是网格
const _VIEWS = ['compact', 'full', 'group', 'link'];
function _normView(v){ return _VIEWS.indexOf(v) >= 0 ? v : 'full'; }
function _applyViewClass(v){
  document.body.classList.toggle('v-compact', v==='compact');
  const box = $('#shots');
  box.classList.toggle('grid', v!=='group' && v!=='link');
  box.classList.toggle('glist', v==='group');
}
function setShotView(v){
  v = _normView(v);
  _curView = v;
  _applyViewClass(v);
  $$('#shotView button').forEach(b=>b.classList.toggle('on', b.dataset.v===v));
  try{ localStorage.setItem('shotView', v); }catch(e){}
  loadCurrent(true);
}
$$('#shotView button').forEach(b=>b.onclick=()=>setShotView(b.dataset.v));
try{ _curView = _normView(localStorage.getItem('shotView')); }
catch(e){ _curView='full'; }
// 初始化时不触发 load（onTab 会触发），只设 UI 状态
(function initView(){
  _applyViewClass(_curView);
  $$('#shotView button').forEach(b=>b.classList.toggle('on', b.dataset.v===_curView));
})();
$('#fState').onchange = $('#fKind').onchange = $('#fUsage').onchange = $('#fUnlinked').onchange
                      = $('#fBatch').onchange = ()=>loadCurrent(true);

async function loadKinds(){
  const d = await api('/api/fields');
  const sel = $('#fKind');
  if(sel.options.length<=1){
    for(const k in d.kinds) sel.add(new Option(k+' — '+d.kinds[k], k));
  }
}

/* ── 导入照片（统一模态 —— 资产页按钮与向导③共用同一份实现）──
   一个入口搞定两种格式：填目录走 /import-auto（自动探测标准采集格式），
   或直接多选文件上传。柜**只读展示**（取自全局锚点），无柜不导 ——
   顺序仍然是「先柜后目录」（柜是流程第一步）。 */
export function openImportPhotosModal(cid){
  const useCid = cid || getCid();
  openModal({
    title: '导入照片',
    width: 580,
    bodyHtml:
      '<p class="faint">将导入到<b>当前所选柜</b>（顶部「当前柜」选择器）。'+
      '支持标准采集格式 <code>.../预检/{箱号}/照片.jpg</code>；'+
      '<b>柜号以这里选的柜为准</b>，目录名不影响归属，程序不会自动建柜。</p>'+
      '<label>目录（大批量用这个）</label>'+
      '<div class="row" style="flex-wrap:nowrap">'+
        '<input type="text" id="phFolder" placeholder="本机照片目录，如 D:/预检图片" style="flex:1">'+
        '<button class="btn ghost sm" id="phPickDir">选择目录</button>'+
      '</div>'+
      '<label>或直接上传文件（可多选）</label>'+
      '<input type="file" id="phFiles" multiple accept="image/*">',
    okText: '导入',
    onOk: async (vals, el)=>{
      if(!useCid) return '请先选择柜（顶部「当前柜」选择器）';
      const folderEl = el.querySelector('#phFolder');
      const folder = (folderEl && folderEl.value ? folderEl.value.trim() : '');
      const files = el.querySelector('#phFiles').files;
      if(!folder && (!files || !files.length)) return '请填目录，或选择要上传的文件';
      busy(true, '正在导入照片…', folder || (files.length + ' 个文件'));
      try{
        if(folder){
          const r = await post('/api/photos/import-auto', {folder, container_id: useCid});
          busy(false);
          // 成功/失败的结果必须说清楚（含「目录名与柜号不一致」的点名）
          if(r.mode === 'standard'){
            const where = r.container_no ? ('已挂到柜【' + r.container_no + '】') : '';
            const mis = (r.dir_mismatch || []).length
              ? ('。注意：照片目录名 ' + r.dir_mismatch.join('、') +
                 ' 与所选柜号不同，柜号以你选的那个为准') : '';
            toast('标准采集格式：新增 ' + r.added + ' 张，跳过 ' + r.skipped + '。' + where + mis, 'ok');
          }else if(r.all_duplicate){
            toast('全部 ' + r.skipped + ' 张照片均已存在，未创建新批次', 'warn');
          }else{
            toast('导入完成：新增 ' + r.added + ' 张，重复跳过 ' + r.skipped, 'ok');
          }
        }else{
          const fd = new FormData();
          for(const f of files) fd.append('files', f);
          fd.append('container_id', useCid);
          const r = await api('/api/photos/upload', {method:'POST', body: fd});
          busy(false);
          toast('上传完成：落盘 ' + r.saved + '，新增 ' + r.added + '，重复跳过 ' + r.skipped, 'ok');
        }
        loadStats(); loadCurrent(true);
        window.dispatchEvent(new Event('wizard:refresh'));
        return true;
      }catch(e){ busy(false); return '导入失败：' + e.message; }
    }
  });
  // 目录选择器要挂在**刚建好的**模态里（attachDirPicker 要求元素已在 DOM 中）
  if($('#phFolder')) attachDirPicker('phFolder', 'phPickDir');
}
$('#fImport').onclick = ()=>openImportPhotosModal();

/* ── 按柜筛选（P5 资产化）：照片是资产，要能以柜为主视角翻 ──
   ⚠️ 这是**筛选**，不是锚点 —— 不参与 setCid 广播（锚点只有一个）。 */
async function loadContainerFilter(){
  const sel = $('#fContainer');
  if(!sel) return;
  let items = [];
  try{ items = (await api('/api/containers')).items || []; }catch(e){ return; }
  const cur = sel.value;
  sel.innerHTML = '<option value="">全部柜</option>' +
    items.filter(c=>c.container_no !== '_UNCATEGORIZED')
      .map(c=>'<option value="'+esc(c.id)+'">'+esc(c.container_no)+'</option>').join('');
  if(cur && [].some.call(sel.options, o=>o.value === cur)) sel.value = cur;
}
$('#fContainer').onchange = ()=>loadCurrent(true);
// 「只看当前柜」：把筛选切到锚点柜（筛选归筛选，锚点归锚点）
$('#fContainerMe').onclick = ()=>{
  const cid = getCid();
  if(!cid) return toast('顶部还没选柜 —— 先在顶部「当前柜」里选一个', 'err');
  $('#fContainer').value = cid; loadCurrent(true);
};

// ⚠️ loadLinkGroups / lkInit 在定义处就 `export` 了，别再往这里列 ——
//    列一次是 Duplicate export（node --check 直接报错，浏览器整模块挂掉）。
export { busy, setShotView, shotCard, fOffset, loadShots, loadGroups, loadCurrent,
         loadKinds, bindShots, resetViewer };

onTab('batches', loadKinds);
onTab('batches', loadContainerFilter);
onTab('batches', ()=>loadCurrent(true));
// 注意：loadBatches 的 onTab 注册在 batches.js 自己身上（此处若再注册会重复拉取，
// 且会形成 batches <-> photos 的循环依赖）
