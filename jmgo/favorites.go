package jmgo

import (
	"context"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

var accountFavoriteTotal = regexp.MustCompile(`(?:總數|总数)\s*:\s*(\d+)\s*/\s*\d+`)

// Favorites 读取本人收藏夹的一页，页码从 1 开始，folder 为空时查询全部。
func (s *Session) Favorites(ctx context.Context, folder string, page int) (FavoritePage, error) {
	if folder == "" {
		folder = "0"
	}
	if page < 1 || (folder != "0" && number(folder) == "") {
		return FavoritePage{}, ErrInvalid
	}
	a, err := s.begin(ctx, "")
	if err != nil {
		return FavoritePage{}, err
	}
	defer a.unlock()
	query := url.Values{"page": {strconv.Itoa(page)}, "folder": {folder}}
	doc, err := a.page(ctx, a.profilePath()+"/favorite/albums?"+query.Encode())
	if err != nil {
		return FavoritePage{}, err
	}
	total := accountFavoriteTotal.FindStringSubmatch(doc.Text())
	list := doc.Find(`select.user-select[name="movefolder-fid"]`)
	if total == nil || list.Length() == 0 {
		return FavoritePage{}, ErrUnavailable
	}
	out := FavoritePage{Folders: []Folder{}, Items: []Favorite{}}
	seen := make(map[string]string)
	for _, option := range list.Find("option").EachIter() {
		id, name := option.AttrOr("value", ""), strings.TrimSpace(option.Text())
		if id == "0" {
			continue
		}
		if number(id) == "" || name == "" || (seen[id] != "" && seen[id] != name) {
			return FavoritePage{}, ErrUnavailable
		}
		if seen[id] == "" {
			out.Folders = append(out.Folders, Folder{ID: id, Name: name})
			seen[id] = name
		}
	}
	if folder != "0" && seen[folder] == "" {
		return FavoritePage{}, ErrInvalid
	}
	for _, row := range doc.Find(`div[id^="favorites_album_"]`).EachIter() {
		id := number(accountSegment(row.Find(`a[href*="/album/"]`).First(), "/album/"))
		title := strings.TrimSpace(row.Find("div.video-title.title-truncate").First().Text())
		item := Favorite{ID: id, Title: title, State: "review"}
		if id != "" && title != "" {
			item.State = "available"
		}
		out.Items = append(out.Items, item)
	}
	if page == 1 && len(out.Items) == 0 && total[1] != "0" {
		return FavoritePage{}, ErrUnavailable
	}
	return out, nil
}

// 先确认主作品。已知作品但按钮缺失时仍可核对评论目标，不能推断未收藏。
func (a *sessionState) album(ctx context.Context, id string) (*bool, error) {
	doc, err := a.page(ctx, "/album/"+id+"/")
	if err != nil {
		return nil, err
	}
	root := catalogPage(doc)
	if catalogRestricted(root) {
		return nil, ErrUnsupported
	}
	known := false
	for _, label := range root.Find(".number").EachIter() {
		value := strings.Replace(catalogText(label), "：", ":", 1)
		if _, suffix, ok := strings.Cut(value, ":"); ok {
			value = strings.TrimSpace(suffix)
		}
		if digits, ok := strings.CutPrefix(strings.ToUpper(value), "JM"); ok {
			if number(strings.TrimSpace(digits)) != id {
				return nil, ErrUnavailable
			}
			known = true
		}
	}
	button := root.Find("a#album_favorite_" + id)
	if button.Length() != 1 {
		if known {
			return nil, nil
		}
		return nil, ErrUnavailable
	}
	marked := button.HasClass("btn-primary")
	_, disabled := button.Attr("disabled")
	if disabled || button.HasClass("disabled") || strings.EqualFold(button.AttrOr("aria-disabled", ""), "true") ||
		marked == button.HasClass("btn-default") {
		return nil, nil
	}
	return &marked, nil
}

// Favorited 查询本人收藏状态。无法可靠识别按钮时返回 nil 而不是 false。
func (s *Session) Favorited(ctx context.Context, id string) (*bool, error) {
	id = number(id)
	if id == "" {
		return nil, ErrInvalid
	}
	a, err := s.begin(ctx, "")
	if err != nil {
		return nil, err
	}
	defer a.unlock()
	return a.album(ctx, id)
}

// SetFavorite 只在原状态已知且与目标不同时提交一次；已达目标返回 ErrRejected。
func (s *Session) SetFavorite(ctx context.Context, id string, want bool) error {
	id = number(id)
	if id == "" {
		return ErrInvalid
	}
	action, path := "unfavorite", "/ajax/delete_favorite_album"
	form := url.Values{"album_id": {id}}
	if want {
		action, path = "favorite", "/ajax/favorite_album"
		form.Set("fid", "0")
	}
	a, err := s.begin(ctx, action)
	if err != nil {
		return err
	}
	defer a.unlock()
	before, err := a.album(ctx, id)
	if err != nil {
		return err
	}
	if before == nil {
		return ErrUnavailable
	}
	if *before == want {
		return ErrRejected
	}
	var ack struct {
		Status *int   `json:"status"`
		Msg    string `json:"msg"`
	}
	if err := a.submit(ctx, path, form, &ack); err != nil {
		return err
	}
	if strings.Contains(ack.Msg, "您需要登錄到喜愛的圖片") || strings.Contains(ack.Msg, "刪除漫畫，請登入") {
		return a.expire()
	}
	if ack.Status == nil {
		return ErrUnknown
	}
	if *ack.Status != 1 {
		return ErrRejected
	}
	after, err := a.album(ctx, id)
	return a.confirm(ctx, after != nil && *after == want, err)
}
