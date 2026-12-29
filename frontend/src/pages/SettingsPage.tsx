import { useEffect, useMemo, useState } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import {
  Activity,
  CheckCircle2,
  KeyRound,
  Loader2,
  RefreshCw,
  RotateCcw,
  Save,
  Trash2,
  XCircle,
} from 'lucide-react'
import { api } from '@/api/client'
import {
  FlipDangerButton,
  MagneticSlider,
  SegmentedControl,
  StretchSwitch,
} from '@/components/dawmui/PhysicalPrimitives'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { cn } from '@/lib/utils'
import { OwnerDevices } from '@/owner/OwnerDevices'
import type { AppConfig, SessionStatus, SourceInfo } from '@/types'

interface Props {
  config: AppConfig | null
  sources: SourceInfo[]
  onConfigSaved: (cfg: AppConfig) => void
  onNotify: (msg: string, type?: 'info' | 'success' | 'error') => void
}

const CHAPTER_STOPS = [1, 4, 8, 12, 16, 24, 32, 48, 64]
const IMAGE_STOPS = [8, 16, 32, 64, 96, 128, 192, 256, 384, 512]
const HOST_STOPS = [4, 8, 16, 24, 32, 48, 64, 96, 128]

export function SettingsPage(props: Props) {
  return (
    <div className="mx-auto max-w-[1040px] space-y-5 px-4 pt-5 sm:px-6">
      <OwnerDevices />
      <SourceAndDownloadSettings {...props} />
    </div>
  )
}

function SourceAndDownloadSettings({ config, sources, onConfigSaved, onNotify }: Props) {
  const [form, setForm] = useState<AppConfig | null>(config)
  const [saving, setSaving] = useState(false)
  const [dedupeReceipt, setDedupeReceipt] = useState('')

  const [sessions, setSessions] = useState<SessionStatus[]>([])
  const [cookieDrafts, setCookieDrafts] = useState<Record<string, string>>({})

  const [health, setHealth] = useState<Record<string, { ok: boolean; ms: number }>>({})
  const [probing, setProbing] = useState(false)

  // 用已加载的 sources 做瞬时兜底，杜绝切进设置页瞬间显示 0 源闪烁
  const displaySessions = useMemo<SessionStatus[]>(() => {
    if (sessions.length > 0) return sessions
    return sources.map((s) => ({
      source: s.name,
      icon: s.icon,
      base_url: s.url,
      cookie_set: false,
      updated_at: '',
      supports_remote_favorites: s.supports_remote_favorites,
    }))
  }, [sessions, sources])

  useEffect(() => {
    setForm(config)
  }, [config])

  const loadSessions = () => {
    api
      .getSessions()
      .then((res) => setSessions(res.sessions || []))
      .catch(() => {})
  }

  useEffect(() => {
    loadSessions()
  }, [])

  const isDirty = useMemo(() => {
    if (!form || !config) return false
    return (
      form.download_dir !== config.download_dir ||
      form.chapter_concurrency !== config.chapter_concurrency ||
      form.image_concurrency !== config.image_concurrency ||
      form.per_host_concurrency !== config.per_host_concurrency ||
      form.proxy_mode !== config.proxy_mode ||
      form.proxy_host !== config.proxy_host ||
      form.proxy_port !== config.proxy_port ||
      form.listing_dedupe !== config.listing_dedupe
    )
  }, [form, config])

  const configuredCount = useMemo(
    () => displaySessions.filter((s) => s.cookie_set).length,
    [displaySessions],
  )

  const handleSave = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!form || saving) return
    setSaving(true)
    try {
      const res = await api.saveConfig({
        download_dir: form.download_dir,
        chapter_concurrency: form.chapter_concurrency,
        image_concurrency: form.image_concurrency,
        per_host_concurrency: form.per_host_concurrency,
        proxy_mode: form.proxy_mode,
        proxy_host: form.proxy_host,
        proxy_port: form.proxy_port,
        listing_dedupe: form.listing_dedupe,
      })
      onConfigSaved(res.config)
      onNotify('设置已保存并立即生效', 'success')
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '保存失败', 'error')
    } finally {
      setSaving(false)
    }
  }

  const handleToggleDedupe = async (checked: boolean) => {
    if (!form) return
    const prev = form.listing_dedupe
    setForm({ ...form, listing_dedupe: checked })
    setDedupeReceipt('同步中...')
    try {
      const res = await api.saveConfig({ listing_dedupe: checked })
      onConfigSaved(res.config)
      setDedupeReceipt('✓ 已同步')
      setTimeout(() => setDedupeReceipt(''), 1800)
    } catch {
      setForm({ ...form, listing_dedupe: prev })
      setDedupeReceipt('')
      onNotify('切换失败，已恢复原状态', 'error')
    }
  }

  const handleSaveCookie = async (source: string) => {
    const val = (cookieDrafts[source] || '').trim()
    if (!val) return
    const res = await api.saveSession(source, val)
    if (res.ok) {
      onNotify(`${source} Cookie 已加密保存`, 'success')
      setCookieDrafts((prev) => ({ ...prev, [source]: '' }))
      loadSessions()
    } else {
      onNotify(res.error || '保存 Cookie 失败', 'error')
    }
  }

  const handleClearCookie = async (source: string) => {
    await api.clearSession(source)
    onNotify(`已清除 ${source} Cookie`, 'info')
    loadSessions()
  }

  const handleProbe = async () => {
    setProbing(true)
    try {
      const res = await api.getHealth()
      setHealth(res)
    } finally {
      setProbing(false)
    }
  }

  if (!form) return null

  return (
    <>
      {/* 1. 下载引擎与网络（紧凑多列） */}
      <form onSubmit={handleSave} className="space-y-2.5">
        <div className="flex items-center justify-between gap-3">
          <div className="flex items-center gap-2">
            <h2 className="text-sm font-semibold text-[var(--ink)]">下载引擎与网络</h2>
            {isDirty && (
              <Badge variant="brandSoft" className="font-mono text-[10px]">
                未保存
              </Badge>
            )}
          </div>
          <div className="flex items-center gap-1.5">
            {isDirty && config && (
              <Button
                type="button"
                variant="ghost"
                size="sm"
                className="h-7 px-2.5 text-xs"
                onClick={() => setForm(config)}
              >
                <RotateCcw className="h-3.5 w-3.5" />
                撤销
              </Button>
            )}
            <Button type="submit" size="sm" className="h-7 px-3 text-xs" disabled={saving || !isDirty}>
              {saving ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin" />
              ) : (
                <Save className="h-3.5 w-3.5" />
              )}
              {saving ? '保存中...' : '保存变更'}
            </Button>
          </div>
        </div>

        <div className="overflow-hidden rounded-xl border border-[var(--border)] bg-[var(--surface)]">
          {/* 行 1：本机保存目录（紧凑单行） */}
          <div className="flex flex-col gap-2 border-b border-[var(--border)] px-4 py-2.5 sm:flex-row sm:items-center">
            <Label htmlFor="cfg-dir" className="w-28 shrink-0 text-xs font-medium text-[var(--ink)]">
              本机保存目录
            </Label>
            <Input
              id="cfg-dir"
              value={form.download_dir}
              onChange={(e) => setForm({ ...form, download_dir: e.target.value })}
              className="h-8 flex-1 font-mono text-xs"
            />
          </div>

          {/* 行 2：3 列并排并发磁吸滑块 */}
          <div className="grid grid-cols-1 divide-y divide-[var(--border)] border-b border-[var(--border)] md:grid-cols-3 md:divide-x md:divide-y-0">
            <div className="px-4 py-3">
              <MagneticSlider
                compact
                label="章节并发数"
                ariaLabel="章节并发数"
                value={form.chapter_concurrency}
                defaultValue={16}
                stops={CHAPTER_STOPS}
                unit=" 章"
                onChange={(v) => setForm({ ...form, chapter_concurrency: v })}
              />
            </div>
            <div className="px-4 py-3">
              <MagneticSlider
                compact
                label="全局图片并发"
                ariaLabel="全局图片并发"
                value={form.image_concurrency}
                defaultValue={128}
                stops={IMAGE_STOPS}
                unit=" 路"
                onChange={(v) => setForm({ ...form, image_concurrency: v })}
              />
            </div>
            <div className="px-4 py-3">
              <MagneticSlider
                compact
                label="单域名 HTTP/2 上限"
                ariaLabel="单域名 HTTP/2 上限"
                value={form.per_host_concurrency}
                defaultValue={32}
                stops={HOST_STOPS}
                unit=" 路"
                onChange={(v) => setForm({ ...form, per_host_concurrency: v })}
              />
            </div>
          </div>

          {/* 行 3：2 列并排（网络代理 + 聚合列表同名去重） */}
          <div className="grid grid-cols-1 divide-y divide-[var(--border)] md:grid-cols-2 md:divide-x md:divide-y-0">
            <div className="flex items-center justify-between gap-3 px-4 py-2.5">
              <span className="text-xs font-medium text-[var(--ink)]">网络代理</span>
              <SegmentedControl
                size="sm"
                value={form.proxy_mode}
                onChange={(v) => setForm({ ...form, proxy_mode: v })}
                options={[
                  { value: 'none', label: '直连' },
                  { value: 'http', label: 'HTTP' },
                  { value: 'socks5', label: 'SOCKS5' },
                ]}
              />
            </div>

            <div className="flex items-center justify-between gap-3 px-4 py-2.5">
              <Label
                htmlFor="cfg-dedupe"
                className="cursor-pointer text-xs font-medium text-[var(--ink)]"
              >
                聚合列表同名去重
              </Label>
              <StretchSwitch
                id="cfg-dedupe"
                ariaLabel="聚合列表同名去重"
                checked={form.listing_dedupe}
                onCheckedChange={handleToggleDedupe}
                statusText={dedupeReceipt}
              />
            </div>
          </div>

          {/* 渐进披露：仅开启代理时展开地址与端口单行 */}
          <AnimatePresence initial={false}>
            {form.proxy_mode !== 'none' && (
              <motion.div
                initial={{ opacity: 0, height: 0 }}
                animate={{ opacity: 1, height: 'auto' }}
                exit={{ opacity: 0, height: 0 }}
                transition={{ duration: 0.18 }}
                className="overflow-hidden border-t border-[var(--border)]"
              >
                <div className="flex flex-col gap-2 px-4 py-2.5 sm:flex-row sm:items-center">
                  <span className="w-28 shrink-0 text-xs font-medium text-[var(--ink)]">
                    代理主机与端口
                  </span>
                  <div className="flex flex-1 items-center gap-2">
                    <Input
                      value={form.proxy_host}
                      onChange={(e) => setForm({ ...form, proxy_host: e.target.value })}
                      placeholder="127.0.0.1"
                      className="h-8 flex-1 font-mono text-xs"
                    />
                    <Input
                      type="number"
                      value={form.proxy_port}
                      onChange={(e) =>
                        setForm({ ...form, proxy_port: Number(e.target.value) || 7890 })
                      }
                      className="h-8 w-24 font-mono text-xs tabular-nums"
                    />
                  </div>
                </div>
              </motion.div>
            )}
          </AnimatePresence>
        </div>
      </form>

      {/* 2. 合并后的「漫画源管理」卡片（单行紧凑集齐：站点 + 测速状态 + Cookie 配置） */}
      <section className="space-y-2.5">
        <div className="flex items-center justify-between gap-3">
          <div className="flex items-center gap-2">
            <Activity className="h-4 w-4 text-[var(--brand)]" />
            <h2 className="text-sm font-semibold text-[var(--ink)]">漫画源管理</h2>
            <span className="dk-status-pill h-[22px] text-[10.5px] text-[var(--ink-2)]">
              {displaySessions.length} 源 · {configuredCount} 已登录
            </span>
          </div>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="h-7 px-3 text-xs"
            disabled={probing}
            onClick={handleProbe}
          >
            <RefreshCw className={cn('h-3.5 w-3.5', probing && 'animate-spin')} />
            {probing ? '探测中...' : '一键测速'}
          </Button>
        </div>

        <div className="overflow-hidden rounded-xl border border-[var(--border)] bg-[var(--surface)] divide-y divide-[var(--border)]">
          {displaySessions.map((s) => {
            const h = health[s.source]
            return (
              <div
                key={s.source}
                className="flex flex-col gap-2 px-4 py-2.5 transition-colors hover:bg-[var(--hover)] md:flex-row md:items-center md:gap-4"
              >
                {/* 列 1：站点名称 + 网址 + Cookie 状态点 */}
                <div className="flex min-w-0 items-center gap-2.5 md:w-[220px] md:shrink-0">
                  <span
                    className={cn(
                      'h-2 w-2 shrink-0 rounded-full',
                      s.cookie_set ? 'bg-[var(--ok)]' : 'bg-[var(--border-strong)]',
                    )}
                    title={s.cookie_set ? `Cookie 已加密 (${s.updated_at || '有效'})` : '未配置 Cookie'}
                  />
                  <div className="min-w-0">
                    <div className="flex items-center gap-1.5">
                      <span className="truncate text-[13px] font-semibold leading-tight text-[var(--ink)]">
                        {s.source}
                      </span>
                      {s.cookie_set && (
                        <KeyRound className="h-3 w-3 shrink-0 text-[var(--ok)]" />
                      )}
                    </div>
                    <div className="truncate font-mono text-[10.5px] leading-tight text-[var(--ink-3)]">
                      {s.base_url.replace(/^https?:\/\//, '')}
                    </div>
                  </div>
                </div>

                {/* 列 2：连通性测速状态 */}
                <div className="flex items-center md:w-[96px] md:shrink-0 md:justify-center">
                  {h ? (
                    h.ok ? (
                      <Badge variant="success" className="font-mono text-[10.5px] tabular-nums">
                        <CheckCircle2 className="h-3 w-3" />
                        {h.ms}ms
                      </Badge>
                    ) : (
                      <Badge variant="destructive" className="text-[10.5px]">
                        <XCircle className="h-3 w-3" />
                        不可达
                      </Badge>
                    )
                  ) : (
                    <span className="font-mono text-[11px] text-[var(--ink-3)]">未测速</span>
                  )}
                </div>

                {/* 列 3：Cookie 输入框 + 保存/清除 */}
                <div className="flex flex-1 items-center gap-1.5">
                  <Input
                    type="password"
                    value={cookieDrafts[s.source] || ''}
                    onChange={(e) =>
                      setCookieDrafts((prev) => ({ ...prev, [s.source]: e.target.value }))
                    }
                    placeholder={
                      s.cookie_set
                        ? `已加密保存 (${s.updated_at || '有效'})，输入新 Cookie 覆盖...`
                        : '粘贴浏览器 Cookie...'
                    }
                    className="h-8 flex-1 font-mono text-xs"
                  />
                  <Button
                    type="button"
                    variant="secondary"
                    size="sm"
                    className="h-8 shrink-0 px-3 text-xs"
                    disabled={!(cookieDrafts[s.source] || '').trim()}
                    onClick={() => handleSaveCookie(s.source)}
                  >
                    保存
                  </Button>
                  {s.cookie_set && (
                    <FlipDangerButton
                      label="清除"
                      confirmLabel="确认"
                      icon={<Trash2 className="h-3.5 w-3.5" />}
                      onConfirm={() => handleClearCookie(s.source)}
                    />
                  )}
                </div>
              </div>
            )
          })}
        </div>
      </section>
    </>
  )
}
