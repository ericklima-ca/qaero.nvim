package transfer

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/values"
)

func TestExportLoadedFormats(t *testing.T) {
	mgr := NewManager(nil)
	boolTrue := true
	cols := []values.Column{
		{Name: "id", DataType: "int8", Kind: values.KindInteger},
		{Name: "name", DataType: "text", Kind: values.KindString},
		{Name: "price", DataType: "numeric", Kind: values.KindDecimal},
		{Name: "active", DataType: "bool", Kind: values.KindBoolean},
		{Name: "note", DataType: "text", Kind: values.KindString},
	}
	rows := [][]values.Cell{
		{
			{Text: "9223372036854775807", Kind: values.KindInteger},
			{Text: `Monitor, "27 inch"`, Kind: values.KindString},
			{Text: "1299.00", Kind: values.KindDecimal},
			{Text: "true", Kind: values.KindBoolean, Bool: &boolTrue},
			values.NullCell(),
		},
		{
			{Text: "7", Kind: values.KindInteger},
			{Text: "Pipe | Test", Kind: values.KindString},
			{Text: "49.50", Kind: values.KindDecimal},
			{Text: "false", Kind: values.KindBoolean},
			{Text: "", Kind: values.KindString},
		},
	}

	// CSV
	csvRes, err := mgr.ExportLoaded(ExportRequest{
		Mode: "loaded", Format: FormatCSV, Destination: "content", Columns: cols, Rows: rows,
	})
	if err != nil {
		t.Fatalf("CSV export: %v", err)
	}
	if !strings.Contains(csvRes.Content, `"Monitor, ""27 inch"""`) {
		t.Fatalf("unexpected CSV escaping: %s", csvRes.Content)
	}

	// JSON preserves exact bigint and decimal without float rounding + null vs empty string.
	jsonRes, err := mgr.ExportLoaded(ExportRequest{
		Mode: "loaded", Format: FormatJSON, Destination: "content", Columns: cols, Rows: rows, PrettyJSON: true,
	})
	if err != nil {
		t.Fatalf("JSON export: %v", err)
	}
	if !strings.Contains(jsonRes.Content, `"id":9223372036854775807`) {
		t.Fatalf("bigint precision lost in JSON export: %s", jsonRes.Content)
	}
	if !strings.Contains(jsonRes.Content, `"price":1299.00`) {
		t.Fatalf("decimal precision lost in JSON export: %s", jsonRes.Content)
	}
	if !strings.Contains(jsonRes.Content, `"note":null`) {
		t.Fatalf("NULL not emitted as JSON null: %s", jsonRes.Content)
	}
	var parsed []map[string]any
	if err := json.Unmarshal([]byte(jsonRes.Content), &parsed); err != nil || len(parsed) != 2 {
		t.Fatalf("invalid exported JSON: %v", err)
	}

	// Markdown escapes pipe characters.
	mdRes, err := mgr.ExportLoaded(ExportRequest{
		Mode: "loaded", Format: FormatMarkdown, Destination: "content", Columns: cols, Rows: rows,
	})
	if err != nil {
		t.Fatalf("Markdown export: %v", err)
	}
	if !strings.Contains(mdRes.Content, `Pipe \| Test`) || !strings.Contains(mdRes.Content, "| NULL |") {
		t.Fatalf("unexpected markdown export:\n%s", mdRes.Content)
	}

	// File export enforces 0600 permissions.
	outFile := filepath.Join(t.TempDir(), "out.csv")
	_, err = mgr.ExportLoaded(ExportRequest{
		Mode: "loaded", Format: FormatCSV, Destination: "file", FilePath: outFile, Columns: cols, Rows: rows,
	})
	if err != nil {
		t.Fatalf("file export: %v", err)
	}
	fi, err := os.Stat(outFile)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 file perms on export, got %v (err=%v)", fi.Mode().Perm(), err)
	}
}

type mockStream struct {
	cols  []values.Column
	total int
	sent  int
}

func (s *mockStream) Columns() []values.Column { return s.cols }
func (s *mockStream) CommandTag() string       { return "SELECT" }
func (s *mockStream) RowsAffected() int64      { return int64(s.sent) }
func (s *mockStream) Close() error             { return nil }
func (s *mockStream) NextBatch(ctx context.Context, batchSize int) ([][]values.Cell, bool, error) {
	if err := ctx.Err(); err != nil {
		return nil, false, err
	}
	out := make([][]values.Cell, 0, batchSize)
	for len(out) < batchSize && s.sent < s.total {
		s.sent++
		out = append(out, []values.Cell{{Text: "row", Kind: values.KindString}})
	}
	return out, s.sent < s.total, nil
}

type mockSession struct {
	total int
}

func (m *mockSession) ID() string                                                      { return "mock-1" }
func (m *mockSession) Profile() profiles.Profile                                       { return profiles.Profile{Name: "mock"} }
func (m *mockSession) Summary() profiles.Summary                                       { return profiles.Summary{Name: "mock"} }
func (m *mockSession) Capabilities() drivers.Capabilities                              { return drivers.Capabilities{StreamingExport: true} }
func (m *mockSession) Ping(context.Context) error                                      { return nil }
func (m *mockSession) Close() error                                                    { return nil }
func (m *mockSession) Explain(context.Context, string, bool, bool) (*drivers.ExplainResult, error) { return nil, nil }
func (m *mockSession) ListObjects(context.Context, string, string, string, bool) ([]drivers.ObjectNode, error) { return nil, nil }
func (m *mockSession) DescribeObject(context.Context, string, string, string) (*drivers.ObjectDetails, error) { return nil, nil }
func (m *mockSession) FindTables(context.Context, string, bool, int) ([]drivers.TableSummary, error) { return nil, nil }
func (m *mockSession) GenerateSQL(context.Context, string, string, string, string, int) (string, error) { return "", nil }
func (m *mockSession) QueryStream(context.Context, string, ...any) (drivers.ResultStream, error) {
	return &mockStream{
		cols:  []values.Column{{Name: "val", DataType: "text", Kind: values.KindString}},
		total: m.total,
	}, nil
}

func TestStreamExportCompletes(t *testing.T) {
	done := make(chan ExportResult, 1)
	mgr := NewManager(func(r ExportResult) {
		if r.State == "completed" || r.State == "error" || r.State == "canceled" {
			done <- r
		}
	})

	outFile := filepath.Join(t.TempDir(), "stream.json")
	res, err := mgr.StartStreamExport(context.Background(), &mockSession{total: 1200}, ExportRequest{
		Mode:        "stream",
		Format:      FormatJSON,
		Destination: "file",
		FilePath:    outFile,
		SQL:         "SELECT val FROM huge",
	})
	if err != nil || res.State != "running" {
		t.Fatalf("StartStreamExport = (%+v, %v)", res, err)
	}

	select {
	case final := <-done:
		if final.State != "completed" || final.RowsExported != 1200 {
			t.Fatalf("unexpected final stream export: %+v", final)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for stream export")
	}

	data, err := os.ReadFile(outFile)
	if err != nil {
		t.Fatalf("read exported file: %v", err)
	}
	var arr []map[string]any
	if err := json.Unmarshal(data, &arr); err != nil || len(arr) != 1200 {
		t.Fatalf("invalid streamed JSON array: len=%d err=%v", len(arr), err)
	}
}
