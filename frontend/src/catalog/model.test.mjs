import assert from 'node:assert/strict'
import test from 'node:test'
import { accepted, catalogQuery, checkedCatalog, checkedPanel, defaultFilters, serverMessage, updatedAt } from './model.ts'

test('组合检索保留中文和特殊字符，由服务端先筛书架再分页', () => {
  const query = catalogQuery({ q: '  回声 & Echo  ', source: 'A+B', tag: '恋爱', shelf: true, offset: 100 })
  assert.deepEqual(Object.fromEntries(new URLSearchParams(query)), {
    q: '回声 & Echo', source: 'A+B', tag: '恋爱', favorited: '1', offset: '100', limit: '100',
  })
  assert.doesNotMatch(catalogQuery(defaultFilters), /favorited|offset/)
})

test('同名作品保留各自身份；空目录、未启用、残缺响应不混淆', () => {
  const base = { enabled: true, items: null, tags: null, total: 0, cache_bytes: 17, download_bytes: 1000 }
  const entry = { title: 'Echo', work_id: '1', source: 'A', url: 'u', tags: ['恋爱'], favorited: true }
  const items = [entry, { ...entry, work_id: '2', source: 'B', favorited: false }]
  assert.deepEqual(checkedCatalog({ ...base, items, total: 2 }).items, items)
  assert.deepEqual(checkedCatalog(base).items, [])
  assert.equal(checkedCatalog({ enabled: false }).enabled, false)
  assert.throws(() => checkedCatalog({ ...base, total: 2 }))
  assert.throws(() => checkedCatalog({ ...base, items: [{ ...entry, work_id: '' }], total: 1 }))
})

const page = {
  work_id: '1', status: 'preview', official_url: 'https://www.webtoons.com/en/romance/echo/list?title_no=1',
  official_title: 'Echo', labels: [], evidence: [],
}
const confirmed = { ...page, status: 'confirmed' }

test('预览不等于确认，切换作品或候选后旧回执不能生效', () => {
  const confirm = { action: 'confirm', official_url: page.official_url }
  assert.equal(accepted(page, { ...confirm, action: 'preview' }), true)
  assert.equal(accepted(page, confirm), false)
  assert.equal(accepted(confirmed, confirm), true)
  assert.equal(accepted(confirmed, { ...confirm, official_url: `${page.official_url}2` }), false)
  assert.throws(() => checkedPanel(page, '2'))
  assert.throws(() => checkedPanel({ ...page, official_url: '' }))
  assert.throws(() => checkedPanel({ ...page, evidence: [{}] }))
})

test('放弃替换候选可回到原关联，解除正式关联不能把原状态当作成功', () => {
  const unlink = { action: 'unlink', official_url: page.official_url }
  assert.equal(accepted(confirmed, unlink, page), true)
  assert.equal(accepted(confirmed, unlink, confirmed), false)
  assert.equal(accepted({ ...page, status: 'unmatched' }, unlink, confirmed), true)
})

test('纠正和恢复按人工证据的原词确认，不凭来源或标准词猜测', () => {
  const correct = { action: 'correct', raw: 'Romance', label: '恋爱' }
  const reset = { action: 'reset', raw: 'Romance' }
  const source = { raw: 'Romance', label: '恋爱', kind: 'source', origin: 'A', active: false }
  const manual = { ...source, kind: 'manual', origin: '本人', active: true }
  const next = checkedPanel({ ...confirmed, evidence: [source, manual], labels: ['恋爱'] })
  assert.equal(accepted(next, correct), true)
  assert.equal(accepted(next, reset), false)
  assert.equal(accepted({ ...next, evidence: [source] }, correct), false)
  assert.equal(accepted({ ...next, evidence: [source] }, reset), true)
})

test('仅显示业务错误，异常时间不冒充刚刚更新', () => {
  assert.equal(serverMessage(new Error('{"error":"官网预览已停用"}')), '官网预览已停用')
  assert.equal(serverMessage(new Error('<html>代理错误</html>')), undefined)
  assert.equal(updatedAt('0001-01-01T00:00:00Z'), '时间未知')
  assert.equal(updatedAt(''), '时间未知')
  assert.match(updatedAt('2026-12-15T09:00:00Z'), /2026/)
})
