package transfer

import (
	"bufio"
	"bytes"
	"context"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"qaero.nvim/engine/internal/drivers"
	"qaero.nvim/engine/internal/values"
)

// Format identifies a supported export format.
type Format string

const (
	FormatCSV      Format = "csv"
	FormatTSV      Format = "tsv"
	FormatJSON     Format = "json"
	FormatMarkdown Format = "markdown"
)

// ExportRequest describes either a loaded-row export or a full streaming export.
type ExportRequest struct {
	Mode         string          `json:"mode"`                   // "loaded" or "stream"
	Format       Format          `json:"format"`                 // csv, tsv, json, markdown
	Destination  string          `json:"destination"`            // "file" or "content"
	FilePath     string          `json:"file_path,omitempty"`    // required when destination == "file"
	NullString   string          `json:"null_string,omitempty"`  // representation of NULL for CSV/TSV/Markdown (default "" for CSV/TSV, "NULL" for Markdown)
	IncludeBOM   bool            `json:"include_bom,omitempty"`  // optional UTF-8 BOM for CSV
	PrettyJSON   bool            `json:"pretty_json,omitempty"`  // optional indentation for JSON
	Columns      []values.Column `json:"columns,omitempty"`      // used in "loaded" mode
	Rows         [][]values.Cell `json:"rows,omitempty"`         // used in "loaded" mode
	ConnectionID string          `json:"connection_id,omitempty"`// used in "stream" mode
	SQL          string          `json:"sql,omitempty"`          // used in "stream" mode
	Args         []any           `json:"args,omitempty"`         // used in "stream" mode
	TimeoutMS    int             `json:"timeout_ms,omitempty"`
}

// ExportResult reports export progress or completion.
type ExportResult struct {
	ExportID     string `json:"export_id"`
	Mode         string `json:"mode"`
	Format       Format `json:"format"`
	State        string `json:"state"` // running, completed, canceled, error
	FilePath     string `json:"file_path,omitempty"`
	Content      string `json:"content,omitempty"`
	RowsExported int64  `json:"rows_exported"`
	BytesWritten int64  `json:"bytes_written"`
	ElapsedMS    int64  `json:"elapsed_ms"`
	Error        string `json:"error,omitempty"`
}

// ProgressNotifier receives export progress/completion updates.
type ProgressNotifier func(ExportResult)

type exportJob struct {
	mu     sync.Mutex
	res    ExportResult
	cancel context.CancelFunc
}

// Manager coordinates bounded and full-streaming exports with cancellation support.
type Manager struct {
	mu     sync.RWMutex
	jobs   map[string]*exportJob
	seq    atomic.Uint64
	notify ProgressNotifier
}

// NewManager creates an export manager.
func NewManager(notify ProgressNotifier) *Manager {
	return &Manager{
		jobs:   make(map[string]*exportJob),
		notify: notify,
	}
}

// FormatRows writes structured rows to w in the requested format.
func FormatRows(w io.Writer, format Format, cols []values.Column, rows [][]values.Cell, nullStr string, prettyJSON bool) (int64, error) {
	cw := &countingWriter{w: w}
	switch format {
	case FormatCSV, FormatTSV:
		delim := ','
		if format == FormatTSV {
			delim = '\t'
		}
		wr := csv.NewWriter(cw)
		wr.Comma = delim
		headers := make([]string, len(cols))
		for i, c := range cols {
			headers[i] = c.Name
		}
		if err := wr.Write(headers); err != nil {
			return cw.n, err
		}
		rec := make([]string, len(cols))
		for _, r := range rows {
			for i := range cols {
				if i < len(r) && !r[i].IsNull {
					rec[i] = r[i].Text
				} else {
					rec[i] = nullStr
				}
			}
			if err := wr.Write(rec); err != nil {
				return cw.n, err
			}
		}
		wr.Flush()
		return cw.n, wr.Error()

	case FormatJSON:
		if _, err := io.WriteString(cw, "["); err != nil {
			return cw.n, err
		}
		for idx, r := range rows {
			if idx > 0 {
				if _, err := io.WriteString(cw, ","); err != nil {
					return cw.n, err
				}
			}
			if prettyJSON {
				if _, err := io.WriteString(cw, "\n  "); err != nil {
					return cw.n, err
				}
			}
			objBytes, err := marshalOrderedRowJSON(cols, r)
			if err != nil {
				return cw.n, err
			}
			if _, err := cw.Write(objBytes); err != nil {
				return cw.n, err
			}
		}
		if prettyJSON && len(rows) > 0 {
			if _, err := io.WriteString(cw, "\n"); err != nil {
				return cw.n, err
			}
		}
		if _, err := io.WriteString(cw, "]\n"); err != nil {
			return cw.n, err
		}
		return cw.n, nil

	case FormatMarkdown:
		if nullStr == "" {
			nullStr = "NULL"
		}
		if err := writeMarkdownHeader(cw, cols); err != nil {
			return cw.n, err
		}
		for _, r := range rows {
			if err := writeMarkdownRow(cw, cols, r, nullStr); err != nil {
				return cw.n, err
			}
		}
		return cw.n, nil

	default:
		return 0, fmt.Errorf("unsupported export format %q", format)
	}
}

// ExportLoaded synchronously exports already-loaded rows to a file or returned content string.
func (m *Manager) ExportLoaded(req ExportRequest) (*ExportResult, error) {
	if err := validateFormat(req.Format); err != nil {
		return nil, err
	}
	start := time.Now()
	id := fmt.Sprintf("exp-%d", m.seq.Add(1))

	if req.Destination == "" {
		req.Destination = "content"
	}

	switch req.Destination {
	case "content":
		var buf bytes.Buffer
		if req.Format == FormatCSV && req.IncludeBOM {
			buf.Write([]byte{0xEF, 0xBB, 0xBF})
		}
		n, err := FormatRows(&buf, req.Format, req.Columns, req.Rows, req.NullString, req.PrettyJSON)
		if err != nil {
			return nil, err
		}
		return &ExportResult{
			ExportID:     id,
			Mode:         "loaded",
			Format:       req.Format,
			State:        "completed",
			Content:      buf.String(),
			RowsExported: int64(len(req.Rows)),
			BytesWritten: n,
			ElapsedMS:    time.Since(start).Milliseconds(),
		}, nil

	case "file":
		if strings.TrimSpace(req.FilePath) == "" {
			return nil, fmt.Errorf("file_path is required when destination is file")
		}
		f, err := createSafeFile(req.FilePath)
		if err != nil {
			return nil, err
		}
		bw := bufio.NewWriterSize(f, 64*1024)
		if req.Format == FormatCSV && req.IncludeBOM {
			_, _ = bw.Write([]byte{0xEF, 0xBB, 0xBF})
		}
		n, err := FormatRows(bw, req.Format, req.Columns, req.Rows, req.NullString, req.PrettyJSON)
		flushErr := bw.Flush()
		closeErr := f.Close()
		if err != nil {
			return nil, err
		}
		if flushErr != nil {
			return nil, flushErr
		}
		if closeErr != nil {
			return nil, closeErr
		}
		return &ExportResult{
			ExportID:     id,
			Mode:         "loaded",
			Format:       req.Format,
			State:        "completed",
			FilePath:     req.FilePath,
			RowsExported: int64(len(req.Rows)),
			BytesWritten: n,
			ElapsedMS:    time.Since(start).Milliseconds(),
		}, nil

	default:
		return nil, fmt.Errorf("unsupported export destination %q", req.Destination)
	}
}

// StartStreamExport executes req.SQL directly on sess and streams all rows to req.FilePath
// with bounded memory and full cancellation support.
func (m *Manager) StartStreamExport(parentCtx context.Context, sess drivers.Session, req ExportRequest) (*ExportResult, error) {
	if err := validateFormat(req.Format); err != nil {
		return nil, err
	}
	if strings.TrimSpace(req.SQL) == "" {
		return nil, fmt.Errorf("sql is required for streaming export")
	}
	if strings.TrimSpace(req.FilePath) == "" {
		return nil, fmt.Errorf("file_path is required for streaming export")
	}

	id := fmt.Sprintf("exp-%d", m.seq.Add(1))
	var ctx context.Context
	var cancel context.CancelFunc
	if req.TimeoutMS > 0 {
		ctx, cancel = context.WithTimeout(parentCtx, time.Duration(req.TimeoutMS)*time.Millisecond)
	} else {
		ctx, cancel = context.WithCancel(parentCtx)
	}

	job := &exportJob{
		res: ExportResult{
			ExportID: id,
			Mode:     "stream",
			Format:   req.Format,
			State:    "running",
			FilePath: req.FilePath,
		},
		cancel: cancel,
	}

	m.mu.Lock()
	m.jobs[id] = job
	m.mu.Unlock()

	initial := job.res
	go m.runStreamExport(ctx, job, sess, req)

	return &initial, nil
}

func (m *Manager) runStreamExport(ctx context.Context, job *exportJob, sess drivers.Session, req ExportRequest) {
	start := time.Now()
	defer job.cancel()

	finish := func(state string, rowsExported, bytesWritten int64, errMsg string) {
		job.mu.Lock()
		job.res.State = state
		job.res.RowsExported = rowsExported
		job.res.BytesWritten = bytesWritten
		job.res.ElapsedMS = time.Since(start).Milliseconds()
		job.res.Error = errMsg
		snap := job.res
		job.mu.Unlock()
		if m.notify != nil {
			m.notify(snap)
		}
	}

	stream, err := sess.QueryStream(ctx, req.SQL, req.Args...)
	if err != nil {
		if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			finish("canceled", 0, 0, "export canceled")
		} else {
			finish("error", 0, 0, err.Error())
		}
		return
	}
	defer func() { _ = stream.Close() }()

	f, err := createSafeFile(req.FilePath)
	if err != nil {
		finish("error", 0, 0, err.Error())
		return
	}
	bw := bufio.NewWriterSize(f, 64*1024)
	cw := &countingWriter{w: bw}

	cols := stream.Columns()
	nullStr := req.NullString

	var csvWriter *csv.Writer
	switch req.Format {
	case FormatCSV, FormatTSV:
		if req.Format == FormatCSV && req.IncludeBOM {
			_, _ = cw.Write([]byte{0xEF, 0xBB, 0xBF})
		}
		csvWriter = csv.NewWriter(cw)
		if req.Format == FormatTSV {
			csvWriter.Comma = '\t'
		}
		headers := make([]string, len(cols))
		for i, c := range cols {
			headers[i] = c.Name
		}
		if err := csvWriter.Write(headers); err != nil {
			_ = f.Close()
			finish("error", 0, cw.n, err.Error())
			return
		}
	case FormatJSON:
		if _, err := io.WriteString(cw, "["); err != nil {
			_ = f.Close()
			finish("error", 0, cw.n, err.Error())
			return
		}
	case FormatMarkdown:
		if nullStr == "" {
			nullStr = "NULL"
		}
		if err := writeMarkdownHeader(cw, cols); err != nil {
			_ = f.Close()
			finish("error", 0, cw.n, err.Error())
			return
		}
	}

	var totalRows int64
	rec := make([]string, len(cols))
	lastNotify := time.Now()

	for {
		batch, hasMore, berr := stream.NextBatch(ctx, 500)
		for _, row := range batch {
			switch req.Format {
			case FormatCSV, FormatTSV:
				for i := range cols {
					if i < len(row) && !row[i].IsNull {
						rec[i] = row[i].Text
					} else {
						rec[i] = nullStr
					}
				}
				if err := csvWriter.Write(rec); err != nil {
					_ = f.Close()
					finish("error", totalRows, cw.n, err.Error())
					return
				}
			case FormatJSON:
				if totalRows > 0 {
					if _, err := io.WriteString(cw, ","); err != nil {
						_ = f.Close()
						finish("error", totalRows, cw.n, err.Error())
						return
					}
				}
				if req.PrettyJSON {
					if _, err := io.WriteString(cw, "\n  "); err != nil {
						_ = f.Close()
						finish("error", totalRows, cw.n, err.Error())
						return
					}
				}
				objBytes, err := marshalOrderedRowJSON(cols, row)
				if err != nil {
					_ = f.Close()
					finish("error", totalRows, cw.n, err.Error())
					return
				}
				if _, err := cw.Write(objBytes); err != nil {
					_ = f.Close()
					finish("error", totalRows, cw.n, err.Error())
					return
				}
			case FormatMarkdown:
				if err := writeMarkdownRow(cw, cols, row, nullStr); err != nil {
					_ = f.Close()
					finish("error", totalRows, cw.n, err.Error())
					return
				}
			}
			totalRows++
		}

		if berr != nil {
			_ = f.Close()
			if errors.Is(berr, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
				finish("canceled", totalRows, cw.n, "export canceled")
			} else {
				finish("error", totalRows, cw.n, berr.Error())
			}
			return
		}

		if time.Since(lastNotify) > 500*time.Millisecond {
			lastNotify = time.Now()
			job.mu.Lock()
			job.res.RowsExported = totalRows
			job.res.BytesWritten = cw.n
			job.res.ElapsedMS = time.Since(start).Milliseconds()
			snap := job.res
			job.mu.Unlock()
			if m.notify != nil {
				m.notify(snap)
			}
		}

		if !hasMore {
			break
		}
	}

	if csvWriter != nil {
		csvWriter.Flush()
		if err := csvWriter.Error(); err != nil {
			_ = f.Close()
			finish("error", totalRows, cw.n, err.Error())
			return
		}
	}
	if req.Format == FormatJSON {
		if req.PrettyJSON && totalRows > 0 {
			_, _ = io.WriteString(cw, "\n")
		}
		_, _ = io.WriteString(cw, "]\n")
	}

	if err := bw.Flush(); err != nil {
		_ = f.Close()
		finish("error", totalRows, cw.n, err.Error())
		return
	}
	if err := f.Close(); err != nil {
		finish("error", totalRows, cw.n, err.Error())
		return
	}

	finish("completed", totalRows, cw.n, "")
}

// Cancel cancels an active streaming export.
func (m *Manager) Cancel(exportID string) (*ExportResult, error) {
	m.mu.RLock()
	job, ok := m.jobs[exportID]
	m.mu.RUnlock()
	if !ok {
		return nil, fmt.Errorf("export %q not found", exportID)
	}
	job.cancel()
	job.mu.Lock()
	snap := job.res
	job.mu.Unlock()
	return &snap, nil
}

// Status returns the latest known state of an export job.
func (m *Manager) Status(exportID string) (*ExportResult, error) {
	m.mu.RLock()
	job, ok := m.jobs[exportID]
	m.mu.RUnlock()
	if !ok {
		return nil, fmt.Errorf("export %q not found", exportID)
	}
	job.mu.Lock()
	snap := job.res
	job.mu.Unlock()
	return &snap, nil
}

// CancelAll cancels all running exports (called during shutdown).
func (m *Manager) CancelAll() {
	m.mu.RLock()
	jobs := make([]*exportJob, 0, len(m.jobs))
	for _, j := range m.jobs {
		jobs = append(jobs, j)
	}
	m.mu.RUnlock()
	for _, j := range jobs {
		j.cancel()
	}
}

func validateFormat(f Format) error {
	switch f {
	case FormatCSV, FormatTSV, FormatJSON, FormatMarkdown:
		return nil
	default:
		return fmt.Errorf("unsupported export format %q (expected csv, tsv, json, markdown)", f)
	}
}

func createSafeFile(path string) (*os.File, error) {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, fmt.Errorf("creating export directory: %w", err)
		}
	}
	return os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
}

// marshalOrderedRowJSON emits a JSON object preserving column order and exact number/null types.
func marshalOrderedRowJSON(cols []values.Column, row []values.Cell) ([]byte, error) {
	var buf bytes.Buffer
	buf.WriteByte('{')
	seen := make(map[string]int, len(cols))
	for i, c := range cols {
		if i > 0 {
			buf.WriteByte(',')
		}
		name := c.Name
		if name == "" {
			name = fmt.Sprintf("column_%d", i+1)
		}
		if cnt := seen[name]; cnt > 0 {
			seen[name] = cnt + 1
			name = fmt.Sprintf("%s_%d", name, cnt+1)
		} else {
			seen[name] = 1
		}
		kb, err := json.Marshal(name)
		if err != nil {
			return nil, err
		}
		buf.Write(kb)
		buf.WriteByte(':')

		var val any
		if i < len(row) {
			val = row[i].ExportJSONValue()
		}
		vb, err := json.Marshal(val)
		if err != nil {
			return nil, err
		}
		buf.Write(vb)
	}
	buf.WriteByte('}')
	return buf.Bytes(), nil
}

func writeMarkdownHeader(w io.Writer, cols []values.Column) error {
	var b strings.Builder
	b.WriteString("|")
	for _, c := range cols {
		b.WriteString(" ")
		b.WriteString(escapeMarkdownCell(c.Name))
		b.WriteString(" |")
	}
	b.WriteString("\n|")
	for range cols {
		b.WriteString(" --- |")
	}
	b.WriteString("\n")
	_, err := io.WriteString(w, b.String())
	return err
}

func writeMarkdownRow(w io.Writer, cols []values.Column, row []values.Cell, nullStr string) error {
	var b strings.Builder
	b.WriteString("|")
	for i := range cols {
		b.WriteString(" ")
		if i < len(row) && !row[i].IsNull {
			b.WriteString(escapeMarkdownCell(row[i].Text))
		} else {
			b.WriteString(escapeMarkdownCell(nullStr))
		}
		b.WriteString(" |")
	}
	b.WriteString("\n")
	_, err := io.WriteString(w, b.String())
	return err
}

func escapeMarkdownCell(s string) string {
	s = strings.ReplaceAll(s, "\r\n", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "|", `\|`)
	return s
}

type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	k, err := c.w.Write(p)
	c.n += int64(k)
	return k, err
}
