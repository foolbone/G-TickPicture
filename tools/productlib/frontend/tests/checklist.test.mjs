import { test } from 'node:test'
import assert from 'node:assert/strict'
import { loadChecklistRows, invalidateChecklistRows } from '../src/lib/checklist.js'
const state = () => ({ clBatch: '', clFor: '', clRows: [], clPage: 0 })
const detail = (id, batch) => ({ id, batches: batch ? [{ id: batch, kind: 'checklist', rows: 1 }] : [] })
const response = (batch, value = batch) => ({ ok: true, json: async () => ({items: [{batch_id: batch, value}]}) })
function deferredFetch() {
  const pending = []
  globalThis.fetch = url => new Promise(resolve => pending.push({ url, resolve }))
  return pending
}
test('old cabinet response cannot overwrite new cabinet, including matching row seq', async () => {
  const q = deferredFetch(), st = state()
  const old = loadChecklistRows(detail('A','a'), 'A', st)
  const next = loadChecklistRows(detail('B','b'), 'B', st)
  q[1].resolve(response('b'))
  await next
  q[0].resolve(response('a'))
  await old
  assert.equal(st.clFor, 'B|b')
  assert.equal(st.clRows[0].value, 'b')
  assert.equal(st.clLoading, false)
})
test('obsolete forced request failure cannot wipe refreshed rows', async () => {
  const q = deferredFetch(), st = state()
  const old = loadChecklistRows(detail('A','a'), 'A', st, true)
  const next = loadChecklistRows(detail('A','a'), 'A', st, true)
  q[1].resolve(response('a','new'))
  await next
  q[0].resolve({ok:false,json:async()=>({detail:'old failure'})})
  await old
  assert.equal(st.clRows[0].value,'new')
  assert.equal(st.clError,'')
  assert.equal(st.clFor,'A|a')
})
test('empty cabinet or unmount invalidates in-flight request', async () => {
  const q = deferredFetch(), st = state()
  const old = loadChecklistRows(detail('A','a'),'A',st)
  await loadChecklistRows(detail('B',null),'B',st)
  q[0].resolve(response('a'))
  await old
  assert.deepEqual(st.clRows,[])
  assert.equal(st.clBatch,'')
  const later = loadChecklistRows(detail('B','b'),'B',st)
  invalidateChecklistRows(st)
  q[1].resolve(response('b'))
  await later
  assert.deepEqual(st.clRows,[])
})
test('mismatched server rows fail closed and mismatched detail makes no request', async () => {
  const q=deferredFetch(), st=state()
  await loadChecklistRows(detail('A','a'),'B',st)
  assert.equal(q.length,0)
  const req=loadChecklistRows(detail('B','b'),'B',st)
  q[0].resolve(response('a'))
  await req
  assert.equal(st.clFor,'')
  assert.match(st.clError,/批次不匹配/)
  assert.deepEqual(st.clRows,[])
})
test('force refresh retains page; actual failure disables editing', async () => {
  const q=deferredFetch(), st=state()
  const first=loadChecklistRows(detail('A','a'),'A',st)
  q[0].resolve(response('a'))
  await first
  st.clPage=2
  const refresh=loadChecklistRows(detail('A','a'),'A',st,true)
  q[1].resolve(response('a'))
  await refresh
  assert.equal(st.clPage,2)
  const fail=loadChecklistRows(detail('A','a'),'A',st,true)
  q[2].resolve({ok:false,json:async()=>({detail:'failed'})})
  await assert.rejects(fail,/failed/)
  assert.equal(st.clFor,'')
  assert.equal(st.clLoading,false)
})

test('edit Loading only does not clear name/spec or existing check result', async () => {
  const {buildChecklistEdits} = await import('../src/lib/checklist.js')
  const row={batch_id:'b',seq:1,code_norm:'CODE',name:'Name',spec:'Spec',loading_qty:0,check_result:'PASS'}
  const result=buildChecklistEdits([row],{'1':{loading_qty:'3'}},'b')
  assert.deepEqual({...result.prods},{})
  assert.deepEqual(result.rows,[{batch_id:'b',seq:1,loading_qty:'3',check_result:'PASS'}])
  const names=buildChecklistEdits([row],{'1':{name:'New Name'}},'b')
  assert.deepEqual({...names.prods},{CODE:{name:'New Name'}})
  assert.deepEqual(names.rows,[])
  assert.throws(()=>buildChecklistEdits([row],{'1':{name:'Wrong'}},'other'),/批次不匹配/)
})

test('late cabinet progress or detail cannot overwrite current cabinet', async () => {
  const {anchor} = await import('../src/lib/photosStore.js')
  const {wiz,loadProgress,resetForContainer} = await import('../src/lib/wizardStore.js')
  const q=deferredFetch()
  const ok = value => ({ok:true,json:async()=>value})
  const tick = () => new Promise(resolve=>setImmediate(resolve))
  anchor.setCid('A')
  resetForContainer()
  const a=loadProgress(false)
  q[0].resolve(ok({steps:{container:{done:false}},ready_pct:10}))
  await tick()
  assert.equal(q[1].url,'/api/containers/A')
  anchor.setCid('B')
  resetForContainer()
  const b=loadProgress(false)
  q[2].resolve(ok({steps:{container:{done:true}},ready_pct:80}))
  await tick()
  q[3].resolve(ok({id:'B',batches:[]}))
  await b
  q[1].resolve(ok({id:'A',batches:[]}))
  await a
  assert.equal(wiz.detail.id,'B')
  assert.equal(wiz.prog.ready_pct,80)
})
