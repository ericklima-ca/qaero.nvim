package postgres

import (
	"context"
	"database/sql"
	"fmt"
	"strings"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/security"
)

// ListObjects lazily discovers PostgreSQL catalog objects based on kind, schema, and parent.
func (s *Session) ListObjects(ctx context.Context, kind, schema, parent string, includeSystem bool) ([]drivers.ObjectNode, error) {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "databases":
		return s.listDatabases(ctx)
	case "schemas", "":
		return s.listSchemas(ctx, includeSystem)
	case "tables":
		return s.listRelations(ctx, schema, "table", []string{"r", "p"})
	case "views":
		return s.listRelations(ctx, schema, "view", []string{"v"})
	case "materialized_views":
		return s.listRelations(ctx, schema, "materialized_view", []string{"m"})
	case "sequences":
		return s.listRelations(ctx, schema, "sequence", []string{"S"})
	case "functions":
		return s.listFunctions(ctx, schema)
	case "types":
		return s.listTypes(ctx, schema)
	case "columns":
		return s.listColumnsAsNodes(ctx, schema, parent)
	case "indexes":
		return s.listIndexesAsNodes(ctx, schema, parent)
	case "constraints":
		return s.listConstraintsAsNodes(ctx, schema, parent)
	default:
		return nil, fmt.Errorf("unsupported object kind %q", kind)
	}
}

func (s *Session) listDatabases(ctx context.Context) ([]drivers.ObjectNode, error) {
	const q = `
SELECT d.datname,
       pg_get_userbyid(d.datdba) AS owner,
       COALESCE(shobj_description(d.oid, 'pg_database'), '') AS comment
FROM pg_database d
WHERE NOT d.datistemplate
ORDER BY d.datname;`

	rows, err := s.pool.Query(ctx, q)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, owner, comment string
		if err := rows.Scan(&name, &owner, &comment); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		out = append(out, drivers.ObjectNode{
			ID:          "db:" + name,
			Kind:        "database",
			Name:        name,
			Owner:       owner,
			Comment:     comment,
			HasChildren: false,
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) listSchemas(ctx context.Context, includeSystem bool) ([]drivers.ObjectNode, error) {
	var q string
	if includeSystem {
		q = `
SELECT n.nspname,
       pg_get_userbyid(n.nspowner) AS owner,
       COALESCE(obj_description(n.oid, 'pg_namespace'), '') AS comment
FROM pg_namespace n
WHERE n.nspname NOT LIKE 'pg_toast%'
  AND n.nspname NOT LIKE 'pg_temp_%'
ORDER BY CASE WHEN n.nspname = 'public' THEN 0 ELSE 1 END, n.nspname;`
	} else {
		q = `
SELECT n.nspname,
       pg_get_userbyid(n.nspowner) AS owner,
       COALESCE(obj_description(n.oid, 'pg_namespace'), '') AS comment
FROM pg_namespace n
WHERE n.nspname NOT LIKE 'pg_%'
  AND n.nspname <> 'information_schema'
ORDER BY CASE WHEN n.nspname = 'public' THEN 0 ELSE 1 END, n.nspname;`
	}

	rows, err := s.pool.Query(ctx, q)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, owner, comment string
		if err := rows.Scan(&name, &owner, &comment); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		out = append(out, drivers.ObjectNode{
			ID:          "schema:" + name,
			Kind:        "schema",
			Schema:      name,
			Name:        name,
			Owner:       owner,
			Comment:     comment,
			HasChildren: true,
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) listRelations(ctx context.Context, schema, nodeKind string, relkinds []string) ([]drivers.ObjectNode, error) {
	if schema == "" {
		schema = "public"
	}
	const q = `
SELECT c.relname,
       pg_get_userbyid(c.relowner) AS owner,
       COALESCE(obj_description(c.oid, 'pg_class'), '') AS comment,
       c.reltuples::bigint AS row_est
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = $1
  AND c.relkind = ANY($2::text[])
ORDER BY c.relname;`

	rows, err := s.pool.Query(ctx, q, schema, relkinds)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	hasChildren := nodeKind == "table" || nodeKind == "view" || nodeKind == "materialized_view"
	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, owner, comment string
		var rowEst int64
		if err := rows.Scan(&name, &owner, &comment, &rowEst); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		extra := map[string]any{}
		if rowEst >= 0 {
			extra["row_estimate"] = rowEst
		}
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("%s:%s.%s", nodeKind, schema, name),
			Kind:        nodeKind,
			Schema:      schema,
			Name:        name,
			Owner:       owner,
			Comment:     comment,
			HasChildren: hasChildren,
			Extra:       extra,
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) listFunctions(ctx context.Context, schema string) ([]drivers.ObjectNode, error) {
	if schema == "" {
		schema = "public"
	}
	const q = `
SELECT p.proname,
       pg_get_function_identity_arguments(p.oid) AS args,
       CASE WHEN p.prokind = 'p' THEN 'procedure' ELSE 'function' END AS kind,
       pg_get_userbyid(p.proowner) AS owner,
       COALESCE(obj_description(p.oid, 'pg_proc'), '') AS comment
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = $1
  AND p.prokind IN ('f', 'p')
ORDER BY p.proname, args;`

	rows, err := s.pool.Query(ctx, q, schema)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, args, kind, owner, comment string
		if err := rows.Scan(&name, &args, &kind, &owner, &comment); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		sig := fmt.Sprintf("%s(%s)", name, args)
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("%s:%s.%s", kind, schema, sig),
			Kind:        kind,
			Schema:      schema,
			Name:        sig,
			Owner:       owner,
			Comment:     comment,
			HasChildren: false,
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) listTypes(ctx context.Context, schema string) ([]drivers.ObjectNode, error) {
	if schema == "" {
		schema = "public"
	}
	const q = `
SELECT t.typname,
       pg_get_userbyid(t.typowner) AS owner,
       COALESCE(obj_description(t.oid, 'pg_type'), '') AS comment,
       t.typtype::text AS typtype
FROM pg_type t
JOIN pg_namespace n ON n.oid = t.typnamespace
LEFT JOIN pg_class c ON c.oid = t.typrelid
WHERE n.nspname = $1
  AND t.typtype IN ('e', 'd', 'c', 'r')
  AND (c.oid IS NULL OR c.relkind = 'c')
ORDER BY t.typname;`

	rows, err := s.pool.Query(ctx, q, schema)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, owner, comment, typtype string
		if err := rows.Scan(&name, &owner, &comment, &typtype); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("type:%s.%s", schema, name),
			Kind:        "type",
			Schema:      schema,
			Name:        name,
			Owner:       owner,
			Comment:     comment,
			HasChildren: false,
			Extra:       map[string]any{"typtype": typtype},
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) listColumnsAsNodes(ctx context.Context, schema, table string) ([]drivers.ObjectNode, error) {
	cols, err := s.fetchColumns(ctx, schema, table)
	if err != nil {
		return nil, err
	}
	out := make([]drivers.ObjectNode, 0, len(cols))
	for _, c := range cols {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("column:%s.%s.%s", schema, table, c.Name),
			Kind:        "column",
			Schema:      schema,
			Name:        c.Name,
			Comment:     c.Comment,
			HasChildren: false,
			Extra: map[string]any{
				"data_type":   c.DataType,
				"nullable":    c.Nullable,
				"primary_key": c.PrimaryKey,
				"foreign_key": c.ForeignKey,
				"ref_schema":  c.RefSchema,
				"ref_table":   c.RefTable,
				"ref_column":  c.RefColumn,
				"default":     c.Default,
			},
		})
	}
	return out, nil
}

func (s *Session) listIndexesAsNodes(ctx context.Context, schema, table string) ([]drivers.ObjectNode, error) {
	idxs, err := s.fetchIndexes(ctx, schema, table)
	if err != nil {
		return nil, err
	}
	out := make([]drivers.ObjectNode, 0, len(idxs))
	for _, idx := range idxs {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("index:%s.%s.%s", schema, table, idx.Name),
			Kind:        "index",
			Schema:      schema,
			Name:        idx.Name,
			HasChildren: false,
			Extra: map[string]any{
				"unique":     idx.Unique,
				"primary":    idx.Primary,
				"method":     idx.Method,
				"definition": idx.Definition,
			},
		})
	}
	return out, nil
}

func (s *Session) listConstraintsAsNodes(ctx context.Context, schema, table string) ([]drivers.ObjectNode, error) {
	cons, err := s.fetchConstraints(ctx, schema, table)
	if err != nil {
		return nil, err
	}
	out := make([]drivers.ObjectNode, 0, len(cons))
	for _, con := range cons {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("constraint:%s.%s.%s", schema, table, con.Name),
			Kind:        "constraint",
			Schema:      schema,
			Name:        con.Name,
			HasChildren: false,
			Extra: map[string]any{
				"type":        con.Type,
				"columns":     con.Columns,
				"ref_schema":  con.RefSchema,
				"ref_table":   con.RefTable,
				"ref_columns": con.RefColumns,
				"definition":  con.Definition,
			},
		})
	}
	return out, nil
}

// DescribeObject inspects full metadata and DDL/definition for a PostgreSQL object.
func (s *Session) DescribeObject(ctx context.Context, kind, schema, name string) (*drivers.ObjectDetails, error) {
	if schema == "" {
		schema = "public"
	}
	k := strings.ToLower(strings.TrimSpace(kind))
	if k == "" {
		k = "table"
	}

	if k == "function" || k == "procedure" {
		return s.describeFunction(ctx, k, schema, name)
	}

	const metaQ = `
SELECT c.oid,
       c.relkind::text,
       pg_get_userbyid(c.relowner) AS owner,
       COALESCE(obj_description(c.oid, 'pg_class'), '') AS comment,
       c.reltuples::bigint AS row_est,
       CASE WHEN c.relkind IN ('r','p','m') THEN pg_size_pretty(pg_total_relation_size(c.oid)) ELSE '' END AS total_size,
       CASE WHEN c.relkind IN ('r','p','m') THEN pg_size_pretty(pg_relation_size(c.oid)) ELSE '' END AS table_size,
       CASE WHEN c.relkind IN ('r','p','m') THEN pg_size_pretty(pg_indexes_size(c.oid)) ELSE '' END AS index_size
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = $1 AND c.relname = $2;`

	var oid uint32
	var relkind, owner, comment, totalSize, tableSize, indexSize string
	var rowEst int64
	err := s.pool.QueryRow(ctx, metaQ, schema, name).Scan(
		&oid, &relkind, &owner, &comment, &rowEst, &totalSize, &tableSize, &indexSize,
	)
	if err != nil {
		return nil, wrapPGError(err, metaQ, s.redactor)
	}

	actualKind := relkindToKind(relkind)
	details := &drivers.ObjectDetails{
		Kind:      actualKind,
		Schema:    schema,
		Name:      name,
		Owner:     owner,
		Comment:   comment,
		TotalSize: totalSize,
		TableSize: tableSize,
		IndexSize: indexSize,
	}
	if rowEst >= 0 {
		re := rowEst
		details.RowEstimate = &re
	}

	if actualKind == "table" || actualKind == "view" || actualKind == "materialized_view" {
		cols, err := s.fetchColumns(ctx, schema, name)
		if err != nil {
			return nil, err
		}
		details.Columns = cols
	}
	if actualKind == "table" || actualKind == "materialized_view" {
		idxs, err := s.fetchIndexes(ctx, schema, name)
		if err != nil {
			return nil, err
		}
		details.Indexes = idxs
	}
	if actualKind == "table" {
		cons, err := s.fetchConstraints(ctx, schema, name)
		if err != nil {
			return nil, err
		}
		details.Constraints = cons
		details.Definition = reconstructTableDDL(schema, name, details.Columns, details.Constraints, details.Indexes)
		details.Reconstructed = true
	} else if actualKind == "view" || actualKind == "materialized_view" {
		var viewDef sql.NullString
		_ = s.pool.QueryRow(ctx, `SELECT pg_get_viewdef($1::oid, true)`, oid).Scan(&viewDef)
		if viewDef.Valid {
			qName, _ := security.QuoteQualified(schema, name)
			prefix := "CREATE OR REPLACE VIEW"
			if actualKind == "materialized_view" {
				prefix = "CREATE MATERIALIZED VIEW"
			}
			details.Definition = fmt.Sprintf("-- Definition from pg_get_viewdef\n%s %s AS\n%s", prefix, qName, strings.TrimSpace(viewDef.String))
			details.Reconstructed = false
		}
	}

	return details, nil
}

func (s *Session) describeFunction(ctx context.Context, kind, schema, name string) (*drivers.ObjectDetails, error) {
	// name may be "func_name(arg1, arg2)" or plain "func_name"
	baseName := name
	argFilter := ""
	if idx := strings.IndexByte(name, '('); idx >= 0 && strings.HasSuffix(name, ")") {
		baseName = name[:idx]
		argFilter = name[idx+1 : len(name)-1]
	}

	const q = `
SELECT p.oid,
       pg_get_userbyid(p.proowner) AS owner,
       COALESCE(obj_description(p.oid, 'pg_proc'), '') AS comment,
       pg_get_functiondef(p.oid) AS def
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = $1
  AND p.proname = $2
  AND ($3 = '' OR pg_get_function_identity_arguments(p.oid) = $3)
LIMIT 1;`

	var oid uint32
	var owner, comment, def string
	if err := s.pool.QueryRow(ctx, q, schema, baseName, argFilter).Scan(&oid, &owner, &comment, &def); err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	return &drivers.ObjectDetails{
		Kind:          kind,
		Schema:        schema,
		Name:          name,
		Owner:         owner,
		Comment:       comment,
		Definition:    def,
		Reconstructed: false,
	}, nil
}

func (s *Session) fetchColumns(ctx context.Context, schema, table string) ([]drivers.ColumnDetail, error) {
	const q = `
SELECT a.attnum,
       a.attname,
       format_type(a.atttypid, a.atttypmod) AS data_type,
       NOT a.attnotnull AS nullable,
       COALESCE(pg_get_expr(ad.adbin, ad.adrelid), '') AS col_default,
       EXISTS (
         SELECT 1
         FROM pg_index i
         WHERE i.indrelid = c.oid
           AND i.indisprimary
           AND a.attnum = ANY(i.indkey)
       ) AS is_pk,
       COALESCE(a.attidentity::text, '') AS identity,
       COALESCE(col_description(c.oid, a.attnum), '') AS comment
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
WHERE n.nspname = $1
  AND c.relname = $2
  AND a.attnum > 0
  AND NOT a.attisdropped
ORDER BY a.attnum;`

	rows, err := s.pool.Query(ctx, q, schema, table)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	cols := make([]drivers.ColumnDetail, 0)
	for rows.Next() {
		var c drivers.ColumnDetail
		if err := rows.Scan(&c.Position, &c.Name, &c.DataType, &c.Nullable, &c.Default, &c.PrimaryKey, &c.Identity, &c.Comment); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		if c.Identity == "\x00" {
			c.Identity = ""
		}
		cols = append(cols, c)
	}
	if err := rows.Err(); err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}

	// Enrich columns with exact foreign key targets from pg_constraint (contype = 'f').
	const fkQ = `
SELECT a.attname AS col_name,
       COALESCE(rn.nspname, '') AS ref_schema,
       COALESCE(rc.relname, '') AS ref_table,
       COALESCE(ra.attname, '') AS ref_col
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN unnest(con.conkey) WITH ORDINALITY AS ck(attnum, ord) ON true
JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ck.attnum
LEFT JOIN pg_class rc ON rc.oid = con.confrelid
LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace
LEFT JOIN unnest(con.confkey) WITH ORDINALITY AS fk(attnum, ord) ON fk.ord = ck.ord
LEFT JOIN pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = fk.attnum
WHERE n.nspname = $1 AND c.relname = $2 AND con.contype = 'f';`
	if fkRows, fkErr := s.pool.Query(ctx, fkQ, schema, table); fkErr == nil {
		type fkRef struct {
			refSchema string
			refTable  string
			refCol    string
		}
		fkMap := make(map[string]fkRef)
		for fkRows.Next() {
			var colName, rSch, rTbl, rCol string
			if err := fkRows.Scan(&colName, &rSch, &rTbl, &rCol); err == nil {
				fkMap[colName] = fkRef{refSchema: rSch, refTable: rTbl, refCol: rCol}
			}
		}
		fkRows.Close()
		for i := range cols {
			if ref, ok := fkMap[cols[i].Name]; ok {
				cols[i].ForeignKey = true
				cols[i].RefSchema = ref.refSchema
				cols[i].RefTable = ref.refTable
				cols[i].RefColumn = ref.refCol
			}
		}
	}
	return cols, nil
}

func (s *Session) fetchConstraints(ctx context.Context, schema, table string) ([]drivers.ConstraintDetail, error) {
	const q = `
SELECT con.conname,
       con.contype::text,
       pg_get_constraintdef(con.oid, true) AS definition,
       COALESCE(
         (SELECT array_agg(a.attname ORDER BY ord.n)
          FROM unnest(con.conkey) WITH ORDINALITY AS ord(attnum, n)
          JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ord.attnum),
         ARRAY[]::text[]
       ) AS cols,
       COALESCE(rn.nspname, '') AS ref_schema,
       COALESCE(rc.relname, '') AS ref_table,
       COALESCE(
         (SELECT array_agg(a.attname ORDER BY ord.n)
          FROM unnest(con.confkey) WITH ORDINALITY AS ord(attnum, n)
          JOIN pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = ord.attnum),
         ARRAY[]::text[]
       ) AS ref_cols
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_class rc ON rc.oid = con.confrelid
LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace
WHERE n.nspname = $1 AND c.relname = $2
ORDER BY CASE con.contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 WHEN 'f' THEN 2 ELSE 3 END, con.conname;`

	rows, err := s.pool.Query(ctx, q, schema, table)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	cons := make([]drivers.ConstraintDetail, 0)
	for rows.Next() {
		var c drivers.ConstraintDetail
		var contype string
		if err := rows.Scan(&c.Name, &contype, &c.Definition, &c.Columns, &c.RefSchema, &c.RefTable, &c.RefColumns); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		c.Type = contypeToLabel(contype)
		cons = append(cons, c)
	}
	return cons, wrapPGError(rows.Err(), q, s.redactor)
}

func (s *Session) fetchIndexes(ctx context.Context, schema, table string) ([]drivers.IndexDetail, error) {
	const q = `
SELECT ic.relname AS index_name,
       i.indisunique,
       i.indisprimary,
       am.amname AS method,
       pg_get_indexdef(i.indexrelid) AS definition
FROM pg_index i
JOIN pg_class tc ON tc.oid = i.indrelid
JOIN pg_namespace n ON n.oid = tc.relnamespace
JOIN pg_class ic ON ic.oid = i.indexrelid
JOIN pg_am am ON am.oid = ic.relam
WHERE n.nspname = $1 AND tc.relname = $2
ORDER BY i.indisprimary DESC, ic.relname;`

	rows, err := s.pool.Query(ctx, q, schema, table)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	idxs := make([]drivers.IndexDetail, 0)
	for rows.Next() {
		var idx drivers.IndexDetail
		if err := rows.Scan(&idx.Name, &idx.Unique, &idx.Primary, &idx.Method, &idx.Definition); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		idxs = append(idxs, idx)
	}
	return idxs, wrapPGError(rows.Err(), q, s.redactor)
}

// FindTables searches tables, views, and materialized views across schemas.
func (s *Session) FindTables(ctx context.Context, pattern string, includeSystem bool, limit int) ([]drivers.TableSummary, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	likePattern := "%" + strings.TrimSpace(pattern) + "%"

	var q string
	if includeSystem {
		q = `
SELECT n.nspname,
       c.relname,
       c.relkind::text,
       c.reltuples::bigint,
       COALESCE(obj_description(c.oid, 'pg_class'), '')
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p', 'v', 'm')
  AND n.nspname NOT LIKE 'pg_toast%'
  AND n.nspname NOT LIKE 'pg_temp_%'
  AND (n.nspname || '.' || c.relname) ILIKE $1
ORDER BY CASE WHEN n.nspname = 'public' THEN 0 ELSE 1 END, n.nspname, c.relname
LIMIT $2;`
	} else {
		q = `
SELECT n.nspname,
       c.relname,
       c.relkind::text,
       c.reltuples::bigint,
       COALESCE(obj_description(c.oid, 'pg_class'), '')
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p', 'v', 'm')
  AND n.nspname NOT LIKE 'pg_%'
  AND n.nspname <> 'information_schema'
  AND (n.nspname || '.' || c.relname) ILIKE $1
ORDER BY CASE WHEN n.nspname = 'public' THEN 0 ELSE 1 END, n.nspname, c.relname
LIMIT $2;`
	}

	rows, err := s.pool.Query(ctx, q, likePattern, limit)
	if err != nil {
		return nil, wrapPGError(err, q, s.redactor)
	}
	defer rows.Close()

	out := make([]drivers.TableSummary, 0)
	for rows.Next() {
		var schema, name, relkind, comment string
		var rowEst int64
		if err := rows.Scan(&schema, &name, &relkind, &rowEst, &comment); err != nil {
			return nil, wrapPGError(err, q, s.redactor)
		}
		var estPtr *int64
		if rowEst >= 0 {
			re := rowEst
			estPtr = &re
		}
		out = append(out, drivers.TableSummary{
			Schema:      schema,
			Name:        name,
			Kind:        relkindToKind(relkind),
			RowEstimate: estPtr,
			Comment:     comment,
		})
	}
	return out, wrapPGError(rows.Err(), q, s.redactor)
}

// GenerateSQL produces safely quoted PostgreSQL templates (browse, select, insert, update, delete, create, drop).
func (s *Session) GenerateSQL(ctx context.Context, kind, schema, name, action string, limit int) (string, error) {
	if schema == "" {
		schema = "public"
	}
	if limit <= 0 {
		limit = 100
	}
	qRel, err := security.QuoteQualified(schema, name)
	if err != nil {
		return "", err
	}

	act := strings.ToLower(strings.TrimSpace(action))
	switch act {
	case "browse", "select":
		cols, err := s.fetchColumns(ctx, schema, name)
		if err != nil {
			return "", err
		}
		colList := "*"
		pkCols := make([]string, 0)
		if len(cols) > 0 {
			quoted := make([]string, 0, len(cols))
			for _, c := range cols {
				qc := security.MustQuoteIdent(c.Name)
				quoted = append(quoted, qc)
				if c.PrimaryKey {
					pkCols = append(pkCols, qc)
				}
			}
			colList = strings.Join(quoted, ", ")
		}
		orderClause := ""
		if len(pkCols) > 0 {
			orderClause = "\nORDER BY " + strings.Join(pkCols, ", ")
		}
		return fmt.Sprintf("SELECT %s\nFROM %s%s\nLIMIT %d;", colList, qRel, orderClause, limit), nil

	case "insert":
		cols, err := s.fetchColumns(ctx, schema, name)
		if err != nil {
			return "", err
		}
		colNames := make([]string, 0, len(cols))
		placeholders := make([]string, 0, len(cols))
		for i, c := range cols {
			colNames = append(colNames, security.MustQuoteIdent(c.Name))
			placeholders = append(placeholders, fmt.Sprintf("$%d /* %s: %s */", i+1, c.Name, c.DataType))
		}
		return fmt.Sprintf("INSERT INTO %s (\n  %s\n)\nVALUES (\n  %s\n);",
			qRel, strings.Join(colNames, ",\n  "), strings.Join(placeholders, ",\n  ")), nil

	case "update":
		cols, err := s.fetchColumns(ctx, schema, name)
		if err != nil {
			return "", err
		}
		sets := make([]string, 0)
		wheres := make([]string, 0)
		paramIdx := 1
		for _, c := range cols {
			if !c.PrimaryKey {
				sets = append(sets, fmt.Sprintf("  %s = $%d", security.MustQuoteIdent(c.Name), paramIdx))
				paramIdx++
			}
		}
		for _, c := range cols {
			if c.PrimaryKey {
				wheres = append(wheres, fmt.Sprintf("%s = $%d", security.MustQuoteIdent(c.Name), paramIdx))
				paramIdx++
			}
		}
		if len(sets) == 0 {
			sets = append(sets, "  /* column = $1 */")
		}
		whereClause := "/* condition */"
		if len(wheres) > 0 {
			whereClause = strings.Join(wheres, " AND ")
		}
		return fmt.Sprintf("UPDATE %s\nSET\n%s\nWHERE %s;", qRel, strings.Join(sets, ",\n"), whereClause), nil

	case "delete":
		cols, err := s.fetchColumns(ctx, schema, name)
		if err != nil {
			return "", err
		}
		wheres := make([]string, 0)
		paramIdx := 1
		for _, c := range cols {
			if c.PrimaryKey {
				wheres = append(wheres, fmt.Sprintf("%s = $%d", security.MustQuoteIdent(c.Name), paramIdx))
				paramIdx++
			}
		}
		whereClause := "/* specify WHERE condition before executing */"
		if len(wheres) > 0 {
			whereClause = strings.Join(wheres, " AND ")
		}
		return fmt.Sprintf("DELETE FROM %s\nWHERE %s;", qRel, whereClause), nil

	case "drop":
		objType := "TABLE"
		switch strings.ToLower(kind) {
		case "view":
			objType = "VIEW"
		case "materialized_view":
			objType = "MATERIALIZED VIEW"
		case "sequence":
			objType = "SEQUENCE"
		case "function":
			objType = "FUNCTION"
		case "procedure":
			objType = "PROCEDURE"
		}
		return fmt.Sprintf("-- Review carefully before executing\nDROP %s %s;", objType, qRel), nil

	case "create", "definition":
		det, err := s.DescribeObject(ctx, kind, schema, name)
		if err != nil {
			return "", err
		}
		return det.Definition, nil

	default:
		return "", fmt.Errorf("unsupported SQL generation action %q", action)
	}
}

func reconstructTableDDL(schema, name string, cols []drivers.ColumnDetail, cons []drivers.ConstraintDetail, idxs []drivers.IndexDetail) string {
	var b strings.Builder
	qRel := security.MustQuoteIdent(schema) + "." + security.MustQuoteIdent(name)
	b.WriteString("-- Reconstructed DDL (generated from pg_catalog; may not reproduce original DDL verbatim)\n")
	b.WriteString("CREATE TABLE ")
	b.WriteString(qRel)
	b.WriteString(" (\n")

	lines := make([]string, 0, len(cols)+len(cons))
	for _, c := range cols {
		var line strings.Builder
		line.WriteString("  ")
		line.WriteString(security.MustQuoteIdent(c.Name))
		line.WriteString(" ")
		line.WriteString(c.DataType)
		if c.Default != "" {
			line.WriteString(" DEFAULT ")
			line.WriteString(c.Default)
		}
		if !c.Nullable {
			line.WriteString(" NOT NULL")
		}
		lines = append(lines, line.String())
	}
	for _, con := range cons {
		lines = append(lines, fmt.Sprintf("  CONSTRAINT %s %s", security.MustQuoteIdent(con.Name), con.Definition))
	}
	b.WriteString(strings.Join(lines, ",\n"))
	b.WriteString("\n);\n")

	for _, idx := range idxs {
		if idx.Primary {
			continue
		}
		b.WriteString("\n")
		b.WriteString(idx.Definition)
		b.WriteString(";\n")
	}
	return b.String()
}

func relkindToKind(rk string) string {
	switch rk {
	case "r", "p":
		return "table"
	case "v":
		return "view"
	case "m":
		return "materialized_view"
	case "S":
		return "sequence"
	case "i", "I":
		return "index"
	default:
		return "table"
	}
}

func contypeToLabel(ct string) string {
	switch ct {
	case "p":
		return "PRIMARY KEY"
	case "f":
		return "FOREIGN KEY"
	case "u":
		return "UNIQUE"
	case "c":
		return "CHECK"
	case "x":
		return "EXCLUSION"
	default:
		return ct
	}
}
