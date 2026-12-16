package drivers

import (
	"context"
	"fmt"
	"strings"
	"sync"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/values"
)

// Capabilities declares which features a database driver supports.
type Capabilities struct {
	ReadOnlyEnforcement  bool `json:"readonly_enforcement"`
	Explain              bool `json:"explain"`
	ExplainJSON          bool `json:"explain_json"`
	Catalogs             bool `json:"catalogs,omitempty"`
	Schemas              bool `json:"schemas"`
	Views                bool `json:"views"`
	MaterializedViews    bool `json:"materialized_views"`
	Functions            bool `json:"functions"`
	Sequences            bool `json:"sequences"`
	Types                bool `json:"types"`
	Triggers             bool `json:"triggers"`
	Cancellation         bool `json:"cancellation"`
	ParameterizedQueries bool `json:"parameterized_queries"`
	StreamingExport      bool `json:"streaming_export"`
}

// DBErrorDetail captures structured database diagnostic details (e.g., PostgreSQL PgError).
type DBErrorDetail struct {
	Code           string `json:"code,omitempty"`
	Severity       string `json:"severity,omitempty"`
	Message        string `json:"message"`
	Detail         string `json:"detail,omitempty"`
	Hint           string `json:"hint,omitempty"`
	Position       int32  `json:"position,omitempty"`
	Line           int    `json:"line,omitempty"`
	Col            int    `json:"col,omitempty"`
	Where          string `json:"where,omitempty"`
	SchemaName     string `json:"schema_name,omitempty"`
	TableName      string `json:"table_name,omitempty"`
	ColumnName     string `json:"column_name,omitempty"`
	ConstraintName string `json:"constraint_name,omitempty"`
}

// DBError wraps a structured DBErrorDetail as a Go error.
type DBError struct {
	Detail DBErrorDetail
	Cause  error
}

func (e *DBError) Error() string {
	if e == nil {
		return ""
	}
	if e.Detail.Code != "" {
		return fmt.Sprintf("[%s] %s", e.Detail.Code, e.Detail.Message)
	}
	return e.Detail.Message
}

func (e *DBError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Cause
}

// ResultStream streams result rows from an active query.
type ResultStream interface {
	Columns() []values.Column
	NextBatch(ctx context.Context, batchSize int) (rows [][]values.Cell, hasMore bool, err error)
	CommandTag() string
	RowsAffected() int64
	Close() error
}

// ObjectNode represents a browsable node in the schema explorer tree.
type ObjectNode struct {
	ID          string         `json:"id"`
	Kind        string         `json:"kind"` // catalog, database, schema, table, view, materialized_view, function, procedure, sequence, type, column, index, constraint
	Catalog     string         `json:"catalog,omitempty"`
	Schema      string         `json:"schema,omitempty"`
	Name        string         `json:"name"`
	Owner       string         `json:"owner,omitempty"`
	Comment     string         `json:"comment,omitempty"`
	HasChildren bool           `json:"has_children"`
	Extra       map[string]any `json:"extra,omitempty"`
}

// ColumnDetail describes a table/view column in detail.
type ColumnDetail struct {
	Position   int    `json:"position"`
	Name       string `json:"name"`
	DataType   string `json:"data_type"`
	Nullable   bool   `json:"nullable"`
	Default    string `json:"default,omitempty"`
	PrimaryKey bool   `json:"primary_key"`
	ForeignKey bool   `json:"foreign_key,omitempty"`
	RefSchema  string `json:"ref_schema,omitempty"`
	RefTable   string `json:"ref_table,omitempty"`
	RefColumn  string `json:"ref_column,omitempty"`
	Identity   string `json:"identity,omitempty"`
	Comment    string `json:"comment,omitempty"`
}

// ConstraintDetail describes a table constraint (PK, FK, UNIQUE, CHECK).
type ConstraintDetail struct {
	Name       string   `json:"name"`
	Type       string   `json:"type"` // PRIMARY KEY, FOREIGN KEY, UNIQUE, CHECK, EXCLUSION
	Columns    []string `json:"columns,omitempty"`
	RefSchema  string   `json:"ref_schema,omitempty"`
	RefTable   string   `json:"ref_table,omitempty"`
	RefColumns []string `json:"ref_columns,omitempty"`
	Definition string   `json:"definition,omitempty"`
}

// IndexDetail describes a table index.
type IndexDetail struct {
	Name       string `json:"name"`
	Unique     bool   `json:"unique"`
	Primary    bool   `json:"primary"`
	Method     string `json:"method,omitempty"`
	Definition string `json:"definition"`
}

// ObjectDetails holds full inspection metadata for a database object.
type ObjectDetails struct {
	Kind          string             `json:"kind"`
	Catalog       string             `json:"catalog,omitempty"`
	Schema        string             `json:"schema,omitempty"`
	Name          string             `json:"name"`
	Owner         string             `json:"owner,omitempty"`
	Comment       string             `json:"comment,omitempty"`
	Columns       []ColumnDetail     `json:"columns,omitempty"`
	Constraints   []ConstraintDetail `json:"constraints,omitempty"`
	Indexes       []IndexDetail      `json:"indexes,omitempty"`
	RowEstimate   *int64             `json:"row_estimate,omitempty"`
	TotalSize     string             `json:"total_size,omitempty"`
	TableSize     string             `json:"table_size,omitempty"`
	IndexSize     string             `json:"index_size,omitempty"`
	Definition    string             `json:"definition,omitempty"`
	Reconstructed bool               `json:"reconstructed"`
	Extra         map[string]any     `json:"extra,omitempty"`
}

// TableSummary is a lightweight entry returned by FindTables.
type TableSummary struct {
	Catalog     string `json:"catalog,omitempty"`
	Schema      string `json:"schema"`
	Name        string `json:"name"`
	Kind        string `json:"kind"` // table, view, materialized_view
	RowEstimate *int64 `json:"row_estimate,omitempty"`
	Comment     string `json:"comment,omitempty"`
}

// ExplainResult holds EXPLAIN output.
type ExplainResult struct {
	Format    string `json:"format"` // text or json
	PlanText  string `json:"plan_text,omitempty"`
	PlanJSON  any    `json:"plan_json,omitempty"`
	Analyzed  bool   `json:"analyzed"`
	ElapsedMS int64  `json:"elapsed_ms"`
}

// Session represents an open logical connection to a database.
type Session interface {
	ID() string
	Profile() profiles.Profile
	Summary() profiles.Summary
	Capabilities() Capabilities
	Ping(ctx context.Context) error
	Close() error

	QueryStream(ctx context.Context, sql string, args ...any) (ResultStream, error)
	Explain(ctx context.Context, sql string, analyze bool, formatJSON bool) (*ExplainResult, error)

	ListObjects(ctx context.Context, kind, schema, parent string, includeSystem bool) ([]ObjectNode, error)
	DescribeObject(ctx context.Context, kind, schema, name string) (*ObjectDetails, error)
	FindTables(ctx context.Context, pattern string, includeSystem bool, limit int) ([]TableSummary, error)
	GenerateSQL(ctx context.Context, kind, schema, name, action string, limit int) (string, error)
}

// CatalogMetadata is implemented by sessions that can browse multiple catalogs.
// ListObjects with kind "catalogs" discovers catalogs on those sessions.
type CatalogMetadata interface {
	ListObjectsInCatalog(ctx context.Context, catalog, kind, schema, parent string, includeSystem bool) ([]ObjectNode, error)
}

// CatalogInspection supports inspecting and generating queries for qualified objects.
type CatalogInspection interface {
	DescribeObjectInCatalog(ctx context.Context, catalog, kind, schema, name string) (*ObjectDetails, error)
	GenerateSQLInCatalog(ctx context.Context, catalog, kind, schema, name, action string, limit int) (string, error)
}

// NoticeEvent represents a PostgreSQL server NOTICE / WARNING emitted during a session.
type NoticeEvent struct {
	ConnectionID string `json:"connection_id"`
	Severity     string `json:"severity"`
	Code         string `json:"code,omitempty"`
	Message      string `json:"message"`
	Detail       string `json:"detail,omitempty"`
	Hint         string `json:"hint,omitempty"`
	Where        string `json:"where,omitempty"`
	Timestamp    string `json:"timestamp"`
}

// OpenOptions provides runtime dependencies when opening a driver session.
type OpenOptions struct {
	Redactor  *security.Redactor
	Keychain  auth.KeychainStore
	OnNotice  func(NoticeEvent)
	OnWarning func(string)
}

// Driver opens sessions for a database dialect.
type Driver interface {
	Name() string
	Capabilities() Capabilities
	Open(ctx context.Context, id string, profile profiles.Profile, opts OpenOptions) (Session, error)
}

// Registry maps driver names to implementations.
type Registry struct {
	mu      sync.RWMutex
	drivers map[string]Driver
}

// NewRegistry creates an empty driver registry.
func NewRegistry() *Registry {
	return &Registry{drivers: make(map[string]Driver)}
}

// Register adds a driver under one or more canonical names.
func (r *Registry) Register(d Driver, aliases ...string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.drivers[strings.ToLower(d.Name())] = d
	for _, a := range aliases {
		r.drivers[strings.ToLower(a)] = d
	}
}

// Get retrieves a driver by name.
func (r *Registry) Get(name string) (Driver, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	d, ok := r.drivers[strings.ToLower(strings.TrimSpace(name))]
	if !ok {
		return nil, fmt.Errorf("unknown database driver %q", name)
	}
	return d, nil
}
