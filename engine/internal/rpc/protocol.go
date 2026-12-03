package rpc

import (
	"encoding/json"
	"fmt"
)

const (
	Version         = "2.0"
	ProtocolVersion = "1.0"
)

// Standard JSON-RPC 2.0 error codes.
const (
	CodeParseError     = -32700
	CodeInvalidRequest = -32600
	CodeMethodNotFound = -32601
	CodeInvalidParams  = -32602
	CodeInternalError  = -32603
)

// Domain-specific error codes.
const (
	CodeNotConnected      = -32001
	CodeQueryCanceled     = -32002
	CodeReadOnlyViolation = -32003
	CodeInvalidProfile    = -32004
	CodeNotFound          = -32005
	CodeTimeout           = -32006
	CodeUnsupported       = -32007
	CodeDatabaseError     = -32008
	CodeTLSConfigError    = -32009
	CodeExportError       = -32010
)

// Request represents an incoming JSON-RPC 2.0 request or notification.
type Request struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

// IsNotification returns true when the request has no ID.
func (r *Request) IsNotification() bool {
	return len(r.ID) == 0 || string(r.ID) == "null"
}

// Response represents an outgoing JSON-RPC 2.0 response.
type Response struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *ErrorObj       `json:"error,omitempty"`
}

// Notification represents an outgoing JSON-RPC 2.0 server notification.
type Notification struct {
	JSONRPC string `json:"jsonrpc"`
	Method  string `json:"method"`
	Params  any    `json:"params,omitempty"`
}

// ErrorObj is a JSON-RPC 2.0 error payload.
type ErrorObj struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    any    `json:"data,omitempty"`
}

func (e *ErrorObj) Error() string {
	if e == nil {
		return ""
	}
	return fmt.Sprintf("rpc error (%d): %s", e.Code, e.Message)
}

// NewError creates a structured JSON-RPC error.
func NewError(code int, msg string, data ...any) *ErrorObj {
	err := &ErrorObj{
		Code:    code,
		Message: msg,
	}
	if len(data) > 0 {
		err.Data = data[0]
	}
	return err
}

// DecodeParams decodes request params into target. Empty/null params leave target as zero value.
func DecodeParams(raw json.RawMessage, target any) error {
	if len(raw) == 0 || string(raw) == "null" {
		return nil
	}
	if err := json.Unmarshal(raw, target); err != nil {
		return NewError(CodeInvalidParams, fmt.Sprintf("invalid params: %v", err))
	}
	return nil
}
