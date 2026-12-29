import assert from 'node:assert/strict'
import { test } from 'node:test'
import { applyChoice, ProgressSync, restorePage } from './sync.ts'
import { visiblePage } from './viewport.ts'

const place = (page, chapter = 'one') => ({
  source: 'test', manga_url: 'book', version: 'all', chapter_url: chapter,
  manga_title: '合成作品', chapter_title: chapter, chapter_index: 0, cover: '',
  total_pages: 20, page, manifest: 'a'.repeat(64),
})
const saved = (page, revision = 1, chapter) => ({ ...place(page, chapter), revision, time: '2026-01-01T00:00:00Z' })
const tick = () => new Promise((resolve) => setImmediate(resolve))

function fixture(initial, recovered) {
  const f = { current: initial, writes: [], pending: recovered }
  f.sync = new ProgressSync({
    read: () => Promise.resolve(f.current),
    async write(op) {
      f.writes.push(op)
      if (f.delay) await f.delay
      if (f.fail) throw Error('offline')
      const base = f.current?.revision ?? 0
      if (op.base_revision !== base) return { current: f.current, conflict: true }
      f.current = { ...op.position, revision: base + 1 }
      return { current: f.current, conflict: false }
    },
    remember(op) { f.pending = op },
  }, () => {}, recovered)
  return f
}

test('高度不一的条漫按实际交叠面积定位，页缝与章末操作区不计页', () => {
  const pages = [[0, 2000], [2010, 2200], [2200, 3000], [3000, 3200]]
    .map(([top, bottom]) => ({ getBoundingClientRect: () => ({ top, bottom }) }))
  assert.equal(visiblePage({ top: 1350, bottom: 2000 }, pages), 1)
  assert.equal(visiblePage({ top: 1950, bottom: 2210 }, pages), 2)
  assert.equal(visiblePage({ top: 2050, bottom: 2600 }, pages), 3)
  assert.equal(visiblePage({ top: 2000, bottom: 2010 }, pages), 0)
  assert.equal(visiblePage({ top: 3200, bottom: 3500 }, pages), 0)
})

test('恢复页码必须精确匹配来源、作品、版本、章节、清单与页数', () => {
  const here = place(1)
  assert.equal(restorePage(saved(8), here), 8)
  for (const change of [
    { source: 'other' }, { manga_url: 'other' }, { chapter_url: 'other' }, { version: 'raw' },
    { manifest: '' }, { manifest: 'b'.repeat(64) }, { total_pages: 21 }, { page: 0 }, { page: 21 }, { page: 1.5 },
  ]) assert.equal(restorePage({ ...saved(8), ...change }, here), null)
})

test('首次展示、自动定位及退出不覆盖其他设备的进度', async () => {
  const f = fixture(saved(12, 2, 'two'))
  f.sync.visit(place(1), false)
  await f.sync.check()
  f.sync.visit(place(1), false)
  f.sync.visit(place(12, 'two'), false)
  f.sync.close()
  assert.equal(f.writes.length, 0)
  f.sync.visit(place(1), true)
  await f.sync.flush()
  assert.equal(f.writes[0].base_revision, 2)
  assert.equal(f.current.page, 1)
})

test('首读按页节流，同页不重复提交，退出立即冲刷最后位置', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const f = fixture(null)
  await f.sync.check()
  f.sync.visit(place(1), false)
  f.sync.visit(place(6), true)
  t.mock.timers.tick(1499)
  assert.equal(f.writes.length, 0)
  t.mock.timers.tick(1)
  await tick()
  assert.deepEqual(f.writes.map((w) => w.position.page), [6])
  f.sync.visit(place(6), true)
  f.sync.visit(place(9), true)
  f.sync.close()
  await tick()
  assert.deepEqual(f.writes.map((w) => w.position.page), [6, 9])
  assert.equal(f.pending, undefined)
})

test('位置读取晚于滚动时保留实际阅读页，有其他端记录就先选择', async () => {
  for (const remote of [null, saved(9)]) {
    const f = fixture(remote)
    const check = f.sync.check()
    f.sync.visit(place(4), true)
    await check
    await tick()
    assert.equal(f.sync.state.phase, remote ? 'conflict' : 'ready')
    assert.equal(f.writes.length, remote ? 0 : 1)
    assert.equal(remote ? f.sync.state.local.page : f.current.page, 4)
    assert.equal(f.current.page, remote ? 9 : 4)
  }
})

test('旧操作重传已被其他端更新，不能悄悄修改本机后续操作的基础修订', async () => {
  const sync = new ProgressSync({
    read: async () => saved(2),
    write: async () => ({ current: saved(15, 3), conflict: false }),
    remember() {},
  }, () => {})
  await sync.check()
  sync.visit(place(4), true)
  const receipt = sync.flush()
  sync.visit(place(5), true)
  await receipt
  sync.close()
  assert.equal(sync.state.phase, 'conflict')
  assert.equal(sync.state.local.page, 5)
  assert.equal(sync.state.current.page, 15)
})

test('快速切章时串行提交，旧应答不覆盖新章，退出仍提交最新页', async () => {
  const f = fixture(null)
  await f.sync.check()
  const gate = Promise.withResolvers()
  f.delay = gate.promise
  f.sync.visit(place(11), true)
  const first = f.sync.flush()
  f.sync.visit(place(1, 'two'), true)
  f.sync.visit(place(3, 'three'), true)
  f.sync.close()
  assert.equal(f.writes.length, 1)
  gate.resolve()
  await first
  await tick()
  assert.deepEqual(f.writes.map((w) => [w.base_revision, w.position.chapter_url, w.position.page]), [
    [0, 'one', 11], [1, 'three', 3],
  ])
  assert.equal(f.pending, undefined)
})

test('手动切章加载期间接受站内第八页，控制器就绪时不得按首读回写第一页', async () => {
  const f = fixture(saved(2))
  await f.sync.check()
  f.sync.visit(place(4), true)
  f.current = saved(8, 2, 'second')
  await f.sync.flush()
  const entry = { current: 'manual' }
  applyChoice(entry, f.sync.choose(false), undefined)
  assert.equal(restorePage(entry.current, place(1, 'second')), 8)
  f.sync.visit(place(1, 'second'), entry.current === 'manual')
  await f.sync.flush()
  assert.equal(f.current.page, 8)
  assert.equal(f.writes.length, 1)
  applyChoice(entry, null, undefined)
  assert.equal(entry.current, 'discard')
})

test('冲突冻结两端，保留本机必须使用最新修订和新操作号；保留站内不写', async () => {
  for (const keepLocal of [true, false]) {
    const f = fixture(saved(3))
    await f.sync.check()
    f.sync.visit(place(2), true)
    f.current = saved(18, 2, 'other')
    await f.sync.flush()
    f.sync.visit(place(4), true)
    await f.sync.flush()
    assert.equal(f.sync.state.phase, 'conflict')
    assert.equal(f.sync.state.current.page, 18)
    assert.equal(f.sync.state.local.page, 2)
    assert.equal(f.writes.length, 1)
    const chosen = f.sync.choose(keepLocal)
    await tick()
    assert.equal(chosen.page, keepLocal ? 2 : 18)
    assert.equal(f.current.page, chosen.page)
    assert.equal(f.writes.length, keepLocal ? 2 : 1)
    if (keepLocal) {
      assert.equal(f.writes[1].base_revision, 2)
      assert.notEqual(f.writes[1].operation_id, f.writes[0].operation_id)
    }
    assert.equal(f.pending, undefined)
  }
})

test('超时先回读，未生效才以相同操作号重试；迟到成功不重复写', async () => {
  for (const applied of [true, false]) {
    const f = fixture(saved(3))
    await f.sync.check()
    f.fail = true
    f.sync.visit(place(5), true)
    await f.sync.flush()
    assert.equal(f.sync.state.phase, 'error')
    assert.equal(f.pending.position.page, 5)
    f.fail = false
    if (applied) f.current = saved(5, 2)
    await f.sync.check()
    await tick()
    assert.equal(f.writes.length, applied ? 1 : 2)
    if (!applied) assert.equal(f.writes[0].operation_id, f.writes[1].operation_id)
    assert.equal(f.pending, undefined)
  }
})

test('标签页有上次未确认位置，读取期间与重新打开后均不能自动覆盖', async () => {
  const draft = { position: place(7), operation_id: 'old', base_revision: 1 }
  const f = fixture(saved(3), draft)
  const pending = f.sync.check()
  f.sync.visit(place(1), true)
  await pending
  f.sync.close()
  assert.equal(f.sync.state.phase, 'conflict')
  assert.equal(f.sync.state.local.page, 7)
  assert.equal(f.writes.length, 0)
  const confirmed = fixture(saved(7, 2), draft)
  await confirmed.sync.check()
  assert.equal(confirmed.sync.state.phase, 'ready')
  assert.equal(confirmed.pending, undefined)
})
