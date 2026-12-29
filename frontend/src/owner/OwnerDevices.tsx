import { useContext, useEffect, useRef, useState } from 'react'
import { LogOut, RefreshCw, ShieldCheck } from 'lucide-react'
import { ownerApi, type OwnerDevice } from '@/api/client'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
  AlertDialogTrigger,
} from '@/components/ui/alert-dialog'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { OwnerLogout } from './OwnerGate'

const when = new Intl.DateTimeFormat('zh-CN', { dateStyle: 'short', timeStyle: 'short' })

function deviceTime(value: string) {
  const timestamp = Date.parse(value)
  return Number.isFinite(timestamp) ? when.format(timestamp) : '未知'
}

export function OwnerDevices() {
  const logout = useContext(OwnerLogout)
  const [devices, setDevices] = useState<OwnerDevice[]>([])
  const [busy, setBusy] = useState(true)
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const pending = useRef<AbortController | null>(null)

  const update = async (device?: OwnerDevice) => {
    if (pending.current || device?.current) return
    const controller = new AbortController()
    const { signal } = controller
    pending.current = controller
    setBusy(true)
    setError('')
    setNotice('')
    try {
      if (device) {
        await ownerApi.revoke(device.id, signal)
        if (signal.aborted) return
        setDevices((list) => list.filter((item) => item.id !== device.id))
        setNotice('已撤销该设备的访问权限。')
      } else {
        const list = await ownerApi.devices(signal)
        if (!signal.aborted) setDevices(list)
      }
    } catch {
      if (!signal.aborted) setError(device ? '未能确认撤销结果，请刷新列表。' : '无法加载设备，请刷新重试。')
    } finally {
      if (!signal.aborted) {
        pending.current = null
        setBusy(false)
      }
    }
  }

  useEffect(() => {
    void update()
    return () => {
      pending.current?.abort()
      pending.current = null
    }
  }, [])

  return (
    <section aria-labelledby="owner-devices" className="space-y-2.5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 id="owner-devices" className="flex items-center gap-2 text-sm font-semibold">
          <ShieldCheck className="size-4 text-primary" />站主设备
        </h2>
        <div className="flex items-center gap-2">
          <Button
            type="button"
            variant="ghost"
            size="icon-sm"
            aria-label="刷新设备列表"
            disabled={busy}
            onClick={() => void update()}
          >
            <RefreshCw className={busy ? 'motion-safe:animate-spin' : ''} />
          </Button>
          <Button type="button" variant="outline" size="sm" onClick={logout}>
            <LogOut />退出当前设备
          </Button>
        </div>
      </div>
      {error && <p role="alert" className="text-xs text-destructive">{error}</p>}
      {notice && <p role="status" className="text-xs text-muted-foreground">{notice}</p>}
      {devices.length === 0 && !error && (
        <p role="status" className="text-xs text-muted-foreground">{busy ? '正在加载设备…' : '暂无设备记录'}</p>
      )}
      {devices.length > 0 && (
        <ul className="divide-y divide-border rounded-xl border bg-card" aria-busy={busy}>
          {devices.map((device) => (
            <li key={device.id} className="flex items-center justify-between gap-3 px-4 py-2.5">
              <div className="min-w-0 space-y-1">
                <div className="flex flex-wrap items-center gap-2 text-[13px] font-semibold [overflow-wrap:anywhere]">
                  {device.name}
                  {device.current && <Badge variant="secondary">当前设备</Badge>}
                </div>
                <div className="flex flex-wrap gap-x-4 text-xs text-muted-foreground tabular-nums">
                  <span>登录于 {deviceTime(device.created_at)}</span>
                  <span>到期于 {deviceTime(device.expires_at)}</span>
                </div>
              </div>
              {!device.current && (
                <AlertDialog>
                  <AlertDialogTrigger asChild>
                    <Button
                      type="button"
                      size="sm"
                      variant="destructive"
                      disabled={busy}
                      aria-label={`撤销 ${device.name} 的访问权限`}
                    >
                      撤销
                    </Button>
                  </AlertDialogTrigger>
                  <AlertDialogContent>
                    <AlertDialogHeader>
                      <AlertDialogTitle>撤销这台设备的访问权限？</AlertDialogTitle>
                      <AlertDialogDescription className="[overflow-wrap:anywhere]">
                        {device.name}（{deviceTime(device.created_at)} 登录）需要重新登录。其他设备不受影响。
                      </AlertDialogDescription>
                    </AlertDialogHeader>
                    <AlertDialogFooter>
                      <AlertDialogCancel>取消</AlertDialogCancel>
                      <AlertDialogAction onClick={() => void update(device)}>确认撤销</AlertDialogAction>
                    </AlertDialogFooter>
                  </AlertDialogContent>
                </AlertDialog>
              )}
            </li>
          ))}
        </ul>
      )}
    </section>
  )
}
