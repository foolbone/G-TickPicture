import { $ } from './core.js';
$('#mask .close').onclick = ()=>{ $('#mask').classList.remove('on'); resetViewer(); };
$('#mask').onclick = e=>{ if(e.target.id==='mask'){ $('#mask').classList.remove('on'); resetViewer(); } };

/* ── 照片查看器：旋转 / 缩放 / 平移 ──
   平移（2026-10-15 老板需求）：放大后要能拖着看各个位置的细节 ——
   只看缩放不给平移，等于放大只能看见中间一块。
   🔴 transform 顺序必须是 translate → rotate → scale：translate 写在最前面
   位移量才是**屏幕像素**（拖拽几像素就走几像素）；写在 scale 之后会被
   缩放倍数放大，拖一下就飞出屏幕。 */
let _vAngle = 0, _vScale = 1, _vTx = 0, _vTy = 0;
const _V_SCALES = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4];
function _applyViewer(){
  const img = $('#maskImg');
  if(img) img.style.transform =
    'translate('+_vTx+'px,'+_vTy+'px) rotate('+_vAngle+'deg) scale('+_vScale+')';
  const info = $('#maskInfo');
  if(info) info.textContent = _vAngle+'° · '+Math.round(_vScale*100)+'%'
    + (_vScale>1 ? ' · 拖动查看细节' : '');
}
export function resetViewer(){ _vAngle=0; _vScale=1; _vTx=0; _vTy=0; _applyViewer(); }
/* 位移钳制：不让图被拖出屏幕（留一点边，免得拖到看不见图）。
   旋转 90/270° 时宽高互换 —— 按角度取有效宽高。 */
function _vClamp(){
  const img = $('#maskImg');
  if(!img) return;
  // ⚠️ offsetWidth 在图片尚未完成布局时会是 0 —— 那时钳制会把两个方向都
  //    钳成 0，表现为「放大了却拖不动」（2026-10-15 CDP 实测抓到）。
  //    回退：用当前渲染矩形反推未缩放尺寸（rect 含 transform，除以 scale）。
  const r = img.getBoundingClientRect();
  const w = img.offsetWidth || (r.width ? r.width / _vScale : 0);
  const h = img.offsetHeight || (r.height ? r.height / _vScale : 0);
  const swap = (_vAngle % 180) !== 0;
  const ew = (swap ? h : w) * _vScale, eh = (swap ? w : h) * _vScale;
  // 兜底：尺寸算不出来时（图还没完成布局）按窗口比例给个宽裕的量 ——
  //    宁可多拖一点（拖偏了点「重置」就行），也不能出现「放大了却拖不动」。
  const mx = Math.max(Math.round(window.innerWidth * 0.4),
                      Math.round((ew - window.innerWidth) / 2 + 60));
  const my = Math.max(Math.round(window.innerHeight * 0.4),
                      Math.round((eh - window.innerHeight) / 2 + 60));
  if(_vTx > mx) _vTx = mx; if(_vTx < -mx) _vTx = -mx;
  if(_vTy > my) _vTy = my; if(_vTy < -my) _vTy = -my;
}
function _vStepScale(dir){
  let i = _V_SCALES.indexOf(_vScale);
  if(i<0) i = _V_SCALES.indexOf(1);
  i = Math.max(0, Math.min(_V_SCALES.length-1, i+dir));
  _vScale = _V_SCALES[i];
  _vClamp(); _applyViewer();
}
$('#maskRotL').onclick  = ()=>{ _vAngle=(_vAngle-90+360)%360; _vClamp(); _applyViewer(); };
$('#maskRotR').onclick  = ()=>{ _vAngle=(_vAngle+90)%360; _vClamp(); _applyViewer(); };
$('#maskZoomIn').onclick= ()=>_vStepScale(1);
$('#maskZoomOut').onclick=()=>_vStepScale(-1);
$('#maskReset').onclick = resetViewer;
$('#maskImg').addEventListener('wheel', e=>{
  if(!$('#mask').classList.contains('on')) return;
  e.preventDefault();
  _vStepScale(e.deltaY<0 ? 1 : -1);
}, {passive:false});

/* 拖动平移：只处理鼠标左键/触摸单指；松手后光标恢复 grab。
   用 pointer 事件 —— 一套代码覆盖鼠标 + 触屏，且支持指针捕获（拖出图外
   也不断）。touch-action:none 在 CSS 里关掉浏览器的默认手势。 */
(()=>{
  const img = $('#maskImg');
  if(!img) return;
  let dragging = false, sx = 0, sy = 0, ox = 0, oy = 0;
  img.addEventListener('pointerdown', e=>{
    if(!$('#mask').classList.contains('on')) return;
    if(e.pointerType === 'mouse' && e.button !== 0) return;
    dragging = true; sx = e.clientX; sy = e.clientY; ox = _vTx; oy = _vTy;
    img.classList.add('dragging');
    try{ img.setPointerCapture(e.pointerId); }catch(_){}
    e.preventDefault();
  });
  img.addEventListener('pointermove', e=>{
    if(!dragging) return;
    _vTx = ox + (e.clientX - sx);
    _vTy = oy + (e.clientY - sy);
    _vClamp(); _applyViewer();
  });
  const end = e=>{
    if(!dragging) return;
    dragging = false;
    img.classList.remove('dragging');
    try{ img.releasePointerCapture(e.pointerId); }catch(_){}
  };
  img.addEventListener('pointerup', end);
  img.addEventListener('pointercancel', end);
  // 方向键微调（看细节时比拖更稳）
  document.addEventListener('keydown', e=>{
    if(!$('#mask').classList.contains('on')) return;
    const step = e.shiftKey ? 120 : 40;
    if(e.key === 'ArrowLeft'){ _vTx += step; }
    else if(e.key === 'ArrowRight'){ _vTx -= step; }
    else if(e.key === 'ArrowUp'){ _vTy += step; }
    else if(e.key === 'ArrowDown'){ _vTy -= step; }
    else return;
    e.preventDefault(); _vClamp(); _applyViewer();
  });
})();
