import { useCallback, useEffect, useRef, useState } from 'react'
import { useIsPresent } from 'framer-motion'
import { ArrowRight, Check, Link2, Pencil, Plus, RefreshCw, Tags, Undo2 } from 'lucide-react'
import { req } from '@/api/client'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle, DialogTrigger } from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Skeleton } from '@/components/ui/skeleton'
import type { MangaInfo } from '@/types'
import { accepted, checkedPanel, serverMessage, updatedAt, type Notify, type TagChange, type TagEvidence, type TagPanel } from './model'

interface Props {
  manga: MangaInfo
  onNotify: Notify
  onShelfChange?: (favorited: boolean) => void
}

type Save = (change: TagChange) => Promise<boolean>
type Busy = 'load' | TagChange['action'] | null
const pendingText = {
  load: '正在读取标签…', preview: '正在读取发布页…', confirm: '正在确认关联…',
  unlink: '正在更新关联…', correct: '正在保存标签…', reset: '正在恢复标签…',
}
const kindText = { official: '官方发布页', source: '漫画源', manual: '本人标注' }
const reasonText: Record<string, string> = {
  supplement: '来源补充', duplicate: '相同标签已收录', conflict: '与已采用的状态冲突',
  corrected: '已由本人纠正', preview: '待确认', history: '历史记录',
}
const statusText: Record<string, string> = {
  confirmed: '已关联官方发布页', preview: '发布页待确认', unmatched: '未关联官方发布页',
  missing: '官网未找到这部作品', unavailable: '官网暂时不可用', disabled: '标签功能未启用',
}

function OfficialPage({ panel, save, disabled }: { panel: TagPanel; save: Save; disabled: boolean }) {
  const [link, setLink] = useState('')
  const [unlinking, setUnlinking] = useState(false)
  const preview = panel.status === 'preview'
  const confirmed = panel.status === 'confirmed'
  const official_url = panel.official_url
  const candidate = panel.evidence.filter((entry) => entry.reason === 'preview').map((entry) => entry.raw)
  const invalidLink = !!link.trim() && !link.trim().startsWith('https://www.webtoons.com/')
  return (
    <section className="min-w-0 space-y-3" aria-label="官方发布页">
      <div className="flex flex-wrap items-center gap-2">
        <Link2 className="size-4" aria-hidden />
        <h3 className="text-sm font-semibold">{statusText[panel.status] || '官方发布页'}</h3>
      </div>
      {(preview || confirmed) && (
        <div className="space-y-1 text-sm">
          <p className="font-medium">{panel.official_title}</p>
          <p className="select-text text-xs text-[var(--ink-2)]">{official_url}</p>
          {panel.official_tags === 'missing' && <p>发布页未提供标签信息。</p>}
          {panel.official_tags === 'empty' && <p>发布页的标签列表为空。</p>}
        </div>
      )}
      {preview ? (
        <div className="space-y-2 text-sm">
          {candidate.length > 0 && <p>待确认原词：{candidate.join('、')}</p>}
          <p>请核对书名和版本。确认后才会采用该页，并替换已有的官方关联。</p>
          <div className="flex flex-wrap gap-2">
            <Button type="button" disabled={disabled} onClick={() => save({ action: 'confirm', official_url })}>
              <Check aria-hidden />确认是同一作品
            </Button>
            <Button type="button" variant="outline" disabled={disabled} onClick={() => save({ action: 'unlink', official_url })}>
              放弃候选
            </Button>
          </div>
        </div>
      ) : unlinking && confirmed ? (
        <div className="space-y-2 text-sm">
          <p>解除后不再采用此发布页的标签，书架和阅读进度不变。</p>
          <div className="flex flex-wrap gap-2">
            <Button type="button" variant="destructive" disabled={disabled} onClick={() => save({ action: 'unlink', official_url })}>确认解除</Button>
            <Button type="button" variant="outline" disabled={disabled} onClick={() => setUnlinking(false)}>取消</Button>
          </div>
        </div>
      ) : (
        <form className="space-y-2" onSubmit={(e) => {
          e.preventDefault()
          if (!invalidLink && link.trim()) void save({ action: 'preview', official_url: link.trim() })
        }}>
          <label className="block space-y-1.5 text-xs text-[var(--ink-2)]">
            <span>{confirmed ? '更换关联：' : ''}WEBTOON 公开作品页链接</span>
            <Input type="url" value={link} onChange={(e) => setLink(e.target.value)} disabled={disabled} required
              placeholder="https://www.webtoons.com/…" autoComplete="off" spellCheck={false} aria-invalid={invalidLink} />
          </label>
          {invalidLink && <p className="text-xs" role="alert">仅支持以 https://www.webtoons.com/ 开头的公开作品页。</p>}
          <div className="flex flex-wrap items-center gap-2">
            <Button variant="outline" disabled={disabled || invalidLink || !link.trim()} type="submit">预览发布页</Button>
            {confirmed && <Button type="button" variant="ghost" disabled={disabled} onClick={() => setUnlinking(true)}>解除关联</Button>}
          </div>
        </form>
      )}
    </section>
  )
}

function Correction({ entry, save, disabled, close }: {
  entry?: TagEvidence
  save: Save
  disabled: boolean
  close: () => void
}) {
  const [raw, setRaw] = useState(entry?.raw ?? '')
  const [label, setLabel] = useState(entry?.label ?? '')
  const submit = async (change: TagChange) => {
    if (await save(change)) close()
  }
  return (
    <form className="space-y-3 py-2 text-sm" onSubmit={(e) => {
      e.preventDefault()
      if (raw.trim() && label.trim()) void submit({ action: 'correct', raw: raw.trim(), label: label.trim() })
    }}>
      {!entry && (
        <label className="block space-y-1.5">
          <span>原词</span>
          <Input required value={raw} disabled={disabled} onChange={(e) => setRaw(e.target.value)} autoComplete="off" />
        </label>
      )}
      <label className="block space-y-1.5">
        <span>标准标签</span>
        <Input required value={label} disabled={disabled} onChange={(e) => setLabel(e.target.value)} autoComplete="off" />
      </label>
      <div className="flex flex-wrap gap-2">
        <Button type="submit" disabled={disabled || !raw.trim() || !label.trim() || (entry?.active && label.trim() === entry.label)}>
          {entry ? '保存纠正' : '保存标注'}
        </Button>
        {entry?.kind === 'manual' && (
          <Button type="button" variant="outline" disabled={disabled} onClick={() => submit({ action: 'reset', raw: entry.raw })}>
            <Undo2 aria-hidden />恢复默认
          </Button>
        )}
        <Button type="button" variant="ghost" disabled={disabled} onClick={close}>取消</Button>
      </div>
    </form>
  )
}

function TagFields({ panel, save, disabled }: { panel: TagPanel; save: Save; disabled: boolean }) {
  const [editing, setEditing] = useState<TagEvidence | 'new' | null>(null)
  const editingNow = editing === 'new' || (editing !== null && panel.evidence.includes(editing))
  const close = () => setEditing(null)
  return (
    <div className="min-w-0 space-y-4">
      <OfficialPage key={`${panel.status}:${panel.official_url}`} panel={panel} save={save} disabled={disabled || editingNow} />
      <div className="flex flex-wrap items-center justify-between gap-2 border-t border-[var(--border)] pt-3">
        <h3 className="text-sm font-semibold">原词与出处</h3>
        <Button type="button" size="sm" variant="ghost" disabled={disabled || editingNow} onClick={() => setEditing('new')}>
          <Plus aria-hidden />补充标签
        </Button>
      </div>
      {editing === 'new' && <Correction save={save} disabled={disabled} close={close} />}
      {!panel.evidence.length && <p className="py-3 text-sm text-[var(--ink-2)]">暂无原始标签，可手动补充。</p>}
      <ul className="divide-y divide-[var(--border)]">
        {panel.evidence.map((entry, index) => {
          const key = JSON.stringify([entry.kind, entry.origin, entry.raw, index])
          const pending = entry.reason === 'preview' || (panel.status === 'preview' && !entry.active &&
            entry.kind === 'official' && entry.origin === panel.official_url && !entry.reason)
          const editable = !pending && entry.reason !== 'history' && entry.reason !== 'corrected'
          return (
            <li key={key} className="space-y-1 py-3 text-xs leading-relaxed text-[var(--ink-2)]">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex min-w-0 flex-wrap items-center gap-1.5 text-sm text-[var(--ink)]">
                  <span>{entry.raw}</span><ArrowRight className="size-3.5" aria-label="对应" />
                  <strong className="font-semibold">{entry.label}</strong>
                </div>
                {editable && editing !== entry && (
                  <Button type="button" size="sm" variant="ghost" disabled={disabled || editingNow}
                    aria-label={`${entry.kind === 'manual' ? '修改或恢复' : '纠正'}${entry.raw}`} onClick={() => setEditing(entry)}>
                    <Pencil aria-hidden />{entry.kind === 'manual' ? '修改或恢复' : '纠正'}
                  </Button>
                )}
              </div>
              <p>{kindText[entry.kind]} · {entry.active ? '已采用' : '未采用'}
                {entry.reason && reasonText[entry.reason] && ` · ${reasonText[entry.reason]}`}
              </p>
              <p className="select-text">{entry.origin} · <time dateTime={entry.updated_at}>{updatedAt(entry.updated_at)}</time></p>
              {editing === entry && <Correction entry={entry} save={save} disabled={disabled} close={close} />}
            </li>
          )
        })}
      </ul>
    </div>
  )
}

function WorkTags({ manga, onNotify, onShelfChange }: Props) {
  const { source, url } = manga
  const present = useIsPresent()
  const active = useRef<AbortController | null>(null)
  const [panel, setPanel] = useState<TagPanel>()
  const [busy, setBusy] = useState<Busy>('load')
  const [problem, setProblem] = useState('')
  const [recheck, setRecheck] = useState(false)
  const [open, setOpen] = useState(false)

  const run = useCallback(async (change?: TagChange, previous?: TagPanel) => {
    if (active.current || !present) return false
    const request = new AbortController()
    active.current = request
    setBusy(change?.action ?? 'load')
    setProblem('')
    const signal = AbortSignal.any([request.signal, AbortSignal.timeout(15_000)])
    try {
      const response = change
        ? await req<TagPanel>('/api/tags', { signal, method: 'POST', body: JSON.stringify({ source, url, ...change }) })
        : await req<TagPanel>(`/api/tags?${new URLSearchParams({ source, url })}`, { signal })
      if (request.signal.aborted) return false
      const next = checkedPanel(response, previous?.work_id)
      if (change && !accepted(next, change, previous)) throw new Error('未确认操作结果')
      setPanel(next)
      if ((change?.action === 'confirm' || change?.action === 'unlink') && typeof next.favorited === 'boolean') {
        onShelfChange?.(next.favorited)
      }
      setRecheck(false)
      return true
    } catch (error) {
      if (!request.signal.aborted) {
        const reason = serverMessage(error)
        if (change && !reason) setRecheck(true)
        setProblem(reason || (change ? '操作结果未确认，请重新读取标签后再操作。' : '暂时无法读取标签，请重试。'))
      }
      return false
    } finally {
      if (!request.signal.aborted) {
        active.current = null
        setBusy(null)
      }
    }
  }, [source, url, present, onShelfChange])

  useEffect(() => {
    void run()
    return () => {
      active.current?.abort()
      active.current = null
    }
  }, [run])

  const save: Save = async (change) => {
    if (!panel || recheck || !(await run(change, panel))) return false
    const messages = {
      preview: '已读取候选，请核对后确认', confirm: '已关联官方发布页',
      unlink: panel.status === 'preview' ? '已放弃候选' : '已解除官方关联',
      correct: '已保存本人标注', reset: '已恢复默认标签',
    }
    onNotify(messages[change.action], change.action === 'preview' ? 'info' : 'success')
    return true
  }

  const feedback = busy ? (
    <span className="text-xs text-[var(--ink-2)]" role="status">{pendingText[busy]}</span>
  ) : problem ? (
    <div role="alert" className="flex flex-wrap items-center gap-2 text-xs text-[var(--err)]">
      <span>{problem}</span>
      <Button type="button" size="sm" variant="outline" onClick={() => run(undefined, panel)}>
        <RefreshCw aria-hidden />重新读取
      </Button>
    </div>
  ) : null

  return (
    <section className="flex min-w-0 flex-wrap items-center gap-2 [overflow-wrap:anywhere]" aria-label="标准标签">
      <h2 className="flex items-center gap-1.5 text-sm font-medium"><Tags aria-hidden className="size-4" />标准标签</h2>
      {!panel && busy && <Skeleton className="h-5 w-20" />}
      {panel?.labels.map((label) => (
        <Badge key={label} variant="secondary" className="max-w-full whitespace-normal text-xs leading-relaxed">{label}</Badge>
      ))}
      {panel && !panel.labels.length && <span className="text-xs text-[var(--ink-2)]">暂无标准标签</span>}
      {panel && <span className="text-xs text-[var(--ink-2)]">{statusText[panel.status]}</span>}
      {!open && feedback}
      {panel && panel.status !== 'disabled' && (
        <Dialog open={open} onOpenChange={setOpen}>
          <DialogTrigger asChild>
            <Button size="sm" type="button" variant="outline" className="h-11 sm:h-8">标签出处与纠正</Button>
          </DialogTrigger>
          <DialogContent className="max-h-[88dvh] grid-cols-[minmax(0,1fr)] overflow-y-auto p-4 [overflow-wrap:anywhere] sm:max-w-xl sm:p-6 max-sm:[&_button]:min-h-11 max-sm:[&_input]:h-11 max-sm:[&_input]:text-base">
            <DialogHeader className="pr-8">
              <DialogTitle>标签出处与纠正</DialogTitle>
              <DialogDescription>{source} · {manga.title}</DialogDescription>
            </DialogHeader>
            {feedback && <div className="sticky top-0 z-10 bg-card py-2">{feedback}</div>}
            <TagFields panel={panel} save={save} disabled={!!busy || recheck} />
          </DialogContent>
        </Dialog>
      )}
    </section>
  )
}

// 在首次绘制前就隔离工作副本、候选及未提交的输入，不让同名作品短暂共用旧标签。
export function TagEditor(props: Props) {
  return <WorkTags key={JSON.stringify([props.manga.source, props.manga.url])} {...props} />
}
