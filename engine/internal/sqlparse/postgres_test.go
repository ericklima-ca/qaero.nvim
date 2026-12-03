package sqlparse

import (
	"strings"
	"testing"
)

func TestSplitPostgreSQLSyntax(t *testing.T) {
	src := `
-- Leading comment with ; semicolon
SELECT 'hello; world', E'escaped \' quote; still string', "col;name" FROM t;

/* outer /* nested ; comment */ still comment ; */
CREATE FUNCTION fn_test() RETURNS integer LANGUAGE plpgsql AS $body$
BEGIN
  PERFORM 1;
  RETURN 42;
END;
$body$;

SELECT $$dollar;quoted$$ AS d;
`
	res := Split(src)
	if res.Uncertain {
		t.Fatalf("unexpected uncertain split: %s", res.Reason)
	}
	if len(res.Statements) != 3 {
		t.Fatalf("expected 3 statements, got %d: %+v", len(res.Statements), res.Statements)
	}
	if !strings.HasPrefix(res.Statements[0].SQL, "-- Leading comment") && !strings.Contains(res.Statements[0].SQL, "SELECT 'hello; world'") {
		t.Fatalf("unexpected stmt 0: %q", res.Statements[0].SQL)
	}
	if !strings.Contains(res.Statements[1].SQL, "$body$") || !strings.Contains(res.Statements[1].SQL, "RETURN 42;") {
		t.Fatalf("dollar-quoted function body was split incorrectly: %q", res.Statements[1].SQL)
	}
	if !strings.Contains(res.Statements[2].SQL, "$$dollar;quoted$$") {
		t.Fatalf("unexpected stmt 2: %q", res.Statements[2].SQL)
	}
}

func TestSplitDetectsUncertainUnterminatedConstructs(t *testing.T) {
	cases := []string{
		"SELECT 'unterminated",
		"SELECT $tag$never closed",
		"/* outer /* inner */ still open",
		`SELECT "unterminated ident`,
	}
	for _, sql := range cases {
		res := Split(sql)
		if !res.Uncertain {
			t.Errorf("expected Uncertain=true for %q", sql)
		}
	}
}

func TestStatementAtCursor(t *testing.T) {
	src := "SELECT 1;\n\nSELECT\n  2\nFROM dual;\nSELECT 3;"

	st1, unc, _ := StatementAt(src, 1, 5)
	if unc || st1 == nil || st1.SQL != "SELECT 1" {
		t.Fatalf("cursor on line 1 got (%+v, unc=%v)", st1, unc)
	}

	st2, unc, _ := StatementAt(src, 4, 3)
	if unc || st2 == nil || !strings.Contains(st2.SQL, "FROM dual") {
		t.Fatalf("cursor on line 4 got (%+v, unc=%v)", st2, unc)
	}

	st3, unc, _ := StatementAt(src, 6, 1)
	if unc || st3 == nil || st3.SQL != "SELECT 3" {
		t.Fatalf("cursor on line 6 got (%+v, unc=%v)", st3, unc)
	}
}

func TestDetectMutationKind(t *testing.T) {
	cases := []struct {
		sql  string
		want bool
	}{
		{"SELECT * FROM users;", false},
		{"-- comment\nSELECT 1;", false},
		{"WITH cte AS (SELECT 1) SELECT * FROM cte;", false},
		{"WITH del AS (DELETE FROM orders RETURNING *) SELECT * FROM del;", true},
		{"/* c */ UPDATE products SET price = 10 WHERE id = 1;", true},
		{"DROP TABLE users;", true},
		{"INSERT INTO logs VALUES (1);", true},
	}
	for _, tc := range cases {
		_, got := DetectMutationKind(tc.sql)
		if got != tc.want {
			t.Errorf("DetectMutationKind(%q) = %v, want %v", tc.sql, got, tc.want)
		}
	}
}

func TestSplitSQLiteTriggerAndPostgresTransaction(t *testing.T) {
	src := `
CREATE TRIGGER trg_audit AFTER INSERT ON orders
BEGIN
  INSERT INTO log(msg) VALUES (CASE WHEN NEW.total > 100 THEN 'big' ELSE 'small' END);
  UPDATE stats SET cnt = cnt + 1;
END;
BEGIN;
INSERT INTO orders VALUES (1, 200);
COMMIT;
`
	res := Split(src)
	if res.Uncertain {
		t.Fatalf("expected certain split, got uncertain: %s", res.Reason)
	}
	if len(res.Statements) != 4 {
		t.Fatalf("expected 4 statements (CREATE TRIGGER, BEGIN, INSERT, COMMIT), got %d: %+v", len(res.Statements), res.Statements)
	}
	if !strings.HasPrefix(res.Statements[0].SQL, "CREATE TRIGGER") || !strings.HasSuffix(res.Statements[0].SQL, "END") {
		t.Fatalf("unexpected trigger statement: %q", res.Statements[0].SQL)
	}
	if res.Statements[1].SQL != "BEGIN" || res.Statements[3].SQL != "COMMIT" {
		t.Fatalf("expected PG transaction statements intact, got %q and %q", res.Statements[1].SQL, res.Statements[3].SQL)
	}
}
