import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { AnimatePresence, motion, useIsPresent } from 'framer-motion'
import type { BrowseSnapshot } from '@/api/browse'
import { BookOpen, ChevronLeft, ChevronRight, Filter, Search } from 'lucide-react'
import { api, proxyImgUrl } from '@/api/client'
import { SegmentedControl } from '@/components/dawmui/PhysicalPrimitives'
import { MangaCard, MangaCardSkeleton } from '@/components/MangaCard'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { PaginationBar } from '@/components/ui/pagination'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover'
import { Skeleton } from '@/components/ui/skeleton'
import { startTiming, useResultTiming, type LoadTiming } from '@/lib/userTiming'
import { cn } from '@/lib/utils'
import type { MangaCard as MangaCardType, SourceInfo } from '@/types'

function ReliableCover({
  cover,
  source,
  alt,
  className,
}: {
  cover?: string
  source?: string
  alt: string
  className?: string
}) {
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const [retry, setRetry] = useState(0)

  const base = cover ? proxyImgUrl(cover, source) : ''
  const src = base ? (retry > 0 ? `${base}&_r=${retry}` : base) : ''

  useEffect(() => {
    setLoaded(false)
    setFailed(false)
    setRetry(0)
  }, [base])

  if (!src || failed) {
    return (
      <div className="flex h-full w-full flex-col items-center justify-center gap-2 bg-gradient-to-br from-[var(--bg-subtle)] to-[var(--bg-elevated)] p-4 text-center text-[var(--ink-3)]">
        <BookOpen className="h-7 w-7 opacity-40" />
        <span className="line-clamp-2 text-xs">{alt}</span>
      </div>
    )
  }

  return (
    <>
      {!loaded && <Skeleton className="absolute inset-0 rounded-none" />}
      <img
        key={`${base}-${retry}`}
        src={src}
        alt={alt}
        loading="eager"
        decoding="async"
        onLoad={() => setLoaded(true)}
        onError={() => {
          if (retry < 2) {
            window.setTimeout(() => setRetry((r) => r + 1), retry === 0 ? 1100 : 2500)
          } else {
            setFailed(true)
          }
        }}
        className={cn(
          className,
          'transition-[transform,opacity] duration-500 ease-out',
          loaded ? 'opacity-100' : 'opacity-0',
        )}
      />
    </>
  )
}

interface Props {
  sources: SourceInfo[]
  submittedQuery: string
  onClearSearch: () => void
  onRefreshConfig: () => void
  onSelectManga: (manga: MangaCardType) => void
  onQuickRead: (manga: MangaCardType, list: AbortSignal) => void
}

export function DiscoverPage({
  sources,
  submittedQuery,
  onClearSearch,
  onRefreshConfig,
  onSelectManga,
  onQuickRead,
}: Props) {
  const [activeSource, setActiveSource] = useState('')
  const [feedMode, setFeedMode] = useState<'popular' | 'latest'>('popular')
  const [page, setPage] = useState(1)
  const activeList = useRef<AbortSignal | null>(null)
  const [batch, setBatch] = useState<BrowseSnapshot>()
  const [retry, setRetry] = useState(0)
  const [error, setError] = useState('')
  const present = useIsPresent()
  const items = batch?.items ?? []
  const loading = !items.length && !batch?.done && !error
  const [heroSlide, setHeroSlide] = useState(0)
  const [heroDir, setHeroDir] = useState(1)
  const [moreSourcesOpen, setMoreSourcesOpen] = useState(false)
  const rankRailRef = useRef<HTMLDivElement>(null)
  const [resultsTiming, setResultsTiming] = useState<LoadTiming>()

  useLayoutEffect(() => {
    if (!present) return
    const controller = new AbortController()
    activeList.current = controller.signal
    setBatch(undefined)
    setError('')
    setHeroSlide(0)
    return () => {
      controller.abort()
      activeList.current = null
    }
  }, [submittedQuery, activeSource, feedMode, page, retry, present])

  useEffect(() => {
    const signal = activeList.current
    if (!signal) return
    const timing = startTiming(submittedQuery ? 'search' : feedMode)
    setResultsTiming(timing)

    void api.browse({ q: submittedQuery, feed: feedMode, source: activeSource, page }, signal, (next) => {
      if (signal.aborted) return
      setBatch(next)
      if (next.done && submittedQuery) onRefreshConfig()
    }).catch(() => {
      if (!signal.aborted) setError('漫画源连接中断，请重试')
    })

    return () => timing?.cancel()
  }, [submittedQuery, activeSource, feedMode, page, retry, present])

  useResultTiming(
    resultsTiming && !loading && !error && items.some((item) => item.url?.trim()) ? resultsTiming : undefined,
  )

  const showShowcase = !submittedQuery && page === 1 && !loading && items.length >= 6
  const heroPool = items.slice(0, 9)
  const totalSlides = Math.max(1, Math.ceil(heroPool.length / 3))
  const safeSlide = heroSlide % totalSlides
  const visibleHero = heroPool.slice(safeSlide * 3, safeSlide * 3 + 3)
  const top10 = items.slice(0, 10)

  // Priority source pills: 前 4 个直出，其余自动收进 Popover，窄屏零换行拥挤
  const primarySources = sources.slice(0, 4)
  const overflowSources = sources.slice(4)
  const overflowActive = overflowSources.some((s) => s.name === activeSource)

  const stepHero = (dir: -1 | 1) => {
    setHeroDir(dir)
    setHeroSlide((s) => (s + dir + totalSlides) % totalSlides)
  }

  const scrollRank = (dir: -1 | 1) => {
    rankRailRef.current?.scrollBy({ left: dir * 680, behavior: 'smooth' })
  }

  return (
    <div className="mx-auto max-w-[1440px] space-y-10 px-4 pt-6 sm:px-8">
      {/* SECTION 1: 三联宽幕精选橱窗（带物理滑动切换与进度圆点） */}
      {showShowcase && (
        <section id="featured-screening" className="relative">
          <div className="overflow-hidden rounded-2xl">
            <AnimatePresence mode="wait" initial={false} custom={heroDir}>
              <motion.div
                key={`slide-${safeSlide}`}
                custom={heroDir}
                initial={{ opacity: 0, x: heroDir * 28 }}
                animate={{ opacity: 1, x: 0 }}
                exit={{ opacity: 0, x: -heroDir * 28 }}
                transition={{ duration: 0.28, ease: [0.16, 1, 0.3, 1] }}
                className="grid grid-cols-1 gap-4 md:grid-cols-3"
              >
                {visibleHero.map((m, idx) => {
                  const isFirst = idx === 0
                  return (
                    <motion.div
                      key={m.url}
                      whileHover={{ y: -2 }}
                      transition={{ type: 'spring', stiffness: 360, damping: 28 }}
                      onClick={() => onSelectManga(m)}
                      role="button"
                      tabIndex={0}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter' || e.key === ' ') {
                          e.preventDefault()
                          onSelectManga(m)
                        }
                      }}
                      className="group relative h-[320px] cursor-pointer overflow-hidden rounded-2xl bg-[var(--bg-subtle)] sm:h-[360px] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--brand)]"
                    >
                      <ReliableCover
                        cover={m.cover}
                        source={m.source}
                        alt={m.title}
                        className="h-full w-full object-cover object-top group-hover:scale-[1.045]"
                      />
                      <div className="pointer-events-none absolute inset-0 bg-gradient-to-t from-[#0f1115]/92 via-[#0f1115]/32 to-transparent" />
                      <div className="pointer-events-none absolute inset-0 rounded-2xl ring-1 ring-inset ring-white/12 transition-colors group-hover:ring-white/22" />

                      <div className="absolute inset-x-0 bottom-0 flex flex-col gap-2 p-5">
                        <div className="flex items-center gap-2">
                          <Badge className="font-mono text-[10px] tracking-wider">
                            {isFirst ? '今日精选' : '人气推荐'}
                          </Badge>
                          <span className="font-mono text-[11px] leading-none text-[#eef1f6]/80">
                            {m.source}
                          </span>
                        </div>

                        <h2 className="line-clamp-2 text-xl font-bold leading-snug tracking-[-0.02em] text-[#f8f9fb]">
                          {m.title}
                        </h2>

                        {m.genres && (
                          <p className="truncate text-xs text-[#eef1f6]/72">{m.genres}</p>
                        )}

                        {isFirst && (
                          <div className="pt-1.5">
                            <Button
                              type="button"
                              id="primary-read-cta"
                              size="sm"
                              onClick={(e) => {
                                e.stopPropagation()
                                if (activeList.current) onQuickRead(m, activeList.current)
                              }}
                              className="rounded-full bg-[#f8f9fb] px-4 text-[#14171d] shadow-md hover:bg-[var(--brand)] hover:text-[#f8f9fb]"
                            >
                              <BookOpen className="h-3.5 w-3.5" />
                              立即阅读
                            </Button>
                          </div>
                        )}
                      </div>
                    </motion.div>
                  )
                })}
              </motion.div>
            </AnimatePresence>
          </div>

          {totalSlides > 1 && (
            <>
              <Button
                type="button"
                variant="outline"
                size="icon"
                aria-label="上一组精选"
                onClick={() => stepHero(-1)}
                className="absolute -left-3.5 top-1/2 z-10 hidden h-9 w-9 -translate-y-1/2 rounded-full bg-[var(--surface)]/92 shadow-lg backdrop-blur-md md:inline-flex"
              >
                <ChevronLeft className="h-4 w-4" />
              </Button>
              <Button
                type="button"
                variant="outline"
                size="icon"
                aria-label="下一组精选"
                onClick={() => stepHero(1)}
                className="absolute -right-3.5 top-1/2 z-10 hidden h-9 w-9 -translate-y-1/2 rounded-full bg-[var(--surface)]/92 shadow-lg backdrop-blur-md md:inline-flex"
              >
                <ChevronRight className="h-4 w-4" />
              </Button>

              <div className="mt-3 flex items-center justify-center gap-1.5">
                {Array.from({ length: totalSlides }).map((_, idx) => {
                  const active = idx === safeSlide
                  return (
                    <button
                      key={idx}
                      type="button"
                      aria-label={`切换到第 ${idx + 1} 组精选`}
                      onClick={() => {
                        setHeroDir(idx > safeSlide ? 1 : -1)
                        setHeroSlide(idx)
                      }}
                      className={cn(
                        'h-1.5 rounded-full transition-all duration-300',
                        active
                          ? 'w-6 bg-[var(--brand)]'
                          : 'w-1.5 bg-[var(--border-strong)] hover:bg-[var(--ink-3)]',
                      )}
                    />
                  )
                })}
              </div>
            </>
          )}
        </section>
      )}

      {/* SECTION 2: Lezhin / Manta 实时飙升 TOP 10 横滑轨 */}
      {showShowcase && (
        <section className="space-y-4">
          <div className="flex items-center justify-between">
            <div className="flex items-center gap-2.5">
              <h2 className="text-lg font-bold tracking-[-0.02em] text-[var(--ink)]">
                实时飙升 TOP 10
              </h2>
              <span className="dk-status-pill text-[var(--ink-2)]">LIVE</span>
            </div>
            <div className="hidden items-center gap-1.5 sm:flex">
              <Button
                type="button"
                variant="outline"
                size="icon-sm"
                onClick={() => scrollRank(-1)}
                aria-label="向左滚动"
                className="rounded-full"
              >
                <ChevronLeft className="h-4 w-4" />
              </Button>
              <Button
                type="button"
                variant="outline"
                size="icon-sm"
                onClick={() => scrollRank(1)}
                aria-label="向右滚动"
                className="rounded-full"
              >
                <ChevronRight className="h-4 w-4" />
              </Button>
            </div>
          </div>

          <div className="relative">
            <div
              ref={rankRailRef}
              className="no-scrollbar flex snap-x snap-mandatory gap-4 overflow-x-auto pb-2"
            >
              {top10.map((m, idx) => (
                <motion.button
                  key={`top-${m.url}`}
                  type="button"
                  whileHover={{ y: -3 }}
                  transition={{ type: 'spring', stiffness: 420, damping: 28 }}
                  onClick={() => onSelectManga(m)}
                  className="group flex w-[160px] shrink-0 snap-start flex-col text-left sm:w-[176px] focus:outline-none"
                >
                  <div className="relative aspect-[3/4.2] w-full overflow-hidden rounded-xl bg-[var(--bg-subtle)] ring-1 ring-inset ring-[var(--border)] transition-shadow duration-300 group-hover:shadow-lg">
                    <ReliableCover
                      cover={m.cover}
                      source={m.source}
                      alt={m.title}
                      className="h-full w-full object-cover group-hover:scale-[1.045]"
                    />
                    <div className="pointer-events-none absolute inset-x-0 bottom-0 h-20 bg-gradient-to-t from-[#0f1115]/90 to-transparent" />
                    <span
                      className={cn(
                        'pointer-events-none absolute bottom-1.5 left-2.5 font-mono text-3xl font-black italic leading-none tabular-nums',
                        idx < 3 ? 'text-[var(--brand)]' : 'text-[#eef1f6]/92',
                      )}
                      style={{ textShadow: '0 2px 12px rgba(15,17,21,0.85)' }}
                    >
                      {idx + 1}
                    </span>
                  </div>
                  <div className="mt-2 px-0.5">
                    <div className="line-clamp-1 text-[13.5px] font-semibold text-[var(--ink)] transition-colors group-hover:text-[var(--brand)]">
                      {m.title}
                    </div>
                    <div className="mt-0.5 font-mono text-[10.5px] leading-none text-[var(--ink-3)]">
                      {m.source}
                    </div>
                  </div>
                </motion.button>
              ))}
            </div>
            {/* 右侧柔和渐隐提示可横滑 */}
            <div className="pointer-events-none absolute inset-y-0 right-0 hidden w-12 bg-gradient-to-l from-[var(--bg)] to-transparent sm:block" />
          </div>
        </section>
      )}

      {/* SECTION 3: Tappytoon / MANGA Plus 全源发现网格（去除通栏阻隔细线，胶囊式流畅切换） */}
      <section className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="flex items-center gap-4">
            {submittedQuery ? (
              <div className="flex items-center gap-3">
                <h2 className="text-lg font-bold text-[var(--ink)]">“{submittedQuery}”</h2>
                <span className="dk-status-pill text-[var(--ink-2)]">
                  {loading ? '搜索中...' : `${items.length} 部`}
                </span>
                <Button variant="link" size="sm" onClick={onClearSearch} className="h-auto p-0 text-xs">
                  返回发现
                </Button>
              </div>
            ) : (
              <SegmentedControl
                value={feedMode}
                onChange={(v) => {
                  setFeedMode(v)
                  setPage(1)
                }}
                options={[
                  { value: 'popular', label: '全部热门' },
                  { value: 'latest', label: '最新更新' },
                ]}
              />
            )}
          </div>

          {/* Priority Source Filter Bar（前 4 源直出 + 溢出 Popover，彻底消灭杂乱折行） */}
          <div className="flex flex-wrap items-center gap-1.5">
            <button
              type="button"
              onClick={() => {
                setActiveSource('')
                setPage(1)
              }}
              className={cn(
                'relative h-7 rounded-full px-3 text-xs font-medium transition-colors',
                activeSource === ''
                  ? 'text-[var(--bg)]'
                  : 'bg-[var(--surface)] text-[var(--ink-2)] border border-[var(--border)] hover:text-[var(--ink)]',
              )}
            >
              {activeSource === '' && (
                <motion.span
                  layoutId="source-pill-active"
                  transition={{ type: 'spring', stiffness: 460, damping: 32 }}
                  className="absolute inset-0 -z-0 rounded-full bg-[var(--ink)]"
                />
              )}
              <span className="relative z-10">全部源</span>
            </button>

            {primarySources.map((s) => {
              const active = activeSource === s.name
              return (
                <button
                  key={s.name}
                  type="button"
                  onClick={() => {
                    setActiveSource(s.name)
                    setPage(1)
                  }}
                  className={cn(
                    'relative h-7 rounded-full px-3 font-mono text-[11px] font-medium leading-none transition-colors',
                    active
                      ? 'text-[var(--bg)]'
                      : 'border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                  )}
                >
                  {active && (
                    <motion.span
                      layoutId="source-pill-active"
                      transition={{ type: 'spring', stiffness: 460, damping: 32 }}
                      className="absolute inset-0 -z-0 rounded-full bg-[var(--ink)]"
                    />
                  )}
                  <span className="relative z-10">{s.name}</span>
                </button>
              )
            })}

            {overflowSources.length > 0 && (
              <Popover open={moreSourcesOpen} onOpenChange={setMoreSourcesOpen}>
                <PopoverTrigger asChild>
                  <button
                    type="button"
                    className={cn(
                      'inline-flex h-7 items-center gap-1 rounded-full border px-2.5 font-mono text-[11px] font-medium leading-none transition',
                      overflowActive
                        ? 'border-transparent bg-[var(--ink)] text-[var(--bg)]'
                        : 'border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                    )}
                  >
                    <Filter className="h-3 w-3" />
                    {overflowActive ? activeSource : `+${overflowSources.length}`}
                  </button>
                </PopoverTrigger>
                <PopoverContent align="end" className="w-48 p-1.5">
                  <div className="px-2 py-1 text-[11px] font-medium text-muted-foreground">
                    更多漫画源
                  </div>
                  <div className="flex flex-col gap-0.5">
                    {overflowSources.map((s) => {
                      const active = activeSource === s.name
                      return (
                        <button
                          key={s.name}
                          type="button"
                          onClick={() => {
                            setActiveSource(s.name)
                            setPage(1)
                            setMoreSourcesOpen(false)
                          }}
                          className={cn(
                            'flex w-full items-center justify-between rounded-md px-2.5 py-1.5 font-mono text-xs transition',
                            active
                              ? 'bg-[var(--brand-soft)] font-semibold text-[var(--brand)]'
                              : 'text-foreground hover:bg-accent',
                          )}
                        >
                          <span>{s.name}</span>
                          {active && <span className="h-1.5 w-1.5 rounded-full bg-[var(--brand)]" />}
                        </button>
                      )
                    })}
                  </div>
                </PopoverContent>
              </Popover>
            )}
          </div>
        </div>

        {error || (batch?.done && batch.failed > 0) ? (
          <div role="status" className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[var(--border)] bg-[var(--surface)] px-4 py-2 text-sm text-[var(--ink-2)]">
            <span>{error || `${batch?.failed} 个来源暂时不可用`}{items.length > 0 && `，已保留 ${items.length} 部作品`}</span>
            <Button variant="outline" size="sm" onClick={() => setRetry((n) => n + 1)}>重新加载</Button>
          </div>
        ) : batch && !batch.done && (
          <p role="status" className="text-xs text-[var(--ink-2)] tabular-nums">
            {batch.local_count ? `书库命中 ${batch.local_count} 部 · 正在补搜` : '正在汇总来源'} · {batch.completed}/{batch.total}{items.length > 0 && '，可先打开已加载的作品'}
          </p>
        )}

        {loading ? (
          <div className="grid grid-cols-2 gap-x-4 gap-y-7 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
            {Array.from({ length: 18 }).map((_, i) => (
              <MangaCardSkeleton key={i} />
            ))}
          </div>
        ) : !items.length && (error || batch?.failed) ? null : items.length === 0 ? (
          <div className="flex h-72 flex-col items-center justify-center text-center">
            <Search className="mb-3 h-8 w-8 text-[var(--ink-3)] opacity-50" />
            <p className="text-sm font-semibold text-[var(--ink)]">未找到相关漫画</p>
            <p className="mt-1 text-xs text-[var(--ink-3)]">
              切换上方漫画源、更换关键词，或在设置页检查网络连通性
            </p>
          </div>
        ) : (
          <div className="grid grid-cols-2 gap-x-4 gap-y-7 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
            {items.map((manga, idx) => (
              <MangaCard
                key={`${manga.source}-${manga.url}`}
                manga={manga}
                eager={idx < 12}
                ribbon={
                  !submittedQuery && page === 1 && idx < 4
                    ? feedMode === 'latest'
                      ? 'UP'
                      : 'HOT'
                    : undefined
                }
                onClick={() => onSelectManga(manga)}
              />
            ))}
          </div>
        )}

        {!submittedQuery && (batch?.done || error) && items.length > 0 && (
          <PaginationBar
            page={page}
            hasNext={items.length >= 6}
            onPageChange={(nextPage) => {
              setPage(nextPage)
              window.scrollTo({ top: 0, behavior: 'smooth' })
            }}
          />
        )}
      </section>
    </div>
  )
}
