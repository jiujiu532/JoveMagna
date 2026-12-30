import { useEffect, useMemo, useState } from 'react'
import { motion } from 'framer-motion'
import {
  Activity,
  Ban,
  Bookmark,
  Compass,
  FolderOpen,
  Gauge,
  HardDrive,
  History,
  Layers,
  Pause,
  Play,
  RefreshCw,
  Search,
  Settings2,
  Terminal,
  Trash2,
  X,
  Zap,
} from 'lucide-react'
import { api, formatBytes, formatSpeed } from '@/api/client'
import {
  CopyButton,
  FlipDangerButton,
  RollingNumber,
} from '@/components/dawmui/PhysicalPrimitives'
import { ThroughputChart } from '@/components/dawmui/ThroughputChart'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Progress } from '@/components/ui/progress'
import { ScrollArea } from '@/components/ui/scroll-area'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip'
import { downloadRange } from '@/lib/chapterVersion'
import { cn } from '@/lib/utils'
import type {
  AppConfig,
  DiskStats,
  DownloadLogEntry,
  DownloadStatusPayload,
  TaskStatus,
} from '@/types'

interface Props {
  status: DownloadStatusPayload
  stats: DiskStats | null
  config: AppConfig | null
  onNotify: (msg: string, type?: 'info' | 'success' | 'error') => void
  onGoDiscover: () => void
  onGoLibrary: () => void
  onGoSettings: () => void
}

type QueueFilter = 'all' | 'active' | 'done' | 'failed'

function statusBadge(st: TaskStatus) {
  switch (st) {
    case 'Downloading':
      return <Badge variant="brandSoft">下载中</Badge>
    case 'Completed':
      return <Badge variant="success">已完成</Badge>
    case 'Failed':
      return <Badge variant="destructive">失败</Badge>
    case 'Paused':
      return <Badge variant="secondary">已暂停</Badge>
    case 'Cancelled':
      return <Badge variant="outline">已取消</Badge>
    default:
      return <Badge variant="secondary">排队中</Badge>
  }
}

export function DownloadsPage({
  status,
  stats,
  config,
  onNotify,
  onGoDiscover,
  onGoLibrary,
  onGoSettings,
}: Props) {
  const [subTab, setSubTab] = useState<'queue' | 'logs' | 'history'>('queue')
  const [queueFilter, setQueueFilter] = useState<QueueFilter>('all')
  const [queueQuery, setQueueQuery] = useState('')
  const [logs, setLogs] = useState<string[]>([])
  const [logsLoading, setLogsLoading] = useState(false)
  const [history, setHistory] = useState<DownloadLogEntry[]>([])
  const [retrying, setRetrying] = useState<number | null>(null)

  const requeue = async (task: DownloadStatusPayload['tasks'][number]) => {
    if (retrying !== null) return
    setRetrying(task.id)
    try {
      await api.startDownload({
        title: task.manga,
        manga_url: task.manga_url,
        source: task.source,
        chapters: [{ title: task.title, url: task.chapter_url }],
      })
      onNotify('已重新加入服务器队列', 'success')
      setQueueFilter('all')
    } catch (err) {
      onNotify(err instanceof Error && err.name === 'Error' ? err.message : '未能确认入队，请查看下载任务后重试', 'error')
    } finally {
      setRetrying(null)
    }
  }

  const refreshLogs = () => {
    setLogsLoading(true)
    api
      .getDownloadLogs()
      .then(setLogs)
      .catch(() => {})
      .finally(() => setLogsLoading(false))
  }

  useEffect(() => {
    api.getDownloadHistory().then(setHistory).catch(() => {})
  }, [status.done, status.total])

  useEffect(() => {
    if (subTab === 'logs') refreshLogs()
  }, [subTab, status.done, status.total])

  const peakSpeed = Math.max(0, ...(status.speed_history || [0]), status.speed_kbps)
  const overallPct =
    status.total > 0 ? Math.min(100, Math.round((status.done / status.total) * 100)) : 0

  const filteredTasks = useMemo(() => {
    const q = queueQuery.trim().toLowerCase()
    return [...status.tasks].reverse().filter((t) => {
      if (queueFilter === 'active' && !['Downloading', 'Waiting', 'Paused'].includes(t.status))
        return false
      if (queueFilter === 'done' && t.status !== 'Completed') return false
      if (queueFilter === 'failed' && !['Failed', 'Cancelled'].includes(t.status)) return false
      if (!q) return true
      return (
        t.manga.toLowerCase().includes(q) ||
        t.title.toLowerCase().includes(q) ||
        t.source.toLowerCase().includes(q)
      )
    })
  }, [status.tasks, queueFilter, queueQuery])

  const activeCount = useMemo(
    () =>
      status.tasks.filter((t) => ['Downloading', 'Waiting', 'Paused'].includes(t.status)).length,
    [status.tasks],
  )

  return (
    <div className="mx-auto max-w-[1360px] space-y-5 px-4 pt-5 sm:px-8">
      {/* 顶部 Bento 双栏引擎仪表盘（左 8 列满宽实时吞吐图 + 右 4 列紧凑 KPI 与引擎配置摘要） */}
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-12">
        <div className="lg:col-span-8">
          <ThroughputChart
            history={status.speed_history || []}
            currentSpeed={status.speed_kbps}
            running={status.running}
          />
        </div>

        <div className="flex flex-col justify-between gap-3 rounded-xl border border-[var(--border)] bg-[var(--surface)] p-4 lg:col-span-4">
          {/* 2x2 紧凑指标格 */}
          <div className="grid grid-cols-2 gap-3">
            <div className="rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]/75 px-3 py-2.5">
              <div className="flex items-center gap-1.5 text-[11px] text-[var(--ink-2)]">
                <Zap className="h-3.5 w-3.5 text-[var(--brand)]" />
                实时速率
              </div>
              <div className="mt-1 text-lg font-semibold tracking-[-0.02em] text-[var(--brand)] tabular-nums">
                <RollingNumber value={status.speed_kbps} format={formatSpeed} />
              </div>
            </div>

            <div className="rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]/75 px-3 py-2.5">
              <div className="flex items-center gap-1.5 text-[11px] text-[var(--ink-2)]">
                <Gauge className="h-3.5 w-3.5 text-[var(--ink-3)]" />
                峰值速率
              </div>
              <div className="mt-1 text-lg font-semibold tracking-[-0.02em] text-[var(--ink)] tabular-nums">
                <RollingNumber value={peakSpeed} format={formatSpeed} />
              </div>
            </div>

            <div className="rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]/75 px-3 py-2.5">
              <div className="flex items-center gap-1.5 text-[11px] text-[var(--ink-2)]">
                <Layers className="h-3.5 w-3.5 text-[var(--ink-3)]" />
                队列完成
              </div>
              <div className="mt-1 text-lg font-semibold tracking-[-0.02em] text-[var(--ink)] tabular-nums">
                <RollingNumber value={status.done} />
                <span className="text-xs font-normal text-[var(--ink-3)]"> / {status.total} 章</span>
              </div>
            </div>

            <div className="rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]/75 px-3 py-2.5">
              <div className="flex items-center gap-1.5 text-[11px] text-[var(--ink-2)]">
                <HardDrive className="h-3.5 w-3.5 text-[var(--ink-3)]" />
                服务器书库占用
              </div>
              <div className="mt-1 text-lg font-semibold tracking-[-0.02em] text-[var(--ink)] tabular-nums">
                {stats ? formatBytes(stats.total_bytes) : '-'}
              </div>
            </div>
          </div>

          {/* 引擎状态与保存路径快捷摘要 */}
          <div className="space-y-2 border-t border-[var(--border)] pt-3">
            <div className="flex items-center justify-between gap-2 text-[11.5px] text-[var(--ink-2)]">
              <span className="inline-flex items-center gap-1.5">
                <Activity className="h-3.5 w-3.5 text-[var(--ok)]" />
                {config
                  ? `${config.chapter_concurrency} 章 · ${config.image_concurrency} 路 · 单域 ${config.per_host_concurrency}`
                  : 'HTTP/2 引擎就绪'}
              </span>
              <button
                type="button"
                onClick={onGoSettings}
                className="inline-flex items-center gap-1 text-[11px] font-medium text-[var(--ink-2)] transition hover:text-[var(--brand)]"
              >
                <Settings2 className="h-3 w-3" />
                调优
              </button>
            </div>

            {config?.download_dir && (
              <div className="flex items-center justify-between gap-2 rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]/70 px-2.5 py-1.5">
                <div className="flex min-w-0 items-center gap-1.5 text-[11px] text-[var(--ink-2)]">
                  <FolderOpen className="h-3.5 w-3.5 shrink-0 text-[var(--ink-3)]" />
                  <span className="truncate font-mono">{config.download_dir}</span>
                </div>
                <Tooltip>
                  <TooltipTrigger asChild>
                    <span>
                      <CopyButton text={config.download_dir} className="h-6 w-6 border-0 bg-transparent" />
                    </span>
                  </TooltipTrigger>
                  <TooltipContent>复制保存路径</TooltipContent>
                </Tooltip>
              </div>
            )}

            {stats && (
              <div className="flex items-center justify-between text-[11px] text-[var(--ink-3)] tabular-nums">
                <span>本机已存 {stats.manga_count} 部漫画</span>
                <span>图片缓存 {stats.cache_mb.toFixed(1)} MB</span>
              </div>
            )}
          </div>
        </div>
      </div>

      {/* 全局队列总进度条（仅当队列非空时展示） */}
      {status.total > 0 && (
        <div className="flex items-center gap-3 rounded-xl border border-[var(--border)] bg-[var(--surface)] px-4 py-2.5">
          <span className="text-xs font-medium text-[var(--ink)]">总进度</span>
          <Progress value={overallPct} className="h-1.5 flex-1" />
          <span className="text-xs font-semibold text-[var(--ink)] tabular-nums">{overallPct}%</span>
        </div>
      )}

      {/* 二级分段切换 + 筛选与操作区（无通栏阻隔细线） */}
      <div className="flex flex-wrap items-center justify-between gap-3 pt-1">
        <div className="inline-flex items-center gap-1 rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)] p-1">
          {[
            { id: 'queue' as const, label: '任务队列', count: status.total, icon: null },
            {
              id: 'logs' as const,
              label: '运行日志',
              count: logs.length > 0 ? logs.length : undefined,
              icon: <Terminal className="h-3.5 w-3.5" />,
            },
            {
              id: 'history' as const,
              label: '历史记录',
              count: history.length,
              icon: <History className="h-3.5 w-3.5" />,
            },
          ].map((item) => {
            const active = subTab === item.id
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => setSubTab(item.id)}
                className={cn(
                  'relative inline-flex h-7 items-center gap-1.5 rounded-md px-3 text-xs font-medium transition-colors',
                  active ? 'text-[var(--ink)]' : 'text-[var(--ink-2)] hover:text-[var(--ink)]',
                )}
              >
                {active && (
                  <motion.span
                    layoutId="downloads-subtab-indicator"
                    transition={{ type: 'spring', stiffness: 500, damping: 34 }}
                    className="absolute inset-0 rounded-md border border-[var(--border)] bg-[var(--surface)] shadow-2xs"
                  />
                )}
                <span className="relative z-10 inline-flex items-center gap-1.5">
                  {item.icon}
                  <span>{item.label}</span>
                  {item.count !== undefined && (
                    <span
                      className={cn(
                        'inline-flex h-[16px] min-w-[16px] items-center justify-center rounded-full px-1 text-[10px] tabular-nums',
                        active
                          ? 'bg-[var(--brand-soft)] text-[var(--brand)]'
                          : 'bg-[var(--bg-elevated)] text-[var(--ink-3)]',
                      )}
                    >
                      {item.count}
                    </span>
                  )}
                </span>
              </button>
            )
          })}
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {subTab === 'queue' && status.total > 0 && (
            <>
              <div className="relative w-40 sm:w-48">
                <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--ink-3)]" />
                <Input
                  value={queueQuery}
                  onChange={(e) => setQueueQuery(e.target.value)}
                  placeholder="筛选任务..."
                  className="h-8 pl-8 text-xs"
                />
              </div>

              <div className="hidden items-center gap-1 sm:flex">
                {(
                  [
                    { id: 'all', label: `全部 ${status.total}` },
                    { id: 'active', label: `进行中 ${activeCount}` },
                    { id: 'done', label: `完成 ${status.done}` },
                    { id: 'failed', label: `失败或取消 ${status.total - status.done - activeCount}` },
                  ] as { id: QueueFilter; label: string }[]
                ).map((f) => (
                  <button
                    key={f.id}
                    type="button"
                    onClick={() => setQueueFilter(f.id)}
                    className={cn(
                      'h-7 rounded-full px-2.5 text-[11px] font-medium tabular-nums transition',
                      queueFilter === f.id
                        ? 'bg-[var(--ink)] text-[var(--bg)]'
                        : 'border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]',
                    )}
                  >
                    {f.label}
                  </button>
                ))}
              </div>

              <Button
                type="button"
                variant="secondary"
                size="sm"
                className="h-8"
                onClick={() => api.clearFinishedDownloads()}
              >
                <Trash2 className="h-3.5 w-3.5" />
                清理已结束任务
              </Button>
              {status.running && (
                <FlipDangerButton
                  label="全部停止"
                  confirmLabel="确认停止"
                  icon={<Ban className="h-3.5 w-3.5" />}
                  onConfirm={() => api.cancelAllDownloads()}
                />
              )}
            </>
          )}

          {subTab === 'logs' && (
            <div className="flex items-center gap-1.5">
              {logs.length > 0 && <CopyButton text={logs.join('\n')} />}
              <Button
                type="button"
                variant="outline"
                size="sm"
                className="h-7 px-2.5 text-xs"
                onClick={refreshLogs}
              >
                <RefreshCw className={cn('h-3.5 w-3.5', logsLoading && 'animate-spin')} />
                刷新
              </Button>
            </div>
          )}

          {subTab === 'history' && history.length > 0 && (
            <FlipDangerButton
              label="清空历史"
              confirmLabel="确认清空"
              icon={<Trash2 className="h-3.5 w-3.5" />}
              onConfirm={async () => {
                await api.clearDownloadHistory()
                setHistory([])
                onNotify('已清空下载历史', 'success')
              }}
            />
          )}
        </div>
      </div>

      {/* 内容视图 */}
      {subTab === 'queue' && (
        <div>
          {status.tasks.length === 0 ? (
            /* 可操作的高质感空态卡，彻底替代冷冰冰单行灰字 */
            <div className="flex flex-col items-center justify-center rounded-xl border border-dashed border-[var(--border-strong)] bg-[var(--surface)]/55 px-6 py-12 text-center">
              <div className="mb-3 flex h-11 w-11 items-center justify-center rounded-full border border-[var(--border)] bg-[var(--bg-subtle)] text-[var(--brand)]">
                <Zap className="h-5 w-5" />
              </div>
              <p className="text-sm font-semibold text-[var(--ink)]">HTTP/2 下载队列待命中</p>
              <p className="mt-1 max-w-md text-xs text-[var(--ink-2)]">
                在任意漫画详情页勾选章节，或前往书架一键追更即可启动多路并发下载
              </p>
              <div className="mt-4 flex flex-wrap items-center justify-center gap-2">
                <Button size="sm" onClick={onGoDiscover}>
                  <Compass className="h-3.5 w-3.5" />
                  去发现画廊
                </Button>
                <Button variant="secondary" size="sm" onClick={onGoLibrary}>
                  <Bookmark className="h-3.5 w-3.5" />
                  前往书架追更
                </Button>
                <Button variant="outline" size="sm" onClick={onGoSettings}>
                  <Settings2 className="h-3.5 w-3.5" />
                  调整并发参数
                </Button>
              </div>
            </div>
          ) : filteredTasks.length === 0 ? (
            <div className="py-12 text-center text-xs text-[var(--ink-3)]">
              当前筛选条件下暂无任务
            </div>
          ) : (
            <div className="overflow-hidden rounded-xl border border-[var(--border)] bg-[var(--surface)] divide-y divide-[var(--border)]">
              {filteredTasks.map((task) => {
                const pct =
                  task.total > 0 ? Math.min(100, Math.round((task.progress / task.total) * 100)) : 0
                return (
                  <div
                    key={task.id}
                    className="flex flex-col gap-3 px-4 py-3 transition-colors hover:bg-[var(--hover)] sm:flex-row sm:items-center"
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="truncate text-sm font-medium text-[var(--ink)]">
                          {task.manga}
                        </span>
                        <span className="text-xs text-[var(--ink-3)]">·</span>
                        <span className="truncate text-xs text-[var(--ink-2)]">{task.title}</span>
                        <Badge variant="secondary" className="text-[10.5px]">
                          {task.source}
                        </Badge>
                        {statusBadge(task.status)}
                      </div>
                      {task.status === 'Failed' && (
                        <p className="mt-1 break-words text-xs text-[var(--err)]">
                          {task.error || '本章未完整下载，请重新入队'}
                        </p>
                      )}
                      <div className="mt-2">
                        <Progress
                          value={task.status === 'Completed' ? 100 : pct}
                          indicatorClassName={
                            task.status === 'Completed'
                              ? 'bg-[var(--ok)]'
                              : task.status === 'Failed'
                                ? 'bg-[var(--err)]'
                                : 'bg-[var(--brand)]'
                          }
                        />
                      </div>
                    </div>

                    <div className="flex shrink-0 items-center justify-between gap-4 sm:justify-end">
                      <div className="text-right tabular-nums">
                        <div className="text-xs font-medium text-[var(--ink)]">
                          {task.status === 'Downloading' ? formatSpeed(task.speed) : `${pct}%`}
                        </div>
                        <div className="text-[11px] text-[var(--ink-2)]">
                          {task.progress}/{task.total || '?'} 页
                        </div>
                      </div>

                      <div className="flex items-center gap-1">
                        {(task.status === 'Failed' || task.status === 'Cancelled') && (
                          <Button
                            type="button"
                            variant="outline"
                            size="sm"
                            disabled={retrying !== null}
                            onClick={() => void requeue(task)}
                          >
                            <RefreshCw className={cn('size-3.5', retrying === task.id && 'animate-spin')} />
                            重新入队
                          </Button>
                        )}
                        {task.status === 'Downloading' && (
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-sm"
                            onClick={() => api.pauseTask(task.id)}
                            aria-label="暂停"
                          >
                            <Pause className="h-4 w-4" />
                          </Button>
                        )}
                        {task.status === 'Paused' && (
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-sm"
                            onClick={() => api.resumeTask(task.id)}
                            aria-label="恢复"
                          >
                            <Play className="h-4 w-4" />
                          </Button>
                        )}
                        {(task.status === 'Waiting' ||
                          task.status === 'Downloading' ||
                          task.status === 'Paused') && (
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-sm"
                            onClick={() => api.cancelTask(task.id)}
                            aria-label="取消"
                            className="hover:bg-[var(--err)]/15 hover:text-[var(--err)]"
                          >
                            <X className="h-4 w-4" />
                          </Button>
                        )}
                      </div>
                    </div>
                  </div>
                )
              })}
            </div>
          )}
        </div>
      )}

      {subTab === 'logs' && (
        <ScrollArea className="h-[340px] rounded-xl border border-[var(--border)] bg-[var(--surface)] p-4">
          <div className="font-mono text-xs leading-relaxed text-[var(--ink-2)]">
            {logs.length === 0 ? (
              <div className="py-12 text-center font-sans text-xs text-[var(--ink-3)]">
                暂无运行日志
              </div>
            ) : (
              [...logs].reverse().map((line, i) => {
                const isErr = /fail|err|失败|错误/i.test(line)
                const isOk = /done|complete|完成|成功/i.test(line)
                return (
                  <div
                    key={i}
                    className={cn(
                      'border-b border-[var(--border)] py-1.5',
                      isErr && 'text-[var(--err)]',
                      isOk && 'text-[var(--ok)]',
                    )}
                  >
                    {line}
                  </div>
                )
              })
            )}
          </div>
        </ScrollArea>
      )}

      {subTab === 'history' && (
        <div>
          {history.length === 0 ? (
            <div className="rounded-xl border border-dashed border-[var(--border-strong)] bg-[var(--surface)]/55 py-12 text-center text-xs text-[var(--ink-3)]">
              暂无历史下载记录
            </div>
          ) : (
            <div className="overflow-hidden rounded-xl border border-[var(--border)] bg-[var(--surface)] divide-y divide-[var(--border)]">
              {history.map((h, i) => (
                <div
                  key={`${h.time}-${i}`}
                  className="flex flex-wrap items-center justify-between gap-2 px-4 py-3 text-sm transition-colors hover:bg-[var(--hover)]"
                >
                  <div className="min-w-0">
                    <div className="font-medium text-[var(--ink)]">{h.manga_title}</div>
                    <div className="mt-0.5 text-xs text-[var(--ink-2)] tabular-nums">
                      {h.source} · {downloadRange(h)}
                    </div>
                  </div>
                  <div className="flex items-center gap-2.5 text-xs text-[var(--ink-2)]">
                    <Badge variant="secondary" className="uppercase">
                      {h.type === 'zip' ? 'ZIP 请求' : '服务器入队'}
                    </Badge>
                    <span className="tabular-nums text-[var(--ink-3)]">{h.time}</span>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      )}
    </div>
  )
}
