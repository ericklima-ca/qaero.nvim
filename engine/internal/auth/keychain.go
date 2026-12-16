package auth

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"sync"
)

const (
	KeychainService = "qaero.nvim"
	b64Prefix       = "qaero-b64:"
)

// ErrSecretNotFound indicates no entry exists in the keychain for the given account.
var ErrSecretNotFound = errors.New("secret not found in OS keychain")

// KeychainStore abstracts native OS credential storage (macOS Keychain, Windows Credential Manager, Linux Secret Service).
type KeychainStore interface {
	Available() bool
	Backend() string
	Get(account string) (string, error)
	Set(account, secret string) error
	Delete(account string) error
}

// NewSystemKeychain returns the OS-native KeychainStore for the current platform.
func NewSystemKeychain() KeychainStore {
	return newPlatformKeychain()
}

func sanitizeAccount(account string) (string, error) {
	acct := strings.TrimSpace(account)
	if acct == "" {
		return "", errors.New("keychain account name cannot be empty")
	}
	for _, r := range acct {
		if r == '\n' || r == '\r' || r == '\x00' || r == '"' || r == '\'' || r == '\\' {
			return "", fmt.Errorf("invalid character in keychain account name %q", account)
		}
	}
	return acct, nil
}

// darwinKeychain stores credentials in macOS Keychain via `/usr/bin/security`.
// Writes use `security -i` over stdin with a base64-encoded ASCII payload so secrets
// never appear in process argv (`ps`) and arbitrary characters round-trip losslessly.
type darwinKeychain struct {
	bin string
}

func (k *darwinKeychain) Available() bool { return true }
func (k *darwinKeychain) Backend() string { return "macos-keychain" }

func (k *darwinKeychain) Get(account string) (string, error) {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return "", err
	}
	cmd := exec.Command(k.bin, "find-generic-password", "-s", KeychainService, "-a", acct, "-w")
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		stderr := errBuf.String()
		if strings.Contains(stderr, "could not be found") || strings.Contains(stderr, "SecKeychainSearchCopyNext") {
			return "", ErrSecretNotFound
		}
		return "", fmt.Errorf("reading macOS keychain item %q: %s", acct, strings.TrimSpace(stderr))
	}
	val := strings.TrimRight(out.String(), "\r\n")
	if strings.HasPrefix(val, b64Prefix) {
		decoded, decErr := base64.StdEncoding.DecodeString(strings.TrimPrefix(val, b64Prefix))
		if decErr == nil {
			return string(decoded), nil
		}
	}
	return val, nil
}

func (k *darwinKeychain) Set(account, secret string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	encoded := b64Prefix + base64.StdEncoding.EncodeToString([]byte(secret))
	// Use interactive stdin mode (`security -i`) so the secret is never exposed in argv.
	stdinCmd := fmt.Sprintf("add-generic-password -U -s %q -a %q -w %q\n", KeychainService, acct, encoded)
	cmd := exec.Command(k.bin, "-i")
	cmd.Stdin = strings.NewReader(stdinCmd)
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("storing macOS keychain item %q: %s", acct, strings.TrimSpace(errBuf.String()))
	}
	return nil
}

func (k *darwinKeychain) Delete(account string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	cmd := exec.Command(k.bin, "delete-generic-password", "-s", KeychainService, "-a", acct)
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		stderr := errBuf.String()
		if strings.Contains(stderr, "could not be found") {
			return nil
		}
		return fmt.Errorf("deleting macOS keychain item %q: %s", acct, strings.TrimSpace(stderr))
	}
	return nil
}

// linuxSecretTool stores credentials using libsecret's `secret-tool`.
// Secrets are passed via stdin so they never appear in argv.
type linuxSecretTool struct {
	bin string
}

func (k *linuxSecretTool) Available() bool { return true }
func (k *linuxSecretTool) Backend() string { return "linux-secret-tool" }

func (k *linuxSecretTool) Get(account string) (string, error) {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return "", err
	}
	cmd := exec.Command(k.bin, "lookup", "service", KeychainService, "account", acct)
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		if secretToolNoMatch(err, &errBuf) {
			return "", ErrSecretNotFound
		}
		return "", fmt.Errorf("reading secret-tool item %q: %s (%w)", acct, strings.TrimSpace(errBuf.String()), err)
	}
	return strings.TrimRight(out.String(), "\r\n"), nil
}

func (k *linuxSecretTool) Set(account, secret string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	label := fmt.Sprintf("qaero.nvim (%s)", acct)
	cmd := exec.Command(k.bin, "store", "--label="+label, "service", KeychainService, "account", acct)
	cmd.Stdin = strings.NewReader(secret)
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("storing secret-tool item %q: %s", acct, strings.TrimSpace(errBuf.String()))
	}
	return nil
}

func (k *linuxSecretTool) Delete(account string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	cmd := exec.Command(k.bin, "clear", "service", KeychainService, "account", acct)
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil && !secretToolNoMatch(err, &errBuf) {
		return fmt.Errorf("deleting secret-tool item %q: %s (%w)", acct, strings.TrimSpace(errBuf.String()), err)
	}
	return nil
}

// secret-tool uses exit code 1 with no diagnostic when no item matches.
func secretToolNoMatch(err error, stderr *bytes.Buffer) bool {
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == 1 && stderr.Len() == 0
}

type noopKeychain struct{}

func (k *noopKeychain) Available() bool { return false }
func (k *noopKeychain) Backend() string { return "unavailable" }
func (k *noopKeychain) Get(string) (string, error) {
	return "", errors.New("OS keychain is not available on this platform")
}
func (k *noopKeychain) Set(string, string) error {
	return errors.New("OS keychain is not available on this platform")
}
func (k *noopKeychain) Delete(string) error { return nil }

// MemoryKeychain is an in-memory KeychainStore intended for unit and integration tests.
type MemoryKeychain struct {
	mu    sync.RWMutex
	items map[string]string
}

func NewMemoryKeychain() *MemoryKeychain {
	return &MemoryKeychain{items: make(map[string]string)}
}

func (m *MemoryKeychain) Available() bool { return true }
func (m *MemoryKeychain) Backend() string { return "memory" }

func (m *MemoryKeychain) Get(account string) (string, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	v, ok := m.items[account]
	if !ok {
		return "", ErrSecretNotFound
	}
	return v, nil
}

func (m *MemoryKeychain) Set(account, secret string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.items[acct] = secret
	return nil
}

func (m *MemoryKeychain) Delete(account string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.items, account)
	return nil
}
