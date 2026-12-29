package jmgo

import (
	"regexp"
	"strings"

	"github.com/PuerkitoBio/goquery"
)

var catalogPayNotice = regexp.MustCompile(`付[費费]|需要?[購购][買买]|[購购][買买][後后]|[會会][員员](?:[專专][屬属享]|限定)|限[會会][員员]|需要?登[入录錄]|(?:[閱阅][讀读]|[內内]容)受限`)

// 相关推荐可以有自己的车号、阅读链接和标签，不能参与主作品校验或目录解析。
func catalogPage(doc *goquery.Document) *goquery.Selection {
	if doc == nil || doc.Selection == nil {
		return nil
	}
	root := doc.Selection.Clone()
	root.Find("script, style, template, #related_comics, .related-comics, .related, .recommendations, .owl-comic-block, #comments").Remove()
	return root
}

func catalogText(s *goquery.Selection) string {
	return strings.Join(strings.Fields(s.Text()), " ")
}

func catalogRestricted(root *goquery.Selection) bool {
	// 作品页从整个文档开始，列表卡片则可能把限制标在当前节点自身。
	matching := func(selector string) *goquery.Selection {
		return root.Filter(selector).AddSelection(root.Find(selector))
	}
	if matching(".paywall, .paid, .restricted, .locked, .vip-only, .login-required, .purchase-required").Length() != 0 {
		return true
	}
	marked := func(value string) bool {
		switch strings.ToLower(strings.TrimSpace(value)) {
		case "0", "0.0", "0.00", "false":
			return false
		}
		return true
	}
	for _, attr := range []string{"data-price", "data-purchased", "data-pay", "data-paid", "data-restricted", "data-locked"} {
		for _, node := range matching("[" + attr + "]").EachIter() {
			if marked(node.AttrOr(attr, "")) {
				return true
			}
		}
	}
	for _, node := range matching(".price, [itemprop=price]").EachIter() {
		if marked(node.AttrOr("content", catalogText(node))) {
			return true
		}
	}
	if body := root.Find("body"); body.Length() != 0 {
		root = body
	}
	return catalogPayNotice.MatchString(root.Text())
}
