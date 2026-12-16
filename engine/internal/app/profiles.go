package app

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"

	"qaero.nvim/engine/internal/drivers/databricks"
	"qaero.nvim/engine/internal/profiles"
	"qaero.nvim/engine/internal/rpc"
)

func (a *App) getStore() (*profiles.Store, error) {
	a.mu.RLock()
	st := a.store
	a.mu.RUnlock()
	if st == nil {
		return nil, rpc.NewError(rpc.CodeInternalError, "profile store is unavailable")
	}
	return st, nil
}

type profileListParams struct {
	Cwd string `json:"cwd,omitempty"`
}

func (a *App) handleProfileList(_ context.Context, raw json.RawMessage) (any, error) {
	var p profileListParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	st, err := a.getStore()
	if err != nil {
		return nil, err
	}
	userConns, err := st.ListUser()
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}

	var proj *profiles.ProjectStatus
	if strings.TrimSpace(p.Cwd) != "" {
		proj, err = st.InspectProject(p.Cwd)
		if err != nil {
			a.server.Logf("inspecting project .qaero.json in %s: %v", p.Cwd, err)
			proj = &profiles.ProjectStatus{Found: false}
		}
	} else {
		proj = &profiles.ProjectStatus{Found: false}
	}

	return map[string]any{
		"user_connections": userConns,
		"project":          proj,
		"store_path":       st.UserStorePath(),
		"keychain": map[string]any{
			"available": a.keychain != nil && a.keychain.Available(),
			"backend":   a.keychainBackend(),
		},
	}, nil
}

type profileSaveParams struct {
	Scope          string           `json:"scope,omitempty"` // "user" (default) | "project"
	ProjectDir     string           `json:"project_dir,omitempty"`
	Profile        profiles.Profile `json:"profile"`
	SecretPassword string           `json:"secret_password,omitempty"`
	SecretURL      string           `json:"secret_url,omitempty"`
}

func (a *App) handleProfileSave(ctx context.Context, raw json.RawMessage) (any, error) {
	var p profileSaveParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if strings.TrimSpace(p.Profile.Name) == "" {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, "profile.name is required")
	}
	a.profileMu.Lock()
	defer a.profileMu.Unlock()
	if p.SecretPassword != "" {
		a.redactor.Register(p.SecretPassword)
	}
	if p.SecretURL != "" {
		a.redactor.Register(p.SecretURL)
	}

	// Store secrets into OS Keychain when requested (never written to JSON files).
	if p.SecretPassword != "" && p.Profile.Password != nil && p.Profile.Password.Keychain != "" {
		if a.keychain == nil || !a.keychain.Available() {
			return nil, rpc.NewError(rpc.CodeUnsupported, "OS keychain is not available on this platform")
		}
		if err := a.keychain.Set(p.Profile.Password.Keychain, p.SecretPassword); err != nil {
			return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
		}
	}
	if p.SecretURL != "" && p.Profile.URL != nil && p.Profile.URL.Keychain != "" {
		if a.keychain == nil || !a.keychain.Available() {
			return nil, rpc.NewError(rpc.CodeUnsupported, "OS keychain is not available on this platform")
		}
		if err := a.keychain.Set(p.Profile.URL.Keychain, p.SecretURL); err != nil {
			return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
		}
	}

	st, err := a.getStore()
	if err != nil {
		return nil, err
	}

	scope := strings.ToLower(strings.TrimSpace(p.Scope))
	if scope == "" {
		scope = "user"
	}

	sanitized := profiles.SanitizeProfileForStorage(p.Profile)
	sanitized.Source = scope
	path := st.UserStorePath()
	var newAccount string
	if scope == "project" {
		if strings.TrimSpace(p.ProjectDir) == "" {
			return nil, rpc.NewError(rpc.CodeInvalidParams, "project_dir is required for scope=project")
		}
		sanitized.BaseDir, err = filepath.Abs(p.ProjectDir)
		if err != nil {
			return nil, rpc.NewError(rpc.CodeInvalidParams, err.Error())
		}
		path = filepath.Join(sanitized.BaseDir, profiles.ProjectConfigFilename)
	}
	if sanitized.Driver == "databricks" && sanitized.RememberSignIn {
		newAccount, err = databricks.OAuthAccount(sanitized)
		if err != nil {
			return nil, rpc.NewError(rpc.CodeInvalidProfile, err.Error())
		}
	}
	previous, err := storedProfileForSignIn(st, scope, sanitized.BaseDir, sanitized.Name, true)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, err.Error())
	}
	if err := a.clearReplacedSignIn(ctx, previous, sanitized); err != nil {
		return nil, mapDriverError(err)
	}
	switch scope {
	case "user":
		err = st.SaveUser(sanitized)
	case "project":
		err = st.SaveProject(sanitized.BaseDir, sanitized)
	default:
		return nil, rpc.NewError(rpc.CodeInvalidParams, fmt.Sprintf("unsupported profile scope %q", p.Scope))
	}
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, err.Error())
	}
	oldAccount, _ := databricks.OAuthAccount(previous)
	if newAccount != "" && (!previous.RememberSignIn || oldAccount != newAccount) {
		if err := a.databricks.RememberSignIn(ctx, sanitized, a.keychain, a.connectionWarning); err != nil {
			a.connectionWarning("Databricks profile saved. Could not remember sign-in in the OS credential store.")
		}
	}
	return map[string]any{"saved": true, "scope": scope, "profile": sanitized, "path": path}, nil
}

type profileDeleteParams struct {
	Scope           string `json:"scope,omitempty"` // "user" | "project"
	ProjectDir      string `json:"project_dir,omitempty"`
	Name            string `json:"name"`
	DeleteKeychain  bool   `json:"delete_keychain,omitempty"`
	KeychainAccount string `json:"keychain_account,omitempty"`
}

func (a *App) handleProfileDelete(ctx context.Context, raw json.RawMessage) (any, error) {
	var p profileDeleteParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	if strings.TrimSpace(p.Name) == "" {
		return nil, rpc.NewError(rpc.CodeInvalidParams, "name is required")
	}
	a.profileMu.Lock()
	defer a.profileMu.Unlock()
	st, err := a.getStore()
	if err != nil {
		return nil, err
	}

	scope := strings.ToLower(strings.TrimSpace(p.Scope))
	if scope == "" {
		scope = "user"
	}

	previous, err := storedProfileForSignIn(st, scope, p.ProjectDir, p.Name, false)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	if err := a.clearReplacedSignIn(ctx, previous, profiles.Profile{}); err != nil {
		return nil, mapDriverError(err)
	}

	var deleted bool
	switch scope {
	case "user":
		deleted, err = st.DeleteUser(p.Name)
	case "project":
		deleted, err = st.DeleteProject(p.ProjectDir, p.Name)
	default:
		return nil, rpc.NewError(rpc.CodeInvalidParams, fmt.Sprintf("unsupported profile scope %q", p.Scope))
	}
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}

	if p.DeleteKeychain && a.keychain != nil && a.keychain.Available() {
		acct := strings.TrimSpace(p.KeychainAccount)
		if acct == "" {
			acct = p.Name
		}
		_ = a.keychain.Delete(acct)
	}

	return map[string]any{
		"deleted": deleted,
		"name":    p.Name,
		"scope":   scope,
	}, nil
}

type parseURLParams struct {
	URL string `json:"url"`
}

func (a *App) handleProfileParseURL(_ context.Context, raw json.RawMessage) (any, error) {
	var p parseURLParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	parsed, password, err := profiles.ParseConnectionURL(p.URL, a.redactor)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidProfile, err.Error())
	}
	// Note: password is returned strictly over the local Neovim stdio pipe so the modal can
	// store it in OS Keychain or run an immediate test without duplicating URL parsing in Lua.
	resp := map[string]any{
		"parsed": parsed,
	}
	if password != "" {
		resp["password"] = password
	}
	return resp, nil
}

type scanDotenvParams struct {
	Dir string `json:"dir"`
}

func (a *App) handleProfileScanDotenv(_ context.Context, raw json.RawMessage) (any, error) {
	var p scanDotenvParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	cands, err := profiles.ScanDotenv(p.Dir, a.redactor)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInternalError, err.Error())
	}
	return map[string]any{
		"candidates": cands,
	}, nil
}

type trustProjectParams struct {
	ProjectDir string `json:"project_dir"`
	Trust      bool   `json:"trust"`
}

func (a *App) handleProfileTrustProject(_ context.Context, raw json.RawMessage) (any, error) {
	var p trustProjectParams
	if err := rpc.DecodeParams(raw, &p); err != nil {
		return nil, err
	}
	st, err := a.getStore()
	if err != nil {
		return nil, err
	}
	status, err := st.SetProjectTrust(p.ProjectDir, p.Trust)
	if err != nil {
		return nil, rpc.NewError(rpc.CodeInvalidParams, err.Error())
	}
	return map[string]any{
		"project": status,
	}, nil
}
