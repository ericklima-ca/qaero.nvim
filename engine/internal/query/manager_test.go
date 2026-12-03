package query

import (
	"context"
	"sync"
	"testing"
	"time"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/values"
)

type fakeStream struct {
	cols  []values.Column
	rows  [][]values.Cell
	pos   int
	delay time.Duration
}

func (f *fakeStream) Columns() []values.Column { return f.cols }
func (f *fakeStream) CommandTag() string       { return "SELECT" }
func (f *fakeStream) RowsAffected() int64      { return int64(len(f.rows)) }
func (f *fakeStream) Close() error             { return nil }
func (f *fakeStream) NextBatch(ctx context.Context, batchSize int) ([][]values.Cell, bool, error) {
	if f.delay > 0 {
		select {
		case <-time.After(f.delay):
		case <-ctx.Done():
			return nil, false, ctx.Err()
		}
	}
	if f.pos >= len(f.rows) {
		return nil, false, nil
	}
	end := f.pos + batchSize
	if end > len(f.rows) {
		end = len(f.rows)
	}
	out := f.rows[f.pos:end]
	f.pos = end
	return out, f.pos < len(f.rows), nil
}

type fakeSession struct {
	openDelay time.Duration
	mu        sync.Mutex
	calls     []string
}

func (f *fakeSession) ID() string                                                      { return "fake-1" }
func (f *fakeSession) Profile() profiles.Profile                                       { return profiles.Profile{Name: "fake"} }
func (f *fakeSession) Summary() profiles.Summary                                       { return profiles.Summary{Name: "fake"} }
func (f *fakeSession) Capabilities() drivers.Capabilities                              { return drivers.Capabilities{Cancellation: true} }
func (f *fakeSession) Ping(context.Context) error                                      { return nil }
func (f *fakeSession) Close() error                                                    { return nil }
func (f *fakeSession) Explain(context.Context, string, bool, bool) (*drivers.ExplainResult, error) { return nil, nil }
func (f *fakeSession) ListObjects(context.Context, string, string, string, bool) ([]drivers.ObjectNode, error) { return nil, nil }
func (f *fakeSession) DescribeObject(context.Context, string, string, string) (*drivers.ObjectDetails, error) { return nil, nil }
func (f *fakeSession) FindTables(context.Context, string, bool, int) ([]drivers.TableSummary, error) { return nil, nil }
func (f *fakeSession) GenerateSQL(context.Context, string, string, string, string, int) (string, error) { return "", nil }
func (f *fakeSession) QueryStream(ctx context.Context, sql string, _ ...any) (drivers.ResultStream, error) {
	f.mu.Lock()
	f.calls = append(f.calls, sql)
	f.mu.Unlock()
	if f.openDelay > 0 {
		select {
		case <-time.After(f.openDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return &fakeStream{
		cols: []values.Column{{Name: "sql", DataType: "text", Kind: values.KindString}},
		rows: [][]values.Cell{
			{{Text: sql + ":1", Kind: values.KindString}},
			{{Text: sql + ":2", Kind: values.KindString}},
			{{Text: sql + ":3", Kind: values.KindString}},
		},
	}, nil
}

func TestManagerMultiStatementTruncationAndCancel(t *testing.T) {
	mgr := NewManager(8, nil, nil)
	defer mgr.CloseAll()

	sess := &fakeSession{}

	// 1. Multi-statement preserves all result sets and flags max_rows truncation.
	start, err := mgr.Start(context.Background(), sess, StartRequest{
		ConnectionID:    sess.ID(),
		SQL:             "SELECT 1; SELECT 2;",
		SplitStatements: true,
		BatchSize:       2,
		MaxRows:         2,
	})
	if err != nil || start.TotalStatements != 2 {
		t.Fatalf("Start = (%+v, %v)", start, err)
	}

	r1, err := mgr.Next(context.Background(), NextRequest{QueryID: start.QueryID, BatchSize: 2})
	if err != nil {
		t.Fatalf("Next stmt 0: %v", err)
	}
	if len(r1.Rows) != 2 || !r1.Truncated || !r1.NextStatementAvailable {
		t.Fatalf("expected truncated stmt 0 with next statement available, got %+v", r1)
	}

	r2, err := mgr.Next(context.Background(), NextRequest{QueryID: start.QueryID, BatchSize: 2, Advance: true})
	if err != nil {
		t.Fatalf("Next stmt 1: %v", err)
	}
	if r2.StatementIndex != 1 || len(r2.Rows) != 2 || r2.NextStatementAvailable || r2.State != StateCompleted {
		t.Fatalf("unexpected stmt 1 result: %+v", r2)
	}

	// 2. Uncertain statement boundaries rejected unless allow_uncertain=true.
	if _, err := mgr.Start(context.Background(), sess, StartRequest{
		ConnectionID:    sess.ID(),
		SQL:             "SELECT 'unterminated",
		SplitStatements: true,
		AllowUncertain:  false,
	}); err == nil {
		t.Fatal("expected error for uncertain statement boundaries")
	}

	// 3. Cancellation terminates slow query promptly.
	slowSess := &fakeSession{openDelay: 5 * time.Second}
	slowStart, err := mgr.Start(context.Background(), slowSess, StartRequest{
		ConnectionID: slowSess.ID(),
		SQL:          "SELECT pg_sleep(5)",
	})
	if err != nil {
		t.Fatalf("slow start: %v", err)
	}
	time.Sleep(25 * time.Millisecond)
	st, err := mgr.Cancel(slowStart.QueryID)
	if err != nil || st != StateCanceled {
		t.Fatalf("Cancel = (%v, %v)", st, err)
	}
	nres, err := mgr.Next(context.Background(), NextRequest{QueryID: slowStart.QueryID})
	if err != nil || nres.State != StateCanceled {
		t.Fatalf("expected canceled NextResponse, got (%+v, %v)", nres, err)
	}
}
