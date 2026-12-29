import { useEffect, useRef, useState, type ReactNode } from 'react'
import { CalendarCheck, Link2, RefreshCw, Unlink } from 'lucide-react'
import { req } from '@/api/client'
import { Button } from '@/components/ui/button'
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription,
  AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from '@/components/ui/alert-dialog'
import {
  available, canAct, identityLabel, parseIdentity, submitOnce,
  type Action, type Identity, type Notify,
} from './contract'

interface Confirmation {
  label: string
  target: string
  fields: Action
  onSuccess?: () => void
}
export interface Session {
  identity: Identity
  revision: number
  refresh: () => void
  locked: boolean
  ask: (command: Confirmation) => void
}

const statusPath = '/api/jm/status'

// 仅 GET 可重新读取。切换栏目、页码和账号时，旧请求不能替换新页面。
export function useJMRead<T>(url: string | null, parse: (data: T) => T, revision: number, forAccount?: Identity) {
  const [attempt, setAttempt] = useState(0)
  const key = JSON.stringify([url, revision, forAccount?.epoch])
  const [result, setResult] = useState<{ key: string; attempt: number; data?: T; failed?: boolean }>()
  // 只有同页公开卡片能在重试时保留；收藏和账号详情必须重新核实。
  const retain = !forAccount && !!url?.startsWith('/api/jm/browse?')
  useEffect(() => {
    if (!url) return
    const controller = new AbortController()
    const init: RequestInit = { signal: AbortSignal.any([controller.signal, AbortSignal.timeout(30000)]), cache: 'no-store' }
    async function read(path: string) {
      try {
        const data = parse(await req<T>(path, init))
        // 这两类 GET 不带 epoch。读取期间另一端可能已经断开或改绑。
        if (forAccount?.state === 'linked') {
          const current = parseIdentity(await req<Identity>(statusPath, init))
          if (current.epoch !== forAccount.epoch || current.account !== forAccount.account || current.state !== 'linked') {
            throw new Error('JM 身份已变化')
          }
        }
        if (!controller.signal.aborted) setResult({ key, attempt, data })
      } catch {
        if (!controller.signal.aborted) setResult(prev => ({
          key, attempt, failed: true, data: retain && prev?.key === key ? prev.data : undefined,
        }))
      }
    }
    void read(url)
    return () => controller.abort()
  }, [url, parse, key, forAccount, attempt, retain])
  const current = result?.key === key && result.attempt === attempt
  return {
    data: current || (retain && result?.key === key) ? result?.data : undefined,
    loading: !!url && !current,
    failed: current && result.failed,
    retry: () => setAttempt(n => n + 1),
  }
}

function AccountActions({ identity: s, locked, ask }: Session) {
  return (
    <div className="flex flex-wrap items-center gap-2">
      {canAct(s, 'link') && (
        <Button variant="outline" disabled={locked} onClick={() => ask({
          label: '关联 JM', target: '关联服务器上已登录的本人账号，本站各设备将共用此关联。', fields: { action: 'link' },
        })}><Link2 />关联 JM</Button>
      )}
      {s.state === 'linked' && (
        <span className="text-sm text-[var(--ink-2)]">
          {s.checked_in === null ? '签到状态待核实' : s.checked_in ? '今日已签到' : '今日未签到'}
        </span>
      )}
      {canAct(s, 'checkin') && (
        <Button variant="outline" disabled={locked} onClick={() => ask({
          label: '签到', target: '向 JM 提交今日签到。', fields: { action: 'checkin' },
        })}><CalendarCheck />在 JM 签到</Button>
      )}
      {canAct(s, 'unlink') && (
        <Button variant="ghost" disabled={locked} onClick={() => ask({
          label: '断开 JM', target: '所有设备将断开此 JM 关联。保留本站书架、进度和离线文件。', fields: { action: 'unlink' },
        })}><Unlink />断开 JM</Button>
      )}
    </div>
  )
}

export function JMSection({ controls, onNotify, children }: {
  controls?: boolean
  onNotify: Notify
  children: (session: Session) => ReactNode
}) {
  const [generation, setGeneration] = useState(0)
  const [identity, setIdentity] = useState<Identity>()
  const [revision, setRevision] = useState(0)
  const [loading, setLoading] = useState(true)
  const [failed, setFailed] = useState(false)
  const [pending, setPending] = useState<Confirmation>()
  const [writing, setWriting] = useState(false)
  const [uncertain, setUncertain] = useState('')
  const activeWrite = useRef<AbortController | null>(null)

  useEffect(() => {
    const controller = new AbortController()
    const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(20000)])
    req<Identity>(statusPath, { signal, cache: 'no-store' }).then(parseIdentity).then(next => {
      if (controller.signal.aborted) return
      setIdentity(next)
      setRevision(generation)
      setUncertain('')
      setFailed(false)
      setLoading(false)
    }).catch(() => {
      if (controller.signal.aborted) return
      setFailed(true)
      setLoading(false)
    })
    return () => controller.abort()
  }, [generation])

  useEffect(() => () => activeWrite.current?.abort(), [])

  function refresh() {
    setLoading(true)
    setGeneration(n => n + 1)
  }

  const hidden = loading || failed || !!uncertain
  const locked = hidden || writing || !!pending
  function ask(command: Confirmation) {
    if (!locked && identity && canAct(identity, command.fields.action)) setPending(command)
  }

  // 只有确认按钮调用此函数；不通过 effect、离线队列或重试器发送写操作。
  async function confirm() {
    if (!identity || !pending || hidden || activeWrite.current) return
    const { fields, label, onSuccess } = pending
    if (!canAct(identity, fields.action)) return
    setPending(undefined)
    if (!navigator.onLine && !(fields.action === 'unlink' && identity.state === 'unavailable')) {
      setUncertain('当前离线，未提交。联网后请先刷新 JM 状态。')
      return
    }
    const controller = new AbortController()
    activeWrite.current = controller
    setWriting(true)
    const importing = fields.action === 'confirm'
    try {
      const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(30000)])
      const summary = await submitOnce(req, identity, fields, signal)
      if (controller.signal.aborted) return
      const receipt = importing ? `本站书架：${summary}` : `JM 已确认：${label}`
      onSuccess?.()
      onNotify(receipt, 'success')
      refresh()
    } catch {
      if (controller.signal.aborted) return
      const note = `${label}未获确认，请先核对${importing ? '本站书架' : ' JM 状态'}，不会自动重发。`
      setUncertain(note)
      onNotify(note, 'error')
    } finally {
      activeWrite.current = null
      if (!controller.signal.aborted) setWriting(false)
    }
  }

  const session = identity && { identity, revision, refresh, locked, ask }
  return (
    <div className="min-w-0 space-y-4">
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        <span role={failed && !loading ? 'alert' : 'status'} className="min-w-0 break-all text-sm text-[var(--ink-2)]">
          {loading ? '正在读取 JM 状态…' : failed ? '暂时无法读取 JM 状态。'
            : uncertain || !identity ? 'JM 状态待核实' : identityLabel(identity)}
        </span>
        {controls && session && !hidden && <AccountActions {...session} />}
        <Button variant="ghost" className="ml-auto" disabled={writing || loading || !!pending} onClick={refresh}>
          <RefreshCw className={loading ? 'motion-safe:animate-spin' : ''} />刷新 JM 状态
        </Button>
      </div>
      {writing && <p role="status" className="text-sm">正在提交，请勿重复操作…</p>}
      {uncertain && <p role="alert" className="text-sm text-destructive">{uncertain}</p>}
      {session && available(session.identity) && (
        <div hidden={hidden} key={JSON.stringify([identity.epoch, identity.account, identity.state])}>
          {children(session)}
        </div>
      )}
      <AlertDialog open={!!pending} onOpenChange={open => { if (!open) setPending(undefined) }}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{pending?.label}</AlertDialogTitle>
            <AlertDialogDescription className="max-h-[55dvh] overflow-y-auto whitespace-pre-wrap text-sm [overflow-wrap:anywhere]">
              JM 账号：{identity?.account || '未提供账号名称'}{'\n'}{pending?.target}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel>取消</AlertDialogCancel>
            <AlertDialogAction disabled={writing || hidden} onClick={confirm}>确认{pending?.label}</AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  )
}
