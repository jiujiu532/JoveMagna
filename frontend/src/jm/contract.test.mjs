import assert from 'node:assert/strict'
import test from 'node:test'
import {
  albumId, browseHint, canAct, canBrowse, identityLabel, listingState, parseAlbum, parseCards, parseFavorites, parseIdentity,
  parseImport, submitOnce, validNumber,
} from './contract.ts'

const identity = {
  enabled: true, state: 'linked', account: '模拟账号', epoch: 'example-1', checked_in: false,
  capabilities: ['link', 'unlink', 'checkin', 'comment', 'reply', 'favorites', 'favorite', 'unfavorite'],
}
const card = { title: '示例', url: 'https://jmcomic.invalid/album/42', cover: '', genres: '', source: 'JMComic' }
const preview = { preview_id: 'example', added: 1, duplicate: 2, review: 1, unavailable: 0, items: [card] }
const signal = new AbortController().signal

test('JM 编号只取自对应来源的规范地址，且与详情编号一致', () => {
  assert.equal(albumId(card), '42')
  assert.equal(albumId({ ...card, manga_id: '99' }), null)
  assert.equal(albumId({ ...card, source: '其他' }), null)
  for (const tail of ['/chapter/1', '?id=99', '#42']) assert.equal(albumId({ ...card, url: card.url + tail }), null)
  assert.ok(validNumber('00042'))
  for (const id of ['0', '', '42x', '1'.repeat(33)]) assert.ok(!validNumber(id))
  assert.throws(() => parseFavorites({ folders: [], items: [{ ...card, url: 'bad' }] }))
})

test('公开栏目无需关联 JM，候选账号、已关联与授权过期各有提示', () => {
  const guest = parseIdentity({ ...identity, state: 'unlinked', account: '', checked_in: null, capabilities: ['ranking', 'favorites'] })
  assert.ok(canBrowse(guest, 'ranking'))
  assert.ok(!canBrowse(guest, 'weekly'))
  assert.ok(!canBrowse(guest, 'favorites'))
  assert.ok(canBrowse(identity, 'favorites'))
  assert.equal(identityLabel(guest), 'JM 游客')
  assert.match(browseHint(guest), /无需关联 JM 账号/)
  assert.doesNotMatch(browseHint(guest), /已启用|可阅读|可下载|登录/)
  const candidate = { ...guest, account: '示例', capabilities: ['ranking', 'link', 'images'] }
  assert.match(identityLabel(candidate), /可.*关联.*示例/)
  assert.match(browseHint(candidate), /无需关联 JM 账号.*已启用章节图片/)
  assert.match(identityLabel(identity), /已关联 JM.*模拟账号/)
  assert.doesNotMatch(browseHint(identity), /无需关联|已启用/)
  const expired = { ...candidate, state: 'expired', capabilities: ['ranking', 'unlink'] }
  assert.match(identityLabel(expired), /JM .*已过期.*不影响本站登录/)
  assert.ok(canBrowse(expired, 'ranking'))
  assert.match(browseHint(expired), /无需关联/)
  const unavailable = { ...candidate, state: 'unavailable' }
  assert.ok(!canBrowse(unavailable, 'ranking'))
  assert.equal(browseHint(unavailable), '')
})

test('每周推荐和编号查询不翻页，其他栏目保留翻页和失败回退', () => {
  const data = parseCards({ items: [card] })
  for (const kind of ['weekly', 'id']) {
    assert.equal(listingState(kind, 1, { data }).showPages, false)
    assert.equal(listingState(kind, 1, { failed: true }).showBack, false)
  }
  const archive = parseCards({ items: [card], weekly_archive: true })
  assert.ok(listingState('weekly', 1, { data: archive }).showPages)
  assert.ok(listingState('weekly', 2, { failed: true }).showBack)
  assert.throws(() => parseCards({ items: [card], weekly_archive: 'true' }))
  for (const kind of ['ranking', 'category', 'tag', 'favorites']) {
    assert.ok(listingState(kind, 1, { data }).showPages)
    assert.ok(listingState(kind, 2, { data: { items: [] } }).showPages)
    const failure = listingState(kind, 2, { failed: true })
    assert.ok(failure.showBack)
    assert.ok(!failure.showPages)
    assert.match(failure.message, /第 2 页/)
  }
})

test('空结果、部分结果、公开栏目失败和本人收藏失败不会混淆', () => {
  const empty = { data: parseCards({ items: [] }) }
  assert.match(listingState('id', 1, empty).message, /核对编号/)
  assert.match(listingState('weekly', 1, empty).message, /暂无推荐/)
  assert.match(listingState('favorites', 1, empty).message, /没有可显示的 JM 收藏/)
  assert.match(listingState('favorites', 1, { failed: true }).message, /JM 收藏.*无法读取/)
  for (const kind of ['ranking', 'category', 'tag', 'weekly', 'id']) {
    const { message } = listingState(kind, 1, { failed: true })
    assert.match(message, /无法/)
    assert.doesNotMatch(message, /连接|登录|账号|收藏|核实/)
  }
  const partial = parseCards({ items: [card], partial: true })
  assert.match(listingState('ranking', 1, { data: partial }).message, /不完整/)
  assert.match(listingState('ranking', 1, { data: partial, failed: true }).message, /已保留/)
  assert.deepEqual(partial.items, [card])
  assert.throws(() => parseCards({ items: [], partial: 'true' }))
})

test('过期与尚未关联的账号只能申请许可的身份操作，未知非未签或未收藏', () => {
  for (const state of ['expired', 'unlinked', 'unavailable', 'disabled']) {
    const user = parseIdentity({ ...identity, state, enabled: state !== 'disabled' })
    for (const verb of ['checkin', 'comment', 'reply', 'favorite', 'confirm']) assert.ok(!canAct(user, verb))
    assert.equal(canAct(user, 'link'), state === 'expired' || state === 'unlinked')
    assert.equal(canAct(user, 'unlink'), state === 'expired')
  }
  assert.ok(canAct(identity, 'checkin'))
  for (const checked_in of [true, null]) assert.ok(!canAct({ ...identity, checked_in }, 'checkin'))
  assert.throws(() => parseIdentity({ ...identity, account: '' }))
  assert.throws(() => parseIdentity({ ...identity, epoch: '' }))
  const album = { authors: [], characters: [], originals: [], tags: [], categories: [], favorited: null, comments: [] }
  assert.equal(parseAlbum(album).favorited, null)
  assert.equal(parseAlbum({ ...album, comments_unavailable: true }).comments_unavailable, true)
  const offline = { ...identity, state: 'unavailable', capabilities: ['unlink'] }
  assert.ok(canAct(offline, 'unlink'))
  assert.ok(!canAct({ ...offline, epoch: '' }, 'unlink'))
  assert.ok(!canAct(offline, 'comment'))
  assert.throws(() => parseAlbum({ ...album, comments: [{ id: '1', author: 'a', text: 'b', reply_disabled: 'false' }] }))
  assert.throws(() => parseAlbum({ ...album, comments_unavailable: 'false' }))
  assert.throws(() => parseAlbum({ ...album, favorited: 'false' }))
})

test('回复带代次、作品、回复对象和独立操作号；动作拒绝、回执缺失或中断均不重发', async () => {
  const fields = { action: 'reply', id: '42', text: '示例内容', reply_to: 'c1' }
  const calls = []
  const request = async (url, init) => {
    calls.push({ url, method: init.method, body: JSON.parse(init.body) })
    if (calls.length === 1) return { ok: true }
    if (calls.length === 2) return { ok: false }
    if (calls.length === 3) return {}
    throw new Error('模拟中断')
  }
  await submitOnce(request, identity, fields, signal)
  for (let n = 2; n <= 4; n++) {
    await assert.rejects(submitOnce(request, identity, fields, signal))
    assert.equal(calls.length, n)
  }
  assert.equal(new Set(calls.map(c => c.body.operation_id)).size, 4)
  for (const { url, method, body: { operation_id, ...body } } of calls) {
    assert.equal(url, '/api/jm/action')
    assert.equal(method, 'POST')
    assert.match(operation_id, /^[\w-]+$/)
    assert.deepEqual(body, { ...fields, epoch: identity.epoch })
  }
  await assert.rejects(submitOnce(request, { ...identity, capabilities: [] }, fields, signal))
  await assert.rejects(submitOnce(request, identity, fields, AbortSignal.abort()))
  assert.equal(calls.length, 4)
})

test('导入只消费选定页的预览号，确认期间书架变动按回执重新计数', async () => {
  assert.equal(parseImport(preview).added, 1)
  for (const invalid of [{ preview_id: '' }, { added: 0 }, { duplicate: -1 }, { review: null }, { unavailable: 1.5 }]) {
    assert.throws(() => parseImport({ ...preview, ...invalid }))
  }
  const fields = { action: 'confirm', folder: 'f1', group: '待看', page: 2, preview_id: preview.preview_id }
  const summary = await submitOnce(async (url, init) => {
    assert.equal(url, '/api/jm/import')
    assert.deepEqual(JSON.parse(init.body), { ...fields, epoch: identity.epoch })
    return { ...preview, added: 0, duplicate: 3 }
  }, identity, fields, signal)
  assert.equal(summary, '新增 0 · 重复 3 · 待核对 1 · 不可用 0')
  await assert.rejects(submitOnce(async () => ({ ...preview, preview_id: 'other' }), identity, fields, signal))
  await assert.rejects(submitOnce(async () => ({ ok: true }), identity, fields, signal))
})
