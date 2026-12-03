package metadata

import (
	"sync"
	"time"
)

type cacheEntry struct {
	value     any
	expiresAt time.Time
}

// Cache provides bounded per-connection metadata caching with TTL and explicit invalidation.
type Cache struct {
	mu      sync.RWMutex
	ttl     time.Duration
	maxSize int
	byConn  map[string]map[string]cacheEntry
}

// NewCache constructs a metadata cache.
func NewCache(ttl time.Duration, maxEntriesPerConn int) *Cache {
	if ttl <= 0 {
		ttl = 60 * time.Second
	}
	if maxEntriesPerConn <= 0 {
		maxEntriesPerConn = 256
	}
	return &Cache{
		ttl:     ttl,
		maxSize: maxEntriesPerConn,
		byConn:  make(map[string]map[string]cacheEntry),
	}
}

// Get retrieves a cached value if present and not expired.
func (c *Cache) Get(connID, key string) (any, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	connMap, ok := c.byConn[connID]
	if !ok {
		return nil, false
	}
	entry, ok := connMap[key]
	if !ok || time.Now().After(entry.expiresAt) {
		return nil, false
	}
	return entry.value, true
}

// Set stores a value under connID/key with the configured TTL.
func (c *Cache) Set(connID, key string, val any) {
	c.mu.Lock()
	defer c.mu.Unlock()
	connMap, ok := c.byConn[connID]
	if !ok {
		connMap = make(map[string]cacheEntry)
		c.byConn[connID] = connMap
	}
	// Evict expired or clear if exceeding bounded size.
	if len(connMap) >= c.maxSize {
		now := time.Now()
		for k, v := range connMap {
			if now.After(v.expiresAt) {
				delete(connMap, k)
			}
		}
		if len(connMap) >= c.maxSize {
			connMap = make(map[string]cacheEntry)
			c.byConn[connID] = connMap
		}
	}
	connMap[key] = cacheEntry{
		value:     val,
		expiresAt: time.Now().Add(c.ttl),
	}
}

// Invalidate drops all cached entries for a connection (or all connections when connID == "").
func (c *Cache) Invalidate(connID string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if connID == "" {
		c.byConn = make(map[string]map[string]cacheEntry)
		return
	}
	delete(c.byConn, connID)
}
