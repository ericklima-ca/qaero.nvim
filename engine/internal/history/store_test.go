package history

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"qaero.nvim/engine/internal/security"
)

func TestHistoryPermissionsSearchFavoritesAndRedaction(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "sub", "history.db")

	redactor := security.NewRedactor()
	redactor.Register("secret_pw_123")

	store, err := Open(Config{
		Enabled:    true,
		Path:       dbPath,
		MaxEntries: 3,
		RetainDays: 30,
	}, redactor)
	if err != nil {
		t.Fatalf("Open history: %v", err)
	}
	defer func() { _ = store.Close() }()

	// Verify restrictive 0600 file permissions.
	info, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("stat history.db: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 perms on history.db, got %o", perm)
	}

	ctx := context.Background()
	id1, err := store.Record(ctx, Entry{
		ProfileName:  "dev",
		Environment:  "development",
		DatabaseName: "app",
		SQL:          "SELECT * FROM products;",
		DurationMS:   12,
		Status:       "ok",
	})
	if err != nil {
		t.Fatalf("Record 1: %v", err)
	}
	if err := store.SetFavorite(ctx, id1, true, "All Products", "catalog"); err != nil {
		t.Fatalf("SetFavorite: %v", err)
	}

	// Insert 4 more entries to exceed MaxEntries=3; favorite id1 must survive pruning!
	for i := 0; i < 4; i++ {
		_, err := store.Record(ctx, Entry{
			ProfileName:  "dev",
			SQL:          "SELECT 1;",
			Status:       "error",
			ErrorSummary: "auth error with postgres://u:secret_pw_123@host/db",
		})
		if err != nil {
			t.Fatalf("Record %d: %v", i, err)
		}
	}

	all, err := store.Search(ctx, "", "", false, 50)
	if err != nil {
		t.Fatalf("Search all: %v", err)
	}
	// 1 favorite + 3 non-favorites retained = 4
	if len(all) != 4 {
		t.Fatalf("expected 4 entries (1 favorite + 3 recent), got %d", len(all))
	}
	if !all[0].IsFavorite || all[0].Title != "All Products" {
		t.Fatalf("expected favorite first, got %+v", all[0])
	}
	for _, e := range all {
		if strings.Contains(e.ErrorSummary, "secret_pw_123") {
			t.Fatalf("secret leaked into history error_summary: %q", e.ErrorSummary)
		}
	}

	// Clear non-favorites only.
	deleted, err := store.Clear(ctx, "dev", true)
	if err != nil || deleted != 3 {
		t.Fatalf("Clear(keepFavorites=true) = (%d, %v), want (3, nil)", deleted, err)
	}
	rem, _ := store.Search(ctx, "", "", false, 50)
	if len(rem) != 1 || !rem[0].IsFavorite {
		t.Fatalf("expected only favorite remaining, got %+v", rem)
	}
}
