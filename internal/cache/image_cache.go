package cache

import (
	"container/list"
	"context"
	"sync"
	"time"
)

type cacheEntry struct {
	key         string
	data        []byte
	contentType string
	createdAt   time.Time
}

// ImageCache 按原图字节限制 LRU 容量，在途请求按键合并。
type ImageCache struct {
	mu       sync.Mutex
	maxBytes int64
	curBytes int64
	ttl      time.Duration
	ll       *list.List
	items    map[string]*list.Element
	sf       flights[fetchResult]
}

func NewImageCache(maxBytes int64, ttl time.Duration) *ImageCache {
	if maxBytes <= 0 {
		maxBytes = 256 << 20 // 256 MB
	}
	if ttl <= 0 {
		ttl = 2 * time.Hour
	}
	return &ImageCache{
		maxBytes: maxBytes,
		ttl:      ttl,
		ll:       list.New(),
		items:    make(map[string]*list.Element),
	}
}

func (c *ImageCache) Get(key string) ([]byte, string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	el, ok := c.items[key]
	if !ok {
		return nil, "", false
	}
	ent := el.Value.(*cacheEntry)
	if time.Since(ent.createdAt) > c.ttl {
		c.removeElement(el)
		return nil, "", false
	}
	c.ll.MoveToFront(el)
	return ent.data, ent.contentType, true
}

func (c *ImageCache) Put(key string, data []byte, contentType string) {
	if len(data) == 0 || int64(len(data)) > c.maxBytes/4 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.items[key]; ok {
		ent := el.Value.(*cacheEntry)
		c.curBytes -= int64(len(ent.data))
		ent.data = data
		ent.contentType = contentType
		ent.createdAt = time.Now()
		c.curBytes += int64(len(data))
		c.ll.MoveToFront(el)
		c.evict()
		return
	}
	ent := &cacheEntry{
		key:         key,
		data:        data,
		contentType: contentType,
		createdAt:   time.Now(),
	}
	el := c.ll.PushFront(ent)
	c.items[key] = el
	c.curBytes += int64(len(data))
	c.evict()
}

func (c *ImageCache) evict() {
	for c.curBytes > c.maxBytes && c.ll.Len() > 0 {
		back := c.ll.Back()
		if back == nil {
			break
		}
		c.removeElement(back)
	}
}

func (c *ImageCache) removeElement(el *list.Element) {
	ent := el.Value.(*cacheEntry)
	c.curBytes -= int64(len(ent.data))
	delete(c.items, ent.key)
	c.ll.Remove(el)
}

type fetchResult struct {
	data []byte
	ct   string
}

// GetOrFetch 合并同一来源、同一授权范围的图片请求，没人再需要时释放传输配额。
func (c *ImageCache) GetOrFetch(ctx context.Context, key string, visible bool, fetcher func(context.Context, <-chan struct{}) ([]byte, string, error)) ([]byte, string, error) {
	if data, ct, ok := c.Get(key); ok {
		return data, ct, nil
	}
	result, err := c.sf.do(ctx, key, 22*time.Second, visible, func(shared context.Context, promote <-chan struct{}) (fetchResult, error) {
		if data, ct, ok := c.Get(key); ok {
			return fetchResult{data: data, ct: ct}, nil
		}
		data, ct, err := fetcher(shared, promote)
		if err != nil {
			return fetchResult{}, err
		}
		if err := shared.Err(); err != nil {
			return fetchResult{}, err
		}
		c.Put(key, data, ct)
		return fetchResult{data: data, ct: ct}, nil
	})
	return result.data, result.ct, err
}

func (c *ImageCache) Stats() (count int, bytes int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.items), c.curBytes
}
