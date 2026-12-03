package rpc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"
)

func TestServerFramingConcurrentAndErrors(t *testing.T) {
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	var errBuf bytes.Buffer

	redact := func(s string) string {
		return strings.ReplaceAll(s, "SUPERSECRET", "***")
	}

	srv := NewServer(inR, outW, &errBuf, redact)
	srv.Register("test.echo", func(_ context.Context, raw json.RawMessage) (any, error) {
		var p map[string]any
		if err := DecodeParams(raw, &p); err != nil {
			return nil, err
		}
		return p, nil
	})
	srv.Register("test.slow", func(ctx context.Context, _ json.RawMessage) (any, error) {
		select {
		case <-time.After(150 * time.Millisecond):
			return map[string]any{"slow": true}, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	})
	srv.Register("test.secret_err", func(_ context.Context, _ json.RawMessage) (any, error) {
		return nil, errors.New("connection failed using SUPERSECRET token")
	})
	srv.Register("test.panic", func(_ context.Context, _ json.RawMessage) (any, error) {
		panic("boom")
	})
	srv.Register("engine.shutdown", func(_ context.Context, _ json.RawMessage) (any, error) {
		srv.Stop()
		return map[string]any{"shutdown": true}, nil
	})

	done := make(chan error, 1)
	go func() {
		done <- srv.Serve(context.Background())
		_ = outW.Close()
	}()

	reader := bufio.NewReader(outR)
	readResp := func() Response {
		t.Helper()
		line, err := reader.ReadBytes('\n')
		if err != nil {
			t.Fatalf("read response: %v", err)
		}
		var r Response
		if err := json.Unmarshal(line, &r); err != nil {
			t.Fatalf("unmarshal response %q: %v", string(line), err)
		}
		return r
	}

	// 1. Large payload (> 100 KB) exceeds default bufio.Scanner 64KB limit.
	large := strings.Repeat("x", 110*1024)
	req1, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "test.echo",
		"params":  map[string]any{"big": large},
	})
	_, _ = inW.Write(append(req1, '\n'))
	r1 := readResp()
	if r1.Error != nil {
		t.Fatalf("unexpected error for large payload: %v", r1.Error)
	}
	resMap := r1.Result.(map[string]any)
	if len(resMap["big"].(string)) != len(large) {
		t.Fatalf("large payload truncated: got %d want %d", len(resMap["big"].(string)), len(large))
	}

	// 2. Concurrent execution: slow request must NOT block fast request.
	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":2,"method":"test.slow"}`+"\n")
	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":3,"method":"test.echo","params":{"fast":true}}`+"\n")

	first := readResp()
	second := readResp()
	if string(first.ID) != "3" {
		t.Fatalf("expected fast request id=3 to finish before slow id=2, got id=%s first", string(first.ID))
	}
	if string(second.ID) != "2" {
		t.Fatalf("expected slow request id=2 second, got id=%s", string(second.ID))
	}

	// 3. Error redaction.
	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":4,"method":"test.secret_err"}`+"\n")
	r4 := readResp()
	if r4.Error == nil || strings.Contains(r4.Error.Message, "SUPERSECRET") || !strings.Contains(r4.Error.Message, "***") {
		t.Fatalf("expected redacted error, got %+v", r4.Error)
	}

	// 4. Parse error, method not found, and panic recovery.
	_, _ = io.WriteString(inW, "{bad json\n")
	rParse := readResp()
	if rParse.Error == nil || rParse.Error.Code != CodeParseError {
		t.Fatalf("expected CodeParseError, got %+v", rParse.Error)
	}

	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":5,"method":"no.such.method"}`+"\n")
	rMiss := readResp()
	if rMiss.Error == nil || rMiss.Error.Code != CodeMethodNotFound {
		t.Fatalf("expected CodeMethodNotFound, got %+v", rMiss.Error)
	}

	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":6,"method":"test.panic"}`+"\n")
	rPanic := readResp()
	if rPanic.Error == nil || rPanic.Error.Code != CodeInternalError {
		t.Fatalf("expected CodeInternalError on panic, got %+v", rPanic.Error)
	}

	// 5. Graceful shutdown.
	_, _ = io.WriteString(inW, `{"jsonrpc":"2.0","id":7,"method":"engine.shutdown"}`+"\n")
	rShut := readResp()
	if rShut.Error != nil {
		t.Fatalf("shutdown error: %v", rShut.Error)
	}
	_ = inW.Close()

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Serve returned error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve did not terminate after shutdown")
	}

	// Diagnostics only go to stderr (never stdout).
	if !strings.Contains(errBuf.String(), "panic in RPC handler test.panic") {
		t.Fatalf("expected panic log on stderr, got: %q", errBuf.String())
	}
}
