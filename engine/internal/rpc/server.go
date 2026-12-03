package rpc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"
)

// Handler handles a JSON-RPC method invocation.
type Handler func(ctx context.Context, params json.RawMessage) (any, error)

// Redactor sanitizes diagnostic/error strings before writing to logs or responses.
type Redactor func(string) string

// Server implements a newline-delimited JSON-RPC 2.0 server over stdio.
// Strictly writes protocol frames to out, and diagnostics only to errOut.
type Server struct {
	in       io.Reader
	out      io.Writer
	errOut   io.Writer
	redactor Redactor

	mu       sync.RWMutex
	handlers map[string]Handler

	writeMu sync.Mutex
	wg      sync.WaitGroup

	shutdownOnce sync.Once
	shutdownCh   chan struct{}
}

// NewServer constructs a Server reading from in, writing JSON-RPC to out, and diagnostics to errOut.
func NewServer(in io.Reader, out io.Writer, errOut io.Writer, redactor Redactor) *Server {
	if redactor == nil {
		redactor = func(s string) string { return s }
	}
	return &Server{
		in:         in,
		out:        out,
		errOut:     errOut,
		redactor:   redactor,
		handlers:   make(map[string]Handler),
		shutdownCh: make(chan struct{}),
	}
}

// Register binds a JSON-RPC method name to a handler.
func (s *Server) Register(method string, h Handler) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.handlers[method] = h
}

// Logf writes a sanitized diagnostic message to stderr (never stdout).
func (s *Server) Logf(format string, args ...any) {
	if s.errOut == nil {
		return
	}
	msg := s.redactor(fmt.Sprintf(format, args...))
	ts := time.Now().UTC().Format(time.RFC3339)
	_, _ = fmt.Fprintf(s.errOut, "[qaero-engine %s] %s\n", ts, msg)
}

// Notify sends a JSON-RPC 2.0 server notification as a single newline-terminated JSON line.
func (s *Server) Notify(method string, params any) error {
	n := Notification{
		JSONRPC: Version,
		Method:  method,
		Params:  params,
	}
	return s.writeFrame(n)
}

func (s *Server) writeFrame(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	data = append(data, '\n')

	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_, err = s.out.Write(data)
	return err
}

// Stop signals the server read loop to terminate.
func (s *Server) Stop() {
	s.shutdownOnce.Do(func() {
		close(s.shutdownCh)
	})
}

func (s *Server) isStopped() bool {
	select {
	case <-s.shutdownCh:
		return true
	default:
		return false
	}
}

// Serve reads newline-delimited JSON-RPC requests until EOF, ctx cancellation, or Stop().
func (s *Server) Serve(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	go func() {
		select {
		case <-s.shutdownCh:
			cancel()
		case <-ctx.Done():
		}
	}()

	reader := bufio.NewReaderSize(s.in, 64*1024)
	for {
		if s.isStopped() || ctx.Err() != nil {
			s.waitInflight(3 * time.Second)
			return nil
		}

		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) > 0 {
				s.handleLine(ctx, trimmed)
			}
		}
		if s.isStopped() || ctx.Err() != nil {
			s.waitInflight(3 * time.Second)
			return nil
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				s.waitInflight(3 * time.Second)
				return nil
			}
			return err
		}
	}
}

func (s *Server) waitInflight(timeout time.Duration) {
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(timeout):
		s.Logf("shutdown timed out waiting for in-flight RPC handlers")
	}
}

func (s *Server) handleLine(ctx context.Context, line []byte) {
	var req Request
	if err := json.Unmarshal(line, &req); err != nil {
		_ = s.writeFrame(Response{
			JSONRPC: Version,
			ID:      json.RawMessage("null"),
			Error:   NewError(CodeParseError, s.redactor(fmt.Sprintf("parse error: %v", err))),
		})
		return
	}

	if req.JSONRPC != Version || req.Method == "" {
		id := req.ID
		if len(id) == 0 {
			id = json.RawMessage("null")
		}
		_ = s.writeFrame(Response{
			JSONRPC: Version,
			ID:      id,
			Error:   NewError(CodeInvalidRequest, "invalid JSON-RPC 2.0 request"),
		})
		return
	}

	s.mu.RLock()
	handler, ok := s.handlers[req.Method]
	s.mu.RUnlock()

	if !ok {
		if !req.IsNotification() {
			_ = s.writeFrame(Response{
				JSONRPC: Version,
				ID:      req.ID,
				Error:   NewError(CodeMethodNotFound, fmt.Sprintf("method not found: %s", req.Method)),
			})
		}
		return
	}

	// Execute synchronously for engine.shutdown so response flushes before loop exits,
	// and concurrently for all other methods so cancellation & pings stay responsive.
	if req.Method == "engine.shutdown" {
		s.dispatch(ctx, &req, handler)
		return
	}

	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		s.dispatch(ctx, &req, handler)
	}()
}

func (s *Server) dispatch(ctx context.Context, req *Request, handler Handler) {
	defer func() {
		if r := recover(); r != nil {
			s.Logf("panic in RPC handler %s: %v", req.Method, r)
			if !req.IsNotification() {
				_ = s.writeFrame(Response{
					JSONRPC: Version,
					ID:      req.ID,
					Error:   NewError(CodeInternalError, "internal engine panic"),
				})
			}
		}
	}()

	res, err := handler(ctx, req.Params)
	if req.IsNotification() {
		return
	}

	if err != nil {
		var rpcErr *ErrorObj
		if errors.As(err, &rpcErr) {
			rpcErr.Message = s.redactor(rpcErr.Message)
			_ = s.writeFrame(Response{
				JSONRPC: Version,
				ID:      req.ID,
				Error:   rpcErr,
			})
			return
		}
		_ = s.writeFrame(Response{
			JSONRPC: Version,
			ID:      req.ID,
			Error:   NewError(CodeInternalError, s.redactor(err.Error())),
		})
		return
	}

	_ = s.writeFrame(Response{
		JSONRPC: Version,
		ID:      req.ID,
		Result:  res,
	})
}
