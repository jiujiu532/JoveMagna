import { useEffect, useRef, useState, type FormEvent } from 'react'
import { ArrowRight, Eye, EyeOff, LoaderCircle, RefreshCw } from 'lucide-react'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import './owner.css'

type LoginState = { page: 'login'; busy?: boolean; notice?: string; error?: string }
export type EntryState =
  | LoginState
  | { page: 'checking' | 'setup' | 'https' | 'loggingOut' | 'logoutFailed' }
  | { page: 'failed'; error: string }

interface Props {
  state: EntryState
  onLogin: (password: string) => void
  onRetry: () => void
}

function LoginForm({ state, onLogin }: { state: LoginState; onLogin: Props['onLogin'] }) {
  const input = useRef<HTMLInputElement>(null)
  const [visible, setVisible] = useState(false)
  useEffect(() => {
    if (state.error) input.current?.focus()
  }, [state.error])

  const submit = (event: FormEvent) => {
    event.preventDefault()
    const field = input.current
    if (!field || state.busy || !field.value) return
    onLogin(field.value)
    field.value = ''
    setVisible(false)
  }

  return (
    <form method="post" onSubmit={submit} aria-busy={state.busy}>
      <Label htmlFor="owner-password" className="mb-2 text-sm">站主密码</Label>
      <div className="relative">
        <Input
          ref={input}
          id="owner-password"
          name="password"
          type={visible ? 'text' : 'password'}
          autoComplete="current-password"
          autoCapitalize="none"
          spellCheck={false}
          autoFocus
          required
          disabled={state.busy}
          aria-invalid={Boolean(state.error)}
          aria-describedby={state.error || state.notice ? 'owner-feedback' : undefined}
          className="h-12 pr-12 text-base"
        />
        <Button
          type="button"
          variant="ghost"
          size="icon"
          aria-label="显示密码"
          aria-pressed={visible}
          className="absolute top-0.5 right-0.5 size-11"
          disabled={state.busy}
          onClick={() => setVisible((shown) => !shown)}
        >
          {visible ? <EyeOff /> : <Eye />}
        </Button>
      </div>
      {(state.error || state.notice) && (
        <p id="owner-feedback" role={state.error ? 'alert' : 'status'} className="mt-3 text-sm text-muted-foreground">
          {state.error || state.notice}
        </p>
      )}
      <Button type="submit" disabled={state.busy} className="mt-6 h-12 w-full text-base font-semibold">
        {state.busy ? <>正在登录<LoaderCircle className="motion-safe:animate-spin" /></> : <>登录<ArrowRight /></>}
      </Button>
    </form>
  )
}

const titles = {
  login: '站主登录',
  checking: '正在确认登录状态',
  loggingOut: '正在退出当前设备',
  setup: '尚未设置站主密码',
  https: '需要安全连接',
  failed: '无法确认登录状态',
  logoutFailed: '尚未确认退出',
}

export function OwnerEntry({ state, onLogin, onRetry }: Props) {
  const busy = state.page === 'checking' || state.page === 'loggingOut'
  return (
    <main className="owner-entry grid min-h-dvh place-items-center px-6 py-10">
      <section aria-labelledby="owner-title" className="w-full max-w-[22rem]">
        <div className="mb-10 flex items-center gap-2 text-[19px] font-extrabold tracking-[-0.04em]">
          <svg width="21" height="21" viewBox="0 0 24 24" className="fill-primary" aria-hidden="true">
            <rect x="2.5" y="3" width="8.5" height="18" rx="2.5" />
            <rect x="13" y="3" width="8.5" height="10.5" rx="2.5" opacity="0.45" />
            <rect x="13" y="15.5" width="8.5" height="5.5" rx="2" opacity="0.82" />
          </svg>
          jovecomic
          <span className="owner-filmstrip ml-3 flex-1" aria-hidden="true" />
        </div>
        <h1
          id="owner-title"
          aria-live="polite"
          className="mb-6 flex items-center gap-3 text-2xl font-bold tracking-tight"
        >
          {titles[state.page]}
          {busy && <LoaderCircle className="size-5 text-muted-foreground motion-safe:animate-spin" />}
        </h1>
        {state.page === 'login' ? (
          <LoginForm state={state} onLogin={onLogin} />
        ) : !busy && (
          <>
            <div role="alert" className="text-sm leading-relaxed text-muted-foreground">
              {state.page === 'setup' && (
                <>
                  请先停服，在服务器本机运行以下命令。设置密码并重启服务后，点击重新检查。
                  <code className="mt-3 block rounded-lg bg-card px-3 py-2 font-mono text-foreground">
                    ./jovecomic --owner-init
                  </code>
                </>
              )}
              {state.page === 'https' && '请使用 HTTPS 地址打开本站后再登录。'}
              {state.page === 'failed' && state.error}
              {state.page === 'logoutFailed' && '登录可能仍然有效。请检查网络后重新退出。'}
            </div>
            <Button type="button" variant="outline" className="mt-6 h-11 w-full" onClick={onRetry}>
              <RefreshCw />
              {state.page === 'logoutFailed' ? '重新退出' : '重新检查'}
            </Button>
          </>
        )}
      </section>
    </main>
  )
}
