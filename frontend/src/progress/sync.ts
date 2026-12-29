import type { ChapterVersion } from '@/lib/chapterVersion'
import type { ReadingLogEntry } from '@/types'

export type Book = { source: string; manga_url: string; version: ChapterVersion }
export type Place = Omit<ReadingLogEntry, 'time' | 'version'> & Book & { manifest: string }
export type Position = Place & { revision: number; time: string }
export type Entry = 'open' | 'resume' | 'manual' | 'discard' | Place

// 选择可能发生在清单返回前，必须同时更新下一次挂载意图和已挂载的控制器。
export function applyChoice(entry: { current: Entry }, place: Place | null | undefined, restore?: (p: Place | null) => void) {
  entry.current = place ?? 'discard'
  restore?.(place ?? null)
}
export type Operation = { operation_id: string; base_revision: number; position: Place }
export type Reply = { current: Position; conflict: boolean }
export type Snapshot = {
  phase: 'checking' | 'ready' | 'error' | 'conflict'
  current?: Position | null
  local?: Place
}

type Transport = {
  read: (signal: AbortSignal) => Promise<Position | null>
  write: (op: Operation) => Promise<Reply>
  remember: (op: Operation | undefined, previous?: string) => void
}

export const isManifest = (value?: string): value is string => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value)

export function sameBook(a: Book, b: Book) {
  return a.source === b.source && a.manga_url === b.manga_url && a.version === b.version
}

export function restorePage(saved: Place, chapter: Book & Pick<Place, 'chapter_url' | 'manifest' | 'total_pages'>) {
  if (!sameBook(saved, chapter) || saved.chapter_url !== chapter.chapter_url ||
      !isManifest(chapter.manifest) || saved.manifest !== chapter.manifest || saved.total_pages !== chapter.total_pages ||
      !Number.isInteger(saved.page) || saved.page < 1 || saved.page > chapter.total_pages) return null
  return saved.page
}

function samePlace(a: Place | null | undefined, b: Place) {
  return !!a && restorePage(a, b) === b.page
}

// 每次打开一本书只取一次基础修订。切章共用串行写队列，不能为每一页重新取最新修订绕过冲突。
export class ProgressSync {
  state: Snapshot = { phase: 'checking' }
  private transport: Transport
  private notify: (state: Snapshot) => void
  private pending?: Operation
  private recovered: boolean
  private sending = false
  private flushSoon = false
  private timer?: ReturnType<typeof setTimeout>
  private readController?: AbortController

  constructor(transport: Transport, notify: (state: Snapshot) => void, recovered?: Operation) {
    this.transport = transport
    this.notify = notify
    this.pending = recovered
    this.recovered = !!recovered
  }

  private update(phase: Snapshot['phase'], current = this.state.current) {
    this.state = { phase, current, local: this.pending?.position }
    this.notify(this.state)
  }

  private replace(op?: Operation) {
    this.transport.remember(op, this.pending?.operation_id)
    this.pending = op
  }

  async check() {
    this.readController?.abort()
    const controller = new AbortController()
    this.readController = controller
    this.update('checking')
    try {
      const current = await this.transport.read(controller.signal)
      if (controller.signal.aborted) return
      if (this.pending && samePlace(current, this.pending.position)) this.replace()
      const recovered = this.recovered
      this.recovered = false
      if (this.pending && (recovered || this.pending.base_revision !== (current?.revision ?? 0))) {
        // 重新打开时，即使之前断线，也不凭一次读取自动覆盖任何一端。
        this.update('conflict', current)
        return
      }
      this.update('ready', current)
      if (this.pending) void this.flush()
    } catch {
      if (!controller.signal.aborted) this.update('error')
    }
  }

  // 位置来自实际已显示的页。初次展示只能创建空记录，不能覆盖已同步或待确认的位置。
  visit(place: Place, intentional: boolean) {
    const { current, phase } = this.state
    if (this.recovered || phase === 'conflict' || (!intentional && (current !== null || this.pending))) return
    if (samePlace(this.pending?.position ?? current, place)) return
    if (!this.sending && samePlace(current, place) && phase === 'ready') {
      this.replace()
      return
    }
    this.replace({ operation_id: crypto.randomUUID(), base_revision: current?.revision ?? 0, position: place })
    if (phase === 'ready' && !this.timer) this.timer = setTimeout(() => void this.flush(), 1500)
  }

  async flush() {
    clearTimeout(this.timer)
    this.timer = undefined
    if (!this.pending || this.state.phase !== 'ready') return
    if (this.sending) {
      this.flushSoon = true
      return
    }
    const op = this.pending
    this.sending = true
    try {
      const { current, conflict } = await this.transport.write(op)
      if (samePlace(current, this.pending.position)) {
        this.replace()
      } else if (conflict || current.revision !== op.base_revision + 1 || !samePlace(current, op.position)) {
        // 包括旧操作重传得到了后来设备写入的新修订，不能用它给本机队列悄悄换基线。
        this.update('conflict', current)
        return
      } else {
        this.replace({ ...this.pending, base_revision: current.revision })
      }
      this.update('ready', current)
    } catch {
      this.update('error')
    } finally {
      this.sending = false
      if (this.flushSoon && this.state.phase === 'ready') void this.flush()
      this.flushSoon = false
    }
  }

  choose(local: boolean) {
    const { current, phase } = this.state
    if (phase !== 'conflict' || !this.pending) return
    const chosen = local ? this.pending.position : current
    this.replace(local ? {
      operation_id: crypto.randomUUID(), base_revision: current?.revision ?? 0, position: this.pending.position,
    } : undefined)
    this.update('ready')
    if (local) void this.flush()
    return chosen
  }

  close() {
    this.readController?.abort()
    void this.flush()
  }
}
