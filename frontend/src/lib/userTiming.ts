import { useLayoutEffect } from 'react'
import { useIsPresent } from 'framer-motion'

type Step = 'search' | 'popular' | 'latest' | 'chapters' | 'reader-open' | 'reader-switch'
const enabled = typeof window !== 'undefined' && new URLSearchParams(window.location.search).get('perf') === '1'

// 后台标签页的动画帧可能暂停，切走再回来时整次观测作废。
let visibilityEpoch = 0
if (enabled) document.addEventListener('visibilitychange', () => { visibilityEpoch++ })

// 仅在当前页面显式启用。时间线只保留各固定名称的最近一次成功，不写入业务参数。
export function startTiming(step: Step) {
  if (!enabled || !window.performance?.measure || document.hidden) return
  const name = `jove:${step}-ready`
  const epoch = visibilityEpoch
  const start = performance.now()
  let cancelled = false
  let frame: number | undefined

  // DOM 提交后跨过一次绘制机会，不把请求完成或第一帧回调当作实际绘制。
  const ready = (image?: HTMLImageElement) => {
    if (cancelled || frame !== undefined || document.hidden) return
    frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(() => {
        if (cancelled || document.hidden || epoch !== visibilityEpoch) return
        if (image) {
          if (!image.isConnected || !image.complete || !image.naturalWidth) return
          const rect = image.getBoundingClientRect()
          if (!rect.width || !rect.height || rect.bottom <= 0 || rect.top >= window.innerHeight) return
        }
        try {
          performance.clearMeasures(name)
          performance.measure(name, { start })
        } catch {
          // 浏览器不支持数值起点时跳过，不影响正常使用。
        }
      })
    })
  }

  return {
    ready,
    imageRef(image: HTMLImageElement | null) {
      if (!image || cancelled || frame !== undefined) return
      image.decode?.().then(() => ready(image), () => {})
    },
    cancel() {
      cancelled = true
      if (frame !== undefined) cancelAnimationFrame(frame)
    },
  }
}

export type LoadTiming = ReturnType<typeof startTiming>

// 退出动画期间旧页面仍可能挂载，不计入已经离开的列表或详情。
export function useResultTiming(timing: LoadTiming) {
  const present = useIsPresent()
  useLayoutEffect(() => {
    if (!present || !timing) return
    timing.ready()
    return timing.cancel
  }, [present, timing])
}
