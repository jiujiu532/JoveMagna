import { useEffect, useMemo, useState } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import {
  BookOpen,
  Bookmark,
  Check,
  CheckSquare,
  Download,
  FolderInput,
  FolderOpen,
  LayoutGrid,
  List,
  MoreHorizontal,
  Plus,
  RefreshCw,
  Search,
  SlidersHorizontal,
  Trash2,
  Upload,
  X,
} from 'lucide-react'
import { api, proxyImgUrl } from '@/api/client'
import { FlipDangerButton } from '@/components/dawmui/PhysicalPrimitives'
import { MangaCardSkeleton } from '@/components/MangaCard'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Checkbox } from '@/components/ui/checkbox'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import { Separator } from '@/components/ui/separator'
import { Skeleton } from '@/components/ui/skeleton'
import { Textarea } from '@/components/ui/textarea'
import { cn } from '@/lib/utils'
import type {
  FavoriteItem,
  MangaCard as MangaCardType,
  SourceInfo,
  UpdateCheckItem,
} from '@/types'

interface Props {
  sources: SourceInfo[]
  onSelectManga: (manga: MangaCardType) => void
  onNotify: (msg: string, type?: 'info' | 'success' | 'error') => void
  onOpenDrawer: () => void
  onStatsChanged?: () => void
}

type SortMode = 'recent' | 'chapters' | 'title'
type ViewMode = 'grid' | 'list'
type DownloadFilter = 'all' | 'downloaded' | 'undownloaded'

const shelfKey = (item: Pick<FavoriteItem, 'url' | 'source'>) => JSON.stringify([item.source, item.url])

function SafeCover({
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
        <div className="flex h-full w-full flex-col items-center justify-center gap-1.5 bg-gradient-to-br from-[var(--bg-subtle)] to-[var(--bg-elevated)] p-3 text-center text-[var(--ink-3)]">
          <BookOpen className="h-5 w-5 opacity-45" />
          <span className="line-clamp-2 text-[10.5px] leading-snug opacity-80">{title}</span>
        </div>
      )}
    </div>
  )
}

export function LibraryPage({
  sources,
  onSelectManga,
  onNotify,
  onOpenDrawer,
  onStatsChanged,
}: Props) {
  const [groups, setGroups] = useState<string[]>([])
  const [activeGroup, setActiveGroup] = useState('All')
  const [allItems, setAllItems] = useState<FavoriteItem[]>([])
  const [loading, setLoading] = useState(true)

  // 工具栏：搜索 + 多维筛选 + 排序 + 双视图
  const [filterQuery, setFilterQuery] = useState('')
  const [sourceFilters, setSourceFilters] = useState<Set<string>>(new Set())
  const [downloadFilter, setDownloadFilter] = useState<DownloadFilter>('all')
  const [sortMode, setSortMode] = useState<SortMode>('recent')
  const [viewMode, setViewMode] = useState<ViewMode>('grid')

  // 多选批量管理状态
  const [selectionMode, setSelectionMode] = useState(false)
  const [selectedKeys, setSelectedKeys] = useState<Set<string>>(new Set())
  const [lastSelectedIdx, setLastSelectedIdx] = useState<number | null>(null)
  const [batchMoving, setBatchMoving] = useState(false)
  const [batchMoveOpen, setBatchMoveOpen] = useState(false)

  const [checkingUpdates, setCheckingUpdates] = useState(false)
  const [updates, setUpdates] = useState<UpdateCheckItem[]>([])

  const [importOpen, setImportOpen] = useState(false)
  const [importText, setImportText] = useState('')
  const [importing, setImporting] = useState(false)
  const [syncSource, setSyncSource] = useState('')

  const [groupDialogOpen, setGroupDialogOpen] = useState(false)
  const [newGroupName, setNewGroupName] = useState('')
  const [creatingGroup, setCreatingGroup] = useState(false)

  const loadFavorites = async () => {
    setLoading(true)
    try {
      const res = await api.getFavorites('')
      setGroups(res.groups || [])
      setAllItems(res.items || [])
    } catch {
      onNotify('书架暂不可用，请稍后刷新', 'error')
    } finally {
      setLoading(false)
    }
  }

  useEffect(() => {
    loadFavorites()
  }, [])

  const groupCounts = useMemo(() => {
    const map: Record<string, number> = { All: allItems.length }
    for (const item of allItems) {
      const g = item.group || '追更中'
      map[g] = (map[g] || 0) + 1
    }
    return map
  }, [allItems])

  const sourceCounts = useMemo(() => {
    const map: Record<string, number> = {}
    for (const item of allItems) {
      if (item.source) map[item.source] = (map[item.source] || 0) + 1
    }
    return Object.entries(map).sort((a, b) => b[1] - a[1])
  }, [allItems])

  const activeFilterCount = sourceFilters.size + (downloadFilter !== 'all' ? 1 : 0)

  const filteredItems = useMemo(() => {
    const q = filterQuery.trim().toLowerCase()
    const base = allItems.filter((item) => {
      if (activeGroup !== 'All' && item.group !== activeGroup) return false
      if (sourceFilters.size > 0 && !sourceFilters.has(item.source)) return false
      const hasDl = Boolean(item.download_history?.last_chapter)
      if (downloadFilter === 'downloaded' && !hasDl) return false
      if (downloadFilter === 'undownloaded' && hasDl) return false
      if (!q) return true
      return (
        item.title.toLowerCase().includes(q) ||
        item.source.toLowerCase().includes(q) ||
        (item.group || '').toLowerCase().includes(q)
      )
    })

    const sorted = [...base]
    if (sortMode === 'title') {
      sorted.sort((a, b) => a.title.localeCompare(b.title))
    } else if (sortMode === 'chapters') {
      sorted.sort(
        (a, b) =>
          (Number(b.download_history?.last_chapter) || 0) -
          (Number(a.download_history?.last_chapter) || 0),
      )
    }
    return sorted
  }, [allItems, activeGroup, sourceFilters, downloadFilter, filterQuery, sortMode])

  const toggleSourceFilter = (src: string) => {
    setSourceFilters((prev) => {
      const next = new Set(prev)
      if (next.has(src)) next.delete(src)
      else next.add(src)
      return next
    })
  }

  const clearAllFilters = () => {
    setSourceFilters(new Set())
    setDownloadFilter('all')
    setFilterQuery('')
  }

  const toggleSelectItem = (url: string, index: number, shiftKey = false) => {
    setSelectionMode(true)
    setSelectedKeys((prev) => {
      const next = new Set(prev)
      if (shiftKey && lastSelectedIdx !== null) {
        const from = Math.min(lastSelectedIdx, index)
        const to = Math.max(lastSelectedIdx, index)
        for (let i = from; i <= to; i++) {
          const it = filteredItems[i]
          if (it) next.add(shelfKey(it))
        }
      } else {
        if (next.has(url)) next.delete(url)
        else next.add(url)
      }
      return next
    })
    setLastSelectedIdx(index)
  }

  const allFilteredSelected =
    filteredItems.length > 0 && filteredItems.every((it) => selectedKeys.has(shelfKey(it)))

  const toggleSelectAllFiltered = () => {
    if (allFilteredSelected) {
      setSelectedKeys((prev) => {
        const next = new Set(prev)
        filteredItems.forEach((it) => next.delete(shelfKey(it)))
        return next
      })
    } else {
      setSelectionMode(true)
      setSelectedKeys((prev) => {
        const next = new Set(prev)
        filteredItems.forEach((it) => next.add(shelfKey(it)))
        return next
      })
    }
  }

  const exitSelectionMode = () => {
    setSelectionMode(false)
    setSelectedKeys(new Set())
    setLastSelectedIdx(null)
  }

  const refreshAfterFailure = () => {
    onNotify('书架变更未全部确认，正在重新核对', 'error')
    exitSelectionMode()
    void loadFavorites()
    onStatsChanged?.()
  }

  const handleBatchMoveGroup = async (targetGroup: string) => {
    const selected = allItems.filter((item) => selectedKeys.has(shelfKey(item)))
    if (selected.length === 0) return
    setBatchMoving(true)
    setBatchMoveOpen(false)
    try {
      const results = await Promise.allSettled(selected.map((item) => api.updateFavoriteGroup(item.url, targetGroup, item.source)))
      if (results.some((result) => result.status === 'rejected')) return refreshAfterFailure()
      setAllItems((prev) =>
        prev.map((x) => (selectedKeys.has(shelfKey(x)) ? { ...x, group: targetGroup } : x)),
      )
      onNotify(`已将 ${selected.length} 部漫画移至「${targetGroup}」`, 'success')
      exitSelectionMode()
    } catch {
      refreshAfterFailure()
    } finally {
      setBatchMoving(false)
    }
  }

  const handleBatchRemove = async () => {
    const selected = allItems.filter((item) => selectedKeys.has(shelfKey(item)))
    if (selected.length === 0) return
    setBatchMoving(true)
    try {
      const results = await Promise.allSettled(selected.map((item) => api.removeFavorite(item.url, item.source)))
      if (results.some((result) => result.status === 'rejected')) return refreshAfterFailure()
      setAllItems((prev) => prev.filter((x) => !selectedKeys.has(shelfKey(x))))
      onNotify(`已批量移出 ${selected.length} 部漫画`, 'info')
      exitSelectionMode()
      onStatsChanged?.()
    } catch {
      refreshAfterFailure()
    } finally {
      setBatchMoving(false)
    }
  }

  const handleCheckUpdates = async () => {
    setCheckingUpdates(true)
    try {
      const res = await api.checkUpdates()
      setUpdates(res.updates || [])
      onNotify(
        (res.updates || []).length === 0
          ? '本次未查到可更新的章节'
          : `发现 ${res.updates.length} 部漫画有新章节`,
        (res.updates || []).length > 0 ? 'success' : 'info',
      )
    } catch {
      onNotify('未能完成追更检查，请稍后重试', 'error')
    } finally {
      setCheckingUpdates(false)
    }
  }

  const handleDownloadAllUpdates = async () => {
    if (checkingUpdates) return
    setCheckingUpdates(true)
    const pending: UpdateCheckItem[] = []
    try {
      for (const u of updates) {
        try {
          await api.startDownload({ title: u.title, manga_url: u.url, source: u.source, chapters: u.new_chapters })
        } catch {
          pending.push(u)
        }
      }
      setUpdates(pending)
      if (pending.length) onNotify(`${pending.length} 部作品未能确认入队，已保留供重试`, 'error')
      else onNotify(`已将 ${updates.length} 部漫画的新章节加入服务器队列`, 'success')
      if (updates.length > pending.length) onOpenDrawer()
    } finally {
      setCheckingUpdates(false)
    }
  }

  const handleChangeGroup = async (item: FavoriteItem, nextGroup: string) => {
    try {
      await api.updateFavoriteGroup(item.url, nextGroup, item.source)
    } catch {
      return refreshAfterFailure()
    }
    setAllItems((prev) => prev.map((x) => (shelfKey(x) === shelfKey(item) ? { ...x, group: nextGroup } : x)))
    onNotify(`已移至「${nextGroup}」`, 'success')
  }

  const handleRemoveFavorite = async (item: FavoriteItem) => {
    try {
      await api.removeFavorite(item.url, item.source)
    } catch {
      return refreshAfterFailure()
    }
    setAllItems((prev) => prev.filter((x) => shelfKey(x) !== shelfKey(item)))
    onNotify(`已移出书架：${item.title}`, 'info')
    onStatsChanged?.()
  }

  const handleImportURLs = async () => {
    if (!importText.trim()) return
    setImporting(true)
    try {
      const res = await api.importFavoriteURLs(
        importText,
        activeGroup === 'All' ? '' : activeGroup,
      )
      onNotify(`导入完成：新增 ${res.added}，跳过 ${res.skipped}，失败 ${res.failed}`, 'success')
      setImportText('')
      setImportOpen(false)
      loadFavorites()
      onStatsChanged?.()
    } finally {
      setImporting(false)
    }
  }

  const handleSyncSource = async () => {
    if (!syncSource) return
    setImporting(true)
    try {
      const res = await api.syncFavoritesFromSource(
        syncSource,
        activeGroup === 'All' ? '' : activeGroup,
      )
      if (!res.ok) onNotify(res.error || '同步失败', 'error')
      else {
        onNotify(res.warning || `同步成功：新增 ${res.added ?? 0}，跳过 ${res.skipped ?? 0}`, 'success')
        setImportOpen(false)
        loadFavorites()
        onStatsChanged?.()
      }
    } finally {
      setImporting(false)
    }
  }

  const handleCreateGroup = async (e: React.FormEvent) => {
    e.preventDefault()
    const trimmed = newGroupName.trim()
    if (!trimmed) return
    setCreatingGroup(true)
    try {
      await api.addGroup(trimmed)
      setNewGroupName('')
      setGroupDialogOpen(false)
      onNotify(`已创建分组「${trimmed}」`, 'success')
      loadFavorites()
    } finally {
      setCreatingGroup(false)
    }
  }

  const remoteSources = sources.filter((s) => s.supports_remote_favorites)

  return (
    <div className="mx-auto max-w-[1440px] space-y-5 px-4 pt-5 sm:px-8">
      {/* 独立书架顶栏工具条（无通栏阻隔细线，靠自然留白与卡片层次衔接） */}
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2.5">
          <Bookmark className="h-4 w-4 text-[var(--brand)]" />
          <h1 className="text-[15px] font-semibold text-[var(--ink)]">我的书架</h1>
          <span className="dk-status-pill h-[22px] text-[11px] text-[var(--ink-2)]">
            {filteredItems.length} / {allItems.length} 部
          </span>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {/* 书架关键词搜索 */}
          <div className="relative w-40 sm:w-48">
            <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--ink-3)]" />
            <Input
              value={filterQuery}
              onChange={(e) => setFilterQuery(e.target.value)}
              placeholder="搜索书架漫画..."
              className="h-8 pl-8 pr-7 text-xs"
            />
            {filterQuery && (
              <button
                type="button"
                onClick={() => setFilterQuery('')}
                aria-label="清空搜索"
                className="absolute right-2 top-1/2 -translate-y-1/2 text-[var(--ink-3)] hover:text-[var(--ink)]"
              >
                <X className="h-3 w-3" />
              </button>
            )}
          </div>

          {/* 多维度筛选 Popover（源站多选 + 下载状态） */}
          <Popover>
            <PopoverTrigger asChild>
              <Button
                type="button"
                variant={activeFilterCount > 0 ? 'secondary' : 'outline'}
                size="sm"
                className={cn(
                  'h-8 gap-1.5 text-xs',
                  activeFilterCount > 0 && 'border-[var(--brand)]/45 text-[var(--brand)]',
                )}
              >
                <SlidersHorizontal className="h-3.5 w-3.5" />
                筛选
                {activeFilterCount > 0 && (
                  <span className="inline-flex h-4 min-w-4 items-center justify-center rounded-full bg-[var(--brand)] px-1 text-[10px] font-semibold text-[var(--brand-fg)] tabular-nums">
                    {activeFilterCount}
                  </span>
                )}
              </Button>
            </PopoverTrigger>
            <PopoverContent align="end" className="w-72 space-y-3.5 p-3.5">
              <div className="flex items-center justify-between">
                <span className="text-xs font-semibold text-[var(--ink)]">多维度筛选</span>
                {activeFilterCount > 0 && (
                  <button
                    type="button"
                    onClick={() => {
                      setSourceFilters(new Set())
                      setDownloadFilter('all')
                    }}
                    className="text-[11px] font-medium text-[var(--brand)] hover:underline"
                  >
                    重置全部
                  </button>
                )}
              </div>

              <div className="space-y-1.5">
                <div className="text-[11px] font-medium text-[var(--ink-3)]">下载状态</div>
                <div className="grid grid-cols-3 gap-1">
                  {(
                    [
                      { id: 'all', label: '全部' },
                      { id: 'downloaded', label: '已下载' },
                      { id: 'undownloaded', label: '未下载' },
                    ] as { id: DownloadFilter; label: string }[]
                  ).map((opt) => (
                    <button
                      key={opt.id}
                      type="button"
                      onClick={() => setDownloadFilter(opt.id)}
                      className={cn(
                        'h-7 rounded-md border text-xs font-medium transition',
                        downloadFilter === opt.id
                          ? 'border-[var(--brand)] bg-[var(--brand-soft)] text-[var(--brand)]'
                          : 'border-[var(--border)] bg-[var(--bg-subtle)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                      )}
                    >
                      {opt.label}
                    </button>
                  ))}
                </div>
              </div>

              {sourceCounts.length > 0 && (
                <div className="space-y-1.5">
                  <div className="text-[11px] font-medium text-[var(--ink-3)]">漫画源（可多选）</div>
                  <div className="flex flex-wrap gap-1.5">
                    {sourceCounts.map(([src, cnt]) => {
                      const active = sourceFilters.has(src)
                      return (
                        <button
                          key={src}
                          type="button"
                          onClick={() => toggleSourceFilter(src)}
                          className={cn(
                            'inline-flex h-7 items-center gap-1.5 rounded-full border px-2.5 text-xs transition',
                            active
                              ? 'border-[var(--brand)] bg-[var(--brand-soft)] font-medium text-[var(--brand)]'
                              : 'border-[var(--border)] bg-[var(--bg-subtle)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                          )}
                        >
                          <span>{src}</span>
                          <span className="text-[10.5px] opacity-70 tabular-nums">{cnt}</span>
                        </button>
                      )
                    })}
                  </div>
                </div>
              )}
            </PopoverContent>
          </Popover>

          {/* 多选批量管理开关 */}
          <Button
            type="button"
            variant={selectionMode ? 'secondary' : 'outline'}
            size="sm"
            onClick={() => {
              if (selectionMode) exitSelectionMode()
              else setSelectionMode(true)
            }}
            className={cn(
              'h-8 gap-1.5 text-xs',
              selectionMode && 'border-[var(--brand)]/45 bg-[var(--brand-soft)] text-[var(--brand)]',
            )}
          >
            <CheckSquare className="h-3.5 w-3.5" />
            {selectionMode ? `退出多选 (${selectedKeys.size})` : '多选'}
          </Button>

          <Select value={sortMode} onValueChange={(v) => setSortMode(v as SortMode)}>
            <SelectTrigger className="h-8 w-[108px] text-xs">
              <SelectValue />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="recent">默认收藏</SelectItem>
              <SelectItem value="chapters">已下话数</SelectItem>
              <SelectItem value="title">标题 A-Z</SelectItem>
            </SelectContent>
          </Select>

          {/* 网格 / 列表双视图 */}
          <div className="inline-flex h-8 items-center rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)] p-0.5">
            <button
              type="button"
              onClick={() => setViewMode('grid')}
              aria-label="封面网格视图"
              className={cn(
                'flex h-7 w-7 items-center justify-center rounded-md transition',
                viewMode === 'grid'
                  ? 'bg-[var(--surface)] text-[var(--ink)] shadow-2xs'
                  : 'text-[var(--ink-3)] hover:text-[var(--ink)]',
              )}
            >
              <LayoutGrid className="h-3.5 w-3.5" />
            </button>
            <button
              type="button"
              onClick={() => setViewMode('list')}
              aria-label="紧凑列表视图"
              className={cn(
                'flex h-7 w-7 items-center justify-center rounded-md transition',
                viewMode === 'list'
                  ? 'bg-[var(--surface)] text-[var(--ink)] shadow-2xs'
                  : 'text-[var(--ink-3)] hover:text-[var(--ink)]',
              )}
            >
              <List className="h-3.5 w-3.5" />
            </button>
          </div>

          <Button
            type="button"
            size="sm"
            className="h-8"
            disabled={checkingUpdates}
            onClick={handleCheckUpdates}
          >
            <RefreshCw className={cn('h-3.5 w-3.5', checkingUpdates && 'animate-spin')} />
            {checkingUpdates ? '检测中...' : '一键追更'}
          </Button>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="h-8"
            onClick={() => setImportOpen(true)}
          >
            <Upload className="h-3.5 w-3.5" />
            导入 / 同步
          </Button>
        </div>
      </div>

      {/* 追更发现横幅 */}
      <AnimatePresence>
        {updates.length > 0 && (
          <motion.div
            initial={{ opacity: 0, y: -8 }}
            animate={{ opacity: 1, y: 0 }}
            exit={{ opacity: 0, y: -8 }}
            className="rounded-xl border border-[var(--brand)]/35 bg-[var(--surface)] p-4 shadow-sm"
          >
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2">
                <h3 className="text-sm font-semibold text-[var(--ink)]">
                  发现 {updates.length} 部漫画有新章节
                </h3>
                <Badge variant="brandSoft">UPDATE</Badge>
              </div>
              <Button size="sm" disabled={checkingUpdates} onClick={handleDownloadAllUpdates}>
                <Download className="h-3.5 w-3.5" />
                全部高速下载
              </Button>
            </div>
            <div className="grid grid-cols-1 gap-x-6 sm:grid-cols-2 lg:grid-cols-3">
              {updates.map((u) => (
                <div
                  key={shelfKey(u)}
                  className="flex items-center justify-between border-b border-[var(--border)] py-2"
                >
                  <div className="min-w-0 pr-2">
                    <div className="truncate text-sm font-medium text-[var(--ink)]">{u.title}</div>
                    <div className="text-[11px] text-[var(--ink-2)] tabular-nums">
                      {u.last_local ? `本地 #${u.last_local}` : '未下载'} → 最新 #{u.latest_remote}
                    </div>
                  </div>
                  <Badge variant="brandSoft" className="shrink-0 tabular-nums">
                    +{u.new_count}
                  </Badge>
                </div>
              ))}
            </div>
          </motion.div>
        )}
      </AnimatePresence>

      {/* 分组栏 + 活跃筛选条件芯片 + 多选快捷全选 */}
      <div className="flex flex-wrap items-center justify-between gap-2.5">
        <div className="flex flex-wrap items-center gap-1.5">
          {['All', ...groups].map((g) => {
            const active = activeGroup === g
            const cnt = groupCounts[g] || 0
            return (
              <button
                key={g}
                type="button"
                onClick={() => setActiveGroup(g)}
                className={cn(
                  'relative inline-flex h-7 items-center gap-1.5 rounded-full px-3 text-xs font-medium transition-colors',
                  active
                    ? 'text-[var(--bg)]'
                    : 'border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                )}
              >
                {active && (
                  <motion.span
                    layoutId="library-group-pill"
                    transition={{ type: 'spring', stiffness: 480, damping: 34 }}
                    className="absolute inset-0 -z-0 rounded-full bg-[var(--ink)]"
                  />
                )}
                <span className="relative z-10">{g === 'All' ? '全部' : g}</span>
                <span
                  className={cn(
                    'relative z-10 text-[10.5px] tabular-nums',
                    active ? 'opacity-75' : 'text-[var(--ink-3)]',
                  )}
                >
                  {cnt}
                </span>
              </button>
            )
          })}
          <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={() => setGroupDialogOpen(true)}
            className="h-7 rounded-full px-2.5 text-xs"
          >
            <Plus className="h-3.5 w-3.5" />
            新建分组
          </Button>
        </div>

        {/* 右侧：多选态全选控制 / 活跃筛选回显 */}
        <div className="flex flex-wrap items-center gap-2">
          {activeFilterCount > 0 && (
            <div className="flex flex-wrap items-center gap-1.5">
              {downloadFilter !== 'all' && (
                <Badge variant="brandSoft" className="gap-1">
                  {downloadFilter === 'downloaded' ? '已下载' : '未下载'}
                  <button
                    type="button"
                    onClick={() => setDownloadFilter('all')}
                    aria-label="移除下载状态筛选"
                  >
                    <X className="h-3 w-3" />
                  </button>
                </Badge>
              )}
              {Array.from(sourceFilters).map((src) => (
                <Badge key={src} variant="brandSoft" className="gap-1">
                  {src}
                  <button
                    type="button"
                    onClick={() => toggleSourceFilter(src)}
                    aria-label={`移除 ${src} 筛选`}
                  >
                    <X className="h-3 w-3" />
                  </button>
                </Badge>
              ))}
            </div>
          )}

          {selectionMode && filteredItems.length > 0 && (
            <div className="flex items-center gap-2 text-xs">
              <Button
                type="button"
                variant="outline"
                size="sm"
                className="h-7 px-2.5 text-xs"
                onClick={toggleSelectAllFiltered}
              >
                {allFilteredSelected ? '取消全选' : `全选当前 (${filteredItems.length})`}
              </Button>
              <span className="hidden text-[11px] text-[var(--ink-3)] sm:inline">
                支持 Shift 区间连选
              </span>
            </div>
          )}
        </div>
      </div>

      {/* 主体书架列表 / 网格 */}
      {loading ? (
        <div className="grid grid-cols-2 gap-x-4 gap-y-6 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
          {Array.from({ length: 12 }).map((_, i) => (
            <MangaCardSkeleton key={i} />
          ))}
        </div>
      ) : filteredItems.length === 0 ? (
        <div className="flex h-64 flex-col items-center justify-center rounded-xl border border-dashed border-[var(--border-strong)] bg-[var(--surface)]/55 text-center">
          <Bookmark className="mb-3 h-8 w-8 text-[var(--ink-3)] opacity-50" />
          <p className="text-sm font-medium text-[var(--ink)]">
            {filterQuery || activeFilterCount > 0 ? '没有符合条件的收藏漫画' : '当前分组还是空的'}
          </p>
          {(filterQuery || activeFilterCount > 0) && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="mt-3"
              onClick={clearAllFilters}
            >
              清空筛选条件
            </Button>
          )}
        </div>
      ) : viewMode === 'grid' ? (
        <div className="grid grid-cols-2 gap-x-4 gap-y-6 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
          {filteredItems.map((item, idx) => {
            const checked = selectedKeys.has(shelfKey(item))
            return (
              <motion.div
                key={shelfKey(item)}
                whileHover={{ y: -3 }}
                transition={{ type: 'spring', stiffness: 420, damping: 28 }}
                className="group relative flex flex-col"
              >
                <div className="relative">
                  <button
                    type="button"
                    onClick={(e) => {
                      if (selectionMode) {
                        toggleSelectItem(shelfKey(item), idx, e.shiftKey)
                      } else {
                        onSelectManga({
                          title: item.title,
                          url: item.url,
                          cover: item.cover,
                          genres: '',
                          source: item.source,
                        })
                      }
                    }}
                    className="block w-full text-left focus:outline-none"
                  >
                    <div
                      className={cn(
                        'relative aspect-[3/4.2] w-full overflow-hidden rounded-xl bg-[var(--bg-subtle)] shadow-[0_2px_10px_rgba(15,17,21,0.1)] ring-1 ring-inset transition-all duration-200 group-hover:shadow-[0_14px_28px_rgba(15,17,21,0.22)]',
                        checked
                          ? 'ring-2 ring-[var(--brand)] ring-offset-2 ring-offset-[var(--bg)]'
                          : 'ring-[var(--border)]',
                      )}
                    >
                      <SafeCover
                        cover={item.cover}
                        source={item.source}
                        title={item.title}
                        eager={idx < 12}
                        className="h-full w-full"
                      />

                      <div className="pointer-events-none absolute inset-x-0 bottom-0 h-16 bg-gradient-to-t from-[#111318]/82 via-[#111318]/35 to-transparent" />

                      {/* 非多选态才显示左上角克制分组标 */}
                      {!selectionMode && activeGroup === 'All' && item.group && (
                        <span className="absolute left-2 top-2 inline-flex h-[18px] items-center rounded-md bg-[#111318]/65 px-1.5 text-[10px] font-medium leading-none text-[#f4f5f7] backdrop-blur-sm">
                          {item.group}
                        </span>
                      )}

                      <div className="absolute inset-x-2 bottom-2 flex items-center justify-between gap-1.5 text-[10.5px] leading-none text-[#f2f3f5]">
                        <span className="truncate font-medium opacity-90">{item.source}</span>
                        {item.download_history?.last_chapter && (
                          <span className="shrink-0 rounded bg-[var(--brand)]/90 px-1.5 py-0.5 text-[10px] font-semibold tabular-nums text-[#fbfbf9]">
                            #{item.download_history.last_chapter}
                          </span>
                        )}
                      </div>
                    </div>
                  </button>

                  {/* 左上角多选圆框（多选态常驻，平时悬停浮现可随时开启多选） */}
                  <button
                    type="button"
                    aria-label={`选择 ${item.title}`}
                    aria-pressed={checked}
                    onClick={(e) => {
                      e.stopPropagation()
                      toggleSelectItem(shelfKey(item), idx, e.shiftKey)
                    }}
                    className={cn(
                      'absolute left-2 top-2 z-10 flex h-6 w-6 items-center justify-center rounded-md border shadow-sm transition-all duration-150',
                      checked
                        ? 'border-[var(--brand)] bg-[var(--brand)] text-[var(--brand-fg)] opacity-100'
                        : selectionMode
                          ? 'border-white/70 bg-[#111318]/60 text-transparent opacity-100 backdrop-blur-sm hover:border-[var(--brand)]'
                          : 'border-white/70 bg-[#111318]/60 text-transparent opacity-0 backdrop-blur-sm group-hover:opacity-100 hover:border-[var(--brand)]',
                    )}
                  >
                    <Check className="h-3.5 w-3.5 stroke-[3]" />
                  </button>

                  {/* 右上角单卡快捷菜单 */}
                  {!selectionMode && (
                    <Popover>
                      <PopoverTrigger asChild>
                        <button
                          type="button"
                          aria-label={`管理 ${item.title}`}
                          className="absolute right-2 top-2 z-10 flex h-7 w-7 items-center justify-center rounded-full bg-[#111318]/72 text-[#f2f3f5] opacity-0 backdrop-blur-md transition duration-150 hover:bg-[var(--brand)] group-hover:opacity-100 focus:opacity-100"
                        >
                          <MoreHorizontal className="h-4 w-4" />
                        </button>
                      </PopoverTrigger>
                      <PopoverContent align="end" className="w-44 p-1.5">
                        <div className="flex items-center gap-1.5 px-2 py-1 text-[11px] font-medium text-[var(--ink-3)]">
                          <FolderOpen className="h-3 w-3" />
                          移动到分组
                        </div>
                        <div className="space-y-0.5">
                          {groups.map((g) => (
                            <button
                              key={g}
                              type="button"
                              onClick={() => handleChangeGroup(item, g)}
                              className="flex w-full items-center justify-between rounded-md px-2 py-1.5 text-xs text-[var(--ink)] transition hover:bg-[var(--hover)]"
                            >
                              <span>{g}</span>
                              {item.group === g && <Check className="h-3.5 w-3.5 text-[var(--brand)]" />}
                            </button>
                          ))}
                        </div>
                        <Separator className="my-1.5" />
                        <button
                          type="button"
                          onClick={() => handleRemoveFavorite(item)}
                          className="flex w-full items-center gap-1.5 rounded-md px-2 py-1.5 text-xs font-medium text-[var(--err)] transition hover:bg-[var(--err)]/10"
                        >
                          <Trash2 className="h-3.5 w-3.5" />
                          移出书架
                        </button>
                      </PopoverContent>
                    </Popover>
                  )}
                </div>

                <button
                  type="button"
                  onClick={(e) => {
                    if (selectionMode) {
                      toggleSelectItem(shelfKey(item), idx, e.shiftKey)
                    } else {
                      onSelectManga({
                        title: item.title,
                        url: item.url,
                        cover: item.cover,
                        genres: '',
                        source: item.source,
                      })
                    }
                  }}
                  className="mt-2 px-0.5 text-left focus:outline-none"
                >
                  <h3 className="line-clamp-2 text-[13.5px] font-medium leading-snug text-[var(--ink)] transition-colors group-hover:text-[var(--brand)]">
                    {item.title}
                  </h3>
                  <p className="mt-0.5 truncate text-[11px] text-[var(--ink-3)] tabular-nums">
                    {item.download_history?.last_chapter
                      ? `已下至第 ${item.download_history.last_chapter} 话`
                      : `收藏于 ${item.added_at}`}
                  </p>
                </button>
              </motion.div>
            )
          })}
        </div>
      ) : (
        /* 紧凑列表视图：行首原生集成 shadcn Checkbox 支持多选 + 全选表头 */
        <div className="overflow-hidden rounded-xl border border-[var(--border)] bg-[var(--surface)]">
          <div className="flex items-center justify-between border-b border-[var(--border)] bg-[var(--bg-subtle)]/65 px-4 py-2 text-[11px] font-medium text-[var(--ink-3)]">
            <div className="flex items-center gap-3">
              <Checkbox
                checked={allFilteredSelected}
                onCheckedChange={toggleSelectAllFiltered}
                aria-label="全选当前列表"
              />
              <span>作品与源站</span>
            </div>
            <span className="hidden sm:inline">分组与操作</span>
          </div>

          <div className="divide-y divide-[var(--border)]">
            {filteredItems.map((item, idx) => {
              const checked = selectedKeys.has(shelfKey(item))
              return (
                <div
                  key={shelfKey(item)}
                  className={cn(
                    'group flex flex-col gap-3 px-4 py-2.5 transition-colors sm:flex-row sm:items-center',
                    checked ? 'bg-[var(--brand-soft)]/70' : 'hover:bg-[var(--hover)]',
                  )}
                >
                  <div className="flex min-w-0 flex-1 items-center gap-3">
                    <Checkbox
                      checked={checked}
                      onCheckedChange={() => toggleSelectItem(shelfKey(item), idx, false)}
                      onClick={(e) => {
                        if (e.shiftKey) {
                          e.preventDefault()
                          toggleSelectItem(shelfKey(item), idx, true)
                        }
                      }}
                      aria-label={`选择 ${item.title}`}
                    />
                    <button
                      type="button"
                      onClick={(e) => {
                        if (selectionMode) {
                          toggleSelectItem(shelfKey(item), idx, e.shiftKey)
                        } else {
                          onSelectManga({
                            title: item.title,
                            url: item.url,
                            cover: item.cover,
                            genres: '',
                            source: item.source,
                          })
                        }
                      }}
                      className="flex min-w-0 flex-1 items-center gap-3 text-left"
                    >
                      <SafeCover
                        cover={item.cover}
                        source={item.source}
                        title={item.title}
                        className="h-14 w-10 shrink-0 rounded-md ring-1 ring-[var(--border)]"
                      />
                      <div className="min-w-0 flex-1">
                        <div className="truncate text-sm font-medium text-[var(--ink)] transition-colors group-hover:text-[var(--brand)]">
                          {item.title}
                        </div>
                        <div className="mt-0.5 flex flex-wrap items-center gap-2 text-[11px] text-[var(--ink-3)] tabular-nums">
                          <span className="font-medium text-[var(--ink-2)]">{item.source}</span>
                          <span>·</span>
                          <span>
                            {item.download_history?.last_chapter
                              ? `已下至第 ${item.download_history.last_chapter} 话`
                              : `收藏于 ${item.added_at}`}
                          </span>
                        </div>
                      </div>
                    </button>
                  </div>

                  <div className="flex shrink-0 items-center gap-2">
                    <Select
                      value={item.group || groups[0] || '追更中'}
                      onValueChange={(g) => handleChangeGroup(item, g)}
                    >
                      <SelectTrigger className="h-8 w-[104px] text-xs">
                        <SelectValue />
                      </SelectTrigger>
                      <SelectContent>
                        {groups.map((g) => (
                          <SelectItem key={g} value={g}>
                            {g}
                          </SelectItem>
                        ))}
                      </SelectContent>
                    </Select>
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-sm"
                      onClick={() => handleRemoveFavorite(item)}
                      aria-label={`移出 ${item.title}`}
                      className="h-8 w-8 hover:bg-[var(--err)]/12 hover:text-[var(--err)]"
                    >
                      <Trash2 className="h-3.5 w-3.5" />
                    </Button>
                  </div>
                </div>
              )
            })}
          </div>
        </div>
      )}

      {/* 物理悬浮批量操作胶囊：勾选任意书架作品后平滑弹出 */}
      <AnimatePresence>
        {selectedKeys.size > 0 && (
          <motion.div
            initial={{ opacity: 0, y: 24, scale: 0.96 }}
            animate={{ opacity: 1, y: 0, scale: 1 }}
            exit={{ opacity: 0, y: 20, scale: 0.96 }}
            transition={{ type: 'spring', stiffness: 420, damping: 30 }}
            className="fixed bottom-16 left-1/2 z-40 flex -translate-x-1/2 items-center gap-2.5 rounded-full border border-[var(--border-strong)] bg-[var(--surface)]/96 px-4 py-2 shadow-2xl backdrop-blur-xl md:bottom-6"
          >
            <span className="text-xs font-semibold text-[var(--ink)] tabular-nums">
              已选 {selectedKeys.size} 部
            </span>

            <Popover open={batchMoveOpen} onOpenChange={setBatchMoveOpen}>
              <PopoverTrigger asChild>
                <Button
                  type="button"
                  size="sm"
                  disabled={batchMoving}
                  className="h-7 rounded-full px-3 text-xs"
                >
                  <FolderInput className="h-3.5 w-3.5" />
                  移动到分组
                </Button>
              </PopoverTrigger>
              <PopoverContent side="top" align="center" className="w-44 p-1.5">
                <div className="px-2 py-1 text-[11px] font-medium text-[var(--ink-3)]">
                  选择目标分组
                </div>
                <div className="space-y-0.5">
                  {groups.map((g) => (
                    <button
                      key={g}
                      type="button"
                      onClick={() => handleBatchMoveGroup(g)}
                      className="flex w-full items-center justify-between rounded-md px-2.5 py-1.5 text-xs text-[var(--ink)] transition hover:bg-[var(--hover)]"
                    >
                      <span>{g}</span>
                    </button>
                  ))}
                </div>
              </PopoverContent>
            </Popover>

            <FlipDangerButton
              label="批量移出"
              confirmLabel="确认移出"
              disabled={batchMoving}
              icon={<Trash2 className="h-3.5 w-3.5" />}
              onConfirm={handleBatchRemove}
              className="h-7 rounded-full px-3"
            />

            <button
              type="button"
              onClick={exitSelectionMode}
              aria-label="退出多选"
              className="rounded-full p-1 text-[var(--ink-3)] transition hover:bg-[var(--hover)] hover:text-[var(--ink)]"
            >
              <X className="h-3.5 w-3.5" />
            </button>
          </motion.div>
        )}
      </AnimatePresence>

      {/* 新建分组 Dialog */}
      <Dialog open={groupDialogOpen} onOpenChange={setGroupDialogOpen}>
        <DialogContent className="sm:max-w-[380px]">
          <DialogHeader>
            <DialogTitle>新建书架分组</DialogTitle>
            <DialogDescription>输入分组名称以便分类管理收藏漫画</DialogDescription>
          </DialogHeader>
          <form onSubmit={handleCreateGroup} className="space-y-4">
            <div className="space-y-1.5">
              <Label htmlFor="new-group-name">分组名称</Label>
              <Input
                id="new-group-name"
                autoFocus
                value={newGroupName}
                onChange={(e) => setNewGroupName(e.target.value)}
                placeholder="例如：正在追更 / 完结精品"
              />
            </div>
            <DialogFooter>
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => setGroupDialogOpen(false)}
              >
                取消
              </Button>
              <Button type="submit" size="sm" disabled={creatingGroup || !newGroupName.trim()}>
                {creatingGroup ? '创建中...' : '创建分组'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* 导入 / 同步 Dialog */}
      <Dialog open={importOpen} onOpenChange={setImportOpen}>
        <DialogContent className="sm:max-w-[520px]">
          <DialogHeader>
            <DialogTitle>导入与源站同步</DialogTitle>
            <DialogDescription>
              支持粘贴漫画详情页 URL 批量导入，或从已配置 Cookie 的源站同步远程书架
            </DialogDescription>
          </DialogHeader>

          <div className="space-y-5">
            <div className="space-y-2.5">
              <Label htmlFor="import-urls">批量粘贴漫画链接</Label>
              <Textarea
                id="import-urls"
                rows={4}
                value={importText}
                onChange={(e) => setImportText(e.target.value)}
                placeholder="每行一个漫画详情页 URL..."
                className="font-mono text-xs"
              />
              <Button
                type="button"
                size="sm"
                disabled={importing || !importText.trim()}
                onClick={handleImportURLs}
              >
                {importing ? '解析中...' : '解析并加入书架'}
              </Button>
            </div>

            <Separator />

            <div className="space-y-2.5">
              <Label>从源站账号同步书架</Label>
              <div className="flex items-center gap-2">
                <Select value={syncSource} onValueChange={setSyncSource}>
                  <SelectTrigger className="flex-1">
                    <SelectValue placeholder="选择支持同步的源站..." />
                  </SelectTrigger>
                  <SelectContent>
                    {remoteSources.map((s) => (
                      <SelectItem key={s.name} value={s.name}>
                        {s.name}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  disabled={importing || !syncSource}
                  onClick={handleSyncSource}
                >
                  立即同步
                </Button>
              </div>
            </div>
          </div>
        </DialogContent>
      </Dialog>
    </div>
  )
}
