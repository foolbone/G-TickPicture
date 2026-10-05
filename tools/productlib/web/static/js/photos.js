// photos.js —— 由 index.html 内联脚本拆分而来，逻辑未改
import { $, $$, api, post, patch, del, esc, toast, emptyHtml, busy, go, onTab, revTab, setRevCount, kindCls, kindName, kindChip, kindBadge, KIND_LABELS, fmtTaken, fmtGap, diffSec } from './core.js';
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

/* 统一加载入口：按当前视图分发 */
function loadCurrent(reset){
  if(_curView==='group') loadGroups(reset);
  else loadShots(reset);
}

$('#fSearch').onclick = ()=>loadCurrent(true);
$('#moreBtn').onclick = ()=>{ fOffset += (_curView==='group'?30:60); loadCurrent(false); };

/* 网格视图：紧凑 / 详情 / 分组 —— 选择记在本地 */
function setShotView(v){
  v = (v==='compact'||v==='group') ? v : 'full';
  _curView = v;
  document.body.classList.toggle('v-compact', v==='compact');
  const box = $('#shots');
  box.classList.toggle('grid', v!=='group');
  box.classList.toggle('glist', v==='group');
  $$('#shotView button').forEach(b=>b.classList.toggle('on', b.dataset.v===v));
  try{ localStorage.setItem('shotView', v); }catch(e){}
  loadCurrent(true);
}
$$('#shotView button').forEach(b=>b.onclick=()=>setShotView(b.dataset.v));
try{
  const saved = localStorage.getItem('shotView');
  _curView = (saved==='compact'||saved==='group') ? saved : 'full';
}catch(e){ _curView='full'; }
// 初始化时不触发 load（onTab 会触发），只设 UI 状态
(function initView(){
  document.body.classList.toggle('v-compact', _curView==='compact');
  const box = $('#shots');
  box.classList.toggle('grid', _curView!=='group');
  box.classList.toggle('glist', _curView==='group');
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

/* 导入（busy 进度覆盖层已在 core）
   一个入口搞定两种格式 —— 后端 /api/photos/import-auto 自动探测
   `{柜号}/预检/{箱号}/照片.jpg` 结构，命中走标准导入，否则走普通目录导入。
   老板不用再判断「我该点哪个按钮」。 */
$('#fImport').onclick = async ()=>{
  const folder = $('#fFolder').value.trim();
  if(!folder) return toast('先填目录','err');
  busy(true,'正在扫描目录（大目录需要几十秒）…','请勿关闭页面');
  try{
    const r = await post('/api/photos/import-auto',{
      folder,
      container_no: ($('#fContainer')?.value || '').trim() || undefined
    });
    // 字段名与提示语不同，但**成功/失败的结果必须说清楚**
    if(r.mode === 'standard'){
      if(r.error){
        toast(r.error,'err');
      }else if(r.added === 0 && (r.containers||[]).every(c=>c.all_duplicate)){
        toast('所有柜号的照片均已存在，未创建新批次','warn');
      }else{
        const details = (r.containers||[]).filter(c=>!c.all_duplicate)
          .map(c=>c.container_no+':+'+c.added).join(', ');
        toast('识别为标准采集格式：新增 '+r.added+' 张，跳过 '+r.skipped+
              '（共扫描 '+r.total_found+' 张）'+(details?' ['+details+']':''),'ok');
      }
    }else{
      if(r.all_duplicate){
        toast('全部 '+r.skipped+' 张照片均已存在，未创建新批次','warn');
      }else{
        toast('导入完成：新增 '+r.added+' 张，重复跳过 '+r.skipped+
              '（扫描 '+r.stats.total+'，MD5 重复 '+r.stats.dup+'）','ok');
      }
    }
    loadStats(); loadCurrent(true);
  }catch(e){ toast('导入失败：'+e.message,'err'); }
  busy(false);
};
$('#fPick').onclick = ()=>$('#fFiles').click();
$('#fFiles').onchange = async e=>{
  const fs = Array.from(e.target.files);
  if(!fs.length) return;
  $('#fPickInfo').textContent = '已选 '+fs.length+' 个文件，上传中…';
  const fd = new FormData();
  fs.forEach(f=>fd.append('files', f));
  busy(true,'正在上传 '+fs.length+' 个文件…','');
  try{
    const r = await api('/api/photos/upload',{method:'POST',body:fd});
    toast('上传完成：落盘 '+r.saved+'，新增 '+r.added+'，重复跳过 '+r.skipped,'ok');
    loadStats(); loadCurrent(true);
  }catch(err){ toast('上传失败：'+err.message,'err'); }
  $('#fPickInfo').textContent = '导入即成为一个批次，自动做 MD5 去重、按 EXIF 时间排序分组（45 秒间隔 / 每组上限 12 张）。';
  busy(false);
  e.target.value='';
};

export { busy, setShotView, shotCard, fOffset, loadShots, loadGroups, loadCurrent, loadKinds, bindShots, resetViewer };

onTab('batches', loadKinds);
onTab('batches', ()=>loadCurrent(true));
// 注意：loadBatches 的 onTab 注册在 batches.js 自己身上（此处若再注册会重复拉取，
// 且会形成 batches <-> photos 的循环依赖）
