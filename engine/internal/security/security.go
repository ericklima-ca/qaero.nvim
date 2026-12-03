package security

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"

	"qaero.nvim/engine/internal/auth"
)

// Redactor tracks known secret strings and masks credential patterns in logs/errors.
type Redactor struct {
	mu      sync.RWMutex
	secrets map[string]struct{}
}

// NewRedactor creates a new Redactor instance.
func NewRedactor() *Redactor {
	return &Redactor{
		secrets: make(map[string]struct{}),
	}
}

// Register stores a secret value so it is always redacted from logs and error messages.
func (r *Redactor) Register(secret string) {
	if r == nil || len(secret) < 2 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.secrets[secret] = struct{}{}
}

var (
	// Matches URI credentials like postgres://user:p@ss@host or postgres://user@srv:p@ss@host (greedily up to the last '@' before '/' or whitespace).
	uriCredPattern = regexp.MustCompile(`(?i)([a-z][a-z0-9+.-]*://[^/\s:]+:)([^/\s]+)(@)`)
	// Matches libpq key=value password pairs like password='foo bar' or password=secret
	kvPassPattern = regexp.MustCompile(`(?i)(\bpassword\s*=\s*)('(?:\\.|[^'])*'|"(?:\\.|[^"])*"|\S+)`)
)

// Redact removes known secrets and credential patterns from s.
func (r *Redactor) Redact(s string) string {
	if s == "" {
		return s
	}
	out := uriCredPattern.ReplaceAllString(s, "${1}***${3}")
	out = kvPassPattern.ReplaceAllString(out, "${1}***")

	if r != nil {
		r.mu.RLock()
		for sec := range r.secrets {
			if sec != "" && strings.Contains(out, sec) {
				out = strings.ReplaceAll(out, sec, "***")
			}
		}
		r.mu.RUnlock()
	}
	return out
}

// SanitizeDSN returns a safe display representation of a PostgreSQL URL or DSN without passwords.
func SanitizeDSN(dsn string) string {
	if dsn == "" {
		return ""
	}
	if strings.Contains(dsn, "://") {
		if u, err := url.Parse(dsn); err == nil && !strings.Contains(u.Host, "@") && !strings.Contains(u.Fragment, "@") {
			if u.User != nil {
				if _, hasPass := u.User.Password(); hasPass {
					u.User = url.UserPassword(u.User.Username(), "***")
				}
			}
			q := u.Query()
			if q.Has("password") {
				q.Set("password", "***")
				u.RawQuery = q.Encode()
			}
			return u.String()
		}
		return uriCredPattern.ReplaceAllString(dsn, "${1}***${3}")
	}
	return kvPassPattern.ReplaceAllString(dsn, "${1}***")
}

// SecretRef represents a secret reference resolved lazily at connect time.
// Supported forms:
//   - {"env": "VAR_NAME"}
//   - {"keychain": "account_name"}
//   - {"dotenv": ".env", "key": "DATABASE_URL"}
//   - {"prompt": true}
//   - {"value": "..."} or plain string (runtime-only; NEVER persisted to disk)
type SecretRef struct {
	Env      string `json:"env,omitempty"`
	Keychain string `json:"keychain,omitempty"`
	Dotenv   string `json:"dotenv,omitempty"`
	Key      string `json:"key,omitempty"`
	Prompt   bool   `json:"prompt,omitempty"`
	Value    string `json:"value,omitempty"`
}

// ResolveOptions supplies optional external providers when resolving a SecretRef.
type ResolveOptions struct {
	Keychain auth.KeychainStore
	BaseDir  string
}

// UnmarshalJSON supports both plain string values and structured secret reference objects.
func (s *SecretRef) UnmarshalJSON(data []byte) error {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	if trimmed[0] == '"' {
		var plain string
		if err := json.Unmarshal(data, &plain); err != nil {
			return err
		}
		*s = SecretRef{Value: plain}
		return nil
	}
	type alias SecretRef
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	*s = SecretRef(a)
	return nil
}

// IsEmpty returns true when no secret source is configured.
func (s *SecretRef) IsEmpty() bool {
	return s == nil || (s.Env == "" && s.Keychain == "" && s.Dotenv == "" && s.Value == "" && !s.Prompt)
}

// SanitizeForStorage returns a copy with any plaintext Value stripped so secrets are never written to disk.
func (s *SecretRef) SanitizeForStorage() *SecretRef {
	if s == nil {
		return nil
	}
	cp := &SecretRef{
		Env:      strings.TrimSpace(s.Env),
		Keychain: strings.TrimSpace(s.Keychain),
		Dotenv:   strings.TrimSpace(s.Dotenv),
		Key:      strings.TrimSpace(s.Key),
		Prompt:   s.Prompt,
	}
	if cp.IsEmpty() {
		return nil
	}
	return cp
}

// Resolve resolves an env or direct secret reference (backwards-compatible shorthand).
func (s *SecretRef) Resolve(redactor *Redactor) (string, error) {
	return s.ResolveWithOptions(redactor, ResolveOptions{})
}

// ResolveWithOptions resolves env, keychain, dotenv, or runtime secret references
// and registers resolved values with the redactor.
func (s *SecretRef) ResolveWithOptions(redactor *Redactor, opts ResolveOptions) (string, error) {
	if s == nil {
		return "", nil
	}
	if s.Value != "" {
		redactor.Register(s.Value)
		return s.Value, nil
	}
	if s.Env != "" {
		val, ok := os.LookupEnv(s.Env)
		if !ok {
			return "", fmt.Errorf("environment variable %q is not set", s.Env)
		}
		redactor.Register(val)
		return val, nil
	}
	if s.Keychain != "" {
		if opts.Keychain == nil || !opts.Keychain.Available() {
			return "", fmt.Errorf("OS keychain is unavailable for secret %q", s.Keychain)
		}
		val, err := opts.Keychain.Get(s.Keychain)
		if err != nil {
			return "", err
		}
		redactor.Register(val)
		return val, nil
	}
	if s.Dotenv != "" {
		if s.Key == "" {
			return "", fmt.Errorf("dotenv reference %q requires a key name", s.Dotenv)
		}
		path := s.Dotenv
		if !filepath.IsAbs(path) && opts.BaseDir != "" {
			path = filepath.Join(opts.BaseDir, path)
		}
		val, ok, err := LookupDotenvKey(path, s.Key)
		if err != nil {
			return "", err
		}
		if !ok {
			return "", fmt.Errorf("key %q not found in %s", s.Key, s.Dotenv)
		}
		redactor.Register(val)
		return val, nil
	}
	if s.Prompt {
		return "", errors.New("credential requires interactive prompt")
	}
	return "", nil
}

// ParseDotenvFile parses KEY=VALUE pairs from a .env file without mutating process environment.
func ParseDotenvFile(path string) (map[string]string, []string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = f.Close() }()

	vals := make(map[string]string)
	order := make([]string, 0)
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 16*1024), 256*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "export ") {
			line = strings.TrimSpace(strings.TrimPrefix(line, "export "))
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		k := strings.TrimSpace(line[:eq])
		rawVal := strings.TrimSpace(line[eq+1:])
		v := parseDotenvValue(rawVal)
		if _, exists := vals[k]; !exists {
			order = append(order, k)
		}
		vals[k] = v
	}
	if err := scanner.Err(); err != nil {
		return nil, nil, err
	}
	return vals, order, nil
}

// LookupDotenvKey reads a single key from a .env file.
func LookupDotenvKey(path, key string) (string, bool, error) {
	vals, _, err := ParseDotenvFile(path)
	if err != nil {
		return "", false, err
	}
	v, ok := vals[key]
	return v, ok, nil
}

func parseDotenvValue(raw string) string {
	if len(raw) >= 2 && raw[0] == '"' {
		// Find matching closing quote respecting backslash escapes.
		var b strings.Builder
		for i := 1; i < len(raw); i++ {
			if raw[i] == '\\' && i+1 < len(raw) {
				i++
				switch raw[i] {
				case 'n':
					b.WriteByte('\n')
				case 'r':
					b.WriteByte('\r')
				case 't':
					b.WriteByte('\t')
				default:
					b.WriteByte(raw[i])
				}
				continue
			}
			if raw[i] == '"' {
				return b.String()
			}
			b.WriteByte(raw[i])
		}
		return b.String()
	}
	if len(raw) >= 2 && raw[0] == '\'' {
		if end := strings.IndexByte(raw[1:], '\''); end >= 0 {
			return raw[1 : 1+end]
		}
		return raw[1:]
	}
	// Unquoted value: strip trailing inline comment preceded by whitespace.
	if idx := strings.Index(raw, " #"); idx >= 0 {
		raw = strings.TrimSpace(raw[:idx])
	}
	return raw
}

// QuoteIdent quotes a PostgreSQL identifier safely, escaping embedded double quotes and rejecting NUL bytes.
func QuoteIdent(ident string) (string, error) {
	if ident == "" {
		return "", errors.New("identifier cannot be empty")
	}
	if strings.ContainsRune(ident, '\x00') {
		return "", errors.New("identifier cannot contain NUL byte")
	}
	escaped := strings.ReplaceAll(ident, `"`, `""`)
	return `"` + escaped + `"`, nil
}

// MustQuoteIdent quotes an identifier, stripping any NUL bytes if present.
func MustQuoteIdent(ident string) string {
	clean := strings.ReplaceAll(ident, "\x00", "")
	return `"` + strings.ReplaceAll(clean, `"`, `""`) + `"`
}

// QuoteQualified quotes a schema-qualified identifier (e.g., "public"."orders").
func QuoteQualified(schema, name string) (string, error) {
	qName, err := QuoteIdent(name)
	if err != nil {
		return "", err
	}
	if schema == "" {
		return qName, nil
	}
	qSchema, err := QuoteIdent(schema)
	if err != nil {
		return "", err
	}
	return qSchema + "." + qName, nil
}
