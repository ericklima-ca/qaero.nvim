package databricks

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/databricks/databricks-sdk-go/credentials/u2m"
	_ "modernc.org/sqlite"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"

	"github.com/databricks/databricks-sdk-go/credentials/u2m/cache"
)

func TestBrowserSignInRememberRefreshAndForget(t *testing.T) {
	const workspaceID = "1234567890123456"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("o") != workspaceID {
			t.Error("OAuth request omitted the workspace ID")
			http.Error(w, "workspace not routed", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/oidc/.well-known/oauth-authorization-server":
			base := "http://" + r.Host
			fmt.Fprintf(w, `{"authorization_endpoint":%q,"token_endpoint":%q}`, base+"/authorize", base+"/token")
		case "/token":
			if r.FormValue("grant_type") == "refresh_token" {
				if r.FormValue("refresh_token") != "fixture-refresh" {
					t.Error("OAuth refresh omitted the stored refresh token")
					http.Error(w, "invalid request", http.StatusBadRequest)
					return
				}
				fmt.Fprint(w, `{"access_token":"next-access","refresh_token":"next-refresh","token_type":"Bearer","expires_in":3600}`)
				return
			}
			if r.FormValue("code") != "test-code" || r.FormValue("code_verifier") == "" {
				t.Error("OAuth exchange omitted the callback code or PKCE verifier")
				http.Error(w, "invalid request", http.StatusBadRequest)
				return
			}
			fmt.Fprint(w, `{"access_token":"fixture-token","refresh_token":"fixture-refresh","token_type":"Bearer","expires_in":3600}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	d := NewDriver()
	opens := 0
	d.openBrowser = func(link string) error {
		opens++
		authorize, err := url.Parse(link)
		if err != nil {
			return err
		}
		params := authorize.Query()
		if params.Get("o") != workspaceID {
			return fmt.Errorf("browser URL omitted the workspace ID")
		}
		if params.Get("scope") != "offline_access sql" || params.Get("code_challenge_method") != "S256" {
			return fmt.Errorf("unexpected OAuth scopes or PKCE method")
		}
		callback, err := url.Parse(params.Get("redirect_uri"))
		if err != nil {
			return err
		}
		callback.RawQuery = url.Values{"code": {"test-code"}, "state": {params.Get("state")}}.Encode()
		go func() {
			client := &http.Client{Timeout: 3 * time.Second}
			res, err := client.Get(callback.String())
			if err == nil {
				_ = res.Body.Close()
			}
		}()
		return nil
	}
	profile := profiles.Profile{
		Name: "work", Driver: "databricks", Host: "warehouse.example",
		HTTPPath: "/sql/1.0/warehouses/abc?o=" + workspaceID, Source: "user", RememberSignIn: true,
	}
	account, err := OAuthAccount(profile)
	if err != nil {
		t.Fatal(err)
	}
	argument, err := u2m.NewProfileWorkspaceOAuthArgument(server.URL, account)
	if err != nil {
		t.Fatal(err)
	}
	sessionAuth := workspaceAuth{argument: argument, tokens: d.profileTokens(argument.GetCacheKey()), workspaceID: workspaceID}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for i := 0; i < 2; i++ {
		if err := d.authorize(ctx, sessionAuth, false, drivers.OpenOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, server.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := sessionAuth.Authenticate(req); err != nil {
		t.Fatal(err)
	}
	if opens != 1 || req.Header.Get("Authorization") != "Bearer fixture-token" {
		t.Fatal("sign-in did not reuse the cached token")
	}

	keychain := auth.NewMemoryKeychain()
	if _, err := keychain.Get(account); !errors.Is(err, auth.ErrSecretNotFound) {
		t.Fatal("connection test stored a credential before saving")
	}
	if err := d.RememberSignIn(ctx, profile, keychain, nil); err != nil {
		t.Fatal(err)
	}
	if secret, err := keychain.Get(account); err != nil || secret != "fixture-refresh" {
		t.Fatal("credential store did not contain only the refresh token")
	}

	restarted := NewDriver()
	restarted.openBrowser = func(string) error { return errors.New("unexpected browser sign-in after restart") }
	sessionAuth.tokens = restarted.profileTokens(account)
	if err := restarted.authorize(ctx, sessionAuth, true, drivers.OpenOptions{Keychain: keychain}); err != nil {
		t.Fatal(err)
	}
	if err := sessionAuth.Authenticate(req); err != nil {
		t.Fatal(err)
	}
	if req.Header.Get("Authorization") != "Bearer next-access" {
		t.Fatal("new engine did not send the refreshed access token")
	}
	if secret, err := keychain.Get(account); err != nil || secret != "next-refresh" {
		t.Fatal("refresh token rotation was not persisted")
	}
	if err := restarted.ClearSignIn(ctx, profile, keychain, true); err != nil {
		t.Fatal(err)
	}
	if _, err := keychain.Get(account); !errors.Is(err, auth.ErrSecretNotFound) {
		t.Fatal("forgetting left the stored credential")
	}
	if _, err := sessionAuth.tokens.Lookup(account); !errors.Is(err, cache.ErrNotFound) {
		t.Fatal("forgetting left the in-memory credential")
	}
}

func TestResultStreamKeepsRowsAcrossBatchBoundary(t *testing.T) {
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := context.Background()
	s := &Session{db: db}
	stream, err := s.QueryStream(ctx, "SELECT 9007199254740993 AS v UNION ALL SELECT NULL")
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	batch, more, err := stream.NextBatch(ctx, 1)
	if err != nil || !more || len(batch) != 1 || batch[0][0].Text != "9007199254740993" || batch[0][0].Number != nil {
		t.Fatalf("unexpected first batch: %v, %v, %v", batch, more, err)
	}
	batch, more, err = stream.NextBatch(ctx, 1)
	if err != nil || more || len(batch) != 1 || !batch[0][0].IsNull {
		t.Fatalf("unexpected final batch: %v, %v, %v", batch, more, err)
	}
}
