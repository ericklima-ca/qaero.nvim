//go:build windows

package auth

import (
	"errors"
	"fmt"
	"syscall"
	"unsafe"
)

const (
	credTypeGeneric         uint32 = 1
	credPersistLocalMachine uint32 = 2
	errNotFoundWin32               = syscall.Errno(1168) // ERROR_NOT_FOUND
)

// winCredential mirrors the Win32 CREDENTIALW structure from wincred.h.
type winCredential struct {
	Flags              uint32
	Type               uint32
	TargetName         *uint16
	Comment            *uint16
	LastWritten        syscall.Filetime
	CredentialBlobSize uint32
	CredentialBlob     *byte
	Persist            uint32
	AttributeCount     uint32
	Attributes         uintptr
	TargetAlias        *uint16
	UserName           *uint16
}

var (
	advapi32DLL   = syscall.NewLazyDLL("advapi32.dll")
	procCredRead  = advapi32DLL.NewProc("CredReadW")
	procCredWrite = advapi32DLL.NewProc("CredWriteW")
	procCredDel   = advapi32DLL.NewProc("CredDeleteW")
	procCredFree  = advapi32DLL.NewProc("CredFree")
)

type windowsCredManager struct{}

func newPlatformKeychain() KeychainStore {
	if err := advapi32DLL.Load(); err != nil {
		return &noopKeychain{}
	}
	return &windowsCredManager{}
}

func (k *windowsCredManager) Available() bool { return true }
func (k *windowsCredManager) Backend() string { return "windows-credential-manager" }

func (k *windowsCredManager) targetName(acct string) string {
	return KeychainService + "/" + acct
}

func (k *windowsCredManager) Get(account string) (string, error) {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return "", err
	}
	targetPtr, err := syscall.UTF16PtrFromString(k.targetName(acct))
	if err != nil {
		return "", err
	}

	var credPtr *winCredential
	r1, _, callErr := procCredRead.Call(
		uintptr(unsafe.Pointer(targetPtr)),
		uintptr(credTypeGeneric),
		0,
		uintptr(unsafe.Pointer(&credPtr)),
	)
	if r1 == 0 {
		if errors.Is(callErr, errNotFoundWin32) {
			return "", ErrSecretNotFound
		}
		return "", fmt.Errorf("reading Windows Credential Manager item %q: %w", acct, callErr)
	}
	defer func() {
		_, _, _ = procCredFree.Call(uintptr(unsafe.Pointer(credPtr)))
	}()

	if credPtr == nil || credPtr.CredentialBlob == nil || credPtr.CredentialBlobSize == 0 {
		return "", nil
	}
	blob := unsafe.Slice(credPtr.CredentialBlob, credPtr.CredentialBlobSize)
	return string(blob), nil
}

func (k *windowsCredManager) Set(account, secret string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	targetPtr, err := syscall.UTF16PtrFromString(k.targetName(acct))
	if err != nil {
		return err
	}
	userPtr, err := syscall.UTF16PtrFromString(acct)
	if err != nil {
		return err
	}
	commentPtr, err := syscall.UTF16PtrFromString("Managed by qaero.nvim")
	if err != nil {
		return err
	}

	blob := []byte(secret)
	var blobPtr *byte
	if len(blob) > 0 {
		blobPtr = &blob[0]
	}

	cred := winCredential{
		Type:               credTypeGeneric,
		TargetName:         targetPtr,
		Comment:            commentPtr,
		CredentialBlobSize: uint32(len(blob)),
		CredentialBlob:     blobPtr,
		Persist:            credPersistLocalMachine,
		UserName:           userPtr,
	}

	r1, _, callErr := procCredWrite.Call(
		uintptr(unsafe.Pointer(&cred)),
		0,
	)
	if r1 == 0 {
		return fmt.Errorf("storing Windows Credential Manager item %q: %w", acct, callErr)
	}
	return nil
}

func (k *windowsCredManager) Delete(account string) error {
	acct, err := sanitizeAccount(account)
	if err != nil {
		return err
	}
	targetPtr, err := syscall.UTF16PtrFromString(k.targetName(acct))
	if err != nil {
		return err
	}

	r1, _, callErr := procCredDel.Call(
		uintptr(unsafe.Pointer(targetPtr)),
		uintptr(credTypeGeneric),
		0,
	)
	if r1 == 0 {
		if errors.Is(callErr, errNotFoundWin32) {
			return nil
		}
		return fmt.Errorf("deleting Windows Credential Manager item %q: %w", acct, callErr)
	}
	return nil
}
