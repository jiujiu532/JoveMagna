import { useCallback, useLayoutEffect, useRef, useState, type RefObject, type SetStateAction } from 'react'
import { Button } from '@/components/ui/button'
import type { ChapterVersion } from '@/lib/chapterVersion'
import type { Chapter, MangaInfo } from '@/types'
import { createProgress } from './client'
import { applyChoice, restorePage, type Entry, type Place, type Snapshot } from './sync'
import { visiblePage } from './viewport'

type Controls = {
  measure: () => void
  jump: (page: number) => void
  read: () => void
  restore: (position: Place | null) => void
  stop: (save?: boolean) => void
}

type Options = {
  manga: MangaInfo
  chapters: Chapter[]
  index: number
  version: ChapterVersion
  resume: boolean
  firstLoaded: boolean
  manifest: string
  total: number
  scrollRef: RefObject<HTMLDivElement | null>
  pagesRef: RefObject<(HTMLDivElement | null)[]>
  setPage: (page: number) => void
  changeChapter: (next: SetStateAction<number>) => void
}

export function useReaderProgress({
  manga, chapters, index, version, resume, firstLoaded, manifest, total, scrollRef, pagesRef, setPage, changeChapter,
}: Options) {
  const [snapshot, setSnapshot] = useState<Snapshot>({ phase: 'checking' })
  const [sync] = useState(() => createProgress({ source: manga.source, manga_url: manga.url, version }, setSnapshot))
  const [hint, setHint] = useState('')
  const entry = useRef<Entry>(resume ? 'resume' : 'open')
  const controls = useRef<Controls | null>(null)
  const chapter = chapters[index]

  useLayoutEffect(() => {
    void sync.check()
    return () => sync.close()
  }, [sync])

  useLayoutEffect(() => {
    const root = scrollRef.current
    if (!root || !chapter || !total) return
    const pages = pagesRef.current
    const book = {
      manga_title: manga.title, manga_url: manga.url, cover: manga.cover, source: manga.source, version,
      chapter_title: chapter.title, chapter_url: chapter.url, chapter_index: index, total_pages: total, manifest,
    }
    let mode = entry.current
    let intentional = mode === 'manual'
    let allowInitial = mode === 'open' || mode === 'resume'
    let decided = intentional
    let anchor: number | null = null
    let input = false
    let lastTop = root.scrollTop
    let lastHeight = 0
    let frame = 0
    let stopped = false
    setHint('')

    function restore(saved: Place | null) {
      decided = true
      intentional = input = false
      lastHeight = 0
      anchor = null
      setHint('')
      if (!saved) return
      const page = restorePage(saved, book)
      if (saved.chapter_url !== book.chapter_url) {
        setHint('站内进度在另一章，未自动跳转。')
      } else if (!page) {
        setHint('本章图片清单已变化，未恢复旧页码。')
      } else if (mode === 'open') {
        if (page !== 1) setHint('已从头打开本章。')
      } else {
        anchor = page
      }
    }

    function measure() {
      if (stopped || !root || !pages[0]?.dataset.loaded) return
      // 滚动条拖动和辅助技术未必产生滚轮事件；排除图片重排与自身定位导致的位移。
      if (!intentional && root.scrollTop !== lastTop && (input || root.scrollHeight === lastHeight)) read()
      if (!decided && sync.state.phase === 'ready') {
        restore(typeof mode === 'object' ? mode : sync.state.current ?? null)
      }
      // 懒加载的前页会改变目标页偏移。只在本人开始滚动前，随版面变化重新对齐。
      const viewport = root.getBoundingClientRect()
      const target = anchor && pages[anchor - 1]
      if (target) {
        const first = pages[0].getBoundingClientRect()
        const delta = target.getBoundingClientRect().top - first.top - root.scrollTop
        if (Math.abs(delta) > 1) root.scrollTop += delta
      }
      lastTop = root.scrollTop
      lastHeight = root.scrollHeight
      const page = visiblePage(viewport, pages)
      if (!page) return
      setPage(page)
      if (!anchor && (intentional || allowInitial) && manifest && pages[page - 1]?.dataset.loaded) {
        sync.visit({ ...book, page }, intentional)
      }
    }
    const schedule = () => {
      if (!frame && !stopped) frame = requestAnimationFrame(() => { frame = 0; measure() })
    }
    const read = () => {
      intentional = decided = true
      anchor = null
      setHint('')
    }
    const onInput = () => { input = true }
    const onPointer = (event: PointerEvent) => {
      if (event.target === root) onInput()
    }
    const onKey = (event: KeyboardEvent) => {
      if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key)) onInput()
    }
    const flush = () => { measure(); void sync.flush() }
    const onVisibility = () => { if (document.hidden) flush() }
    const observer = new ResizeObserver(schedule)
    observer.observe(root)
    for (const el of pages) if (el) observer.observe(el)
    root.addEventListener('load', schedule, true)
    root.addEventListener('scroll', schedule, { passive: true })
    root.addEventListener('wheel', onInput, { passive: true })
    root.addEventListener('touchmove', onInput, { passive: true })
    root.addEventListener('pointerdown', onPointer)
    root.addEventListener('keydown', onKey)
    window.addEventListener('pagehide', flush)
    document.addEventListener('visibilitychange', onVisibility)

    function stop(save = true) {
      if (stopped || !root) return
      if (save) flush()
      stopped = true
      controls.current = null
      cancelAnimationFrame(frame)
      observer.disconnect()
      root.removeEventListener('load', schedule, true)
      root.removeEventListener('scroll', schedule)
      root.removeEventListener('wheel', onInput)
      root.removeEventListener('touchmove', onInput)
      root.removeEventListener('pointerdown', onPointer)
      root.removeEventListener('keydown', onKey)
      window.removeEventListener('pagehide', flush)
      document.removeEventListener('visibilitychange', onVisibility)
    }
    controls.current = {
      measure, stop,
      jump(page) {
        const el = pages[page - 1]
        if (!el) return
        read()
        el.scrollIntoView({ block: 'start', behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' })
        schedule()
      },
      read() { read(); measure() },
      restore(place) {
        mode = 'resume'
        allowInitial = false
        restore(place)
        measure()
      },
    }
    schedule()
    return stop
  }, [chapter, index, manga, manifest, pagesRef, scrollRef, setPage, sync, total, version])

  useLayoutEffect(() => {
    if (firstLoaded) controls.current?.measure()
  }, [firstLoaded, snapshot])

  const finish = useCallback(() => controls.current?.stop(), [])
  const switchChapter = useCallback((next: SetStateAction<number>, target: Entry = 'manual') => {
    // 冲突选择已经裁定保留哪一端，不能在离开旧章节时再采样并反写旧位置。
    controls.current?.stop(target === 'manual')
    entry.current = target
    changeChapter(next)
  }, [changeChapter])

  const follow = (place?: Place | null) => {
    if (place && place.chapter_url !== chapter?.url) {
      const exact = chapters.findIndex((item) => item.url === place.chapter_url)
      if (exact >= 0) {
        switchChapter(exact, place)
        return
      }
    }
    applyChoice(entry, place, controls.current?.restore)
  }
  const { phase, current, local } = snapshot
  const canContinue = hint && current && chapters.some((item) => item.url === current.chapter_url) &&
    (current.chapter_url !== chapter?.url || (current.manifest === manifest && current.total_pages === total))
  const notice = (phase === 'conflict' || phase === 'error' || (total > 0 && (hint || !manifest))) && (
    <aside
      aria-label="阅读进度"
      className="dark fixed inset-x-3 bottom-20 z-30 mx-auto max-h-[60dvh] max-w-lg overflow-y-auto rounded-2xl bg-[#14171d]/95 px-4 py-3 text-sm text-[#eef1f6] shadow-lg backdrop-blur-xl"
    >
      {phase === 'conflict' && local ? (
        <>
          <div role="status" className="space-y-1">
            <p className="font-semibold">{current ? '两端进度不同，保留哪一个？' : '上次的进度还未同步'}</p>
            <Location label="本机" place={local} />
            {current && <Location label="站内" place={current} />}
          </div>
          <div className="mt-3 flex flex-wrap justify-end gap-2">
            <Button type="button" variant="secondary" onClick={() => follow(sync.choose(false))}>
              {current ? '用站内进度' : '放弃这次记录'}
            </Button>
            <Button type="button" onClick={() => follow(sync.choose(true))}>保留本机进度</Button>
          </div>
        </>
      ) : phase === 'error' ? (
        <div className="flex flex-wrap items-center justify-between gap-2">
          <span role="status">暂时无法确认阅读进度</span>
          <Button type="button" variant="secondary" onClick={() => void sync.check()}>重新检查</Button>
        </div>
      ) : !manifest ? (
        <p role="status">缺少图片清单，本章进度暂不更新。</p>
      ) : (
        <>
          <div role="status">
            <p>{hint}</p>
            {current && <Location label="上次" place={current} />}
          </div>
          <div className="mt-2 flex flex-wrap justify-end gap-2">
            <Button type="button" variant="secondary" onClick={() => controls.current?.read()}>从这里读</Button>
            {canContinue && <Button type="button" onClick={() => follow(current)}>继续上次</Button>}
          </div>
        </>
      )}
    </aside>
  )
  return {
    switchChapter, notice, finish,
    jumpToPage: (page: number) => controls.current?.jump(page),
  }
}

function Location({ label, place }: { label: string; place: Place }) {
  return (
    <p className="flex gap-2 text-[#c9d0dc]">
      <span className="shrink-0">{label}</span>
      <span className="truncate" title={place.chapter_title}>{place.chapter_title}</span>
      <span className="shrink-0 tabular-nums">第 {place.page} 页</span>
    </p>
  )
}
