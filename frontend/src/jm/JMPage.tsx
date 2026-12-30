import { useEffect, useRef, useState } from 'react'
import { BookPlus, Search } from 'lucide-react'
import { req } from '@/api/client'
import { MangaCard, MangaCardSkeleton } from '@/components/MangaCard'
import { SegmentedControl } from '@/components/dawmui/PhysicalPrimitives'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { PaginationBar } from '@/components/ui/pagination'
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select'
import type { MangaCard as Card } from '@/types'
import {
  albumId, browseHint, canBrowse, counts, listingState, parseCards, parseFavorites, parseGroups, parseImport, validNumber,
  type ImportResult, type Listing, type Notify, type Selection,
} from './contract'
import { JMSection, useJMRead, type Session } from './JMSection'

const kinds = [
  { value: 'ranking', label: '排行榜' }, { value: 'weekly', label: '每周推荐' },
  { value: 'category', label: '分类' }, { value: 'tag', label: '标签' },
  { value: 'id', label: '编号' }, { value: 'favorites', label: 'JM 收藏' },
]
const periods = [
  { value: 'day', label: '日榜' }, { value: 'week', label: '周榜' },
  { value: 'month', label: '月榜' }, { value: 'all', label: '总榜' },
]
const grid = 'grid grid-cols-2 gap-x-4 gap-y-7 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6 [&>*]:min-w-0'
type Open = (manga: Card) => void

export function JMPage({ onSelectManga, onNotify }: { onSelectManga: Open; onNotify: Notify }) {
  return (
    <div className="mx-auto max-w-[1440px] space-y-4 px-4 py-6 sm:px-8">
      <h1 className="text-2xl font-semibold tracking-tight">JM 专区</h1>
      <JMSection controls onNotify={onNotify}>
        {session => <Browser session={session} open={onSelectManga} />}
      </JMSection>
    </div>
  )
}

function Browser({ session, open }: { session: Session; open: Open }) {
  const { identity, locked } = session
  const [selected, setSelected] = useState('')
  const options = kinds.filter(({ value }) => canBrowse(identity, value))
  const current = options.find(o => o.value === selected) ?? options[0]
  if (!current) return <p className="text-sm text-[var(--ink-2)]">当前没有可用的 JM 栏目。</p>
  return (
    <section className="space-y-5 border-t border-[var(--border)] pt-4" aria-label="JM 发现">
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        <SegmentedControl value={current.value} options={options} onChange={v => { if (!locked) setSelected(v) }}
          className="max-w-full flex-wrap [&>button]:min-h-9" />
        {current.value !== 'favorites' && <p className="text-sm text-[var(--ink-2)]">{browseHint(identity)}</p>}
      </div>
      {current.value === 'favorites'
        ? <Favorites session={session} open={open} />
        : <Discover key={current.value} kind={current.value} label={current.label} session={session} open={open} />}
    </section>
  )
}

function Discover({ kind, label, session, open }: { kind: string; label: string; session: Session; open: Open }) {
  const [draft, setDraft] = useState('')
  const [query, setQuery] = useState('')
  const [period, setPeriod] = useState('week')
  const [page, setPage] = useState(1)
  const [validation, setValidation] = useState('')
  const isId = kind === 'id'
  const params = new URLSearchParams({ kind, q: query, period, page: String(page) })
  const path = isId && !query ? null : `/api/jm/browse?${params}`
  const read = useJMRead(path, parseCards, session.revision)
  return (
    <div className="space-y-4">
      {kind === 'ranking' && (
        <SegmentedControl options={periods} value={period} className="flex-wrap [&>button]:min-h-9"
          onChange={value => { setPage(1); setPeriod(value) }} />
      )}
      {(isId || kind === 'tag' || kind === 'category') && (
        <form className="flex max-w-lg flex-wrap items-end gap-2" onSubmit={event => {
          event.preventDefault()
          const q = draft.trim()
          if (isId && !validNumber(q)) return setValidation('请输入 1 至 32 位数字，编号不能全为 0。')
          if (new TextEncoder().encode(q).length > 1024) return setValidation('关键词过长，请缩短后再查找。')
          setValidation('')
          if (q === query && page === 1) read.retry()
          setQuery(q)
          setPage(1)
        }}>
          <label className="min-w-32 flex-1 space-y-1 text-sm">
            <span>JM {label}</span>
            <Input inputMode={isId ? 'numeric' : 'text'} value={draft} aria-invalid={!!validation}
              placeholder={isId ? '填写作品编号' : `输入${label}名称，留空浏览全部`}
              onChange={event => { setDraft(event.target.value); setValidation('') }} />
          </label>
          <Button type="submit"><Search />查找</Button>
          {validation && <p role="alert" className="w-full text-sm text-destructive">{validation}</p>}
          {query && <p className="w-full break-all text-sm text-[var(--ink-2)]">当前结果：{query}</p>}
        </form>
      )}
      {path && <Results kind={kind} read={read} open={open} page={page} onPage={setPage} locked={session.locked} />}
    </div>
  )
}

function Results({ kind, read, open, page, onPage, locked }: {
  read: { loading: boolean; failed?: boolean; data?: Listing; retry: () => void }
  kind: string; open: Open; page: number; onPage: (n: number) => void; locked: boolean
}) {
  if (read.loading && !read.data?.items.length) return (
    <div className={grid} role="status" aria-label="正在读取作品">
      {Array.from({ length: 6 }, (_, i) => <MangaCardSkeleton key={i} />)}
    </div>
  )
  const items = read.data?.items ?? []
  const { message, showPages, showBack } = listingState(kind, page, read)
  return (
    <>
      {read.loading ? <p role="status" className="text-sm">正在重新读取…</p> : read.failed || read.data?.partial ? (
        <div role={read.failed ? 'alert' : 'status'} className="flex flex-wrap items-center gap-2 text-sm">
          {message}
          <Button variant="outline" disabled={locked} onClick={read.retry}>重新读取</Button>
          {showBack && <Button variant="ghost" disabled={locked} onClick={() => onPage(1)}>返回第一页</Button>}
        </div>
      ) : message && <p role="status" className="py-8 text-center text-sm text-[var(--ink-2)]">{message}</p>}
      {items.length > 0 && (
        <div className={grid}>
          {items.map(card => <MangaCard key={card.url} manga={card} onClick={() => { if (!locked) open(card) }}
            subtitle={`JM ${albumId(card)}${card.genres ? ` · ${card.genres}` : ''}`} />)}
        </div>
      )}
      {showPages && (
        <PaginationBar page={page} disabled={locked} hasNext={items.length > 0} onPageChange={onPage} />
      )}
    </>
  )
}

function Favorites({ session, open }: { session: Session; open: Open }) {
  const [folder, setFolder] = useState('')
  const [group, setGroup] = useState('')
  const [page, setPage] = useState(1)
  const { identity, locked, revision } = session
  const params = new URLSearchParams({ folder, page: String(page) })
  const read = useJMRead(`/api/jm/favorites?${params}`, parseFavorites, revision, identity)
  const local = useJMRead('/api/favorites', parseGroups, revision)
  const folders = [{ id: '', name: '全部收藏' }, ...(read.data?.folders ?? [])]
  const folderName = folders.find(f => f.id === folder)?.name
  const groups = local.data?.groups ?? []
  const selected = groups.includes(group) ? group : ''
  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-end gap-3">
        <div className="w-full min-w-0 space-y-1 text-sm sm:w-56">
          <span>JM 收藏夹</span>
          <Select disabled={locked || !read.data} value={`f:${folder}`} onValueChange={v => { setFolder(v.slice(2)); setPage(1) }}>
            <SelectTrigger aria-label="JM 收藏夹"><SelectValue /></SelectTrigger>
            <SelectContent>{folders.map(f => <SelectItem key={f.id} value={`f:${f.id}`}>{f.name}</SelectItem>)}</SelectContent>
          </Select>
        </div>
        {read.failed && folder && <Button variant="outline" onClick={() => { setFolder(''); setPage(1) }}>返回全部收藏</Button>}
        {local.failed || (!local.loading && !groups.length) ? (
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <span role={local.failed ? 'alert' : 'status'}>{local.failed ? '暂时无法读取本站书架分组。' : '本站书架暂无分组。'}</span>
            <Button variant="ghost" disabled={locked} onClick={local.retry}>重新读取分组</Button>
          </div>
        ) : (
          <div className="w-full min-w-0 space-y-1 text-sm sm:w-56">
            <span>导入到本站书架分组</span>
            <Select disabled={locked || local.loading} value={selected} onValueChange={setGroup}>
              <SelectTrigger aria-label="本站书架分组"><SelectValue placeholder={local.loading ? '正在读取…' : '选择分组'} /></SelectTrigger>
              <SelectContent>{groups.map(name => <SelectItem key={name} value={name}>{name}</SelectItem>)}</SelectContent>
            </Select>
          </div>
        )}
      </div>
      {read.data && folderName && selected && (
        <ImportPreview key={JSON.stringify([revision, folder, group, page])} session={session} folderName={folderName}
          selection={{ folder, group, page }} />
      )}
      <Results kind="favorites" read={{ ...read, retry: session.refresh }} page={page} onPage={setPage} open={open} locked={locked} />
    </div>
  )
}

function ImportPreview({ session, folderName, selection }: { session: Session; folderName: string; selection: Selection }) {
  const [preview, setPreview] = useState<ImportResult>()
  const [loading, setLoading] = useState(false)
  const [failed, setFailed] = useState(false)
  const active = useRef<AbortController | null>(null)
  useEffect(() => () => active.current?.abort(), [])
  const { identity, locked, ask } = session
  const { page, group } = selection
  async function load() {
    if (locked || active.current) return
    const controller = new AbortController()
    active.current = controller
    setLoading(true)
    setFailed(false)
    try {
      const result = await req<ImportResult>('/api/jm/import', {
        method: 'POST', redirect: 'error', signal: AbortSignal.any([controller.signal, AbortSignal.timeout(30000)]),
        body: JSON.stringify({ ...selection, epoch: identity.epoch, action: 'preview' }),
      })
      if (!controller.signal.aborted) setPreview(parseImport(result))
    } catch {
      if (!controller.signal.aborted) setFailed(true)
    } finally {
      active.current = null
      if (!controller.signal.aborted) setLoading(false)
    }
  }
  const target = `JM 收藏夹「${folderName}」第 ${page} 页 → 本站「${group}」`
  return (
    <div className="max-w-2xl space-y-2 text-sm [overflow-wrap:anywhere]">
      {preview ? (
        <>
          <p>{target}</p>
          <p role="status" className="font-medium tabular-nums">导入预览 · {counts(preview)}</p>
          {!!preview.items.length && <ul className="max-h-40 space-y-1 overflow-y-auto text-[var(--ink-2)]">
            {preview.items.map(item => <li key={item.url}>JM {albumId(item)} · {item.title}</li>)}
          </ul>}
          <div className="flex flex-wrap gap-2">
            <Button variant="outline" disabled={locked} onClick={() => setPreview(undefined)}>取消预览</Button>
            <Button disabled={locked || !preview.added} onClick={() => ask({
              label: '导入本站书架', target: `${target}\n${counts(preview)}\n只追加本站书架，不更改 JM 收藏。`,
              fields: { action: 'confirm', ...selection, preview_id: preview.preview_id },
              onSuccess: () => setPreview(undefined),
            })}><BookPlus />导入本站书架</Button>
          </div>
        </>
      ) : (
        <Button variant="outline" disabled={locked || loading} onClick={load}>
          {loading ? '正在核对本站书架…' : `预览第 ${page} 页导入`}
        </Button>
      )}
      {failed && <p role="alert" className="text-destructive">暂时无法预览，未提交导入。请先刷新 JM 状态，再核对收藏夹和分组。</p>}
    </div>
  )
}
