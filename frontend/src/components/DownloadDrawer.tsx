import { AnimatePresence, motion } from 'framer-motion'
import {
  AlertCircle,
  Ban,
  CheckCircle2,
  ChevronUp,
  Clock,
  Pause,
  Play,
  Trash2,
  X,
  Zap,
} from 'lucide-react'
import { api, formatSpeed } from '@/api/client'
import { FlipDangerButton } from '@/components/dawmui/PhysicalPrimitives'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Progress } from '@/components/ui/progress'
import { ScrollArea } from '@/components/ui/scroll-area'
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetHeader,
  SheetTitle,
} from '@/components/ui/sheet'
import type { DownloadStatusPayload, DownloadTask } from '@/types'

interface Props {
  status: DownloadStatusPayload
  open: boolean
  onToggle: (open: boolean) => void
  onOpenFullPage: () => void
}

function StatusLabel({ task }: { task: DownloadTask }) {
  switch (task.status) {
    case 'Downloading':
      return (
        <Badge variant="brandSoft" className="font-mono tabular-nums">
          <Zap className="h-3 w-3" />
          {formatSpeed(task.speed)}
        </Badge>
      )
    case 'Completed':
      return (
        <Badge variant="success">
          <CheckCircle2 className="h-3 w-3" />
          已完成
        </Badge>
      )
    case 'Failed':
      return (
        <Badge variant="destructive">
          <AlertCircle className="h-3 w-3" />
          {task.error || '失败'}
        </Badge>
      )
    case 'Paused':
      return (
        <Badge variant="secondary">
          <Pause className="h-3 w-3" />
          已暂停
        </Badge>
      )
    case 'Cancelled':
      return (
        <Badge variant="outline" className="text-muted-foreground">
          <Ban className="h-3 w-3" />
          已取消
        </Badge>
      )
    default:
      return (
        <Badge variant="secondary">
          <Clock className="h-3 w-3" />
          排队中
        </Badge>
      )
  }
}

export function DownloadDrawer({ status, open, onToggle, onOpenFullPage }: Props) {
  const hasTasks = status.total > 0
  const complete = hasTasks && status.done === status.total
  const stoppedLabel = complete ? '下载完成' : status.failed ? `${status.failed} 章失败` : '已取消'
  const overallPct =
    status.total > 0 ? Math.min(100, Math.round((status.done / status.total) * 100)) : 0

  return (
    <>
      {/* 视口底部居中悬浮速率监视胶囊 */}
      <AnimatePresence>
        {hasTasks && !open && (
          <motion.button
            type="button"
            initial={{ opacity: 0, y: 24, scale: 0.94 }}
            animate={{ opacity: 1, y: 0, scale: 1 }}
            exit={{ opacity: 0, y: 20, scale: 0.94 }}
            transition={{ type: 'spring', stiffness: 420, damping: 30 }}
            onClick={() => onToggle(true)}
            className="fixed bottom-16 left-1/2 z-40 flex -translate-x-1/2 items-center gap-3.5 rounded-full border border-[var(--border-strong)] bg-[var(--surface)]/94 px-4 py-2 text-xs shadow-2xl backdrop-blur-xl transition-colors hover:border-[var(--brand)]/50 lg:bottom-5"
          >
            <span className="flex items-center gap-2">
              <span
                className={`h-2 w-2 rounded-full ${
                  status.running ? 'animate-pulse bg-[var(--brand)]' : complete ? 'bg-[var(--ok)]' : 'bg-[var(--err)]'
                }`}
              />
              <span className="font-mono font-semibold leading-none text-[var(--ink)] tabular-nums">
                {status.running ? formatSpeed(status.speed_kbps) : stoppedLabel}
              </span>
            </span>

            <div className="hidden w-24 sm:block">
              <Progress value={overallPct} className="h-1" />
            </div>

            <span className="font-mono text-[11px] leading-none text-[var(--ink-2)] tabular-nums">
              {status.done}/{status.total}
            </span>

            <ChevronUp className="h-3.5 w-3.5 text-[var(--ink-2)]" />
          </motion.button>
        )}
      </AnimatePresence>

      {/* shadcn Sheet 侧滑下载监视抽屉 */}
      <Sheet open={open} onOpenChange={onToggle}>
        <SheetContent side="right" className="p-0">
          <SheetHeader className="pr-12">
            <div className="flex items-center justify-between gap-2">
              <div>
                <SheetTitle>高速下载监视器</SheetTitle>
                <SheetDescription className="mt-0.5 font-mono tabular-nums">
                  {status.running
                    ? `${formatSpeed(status.speed_kbps)} · 已完成 ${status.done}/${status.total}`
                    : `共 ${status.total} 章 · 已完成 ${status.done}`}
                </SheetDescription>
              </div>
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={() => {
                  onToggle(false)
                  onOpenFullPage()
                }}
              >
                全部记录
              </Button>
            </div>
          </SheetHeader>

          {hasTasks && (
            <div className="flex items-center gap-2 border-b border-[var(--border)] px-5 py-2.5">
              <Button
                type="button"
                variant="secondary"
                size="sm"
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
            </div>
          )}

          <ScrollArea className="flex-1 px-5">
            {!hasTasks ? (
              <div className="flex h-60 flex-col items-center justify-center text-center text-[var(--ink-3)]">
                <Zap className="mb-2 h-7 w-7 opacity-35" />
                <p className="text-sm">当前没有下载任务</p>
              </div>
            ) : (
              <div className="divide-y divide-[var(--border)]">
                {[...status.tasks].reverse().map((task) => {
                  const pct =
                    task.total > 0 ? Math.min(100, Math.round((task.progress / task.total) * 100)) : 0
                  return (
                    <div key={task.id} className="py-3.5">
                      <div className="flex items-start justify-between gap-2">
                        <div className="min-w-0">
                          <div className="truncate text-xs text-[var(--ink-2)]">{task.manga}</div>
                          <div className="truncate text-sm font-medium text-[var(--ink)]">
                            {task.title}
                          </div>
                        </div>
                        <div className="flex shrink-0 items-center gap-0.5">
                          {task.status === 'Downloading' && (
                            <Button
                              type="button"
                              variant="ghost"
                              size="icon-sm"
                              onClick={() => api.pauseTask(task.id)}
                              title="暂停"
                              className="h-7 w-7"
                            >
                              <Pause className="h-3.5 w-3.5" />
                            </Button>
                          )}
                          {task.status === 'Paused' && (
                            <Button
                              type="button"
                              variant="ghost"
                              size="icon-sm"
                              onClick={() => api.resumeTask(task.id)}
                              title="恢复"
                              className="h-7 w-7"
                            >
                              <Play className="h-3.5 w-3.5" />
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
                              title="取消"
                              className="h-7 w-7 hover:bg-[var(--err)]/15 hover:text-[var(--err)]"
                            >
                              <X className="h-3.5 w-3.5" />
                            </Button>
                          )}
                        </div>
                      </div>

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

                      <div className="mt-2 flex items-center justify-between">
                        <StatusLabel task={task} />
                        <span className="font-mono text-[11px] text-[var(--ink-2)] tabular-nums">
                          {task.total > 0 ? `${task.progress} / ${task.total} 页` :
                            task.status === 'Waiting' || task.status === 'Downloading' ? '解析中…' : '—'}
                        </span>
                      </div>
                    </div>
                  )
                })}
              </div>
            )}
          </ScrollArea>
        </SheetContent>
      </Sheet>
    </>
  )
}
