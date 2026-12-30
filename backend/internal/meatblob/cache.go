package meatblob

import (
	"sync"
)

const thumbCacheMaxEntryBytes = 64 << 10 // cache blobs <= 64 KB (thumbnails)

// ThumbCache is a simple RWMutex-protected in-RAM map with a FIFO size cap for hot thumbnails (<= 64 KB).
// Reads take RLock() with zero mutations or linked-list GC pointers, serving ~12k-16k thumbs at 0 syscalls.
type ThumbCache struct {
	mu       sync.RWMutex
	maxBytes int64
	used     int64
	items    map[string][]byte
	order    []string
	head     int
}

func NewThumbCache(maxBytes int64) *ThumbCache {
	if maxBytes <= 0 {
		return nil
	}
	return &ThumbCache{
		maxBytes: maxBytes,
		items:    make(map[string][]byte, 1024),
	}
}

func (c *ThumbCache) Get(sha string) ([]byte, bool) {
	if c == nil {
		return nil, false
	}
	c.mu.RLock()
	data, ok := c.items[sha]
	c.mu.RUnlock()
	return data, ok
}

// Put copies data defensively (safe when caller reuses pooled buffers) and caches it if it fits.
func (c *ThumbCache) Put(sha string, data []byte) {
	if c == nil || len(data) == 0 || len(data) > thumbCacheMaxEntryBytes || int64(len(data)) > c.maxBytes {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, exists := c.items[sha]; exists {
		return
	}
	cp := make([]byte, len(data))
	copy(cp, data)
	c.insertLocked(sha, cp)
}

// PutOwned stores an already-immutable slice with zero extra copy.
func (c *ThumbCache) PutOwned(sha string, owned []byte) {
	if c == nil || len(owned) == 0 || len(owned) > thumbCacheMaxEntryBytes || int64(len(owned)) > c.maxBytes {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, exists := c.items[sha]; exists {
		return
	}
	c.insertLocked(sha, owned)
}

func (c *ThumbCache) insertLocked(sha string, data []byte) {
	c.items[sha] = data
	c.order = append(c.order, sha)
	c.used += int64(len(data))

	for c.used > c.maxBytes && c.head < len(c.order) {
		evKey := c.order[c.head]
		c.order[c.head] = ""
		c.head++
		if evData, ok := c.items[evKey]; ok {
			delete(c.items, evKey)
			c.used -= int64(len(evData))
		}
	}
	c.compactOrderLocked()
}

func (c *ThumbCache) compactOrderLocked() {
	// Compact when head advances halfway OR deleted tombstones accumulate.
	live := len(c.items)
	if c.head > 1024 && c.head*2 >= len(c.order) {
		remaining := copy(c.order, c.order[c.head:])
		clear(c.order[remaining:])
		c.order = c.order[:remaining]
		c.head = 0
	}
	if len(c.order)-c.head > 2*live+1024 {
		compacted := make([]string, 0, live)
		for _, k := range c.order[c.head:] {
			if _, ok := c.items[k]; ok {
				compacted = append(compacted, k)
			}
		}
		c.order = compacted
		c.head = 0
	}
}

func (c *ThumbCache) Delete(sha string) {
	if c == nil {
		return
	}
	c.mu.Lock()
	if data, ok := c.items[sha]; ok {
		delete(c.items, sha)
		c.used -= int64(len(data))
		c.compactOrderLocked()
	}
	c.mu.Unlock()
}

func (c *ThumbCache) Stats() (bytes, items int64) {
	if c == nil {
		return 0, 0
	}
	c.mu.RLock()
	bytes = c.used
	items = int64(len(c.items))
	c.mu.RUnlock()
	return bytes, items
}
