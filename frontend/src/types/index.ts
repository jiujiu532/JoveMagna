export interface SourceInfo {
  name: string
  icon: string
  url: string
  supports_remote_favorites: boolean
}

export interface MangaCard {
  title: string
  url: string
  cover: string
  genres: string
  source: string
}

export interface MangaInfo {
  title: string
  manga_id: string
  url: string
  cover: string
  description: string
  media_disabled?: boolean
  genres: string
  source: string
}

export interface Chapter {
  title: string
  url: string
  date: string
}

export interface MangaDetailResponse {
  info: MangaInfo
  chapters: Chapter[]
  favorited: boolean
  work_id?: string
  tags_enabled?: boolean
  stale?: boolean
}

export interface CrossSourceMatch {
  source: string
  title: string
  url: string
  cover: string
  latency_ms: number
}

export type TaskStatus =
  | 'Waiting'
  | 'Downloading'
  | 'Paused'
  | 'Completed'
  | 'Failed'
  | 'Cancelled'

export interface DownloadTask {
  id: number
  title: string
  chapter_url: string
  manga: string
  manga_url: string
  source: string
  status: TaskStatus
  progress: number
  total: number
  speed: number
  bytes: number
  error?: string
  chapter_num: string
  is_raw: boolean
}

export interface DownloadStatusPayload {
  tasks: DownloadTask[]
  done: number
  failed: number
  downloading: number
  total: number
  speed_kbps: number
  speed_history: number[]
  running: boolean
}

export interface FavoriteItem {
  title: string
  url: string
  cover: string
  source: string
  group: string
  added_at: string
  download_history?: {
    last_chapter: string
    chapters: string[]
    last_updated: string
    last_version: string
  }
}

export interface ReadingLogEntry {
  time: string
  manga_title: string
  manga_url: string
  cover: string
  source: string
  chapter_title: string
  chapter_url: string
  chapter_index: number
  version?: 'all' | 'translated' | 'raw'
  page: number
  total_pages: number
}

export interface DownloadLogEntry {
  time: string
  manga_title: string
  source: string
  from_chapter: string
  to_chapter: string
  count: number
  type: string
}

export interface AppConfig {
  download_dir: string
  chapter_concurrency: number
  image_concurrency: number
  per_host_concurrency: number
  proxy_mode: 'none' | 'http' | 'socks5'
  proxy_host: string
  proxy_port: number
  theme: string
  listing_dedupe: boolean
  search_history: string[]
  app_version: string
}

export interface SessionStatus {
  source: string
  icon: string
  base_url: string
  cookie_set: boolean
  updated_at: string
  supports_remote_favorites: boolean
}

export interface DiskStats {
  manga_count: number
  total_bytes: number
  size_mb: number
  favorites: number
  cache_items: number
  cache_mb: number
}

export interface UpdateCheckItem {
  title: string
  url: string
  source: string
  cover: string
  last_local: string
  latest_remote: string
  new_count: number
  new_chapters: { title: string; url: string }[]
}
