package profiles

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"qaero.nvim/engine/internal/security"
)

func TestBuildPGXPoolConfigReadOnlyAndTLS(t *testing.T) {
	t.Setenv("QAERO_TEST_PG_PASS", "topsecret_pw")
	redactor := security.NewRedactor()

	p := Profile{
		ID:          "conn-1",
		Name:        "azure_prod",
		Driver:      "postgres",
		Host:        "myserver.postgres.database.azure.com",
		Port:        5432,
		Database:    "application",
		User:        "app_reader",
		Password:    &security.SecretRef{Env: "QAERO_TEST_PG_PASS"},
		TLS:         &TLSConfig{Mode: "verify-full"},
		Environment: "production",
		ReadOnly:    true,
	}

	cfg, sum, err := p.BuildPGXPoolConfig(redactor)
	if err != nil {
		t.Fatalf("BuildPGXPoolConfig failed: %v", err)
	}
	if cfg.ConnConfig.Password != "topsecret_pw" {
		t.Fatalf("expected resolved password")
	}
	if cfg.ConnConfig.RuntimeParams["default_transaction_read_only"] != "on" {
		t.Fatalf("expected default_transaction_read_only=on for readonly profile")
	}
	if cfg.ConnConfig.TLSConfig == nil || cfg.ConnConfig.TLSConfig.ServerName != "myserver.postgres.database.azure.com" {
		t.Fatalf("expected verify-full TLS config with ServerName")
	}
	if cfg.ConnConfig.TLSConfig.InsecureSkipVerify {
		t.Fatalf("verify-full must NOT set InsecureSkipVerify")
	}
	if len(cfg.ConnConfig.Fallbacks) != 0 {
		t.Fatalf("verify-full must NOT allow plaintext fallback")
	}
	if sum.TLSMode != "verify-full" || !sum.ReadOnly || sum.Environment != "production" {
		t.Fatalf("unexpected summary: %+v", sum)
	}
}

func TestBuildTLSConfigValidation(t *testing.T) {
	if _, _, err := BuildTLSConfig(&TLSConfig{Mode: "bogus"}, "localhost"); err == nil {
		t.Fatal("expected error for unsupported tls mode")
	}
	if _, _, err := BuildTLSConfig(&TLSConfig{Mode: "verify-full"}, ""); err == nil {
		t.Fatal("expected error when verify-full has no host or server_name")
	}
	if _, _, err := BuildTLSConfig(&TLSConfig{Mode: "verify-ca", CACert: "/nonexistent/ca.pem"}, "localhost"); err == nil {
		t.Fatal("expected error for missing CA cert file")
	}
	cfg, fallback, err := BuildTLSConfig(&TLSConfig{Mode: "verify-ca"}, "localhost")
	if err != nil || cfg == nil || cfg.VerifyPeerCertificate == nil || fallback {
		t.Fatalf("unexpected verify-ca result: cfg=%v fallback=%v err=%v", cfg, fallback, err)
	}
}

func TestParseConnectionURLAndDotenvSQLite(t *testing.T) {
	redactor := security.NewRedactor()

	cases := []struct {
		raw      string
		wantPath string
		wantRO   bool
	}{
		{"sqlite:///tmp/example.db", "/tmp/example.db", false},
		{"sqlite:///C:/Users/alice/app.db", "C:/Users/alice/app.db", false},
		{`C:\Users\alice\data.sqlite`, `C:\Users\alice\data.sqlite`, false},
		{"sqlite://./dev.sqlite?mode=ro", "./dev.sqlite", true},
		{"file:./prisma.db", "./prisma.db", false},
		{"sqlite::memory:", ":memory:", false},
		{":memory:", ":memory:", false},
		{"./local_app.sqlite3", "./local_app.sqlite3", false},
	}

	for _, tc := range cases {
		parsed, pw, err := ParseConnectionURL(tc.raw, redactor)
		if err != nil {
			t.Fatalf("ParseConnectionURL(%q) failed: %v", tc.raw, err)
		}
		if parsed.Driver != "sqlite" || parsed.Path != tc.wantPath || parsed.ReadOnly != tc.wantRO || pw != "" {
			t.Fatalf("ParseConnectionURL(%q) = %+v (pw=%q)", tc.raw, parsed, pw)
		}
	}

	// Verify ScanDotenv detects SQLite DATABASE_URL="file:./dev.db"
	dir := t.TempDir()
	envFile := filepath.Join(dir, ".env")
	if err := os.WriteFile(envFile, []byte("DATABASE_URL=\"file:./dev.db\"\nSQLITE_PATH=./analytics.sqlite\n"), 0o600); err != nil {
		t.Fatalf("write .env: %v", err)
	}
	cands, err := ScanDotenv(dir, redactor)
	if err != nil {
		t.Fatalf("ScanDotenv failed: %v", err)
	}
	if len(cands) < 2 {
		t.Fatalf("expected >= 2 sqlite dotenv candidates, got %+v", cands)
	}
	for _, c := range cands {
		if c.Driver != "sqlite" {
			t.Fatalf("expected sqlite driver on dotenv candidate, got %+v", c)
		}
	}

	// BuildSQLiteConfig with dotenv URL and readonly mode
	dbFile := filepath.Join(dir, "dev.db")
	if err := os.WriteFile(dbFile, []byte{}, 0o600); err != nil {
		t.Fatalf("touch dev.db: %v", err)
	}
	p := Profile{
		Name:     "proj_sq",
		Driver:   "sqlite",
		URL:      &security.SecretRef{Dotenv: ".env", Key: "DATABASE_URL"},
		BaseDir:  dir,
		ReadOnly: true,
	}
	cfg, sum, err := p.BuildSQLiteConfig(redactor, nil, "s1")
	if err != nil {
		t.Fatalf("BuildSQLiteConfig failed: %v", err)
	}
	if !cfg.ReadOnly || !strings.Contains(cfg.DSN, "mode=ro") || !strings.Contains(cfg.DSN, "query_only") {
		t.Fatalf("expected readonly DSN with mode=ro and query_only, got %q", cfg.DSN)
	}
	if sum.Driver != "sqlite" || sum.Database != "dev.db" || sum.Path != dbFile {
		t.Fatalf("unexpected sqlite summary: %+v", sum)
	}
}

func TestParseAzurePostgresFormats(t *testing.T) {
	redactor := security.NewRedactor()

	// 1. Standard Azure URI
	p1, pw1, err := ParseConnectionURL("postgresql://admin_user:S3cretPass@myazure.postgres.database.azure.com:5432/prod_db?sslmode=require", redactor)
	if err != nil {
		t.Fatalf("azure URI failed: %v", err)
	}
	if p1.Driver != "postgres" || p1.Host != "myazure.postgres.database.azure.com" || p1.Database != "prod_db" || p1.TLSMode != "require" || pw1 != "S3cretPass" || p1.Suggested != "myazure_prod_db" {
		t.Fatalf("unexpected azure URI parse: %+v", p1)
	}
	if strings.Contains(p1.RedactedURL, "S3cretPass") {
		t.Fatalf("RedactedURL leaked password: %s", p1.RedactedURL)
	}

	// 2. Azure Portal psql / libpq key-value string
	p2, pw2, err := ParseConnectionURL(`psql "host=myazure.postgres.database.azure.com port=5432 dbname=appdb user=pgadmin password=my_pw sslmode=verify-full"`, redactor)
	if err != nil {
		t.Fatalf("azure psql libpq failed: %v", err)
	}
	if p2.Host != "myazure.postgres.database.azure.com" || p2.Database != "appdb" || p2.User != "pgadmin" || p2.TLSMode != "verify-full" || pw2 != "my_pw" {
		t.Fatalf("unexpected azure libpq parse: %+v", p2)
	}
	if strings.Contains(p2.RedactedURL, "my_pw") {
		t.Fatalf("RedactedURL leaked libpq password: %s", p2.RedactedURL)
	}
}
