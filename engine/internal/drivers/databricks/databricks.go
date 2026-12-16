package databricks

import (
	"context"
	"database/sql"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/databricks/databricks-sdk-go/credentials/u2m"
	"github.com/databricks/databricks-sdk-go/httpclient"
	dbsql "github.com/databricks/databricks-sql-go/v2"
	"github.com/databricks/databricks-sql-go/v2/logger"
	"github.com/pkg/browser"
	"golang.org/x/sync/semaphore"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/security"
)

type Driver struct {
	tokens      sync.Map // OAuth account -> *signInTokens
	signIn      *semaphore.Weighted
	openBrowser func(string) error
}

func init() {
	// Platform browser launchers can print diagnostics. Stdout carries only RPC frames.
	browser.Stdout = io.Discard
	browser.Stderr = io.Discard
}

func NewDriver() *Driver {
	// Qaero surfaces connection and statement errors through its redacted RPC responses.
	logger.SetLogOutput(io.Discard)
	return &Driver{signIn: semaphore.NewWeighted(1), openBrowser: browser.OpenURL}
}

func (*Driver) Name() string { return "databricks" }

func (*Driver) Capabilities() drivers.Capabilities {
	return drivers.Capabilities{
		Explain: true, Catalogs: true, Schemas: true, Views: true, MaterializedViews: true,
		Cancellation: true, ParameterizedQueries: true, StreamingExport: true,
	}
}

type workspaceAuth struct {
	argument    u2m.BasicWorkspaceOAuthArgument
	tokens      *signInTokens
	workspaceID string
}

func (a workspaceAuth) oauth(ctx context.Context, options ...u2m.PersistentAuthOption) (*u2m.PersistentAuth, error) {
	if a.workspaceID != "" {
		options = append(options, u2m.WithOAuthEndpointSupplier(routedWorkspaceOAuth{
			BasicOAuthEndpointSupplier: &u2m.BasicOAuthEndpointSupplier{Client: httpclient.NewApiClient(httpclient.ClientConfig{})},
			workspaceID:                a.workspaceID,
		}))
	}
	return u2m.NewPersistentAuth(ctx, append(options,
		u2m.WithOAuthArgument(a.argument), u2m.WithTokenCache(a.tokens), u2m.WithScopes([]string{"sql"}),
	)...)
}

// A custom hostname can serve multiple workspaces. Carry the warehouse's workspace
// ID through OAuth discovery, authorization, and token exchange on that hostname.
type routedWorkspaceOAuth struct {
	*u2m.BasicOAuthEndpointSupplier
	workspaceID string
}

func (r routedWorkspaceOAuth) GetWorkspaceOAuthEndpoints(ctx context.Context, workspace string) (*u2m.OAuthAuthorizationServer, error) {
	base, err := url.Parse(workspace)
	if err != nil {
		return nil, err
	}
	route := func(endpoint string) string {
		u, err := url.Parse(endpoint)
		if err != nil || !strings.EqualFold(u.Host, base.Host) || u.Scheme != base.Scheme {
			return endpoint
		}
		query := u.Query()
		query.Set("o", r.workspaceID)
		u.RawQuery = query.Encode()
		return u.String()
	}
	endpoints, err := r.GetEndpointsFromURL(ctx, route(workspace+"/oidc/.well-known/oauth-authorization-server"))
	if err != nil {
		return nil, err
	}
	endpoints.AuthorizationEndpoint = route(endpoints.AuthorizationEndpoint)
	endpoints.TokenEndpoint = route(endpoints.TokenEndpoint)
	return endpoints, nil
}

func (a workspaceAuth) Authenticate(req *http.Request) error {
	if err := a.tokens.gate.Acquire(req.Context(), 1); err != nil {
		return err
	}
	defer a.tokens.gate.Release(1)
	login, err := a.oauth(req.Context())
	if err != nil {
		return err
	}
	token, err := login.Token()
	if err != nil {
		return fmt.Errorf("Databricks sign-in expired; reconnect to sign in again")
	}
	token.SetAuthHeader(req)
	return nil
}

func (d *Driver) authorize(ctx context.Context, auth workspaceAuth, remember bool, opts drivers.OpenOptions) error {
	if err := auth.tokens.gate.Acquire(ctx, 1); err != nil {
		return err
	}
	defer auth.tokens.gate.Release(1)
	auth.tokens.setStorage(remember, opts.Keychain, opts.OnWarning)

	signInCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	var browserErr error
	login, err := auth.oauth(signInCtx, u2m.WithBrowser(func(link string) error {
		browserErr = d.openBrowser(link)
		if browserErr != nil {
			// Return the launch error through RPC without the SDK printing the login URL to stdout.
			cancel()
		}
		return nil
	}))
	if err != nil {
		return err
	}
	if _, err := login.Token(); err == nil {
		return nil
	}
	if err := d.signIn.Acquire(ctx, 1); err != nil {
		return err
	}
	defer d.signIn.Release(1)
	err = login.Challenge()
	if browserErr != nil {
		return fmt.Errorf("could not open a browser for Databricks sign-in: %w", browserErr)
	}
	if err != nil {
		return fmt.Errorf("Databricks browser sign-in: %w", err)
	}
	return nil
}

func (d *Driver) Open(ctx context.Context, id string, p profiles.Profile, opts drivers.OpenOptions) (drivers.Session, error) {
	host, port, path, err := p.DatabricksEndpoint()
	if err != nil {
		return nil, err
	}
	if p.ReadOnly {
		return nil, fmt.Errorf("Databricks read-only access must be configured with warehouse and Unity Catalog permissions")
	}
	workspace := "https://" + host
	if port != 443 {
		workspace = "https://" + net.JoinHostPort(host, strconv.Itoa(port))
	}
	_, workspaceID, _ := strings.Cut(path, "?o=")
	account, err := OAuthAccount(p)
	if err != nil {
		return nil, err
	}
	argument, err := u2m.NewProfileWorkspaceOAuthArgument(workspace, account)
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	auth := workspaceAuth{argument: argument, tokens: d.profileTokens(account), workspaceID: workspaceID}
	if err := d.authorize(ctx, auth, p.RememberSignIn && p.Source != "ephemeral", opts); err != nil {
		return nil, cleanError(err, opts.Redactor)
	}
	connector, err := dbsql.NewConnector(
		dbsql.WithServerHostname(host), dbsql.WithPort(port), dbsql.WithHTTPPath(path),
		dbsql.WithAuthenticator(auth), dbsql.WithInitialNamespace(p.Catalog, p.Schema),
		dbsql.WithUserAgentEntry("qaero.nvim"), dbsql.WithArrowNativeDecimal(false),
	)
	if err != nil {
		return nil, cleanError(err, opts.Redactor)
	}
	db := sql.OpenDB(connector)
	maxConns := p.MaxConns
	if maxConns <= 0 {
		maxConns = 4
	}
	db.SetMaxOpenConns(int(min(maxConns, 16)))
	db.SetConnMaxIdleTime(5 * time.Minute)

	s := &Session{
		id: id, profile: p, db: db, caps: d.Capabilities(), redactor: opts.Redactor,
		summary: profiles.Summary{
			ID: p.ID, Name: p.Name, Driver: d.Name(), Host: host, Port: port,
			Environment: p.Environment, TLSMode: "verify-full", ServerInfo: "Databricks SQL",
		},
	}
	if err := db.QueryRowContext(ctx, "SELECT current_catalog(), current_schema()").Scan(&s.summary.Catalog, &s.summary.Schema); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("testing Databricks SQL warehouse: %w", cleanError(err, opts.Redactor))
	}
	s.summary.Connected = true
	return s, nil
}

type Session struct {
	id       string
	profile  profiles.Profile
	summary  profiles.Summary
	db       *sql.DB
	caps     drivers.Capabilities
	redactor *security.Redactor
}

func (s *Session) ID() string                         { return s.id }
func (s *Session) Profile() profiles.Profile          { return s.profile }
func (s *Session) Summary() profiles.Summary          { return s.summary }
func (s *Session) Capabilities() drivers.Capabilities { return s.caps }
func (s *Session) Ping(ctx context.Context) error {
	return cleanError(s.db.PingContext(ctx), s.redactor)
}
func (s *Session) Close() error { return s.db.Close() }

func (s *Session) Explain(ctx context.Context, query string, analyze, formatJSON bool) (*drivers.ExplainResult, error) {
	if analyze || formatJSON {
		return nil, fmt.Errorf("Databricks supports text EXPLAIN")
	}
	start := time.Now()
	rows, err := s.db.QueryContext(ctx, "EXPLAIN "+query)
	if err != nil {
		return nil, cleanError(err, s.redactor)
	}
	defer rows.Close()
	var plan strings.Builder
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			return nil, cleanError(err, s.redactor)
		}
		plan.WriteString(line)
		plan.WriteByte('\n')
	}
	if err := rows.Err(); err != nil {
		return nil, cleanError(err, s.redactor)
	}
	return &drivers.ExplainResult{Format: "text", PlanText: strings.TrimSuffix(plan.String(), "\n"), ElapsedMS: time.Since(start).Milliseconds()}, nil
}

func cleanError(err error, redactor *security.Redactor) error {
	if err == nil {
		return nil
	}
	return &redactedError{message: redactor.Redact(err.Error()), cause: err}
}

type redactedError struct {
	message string
	cause   error
}

func (e *redactedError) Error() string { return e.message }
func (e *redactedError) Unwrap() error { return e.cause }
