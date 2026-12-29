import { createContext, useCallback, useLayoutEffect, useRef, useState, type ReactNode } from 'react'
import { bindPrivateRequests, ownerApi, OwnerError } from '@/api/client'
import { OwnerEntry, type EntryState } from './OwnerEntry'

export const OwnerLogout = createContext<() => void>(() => {})

type GateState = EntryState | { page: 'ready' }
type Operation = 'status' | 'login' | 'logout'
const ready: GateState = { page: 'ready' }
const expired: GateState = { page: 'login', notice: '登录已失效，请重新登录。' }
const loggedOut: GateState = { page: 'login', notice: '已退出当前设备。' }

function failed(operation: Operation, error: unknown): GateState {
  const status = error instanceof OwnerError ? error.status : 0
  if (operation === 'logout') return status === 401 ? loggedOut : { page: 'logoutFailed' }
  if (status === 403) {
    return operation === 'login' ? { page: 'failed', error: '登录被拒绝，请检查本站地址。' } : { page: 'https' }
  }
  if (status === 401) {
    return operation === 'login'
      ? {
          page: 'login',
          error: '本站站主密码不正确。请使用初始化时设置的密码，不是漫画源的密码。忘记密码时，请先停服，再用运行服务的系统账号执行 ./jovecomic --owner-reset。',
        }
      : expired
  }
  if (status === 429) {
    const message = '尝试次数过多，请稍后重试。'
    return operation === 'login' ? { page: 'login', error: message } : { page: 'failed', error: message }
  }
  return { page: 'failed', error: status ? '站主服务暂不可用，请稍后重试。' : '无法连接服务器，请检查网络。' }
}

export function OwnerGate({ children }: { children: ReactNode }) {
  const [state, setState] = useState<GateState>({ page: 'checking' })
  const pending = useRef<{ operation: Operation; controller: AbortController } | null>(null)
  const channel = useRef<BroadcastChannel | null>(null)

  // 登录、退出优先于后台检查；过期或已取消的响应不能重新挂载业务。
  const run = useCallback(async (operation: Operation, password = '') => {
    if (pending.current) {
      if (operation === 'status' || pending.current.operation !== 'status') return
      pending.current.controller.abort()
    }
    const controller = new AbortController()
    const { signal } = controller
    pending.current = { operation, controller }
    let step = operation
    try {
      if (operation === 'logout') {
        setState({ page: 'loggingOut' })
        await ownerApi.logout(signal)
        if (!signal.aborted) {
          channel.current?.postMessage('refresh')
          setState(loggedOut)
        }
        return
      }
      if (operation === 'login') {
        setState({ page: 'login', busy: true })
        await ownerApi.login(password, signal)
        step = 'status'
      }
      const status = await ownerApi.status(signal)
      if (signal.aborted) return
      if (!status.configured) setState({ page: 'setup' })
      else if (status.authenticated) {
        if (operation === 'login') channel.current?.postMessage('refresh')
        if (!document.hidden) document.body.removeAttribute('data-owner-checking')
        setState(ready)
      } else if (operation === 'login') {
        setState({ page: 'login', error: '登录未生效，请允许本站使用 Cookie 后重试。' })
      } else {
        setState((prev) => (prev.page === 'ready' ? expired : prev.page === 'login' ? prev : { page: 'login' }))
      }
    } catch (error) {
      if (!signal.aborted) setState(failed(step, error))
    } finally {
      if (pending.current?.controller === controller) pending.current = null
    }
  }, [])

  useLayoutEffect(() => {
    try {
      channel.current = new BroadcastChannel('jovecomic-owner')
    } catch {
      // 浏览器不支持标签页通知时，仍在切回页面及定时检查时同步身份。
    }
    void run('status')
    return () => {
      pending.current?.controller.abort()
      pending.current = null
      channel.current?.close()
      channel.current = null
    }
  }, [run])

  useLayoutEffect(() => {
    if (state.page === 'loggingOut' || state.page === 'logoutFailed') return
    const active = state.page === 'ready'
    const cancelCheck = () => {
      if (pending.current?.operation !== 'status') return
      pending.current.controller.abort()
      pending.current = null
    }
    const expire = () => {
      if (pending.current?.operation === 'logout') return
      cancelCheck()
      setState(expired)
    }
    const unbind = active ? bindPrivateRequests(expire) : undefined
    const refresh = () => {
      if (!document.hidden) void run('status')
    }
    // 离开前同步遮住阅读器和门户弹窗，恢复后仅在状态通过时揭开，保留原阅读位置。
    const suspend = () => {
      if (active) document.body.setAttribute('data-owner-checking', '')
      cancelCheck()
    }
    const onVisibility = () => (document.hidden ? suspend() : refresh())
    const onMessage = () => {
      suspend()
      void run('status')
    }
    if (active && document.hidden) suspend()

    const bus = channel.current
    const visibleEvents = ['pageshow', 'focus', 'online', 'offline']
    bus?.addEventListener('message', onMessage)
    document.addEventListener('visibilitychange', onVisibility)
    window.addEventListener('pagehide', suspend)
    visibleEvents.forEach((event) => window.addEventListener(event, refresh))
    // 阅读时可能一直没有 JSON 请求；由服务器确认过期和其他设备发起的撤销。
    const timer = active ? window.setInterval(refresh, 30_000) : undefined
    return () => {
      unbind?.()
      document.body.removeAttribute('data-owner-checking')
      bus?.removeEventListener('message', onMessage)
      document.removeEventListener('visibilitychange', onVisibility)
      window.removeEventListener('pagehide', suspend)
      visibleEvents.forEach((event) => window.removeEventListener(event, refresh))
      window.clearInterval(timer)
    }
  }, [state.page, run])

  if (state.page === 'ready') {
    return (
      <OwnerLogout.Provider value={() => void run('logout')}>
        <div className="owner-resume" role="status">正在确认登录状态</div>
        {children}
      </OwnerLogout.Provider>
    )
  }
  return (
    <OwnerEntry
      state={state}
      onLogin={(password) => void run('login', password)}
      onRetry={() => {
        if (state.page === 'logoutFailed') void run('logout')
        else {
          setState({ page: 'checking' })
          void run('status')
        }
      }}
    />
  )
}
