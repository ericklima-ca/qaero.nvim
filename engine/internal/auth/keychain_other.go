//go:build !windows

package auth

import (
	"os/exec"
	"runtime"
)

func newPlatformKeychain() KeychainStore {
	switch runtime.GOOS {
	case "darwin":
		if path, err := exec.LookPath("security"); err == nil && path != "" {
			return &darwinKeychain{bin: path}
		}
	case "linux":
		if path, err := exec.LookPath("secret-tool"); err == nil && path != "" {
			return &linuxSecretTool{bin: path}
		}
	}
	return &noopKeychain{}
}
