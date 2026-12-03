package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	modsqlite "modernc.org/sqlite"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/values"
)

// Driver implements drivers.Driver for SQLite using pure-Go modernc.org/sqlite.
type Driver struct{}

// NewDriver constructs the SQLite driver.
func NewDriver() *Driver {
	return &Driver{}
}

func (d *Driver) Name() string {
	return "sqlite"
}

func (d *Driver) Capabilities() drivers.Capabilities {
	return drivers.Capabilities{
		ReadOnlyEnforcement:  true,
		Explain:              true,
		ExplainJSON:          false,
		Schemas:              true, // main + any ATTACHed databases via PRAGMA database_list
		Views:                true,
		MaterializedViews:    false,
		Functions:            false,
		Sequences:            false,
		Types:                false,
		Triggers:             true,
		Cancellation:         true,
		ParameterizedQueries: true,
		StreamingExport:      true,
	}
}

// Open connects to a SQLite database file (or :memory:) and verifies connectivity.
func (d *Driver) Open(ctx context.Context, id string, profile profiles.Profile, opts drivers.OpenOptions) (drivers.Session, error) {
	redactor := opts.Redactor
	if redactor == nil {
		redactor = security.NewRedactor()
	}
	profile.ID = id

	cfg, summary, err := profile.BuildSQLiteConfig(redactor, opts.Keychain, id)
	if err != nil {
		return nil, err
	}

	db, err := sql.Open("sqlite", cfg.DSN)
	if err != nil {
		return nil, fmt.Errorf("opening sqlite database: %s", redactor.Redact(err.Error()))
	}

	db.SetMaxOpenConns(cfg.MaxConns)
	db.SetMaxIdleConns(cfg.MaxConns)
	if cfg.InMemory {
		// Keep at least one connection alive so the shared-cache in-memory DB persists for the session lifetime.
		db.SetConnMaxIdleTime(0)
		db.SetConnMaxLifetime(0)
	} else {
		db.SetConnMaxIdleTime(5 * time.Minute)
	}

	pingCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var sqliteVer string
	if err := db.QueryRowContext(pingCtx, `SELECT sqlite_version()`).Scan(&sqliteVer); err != nil {
		_ = db.Close()
		return nil, wrapSQLiteError(err, redactor)
	}

	// Verify the file is a valid SQLite database (not garbage/corrupt) by reading sqlite_master.
	var probe int
	if err := db.QueryRowContext(pingCtx, `SELECT count(*) FROM sqlite_master`).Scan(&probe); err != nil {
		_ = db.Close()
		return nil, wrapSQLiteError(err, redactor)
	}

	summary.Connected = true
	summary.ServerInfo = "SQLite " + strings.TrimSpace(sqliteVer)

	sess := &Session{
		id:       id,
		profile:  profile,
		summary:  summary,
		cfg:      cfg,
		db:       db,
		redactor: redactor,
		caps:     d.Capabilities(),
	}
	sess.connected.Store(true)
	return sess, nil
}

// Session wraps a *sql.DB connection pool for a logical SQLite profile.
type Session struct {
	id        string
	profile   profiles.Profile
	summary   profiles.Summary
	cfg       *profiles.SQLiteConfig
	db        *sql.DB
	redactor  *security.Redactor
	caps      drivers.Capabilities
	connected atomic.Bool

	closeOnce sync.Once
}

func (s *Session) ID() string                { return s.id }
func (s *Session) Profile() profiles.Profile { return s.profile }
func (s *Session) Summary() profiles.Summary {
	sum := s.summary
	sum.Connected = s.connected.Load()
	return sum
}
func (s *Session) Capabilities() drivers.Capabilities { return s.caps }

func (s *Session) Ping(ctx context.Context) error {
	if err := s.db.PingContext(ctx); err != nil {
		return wrapSQLiteError(err, s.redactor)
	}
	return nil
}

func (s *Session) Close() error {
	var err error
	s.closeOnce.Do(func() {
		s.connected.Store(false)
		err = s.db.Close()
	})
	return err
}

// QueryStream executes a SQLite statement and returns a pull-based ResultStream.
func (s *Session) QueryStream(ctx context.Context, rawSQL string, args ...any) (drivers.ResultStream, error) {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}

	if !statementMayReturnRows(rawSQL) {
		res, err := conn.ExecContext(ctx, rawSQL, args...)
		_ = conn.Close()
		if err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		affected, _ := res.RowsAffected()
		return &execResultStream{
			commandTag:   buildExecCommandTag(rawSQL, affected),
			rowsAffected: affected,
		}, nil
	}

	rows, err := conn.QueryContext(ctx, rawSQL, args...)
	if err != nil {
		_ = conn.Close()
		return nil, wrapSQLiteError(err, s.redactor)
	}

	colTypes, err := rows.ColumnTypes()
	if err != nil {
		_ = rows.Close()
		_ = conn.Close()
		return nil, wrapSQLiteError(err, s.redactor)
	}
	colNames, err := rows.Columns()
	if err != nil {
		_ = rows.Close()
		_ = conn.Close()
		return nil, wrapSQLiteError(err, s.redactor)
	}

	cols := make([]values.Column, len(colNames))
	for i, name := range colNames {
		dbType := ""
		if i < len(colTypes) && colTypes[i] != nil {
			dbType = strings.TrimSpace(colTypes[i].DatabaseTypeName())
		}
		if dbType == "" {
			dbType = "ANY"
		}
		cols[i] = values.Column{
			Name:     name,
			DataType: dbType,
			Kind:     values.KindFromSQLiteTypeName(dbType),
		}
	}

	return &sqliteResultStream{
		conn:       conn,
		rows:       rows,
		columns:    cols,
		rawSQL:     rawSQL,
		redactor:   s.redactor,
		commandTag: leadingSQLKeyword(rawSQL),
	}, nil
}

// Explain executes SQLite EXPLAIN QUERY PLAN and formats an indented plan tree.
func (s *Session) Explain(ctx context.Context, rawSQL string, analyze bool, _ bool) (*drivers.ExplainResult, error) {
	start := time.Now()
	trimmed := strings.TrimSpace(rawSQL)
	if trimmed == "" {
		return nil, fmt.Errorf("sql is required")
	}

	explainSQL := trimmed
	upper := strings.ToUpper(stripLeadingSQLComments(trimmed))
	if !strings.HasPrefix(upper, "EXPLAIN") {
		explainSQL = "EXPLAIN QUERY PLAN " + trimmed
	}

	rows, err := s.db.QueryContext(ctx, explainSQL)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	colNames, err := rows.Columns()
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}

	var planLines []string
	if analyze {
		planLines = append(planLines, "-- Note: SQLite does not support EXPLAIN ANALYZE; showing EXPLAIN QUERY PLAN")
	}

	// Standard EXPLAIN QUERY PLAN returns 4 columns: (id, parent, notused, detail).
	if len(colNames) == 4 && strings.EqualFold(colNames[3], "detail") {
		type planNode struct {
			id     int
			parent int
			detail string
		}
		nodes := make([]planNode, 0, 16)
		for rows.Next() {
			var id, parent, notused int
			var detail string
			if err := rows.Scan(&id, &parent, &notused, &detail); err != nil {
				return nil, wrapSQLiteError(err, s.redactor)
			}
			nodes = append(nodes, planNode{id: id, parent: parent, detail: detail})
		}
		if err := rows.Err(); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}

		// Compute depth of each node from parent links.
		parentOf := make(map[int]int, len(nodes))
		for _, n := range nodes {
			parentOf[n.id] = n.parent
		}
		depthOf := func(id int) int {
			d := 0
			cur := id
			for step := 0; step < 32; step++ {
				p, ok := parentOf[cur]
				if !ok || p == 0 || p == cur {
					break
				}
				d++
				cur = p
			}
			return d
		}
		for _, n := range nodes {
			d := depthOf(n.id)
			prefix := strings.Repeat("|  ", d) + "|-- "
			planLines = append(planLines, prefix+n.detail)
		}
	} else {
		// Generic fallback (e.g. raw bytecode EXPLAIN).
		planLines = append(planLines, strings.Join(colNames, "\t"))
		scanVals := make([]any, len(colNames))
		scanPtrs := make([]any, len(colNames))
		for i := range scanVals {
			scanPtrs[i] = &scanVals[i]
		}
		for rows.Next() {
			if err := rows.Scan(scanPtrs...); err != nil {
				return nil, wrapSQLiteError(err, s.redactor)
			}
			parts := make([]string, len(scanVals))
			for i, v := range scanVals {
				if v == nil {
					parts[i] = ""
				} else if b, ok := v.([]byte); ok {
					parts[i] = string(b)
				} else {
					parts[i] = fmt.Sprintf("%v", v)
				}
			}
			planLines = append(planLines, strings.Join(parts, "\t"))
		}
		if err := rows.Err(); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
	}

	return &drivers.ExplainResult{
		Format:    "text",
		PlanText:  strings.Join(planLines, "\n"),
		Analyzed:  false,
		ElapsedMS: time.Since(start).Milliseconds(),
	}, nil
}

type execResultStream struct {
	commandTag   string
	rowsAffected int64
}

func (e *execResultStream) Columns() []values.Column { return []values.Column{} }
func (e *execResultStream) NextBatch(_ context.Context, _ int) ([][]values.Cell, bool, error) {
	return [][]values.Cell{}, false, nil
}
func (e *execResultStream) CommandTag() string  { return e.commandTag }
func (e *execResultStream) RowsAffected() int64 { return e.rowsAffected }
func (e *execResultStream) Close() error        { return nil }

type sqliteResultStream struct {
	mu           sync.Mutex
	conn         *sql.Conn
	rows         *sql.Rows
	columns      []values.Column
	rawSQL       string
	redactor     *security.Redactor
	done         bool
	closed       bool
	commandTag   string
	rowsAffected int64
	pendingRow   []values.Cell
	hasPending   bool
}

func (rs *sqliteResultStream) Columns() []values.Column {
	return rs.columns
}

func (rs *sqliteResultStream) readOneLocked() ([]values.Cell, bool, error) {
	if !rs.rows.Next() {
		err := rs.rows.Err()
		rs.finishLocked()
		if err != nil {
			return nil, false, wrapSQLiteError(err, rs.redactor)
		}
		return nil, false, nil
	}

	nCols := len(rs.columns)
	rawVals := make([]any, nCols)
	ptrs := make([]any, nCols)
	for i := range rawVals {
		ptrs[i] = &rawVals[i]
	}
	if err := rs.rows.Scan(ptrs...); err != nil {
		rs.finishLocked()
		return nil, false, wrapSQLiteError(err, rs.redactor)
	}

	row := make([]values.Cell, nCols)
	for i, col := range rs.columns {
		row[i] = values.FromSQLiteValue(rawVals[i], col.DataType)
	}
	rs.rowsAffected++
	return row, true, nil
}

func (rs *sqliteResultStream) NextBatch(ctx context.Context, batchSize int) ([][]values.Cell, bool, error) {
	rs.mu.Lock()
	defer rs.mu.Unlock()

	if rs.closed || (rs.done && !rs.hasPending) {
		return nil, false, nil
	}
	if batchSize <= 0 {
		batchSize = 100
	}

	batch := make([][]values.Cell, 0, batchSize)

	if rs.hasPending {
		batch = append(batch, rs.pendingRow)
		rs.pendingRow = nil
		rs.hasPending = false
	}

	for len(batch) < batchSize {
		if err := ctx.Err(); err != nil {
			rs.finishLocked()
			return batch, false, err
		}
		row, ok, err := rs.readOneLocked()
		if err != nil {
			return batch, false, err
		}
		if !ok {
			return batch, false, nil
		}
		batch = append(batch, row)
	}

	// Peek one row ahead so hasMore is exact.
	if !rs.done {
		if err := ctx.Err(); err != nil {
			rs.finishLocked()
			return batch, false, err
		}
		row, ok, err := rs.readOneLocked()
		if err != nil {
			return batch, false, err
		}
		if ok {
			rs.pendingRow = row
			rs.hasPending = true
			return batch, true, nil
		}
	}

	return batch, false, nil
}

func (rs *sqliteResultStream) finishLocked() {
	if rs.done {
		return
	}
	rs.done = true
	if rs.rows != nil {
		_ = rs.rows.Close()
		rs.rows = nil
	}
	if rs.conn != nil {
		_ = rs.conn.Close()
		rs.conn = nil
	}
}

func (rs *sqliteResultStream) CommandTag() string {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if rs.commandTag == "SELECT" {
		return fmt.Sprintf("SELECT %d", rs.rowsAffected)
	}
	return rs.commandTag
}

func (rs *sqliteResultStream) RowsAffected() int64 {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	return rs.rowsAffected
}

func (rs *sqliteResultStream) Close() error {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if rs.closed {
		return nil
	}
	rs.closed = true
	rs.finishLocked()
	return nil
}

func wrapSQLiteError(err error, redactor *security.Redactor) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	var sqErr *modsqlite.Error
	if errors.As(err, &sqErr) {
		code := sqliteCodeName(sqErr.Code())
		return &drivers.DBError{
			Detail: drivers.DBErrorDetail{
				Code:     code,
				Severity: "ERROR",
				Message:  redactor.Redact(sqErr.Error()),
			},
			Cause: err,
		}
	}
	return fmt.Errorf("%s", redactor.Redact(err.Error()))
}

func sqliteCodeName(code int) string {
	primary := code & 0xff
	switch primary {
	case 1:
		return "SQLITE_ERROR"
	case 3:
		return "SQLITE_PERM"
	case 4:
		return "SQLITE_ABORT"
	case 5:
		return "SQLITE_BUSY"
	case 6:
		return "SQLITE_LOCKED"
	case 8:
		return "SQLITE_READONLY"
	case 9:
		return "SQLITE_INTERRUPT"
	case 10:
		return "SQLITE_IOERR"
	case 11:
		return "SQLITE_CORRUPT"
	case 13:
		return "SQLITE_FULL"
	case 14:
		return "SQLITE_CANTOPEN"
	case 19:
		return "SQLITE_CONSTRAINT"
	case 20:
		return "SQLITE_MISMATCH"
	case 23:
		return "SQLITE_AUTH"
	case 26:
		return "SQLITE_NOTADB"
	default:
		return fmt.Sprintf("SQLITE_%d", code)
	}
}

func statementMayReturnRows(sqlStr string) bool {
	kw := leadingSQLKeyword(sqlStr)
	switch kw {
	case "SELECT", "PRAGMA", "EXPLAIN", "VALUES":
		return true
	case "WITH":
		// WITH ... SELECT returns rows; WITH ... INSERT/UPDATE/DELETE returns rows only with RETURNING.
		upper := stripCommentsAndStringsForCheck(sqlStr)
		if containsSQLWord(upper, "RETURNING") {
			return true
		}
		for _, mut := range []string{"INSERT", "UPDATE", "DELETE", "REPLACE"} {
			if containsSQLWord(upper, mut) {
				return false
			}
		}
		return true
	case "INSERT", "UPDATE", "DELETE", "REPLACE":
		upper := stripCommentsAndStringsForCheck(sqlStr)
		return containsSQLWord(upper, "RETURNING")
	default:
		return false
	}
}

func buildExecCommandTag(sqlStr string, affected int64) string {
	kw := leadingSQLKeyword(sqlStr)
	switch kw {
	case "INSERT", "UPDATE", "DELETE", "REPLACE":
		return fmt.Sprintf("%s %d", kw, affected)
	case "":
		return "OK"
	default:
		return kw
	}
}

func leadingSQLKeyword(sqlStr string) string {
	s := strings.TrimSpace(stripLeadingSQLComments(sqlStr))
	s = strings.TrimLeft(s, "(")
	s = strings.TrimSpace(s)
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {
			b.WriteByte(c)
		} else {
			break
		}
	}
	return strings.ToUpper(b.String())
}

func stripLeadingSQLComments(s string) string {
	i := 0
	n := len(s)
	for i < n {
		for i < n && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
			i++
		}
		if i+1 < n && s[i] == '-' && s[i+1] == '-' {
			i += 2
			for i < n && s[i] != '\n' {
				i++
			}
			continue
		}
		if i+1 < n && s[i] == '/' && s[i+1] == '*' {
			i += 2
			for i+1 < n && !(s[i] == '*' && s[i+1] == '/') {
				i++
			}
			if i+1 < n {
				i += 2
			}
			continue
		}
		break
	}
	return s[i:]
}

func stripCommentsAndStringsForCheck(s string) string {
	var b strings.Builder
	n := len(s)
	for i := 0; i < n; {
		c := s[i]
		if c == '-' && i+1 < n && s[i+1] == '-' {
			i += 2
			for i < n && s[i] != '\n' {
				i++
			}
			b.WriteByte(' ')
			continue
		}
		if c == '/' && i+1 < n && s[i+1] == '*' {
			i += 2
			for i+1 < n && !(s[i] == '*' && s[i+1] == '/') {
				i++
			}
			if i+1 < n {
				i += 2
			}
			b.WriteByte(' ')
			continue
		}
		if c == '\'' || c == '"' || c == '`' {
			q := c
			i++
			for i < n {
				if s[i] == q {
					i++
					if i < n && s[i] == q {
						i++
						continue
					}
					break
				}
				i++
			}
			b.WriteByte(' ')
			continue
		}
		if c >= 'a' && c <= 'z' {
			b.WriteByte(c - 'a' + 'A')
		} else {
			b.WriteByte(c)
		}
		i++
	}
	return b.String()
}

func containsSQLWord(upper, word string) bool {
	idx := 0
	for {
		pos := strings.Index(upper[idx:], word)
		if pos < 0 {
			return false
		}
		start := idx + pos
		end := start + len(word)
		leftOK := start == 0 || !isSQLIdentChar(upper[start-1])
		rightOK := end == len(upper) || !isSQLIdentChar(upper[end])
		if leftOK && rightOK {
			return true
		}
		idx = start + 1
	}
}

func isSQLIdentChar(c byte) bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
}
