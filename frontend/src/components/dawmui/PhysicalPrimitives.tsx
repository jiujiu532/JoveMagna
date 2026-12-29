import { useEffect, useId, useRef, useState } from 'react'
import { AnimatePresence, motion } from 'framer-motion'
import { Check, Copy, RotateCcw } from 'lucide-react'
import { cn } from '@/lib/utils'

/**
 * 弹性拉伸开关（带按压形变与乐观状态回执）
 */
interface StretchSwitchProps {
  checked: boolean
  onCheckedChange: (checked: boolean) => void
  disabled?: boolean
  id?: string
  ariaLabel?: string
  statusText?: string
}

export function StretchSwitch({
  checked,
  onCheckedChange,
  disabled,
  id,
  ariaLabel,
  statusText,
}: StretchSwitchProps) {
  return (
    <div className="inline-flex items-center gap-2.5">
      <AnimatePresence mode="wait">
        {statusText && (
          <motion.span
            key={statusText}
            initial={{ opacity: 0, x: 4 }}
            animate={{ opacity: 1, x: 0 }}
            exit={{ opacity: 0, x: -4 }}
            transition={{ duration: 0.18 }}
            className="font-mono text-[11px] text-[var(--ok)]"
          >
            {statusText}
          </motion.span>
        )}
      </AnimatePresence>
      <button
        id={id}
        type="button"
        role="switch"
        aria-checked={checked}
        aria-label={ariaLabel}
        disabled={disabled}
        onClick={() => onCheckedChange(!checked)}
        className={cn(
          'dk-stretch-sw focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--brand)] focus-visible:ring-offset-2 focus-visible:ring-offset-[var(--bg)]',
          disabled && 'pointer-events-none opacity-45',
        )}
      >
        <span className="dk-stretch-knob" />
      </button>
    </div>
  )
}

/**
 * 磁吸刻度滑块 + 偏离默认红点复位
 */
interface MagneticSliderProps {
  value: number
  onChange: (value: number) => void
  stops: number[]
  defaultValue: number
  unit?: string
  disabled?: boolean
  ariaLabel: string
  /** 紧凑上下排布模式：适用于多列并发网格 */
  compact?: boolean
  label?: string
}

export function MagneticSlider({
  value,
  onChange,
  stops,
  defaultValue,
  unit = '',
  disabled,
  ariaLabel,
  compact = false,
  label,
}: MagneticSliderProps) {
  const trackRef = useRef<HTMLDivElement>(null)
  const [dragging, setDragging] = useState(false)

  // 找到最接近的刻度索引
  let nearestIdx = 0
  let minDiff = Infinity
  stops.forEach((s, i) => {
    const d = Math.abs(s - value)
    if (d < minDiff) {
      minDiff = d
      nearestIdx = i
    }
  })

  const pct = stops.length > 1 ? (nearestIdx / (stops.length - 1)) * 100 : 0
  const isDirty = value !== defaultValue

  const updateFromClientX = (clientX: number) => {
    const el = trackRef.current
    if (!el || disabled) return
    const rect = el.getBoundingClientRect()
    const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / Math.max(1, rect.width)))
    const idx = Math.round(ratio * (stops.length - 1))
    const next = stops[idx]
    if (next !== value) onChange(next)
  }

  const trackEl = (
    <div
      ref={trackRef}
      role="slider"
      tabIndex={disabled ? -1 : 0}
      aria-label={ariaLabel}
      aria-valuemin={stops[0]}
      aria-valuemax={stops[stops.length - 1]}
      aria-valuenow={value}
      onPointerDown={(e) => {
        if (disabled) return
        e.currentTarget.setPointerCapture(e.pointerId)
        setDragging(true)
        updateFromClientX(e.clientX)
      }}
      onPointerMove={(e) => {
        if (!dragging) return
        updateFromClientX(e.clientX)
      }}
      onPointerUp={() => setDragging(false)}
      onPointerCancel={() => setDragging(false)}
      onKeyDown={(e) => {
        if (e.key === 'ArrowRight' || e.key === 'ArrowUp') {
          e.preventDefault()
          onChange(stops[Math.min(stops.length - 1, nearestIdx + 1)])
        } else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') {
          e.preventDefault()
          onChange(stops[Math.max(0, nearestIdx - 1)])
        }
      }}
      className={cn('dk-mag-track focus-visible:outline-none', compact && 'h-6')}
    >
      <div className="dk-mag-rail" />
      <div className="dk-mag-fill" style={{ width: `${pct}%` }} />
      <div className="dk-mag-ticks">
        {stops.map((s, i) => (
          <span key={s} className={cn('dk-mag-tick', i <= nearestIdx && 'active')} />
        ))}
      </div>
      <div
        className={cn('dk-mag-thumb', dragging && 'scale-125')}
        style={{ left: `${pct}%` }}
      />
    </div>
  )

  const valueWithReset = (
    <div className="inline-flex items-center gap-1.5">
      <span className="text-xs font-semibold leading-none text-[var(--ink)] tabular-nums">
        {value}
        {unit}
      </span>
      <button
        type="button"
        onClick={() => onChange(defaultValue)}
        title={`恢复默认 (${defaultValue}${unit})`}
        aria-label={`恢复默认 (${defaultValue}${unit})`}
        className={cn('dk-reset-dot shrink-0', isDirty && 'dirty')}
        tabIndex={isDirty ? 0 : -1}
      />
    </div>
  )

  if (compact) {
    return (
      <div className={cn('flex w-full flex-col gap-1', disabled && 'pointer-events-none opacity-40')}>
        <div className="flex items-center justify-between gap-2">
          <span className="text-xs font-medium text-[var(--ink)]">{label || ariaLabel}</span>
          {valueWithReset}
        </div>
        {trackEl}
        <div className="flex justify-between font-mono text-[10px] leading-none text-[var(--ink-3)] tabular-nums">
          <span>{stops[0]}</span>
          <span>{stops[Math.floor(stops.length / 2)]}</span>
          <span>{stops[stops.length - 1]}</span>
        </div>
      </div>
    )
  }

  return (
    <div className={cn('flex w-full items-center gap-3', disabled && 'pointer-events-none opacity-40')}>
      <div className="flex flex-1 flex-col gap-1">
        {trackEl}
        <div className="flex justify-between font-mono text-[10px] leading-none text-[var(--ink-3)] tabular-nums">
          <span>{stops[0]}</span>
          <span>{stops[Math.floor(stops.length / 2)]}</span>
          <span>{stops[stops.length - 1]}</span>
        </div>
      </div>

      <div className="flex w-[76px] shrink-0 items-center justify-end">{valueWithReset}</div>
    </div>
  )
}

/**
 * 弹性跳跃分段选择器（layoutId 共享物理滑轨）
 */
interface SegmentedOption<T extends string> {
  value: T
  label: string
}

interface SegmentedControlProps<T extends string> {
  value: T
  onChange: (val: T) => void
  options: SegmentedOption<T>[]
  className?: string
  size?: 'sm' | 'md'
}

export function SegmentedControl<T extends string>({
  value,
  onChange,
  options,
  className,
  size = 'md',
}: SegmentedControlProps<T>) {
  const groupId = useId()
  return (
    <div
      role="radiogroup"
      className={cn(
        'relative inline-flex items-center rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)] p-0.5',
        className,
      )}
    >
      {options.map((opt) => {
        const active = opt.value === value
        return (
          <button
            key={opt.value}
            type="button"
            role="radio"
            aria-checked={active}
            onClick={() => onChange(opt.value)}
            className={cn(
              'relative z-10 rounded-[6px] font-medium transition-colors',
              size === 'sm' ? 'px-2.5 py-1 text-xs' : 'px-3 py-1.5 text-xs',
              active ? 'text-[var(--ink)]' : 'text-[var(--ink-2)] hover:text-[var(--ink)]',
            )}
          >
            {active && (
              <motion.span
                layoutId={`seg-${groupId}`}
                transition={{ type: 'spring', stiffness: 480, damping: 34 }}
                className="absolute inset-0 -z-10 rounded-[6px] border border-[var(--border)] bg-[var(--surface)] shadow-xs"
              />
            )}
            {opt.label}
          </button>
        )
      })}
    </div>
  )
}

/**
 * 滚轮数字显示（带平滑过渡与等宽排版）
 */
export function RollingNumber({
  value,
  format = (n) => String(Math.round(n)),
  className,
}: {
  value: number
  format?: (n: number) => string
  className?: string
}) {
  const [display, setDisplay] = useState(value)
  const prevRef = useRef(value)

  useEffect(() => {
    const start = prevRef.current
    const end = value
    if (start === end) return

    const duration = 320
    const t0 = performance.now()
    let raf = 0

    const step = (now: number) => {
      const p = Math.min(1, (now - t0) / duration)
      const eased = 1 - Math.pow(1 - p, 3)
      setDisplay(start + (end - start) * eased)
      if (p < 1) {
        raf = requestAnimationFrame(step)
      } else {
        prevRef.current = end
      }
    }

    raf = requestAnimationFrame(step)
    return () => cancelAnimationFrame(raf)
  }, [value])

  return <span className={cn('tabular-nums', className)}>{format(display)}</span>
}

/**
 * 复制变形对勾按钮
 */
export function CopyButton({ text, className }: { text: string; className?: string }) {
  const [copied, setCopied] = useState(false)

  const handleCopy = async () => {
    try {
      await navigator.clipboard.writeText(text)
      setCopied(true)
      setTimeout(() => setCopied(false), 1600)
    } catch {
      // ignore clipboard errors
    }
  }

  return (
    <button
      type="button"
      onClick={handleCopy}
      aria-label={copied ? '已复制' : '复制'}
      className={cn(
        'inline-flex h-7 w-7 items-center justify-center rounded-md border border-[var(--border)] bg-[var(--surface)] text-[var(--ink-2)] transition hover:border-[var(--border-strong)] hover:text-[var(--ink)]',
        className,
      )}
    >
      <AnimatePresence mode="wait" initial={false}>
        {copied ? (
          <motion.span
            key="check"
            initial={{ scale: 0.4, opacity: 0 }}
            animate={{ scale: 1, opacity: 1 }}
            exit={{ scale: 0.4, opacity: 0 }}
            transition={{ type: 'spring', stiffness: 520, damping: 24 }}
            className="text-[var(--ok)]"
          >
            <Check className="h-3.5 w-3.5" />
          </motion.span>
        ) : (
          <motion.span
            key="copy"
            initial={{ scale: 0.6, opacity: 0 }}
            animate={{ scale: 1, opacity: 1 }}
            exit={{ scale: 0.6, opacity: 0 }}
            transition={{ duration: 0.14 }}
          >
            <Copy className="h-3.5 w-3.5" />
          </motion.span>
        )}
      </AnimatePresence>
    </button>
  )
}

/**
 * 高危操作 3D 翻盖倒计时确认按钮
 */
interface FlipDangerButtonProps {
  label: string
  confirmLabel?: string
  onConfirm: () => unknown
  icon?: React.ReactNode
  className?: string
  disabled?: boolean
}

export function FlipDangerButton({
  label,
  confirmLabel = '确认执行',
  onConfirm,
  icon,
  className,
  disabled,
}: FlipDangerButtonProps) {
  const [armed, setArmed] = useState(false)
  const [countdown, setCountdown] = useState(3)

  useEffect(() => {
    if (!armed) return
    setCountdown(3)
    const timer = window.setInterval(() => {
      setCountdown((c) => {
        if (c <= 1) {
          window.clearInterval(timer)
          setArmed(false)
          return 3
        }
        return c - 1
      })
    }, 1000)
    return () => window.clearInterval(timer)
  }, [armed])

  return (
    <div className="relative inline-flex" style={{ perspective: 600 }}>
      <AnimatePresence mode="wait" initial={false}>
        {!armed ? (
          <motion.button
            key="idle"
            type="button"
            disabled={disabled}
            initial={{ rotateX: -75, opacity: 0 }}
            animate={{ rotateX: 0, opacity: 1 }}
            exit={{ rotateX: 75, opacity: 0 }}
            transition={{ duration: 0.22, ease: [0.22, 1, 0.36, 1] }}
            onClick={() => setArmed(true)}
            className={cn(
              'inline-flex h-8 items-center gap-1.5 rounded-lg border border-[var(--err)]/25 bg-[var(--err)]/10 px-3 text-xs font-medium text-[var(--err)] transition hover:bg-[var(--err)]/18 disabled:opacity-40',
              className,
            )}
          >
            {icon}
            {label}
          </motion.button>
        ) : (
          <motion.div
            key="armed"
            initial={{ rotateX: -75, opacity: 0 }}
            animate={{ rotateX: 0, opacity: 1 }}
            exit={{ rotateX: 75, opacity: 0 }}
            transition={{ duration: 0.22, ease: [0.22, 1, 0.36, 1] }}
            className="inline-flex h-8 items-center gap-1 rounded-lg bg-[var(--err)] p-0.5 pl-2.5 text-xs font-semibold text-[#f8f9fb] shadow-md"
          >
            <button
              type="button"
              onClick={async () => {
                setArmed(false)
                await onConfirm()
              }}
              className="inline-flex items-center gap-1.5 pr-1.5"
            >
              <span>{confirmLabel}</span>
              <span className="font-mono text-[10px] opacity-85 tabular-nums">{countdown}s</span>
            </button>
            <button
              type="button"
              onClick={() => setArmed(false)}
              aria-label="取消确认"
              className="flex h-7 w-7 items-center justify-center rounded-md bg-black/20 transition hover:bg-black/30"
            >
              <RotateCcw className="h-3 w-3" />
            </button>
          </motion.div>
        )}
      </AnimatePresence>
    </div>
  )
}
