package databricks

import (
	"context"
	"errors"
	"strings"
	"testing"

	"golang.org/x/oauth2"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/profiles"
)

type failingKeychain struct {
	*auth.MemoryKeychain
}

func (k failingKeychain) Set(_, secret string) error {
	// Native helpers may return an error that includes their input.
	return errors.New("cannot store " + secret)
}

func TestKeychainFailureKeepsDatabricksSignInInMemory(t *testing.T) {
	driver := NewDriver()
	p := profiles.Profile{Driver: "databricks", Name: "work", Host: "workspace.example", HTTPPath: "/sql/1.0/warehouses/abc"}
	account, err := OAuthAccount(p)
	if err != nil {
		t.Fatal(err)
	}
	tokens := driver.profileTokens(account)
	if err := tokens.Store(account, &oauth2.Token{AccessToken: "access-fixture", RefreshToken: "refresh-fixture"}); err != nil {
		t.Fatal(err)
	}

	var warning string
	keychain := failingKeychain{auth.NewMemoryKeychain()}
	if err := driver.RememberSignIn(context.Background(), p, keychain, func(message string) { warning = message }); err != nil {
		t.Fatal(err)
	}
	if warning == "" || strings.Contains(warning, "refresh-fixture") {
		t.Fatal("credential store failure did not produce a safe warning")
	}
	current, err := tokens.Lookup(account)
	if err != nil || current.AccessToken != "access-fixture" {
		t.Fatal("credential store failure removed the working in-memory token")
	}
	if _, err := keychain.Get(account); !errors.Is(err, auth.ErrSecretNotFound) {
		t.Fatal("failed write unexpectedly saved a token")
	}
}
