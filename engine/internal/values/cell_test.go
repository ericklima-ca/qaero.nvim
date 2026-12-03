package values

import (
	"encoding/json"
	"math/big"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgtype"
)

func TestNullVsEmptyStringAndTypedValues(t *testing.T) {
	nullCell := FromPGValue(nil, pgtype.TextOID, "text")
	if !nullCell.IsNull || nullCell.Kind != KindNull {
		t.Fatalf("expected NULL cell, got %+v", nullCell)
	}

	emptyCell := FromPGValue("", pgtype.TextOID, "text")
	if emptyCell.IsNull || emptyCell.Text != "" || emptyCell.Kind != KindString {
		t.Fatalf("empty string confused with NULL: %+v", emptyCell)
	}

	// Bigint beyond IEEE-754 2^53 safe integer must keep exact text and NOT set float64 Number.
	bigVal := int64(9223372036854775807)
	bigCell := FromPGValue(bigVal, pgtype.Int8OID, "int8")
	if bigCell.Text != "9223372036854775807" {
		t.Fatalf("bigint text mismatch: %q", bigCell.Text)
	}
	if bigCell.Number != nil {
		t.Fatalf("expected Number to be nil for int64 > 2^53 to avoid precision loss, got %v", *bigCell.Number)
	}
	expJSON, err := json.Marshal(bigCell.ExportJSONValue())
	if err != nil || string(expJSON) != "9223372036854775807" {
		t.Fatalf("bigint ExportJSONValue lost precision: %s (err=%v)", string(expJSON), err)
	}

	// Exact decimal preserves trailing zeros.
	num := pgtype.Numeric{Int: big.NewInt(129900), Exp: -2, Valid: true}
	numCell := FromPGValue(num, pgtype.NumericOID, "numeric")
	if numCell.Text != "1299.00" || numCell.Kind != KindDecimal {
		t.Fatalf("numeric cell mismatch: %+v", numCell)
	}
	expNum, _ := json.Marshal(numCell.ExportJSONValue())
	if string(expNum) != "1299.00" {
		t.Fatalf("numeric JSON export mismatch: %s", string(expNum))
	}

	// Small negative decimal (< 1).
	smallNeg := pgtype.Numeric{Int: big.NewInt(-45), Exp: -4, Valid: true}
	if got := FromPGValue(smallNeg, pgtype.NumericOID, "numeric").Text; got != "-0.0045" {
		t.Fatalf("small negative numeric = %q, want -0.0045", got)
	}

	// Bytea hex formatting.
	bCell := FromPGValue([]byte{0xde, 0xad, 0xbe, 0xef}, pgtype.ByteaOID, "bytea")
	if bCell.Text != `\xdeadbeef` || bCell.Kind != KindBinary {
		t.Fatalf("bytea cell mismatch: %+v", bCell)
	}

	// UUID formatting.
	var u [16]byte
	u[0] = 0x12
	u[15] = 0xab
	uCell := FromPGValue(u, pgtype.UUIDOID, "uuid")
	if uCell.Text != "12000000-0000-0000-0000-0000000000ab" || uCell.Kind != KindUUID {
		t.Fatalf("uuid cell mismatch: %+v", uCell)
	}

	// Timestamp formatting.
	ts := time.Date(2026, 5, 1, 12, 30, 0, 0, time.UTC)
	tsCell := FromPGValue(ts, pgtype.TimestamptzOID, "timestamptz")
	if tsCell.Text != "2026-05-01T12:30:00Z" || tsCell.Kind != KindTimestamp {
		t.Fatalf("timestamp cell mismatch: %+v", tsCell)
	}
}
