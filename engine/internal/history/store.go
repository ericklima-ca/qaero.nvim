package history

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"

	"qaero.nvim/engine/internal/security"
)

// Config controls local query history storage and retention.
type Config struct {
	Enabled         bool   `json:"enabled"`
	Path            string `json:"path,omitempty"`
	MaxEntries      int    `json:"max_entries,omitempty"`
	RetainDays      int    `json:"retain_days,omitempty"`
	StoreParameters bool   `json:"store_parameters,omitempty"`
}

// Entry represents one recorded query execution (never credentials or result rows).
type Entry struct {
	ID           int64  `json:"id"`
	ProfileName  string `json:"profile_name"`
	Environment  string `json:"environment,omitempty"`
	DatabaseName string `json:"database_name,omitempty"`
	SQL          string `json:"sql"`
	CreatedAt    string `json:"created_at"` // RFC3339 UTC
	DurationMS   int64  `json:"duration_ms"`
	Status       string `json:"status"` // ok, error, canceled
	RowsAffected int64  `json:"rows_affected"`
	ErrorSummary string `json:"error_summary,omitempty"`
	IsFavorite   bool   `json:"is_favorite"`
	Title        string `json:"title,omitempty"`
	Tags         string `json:"tags,omitempty"`
}

// Store manages local SQLite query history with restrictive file permissions.
type Store struct {
	mu       sync.Mutex
	cfg      Config
	db       *sql.DB
	redactor *security.Redactor
}

// DefaultPath returns the default XDG-compliant path for history.db.
func DefaultPath() (string, error) {
	if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
		return filepath.Join(xdg, "qaero", "history.db"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "share", "qaero", "history.db"), nil
}

// Open initializes the local SQLite history store.
func Open(cfg Config, redactor *security.Redactor) (*Store, error) {
	if cfg.MaxEntries <= 0 {
		cfg.MaxEntries = 1000
	}
	if cfg.RetainDays <= 0 {
		cfg.RetainDays = 30
	}
	if redactor == nil {
		redactor = security.NewRedactor()
	}

	s := &Store{
		cfg:      cfg,
		redactor: redactor,
	}
	if !cfg.Enabled {
		return s, nil
	}

	dbPath := cfg.Path
	if dbPath == "" {
		var err error
		dbPath, err = DefaultPath()
		if err != nil {
			return nil, fmt.Errorf("resolving history db path: %w", err)
		}
		s.cfg.Path = dbPath
	}

	if dbPath != ":memory:" {
		dir := filepath.Dir(dbPath)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("creating history directory: %w", err)
		}
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("opening history sqlite db: %w", err)
	}
	db.SetMaxOpenConns(1)

	if err := initSchema(db); err != nil {
		_ = db.Close()
		return nil, err
	}

	// Enforce owner-only file permissions on the SQLite database file.
	if dbPath != ":memory:" {
		_ = os.Chmod(dbPath, 0o600)
	}

	s.db = db
	return s, nil
}

func initSchema(db *sql.DB) error {
	stmts := []string{
		`PRAGMA journal_mode=WAL;`,
		`PRAGMA busy_timeout=5000;`,
		`CREATE TABLE IF NOT EXISTS query_history (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			profile_name TEXT NOT NULL,
			environment TEXT NOT NULL DEFAULT '',
			database_name TEXT NOT NULL DEFAULT '',
			sql_text TEXT NOT NULL,
			created_at TEXT NOT NULL,
			duration_ms INTEGER NOT NULL DEFAULT 0,
			status TEXT NOT NULL DEFAULT 'ok',
			rows_affected INTEGER NOT NULL DEFAULT 0,
			error_summary TEXT NOT NULL DEFAULT '',
			is_favorite INTEGER NOT NULL DEFAULT 0,
			title TEXT NOT NULL DEFAULT '',
			tags TEXT NOT NULL DEFAULT ''
		);`,
		`CREATE INDEX IF NOT EXISTS idx_history_created ON query_history(created_at DESC);`,
		`CREATE INDEX IF NOT EXISTS idx_history_profile ON query_history(profile_name, created_at DESC);`,
		`CREATE INDEX IF NOT EXISTS idx_history_fav ON query_history(is_favorite, created_at DESC);`,
	}
	for _, stmt := range stmts {
		if _, err := db.Exec(stmt); err != nil {
			return fmt.Errorf("initializing history schema: %w", err)
		}
	}
	return nil
}

// Enabled reports whether history storage is active.
func (s *Store) Enabled() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cfg.Enabled && s.db != nil
}

// Path returns the configured history database path.
func (s *Store) Path() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cfg.Path
}

// Record persists an executed query and prunes old non-favorite entries.
// Sensitive secrets are redacted from error_summary; bound parameter values and result rows are never stored.
func (s *Store) Record(ctx context.Context, e Entry) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.Enabled || s.db == nil {
		return 0, nil
	}
	trimmedSQL := strings.TrimSpace(e.SQL)
	if trimmedSQL == "" {
		return 0, nil
	}

	createdAt := e.CreatedAt
	if createdAt == "" {
		createdAt = time.Now().UTC().Format(time.RFC3339)
	}
	errSummary := s.redactor.Redact(e.ErrorSummary)
	if len(errSummary) > 512 {
		errSummary = errSummary[:512]
	}

	res, err := s.db.ExecContext(ctx, `
		INSERT INTO query_history
		  (profile_name, environment, database_name, sql_text, created_at, duration_ms, status, rows_affected, error_summary, is_favorite, title, tags)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		e.ProfileName, e.Environment, e.DatabaseName, trimmedSQL, createdAt,
		e.DurationMS, e.Status, e.RowsAffected, errSummary, boolToInt(e.IsFavorite), e.Title, e.Tags,
	)
	if err != nil {
		return 0, err
	}
	id, _ := res.LastInsertId()
	_ = s.pruneLocked(ctx)
	return id, nil
}

func (s *Store) pruneLocked(ctx context.Context) error {
	if s.cfg.RetainDays > 0 {
		cutoff := time.Now().UTC().AddDate(0, 0, -s.cfg.RetainDays).Format(time.RFC3339)
		if _, err := s.db.ExecContext(ctx,
			`DELETE FROM query_history WHERE is_favorite = 0 AND created_at < ?`, cutoff); err != nil {
			return err
		}
	}
	if s.cfg.MaxEntries > 0 {
		if _, err := s.db.ExecContext(ctx, `
			DELETE FROM query_history
			WHERE is_favorite = 0
			  AND id NOT IN (
			    SELECT id FROM query_history
			    WHERE is_favorite = 0
			    ORDER BY id DESC
			    LIMIT ?
			  )`, s.cfg.MaxEntries); err != nil {
			return err
		}
	}
	return nil
}

// Search queries local history filtered by optional text, profile, and favorites flag.
func (s *Store) Search(ctx context.Context, query, profileName string, favoritesOnly bool, limit int) ([]Entry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.Enabled || s.db == nil {
		return []Entry{}, nil
	}
	if limit <= 0 || limit > 500 {
		limit = 100
	}

	where := make([]string, 0, 3)
	args := make([]any, 0, 4)

	if strings.TrimSpace(query) != "" {
		like := "%" + strings.TrimSpace(query) + "%"
		where = append(where, "(sql_text LIKE ? OR title LIKE ? OR tags LIKE ? OR profile_name LIKE ?)")
		args = append(args, like, like, like, like)
	}
	if strings.TrimSpace(profileName) != "" {
		where = append(where, "profile_name = ?")
		args = append(args, strings.TrimSpace(profileName))
	}
	if favoritesOnly {
		where = append(where, "is_favorite = 1")
	}

	q := `SELECT id, profile_name, environment, database_name, sql_text, created_at,
	             duration_ms, status, rows_affected, error_summary, is_favorite, title, tags
	      FROM query_history`
	if len(where) > 0 {
		q += " WHERE " + strings.Join(where, " AND ")
	}
	q += " ORDER BY is_favorite DESC, id DESC LIMIT ?"
	args = append(args, limit)

	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Entry, 0)
	for rows.Next() {
		var e Entry
		var fav int
		if err := rows.Scan(
			&e.ID, &e.ProfileName, &e.Environment, &e.DatabaseName, &e.SQL,
			&e.CreatedAt, &e.DurationMS, &e.Status, &e.RowsAffected, &e.ErrorSummary,
			&fav, &e.Title, &e.Tags,
		); err != nil {
			return nil, err
		}
		e.IsFavorite = fav != 0
		out = append(out, e)
	}
	return out, rows.Err()
}

// SetFavorite marks or unmarks a history entry as favorite with optional title and tags.
func (s *Store) SetFavorite(ctx context.Context, id int64, favorite bool, title, tags string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.Enabled || s.db == nil {
		return fmt.Errorf("history is disabled")
	}
	res, err := s.db.ExecContext(ctx,
		`UPDATE query_history SET is_favorite = ?, title = ?, tags = ? WHERE id = ?`,
		boolToInt(favorite), title, tags, id,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return fmt.Errorf("history entry %d not found", id)
	}
	return nil
}

// Delete removes a single history/favorite entry by ID.
func (s *Store) Delete(ctx context.Context, id int64) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.Enabled || s.db == nil {
		return false, nil
	}
	res, err := s.db.ExecContext(ctx, `DELETE FROM query_history WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// Clear removes history entries (optionally scoped to a profile and preserving favorites).
func (s *Store) Clear(ctx context.Context, profileName string, keepFavorites bool) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.Enabled || s.db == nil {
		return 0, nil
	}
	where := make([]string, 0, 2)
	args := make([]any, 0, 2)
	if strings.TrimSpace(profileName) != "" {
		where = append(where, "profile_name = ?")
		args = append(args, strings.TrimSpace(profileName))
	}
	if keepFavorites {
		where = append(where, "is_favorite = 0")
	}
	q := "DELETE FROM query_history"
	if len(where) > 0 {
		q += " WHERE " + strings.Join(where, " AND ")
	}
	res, err := s.db.ExecContext(ctx, q, args...)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	return n, nil
}

// Close closes the underlying SQLite handle.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db != nil {
		err := s.db.Close()
		s.db = nil
		return err
	}
	return nil
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
