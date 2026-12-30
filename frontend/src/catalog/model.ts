import type { MangaCard } from '@/types'

export type Notify = (message: string, type?: 'success' | 'error' | 'info') => void

export interface CatalogCard extends MangaCard {
  work_id: string
  updated_at: string
  tags: string[]
  chapter_count: number
  favorited: boolean
}

export interface CatalogResult {
  enabled: boolean
  write_failed?: boolean
  items: CatalogCard[]
  total: number
  tags: string[]
  cache_bytes: number
  download_bytes: number
}

export interface TagEvidence {
  raw: string
  label: string
  kind: 'official' | 'source' | 'manual'
  origin: string
  updated_at: string
  active: boolean
  reason?: string
}

export interface TagPanel {
  work_id: string
  labels: string[]
  evidence: TagEvidence[]
  official_url: string
  official_title: string
  status: string
  official_tags?: 'missing' | 'empty' | 'available'
  favorited?: boolean
}

export type TagChange =
  | { action: 'preview' | 'confirm' | 'unlink'; official_url: string }
  | { action: 'correct'; raw: string; label: string }
  | { action: 'reset'; raw: string }

export const pageSize = 100
export const defaultFilters = { q: '', source: '', tag: '', shelf: false, offset: 0 }

export function catalogQuery({ q, source, tag, shelf, offset }: typeof defaultFilters) {
  const params = new URLSearchParams({ q: q.trim(), source, tag, limit: String(pageSize) })
  if (shelf) params.set('favorited', '1')
  if (offset) params.set('offset', String(offset))
  return params.toString()
}

const dateFormat = new Intl.DateTimeFormat('zh-CN', { dateStyle: 'medium', timeStyle: 'short' })

export function updatedAt(value: string) {
  const time = Date.parse(value)
  return Number.isFinite(time) && !value.startsWith('0001-') ? dateFormat.format(time) : '时间未知'
}

// req 也可能抛出代理的 HTML 或网络错误，不能把原始响应当成业务提示。
export function serverMessage(error: unknown): string | undefined {
  if (!(error instanceof Error)) return
  try {
    const message = JSON.parse(error.message)?.error
    if (typeof message === 'string' && message.trim()) return message.trim()
  } catch {
    return
  }
}

// 兼容 Go 空切片，但不能把缺字段或错误的成功响应误认为空目录或已保存。
function strings(values: string[] | null) {
  return values === null || (Array.isArray(values) && values.every((v) => typeof v === 'string'))
}

export function checkedCatalog(data: CatalogResult) {
  if (data?.enabled === false) return data
  if (data?.enabled !== true || !Number.isInteger(data.total) || data.total < 0 || !strings(data.tags) ||
    !(Array.isArray(data.items) || (data.items === null && data.total === 0)) ||
    data.items?.some((item) => !item?.work_id?.trim() || !item.source?.trim() || !item.url?.trim() ||
      typeof item.title !== 'string' || !strings(item.tags) || typeof item.favorited !== 'boolean')) {
    throw new Error('目录响应异常')
  }
  return { ...data, tags: data.tags ?? [], items: data.items ?? [] }
}

export function checkedPanel(data: TagPanel, workID?: string) {
  if (!data?.work_id?.trim() || (workID && data.work_id !== workID) || !strings(data.labels) ||
    typeof data.status !== 'string' || !(data.evidence === null || Array.isArray(data.evidence)) ||
    (['preview', 'confirmed'].includes(data.status) && (!data.official_url?.trim() || !data.official_title?.trim())) ||
    data.evidence?.some((entry) => !entry?.raw?.trim() || typeof entry.label !== 'string' ||
      typeof entry.origin !== 'string' || typeof entry.active !== 'boolean' ||
      !['official', 'source', 'manual'].includes(entry.kind))) {
    throw new Error('标签响应异常')
  }
  return { ...data, labels: data.labels ?? [], evidence: data.evidence ?? [] }
}

// 不以 HTTP 200 推断关联成功。预览、确认都要回到操作时看到的同一作品页。
export function accepted(panel: TagPanel, change: TagChange, previous?: TagPanel) {
  if (panel.status === 'disabled') return false
  switch (change.action) {
    case 'preview':
      return panel.status === 'preview' && panel.official_url === change.official_url
    case 'confirm':
      return panel.status === 'confirmed' && panel.official_url === change.official_url
    case 'unlink':
      return panel.status === 'unmatched' || (previous?.status === 'preview' && panel.status === 'confirmed')
    case 'correct':
      return panel.evidence.some((entry) => entry.kind === 'manual' && entry.raw === change.raw)
    case 'reset':
      return !panel.evidence.some((entry) => entry.kind === 'manual' && entry.raw === change.raw)
  }
}
