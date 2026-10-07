// report.js —— **报告中心**：① 选柜 → ② 取材 → ③ 生成与历史
//
// 定位（老板 10-05 两次拍板）：这一页的目的是**出报告**；照片检索只是②取材，
// 检索里标记「采用」的照片直接成为报告区块⑥的用图。
//
// v4.2 取材区整改（依据 doc/取材界面_交互问题分析_2026-10-06.md）：
//   P0-2 两个柜选择器会各选各的 → ②**跟随①**，换柜自动载该柜清单编码
//   P0-3 「检索缺口」与「报告影响」混为一谈 → 后端给 in_container，界面分开说
//   P0-1 检索范围像在控制报告 → 范围默认锁定①的柜，并在标题上说明它只管显示
//   P1-4 点采用整屏重渲染 → 只重绘那一张卡
//   P1-5 编码池无管理 → 搜索 + 「全部采用建议图」
//   P1-6 检索无进度 → busy 覆盖层
//   P1-7 缺口置顶淹没命中 → 命中在上、缺口折叠、过滤条
//   P1-8 picks 刷新即丢/不跟柜 → 按柜存 localStorage，换柜确认后清
import { $, $$, api, post, del, esc, toast, emptyHtml, busy, go, onTab, fmtTaken } from './core.js';
import { openDrawer, setDrawerList } from './drawer.js';
import { getBatchItems, setBatchItems } from './batches.js';
import { loadContainerOptions } from './containers.js';

/* ═══════════════════════════════════════════════════════════════════
   ① 选柜（当前柜 = 全局锚点，②③ 都跟着它）
   ═══════════════════════════════════════════════════════════════════ */
const currentCid = ()=> ($('#lrContainer').value || '').trim();

/* ═══════════════════════════════════════════════════════════════════
   ② 取材
   ═══════════════════════════════════════════════════════════════════ */
let _rpCodes = [];
let _lastRp = null;
// code_norm -> [photo_id, ...]（10-06：一个编码可多张图；值同时兼容旧的单值字符串）
const _rpPicks = {};
let _rpFilter = 'all';        // all | picked
let _rpCodeQ = '';            // 编码搜索
const PICKS_KEY = cid => 'picks:' + cid;

function pickList(code){
  const v = _rpPicks[code];
  if(!v) return [];
  return (Array.isArray(v) ? v : [v]).map(String);
}
function pickCount(){ return Object.keys(_rpPicks).reduce((a,c)=>a+pickList(c).length, 0); }
function savePicks(){
  try{ localStorage.setItem(PICKS_KEY(currentCid()), JSON.stringify(_rpPicks)); }catch(e){}
}
function loadPicks(){
  for(const k of Object.keys(_rpPicks)) delete _rpPicks[k];
  let raw = null;
  try{ raw = localStorage.getItem(PICKS_KEY(currentCid())); }catch(e){}
  if(raw){
    try{ Object.assign(_rpPicks, JSON.parse(raw) || {}); }catch(e){}
  }
  renderPickTip();
}
function clearPicks(){
  for(const k of Object.keys(_rpPicks)) delete _rpPicks[k];
  savePicks();
  renderPickTip();
}
/* ②「已采用 N 张 → 将作为报告⑥用图」：把「检索与报告的连接」摆在明面上，
   否则老板标记完采用图，不知道它到底有没有进报告（P2-9）。 */
function renderPickTip(){
  const el = $('#rpPickTip');
  if(!el) return;
  const n = pickCount(), nCode = Object.keys(_rpPicks).filter(c=>pickList(c).length).length;
  el.innerHTML = n
    ? '<span class="tag ok">已采用 '+n+' 张'+(nCode? ('（'+nCode+' 个编码）') : '')+
      '</span><span class="faint">将作为报告⑥（Quantity check）的用图，一个编码可多张</span> ' +
      '<button class="btn ghost sm" id="rpPickClear">清空采用</button> ' +
      '<button class="btn ghost sm" id="rpPickGo3">去生成 →</button>'
    : '<span class="faint">标记「采用」的照片会直接作为报告⑥的用图；不标记则每件货自动取一张。</span>';
  const c = $('#rpPickClear');
  if(c) c.onclick = ()=>{ if(confirm('清空当前柜的全部采用标记？')){ clearPicks(); if(_lastRp) renderRpResult(_lastRp); } };
  const g = $('#rpPickGo3');
  if(g) g.onclick = ()=>lrTab('3');
}

/* ── 编码池：搜索 + 计数 ── */
function rpRenderCodes(){
  const all = _rpCodes;
  const q = _rpCodeQ.trim().toLowerCase();
  const shown = q ? all.filter(c=>c.toLowerCase().includes(q)) : all;
  $('#rpCodeCount').textContent = all.length
    ? (q? (shown.length+' / '+all.length+' 个编码') : (all.length+' 个编码'))
    : '0 个编码';
  $('#rpCodes').innerHTML = shown.length
    ? shown.map(c=>{
        const i = all.indexOf(c);
        return '<span class="chip btn" data-rp-del="'+i+'" title="点击移除">'+esc(c)+'</span>';
      }).join('')
    : (all.length? '<div class="faint" style="padding:6px">没有匹配的编码</div>'
                 : emptyHtml('📋','还没有编码','到①选柜后点「载入该柜清单编码」，或粘贴 / 从清单表提取','','sm'));
}
function rpAddCodes(arr){
  const seen = new Set(_rpCodes);
  let added = 0;
  for(let c of arr){
    c = String(c||'').trim();
    if(c && !seen.has(c)){ seen.add(c); _rpCodes.push(c); added++; }
  }
  rpRenderCodes();
  return added;
}
$('#rpCodeQ').addEventListener('input', e=>{ _rpCodeQ = e.target.value || ''; rpRenderCodes(); });
$('#rpParse').onclick = ()=>{
  const t = $('#rpText').value;
  const arr = t.split(/[\s,，、;；\t]+/).filter(Boolean);
  if(!arr.length) return toast('文本里没有编码');
  const n = rpAddCodes(arr);
  if(n) $('#rpText').value = '';
  toast(n? '已录入 '+n+' 个编码（去重后共 '+_rpCodes.length+'）' : '没有解析到新编码');
};
$('#rpImport').onclick = ()=>$('#rpFile').click();
$('#rpFile').onchange = async e=>{
  const f = e.target.files[0]; if(!f) return;
  const fd = new FormData(); fd.append('file', f);
  busy(true, '正在解析清单…');
  try{
    const r = await api('/api/report/codes-from-file',{method:'POST',body:fd});
    const n = rpAddCodes(r.codes);
    toast('提取到 '+r.count+' 个编码，新录入 '+n+' 个（去重后共 '+_rpCodes.length+'）','ok');
  }catch(err){ toast('提取失败：'+err.message,'err'); }
  busy(false);
  e.target.value='';
};
$('#rpClear').onclick = ()=>{
  _rpCodes = []; _lastRp = null; _rpCodeQ = ''; $('#rpCodeQ').value = '';
  $('#rpCodeFilterWrap').style.display = 'none';
  rpRenderCodes();
  $('#rpResult').innerHTML = ''; $('#rpExportPanel').style.display = 'none';
  setStep(2, '未检索', '');
  renderPickTip();
};
$('#rpCodes').addEventListener('click', e=>{
  if(e.target.dataset.rpDel !== undefined){
    _rpCodes.splice(+e.target.dataset.rpDel, 1); rpRenderCodes();
  }
});

/* ── 柜 → 编码：自动载入（P0-2 的核心）── */
async function loadCodesOf(cid, quiet){
  if(!cid) return 0;
  try{
    const d = await api('/api/containers/'+cid+'/checklist');
    const rows = d.items||[];
    if(!rows.length){
      if(!quiet) toast('这个柜还没有清单行快照 —— 到「标准产品库」选柜重导一次清单','err');
      return 0;
    }
    _rpCodes = [];                 // 换柜即换池：旧柜的编码留着只会污染检索
    const seen = new Set(); const codes = [];
    for(const r of rows){
      if(!seen.has(r.code_norm)){ seen.add(r.code_norm); codes.push(r.code_norm); }
    }
    const n = rpAddCodes(codes);
    if(!quiet) toast('已载入该柜清单编码 '+codes.length+' 个（新增 '+n+'）','ok');
    return codes.length;
  }catch(e){ if(!quiet) toast('载入清单失败：'+e.message,'err'); return 0; }
}

/* ── 检索范围：默认锁定①的柜（P0-1）── */
async function loadReportBatches(){
  if(!getBatchItems().length){
    try{ setBatchItems((await api('/api/batches')).items); }catch(e){ setBatchItems([]); }
  }
  const box = $('#rpBatches');
  const all = getBatchItems();
  const cid = currentCid();
  const mine = cid ? all.filter(b=>b.container_id === cid) : [];
  const others = all.filter(b=>!mine.includes(b));
  if(!all.length){
    box.innerHTML = emptyHtml('🗂️','还没有照片批次','先导入照片，再回来按货品编码取材',
      '<button class="btn sm ghost" id="rpGoImport">去导入照片</button>','sm');
    const gi = $('#rpGoImport'); if(gi) gi.onclick = ()=>go('batches');
    return;
  }
  // 锁定：柜内批次默认全勾；柜外批次折叠（要查历史货时才放开）
  const scope = mine.length ? mine : all;
  box.innerHTML =
    '<div class="faint" style="margin-bottom:6px">' +
      (cid
        ? ('检索范围：已按①的柜锁定 <b>'+mine.length+'</b> 个批次（影响报告的是「柜内关联照片」，这里只管显示）')
        : '<span style="color:#B26A00">还没在①选柜 —— 现在检索的是全库。回①选柜后这里会自动锁定</span>') +
    '</div>' +
    scope.map(b=>'<label class="rp-batch"><input type="checkbox" class="rpB" value="'+b.id+'"' +
                (mine.length || !cid ? ' checked' : '') + '>' +
                '<span class="rp-bn">'+esc(b.name||b.id)+'</span>' +
                '<span class="rp-bc">'+(b.unique||0)+' 张</span></label>').join('') +
    (others.length
      ? '<div class="faint" style="margin-top:6px">另有 '+others.length+
        ' 个其它柜/未分柜的批次（<button class="btn ghost sm" id="rpMoreB">展开选用</button>）</div>' +
        '<div id="rpMoreBBox" style="display:none">' + others.map(b=>
          '<label class="rp-batch"><input type="checkbox" class="rpB" value="'+b.id+'">' +
          '<span class="rp-bn">'+esc(b.name||b.id)+'</span>' +
          '<span class="rp-bc">'+(b.unique||0)+' 张</span></label>').join('') + '</div>'
      : '');
  const mb = $('#rpMoreB');
  if(mb) mb.onclick = ()=>{
    const bx = $('#rpMoreBBox');
    bx.style.display = bx.style.display === 'none' ? '' : 'none';
  };
}
$('#rpBatchAll').onclick = ()=>{ $$('#rpBatches .rpB').forEach(c=>c.checked=true); };
$('#rpBatchNone').onclick = ()=>{ $$('#rpBatches .rpB').forEach(c=>c.checked=false); };
$('#rpBatchLatest').onclick = ()=>{
  const boxes = $$('#rpBatches .rpB');
  if(!boxes.length) return;
  const last = boxes[boxes.length-1];
  boxes.forEach(x=>{ x.checked = false; });
  last.checked = true;
};

/* ── 检索（P1-6 加进度；带上 container_id 供界面区分缺口性质）── */
$('#rpGo').onclick = async ()=>{
  const cid = currentCid();
  if(!cid) return toast('先在①选柜 —— 报告按柜出，取材也应按柜','err');
  if(!_rpCodes.length) return toast('先载入编码（点「载入该柜清单编码」或粘贴）','err');
  const bids = $$('#rpBatches .rpB').filter(x=>x.checked).map(x=>x.value);
  busy(true, '检索中…', _rpCodes.length + ' 个编码 · ' + (bids.length||'全库'));
  try{
    const r = await post('/api/report/lookup', {
      codes: _rpCodes, batch_ids: bids, container_id: cid,
      std_only: $('#rpStdOnly').checked, std_prefer: $('#rpStdPrefer').checked});
    renderRpResult(r);
    $('#rpExportPanel').style.display = 'block';
    const nPick = pickCount();
    setStep(2, '命中 '+r.matched+(nPick? (' · 采用 '+nPick) : ''), r.matched? 'ok':'warn');
  }catch(e){ toast('检索失败：'+e.message,'err'); }
  busy(false);
};

/* ── 结果渲染 ──
   命中在上、缺口折叠（P1-7）；缺口按「是否影响报告」分两类（P0-3）。 */
function gapCard(it){
  const inC = it.in_container;
  const affects = (inC === 0);           // 柜内一张都没有 → 报告⑥不会有它
  const ob = it.other_batches||[];
  const tag = affects
    ? '<span class="tag err">影响报告</span>'
    : '<span class="tag warn">不影响报告</span>';
  const why = affects
    ? '<div class="rp-why">这个编码在<b>本柜没有任何关联照片</b> → 报告⑥不会出现它。'
      + '要进报告得先在本柜补拍/补关联，或改用历史照片（在「其它批次」里选）。</div>'
    : (ob.length
      ? '<div class="rp-why">照片在别的批次（本柜有 '+(inC||0)+' 张）：<b>'+
          ob.map(b=>esc(b.name)+'('+b.n+' 张)').join('、')+'</b>'+
        '<button class="btn sm" data-expand="'+esc(ob.map(b=>b.id).join(','))+
        '" title="把这些批次加到检索范围并重检">加选并重检</button></div>'
      : '<div class="rp-why">照片在别的批次（本柜有 '+(inC||0)+' 张）。</div>');
  return '<div class="rp-item miss"><div class="hd">'+tag+
    '<span class="code">'+esc(it.input)+'</span>'+
    '<span class="muted">'+esc(it.reason||'')+'</span></div>'+why+'</div>';
}
function hitCard(it){
  const pick = pickList(it.code_norm);
  const shots = it.photos.map(p=>{
    const isPick = pick.includes(String(p.photo_id));
    const isRec = p.recommended || isPick;
    const reasons = p.reasons||[];
    const first = reasons.find(x=>x && x!=='备选') || '';
    return '<div class="rp-shot'+(isRec?' rec':'')+'" data-pid="'+p.photo_id+'">'+
      (isPick? '<span class="rec-mark mine">人工指定</span>'
             : (p.recommended? '<span class="rec-mark">建议采用</span>':''))+
      '<img loading="lazy" src="/thumb/'+p.photo_id+'" alt="">'+
      '<div class="tl">'+p.tags.map(t=>'<span class="tag acc"'+
        ' title="'+esc(t)+'">'+esc(t)+'</span>').join('')+'</div>'+
      (first? '<div class="rs">'+esc(first)+'</div>':'<div class="rs"></div>')+
      '<div class="ft">'+fmtTaken(p.taken_at)+' · '+esc(BATCH_NAME(p.batch_id))+'</div>'+
      '<button class="btn sm pickbtn'+(isPick?' mine':'')+'" data-pick="'+p.photo_id+
        '" data-code="'+esc(it.code_norm)+'" title="'+
        (isPick? '点击取消采用' : '加入报告⑥用图（一个编码可多张）')+'">'+
        (isPick? '✓ 采用中':'设为采用')+'</button>'+
    '</div>';
  }).join('');
  const inC = it.in_container;
  return '<div class="rp-item" data-code="'+esc(it.code_norm)+'"><div class="hd">'+
    '<span class="tag ok">命中</span><span class="code">'+esc(it.code)+'</span>'+
    '<span class="muted">'+esc(it.name||'')+'</span>'+
    '<span class="tag">'+it.photo_count+' 张可用</span>'+
    (inC!=null && inC!==it.photo_count
      ? '<span class="tag" title="本柜关联照片数（报告⑥用这些）">本柜 '+inC+' 张</span>' : '')+
    (pick.length ? '<span class="tag ok">已采用 '+pick.length+' 张</span>' : '')+
    ((it.cartons&&it.cartons.length)
      ? '<span class="tag acc" title="本柜清单里该编码所在的全部箱号">📦 '+
        esc(it.cartons.join(' / '))+'</span>' : '')+
    '</div><div class="rp-shots">'+shots+'</div></div>';
}
function bindResult(){
  const cards = $$('#rpResult .rp-shot');
  setDrawerList(cards.map(el=>el.dataset.pid));
  cards.forEach(el=>el.onclick = ()=>openDrawer(el.dataset.pid));
  $$('#rpResult .pickbtn').forEach(b=>b.onclick = e=>{
    e.stopPropagation();
    togglePick(b.dataset.code, String(b.dataset.pick));
  });
  $$('#rpResult [data-expand]').forEach(b=>b.onclick = e=>{
    e.stopPropagation();
    const ids = (b.dataset.expand||'').split(',').filter(Boolean);
    const boxes = $$('#rpBatches .rpB');
    if(!ids.length){ boxes.forEach(x=>{ x.checked = false; }); }
    else ids.forEach(id=>{ const t = boxes.find(x=>x.value===id); if(t){ t.checked = true; } });
    $('#rpGo').click();
  });
}
/* 只重绘一张卡（P1-4）：点一次采用不再整屏重建 */
function togglePick(code, pid){
  const cur = pickList(code);
  const i = cur.indexOf(String(pid));
  if(i >= 0) cur.splice(i, 1); else cur.push(String(pid));
  if(cur.length) _rpPicks[code] = cur; else delete _rpPicks[code];
  savePicks();
  renderPickTip();
  const card = $('#rpResult .rp-item[data-code="'+code+'"]');
  if(card && _lastRp){
    const it = (_lastRp.items||[]).find(x=>x.code_norm === code);
    if(it){ card.outerHTML = hitCard(it); bindResult(); }
  }
  const n = pickCount();
  setStep(2, (_lastRp? ('命中 '+_lastRp.matched) : '已检索') + (n? (' · 采用 '+n) : ''), 'ok');
}
function renderRpResult(r){
  _lastRp = r;
  const items = r.items||[];
  const hits = items.filter(x=>x.found);
  const miss = items.filter(x=>!x.found);
  const affect = miss.filter(x=>x.in_container === 0).length;
  const noAffect = miss.length - affect;
  const nPick = pickCount();

  const filterBar = '<div class="row" id="rpCodeFilterWrap" style="gap:6px;margin:0 0 8px">' +
    '<span class="faint">显示</span>' +
    '<span class="seg"><button data-rpf="all"'+(_rpFilter==='all'?' class="on"':'')+'>全部</button>' +
    '<button data-rpf="picked"'+(_rpFilter==='picked'?' class="on"':'')+'>已采用 '+nPick+' 张</button></span>' +
    '<span class="spacer"></span>' +
    '<button class="btn ghost sm" id="rpAdoptAll">全部采用建议图</button>' +
    '</div>';

  const gapBox = miss.length
    ? '<div class="rpgap"><div class="row" style="gap:6px">' +
        '<span class="tag err">影响报告 '+affect+'</span>' +
        '<span class="tag warn">不影响报告 '+noAffect+'</span>' +
        '<span class="faint">'+(affect? '「影响报告」= 本柜没有关联照片，报告⑥不会有它'
                                        : '本柜清单编码都有照片，报告⑥不受影响')+'</span>' +
        '<span class="spacer"></span>' +
        '<button class="btn ghost sm" id="rpGapToggle">展开缺口 ▾</button>' +
      '</div><div id="rpGapList" style="display:none;margin-top:6px">' +
        miss.map(gapCard).join('') + '</div></div>'
    : '';

  const showHits = _rpFilter==='all' ? hits
                 : hits.filter(x=>_rpPicks[x.code_norm]);
  $('#rpResult').innerHTML = filterBar + gapBox +
    (showHits.length
      ? showHits.map(hitCard).join('')
      : '<div class="empty sm"><div class="ec">🔍</div><div class="et">'+
        (_rpFilter==='picked'? '还没有标记「采用」的照片' : '没有命中的货品')+
        '</div><div class="es">'+(_rpFilter==='picked'
          ? '在上面的照片上点「设为采用」，它会成为报告⑥的用图'
          : '换个编码或放宽检索范围')+'</div></div>');
  bindResult();

  $$('#rpResult [data-rpf]').forEach(b=>b.onclick = ()=>{
    _rpFilter = b.dataset.rpf; renderRpResult(r);
  });
  const gt = $('#rpGapToggle');
  if(gt) gt.onclick = ()=>{
    const box = $('#rpGapList');
    const open = box.style.display !== 'none';
    box.style.display = open ? 'none' : '';
    gt.textContent = open ? '展开缺口 ▾' : '收起缺口 ▴';
  };
  const aa = $('#rpAdoptAll');
  if(aa) aa.onclick = ()=>{
    const withRec = items.filter(x=>x.found && (x.photos||[]).some(p=>p.recommended));
    if(!withRec.length) return toast('没有带「建议采用」的结果 —— 先检索','err');
    if(!confirm('把 '+withRec.length+' 个货品全部设为「建议采用」的那张？\n'+
                '（这会覆盖你手动指定的采用图）')) return;
    withRec.forEach(x=>{
      const rec = x.photos.find(p=>p.recommended);
      if(rec) _rpPicks[x.code_norm] = [String(rec.photo_id)];
    });
    savePicks(); renderPickTip(); renderRpResult(r);
    toast('已批量采用 '+withRec.length+' 张','ok');
  };
  renderPickTip();
  $('#rpHint').textContent = '命中 '+r.matched+'（其中本柜有照片 '+
    hits.filter(x=>x.in_container>0).length+'）· 缺口 '+r.missing+
    '：影响报告 '+affect+' 个、不影响 '+noAffect+
    ' 个。点「设为采用」即定报告⑥用图；点缩略图看大图。';
}
const BATCH_NAME = id => {
  const b = getBatchItems().find(x=>x.id===id);
  return b? (b.name||id) : (id||'');
};

/* ── 素材包（②取材的另一种出口）── */
$('#rpExport').onclick = async ()=>{
  if(!_rpCodes.length) return toast('没有编码','err');
  const dir = $('#rpDir').value.trim();
  if(!dir) return toast('先填导出目录','err');
  localStorage.setItem('rpDir', dir);
  $('#rpExport').disabled = true;
  busy(true, '正在导出素材包…');
  try{
    const r = await post('/api/report/export',{dir, codes:_rpCodes,
      batch_ids:$$('#rpBatches .rpB').filter(x=>x.checked).map(x=>x.value),
      container_id: currentCid(),
      all_photos:$('#rpAll').checked,
      long_edge:parseInt($('#rpLong').value)||0,
      picks:_rpPicks});
    $('#rpExpMsg').innerHTML = '已导出：命中 <b>'+r.matched+'</b> / 缺口 <b>'+r.missing+
      '</b>，共 <b>'+r.files+'</b> 个文件 → '+esc(r.dir)+
      (r.report_html? '<br>可打印报告：<b>'+esc(r.report_html)+'</b>（浏览器打开后 Ctrl-P 出 PDF）':'');
    toast('素材包导出完成：'+r.files+' 个文件'+(r.report_html?'，报告已生成':''),'ok');
  }catch(e){ toast('导出失败：'+e.message,'err'); }
  busy(false);
  $('#rpExport').disabled = false;
};

export { BATCH_NAME, rpRenderCodes, _lastRp, loadReportBatches, _rpCodes,
         rpAddCodes, renderRpResult, _rpPicks };

/* ═══════════════════════════════════════════════════════════════════
   三步选项卡：① 选柜 → ② 取材 → ③ 生成与历史
   ═══════════════════════════════════════════════════════════════════ */
function lrTab(key){
  const idx = Math.max(0, Math.min(2, (parseInt(key, 10) || 1) - 1));
  $$('#lrTabs .rt').forEach((el, i)=>el.classList.toggle('on', i === idx));
  $$('#tab-report .lrstep').forEach((w, i)=>{
    w.style.display = (i === idx) ? '' : 'none';
  });
  window.scrollTo(0, 0);
  if(idx === 1) syncStep2();      // 进②时把柜同步到位
}
$$('#lrTabs .rt').forEach(el=>el.onclick = ()=>lrTab(el.dataset.lr));
$('#lrNext2').onclick = ()=>lrTab('2');
$('#lrNext3').onclick = ()=>lrTab('3');

/* ③ 徽章 = 缺口状态优先，否则显示已生成份数 */
let _lrWarns = 0, _lrFiles = 0;
function renderGenBadge(){
  if(_lrWarns) return setStep(3, _lrWarns+' 项待完善', 'warn');
  if(_lrFiles) return setStep(3, _lrFiles+' 份', 'ok');
  setStep(3, '待生成', '');
}
function setStep(n, text, kind){
  // ⚠️ 序号取徽章，不拼 id 字符串（前缀拼接既脆又过不了 id 契约检查）
  const el = $$('#lrTabs .rt .n')[n-1];
  if(!el) return;
  el.textContent = text;
  el.className = 'n' + (kind === 'ok' ? ' ok' : (kind === 'warn' ? ' hot' : ''));
}

/* ── ① 换柜 → ② 全套状态跟着换（P0-2 的根治点）── */
async function onContainerChange(autoLoad){
  const cid = currentCid();
  $('#lrHint').textContent = cid
    ? '②取材会自动跟随这个柜：载入它的清单编码、检索范围锁定它的批次。'
    : '先选柜 —— 报告按柜出，取材与生成都跟着这个柜走。';
  $('#lrPreviewBox').innerHTML = '';
  _lrWarns = 0; renderGenBadge();      // 换柜 = 旧柜的缺口结论作废
  if(!cid){ setStep(2, '未检索', ''); return; }
  await loadReportBatches();            // 范围锁定新柜
  loadPicks();                          // 采用标记按柜存取
  renderPickTip();
  if(autoLoad !== false) await loadCodesOf(cid, true);
}
async function syncStep2(){
  const cid = currentCid();
  if(!cid){
    toast('先在①选柜 —— 取材按柜进行','err');
    lrTab('1');
    return;
  }
  await loadReportBatches();
  if(!_rpCodes.length) await loadCodesOf(cid, true);
  loadPicks(); renderPickTip();
}

/* ── ① 就绪度 ── */
$('#lrPreview').onclick = async ()=>{
  const cid = currentCid();
  if(!cid) return toast('先选择柜','err');
  const box = $('#lrPreviewBox');
  box.innerHTML = '<span class="faint">检查中…</span>';
  try{
    const d = await api('/api/report/loading-preview?container_id='+encodeURIComponent(cid)
      +'&reverse='+($('#lrReverse').checked?1:0));
    const s = d.summary, m = d.meta;
    const warns = [];
    if(!s.row_total) warns.push('还没导产品清单（Packing list 没法出）');
    if(s.row_unchecked) warns.push(s.row_unchecked+' 行未核对 —— 报告里这几行会留空，不会替你猜 PASS');
    if(s.qty_unparsed) warns.push(s.qty_unparsed+' 行数量列不是数字（合计时已跳过）');
    if(s.condition_missing) warns.push('柜况图缺 '+s.condition_missing+'/4（对应区块会写 Not provided）');
    if(!s.truck_photos) warns.push('没有卡车头/装柜过程照片（区块⑦会是空的）');
    if(!s.check_photos) warns.push('还没有照片关联到清单编码（区块⑥会是空的）');
    box.innerHTML = '<div class="row" style="gap:8px;flex-wrap:wrap">'
      +'<span class="tag">柜 '+esc(m.container_no)+'</span>'
      +'<span class="tag">清单行 '+s.row_total+'</span>'
      +'<span class="tag">Order 合计 '+(s.order_total==null?'—':s.order_total)+'</span>'
      +'<span class="tag">Loading 合计 '+(s.loading_total==null?'—':s.loading_total)+'</span>'
      +'<span class="tag">核对照 '+s.check_photos+'</span>'
      +'<span class="tag">卡车照 '+s.truck_photos+'</span>'
      +'<span class="tag '+(s.condition_missing?'warn':'ok')+'">柜况图 '+(s.condition_photos)+'/4</span>'
      +'</div>'
      +(warns.length? '<div class="faint" style="margin-top:6px">⚠ '+warns.map(esc).join('；')+'</div>'
                    : '<div class="faint" style="margin-top:6px">就绪，可以直接生成。</div>');
    setStep(1, s.row_total? ('行 '+s.row_total) : '缺清单', s.row_total? 'ok':'warn');
    _lrWarns = warns.length;
    renderGenBadge();
  }catch(e){ box.innerHTML = '<span class="tag err">检查失败：'+esc(e.message)+'</span>'; }
};

/* ── ③ 生成（picks 来自②的采用）── */
$('#lrGen').onclick = async ()=>{
  const cid = currentCid();
  if(!cid) return toast('先选择柜（报告按柜出）','err');
  const msg = $('#lrMsg'), box = $('#lrResult');
  const picks = ($('#lrUsePicks') && $('#lrUsePicks').checked) ? {..._rpPicks} : null;
  const nPicks = picks ? Object.values(picks)
    .reduce((a,v)=>a+((Array.isArray(v)?v.length:1)), 0) : 0;
  msg.textContent = '生成中（几百行+几百图要几十秒，别关页面）'
    + (nPicks? ('· ⑥用②选中的 '+nPicks+' 张') : '（⑥按每件货自动取图）') + '…';
  box.innerHTML = '';
  $('#lrGen').disabled = true;
  try{
    const r = await post('/api/report/loading-docx', {container_id: cid,
      reverse: $('#lrReverse').checked,
      long_edge: parseInt($('#lrLong').value)||1200,
      picks: picks || undefined});
    const s = r.summary || {};
    box.innerHTML = '<div class="panel" style="margin:0"><div class="phead"><h3>已生成 '+esc(r.container_no)+'</h3></div>'
      +'<div class="faint">清单 '+s.row_total+' 行 · 嵌入图片 '+r.photos+' 张 · '
      +(r.bytes/1048576).toFixed(1)+' MB · '+esc(r.path||'')
      +(nPicks? ('<br>⑥ 用②选中的照片 '+nPicks+' 张') : '')
      +'</div>'
      +'<div class="row" style="margin-top:8px"><a class="btn sm" href="'+esc(r.download)+'">下载 docx</a>'+
      (r.renamed? ' <span class="faint">同名文件被占用，已自动另存（关掉 Word 里那份再生成可覆盖原名）</span>':'')+
      '</div></div>';
    msg.textContent = '';
    toast(r.note ? ('装柜报告已生成，但 '+r.note) : ('装柜报告已生成（'+r.photos+' 图）'),
          r.renamed ? 'warn' : 'ok');
    _lrWarns = 0;
    renderGenBadge();
    lrTab('3');
    loadReportFiles();
  }catch(e){
    msg.textContent = '';
    box.innerHTML = '<span class="tag err">生成失败：'+esc(e.message)+'</span>';
  }
  $('#lrGen').disabled = false;
};

/* ── 报告档案（v5 6.3）：概览卡 + 按柜/文件名筛选 + 柜号列 ──
   ⚠️ 柜号**只用后端 container_no**（后端按 `CNTR#<柜号>-` 解析）。
      原来前端自己写了一份 `/#([A-Z]{4}\d+)/` 正则贴在文件名下面 ——
      两处各写一份必然漂移（后端改了口径前端看不出来），已去掉。 */
function fmtSize(b){ return b >= 1048576 ? (b/1048576).toFixed(1)+' MB'
                                          : Math.max(1, Math.round(b/1024))+' KB'; }
let _rfAll = [];
async function loadReportFiles(){
  let d;
  try{ d = await api('/api/report/loading-list'); }
  catch(e){ return; }
  _rfAll = d.items || [];
  _renderRfContainers();
  renderReportFiles();
}
function _renderRfContainers(){
  const sel = $('#rfContainer');
  if(!sel) return;
  const nos = [...new Set(_rfAll.map(f=>f.container_no).filter(Boolean))].sort();
  const cur = sel.value;
  sel.innerHTML = '<option value="">全部柜（'+nos.length+'）</option>'
    + nos.map(n=>'<option value="'+esc(n)+'">'+esc(n)+'</option>').join('');
  if(cur && nos.indexOf(cur) >= 0) sel.value = cur;
}
function renderReportFiles(){
  const cid = ($('#rfContainer')||{}).value || '';
  const q = (($('#rfQ')||{}).value || '').trim().toLowerCase();
  const items = _rfAll.filter(f =>
    (!cid || f.container_no === cid) &&
    (!q || (f.name || '').toLowerCase().indexOf(q) >= 0));

  // ② 资产概览（全量口径 —— 筛选只改显示，不改结论）
  const bytesAll = _rfAll.reduce((a, x)=>a + (x.bytes || 0), 0);
  const month = new Date().toISOString().slice(0, 7);
  const monthNew = _rfAll.filter(f=>String(f.mtime || '').slice(0, 7) === month).length;
  const cntrs = new Set(_rfAll.map(f=>f.container_no).filter(Boolean)).size;
  const card = (n, l)=>'<div class="card"><div class="n">'+esc(n)+'</div>'
    +'<div class="l">'+esc(l)+'</div></div>';
  const box = $('#rfCards');
  if(box) box.innerHTML = card(_rfAll.length, '总份数')
    + card(fmtSize(bytesAll), '占用空间')
    + card(monthNew, '本月新增')
    + card(cntrs, '已归档柜数');

  const tot = $('#rpFilesTotal');
  if(tot) tot.textContent = _rfAll.length
    ? ('显示 '+items.length+' / 共 '+_rfAll.length+' 份 · 占用 '+fmtSize(bytesAll)) : '';
  $('#rpFilesEmpty').style.display = items.length? 'none':'block';
  $('#rpFilesBody').innerHTML = items.map(f=>{
    const cno = f.container_no || '';
    return '<tr><td>'+esc(f.name)+'</td>'
      +'<td>'+(cno ? '<span class="tag acc">'+esc(cno)+'</span>'
                   : '<span class="faint">未解析出柜号</span>')+'</td>'
      +'<td class="faint">'+fmtSize(f.bytes)+'</td>'
      +'<td class="faint">'+esc((f.mtime||'').replace('T',' ').slice(0,16))+'</td>'
      +'<td><a class="btn sm" href="'+esc(f.download)+'">下载</a> '
      +'<button class="btn ghost sm" data-rf-del="'+esc(f.name)+'">删除</button></td></tr>';
  }).join('');
  $$('#rpFilesBody [data-rf-del]').forEach(b=>b.onclick=async ()=>{
    const name = b.dataset.rfDel;
    if(!confirm('删除已生成的报告？\n\n'+name+'\n\n删了就没了，需要的话要重新生成（按柜重跑一次）。')) return;
    try{
      await del('/api/report/loading-file?path='+encodeURIComponent(name));
      toast('已删除（还能重新生成）','ok');
      loadReportFiles();
    }catch(e){ toast('删除失败：'+e.message,'err'); }
  });
  _lrFiles = items.length;
  renderGenBadge();
}
$('#rpFilesReload').onclick = loadReportFiles;
// 档案筛选：只改显示，不动数据（筛选归筛选，当前柜归锚点）
$('#rfContainer').onchange = renderReportFiles;
$('#rfQ').addEventListener('keydown', e=>{ if(e.key === 'Enter') renderReportFiles(); });
$('#rfSearch').onclick = renderReportFiles;
$('#rfReset').onclick = ()=>{
  const s = $('#rfContainer'), q = $('#rfQ');
  if(s) s.value = '';
  if(q) q.value = '';
  renderReportFiles();
};

$('#lrContainer').onchange = ()=>{ onContainerChange(true); };
$('#rpReloadCodes').onclick = ()=>loadCodesOf(currentCid(), false);

onTab('report', loadReportBatches);
onTab('report', loadReportFiles);
onTab('report', async ()=>{
  await loadContainerOptions();
  const pending = localStorage.getItem('lrCid');
  if(pending){
    $('#lrContainer').value = pending;
    localStorage.removeItem('lrCid');
    lrTab('3');                 // 从柜页点「出报告」过来 → 直接落在③生成
  }
  // ⚠️ 刷新后柜是「被程序恢复」的，不会有 change 事件 —— 必须显式跑一次
  //    联动，否则②编码池是空的（实测：刷新后 0 个编码）。
  if(currentCid()) await onContainerChange(true);
  else renderPickTip();
});
