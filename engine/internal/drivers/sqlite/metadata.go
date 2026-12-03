package sqlite

import (
	"context"
	"database/sql"
	"fmt"
	"sort"
	"strings"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/security"
)

// ListObjects lazily discovers SQLite catalog objects (schemas/attached DBs, tables, views, triggers, columns, indexes, constraints).
func (s *Session) ListObjects(ctx context.Context, kind, schema, parent string, includeSystem bool) ([]drivers.ObjectNode, error) {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "databases", "schemas", "":
		return s.listSchemas(ctx, includeSystem)
	case "tables":
		return s.listMasterObjects(ctx, schema, "table", includeSystem)
	case "views":
		return s.listMasterObjects(ctx, schema, "view", includeSystem)
	case "triggers":
		return s.listMasterObjects(ctx, schema, "trigger", includeSystem)
	case "columns":
		return s.listColumnsAsNodes(ctx, schema, parent)
	case "indexes":
		return s.listIndexesAsNodes(ctx, schema, parent)
	case "constraints":
		return s.listConstraintsAsNodes(ctx, schema, parent)
	case "materialized_views", "functions", "sequences", "types":
		return []drivers.ObjectNode{}, nil
	default:
		return nil, fmt.Errorf("unsupported sqlite object kind %q", kind)
	}
}

// validateSchema checks schema against PRAGMA database_list so every schema identifier is guaranteed valid.
func (s *Session) validateSchema(ctx context.Context, schema string) (string, error) {
	target := strings.TrimSpace(schema)
	if target == "" {
		target = "main"
	}
	rows, err := s.db.QueryContext(ctx, `PRAGMA database_list`)
	if err != nil {
		return "", wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	for rows.Next() {
		var seq int
		var name, file string
		if err := rows.Scan(&seq, &name, &file); err != nil {
			return "", wrapSQLiteError(err, s.redactor)
		}
		if strings.EqualFold(name, target) {
			return name, nil
		}
	}
	if err := rows.Err(); err != nil {
		return "", wrapSQLiteError(err, s.redactor)
	}
	return "", fmt.Errorf("unknown sqlite schema %q", target)
}

func (s *Session) listSchemas(ctx context.Context, includeSystem bool) ([]drivers.ObjectNode, error) {
	rows, err := s.db.QueryContext(ctx, `PRAGMA database_list`)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var seq int
		var name, file string
		if err := rows.Scan(&seq, &name, &file); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		if !includeSystem && strings.EqualFold(name, "temp") {
			continue
		}
		extra := map[string]any{}
		if file != "" {
			extra["file"] = file
		}
		out = append(out, drivers.ObjectNode{
			ID:          "schema:" + name,
			Kind:        "schema",
			Schema:      name,
			Name:        name,
			HasChildren: true,
			Extra:       extra,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	return out, nil
}

func (s *Session) listMasterObjects(ctx context.Context, schema, objType string, includeSystem bool) ([]drivers.ObjectNode, error) {
	sch, err := s.validateSchema(ctx, schema)
	if err != nil {
		return nil, err
	}
	qSch := security.MustQuoteIdent(sch)

	var q string
	if includeSystem {
		q = fmt.Sprintf(`SELECT name, COALESCE(tbl_name, ''), COALESCE(sql, '') FROM %s.sqlite_master WHERE type = ? ORDER BY name`, qSch)
	} else {
		q = fmt.Sprintf(`SELECT name, COALESCE(tbl_name, ''), COALESCE(sql, '') FROM %s.sqlite_master WHERE type = ? AND name NOT LIKE 'sqlite_%%' ORDER BY name`, qSch)
	}

	rows, err := s.db.QueryContext(ctx, q, objType)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	hasChildren := objType == "table" || objType == "view"
	out := make([]drivers.ObjectNode, 0)
	for rows.Next() {
		var name, tblName, ddl string
		if err := rows.Scan(&name, &tblName, &ddl); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		extra := map[string]any{}
		if objType == "trigger" && tblName != "" {
			extra["table"] = tblName
		}
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("%s:%s.%s", objType, sch, name),
			Kind:        objType,
			Schema:      sch,
			Name:        name,
			HasChildren: hasChildren,
			Extra:       extra,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	return out, nil
}

func (s *Session) listColumnsAsNodes(ctx context.Context, schema, table string) ([]drivers.ObjectNode, error) {
	cols, err := s.fetchColumns(ctx, schema, table)
	if err != nil {
		return nil, err
	}
	sch := schema
	if sch == "" {
		sch = "main"
	}
	out := make([]drivers.ObjectNode, 0, len(cols))
	for _, c := range cols {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("column:%s.%s.%s", sch, table, c.Name),
			Kind:        "column",
			Schema:      sch,
			Name:        c.Name,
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
	sch := schema
	if sch == "" {
		sch = "main"
	}
	out := make([]drivers.ObjectNode, 0, len(idxs))
	for _, idx := range idxs {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("index:%s.%s.%s", sch, table, idx.Name),
			Kind:        "index",
			Schema:      sch,
			Name:        idx.Name,
			HasChildren: false,
			Extra: map[string]any{
				"unique":     idx.Unique,
				"primary":    idx.Primary,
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
	sch := schema
	if sch == "" {
		sch = "main"
	}
	out := make([]drivers.ObjectNode, 0, len(cons))
	for _, con := range cons {
		out = append(out, drivers.ObjectNode{
			ID:          fmt.Sprintf("constraint:%s.%s.%s", sch, table, con.Name),
			Kind:        "constraint",
			Schema:      sch,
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

// DescribeObject inspects columns, constraints, indexes, and verbatim DDL from sqlite_master.
func (s *Session) DescribeObject(ctx context.Context, kind, schema, name string) (*drivers.ObjectDetails, error) {
	sch, err := s.validateSchema(ctx, schema)
	if err != nil {
		return nil, err
	}
	qSch := security.MustQuoteIdent(sch)

	var objType, tblName string
	var ddl sql.NullString
	q := fmt.Sprintf(`SELECT type, COALESCE(tbl_name, ''), sql FROM %s.sqlite_master WHERE name = ? LIMIT 1`, qSch)
	if err := s.db.QueryRowContext(ctx, q, name).Scan(&objType, &tblName, &ddl); err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}

	details := &drivers.ObjectDetails{
		Kind:          objType,
		Schema:        sch,
		Name:          name,
		Reconstructed: false,
	}
	if ddl.Valid && strings.TrimSpace(ddl.String) != "" {
		def := strings.TrimSpace(ddl.String)
		if !strings.HasSuffix(def, ";") {
			def += ";"
		}
		details.Definition = def
	}
	if objType == "trigger" && tblName != "" {
		details.Comment = "on table " + tblName
	}

	if objType == "table" || objType == "view" {
		cols, err := s.fetchColumns(ctx, sch, name)
		if err != nil {
			return nil, err
		}
		details.Columns = cols
	}
	if objType == "table" {
		idxs, err := s.fetchIndexes(ctx, sch, name)
		if err != nil {
			return nil, err
		}
		details.Indexes = idxs

		cons, err := s.fetchConstraints(ctx, sch, name)
		if err != nil {
			return nil, err
		}
		details.Constraints = cons
	}

	return details, nil
}

func (s *Session) fetchColumns(ctx context.Context, schema, table string) ([]drivers.ColumnDetail, error) {
	sch, err := s.validateSchema(ctx, schema)
	if err != nil {
		return nil, err
	}
	q := fmt.Sprintf(`PRAGMA %s.table_xinfo(%s)`, security.MustQuoteIdent(sch), security.MustQuoteIdent(table))
	rows, err := s.db.QueryContext(ctx, q)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	cols := make([]drivers.ColumnDetail, 0)
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull int
		var dflt sql.NullString
		var pk int
		var hidden int
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk, &hidden); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		// hidden == 1 are internal hidden columns (e.g. virtual table hidden cols); 0=normal, 2=virtual generated, 3=stored generated
		if hidden == 1 {
			continue
		}
		dt := strings.TrimSpace(colType)
		if dt == "" {
			dt = "ANY"
		}
		c := drivers.ColumnDetail{
			Position:   cid + 1,
			Name:       name,
			DataType:   dt,
			Nullable:   notNull == 0,
			PrimaryKey: pk > 0,
		}
		if dflt.Valid {
			c.Default = dflt.String
		}
		if hidden == 2 {
			c.Comment = "generated (virtual)"
		} else if hidden == 3 {
			c.Comment = "generated (stored)"
		}
		cols = append(cols, c)
	}
	if err := rows.Err(); err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}

	// Enrich columns with exact foreign key references via PRAGMA foreign_key_list (zero guessing).
	fkQ := fmt.Sprintf(`PRAGMA %s.foreign_key_list(%s)`, security.MustQuoteIdent(sch), security.MustQuoteIdent(table))
	if fkRows, err := s.db.QueryContext(ctx, fkQ); err == nil {
		type fkRef struct {
			refTable string
			refCol   string
		}
		fkMap := make(map[string]fkRef)
		for fkRows.Next() {
			var id, seq int
			var refTable, fromCol, onUpdate, onDelete, match string
			var toCol sql.NullString
			if err := fkRows.Scan(&id, &seq, &refTable, &fromCol, &toCol, &onUpdate, &onDelete, &match); err == nil {
				fkMap[strings.ToLower(fromCol)] = fkRef{
					refTable: refTable,
					refCol:   toCol.String,
				}
			}
		}
		_ = fkRows.Close()
		for i := range cols {
			if ref, ok := fkMap[strings.ToLower(cols[i].Name)]; ok {
				cols[i].ForeignKey = true
				cols[i].RefSchema = sch
				cols[i].RefTable = ref.refTable
				cols[i].RefColumn = ref.refCol
			}
		}
	}
	return cols, nil
}

func (s *Session) fetchIndexes(ctx context.Context, schema, table string) ([]drivers.IndexDetail, error) {
	sch, err := s.validateSchema(ctx, schema)
	if err != nil {
		return nil, err
	}
	qSch := security.MustQuoteIdent(sch)
	q := fmt.Sprintf(`PRAGMA %s.index_list(%s)`, qSch, security.MustQuoteIdent(table))
	rows, err := s.db.QueryContext(ctx, q)
	if err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}
	defer func() { _ = rows.Close() }()

	type rawIdx struct {
		name    string
		unique  bool
		origin  string
		partial bool
	}
	raws := make([]rawIdx, 0)
	for rows.Next() {
		var seq, unique, partial int
		var name, origin string
		if err := rows.Scan(&seq, &name, &unique, &origin, &partial); err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		raws = append(raws, rawIdx{
			name:    name,
			unique:  unique != 0,
			origin:  origin,
			partial: partial != 0,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, wrapSQLiteError(err, s.redactor)
	}

	idxs := make([]drivers.IndexDetail, 0, len(raws))
	for _, r := range raws {
		var ddl sql.NullString
		ddlQ := fmt.Sprintf(`SELECT sql FROM %s.sqlite_master WHERE type = 'index' AND name = ?`, qSch)
		_ = s.db.QueryRowContext(ctx, ddlQ, r.name).Scan(&ddl)

		def := strings.TrimSpace(ddl.String)
		if def == "" {
			// Autoindex (PRIMARY KEY or UNIQUE constraint) — build readable definition from index_info.
			idxCols := s.fetchIndexColumns(ctx, sch, r.name)
			kindLabel := "INDEX"
			if r.origin == "pk" {
				kindLabel = "PRIMARY KEY"
			} else if r.unique {
				kindLabel = "UNIQUE INDEX"
			}
			def = fmt.Sprintf("-- autoindex (%s) on (%s)", kindLabel, strings.Join(idxCols, ", "))
		}
		idxs = append(idxs, drivers.IndexDetail{
			Name:       r.name,
			Unique:     r.unique,
			Primary:    r.origin == "pk",
			Method:     "btree",
			Definition: def,
		})
	}
	return idxs, nil
}

func (s *Session) fetchIndexColumns(ctx context.Context, sch, idxName string) []string {
	q := fmt.Sprintf(`PRAGMA %s.index_info(%s)`, security.MustQuoteIdent(sch), security.MustQuoteIdent(idxName))
	rows, err := s.db.QueryContext(ctx, q)
	if err != nil {
		return nil
	}
	defer func() { _ = rows.Close() }()

	cols := make([]string, 0)
	for rows.Next() {
		var seqno, cid int
		var name sql.NullString
		if err := rows.Scan(&seqno, &cid, &name); err == nil && name.Valid {
			cols = append(cols, security.MustQuoteIdent(name.String))
		}
	}
	return cols
}

func (s *Session) fetchConstraints(ctx context.Context, schema, table string) ([]drivers.ConstraintDetail, error) {
	sch, err := s.validateSchema(ctx, schema)
	if err != nil {
		return nil, err
	}
	qSch := security.MustQuoteIdent(sch)
	cons := make([]drivers.ConstraintDetail, 0)

	// 1. Primary key columns ordered by pk position from table_info.
	type pkCol struct {
		pos  int
		name string
	}
	pkCols := make([]pkCol, 0)
	tiQ := fmt.Sprintf(`PRAGMA %s.table_info(%s)`, qSch, security.MustQuoteIdent(table))
	if tiRows, err := s.db.QueryContext(ctx, tiQ); err == nil {
		for tiRows.Next() {
			var cid, notNull, pk int
			var name, colType string
			var dflt sql.NullString
			if err := tiRows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err == nil && pk > 0 {
				pkCols = append(pkCols, pkCol{pos: pk, name: name})
			}
		}
		_ = tiRows.Close()
	}
	if len(pkCols) > 0 {
		sort.Slice(pkCols, func(i, j int) bool { return pkCols[i].pos < pkCols[j].pos })
		names := make([]string, len(pkCols))
		quoted := make([]string, len(pkCols))
		for i, c := range pkCols {
			names[i] = c.name
			quoted[i] = security.MustQuoteIdent(c.name)
		}
		cons = append(cons, drivers.ConstraintDetail{
			Name:       table + "_pkey",
			Type:       "PRIMARY KEY",
			Columns:    names,
			Definition: fmt.Sprintf("PRIMARY KEY (%s)", strings.Join(quoted, ", ")),
		})
	}

	// 2. Unique constraints (index_list origin == 'u').
	ilQ := fmt.Sprintf(`PRAGMA %s.index_list(%s)`, qSch, security.MustQuoteIdent(table))
	if ilRows, err := s.db.QueryContext(ctx, ilQ); err == nil {
		var uniqNames []string
		for ilRows.Next() {
			var seq, unique, partial int
			var name, origin string
			if err := ilRows.Scan(&seq, &name, &unique, &origin, &partial); err == nil && origin == "u" {
				uniqNames = append(uniqNames, name)
			}
		}
		_ = ilRows.Close()
		for _, uname := range uniqNames {
			cols := s.fetchIndexColumns(ctx, sch, uname)
			cons = append(cons, drivers.ConstraintDetail{
				Name:       uname,
				Type:       "UNIQUE",
				Columns:    cols,
				Definition: fmt.Sprintf("UNIQUE (%s)", strings.Join(cols, ", ")),
			})
		}
	}

	// 3. Foreign keys from PRAGMA foreign_key_list.
	fkQ := fmt.Sprintf(`PRAGMA %s.foreign_key_list(%s)`, qSch, security.MustQuoteIdent(table))
	if fkRows, err := s.db.QueryContext(ctx, fkQ); err == nil {
		type fkGroup struct {
			id       int
			refTable string
			fromCols []string
			toCols   []string
			onUpdate string
			onDelete string
		}
		groups := make(map[int]*fkGroup)
		order := make([]int, 0)
		for fkRows.Next() {
			var id, seq int
			var refTable, fromCol string
			var toCol sql.NullString
			var onUpdate, onDelete, match string
			if err := fkRows.Scan(&id, &seq, &refTable, &fromCol, &toCol, &onUpdate, &onDelete, &match); err == nil {
				g, ok := groups[id]
				if !ok {
					g = &fkGroup{id: id, refTable: refTable, onUpdate: onUpdate, onDelete: onDelete}
					groups[id] = g
					order = append(order, id)
				}
				g.fromCols = append(g.fromCols, fromCol)
				if toCol.Valid && toCol.String != "" {
					g.toCols = append(g.toCols, toCol.String)
				}
			}
		}
		_ = fkRows.Close()

		for _, id := range order {
			g := groups[id]
			qFrom := make([]string, len(g.fromCols))
			for i, c := range g.fromCols {
				qFrom[i] = security.MustQuoteIdent(c)
			}
			def := fmt.Sprintf("FOREIGN KEY (%s) REFERENCES %s", strings.Join(qFrom, ", "), security.MustQuoteIdent(g.refTable))
			if len(g.toCols) > 0 {
				qTo := make([]string, len(g.toCols))
				for i, c := range g.toCols {
					qTo[i] = security.MustQuoteIdent(c)
				}
				def += fmt.Sprintf(" (%s)", strings.Join(qTo, ", "))
			}
			if g.onDelete != "" && g.onDelete != "NO ACTION" {
				def += " ON DELETE " + g.onDelete
			}
			if g.onUpdate != "" && g.onUpdate != "NO ACTION" {
				def += " ON UPDATE " + g.onUpdate
			}
			cons = append(cons, drivers.ConstraintDetail{
				Name:       fmt.Sprintf("fk_%s_%d", table, id),
				Type:       "FOREIGN KEY",
				Columns:    g.fromCols,
				RefSchema:  sch,
				RefTable:   g.refTable,
				RefColumns: g.toCols,
				Definition: def,
			})
		}
	}

	return cons, nil
}

// FindTables searches tables and views across attached SQLite schemas.
func (s *Session) FindTables(ctx context.Context, pattern string, includeSystem bool, limit int) ([]drivers.TableSummary, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	schemas, err := s.listSchemas(ctx, includeSystem)
	if err != nil {
		return nil, err
	}

	needle := strings.ToLower(strings.TrimSpace(pattern))
	out := make([]drivers.TableSummary, 0)

	for _, sch := range schemas {
		qSch := security.MustQuoteIdent(sch.Name)
		var q string
		if includeSystem {
			q = fmt.Sprintf(`SELECT name, type FROM %s.sqlite_master WHERE type IN ('table', 'view') ORDER BY name`, qSch)
		} else {
			q = fmt.Sprintf(`SELECT name, type FROM %s.sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%%' ORDER BY name`, qSch)
		}
		rows, err := s.db.QueryContext(ctx, q)
		if err != nil {
			return nil, wrapSQLiteError(err, s.redactor)
		}
		for rows.Next() {
			var name, typ string
			if err := rows.Scan(&name, &typ); err != nil {
				_ = rows.Close()
				return nil, wrapSQLiteError(err, s.redactor)
			}
			full := strings.ToLower(sch.Name + "." + name)
			if needle != "" && !strings.Contains(full, needle) && !strings.Contains(strings.ToLower(name), needle) {
				continue
			}
			out = append(out, drivers.TableSummary{
				Schema: sch.Name,
				Name:   name,
				Kind:   typ,
			})
			if len(out) >= limit {
				_ = rows.Close()
				return out, nil
			}
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, wrapSQLiteError(err, s.redactor)
		}
		_ = rows.Close()
	}

	return out, nil
}

// GenerateSQL produces safely quoted SQLite SQL templates (browse, select, insert, update, delete, create, drop).
func (s *Session) GenerateSQL(ctx context.Context, kind, schema, name, action string, limit int) (string, error) {
	sch := strings.TrimSpace(schema)
	if sch == "" {
		sch = "main"
	}
	if limit <= 0 {
		limit = 100
	}

	var qRel string
	if strings.EqualFold(sch, "main") {
		qRel = security.MustQuoteIdent(name)
	} else {
		var err error
		qRel, err = security.QuoteQualified(sch, name)
		if err != nil {
			return "", err
		}
	}

	act := strings.ToLower(strings.TrimSpace(action))
	switch act {
	case "browse", "select":
		cols, err := s.fetchColumns(ctx, sch, name)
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
		cols, err := s.fetchColumns(ctx, sch, name)
		if err != nil {
			return "", err
		}
		colNames := make([]string, 0, len(cols))
		placeholders := make([]string, 0, len(cols))
		for _, c := range cols {
			colNames = append(colNames, security.MustQuoteIdent(c.Name))
			placeholders = append(placeholders, fmt.Sprintf("? /* %s: %s */", c.Name, c.DataType))
		}
		return fmt.Sprintf("INSERT INTO %s (\n  %s\n)\nVALUES (\n  %s\n);",
			qRel, strings.Join(colNames, ",\n  "), strings.Join(placeholders, ",\n  ")), nil

	case "update":
		cols, err := s.fetchColumns(ctx, sch, name)
		if err != nil {
			return "", err
		}
		sets := make([]string, 0)
		wheres := make([]string, 0)
		for _, c := range cols {
			if !c.PrimaryKey {
				sets = append(sets, fmt.Sprintf("  %s = ? /* %s */", security.MustQuoteIdent(c.Name), c.DataType))
			} else {
				wheres = append(wheres, fmt.Sprintf("%s = ?", security.MustQuoteIdent(c.Name)))
			}
		}
		if len(sets) == 0 {
			sets = append(sets, "  /* column = ? */")
		}
		whereClause := "/* condition */"
		if len(wheres) > 0 {
			whereClause = strings.Join(wheres, " AND ")
		}
		return fmt.Sprintf("UPDATE %s\nSET\n%s\nWHERE %s;", qRel, strings.Join(sets, ",\n"), whereClause), nil

	case "delete":
		cols, err := s.fetchColumns(ctx, sch, name)
		if err != nil {
			return "", err
		}
		wheres := make([]string, 0)
		for _, c := range cols {
			if c.PrimaryKey {
				wheres = append(wheres, fmt.Sprintf("%s = ?", security.MustQuoteIdent(c.Name)))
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
		case "trigger":
			objType = "TRIGGER"
		case "index":
			objType = "INDEX"
		}
		return fmt.Sprintf("-- Review carefully before executing\nDROP %s %s;", objType, qRel), nil

	case "create", "definition":
		det, err := s.DescribeObject(ctx, kind, sch, name)
		if err != nil {
			return "", err
		}
		return det.Definition, nil

	default:
		return "", fmt.Errorf("unsupported SQL generation action %q", action)
	}
}
