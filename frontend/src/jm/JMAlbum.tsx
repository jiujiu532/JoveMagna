import { useEffect, useRef, useState } from 'react'
import { Heart, MessageCircle, Reply } from 'lucide-react'
import { Button } from '@/components/ui/button'
import { Skeleton } from '@/components/ui/skeleton'
import { Textarea } from '@/components/ui/textarea'
import type { MangaInfo } from '@/types'
import { albumId, canAct, parseAlbum, type Comment, type Notify } from './contract'
import { JMSection, useJMRead, type Session } from './JMSection'

const metadata = [
  ['authors', '作者'], ['originals', '原作'], ['characters', '角色'], ['categories', '分类'], ['tags', 'JM 标签'],
] as const

export function JMAlbum({ manga, onNotify }: { manga: MangaInfo; onNotify: Notify }) {
  if (manga.source !== 'JMComic') return null
  const id = albumId(manga)
  if (!id) return <p role="alert">无法核对 JM 作品编号，已停用相关操作。</p>
  return (
    <section className="min-w-0 space-y-2 border-t border-[var(--border)] py-5 text-sm [overflow-wrap:anywhere]" aria-label="JM 作品信息与评论">
      <h2 className="text-base font-semibold">JM 作品 · {id}</h2>
      <JMSection key={id} onNotify={onNotify}>
        {session => <AlbumContent session={session} id={id} title={manga.title} />}
      </JMSection>
    </section>
  )
}

function AlbumContent({ session, id, title }: { session: Session; id: string; title: string }) {
  const { identity, locked, revision, ask } = session
  const read = useJMRead(`/api/jm/album?id=${id}`, parseAlbum, revision, identity)
  const [draft, setDraft] = useState('')
  const [reply, setReply] = useState<Comment>()
  const input = useRef<HTMLTextAreaElement>(null)
  useEffect(() => { if (reply) input.current?.focus() }, [reply])

  if (read.loading) return <Skeleton role="status" aria-label="正在读取 JM 作品信息" className="h-24 w-full" />
  if (!read.data) return (
    <div role="alert" className="flex flex-wrap items-center gap-2">
      暂时无法读取这部作品的 JM 信息。
      <Button variant="outline" disabled={locked} onClick={identity.state === 'linked' ? session.refresh : read.retry}>
        {identity.state === 'linked' ? '刷新 JM 状态并重试' : '重新读取作品'}
      </Button>
    </div>
  )
  const album = read.data
  const target = `JM《${title}》 · 编号 ${id}`
  const fav = identity.state === 'linked' ? album.favorited : null
  const action = fav ? 'unfavorite' : 'favorite'
  const label = fav ? '取消 JM 收藏' : '加入 JM 收藏'
  const text = draft.trim()
  const tooLong = new TextEncoder().encode(text).length > 8192
  const canReply = !album.comments_unavailable && canAct(identity, 'reply')
  const canComment = !album.comments_unavailable && canAct(identity, 'comment')
  const missing = reply && !album.comments.some(c => !c.reply_disabled && c.id === reply.id && c.author === reply.author)
  const canPublish = reply ? canReply && !missing : canComment

  function publish() {
    if (!canPublish || !text || tooLong || locked) return
    ask({
      label: reply ? '回复到 JM' : '发布到 JM',
      target: `${target}\n${reply ? `公开回复 ${reply.author} · #${reply.id}` : '公开评论'}\n\n${text}`,
      fields: reply ? { action: 'reply', id, text, reply_to: reply.id } : { action: 'comment', id, text },
      onSuccess: () => { setDraft(''); setReply(undefined) },
    })
  }

  return (
    <div className="space-y-4">
      <dl className="space-y-1 text-[var(--ink-2)]">
        {metadata.map(([key, name]) => album[key].length > 0 && (
          <div key={key} className="flex gap-3">
            <dt className="w-16 shrink-0 font-medium text-[var(--ink)]">{name}</dt>
            <dd className="min-w-0">{album[key].join('、')}</dd>
          </div>
        ))}
      </dl>
      {identity.state === 'linked' && (
        <div className="flex flex-wrap items-center gap-3">
          <span>{fav === null ? 'JM 收藏状态未知' : fav ? '已在 JM 收藏' : '未在 JM 收藏'}</span>
          {fav !== null && canAct(identity, action) && (
            <Button variant="outline" disabled={locked} onClick={() => ask({
              label, target: `${target}\n只更改 JM 收藏，不影响本站书架。`, fields: { action, id },
            })}><Heart className={fav ? 'fill-current' : ''} />{label}</Button>
          )}
        </div>
      )}
      <h3 className="flex items-center gap-2 font-semibold"><MessageCircle className="size-4" />JM 评论</h3>
      {(canComment || reply) && (
        <div className="max-w-2xl space-y-2">
          {reply && (
            <div className="flex flex-wrap items-center gap-2">
              <span>回复 {reply.author} · #{reply.id}</span>
              <Button size="sm" variant="ghost" disabled={locked} onClick={() => setReply(undefined)}>取消回复</Button>
            </div>
          )}
          {missing && <p role="alert">原评论已变化，请重新选择回复对象。</p>}
          <label className="block space-y-1">
            <span>{reply ? '公开回复' : '公开评论'}</span>
            <Textarea ref={input} value={draft} readOnly={locked} onChange={e => setDraft(e.target.value)}
              className="max-h-64" aria-invalid={tooLong} />
          </label>
          {tooLong && <p role="alert" className="text-destructive">内容超过 8192 字节，请缩短后再发布。</p>}
          <Button disabled={locked || !canPublish || !text || tooLong} onClick={publish}>
            {reply ? '回复到 JM' : '发布到 JM'}
          </Button>
        </div>
      )}
      {album.comments_unavailable ? <p role="status">JM 评论暂时无法读取，请稍后刷新。</p> :
        album.comments.length === 0 ? <p className="text-[var(--ink-2)]">暂无可显示的 JM 评论。</p> : (
        <ul className="max-h-96 divide-y divide-[var(--border)] overflow-y-auto" aria-label="JM 评论列表">
          {album.comments.map(c => (
            <li key={c.id} className="space-y-1 py-3">
              <div className="flex items-center justify-between gap-3">
                <span className="min-w-0 font-medium">{c.author}</span>
                {canReply && !c.reply_disabled && <Button variant="ghost" size="sm" disabled={locked} aria-label={`回复 ${c.author}`}
                  onClick={() => { setReply(c); input.current?.focus() }}><Reply />回复</Button>}
              </div>
              <p className="whitespace-pre-wrap leading-relaxed text-[var(--ink-2)]">{c.text}</p>
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}
