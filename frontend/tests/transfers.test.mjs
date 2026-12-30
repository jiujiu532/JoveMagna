import test from 'node:test'
import assert from 'node:assert/strict'
import { readBrowse } from '../src/api/browse.ts'
import { receiveZip } from '../src/api/zip.ts'
import { downloadRange, resumeChapter } from '../src/lib/chapterVersion.ts'

test('下载历史不重复单篇作品名，数字与命名章节分别呈现', () => {
  const label = (from, to, count = 1) => downloadRange({ manga_title: '日光列车', from_chapter: from, to_chapter: to, count })
  assert.equal(label('日光列车', '日光列车'), '共 1 章')
  assert.equal(label('序章', '序章'), '序章（共 1 章）')
  assert.equal(label('12.5', '12.5'), '第 12.5 话（共 1 章）')
  assert.equal(label('1', '3', 3), '第 1 至 3 话（共 3 章）')
  assert.equal(label('序章', '尾声', 3), '序章 至 尾声（共 3 章）')
})

test('旧历史只认唯一标题，章节被更换、删除或有重名时不按下标跳转', () => {
  const chapters = [{ title: '序', url: 'a' }, { title: '新章节', url: 'b' }]
  const old = { version: 'all', chapter_title: '序', chapter_index: 1, chapter_url: '' }
  assert.equal(resumeChapter(chapters, old).index, 0)
  assert.equal(resumeChapter(chapters, { ...old, chapter_url: 'old' }).index, -1)
  assert.equal(resumeChapter(chapters, { ...old, chapter_title: '失效' }).index, -1)
  assert.equal(resumeChapter([...chapters, { title: '序', url: 'c' }], old).index, -1)
})

test('历史续读保留原记录的版本与章节顺序', () => {
  const all = ['1', '1 Raw', '2', '2 Raw'].map((title, i) => ({ title, url: `page-${i}` }))
  const entry = { chapter_title: '1 Raw', chapter_url: 'page-1', chapter_index: 0, version: 'raw' }
  const { chapters, index } = resumeChapter(all, entry)
  assert.equal(chapters[index + 1].title, '2 Raw')
  assert.equal(resumeChapter(all, { ...entry, chapter_url: '', chapter_title: '' }).chapters[0].title, '1 Raw')
  assert.deepEqual(resumeChapter(all, { ...entry, version: undefined }).chapters, all)
})

const line = (completed, done) => JSON.stringify({
  items: Array.from({ length: completed }, (_, i) => ({ title: `漫画${i}` })),
  completed, total: 2, failed: 0, done,
})

test('分批消费：首批不等末批，中文可跨字节，末行无换行', async () => {
  let stream
  const res = new Response(new ReadableStream({ start(controller) { stream = controller } }))
  const batches = []
  const first = Promise.withResolvers()
  const task = readBrowse(res, new AbortController().signal, (batch) => {
    batches.push(batch)
    first.resolve()
  })
  for (const byte of Buffer.from(line(1, false) + '\n')) stream.enqueue(Uint8Array.of(byte))
  await first.promise
  assert.equal(batches[0].items[0].title, '漫画0')
  assert.equal(batches[0].done, false)
  stream.enqueue(Buffer.from(line(2, true)))
  stream.close()
  await task
  assert.deepEqual(batches.map((batch) => batch.items.length), [1, 2])
})

test('截断和切换查询不能伪造终帧或覆盖新结果', async () => {
  const partial = line(1, false) + '\n'
  await assert.rejects(readBrowse(new Response(partial), new AbortController().signal, () => {}), /中断/)
  const stop = new AbortController()
  let count = 0
  await assert.rejects(readBrowse(new Response(partial + line(2, true)), stop.signal, () => {
    count++
    stop.abort()
  }), { name: 'AbortError' })
  assert.equal(count, 1)
})

// 单条目、无注释的固定 ZIP；故意拆开结束记录。
const zip = Buffer.from('UEsDBBQAAAAAAAAAIQAy5h3YBwAAAAcAAAAHAAAAMDAxLnBuZ29mZmxpbmVQSwECFAAUAAAAAAAAACEAMuYd2AcAAAAHAAAABwAAAAAAAAAAAAAAgAEAAAAAMDAxLnBuZ1BLBQYAAAAAAQABADUAAAAsAAAAAAA=', 'base64')
function response(data, length = zip.length) {
  return new Response(new ReadableStream({
    start(controller) {
      for (let i = 0; i < data.length; i += 7) controller.enqueue(data.subarray(i, i + 7))
      controller.close()
    },
  }), { headers: { 'Content-Type': 'application/zip', 'Content-Length': String(length), 'X-Archive-CRC32': '24d168d9' } })
}

function fileMock() {
  const events = []
  const file = { createWritable: async () => new WritableStream({
    write: async (chunk) => events.push(chunk),
    abort: async () => events.push('aborted'),
    close: async () => events.push('committed'),
  }) }
  return { events, file }
}

test('完整 ZIP 才关闭提交，错误 JSON、残缺传输和失效归档不能保存', async () => {
  const signal = new AbortController().signal
  const { events, file } = fileMock()
  const run = (res) => receiveZip(res, file, 'sample.zip', signal, () => {})
  await assert.rejects(run(Response.json({ error: '缺页' }, { status: 502 })), /缺页/)
  await assert.rejects(run(new Response('proxy error')), /有效/)
  assert.deepEqual(events, [])
  assert.equal(await run(response(zip)), 'written')
  assert.equal(events.pop(), 'committed')
  assert.deepEqual(Buffer.concat(events), zip)
  const corrupt = (offset) => {
    const data = Buffer.from(zip)
    data[offset] ^= 1
    return response(data)
  }
  for (const bad of [response(zip.subarray(0, -1)), response(zip, zip.length - 1), response(Buffer.alloc(zip.length)), corrupt(37), corrupt(44)]) {
    events.length = 0
    await assert.rejects(run(bad))
    assert.equal(events.at(-1), 'aborted')
    assert.equal(events.includes('committed'), false)
  }
})

test('中途取消不提交所选文件；回退模式不向浏览器交付坏包', async () => {
  const stop = new AbortController()
  const { events, file } = fileMock()
  await assert.rejects(receiveZip(response(zip), file, 'sample.zip', stop.signal, () => stop.abort()))
  assert.equal(events.includes('committed'), false)
  await assert.rejects(receiveZip(response(zip.subarray(0, -3)), undefined, 'sample.zip', new AbortController().signal, () => {}), /不完整/)
})
