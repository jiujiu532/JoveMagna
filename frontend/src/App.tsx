import { lazy, Suspense, useEffect, useRef, useState } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import { HelpCircle, Moon, Search, Settings, Sun, X, Zap } from 'lucide-react'
import { toast } from 'sonner'
import { api, formatBytes, formatSpeed } from '@/api/client'
import { resumeChapter, type ChapterVersion } from '@/lib/chapterVersion'
import {
  CommandPalette,
  ShortcutHelpDialog,
  type NavPage,
} from '@/components/CommandPalette'
import { DownloadDrawer } from '@/components/DownloadDrawer'
import { ReaderModal } from '@/components/ReaderModal'
import { Button } from '@/components/ui/button'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover'
import { Toaster } from '@/components/ui/sonner'
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from '@/components/ui/tooltip'
import {
  applyThemeClasses,
  getInitialTheme,
  toggleThemeWithTransition,
  type ThemeMode,
} from '@/lib/theme'
import { cn } from '@/lib/utils'
import { DetailPage } from '@/pages/DetailPage'
import { DiscoverPage } from '@/pages/DiscoverPage'
import { DownloadsPage } from '@/pages/DownloadsPage'
import { HistoryPage } from '@/pages/HistoryPage'
import { LibraryPage } from '@/pages/LibraryPage'
import { SettingsPage } from '@/pages/SettingsPage'
import type {
  AppConfig,
  Chapter,
  DiskStats,
  DownloadStatusPayload,
  MangaCard,
  MangaInfo,
  SourceInfo,
} from '@/types'

const CatalogPage = lazy(() => import('@/catalog/CatalogPage').then(({ CatalogPage }) => ({ default: CatalogPage })))
const JMPage = lazy(() => import('@/jm/JMPage').then(({ JMPage }) => ({ default: JMPage })))

const EMPTY_DL: DownloadStatusPayload = {
  tasks: [],
  done: 0,
  failed: 0,
  downloading: 0,
  total: 0,
  speed_kbps: 0,
  speed_history: [],
  running: false,
}

export default function App() {
  const [nav, setNav] = useState<NavPage>('discover')
  const [selectedManga, setSelectedManga] = useState<MangaCard | null>(null)
  const [sources, setSources] = useState<SourceInfo[]>([])
  const [config, setConfig] = useState<AppConfig | null>(null)
  const [stats, setStats] = useState<DiskStats | null>(null)
  const [dlStatus, setDlStatus] = useState<DownloadStatusPayload>(EMPTY_DL)
  const [drawerOpen, setDrawerOpen] = useState(false)
  const [cmdOpen, setCmdOpen] = useState(false)
  const [helpOpen, setHelpOpen] = useState(false)
  const [theme, setTheme] = useState<ThemeMode>(getInitialTheme)

  const [searchDraft, setSearchDraft] = useState('')
  const [submittedQuery, setSubmittedQuery] = useState('')
  const [historyOpen, setHistoryOpen] = useState(false)
  const searchInputRef = useRef<HTMLInputElement>(null)
  const themeBtnRef = useRef<HTMLButtonElement>(null)

  // 快读和历史续读共用一个活动请求；导航、搜索或再次选择时取消上一项。
  const opening = useRef<AbortController | null>(null)
  useEffect(() => () => opening.current?.abort(), [nav, selectedManga, submittedQuery])
  const startOpening = () => {
    opening.current?.abort()
    opening.current = new AbortController()
    return opening.current.signal
  }

  const [readerState, setReaderState] = useState<{
    info: MangaInfo
    chapters: Chapter[]
    index: number
    version?: ChapterVersion
    resume?: boolean
  } | null>(null)

  useEffect(() => {
    applyThemeClasses(theme)
  }, [theme])

  const notify = (msg: string, type: 'info' | 'success' | 'error' = 'info') => {
    if (type === 'success') toast.success(msg)
    else if (type === 'error') toast.error(msg)
    else toast(msg)
  }

  const handleToggleTheme = () => {
    const next: ThemeMode = theme === 'dark' ? 'light' : 'dark'
    toggleThemeWithTransition(next, setTheme, themeBtnRef.current)
  }

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null
      const inEditable =
        target?.tagName === 'INPUT' ||
        target?.tagName === 'TEXTAREA' ||
        target?.isContentEditable

      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault()
        setCmdOpen((v) => !v)
        return
      }

      if (inEditable || readerState) return

      if (e.key === '/') {
        e.preventDefault()
        searchInputRef.current?.focus()
      } else if (e.key === '?' && !cmdOpen) {
        e.preventDefault()
        setHelpOpen((v) => !v)
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [readerState, cmdOpen])

  const loadConfig = () => {
    api.getConfig().then(setConfig).catch(() => {})
  }

  const loadStats = () => {
    api.getStats().then(setStats).catch(() => {})
  }

  useEffect(() => {
    api.getSources().then(setSources).catch(() => {})
    loadConfig()
    loadStats()

    const es = new EventSource('/api/download/events')
    es.onmessage = (ev) => {
      try {
        setDlStatus(JSON.parse(ev.data) as DownloadStatusPayload)
      } catch {
        // ignore malformed sse frame
      }
    }
    return () => es.close()
  }, [])

  useEffect(() => {
    if (dlStatus.done > 0) loadStats()
  }, [dlStatus.done])

  const handleSearchSubmit = (e: React.FormEvent) => {
    e.preventDefault()
    const q = searchDraft.trim()
    setSubmittedQuery(q)
    setSelectedManga(null)
    setNav('discover')
    setHistoryOpen(false)
    searchInputRef.current?.blur()
  }

  const handleQuickSearch = (kw: string) => {
    setSearchDraft(kw)
    setSubmittedQuery(kw)
    setSelectedManga(null)
    setNav('discover')
    setHistoryOpen(false)
  }

  const clearSearch = () => {
    setSearchDraft('')
    setSubmittedQuery('')
  }

  const primaryTabs: { id: NavPage; label: string; count?: number }[] = [
    { id: 'discover', label: '发现' },
    { id: 'catalog', label: '书库' },
    { id: 'jm', label: 'JM' },
    { id: 'library', label: '书架', count: stats?.favorites || 0 },
    { id: 'history', label: '历史' },
    { id: 'downloads', label: '下载', count: dlStatus.running ? dlStatus.downloading : 0 },
  ]

  const viewKey = selectedManga ? `detail-${selectedManga.source}-${selectedManga.url}` : `page-${nav}`

  return (
    <TooltipProvider delayDuration={200}>
      <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)]">
        {/* Lezhin / MANGA Plus 三段式顶栏 + 物理弹簧滑行指示器 */}
        <header className="sticky top-0 z-30 border-b border-[var(--border)] bg-[var(--bg)]/88 backdrop-blur-xl">
          <div className="mx-auto flex h-15 max-w-[1440px] items-center justify-between gap-4 px-4 sm:px-8">
            {/* 左区：纯几何品牌标 + 主导航 Tab */}
            <div className="flex items-center gap-7">
              <button
                type="button"
                onClick={() => {
                  setSelectedManga(null)
                  setSubmittedQuery('')
                  setSearchDraft('')
                  setNav('discover')
                }}
                className="group flex items-center gap-2 text-left focus:outline-none"
              >
                <svg
                  width="20"
                  height="20"
                  viewBox="0 0 24 24"
                  fill="none"
                  className="shrink-0 text-[var(--brand)] transition-transform duration-300 group-hover:scale-105"
                  aria-hidden="true"
                >
                  <rect x="2.5" y="3" width="8.5" height="18" rx="2.5" fill="currentColor" />
                  <rect
                    x="13"
                    y="3"
                    width="8.5"
                    height="10.5"
                    rx="2.5"
                    fill="currentColor"
                    fillOpacity="0.45"
                  />
                  <rect
                    x="13"
                    y="15.5"
                    width="8.5"
                    height="5.5"
                    rx="2"
                    fill="currentColor"
                    fillOpacity="0.82"
                  />
                </svg>
                <span className="text-[19px] font-extrabold tracking-[-0.04em] text-[var(--ink)]">
                  jovecomic
                </span>
              </button>

              <nav className="hidden shrink-0 items-center gap-1 lg:flex" aria-label="主导航">
                {primaryTabs.map((item) => {
                  const active = !selectedManga && nav === item.id
                  return (
                    <button
                      key={item.id}
                      type="button"
                      onClick={() => {
                        setSelectedManga(null)
                        setNav(item.id)
                      }}
                      className={cn(
                        'relative flex h-15 items-center gap-1.5 px-3.5 text-[14px] font-semibold transition-colors',
                        active ? 'text-[var(--ink)]' : 'text-[var(--ink-2)] hover:text-[var(--ink)]',
                      )}
                    >
                      <span>{item.label}</span>
                      {item.count ? (
                        <span
                          className={cn(
                            'inline-flex h-[18px] min-w-[18px] items-center justify-center rounded-full px-1.5 font-mono text-[10px] font-bold leading-none tabular-nums',
                            active
                              ? 'bg-[var(--brand-soft)] text-[var(--brand)]'
                              : 'bg-[var(--bg-elevated)] text-[var(--ink-2)]',
                          )}
                        >
                          {item.count}
                        </span>
                      ) : null}
                      {active && (
                        <motion.span
                          layoutId="header-nav-indicator"
                          transition={{ type: 'spring', stiffness: 520, damping: 36 }}
                          className="absolute inset-x-3 bottom-0 h-[2.5px] rounded-full bg-[var(--brand)]"
                        />
                      )}
                    </button>
                  )
                })}
              </nav>
            </div>

            {/* 右区：内嵌搜索 + ⌘K 命令面板 + 速率胶囊 + 亮暗直切 + 帮助 + 设置 */}
            <div className="flex min-w-0 flex-1 items-center justify-end gap-2">
              <Popover
                open={historyOpen && (config?.search_history?.length || 0) > 0}
                onOpenChange={setHistoryOpen}
              >
                <PopoverTrigger asChild>
                  <form
                    onSubmit={handleSearchSubmit}
                    className="relative w-full max-w-[240px] sm:max-w-[300px]"
                  >
                    <Search className="pointer-events-none absolute left-3 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--ink-3)]" />
                    <input
                      ref={searchInputRef}
                      type="text"
                      value={searchDraft}
                      onFocus={() => setHistoryOpen(true)}
                      onChange={(e) => setSearchDraft(e.target.value)}
                      placeholder="搜索漫画..."
                      className="h-9 w-full rounded-full border border-[var(--border)] bg-[var(--surface)] pl-9 pr-14 text-xs text-[var(--ink)] placeholder:text-[var(--ink-3)] transition focus:border-[var(--brand)] focus:outline-none focus:ring-2 focus:ring-[var(--brand)]/20"
                    />
                    {searchDraft ? (
                      <button
                        type="button"
                        onClick={clearSearch}
                        className="absolute right-3 top-1/2 -translate-y-1/2 rounded-full p-0.5 text-[var(--ink-3)] hover:text-[var(--ink)]"
                        aria-label="清空搜索"
                      >
                        <X className="h-3.5 w-3.5" />
                      </button>
                    ) : (
                      <button
                        type="button"
                        onClick={(e) => {
                          e.preventDefault()
                          setHistoryOpen(false)
                          setCmdOpen(true)
                        }}
                        className="absolute right-2.5 top-1/2 hidden -translate-y-1/2 items-center rounded border border-[var(--border-strong)] bg-[var(--bg-subtle)] px-1.5 py-0.5 font-mono text-[10px] leading-none text-[var(--ink-3)] transition hover:text-[var(--ink)] sm:inline-flex"
                        title="全局命令面板 (⌘K / Ctrl+K)"
                      >
                        ⌘K
                      </button>
                    )}
                  </form>
                </PopoverTrigger>
                <PopoverContent
                  align="end"
                  onOpenAutoFocus={(e) => e.preventDefault()}
                  className="w-[300px] p-3"
                >
                  <div className="mb-2 flex items-center justify-between text-[11px] text-[var(--ink-3)]">
                    <span>最近搜索</span>
                    <button
                      type="button"
                      onClick={() => {
                        api.clearSearchHistory().then(loadConfig)
                        setHistoryOpen(false)
                      }}
                      className="hover:text-[var(--ink)]"
                    >
                      清空
                    </button>
                  </div>
                  <div className="flex flex-wrap gap-1.5">
                    {(config?.search_history || []).slice(0, 10).map((kw) => (
                      <button
                        key={kw}
                        type="button"
                        onClick={() => handleQuickSearch(kw)}
                        className="rounded-full border border-[var(--border)] bg-[var(--bg-subtle)] px-2.5 py-1 text-xs text-[var(--ink)] transition hover:border-[var(--brand)] hover:bg-[var(--brand-soft)] hover:text-[var(--brand)]"
                      >
                        {kw}
                      </button>
                    ))}
                  </div>
                </PopoverContent>
              </Popover>

              {dlStatus.running ? (
                <button
                  type="button"
                  onClick={() => setDrawerOpen(true)}
                  className="dk-status-pill hidden border-[var(--brand)]/35 bg-[var(--brand-soft)] font-semibold text-[var(--brand)] lg:inline-flex"
                >
                  <Zap className="h-3 w-3" />
                  <span>{formatSpeed(dlStatus.speed_kbps)}</span>
                </button>
              ) : (
                stats && (
                  <span className="dk-status-pill hidden text-[var(--ink-2)] xl:inline-flex">
                    <span>{stats.manga_count} 部</span>
                    <span className="opacity-40">·</span>
                    <span>{formatBytes(stats.total_bytes)}</span>
                  </span>
                )
              )}

              {/* 亮/暗主题一键直露 + View Transitions 圆形扩散 */}
              <Tooltip>
                <TooltipTrigger asChild>
                  <Button
                    ref={themeBtnRef}
                    type="button"
                    variant="ghost"
                    size="icon-sm"
                    onClick={handleToggleTheme}
                    aria-label="切换主题"
                    className="rounded-full"
                  >
                    <AnimatePresence mode="wait" initial={false}>
                      <motion.span
                        key={theme}
                        initial={{ rotate: -45, scale: 0.65, opacity: 0 }}
                        animate={{ rotate: 0, scale: 1, opacity: 1 }}
                        exit={{ rotate: 45, scale: 0.65, opacity: 0 }}
                        transition={{ duration: 0.2 }}
                        className="inline-flex"
                      >
                        {theme === 'dark' ? (
                          <Sun className="h-4 w-4" />
                        ) : (
                          <Moon className="h-4 w-4" />
                        )}
                      </motion.span>
                    </AnimatePresence>
                  </Button>
                </TooltipTrigger>
                <TooltipContent>
                  {theme === 'dark' ? '切换柔纸浅色主题' : '切换电影暗房主题'}
                </TooltipContent>
              </Tooltip>

              <Tooltip>
                <TooltipTrigger asChild>
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon-sm"
                    onClick={() => setHelpOpen(true)}
                    aria-label="快捷键速查"
                    className="hidden rounded-full sm:inline-flex"
                  >
                    <HelpCircle className="h-4 w-4" />
                  </Button>
                </TooltipTrigger>
                <TooltipContent>快捷键速查 (?)</TooltipContent>
              </Tooltip>

              <Tooltip>
                <TooltipTrigger asChild>
                  <Button
                    type="button"
                    variant={!selectedManga && nav === 'settings' ? 'default' : 'ghost'}
                    size="icon-sm"
                    onClick={() => {
                      setSelectedManga(null)
                      setNav('settings')
                    }}
                    aria-label="设置"
                    className="rounded-full"
                  >
                    <Settings className="h-4 w-4" />
                  </Button>
                </TooltipTrigger>
                <TooltipContent>设置</TooltipContent>
              </Tooltip>
            </div>
          </div>
        </header>

        {/* 主视图区域：轻量弹性转场 */}
        <main className="pb-24">
          <AnimatePresence mode="wait" initial={false}>
            <motion.div
              key={viewKey}
              initial={{ opacity: 0, y: 6 }}
              animate={{ opacity: 1, y: 0 }}
              exit={{ opacity: 0, y: -4 }}
              transition={{ duration: 0.18, ease: [0.16, 1, 0.3, 1] }}
            >
              {selectedManga ? (
                <DetailPage
                  manga={selectedManga}
                  onBack={() => setSelectedManga(null)}
                  onSwitchManga={(m) => setSelectedManga(m)}
                  onOpenReader={(info, chapters, index, version) =>
                    setReaderState({ info, chapters, index, version })
                  }
                  onNotify={notify}
                  onOpenDrawer={() => setDrawerOpen(true)}
                />
              ) : nav === 'discover' ? (
                <DiscoverPage
                  sources={sources}
                  submittedQuery={submittedQuery}
                  onClearSearch={clearSearch}
                  onRefreshConfig={loadConfig}
                  onSelectManga={(m) => setSelectedManga(m)}
                  onQuickRead={async (m, list) => {
                    const signal = AbortSignal.any([startOpening(), list])
                    try {
                      const detail = await api.getMangaDetail(m.url, m.source, signal)
                      if (signal.aborted) return
                      if (!detail.info.media_disabled && detail.chapters?.length) {
                        setReaderState({ info: detail.info, chapters: detail.chapters, index: 0 })
                      } else {
                        setSelectedManga(m)
                      }
                    } catch {
                      if (!signal.aborted) setSelectedManga(m)
                    }
                  }}
                />
              ) : nav === 'catalog' || nav === 'jm' ? (
                <Suspense fallback={<p role="status" className="p-8 text-sm text-[var(--ink-2)]">正在打开{nav === 'jm' ? ' JM 专区' : '书库'}…</p>}>
                  {nav === 'catalog'
                    ? <CatalogPage onSelectManga={setSelectedManga} onNotify={notify} />
                    : <JMPage onSelectManga={setSelectedManga} onNotify={notify} />}
                </Suspense>
              ) : nav === 'library' ? (
                <LibraryPage
                  sources={sources}
                  onSelectManga={(m) => setSelectedManga(m)}
                  onNotify={notify}
                  onOpenDrawer={() => setDrawerOpen(true)}
                  onStatsChanged={loadStats}
                />
              ) : nav === 'history' ? (
                <HistoryPage
                  reading={readerState !== null}
                  onSelectManga={(m) => setSelectedManga(m)}
                  onContinueRead={async (entry) => {
                    const signal = startOpening()
                    try {
                      notify(`正在打开 ${entry.chapter_title}...`, 'info')
                      const detail = await api.getMangaDetail(entry.manga_url, entry.source, signal)
                      if (signal.aborted) return
                      if (detail.info.media_disabled) {
                        setSelectedManga(detail.info)
                        return
                      }
                      const target = resumeChapter(detail.chapters || [], entry)
                      if (target.chapters.length) {
                        if (target.index < 0) {
                          notify('无法唯一确定上次阅读的章节，请在目录中确认', 'info')
                          setSelectedManga(detail.info)
                          return
                        }
                        setReaderState({ info: detail.info, ...target, resume: true })
                      } else {
                        setSelectedManga({
                          title: entry.manga_title,
                          url: entry.manga_url,
                          cover: entry.cover,
                          genres: '',
                          source: entry.source,
                        })
                      }
                    } catch {
                      if (signal.aborted) return
                      setSelectedManga({
                        title: entry.manga_title,
                        url: entry.manga_url,
                        cover: entry.cover,
                        genres: '',
                        source: entry.source,
                      })
                    }
                  }}
                  onNotify={notify}
                />
              ) : nav === 'downloads' ? (
                <DownloadsPage
                  status={dlStatus}
                  stats={stats}
                  config={config}
                  onNotify={notify}
                  onGoDiscover={() => setNav('discover')}
                  onGoLibrary={() => setNav('library')}
                  onGoSettings={() => setNav('settings')}
                />
              ) : (
                <SettingsPage
                  config={config}
                  sources={sources.filter((source) => source.name !== 'JMComic')}
                  onConfigSaved={setConfig}
                  onNotify={notify}
                />
              )}
            </motion.div>
          </AnimatePresence>
        </main>

        {/* 移动端底部导航栏 */}
        <nav
          className="fixed inset-x-0 bottom-0 z-30 grid grid-cols-7 items-center border-t border-[var(--border)] bg-[var(--bg)]/94 px-1 py-2 backdrop-blur-xl lg:hidden"
          aria-label="移动端导航"
        >
          {[...primaryTabs, { id: 'settings' as NavPage, label: '设置' }].map((item) => {
            const active = !selectedManga && nav === item.id
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => {
                  setSelectedManga(null)
                  setNav(item.id)
                }}
                className={cn(
                  'relative min-h-10 min-w-0 rounded-lg px-0.5 py-1.5 text-xs font-semibold transition-colors',
                  active ? 'text-[var(--brand)]' : 'text-[var(--ink-2)]',
                )}
              >
                {item.label}
              </button>
            )
          })}
        </nav>

        <DownloadDrawer
          status={dlStatus}
          open={drawerOpen}
          onToggle={setDrawerOpen}
          onOpenFullPage={() => {
            setSelectedManga(null)
            setNav('downloads')
          }}
        />

        <CommandPalette
          open={cmdOpen}
          onOpenChange={setCmdOpen}
          searchHistory={config?.search_history || []}
          theme={theme}
          onSearch={handleQuickSearch}
          onNavigate={(p) => {
            setSelectedManga(null)
            setNav(p)
          }}
          onToggleTheme={handleToggleTheme}
          onOpenDrawer={() => setDrawerOpen(true)}
          onOpenHelp={() => setHelpOpen(true)}
        />

        <ShortcutHelpDialog open={helpOpen} onOpenChange={setHelpOpen} />

        {readerState && (
          <ReaderModal
            manga={readerState.info}
            chapters={readerState.chapters}
            initialIndex={readerState.index}
            version={readerState.version}
            resume={readerState.resume}
            onClose={() => setReaderState(null)}
            onDownloadChapter={async (ch) => {
              try {
                await api.startDownload({
                  title: readerState.info.title,
                  manga_url: readerState.info.url,
                  source: readerState.info.source,
                  chapters: [{ title: ch.title, url: ch.url }],
                })
                notify(`已加入服务器队列：${ch.title}`, 'success')
              } catch {
                notify('未能确认入队，请查看下载任务后重试', 'error')
              }
            }}
          />
        )}

        <Toaster theme={theme} />
      </div>
    </TooltipProvider>
  )
}
