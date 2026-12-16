package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/drivers/databricks"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/rpc"
)

func (a *App) connectionWarning(message string) {
	_ = a.server.Notify("connection.warning", map[string]string{"message": message})
}

func (a *App) handleForgetSignIn(ctx context.Context, raw json.RawMessage) (any, error) {
	var p connOpenParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if p.Profile.Driver != "databricks" || p.Profile.Name == "" {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, "a named Databricks profile is required")
	}
	account, err := databricks.OAuthAccount(p.Profile)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, err.Error())
	}
	clearErr := a.databricks.ClearSignIn(ctx, p.Profile, a.keychain, true)
	if errors.Is(clearErr, context.Canceled) || errors.Is(clearErr, context.DeadlineExceeded) {
		return nil, mapDriverError(clearErr)
	}

	a.mu.Lock()
	matches := make(map[string]drivers.Session)
	for id, session := range a.sessions {
		if session.Profile().Driver != "databricks" {
			continue
		}
		if key, err := databricks.OAuthAccount(session.Profile()); err == nil && key == account {
			matches[id] = session
			delete(a.sessions, id)
		}
	}
	a.mu.Unlock()
	closed := make([]string, 0, len(matches))
	for id, session := range matches {
		a.queries.CloseByConnection(id)
		a.cache.Invalidate(id)
		_ = session.Close()
		closed = append(closed, id)
	}
	result := map[string]any{"forgotten": clearErr == nil, "closed_connections": closed}
	if clearErr != nil {
		result["warning"] = "Cleared the in-memory sign-in. " + clearErr.Error() + "."
	}
	return result, nil
}

// storedProfileForSignIn finds the original profile even if its endpoint or
// driver is being replaced, so superseded credentials can be removed.
func storedProfileForSignIn(st *profiles.Store, scope, projectDir, name string, exactDir bool) (profiles.Profile, error) {
	if scope == "user" {
		connections, err := st.ListUser()
		return connections[name], err
	}
	if scope != "project" || projectDir == "" {
		return profiles.Profile{}, nil
	}
	status, err := st.InspectProject(projectDir)
	if err != nil {
		return profiles.Profile{}, err
	}
	if status.Found && (!exactDir || filepath.Clean(projectDir) == filepath.Clean(status.ProjectDir)) {
		return status.Connections[name], nil
	}
	return profiles.Profile{}, nil
}

func (a *App) clearReplacedSignIn(ctx context.Context, before, after profiles.Profile) error {
	if before.Driver != "databricks" || !before.RememberSignIn {
		return nil
	}
	oldKey, err := databricks.OAuthAccount(before)
	if err != nil {
		return fmt.Errorf("cannot identify the previous Databricks credential: %w", err)
	}
	if after.Driver == "databricks" {
		newKey, err := databricks.OAuthAccount(after)
		if err == nil && newKey == oldKey {
			if after.RememberSignIn {
				return nil
			}
			return a.databricks.ClearSignIn(ctx, before, a.keychain, false)
		}
	}
	return a.databricks.ClearSignIn(ctx, before, a.keychain, true)
}
