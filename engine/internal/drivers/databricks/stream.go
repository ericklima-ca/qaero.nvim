package databricks

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"sync"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/sqlparse"
	"qaero.nvim/engine/internal/values"
)

func (s *Session) QueryStream(ctx context.Context, query string, args ...any) (drivers.ResultStream, error) {
	if tag, mutating := sqlparse.DetectMutationKind(query); mutating {
		res, err := s.db.ExecContext(ctx, query, args...)
		if err != nil {
			return nil, cleanError(err, s.redactor)
		}
		affected, _ := res.RowsAffected()
		return &resultStream{columns: []values.Column{}, tag: tag, affected: affected}, nil
	}
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, cleanError(err, s.redactor)
	}
	types, err := rows.ColumnTypes()
	if err != nil {
		_ = rows.Close()
		return nil, cleanError(err, s.redactor)
	}
	stream := &resultStream{
		rows: rows, columns: make([]values.Column, len(types)), raw: make([]any, len(types)),
		dest: make([]any, len(types)), redactor: s.redactor,
	}
	for i, col := range types {
		dtype := col.DatabaseTypeName()
		stream.columns[i] = values.Column{Name: col.Name(), DataType: dtype, Kind: databricksKind(dtype)}
		stream.dest[i] = &stream.raw[i]
	}
	return stream, nil
}

func databricksKind(dtype string) values.Kind {
	base, _, _ := strings.Cut(strings.ToUpper(dtype), "(")
	base, _, _ = strings.Cut(base, "<")
	switch base {
	case "STRING":
		return values.KindString
	case "ARRAY":
		return values.KindArray
	case "MAP", "STRUCT", "VARIANT":
		return values.KindJSON
	case "VOID", "NULL":
		return values.KindNull
	default:
		return values.KindFromSQLiteTypeName(base)
	}
}

func databricksCell(value any, col values.Column) values.Cell {
	cell := values.FromSQLiteValue(value, col.DataType)
	if value != nil {
		switch col.Kind {
		case values.KindDecimal, values.KindArray, values.KindJSON:
			cell.Kind = col.Kind
		}
	}
	return cell
}

type resultStream struct {
	mu       sync.Mutex
	rows     *sql.Rows
	columns  []values.Column
	raw      []any
	dest     []any
	redactor *security.Redactor
	pending  []values.Cell
	tag      string
	affected int64
}

func (r *resultStream) Columns() []values.Column { return r.columns }

func (r *resultStream) NextBatch(ctx context.Context, size int) ([][]values.Cell, bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.rows == nil {
		return nil, false, nil
	}
	if size <= 0 {
		size = 100
	}
	batch := make([][]values.Cell, 0, size)
	if r.pending != nil {
		batch = append(batch, r.pending)
		r.pending = nil
	}
	// Read one row ahead so the pager knows when this batch is the last one.
	for len(batch) <= size {
		if err := ctx.Err(); err != nil {
			_ = r.closeRows()
			return batch, false, err
		}
		if !r.rows.Next() {
			err := r.rows.Err()
			_ = r.closeRows()
			return batch, false, cleanError(err, r.redactor)
		}
		if err := r.rows.Scan(r.dest...); err != nil {
			_ = r.closeRows()
			return batch, false, cleanError(err, r.redactor)
		}
		row := make([]values.Cell, len(r.columns))
		for i, col := range r.columns {
			row[i] = databricksCell(r.raw[i], col)
		}
		if len(batch) == size {
			r.pending = row
			return batch, true, nil
		}
		batch = append(batch, row)
	}
	return batch, false, nil
}

func (r *resultStream) CommandTag() string {
	if r.tag != "" {
		return fmt.Sprintf("%s %d", r.tag, r.affected)
	}
	return ""
}

func (r *resultStream) RowsAffected() int64 { return r.affected }

func (r *resultStream) closeRows() error {
	if r.rows == nil {
		return nil
	}
	err := r.rows.Close()
	r.rows, r.pending = nil, nil
	return cleanError(err, r.redactor)
}

func (r *resultStream) Close() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.closeRows()
}
