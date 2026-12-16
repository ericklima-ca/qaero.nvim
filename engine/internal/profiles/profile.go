package profiles

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/security"
)

// TLSConfig describes TLS settings for a database connection.
type TLSConfig struct {
	Mode       string `json:"mode,omitempty"`        // disable, allow, prefer, require, verify-ca, verify-full
	CACert     string `json:"ca_cert,omitempty"`     // path to PEM root CA bundle
	Cert       string `json:"cert,omitempty"`        // path to client cert PEM
	Key        string `json:"key,omitempty"`         // path to client key PEM
	ServerName string `json:"server_name,omitempty"` // optional SNI/verification override
}

// Profile describes a named database connection profile.
// Secrets are represented via SecretRef and never logged or returned in summaries.
type Profile struct {
	ID             string              `json:"id,omitempty"`
	Name           string              `json:"name"`
	Driver         string              `json:"driver"` // postgres, sqlite, databricks
	URL            *security.SecretRef `json:"url,omitempty"`
	Path           string              `json:"path,omitempty"` // SQLite file path or ":memory:"
	Host           string              `json:"host,omitempty"`
	Port           int                 `json:"port,omitempty"`
	HTTPPath       string              `json:"http_path,omitempty"` // Databricks SQL warehouse endpoint
	Catalog        string              `json:"catalog,omitempty"`
	Schema         string              `json:"schema,omitempty"`
	RememberSignIn bool                `json:"remember_signin,omitempty"` // Databricks browser OAuth
	Database       string              `json:"database,omitempty"`
	User           string              `json:"user,omitempty"`
	Password       *security.SecretRef `json:"password,omitempty"`
	TLS            *TLSConfig          `json:"tls,omitempty"`
	Environment    string              `json:"environment,omitempty"` // development, staging, production
	ReadOnly       bool                `json:"readonly,omitempty"`
	TimeoutMS      int                 `json:"timeout_ms,omitempty"`
	MaxConns       int32               `json:"max_conns,omitempty"`
	History        *bool               `json:"history,omitempty"`
	AI             *bool               `json:"ai,omitempty"`
	AppName        string              `json:"application_name,omitempty"`
	Source         string              `json:"source,omitempty"`   // config, user, project, ephemeral
	BaseDir        string              `json:"base_dir,omitempty"` // used to resolve relative dotenv & sqlite paths
}

// Summary is a strictly non-secret representation of a profile safe to return to UI or logs.
type Summary struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Driver      string `json:"driver"`
	Path        string `json:"path,omitempty"`
	Host        string `json:"host,omitempty"`
	Port        int    `json:"port,omitempty"`
	Database    string `json:"database,omitempty"`
	Catalog     string `json:"catalog,omitempty"`
	Schema      string `json:"schema,omitempty"`
	User        string `json:"user,omitempty"`
	TLSMode     string `json:"tls_mode,omitempty"`
	Environment string `json:"environment,omitempty"`
	ReadOnly    bool   `json:"readonly"`
	Connected   bool   `json:"connected"`
	ServerInfo  string `json:"server_info,omitempty"`
}

// EffectiveTLSMode returns the normalized TLS mode for this profile.
func (p *Profile) EffectiveTLSMode() string {
	if p.TLS == nil || strings.TrimSpace(p.TLS.Mode) == "" {
		return ""
	}
	return strings.ToLower(strings.TrimSpace(p.TLS.Mode))
}

// HistoryEnabled returns whether query history is enabled for this profile (defaults to true unless explicitly false).
func (p Profile) HistoryEnabled() bool {
	if p.History == nil {
		return true
	}
	return *p.History
}

// BuildPGXPoolConfig resolves secrets and constructs a validated pgxpool.Config.
func (p *Profile) BuildPGXPoolConfig(redactor *security.Redactor) (*pgxpool.Config, Summary, error) {
	return p.BuildPGXPoolConfigWithKeychain(redactor, nil)
}

// BuildPGXPoolConfigWithKeychain resolves env, keychain, dotenv, or direct secrets
// and constructs a validated pgxpool.Config.
func (p *Profile) BuildPGXPoolConfigWithKeychain(redactor *security.Redactor, keychain auth.KeychainStore) (*pgxpool.Config, Summary, error) {
	if p.Driver == "" {
		p.Driver = "postgres"
	}
	if strings.ToLower(p.Driver) != "postgres" && strings.ToLower(p.Driver) != "postgresql" && strings.ToLower(p.Driver) != "pg" {
		return nil, Summary{}, fmt.Errorf("unsupported postgres driver %q", p.Driver)
	}

	resolveOpts := security.ResolveOptions{
		Keychain: keychain,
		BaseDir:  p.BaseDir,
	}

	var cfg *pgxpool.Config
	var err error

	if !p.URL.IsEmpty() {
		rawURL, rerr := p.URL.ResolveWithOptions(redactor, resolveOpts)
		if rerr != nil {
			return nil, Summary{}, fmt.Errorf("resolving connection url: %w", rerr)
		}
		if strings.TrimSpace(rawURL) == "" {
			return nil, Summary{}, fmt.Errorf("resolved connection url is empty")
		}
		// Normalize unencoded '@' / '#' in password if needed, then parse.
		normURL := NormalizePostgresURL(rawURL, redactor)
		cfg, err = pgxpool.ParseConfig(normURL)
		if err != nil {
			return nil, Summary{}, fmt.Errorf("parsing connection url: %s", redactor.Redact(err.Error()))
		}
		if cfg.ConnConfig.Password != "" {
			redactor.Register(cfg.ConnConfig.Password)
		}
	} else {
		if strings.TrimSpace(p.Host) == "" {
			return nil, Summary{}, fmt.Errorf("profile %q requires either url or host", p.Name)
		}
		cfg, err = pgxpool.ParseConfig("")
		if err != nil {
			return nil, Summary{}, err
		}
		cfg.ConnConfig.Host = p.Host
		if p.Port > 0 {
			cfg.ConnConfig.Port = uint16(p.Port)
		} else {
			cfg.ConnConfig.Port = 5432
		}
		cfg.ConnConfig.Database = p.Database
		cfg.ConnConfig.User = p.User
	}

	// Explicit field overrides when provided alongside URL.
	if p.Host != "" {
		cfg.ConnConfig.Host = p.Host
	}
	if p.Port > 0 {
		cfg.ConnConfig.Port = uint16(p.Port)
	}
	if p.Database != "" {
		cfg.ConnConfig.Database = p.Database
	}
	if p.User != "" {
		cfg.ConnConfig.User = p.User
	}
	if !p.Password.IsEmpty() {
		pass, rerr := p.Password.ResolveWithOptions(redactor, resolveOpts)
		if rerr != nil {
			return nil, Summary{}, fmt.Errorf("resolving password: %w", rerr)
		}
		cfg.ConnConfig.Password = pass
	}

	// Apply explicit TLS configuration if provided.
	tlsMode := p.EffectiveTLSMode()
	if tlsMode != "" {
		tlsCfg, allowPlainFallback, terr := BuildTLSConfig(p.TLS, cfg.ConnConfig.Host)
		if terr != nil {
			return nil, Summary{}, terr
		}
		// Always clear inherited fallbacks first so verify-full/verify-ca/require/disable
		// can never silently downgrade to plaintext.
		cfg.ConnConfig.Fallbacks = nil
		switch tlsMode {
		case "prefer":
			cfg.ConnConfig.TLSConfig = tlsCfg
			cfg.ConnConfig.Fallbacks = []*pgconn.FallbackConfig{
				{Host: cfg.ConnConfig.Host, Port: cfg.ConnConfig.Port, TLSConfig: nil},
			}
		case "allow":
			cfg.ConnConfig.TLSConfig = nil
			if allowPlainFallback && tlsCfg != nil {
				cfg.ConnConfig.Fallbacks = []*pgconn.FallbackConfig{
					{Host: cfg.ConnConfig.Host, Port: cfg.ConnConfig.Port, TLSConfig: tlsCfg},
				}
			}
		default:
			cfg.ConnConfig.TLSConfig = tlsCfg
		}
	}

	// Timeouts & bounded connection pool.
	connectTimeout := 15 * time.Second
	if p.TimeoutMS > 0 {
		connectTimeout = time.Duration(p.TimeoutMS) * time.Millisecond
		if connectTimeout > 60*time.Second {
			connectTimeout = 60 * time.Second
		}
	}
	cfg.ConnConfig.ConnectTimeout = connectTimeout

	maxConns := p.MaxConns
	if maxConns <= 0 {
		maxConns = 4
	}
	if maxConns > 16 {
		maxConns = 16
	}
	cfg.MaxConns = maxConns
	cfg.MinConns = 0
	cfg.MaxConnIdleTime = 5 * time.Minute
	cfg.HealthCheckPeriod = 1 * time.Minute

	if cfg.ConnConfig.RuntimeParams == nil {
		cfg.ConnConfig.RuntimeParams = make(map[string]string)
	}
	appName := p.AppName
	if appName == "" {
		appName = "qaero.nvim"
	}
	cfg.ConnConfig.RuntimeParams["application_name"] = appName

	// Enforce PostgreSQL server-side read-only transaction default when readonly is enabled.
	if p.ReadOnly {
		cfg.ConnConfig.RuntimeParams["default_transaction_read_only"] = "on"
	}

	effectiveTLS := tlsMode
	if effectiveTLS == "" {
		if cfg.ConnConfig.TLSConfig == nil {
			effectiveTLS = "disable"
		} else if !cfg.ConnConfig.TLSConfig.InsecureSkipVerify {
			effectiveTLS = "verify-full"
		} else {
			effectiveTLS = "require"
		}
	}

	summary := Summary{
		ID:          p.ID,
		Name:        p.Name,
		Driver:      "postgres",
		Host:        cfg.ConnConfig.Host,
		Port:        int(cfg.ConnConfig.Port),
		Database:    cfg.ConnConfig.Database,
		User:        cfg.ConnConfig.User,
		TLSMode:     effectiveTLS,
		Environment: p.Environment,
		ReadOnly:    p.ReadOnly,
	}
	return cfg, summary, nil
}

// SQLiteConfig holds resolved settings for opening a SQLite session.
type SQLiteConfig struct {
	DSN      string
	Path     string // resolved filesystem path or ":memory:"
	InMemory bool
	ReadOnly bool
	MaxConns int
}

// BuildSQLiteConfig resolves path/URL references and produces a validated modernc.org/sqlite DSN + Summary.
func (p *Profile) BuildSQLiteConfig(redactor *security.Redactor, keychain auth.KeychainStore, sessionKey string) (*SQLiteConfig, Summary, error) {
	drv := strings.ToLower(strings.TrimSpace(p.Driver))
	if drv == "" {
		drv = "sqlite"
	}
	if drv != "sqlite" && drv != "sqlite3" {
		return nil, Summary{}, fmt.Errorf("unsupported sqlite driver %q", p.Driver)
	}

	resolveOpts := security.ResolveOptions{
		Keychain: keychain,
		BaseDir:  p.BaseDir,
	}

	rawTarget := strings.TrimSpace(p.Path)
	if rawTarget == "" && !p.URL.IsEmpty() {
		resolvedURL, err := p.URL.ResolveWithOptions(redactor, resolveOpts)
		if err != nil {
			return nil, Summary{}, fmt.Errorf("resolving sqlite url: %w", err)
		}
		rawTarget = strings.TrimSpace(resolvedURL)
	}
	if rawTarget == "" {
		rawTarget = strings.TrimSpace(p.Database)
	}
	if rawTarget == "" {
		return nil, Summary{}, fmt.Errorf("sqlite profile %q requires path, database, or url", p.Name)
	}

	pathPart, extraQuery, isMem, err := ExtractSQLitePath(rawTarget)
	if err != nil {
		return nil, Summary{}, err
	}

	readOnly := p.ReadOnly
	if strings.EqualFold(extraQuery.Get("mode"), "ro") {
		readOnly = true
	}

	busyMS := 5000
	if p.TimeoutMS > 0 && p.TimeoutMS < 60000 {
		busyMS = p.TimeoutMS
	}

	var dsn string
	var displayDB string
	var resolvedPath string
	maxConns := int(p.MaxConns)

	if isMem {
		resolvedPath = ":memory:"
		displayDB = ":memory:"
		memName := strings.TrimSpace(sessionKey)
		if memName == "" {
			memName = "qaero_mem"
		}
		// Named shared-cache memory DB lets concurrent pooled reads (e.g. paused result stream
		// + explorer metadata) share the exact same private in-memory database without deadlocking.
		q := url.Values{}
		q.Set("mode", "memory")
		q.Set("cache", "shared")
		q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", busyMS))
		q.Add("_pragma", "foreign_keys(1)")
		if readOnly {
			q.Add("_pragma", "query_only(1)")
		}
		dsn = fmt.Sprintf("file:%s?%s", sanitizeMemName(memName), q.Encode())
		if maxConns <= 0 {
			maxConns = 4
		}
	} else {
		expanded, err := expandAndResolvePath(pathPart, p.BaseDir)
		if err != nil {
			return nil, Summary{}, err
		}
		st, statErr := os.Stat(expanded)
		if statErr == nil && st.IsDir() {
			return nil, Summary{}, fmt.Errorf("sqlite path is a directory: %s", expanded)
		}
		if readOnly {
			if statErr != nil {
				return nil, Summary{}, fmt.Errorf("sqlite file not found (read-only profile): %s", expanded)
			}
		} else if statErr != nil && os.IsNotExist(statErr) {
			parent := filepath.Dir(expanded)
			if pst, perr := os.Stat(parent); perr != nil || !pst.IsDir() {
				return nil, Summary{}, fmt.Errorf("parent directory does not exist for sqlite file: %s", parent)
			}
		}

		resolvedPath = expanded
		displayDB = filepath.Base(expanded)

		q := url.Values{}
		for k, vals := range extraQuery {
			for _, v := range vals {
				q.Add(k, v)
			}
		}
		if readOnly {
			q.Set("mode", "ro")
		}
		q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", busyMS))
		q.Add("_pragma", "foreign_keys(1)")
		if readOnly {
			q.Add("_pragma", "query_only(1)")
		}
		dsn = "file:" + escapeSQLiteFileURIPath(filepath.ToSlash(expanded)) + "?" + q.Encode()
		if maxConns <= 0 {
			maxConns = 4
		}
	}

	if maxConns > 8 {
		maxConns = 8
	}

	cfg := &SQLiteConfig{
		DSN:      dsn,
		Path:     resolvedPath,
		InMemory: isMem,
		ReadOnly: readOnly,
		MaxConns: maxConns,
	}
	summary := Summary{
		ID:          p.ID,
		Name:        p.Name,
		Driver:      "sqlite",
		Path:        resolvedPath,
		Database:    displayDB,
		Environment: p.Environment,
		ReadOnly:    readOnly,
	}
	return cfg, summary, nil
}

// ExtractSQLitePath normalizes sqlite://, sqlite3://, sqlite:, file:, :memory:, or bare file paths.
func ExtractSQLitePath(raw string) (path string, query url.Values, isMemory bool, err error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil, false, fmt.Errorf("sqlite path cannot be empty")
	}
	query = url.Values{}

	// Split optional ?query suffix first.
	if qIdx := strings.IndexByte(s, '?'); qIdx >= 0 {
		parsedQ, qerr := url.ParseQuery(s[qIdx+1:])
		if qerr == nil {
			query = parsedQ
		}
		s = s[:qIdx]
	}

	lower := strings.ToLower(s)
	fromURI := false
	switch {
	case strings.HasPrefix(lower, "sqlite3://"):
		s = s[len("sqlite3://"):]
		fromURI = true
	case strings.HasPrefix(lower, "sqlite://"):
		s = s[len("sqlite://"):]
		fromURI = true
	case strings.HasPrefix(lower, "sqlite3:"):
		s = s[len("sqlite3:"):]
		fromURI = true
	case strings.HasPrefix(lower, "sqlite:"):
		s = s[len("sqlite:"):]
		fromURI = true
	case strings.HasPrefix(lower, "file://"):
		s = s[len("file://"):]
		fromURI = true
	case strings.HasPrefix(lower, "file:"):
		s = s[len("file:"):]
		fromURI = true
	}

	// Handle sqlite:///:memory: -> /:memory: -> :memory:
	trimmedLead := strings.TrimPrefix(s, "/")
	if strings.EqualFold(s, ":memory:") || strings.EqualFold(trimmedLead, ":memory:") || strings.EqualFold(query.Get("mode"), "memory") {
		return ":memory:", query, true, nil
	}

	// Unescape URI-encoded spaces etc. only when coming from a URI scheme (not raw OS paths).
	if fromURI {
		if unesc, uerr := url.PathUnescape(s); uerr == nil {
			s = unesc
		}
		// Normalize Windows drive-letter URIs like sqlite:///C:/Users/app.db -> C:/Users/app.db
		if len(s) >= 3 && s[0] == '/' && isASCIIAlpha(s[1]) && s[2] == ':' {
			s = s[1:]
		}
	}
	s = strings.TrimSpace(s)
	if s == "" {
		return "", nil, false, fmt.Errorf("sqlite path cannot be empty")
	}
	return s, query, false, nil
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

func expandAndResolvePath(p, baseDir string) (string, error) {
	if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) || p == "~" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("expanding home directory: %w", err)
		}
		if p == "~" {
			p = home
		} else {
			p = filepath.Join(home, p[2:])
		}
	}
	if !filepath.IsAbs(p) && strings.TrimSpace(baseDir) != "" {
		p = filepath.Join(baseDir, p)
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", fmt.Errorf("resolving sqlite path %q: %w", p, err)
	}
	return abs, nil
}

func escapeSQLiteFileURIPath(slashPath string) string {
	r := strings.NewReplacer(
		"%", "%25",
		"?", "%3F",
		"#", "%23",
	)
	return r.Replace(slashPath)
}

func sanitizeMemName(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "qaero_mem"
	}
	return b.String()
}

// BuildTLSConfig constructs a *tls.Config for the given PostgreSQL sslmode.
// Supports disable, allow, prefer, require, verify-ca, and verify-full.
// The bool return indicates whether plaintext fallback is allowed (allow/prefer only).
func BuildTLSConfig(t *TLSConfig, host string) (*tls.Config, bool, error) {
	if t == nil {
		return nil, false, nil
	}
	mode := strings.ToLower(strings.TrimSpace(t.Mode))
	switch mode {
	case "", "disable":
		return nil, false, nil
	case "require":
		cfg := &tls.Config{
			InsecureSkipVerify: true, // matches libpq sslmode=require
			MinVersion:         tls.VersionTLS12,
		}
		if err := attachClientCert(cfg, t); err != nil {
			return nil, false, err
		}
		return cfg, false, nil
	case "prefer", "allow":
		cfg := &tls.Config{
			InsecureSkipVerify: true,
			MinVersion:         tls.VersionTLS12,
		}
		if err := attachClientCert(cfg, t); err != nil {
			return nil, false, err
		}
		return cfg, true, nil
	case "verify-ca":
		roots, err := loadRootCAs(t.CACert)
		if err != nil {
			return nil, false, err
		}
		cfg := &tls.Config{
			// Verify certificate chain against trusted roots without hostname check (libpq verify-ca).
			InsecureSkipVerify: true,
			MinVersion:         tls.VersionTLS12,
			RootCAs:            roots,
			VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
				if len(rawCerts) == 0 {
					return fmt.Errorf("server presented no TLS certificates")
				}
				certs := make([]*x509.Certificate, len(rawCerts))
				for i, asn1Data := range rawCerts {
					c, perr := x509.ParseCertificate(asn1Data)
					if perr != nil {
						return fmt.Errorf("parsing server certificate: %w", perr)
					}
					certs[i] = c
				}
				opts := x509.VerifyOptions{
					Roots:         roots,
					Intermediates: x509.NewCertPool(),
				}
				for _, ic := range certs[1:] {
					opts.Intermediates.AddCert(ic)
				}
				_, verr := certs[0].Verify(opts)
				return verr
			},
		}
		if err := attachClientCert(cfg, t); err != nil {
			return nil, false, err
		}
		return cfg, false, nil
	case "verify-full":
		roots, err := loadRootCAs(t.CACert)
		if err != nil {
			return nil, false, err
		}
		serverName := strings.TrimSpace(t.ServerName)
		if serverName == "" {
			serverName = host
		}
		if serverName == "" {
			return nil, false, fmt.Errorf("tls verify-full requires a hostname or server_name")
		}
		cfg := &tls.Config{
			ServerName: serverName,
			RootCAs:    roots,
			MinVersion: tls.VersionTLS12,
		}
		if err := attachClientCert(cfg, t); err != nil {
			return nil, false, err
		}
		return cfg, false, nil
	default:
		return nil, false, fmt.Errorf("unsupported tls.mode %q (expected disable, allow, prefer, require, verify-ca, verify-full)", t.Mode)
	}
}

func loadRootCAs(caPath string) (*x509.CertPool, error) {
	if strings.TrimSpace(caPath) == "" {
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			return nil, fmt.Errorf("failed to load system root CAs: %w", err)
		}
		return pool, nil
	}
	pemBytes, err := os.ReadFile(caPath)
	if err != nil {
		return nil, fmt.Errorf("reading tls.ca_cert %q: %w", caPath, err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		return nil, fmt.Errorf("no valid PEM certificates found in tls.ca_cert %q", caPath)
	}
	return pool, nil
}

func attachClientCert(cfg *tls.Config, t *TLSConfig) error {
	if t.Cert == "" && t.Key == "" {
		return nil
	}
	if t.Cert == "" || t.Key == "" {
		return fmt.Errorf("both tls.cert and tls.key must be provided together")
	}
	cert, err := tls.LoadX509KeyPair(t.Cert, t.Key)
	if err != nil {
		return fmt.Errorf("loading client certificate/key: %w", err)
	}
	cfg.Certificates = []tls.Certificate{cert}
	return nil
}
