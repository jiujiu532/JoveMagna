import { useEffect, useEffectEvent, useRef, useState } from 'react'
import { useIsPresent } from 'framer-motion'
import { BookOpen, Check, ChevronDown, ChevronLeft, ChevronRight, Library, RefreshCw, Search } from 'lucide-react'
import { formatBytes, req } from '@/api/client'
import { MangaCard, MangaCardSkeleton } from '@/components/MangaCard'
import { SegmentedControl } from '@/components/dawmui/PhysicalPrimitives'
import { Button } from '@/components/ui/button'
import { Command, CommandEmpty, CommandInput, CommandItem, CommandList } from '@/components/ui/command'
import { Input } from '@/components/ui/input'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover'
import type { MangaCard as Manga, SourceInfo } from '@/types'
import {
  catalogQuery, checkedCatalog, defaultFilters, pageSize, serverMessage, updatedAt,
  type CatalogResult, type Notify,
} from './model'

interface Props {
  onSelectManga: (manga: Manga) => void
  onNotify: Notify
}

const posterGrid = 'grid grid-cols-2 gap-x-4 gap-y-6 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6'

function Filter({ label, value, options, onChange }: {
  label: string
  value: string
  options: string[]
  onChange: (next: string) => void
}) {
  const [open, setOpen] = useState(false)
  const all = `全部${label}`
  return (
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger asChild>
        <Button
          type="button" variant={value ? 'secondary' : 'outline'} aria-label={`${label}：${value || all}`}
          className="h-auto min-h-11 min-w-0 max-w-full justify-between whitespace-normal text-xs sm:min-h-9"
        >
          <span className="[overflow-wrap:anywhere]">{value || all}</span>
          <ChevronDown aria-hidden />
        </Button>
      </PopoverTrigger>
      <PopoverContent align="start" collisionPadding={12} className="max-w-[calc(100vw-1.5rem)] p-0">
        <Command label={`选择${label}`}>
          <CommandInput placeholder={`查找${label}`} />
          <CommandList className="max-h-[min(18rem,45dvh)]">
            <CommandEmpty>没有匹配的{label}</CommandEmpty>
            {['', ...options].map((item) => (
              <CommandItem
                key={item} value={item || all} className="min-h-11 sm:min-h-9"
                onSelect={() => {
                  onChange(item)
                  setOpen(false)
                }}
              >
                <span className="min-w-0 flex-1 [overflow-wrap:anywhere]">{item || all}</span>
                {item === value && <><Check aria-hidden /><span className="sr-only">已选中</span></>}
              </CommandItem>
            ))}
          </CommandList>
        </Command>
      </PopoverContent>
    </Popover>
  )
}

export function CatalogPage({ onSelectManga, onNotify }: Props) {
  const present = useIsPresent()
  const [filters, setFilters] = useState(defaultFilters)
  const [sources, setSources] = useState<string[]>([])
  const [reload, setReload] = useState(0)
  const [snapshot, setSnapshot] = useState<{ query: string; data: CatalogResult }>()
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState('')
  const { q, source, tag, shelf, offset } = filters
  const query = catalogQuery(filters)
  const heading = useRef<HTMLHeadingElement>(null)
  const reportSourceError = useEffectEvent(() => onNotify('来源列表暂不可用，可按已载入作品的来源筛选', 'info'))
  const data = snapshot?.query === query ? snapshot.data : undefined
  const filtered = !!(q || source || tag || shelf)
  const change = (patch: Partial<typeof filters>) => setFilters({ ...filters, offset: 0, ...patch })
  const turnPage = (offset: number) => {
    change({ offset })
    heading.current?.focus({ preventScroll: true })
    heading.current?.scrollIntoView({ block: 'start' })
  }

  // 来源清单与本地检索相互独立；停用的旧来源仍可由已收录作品选中。
  useEffect(() => {
    if (!present) return
    const request = new AbortController()
    req<SourceInfo[]>('/api/sources', { signal: AbortSignal.any([request.signal, AbortSignal.timeout(10_000)]) })
      .then((list) => {
        if (!request.signal.aborted) setSources(list.map((item) => item.name))
      })
      .catch(() => {
        if (!request.signal.aborted) reportSourceError()
      })
    return () => request.abort()
  }, [present, reload])

  useEffect(() => {
    if (!present) return
    const request = new AbortController()
    setLoading(true)
    setError('')
    const timer = window.setTimeout(async () => {
      try {
        const response = await req<CatalogResult>(`/api/catalog?${query}`, {
          signal: AbortSignal.any([request.signal, AbortSignal.timeout(15_000)]),
        })
        if (request.signal.aborted) return
        const next = checkedCatalog(response)
        setSnapshot({ query, data: next })
        if (next.enabled && offset && offset >= next.total) {
          setFilters((current) => ({ ...current, offset: 0 }))
        }
      } catch (err) {
        if (!request.signal.aborted) setError(serverMessage(err) || '暂时无法读取本地目录，请重试。')
      } finally {
        if (!request.signal.aborted) setLoading(false)
      }
    }, q.trim() ? 220 : 0)
    return () => {
      window.clearTimeout(timer)
      request.abort()
    }
  }, [present, query, reload, q, offset])

  const known = snapshot?.data.enabled ? snapshot.data : undefined
  const sourceOptions = [...new Set([...sources, ...(known?.items.map((item) => item.source) ?? []), source].filter(Boolean))]
  const tags = [...new Set([...(known?.tags ?? []), tag].filter(Boolean))]
  const refresh = () => setReload((n) => n + 1)
  const disabled = data?.enabled === false
  const storage = (bytes: number) => Number.isFinite(bytes) && bytes >= 0 ? formatBytes(bytes) : '暂不可用'

  return (
    <section className="mx-auto max-w-[1440px] space-y-5 px-4 pt-5 sm:px-8" aria-label="本地作品目录">
      <header className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-2.5">
          <Library className="size-4 text-[var(--brand)]" aria-hidden />
          <h1 ref={heading} tabIndex={-1} className="scroll-mt-24 text-[15px] font-semibold">作品目录</h1>
          <span role="status" className="text-xs text-[var(--ink-2)] tabular-nums">
            {loading ? '正在检索…' : disabled ? '未启用' : data ? `找到 ${data.total} 部` : '暂不可用'}
          </span>
        </div>
        <Button type="button" size="sm" variant="ghost" onClick={refresh} disabled={loading} className="h-11 sm:h-9">
          <RefreshCw aria-hidden className={loading ? 'motion-safe:animate-spin' : ''} />刷新目录
        </Button>
      </header>

      {!disabled && (
        <div className="flex flex-wrap items-center gap-2" role="search" aria-label="检索本地目录">
          <div className="relative min-w-0 basis-full sm:flex-1 sm:basis-56">
            <Search className="pointer-events-none absolute top-1/2 left-3 size-4 -translate-y-1/2 text-[var(--ink-2)]" aria-hidden />
            <Input type="search" aria-label="作品名或别名" placeholder="搜索已收录的作品名或别名" autoComplete="off"
              value={q} onChange={(e) => change({ q: e.target.value })} className="h-11 pl-9 text-base sm:h-9 sm:text-sm" />
          </div>
          <Filter label="来源" value={source} options={sourceOptions} onChange={(source) => change({ source })} />
          <Filter label="标准标签" value={tag} options={tags} onChange={(tag) => change({ tag })} />
          <SegmentedControl
            value={shelf ? 'shelf' : 'all'} onChange={(next) => change({ shelf: next === 'shelf' })}
            options={[{ value: 'all', label: '全部收录' }, { value: 'shelf', label: '仅看书架' }]}
            className="[&_button]:min-h-10 sm:[&_button]:min-h-7.5"
          />
          {filtered && <Button type="button" size="sm" variant="ghost" className="h-11 sm:h-9" onClick={() => setFilters(defaultFilters)}>清空条件</Button>}
        </div>
      )}

      {snapshot && (
        <div className="flex flex-wrap gap-x-5 gap-y-1 text-xs leading-relaxed text-[var(--ink-2)] tabular-nums">
          <span>服务器临时阅读缓存 {storage(snapshot.data.cache_bytes)}</span>
          <span>长期保留的手动下载 {storage(snapshot.data.download_bytes)}</span>
          <span>收录作品不会自动下载正文。</span>
        </div>
      )}
      {known?.write_failed && <p role="alert" className="text-sm">最近的目录更新未能保存。请检查服务器剩余空间和写入权限，手动下载不会被自动清理。</p>}
      {error && (
        <div role="alert" className="flex flex-wrap items-center gap-2 text-sm text-[var(--err)] [overflow-wrap:anywhere]">
          <span>{error}{data && ' 当前显示上次读取的结果。'}</span>
          <Button type="button" variant="outline" size="sm" onClick={refresh}>重试</Button>
        </div>
      )}
      {loading && !data && (
        <div aria-hidden className={posterGrid}>
          {Array.from({ length: 6 }, (_, i) => <MangaCardSkeleton key={i} />)}
        </div>
      )}
      {(disabled || (data?.enabled && !data.items.length && !loading && !error)) && (
        <div className="space-y-2 py-12 text-center text-sm text-[var(--ink-2)]">
          <BookOpen className="mx-auto size-6" aria-hidden />
          <p className="font-medium text-[var(--ink)]">
            {disabled ? '本地目录未启用' : filtered ? '目录中没有符合这些条件的作品' : '还没有收录作品'}
          </p>
          {disabled ? '仍可以在发现页搜索，或打开已有书架。' : filtered ? (
            <Button type="button" variant="outline" size="sm" onClick={() => setFilters(defaultFilters)}>查看全部收录</Button>
          ) : '在发现页搜索、浏览作品，或将作品加入书架后再来查看。'}
        </div>
      )}
      {data?.enabled && data.items.length > 0 && (
        <ul className={posterGrid} aria-label="检索结果" aria-busy={loading}>
          {data.items.map((item) => (
            <li key={item.work_id} className="min-w-0 [overflow-wrap:anywhere] [&>button]:w-full [&_h3]:line-clamp-none [&_p]:whitespace-normal [&_p]:text-[var(--ink-2)]">
              <MangaCard
                manga={item} onClick={() => onSelectManga(item)} badge={item.favorited ? '在书架' : undefined}
                subtitle={item.tags?.join(' · ') || '暂无标准标签'}
              />
              <div className="mt-1 flex flex-wrap gap-x-2 px-0.5 text-xs leading-relaxed text-[var(--ink-2)] tabular-nums">
                <span>{item.chapter_count > 0 ? `已收录 ${item.chapter_count} 话` : '章节待补全'}</span>
                <span>资料更新 <time dateTime={item.updated_at}>{updatedAt(item.updated_at)}</time></span>
              </div>
            </li>
          ))}
        </ul>
      )}
      {data?.enabled && data.total > pageSize && (
        <nav aria-label="目录翻页" className="flex flex-wrap items-center justify-center gap-3 border-t border-[var(--border)] pt-5">
          <Button type="button" variant="outline" disabled={loading || !offset} onClick={() => turnPage(offset - pageSize)}>
            <ChevronLeft aria-hidden />上一页
          </Button>
          <span className="text-xs tabular-nums">{offset / pageSize + 1} / {Math.ceil(data.total / pageSize)}</span>
          <Button type="button" variant="outline" disabled={loading || offset + pageSize >= data.total} onClick={() => turnPage(offset + pageSize)}>
            下一页<ChevronRight aria-hidden />
          </Button>
        </nav>
      )}
    </section>
  )
}
