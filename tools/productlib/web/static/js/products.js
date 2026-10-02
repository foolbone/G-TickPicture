// products.js —— 由 index.html 内联脚本拆分而来，逻辑未改
import { $, $$, api, post, patch, del, esc, toast, emptyHtml, busy, go, onTab, revTab, setRevCount, kindCls, kindName, kindChip, kindBadge, KIND_LABELS } from './core.js';
import { shotCard, bindShots } from './photos.js';
import { openDrawer, setDrawerList } from './drawer.js';
import { loadStats } from './home.js';

/* ── 产品 ── */
const P_PAGE = 50;
let pPage = 0;
async function loadProducts(reset){
  if(reset) pPage = 0;
  const q = $('#pQ').value.trim(), has = $('#pHas').value;
  const sort = ($('#pSort') && $('#pSort').value) || 'gap';
  const container = ($('#pContainer') && $('#pContainer').value) || '';
  const d = await api('/api/products?q='+encodeURIComponent(q)+'&has='+has
    +'&sort='+sort+'&container='+encodeURIComponent(container)
    +'&limit='+P_PAGE+'&offset='+(pPage*P_PAGE));
  const rows = d.items, total = d.total||0;
  const pages = Math.max(1, Math.ceil(total/P_PAGE));
  $('#pgInfo').textContent = '第 '+(pPage+1)+' / '+pages+' 页 · 共 '+total+' 条';
  $('#pgPrev').disabled = pPage<=0;
  $('#pgNext').disabled = pPage>=pages-1;
  $('#pEmpty').style.display = rows.length? 'none':'block';
  $('#pBody').innerHTML = rows.map(p=>{
    const t = p.photo_count>0 ? '<span class="tag ok">'+p.photo_count+'张</span>'
                              : '<span class="tag" style="opacity:.5">0</span>';
    const cand = (p.cand_count>0)
      ? '<span class="tag warn" title="有 '+p.cand_count+' 张候选照片待关联">'+p.cand_count+'待关</span>'
      : '';
    // 柜号：从 origins 或批次关联获取（列表接口暂不返回，留空占位）
    return '<tr data-code="'+esc(p.code_norm)+'">'+
      '<td class="code" title="'+esc(p.code)+'">'+esc(p.code)+'</td>'+
      '<td title="'+esc(p.name||'')+'">'+esc(p.name||'<span class="faint">未命名</span>')+'</td>'+
      '<td class="faint" title="'+esc(p.spec||'')+'" style="font-size:12px">'+
        (p.spec? esc(p.spec) : '<span style="opacity:.4">—</span>')+'</td>'+
      '<td>'+t+cand+'</td>'+
      '<td>'+(p.has_standard
        ? '<span class="tag ok" title="已制作标准图，导出时优先采用">标</span>'
        : '<span class="tag" style="opacity:.35" title="还没做标准图">—</span>')+'</td>'+
      '<td class="faint" style="font-size:11px" title="'+esc(p.container_list||'')+'">'+
        (p.container_list ? esc(p.container_list.split(',')[0]) + (p.container_list.includes(',')?'…':'') : '<span style="opacity:.4">—</span>')+
      '</td></tr>';
  }).join('');
  $$('#pBody tr').forEach(tr=>tr.onclick=()=>{
    $$('#pBody tr').forEach(x=>x.classList.remove('sel'));
    tr.classList.add('sel');
    openProduct(tr.dataset.code);
  });
}
async function openProduct(code){
  const [d, prod, cand] = await Promise.all([
    api('/api/products/'+encodeURIComponent(code)+'/photos'),
    api('/api/products/'+encodeURIComponent(code)).catch(()=>null),
    api('/api/products/'+encodeURIComponent(code)+'/candidates').catch(()=>({items:[]})),
  ]);
  const stdSet = new Set(d.standard_photo_ids||[]);
  // 标题区给足信息：编码 + 品名/规格 + 各类计数，一眼判断这个产品的素材齐不齐
  const _f = prod || {};
  const _miss = (d.missing_batches||[]).length;
  const _cands = (cand.items||[]).length + (cand.group_siblings||[]).length;
  $('#pTitle').innerHTML = '<span class="code">'+esc(code)+'</span>'+
    (_f.name? ' <span class="muted">'+esc(_f.name)+'</span>' : '')+
    (_f.spec? ' <span class="faint">'+esc(_f.spec)+'</span>' : '')+
    ' <span class="tag ok">'+d.items.length+' 张照片</span>'+
    (stdSet.size? ' <span class="tag ok">'+stdSet.size+' 张标准图</span>' : '')+
    (_cands? ' <span class="tag warn">'+_cands+' 张待确认</span>' : '')+
    (_miss? ' <span class="tag err">'+_miss+' 个批次未拍到</span>' : '');
  // 显示删除按钮并绑定
  const delBtn = $('#pDelete');
  if(delBtn){
    delBtn.style.display = '';
    delBtn.dataset.code = code;
  }

  // ① 来源信息：清单导入 / 照片新发现确认 + 关联柜号 + 箱号
  const origins = (prod && prod.origins) || null;
  let originRow = '';
  if(origins){
    const srcLabel = origins.source_type === 'from_photo'
      ? '<span class="tag warn">照片新发现确认</span>'
      : origins.source_type === 'checklist'
        ? '<span class="tag ok">清单导入</span>'
        : '<span class="tag">来源未知</span>';
    const containers = origins.containers || [];
    const cnTags = containers.length
      ? containers.map(c => '<span class="chip">'+esc(c.container_no || c.name || c.id)+'</span>').join('')
      : '<span class="faint">无</span>';
    // 箱号：从关联照片中提取
    const cartons = [...new Set((d.items||[]).map(p=>p.carton_no).filter(Boolean))];
    const cartonHtml = cartons.length
      ? '<span class="carton-tags">'+cartons.map(c=>'<span class="chip">'+esc(c)+'</span>').join('')+'</span>'
      : '<span class="faint">无</span>';
    originRow = '<div class="origin-row">'+
      '<div class="origin-line"><span class="origin-label">来源</span>'+srcLabel+'</div>'+
      '<div class="origin-line"><span class="origin-label">关联柜号</span>'+cnTags+'</div>'+
      '<div class="origin-line"><span class="origin-label">涉及箱号</span>'+cartonHtml+'</div>'+
      '</div>';
  }
  // ② 产品字段内联编辑（品名/规格/材质 —— 直接决定语义匹配质量）
  const f = prod || {};
  const editRow = '<div class="pedit">'+
    '<span class="faint">字段：</span>'+
    [['name','品名'],['spec','规格'],['material','材质']].map(([k,label])=>
      '<label class="pef">'+label+
      '<input type="text" data-pf="'+k+'" data-code="'+esc(code)+'"'+
      ' value="'+esc(f[k]||'')+'" placeholder="未填写"></label>').join('')+
    '<span class="faint" id="peMsg"></span></div>';

  // ② 按批次分组 + 列出「哪些批次没图」
  const groups = {};
  d.items.forEach(p=>{ const k = p.batch_id||'_none'; (groups[k]=groups[k]||[]).push(p); });
  const batchName = id => {
    const b = (d.batches||[]).find(x=>x.id===id);
    return b? (b.name||id) : (id==='_none'? '未归属批次' : (id||''));
  };
  let html = originRow + editRow;
  Object.keys(groups).forEach(k=>{
    html += '<div class="bgroup"><div class="bgh">'+esc(batchName(k))+
      ' <span class="faint">· '+groups[k].length+' 张</span></div>'+
      '<div class="grid">'+groups[k].map(p=>shotCard(p, true, stdSet)).join('')+'</div></div>';
  });
  const miss = d.missing_batches||[];
  if(miss.length){
    html += '<div class="bmiss" id="bMissBox">'+
      '<div class="bmiss-summary"><span class="bmiss-arrow">▶</span>'+
      '<span class="tag warn">'+miss.length+' 个批次未拍到</span>'+
      '<span class="faint">点击展开查看</span></div>'+
      '<div class="bmiss-detail">'+miss.map(b=>esc(b.name||b.id)).join('、')+
      '<br><span style="opacity:.7">这些批次里没有该产品的照片，整箱是否拍全以此为准</span></div></div>';
  }
  const hasCandidates = (cand.items||[]).length > 0 || (cand.group_siblings||[]).length > 0;
  if(!d.items.length){
    if(hasCandidates){
      html += '<div class="empty-compact">已关联 0 张照片，下方有候选照片待确认'
        +'<br><button class="btn sm ghost" data-go="review" style="margin-top:4px">去新产品确认</button></div>';
    } else {
      html += emptyHtml('🖼️','这个产品还没有关联到任何照片','在人工标注确认里认领，或确认清单编码与照片上的是否一致',
        '<button class="btn sm ghost" data-go="review">去新产品确认</button>');
    }
  }

  // ── 待确认区：同组待确认 + 可能关联 ──
  // ⚠️ 原来两块上下排列，第二块被推到很下面，老板看不见。
  //    改成**并排两列**，两块一起出现在视野里。
  const siblings = cand.group_siblings||[];
  const cands = cand.items||[];
  if(siblings.length || cands.length){
    html += '<div class="confirm-row">';

    // ③ 同组待确认：已关联照片的同组其他照片（标签特写+全景图连拍），强语义推荐
    if(siblings.length){
      const sg = {};
      siblings.forEach(s=>{ (sg[s.group_idx]=sg[s.group_idx]||[]).push(s); });
      html += '<div class="bgroup confirm-col" style="border-color:#C99A4E">'+
        '<div class="bgh" style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">'+
        '<span class="tag warn">同组待确认</span> '+
        '<span class="faint">· '+siblings.length+' 张同组连拍</span>'+
        '<span class="spacer"></span>'+
        '<label style="font-size:12px;cursor:pointer"><input type="checkbox" id="sibSelAll"> 全选</label>'+
        '<button class="btn sm" id="sibBatchLink" disabled>关联选中</button></div>'+
        '<div class="confirm-body">'+
        Object.keys(sg).map(gid=>{
          const items = sg[gid];
          return '<div style="margin-top:8px"><span class="faint" style="font-size:12px">组 '+esc(gid)+' · '+items.length+' 张</span>'+
            '<div class="cand-list">'+items.map(s=>{
              return '<div class="cand-item">'+
                '<input type="checkbox" class="sib-check" value="'+s.photo_id+'" style="margin-right:4px">'+
                '<img loading="lazy" src="'+s.thumb+'" data-full="'+s.photo_id+'" class="cand-thumb">'+
                '<div class="cand-info">'+
                  '<div class="cand-row">'+
                    '<span class="tag warn">同组连拍</span>'+
                    '<span class="faint">'+(s.photo_kind? kindName(s.photo_kind):'未分类')+'</span>'+
                  '</div>'+
                  '<div class="faint" style="margin-top:3px">'+esc(s.file)+
                    ' · '+(s.taken_at||'').replace('T',' ').slice(5,16)+'</div>'+
                '</div>'+
                '<button class="btn sm ghost" data-sib-link="'+s.photo_id+'" data-code="'+esc(code)+'">单张关联</button>'+
              '</div>';
            }).join('')+'</div></div>';
        }).join('')+'</div></div>';
    }

    // ④ 可能关联的图片：读出来像但尚未关联的候选照片，一键关联
    if(cands.length){
      html += '<div class="bgroup confirm-col">'+
        '<div class="bgh" style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">'+
        '可能关联的图片 <span class="faint">· '+cands.length+' 张候选</span>'+
        '<span class="spacer"></span>'+
        '<label style="font-size:12px;cursor:pointer"><input type="checkbox" id="candSelAll"> 全选</label>'+
        '<button class="btn sm" id="candBatchLink" disabled>关联选中</button></div>'+
        '<div class="confirm-body">'+
        '<div class="cand-list">'+cands.map(c=>{
          const bm = c.best_match||{};
          const modeTag = bm.mode==='exact'
            ? '<span class="tag ok">精确</span>'
            : '<span class="tag warn">模糊·核对</span>';
          const srcTag = bm.src==='vision' ? '多模态读码' : 'OCR';
          return '<div class="cand-item">'+
            '<input type="checkbox" class="cand-check" value="'+c.photo_id+'" style="margin-right:4px">'+
            '<img loading="lazy" src="'+c.thumb+'" data-full="'+c.photo_id+'" class="cand-thumb">'+
            '<div class="cand-info">'+
              '<div class="cand-row">'+modeTag+
                '<span class="tag">'+srcTag+'</span>'+
                '<span class="code">读出「'+esc(bm.raw||'')+'」</span>'+
                '<span class="faint">置信 '+Math.round((bm.score||0)*100)+'%</span>'+
              '</div>'+
              '<div class="faint" style="margin-top:3px">'+esc(c.file)+
                ' · '+(c.taken_at||'').replace('T',' ').slice(5,16)+'</div>'+
            '</div>'+
            '<button class="btn sm ghost" data-cand-link="'+c.photo_id+'" data-code="'+esc(code)+'">单张关联</button>'+
          '</div>';
        }).join('')+'</div></div></div>';
    }
    html += '</div>';
  }

  $('#pShots').innerHTML = html;
  bindShots('#pShots');
  // 警告框折叠/展开
  const missBox = $('#bMissBox');
  if(missBox) missBox.onclick = ()=> missBox.classList.toggle('open');
  // 注：手动关联照片面板已按老板要求移除（10-02）

  // 候选照片点击看大图
  $$('#pShots .cand-thumb').forEach(im=>im.onclick=()=>{
    setDrawerList([im.dataset.full]);
    openDrawer(im.dataset.full);
  });
  // 候选单张关联
  $$('#pShots [data-cand-link]').forEach(b=>b.onclick=async ()=>{
    try{
      await post('/api/links',{photo_id:b.dataset.candLink, code:b.dataset.code, by:'web'});
      toast('已关联','ok');
      loadStats();
      openProduct(b.dataset.code);
    }catch(e){ toast('关联失败：'+e.message,'err'); }
  });
  // 候选批量关联：全选 + 选中计数 + 批量按钮
  const candChecks = $$('#pShots .cand-check');
  const candSelAll = $('#candSelAll');
  const candBatchBtn = $('#candBatchLink');
  function updateCandBatch(){
    const checked = candChecks.filter(c=>c.checked);
    if(candBatchBtn) candBatchBtn.disabled = checked.length===0;
    if(candBatchBtn) candBatchBtn.textContent = checked.length? '关联选中('+checked.length+')' : '关联选中';
    if(candSelAll) candSelAll.checked = checked.length===candChecks.length && candChecks.length>0;
  }
  if(candSelAll) candSelAll.onchange = ()=>{
    candChecks.forEach(c=>c.checked=candSelAll.checked);
    updateCandBatch();
  };
  candChecks.forEach(c=>c.onchange=updateCandBatch);
  if(candBatchBtn) candBatchBtn.onclick = async ()=>{
    const pids = candChecks.filter(c=>c.checked).map(c=>c.value);
    if(!pids.length) return;
    try{
      await post('/api/links',{photo_ids:pids, code:code, by:'web'});
      toast('已批量关联 '+pids.length+' 张','ok');
      loadStats();
      openProduct(code);
    }catch(e){ toast('批量关联失败：'+e.message,'err'); }
  };

  // 同组单张关联
  $$('#pShots [data-sib-link]').forEach(b=>b.onclick=async ()=>{
    try{
      await post('/api/links',{photo_id:b.dataset.sibLink, code:b.dataset.code, by:'web'});
      toast('已关联同组照片','ok');
      loadStats();
      openProduct(b.dataset.code);
    }catch(e){ toast('关联失败：'+e.message,'err'); }
  });
  // 同组批量关联
  const sibChecks = $$('#pShots .sib-check');
  const sibSelAll = $('#sibSelAll');
  const sibBatchBtn = $('#sibBatchLink');
  function updateSibBatch(){
    const checked = sibChecks.filter(c=>c.checked);
    if(sibBatchBtn) sibBatchBtn.disabled = checked.length===0;
    if(sibBatchBtn) sibBatchBtn.textContent = checked.length? '关联选中('+checked.length+')' : '关联选中';
    if(sibSelAll) sibSelAll.checked = checked.length===sibChecks.length && sibChecks.length>0;
  }
  if(sibSelAll) sibSelAll.onchange = ()=>{
    sibChecks.forEach(c=>c.checked=sibSelAll.checked);
    updateSibBatch();
  };
  sibChecks.forEach(c=>c.onchange=updateSibBatch);
  if(sibBatchBtn) sibBatchBtn.onclick = async ()=>{
    const pids = sibChecks.filter(c=>c.checked).map(c=>c.value);
    if(!pids.length) return;
    try{
      await post('/api/links',{photo_ids:pids, code:code, by:'web'});
      toast('已批量关联 '+pids.length+' 张同组照片','ok');
      loadStats();
      openProduct(code);
    }catch(e){ toast('批量关联失败：'+e.message,'err'); }
  };

  // 内联编辑：失焦即存（编码不可改）
  $$('#pShots [data-pf]').forEach(inp=>{
    inp.onchange = async ()=>{
      const code = inp.dataset.code, k = inp.dataset.pf, v = inp.value.trim();
      try{
        await patch('/api/products/'+encodeURIComponent(code), {[k]:v});
        $('#peMsg').textContent = '已保存';
        setTimeout(()=>{ if($('#peMsg')) $('#peMsg').textContent=''; }, 2000);
      }catch(e){ toast('保存失败：'+e.message,'err'); }
    };
  });
}

/* ── 布局切换：上下（默认）/ 左右 ──
   左右分栏时左侧表格被压得很窄（编码列 150px + 品名 + 柜号就撑爆了），
   右侧详情也没空间展开。默认改成上下：表格全宽、详情全宽，
   两块都拿到完整宽度。需要对照浏览时可切回左右。 */
const P_LAYOUT_KEY = 'pLayout';
function setPLayout(mode){
  const box = $('#pSplit');
  if(!box) return;
  const stack = mode === 'stack';
  box.classList.toggle('stack', stack);
  box.classList.toggle('split', !stack);
  const btn = $('#pLayout');
  if(btn) btn.textContent = '布局：' + (stack ? '上下' : '左右');
  try{ localStorage.setItem(P_LAYOUT_KEY, stack ? 'stack' : 'split'); }catch(e){}
}
function initPLayout(){
  let mode = 'stack';                     // 默认上下
  try{ mode = localStorage.getItem(P_LAYOUT_KEY) || 'stack'; }catch(e){}
  setPLayout(mode);
  const btn = $('#pLayout');
  if(btn) btn.onclick = ()=>{
    const box = $('#pSplit');
    setPLayout(box && box.classList.contains('stack') ? 'split' : 'stack');
  };
}
initPLayout();

export { pPage, openProduct, P_PAGE, loadProducts };

/* ── 产品列表工具栏 + 清单导入（产品库自己的控件，别放 drawer.js）── */
if($('#pSearch')) $('#pSearch').onclick = ()=>loadProducts(true);
$('#pQ').onkeydown = e=>{ if(e.key==='Enter') loadProducts(true); };
$('#pHas').onchange = ()=>loadProducts(true);
$('#pSort').onchange = ()=>loadProducts(true);
$('#pContainer').onchange = ()=>loadProducts(true);
// 加载柜号下拉
async function loadContainerOptions(){
  try{
    const batches = await api('/api/batches');
    const sel = $('#pContainer');
    if(!sel) return;
    const containers = [...new Set((batches.items||batches||[]).map(b=>b.container_no).filter(Boolean))];
    const cur = sel.value;
    sel.innerHTML = '<option value="">全部柜号</option>' +
      containers.map(c=>'<option value="'+c+'">'+c+'</option>').join('');
    if(cur && containers.includes(cur)) sel.value = cur;
  }catch(e){}
}
loadContainerOptions();
$('#pgPrev').onclick = ()=>{ if(pPage>0){ pPage--; loadProducts(false); window.scrollTo(0,0); } };
$('#pgNext').onclick = ()=>{ pPage++; loadProducts(false); window.scrollTo(0,0); };
$('#pImport').onclick = ()=>$('#pFile').click();
$('#pTmpl').onclick = ()=>{ window.location.href = '/api/products/template'; };
$('#pImport2').onclick = ()=>$('#pFile').click();
/* 补关联：把已治理但没关联上的照片，用当前产品清单重匹配一次。
   照片先于清单导入时自动关联会全部落空（索引建自 products 表），
   清单导入时后端已自动补过一次；这里是手工兜底入口。 */
$('#pRelink').onclick = async ()=>{
  toast('正在补关联…');
  try{
    const r = await api('/api/products/relink',{method:'POST'});
    if(r.written > 0){
      toast('补关联完成：新增 '+r.written+' 条关联，覆盖 '+r.candidates+' 张照片',
            'ok');
      loadStats(); loadProducts(true);
    }else if(r.candidates > 0){
      toast('没有新增关联：'+r.candidates+' 张照片的识别结果已存在或低于阈值', 'ok');
    }else if(r.scanned > 0){
      toast('没有可补的：'+r.scanned+' 张候选照片都没匹配上清单编码', 'ok');
    }else{
      toast('没有需要补关联的照片', 'ok');
    }
  }catch(err){ toast('补关联失败：'+err.message,'err'); }
};

$('#pFile').onchange = async e=>{
  const f = e.target.files[0]; if(!f) return;
  const fd = new FormData(); fd.append('file', f);
  const cn = ($('#pImportContainer')?.value || '').trim();
  if(cn) fd.append('container_no', cn);
  toast('正在解析清单…');
  try{
    const r = await api('/api/products/import',{method:'POST',body:fd});
    let msg = '清单导入完成：解析 '+r.parsed+' 条，新增 '+r.added+'，合并 '+r.updated+
              (r.errors.length? '，跳过 '+r.errors.length+' 条（编码不合规）':'');
    // 补关联结果必须说出来 —— 照片先导、清单后导时全靠这一步救回来，
    // 静默成功会让人以为"导了清单就自动关联上了"。
    if(r.relink_error){
      msg += '。补关联未执行：'+r.relink_error;
    }else if(r.relink && r.relink.written > 0){
      msg += '。补关联 +'+r.relink.written+' 条';
    }
    toast(msg, r.relink_error ? 'err' : 'ok');
    if(r.errors.length) console.warn(r.errors);
    loadStats(); loadProducts(true);
  }catch(err){ toast('导入失败：'+err.message,'err'); }
  e.target.value='';
};

// 删除产品
$('#pDelete').onclick = async ()=>{
  const code = $('#pDelete').dataset.code;
  if(!code) return;
  if(!confirm('确定删除产品「'+code+'」？\n\n将同时删除：关联记录、标准图文件、批次关联。\n原照片不会被删除。')) return;
  try{
    await del('/api/products/'+encodeURIComponent(code));
    toast('已删除：'+code, 'ok');
    $('#pDelete').style.display = 'none';
    $('#pTitle').textContent = '点左侧产品 → 这里显示它的所有预检采集图片';
    $('#pShots').innerHTML = '';
    loadStats();
    loadProducts(true);
  }catch(e){ toast('删除失败：'+e.message, 'err'); }
};

onTab('products', loadProducts);
