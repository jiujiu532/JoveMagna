import { serverMessage } from '@/catalog/model'
import { lazy, Suspense, useEffect, useMemo, useRef, useState } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import {
  ArrowLeft,
  ArrowUpDown,
  BookOpen,
  Check,
  Download,
  ExternalLink,
  FolderArchive,
  GitCompare,
  Heart,
  Layers,
  Loader2,
  Play,
  Search,
  Sparkles,
  X,
} from 'lucide-react'
import { api, proxyImgUrl } from '@/api/client'
import { CopyButton, SegmentedControl } from '@/components/dawmui/PhysicalPrimitives'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Skeleton } from '@/components/ui/skeleton'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip'
import { startTiming, useResultTiming, type LoadTiming } from '@/lib/userTiming'
import { chaptersForVersion, type ChapterVersion } from '@/lib/chapterVersion'
import { cn } from '@/lib/utils'
import type { Chapter, CrossSourceMatch, MangaCard, MangaInfo } from '@/types'

interface Props {
  manga: MangaCard
  onBack: () => void
  onSwitchManga: (manga: MangaCard) => void
  onOpenReader: (info: MangaInfo, chapters: Chapter[], startIdx: number, version: ChapterVersion) => void
  onNotify: (msg: string, type?: 'info' | 'success' | 'error') => void
  onOpenDrawer: () => void
}

const TagEditor = lazy(() => import('@/catalog/TagEditor').then(({ TagEditor }) => ({ default: TagEditor })))
const JMAlbum = lazy(() => import('@/jm/JMAlbum').then(({ JMAlbum }) => ({ default: JMAlbum })))
const CHUNK_SIZE = 48

export function DetailPage({
  manga,
  onBack,
  onSwitchManga,
  onOpenReader,
  onNotify,
  onOpenDrawer,
}: Props) {
  const [info, setInfo] = useState<MangaInfo | null>(null)
  const [allChapters, setChapters] = useState<Chapter[]>([])
  const [version, setVersion] = useState<ChapterVersion>('all')
  const chapters = useMemo(() => chaptersForVersion(allChapters, version), [allChapters, version])
  const [favorited, setFavorited] = useState(false)
  const [stale, setStale] = useState(false)
  const [tagsEnabled, setTagsEnabled] = useState(false)
  const [favPending, setFavPending] = useState(false)
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState('')

  const [selectedUrls, setSelectedUrls] = useState<Set<string>>(new Set())
  const [lastClickedIdx, setLastClickedIdx] = useState<number | null>(null)
  const [descending, setDescending] = useState(true)
  const [chapterQuery, setChapterQuery] = useState('')
  const [activeChunk, setActiveChunk] = useState<number>(0) // -1 表示全部
  const [reload, setReload] = useState(0)
  const [queueing, setQueueing] = useState(false)
  const [zipStage, setZipStage] = useState<'packing' | 'receiving' | null>(null)
  const zipRequest = useRef<AbortController | null>(null)

  // 详情页销毁后不保留不可见、无法取消的接收任务。
  useEffect(() => () => zipRequest.current?.abort(), [])

  const [crossOpen, setCrossOpen] = useState(false)
  const [crossLoading, setCrossLoading] = useState(false)
  const [crossMatches, setCrossMatches] = useState<CrossSourceMatch[]>([])
  const [chaptersTiming, setChaptersTiming] = useState<LoadTiming>()

  useEffect(() => {
    const request = new AbortController()
    const timing = startTiming('chapters')
    setLoading(true)
    setError('')
    setSelectedUrls(new Set())
    setLastClickedIdx(null)
    setChapterQuery('')
    setActiveChunk(0)
    setCrossOpen(false)
    setCrossMatches([])

    api
      .getMangaDetail(manga.url, manga.source, request.signal)
      .then((res) => {
        if (request.signal.aborted) return
        setInfo(res.info)
        setChapters(res.chapters || [])
        setVersion('all')
        setChaptersTiming(timing)
        setFavorited(res.favorited)
        setStale(Boolean(res.stale))
        setTagsEnabled(Boolean(res.tags_enabled))
        setLoading(false)
      })
      .catch((error) => {
        if (request.signal.aborted) return
        setError(serverMessage(error) || '无法获取作品和章节，请稍后重试')
        setLoading(false)
      })
    return () => {
      request.abort()
      timing?.cancel()
    }
  }, [manga.url, manga.source, reload])

  const orderedChapters = useMemo(() => {
    const indexed = chapters.map((ch, idx) => ({ ch, idx }))
    return descending ? [...indexed].reverse() : indexed
  }, [chapters, descending])

  // 按 CHUNK_SIZE 自动分段，彻底解决几百话无尽纵向滚动
  const chunks = useMemo(() => {
    if (orderedChapters.length <= CHUNK_SIZE) return []
    const result: { index: number; label: string; start: number; end: number }[] = []
    for (let i = 0; i < orderedChapters.length; i += CHUNK_SIZE) {
      const end = Math.min(orderedChapters.length, i + CHUNK_SIZE)
      const firstNum = orderedChapters[i].idx + 1
      const lastNum = orderedChapters[end - 1].idx + 1
      result.push({
        index: result.length,
        label: descending ? `${firstNum}–${lastNum}` : `${firstNum}–${lastNum}`,
        start: i,
        end,
      })
    }
    return result
  }, [orderedChapters, descending])

  const visibleChapters = useMemo(() => {
    const q = chapterQuery.trim().toLowerCase()
    if (q) {
      return orderedChapters.filter(({ ch }) => ch.title.toLowerCase().includes(q))
    }
    if (chunks.length === 0 || activeChunk === -1) return orderedChapters
    const cur = chunks[Math.min(activeChunk, chunks.length - 1)]
    return cur ? orderedChapters.slice(cur.start, cur.end) : orderedChapters
  }, [orderedChapters, chapterQuery, chunks, activeChunk])

  useResultTiming(
    chaptersTiming && !loading && !error && info && visibleChapters.some(({ ch }) => ch.url?.trim())
      ? chaptersTiming
      : undefined,
  )

  const toggleSelect = (url: string, orderedPos: number, shiftKey = false) => {
    setSelectedUrls((prev) => {
      const next = new Set(prev)
      if (shiftKey && lastClickedIdx !== null) {
        const from = Math.min(lastClickedIdx, orderedPos)
        const to = Math.max(lastClickedIdx, orderedPos)
        for (let i = from; i <= to; i++) {
          const item = visibleChapters[i]
          if (item) next.add(item.ch.url)
        }
      } else {
        if (next.has(url)) next.delete(url)
        else next.add(url)
      }
      return next
    })
    setLastClickedIdx(orderedPos)
  }

  const selectCurrentPage = () => {
    setSelectedUrls((prev) => {
      const next = new Set(prev)
      visibleChapters.forEach(({ ch }) => next.add(ch.url))
      return next
    })
  }
  const selectAll = () => setSelectedUrls(new Set(chapters.map((c) => c.url)))
  const selectNone = () => setSelectedUrls(new Set())
  const selectLatestN = (n: number) => setSelectedUrls(new Set(chapters.slice(-n).map((c) => c.url)))

  const selectedChapters = useMemo(
    () => chapters.filter((c) => selectedUrls.has(c.url)),
    [chapters, selectedUrls],
  )

  const handleToggleFav = async () => {
    if (!info || favPending) return
    setFavPending(true)
    try {
      if (favorited) {
        await api.removeFavorite(info.url, info.source)
        setFavorited(false)
        onNotify('已从书架移除', 'info')
      } else {
        await api.addFavorite({
          title: info.title,
          url: info.url,
          cover: info.cover || manga.cover,
          source: info.source || manga.source,
        })
        setFavorited(true)
        onNotify('已加入书架', 'success')
      }
    } catch (error) {
      onNotify(serverMessage(error) || '书架操作失败，请重试', 'error')
    } finally {
      setFavPending(false)
    }
  }

  const handleDownloadDisk = async () => {
    if (!info || queueing) return
    const target = selectedChapters.length > 0 ? selectedChapters : chapters
    if (!target.length) return
    setQueueing(true)
    try {
      const result = await api.startDownload({
        title: info.title,
        manga_url: info.url,
        source: info.source || manga.source,
        chapters: target.map(({ title, url }) => ({ title, url })),
      })
      onNotify(`已加入服务器队列（${result.count} 章）`, 'success')
      onOpenDrawer()
    } catch (err) {
      onNotify(err instanceof Error && err.name === 'Error' ? err.message : '未能确认全部入队，请查看下载任务后重试', 'error')
    } finally {
      setQueueing(false)
    }
  }

  const zipTarget = selectedChapters.length ? selectedChapters : chapters.slice(-5)
  const handleDownloadZip = async () => {
    if (zipRequest.current) {
      zipRequest.current.abort()
      return
    }
    if (!info || !zipTarget.length) return
    const controller = new AbortController()
    zipRequest.current = controller
    setZipStage('packing')
    try {
      const result = await api.downloadZip({
        title: info.title,
        manga_url: info.url,
        source: info.source || manga.source,
        chapters: zipTarget.map(({ title, url }) => ({ title, url })),
      }, controller.signal, () => setZipStage('receiving'))
      onNotify(result === 'written' ? 'ZIP 已写入所选文件' : 'ZIP 已接收，请在浏览器下载列表确认保存', 'success')
    } catch (err) {
      if (controller.signal.aborted || (err instanceof DOMException && err.name === 'AbortError')) {
        onNotify('已取消 ZIP 下载', 'info')
      } else {
        onNotify(err instanceof Error && err.name === 'Error' ? err.message : 'ZIP 下载中断，请重试', 'error')
      }
    } finally {
      zipRequest.current = null
      setZipStage(null)
    }
  }

  const handleCrossSource = async () => {
    if (!info) return
    setCrossOpen((v) => !v)
    if (crossMatches.length > 0 || crossLoading) return
    setCrossLoading(true)
    try {
      const res = await api.crossSource(info.title, info.source || manga.source)
      setCrossMatches(res || [])
    } finally {
      setCrossLoading(false)
    }
  }

  const coverUrl = proxyImgUrl(info?.cover || manga.cover, info?.source || manga.source)
  const catalogOnly = info?.media_disabled === true
  const latestChapter = !catalogOnly && chapters.length > 0 ? chapters[chapters.length - 1] : null

  if (loading) {
    return (
      <div className="mx-auto max-w-[1360px] space-y-6 px-4 pt-6 sm:px-8">
        <div className="flex flex-col gap-6 sm:flex-row">
          <Skeleton className="aspect-[2/3] w-32 shrink-0 rounded-xl sm:w-36" />
          <div className="flex-1 space-y-3 py-1">
            <Skeleton className="h-4 w-32" />
            <Skeleton className="h-7 w-1/2" />
            <Skeleton className="h-12 w-full max-w-xl" />
            <div className="flex gap-2 pt-1">
              <Skeleton className="h-9 w-24 rounded-lg" />
              <Skeleton className="h-9 w-24 rounded-lg" />
              <Skeleton className="h-9 w-28 rounded-lg" />
            </div>
          </div>
        </div>
        <div className="grid grid-cols-2 gap-2.5 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
          {Array.from({ length: 24 }).map((_, i) => (
            <Skeleton key={i} className="h-12 rounded-lg" />
          ))}
        </div>
      </div>
    )
  }

  if (error || !info) {
    return (
      <div className="mx-auto max-w-[1360px] px-4 pt-6 sm:px-8">
        <Button variant="ghost" size="sm" onClick={onBack} className="mb-4">
          <ArrowLeft className="h-4 w-4" />
          返回上一页
        </Button>
        <div className="rounded-xl border border-[var(--err)]/25 bg-[var(--err)]/10 p-8 text-center text-sm text-[var(--err)]">
          <p>{error || '无法加载详情'}</p>
          <Button variant="outline" size="sm" className="mt-3" onClick={() => setReload((n) => n + 1)}>重新加载</Button>
        </div>
      </div>
    )
  }

  return (
    <div>
      {/* 紧凑精炼 Hero：压缩垂向空白，一屏同时容纳完整封面信息与下方高密章节矩阵 */}
      <section className="relative overflow-hidden border-b border-[var(--border)]">
        {coverUrl && (
          <div
            className="pointer-events-none absolute inset-0 scale-110 bg-cover bg-center opacity-14 blur-3xl dark:opacity-22"
            style={{ backgroundImage: `url(${coverUrl})` }}
          />
        )}
        <div className="pointer-events-none absolute inset-0 bg-gradient-to-t from-[var(--bg)] via-[var(--bg)]/86 to-[var(--bg)]/55" />

        <div className="relative z-10 mx-auto max-w-[1360px] px-4 py-5 sm:px-8">
          <div className="mb-3 flex items-center justify-between">
            <Button variant="ghost" size="sm" onClick={onBack} className="-ml-2 h-7 px-2 text-xs">
              <ArrowLeft className="h-3.5 w-3.5" />
              返回上一页
            </Button>
            <div className="flex items-center gap-1.5">
              <Tooltip>
                <TooltipTrigger asChild>
                  <span>
                    <CopyButton text={info.source === 'JMComic' ? (info.manga_id || info.url.split('/').pop() || '') : info.url} />
                  </span>
                </TooltipTrigger>
                <TooltipContent>{info.source === 'JMComic' ? '复制 JM 编号' : '复制源站链接'}</TooltipContent>
              </Tooltip>
              {info.source !== 'JMComic' && /^https?:\/\//i.test(info.url) && (
                <Button variant="outline" size="sm" asChild className="h-7 px-2.5 text-xs">
                  <a href={info.url} target="_blank" rel="noreferrer">
                    源站
                    <ExternalLink className="h-3 w-3" />
                  </a>
                </Button>
              )}
            </div>
          </div>

          <div className="flex flex-col gap-5 sm:flex-row sm:items-stretch">
            <motion.div
              initial={{ opacity: 0, scale: 0.96 }}
              animate={{ opacity: 1, scale: 1 }}
              transition={{ duration: 0.24, ease: [0.16, 1, 0.3, 1] }}
              className="w-28 shrink-0 sm:w-36"
            >
              <div className="aspect-[2/3] overflow-hidden rounded-xl bg-[var(--bg-subtle)] shadow-[0_14px_34px_rgba(15,17,21,0.22)] ring-1 ring-[var(--border-strong)] dark:shadow-[0_18px_42px_rgba(5,7,11,0.72)]">
                {coverUrl ? (
                  <img src={coverUrl} alt={info.title} className="h-full w-full object-cover" />
                ) : (
                  <div className="flex h-full items-center justify-center text-[var(--ink-3)]">
                    <BookOpen className="h-8 w-8" />
                  </div>
                )}
              </div>
            </motion.div>

            <div className="flex min-w-0 flex-1 flex-col justify-between gap-3">
              <div className="space-y-2.5">
                <h1 className="text-xl font-semibold leading-tight tracking-[-0.02em] text-[var(--ink)] sm:text-2xl">
                  {info.title}
                </h1>

                <div className="flex flex-wrap items-center gap-2">
                  <Badge variant="brandSoft">{info.source || manga.source}</Badge>
                  <span className="dk-status-pill h-[22px] text-[11px] text-[var(--ink-2)]">
                    共 {chapters.length} 话
                  </span>
                  {latestChapter && (
                    <button
                      type="button"
                      onClick={() => onOpenReader(info, chapters, chapters.length - 1, version)}
                      className="inline-flex h-[22px] items-center gap-1 rounded-md border border-[var(--border)] bg-[var(--surface)] px-2 text-[11px] text-[var(--ink-2)] transition hover:border-[var(--brand)]/50 hover:text-[var(--brand)]"
                    >
                      <Sparkles className="h-3 w-3 text-[var(--brand)]" />
                      最新：{latestChapter.title}
                    </button>
                  )}
                </div>

                {info.genres && (
                  <div className="flex flex-wrap gap-1.5">
                    {info.genres
                      .split(',')
                      .map((g) => g.trim())
                      .filter(Boolean)
                      .map((genre) => (
                        <Badge key={genre} variant="secondary" className="font-normal">
                          {genre}
                        </Badge>
                      ))}
                  </div>
                )}

                {info.description && (
                  <p className="line-clamp-2 max-w-[74ch] text-xs leading-relaxed text-[var(--ink-2)]">
                    {info.description}
                  </p>
                )}
              </div>

              <div className="flex flex-wrap items-center gap-2">
                <Button
                  type="button"
                  size="sm"
                  disabled={catalogOnly || chapters.length === 0}
                  onClick={() => onOpenReader(info, chapters, 0, version)}
                  className="h-9 px-4"
                >
                  <BookOpen className="h-4 w-4" />
                  从第 1 话阅读
                </Button>

                {!catalogOnly && chapters.length > 1 && (
                  <Button
                    type="button"
                    variant="secondary"
                    size="sm"
                    onClick={() => onOpenReader(info, chapters, chapters.length - 1, version)}
                    className="h-9 px-3.5"
                  >
                    <Play className="h-3.5 w-3.5 text-[var(--brand)]" />
                    追最新话
                  </Button>
                )}

                <Button
                  type="button"
                  variant={favorited ? 'outline' : 'secondary'}
                  size="sm"
                  disabled={favPending}
                  onClick={handleToggleFav}
                  className={cn(
                    'h-9 px-3.5',
                    favorited && 'border-[var(--brand)]/40 bg-[var(--brand-soft)] text-[var(--brand)]',
                  )}
                >
                  <motion.span
                    key={favorited ? 'fav' : 'unfav'}
                    initial={{ scale: 0.7 }}
                    animate={{ scale: 1 }}
                    transition={{ type: 'spring', stiffness: 520, damping: 20 }}
                    className="inline-flex"
                  >
                    <Heart className={cn('h-3.5 w-3.5', favorited && 'fill-current')} />
                  </motion.span>
                  {favorited ? '已在书架' : '加入书架'}
                </Button>

                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  disabled={catalogOnly || queueing || chapters.length === 0}
                  onClick={handleDownloadDisk}
                  className="h-9 px-3.5"
                >
                  <Download className="h-3.5 w-3.5 text-[var(--ok)]" />
                  {selectedChapters.length > 0
                    ? `下载已选 (${selectedChapters.length})`
                    : `下载${version === 'all' ? '全本' : version === 'raw' ? ' Raw' : '翻译版'} (${chapters.length})`}
                </Button>

                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  disabled={!zipStage && (catalogOnly || !zipTarget.length)}
                  onClick={handleDownloadZip}
                  className="h-9 px-3"
                >
                  {zipStage ? (
                    <Loader2 className="h-3.5 w-3.5 animate-spin" />
                  ) : (
                    <FolderArchive className="h-3.5 w-3.5" />
                  )}
                  {zipStage ? `${zipStage === 'packing' ? '打包中' : '接收中'} · 取消` :
                    `ZIP · ${selectedChapters.length ? '已选' : '最近'} ${zipTarget.length} 章`}
                </Button>

                <Button
                  type="button"
                  variant={crossOpen ? 'secondary' : 'ghost'}
                  size="sm"
                  onClick={handleCrossSource}
                  className="h-9 px-3"
                >
                  <GitCompare className="h-3.5 w-3.5" />
                  换源
                </Button>
              </div>
            </div>
          </div>
        </div>
      </section>

      {/* 主体：跨源匹配 + 分段高密章节矩阵 */}
      <div className="mx-auto max-w-[1360px] space-y-5 px-4 pt-5 sm:px-8">
        {stale && (
          <div role="status" className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[var(--border)] px-4 py-2 text-sm text-[var(--ink-2)]">
            <span>来源暂不可用，正在显示书库中上次收录的目录。未保存的正文可能无法打开。</span>
            <Button variant="outline" size="sm" onClick={() => setReload((n) => n + 1)}>重新获取</Button>
          </div>
        )}
        {tagsEnabled && <Suspense fallback={null}><TagEditor manga={info} onNotify={onNotify} onShelfChange={setFavorited} /></Suspense>}
        <AnimatePresence>
          {crossOpen && (
            <motion.div
              initial={{ opacity: 0, height: 0 }}
              animate={{ opacity: 1, height: 'auto' }}
              exit={{ opacity: 0, height: 0 }}
              transition={{ duration: 0.22, ease: [0.16, 1, 0.3, 1] }}
              className="overflow-hidden border-b border-[var(--border)] pb-4"
            >
              <div className="mb-2.5 flex items-center justify-between">
                <h3 className="text-xs font-semibold text-[var(--ink-2)]">其他源站同名匹配</h3>
              </div>
              {crossLoading ? (
                <div className="flex items-center gap-2 text-xs text-[var(--ink-2)]">
                  <Loader2 className="h-3.5 w-3.5 animate-spin text-[var(--brand)]" />
                  正在并发检索其他源站...
                </div>
              ) : crossMatches.length === 0 ? (
                <p className="text-xs text-[var(--ink-3)]">未在其他源站找到同名作品</p>
              ) : (
                <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3">
                  {crossMatches.map((m) => (
                    <button
                      key={`${m.source}-${m.url}`}
                      type="button"
                      onClick={() =>
                        onSwitchManga({
                          title: m.title,
                          url: m.url,
                          cover: m.cover,
                          genres: '',
                          source: m.source,
                        })
                      }
                      className="flex items-center justify-between rounded-lg border border-[var(--border)] bg-[var(--surface)] px-3.5 py-2.5 text-left transition hover:border-[var(--brand)]/45 hover:bg-[var(--bg-subtle)]"
                    >
                      <div className="min-w-0 pr-3">
                        <div className="text-[11px] font-semibold text-[var(--brand)]">{m.source}</div>
                        <div className="mt-0.5 truncate text-xs font-medium text-[var(--ink)]">
                          {m.title}
                        </div>
                      </div>
                      <Badge
                        variant={m.latency_ms < 800 ? 'success' : 'secondary'}
                        className="shrink-0 tabular-nums"
                      >
                        {m.latency_ms}ms
                      </Badge>
                    </button>
                  ))}
                </div>
              )}
            </motion.div>
          )}
        </AnimatePresence>

        {/* 章节目录控制栏 + 区间分段胶囊 */}
        <div className="space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="flex items-center gap-2.5">
              <Layers className="h-4 w-4 text-[var(--brand)]" />
              <h2 className="text-sm font-semibold text-[var(--ink)]">章节目录</h2>
              {catalogOnly ? (
                <span className="text-xs text-[var(--ink-2)]">此作品仅开放目录，暂不提供在线阅读或下载。</span>
              ) : (
                <>
                  <span className="dk-status-pill h-[22px] text-[11px] text-[var(--ink-2)]">
                    已选 {selectedUrls.size} / {chapters.length}
                  </span>
                  <span className="hidden text-[11px] text-[var(--ink-3)] lg:inline">
                    点击卡片阅读 · 点圆框勾选（Shift 连选）
                  </span>
                </>
              )}
            </div>

            <div className="flex flex-wrap items-center gap-1.5">
              {allChapters.some((chapter) => /raw/i.test(chapter.title)) && (
                <SegmentedControl
                  size="sm"
                  value={version}
                  options={[
                    { value: 'all', label: '全部' },
                    { value: 'translated', label: '翻译' },
                    { value: 'raw', label: 'Raw' },
                  ]}
                  onChange={(next) => {
                    setVersion(next)
                    setActiveChunk(0)
                    setChapterQuery('')
                    setLastClickedIdx(null)
                    selectNone()
                  }}
                />
              )}
              {chapters.length > 18 && (
                <div className="relative w-40 sm:w-48">
                  <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--ink-3)]" />
                  <Input
                    value={chapterQuery}
                    onChange={(e) => setChapterQuery(e.target.value)}
                    placeholder="快速定位章节..."
                    className="h-7.5 pl-8 pr-7 text-xs"
                  />
                  {chapterQuery && (
                    <button
                      type="button"
                      onClick={() => setChapterQuery('')}
                      aria-label="清空筛选"
                      className="absolute right-2 top-1/2 -translate-y-1/2 text-[var(--ink-3)] hover:text-[var(--ink)]"
                    >
                      <X className="h-3 w-3" />
                    </button>
                  )}
                </div>
              )}
              {chunks.length > 0 && !chapterQuery && (
                <Button variant="ghost" size="sm" className="h-7.5 px-2.5 text-xs" disabled={catalogOnly} onClick={selectCurrentPage}>
                  选本段
                </Button>
              )}
              <Button variant="ghost" size="sm" className="h-7.5 px-2.5 text-xs" disabled={catalogOnly} onClick={selectAll}>
                全选
              </Button>
              <Button
                variant="ghost"
                size="sm"
                className="h-7.5 px-2.5 text-xs"
                disabled={catalogOnly}
                onClick={() => selectLatestN(10)}
              >
                最新 10 话
              </Button>
              {selectedUrls.size > 0 && (
                <Button variant="ghost" size="sm" className="h-7.5 px-2.5 text-xs" onClick={selectNone}>
                  清空
                </Button>
              )}
              <Button
                variant="outline"
                size="sm"
                className="h-7.5 px-2.5 text-xs"
                onClick={() => {
                  setDescending((d) => !d)
                  setActiveChunk(0)
                }}
              >
                <ArrowUpDown className="h-3.5 w-3.5 text-[var(--brand)]" />
                {descending ? '倒序' : '正序'}
              </Button>
            </div>
          </div>

          {/* 区间分段导航胶囊（无多余通栏细线） */}
          {chunks.length > 0 && !chapterQuery && (
            <div className="flex flex-wrap items-center gap-1.5 pb-1">
              {chunks.map((chunk) => {
                const active = activeChunk === chunk.index
                return (
                  <button
                    key={chunk.index}
                    type="button"
                    onClick={() => setActiveChunk(chunk.index)}
                    className={cn(
                      'relative h-7 rounded-full px-3 text-xs font-medium tabular-nums transition-colors',
                      active
                        ? 'text-[var(--brand-fg)]'
                        : 'border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:border-[var(--border-strong)] hover:text-[var(--ink)]',
                    )}
                  >
                    {active && (
                      <motion.span
                        layoutId="chapter-chunk-pill"
                        transition={{ type: 'spring', stiffness: 480, damping: 34 }}
                        className="absolute inset-0 -z-0 rounded-full bg-[var(--brand)] shadow-xs"
                      />
                    )}
                    <span className="relative z-10">{chunk.label}</span>
                  </button>
                )
              })}

              <button
                type="button"
                onClick={() => setActiveChunk(-1)}
                className={cn(
                  'relative h-7 rounded-full px-3 text-xs font-medium tabular-nums transition-colors',
                  activeChunk === -1
                    ? 'text-[var(--brand-fg)]'
                    : 'border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:border-[var(--border-strong)] hover:text-[var(--ink)]',
                )}
              >
                {activeChunk === -1 && (
                  <motion.span
                    layoutId="chapter-chunk-pill"
                    transition={{ type: 'spring', stiffness: 480, damping: 34 }}
                    className="absolute inset-0 -z-0 rounded-full bg-[var(--brand)] shadow-xs"
                  />
                )}
                <span className="relative z-10">全部 ({chapters.length})</span>
              </button>
            </div>
          )}

          {/* 高密度 6 列章节砖块矩阵（支持丝滑段落切换与卡片微动效） */}
          <AnimatePresence mode="wait" initial={false}>
            <motion.div
              key={`${activeChunk}-${descending}-${chapterQuery ? 'search' : 'grid'}`}
              initial={{ opacity: 0, y: 6 }}
              animate={{ opacity: 1, y: 0 }}
              exit={{ opacity: 0, y: -4 }}
              transition={{ duration: 0.16, ease: [0.16, 1, 0.3, 1] }}
              className="grid grid-cols-2 gap-2 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6"
            >
              {visibleChapters.map(({ ch, idx }, pos) => {
                const checked = selectedUrls.has(ch.url)
                return (
                  <div
                    key={ch.url}
                    className={cn(
                      'group relative flex items-center justify-between gap-2 rounded-lg border px-2.5 py-2 transition-all duration-150',
                      checked
                        ? 'border-[var(--brand)]/55 bg-[var(--brand-soft)] shadow-2xs'
                        : 'border-[var(--border)] bg-[var(--surface)] hover:-translate-y-[1px] hover:border-[var(--brand)]/40 hover:shadow-xs',
                    )}
                  >
                    <button
                      type="button"
                      disabled={catalogOnly}
                      onClick={() => onOpenReader(info, chapters, idx, version)}
                      className="min-w-0 flex-1 text-left focus:outline-none"
                    >
                      <div className="truncate text-[12.5px] font-medium leading-snug text-[var(--ink)] transition-colors group-hover:text-[var(--brand)]">
                        {ch.title}
                      </div>
                      <div className="mt-0.5 flex items-center gap-1.5 text-[10.5px] leading-none text-[var(--ink-3)] tabular-nums">
                        <span>#{idx + 1}</span>
                        {ch.date && (
                          <>
                            <span>·</span>
                            <span className="truncate">{ch.date}</span>
                          </>
                        )}
                      </div>
                    </button>

                    {/* 右侧精致圆角勾选器（支持 Shift 区间连选） */}
                    <button
                      type="button"
                      disabled={catalogOnly}
                      onClick={(e) => toggleSelect(ch.url, pos, e.shiftKey)}
                      aria-label={`选择 ${ch.title}`}
                      aria-pressed={checked}
                      className={cn(
                        'flex h-5 w-5 shrink-0 items-center justify-center rounded-md border transition-all duration-150',
                        checked
                          ? 'scale-105 border-[var(--brand)] bg-[var(--brand)] text-[var(--brand-fg)]'
                          : 'border-[var(--border-strong)] bg-[var(--bg-subtle)] text-transparent opacity-70 hover:border-[var(--brand)] hover:opacity-100',
                      )}
                    >
                      <Check className="h-3 w-3 stroke-[3]" />
                    </button>
                  </div>
                )
              })}
            </motion.div>
          </AnimatePresence>

          {visibleChapters.length === 0 && (
            <div className="py-12 text-center text-xs text-[var(--ink-3)]">
              {chapterQuery ? `未匹配到包含 “${chapterQuery}” 的章节` : allChapters.length ? '此作品没有该版本的章节' : (
                <>
                  未能获取章节，可换源或
                  <Button variant="link" size="sm" onClick={() => setReload((n) => n + 1)}>重新加载</Button>
                </>
              )}
            </div>
          )}
        </div>
        {info.source === 'JMComic' && (
          <Suspense fallback={<p role="status" className="text-sm text-[var(--ink-2)]">正在获取 JM 信息…</p>}>
            <JMAlbum manga={info} onNotify={onNotify} />
          </Suspense>
        )}
      </div>

      {/* 物理悬浮批量操作胶囊：勾选章节后底部平滑弹出 */}
      <AnimatePresence>
        {!catalogOnly && selectedChapters.length > 0 && (
          <motion.div
            initial={{ opacity: 0, y: 24, scale: 0.96 }}
            animate={{ opacity: 1, y: 0, scale: 1 }}
            exit={{ opacity: 0, y: 20, scale: 0.96 }}
            transition={{ type: 'spring', stiffness: 420, damping: 30 }}
            className="fixed bottom-16 left-1/2 z-40 flex w-max max-w-[calc(100%-1rem)] -translate-x-1/2 flex-wrap items-center justify-center gap-1.5 rounded-2xl border border-[var(--border-strong)] bg-[var(--surface)]/96 px-2 py-2 shadow-2xl backdrop-blur-xl sm:gap-2.5 sm:rounded-full sm:px-4 lg:bottom-6"
          >
            <span className="text-xs font-semibold text-[var(--ink)] tabular-nums">
              已选 {selectedChapters.length} 话
            </span>
            <Button size="sm" disabled={queueing} onClick={handleDownloadDisk} className="h-7 rounded-full px-3 text-xs">
              <Download className="h-3.5 w-3.5" />
              高速下载
            </Button>
            <Button
              size="sm"
              variant="secondary"
              onClick={handleDownloadZip}
              className="h-7 rounded-full px-3 text-xs"
            >
              <FolderArchive className="h-3.5 w-3.5" />
              {zipStage ? '取消 ZIP' : '打包 ZIP'}
            </Button>
            <button
              type="button"
              onClick={selectNone}
              aria-label="取消选择"
              className="rounded-full p-1 text-[var(--ink-3)] transition hover:bg-[var(--hover)] hover:text-[var(--ink)]"
            >
              <X className="h-3.5 w-3.5" />
            </button>
          </motion.div>
        )}
      </AnimatePresence>
    </div>
  )
}
