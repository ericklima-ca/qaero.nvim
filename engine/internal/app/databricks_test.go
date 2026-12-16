package app

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"testing"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/drivers/databricks"
	"qaero.nvim/engine/internal/profiles"
)

func TestDatabricksProfileSavesPreferenceAndForgetsCredential(t *testing.T) {
	keychain := auth.NewMemoryKeychain()
	app := NewWithOptions(strings.NewReader(""), io.Discard, io.Discard, Options{Keychain: keychain, DataDir: t.TempDir()})
	defer app.Close()

	ctx := context.Background()
	p := profiles.Profile{
		Name: "analytics", Driver: "databricks", Host: "workspace.example",
		HTTPPath: "/sql/1.0/warehouses/abc?o=1234", RememberSignIn: true,
	}
	save := func(p profiles.Profile) {
		t.Helper()
		raw, err := json.Marshal(profileSaveParams{Profile: p, Scope: "user"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := app.handleProfileSave(ctx, raw); err != nil {
			t.Fatal(err)
		}
	}
	save(p)
	account, err := databricks.OAuthAccount(p)
	if err != nil {
		t.Fatal(err)
	}
	const secret = "test-refresh-never-in-profile"
	if err := keychain.Set(account, secret); err != nil {
		t.Fatal(err)
	}
	save(p)
	raw, err := os.ReadFile(app.store.UserStorePath())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"remember_signin": true`) || strings.Contains(string(raw), secret) {
		t.Fatal("profile file must store only the sign-in preference")
	}

	request, err := json.Marshal(connOpenParams{Profile: p})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := app.handleForgetSignIn(ctx, request); err != nil {
		t.Fatal(err)
	}
	if _, err := keychain.Get(account); !errors.Is(err, auth.ErrSecretNotFound) {
		t.Fatal("forgetting left the saved refresh token")
	}
	users, err := app.store.ListUser()
	if err != nil {
		t.Fatal(err)
	}
	if !users[p.Name].RememberSignIn {
		t.Fatal("forgetting changed the profile's preference")
	}

	if err := keychain.Set(account, secret); err != nil {
		t.Fatal(err)
	}
	p.RememberSignIn = false
	save(p)
	if _, err := keychain.Get(account); !errors.Is(err, auth.ErrSecretNotFound) {
		t.Fatal("turning off Remember sign-in left the saved credential")
	}
}
