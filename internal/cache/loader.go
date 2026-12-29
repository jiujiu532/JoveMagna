package cache

import (
	"context"
	"sync"
	"time"
)

type flight[T any] struct {
	done    chan struct{}
	cancel  context.CancelFunc
	waiters int
	promote chan struct{}
	value   T
	err     error
}

// 同一资源只取一次。关闭某个页面不影响其他读者，最后一个等待者离开才停止回源。
type flights[T any] struct {
	mu      sync.Mutex
	pending map[string]*flight[T]
}

func (g *flights[T]) do(ctx context.Context, key string, timeout time.Duration, visible bool, fetch func(context.Context, <-chan struct{}) (T, error)) (T, error) {
	var zero T
	if err := ctx.Err(); err != nil {
		return zero, err
	}
	g.mu.Lock()
	f := g.pending[key]
	if f == nil {
		if g.pending == nil {
			g.pending = make(map[string]*flight[T])
		}
		shared, cancel := context.WithTimeout(context.Background(), timeout)
		f = &flight[T]{done: make(chan struct{}), cancel: cancel, promote: make(chan struct{})}
		g.pending[key] = f
		go func() {
			defer cancel()
			f.value, f.err = fetch(shared, f.promote)
			g.mu.Lock()
			if g.pending[key] == f {
				delete(g.pending, key)
			}
			close(f.done)
			g.mu.Unlock()
		}()
	}
	if visible {
		select {
		case <-f.promote:
		default:
			close(f.promote)
		}
	}
	f.waiters++
	g.mu.Unlock()

	select {
	case <-f.done:
		return f.value, f.err
	case <-ctx.Done():
		g.mu.Lock()
		f.waiters--
		if f.waiters == 0 && g.pending[key] == f {
			delete(g.pending, key)
			f.cancel()
		}
		g.mu.Unlock()
		return zero, ctx.Err()
	}
}

type result[T any] struct {
	value   T
	expires time.Time
}

// Loader 为小型只读元数据提供限条数的短缓存，零值可直接使用。图片仍用按字节计的 LRU。
type Loader[T any] struct {
	mu    sync.Mutex
	items map[string]result[T]
	calls flights[T]
}

func (l *Loader[T]) get(key string) (T, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	item, ok := l.items[key]
	return item.value, ok && time.Now().Before(item.expires)
}

func (l *Loader[T]) Load(ctx context.Context, key string, ttl, timeout time.Duration, fetch func(context.Context) (T, error)) (T, error) {
	if value, ok := l.get(key); ok {
		return value, nil
	}
	return l.calls.do(ctx, key, timeout, false, func(shared context.Context, _ <-chan struct{}) (T, error) {
		if value, ok := l.get(key); ok {
			return value, nil
		}
		value, err := fetch(shared)
		if err != nil {
			return value, err
		}
		if err := shared.Err(); err != nil {
			return value, err
		}
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.items == nil {
			l.items = make(map[string]result[T])
		}
		const limit = 256
		if len(l.items) >= limit {
			var first string
			var expiry time.Time
			for k, v := range l.items {
				if expiry.IsZero() || v.expires.Before(expiry) {
					first, expiry = k, v.expires
				}
			}
			delete(l.items, first)
		}
		l.items[key] = result[T]{value: value, expires: time.Now().Add(ttl)}
		return value, nil
	})
}
