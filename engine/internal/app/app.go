package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"qaero.nvim/engine/internal/auth"
	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/drivers/databricks"
	"qaero.nvim/engine/internal/drivers/postgres"
	"qaero.nvim/engine/internal/drivers/sqlite"
	"qaero.nvim/engine/internal/history"
	"qaero.nvim/engine/internal/metadata"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/query"
	"qaero.nvim/engine/internal/rpc"
	"qaero.nvim/engine/internal/security"
	"qaero.nvim/engine/internal/sqlparse"
	"qaero.nvim/engine/internal/transfer"
)

// Build metadata injected via -ldflags.
var (
	Version   = "0.4.0"
	Commit    = "unknown"
	BuildDate = "unknown"
)

// Options configures optional engine dependencies (useful for tests).
type Options struct {
	Keychain auth.KeychainStore
	DataDir  string
}

// App coordinates the RPC server, database sessions, queries, metadata cache, history, profiles, and exports.
type App struct {
	server     *rpc.Server
	redactor   *security.Redactor
	keychain   auth.KeychainStore
	registry   *drivers.Registry
	databricks *databricks.Driver
	cache      *metadata.Cache
	queries    *query.Manager
	exports    *transfer.Manager

	mu        sync.RWMutex
	sessions  map[string]drivers.Session
	history   *history.Store
	store     *profiles.Store
	connSeq   atomic.Uint64
	inited    bool
	profileMu sync.Mutex
}

// New constructs an App wired to in/out/errOut streams using system defaults.
func New(in io.Reader, out io.Writer, errOut io.Writer) *App {
	return NewWithOptions(in, out, errOut, Options{})
}

// NewWithOptions constructs an App with injectable KeychainStore and DataDir.
func NewWithOptions(in io.Reader, out io.Writer, errOut io.Writer, opts Options) *App {
	redactor := security.NewRedactor()
	srv := rpc.NewServer(in, out, errOut, redactor.Redact)

	kc := opts.Keychain
	if kc == nil {
		kc = auth.NewSystemKeychain()
	}
	store, err := profiles.NewStore(opts.DataDir)
	if err != nil {
		srv.Logf("warning: failed to initialize default profile store: %v", err)
	}

	reg := drivers.NewRegistry()
	reg.Register(postgres.NewDriver(), "postgresql", "pg")
	reg.Register(sqlite.NewDriver(), "sqlite3")
	dbx := databricks.NewDriver()
	reg.Register(dbx)

	a := &App{
		server:     srv,
		redactor:   redactor,
		keychain:   kc,
		registry:   reg,
		databricks: dbx,
		cache:      metadata.NewCache(60*time.Second, 256),
		sessions:   make(map[string]drivers.Session),
		store:      store,
	}

	a.queries = query.NewManager(16, nil, func(ev query.StateEvent) {
		_ = srv.Notify("query.state", ev)
	})
	a.exports = transfer.NewManager(func(ev transfer.ExportResult) {
		_ = srv.Notify("export.progress", ev)
	})

	a.registerMethods()
	return a
}

// Serve runs the JSON-RPC server until shutdown or EOF and cleans up all sessions/resources.
func (a *App) Serve(ctx context.Context) error {
	defer a.Close()
	return a.server.Serve(ctx)
}

// Close releases all queries, exports, database sessions, and local history handle.
func (a *App) Close() {
	a.exports.CancelAll()
	a.queries.CloseAll()

	a.mu.Lock()
	sessions := make([]drivers.Session, 0, len(a.sessions))
	for id, s := range a.sessions {
		sessions = append(sessions, s)
		delete(a.sessions, id)
	}
	hist := a.history
	a.history = nil
	a.mu.Unlock()

	for _, s := range sessions {
		_ = s.Close()
	}
	a.cache.Invalidate("")
	if hist != nil {
		_ = hist.Close()
	}
}

func (a *App) registerMethods() {
	a.server.Register("engine.initialize", a.handleInitialize)
	a.server.Register("engine.ping", a.handlePing)
	a.server.Register("engine.shutdown", a.handleShutdown)

	a.server.Register("connection.open", a.handleConnectionOpen)
	a.server.Register("connection.close", a.handleConnectionClose)
	a.server.Register("connection.test", a.handleConnectionTest)
	a.server.Register("connection.forget_signin", a.handleForgetSignIn)
	a.server.Register("connection.list", a.handleConnectionList)

	a.server.Register("profile.list", a.handleProfileList)
	a.server.Register("profile.save", a.handleProfileSave)
	a.server.Register("profile.delete", a.handleProfileDelete)
	a.server.Register("profile.parse_url", a.handleProfileParseURL)
	a.server.Register("profile.scan_dotenv", a.handleProfileScanDotenv)
	a.server.Register("profile.trust_project", a.handleProfileTrustProject)

	a.server.Register("sql.split", a.handleSQLSplit)
	a.server.Register("sql.statement_at", a.handleSQLStatementAt)
	a.server.Register("sql.inspect_mutation", a.handleSQLInspectMutation)

	a.server.Register("query.start", a.handleQueryStart)
	a.server.Register("query.next", a.handleQueryNext)
	a.server.Register("query.cancel", a.handleQueryCancel)
	a.server.Register("query.close", a.handleQueryClose)
	a.server.Register("query.explain", a.handleQueryExplain)

	a.server.Register("metadata.list", a.handleMetadataList)
	a.server.Register("metadata.describe", a.handleMetadataDescribe)
	a.server.Register("metadata.refresh", a.handleMetadataRefresh)
	a.server.Register("metadata.find_tables", a.handleMetadataFindTables)
	a.server.Register("metadata.generate_sql", a.handleMetadataGenerateSQL)

	a.server.Register("history.search", a.handleHistorySearch)
	a.server.Register("history.favorite", a.handleHistoryFavorite)
	a.server.Register("history.save_favorite", a.handleHistorySaveFavorite)
	a.server.Register("history.delete", a.handleHistoryDelete)
	a.server.Register("history.clear", a.handleHistoryClear)

	a.server.Register("export.start", a.handleExportStart)
	a.server.Register("export.cancel", a.handleExportCancel)
	a.server.Register("export.status", a.handleExportStatus)
}

type initializeParams struct {
	ClientName      string         `json:"client_name,omitempty"`
	ClientVersion   string         `json:"client_version,omitempty"`
	ProtocolVersion string         `json:"protocol_version,omitempty"`
	DataDir         string         `json:"data_dir,omitempty"`
	History         history.Config `json:"history,omitempty"`
}

func (a *App) handleInitialize(_ context.Context, raw json.RawMessage) (any, error) {
	var p initializeParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}

	a.mu.Lock()
	defer a.mu.Unlock()

	if p.DataDir != "" {
		if st, err := profiles.NewStore(p.DataDir); err == nil {
			a.store = st
		} else {
			a.server.Logf("failed to open profile store in %s: %v", p.DataDir, err)
		}
	}

	if a.history != nil {
		_ = a.history.Close()
		a.history = nil
	}
	if p.History.Enabled {
		store, err := history.Open(p.History, a.redactor)
		if err != nil {
			a.server.Logf("failed to initialize history store: %v", err)
		} else {
			a.history = store
			a.queries.SetHistory(store)
		}
	} else {
		a.queries.SetHistory(nil)
	}
	a.inited = true

	histPath := ""
	histEnabled := false
	if a.history != nil && a.history.Enabled() {
		histEnabled = true
		histPath = a.history.Path()
	}

	storePath := ""
	if a.store != nil {
		storePath = a.store.UserStorePath()
	}

	return map[string]any{
		"engine_name":        "qaero-engine",
		"engine_version":     Version,
		"commit":             Commit,
		"build_date":         BuildDate,
		"protocol_version":   rpc.ProtocolVersion,
		"drivers":            []string{"postgres", "sqlite", "databricks"},
		"history_enabled":    histEnabled,
		"history_path":       histPath,
		"keychain_available": a.keychain != nil && a.keychain.Available(),
		"keychain_backend":   a.keychainBackend(),
		"profile_store_path": storePath,
	}, nil
}

func (a *App) keychainBackend() string {
	if a.keychain == nil {
		return "unavailable"
	}
	return a.keychain.Backend()
}

func (a *App) handlePing(_ context.Context, _ json.RawMessage) (any, error) {
	return map[string]any{
		"ok":        true,
		"timestamp": time.Now().UTC().Format(time.RFC3339),
	}, nil
}

func (a *App) handleShutdown(_ context.Context, _ json.RawMessage) (any, error) {
	a.Close()
	a.server.Stop()
	return map[string]any{"shutdown": true}, nil
}

type connOpenParams struct {
	ConnectionID string           `json:"connection_id,omitempty"`
	Profile      profiles.Profile `json:"profile"`
}

func (a *App) handleConnectionOpen(ctx context.Context, raw json.RawMessage) (any, error) {
	var p connOpenParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if p.Profile.Name == "" {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, "profile.name is required")
	}
	if p.Profile.Driver == "" {
		if strings.TrimSpace(p.Profile.Path) != "" {
			p.Profile.Driver = "sqlite"
		} else {
			p.Profile.Driver = "postgres"
		}
	}

	drv, err := a.registry.Get(p.Profile.Driver)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeUnsupported, err.Error())
	}

	connID := strings.TrimSpace(p.ConnectionID)
	if connID == "" {
		connID = fmt.Sprintf("conn-%d-%s", a.connSeq.Add(1), sanitizeID(p.Profile.Name))
	}

	sess, err := drv.Open(ctx, connID, p.Profile, drivers.OpenOptions{
		Redactor:  a.redactor,
		Keychain:  a.keychain,
		OnWarning: a.connectionWarning,
		OnNotice: func(ev drivers.NoticeEvent) {
			_ = a.server.Notify("query.notice", ev)
		},
	})
	if err != nil {
		return nil, mapDriverError(err)
	}

	// Replace any previous session with the same ID cleanly.
	a.mu.Lock()
	old := a.sessions[connID]
	a.sessions[connID] = sess
	a.mu.Unlock()
	if old != nil {
		a.queries.CloseByConnection(connID)
		a.cache.Invalidate(connID)
		_ = old.Close()
	}

	return map[string]any{
		"connection_id": connID,
		"summary":       sess.Summary(),
		"capabilities":  sess.Capabilities(),
	}, nil
}

type connIDParams struct {
	ConnectionID string `json:"connection_id"`
}

func (a *App) handleConnectionClose(_ context.Context, raw json.RawMessage) (any, error) {
	var p connIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	return map[string]any{"closed": a.closeConnection(p.ConnectionID), "connection_id": p.ConnectionID}, nil
}

func (a *App) closeConnection(id string) bool {
	a.mu.Lock()
	sess, ok := a.sessions[id]
	if ok {
		delete(a.sessions, id)
	}
	a.mu.Unlock()

	if !ok {
		return false
	}
	a.queries.CloseByConnection(id)
	a.cache.Invalidate(id)
	_ = sess.Close()
	return true
}

func (a *App) handleConnectionTest(ctx context.Context, raw json.RawMessage) (any, error) {
	var p connOpenParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if p.Profile.Driver == "" {
		if strings.TrimSpace(p.Profile.Path) != "" {
			p.Profile.Driver = "sqlite"
		} else {
			p.Profile.Driver = "postgres"
		}
	}
	drv, err := a.registry.Get(p.Profile.Driver)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeUnsupported, err.Error())
	}
	start := time.Now()
	sess, err := drv.Open(ctx, "test-conn", p.Profile, drivers.OpenOptions{
		Redactor:  a.redactor,
		Keychain:  a.keychain,
		OnWarning: a.connectionWarning,
	})
	if err != nil {
		return nil, mapDriverError(err)
	}
	defer func() { _ = sess.Close() }()
	return map[string]any{
		"ok":         true,
		"latency_ms": time.Since(start).Milliseconds(),
		"summary":    sess.Summary(),
	}, nil
}

func (a *App) handleConnectionList(_ context.Context, _ json.RawMessage) (any, error) {
	a.mu.RLock()
	out := make([]profiles.Summary, 0, len(a.sessions))
	for _, s := range a.sessions {
		out = append(out, s.Summary())
	}
	a.mu.RUnlock()
	sort.Slice(out, func(i, j int) bool {
		return out[i].Name < out[j].Name
	})
	return map[string]any{"connections": out}, nil
}

type sqlSplitParams struct {
	SQL string `json:"sql"`
}

func (a *App) handleSQLSplit(_ context.Context, raw json.RawMessage) (any, error) {
	var p sqlSplitParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	return sqlparse.Split(p.SQL), nil
}

type sqlStmtAtParams struct {
	SQL  string `json:"sql"`
	Line int    `json:"line"`
	Col  int    `json:"col"`
}

func (a *App) handleSQLStatementAt(_ context.Context, raw json.RawMessage) (any, error) {
	var p sqlStmtAtParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	stmt, uncertain, reason := sqlparse.StatementAt(p.SQL, p.Line, p.Col)
	return map[string]any{
		"statement": stmt,
		"uncertain": uncertain,
		"reason":    reason,
	}, nil
}

func (a *App) handleSQLInspectMutation(_ context.Context, raw json.RawMessage) (any, error) {
	var p sqlSplitParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	kind, isMut := sqlparse.DetectMutationKind(p.SQL)
	return map[string]any{
		"is_mutation": isMut,
		"kind":        kind,
		"advisory":    true,
	}, nil
}

func (a *App) handleQueryStart(ctx context.Context, raw json.RawMessage) (any, error) {
	var req query.StartRequest
	if err := rpc.DecodeParams(raw, &req); err != nil {
		return nil, err
	}
	sess, err := a.getSession(req.ConnectionID)
	if err != nil {
		return nil, err
	}
	resp, err := a.queries.Start(ctx, sess, req)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidParams, err.Error())
	}
	return resp, nil
}

func (a *App) handleQueryNext(ctx context.Context, raw json.RawMessage) (any, error) {
	var req query.NextRequest
	if err := rpc.DecodeParams(raw, &req); err != nil {
		return nil, err
	}
	resp, err := a.queries.Next(ctx, req)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeNotFound, err.Error())
	}
	return resp, nil
}

type queryIDParams struct {
	QueryID string `json:"query_id"`
}

func (a *App) handleQueryCancel(_ context.Context, raw json.RawMessage) (any, error) {
	var p queryIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	state, err := a.queries.Cancel(p.QueryID)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeNotFound, err.Error())
	}
	return map[string]any{"query_id": p.QueryID, "state": state}, nil
}

func (a *App) handleQueryClose(_ context.Context, raw json.RawMessage) (any, error) {
	var p queryIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	_ = a.queries.Close(p.QueryID)
	return map[string]any{"closed": true, "query_id": p.QueryID}, nil
}

type explainParams struct {
	ConnectionID string `json:"connection_id"`
	SQL          string `json:"sql"`
	Analyze      bool   `json:"analyze,omitempty"`
	FormatJSON   bool   `json:"format_json,omitempty"`
	TimeoutMS    int    `json:"timeout_ms,omitempty"`
}

func (a *App) handleQueryExplain(ctx context.Context, raw json.RawMessage) (any, error) {
	var p explainParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	sess, err := a.getSession(p.ConnectionID)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(p.SQL) == "" {
		return nil, rpc.NewError(rpc.CodeInvalidParams, "sql is required")
	}
	timeout := 30 * time.Second
	if p.TimeoutMS > 0 {
		timeout = time.Duration(p.TimeoutMS) * time.Millisecond
	}
	ectx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	res, err := sess.Explain(ectx, p.SQL, p.Analyze, p.FormatJSON)
	if err != nil {
		return nil, mapDriverError(err)
	}
	return res, nil
}

type metadataListParams struct {
	ConnectionID  string `json:"connection_id"`
	Kind          string `json:"kind"` // catalogs, databases, schemas, tables, views, materialized_views, functions, sequences, types, columns, indexes, constraints
	Catalog       string `json:"catalog,omitempty"`
	Schema        string `json:"schema,omitempty"`
	Parent        string `json:"parent,omitempty"`
	IncludeSystem bool   `json:"include_system,omitempty"`
	ForceRefresh  bool   `json:"force_refresh,omitempty"`
}

func (a *App) handleMetadataList(ctx context.Context, raw json.RawMessage) (any, error) {
	var p metadataListParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	sess, err := a.getSession(p.ConnectionID)
	if err != nil {
		return nil, err
	}

	cacheKey := fmt.Sprintf("list:%q:%q:%q:%q:%v", p.Kind, p.Catalog, p.Schema, p.Parent, p.IncludeSystem)
	if !p.ForceRefresh {
		if cached, ok := a.cache.Get(p.ConnectionID, cacheKey); ok {
			return map[string]any{"objects": cached, "cached": true}, nil
		}
	}

	mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var objs []drivers.ObjectNode
	if p.Catalog == "" {
		objs, err = sess.ListObjects(mctx, p.Kind, p.Schema, p.Parent, p.IncludeSystem)
	} else if browser, ok := sess.(drivers.CatalogMetadata); ok {
		objs, err = browser.ListObjectsInCatalog(mctx, p.Catalog, p.Kind, p.Schema, p.Parent, p.IncludeSystem)
	} else {
		return nil, rpc.NewError(rpc.CodeUnsupported, "the connection does not support catalog-scoped metadata")
	}
	if err != nil {
		return nil, mapDriverError(err)
	}
	a.cache.Set(p.ConnectionID, cacheKey, objs)
	return map[string]any{"objects": objs, "cached": false}, nil
}

type metadataDescribeParams struct {
	ConnectionID string `json:"connection_id"`
	Kind         string `json:"kind,omitempty"`
	Catalog      string `json:"catalog,omitempty"`
	Schema       string `json:"schema,omitempty"`
	Name         string `json:"name"`
	ForceRefresh bool   `json:"force_refresh,omitempty"`
}

func (a *App) handleMetadataDescribe(ctx context.Context, raw json.RawMessage) (any, error) {
	var p metadataDescribeParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	sess, err := a.getSession(p.ConnectionID)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(p.Name) == "" {
		return nil, rpc.NewError(rpc.CodeInvalidParams, "name is required")
	}

	cacheKey := fmt.Sprintf("desc:%q:%q:%q:%q", p.Kind, p.Catalog, p.Schema, p.Name)
	if !p.ForceRefresh {
		if cached, ok := a.cache.Get(p.ConnectionID, cacheKey); ok {
			return map[string]any{"details": cached, "cached": true}, nil
		}
	}

	mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var det *drivers.ObjectDetails
	if p.Catalog == "" {
		det, err = sess.DescribeObject(mctx, p.Kind, p.Schema, p.Name)
	} else if browser, ok := sess.(drivers.CatalogInspection); ok {
		det, err = browser.DescribeObjectInCatalog(mctx, p.Catalog, p.Kind, p.Schema, p.Name)
	} else {
		return nil, rpc.NewError(rpc.CodeUnsupported, "the connection does not support catalog-scoped metadata")
	}
	if err != nil {
		return nil, mapDriverError(err)
	}
	a.cache.Set(p.ConnectionID, cacheKey, det)
	return map[string]any{"details": det, "cached": false}, nil
}

func (a *App) handleMetadataRefresh(_ context.Context, raw json.RawMessage) (any, error) {
	var p connIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	a.cache.Invalidate(p.ConnectionID)
	return map[string]any{"refreshed": true, "connection_id": p.ConnectionID}, nil
}

type findTablesParams struct {
	ConnectionID  string `json:"connection_id"`
	Pattern       string `json:"pattern,omitempty"`
	IncludeSystem bool   `json:"include_system,omitempty"`
	Limit         int    `json:"limit,omitempty"`
}

func (a *App) handleMetadataFindTables(ctx context.Context, raw json.RawMessage) (any, error) {
	var p findTablesParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	sess, err := a.getSession(p.ConnectionID)
	if err != nil {
		return nil, err
	}
	mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	tables, err := sess.FindTables(mctx, p.Pattern, p.IncludeSystem, p.Limit)
	if err != nil {
		return nil, mapDriverError(err)
	}
	return map[string]any{"tables": tables}, nil
}

type generateSQLParams struct {
	ConnectionID string `json:"connection_id"`
	Kind         string `json:"kind,omitempty"`
	Catalog      string `json:"catalog,omitempty"`
	Schema       string `json:"schema,omitempty"`
	Name         string `json:"name"`
	Action       string `json:"action"` // browse, select, insert, update, delete, create, drop
	Limit        int    `json:"limit,omitempty"`
}

func (a *App) handleMetadataGenerateSQL(ctx context.Context, raw json.RawMessage) (any, error) {
	var p generateSQLParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	sess, err := a.getSession(p.ConnectionID)
	if err != nil {
		return nil, err
	}
	mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var sqlText string
	if p.Catalog == "" {
		sqlText, err = sess.GenerateSQL(mctx, p.Kind, p.Schema, p.Name, p.Action, p.Limit)
	} else if browser, ok := sess.(drivers.CatalogInspection); ok {
		sqlText, err = browser.GenerateSQLInCatalog(mctx, p.Catalog, p.Kind, p.Schema, p.Name, p.Action, p.Limit)
	} else {
		return nil, rpc.NewError(rpc.CodeUnsupported, "the connection does not support catalog-scoped metadata")
	}
	if err != nil {
		return nil, mapDriverError(err)
	}
	return map[string]any{"sql": sqlText}, nil
}

type historySearchParams struct {
	Query         string `json:"query,omitempty"`
	ProfileName   string `json:"profile_name,omitempty"`
	FavoritesOnly bool   `json:"favorites_only,omitempty"`
	Limit         int    `json:"limit,omitempty"`
}

func (a *App) handleHistorySearch(ctx context.Context, raw json.RawMessage) (any, error) {
	var p historySearchParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	a.mu.RLock()
	h := a.history
	a.mu.RUnlock()
	if h == nil || !h.Enabled() {
		return map[string]any{"entries": []history.Entry{}, "enabled": false}, nil
	}
	entries, err := h.Search(ctx, p.Query, p.ProfileName, p.FavoritesOnly, p.Limit)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	return map[string]any{"entries": entries, "enabled": true}, nil
}

type historyFavoriteParams struct {
	ID       int64  `json:"id"`
	Favorite bool   `json:"favorite"`
	Title    string `json:"title,omitempty"`
	Tags     string `json:"tags,omitempty"`
}

func (a *App) handleHistoryFavorite(ctx context.Context, raw json.RawMessage) (any, error) {
	var p historyFavoriteParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	a.mu.RLock()
	h := a.history
	a.mu.RUnlock()
	if h == nil || !h.Enabled() {
		return nil, rpc.NewError(rpc.CodeUnsupported, "history is disabled")
	}
	if err := h.SetFavorite(ctx, p.ID, p.Favorite, p.Title, p.Tags); err != nil {
		return nil, rpc.NewError(rpc.CodeNotFound, err.Error())
	}
	return map[string]any{"ok": true, "id": p.ID, "favorite": p.Favorite}, nil
}

type historySaveFavoriteParams struct {
	ProfileName  string `json:"profile_name,omitempty"`
	Environment  string `json:"environment,omitempty"`
	DatabaseName string `json:"database_name,omitempty"`
	Title        string `json:"title"`
	SQL          string `json:"sql"`
	Tags         string `json:"tags,omitempty"`
}

func (a *App) handleHistorySaveFavorite(ctx context.Context, raw json.RawMessage) (any, error) {
	var p historySaveFavoriteParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if strings.TrimSpace(p.SQL) == "" {
		return nil, rpc.NewError(rpc.CodeInvalidParams, "sql is required")
	}
	a.mu.RLock()
	h := a.history
	a.mu.RUnlock()
	if h == nil || !h.Enabled() {
		return nil, rpc.NewError(rpc.CodeUnsupported, "history is disabled")
	}
	id, err := h.Record(ctx, history.Entry{
		ProfileName:  p.ProfileName,
		Environment:  p.Environment,
		DatabaseName: p.DatabaseName,
		SQL:          p.SQL,
		Status:       "ok",
		IsFavorite:   true,
		Title:        strings.TrimSpace(p.Title),
		Tags:         strings.TrimSpace(p.Tags),
	})
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	return map[string]any{"ok": true, "id": id}, nil
}

type historyDeleteParams struct {
	ID int64 `json:"id"`
}

func (a *App) handleHistoryDelete(ctx context.Context, raw json.RawMessage) (any, error) {
	var p historyDeleteParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	a.mu.RLock()
	h := a.history
	a.mu.RUnlock()
	if h == nil || !h.Enabled() {
		return map[string]any{"deleted": false}, nil
	}
	deleted, err := h.Delete(ctx, p.ID)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	return map[string]any{"deleted": deleted, "id": p.ID}, nil
}

type historyClearParams struct {
	ProfileName   string `json:"profile_name,omitempty"`
	KeepFavorites bool   `json:"keep_favorites,omitempty"`
}

func (a *App) handleHistoryClear(ctx context.Context, raw json.RawMessage) (any, error) {
	var p historyClearParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	a.mu.RLock()
	h := a.history
	a.mu.RUnlock()
	if h == nil || !h.Enabled() {
		return map[string]any{"deleted": 0}, nil
	}
	n, err := h.Clear(ctx, p.ProfileName, p.KeepFavorites)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	return map[string]any{"deleted": n}, nil
}

func (a *App) handleExportStart(ctx context.Context, raw json.RawMessage) (any, error) {
	var req transfer.ExportRequest
	if err := rpc.DecodeParams(raw, &req); err != nil {
		return nil, err
	}
	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" || mode == "loaded" {
		res, err := a.exports.ExportLoaded(req)
		if err != nil {
			return nil, rpc.NewError(rpc.CodeExportError, err.Error())
		}
		return res, nil
	}
	if mode == "stream" {
		sess, err := a.getSession(req.ConnectionID)
		if err != nil {
			return nil, err
		}
		res, err := a.exports.StartStreamExport(ctx, sess, req)
		if err != nil {
			return nil, rpc.NewError(rpc.CodeExportError, err.Error())
		}
		return res, nil
	}
	return nil, rpc.NewError(rpc.CodeInvalidParams, fmt.Sprintf("unsupported export mode %q", req.Mode))
}

type exportIDParams struct {
	ExportID string `json:"export_id"`
}

func (a *App) handleExportCancel(_ context.Context, raw json.RawMessage) (any, error) {
	var p exportIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	res, err := a.exports.Cancel(p.ExportID)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeNotFound, err.Error())
	}
	return res, nil
}

func (a *App) handleExportStatus(_ context.Context, raw json.RawMessage) (any, error) {
	var p exportIDParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	res, err := a.exports.Status(p.ExportID)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeNotFound, err.Error())
	}
	return res, nil
}

func (a *App) getSession(connID string) (drivers.Session, error) {
	a.mu.RLock()
	sess, ok := a.sessions[connID]
	a.mu.RUnlock()
	if !ok {
		return nil, rpc.NewError(rpc.CodeNotConnected, fmt.Sprintf("connection %q is not open", connID))
	}
	return sess, nil
}

func mapDriverError(err error) error {
	var dbe *drivers.DBError
	if errors.As(err, &dbe) {
		code := rpc.CodeDatabaseError
		if dbe.Detail.Code == "25006" { // read_only_sql_transaction
			code = rpc.CodeReadOnlyViolation
		} else if dbe.Detail.Code == "57014" { // query_canceled
			code = rpc.CodeQueryCanceled
		}
		return rpc.NewError(code, dbe.Error(), dbe.Detail)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return rpc.NewError(rpc.CodeTimeout, "operation timed out")
	}
	if errors.Is(err, context.Canceled) {
		return rpc.NewError(rpc.CodeQueryCanceled, "operation canceled")
	}
	return rpc.NewError(rpc.CodeDatabaseError, err.Error())
}

func sanitizeID(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "db"
	}
	return b.String()
}
