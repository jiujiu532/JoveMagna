import { useCallback, useEffect, useMemo, useRef, useState, type SetStateAction } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import {
  ArrowLeft,
  ArrowUp,
  ArrowUpDown,
  ChevronLeft,
  ChevronRight,
  Download,
  List,
  Maximize2,
  Minimize2,
  RefreshCw,
  Search,
  SlidersHorizontal,
  X,
} from 'lucide-react'
import { api, proxyImgUrl } from '@/api/client'
import {
  MagneticSlider,
  SegmentedControl,
  StretchSwitch,
} from '@/components/dawmui/PhysicalPrimitives'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover'
import { ScrollArea } from '@/components/ui/scroll-area'
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetHeader,
  SheetTitle,
} from '@/components/ui/sheet'
import { startTiming, type LoadTiming } from '@/lib/userTiming'
import { cn } from '@/lib/utils'
import { isManifest } from '@/progress/sync'
import { useReaderProgress } from '@/progress/useReaderProgress'
import type { Chapter, MangaInfo } from '@/types'

interface Props {
  manga: MangaInfo
  chapters: Chapter[]
  initialIndex: number
  version?: 'all' | 'translated' | 'raw'
  resume?: boolean
  onClose: () => void
  onDownloadChapter: (ch: Chapter) => void
}

type ReaderSurface = 'cinema' | 'night' | 'paper'
type PageGap = '0' | '8' | '16'

const WIDTH_STOPS = [580, 680, 780, 880, 1000, 1140, 1440]

const SURFACE_THEME: Record<
  ReaderSurface,
  { bg: string; pageBg: string; text: string; muted: string; label: string; dot: string }
> = {
  cinema: {
    bg: '#0c0e12',
    pageBg: '#12151b',
    text: '#e8eaef',
    muted: '#8f96a6',
    label: '影院暗幕',
    dot: '#0c0e12',
  },
  night: {
    bg: '#161920',
    pageBg: '#1c2029',
    text: '#e4e6ec',
    muted: '#949baa',
    label: '柔炭夜间',
    dot: '#1d222c',
  },
  paper: {
    bg: '#f2efe9',
    pageBg: '#eae6de',
    text: '#2a2d34',
    muted: '#6c707b',
    label: '暖纸护眼',
    dot: '#efeae0',
  },
}

/**
 * 单页漫画图片：带优雅骨架占位、失败自动静默重试 2 次与单页手动重载
 */
function ReaderPageImage({
  url,
  source,
  pageNum,
  eager,
  pageBg,
  brightness,
  registerRef,
  firstPageTiming,
  onFirstLoad,
}: {
  url: string
  source: string
  pageNum: number
  eager: boolean
  pageBg: string
  brightness: number
  registerRef: (el: HTMLDivElement | null) => void
  firstPageTiming?: LoadTiming
  onFirstLoad?: () => void
}) {
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const [retry, setRetry] = useState(0)

  const baseSrc = `${proxyImgUrl(url, source)}&reader=1`
  const src = retry > 0 ? `${baseSrc}&_r=${retry}` : baseSrc
  const retryTimer = useRef<number | undefined>(undefined)

  useEffect(() => {
    setLoaded(false)
    setFailed(false)
    setRetry(0)
    return () => window.clearTimeout(retryTimer.current)
  }, [baseSrc])

  const handleError = () => {
    if (retry < 2) {
      retryTimer.current = window.setTimeout(() => setRetry((r) => r + 1), retry === 0 ? 1000 : 2400)
    } else {
      // 自动重试计入原操作；最终失败后不把等待手动重载的时间算作首图耗时。
      firstPageTiming?.cancel()
      setFailed(true)
    }
  }

  return (
    <div
      ref={registerRef}
      data-loaded={loaded || undefined}
      className="relative w-full overflow-hidden"
      style={{ backgroundColor: pageBg }}
    >
      {!loaded && !failed && (
        <div className="flex min-h-[420px] w-full flex-col items-center justify-center gap-2 text-xs opacity-55">
          <div className="h-5 w-5 animate-spin rounded-full border-2 border-current border-t-transparent opacity-50" />
          <span className="tabular-nums">第 {pageNum} 页加载中</span>
        </div>
      )}

      {failed ? (
        <div
          onClick={(e) => {
            e.stopPropagation()
            setFailed(false)
            setLoaded(false)
            setRetry((r) => r + 1)
          }}
          className="flex min-h-[260px] w-full cursor-pointer flex-col items-center justify-center gap-2.5 px-4 py-10 text-center transition hover:opacity-90"
        >
          <span className="text-xs opacity-70">第 {pageNum} 页加载超时</span>
          <span className="inline-flex items-center gap-1.5 rounded-full border border-current/20 px-3 py-1 text-xs font-medium">
            <RefreshCw className="h-3 w-3" />
            点击重新加载本页
          </span>
        </div>
      ) : (
        <img
          key={`${baseSrc}-${retry}`}
          ref={loaded ? firstPageTiming?.imageRef : undefined}
          src={src}
          alt={`Page ${pageNum}`}
          loading={eager ? 'eager' : 'lazy'}
          fetchPriority={pageNum === 1 ? 'high' : 'auto'}
          decoding="async"
          onLoad={() => {
            setLoaded(true)
            onFirstLoad?.()
          }}
          onError={handleError}
          style={{ filter: brightness < 100 ? `brightness(${brightness}%)` : undefined }}
          className={cn(
            'block w-full select-none transition-opacity duration-300',
            loaded ? 'opacity-100' : 'h-0 opacity-0',
          )}
        />
      )}
    </div>
  )
}

export function ReaderModal(props: Props) {
  const { manga, chapters, initialIndex, version, resume } = props
  const key = JSON.stringify([manga.source, manga.url, version, chapters[initialIndex]?.url, resume])
  return <ReaderSession key={key} {...props} />
}

function ReaderSession({
  manga,
  chapters,
  initialIndex,
  version = 'all',
  resume = false,
  onClose,
  onDownloadChapter,
}: Props) {
  const [chIdx, setChIdx] = useState(initialIndex)
  const [images, setImages] = useState<string[]>([])
  const [manifest, setManifest] = useState('')
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState('')
  const [chromeVisible, setChromeVisible] = useState(true)
  const [currentPage, setCurrentPage] = useState(1)
  const [reloadSeed, setReloadSeed] = useState(0)
  const [firstPageTiming, setFirstPageTiming] = useState<LoadTiming>()
  const [firstLoaded, setFirstLoaded] = useState(false)
  const pendingSwitch = useRef<LoadTiming>(undefined)

  const changeChapter = useCallback((next: SetStateAction<number>) => {
    firstPageTiming?.cancel()
    pendingSwitch.current = startTiming('reader-switch')
    setFirstLoaded(false)
    setLoading(true)
    setChIdx(next)
  }, [firstPageTiming])

  // 阅读偏好（持久化至 localStorage）
  const [surface, setSurface] = useState<ReaderSurface>(() => {
    const saved = localStorage.getItem('jove_reader_surface') as ReaderSurface | null
    return saved && SURFACE_THEME[saved] ? saved : 'cinema'
  })
  const [readerWidth, setReaderWidth] = useState<number>(() => {
    const saved = Number(localStorage.getItem('jove_reader_width'))
    return WIDTH_STOPS.includes(saved) ? saved : 880
  })
  const [pageGap, setPageGap] = useState<PageGap>(() => {
    const saved = localStorage.getItem('jove_reader_gap') as PageGap | null
    return saved === '0' || saved === '8' || saved === '16' ? saved : '0'
  })
  const [brightness, setBrightness] = useState<number>(() => {
    const saved = Number(localStorage.getItem('jove_reader_brightness'))
    return saved >= 60 && saved <= 100 ? saved : 100
  })
  const [autoHideOnScroll, setAutoHideOnScroll] = useState<boolean>(() => {
    return localStorage.getItem('jove_reader_autohide') !== '0'
  })
  const [isFullscreen, setIsFullscreen] = useState(false)

  // 侧滑章节目录抽屉 & 阅读设置弹窗
  const [tocOpen, setTocOpen] = useState(false)
  const [settingsOpen, setSettingsOpen] = useState(false)
  const [tocQuery, setTocQuery] = useState('')
  const [tocDescending, setTocDescending] = useState(false)

  const containerRef = useRef<HTMLDivElement>(null)
  const scrollRef = useRef<HTMLDivElement>(null)
  const pageElsRef = useRef<(HTMLDivElement | null)[]>([])
  const lastScrollTopRef = useRef(0)
  const overlayClosedAtRef = useRef(0)

  const chapter = chapters[chIdx]
  const prevChapter = chIdx > 0 ? chapters[chIdx - 1] : null
  const nextChapter = chIdx < chapters.length - 1 ? chapters[chIdx + 1] : null
  const hasPrev = Boolean(prevChapter)
  const hasNext = Boolean(nextChapter)

  useEffect(() => {
    localStorage.setItem('jove_reader_surface', surface)
    localStorage.setItem('jove_reader_width', String(readerWidth))
    localStorage.setItem('jove_reader_gap', pageGap)
    localStorage.setItem('jove_reader_brightness', String(brightness))
    localStorage.setItem('jove_reader_autohide', autoHideOnScroll ? '1' : '0')
  }, [surface, readerWidth, pageGap, brightness, autoHideOnScroll])

  useEffect(() => {
    const onFsChange = () => setIsFullscreen(Boolean(document.fullscreenElement))
    document.addEventListener('fullscreenchange', onFsChange)
    return () => document.removeEventListener('fullscreenchange', onFsChange)
  }, [])

  const toggleFullscreen = async () => {
    try {
      if (!document.fullscreenElement) {
        await containerRef.current?.requestFullscreen()
      } else {
        await document.exitFullscreen()
      }
    } catch {
      // ignore fullscreen errors
    }
  }

  useEffect(() => {
    if (!chapter) return
    const controller = new AbortController()
    const { signal } = controller
    // 首次打开从请求开始；切章从导航动作开始，手动重载失败章节不算新的打开或切章。
    const timing = pendingSwitch.current ?? (reloadSeed === 0 ? startTiming('reader-open') : undefined)
    pendingSwitch.current = undefined
    setLoading(true)
    setError('')
    setImages([])
    setManifest('')
    setFirstLoaded(false)
    setCurrentPage(1)
    pageElsRef.current = []
    lastScrollTopRef.current = 0
    scrollRef.current?.scrollTo({ top: 0 })

    api.getChapterImages(chapter.url, manga.source, signal)
      .then(({ images, manifest }) => {
        if (signal.aborted) return
        if (!images?.length || images.some((url) => !url?.trim())) throw new Error()
        setImages(images)
        setManifest(isManifest(manifest) ? manifest : '')
        setFirstPageTiming(timing)
        setLoading(false)
      })
      .catch(() => {
        if (signal.aborted) return
        setError('未能获取完整的章节图片列表，请重试')
        setLoading(false)
      })

    return () => {
      controller.abort()
      timing?.cancel()
    }
  }, [chapter?.url, chIdx, manga.source, reloadSeed])

  const { switchChapter, jumpToPage, notice, finish } = useReaderProgress({
    manga, chapters, index: chIdx, version, resume, firstLoaded, manifest,
    total: loading ? 0 : images.length,
    scrollRef, pagesRef: pageElsRef, setPage: setCurrentPage, changeChapter,
  })
  const closeReader = useCallback(() => {
    finish()
    onClose()
  }, [finish, onClose])

  const nearEnd = firstLoaded && images.length - currentPage <= 3
  useEffect(() => {
    if (!nearEnd || !nextChapter) return
    const controller = new AbortController()
    const { signal } = controller
    void api.getChapterImages(nextChapter.url, manga.source, signal).then(({ images }) => {
      if (!signal.aborted && images?.length) return api.prefetchImages(images.slice(0, 2), manga.source, signal)
    }).catch(() => {})
    return () => controller.abort()
  }, [nearEnd, nextChapter?.url, manga.source])

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const tag = (e.target as HTMLElement | null)?.tagName
      if (tag === 'INPUT' || tag === 'TEXTAREA') return
      if (e.key === 'Escape') {
        if (e.defaultPrevented || Date.now() - overlayClosedAtRef.current < 180) return
        if (settingsOpen) {
          overlayClosedAtRef.current = Date.now()
          setSettingsOpen(false)
        } else if (tocOpen) {
          overlayClosedAtRef.current = Date.now()
          setTocOpen(false)
        } else {
          closeReader()
        }
      }
      if (e.defaultPrevented) return
      if (e.key === 'ArrowLeft' && hasPrev) switchChapter((i) => i - 1)
      if (e.key === 'ArrowRight' && hasNext) switchChapter((i) => i + 1)
      if (e.key === '+' || e.key === '=') {
        setReaderWidth((w) => {
          const i = WIDTH_STOPS.indexOf(w)
          return WIDTH_STOPS[Math.min(WIDTH_STOPS.length - 1, (i < 0 ? 3 : i) + 1)]
        })
      }
      if (e.key === '-') {
        setReaderWidth((w) => {
          const i = WIDTH_STOPS.indexOf(w)
          return WIDTH_STOPS[Math.max(0, (i < 0 ? 3 : i) - 1)]
        })
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [hasPrev, hasNext, closeReader, tocOpen, settingsOpen, switchChapter])

  const handleScroll = () => {
    const el = scrollRef.current
    if (!el) return

    // 向下滚动超过阈值自动收起悬浮栏，沉浸看漫；滑到顶部或底部自动唤出
    const st = el.scrollTop
    const nearBottom = st + el.clientHeight >= el.scrollHeight - 120
    if (autoHideOnScroll) {
      if (st < 40 || nearBottom) {
        setChromeVisible(true)
      } else if (st - lastScrollTopRef.current > 28) {
        setChromeVisible(false)
      }
    }
    lastScrollTopRef.current = st
  }

  const filteredToc = useMemo(() => {
    const q = tocQuery.trim().toLowerCase()
    const indexed = chapters.map((ch, idx) => ({ ch, idx }))
    const ordered = tocDescending ? [...indexed].reverse() : indexed
    if (!q) return ordered
    return ordered.filter(({ ch }) => ch.title.toLowerCase().includes(q))
  }, [chapters, tocQuery, tocDescending])

  const themeStyle = SURFACE_THEME[surface]
  const readPct = images.length > 0 ? Math.round((currentPage / images.length) * 100) : 0
  const coverUrl = manga.cover ? proxyImgUrl(manga.cover, manga.source) : ''

  return (
    <motion.div
      ref={containerRef}
      initial={{ opacity: 0 }}
      animate={{ opacity: 1 }}
      exit={{ opacity: 0 }}
      transition={{ duration: 0.2 }}
      style={{ backgroundColor: themeStyle.bg, color: themeStyle.text }}
      className="fixed inset-0 z-50 flex flex-col transition-colors duration-300"
    >
      {/* 极细顶部阅读进度线（常驻，仅 2px，不挡视线） */}
      <div className="pointer-events-none fixed inset-x-0 top-0 z-40 h-[2px] bg-transparent">
        <div
          className="h-full bg-[var(--brand)] transition-[width] duration-200 ease-out"
          style={{ width: `${readPct}%` }}
        />
      </div>

      {/* 顶部无边框渐隐悬浮栏（彻底告别笨重通栏黑条） */}
      <motion.header
        animate={{ y: chromeVisible ? 0 : '-110%', opacity: chromeVisible ? 1 : 0 }}
        transition={{ type: 'spring', stiffness: 420, damping: 36 }}
        className="pointer-events-none fixed inset-x-0 top-0 z-30 bg-gradient-to-b from-[#0b0d12]/80 via-[#0b0d12]/40 to-transparent px-4 pb-6 pt-3.5 sm:px-6"
      >
        <div className="pointer-events-auto mx-auto flex max-w-[1440px] items-center justify-between gap-3">
          {/* 左：悬浮玻璃返回与剧目胶囊 */}
          <div className="flex min-w-0 items-center gap-2.5 rounded-full border border-white/10 bg-[#14171d]/82 py-1.5 pl-1.5 pr-4 text-[#eef1f6] shadow-lg backdrop-blur-xl">
            <button
              type="button"
              onClick={closeReader}
              title="返回详情 (Esc)"
              className="flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-white/[0.08] text-[#eef1f6] transition hover:bg-[var(--brand)]"
            >
              <ArrowLeft className="h-4 w-4" />
            </button>
            <div className="min-w-0">
              <div className="flex items-center gap-2">
                <span className="truncate text-xs font-semibold text-[#f5f6f8]">
                  {chapter?.title || '-'}
                </span>
                <span className="hidden text-[11px] text-[#9aa1b0] sm:inline">·</span>
                <span className="hidden max-w-[260px] truncate text-[11px] text-[#9aa1b0] sm:inline">
                  {manga.title}
                </span>
              </div>
            </div>
          </div>

          {/* 右：紧凑玻璃功能胶囊 */}
          <div className="flex shrink-0 items-center gap-1.5 rounded-full border border-white/10 bg-[#14171d]/82 p-1 text-[#eef1f6] shadow-lg backdrop-blur-xl">
            <button
              type="button"
              onClick={() => setTocOpen(true)}
              className="inline-flex h-7.5 items-center gap-1.5 rounded-full px-3 text-xs font-medium text-[#d5d9e2] transition hover:bg-white/10 hover:text-white"
              title="章节目录"
            >
              <List className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">目录</span>
              <span className="text-[10.5px] opacity-65 tabular-nums">
                {chIdx + 1}/{chapters.length}
              </span>
            </button>

            {/* 阅读偏好 Popover */}
            <Popover
              open={settingsOpen}
              onOpenChange={(open) => {
                if (!open) overlayClosedAtRef.current = Date.now()
                setSettingsOpen(open)
              }}
            >
              <PopoverTrigger asChild>
                <button
                  type="button"
                  className="inline-flex h-7.5 items-center gap-1.5 rounded-full px-3 text-xs font-medium text-[#d5d9e2] transition hover:bg-white/10 hover:text-white"
                  title="阅读设置"
                >
                  <SlidersHorizontal className="h-3.5 w-3.5" />
                  <span className="hidden sm:inline">设置</span>
                </button>
              </PopoverTrigger>
              <PopoverContent
                align="end"
                sideOffset={10}
                onOpenAutoFocus={(e) => e.preventDefault()}
                className="dark w-[300px] space-y-4 border-white/12 bg-[#161920]/96 p-4 text-[#e4e6ec] shadow-2xl backdrop-blur-xl"
              >
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-[#eef1f6]">阅读偏好</span>
                  <span className="text-[10.5px] text-[#8f96a6]">自动记忆</span>
                </div>

                {/* 背景氛围 */}
                <div className="space-y-1.5">
                  <div className="text-[11px] text-[#9aa1b0]">阅读背景</div>
                  <div className="grid grid-cols-3 gap-1.5">
                    {(Object.keys(SURFACE_THEME) as ReaderSurface[]).map((key) => {
                      const item = SURFACE_THEME[key]
                      const active = surface === key
                      return (
                        <button
                          key={key}
                          type="button"
                          onClick={() => setSurface(key)}
                          className={cn(
                            'flex items-center justify-center gap-1.5 rounded-lg border py-1.5 text-[11px] font-medium transition',
                            active
                              ? 'border-[var(--brand)] bg-[var(--brand-soft)] text-[#eef1f6]'
                              : 'border-white/10 bg-white/[0.03] text-[#9aa1b0] hover:border-white/20 hover:text-[#eef1f6]',
                          )}
                        >
                          <span
                            className="h-2.5 w-2.5 rounded-full border border-white/25"
                            style={{ backgroundColor: item.dot }}
                          />
                          {item.label}
                        </button>
                      )
                    })}
                  </div>
                </div>

                {/* 画幅宽度磁吸滑块 */}
                <MagneticSlider
                  compact
                  label="画幅宽度"
                  ariaLabel="画幅宽度"
                  value={readerWidth}
                  defaultValue={880}
                  stops={WIDTH_STOPS}
                  unit="px"
                  onChange={setReaderWidth}
                />

                {/* 画面亮度 */}
                <MagneticSlider
                  compact
                  label="画面亮度"
                  ariaLabel="画面亮度"
                  value={brightness}
                  defaultValue={100}
                  stops={[65, 75, 85, 92, 100]}
                  unit="%"
                  onChange={setBrightness}
                />

                {/* 页面间距 */}
                <div className="flex items-center justify-between gap-2">
                  <span className="text-xs text-[#d5d9e2]">页面间距</span>
                  <SegmentedControl
                    size="sm"
                    value={pageGap}
                    onChange={setPageGap}
                    options={[
                      { value: '0', label: '无缝' },
                      { value: '8', label: '微距' },
                      { value: '16', label: '宽松' },
                    ]}
                  />
                </div>

                {/* 滚动自动收起工具栏 */}
                <div className="flex items-center justify-between gap-2 border-t border-white/8 pt-3">
                  <span className="text-xs text-[#d5d9e2]">滚动自动隐藏工具栏</span>
                  <StretchSwitch
                    checked={autoHideOnScroll}
                    onCheckedChange={setAutoHideOnScroll}
                    ariaLabel="滚动自动隐藏工具栏"
                  />
                </div>
              </PopoverContent>
            </Popover>

            {chapter && (
              <button
                type="button"
                onClick={() => onDownloadChapter(chapter)}
                className="inline-flex h-7.5 items-center gap-1.5 rounded-full px-3 text-xs font-medium text-[#d5d9e2] transition hover:bg-white/10 hover:text-white"
                title="下载本章到本机"
              >
                <Download className="h-3.5 w-3.5 text-[#38c982]" />
                <span className="hidden md:inline">下载本章</span>
              </button>
            )}

            <button
              type="button"
              onClick={toggleFullscreen}
              className="flex h-7.5 w-7.5 items-center justify-center rounded-full text-[#d5d9e2] transition hover:bg-white/10 hover:text-white"
              title={isFullscreen ? '退出全屏' : '全屏阅读'}
            >
              {isFullscreen ? (
                <Minimize2 className="h-3.5 w-3.5" />
              ) : (
                <Maximize2 className="h-3.5 w-3.5" />
              )}
            </button>
          </div>
        </div>
      </motion.header>

      {/* 无缝条漫主滚动画布 */}
      <div
        ref={scrollRef}
        tabIndex={0}
        role="region"
        aria-label="漫画正文"
        onScroll={handleScroll}
        onClick={() => setChromeVisible((v) => !v)}
        className="flex-1 overflow-y-auto"
      >
        {loading ? (
          /* 高质感加载舞台：封面微羽化卡片 + 进度脉动，告别空黑屏孤零零转圈 */
          <div className="flex min-h-screen flex-col items-center justify-center px-6 py-20">
            <div className="flex w-full max-w-sm flex-col items-center rounded-2xl border border-current/10 bg-current/[0.03] p-6 text-center backdrop-blur-md">
              {coverUrl && (
                <div className="mb-4 h-32 w-24 overflow-hidden rounded-xl shadow-xl ring-1 ring-white/15">
                  <img src={coverUrl} alt={manga.title} className="h-full w-full object-cover" />
                </div>
              )}
              <div className="text-xs opacity-60">{manga.title}</div>
              <div className="mt-1 text-base font-semibold">{chapter?.title || '加载章节'}</div>
              <div className="mt-4 h-1 w-44 overflow-hidden rounded-full bg-current/10">
                <motion.div
                  initial={{ x: '-100%' }}
                  animate={{ x: '220%' }}
                  transition={{ repeat: Infinity, duration: 1.15, ease: 'easeInOut' }}
                  className="h-full w-1/2 rounded-full bg-[var(--brand)]"
                />
              </div>
              <p className="mt-2.5 text-[11.5px] opacity-55">HTTP/2 多路预取章节图片中...</p>
            </div>
          </div>
        ) : error ? (
          <div className="flex min-h-screen flex-col items-center justify-center gap-3 px-6">
            <div className="max-w-sm rounded-2xl border border-[var(--err)]/25 bg-[var(--err)]/10 p-6 text-center">
              <p className="text-sm font-medium text-[var(--err)]">{error}</p>
              <Button
                type="button"
                variant="secondary"
                size="sm"
                className="mt-4"
                onClick={(e) => {
                  e.stopPropagation()
                  setReloadSeed((s) => s + 1)
                }}
              >
                <RefreshCw className="h-3.5 w-3.5" />
                重新加载本章
              </Button>
            </div>
          </div>
        ) : images.length === 0 ? (
          <div className="flex min-h-screen items-center justify-center text-sm opacity-60">
            本章节暂无可显示图片
          </div>
        ) : (
          <div
            className="mx-auto flex flex-col items-center pt-16 pb-28 transition-[max-width] duration-200 ease-out"
            style={{
              maxWidth: readerWidth >= 1440 ? '100%' : `${readerWidth}px`,
              gap: `${Number(pageGap)}px`,
            }}
          >
            {images.map((imgUrl, idx) => (
              <ReaderPageImage
                key={`${chIdx}-${idx}`}
                url={imgUrl}
                source={manga.source}
                pageNum={idx + 1}
                eager={idx === 0 || (firstLoaded && idx === 1)}
                onFirstLoad={idx === 0 ? () => setFirstLoaded(true) : undefined}
                pageBg={themeStyle.pageBg}
                brightness={brightness}
                firstPageTiming={idx === 0 ? firstPageTiming : undefined}
                registerRef={(el) => {
                  pageElsRef.current[idx] = el
                }}
              />
            ))}

            {/* 章节结尾衔接预告卡 */}
            <div
              className="mx-4 mt-12 flex w-full max-w-lg flex-col items-center rounded-2xl border border-current/10 bg-current/[0.04] p-6 text-center"
              onClick={(e) => e.stopPropagation()}
            >
              <span className="text-[11px] uppercase tracking-wider opacity-55">
                本章已读完 · 共 {images.length} 页
              </span>
              <h3 className="mt-1.5 text-base font-semibold">{chapter?.title}</h3>
              {nextChapter && (
                <p className="mt-1 text-xs opacity-65">下一话：{nextChapter.title}</p>
              )}

              <div className="mt-5 flex w-full items-center gap-2.5">
                <Button
                  type="button"
                  variant="secondary"
                  disabled={!hasPrev}
                  onClick={() => switchChapter((i) => i - 1)}
                  className="flex-1"
                >
                  <ChevronLeft className="h-4 w-4" />
                  上一章
                </Button>
                <Button
                  type="button"
                  disabled={!hasNext}
                  onClick={() => switchChapter((i) => i + 1)}
                  className="flex-[1.4]"
                >
                  {hasNext ? '进入下一章' : '已是最新章'}
                  {hasNext && <ChevronRight className="h-4 w-4" />}
                </Button>
              </div>

              <button
                type="button"
                onClick={() => jumpToPage(1)}
                className="mt-3 inline-flex items-center gap-1 text-xs opacity-55 transition hover:opacity-100"
              >
                <ArrowUp className="h-3 w-3" />
                回到本章顶部
              </button>
            </div>
          </div>
        )}
      </div>

      {notice}

      {/* 工具栏收起时的右下角极轻盈页码浮标（不挡漫画，随时掌握进度） */}
      <AnimatePresence>
        {!chromeVisible && images.length > 0 && (
          <motion.button
            type="button"
            initial={{ opacity: 0, y: 8 }}
            animate={{ opacity: 1, y: 0 }}
            exit={{ opacity: 0, y: 8 }}
            transition={{ duration: 0.18 }}
            onClick={() => setChromeVisible(true)}
            className="fixed bottom-4 right-4 z-30 rounded-full border border-white/10 bg-[#14171d]/76 px-3 py-1 text-[11px] font-medium text-[#e4e6ec] tabular-nums shadow-md backdrop-blur-md transition hover:bg-[#14171d]"
          >
            {currentPage} / {images.length}
          </motion.button>
        )}
      </AnimatePresence>

      {/* 底部居中「悬浮岛屿控制坞」（告别笨重 100% 通栏黑底条！） */}
      <motion.div
        animate={{ y: chromeVisible ? 0 : 96, opacity: chromeVisible ? 1 : 0 }}
        transition={{ type: 'spring', stiffness: 420, damping: 34 }}
        onClick={(e) => e.stopPropagation()}
        className="pointer-events-none fixed inset-x-0 bottom-4 z-30 flex justify-center px-4"
      >
        <div className="pointer-events-auto flex w-full max-w-[580px] items-center gap-2 rounded-full border border-white/12 bg-[#14171d]/88 p-1.5 text-[#eef1f6] shadow-[0_18px_48px_rgba(0,0,0,0.55)] backdrop-blur-2xl">
          <button
            type="button"
            disabled={!hasPrev}
            onClick={() => switchChapter((i) => i - 1)}
            aria-label="上一章"
            className="inline-flex h-8 shrink-0 items-center gap-1 rounded-full px-3 text-xs font-medium text-[#d5d9e2] transition hover:bg-white/10 hover:text-white disabled:pointer-events-none disabled:opacity-30"
          >
            <ChevronLeft className="h-4 w-4" />
            <span className="hidden sm:inline">上一章</span>
          </button>

          {/* 交互式进度滑轨：点击或拖动瞬间跳到任意页 */}
          <div className="flex flex-1 items-center gap-2.5 px-1">
            <span className="w-8 text-right text-[11px] font-medium text-[#eef1f6] tabular-nums">
              {images.length > 0 ? currentPage : '-'}
            </span>
            <div
              role="slider"
              aria-label="阅读页码进度"
              aria-valuemin={1}
              aria-valuemax={Math.max(1, images.length)}
              aria-valuenow={currentPage}
              tabIndex={0}
              onKeyDown={(e) => {
                const pages: Record<string, number> = {
                  ArrowLeft: currentPage - 1, ArrowDown: currentPage - 1,
                  ArrowRight: currentPage + 1, ArrowUp: currentPage + 1,
                  Home: 1, End: images.length,
                }
                if (!Object.hasOwn(pages, e.key)) return
                e.preventDefault()
                jumpToPage(pages[e.key])
              }}
              onClick={(e) => {
                if (images.length <= 1) return
                const rect = e.currentTarget.getBoundingClientRect()
                const ratio = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width))
                jumpToPage(Math.round(ratio * (images.length - 1)) + 1)
              }}
              className="group relative flex h-6 flex-1 cursor-pointer items-center"
            >
              <div className="h-1 w-full overflow-hidden rounded-full bg-white/14">
                <div
                  className="h-full rounded-full bg-[var(--brand)] transition-[width] duration-150"
                  style={{ width: `${readPct}%` }}
                />
              </div>
              <div
                className="absolute top-1/2 h-3 w-3 -translate-x-1/2 -translate-y-1/2 rounded-full border-2 border-[var(--brand)] bg-[#f8f9fb] shadow-sm transition-transform group-hover:scale-125"
                style={{ left: `${readPct}%` }}
              />
            </div>
            <span className="w-8 text-[11px] text-[#8f96a6] tabular-nums">
              {images.length > 0 ? images.length : '-'}
            </span>
          </div>

          <button
            type="button"
            disabled={!hasNext}
            onClick={() => switchChapter((i) => i + 1)}
            aria-label="下一章"
            className="inline-flex h-8 shrink-0 items-center gap-1 rounded-full bg-[var(--brand)] px-3.5 text-xs font-semibold text-[#fbfbf9] shadow-xs transition hover:bg-[var(--brand-hover)] disabled:pointer-events-none disabled:opacity-35"
          >
            <span className="hidden sm:inline">下一章</span>
            <ChevronRight className="h-4 w-4" />
          </button>
        </div>
      </motion.div>

      {/* 右侧滑出可搜索「章节目录抽屉」（支持数千话秒搜直达，彻底替代原生下拉框） */}
      <Sheet
        open={tocOpen}
        onOpenChange={(open) => {
          if (!open) overlayClosedAtRef.current = Date.now()
          setTocOpen(open)
        }}
      >
        <SheetContent
          side="right"
          className="dark border-white/10 bg-[#14171d] p-0 text-[#e4e6ec] sm:max-w-sm"
        >
          <SheetHeader className="border-white/10 pr-12">
            <SheetTitle className="text-[#eef1f6]">章节目录</SheetTitle>
            <SheetDescription className="text-[#9aa1b0]">
              {manga.title} · 共 {chapters.length} 话
            </SheetDescription>
          </SheetHeader>

          <div className="flex items-center gap-2 border-b border-white/8 px-4 py-2.5">
            <div className="relative flex-1">
              <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[#6c7384]" />
              <Input
                value={tocQuery}
                onChange={(e) => setTocQuery(e.target.value)}
                placeholder="搜索章节号或标题..."
                className="h-8 border-white/10 bg-[#1b1f27] pl-8 pr-7 text-xs text-[#eef1f6]"
              />
              {tocQuery && (
                <button
                  type="button"
                  onClick={() => setTocQuery('')}
                  className="absolute right-2 top-1/2 -translate-y-1/2 text-[#6c7384] hover:text-[#eef1f6]"
                >
                  <X className="h-3 w-3" />
                </button>
              )}
            </div>
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="h-8 border-white/12 bg-[#1b1f27] px-2.5 text-xs text-[#d5d9e2] hover:bg-[#232833]"
              onClick={() => setTocDescending((d) => !d)}
            >
              <ArrowUpDown className="h-3.5 w-3.5 text-[var(--brand)]" />
              {tocDescending ? '倒序' : '正序'}
            </Button>
          </div>

          <ScrollArea className="flex-1 px-2 py-2">
            <div className="space-y-0.5">
              {filteredToc.map(({ ch, idx }) => {
                const active = idx === chIdx
                return (
                  <button
                    key={ch.url}
                    type="button"
                    onClick={() => {
                      if (!active) switchChapter(idx)
                      setTocOpen(false)
                    }}
                    className={cn(
                      'flex w-full items-center justify-between gap-2 rounded-lg px-3 py-2 text-left text-xs transition',
                      active
                        ? 'bg-[var(--brand-soft)] font-semibold text-[var(--brand)]'
                        : 'text-[#d5d9e2] hover:bg-white/[0.06] hover:text-white',
                    )}
                  >
                    <span className="truncate">{ch.title}</span>
                    {active ? (
                      <span className="shrink-0 rounded bg-[var(--brand)] px-1.5 py-0.5 text-[10px] text-white">
                        阅读中
                      </span>
                    ) : (
                      <span className="shrink-0 text-[10.5px] text-[#6c7384] tabular-nums">
                        #{idx + 1}
                      </span>
                    )}
                  </button>
                )
              })}
              {filteredToc.length === 0 && (
                <div className="py-12 text-center text-xs text-[#6c7384]">未找到匹配章节</div>
              )}
            </div>
          </ScrollArea>
        </SheetContent>
      </Sheet>
    </motion.div>
  )
}
