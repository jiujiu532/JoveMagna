package downloader

import (
	"errors"
	"path/filepath"
	"strings"
)

// 调用时已持有队列锁。禁止并行写相同目录；原任务结束后允许同一章补下。
func (m *Manager) hasConflict(chapters []ChapterInput, title, mangaURL, source, root string) bool {
	folder := filepath.Join(root, SanitizeFilename(title))
	selected := make(map[string]string, len(chapters))
	for _, ch := range chapters {
		selected[strings.ToLower(chapterDir(ch.Title))] = ch.URL
	}
	for _, t := range m.tasks {
		if !strings.EqualFold(filepath.Join(t.saveDir, SanitizeFilename(t.mangaTitle)), folder) {
			continue
		}
		u, ok := selected[strings.ToLower(FormatChapterDir(t.chapterNum, t.isRaw))]
		if !ok {
			continue
		}
		if u != t.chapterURL || source != t.sourceName || mangaURL != t.mangaURL || !t.finished {
			return true
		}
	}
	return false
}

func chapterDir(title string) string {
	return FormatChapterDir(ExtractChapterNumber(title), strings.Contains(strings.ToLower(title), "raw"))
}

// 不同标题可能规范化为相同文件夹，避免 ZIP 解压覆盖和队列误用另一章的图片。
func CheckChapterPaths(chapters []ChapterInput) error {
	seen := make(map[string]bool, len(chapters))
	for _, chapter := range chapters {
		if strings.TrimSpace(chapter.URL) == "" {
			return errors.New("章节地址不能为空")
		}
		dir := strings.ToLower(chapterDir(chapter.Title))
		if seen[dir] {
			return errors.New("所选章节的保存目录重名，请按版本或分卷分别选择，并使用不同的保存位置")
		}
		seen[dir] = true
	}
	return nil
}
