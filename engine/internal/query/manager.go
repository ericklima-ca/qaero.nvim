package query

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/history"
	"qaero.nvim/engine/internal/sqlparse"
	"qaero.nvim/engine/internal/values"
)

// State represents the terminal or active lifecycle state of a query job.
type State string

const (
	StateRunning   State = "running"
	StateStreaming State = "streaming"
	StateCompleted State = "completed"
	StateCanceled  State = "canceled"
	StateError     State = "error"
	StateClosed    State = "closed"
)

// StateNotifier receives asynchronous lifecycle transitions.
type StateNotifier func(event StateEvent)

// StateEvent is emitted as a JSON-RPC notification ("query.state").
type StateEvent struct {
	QueryID         string                 `json:"query_id"`
	ConnectionID    string                 `json:"connection_id"`
	State           State                  `json:"state"`
	StatementIndex  int                    `json:"statement_index"`
	TotalStatements int                    `json:"total_statements"`
	ElapsedMS       int64                  `json:"elapsed_ms"`
	Error           string                 `json:"error,omitempty"`
	ErrorDetail     *drivers.DBErrorDetail `json:"error_detail,omitempty"`
}

// StartRequest specifies parameters for starting an asynchronous query.
type StartRequest struct {
	ConnectionID    string `json:"connection_id"`
	SQL             string `json:"sql"`
	Args            []any  `json:"args,omitempty"`
	TimeoutMS       int    `json:"timeout_ms,omitempty"`
	BatchSize       int    `json:"batch_size,omitempty"`
	MaxRows         int    `json:"max_rows,omitempty"`
	SplitStatements bool   `json:"split_statements,omitempty"`
	AllowUncertain  bool   `json:"allow_uncertain,omitempty"`
	RecordHistory   *bool  `json:"record_history,omitempty"`
}

// StartResponse is returned immediately by Start.
type StartResponse struct {
	QueryID         string `json:"query_id"`
	ConnectionID    string `json:"connection_id"`
	State           State  `json:"state"`
	StatementIndex  int    `json:"statement_index"`
	TotalStatements int    `json:"total_statements"`
}

// NextRequest requests the next batch of rows (or advances to the next statement).
type NextRequest struct {
	QueryID   string `json:"query_id"`
	BatchSize int    `json:"batch_size,omitempty"`
	Advance   bool   `json:"advance,omitempty"`
}

// NextResponse contains a pull-based batch of typed cells and statement lifecycle info.
type NextResponse struct {
	QueryID                string                 `json:"query_id"`
	State                  State                  `json:"state"`
	StatementIndex         int                    `json:"statement_index"`
	TotalStatements        int                    `json:"total_statements"`
	StatementSQL           string                 `json:"statement_sql,omitempty"`
	Columns                []values.Column        `json:"columns"`
	Rows                   [][]values.Cell        `json:"rows"`
	HasMore                bool                   `json:"has_more"`
	Truncated              bool                   `json:"truncated"`
	StatementDone          bool                   `json:"statement_done"`
	NextStatementAvailable bool                   `json:"next_statement_available"`
	TotalFetched           int                    `json:"total_fetched"`
	CommandTag             string                 `json:"command_tag,omitempty"`
	RowsAffected           int64                  `json:"rows_affected"`
	ElapsedMS              int64                  `json:"elapsed_ms"`
	Error                  string                 `json:"error,omitempty"`
	ErrorDetail            *drivers.DBErrorDetail `json:"error_detail,omitempty"`
}

type stmtRunner struct {
	sql          string
	startedAt    time.Time
	opened       chan struct{}
	stream       drivers.ResultStream
	openErr      error
	totalFetched int
	done         bool
	truncated    bool
	commandTag   string
	rowsAffected int64
	elapsedMS    int64
}

type job struct {
	mu              sync.Mutex
	id              string
	connID          string
	session         drivers.Session
	statements      []string
	args            []any
	batchSize       int
	maxRows         int
	recordHistory   bool
	startedAt       time.Time
	ctx             context.Context
	cancel          context.CancelFunc
	state           State
	currentIdx      int
	currentStmt     *stmtRunner
	lastErr         string
	lastErrDetail   *drivers.DBErrorDetail
	historyRecorded bool
}

// Manager tracks active asynchronous queries, bounded concurrency, cancellation, and cleanup.
type Manager struct {
	mu        sync.RWMutex
	jobs      map[string]*job
	seq       atomic.Uint64
	maxActive int
	history   *history.Store
	notify    StateNotifier
}

// NewManager creates a query manager.
func NewManager(maxActive int, hist *history.Store, notify StateNotifier) *Manager {
	if maxActive <= 0 {
		maxActive = 16
	}
	return &Manager{
		jobs:      make(map[string]*job),
		maxActive: maxActive,
		history:   hist,
		notify:    notify,
	}
}

// SetHistory updates the history store used by the query manager safely.
func (m *Manager) SetHistory(hist *history.Store) {
	m.mu.Lock()
	m.history = hist
	m.mu.Unlock()
}

func (m *Manager) getHistory() *history.Store {
	m.mu.RLock()
	h := m.history
	m.mu.RUnlock()
	return h
}

func (m *Manager) emit(ev StateEvent) {
	if m.notify != nil {
		m.notify(ev)
	}
}

// Start launches a query asynchronously and returns its query_id immediately.
func (m *Manager) Start(parentCtx context.Context, sess drivers.Session, req StartRequest) (*StartResponse, error) {
	rawSQL := strings.TrimSpace(req.SQL)
	if rawSQL == "" {
		return nil, fmt.Errorf("sql cannot be empty")
	}

	var stmts []string
	if req.SplitStatements && len(req.Args) == 0 {
		splitRes := sqlparse.Split(rawSQL)
		if splitRes.Uncertain && !req.AllowUncertain {
			return nil, fmt.Errorf("could not confidently determine statement boundaries (%s); select the SQL explicitly to execute", splitRes.Reason)
		}
		if splitRes.Uncertain || len(splitRes.Statements) == 0 {
			stmts = []string{rawSQL}
		} else {
			stmts = make([]string, len(splitRes.Statements))
			for i, st := range splitRes.Statements {
				stmts[i] = st.SQL
			}
		}
	} else {
		stmts = []string{rawSQL}
	}

	m.mu.Lock()
	activeCount := 0
	for _, j := range m.jobs {
		j.mu.Lock()
		if j.state == StateRunning || j.state == StateStreaming {
			activeCount++
		}
		j.mu.Unlock()
	}
	if activeCount >= m.maxActive {
		m.mu.Unlock()
		return nil, fmt.Errorf("too many active queries (limit %d); cancel or close existing queries first", m.maxActive)
	}

	id := fmt.Sprintf("q-%d", m.seq.Add(1))
	batchSize := req.BatchSize
	if batchSize <= 0 {
		batchSize = 100
	}
	maxRows := req.MaxRows
	if maxRows <= 0 {
		maxRows = 10000
	}
	timeoutMS := req.TimeoutMS
	if timeoutMS <= 0 {
		timeoutMS = sess.Profile().TimeoutMS
	}
	if timeoutMS <= 0 {
		timeoutMS = 30000
	}

	var qctx context.Context
	var cancel context.CancelFunc
	if timeoutMS > 0 {
		qctx, cancel = context.WithTimeout(parentCtx, time.Duration(timeoutMS)*time.Millisecond)
	} else {
		qctx, cancel = context.WithCancel(parentCtx)
	}

	recHist := sess.Profile().HistoryEnabled()
	if req.RecordHistory != nil {
		recHist = recHist && *req.RecordHistory
	}

	j := &job{
		id:            id,
		connID:        sess.ID(),
		session:       sess,
		statements:    stmts,
		args:          req.Args,
		batchSize:     batchSize,
		maxRows:       maxRows,
		recordHistory: recHist,
		startedAt:     time.Now(),
		ctx:           qctx,
		cancel:        cancel,
		state:         StateRunning,
		currentIdx:    0,
	}
	m.jobs[id] = j
	m.mu.Unlock()

	j.startStatementAsync(0, m)

	m.emit(StateEvent{
		QueryID:         id,
		ConnectionID:    sess.ID(),
		State:           StateRunning,
		StatementIndex:  0,
		TotalStatements: len(stmts),
		ElapsedMS:       0,
	})

	return &StartResponse{
		QueryID:         id,
		ConnectionID:    sess.ID(),
		State:           StateRunning,
		StatementIndex:  0,
		TotalStatements: len(stmts),
	}, nil
}

func (j *job) startStatementAsync(idx int, m *Manager) {
	sr := &stmtRunner{
		sql:       j.statements[idx],
		startedAt: time.Now(),
		opened:    make(chan struct{}),
	}

	j.mu.Lock()
	j.currentIdx = idx
	j.currentStmt = sr
	j.state = StateRunning
	j.mu.Unlock()

	var args []any
	if idx == 0 && len(j.statements) == 1 {
		args = j.args
	}

	go func() {
		defer close(sr.opened)
		stream, err := j.session.QueryStream(j.ctx, sr.sql, args...)
		elapsed := time.Since(sr.startedAt).Milliseconds()

		j.mu.Lock()
		sr.elapsedMS = elapsed
		if err != nil {
			sr.openErr = err
			sr.done = true
			if isCancelErr(err, j.ctx) {
				j.state = StateCanceled
				j.lastErr = "query canceled"
			} else {
				j.state = StateError
				j.lastErr = err.Error()
				var dbe *drivers.DBError
				if errors.As(err, &dbe) {
					d := dbe.Detail
					j.lastErrDetail = &d
				}
			}
			ev := StateEvent{
				QueryID:         j.id,
				ConnectionID:    j.connID,
				State:           j.state,
				StatementIndex:  idx,
				TotalStatements: len(j.statements),
				ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
				Error:           j.lastErr,
				ErrorDetail:     j.lastErrDetail,
			}
			j.recordHistoryLocked(m, string(j.state), 0, j.lastErr)
			j.mu.Unlock()
			m.emit(ev)
			return
		}

		if j.state == StateCanceled || j.state == StateClosed {
			sr.done = true
			sr.openErr = context.Canceled
			j.mu.Unlock()
			_ = stream.Close()
			return
		}

		sr.stream = stream
		if j.state == StateRunning {
			j.state = StateStreaming
		}
		ev := StateEvent{
			QueryID:         j.id,
			ConnectionID:    j.connID,
			State:           j.state,
			StatementIndex:  idx,
			TotalStatements: len(j.statements),
			ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
		}
		j.mu.Unlock()
		m.emit(ev)
	}()
}

// Next pulls the next bounded batch of rows from the current statement, or advances to the next statement.
func (m *Manager) Next(ctx context.Context, req NextRequest) (*NextResponse, error) {
	j, err := m.getJob(req.QueryID)
	if err != nil {
		return nil, err
	}

	j.mu.Lock()
	if j.state == StateClosed {
		j.mu.Unlock()
		return nil, fmt.Errorf("query %q is closed", req.QueryID)
	}

	if req.Advance {
		if j.currentStmt != nil && j.currentStmt.stream != nil {
			_ = j.currentStmt.stream.Close()
		}
		nextIdx := j.currentIdx + 1
		if nextIdx >= len(j.statements) {
			j.state = StateCompleted
			resp := &NextResponse{
				QueryID:         j.id,
				State:           j.state,
				StatementIndex:  j.currentIdx,
				TotalStatements: len(j.statements),
				Columns:         []values.Column{},
				Rows:            [][]values.Cell{},
				StatementDone:   true,
				ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
			}
			j.mu.Unlock()
			return resp, nil
		}
		j.mu.Unlock()
		j.startStatementAsync(nextIdx, m)
		j.mu.Lock()
	}

	sr := j.currentStmt
	stmtIdx := j.currentIdx
	totalStmts := len(j.statements)
	batchSize := req.BatchSize
	if batchSize <= 0 {
		batchSize = j.batchSize
	}
	maxRows := j.maxRows
	j.mu.Unlock()

	if sr == nil {
		return nil, fmt.Errorf("query %q has no active statement", req.QueryID)
	}

	// Wait for statement execution to open its stream (or fail/cancel).
	select {
	case <-sr.opened:
	case <-ctx.Done():
		return nil, ctx.Err()
	}

	j.mu.Lock()
	if sr.openErr != nil {
		resp := &NextResponse{
			QueryID:         j.id,
			State:           j.state,
			StatementIndex:  stmtIdx,
			TotalStatements: totalStmts,
			StatementSQL:    sr.sql,
			Columns:         []values.Column{},
			Rows:            [][]values.Cell{},
			StatementDone:   true,
			ElapsedMS:       sr.elapsedMS,
			Error:           j.lastErr,
			ErrorDetail:     j.lastErrDetail,
		}
		j.mu.Unlock()
		return resp, nil
	}

	if sr.done {
		hasNextStmt := stmtIdx+1 < totalStmts
		resp := &NextResponse{
			QueryID:                j.id,
			State:                  j.state,
			StatementIndex:         stmtIdx,
			TotalStatements:        totalStmts,
			StatementSQL:           sr.sql,
			Columns:                safeCols(sr.stream),
			Rows:                   [][]values.Cell{},
			HasMore:                false,
			Truncated:              sr.truncated,
			StatementDone:          true,
			NextStatementAvailable: hasNextStmt,
			TotalFetched:           sr.totalFetched,
			CommandTag:             sr.commandTag,
			RowsAffected:           sr.rowsAffected,
			ElapsedMS:              sr.elapsedMS,
		}
		j.mu.Unlock()
		return resp, nil
	}

	remaining := maxRows - sr.totalFetched
	fetchN := batchSize
	if remaining <= 0 {
		fetchN = 0
	} else if fetchN > remaining {
		fetchN = remaining
	}
	stream := sr.stream
	cols := safeCols(stream)
	j.mu.Unlock()

	var rows [][]values.Cell
	var hasMore bool
	var batchErr error
	if fetchN > 0 {
		rows, hasMore, batchErr = stream.NextBatch(j.ctx, fetchN)
	} else {
		rows = [][]values.Cell{}
		hasMore = true
	}

	j.mu.Lock()
	defer j.mu.Unlock()

	if rows == nil {
		rows = [][]values.Cell{}
	}
	sr.totalFetched += len(rows)
	sr.elapsedMS = time.Since(sr.startedAt).Milliseconds()

	if batchErr != nil {
		_ = stream.Close()
		sr.done = true
		if isCancelErr(batchErr, j.ctx) {
			j.state = StateCanceled
			j.lastErr = "query canceled"
		} else {
			j.state = StateError
			j.lastErr = batchErr.Error()
			var dbe *drivers.DBError
			if errors.As(batchErr, &dbe) {
				d := dbe.Detail
				j.lastErrDetail = &d
			}
		}
		j.recordHistoryLocked(m, string(j.state), int64(sr.totalFetched), j.lastErr)
		ev := StateEvent{
			QueryID:         j.id,
			ConnectionID:    j.connID,
			State:           j.state,
			StatementIndex:  stmtIdx,
			TotalStatements: totalStmts,
			ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
			Error:           j.lastErr,
			ErrorDetail:     j.lastErrDetail,
		}
		go m.emit(ev)
		return &NextResponse{
			QueryID:         j.id,
			State:           j.state,
			StatementIndex:  stmtIdx,
			TotalStatements: totalStmts,
			StatementSQL:    sr.sql,
			Columns:         cols,
			Rows:            rows,
			StatementDone:   true,
			TotalFetched:    sr.totalFetched,
			ElapsedMS:       sr.elapsedMS,
			Error:           j.lastErr,
			ErrorDetail:     j.lastErrDetail,
		}, nil
	}

	if hasMore && sr.totalFetched >= maxRows {
		// Reached display limit: explicitly mark truncated and close this statement stream.
		sr.truncated = true
		sr.done = true
		hasMore = false
		_ = stream.Close()
		sr.commandTag = stream.CommandTag()
		sr.rowsAffected = stream.RowsAffected()
	} else if !hasMore {
		sr.done = true
		sr.commandTag = stream.CommandTag()
		sr.rowsAffected = stream.RowsAffected()
	}

	hasNextStmt := sr.done && (stmtIdx+1 < totalStmts)
	if sr.done && !hasNextStmt {
		j.state = StateCompleted
		rowsCount := sr.rowsAffected
		if rowsCount == 0 && sr.totalFetched > 0 {
			rowsCount = int64(sr.totalFetched)
		}
		j.recordHistoryLocked(m, "ok", rowsCount, "")
		ev := StateEvent{
			QueryID:         j.id,
			ConnectionID:    j.connID,
			State:           StateCompleted,
			StatementIndex:  stmtIdx,
			TotalStatements: totalStmts,
			ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
		}
		go m.emit(ev)
	}

	return &NextResponse{
		QueryID:                j.id,
		State:                  j.state,
		StatementIndex:         stmtIdx,
		TotalStatements:        totalStmts,
		StatementSQL:           sr.sql,
		Columns:                cols,
		Rows:                   rows,
		HasMore:                hasMore,
		Truncated:              sr.truncated,
		StatementDone:          sr.done,
		NextStatementAvailable: hasNextStmt,
		TotalFetched:           sr.totalFetched,
		CommandTag:             sr.commandTag,
		RowsAffected:           sr.rowsAffected,
		ElapsedMS:              sr.elapsedMS,
	}, nil
}

// Cancel requests cancellation of an active query (or all queries on a connection when queryID == "").
func (m *Manager) Cancel(queryID string) (State, error) {
	j, err := m.getJob(queryID)
	if err != nil {
		return "", err
	}
	j.mu.Lock()
	if j.state == StateCompleted || j.state == StateError || j.state == StateClosed {
		st := j.state
		j.mu.Unlock()
		return st, nil
	}
	j.state = StateCanceled
	j.lastErr = "query canceled"
	cancel := j.cancel
	var stream drivers.ResultStream
	if j.currentStmt != nil {
		stream = j.currentStmt.stream
	}
	j.recordHistoryLocked(m, "canceled", 0, "query canceled")
	ev := StateEvent{
		QueryID:         j.id,
		ConnectionID:    j.connID,
		State:           StateCanceled,
		StatementIndex:  j.currentIdx,
		TotalStatements: len(j.statements),
		ElapsedMS:       time.Since(j.startedAt).Milliseconds(),
		Error:           "query canceled",
	}
	j.mu.Unlock()

	cancel()
	if stream != nil {
		_ = stream.Close()
	}
	m.emit(ev)
	return StateCanceled, nil
}

// Close releases all resources held by a query stream and removes it from tracking.
func (m *Manager) Close(queryID string) error {
	m.mu.Lock()
	j, ok := m.jobs[queryID]
	if ok {
		delete(m.jobs, queryID)
	}
	m.mu.Unlock()
	if !ok {
		return nil
	}
	j.closeInternal()
	return nil
}

// CloseByConnection cancels and closes all queries belonging to connID.
func (m *Manager) CloseByConnection(connID string) {
	m.mu.Lock()
	toClose := make([]*job, 0)
	for id, j := range m.jobs {
		if j.connID == connID {
			toClose = append(toClose, j)
			delete(m.jobs, id)
		}
	}
	m.mu.Unlock()
	for _, j := range toClose {
		j.closeInternal()
	}
}

// CloseAll cancels and closes every tracked query (called on engine shutdown).
func (m *Manager) CloseAll() {
	m.mu.Lock()
	toClose := make([]*job, 0, len(m.jobs))
	for id, j := range m.jobs {
		toClose = append(toClose, j)
		delete(m.jobs, id)
	}
	m.mu.Unlock()
	for _, j := range toClose {
		j.closeInternal()
	}
}

func (j *job) closeInternal() {
	j.mu.Lock()
	cancel := j.cancel
	var stream drivers.ResultStream
	if j.currentStmt != nil {
		stream = j.currentStmt.stream
	}
	j.state = StateClosed
	j.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if stream != nil {
		_ = stream.Close()
	}
}

func (j *job) recordHistoryLocked(m *Manager, status string, rowsAffected int64, errSummary string) {
	hist := m.getHistory()
	if j.historyRecorded || !j.recordHistory || hist == nil || !hist.Enabled() {
		return
	}
	j.historyRecorded = true
	sum := j.session.Summary()
	fullSQL := strings.Join(j.statements, ";\n")
	dur := time.Since(j.startedAt).Milliseconds()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_, _ = hist.Record(ctx, history.Entry{
			ProfileName:  sum.Name,
			Environment:  sum.Environment,
			DatabaseName: sum.Database,
			SQL:          fullSQL,
			DurationMS:   dur,
			Status:       status,
			RowsAffected: rowsAffected,
			ErrorSummary: errSummary,
		})
	}()
}

func (m *Manager) getJob(queryID string) (*job, error) {
	m.mu.RLock()
	j, ok := m.jobs[queryID]
	m.mu.RUnlock()
	if !ok {
		return nil, fmt.Errorf("query %q not found", queryID)
	}
	return j, nil
}

func safeCols(s drivers.ResultStream) []values.Column {
	if s == nil {
		return []values.Column{}
	}
	c := s.Columns()
	if c == nil {
		return []values.Column{}
	}
	return c
}

func isCancelErr(err error, ctx context.Context) bool {
	if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
		return true
	}
	var dbe *drivers.DBError
	if errors.As(err, &dbe) && (dbe.Detail.Code == "57014" || dbe.Detail.Code == "SQLITE_INTERRUPT") { // PG query_canceled or SQLite interrupt
		return true
	}
	return false
}
