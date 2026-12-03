package auth

import (
	"errors"
	"testing"
)

func TestMemoryKeychainRoundTripAndValidation(t *testing.T) {
	kc := NewMemoryKeychain()
	if !kc.Available() || kc.Backend() != "memory" {
		t.Fatalf("unexpected memory keychain state")
	}

	if _, err := kc.Get("missing"); !errors.Is(err, ErrSecretNotFound) {
		t.Fatalf("expected ErrSecretNotFound, got %v", err)
	}

	secret := "p@ss word \"with\" 'quotes' & unicode 🔐"
	if err := kc.Set("prod_db", secret); err != nil {
		t.Fatalf("Set failed: %v", err)
	}
	got, err := kc.Get("prod_db")
	if err != nil || got != secret {
		t.Fatalf("Get = (%q, %v), want %q", got, err, secret)
	}

	if err := kc.Set("bad\nname", "x"); err == nil {
		t.Fatal("expected error for newline in account name")
	}

	if err := kc.Delete("prod_db"); err != nil {
		t.Fatalf("Delete failed: %v", err)
	}
	if _, err := kc.Get("prod_db"); !errors.Is(err, ErrSecretNotFound) {
		t.Fatalf("expected ErrSecretNotFound after Delete, got %v", err)
	}
}
