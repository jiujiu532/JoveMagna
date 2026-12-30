package api

import (
	"context"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

// 比较同一批慢来源、同一查询和相同规模目录的首个可操作快照，计时不包含造数。
func TestCatalogFirstFrameSample(t *testing.T) {
	for _, known := range []bool{false, true} {
		name := "unknown"
		if known {
			name = "known"
		}
		t.Run(name, func(t *testing.T) {
			a := sources.MangaCard{Title: "Echo", Source: "A", URL: "https://a.test/book"}
			c := sources.MangaCard{Title: "Echo 2", Source: "B", URL: "https://b.test/book"}
			slow := func(card sources.MangaCard) browseStub {
				return browseStub{name: card.Source, load: func(ctx context.Context, _ browseQuery) ([]sources.MangaCard, error) {
					select {
					case <-time.After(20 * time.Millisecond):
						return []sources.MangaCard{card}, nil
					case <-ctx.Done():
						return nil, ctx.Err()
					}
				}}
			}
			s := platformFixture(t, t.TempDir(), slow(a), slow(c))
			cards := make([]sources.MangaCard, 1000)
			for i := range cards {
				cards[i] = sources.MangaCard{Title: fmt.Sprintf("样本 %d", i), Source: "A", URL: fmt.Sprintf("https://a.test/%d", i)}
			}
			if known {
				cards[0] = a
			}
			if err := s.catalog.Remember(cards); err != nil {
				t.Fatal(err)
			}
			b := baselineRun{server: s, handler: s.businessRoutes()}
			w := b.serve(t, "/api/search?q=echo&stream=1", nil)
			dec := json.NewDecoder(w.Body)
			var first browseSnapshot
			if !w.Flushed || w.first.IsZero() || dec.Decode(&first) != nil || len(first.Items) == 0 || (first.LocalCount > 0) != known {
				t.Fatal("未交付可用首帧")
			}
			last := first
			for !last.Done {
				var next browseSnapshot
				if err := dec.Decode(&next); err != nil {
					t.Fatal(err)
				}
				last = next
			}
			if last.Completed != 2 || last.Failed != 0 || len(last.Items) != 2 || last.Items[0].Source == last.Items[1].Source {
				t.Fatal("补搜结果不完整")
			}
			if known && (first.Completed != 0 || last.Items[0] != a) {
				t.Fatal("本地命中未先展示或被挪动")
			}
			baselineLog(t, map[string]any{"operation": "catalog_search", "scenario": name, "source_delay_ms": 20, "entries": len(cards), "cards": len(last.Items), "first_batch_us": w.first.Sub(w.start).Microseconds(), "route_us": w.elapsed.Microseconds()})
		})
	}
}
