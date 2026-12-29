import type { Chapter, ReadingLogEntry } from '../types'

export type ChapterVersion = NonNullable<ReadingLogEntry['version']>

// 对齐下载器的标题标记，保留源站返回的章节顺序。
export function chaptersForVersion(chapters: Chapter[], version: ChapterVersion) {
  if (version !== 'translated' && version !== 'raw') return chapters
  return chapters.filter((chapter) => /raw/i.test(chapter.title) === (version === 'raw'))
}

export function resumeChapter(all: Chapter[], entry: ReadingLogEntry) {
  const version = entry.version ?? 'all'
  const chapters = chaptersForVersion(all, version)
  const exact = chapters.findIndex((c) => c.url === entry.chapter_url)
  const matched = exact >= 0 ? exact : chapters.findIndex((c) => c.title === entry.chapter_title)
  const index = matched >= 0 ? matched : Math.min(chapters.length - 1, Math.max(0, entry.chapter_index || 0))
  return { chapters, index, version }
}
