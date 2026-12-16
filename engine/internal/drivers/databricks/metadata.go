package databricks

import (
	"context"
	"database/sql"
	"fmt"
	"strings"

	"qaero.nvim/engine/internal/drivers"
)

func quote(name string) string {
	return "`" + strings.ReplaceAll(name, "`", "``") + "`"
}

func qualified(catalog, schema, table string) string {
	return strings.Join([]string{quote(catalog), quote(schema), quote(table)}, ".")
}

func object(kind, catalog, schema, parent, name string, children bool) drivers.ObjectNode {
	return drivers.ObjectNode{
		ID:   fmt.Sprintf("%s:%q:%q:%q:%q", kind, catalog, schema, parent, name),
		Kind: kind, Catalog: catalog, Schema: schema, Name: name, HasChildren: children,
	}
}

func systemCatalog(name string) bool { return strings.EqualFold(name, "system") }
func systemSchema(name string) bool  { return strings.EqualFold(name, "information_schema") }

func (s *Session) ListObjects(ctx context.Context, kind, schema, parent string, includeSystem bool) ([]drivers.ObjectNode, error) {
	return s.ListObjectsInCatalog(ctx, "", kind, schema, parent, includeSystem)
}

func (s *Session) ListObjectsInCatalog(ctx context.Context, catalog, kind, schema, parent string, includeSystem bool) ([]drivers.ObjectNode, error) {
	if catalog == "" {
		catalog = s.summary.Catalog
	}
	if schema == "" {
		schema = s.summary.Schema
	}
	out := make([]drivers.ObjectNode, 0)
	var err error
	switch kind {
	case "catalogs":
		err = s.readMetadata(ctx, "SHOW CATALOGS", nil, func(r *sql.Rows) error {
			var name string
			if err := r.Scan(&name); err != nil {
				return err
			}
			if includeSystem || !systemCatalog(name) {
				out = append(out, object("catalog", name, "", "", name, true))
			}
			return nil
		})
	case "schemas":
		err = s.readMetadata(ctx, "SHOW SCHEMAS IN "+quote(catalog), nil, func(r *sql.Rows) error {
			var name string
			if err := r.Scan(&name); err != nil {
				return err
			}
			if includeSystem || !systemSchema(name) {
				out = append(out, object("schema", catalog, name, "", name, true))
			}
			return nil
		})
	case "tables", "views", "materialized_views", "relations":
		tables, err := s.relations(ctx, catalog, schema)
		if err != nil {
			return nil, err
		}
		for _, t := range tables {
			if kind == "relations" || t.Kind+"s" == kind {
				out = append(out, object(t.Kind, t.Catalog, t.Schema, "", t.Name, true))
			}
		}
	case "columns":
		columns, err := s.columns(ctx, catalog, schema, parent)
		if err != nil {
			return nil, err
		}
		for _, c := range columns {
			column := object("column", catalog, schema, parent, c.Name, false)
			column.Comment = c.Comment
			column.Extra = map[string]any{"data_type": c.DataType}
			out = append(out, column)
		}
	}
	return out, err
}

func (s *Session) relations(ctx context.Context, catalog, schema string) ([]drivers.TableSummary, error) {
	if strings.EqualFold(catalog, "hive_metastore") {
		return s.hiveRelations(ctx, catalog, schema)
	}
	q := "SELECT table_name, table_type FROM " + quote(catalog) + ".information_schema.tables WHERE table_schema = ? ORDER BY table_name"
	out := make([]drivers.TableSummary, 0)
	err := s.readMetadata(ctx, q, []any{schema}, func(r *sql.Rows) error {
		var name, kind string
		if err := r.Scan(&name, &kind); err != nil {
			return err
		}
		out = append(out, drivers.TableSummary{Catalog: catalog, Schema: schema, Name: name, Kind: relationKind(kind)})
		return nil
	})
	return out, err
}

func (s *Session) hiveRelations(ctx context.Context, catalog, schema string) ([]drivers.TableSummary, error) {
	namespace := quote(catalog) + "." + quote(schema)
	views := make(map[string]bool)
	err := s.readMetadata(ctx, "SHOW VIEWS IN "+namespace, nil, func(r *sql.Rows) error {
		var name, schema string
		var temporary bool
		if err := r.Scan(&schema, &name, &temporary); err != nil {
			return err
		}
		if !temporary {
			views[name] = true
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	out := make([]drivers.TableSummary, 0)
	err = s.readMetadata(ctx, "SHOW TABLES IN "+namespace, nil, func(r *sql.Rows) error {
		var name, schema string
		var temporary bool
		if err := r.Scan(&schema, &name, &temporary); err != nil {
			return err
		}
		if !temporary {
			kind := "table"
			if views[name] {
				kind = "view"
			}
			out = append(out, drivers.TableSummary{Catalog: catalog, Schema: schema, Name: name, Kind: kind})
		}
		return nil
	})
	return out, err
}

func relationKind(dbKind string) string {
	switch dbKind {
	case "VIEW":
		return "view"
	case "MATERIALIZED_VIEW":
		return "materialized_view"
	default:
		return "table"
	}
}

func (s *Session) columns(ctx context.Context, catalog, schema, name string) ([]drivers.ColumnDetail, error) {
	if strings.EqualFold(catalog, "hive_metastore") {
		var columns []drivers.ColumnDetail
		partitionInfo := false
		err := s.readMetadata(ctx, "DESCRIBE TABLE "+qualified(catalog, schema, name), nil, func(r *sql.Rows) error {
			var name, dtype, comment sql.NullString
			if err := r.Scan(&name, &dtype, &comment); err != nil {
				return err
			}
			if strings.HasPrefix(name.String, "# ") {
				partitionInfo = true
			}
			if !partitionInfo && name.Valid && dtype.Valid && dtype.String != "" {
				columns = append(columns, drivers.ColumnDetail{
					Name: name.String, DataType: dtype.String, Comment: comment.String, Nullable: true, Position: len(columns) + 1,
				})
			}
			return nil
		})
		return columns, err
	}
	var columns []drivers.ColumnDetail
	q := "SELECT ordinal_position, column_name, full_data_type, is_nullable, comment FROM " +
		quote(catalog) + ".information_schema.columns WHERE table_schema = ? AND table_name = ? ORDER BY ordinal_position"
	err := s.readMetadata(ctx, q, []any{schema, name}, func(r *sql.Rows) error {
		var c drivers.ColumnDetail
		var nullable string
		var comment sql.NullString
		if err := r.Scan(&c.Position, &c.Name, &c.DataType, &nullable, &comment); err != nil {
			return err
		}
		c.Nullable, c.Comment = nullable == "YES", comment.String
		columns = append(columns, c)
		return nil
	})
	return columns, err
}

func (s *Session) FindTables(ctx context.Context, pattern string, includeSystem bool, limit int) ([]drivers.TableSummary, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	out := make([]drivers.TableSummary, 0)
	pattern = strings.ToLower(strings.TrimSpace(pattern))
	if strings.EqualFold(s.summary.Catalog, "hive_metastore") {
		schemas, err := s.ListObjects(ctx, "schemas", "", "", includeSystem)
		if err != nil {
			return nil, err
		}
		for _, schema := range schemas {
			tables, err := s.relations(ctx, s.summary.Catalog, schema.Name)
			if err != nil {
				return nil, err
			}
			for _, t := range tables {
				if strings.Contains(strings.ToLower(t.Catalog+"."+t.Schema+"."+t.Name), pattern) {
					out = append(out, t)
					if len(out) == limit {
						return out, nil
					}
				}
			}
		}
		return out, nil
	}
	q := "SELECT table_catalog, table_schema, table_name, table_type, comment FROM system.information_schema.tables WHERE true"
	var args []any
	if pattern != "" {
		q += " AND instr(lower(concat_ws('.', table_catalog, table_schema, table_name)), ?) > 0"
		args = append(args, pattern)
	}
	if !includeSystem {
		q += " AND table_catalog <> 'system' AND table_schema <> 'information_schema'"
	}
	q += " ORDER BY (table_catalog = ?) DESC, (table_schema = ?) DESC, table_catalog, table_schema, table_name"
	q += fmt.Sprintf(" LIMIT %d", limit)
	args = append(args, s.summary.Catalog, s.summary.Schema)
	err := s.readMetadata(ctx, q, args, func(r *sql.Rows) error {
		var t drivers.TableSummary
		var dbKind string
		var comment sql.NullString
		if err := r.Scan(&t.Catalog, &t.Schema, &t.Name, &dbKind, &comment); err != nil {
			return err
		}
		t.Kind, t.Comment = relationKind(dbKind), comment.String
		out = append(out, t)
		return nil
	})
	return out, err
}

func (s *Session) DescribeObject(ctx context.Context, kind, schema, name string) (*drivers.ObjectDetails, error) {
	return s.DescribeObjectInCatalog(ctx, s.summary.Catalog, kind, schema, name)
}

func (s *Session) DescribeObjectInCatalog(ctx context.Context, catalog, kind, schema, name string) (*drivers.ObjectDetails, error) {
	if schema == "" {
		schema = s.summary.Schema
	}
	cols, err := s.columns(ctx, catalog, schema, name)
	if err != nil {
		return nil, err
	}
	details := &drivers.ObjectDetails{Kind: kind, Name: name, Catalog: catalog, Schema: schema, Columns: cols}
	// Users may have permission to see columns without being able to inspect DDL.
	_ = s.db.QueryRowContext(ctx, "SHOW CREATE TABLE "+qualified(catalog, schema, name)).Scan(&details.Definition)
	return details, nil
}

func (s *Session) GenerateSQL(ctx context.Context, kind, schema, name, action string, limit int) (string, error) {
	return s.GenerateSQLInCatalog(ctx, s.summary.Catalog, kind, schema, name, action, limit)
}

func (s *Session) GenerateSQLInCatalog(ctx context.Context, catalog, kind, schema, name, action string, limit int) (string, error) {
	if schema == "" {
		schema = s.summary.Schema
	}
	table := qualified(catalog, schema, name)
	if limit <= 0 {
		limit = 100
	}
	switch action {
	case "browse", "select":
		return fmt.Sprintf("SELECT *\nFROM %s\nLIMIT %d;", table, limit), nil
	case "definition", "create":
		var definition string
		err := s.db.QueryRowContext(ctx, "SHOW CREATE TABLE "+table).Scan(&definition)
		return definition, cleanError(err, s.redactor)
	default:
		return "", fmt.Errorf("SQL template %q is unavailable for Databricks", action)
	}
}

func (s *Session) readMetadata(ctx context.Context, query string, args []any, read func(*sql.Rows) error) error {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return cleanError(err, s.redactor)
	}
	defer rows.Close()
	for rows.Next() {
		if err := read(rows); err != nil {
			return cleanError(err, s.redactor)
		}
	}
	return cleanError(rows.Err(), s.redactor)
}
