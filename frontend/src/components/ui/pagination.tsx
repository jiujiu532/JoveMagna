import { useState } from 'react'
import { motion } from 'framer-motion'
import { ChevronLeft, ChevronRight, MoreHorizontal } from 'lucide-react'
import { cn } from '@/lib/utils'

interface PaginationBarProps {
  page: number
  onPageChange: (nextPage: number) => void
  hasNext?: boolean
  disabled?: boolean
  className?: string
}

/**
 * 构建带智能滑窗与省略号的页码序列（适配聚合漫站未知总页数的流式分页）：
 * - page <= 4:  [1, 2, 3, 4, 5, 'ellipsis']
 * - page >= 5:  [1, 'ellipsis', page-1, page, page+1, page+2, 'ellipsis']
 */
function buildPageTokens(page: number, hasNext: boolean): (number | 'ellipsis')[] {
  const tokens: (number | 'ellipsis')[] = []
  if (page <= 4) {
    const end = hasNext ? Math.max(5, page + 2) : page
    for (let i = 1; i <= end; i++) tokens.push(i)
    if (hasNext) tokens.push('ellipsis')
    return tokens
  }

  tokens.push(1, 'ellipsis')
  const start = page - 1
  const end = hasNext ? page + 2 : page
  for (let i = start; i <= end; i++) tokens.push(i)
  if (hasNext) tokens.push('ellipsis')
  return tokens
}

export function PaginationBar({
  page,
  onPageChange,
  hasNext = true,
  disabled = false,
  className,
}: PaginationBarProps) {
  const [jumpDraft, setJumpDraft] = useState('')
  const tokens = buildPageTokens(page, hasNext)

  const go = (target: number) => {
    if (disabled) return
    const safe = Math.max(1, Math.floor(target))
    if (safe === page) return
    onPageChange(safe)
  }

  const handleJump = (e: React.FormEvent) => {
    e.preventDefault()
    const num = Number.parseInt(jumpDraft.trim(), 10)
    if (!Number.isNaN(num) && num >= 1) {
      go(num)
      setJumpDraft('')
    }
  }

  return (
    <nav
      role="navigation"
      aria-label="分页导航"
      className={cn(
        'flex flex-wrap items-center justify-center gap-2 pt-6 select-none',
        disabled && 'pointer-events-none opacity-60',
        className,
      )}
    >
      {/* 主分页胶囊容器：所有按键严格 h-8、统一圆角 rounded-lg，零形状割裂 */}
      <div className="inline-flex items-center gap-1 rounded-xl border border-[var(--border)] bg-[var(--surface)] p-1 shadow-2xs">
        <button
          type="button"
          disabled={page <= 1}
          onClick={() => go(page - 1)}
          aria-label="上一页"
          className="inline-flex h-8 items-center gap-1 rounded-lg px-2.5 text-xs font-medium text-[var(--ink-2)] transition hover:bg-[var(--hover)] hover:text-[var(--ink)] disabled:pointer-events-none disabled:opacity-35"
        >
          <ChevronLeft className="h-3.5 w-3.5" />
          <span className="hidden sm:inline">上一页</span>
        </button>

        <div className="flex items-center gap-0.5">
          {tokens.map((tok, idx) => {
            if (tok === 'ellipsis') {
              return (
                <span
                  key={`el-${idx}`}
                  aria-hidden="true"
                  className="flex h-8 w-7 items-center justify-center text-[var(--ink-3)]"
                >
                  <MoreHorizontal className="h-3.5 w-3.5" />
                </span>
              )
            }
            const active = tok === page
            return (
              <button
                key={tok}
                type="button"
                aria-current={active ? 'page' : undefined}
                onClick={() => go(tok)}
                className={cn(
                  'relative flex h-8 min-w-8 items-center justify-center rounded-lg px-2 text-xs font-medium tabular-nums transition-colors',
                  active
                    ? 'text-[var(--brand-fg)] font-semibold'
                    : 'text-[var(--ink-2)] hover:bg-[var(--hover)] hover:text-[var(--ink)]',
                )}
              >
                {active && (
                  <motion.span
                    layoutId="discover-pagination-active"
                    transition={{ type: 'spring', stiffness: 500, damping: 34 }}
                    className="absolute inset-0 rounded-lg bg-[var(--brand)] shadow-xs"
                  />
                )}
                <span className="relative z-10">{tok}</span>
              </button>
            )
          })}
        </div>

        <button
          type="button"
          disabled={!hasNext}
          onClick={() => go(page + 1)}
          aria-label="下一页"
          className="inline-flex h-8 items-center gap-1 rounded-lg px-2.5 text-xs font-medium text-[var(--ink-2)] transition hover:bg-[var(--hover)] hover:text-[var(--ink)] disabled:pointer-events-none disabled:opacity-35"
        >
          <span className="hidden sm:inline">下一页</span>
          <ChevronRight className="h-3.5 w-3.5" />
        </button>
      </div>

      {/* 快捷跳页输入（回车直达任意页） */}
      <form
        onSubmit={handleJump}
        className="inline-flex h-10 items-center gap-1.5 rounded-xl border border-[var(--border)] bg-[var(--surface)] px-2.5 text-xs text-[var(--ink-2)]"
      >
        <span>跳至</span>
        <input
          type="text"
          inputMode="numeric"
          pattern="[0-9]*"
          value={jumpDraft}
          onChange={(e) => setJumpDraft(e.target.value.replace(/\D/g, '').slice(0, 4))}
          placeholder={String(page)}
          aria-label="跳转页码"
          className="h-6.5 w-11 rounded-md border border-[var(--border-strong)] bg-[var(--bg-subtle)] text-center text-xs font-medium text-[var(--ink)] tabular-nums outline-none transition focus:border-[var(--brand)] focus:bg-[var(--surface)]"
        />
        <span>页</span>
      </form>
    </nav>
  )
}
