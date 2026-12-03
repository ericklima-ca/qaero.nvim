//go:build integration

package app

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"qaero.nvim/engine/internal/rpc"
)

type rpcHarness struct {
	t      *testing.T
	inW    *io.PipeWriter
	reader *bufio.Reader
	stderr *bytes.Buffer
	done   chan error
	nextID int
}

func startHarness(t *testing.T) *rpcHarness {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	var errBuf bytes.Buffer

	engine := New(inR, outW, &errBuf)
	done := make(chan error, 1)
	go func() {
		done <- engine.Serve(context.Background())
		_ = outW.Close()
	}()

	return &rpcHarness{
		t:      t,
		inW:    inW,
		reader: bufio.NewReaderSize(outR, 128*1024),
		stderr: &errBuf,
		done:   done,
	}
}

func (h *rpcHarness) call(method string, params any) (map[string]any, *rpc.ErrorObj) {
	h.t.Helper()
	h.nextID++
	id := h.nextID
	reqBytes, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	if err != nil {
		h.t.Fatalf("marshal request %s: %v", method, err)
	}
	if _, err := h.inW.Write(append(reqBytes, '\n')); err != nil {
		h.t.Fatalf("write request %s: %v", method, err)
	}

	for {
		line, err := h.reader.ReadBytes('\n')
		if err != nil {
			h.t.Fatalf("read response for %s: %v (stderr=%s)", method, err, h.stderr.String())
		}
		var env map[string]json.RawMessage
		if err := json.Unmarshal(line, &env); err != nil {
			h.t.Fatalf("decode line %q: %v", string(line), err)
		}
		// Skip server notifications while waiting for our response ID.
		if _, hasID := env["id"]; !hasID {
			continue
		}
		var resp rpc.Response
		if err := json.Unmarshal(line, &resp); err != nil {
			h.t.Fatalf("decode response: %v", err)
		}
		if resp.Error != nil {
			return nil, resp.Error
		}
		if resp.Result == nil {
			return map[string]any{}, nil
		}
		b, _ := json.Marshal(resp.Result)
		var out map[string]any
		_ = json.Unmarshal(b, &out)
		return out, nil
	}
}

func (h *rpcHarness) close() {
	_, _ = h.call("engine.shutdown", map[string]any{})
	_ = h.inW.Close()
	select {
	case err := <-h.done:
		if err != nil {
			h.t.Errorf("engine exit error: %v", err)
		}
	case <-time.After(5 * time.Second):
		h.t.Error("engine did not exit cleanly")
	}
}

func TestPostgreSQLFullWorkflowIntegration(t *testing.T) {
	pgURL := os.Getenv("QAERO_TEST_PG_URL")
	if pgURL == "" {
		t.Skip("QAERO_TEST_PG_URL not set; skipping PostgreSQL integration tests")
	}

	h := startHarness(t)
	defer h.close()

	histPath := filepath.Join(t.TempDir(), "history.db")
	initRes, rerr := h.call("engine.initialize", map[string]any{
		"client_name":      "integration-test",
		"protocol_version": "1.0",
		"history": map[string]any{
			"enabled":     true,
			"path":        histPath,
			"max_entries": 100,
			"retain_days": 7,
		},
	})
	if rerr != nil {
		t.Fatalf("engine.initialize failed: %v", rerr)
	}
	if initRes["protocol_version"] != "1.0" {
		t.Fatalf("unexpected protocol_version: %v", initRes["protocol_version"])
	}

	// 1. Test connection & open dev connection
	t.Setenv("QAERO_INT_URL", pgURL)
	testRes, rerr := h.call("connection.test", map[string]any{
		"profile": map[string]any{
			"name":   "dev",
			"driver": "postgres",
			"url":    map[string]any{"env": "QAERO_INT_URL"},
		},
	})
	if rerr != nil || testRes["ok"] != true {
		t.Fatalf("connection.test failed: res=%v err=%v", testRes, rerr)
	}

	openRes, rerr := h.call("connection.open", map[string]any{
		"profile": map[string]any{
			"name":        "dev",
			"driver":      "postgres",
			"url":         map[string]any{"env": "QAERO_INT_URL"},
			"environment": "development",
		},
	})
	if rerr != nil {
		t.Fatalf("connection.open dev failed: %v", rerr)
	}
	devConnID := openRes["connection_id"].(string)

	// 2. Open readonly production profile (with history disabled)
	roRes, rerr := h.call("connection.open", map[string]any{
		"profile": map[string]any{
			"name":        "prod_ro",
			"driver":      "postgres",
			"url":         map[string]any{"env": "QAERO_INT_URL"},
			"environment": "production",
			"readonly":    true,
			"history":     false,
		},
	})
	if rerr != nil {
		t.Fatalf("connection.open prod_ro failed: %v", rerr)
	}
	roConnID := roRes["connection_id"].(string)

	// 3. Seed realistic schema objects on dev
	seedSQL := `
DROP VIEW IF EXISTS public.qaero_active_products;
DROP TABLE IF EXISTS public.qaero_products;
CREATE TABLE public.qaero_products (
  id BIGSERIAL PRIMARY KEY,
  sku TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  price NUMERIC(10, 2) NOT NULL,
  active BOOLEAN NOT NULL DEFAULT true,
  meta JSONB,
  note TEXT
);
INSERT INTO public.qaero_products (id, sku, name, price, active, meta, note) VALUES
  (9007199254740993, 'SKU-1', 'Monitor', 1299.00, true, '{"size":27,"panel":"IPS"}'::jsonb, NULL),
  (7, 'SKU-2', 'Keyboard', 349.50, true, '{"switches":"tactile"}'::jsonb, ''),
  (21, 'SKU-3', 'Headphones', 299.00, false, NULL, 'discounted');
CREATE VIEW public.qaero_active_products AS
  SELECT id, sku, name, price FROM public.qaero_products WHERE active = true;
`
	startSeed, rerr := h.call("query.start", map[string]any{
		"connection_id":    devConnID,
		"sql":              seedSQL,
		"split_statements": true,
	})
	if rerr != nil {
		t.Fatalf("seed start failed: %v", rerr)
	}
	seedQID := startSeed["query_id"].(string)
	adv := false
	for {
		nres, nerr := h.call("query.next", map[string]any{
			"query_id": seedQID,
			"advance":  adv,
		})
		if nerr != nil {
			t.Fatalf("seed next failed: %v", nerr)
		}
		if nres["error"] != nil && nres["error"] != "" {
			t.Fatalf("seed SQL error: %v", nres["error"])
		}
		if nres["next_statement_available"] == true {
			adv = true
			continue
		}
		break
	}
	_, _ = h.call("query.close", map[string]any{"query_id": seedQID})

	// 4. Verify lossless typed values (bigint > 2^53, numeric 1299.00, NULL vs '', jsonb)
	qStart, rerr := h.call("query.start", map[string]any{
		"connection_id": devConnID,
		"sql":           `SELECT id, name, price, active, meta, note FROM public.qaero_products ORDER BY sku`,
	})
	if rerr != nil {
		t.Fatalf("select start failed: %v", rerr)
	}
	qRes, rerr := h.call("query.next", map[string]any{
		"query_id":   qStart["query_id"],
		"batch_size": 10,
	})
	if rerr != nil {
		t.Fatalf("select next failed: %v", rerr)
	}
	rows := qRes["rows"].([]any)
	if len(rows) != 3 {
		t.Fatalf("expected 3 rows, got %d", len(rows))
	}
	r0 := rows[0].([]any)
	r1 := rows[1].([]any)
	if r0[0].(map[string]any)["text"] != "9007199254740993" {
		t.Fatalf("bigint precision lost: %v", r0[0])
	}
	if r0[2].(map[string]any)["text"] != "1299.00" {
		t.Fatalf("numeric scale lost: %v", r0[2])
	}
	if r0[5].(map[string]any)["is_null"] != true {
		t.Fatalf("expected NULL for row 0 note: %v", r0[5])
	}
	if r1[5].(map[string]any)["is_null"] == true || r1[5].(map[string]any)["text"] != "" {
		t.Fatalf("expected empty string (not NULL) for row 1 note: %v", r1[5])
	}

	// 5. Verify batching + explicit max_rows truncation
	truncStart, rerr := h.call("query.start", map[string]any{
		"connection_id": devConnID,
		"sql":           `SELECT generate_series(1, 25) AS n`,
		"batch_size":    10,
		"max_rows":      15,
	})
	if rerr != nil {
		t.Fatalf("trunc start: %v", rerr)
	}
	b1, _ := h.call("query.next", map[string]any{"query_id": truncStart["query_id"], "batch_size": 10})
	if len(b1["rows"].([]any)) != 10 || b1["has_more"] != true || b1["truncated"] == true {
		t.Fatalf("unexpected batch 1: len=%d has_more=%v truncated=%v", len(b1["rows"].([]any)), b1["has_more"], b1["truncated"])
	}
	b2, _ := h.call("query.next", map[string]any{"query_id": truncStart["query_id"], "batch_size": 10})
	if len(b2["rows"].([]any)) != 5 || b2["truncated"] != true {
		t.Fatalf("expected 5 rows with truncated=true, got len=%d truncated=%v", len(b2["rows"].([]any)), b2["truncated"])
	}

	// 6. Verify real PostgreSQL query cancellation (pg_sleep)
	slowStart, rerr := h.call("query.start", map[string]any{
		"connection_id": devConnID,
		"sql":           `SELECT pg_sleep(10)`,
	})
	if rerr != nil {
		t.Fatalf("slow query start: %v", rerr)
	}
	time.Sleep(150 * time.Millisecond)
	cancelStart := time.Now()
	cRes, rerr := h.call("query.cancel", map[string]any{"query_id": slowStart["query_id"]})
	if rerr != nil || cRes["state"] != "canceled" {
		t.Fatalf("cancel failed: res=%v err=%v", cRes, rerr)
	}
	nAfterCancel, _ := h.call("query.next", map[string]any{"query_id": slowStart["query_id"]})
	if nAfterCancel["state"] != "canceled" {
		t.Fatalf("expected final state canceled, got %v", nAfterCancel["state"])
	}
	if time.Since(cancelStart) > 3*time.Second {
		t.Fatalf("cancellation took too long: %v", time.Since(cancelStart))
	}

	// 7. Verify PostgreSQL server-enforced read-only protection on prod_ro!
	roMutStart, _ := h.call("query.start", map[string]any{
		"connection_id": roConnID,
		"sql":           `DELETE FROM public.qaero_products WHERE id = 7`,
	})
	roMutRes, _ := h.call("query.next", map[string]any{"query_id": roMutStart["query_id"]})
	if roMutRes["state"] != "error" {
		t.Fatalf("expected error on readonly profile write, got %+v", roMutRes)
	}
	detail := roMutRes["error_detail"].(map[string]any)
	if detail["code"] != "25006" {
		t.Fatalf("expected SQLSTATE 25006 (read_only_sql_transaction), got %+v", detail)
	}

	// 8. Verify error diagnostics include line/col on syntax error
	synStart, _ := h.call("query.start", map[string]any{
		"connection_id": devConnID,
		"sql":           "SELECT 1\nFROMM public.qaero_products",
	})
	synRes, _ := h.call("query.next", map[string]any{"query_id": synStart["query_id"]})
	synDetail := synRes["error_detail"].(map[string]any)
	if synDetail["code"] != "42601" || int(synDetail["line"].(float64)) != 2 {
		t.Fatalf("expected syntax error 42601 at line 2, got %+v", synDetail)
	}

	// 9. Verify metadata discovery, DDL flags, FindTables, GenerateSQL, and EXPLAIN
	listTables, rerr := h.call("metadata.list", map[string]any{
		"connection_id": devConnID,
		"kind":          "tables",
		"schema":        "public",
	})
	if rerr != nil {
		t.Fatalf("metadata.list tables failed: %v", rerr)
	}
	foundTable := false
	for _, o := range listTables["objects"].([]any) {
		if o.(map[string]any)["name"] == "qaero_products" {
			foundTable = true
		}
	}
	if !foundTable {
		t.Fatalf("qaero_products not found in metadata.list")
	}

	descTable, rerr := h.call("metadata.describe", map[string]any{
		"connection_id": devConnID,
		"kind":          "table",
		"schema":        "public",
		"name":          "qaero_products",
	})
	if rerr != nil {
		t.Fatalf("describe table failed: %v", rerr)
	}
	det := descTable["details"].(map[string]any)
	if det["reconstructed"] != true || !strings.Contains(det["definition"].(string), "Reconstructed DDL") {
		t.Fatalf("table DDL must be explicitly marked reconstructed: %+v", det)
	}

	descView, rerr := h.call("metadata.describe", map[string]any{
		"connection_id": devConnID,
		"kind":          "view",
		"schema":        "public",
		"name":          "qaero_active_products",
	})
	if rerr != nil {
		t.Fatalf("describe view failed: %v", rerr)
	}
	if descView["details"].(map[string]any)["reconstructed"] != false {
		t.Fatalf("view definition from pg_get_viewdef should have reconstructed=false")
	}

	findRes, rerr := h.call("metadata.find_tables", map[string]any{
		"connection_id": devConnID,
		"pattern":       "qaero_",
	})
	if rerr != nil || len(findRes["tables"].([]any)) < 2 {
		t.Fatalf("find_tables failed: %v %v", findRes, rerr)
	}

	expRes, rerr := h.call("query.explain", map[string]any{
		"connection_id": devConnID,
		"sql":           `SELECT * FROM public.qaero_products WHERE active = true`,
		"format_json":   true,
	})
	if rerr != nil || expRes["format"] != "json" || expRes["plan_json"] == nil {
		t.Fatalf("explain failed: %v %v", expRes, rerr)
	}

	// 10. Verify streaming CSV export bypasses UI limits
	exportPath := filepath.Join(t.TempDir(), "stream_pg.csv")
	sExp, rerr := h.call("export.start", map[string]any{
		"mode":          "stream",
		"format":        "csv",
		"destination":   "file",
		"file_path":     exportPath,
		"connection_id": devConnID,
		"sql":           `SELECT n, 'row-' || n AS label FROM generate_series(1, 250) AS n`,
	})
	if rerr != nil {
		t.Fatalf("stream export start failed: %v", rerr)
	}
	expID := sExp["export_id"].(string)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st, _ := h.call("export.status", map[string]any{"export_id": expID})
		if st["state"] == "completed" {
			if int(st["rows_exported"].(float64)) != 250 {
				t.Fatalf("expected 250 exported rows, got %v", st["rows_exported"])
			}
			break
		}
		if st["state"] == "error" {
			t.Fatalf("stream export errored: %v", st["error"])
		}
		time.Sleep(50 * time.Millisecond)
	}
	csvData, err := os.ReadFile(exportPath)
	if err != nil || !strings.Contains(string(csvData), "250,row-250") {
		t.Fatalf("exported CSV missing expected row: err=%v", err)
	}

	// 11. Verify history recorded dev queries but did NOT record prod_ro (history: false)
	time.Sleep(150 * time.Millisecond)
	devHist, _ := h.call("history.search", map[string]any{"profile_name": "dev"})
	if len(devHist["entries"].([]any)) == 0 {
		t.Fatalf("expected dev queries in history")
	}
	roHist, _ := h.call("history.search", map[string]any{"profile_name": "prod_ro"})
	if len(roHist["entries"].([]any)) != 0 {
		t.Fatalf("prod_ro had history=false, must record 0 entries, got %d", len(roHist["entries"].([]any)))
	}
}

func TestPostgreSQLTLSValidationIntegration(t *testing.T) {
	tlsURL := os.Getenv("QAERO_TEST_PG_TLS_URL")
	caCert := os.Getenv("QAERO_TEST_PG_CA")
	if tlsURL == "" || caCert == "" {
		t.Skip("QAERO_TEST_PG_TLS_URL / QAERO_TEST_PG_CA not set; skipping TLS integration test")
	}

	h := startHarness(t)
	defer h.close()
	_, _ = h.call("engine.initialize", map[string]any{"protocol_version": "1.0"})
	t.Setenv("QAERO_INT_TLS_URL", tlsURL)

	// 1. Valid CA + matching server_name succeeds under verify-full
	okRes, rerr := h.call("connection.test", map[string]any{
		"profile": map[string]any{
			"name":   "tls_ok",
			"driver": "postgres",
			"url":    map[string]any{"env": "QAERO_INT_TLS_URL"},
			"tls": map[string]any{
				"mode":        "verify-full",
				"ca_cert":     caCert,
				"server_name": "localhost",
			},
		},
	})
	if rerr != nil || okRes["ok"] != true {
		t.Fatalf("verify-full with trusted CA failed: res=%v err=%v", okRes, rerr)
	}

	// 2. Wrong hostname MUST fail under verify-full (preventing MITM / silent downgrade)
	_, badHostErr := h.call("connection.test", map[string]any{
		"profile": map[string]any{
			"name":   "tls_bad_host",
			"driver": "postgres",
			"url":    map[string]any{"env": "QAERO_INT_TLS_URL"},
			"tls": map[string]any{
				"mode":        "verify-full",
				"ca_cert":     caCert,
				"server_name": "wrong.hostname.invalid",
			},
		},
	})
	if badHostErr == nil {
		t.Fatalf("expected verify-full to reject mismatched hostname")
	}
}
