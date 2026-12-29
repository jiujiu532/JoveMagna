import { req } from '@/api/client'
import { isManifest, ProgressSync, sameBook, type Book, type Operation, type Position, type Reply, type Snapshot } from './sync'

export function createProgress(book: Book, notify: (state: Snapshot) => void) {
  const url = `/api/progress?${new URLSearchParams(book)}`
  const key = `jove:pending:${url}`
  // 只在当前标签页暂存未确认操作，成功即移除，不把整个书库或身份写入本地存储。
  function recover(): Operation | undefined {
    try {
      const value = JSON.parse(sessionStorage.getItem(key) ?? 'null') as Operation | null
      if (value?.operation_id && value.position && sameBook(book, value.position) &&
          typeof value.position.chapter_title === 'string' && isManifest(value.position.manifest) &&
          Number.isSafeInteger(value.base_revision) && value.base_revision >= 0) return value
    } catch { /* 禁用标签页存储时仍可在阅读器内同步。 */ }
  }

  function validate(position: Position) {
    if (!position || !sameBook(book, position) || !Number.isSafeInteger(position.revision) || position.revision < 1 ||
        !position.chapter_url?.trim() || !isManifest(position.manifest) || !Number.isSafeInteger(position.page) ||
        !Number.isSafeInteger(position.total_pages) || position.page < 1 || position.page > position.total_pages) {
      throw new Error('站内进度无效')
    }
    return position
  }

  return new ProgressSync({
    async read(signal) {
      const { current } = await req<{ current: Position | null }>(url, {
        signal: AbortSignal.any([signal, AbortSignal.timeout(15_000)]),
      })
      return current === null ? null : validate(current)
    },
    async write(op) {
      const reply = await req<Reply>('/api/progress', {
        method: 'POST', keepalive: true, signal: AbortSignal.timeout(15_000),
        body: JSON.stringify({ ...op, position: { ...op.position, revision: op.base_revision } }),
      })
      validate(reply.current)
      if (typeof reply.conflict !== 'boolean') throw new Error('无法确认进度')
      // 关闭阅读器时最后一次写入可能晚于历史页重新挂载。
      if (!reply.conflict) window.dispatchEvent(new Event('jove:history-updated'))
      return reply
    },
    remember(op, previous) {
      try {
        // 已关闭阅读器的迟到应答不能删除新阅读器的待确认位置。
        const existing = recover()
        if (existing && existing.operation_id !== previous) return
        if (op) sessionStorage.setItem(key, JSON.stringify(op))
        else sessionStorage.removeItem(key)
      } catch { /* 保留内存中的待确认位置。 */ }
    },
  }, notify, recover())
}
