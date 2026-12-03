package values

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"math/big"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgtype"
)

// Kind classifies a cell value for formatting, alignment, and lossless export.
type Kind string

const (
	KindNull      Kind = "null"
	KindBoolean   Kind = "boolean"
	KindInteger   Kind = "integer"
	KindFloat     Kind = "float"
	KindDecimal   Kind = "decimal"
	KindString    Kind = "string"
	KindBinary    Kind = "binary"
	KindJSON      Kind = "json"
	KindTimestamp Kind = "timestamp"
	KindDate      Kind = "date"
	KindTime      Kind = "time"
	KindUUID      Kind = "uuid"
	KindArray     Kind = "array"
	KindOther     Kind = "other"
)

// MaxSafeJSONInt is 2^53 - 1, the largest integer representable exactly in IEEE-754 float64 / Lua number.
const MaxSafeJSONInt = 9007199254740991

// Column describes a result column.
type Column struct {
	Name     string `json:"name"`
	DataType string `json:"data_type"`
	TypeOID  uint32 `json:"type_oid,omitempty"`
	Kind     Kind   `json:"kind"`
}

// Cell is the lossless wire representation of a single database value.
// Text always preserves exact formatting (bigint digits, numeric scale, timestamps, etc.).
// IsNull distinguishes SQL NULL from empty string ("") unambiguously.
type Cell struct {
	IsNull bool     `json:"is_null,omitempty"`
	Text   string   `json:"text"`
	Kind   Kind     `json:"kind"`
	Bool   *bool    `json:"bool,omitempty"`
	Number *float64 `json:"number,omitempty"`
}

// NullCell returns an explicit SQL NULL cell.
func NullCell() Cell {
	return Cell{
		IsNull: true,
		Kind:   KindNull,
	}
}

// KindFromPGTypeName maps a PostgreSQL type name or OID to a Kind.
func KindFromPGTypeName(typeName string, oid uint32) Kind {
	t := strings.ToLower(strings.TrimSpace(typeName))
	if strings.HasPrefix(t, "_") || strings.HasSuffix(t, "[]") {
		return KindArray
	}
	switch oid {
	case pgtype.BoolOID:
		return KindBoolean
	case pgtype.Int2OID, pgtype.Int4OID, pgtype.Int8OID, pgtype.OIDOID:
		return KindInteger
	case pgtype.Float4OID, pgtype.Float8OID:
		return KindFloat
	case pgtype.NumericOID:
		return KindDecimal
	case pgtype.ByteaOID:
		return KindBinary
	case pgtype.JSONOID, pgtype.JSONBOID:
		return KindJSON
	case pgtype.TimestampOID, pgtype.TimestamptzOID:
		return KindTimestamp
	case pgtype.DateOID:
		return KindDate
	case pgtype.TimeOID, pgtype.TimetzOID:
		return KindTime
	case pgtype.UUIDOID:
		return KindUUID
	case pgtype.TextOID, pgtype.VarcharOID, pgtype.BPCharOID, pgtype.NameOID, pgtype.QCharOID:
		return KindString
	}
	switch t {
	case "bool", "boolean":
		return KindBoolean
	case "int2", "int4", "int8", "smallint", "integer", "bigint", "oid":
		return KindInteger
	case "float4", "float8", "real", "double precision":
		return KindFloat
	case "numeric", "decimal", "money":
		return KindDecimal
	case "bytea":
		return KindBinary
	case "json", "jsonb":
		return KindJSON
	case "timestamp", "timestamptz", "timestamp without time zone", "timestamp with time zone":
		return KindTimestamp
	case "date":
		return KindDate
	case "time", "timetz", "time without time zone", "time with time zone":
		return KindTime
	case "uuid":
		return KindUUID
	case "text", "varchar", "character varying", "char", "bpchar", "name":
		return KindString
	default:
		return KindOther
	}
}

// FromPGValue converts a decoded pgx value plus column metadata into a lossless wire Cell.
func FromPGValue(val any, oid uint32, typeName string) Cell {
	if val == nil {
		return NullCell()
	}

	kind := KindFromPGTypeName(typeName, oid)

	switch v := val.(type) {
	case bool:
		b := v
		return Cell{
			Text: strconv.FormatBool(v),
			Kind: KindBoolean,
			Bool: &b,
		}
	case int8:
		f := float64(v)
		return Cell{Text: strconv.FormatInt(int64(v), 10), Kind: KindInteger, Number: &f}
	case int16:
		f := float64(v)
		return Cell{Text: strconv.FormatInt(int64(v), 10), Kind: KindInteger, Number: &f}
	case int32:
		f := float64(v)
		return Cell{Text: strconv.FormatInt(int64(v), 10), Kind: KindInteger, Number: &f}
	case int64:
		c := Cell{Text: strconv.FormatInt(v, 10), Kind: KindInteger}
		if v >= -MaxSafeJSONInt && v <= MaxSafeJSONInt {
			f := float64(v)
			c.Number = &f
		}
		return c
	case uint32:
		f := float64(v)
		return Cell{Text: strconv.FormatUint(uint64(v), 10), Kind: KindInteger, Number: &f}
	case uint64:
		c := Cell{Text: strconv.FormatUint(v, 10), Kind: KindInteger}
		if v <= MaxSafeJSONInt {
			f := float64(v)
			c.Number = &f
		}
		return c
	case float32:
		f := float64(v)
		c := Cell{Text: strconv.FormatFloat(f, 'g', -1, 32), Kind: KindFloat}
		if !math.IsNaN(f) && !math.IsInf(f, 0) {
			c.Number = &f
		}
		return c
	case float64:
		c := Cell{Text: strconv.FormatFloat(v, 'g', -1, 64), Kind: KindFloat}
		if !math.IsNaN(v) && !math.IsInf(v, 0) {
			c.Number = &v
		}
		return c
	case pgtype.Numeric:
		if !v.Valid {
			return NullCell()
		}
		return Cell{Text: formatPGNumeric(v), Kind: KindDecimal}
	case [16]byte:
		if oid == pgtype.UUIDOID || kind == KindUUID {
			return Cell{Text: formatUUID(v), Kind: KindUUID}
		}
		return Cell{Text: `\x` + hex.EncodeToString(v[:]), Kind: KindBinary}
	case pgtype.UUID:
		if !v.Valid {
			return NullCell()
		}
		return Cell{Text: formatUUID(v.Bytes), Kind: KindUUID}
	case []byte:
		if kind == KindJSON {
			return Cell{Text: string(v), Kind: KindJSON}
		}
		if oid == pgtype.ByteaOID || kind == KindBinary {
			return Cell{Text: `\x` + hex.EncodeToString(v), Kind: KindBinary}
		}
		return Cell{Text: string(v), Kind: fallbackKind(kind, KindString)}
	case string:
		return Cell{Text: v, Kind: fallbackKind(kind, KindString)}
	case time.Time:
		switch kind {
		case KindDate:
			return Cell{Text: v.Format("2006-01-02"), Kind: KindDate}
		case KindTime:
			return Cell{Text: v.Format("15:04:05.999999"), Kind: KindTime}
		default:
			return Cell{Text: v.Format(time.RFC3339Nano), Kind: KindTimestamp}
		}
	case pgtype.Date:
		if !v.Valid {
			return NullCell()
		}
		if v.InfinityModifier == pgtype.Infinity {
			return Cell{Text: "infinity", Kind: KindDate}
		}
		if v.InfinityModifier == pgtype.NegativeInfinity {
			return Cell{Text: "-infinity", Kind: KindDate}
		}
		return Cell{Text: v.Time.Format("2006-01-02"), Kind: KindDate}
	case pgtype.Time:
		if !v.Valid {
			return NullCell()
		}
		return Cell{Text: formatPGTime(v.Microseconds), Kind: KindTime}
	case pgtype.Interval:
		if !v.Valid {
			return NullCell()
		}
		return Cell{Text: formatPGInterval(v), Kind: KindOther}
	case netip.Prefix:
		return Cell{Text: v.String(), Kind: KindOther}
	case netip.Addr:
		return Cell{Text: v.String(), Kind: KindOther}
	case map[string]any, []any:
		b, err := json.Marshal(v)
		if err != nil {
			return Cell{Text: fmt.Sprintf("%v", v), Kind: fallbackKind(kind, KindOther)}
		}
		return Cell{Text: string(b), Kind: fallbackKind(kind, KindJSON)}
	default:
		if kind == KindJSON {
			if b, err := json.Marshal(v); err == nil {
				return Cell{Text: string(b), Kind: KindJSON}
			}
		}
		return Cell{Text: fmt.Sprintf("%v", v), Kind: fallbackKind(kind, KindOther)}
	}
}

// KindFromSQLiteTypeName maps a SQLite declared column type name to a Kind.
func KindFromSQLiteTypeName(typeName string) Kind {
	t := strings.ToLower(strings.TrimSpace(typeName))
	if t == "" {
		return KindOther
	}
	// Strip length/precision parens, e.g. VARCHAR(255) -> varchar, DECIMAL(10,2) -> decimal.
	if idx := strings.IndexByte(t, '('); idx >= 0 {
		t = strings.TrimSpace(t[:idx])
	}
	switch {
	case t == "bool" || t == "boolean":
		return KindBoolean
	case strings.Contains(t, "int"):
		return KindInteger
	case strings.Contains(t, "json"):
		return KindJSON
	case t == "uuid":
		return KindUUID
	case strings.Contains(t, "timestamp") || strings.Contains(t, "datetime"):
		return KindTimestamp
	case t == "date":
		return KindDate
	case t == "time":
		return KindTime
	case strings.Contains(t, "char") || strings.Contains(t, "clob") || strings.Contains(t, "text"):
		return KindString
	case strings.Contains(t, "blob") || strings.Contains(t, "bin"):
		return KindBinary
	case strings.Contains(t, "real") || strings.Contains(t, "floa") || strings.Contains(t, "doub"):
		return KindFloat
	case strings.Contains(t, "dec") || strings.Contains(t, "num"):
		return KindDecimal
	default:
		return KindOther
	}
}

// FromSQLiteValue converts a database/sql scanned SQLite value + declared column type into a lossless wire Cell.
func FromSQLiteValue(val any, declaredType string) Cell {
	if val == nil {
		return NullCell()
	}
	kind := KindFromSQLiteTypeName(declaredType)

	switch v := val.(type) {
	case bool:
		b := v
		return Cell{
			Text: strconv.FormatBool(v),
			Kind: KindBoolean,
			Bool: &b,
		}
	case int64:
		c := Cell{Text: strconv.FormatInt(v, 10), Kind: KindInteger}
		if v >= -MaxSafeJSONInt && v <= MaxSafeJSONInt {
			f := float64(v)
			c.Number = &f
		}
		return c
	case float64:
		c := Cell{Text: strconv.FormatFloat(v, 'g', -1, 64), Kind: KindFloat}
		if !math.IsNaN(v) && !math.IsInf(v, 0) {
			c.Number = &v
		}
		return c
	case []byte:
		if kind == KindJSON && json.Valid(v) {
			return Cell{Text: string(v), Kind: KindJSON}
		}
		if kind == KindString {
			return Cell{Text: string(v), Kind: KindString}
		}
		return Cell{Text: `\x` + hex.EncodeToString(v), Kind: KindBinary}
	case string:
		outKind := kind
		if outKind == KindOther || outKind == KindInteger || outKind == KindFloat || outKind == KindBinary {
			outKind = KindString
		}
		if outKind == KindJSON && !json.Valid([]byte(v)) {
			outKind = KindString
		}
		return Cell{Text: v, Kind: outKind}
	case time.Time:
		switch kind {
		case KindDate:
			return Cell{Text: v.Format("2006-01-02"), Kind: KindDate}
		case KindTime:
			return Cell{Text: v.Format("15:04:05.999999"), Kind: KindTime}
		default:
			return Cell{Text: v.Format(time.RFC3339Nano), Kind: KindTimestamp}
		}
	default:
		return Cell{Text: fmt.Sprintf("%v", v), Kind: fallbackKind(kind, KindOther)}
	}
}

// ExportJSONValue returns a Go value that marshals cleanly and accurately to JSON.
// Integers and decimals use json.Number to avoid float64 precision loss.
func (c Cell) ExportJSONValue() any {
	if c.IsNull {
		return nil
	}
	switch c.Kind {
	case KindBoolean:
		if c.Bool != nil {
			return *c.Bool
		}
		return c.Text == "true"
	case KindInteger, KindDecimal:
		// Guard against non-finite PG numeric values like NaN/Infinity.
		if isValidJSONNumber(c.Text) {
			return json.Number(c.Text)
		}
		return c.Text
	case KindFloat:
		if c.Number != nil && isValidJSONNumber(c.Text) {
			return json.Number(c.Text)
		}
		return c.Text
	case KindJSON:
		if json.Valid([]byte(c.Text)) {
			return json.RawMessage(c.Text)
		}
		return c.Text
	default:
		return c.Text
	}
}

func fallbackKind(k, def Kind) Kind {
	if k == "" || k == KindOther {
		return def
	}
	return k
}

func isValidJSONNumber(s string) bool {
	if s == "" {
		return false
	}
	lower := strings.ToLower(s)
	if lower == "nan" || strings.Contains(lower, "inf") {
		return false
	}
	var num json.Number
	dec := json.NewDecoder(strings.NewReader(s))
	dec.UseNumber()
	if err := dec.Decode(&num); err != nil {
		return false
	}
	return num.String() == s
}

func formatUUID(b [16]byte) string {
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func formatPGNumeric(n pgtype.Numeric) string {
	if n.NaN {
		return "NaN"
	}
	if n.InfinityModifier == pgtype.Infinity {
		return "Infinity"
	}
	if n.InfinityModifier == pgtype.NegativeInfinity {
		return "-Infinity"
	}
	if n.Int == nil {
		return "0"
	}
	neg := n.Int.Sign() < 0
	absInt := new(big.Int).Abs(n.Int)
	digits := absInt.String()
	exp := int(n.Exp)

	var out string
	switch {
	case exp == 0:
		out = digits
	case exp > 0:
		out = digits + strings.Repeat("0", exp)
	default:
		scale := -exp
		if len(digits) <= scale {
			out = "0." + strings.Repeat("0", scale-len(digits)) + digits
		} else {
			split := len(digits) - scale
			out = digits[:split] + "." + digits[split:]
		}
	}
	if neg && out != "0" {
		return "-" + out
	}
	return out
}

func formatPGTime(us int64) string {
	if us < 0 {
		us = 0
	}
	totalSec := us / 1_000_000
	remUS := us % 1_000_000
	h := totalSec / 3600
	m := (totalSec % 3600) / 60
	s := totalSec % 60
	if remUS == 0 {
		return fmt.Sprintf("%02d:%02d:%02d", h, m, s)
	}
	frac := strings.TrimRight(fmt.Sprintf("%06d", remUS), "0")
	return fmt.Sprintf("%02d:%02d:%02d.%s", h, m, s, frac)
}

func formatPGInterval(iv pgtype.Interval) string {
	parts := make([]string, 0, 3)
	if iv.Months != 0 {
		parts = append(parts, fmt.Sprintf("%d mons", iv.Months))
	}
	if iv.Days != 0 {
		parts = append(parts, fmt.Sprintf("%d days", iv.Days))
	}
	if iv.Microseconds != 0 || len(parts) == 0 {
		sign := ""
		us := iv.Microseconds
		if us < 0 {
			sign = "-"
			us = -us
		}
		parts = append(parts, sign+formatPGTime(us))
	}
	return strings.Join(parts, " ")
}
