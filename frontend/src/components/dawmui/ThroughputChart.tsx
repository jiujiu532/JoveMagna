import { useEffect, useMemo, useRef, useState } from 'react'
import { formatSpeed } from '@/api/client'
import { SegmentedControl } from './PhysicalPrimitives'

interface ThroughputChartProps {
  history: number[]
  currentSpeed: number
  running?: boolean
}

/**
 * 生产级 HTTP/2 实时吞吐趋势图：
 * - ResizeObserver 精确测量容器宽度，彻底消除左右留白
 * - Y/X 轴刻度 + 水平虚线参考网格 + 瞬时速率/6秒均值双序列
 * - 面积 / 柱状一键切换 + 悬停十字准线 Tooltip
 */
export function ThroughputChart({ history, currentSpeed, running = false }: ThroughputChartProps) {
  const [mode, setMode] = useState<'area' | 'bar'>('area')
  const [hoverIdx, setHoverIdx] = useState<number | null>(null)
  const containerRef = useRef<HTMLDivElement>(null)
  const [width, setWidth] = useState(760)

  useEffect(() => {
    const el = containerRef.current
    if (!el) return
    const update = () => {
      const next = Math.max(320, Math.floor(el.clientWidth))
      setWidth(next)
    }
    update()
    const ro = new ResizeObserver(update)
    ro.observe(el)
    return () => ro.disconnect()
  }, [])

  const points = useMemo(() => {
    const raw = history.length > 0 ? history.slice(-60) : []
    const padCount = Math.max(0, 60 - raw.length)
    return [...Array(padCount).fill(0), ...raw]
  }, [history])

  const avgSeries = useMemo(() => {
    return points.map((_, idx) => {
      const start = Math.max(0, idx - 5)
      const slice = points.slice(start, idx + 1)
      return slice.reduce((a, b) => a + b, 0) / slice.length
    })
  }, [points])

  const maxRaw = Math.max(128, ...points, currentSpeed)
  const yMax = Math.ceil(maxRaw / 256) * 256
  const yTicks = [yMax, Math.round(yMax * 0.66), Math.round(yMax * 0.33), 0]

  const W = width
  const H = 168
  const padL = 56
  const padR = 12
  const padT = 12
  const padB = 24
  const plotW = Math.max(120, W - padL - padR)
  const plotH = H - padT - padB

  const xOf = (i: number) => padL + (i / (points.length - 1)) * plotW
  const yOf = (v: number) => padT + plotH - (Math.max(0, v) / yMax) * plotH

  const linePath = points
    .map((v, i) => `${i === 0 ? 'M' : 'L'} ${xOf(i).toFixed(1)} ${yOf(v).toFixed(1)}`)
    .join(' ')

  const areaPath = `${linePath} L ${xOf(points.length - 1).toFixed(1)} ${(padT + plotH).toFixed(1)} L ${padL} ${(padT + plotH).toFixed(1)} Z`

  const avgPath = avgSeries
    .map((v, i) => `${i === 0 ? 'M' : 'L'} ${xOf(i).toFixed(1)} ${yOf(v).toFixed(1)}`)
    .join(' ')

  const handleMouseMove = (e: React.MouseEvent<SVGSVGElement>) => {
    const rect = e.currentTarget.getBoundingClientRect()
    const relX = e.clientX - rect.left
    if (relX < padL || relX > W - padR) {
      setHoverIdx(null)
      return
    }
    const idx = Math.round(((relX - padL) / plotW) * (points.length - 1))
    setHoverIdx(Math.max(0, Math.min(points.length - 1, idx)))
  }

  const activeSpeed = hoverIdx !== null ? points[hoverIdx] : currentSpeed
  const activeAvg = hoverIdx !== null ? avgSeries[hoverIdx] : avgSeries[avgSeries.length - 1]
  const activeSecAgo = hoverIdx !== null ? points.length - 1 - hoverIdx : 0

  return (
    <div className="flex h-full flex-col justify-between rounded-xl border border-[var(--border)] bg-[var(--surface)] p-4">
      <div className="mb-2.5 flex flex-wrap items-center justify-between gap-2.5">
        <div className="flex flex-wrap items-center gap-3">
          <div className="flex items-center gap-2">
            <span
              className={`h-2 w-2 rounded-full ${
                running ? 'animate-pulse bg-[var(--brand)]' : 'bg-[var(--ok)]'
              }`}
            />
            <h3 className="text-sm font-semibold text-[var(--ink)]">近 60 秒 HTTP/2 吞吐</h3>
          </div>
          <div className="flex items-center gap-3 text-[11px] text-[var(--ink-2)]">
            <span className="inline-flex items-center gap-1.5">
              <span className="h-[2px] w-3 rounded-full bg-[var(--brand)]" />
              瞬时
            </span>
            <span className="inline-flex items-center gap-1.5">
              <span className="h-0 w-3 border-t border-dashed border-[var(--ink-2)]" />
              6 秒均值
            </span>
          </div>
        </div>

        <div className="flex items-center gap-2">
          <div className="hidden items-center gap-1.5 rounded-md border border-[var(--border)] bg-[var(--bg-subtle)] px-2.5 py-1 text-[11px] leading-none text-[var(--ink-2)] tabular-nums sm:inline-flex">
            <span>{activeSecAgo === 0 ? (running ? '实时' : '待命') : `-${activeSecAgo}s`}</span>
            <span className="font-semibold text-[var(--brand)]">{formatSpeed(activeSpeed)}</span>
            <span className="text-[var(--ink-3)]">/</span>
            <span>均 {formatSpeed(activeAvg)}</span>
          </div>
          <SegmentedControl
            size="sm"
            value={mode}
            onChange={setMode}
            options={[
              { value: 'area', label: '面积' },
              { value: 'bar', label: '柱状' },
            ]}
          />
        </div>
      </div>

      <div ref={containerRef} className="relative w-full">
        <svg
          width={W}
          height={H}
          viewBox={`0 0 ${W} ${H}`}
          className="block w-full select-none overflow-visible"
          onMouseMove={handleMouseMove}
          onMouseLeave={() => setHoverIdx(null)}
        >
          <defs>
            <linearGradient id="jove-speed-fill" x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stopColor="var(--brand)" stopOpacity="0.28" />
              <stop offset="100%" stopColor="var(--brand)" stopOpacity="0.01" />
            </linearGradient>
          </defs>

          {/* 水平参考网格与 Y 轴刻度 */}
          {yTicks.map((tick) => {
            const y = yOf(tick)
            return (
              <g key={tick}>
                <line
                  x1={padL}
                  x2={W - padR}
                  y1={y}
                  y2={y}
                  stroke="var(--border)"
                  strokeDasharray={tick === 0 ? undefined : '3 4'}
                />
                <text
                  x={padL - 8}
                  y={y + 3.5}
                  textAnchor="end"
                  className="fill-[var(--ink-3)] text-[10.5px] tabular-nums"
                >
                  {formatSpeed(tick)}
                </text>
              </g>
            )
          })}

          {/* X 轴时间刻度 */}
          {[0, 15, 30, 45, 59].map((idx) => (
            <text
              key={idx}
              x={xOf(idx)}
              y={H - 5}
              textAnchor={idx === 0 ? 'start' : idx === 59 ? 'end' : 'middle'}
              className="fill-[var(--ink-3)] text-[10.5px] tabular-nums"
            >
              {idx === 59 ? '现在' : `-${59 - idx}s`}
            </text>
          ))}

          {/* 数据序列 */}
          {mode === 'area' ? (
            <>
              <path d={areaPath} fill="url(#jove-speed-fill)" />
              <path
                d={linePath}
                fill="none"
                stroke="var(--brand)"
                strokeWidth="2"
                strokeLinejoin="round"
                strokeLinecap="round"
              />
            </>
          ) : (
            points.map((v, i) => {
              const barW = Math.max(3, plotW / points.length - 3)
              const x = xOf(i) - barW / 2
              const y = yOf(v)
              const h = Math.max(1.5, padT + plotH - y)
              return (
                <rect
                  key={i}
                  x={x}
                  y={y}
                  width={barW}
                  height={h}
                  rx={1.5}
                  fill={hoverIdx === i ? 'var(--brand-hover)' : 'var(--brand)'}
                  fillOpacity={hoverIdx === i ? 0.95 : 0.72}
                />
              )
            })
          )}

          {/* 滑动均值虚线 */}
          <path
            d={avgPath}
            fill="none"
            stroke="var(--ink-2)"
            strokeWidth="1.25"
            strokeDasharray="4 4"
            strokeOpacity="0.65"
          />

          {/* 悬停十字准线与圆点 */}
          {hoverIdx !== null && (
            <g className="pointer-events-none">
              <line
                x1={xOf(hoverIdx)}
                x2={xOf(hoverIdx)}
                y1={padT}
                y2={padT + plotH}
                stroke="var(--border-strong)"
                strokeDasharray="3 3"
              />
              <circle
                cx={xOf(hoverIdx)}
                cy={yOf(points[hoverIdx])}
                r="4"
                fill="var(--surface)"
                stroke="var(--brand)"
                strokeWidth="2"
              />
            </g>
          )}
        </svg>

        {/* 精准悬停 Tooltip */}
        {hoverIdx !== null && (
          <div
            className="pointer-events-none absolute top-1 z-20 -translate-x-1/2 rounded-lg border border-[var(--border-strong)] bg-[var(--surface)]/95 px-2.5 py-1.5 text-[11px] shadow-lg backdrop-blur-md tabular-nums"
            style={{
              left: `${Math.min(88, Math.max(14, (xOf(hoverIdx) / W) * 100))}%`,
            }}
          >
            <div className="text-[10px] text-[var(--ink-3)]">
              {activeSecAgo === 0 ? '当前时刻' : `${activeSecAgo} 秒前`}
            </div>
            <div className="mt-0.5 flex items-center gap-2 text-[var(--ink)]">
              <span className="h-1.5 w-1.5 rounded-full bg-[var(--brand)]" />
              <span>{formatSpeed(points[hoverIdx])}</span>
            </div>
            <div className="flex items-center gap-2 text-[var(--ink-2)]">
              <span className="h-1.5 w-1.5 rounded-full bg-[var(--ink-3)]" />
              <span>均 {formatSpeed(avgSeries[hoverIdx])}</span>
            </div>
          </div>
        )}
      </div>
    </div>
  )
}
