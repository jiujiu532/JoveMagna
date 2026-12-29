import type { Chapter, DownloadLogEntry, ReadingLogEntry } from '../types'

// 下载记录的章节字段也可能是单篇作品名，不能一律拼成“第 … 话”。
export function downloadRange(entry: DownloadLogEntry) {
  const first = String(entry.from_chapter ?? '').trim()
  const last = String(entry.to_chapter ?? '').trim()
  const single = !first || !last || first === last
  const name = first || last
  if (!name || (single && name === String(entry.manga_title ?? '').trim())) return `共 ${entry.count} 章`
  const range = single ? name : `${first} 至 ${last}`
  const number = /^\d+(?:\.\d+)?$/
  const numeric = number.test(name) && (single || number.test(last))
  return `${numeric ? `第 ${range} 话` : range}（共 ${entry.count} 章）`
}

export type ChapterVersion = NonNullable<ReadingLogEntry['version']>

// 对齐下载器的标题标记，保留源站返回的章节顺序。
export function chaptersForVersion(chapters: Chapter[], version: ChapterVersion) {
  if (version !== 'translated' && version !== 'raw') return chapters
  return chapters.filter((chapter) => /raw/i.test(chapter.title) === (version === 'raw'))
}

export function resumeChapter(all: Chapter[], entry: ReadingLogEntry) {
  const version = entry.version ?? 'all'
  const chapters = chaptersForVersion(all, version)
  // 有地址时必须匹配地址；旧历史没有地址时，只接受同版本内唯一的非空标题。
  // 目录会插入或删除章节，下标只能用于展示，不是身份。
  const matches = chapters.flatMap((chapter, i) => {
    const same = entry.chapter_url?.trim()
      ? chapter.url === entry.chapter_url
      : entry.chapter_title?.trim() && chapter.title === entry.chapter_title
    return same ? [i] : []
  })
  const index = matches.length === 1 ? matches[0] : -1
  return { chapters, index, version }
}
