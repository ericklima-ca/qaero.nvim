package profiles

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const ProjectConfigFilename = ".qaero.json"

type storedFile struct {
	Version     int                `json:"version"`
	Connections map[string]Profile `json:"connections"`
}

type trustRecord struct {
	TrustedAt string `json:"trusted_at"`
	SHA256    string `json:"sha256"`
}

type trustedFile struct {
	Version  int                    `json:"version"`
	Projects map[string]trustRecord `json:"projects"`
}

// ProjectStatus describes a discovered project-local .qaero.json file and its trust state.
type ProjectStatus struct {
	Found        bool               `json:"found"`
	ProjectDir   string             `json:"project_dir,omitempty"`
	FilePath     string             `json:"file_path,omitempty"`
	Trusted      bool               `json:"trusted"`
	Changed      bool               `json:"changed,omitempty"` // true if previously trusted but file hash changed
	ProfileNames []string           `json:"profile_names,omitempty"`
	Connections  map[string]Profile `json:"connections,omitempty"` // populated ONLY when Trusted == true
}

// Store manages persistent user profiles (~/.local/share/qaero/connections.json)
// and trusted project-local .qaero.json files.
// Plaintext passwords are NEVER persisted to disk.
type Store struct {
	mu          sync.Mutex
	userPath    string
	trustedPath string
}

// DefaultDataDir returns the XDG-compliant Qaero data directory (~/.local/share/qaero).
func DefaultDataDir() (string, error) {
	if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
		return filepath.Join(xdg, "qaero"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "share", "qaero"), nil
}

// NewStore opens a profile store backed by dataDir (defaults to DefaultDataDir if empty).
func NewStore(dataDir string) (*Store, error) {
	if strings.TrimSpace(dataDir) == "" {
		var err error
		dataDir, err = DefaultDataDir()
		if err != nil {
			return nil, err
		}
	}
	return &Store{
		userPath:    filepath.Join(dataDir, "connections.json"),
		trustedPath: filepath.Join(dataDir, "trusted_projects.json"),
	}, nil
}

// UserStorePath returns the path to the persistent user connections file.
func (s *Store) UserStorePath() string {
	return s.userPath
}

// SanitizeProfileForStorage returns a copy guaranteed to contain NO plaintext secrets.
func SanitizeProfileForStorage(p Profile) Profile {
	cp := p
	cp.ID = ""
	cp.Source = ""
	cp.BaseDir = ""
	if cp.Driver == "" {
		if strings.TrimSpace(cp.Path) != "" {
			cp.Driver = "sqlite"
		} else {
			cp.Driver = "postgres"
		}
	}
	cp.URL = cp.URL.SanitizeForStorage()
	cp.Password = cp.Password.SanitizeForStorage()
	return cp
}

// ListUser returns all saved user-level profiles.
func (s *Store) ListUser() (map[string]Profile, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return readStoredConnections(s.userPath, "user", "")
}

// SaveUser persists a sanitized profile into connections.json atomically (0600 perms).
func (s *Store) SaveUser(p Profile) error {
	if strings.TrimSpace(p.Name) == "" {
		return errors.New("profile name cannot be empty")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	conns, err := readStoredConnections(s.userPath, "user", "")
	if err != nil {
		return err
	}
	conns[p.Name] = SanitizeProfileForStorage(p)
	return writeStoredConnections(s.userPath, conns, 0o600)
}

// DeleteUser removes a profile from the user store.
func (s *Store) DeleteUser(name string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	conns, err := readStoredConnections(s.userPath, "user", "")
	if err != nil {
		return false, err
	}
	if _, ok := conns[name]; !ok {
		return false, nil
	}
	delete(conns, name)
	return true, writeStoredConnections(s.userPath, conns, 0o600)
}

// FindProjectConfig locates the nearest .qaero.json starting from startDir walking up to filesystem root.
func FindProjectConfig(startDir string) (projectDir, filePath string, found bool) {
	if strings.TrimSpace(startDir) == "" {
		return "", "", false
	}
	dir, err := filepath.Abs(startDir)
	if err != nil {
		return "", "", false
	}
	for {
		candidate := filepath.Join(dir, ProjectConfigFilename)
		if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
			return dir, candidate, true
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", "", false
		}
		dir = parent
	}
}

// InspectProject checks whether a project-local .qaero.json exists and whether the user has trusted it.
// Untrusted project files return only profile names — never full connection definitions.
func (s *Store) InspectProject(startDir string) (*ProjectStatus, error) {
	projDir, filePath, found := FindProjectConfig(startDir)
	if !found {
		return &ProjectStatus{Found: false}, nil
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	rawBytes, err := os.ReadFile(filePath)
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", filePath, err)
	}
	hash := sha256Hex(rawBytes)

	var sf storedFile
	if err := json.Unmarshal(rawBytes, &sf); err != nil {
		return nil, fmt.Errorf("invalid JSON in %s: %w", filePath, err)
	}

	names := make([]string, 0, len(sf.Connections))
	for k := range sf.Connections {
		names = append(names, k)
	}
	sort.Strings(names)

	tf, err := readTrustedFile(s.trustedPath)
	if err != nil {
		return nil, err
	}

	canonDir := canonicalPath(projDir)
	rec, hasRec := tf.Projects[canonDir]
	trusted := hasRec && rec.SHA256 == hash
	changed := hasRec && rec.SHA256 != hash

	status := &ProjectStatus{
		Found:        true,
		ProjectDir:   projDir,
		FilePath:     filePath,
		Trusted:      trusted,
		Changed:      changed,
		ProfileNames: names,
	}

	if trusted {
		conns := make(map[string]Profile, len(sf.Connections))
		for name, p := range sf.Connections {
			clean := SanitizeProfileForStorage(p)
			clean.Name = name
			clean.Source = "project"
			clean.BaseDir = projDir
			conns[name] = clean
		}
		status.Connections = conns
	}
	return status, nil
}

// SetProjectTrust approves or revokes trust for the .qaero.json in projectDir.
func (s *Store) SetProjectTrust(projectDir string, trust bool) (*ProjectStatus, error) {
	projDir, filePath, found := FindProjectConfig(projectDir)
	if !found {
		return nil, fmt.Errorf("no %s found in %s", ProjectConfigFilename, projectDir)
	}

	s.mu.Lock()
	tf, err := readTrustedFile(s.trustedPath)
	if err != nil {
		s.mu.Unlock()
		return nil, err
	}
	canonDir := canonicalPath(projDir)
	if trust {
		rawBytes, err := os.ReadFile(filePath)
		if err != nil {
			s.mu.Unlock()
			return nil, err
		}
		tf.Projects[canonDir] = trustRecord{
			TrustedAt: time.Now().UTC().Format(time.RFC3339),
			SHA256:    sha256Hex(rawBytes),
		}
	} else {
		delete(tf.Projects, canonDir)
	}
	if err := writeTrustedFile(s.trustedPath, tf); err != nil {
		s.mu.Unlock()
		return nil, err
	}
	s.mu.Unlock()

	return s.InspectProject(projDir)
}

// SaveProject persists a sanitized profile into <projectDir>/.qaero.json and trusts its updated hash.
func (s *Store) SaveProject(projectDir string, p Profile) error {
	if strings.TrimSpace(projectDir) == "" {
		return errors.New("project_dir is required")
	}
	if strings.TrimSpace(p.Name) == "" {
		return errors.New("profile name cannot be empty")
	}
	absDir, err := filepath.Abs(projectDir)
	if err != nil {
		return err
	}
	filePath := filepath.Join(absDir, ProjectConfigFilename)

	s.mu.Lock()
	conns, err := readStoredConnections(filePath, "project", absDir)
	if err != nil {
		s.mu.Unlock()
		return err
	}
	conns[p.Name] = SanitizeProfileForStorage(p)
	// Project config files contain zero secrets and are intended to be shareable/committable (0644).
	if err := writeStoredConnections(filePath, conns, 0o644); err != nil {
		s.mu.Unlock()
		return err
	}
	s.mu.Unlock()

	_, err = s.SetProjectTrust(absDir, true)
	return err
}

// DeleteProject removes a profile from <projectDir>/.qaero.json and updates the trust hash.
func (s *Store) DeleteProject(projectDir, name string) (bool, error) {
	projDir, filePath, found := FindProjectConfig(projectDir)
	if !found {
		return false, nil
	}
	s.mu.Lock()
	conns, err := readStoredConnections(filePath, "project", projDir)
	if err != nil {
		s.mu.Unlock()
		return false, err
	}
	if _, ok := conns[name]; !ok {
		s.mu.Unlock()
		return false, nil
	}
	delete(conns, name)
	if err := writeStoredConnections(filePath, conns, 0o644); err != nil {
		s.mu.Unlock()
		return false, err
	}
	s.mu.Unlock()

	_, _ = s.SetProjectTrust(projDir, true)
	return true, nil
}

func readStoredConnections(path, source, baseDir string) (map[string]Profile, error) {
	out := make(map[string]Profile)
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return out, nil
		}
		return nil, err
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return out, nil
	}
	var sf storedFile
	if err := json.Unmarshal(data, &sf); err != nil {
		return nil, fmt.Errorf("parsing %s: %w", path, err)
	}
	for name, p := range sf.Connections {
		clean := SanitizeProfileForStorage(p)
		clean.Name = name
		clean.Source = source
		clean.BaseDir = baseDir
		out[name] = clean
	}
	return out, nil
}

func writeStoredConnections(path string, conns map[string]Profile, mode os.FileMode) error {
	clean := make(map[string]Profile, len(conns))
	for name, p := range conns {
		sp := SanitizeProfileForStorage(p)
		sp.Name = name
		clean[name] = sp
	}
	sf := storedFile{
		Version:     1,
		Connections: clean,
	}
	data, err := json.MarshalIndent(sf, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return atomicWriteFile(path, data, mode)
}

func readTrustedFile(path string) (trustedFile, error) {
	tf := trustedFile{Version: 1, Projects: make(map[string]trustRecord)}
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return tf, nil
		}
		return tf, err
	}
	if err := json.Unmarshal(data, &tf); err != nil {
		return tf, err
	}
	if tf.Projects == nil {
		tf.Projects = make(map[string]trustRecord)
	}
	return tf, nil
}

func writeTrustedFile(path string, tf trustedFile) error {
	data, err := json.MarshalIndent(tf, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return atomicWriteFile(path, data, 0o600)
}

func atomicWriteFile(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	dirMode := os.FileMode(0o700)
	if mode&0o044 != 0 {
		dirMode = 0o755
	}
	if err := os.MkdirAll(dir, dirMode); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".qaero-tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanupTmp = false
	return nil
}

func sha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func canonicalPath(p string) string {
	abs, err := filepath.Abs(p)
	if err != nil {
		return p
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return resolved
	}
	return abs
}
