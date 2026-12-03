package sqlite

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/values"
)

func TestSQLiteFileLifecycleMetadataAndReadOnly(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "app data.db")

	drv := NewDriver()
	sess, err := drv.Open(ctx, "sq-1", profiles.Profile{
		Name:        "local_sqlite",
		Driver:      "sqlite",
		Path:        dbPath,
		Environment: "development",
	}, drivers.OpenOptions{Redactor: security.NewRedactor()})
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	defer func() { _ = sess.Close() }()

	sum := sess.Summary()
	if sum.Driver != "sqlite" || sum.Database != "app data.db" || !sum.Connected {
		t.Fatalf("unexpected summary: %+v", sum)
	}
	if !strings.HasPrefix(sum.ServerInfo, "SQLite 3.") {
		t.Fatalf("expected SQLite 3.x server info, got %q", sum.ServerInfo)
	}

	execSQL := func(q string) (string, int64) {
		t.Helper()
		st, err := sess.QueryStream(ctx, q)
		if err != nil {
			t.Fatalf("QueryStream(%q) failed: %v", q, err)
		}
		defer func() { _ = st.Close() }()
		_, _, err = st.NextBatch(ctx, 10)
		if err != nil {
			t.Fatalf("NextBatch(%q) failed: %v", q, err)
		}
		return st.CommandTag(), st.RowsAffected()
	}

	// Create schema with PK, UNIQUE, FK, secondary index, view, and trigger.
	execSQL(`CREATE TABLE users (
		id INTEGER PRIMARY KEY,
		email TEXT NOT NULL UNIQUE,
		score REAL,
		meta JSON,
		raw BLOB
	)`)
	execSQL(`CREATE TABLE orders (
		id INTEGER PRIMARY KEY,
		user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		total INTEGER NOT NULL
	)`)
	execSQL(`CREATE INDEX idx_orders_user_id ON orders(user_id)`)
	execSQL(`CREATE VIEW active_orders AS SELECT o.id, u.email, o.total FROM orders o JOIN users u ON u.id = o.user_id`)
	execSQL(`CREATE TABLE audit_log (id INTEGER PRIMARY KEY, msg TEXT)`)
	execSQL(`CREATE TRIGGER trg_orders_insert AFTER INSERT ON orders BEGIN INSERT INTO audit_log(msg) VALUES ('order:' || NEW.id); END`)

	tag, affected := execSQL(`INSERT INTO users (id, email, score, meta, raw) VALUES
		(9223372036854775807, 'ada@example.com', 99.5, '{"role":"admin"}', X'DEADBEEF'),
		(2, '', NULL, NULL, NULL)`)
	if affected != 2 || !strings.HasPrefix(tag, "INSERT") {
		t.Fatalf("expected INSERT 2, got tag=%q affected=%d", tag, affected)
	}

	// Test INSERT ... RETURNING returns rows via QueryStream.
	retStream, err := sess.QueryStream(ctx, `INSERT INTO orders (id, user_id, total) VALUES (10, 2, 4500) RETURNING id, total`)
	if err != nil {
		t.Fatalf("INSERT RETURNING failed: %v", err)
	}
	retRows, hasMore, err := retStream.NextBatch(ctx, 10)
	_ = retStream.Close()
	if err != nil || hasMore || len(retRows) != 1 || retRows[0][0].Text != "10" || retRows[0][1].Text != "4500" {
		t.Fatalf("unexpected INSERT RETURNING rows=%+v hasMore=%v err=%v", retRows, hasMore, err)
	}

	// Verify lossless types + exact batch boundary peeking.
	selStream, err := sess.QueryStream(ctx, `SELECT id, email, score, meta, raw FROM users ORDER BY id DESC`)
	if err != nil {
		t.Fatalf("SELECT failed: %v", err)
	}
	batch1, more1, err := selStream.NextBatch(ctx, 1)
	if err != nil || !more1 || len(batch1) != 1 {
		t.Fatalf("batch1 unexpected: len=%d more=%v err=%v", len(batch1), more1, err)
	}
	row1 := batch1[0]
	if row1[0].Text != "9223372036854775807" || row1[0].Kind != values.KindInteger || row1[0].Number != nil {
		t.Fatalf("bigint cell should preserve exact string without float64 Number: %+v", row1[0])
	}
	if row1[3].Kind != values.KindJSON || row1[3].Text != `{"role":"admin"}` {
		t.Fatalf("json cell unexpected: %+v", row1[3])
	}
	if row1[4].Kind != values.KindBinary || strings.ToLower(row1[4].Text) != `\xdeadbeef` {
		t.Fatalf("blob cell unexpected: %+v", row1[4])
	}

	batch2, more2, err := selStream.NextBatch(ctx, 1)
	_ = selStream.Close()
	if err != nil || more2 || len(batch2) != 1 {
		t.Fatalf("batch2 unexpected: len=%d more=%v err=%v", len(batch2), more2, err)
	}
	row2 := batch2[0]
	if row2[1].IsNull || row2[1].Text != "" {
		t.Fatalf("empty string must not be NULL: %+v", row2[1])
	}
	if !row2[2].IsNull || row2[2].Kind != values.KindNull {
		t.Fatalf("SQL NULL must set IsNull: %+v", row2[2])
	}

	// EXPLAIN QUERY PLAN
	exp, err := sess.Explain(ctx, `SELECT * FROM orders WHERE user_id = 2`, false, false)
	if err != nil {
		t.Fatalf("Explain failed: %v", err)
	}
	if exp.Format != "text" || !strings.Contains(strings.ToUpper(exp.PlanText), "IDX_ORDERS_USER_ID") {
		t.Fatalf("expected index usage in EXPLAIN QUERY PLAN, got: %s", exp.PlanText)
	}

	// Metadata discovery
	schemas, err := sess.ListObjects(ctx, "schemas", "", "", false)
	if err != nil || len(schemas) != 1 || schemas[0].Name != "main" {
		t.Fatalf("expected [main] schema, got %+v err=%v", schemas, err)
	}
	tables, err := sess.ListObjects(ctx, "tables", "main", "", false)
	if err != nil || len(tables) != 3 {
		t.Fatalf("expected 3 tables, got %+v err=%v", tables, err)
	}
	views, err := sess.ListObjects(ctx, "views", "main", "", false)
	if err != nil || len(views) != 1 || views[0].Name != "active_orders" {
		t.Fatalf("expected active_orders view, got %+v err=%v", views, err)
	}
	triggers, err := sess.ListObjects(ctx, "triggers", "main", "", false)
	if err != nil || len(triggers) != 1 || triggers[0].Name != "trg_orders_insert" {
		t.Fatalf("expected trg_orders_insert trigger, got %+v err=%v", triggers, err)
	}

	// DescribeObject returns verbatim DDL + constraints + indexes
	det, err := sess.DescribeObject(ctx, "table", "main", "orders")
	if err != nil {
		t.Fatalf("DescribeObject(orders) failed: %v", err)
	}
	if det.Reconstructed {
		t.Fatalf("SQLite table DDL should be verbatim (Reconstructed=false)")
	}
	if !strings.Contains(det.Definition, "CREATE TABLE orders") {
		t.Fatalf("unexpected DDL: %s", det.Definition)
	}
	if len(det.Columns) != 3 || len(det.Indexes) < 1 || len(det.Constraints) < 2 {
		t.Fatalf("expected columns/indexes/constraints on orders, got cols=%d idxs=%d cons=%d", len(det.Columns), len(det.Indexes), len(det.Constraints))
	}

	// FindTables & GenerateSQL
	found, err := sess.FindTables(ctx, "ord", false, 20)
	if err != nil || len(found) != 2 {
		t.Fatalf("expected orders + active_orders from FindTables('ord'), got %+v err=%v", found, err)
	}
	genSel, err := sess.GenerateSQL(ctx, "table", "main", "orders", "select", 50)
	if err != nil || !strings.Contains(genSel, `FROM "orders"`) || !strings.Contains(genSel, "LIMIT 50") {
		t.Fatalf("unexpected GenerateSQL(select): %s err=%v", genSel, err)
	}
	genDropTrg, err := sess.GenerateSQL(ctx, "trigger", "main", "trg_orders_insert", "drop", 0)
	if err != nil || !strings.Contains(genDropTrg, `DROP TRIGGER "trg_orders_insert"`) {
		t.Fatalf("unexpected GenerateSQL(drop trigger): %s err=%v", genDropTrg, err)
	}

	// Read-only session rejects writes with SQLITE_READONLY and does not create missing files.
	roSess, err := drv.Open(ctx, "sq-ro", profiles.Profile{
		Name:     "ro_sqlite",
		Driver:   "sqlite",
		Path:     dbPath,
		ReadOnly: true,
	}, drivers.OpenOptions{Redactor: security.NewRedactor()})
	if err != nil {
		t.Fatalf("Open read-only failed: %v", err)
	}
	defer func() { _ = roSess.Close() }()

	_, werr := roSess.QueryStream(ctx, `INSERT INTO audit_log(msg) VALUES ('blocked')`)
	if werr == nil {
		t.Fatal("expected read-only SQLite session to reject INSERT")
	}
	var dbe *drivers.DBError
	if !errors.As(werr, &dbe) || dbe.Detail.Code != "SQLITE_READONLY" {
		t.Fatalf("expected SQLITE_READONLY DBError, got %T: %v", werr, werr)
	}

	missingPath := filepath.Join(dir, "does_not_exist.db")
	if _, err := drv.Open(ctx, "sq-missing-ro", profiles.Profile{
		Name:     "missing_ro",
		Driver:   "sqlite",
		Path:     missingPath,
		ReadOnly: true,
	}, drivers.OpenOptions{Redactor: security.NewRedactor()}); err == nil {
		t.Fatal("expected error opening missing SQLite file in read-only mode")
	}
	if _, statErr := os.Stat(missingPath); !os.IsNotExist(statErr) {
		t.Fatal("read-only open must not create a missing SQLite file")
	}
}

func TestSQLiteInMemoryConcurrentPoolAndIsolation(t *testing.T) {
	ctx := context.Background()
	drv := NewDriver()

	s1, err := drv.Open(ctx, "mem-session-1", profiles.Profile{
		Name:   "mem1",
		Driver: "sqlite",
		Path:   ":memory:",
	}, drivers.OpenOptions{Redactor: security.NewRedactor()})
	if err != nil {
		t.Fatalf("Open mem1 failed: %v", err)
	}
	defer func() { _ = s1.Close() }()

	s2, err := drv.Open(ctx, "mem-session-2", profiles.Profile{
		Name:   "mem2",
		Driver: "sqlite",
		Path:   ":memory:",
	}, drivers.OpenOptions{Redactor: security.NewRedactor()})
	if err != nil {
		t.Fatalf("Open mem2 failed: %v", err)
	}
	defer func() { _ = s2.Close() }()

	st, err := s1.QueryStream(ctx, `CREATE TABLE items (id INTEGER PRIMARY KEY, val TEXT)`)
	if err != nil {
		t.Fatalf("create table in mem1 failed: %v", err)
	}
	_ = st.Close()
	st, err = s1.QueryStream(ctx, `INSERT INTO items VALUES (1, 'a'), (2, 'b'), (3, 'c')`)
	if err != nil {
		t.Fatalf("insert in mem1 failed: %v", err)
	}
	_ = st.Close()

	// Hold an active paused result stream on s1 while concurrently calling ListObjects on s1!
	paused, err := s1.QueryStream(ctx, `SELECT id, val FROM items ORDER BY id`)
	if err != nil {
		t.Fatalf("select in mem1 failed: %v", err)
	}
	rows1, more, err := paused.NextBatch(ctx, 1)
	if err != nil || !more || len(rows1) != 1 {
		t.Fatalf("expected 1 row with hasMore=true, got len=%d more=%v err=%v", len(rows1), more, err)
	}

	tables1, err := s1.ListObjects(ctx, "tables", "main", "", false)
	if err != nil || len(tables1) != 1 || tables1[0].Name != "items" {
		t.Fatalf("concurrent metadata browse on shared-cache :memory: failed: %+v err=%v", tables1, err)
	}
	_ = paused.Close()

	// s2 must be completely isolated from s1's tables.
	tables2, err := s2.ListObjects(ctx, "tables", "main", "", false)
	if err != nil || len(tables2) != 0 {
		t.Fatalf("expected mem2 to be isolated (0 tables), got %+v err=%v", tables2, err)
	}
}
