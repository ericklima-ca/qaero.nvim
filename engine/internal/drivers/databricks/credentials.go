package databricks

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/databricks/databricks-sdk-go/credentials/u2m/cache"
	"golang.org/x/oauth2"
	"golang.org/x/sync/semaphore"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/profiles"
)

// OAuthAccount scopes credentials to a profile and workspace, including the
// workspace routing ID when multiple workspaces share a hostname.
func OAuthAccount(p profiles.Profile) (string, error) {
	host, port, path, err := p.DatabricksEndpoint()
	if err != nil {
		return "", err
	}
	_, workspaceID, _ := strings.Cut(path, "?o=")
	scope := p.Source
	if scope == "" {
		scope = "user"
	}
	project := ""
	if scope == "project" {
		project = filepath.Clean(p.BaseDir)
	}
	identity := fmt.Sprintf("%q %q %q %q %q", scope, project, p.Name, net.JoinHostPort(host, strconv.Itoa(port)), workspaceID)
	return fmt.Sprintf("databricks-oauth:%x", sha256.Sum256([]byte(identity))), nil
}

// signInTokens implements the Databricks SDK cache. Its gate serializes
// sign-in, refresh, and removal for this profile. Only the refresh token goes
// to the credential store. SDK callers receive copies of the in-memory token.
type signInTokens struct {
	account  string
	gate     *semaphore.Weighted
	token    *oauth2.Token
	keychain auth.KeychainStore
	warn     func(string)
}

func (d *Driver) profileTokens(account string) *signInTokens {
	if current, found := d.tokens.Load(account); found {
		return current.(*signInTokens)
	}
	actual, _ := d.tokens.LoadOrStore(account, &signInTokens{account: account, gate: semaphore.NewWeighted(1)})
	return actual.(*signInTokens)
}

func (t *signInTokens) Lookup(_ string) (*oauth2.Token, error) {
	if t.keychain != nil && (t.token == nil || !t.token.Valid() ||
		(!t.token.Expiry.IsZero() && time.Until(t.token.Expiry) < 5*time.Minute)) {
		refresh, err := t.keychain.Get(t.account)
		switch {
		case err == nil && refresh != "" && (t.token == nil || t.token.RefreshToken != refresh):
			// Another Neovim instance may have rotated the saved refresh token.
			return &oauth2.Token{RefreshToken: refresh}, nil
		case err != nil && !errors.Is(err, auth.ErrSecretNotFound):
			t.storageFailed("could not read the OS credential store")
		}
	}
	if t.token == nil {
		return nil, cache.ErrNotFound
	}
	token := *t.token
	return &token, nil
}

func (t *signInTokens) Store(_ string, token *oauth2.Token) error {
	if token == nil {
		t.token = nil
		return nil
	}
	copy := *token
	t.token = &copy
	t.persist()
	return nil
}

func (t *signInTokens) persist() {
	if t.keychain == nil || t.token == nil {
		return
	}
	if t.token.RefreshToken == "" {
		t.storageFailed("Databricks did not issue a refresh token")
		return
	}
	if err := t.keychain.Set(t.account, t.token.RefreshToken); err != nil {
		// Keychain tools can include command input in their errors.
		t.storageFailed("could not write to the OS credential store")
	}
}

func (t *signInTokens) storageFailed(reason string) {
	t.keychain = nil
	if t.warn != nil {
		t.warn("Databricks sign-in stays in memory: " + reason + ".")
	}
}

func (t *signInTokens) setStorage(remember bool, keychain auth.KeychainStore, warn func(string)) {
	t.warn = warn
	switch {
	case !remember:
		t.keychain = nil
	case keychain == nil || !keychain.Available():
		t.storageFailed("the OS credential store is unavailable")
	default:
		t.keychain = keychain
	}
}

// RememberSignIn persists a token from a successful connection test after
// the profile has been saved. A later connection can populate an empty entry.
func (d *Driver) RememberSignIn(ctx context.Context, p profiles.Profile, keychain auth.KeychainStore, warn func(string)) error {
	account, err := OAuthAccount(p)
	if err != nil {
		return err
	}
	t := d.profileTokens(account)
	if err := t.gate.Acquire(ctx, 1); err != nil {
		return err
	}
	defer t.gate.Release(1)
	t.setStorage(true, keychain, warn)
	t.persist()
	return nil
}

// ClearSignIn deletes saved credentials. Forgetting also clears the active
// token. Turning off Remember sign-in can keep the current session in memory.
func (d *Driver) ClearSignIn(ctx context.Context, p profiles.Profile, keychain auth.KeychainStore, forget bool) error {
	account, err := OAuthAccount(p)
	if err != nil {
		return err
	}
	t := d.profileTokens(account)
	if err := t.gate.Acquire(ctx, 1); err != nil {
		return err
	}
	defer t.gate.Release(1)
	if forget {
		t.token = nil
		t.setStorage(false, nil, nil)
	}
	if p.RememberSignIn || (forget && keychain != nil && keychain.Available()) {
		if keychain == nil || !keychain.Available() {
			return errors.New("OS credential store is unavailable")
		}
		if err := keychain.Delete(account); err != nil && !errors.Is(err, auth.ErrSecretNotFound) {
			return errors.New("could not remove Databricks credentials from the OS credential store")
		}
	}
	t.setStorage(false, nil, nil)
	return nil
}
