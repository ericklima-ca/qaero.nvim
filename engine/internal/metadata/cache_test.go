package metadata

import (
	"testing"
	"time"
)

func TestCacheTTLAndInvalidate(t *testing.T) {
	c := NewCache(60*time.Millisecond, 2)

	c.Set("conn-1", "k1", "v1")
	c.Set("conn-1", "k2", "v2")
	if v, ok := c.Get("conn-1", "k1"); !ok || v != "v1" {
		t.Fatalf("expected cache hit for k1, got (%v, %v)", v, ok)
	}

	// Exceeding maxSize evicts bounded map cleanly.
	c.Set("conn-1", "k3", "v3")
	if v, ok := c.Get("conn-1", "k3"); !ok || v != "v3" {
		t.Fatalf("expected cache hit for k3")
	}

	// Explicit invalidation per connection.
	c.Set("conn-2", "k1", "other")
	c.Invalidate("conn-1")
	if _, ok := c.Get("conn-1", "k3"); ok {
		t.Fatalf("expected conn-1 invalidated")
	}
	if _, ok := c.Get("conn-2", "k1"); !ok {
		t.Fatalf("conn-2 must not be affected by conn-1 invalidation")
	}

	// TTL expiration.
	time.Sleep(80 * time.Millisecond)
	if _, ok := c.Get("conn-2", "k1"); ok {
		t.Fatalf("expected conn-2 entry expired after TTL")
	}
}
