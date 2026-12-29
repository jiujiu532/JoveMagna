import type { MangaCard, MangaInfo } from '@/types'

export type Notify = (message: string, type?: 'success' | 'error' | 'info') => void
export interface Identity {
  enabled: boolean
  state: 'disabled' | 'unlinked' | 'linked' | 'expired' | 'unavailable'
  account: string
  epoch: string
  capabilities: string[]
  checked_in: boolean | null
}
export interface Comment { id: string; author: string; text: string; reply_disabled?: boolean }
export interface Album {
  authors: string[]
  characters: string[]
  originals: string[]
  tags: string[]
  categories: string[]
  favorited: boolean | null
  comments: Comment[]
  comments_unavailable?: boolean
}
export interface Selection { folder: string; group: string; page: number }
export interface ImportResult {
  preview_id: string
  added: number
  duplicate: number
  review: number
  unavailable: number
  items: MangaCard[]
}
export type Action =
  | { action: 'link' | 'unlink' | 'checkin' }
  | { action: 'favorite' | 'unfavorite'; id: string }
  | { action: 'comment'; id: string; text: string }
  | { action: 'reply'; id: string; text: string; reply_to: string }
  | (Selection & { action: 'confirm'; preview_id: string })

const nonempty = (v: unknown): v is string => typeof v === 'string' && !!v.trim()
const strings = (v: unknown): v is string[] => Array.isArray(v) && v.every(nonempty)
const nullableFlag = (v: unknown) => v === null || typeof v === 'boolean'

function requireValue(condition: boolean): asserts condition {
  if (!condition) throw new Error('JM 返回的数据不完整')
}

export function parseIdentity(data: Identity) {
  requireValue(typeof data?.enabled === 'boolean' && strings(data.capabilities)
    && typeof data.account === 'string' && typeof data.epoch === 'string' && nullableFlag(data.checked_in))
  requireValue(data.enabled ? ['unlinked', 'linked', 'expired', 'unavailable'].includes(data.state) : data.state === 'disabled')
  if (available(data)) requireValue(nonempty(data.epoch) && (data.state !== 'linked' || nonempty(data.account)))
  return data
}

export function available(identity: Identity) {
  return identity.enabled && identity.state !== 'unavailable' && identity.state !== 'disabled'
}

export function canAct(identity: Identity, action: Action['action']) {
  if (!identity.capabilities.includes(action === 'confirm' ? 'favorites' : action)) return false
  if (action === 'unlink' && identity.enabled && identity.state === 'unavailable') {
    return identity.capabilities.length === 1 && nonempty(identity.epoch)
  }
  if (!available(identity)) return false
  if (action === 'link') return identity.state === 'unlinked' || identity.state === 'expired'
  if (action === 'unlink') return identity.state === 'linked' || identity.state === 'expired'
  return identity.state === 'linked' && (action !== 'checkin' || identity.checked_in === false)
}

export function identityLabel(s: Identity) {
  switch (s.state) {
    case 'disabled': return '本站未启用 JM，其他来源和书架仍可使用。'
    case 'unavailable': return 'JM 暂不可用，不影响本站登录。'
    case 'unlinked':
      if (!canAct(s, 'link')) return 'JM 游客'
      return s.account ? `可在 JM 专区关联账号：${s.account}` : '可在 JM 专区关联账号'
    case 'expired': return 'JM 账号授权已过期，不影响本站登录。'
    case 'linked': return `已关联 JM · ${s.account}`
  }
}

export function canBrowse(s: Identity, kind: string) {
  return available(s) && s.capabilities.includes(kind) && (kind !== 'favorites' || s.state === 'linked')
}

export function browseHint(s: Identity) {
  if (!available(s)) return ''
  const guest = s.state === 'linked' ? '' : '浏览公开栏目无需关联 JM 账号。'
  // 旧提供方可能未声明图片能力，具体作品仍以详情页为准。
  return guest + (s.capabilities.includes('images')
    ? '已启用章节图片，可阅读和下载开放的章节。'
    : '能否阅读或下载，请查看作品详情。')
}

export function albumId(manga: MangaCard | MangaInfo) {
  if (manga?.source !== 'JMComic') return null
  const id = /^https:\/\/jmcomic\.invalid\/album\/([1-9][0-9]{0,31})$/.exec(manga.url)?.[1]
  if (!id || ('manga_id' in manga && manga.manga_id && manga.manga_id !== id)) return null
  return id
}

export interface Listing { items: MangaCard[]; partial?: boolean; weekly_archive?: boolean }

export function listingState(kind: string, page: number, { data, failed }: { data?: Listing; failed?: boolean }) {
  const paged = kind !== 'id' && (kind !== 'weekly' || data?.weekly_archive === true || page > 1)
  const hasItems = !!data?.items.length
  let message = ''
  if (failed) {
    const target = kind === 'favorites' ? 'JM 收藏' : '当前栏目'
    if (kind === 'id') message = '暂时无法按编号查找作品。'
    else message = page > 1 ? `${target}第 ${page} 页暂时无法读取。` : `${target}暂时无法读取。`
    if (hasItems) message += '已保留上次读取的作品。'
  } else if (data?.partial) {
    message = '部分作品信息不完整。'
  } else if (!hasItems) {
    if (kind === 'favorites') message = '这一页没有可显示的 JM 收藏。'
    else if (kind === 'id') message = '没有找到这部作品，请核对编号。'
    else if (kind === 'weekly') message = '本周暂无推荐作品。'
    else if (page > 1) message = '这一页没有可显示的作品。'
    else message = kind === 'ranking' ? '这个榜单暂无作品。' : '没有找到匹配的作品。'
  }
  return { message, showPages: paged && !failed && (page > 1 || hasItems), showBack: paged && !!failed && page > 1 }
}

export function parseCards(data: Listing) {
  requireValue(data?.partial === undefined || typeof data.partial === 'boolean')
  requireValue(data?.weekly_archive === undefined || typeof data.weekly_archive === 'boolean')
  requireValue(Array.isArray(data?.items) && data.items.every(card => !!albumId(card) && nonempty(card.title)))
  return data
}

export function parseFavorites(data: { folders: { id: string; name: string }[]; items: MangaCard[] }) {
  parseCards(data)
  requireValue(Array.isArray(data.folders) && data.folders.every(f => nonempty(f?.id) && nonempty(f.name)))
  return data
}

export function parseGroups(data: { groups: string[] }) {
  requireValue(strings(data?.groups))
  return { groups: [...new Set(data.groups)] }
}

export function parseAlbum(data: Album) {
  requireValue(nullableFlag(data?.favorited) && [data.authors, data.characters, data.originals, data.tags, data.categories].every(strings))
  requireValue(data.comments_unavailable === undefined || typeof data.comments_unavailable === 'boolean')
  requireValue(Array.isArray(data.comments) && data.comments.every(c => nonempty(c?.id) && nonempty(c.author) && nonempty(c.text)
    && (c.reply_disabled === undefined || typeof c.reply_disabled === 'boolean')))
  return data
}

export function parseImport(data: ImportResult, expected?: string) {
  parseCards(data)
  requireValue(nonempty(data.preview_id) && (expected === undefined ? data.items.length === data.added : data.preview_id === expected))
  requireValue([data.added, data.duplicate, data.review, data.unavailable].every(n => Number.isSafeInteger(n) && n >= 0))
  return data
}

export function counts(data: ImportResult) {
  return `新增 ${data.added} · 重复 ${data.duplicate} · 待核对 ${data.review} · 不可用 ${data.unavailable}`
}

export function validNumber(value: string) {
  return /^[0-9]{1,32}$/.test(value) && /[1-9]/.test(value)
}

// 调用方先展示确认框。导入消费预览号，其他写操作逐次生成操作号，两种回执不得混用。
export async function submitOnce(
  request: typeof import('@/api/client').req, identity: Identity, fields: Action, signal: AbortSignal,
) {
  signal.throwIfAborted()
  requireValue(canAct(identity, fields.action))
  const payload = fields.action === 'confirm'
    ? { ...fields, epoch: identity.epoch }
    : { ...fields, epoch: identity.epoch, operation_id: crypto.randomUUID() }
  const init: RequestInit = { method: 'POST', body: JSON.stringify(payload), redirect: 'error', signal }
  if (fields.action === 'confirm') {
    const result = await request<ImportResult>('/api/jm/import', init)
    return counts(parseImport(result, fields.preview_id))
  }
  const result = await request<{ ok: boolean }>('/api/jm/action', init)
  requireValue(result?.ok === true)
}
