import type {
  AppConfig,
  CrossSourceMatch,
  DiskStats,
  DownloadLogEntry,
  DownloadStatusPayload,
  FavoriteItem,
  MangaDetailResponse,
  ReadingLogEntry,
  SessionStatus,
  SourceInfo,
  UpdateCheckItem,
} from '../types'
import { readBrowse, type BrowseSnapshot } from './browse'
import { chooseZip, receiveZip } from './zip'

function send(url: string, init: RequestInit = {}) {
  return fetch(url, {
    ...init,
    mode: 'same-origin',
    credentials: 'same-origin',
    cache: 'no-store',
    redirect: 'error',
    headers: { 'Content-Type': 'application/json', ...init.headers },
  })
}

// 仅绑定本轮业务请求的生命周期。身份由服务端 Cookie 判断，旧请求不得影响下一次登录。
let access: { signal: AbortSignal; onUnauthorized: () => void } | null = null

export function bindPrivateRequests(onUnauthorized: () => void) {
  const controller = new AbortController()
  access = { signal: controller.signal, onUnauthorized }
  return () => {
    access = null
    controller.abort()
  }
}

async function sendPrivate(url: string, init: RequestInit = {}) {
  const current = access
  if (!current) throw new Error('请先登录')
  const signal = init.signal ? AbortSignal.any([current.signal, init.signal]) : current.signal
  const res = await send(url, { ...init, signal })
  signal.throwIfAborted()
  if (res.status === 401) {
    current.onUnauthorized()
    throw new Error('登录已失效，请重新登录。')
  }
  return res
}

export async function req<T>(url: string, init?: RequestInit): Promise<T> {
  const res = await sendPrivate(url, init)
  if (!res.ok) {
    const txt = await res.text().catch(() => res.statusText)
    throw new Error(txt || `HTTP ${res.status}`)
  }
  return res.json() as Promise<T>
}

export interface OwnerDevice {
  id: string
  name: string
  created_at: string
  expires_at: string
  current: boolean
}

export class OwnerError extends Error {
  constructor(readonly status: number) {
    super(`HTTP ${status}`)
  }
}

// 登录、状态与退出在业务树之外执行。身份接口只向界面传递状态码，不回显响应正文。
async function ownerRequest(path: string, request: typeof send, signal: AbortSignal, body?: object) {
  const res = await request(`/api/owner/${path}`, {
    signal: AbortSignal.any([signal, AbortSignal.timeout(15_000)]),
    ...(body && { method: 'POST', body: JSON.stringify(body) }),
  })
  if (!res.ok) throw new OwnerError(res.status)
  // 登录、退出和撤销均需业务确认，不能把代理的 200 占位页当作成功。
  if (body && (await res.json())?.ok !== true) throw new OwnerError(503)
  return res
}

export const ownerApi = {
  async status(signal: AbortSignal) {
    const res = await ownerRequest('status', send, signal)
    const status: { configured: boolean; authenticated: boolean } = await res.json()
    if (typeof status?.configured !== 'boolean' || typeof status.authenticated !== 'boolean') {
      throw new OwnerError(503)
    }
    return status
  },
  async login(password: string, signal: AbortSignal) {
    await ownerRequest('login', send, signal, { password })
  },
  logout: (signal: AbortSignal) => ownerRequest('logout', send, signal, {}),
  async devices(signal: AbortSignal) {
    const res = await ownerRequest('devices', sendPrivate, signal)
    const { devices }: { devices: OwnerDevice[] } = await res.json()
    if (
      !Array.isArray(devices) ||
      devices.some((device) =>
        typeof device?.id !== 'string' || !device.id || typeof device.name !== 'string' ||
        typeof device.current !== 'boolean' || typeof device.created_at !== 'string' ||
        typeof device.expires_at !== 'string'
      )
    ) {
      throw new OwnerError(503)
    }
    return devices
  },
  revoke: (id: string, signal: AbortSignal) =>
    ownerRequest(`devices/${encodeURIComponent(id)}/revoke`, sendPrivate, signal, {}),
}

export function proxyImgUrl(url: string, source?: string): string {
  if (!url) return ''
  const params = new URLSearchParams({ url })
  if (source) params.set('source', source)
  return `/api/img-proxy?${params.toString()}`
}

export function formatSpeed(kbps: number): string {
  if (!kbps || kbps <= 0) return '0 KB/s'
  if (kbps >= 1024) return `${(kbps / 1024).toFixed(2)} MB/s`
  return `${kbps.toFixed(0)} KB/s`
}

export function formatBytes(bytes: number): string {
  if (!bytes || bytes <= 0) return '0 B'
  if (bytes >= 1024 ** 3) return `${(bytes / 1024 ** 3).toFixed(2)} GB`
  if (bytes >= 1024 ** 2) return `${(bytes / 1024 ** 2).toFixed(1)} MB`
  if (bytes >= 1024) return `${(bytes / 1024).toFixed(0)} KB`
  return `${bytes} B`
}

export const api = {
  getSources: () => req<SourceInfo[]>('/api/sources'),

  async browse(
    query: { q: string; feed: 'popular' | 'latest'; source: string; page: number },
    signal: AbortSignal,
    onSnapshot: (value: BrowseSnapshot) => void,
  ) {
    const { q, feed, source, page } = query
    const params = new URLSearchParams({ stream: '1' })
    if (source) params.set('source', source)
    if (q) params.set('q', q)
    else params.set('page', String(page))
    const res = await sendPrivate(`/api/${q ? 'search' : feed}?${params}`, { signal })
    await readBrowse(res, signal, onSnapshot)
  },

  getMangaDetail: (url: string, source = '', signal?: AbortSignal) => {
    const p = new URLSearchParams({ url })
    if (source) p.set('source', source)
    return req<MangaDetailResponse>(`/api/manga?${p.toString()}`, { signal })
  },

  getChapterImages: (url: string, source = '', signal?: AbortSignal) => {
    const p = new URLSearchParams({ url })
    if (source) p.set('source', source)
    return req<{ images: string[]; manifest?: string }>(`/api/chapter-images?${p.toString()}`, { signal })
  },

  crossSource: (title: string, currentSource: string) => {
    const p = new URLSearchParams({ title, current_source: currentSource })
    return req<CrossSourceMatch[]>(`/api/cross-source?${p.toString()}`)
  },

  prefetchImages: (urls: string[], source: string, signal: AbortSignal) =>
    req<{ ok: boolean; queued: number }>('/api/img-prefetch?wait=1', {
      method: 'POST',
      signal,
      body: JSON.stringify({ urls, source }),
    }),

  startDownload: async (payload: {
    title: string
    manga_url: string
    source: string
    chapters: { title: string; url: string }[]
  }) => {
    const response = await sendPrivate('/api/download', {
      method: 'POST',
      body: JSON.stringify(payload),
    })
    const result = await response.json().catch(() => null)
    if (!response.ok || !result?.ok || result.count !== payload.chapters.length) {
      throw new Error(typeof result?.error === 'string' ? result.error : '未能确认全部入队，请查看下载任务')
    }
    return result as { ok: true; count: number }
  },

  downloadZip: async (
    payload: { title: string; manga_url: string; source: string; chapters: { title: string; url: string }[] },
    cancel: AbortSignal,
    onReceive: () => void,
  ) => {
    if (!access) throw new Error('请先登录')
    const signal = AbortSignal.any([access.signal, cancel])
    const name = `${payload.title.replace(/[<>:"/\\|?*]/g, '_')}.zip`
    const file = await chooseZip(name)
    signal.throwIfAborted()
    const res = await sendPrivate('/api/download/zip', {
      method: 'POST',
      signal,
      body: JSON.stringify(payload),
    })
    return receiveZip(res, file, name, signal, onReceive)
  },

  getDownloadStatus: () => req<DownloadStatusPayload>('/api/download/status'),
  pauseTask: (id: number) => req('/api/download/pause/' + id, { method: 'POST' }),
  resumeTask: (id: number) => req('/api/download/resume/' + id, { method: 'POST' }),
  cancelTask: (id: number) => req('/api/download/cancel/' + id, { method: 'POST' }),
  cancelAllDownloads: () => req('/api/download/cancel-all', { method: 'POST' }),
  clearFinishedDownloads: () => req('/api/download/clear-finished', { method: 'POST' }),
  // 旧服务在首次使用或清空记录后可能返回 null，不能把它传给列表组件。
  getDownloadLogs: async () => (await req<string[] | null>('/api/download/logs')) ?? [],
  getDownloadHistory: async () => (await req<DownloadLogEntry[] | null>('/api/download/history')) ?? [],
  clearDownloadHistory: () => req('/api/download/history/clear', { method: 'POST' }),

  getFavorites: (group = '') => {
    const p = group ? `?group=${encodeURIComponent(group)}` : ''
    return req<{ groups: string[]; items: FavoriteItem[] }>(`/api/favorites${p}`)
  },
  addFavorite: (item: { title: string; url: string; cover: string; source: string; group?: string }) =>
    req('/api/favorites/add', { method: 'POST', body: JSON.stringify(item) }),
  removeFavorite: (url: string, source: string) =>
    req('/api/favorites/remove', { method: 'POST', body: JSON.stringify({ url, source }) }),
  updateFavoriteGroup: (url: string, group: string, source: string) =>
    req('/api/favorites/update-group', { method: 'POST', body: JSON.stringify({ url, group, source }) }),
  addGroup: (name: string) =>
    req<{ ok: boolean; groups: string[] }>('/api/favorites/groups/add', {
      method: 'POST',
      body: JSON.stringify({ name }),
    }),
  removeGroup: (name: string) =>
    req<{ ok: boolean; groups: string[] }>('/api/favorites/groups/remove', {
      method: 'POST',
      body: JSON.stringify({ name }),
    }),
  importFavoriteURLs: (text: string, group = '') =>
    req<{ ok: boolean; added: number; skipped: number; failed: number }>('/api/favorites/import-urls', {
      method: 'POST',
      body: JSON.stringify({ text, group }),
    }),
  syncFavoritesFromSource: (source: string, group = '') =>
    req<{ ok: boolean; added?: number; skipped?: number; error?: string; warning?: string }>(
      '/api/favorites/sync-from-source',
      { method: 'POST', body: JSON.stringify({ source, group }) },
    ),
  checkUpdates: () => req<{ updates: UpdateCheckItem[] }>('/api/favorites/check-updates', { method: 'POST' }),

  getReadingHistory: () => req<ReadingLogEntry[]>('/api/reading-history'),
  addReadingHistory: (entry: Omit<ReadingLogEntry, 'time'>) =>
    req('/api/reading-history', { method: 'POST', body: JSON.stringify(entry) }),
  clearReadingHistory: () => req('/api/reading-history/clear', { method: 'POST' }),

  getSessions: () => req<{ sessions: SessionStatus[] }>('/api/source-sessions'),
  saveSession: (source: string, cookie: string) =>
    req<{ ok: boolean; error?: string }>('/api/source-sessions', {
      method: 'POST',
      body: JSON.stringify({ source, cookie }),
    }),
  clearSession: (source: string) =>
    req<{ ok: boolean }>('/api/source-sessions', {
      method: 'DELETE',
      body: JSON.stringify({ source }),
    }),

  getConfig: () => req<AppConfig>('/api/config'),
  saveConfig: (patch: Partial<AppConfig>) =>
    req<{ ok: boolean; config: AppConfig }>('/api/config', {
      method: 'POST',
      body: JSON.stringify(patch),
    }),
  clearSearchHistory: () => req('/api/search-history/clear', { method: 'POST' }),

  getHealth: () => req<Record<string, { ok: boolean; ms: number }>>('/api/health'),
  getStats: () => req<DiskStats>('/api/stats'),
}
