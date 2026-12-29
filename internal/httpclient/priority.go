package httpclient

import (
	"context"
	"slices"
	"sync"
)

type readerPriority struct{}

// WithReaderPriority 在阅读器加入同页预读时升级其排队位置，不扩大主机总额度。
func WithReaderPriority(ctx context.Context, promote <-chan struct{}) context.Context {
	return context.WithValue(ctx, readerPriority{}, promote)
}

type hostRequest struct {
	reader bool
	ready  chan struct{}
}

type hostBudget struct {
	active, background int
	waiting            []*hostRequest
}

// HostLimiter 为交互阅读保留每主机的最后一个位置，其余位置按排队顺序分配。
type HostLimiter struct {
	mu      sync.Mutex
	limit   int
	buckets map[string]*hostBudget
}

func NewHostLimiter(perHost int) *HostLimiter {
	return &HostLimiter{limit: max(4, perHost), buckets: make(map[string]*hostBudget)}
}

func (hl *HostLimiter) SetLimit(perHost int) {
	hl.mu.Lock()
	defer hl.mu.Unlock()
	hl.limit = max(4, perHost)
	// 不换桶，缩容时仍计入尚未结束的请求。
	for _, b := range hl.buckets {
		hl.admit(b)
	}
}

func (hl *HostLimiter) admit(b *hostBudget) {
	for b.active < hl.limit && len(b.waiting) > 0 {
		i := 0
		if b.background >= hl.limit-1 {
			i = slices.IndexFunc(b.waiting, func(r *hostRequest) bool { return r.reader })
			if i < 0 {
				return
			}
		}
		r := b.waiting[i]
		b.waiting = slices.Delete(b.waiting, i, i+1)
		b.active++
		if !r.reader {
			b.background++
		}
		close(r.ready)
	}
}

func (hl *HostLimiter) Acquire(ctx context.Context, rawURL string) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	host := extractHost(rawURL)
	promote, _ := ctx.Value(readerPriority{}).(<-chan struct{})
	r := &hostRequest{ready: make(chan struct{})}
	select {
	case <-promote:
		r.reader = true
		promote = nil
	default:
	}
	hl.mu.Lock()
	b := hl.buckets[host]
	if b == nil {
		b = &hostBudget{}
		hl.buckets[host] = b
	}
	b.waiting = append(b.waiting, r)
	hl.admit(b)
	hl.mu.Unlock()

	release := func() {
		hl.mu.Lock()
		defer hl.mu.Unlock()
		select {
		case <-r.ready:
			b.active--
			if !r.reader {
				b.background--
			}
		default:
			// 排队中取消；若刚好已获准，则走上面的归还分支。
			i := slices.Index(b.waiting, r)
			b.waiting = slices.Delete(b.waiting, i, i+1)
		}
		hl.admit(b)
		if b.active == 0 && len(b.waiting) == 0 {
			delete(hl.buckets, host)
		}
	}
	for {
		select {
		case <-r.ready:
			return release, nil
		case <-promote:
			promote = nil
			hl.mu.Lock()
			select {
			case <-r.ready:
				// 已经开始传输，不改动原额度的归还方式。
			default:
				r.reader = true
				hl.admit(b)
			}
			hl.mu.Unlock()
		case <-ctx.Done():
			release()
			return nil, ctx.Err()
		}
	}
}
