/* API 封装：与旧版 core.js 的 api/post/patch/del 同一套约定
 * （错误统一弹 ElMessage；JSON body；POST/GET 全走这里，便于以后加拦截）。 */
import { ElMessage } from 'element-plus'

async function request(method, path, payload) {
  /* 🔴 一律 no-store（2026-10-23）：这是本机服务，少一次缓存没成本；
     而缓存会让**实时计数**滞后到看不出变化 —— 治理改完库、重开面板还是旧数字，
     现场表现成「功能做了但看不见」（stats.failed 就是这么踩的：
     后端接口 1、界面 sustained 0，重跑失败的按钮永远置灰）。 */
  const opt = { method, headers: {}, cache: 'no-store' }
  if (payload !== undefined) {
    /* 🔴 FormData 必须原样发出去：不能设 Content-Type（boundary 得让浏览器自己
       带），也不能 JSON.stringify。走错这条路的症状是「上传没报错但一张没进来」。 */
    if (typeof FormData !== 'undefined' && payload instanceof FormData) {
      opt.body = payload
    } else {
      opt.headers['Content-Type'] = 'application/json'
      opt.body = JSON.stringify(payload)
    }
  }
  let r
  try {
    r = await fetch(path, opt)
  } catch (e) {
    ElMessage.error('网络错误：' + e.message)
    throw e
  }
  let d = null
  try { d = await r.json() } catch { /* 非 JSON（如 204） */ }
  if (!r.ok) {
    const msg = (d && (d.detail || d.reason || d.message)) || ('HTTP ' + r.status)
    ElMessage.error(String(msg).slice(0, 200))
    const err = new Error(msg)
    err.status = r.status
    err.data = d
    throw err
  }
  return d
}

export const api = (path) => request('GET', path)
export const post = (path, payload) => request('POST', path, payload ?? {})
export const patch = (path, payload) => request('PATCH', path, payload ?? {})
export const put = (path, payload) => request('PUT', path, payload ?? {})
/* 🔴 DELETE **也可以带 body**：解除产品关联 = DELETE /api/links + {code, photo_id}。
   这里若只转发 path，请求就没有 JSON body，后端 FastAPI 直接 422。
   （2026-10-23 修：原来 `del = (path) => request('DELETE', path)`，
     现场症状是「点胶囊上的 × 解除关联，报 Unprocessable Entity」。）
   不传 payload 就**不设 body**（request 里 undefined 即跳过）——
   别改成 `payload ?? {}`：DELETE 无体语义不该被塞一个空对象。 */
export const del = (path, payload) => request('DELETE', path, payload)
/** 文件上传：body 必须是 FormData（字段名/多文件见各调用处）。 */
export const upload = (path, fd) => request('POST', path, fd)
