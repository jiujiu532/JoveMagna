import { useEffect, useMemo, useState } from 'react'
import { motion } from 'framer-motion'
import { BookOpen, Clock, Play, Search, Trash2, X } from 'lucide-react'
import { api, proxyImgUrl } from '@/api/client'
import { FlipDangerButton } from '@/components/dawmui/PhysicalPrimitives'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Progress } from '@/components/ui/progress'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import { Skeleton } from '@/components/ui/skeleton'
import { cn } from '@/lib/utils'
import type { MangaCard as MangaCardType, ReadingLogEntry } from '@/types'

interface Props {
  reading: boolean
  onSelectManga: (manga: MangaCardType) => void
  onContinueRead: (entry: ReadingLogEntry) => void
  onNotify: (msg: string, type?: 'info' | 'success' | 'error') => void
}

type TimeBucket = 'all' | '今天' | '近 7 天' | '更早'

function HistoryCover({
  cover,
  source,
  title,
  className,
  eager = false,
}: {
  cover?: string
  source?: string
  title: string
  className?: string
  eager?: boolean
}) {
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const src = cover ? proxyImgUrl(cover, source) : ''

  useEffect(() => {
    setLoaded(false)
    setFailed(false)
  }, [src])

  return (
    <div className={cn('relative overflow-hidden bg-[var(--bg-subtle)]', className)}>
      {src && !failed ? (
        <>
          {!loaded && <Skeleton className="absolute inset-0 rounded-none" />}
          <img
            src={src}
            alt={title}
            loading={eager ? 'eager' : 'lazy'}
            decoding="async"
            onLoad={() => setLoaded(true)}
            onError={() => setFailed(true)}
            className={cn(
              'h-full w-full object-cover transition-[transform,opacity] duration-500 ease-out group-hover:scale-[1.04]',
              loaded ? 'opacity-100' : 'opacity-0',
            )}
          />
        </>
      ) : (
        <div className="flex h-full w-full flex-col items-center justify-center gap-1 bg-gradient-to-br from-[var(--bg-subtle)] to-[var(--bg-elevated)] p-2 text-center text-[var(--ink-3)]">
          <BookOpen className="h-4 w-4 opacity-45" />
          <span className="line-clamp-2 text-[10px] leading-snug opacity-80">{title}</span>
        </div>
      )}
    </div>
  )
}

function classifyTimeBucket(timeStr: string): '今天' | '近 7 天' | '更早' {
  const parsed = new Date(timeStr.replace(' ', 'T'))
  if (Number.isNaN(parsed.getTime())) return '更早'
  const now = new Date()
  const diffMs = now.getTime() - parsed.getTime()
  const sameDay =
    now.getFullYear() === parsed.getFullYear() &&
    now.getMonth() === parsed.getMonth() &&
    now.getDate() === parsed.getDate()
  if (sameDay) return '今天'
  if (diffMs >= 0 && diffMs < 7 * 24 * 3600 * 1000) return '近 7 天'
  return '更早'
}

export function HistoryPage({ reading, onSelectManga, onContinueRead, onNotify }: Props) {
  const [history, setHistory] = useState<ReadingLogEntry[]>([])
  const [loading, setLoading] = useState(true)
  const [query, setQuery] = useState('')
  const [sourceFilter, setSourceFilter] = useState('all')
  const [timeFilter, setTimeFilter] = useState<TimeBucket>('all')

  useEffect(() => {
    if (reading) return
    let generation = 0
    const reload = () => {
      const current = ++generation
      setLoading(true)
      api.getReadingHistory()
        .then((res) => { if (current === generation) setHistory(res || []) })
        .catch(() => { if (current === generation) onNotify('历史暂未刷新，请稍后重试', 'error') })
        .finally(() => { if (current === generation) setLoading(false) })
    }
    reload()
    window.addEventListener('jove:history-updated', reload)
    return () => {
      generation++
      window.removeEventListener('jove:history-updated', reload)
    }
  }, [reading])

  const sourceOptions = useMemo(() => {
    return Array.from(new Set(history.map((h) => h.source).filter(Boolean)))
  }, [history])

  const filteredHistory = useMemo(() => {
    const q = query.trim().toLowerCase()
    return history.filter((h) => {
      if (sourceFilter !== 'all' && h.source !== sourceFilter) return false
      if (timeFilter !== 'all' && classifyTimeBucket(h.time) !== timeFilter) return false
      if (!q) return true
      return (
        h.manga_title.toLowerCase().includes(q) ||
        h.chapter_title.toLowerCase().includes(q) ||
        h.source.toLowerCase().includes(q)
      )
    })
  }, [history, query, sourceFilter, timeFilter])

  const hasFilter = Boolean(query.trim()) || sourceFilter !== 'all' || timeFilter !== 'all'
  const latestReading = !hasFilter && filteredHistory.length > 0 ? filteredHistory[0] : null

  const groupedHistory = useMemo(() => {
    const order: ('今天' | '近 7 天' | '更早')[] = ['今天', '近 7 天', '更早']
    const buckets: Record<string, ReadingLogEntry[]> = { 今天: [], '近 7 天': [], 更早: [] }
    const list = latestReading ? filteredHistory.slice(1) : filteredHistory
    for (const h of list) {
      buckets[classifyTimeBucket(h.time)].push(h)
    }
    return order.filter((k) => buckets[k].length > 0).map((k) => ({ label: k, items: buckets[k] }))
  }, [filteredHistory, latestReading])

  return (
    <div className="mx-auto max-w-[1440px] space-y-5 px-4 pt-5 sm:px-8">
      {/* 独立阅读历史页顶栏工具条（无通栏阻隔细线） */}
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2.5">
          <Clock className="h-4 w-4 text-[var(--brand)]" />
          <h1 className="text-[15px] font-semibold text-[var(--ink)]">阅读历史</h1>
          <span className="dk-status-pill h-[22px] text-[11px] text-[var(--ink-2)]">
            {filteredHistory.length} / {history.length} 条
          </span>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <div className="relative w-44 sm:w-52">
            <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--ink-3)]" />
            <Input
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="搜索历史漫画或章节..."
              className="h-8 pl-8 pr-7 text-xs"
            />
            {query && (
              <button
                type="button"
                onClick={() => setQuery('')}
                aria-label="清空搜索"
                className="absolute right-2 top-1/2 -translate-y-1/2 text-[var(--ink-3)] hover:text-[var(--ink)]"
              >
                <X className="h-3 w-3" />
              </button>
            )}
          </div>

          {sourceOptions.length > 1 && (
            <Select value={sourceFilter} onValueChange={setSourceFilter}>
              <SelectTrigger className="h-8 w-[124px] text-xs">
                <SelectValue placeholder="全部源" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">全部漫画源</SelectItem>
                {sourceOptions.map((s) => (
                  <SelectItem key={s} value={s}>
                    {s}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          )}

          <Select value={timeFilter} onValueChange={(v) => setTimeFilter(v as TimeBucket)}>
            <SelectTrigger className="h-8 w-[104px] text-xs">
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="all">全部时间</SelectItem>
              <SelectItem value="今天">今天</SelectItem>
              <SelectItem value="近 7 天">近 7 天</SelectItem>
              <SelectItem value="更早">更早</SelectItem>
            </SelectContent>
          </Select>

          {hasFilter && (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              className="h-8 text-xs"
              onClick={() => {
                setQuery('')
                setSourceFilter('all')
                setTimeFilter('all')
              }}
            >
              重置
            </Button>
          )}

          {history.length > 0 && (
            <FlipDangerButton
              label="清空历史"
              confirmLabel="确认清空"
              icon={<Trash2 className="h-3.5 w-3.5" />}
              onConfirm={async () => {
                await api.clearReadingHistory()
                setHistory([])
                onNotify('已清空阅读历史', 'success')
              }}
            />
          )}
        </div>
      </div>

      {loading ? (
        <div className="space-y-4">
          <Skeleton className="h-36 w-full rounded-2xl" />
          <div className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3">
            {Array.from({ length: 6 }).map((_, i) => (
              <Skeleton key={i} className="h-24 rounded-xl" />
            ))}
          </div>
        </div>
      ) : filteredHistory.length === 0 ? (
        <div className="flex h-64 flex-col items-center justify-center rounded-xl border border-dashed border-[var(--border-strong)] bg-[var(--surface)]/55 text-center">
          <Clock className="mb-3 h-8 w-8 text-[var(--ink-3)] opacity-50" />
          <p className="text-sm font-medium text-[var(--ink)]">
            {hasFilter ? '没有符合筛选条件的阅读记录' : '暂无阅读记录'}
          </p>
          <p className="mt-1 text-xs text-[var(--ink-3)]">
            {hasFilter ? '可点击右上角重置筛选条件' : '打开任意漫画章节阅读后会自动记录进度'}
          </p>
        </div>
      ) : (
        <div className="space-y-6">
          {/* 顶部「最近阅读」焦点横幅 */}
          {latestReading && (
            <section className="relative overflow-hidden rounded-2xl border border-[var(--border)] bg-[var(--surface)] p-4 shadow-xs sm:p-5">
              {latestReading.cover && (
                <div
                  className="pointer-events-none absolute inset-0 scale-110 bg-cover bg-center opacity-[0.07] blur-3xl dark:opacity-[0.14]"
                  style={{
                    backgroundImage: `url(${proxyImgUrl(latestReading.cover, latestReading.source)})`,
                  }}
                />
              )}
              <div className="relative z-10 flex flex-col gap-4 sm:flex-row sm:items-center">
                <HistoryCover
                  cover={latestReading.cover}
                  source={latestReading.source}
                  title={latestReading.manga_title}
                  eager
                  className="h-28 w-20 shrink-0 rounded-xl shadow-md ring-1 ring-[var(--border-strong)]"
                />
                <div className="min-w-0 flex-1 space-y-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <Badge variant="brandSoft">最近阅读</Badge>
                    <span className="text-xs font-medium text-[var(--ink-2)]">
                      {latestReading.source}
                    </span>
                    <span className="text-xs text-[var(--ink-3)]">·</span>
                    <span className="text-xs text-[var(--ink-3)] tabular-nums">
                      {latestReading.time}
                    </span>
                  </div>
                  <h2 className="truncate text-lg font-semibold text-[var(--ink)]">
                    {latestReading.manga_title}
                  </h2>
                  <div className="flex flex-wrap items-center gap-3 text-xs">
                    <span className="font-medium text-[var(--brand)]">
                      {latestReading.chapter_title}
                    </span>
                    {latestReading.total_pages > 0 && (
                      <div className="flex items-center gap-2">
                        <div className="w-28">
                          <Progress
                            value={Math.min(
                              100,
                              Math.round((latestReading.page / latestReading.total_pages) * 100),
                            )}
                            className="h-1.5"
                          />
                        </div>
                        <span className="text-[11px] text-[var(--ink-3)] tabular-nums">
                          {latestReading.page} / {latestReading.total_pages} 页
                        </span>
                      </div>
                    )}
                  </div>
                </div>

                <div className="flex shrink-0 items-center gap-2">
                  <Button
                    type="button"
                    size="sm"
                    className="h-9 px-4"
                    onClick={() => onContinueRead(latestReading)}
                  >
                    <Play className="h-3.5 w-3.5 fill-current" />
                    继续阅读
                  </Button>
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    className="h-9 px-3.5"
                    onClick={() =>
                      onSelectManga({
                        title: latestReading.manga_title,
                        url: latestReading.manga_url,
                        cover: latestReading.cover,
                        genres: '',
                        source: latestReading.source,
                      })
                    }
                  >
                    详情
                  </Button>
                </div>
              </div>
            </section>
          )}

          {/* 时间轴分组卡片 */}
          {groupedHistory.map((bucket) => (
            <section key={bucket.label} className="space-y-3">
              <div className="flex items-center gap-2">
                <h3 className="text-xs font-semibold text-[var(--ink-2)]">{bucket.label}</h3>
                <span className="text-[11px] text-[var(--ink-3)] tabular-nums">
                  {bucket.items.length} 条
                </span>
              </div>

              <div className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3">
                {bucket.items.map((h) => {
                  const pct =
                    h.total_pages > 0
                      ? Math.min(100, Math.round((h.page / h.total_pages) * 100))
                      : 0
                  return (
                    <motion.div
                      key={JSON.stringify([h.source, h.manga_url, h.time])}
                      whileHover={{ y: -2 }}
                      transition={{ type: 'spring', stiffness: 420, damping: 28 }}
                      className="group flex items-center gap-3.5 rounded-xl border border-[var(--border)] bg-[var(--surface)] p-3 transition-colors hover:border-[var(--brand)]/40 hover:shadow-xs"
                    >
                      <button
                        type="button"
                        onClick={() =>
                          onSelectManga({
                            title: h.manga_title,
                            url: h.manga_url,
                            cover: h.cover,
                            genres: '',
                            source: h.source,
                          })
                        }
                        className="shrink-0 focus:outline-none"
                      >
                        <HistoryCover
                          cover={h.cover}
                          source={h.source}
                          title={h.manga_title}
                          className="h-20 w-14 rounded-lg ring-1 ring-[var(--border)]"
                        />
                      </button>

                      <div className="min-w-0 flex-1 space-y-1">
                        <button
                          type="button"
                          onClick={() =>
                            onSelectManga({
                              title: h.manga_title,
                              url: h.manga_url,
                              cover: h.cover,
                              genres: '',
                              source: h.source,
                            })
                          }
                          className="block w-full truncate text-left text-sm font-medium text-[var(--ink)] transition-colors group-hover:text-[var(--brand)]"
                        >
                          {h.manga_title}
                        </button>
                        <div className="truncate text-xs font-medium text-[var(--brand)]">
                          {h.chapter_title}
                        </div>
                        {h.total_pages > 0 && (
                          <div className="flex items-center gap-2 pt-0.5">
                            <Progress value={pct} className="h-1 flex-1" />
                            <span className="shrink-0 text-[10.5px] text-[var(--ink-3)] tabular-nums">
                              {h.page}/{h.total_pages}
                            </span>
                          </div>
                        )}
                        <div className="flex items-center gap-1.5 text-[11px] text-[var(--ink-3)] tabular-nums">
                          <span>{h.source}</span>
                          <span>·</span>
                          <span>{h.time}</span>
                        </div>
                      </div>

                      <Button
                        type="button"
                        variant="secondary"
                        size="sm"
                        onClick={() => onContinueRead(h)}
                        className="h-8 shrink-0 rounded-full px-3 text-xs"
                      >
                        <Play className="h-3 w-3 fill-current" />
                        续读
                      </Button>
                    </motion.div>
                  )
                })}
              </div>
            </section>
          ))}
        </div>
      )}
    </div>
  )
}
