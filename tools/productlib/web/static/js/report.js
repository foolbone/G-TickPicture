// report.js —— 预检照片检索
import { $, $$, api, post, esc, toast, emptyHtml, go, onTab } from './core.js';
import { openDrawer, setDrawerList } from './drawer.js';
import { getBatchItems, setBatchItems } from './batches.js';

/* ── 按柜号加载已导入的产品清单 ── */
async function loadChecklistBatches(){
  try{
    const d = await api('/api/checklist-batches');
    const sel = $('#rpChecklistBatch');
    if(!sel) return;
    sel.innerHTML = '<option value="">按柜号加载清单…</option>' +
      (d.items||[]).map(b=>{
        const label = b.container_no ? ('【'+esc(b.container_no)+'】') : '';
        return '<option value="'+esc(b.id)+'">'+label+esc(b.name||b.id)+
               ' ('+(b.product_count||0)+' 个产品 · '+esc((b.created_at||'').slice(0,10))+')</option>';
      }).join('');
  }catch(e){ /* 没有清单批次时静默 */ }
}
$('#rpLoadBatch').onclick = async ()=>{
  const bid = $('#rpChecklistBatch').value;
  if(!bid) return toast('先选择一个清单批次');
  try{
    const d = await api('/api/batches/'+bid+'/products');
    const codes = (d.items||[]).map(p=>p.code_norm||p.code);
    const n = rpAddCodes(codes);
    toast('已加载 '+codes.length+' 个编码（新录入 '+n+' 个，去重后共 '+_rpCodes.length+'）','ok');
  }catch(e){ toast('加载失败：'+e.message,'err'); }
};

/* ── 报告素材 ── */
let _rpCodes = [];
async function loadReportBatches(){
  if(!getBatchItems().length){
    try{ setBatchItems((await api('/api/batches')).items); }catch(e){ setBatchItems([]); }
  }
  const box = $('#rpBatches');
  const batches = getBatchItems();
  if(!batches.length){
    box.innerHTML = emptyHtml('🗂️','还没有照片批次','先导入照片，再回来按货品编码检索',
      '<button class="btn sm ghost" id="rpGoImport">去导入照片</button>','sm');
    const gi = $('#rpGoImport'); if(gi) gi.onclick = ()=>go('batches');
    return;
  }
  // batches 已按 created_at DESC 排序，第一个即最新
  const latestId = batches[0]?.id;
  box.innerHTML = batches.map((b,i)=>{
    const isLatest = b.id===latestId;
    return '<label class="rp-batch'+(isLatest?' latest':'')+'">'+
      '<input type="checkbox" class="rpB" value="'+b.id+'">'+
      '<span class="rp-bn">'+esc(b.name||b.id)+'</span>'+
      '<span class="rp-bc">'+b.unique+' 张</span>'+
      (isLatest? '<span class="tag warn">最新</span>':'')+
    '</label>';
  }).join('');
}
function rpRenderCodes(){
  const n = _rpCodes.length;
  $('#rpCodeCount').textContent = n? (n+' 个编码') : '0 个编码';
  $('#rpCodes').innerHTML = n
    ? _rpCodes.map((c,i)=>'<span class="chip btn" data-rp-del="'+i+'" title="点击移除">'+esc(c)+'</span>').join('')
    : emptyHtml('📋','还没有编码','粘贴后点「解析文本」，或从清单表提取','','sm');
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
  toast('正在解析清单…');
  try{
    const r = await api('/api/report/codes-from-file',{method:'POST',body:fd});
    const n = rpAddCodes(r.codes);
    toast('提取到 '+r.count+' 个编码，新录入 '+n+' 个（去重后共 '+_rpCodes.length+'）','ok');
  }catch(err){ toast('提取失败：'+err.message,'err'); }
  e.target.value='';
};
$('#rpClear').onclick = ()=>{
  _rpCodes = []; _lastRp = null;
  for(const k of Object.keys(_rpPicks)) delete _rpPicks[k];
  rpRenderCodes();
  $('#rpResult').innerHTML = ''; $('#rpExportPanel').style.display = 'none';
  $('#rpHint').textContent = '检索同时给每张照片打建议标签与理由：标准图 / 最新 / 高清 / 近标准图，并标出建议采用的一张。';
};
$('#rpCodes').addEventListener('click', e=>{
  if(e.target.dataset.rpDel !== undefined){
    _rpCodes.splice(+e.target.dataset.rpDel, 1); rpRenderCodes();
  }
});

/* ── 批次快捷操作 ── */
$('#rpBatchAll').onclick = ()=>{ $$('#rpBatches .rpB').forEach(c=>c.checked=true); };
$('#rpBatchNone').onclick = ()=>{ $$('#rpBatches .rpB').forEach(c=>c.checked=false); };
$('#rpBatchLatest').onclick = ()=>{
  const latest = $('#rpBatches .rp-batch.latest .rpB');
  if(latest){ $$('#rpBatches .rpB').forEach(c=>c.checked=false); latest.checked=true; }
};

$('#rpGo').onclick = async ()=>{
  if(!_rpCodes.length) return toast('先录入货品编码','err');
  const bids = $$('#rpBatches .rpB').filter(x=>x.checked).map(x=>x.value);
  const stdOnly = $('#rpStdOnly').checked;
  const stdPrefer = $('#rpStdPrefer').checked;
  $('#rpGo').disabled = true;
  try{
    const r = await post('/api/report/lookup',{codes:_rpCodes, batch_ids:bids,
      std_only:stdOnly, std_prefer:stdPrefer});
    renderRpResult(r);
    $('#rpExportPanel').style.display = 'block';
  }catch(e){ toast('检索失败：'+e.message,'err'); }
  $('#rpGo').disabled = false;
};
const BATCH_NAME = id => { const b=getBatchItems().find(x=>x.id===id); return b? (b.name||id) : (id||''); };
const _rpPicks = {};
let _lastRp = null;
function renderRpResult(r){
  _lastRp = r;
  // 缺口置顶：导出前先看清缺什么，命中的排在后面
  const sorted = (r.items||[]).slice().sort((a,b)=>(a.found?1:0)-(b.found?1:0));
  // 缺口分两类，不能混着说：真缺口（全库没照片）vs 假缺口（照片在别的批次）。
  // 以前统一报「所选批次内无照片」，老板据此以为数据丢了 —— 提示撒谎比没提示更伤。
  const missItems = (r.items||[]).filter(x=>!x.found);
  const nMiss = missItems.length;
  const nFake = missItems.filter(x=>(x.other_batches||[]).length).length;
  const gapTip = nMiss
    ? '<div class="rpgap"><span class="tag err">'+nMiss+' 个缺口</span>'+
      (nFake? '<span class="faint">其中 <b>'+nFake+'</b> 个只是照片不在所选批次'
             +'（放宽批次即可命中，不是数据缺失）；真缺口 '+(nMiss-nFake)+' 个。</span>'
            : '<span class="faint">这些货品全库都没有关联照片 —— 可先在「新产品确认」补照片或补编码，再导出。</span>')
      +'</div>'
    : '';
  $('#rpResult').innerHTML = gapTip + sorted.map(it=>{
    if(!it.found){
      const ob = it.other_batches||[];
      const why = ob.length
        ? '<div class="rp-why">照片在别的批次：<b>'+
            ob.map(b=>esc(b.name)+'('+b.n+' 张)').join('、')+'</b>'+
          '<button class="btn sm" data-expand="'+esc(ob.map(b=>b.id).join(','))+
            '" title="把这些批次加到检索范围并重检">加选并重检</button>'+
          '<button class="btn sm ghost" data-expand="" title="取消批次限制，全库重检">不限批次重检</button></div>'
        : '';
      return '<div class="rp-item miss"><div class="hd">'+
        '<span class="tag err">缺口</span><span class="code">'+esc(it.input)+'</span>'+
        '<span class="muted">'+esc(it.reason||'')+'</span></div>'+why+'</div>';
    }
    const pick = _rpPicks[it.code_norm];
    const shots = it.photos.map(p=>{
      const isPick = pick===String(p.photo_id);
      const isRec = p.recommended || isPick;
      const reasons = p.reasons||[];
      const first = reasons.find(x=>x && x!=='备选') || '';
      return '<div class="rp-shot'+(isRec?' rec':'')+'" data-pid="'+p.photo_id+'"'+
        ' title="'+esc(reasons.join('；')||'备选')+'">'+
        (isPick? '<span class="rec-mark mine">人工指定</span>'
               : (p.recommended? '<span class="rec-mark">建议采用</span>':''))+
        '<img loading="lazy" src="/thumb/'+p.photo_id+'">'+
        '<div class="tl">'+p.tags.map(t=>'<span class="tag acc">'+esc(t)+'</span>').join('')+'</div>'+
        (first? '<div class="rs">'+esc(first)+'</div>':'<div class="rs"></div>')+
        '<div class="ft">'+(p.taken_at||'').replace('T',' ').slice(0,16)+' · '+esc(BATCH_NAME(p.batch_id))+'</div>'+
        '<button class="pickbtn" data-pick="'+p.photo_id+'" data-code="'+esc(it.code_norm)+'">'+
          (isPick? '采用中':'设为采用')+'</button>'+
      '</div>';
    }).join('');
    return '<div class="rp-item"><div class="hd">'+
      '<span class="tag ok">命中</span><span class="code">'+esc(it.code)+'</span>'+
      '<span class="muted">'+esc(it.name||'')+'</span>'+
      '<span class="tag">'+it.photo_count+' 张可用</span></div>'+
      '<div class="rp-shots">'+shots+'</div></div>';
  }).join('');
  // 检索结果网格也纳入抽屉左右切换序列
  const rpCards = $$('#rpResult .rp-shot');
  setDrawerList(rpCards.map(el=>el.dataset.pid));
  rpCards.forEach(el=>el.onclick=()=>openDrawer(el.dataset.pid));
  $$('#rpResult .pickbtn').forEach(b=>b.onclick=e=>{
    e.stopPropagation();
    const code = b.dataset.code, pid = String(b.dataset.pick);
    if(_rpPicks[code]===pid) delete _rpPicks[code];
    else _rpPicks[code] = pid;
    if(_lastRp) renderRpResult(_lastRp);
  });
  // 假缺口的一键修正：把照片所在的批次加进检索范围（空 = 不限批次）后重检
  $$('#rpResult [data-expand]').forEach(b=>b.onclick=e=>{
    e.stopPropagation();
    const ids = (b.dataset.expand||'').split(',').filter(Boolean);
    const boxes = $$('#rpBatches .rpB');
    if(!ids.length) boxes.forEach(x=>{ x.checked = false; });
    else ids.forEach(id=>{ const t = boxes.find(x=>x.value===id); if(t) t.checked = true; });
    $('#rpGo').click();
  });
  $('#rpHint').textContent = '检索完成：命中 '+r.matched+' 个货品，缺口 '+r.missing+' 个。'
    +'悬浮照片看推荐理由，点「设为采用」替换导出用图；缺口货品请先在新产品确认补照片或补编码。';
}
$('#rpExport').onclick = async ()=>{
  if(!_rpCodes.length) return toast('没有编码','err');
  const dir = $('#rpDir').value.trim();
  if(!dir) return toast('先填导出目录','err');
  localStorage.setItem('rpDir', dir);
  $('#rpExport').disabled = true;
  try{
    const r = await post('/api/report/export',{dir, codes:_rpCodes, batch_ids:$$('#rpBatches .rpB').filter(x=>x.checked).map(x=>x.value),
      all_photos:$('#rpAll').checked,
      long_edge:parseInt($('#rpLong').value)||0,
      picks:_rpPicks});
    $('#rpExpMsg').innerHTML = '已导出：命中 <b>'+r.matched+'</b> / 缺口 <b>'+r.missing+
      '</b>，共 <b>'+r.files+'</b> 个文件 → '+esc(r.dir)+
      (r.report_html? '<br>可打印报告：<b>'+esc(r.report_html)+'</b>（浏览器打开后 Ctrl-P 出 PDF）':'');
    toast('素材包导出完成：'+r.files+' 个文件'+(r.report_html?'，报告已生成':''),'ok');
  }catch(e){ toast('导出失败：'+e.message,'err'); }
  $('#rpExport').disabled = false;
};

export { BATCH_NAME, rpRenderCodes, _lastRp, loadReportBatches, _rpCodes, rpAddCodes, renderRpResult, _rpPicks };

onTab('report', loadReportBatches);
onTab('report', loadChecklistBatches);
