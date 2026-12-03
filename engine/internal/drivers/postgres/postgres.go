package postgres

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/values"
)

// Driver implements drivers.Driver for PostgreSQL using pgx/v5.
type Driver struct{}

// NewDriver constructs the PostgreSQL driver.
func NewDriver() *Driver {
	return &Driver{}
}

func (d *Driver) Name() string {
	return "postgres"
}

func (d *Driver) Capabilities() drivers.Capabilities {
	return drivers.Capabilities{
		ReadOnlyEnforcement:  true,
		Explain:              true,
		ExplainJSON:          true,
		Schemas:              true,
		Views:                true,
		MaterializedViews:    true,
		Functions:            true,
		Sequences:            true,
		Types:                true,
		Cancellation:         true,
		ParameterizedQueries: true,
		StreamingExport:      true,
	}
}

// Open connects to PostgreSQL using a bounded pgxpool and verifies connectivity.
func (d *Driver) Open(ctx context.Context, id string, profile profiles.Profile, opts drivers.OpenOptions) (drivers.Session, error) {
	redactor := opts.Redactor
	if redactor == nil {
		redactor = security.NewRedactor()
	}
	profile.ID = id
	cfg, summary, err := profile.BuildPGXPoolConfigWithKeychain(redactor, opts.Keychain)
	if err != nil {
		return nil, err
	}

	if opts.OnNotice != nil {
		onNotice := opts.OnNotice
		cfg.ConnConfig.OnNotice = func(_ *pgconn.PgConn, n *pgconn.Notice) {
			if n == nil {
				return
			}
			onNotice(drivers.NoticeEvent{
				ConnectionID: id,
				Severity:     n.Severity,
				Code:         n.Code,
				Message:      redactor.Redact(n.Message),
				Detail:       redactor.Redact(n.Detail),
				Hint:         redactor.Redact(n.Hint),
				Where:        redactor.Redact(n.Where),
				Timestamp:    time.Now().UTC().Format(time.RFC3339),
			})
		}
	}

	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("creating postgres pool: %s", redactor.Redact(err.Error()))
	}

	pingCtx, cancel := context.WithTimeout(ctx, cfg.ConnConfig.ConnectTimeout)
	defer cancel()

	var serverVersion, currentDB, currentUser string
	err = pool.QueryRow(pingCtx, `SELECT version(), current_database(), current_user`).Scan(&serverVersion, &currentDB, &currentUser)
	if err != nil {
		pool.Close()
		return nil, wrapPGError(err, "", redactor)
	}

	summary.Connected = true
	summary.ServerInfo = compactServerVersion(serverVersion)
	if currentDB != "" {
		summary.Database = currentDB
	}
	if currentUser != "" {
		summary.User = currentUser
	}

	sess := &Session{
		id:       id,
		profile:  profile,
		summary:  summary,
		pool:     pool,
		redactor: redactor,
		caps:     d.Capabilities(),
	}
	sess.connected.Store(true)
	return sess, nil
}

// Session wraps a pgxpool.Pool for a logical PostgreSQL connection profile.
type Session struct {
	id        string
	profile   profiles.Profile
	summary   profiles.Summary
	pool      *pgxpool.Pool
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
	if err := s.pool.Ping(ctx); err != nil {
		return wrapPGError(err, "", s.redactor)
	}
	return nil
}

func (s *Session) Close() error {
	s.closeOnce.Do(func() {
		s.connected.Store(false)
		s.pool.Close()
	})
	return nil
}

// QueryStream executes a query and returns a pull-based ResultStream.
// Canceling ctx cancels the running statement on PostgreSQL via pgx.
func (s *Session) QueryStream(ctx context.Context, sql string, args ...any) (drivers.ResultStream, error) {
	conn, err := s.pool.Acquire(ctx)
	if err != nil {
		return nil, wrapPGError(err, sql, s.redactor)
	}

	rows, err := conn.Query(ctx, sql, args...)
	if err != nil {
		conn.Release()
		return nil, wrapPGError(err, sql, s.redactor)
	}

	// Build column descriptors immediately from FieldDescriptions.
	fds := rows.FieldDescriptions()
	cols := make([]values.Column, len(fds))
	typeMap := conn.Conn().TypeMap()
	for i, fd := range fds {
		typeName := resolvePGTypeName(typeMap, fd.DataTypeOID)
		cols[i] = values.Column{
			Name:     fd.Name,
			DataType: typeName,
			TypeOID:  fd.DataTypeOID,
			Kind:     values.KindFromPGTypeName(typeName, fd.DataTypeOID),
		}
	}

	return &pgResultStream{
		conn:     conn,
		rows:     rows,
		columns:  cols,
		sql:      sql,
		redactor: s.redactor,
	}, nil
}

// Explain executes EXPLAIN (and optionally ANALYZE / FORMAT JSON) on sql.
func (s *Session) Explain(ctx context.Context, sql string, analyze bool, formatJSON bool) (*drivers.ExplainResult, error) {
	start := time.Now()
	opts := make([]string, 0, 2)
	if analyze {
		opts = append(opts, "ANALYZE")
	}
	if formatJSON {
		opts = append(opts, "FORMAT JSON")
	}
	var explainSQL string
	if len(opts) > 0 {
		explainSQL = fmt.Sprintf("EXPLAIN (%s) %s", strings.Join(opts, ", "), sql)
	} else {
		explainSQL = "EXPLAIN " + sql
	}

	rows, err := s.pool.Query(ctx, explainSQL)
	if err != nil {
		return nil, wrapPGError(err, explainSQL, s.redactor)
	}
	defer rows.Close()

	lines := make([]string, 0, 32)
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			return nil, wrapPGError(err, explainSQL, s.redactor)
		}
		lines = append(lines, line)
	}
	if err := rows.Err(); err != nil {
		return nil, wrapPGError(err, explainSQL, s.redactor)
	}

	elapsed := time.Since(start).Milliseconds()
	joined := strings.Join(lines, "\n")
	res := &drivers.ExplainResult{
		Format:    "text",
		PlanText:  joined,
		Analyzed:  analyze,
		ElapsedMS: elapsed,
	}
	if formatJSON {
		res.Format = "json"
		var parsed any
		if err := json.Unmarshal([]byte(joined), &parsed); err == nil {
			res.PlanJSON = parsed
		}
	}
	return res, nil
}

type pgResultStream struct {
	mu           sync.Mutex
	conn         *pgxpool.Conn
	rows         pgx.Rows
	columns      []values.Column
	sql          string
	redactor     *security.Redactor
	done         bool
	closed       bool
	commandTag   string
	rowsAffected int64
	pendingRow   []values.Cell
	hasPending   bool
}

func (rs *pgResultStream) Columns() []values.Column {
	return rs.columns
}

func (rs *pgResultStream) readOneLocked() ([]values.Cell, bool, error) {
	if !rs.rows.Next() {
		err := rs.rows.Err()
		rs.finishLocked()
		if err != nil {
			return nil, false, wrapPGError(err, rs.sql, rs.redactor)
		}
		return nil, false, nil
	}

	fds := rs.rows.FieldDescriptions()
	rawVals := rs.rows.RawValues()
	decodedVals, err := rs.rows.Values()
	if err != nil {
		rs.finishLocked()
		return nil, false, wrapPGError(err, rs.sql, rs.redactor)
	}

	row := make([]values.Cell, len(rs.columns))
	for i, col := range rs.columns {
		if i < len(rawVals) && rawVals[i] == nil {
			row[i] = values.NullCell()
			continue
		}
		// Preserve exact JSON/JSONB wire text directly from raw protocol bytes to avoid
		// Go map reordering or float64 precision loss on large integers inside JSON.
		if (col.TypeOID == pgtype.JSONOID || col.TypeOID == pgtype.JSONBOID) && i < len(rawVals) {
			raw := rawVals[i]
			if col.TypeOID == pgtype.JSONBOID && i < len(fds) && fds[i].Format == pgx.BinaryFormatCode && len(raw) > 0 && raw[0] == 1 {
				raw = raw[1:]
			}
			row[i] = values.Cell{
				Text: string(raw),
				Kind: values.KindJSON,
			}
			continue
		}
		var v any
		if i < len(decodedVals) {
			v = decodedVals[i]
		}
		row[i] = values.FromPGValue(v, col.TypeOID, col.DataType)
	}
	return row, true, nil
}

func (rs *pgResultStream) NextBatch(ctx context.Context, batchSize int) ([][]values.Cell, bool, error) {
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

	// Peek one row ahead so hasMore is exact (avoids false truncation/more flags on exact boundaries).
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

func (rs *pgResultStream) finishLocked() {
	if rs.done {
		return
	}
	rs.done = true
	if rs.rows != nil {
		rs.rows.Close()
		tag := rs.rows.CommandTag()
		rs.commandTag = tag.String()
		rs.rowsAffected = tag.RowsAffected()
	}
	if rs.conn != nil {
		rs.conn.Release()
		rs.conn = nil
	}
}

func (rs *pgResultStream) CommandTag() string {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	return rs.commandTag
}

func (rs *pgResultStream) RowsAffected() int64 {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	return rs.rowsAffected
}

func (rs *pgResultStream) Close() error {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if rs.closed {
		return nil
	}
	rs.closed = true
	rs.finishLocked()
	return nil
}

func resolvePGTypeName(tm *pgtype.Map, oid uint32) string {
	if tm != nil {
		if dt, ok := tm.TypeForOID(oid); ok && dt != nil && dt.Name != "" {
			return dt.Name
		}
	}
	switch oid {
	case pgtype.BoolOID:
		return "bool"
	case pgtype.ByteaOID:
		return "bytea"
	case pgtype.Int8OID:
		return "int8"
	case pgtype.Int2OID:
		return "int2"
	case pgtype.Int4OID:
		return "int4"
	case pgtype.TextOID:
		return "text"
	case pgtype.OIDOID:
		return "oid"
	case pgtype.JSONOID:
		return "json"
	case pgtype.Float4OID:
		return "float4"
	case pgtype.Float8OID:
		return "float8"
	case pgtype.VarcharOID:
		return "varchar"
	case pgtype.DateOID:
		return "date"
	case pgtype.TimeOID:
		return "time"
	case pgtype.TimestampOID:
		return "timestamp"
	case pgtype.TimestamptzOID:
		return "timestamptz"
	case pgtype.IntervalOID:
		return "interval"
	case pgtype.NumericOID:
		return "numeric"
	case pgtype.UUIDOID:
		return "uuid"
	case pgtype.JSONBOID:
		return "jsonb"
	default:
		return fmt.Sprintf("oid(%d)", oid)
	}
}

func wrapPGError(err error, sql string, redactor *security.Redactor) error {
	if err == nil {
		return nil
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		line, col := positionToLineCol(sql, int(pgErr.Position))
		detail := drivers.DBErrorDetail{
			Code:           pgErr.Code,
			Severity:       pgErr.Severity,
			Message:        redactor.Redact(pgErr.Message),
			Detail:         redactor.Redact(pgErr.Detail),
			Hint:           redactor.Redact(pgErr.Hint),
			Position:       pgErr.Position,
			Line:           line,
			Col:            col,
			Where:          redactor.Redact(pgErr.Where),
			SchemaName:     pgErr.SchemaName,
			TableName:      pgErr.TableName,
			ColumnName:     pgErr.ColumnName,
			ConstraintName: pgErr.ConstraintName,
		}
		return &drivers.DBError{Detail: detail, Cause: err}
	}
	return fmt.Errorf("%s", redactor.Redact(err.Error()))
}

// positionToLineCol converts PostgreSQL's 1-based character Position into 1-based line and col.
func positionToLineCol(sql string, pos int) (int, int) {
	if pos <= 0 || sql == "" {
		return 0, 0
	}
	line, col := 1, 1
	count := 0
	for _, r := range sql {
		count++
		if count == pos {
			return line, col
		}
		if r == '\n' {
			line++
			col = 1
		} else {
			col++
		}
	}
	return line, col
}

func compactServerVersion(v string) string {
	// e.g. "PostgreSQL 16.4 on aarch64-unknown-linux-musl..." -> "PostgreSQL 16.4"
	fields := strings.Fields(v)
	if len(fields) >= 2 {
		return fields[0] + " " + fields[1]
	}
	return strings.TrimSpace(v)
}
