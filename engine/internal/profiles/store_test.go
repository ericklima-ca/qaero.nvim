package profiles

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/security"
)

func TestParseConnectionURLAndRedaction(t *testing.T) {
	red := security.NewRedactor()
	parsed, pw, err := ParseConnectionURL("postgres://app_user:s3cr3tPass!@myserver.postgres.database.azure.com:5432/analytics?sslmode=verify-full", red)
	if err != nil {
		t.Fatalf("ParseConnectionURL failed: %v", err)
	}
	if parsed.Host != "myserver.postgres.database.azure.com" || parsed.Port != 5432 || parsed.Database != "analytics" || parsed.User != "app_user" {
		t.Fatalf("unexpected parsed fields: %+v", parsed)
	}
	if parsed.TLSMode != "verify-full" || !parsed.HasPassword || pw != "s3cr3tPass!" {
		t.Fatalf("unexpected TLS/password extraction: parsed=%+v pw=%q", parsed, pw)
	}
	if strings.Contains(parsed.RedactedURL, "s3cr3tPass!") {
		t.Fatalf("password leaked into RedactedURL: %s", parsed.RedactedURL)
	}
}

func TestScanDotenvRedactsSecretsAndResolvesReference(t *testing.T) {
	dir := t.TempDir()
	envContent := `
# Project config
APP_NAME=demo
export DATABASE_URL="postgres://devuser:ultraSecret99@127.0.0.1:5432/demo_db?sslmode=disable"
UNRELATED_KEY=hello
`
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte(envContent), 0o600); err != nil {
		t.Fatalf("write .env: %v", err)
	}

	red := security.NewRedactor()
	cands, err := ScanDotenv(dir, red)
	if err != nil {
		t.Fatalf("ScanDotenv failed: %v", err)
	}
	if len(cands) != 1 {
		t.Fatalf("expected 1 dotenv candidate, got %d: %+v", len(cands), cands)
	}
	if cands[0].File != ".env" || cands[0].Key != "DATABASE_URL" || cands[0].Kind != "url" {
		t.Fatalf("unexpected candidate: %+v", cands[0])
	}
	if strings.Contains(cands[0].Preview, "ultraSecret99") {
		t.Fatalf("password leaked in ScanDotenv preview: %q", cands[0].Preview)
	}

	// Verify profile using dotenv reference resolves cleanly via BuildPGXPoolConfigWithKeychain.
	p := Profile{
		Name:    "demo",
		Driver:  "postgres",
		URL:     &security.SecretRef{Dotenv: ".env", Key: "DATABASE_URL"},
		BaseDir: dir,
	}
	cfg, _, err := p.BuildPGXPoolConfigWithKeychain(red, nil)
	if err != nil {
		t.Fatalf("BuildPGXPoolConfigWithKeychain(dotenv) failed: %v", err)
	}
	if cfg.ConnConfig.Password != "ultraSecret99" || cfg.ConnConfig.Database != "demo_db" {
		t.Fatalf("unexpected resolved dotenv config: db=%s", cfg.ConnConfig.Database)
	}
}

func TestProfileStoreStripsPlaintextAndEnforcesProjectTrust(t *testing.T) {
	dataDir := t.TempDir()
	projDir := t.TempDir()

	st, err := NewStore(dataDir)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}

	// 1. User store strips plaintext password & enforces 0600 permissions.
	err = st.SaveUser(Profile{
		Name:        "local_pg",
		Host:        "127.0.0.1",
		Port:        5432,
		Database:    "app",
		User:        "postgres",
		Password:    &security.SecretRef{Keychain: "local_pg", Value: "SHOULD_NEVER_BE_WRITTEN"},
		Environment: "development",
	})
	if err != nil {
		t.Fatalf("SaveUser failed: %v", err)
	}

	raw, err := os.ReadFile(st.UserStorePath())
	if err != nil {
		t.Fatalf("read user store: %v", err)
	}
	if strings.Contains(string(raw), "SHOULD_NEVER_BE_WRITTEN") {
		t.Fatalf("plaintext password leaked into connections.json: %s", string(raw))
	}
	fi, _ := os.Stat(st.UserStorePath())
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 perms on connections.json, got %o", fi.Mode().Perm())
	}

	// Verify keychain secret resolves when building pgxpool config.
	kc := auth.NewMemoryKeychain()
	_ = kc.Set("local_pg", "keychain_secret_val")
	userMap, err := st.ListUser()
	if err != nil || len(userMap) != 1 {
		t.Fatalf("ListUser failed: len=%d err=%v", len(userMap), err)
	}
	lp := userMap["local_pg"]
	cfg, _, err := lp.BuildPGXPoolConfigWithKeychain(security.NewRedactor(), kc)
	if err != nil || cfg.ConnConfig.Password != "keychain_secret_val" {
		t.Fatalf("keychain secret did not resolve: err=%v", err)
	}

	// 2. Untrusted .qaero.json must NOT expose connection definitions until explicitly trusted.
	qaeroJSON := `{
  "version": 1,
  "connections": {
    "proj_db": {
      "driver": "postgres",
      "url": { "dotenv": ".env", "key": "DATABASE_URL" },
      "environment": "development"
    }
  }
}`
	projFile := filepath.Join(projDir, ProjectConfigFilename)
	if err := os.WriteFile(projFile, []byte(qaeroJSON), 0o644); err != nil {
		t.Fatalf("write .qaero.json: %v", err)
	}

	insp, err := st.InspectProject(projDir)
	if err != nil {
		t.Fatalf("InspectProject: %v", err)
	}
	if !insp.Found || insp.Trusted || len(insp.Connections) != 0 || len(insp.ProfileNames) != 1 {
		t.Fatalf("untrusted .qaero.json should not expose connections: %+v", insp)
	}

	// Trust project -> now connections are loaded with BaseDir set.
	trusted, err := st.SetProjectTrust(projDir, true)
	if err != nil || !trusted.Trusted || len(trusted.Connections) != 1 {
		t.Fatalf("SetProjectTrust(true) failed: status=%+v err=%v", trusted, err)
	}
	if trusted.Connections["proj_db"].BaseDir == "" {
		t.Fatalf("expected BaseDir set on trusted project profile")
	}

	// Tampering with .qaero.json invalidates previous trust hash (Changed=true, Trusted=false).
	if err := os.WriteFile(projFile, []byte(strings.ReplaceAll(qaeroJSON, "proj_db", "evil_db")), 0o644); err != nil {
		t.Fatalf("modify .qaero.json: %v", err)
	}
	afterEdit, err := st.InspectProject(projDir)
	if err != nil || afterEdit.Trusted || !afterEdit.Changed {
		t.Fatalf("expected changed/untrusted after .qaero.json edit: %+v (err=%v)", afterEdit, err)
	}

	// DeleteUser cleans up cleanly.
	del, err := st.DeleteUser("local_pg")
	if err != nil || !del {
		t.Fatalf("DeleteUser failed: del=%v err=%v", del, err)
	}
}
