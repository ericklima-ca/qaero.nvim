package app

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestAppSQLiteFullRPCFlow(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "rpc_test.sqlite")
	exportCSV := filepath.Join(dir, "out.csv")
	exportJSON := filepath.Join(dir, "out.json")

	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	errR, errW := io.Pipe()
	go func() { _, _ = io.Copy(io.Discard, errR) }()

	app := NewWithOptions(inR, outW, errW, Options{DataDir: filepath.Join(dir, "data")})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	doneCh := make(chan error, 1)
	go func() {
		doneCh <- app.Serve(ctx)
		_ = outW.Close()
		_ = errW.Close()
	}()

	reader := bufio.NewReader(outR)
	reqID := 0
	call := func(method string, params any) map[string]any {
		t.Helper()
		reqID++
		payload, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      reqID,
			"method":  method,
			"params":  params,
		})
		if err != nil {
			t.Fatalf("marshal %s: %v", method, err)
		}
		if _, err := inW.Write(append(payload, '\n')); err != nil {
			t.Fatalf("write %s: %v", method, err)
		}
		for {
			line, err := reader.ReadBytes('\n')
			if err != nil {
				t.Fatalf("read response for %s: %v", method, err)
			}
			var msg map[string]any
			if err := json.Unmarshal(line, &msg); err != nil {
				t.Fatalf("unmarshal response: %v", err)
			}
			if _, hasID := msg["id"]; !hasID {
				continue // skip async notifications
			}
			if errObj, hasErr := msg["error"]; hasErr && errObj != nil {
				t.Fatalf("RPC %s returned error: %v", method, errObj)
			}
			res, _ := msg["result"].(map[string]any)
			return res
		}
	}

	initRes := call("engine.initialize", map[string]any{
		"client_name": "test",
		"data_dir":    filepath.Join(dir, "data"),
		"history":     map[string]any{"enabled": true, "path": filepath.Join(dir, "history.db")},
	})
	drvs, _ := initRes["drivers"].([]any)
	foundSQLite := false
	for _, d := range drvs {
		if d == "sqlite" {
			foundSQLite = true
		}
	}
	if !foundSQLite {
		t.Fatalf("expected sqlite in engine.initialize drivers, got %v", drvs)
	}

	openRes := call("connection.open", map[string]any{
		"profile": map[string]any{
			"name":        "app_sq",
			"driver":      "sqlite",
			"path":        dbPath,
			"environment": "development",
		},
	})
	connID := openRes["connection_id"].(string)

	// Multi-statement create + insert + select
	qStart := call("query.start", map[string]any{
		"connection_id":    connID,
		"sql":              "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT); INSERT INTO notes VALUES (1, 'hello'), (2, 'world'); SELECT id, body FROM notes ORDER BY id;",
		"split_statements": true,
		"batch_size":       10,
	})
	qid := qStart["query_id"].(string)
	if int(qStart["total_statements"].(float64)) != 3 {
		t.Fatalf("expected 3 statements, got %v", qStart["total_statements"])
	}

	n1 := call("query.next", map[string]any{"query_id": qid, "advance": false})
	if n1["next_statement_available"] != true {
		t.Fatalf("expected statement 2 available after CREATE, got %v", n1)
	}
	n2 := call("query.next", map[string]any{"query_id": qid, "advance": true})
	if int(n2["rows_affected"].(float64)) != 2 {
		t.Fatalf("expected 2 rows affected on INSERT, got %v", n2)
	}
	n3 := call("query.next", map[string]any{"query_id": qid, "advance": true})
	rows, _ := n3["rows"].([]any)
	if len(rows) != 2 {
		t.Fatalf("expected 2 rows on SELECT, got %v", n3)
	}

	// Streaming CSV + JSON export from SQLite
	call("export.start", map[string]any{
		"mode":          "stream",
		"connection_id": connID,
		"sql":           "SELECT id, body FROM notes ORDER BY id",
		"format":        "csv",
		"destination":   "file",
		"file_path":     exportCSV,
	})
	call("export.start", map[string]any{
		"mode":          "stream",
		"connection_id": connID,
		"sql":           "SELECT id, body FROM notes ORDER BY id",
		"format":        "json",
		"destination":   "file",
		"file_path":     exportJSON,
	})

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if _, err1 := os.Stat(exportCSV); err1 == nil {
			if _, err2 := os.Stat(exportJSON); err2 == nil {
				b1, _ := os.ReadFile(exportCSV)
				b2, _ := os.ReadFile(exportJSON)
				if strings.Contains(string(b1), "2,world") && strings.Contains(string(b2), `"world"`) {
					break
				}
			}
		}
		time.Sleep(30 * time.Millisecond)
	}
	csvBytes, err := os.ReadFile(exportCSV)
	if err != nil || !strings.Contains(string(csvBytes), "1,hello") || !strings.Contains(string(csvBytes), "2,world") {
		t.Fatalf("unexpected SQLite streamed CSV: %q err=%v", string(csvBytes), err)
	}
	jsonBytes, err := os.ReadFile(exportJSON)
	if err != nil || !strings.Contains(string(jsonBytes), `"hello"`) {
		t.Fatalf("unexpected SQLite streamed JSON: %q err=%v", string(jsonBytes), err)
	}

	// EXPLAIN QUERY PLAN via RPC
	expRes := call("query.explain", map[string]any{
		"connection_id": connID,
		"sql":           "SELECT * FROM notes WHERE id = 1",
	})
	if !strings.Contains(strings.ToUpper(expRes["plan_text"].(string)), "NOTES") {
		t.Fatalf("unexpected SQLite explain result: %v", expRes)
	}

	call("connection.close", map[string]any{"connection_id": connID})
	call("engine.shutdown", map[string]any{})
	_ = inW.Close()

	if err := <-doneCh; err != nil {
		t.Fatalf("Serve returned error: %v", err)
	}
}
