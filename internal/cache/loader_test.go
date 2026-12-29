package cache

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func TestSharedFetchLifetime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c := NewImageCache(0, 0)
		var calls atomic.Int32
		finish := make(chan struct{})
		fetch := func(ctx context.Context, promote <-chan struct{}) ([]byte, string, error) {
			calls.Add(1)
			select {
			case <-promote:
			case <-ctx.Done():
				return nil, "", ctx.Err()
			}
			select {
			case <-finish:
				return []byte("page"), "image/png", nil
			case <-ctx.Done():
				return nil, "", ctx.Err()
			}
		}
		prefetch, cancel := context.WithCancel(t.Context())
		defer cancel()
		go func() {
			if _, _, err := c.GetOrFetch(prefetch, "shared", false, fetch); !errors.Is(err, context.Canceled) {
				t.Error("预读未能独立取消")
			}
		}()
		synctest.Wait()
		go func() {
			data, _, err := c.GetOrFetch(t.Context(), "shared", true, fetch)
			if err != nil || string(data) != "page" {
				t.Error("取消预读影响了同页的前台读取")
			}
		}()
		synctest.Wait()
		cancel()
		synctest.Wait()
		close(finish)
		synctest.Wait()
		if calls.Load() != 1 {
			t.Fatal("同一图片不应重复回源")
		}
	})
}

func TestLastWaiterCancelsAndFailuresAreNotCached(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var loader Loader[int]
		ctx, cancel := context.WithCancel(t.Context())
		stopped := false
		go func() {
			_, _ = loader.Load(ctx, "a", time.Minute, time.Second, func(shared context.Context) (int, error) {
				<-shared.Done()
				stopped = true
				return 0, shared.Err()
			})
		}()
		synctest.Wait()
		cancel()
		synctest.Wait()
		if !stopped {
			t.Fatal("所有请求已离开，但回源仍占用配额")
		}
		calls := 0
		load := func() int {
			value, _ := loader.Load(t.Context(), "a", time.Minute, time.Second, func(context.Context) (int, error) {
				calls++
				if calls == 1 {
					return 0, errors.New("模拟失败")
				}
				return calls, nil
			})
			return value
		}
		if load() != 0 || load() != 2 || load() != 2 {
			t.Fatal("失败不缓存，成功在有效期内复用")
		}
		time.Sleep(time.Minute)
		if load() != 3 {
			t.Fatal("缓存到期未更新")
		}
	})
}
