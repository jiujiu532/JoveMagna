type Bounds = { top: number; bottom: number }
type PageElement = { getBoundingClientRect: () => Bounds } | null

// 条漫高度差异大，按上下边界二分到可见区，只比较实际相交的页面。章末操作区不算页。
export function visiblePage(viewport: Bounds, pages: PageElement[]) {
  let low = 0
  let high = pages.length
  while (low < high) {
    const mid = (low + high) >>> 1
    const el = pages[mid]
    if (!el) break
    if (el.getBoundingClientRect().bottom <= viewport.top) low = mid + 1
    else high = mid
  }
  let page = 0
  let most = 0
  for (let i = low; i < pages.length; i++) {
    const rect = pages[i]?.getBoundingClientRect()
    if (!rect) continue
    if (rect.top >= viewport.bottom) break
    const shown = Math.min(rect.bottom, viewport.bottom) - Math.max(rect.top, viewport.top)
    if (shown > most) {
      page = i + 1
      most = shown
    }
  }
  return page
}
