import type { MangaCard } from '../types'

export interface BrowseSnapshot {
  items: MangaCard[]
  completed: number
  total: number
  failed: number
  local_count?: number
  done: boolean
}

// 每行是替换整个列表的快照，不能追加，否则排序和跨源去重会失效。
export async function readBrowse(
  res: Response,
  signal: AbortSignal,
  onSnapshot: (value: BrowseSnapshot) => void,
) {
  if (!res.ok || !res.body) throw new Error('无法获取漫画列表，请重试')
  const reader = res.body.getReader()
  const decoder = new TextDecoder('utf-8', { fatal: true })
  let pending = ''
  const accept = (line: string) => {
    signal.throwIfAborted()
    const value: BrowseSnapshot = JSON.parse(line)
    if (!Array.isArray(value?.items) || ![value.completed, value.total, value.failed].every(Number.isInteger) ||
        value.failed < 0 || value.completed < value.failed || value.completed > value.total ||
        value.done !== (value.completed === value.total)) {
      throw new Error('来源响应格式不正确')
    }
    onSnapshot(value)
    return value.done
  }
  try {
    while (true) {
      const { value, done } = await reader.read()
      pending += decoder.decode(value, { stream: !done })
      const lines = pending.split('\n')
      pending = done ? '' : lines.pop()!
      for (const line of lines) {
        if (line.trim() && accept(line)) return
      }
      if (done) throw new Error('来源响应中断，请重试')
    }
  } finally {
    await reader.cancel().catch(() => {})
    reader.releaseLock()
  }
}
