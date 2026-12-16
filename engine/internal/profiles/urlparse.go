package profiles

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/jackc/pgx/v5/pgxpool"

	"qaero.nvim/engine/internal/security"
)

// ParsedURL holds structured fields extracted from a connection URL or file path.
type ParsedURL struct {
	Driver      string `json:"driver"`
	Path        string `json:"path,omitempty"`
	Host        string `json:"host"`
	Port        int    `json:"port"`
	HTTPPath    string `json:"http_path,omitempty"`
	Catalog     string `json:"catalog,omitempty"`
	Schema      string `json:"schema,omitempty"`
	Database    string `json:"database"`
	User        string `json:"user"`
	TLSMode     string `json:"tls_mode"`
	ReadOnly    bool   `json:"readonly,omitempty"`
	HasPassword bool   `json:"has_password"`
	RedactedURL string `json:"redacted_url"`
	Suggested   string `json:"suggested_name"`
}

// IsSQLiteTarget returns true if raw looks like a SQLite URL, file: URI, :memory:, or SQLite database filename.
func IsSQLiteTarget(raw string) bool {
	s := strings.TrimSpace(raw)
	if s == "" {
		return false
	}
	lower := strings.ToLower(s)
	if lower == ":memory:" ||
		strings.HasPrefix(lower, "sqlite://") ||
		strings.HasPrefix(lower, "sqlite3://") ||
		strings.HasPrefix(lower, "sqlite:") ||
		strings.HasPrefix(lower, "sqlite3:") ||
		strings.HasPrefix(lower, "file:") {
		return true
	}
	// Strip query string if any before checking extension
	pathPart := lower
	if idx := strings.IndexByte(pathPart, '?'); idx >= 0 {
		pathPart = pathPart[:idx]
	}
	for _, ext := range []string{".db", ".sqlite", ".sqlite3", ".sdb", ".s3db"} {
		if strings.HasSuffix(pathPart, ext) && !strings.Contains(pathPart, "://") {
			return true
		}
	}
	return false
}

// NormalizePostgresURL tolerantly percent-encodes unencoded special characters (like '@', '#', '%', ':')
// inside the password segment of a postgres:// or postgresql:// URI when standard parsing fails or sees '#' before '@'.
// Valid already-encoded URLs (e.g. %40) are returned untouched.
func NormalizePostgresURL(raw string, redactor *security.Redactor) string {
	s := strings.TrimSpace(raw)
	lower := strings.ToLower(s)
	var scheme string
	switch {
	case strings.HasPrefix(lower, "postgresql://"):
		scheme = s[:len("postgresql://")]
	case strings.HasPrefix(lower, "postgres://"):
		scheme = s[:len("postgres://")]
	default:
		return s
	}

	// Fast path: keep verbatim ONLY if both url.Parse and pgxpool.ParseConfig agree cleanly with no '@' in Host or Fragment.
	// Note: pgx's own URL parser splits on the FIRST '@' (unlike net/url's LastIndex), so an unencoded '@' in password
	// causes pgx to put the remainder into ConnConfig.Host ("ss@127.0.0.1") without returning a parse error!
	if u, uerr := url.Parse(s); uerr == nil && !strings.Contains(u.Host, "@") && !strings.Contains(u.Fragment, "@") {
		if cfg, perr := pgxpool.ParseConfig(s); perr == nil && !strings.Contains(cfg.ConnConfig.Host, "@") {
			return s
		}
	}

	rest := s[len(scheme):]
	// Separate optional ?query suffix only if it occurs after a '/' (path), or if there is no '@' after '?'.
	searchRange := rest
	if qIdx := strings.IndexByte(rest, '?'); qIdx >= 0 && !strings.Contains(rest[qIdx:], "@") {
		searchRange = rest[:qIdx]
	}

	atIdx := strings.LastIndexByte(searchRange, '@')
	if atIdx <= 0 {
		return s
	}
	userInfo := rest[:atIdx]
	hostAndTail := rest[atIdx+1:]

	colonIdx := strings.IndexByte(userInfo, ':')
	if colonIdx < 0 {
		return s
	}
	user := userInfo[:colonIdx]
	pass := userInfo[colonIdx+1:]
	if pass != "" && redactor != nil {
		redactor.Register(pass)
	}
	// If user or pass was already partially/fully percent-escaped, preserve decoding only if valid; otherwise treat literally.
	if unescUser, err := url.QueryUnescape(user); err == nil {
		user = unescUser
	}
	return scheme + url.UserPassword(user, pass).String() + "@" + hostAndTail
}

// ParseConnectionURL extracts PostgreSQL, SQLite, or Databricks settings without exposing credentials in errors.
func ParseConnectionURL(raw string, redactor *security.Redactor) (*ParsedURL, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, "", fmt.Errorf("connection URL cannot be empty")
	}

	// Strip optional leading `psql ` command wrapper (commonly copied from Azure Portal / Neon / Supabase).
	if len(trimmed) > 5 && strings.EqualFold(trimmed[:5], "psql ") {
		trimmed = strings.TrimSpace(trimmed[5:])
	}
	if len(trimmed) >= 2 && ((trimmed[0] == '"' && trimmed[len(trimmed)-1] == '"') || (trimmed[0] == '\'' && trimmed[len(trimmed)-1] == '\'')) {
		trimmed = strings.TrimSpace(trimmed[1 : len(trimmed)-1])
	}

	if strings.HasPrefix(strings.ToLower(trimmed), "jdbc:") {
		parsed, err := parseDatabricksJDBC(trimmed)
		return parsed, "", err
	}
	if IsSQLiteTarget(trimmed) {
		pathPart, query, isMem, err := ExtractSQLitePath(trimmed)
		if err != nil {
			return nil, "", fmt.Errorf("invalid SQLite path/URL: %w", err)
		}
		ro := strings.EqualFold(query.Get("mode"), "ro")
		displayDB := ":memory:"
		suggested := "sqlite_memory"
		redacted := "sqlite::memory:"
		if !isMem {
			// Handle both '/' and '\' separators so Windows paths get clean basenames everywhere.
			norm := strings.ReplaceAll(pathPart, `\`, "/")
			displayDB = filepath.Base(norm)
			base := strings.TrimSuffix(displayDB, filepath.Ext(displayDB))
			suggested = suggestSQLiteName(base)
			redacted = "sqlite://" + pathPart
		}
		return &ParsedURL{
			Driver:      "sqlite",
			Path:        pathPart,
			Database:    displayDB,
			ReadOnly:    ro,
			HasPassword: false,
			RedactedURL: redacted,
			Suggested:   suggested,
		}, "", nil
	}

	normalized := NormalizePostgresURL(trimmed, redactor)
	cfg, err := pgxpool.ParseConfig(normalized)
	if err != nil {
		return nil, "", fmt.Errorf("invalid PostgreSQL or SQLite connection URL: %s", redactor.Redact(err.Error()))
	}

	password := cfg.ConnConfig.Password
	if password != "" && redactor != nil {
		redactor.Register(password)
	}

	tlsMode := "prefer"
	if strings.Contains(normalized, "://") {
		if u, uerr := url.Parse(normalized); uerr == nil {
			if m := strings.ToLower(strings.TrimSpace(u.Query().Get("sslmode"))); m != "" {
				tlsMode = m
			}
		}
	} else {
		for _, tok := range strings.Fields(normalized) {
			if strings.HasPrefix(strings.ToLower(tok), "sslmode=") {
				tlsMode = strings.ToLower(strings.Trim(tok[len("sslmode="):], `'"`))
			}
		}
	}

	port := int(cfg.ConnConfig.Port)
	if port == 0 {
		port = 5432
	}

	suggested := suggestProfileName(cfg.ConnConfig.Host, cfg.ConnConfig.Database)

	parsed := &ParsedURL{
		Driver:      "postgres",
		Host:        cfg.ConnConfig.Host,
		Port:        port,
		Database:    cfg.ConnConfig.Database,
		User:        cfg.ConnConfig.User,
		TLSMode:     tlsMode,
		HasPassword: password != "",
		RedactedURL: security.SanitizeDSN(normalized),
		Suggested:   suggested,
	}
	return parsed, password, nil
}

func suggestProfileName(host, db string) string {
	var parts []string
	h := strings.ToLower(strings.TrimSpace(host))
	switch {
	case h == "" || h == "localhost" || h == "127.0.0.1" || h == "::1":
		parts = append(parts, "local")
	case strings.Contains(h, ".postgres.database.azure.com"):
		parts = append(parts, strings.Split(h, ".")[0])
	default:
		seg := strings.Split(h, ".")[0]
		if seg != "" {
			parts = append(parts, seg)
		}
	}
	if d := strings.TrimSpace(db); d != "" {
		parts = append(parts, d)
	}
	raw := strings.Join(parts, "_")
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "postgres_db"
	}
	return b.String()
}

func suggestSQLiteName(base string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(base) {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "sqlite_db"
	}
	return b.String()
}

// DotenvCandidate describes a database-related variable discovered in a workspace .env file.
// Previews are strictly redacted so passwords are never exposed.
type DotenvCandidate struct {
	File        string `json:"file"`
	Key         string `json:"key"`
	Driver      string `json:"driver,omitempty"` // "postgres" | "sqlite"
	Kind        string `json:"kind"`             // "url" | "password" | "config"
	Preview     string `json:"preview"`
	Environment string `json:"environment,omitempty"`
	Suggested   string `json:"suggested_name"`
}

var dotenvFiles = []string{
	".env",
	".env.local",
	".env.development",
	".env.development.local",
	".env.staging",
	".env.production",
}

// ScanDotenv inspects common .env files in dir for PostgreSQL connection URLs and settings,
// returning strictly redacted metadata (never raw secrets).
func ScanDotenv(dir string, redactor *security.Redactor) ([]DotenvCandidate, error) {
	if strings.TrimSpace(dir) == "" {
		return []DotenvCandidate{}, nil
	}
	out := make([]DotenvCandidate, 0)

	for _, name := range dotenvFiles {
		full := filepath.Join(dir, name)
		st, err := os.Stat(full)
		if err != nil || st.IsDir() {
			continue
		}
		vals, order, err := security.ParseDotenvFile(full)
		if err != nil {
			continue
		}
		envHint := inferEnvFromFilename(name)

		for _, k := range order {
			v := vals[k]
			if v == "" {
				continue
			}
			upperK := strings.ToUpper(k)
			lowerV := strings.ToLower(strings.TrimSpace(v))

			isPGURL := strings.HasPrefix(lowerV, "postgres://") || strings.HasPrefix(lowerV, "postgresql://")
			isSQLiteVal := IsSQLiteTarget(v)
			isDBKey := strings.Contains(upperK, "DATABASE_URL") ||
				strings.Contains(upperK, "POSTGRES") ||
				strings.Contains(upperK, "PG_URL") ||
				strings.Contains(upperK, "SQLITE") ||
				upperK == "DB_URL" ||
				upperK == "DB_PATH"

			if isPGURL || isSQLiteVal || isDBKey {
				if parsed, pw, perr := ParseConnectionURL(v, redactor); perr == nil {
					_ = pw
					out = append(out, DotenvCandidate{
						File:        name,
						Key:         k,
						Driver:      parsed.Driver,
						Kind:        "url",
						Preview:     parsed.RedactedURL,
						Environment: envHint,
						Suggested:   suggestFromDotenv(k, parsed.Suggested, envHint),
					})
					continue
				}
				if isPGURL {
					out = append(out, DotenvCandidate{
						File:        name,
						Key:         k,
						Driver:      "postgres",
						Kind:        "url",
						Preview:     security.SanitizeDSN(v),
						Environment: envHint,
						Suggested:   strings.ToLower(k),
					})
				}
			}
		}

		// Also detect PGHOST + PGDATABASE style grouped dotenv entries if no URL was present.
		if host := firstNonEmpty(vals, "PGHOST", "POSTGRES_HOST", "DB_HOST"); host != "" {
			db := firstNonEmpty(vals, "PGDATABASE", "POSTGRES_DB", "DB_NAME")
			portStr := firstNonEmpty(vals, "PGPORT", "POSTGRES_PORT", "DB_PORT")
			port, _ := strconv.Atoi(portStr)
			if port == 0 {
				port = 5432
			}
			user := firstNonEmpty(vals, "PGUSER", "POSTGRES_USER", "DB_USER")
			pwKey := firstExistingKey(vals, "PGPASSWORD", "POSTGRES_PASSWORD", "DB_PASSWORD")
			preview := fmt.Sprintf("host=%s port=%d db=%s user=%s", host, port, db, user)
			if pwKey != "" {
				preview += " password=***(" + pwKey + ")"
			}
			out = append(out, DotenvCandidate{
				File:        name,
				Key:         pwKey,
				Driver:      "postgres",
				Kind:        "config",
				Preview:     preview,
				Environment: envHint,
				Suggested:   suggestProfileName(host, db),
			})
		}
	}

	return out, nil
}

func inferEnvFromFilename(name string) string {
	lower := strings.ToLower(name)
	switch {
	case strings.Contains(lower, "prod"):
		return "production"
	case strings.Contains(lower, "stag"):
		return "staging"
	case strings.Contains(lower, "dev") || strings.Contains(lower, "local"):
		return "development"
	default:
		return "development"
	}
}

func suggestFromDotenv(key, parsedName, envHint string) string {
	k := strings.ToLower(key)
	k = strings.TrimSuffix(k, "_database_url")
	k = strings.TrimSuffix(k, "_postgres_url")
	k = strings.TrimSuffix(k, "_url")
	if k != "" && k != "database" && k != "postgres" && k != "db" {
		return k
	}
	if parsedName != "" {
		return parsedName
	}
	if envHint != "" {
		return envHint
	}
	return "project_db"
}

func firstNonEmpty(m map[string]string, keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(m[k]); v != "" {
			return v
		}
	}
	return ""
}

func firstExistingKey(m map[string]string, keys ...string) string {
	for _, k := range keys {
		if strings.TrimSpace(m[k]) != "" {
			return k
		}
	}
	return ""
}
