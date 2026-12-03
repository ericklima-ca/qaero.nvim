package sqlparse

import (
	"strings"
	"unicode"
)

// Statement represents a single SQL statement span within a source buffer.
type Statement struct {
	SQL         string `json:"sql"`
	StartOffset int    `json:"start_offset"`
	EndOffset   int    `json:"end_offset"`
	StartLine   int    `json:"start_line"` // 1-based
	StartCol    int    `json:"start_col"`  // 1-based byte column
	EndLine     int    `json:"end_line"`   // 1-based
	EndCol      int    `json:"end_col"`    // 1-based byte column
}

// SplitResult holds all parsed statements and whether statement boundaries were uncertain.
type SplitResult struct {
	Statements []Statement `json:"statements"`
	Uncertain  bool        `json:"uncertain"`
	Reason     string      `json:"reason,omitempty"`
}

// Split parses PostgreSQL SQL into statements while respecting single quotes,
// E'...' escapes, double-quoted identifiers, dollar-quoted strings ($tag$...$tag$),
// line comments (--), and nested block comments (/* /* */ */).
func Split(src string) SplitResult {
	res := SplitResult{
		Statements: make([]Statement, 0),
	}
	n := len(src)
	if n == 0 {
		return res
	}

	line, col := 1, 1
	stmtStartOffset := 0
	stmtStartLine, stmtStartCol := 1, 1
	hasCode := false
	// Track SQLite `CREATE [TEMP|TEMPORARY] TRIGGER ... BEGIN ... [CASE ... END] ... END;` blocks
	// without affecting PostgreSQL standalone `BEGIN; ... COMMIT;` transactions.
	leadWords := make([]string, 0, 3)
	isTriggerStmt := false
	triggerDepth := 0

	advance := func(b byte) {
		if b == '\n' {
			line++
			col = 1
		} else {
			col++
		}
	}

	emit := func(endOffset, endLine, endCol int) {
		raw := src[stmtStartOffset:endOffset]
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || !hasCode {
			return
		}
		// Compute tight bounds for trimmed content.
		lead := len(raw) - len(strings.TrimLeftFunc(raw, unicode.IsSpace))
		trail := len(raw) - len(strings.TrimRightFunc(raw, unicode.IsSpace))
		sOff := stmtStartOffset + lead
		eOff := endOffset - trail
		sLine, sCol := offsetToLineCol(src, sOff)
		eLine, eCol := offsetToLineCol(src, eOff)
		res.Statements = append(res.Statements, Statement{
			SQL:         src[sOff:eOff],
			StartOffset: sOff,
			EndOffset:   eOff,
			StartLine:   sLine,
			StartCol:    sCol,
			EndLine:     eLine,
			EndCol:      eCol,
		})
	}

	i := 0
	for i < n {
		c := src[i]

		// Line comment: -- ... \n
		if c == '-' && i+1 < n && src[i+1] == '-' {
			advance(src[i])
			advance(src[i+1])
			i += 2
			for i < n && src[i] != '\n' {
				advance(src[i])
				i++
			}
			continue
		}

		// Nested block comment: /* ... */
		if c == '/' && i+1 < n && src[i+1] == '*' {
			depth := 1
			advance(src[i])
			advance(src[i+1])
			i += 2
			for i < n && depth > 0 {
				if src[i] == '/' && i+1 < n && src[i+1] == '*' {
					depth++
					advance(src[i])
					advance(src[i+1])
					i += 2
				} else if src[i] == '*' && i+1 < n && src[i+1] == '/' {
					depth--
					advance(src[i])
					advance(src[i+1])
					i += 2
				} else {
					advance(src[i])
					i++
				}
			}
			if depth > 0 {
				res.Uncertain = true
				res.Reason = "unterminated block comment"
			}
			continue
		}

		// C-style escaped string literal: E'...' or e'...'
		if (c == 'E' || c == 'e') && i+1 < n && src[i+1] == '\'' && (i == 0 || !isIdentPart(src[i-1])) {
			hasCode = true
			advance(src[i])
			advance(src[i+1])
			i += 2
			closed := false
			for i < n {
				if src[i] == '\\' && i+1 < n {
					advance(src[i])
					advance(src[i+1])
					i += 2
					continue
				}
				if src[i] == '\'' {
					advance(src[i])
					i++
					if i < n && src[i] == '\'' {
						advance(src[i])
						i++
						continue
					}
					closed = true
					break
				}
				advance(src[i])
				i++
			}
			if !closed {
				res.Uncertain = true
				res.Reason = "unterminated escaped string literal"
			}
			continue
		}

		// Standard single-quoted string literal: '...'
		if c == '\'' {
			hasCode = true
			advance(src[i])
			i++
			closed := false
			for i < n {
				if src[i] == '\'' {
					advance(src[i])
					i++
					if i < n && src[i] == '\'' {
						advance(src[i])
						i++
						continue
					}
					closed = true
					break
				}
				advance(src[i])
				i++
			}
			if !closed {
				res.Uncertain = true
				res.Reason = "unterminated string literal"
			}
			continue
		}

		// Double-quoted identifier: "..."
		if c == '"' {
			hasCode = true
			advance(src[i])
			i++
			closed := false
			for i < n {
				if src[i] == '"' {
					advance(src[i])
					i++
					if i < n && src[i] == '"' {
						advance(src[i])
						i++
						continue
					}
					closed = true
					break
				}
				advance(src[i])
				i++
			}
			if !closed {
				res.Uncertain = true
				res.Reason = "unterminated quoted identifier"
			}
			continue
		}

		// Backtick-quoted identifier (SQLite / MySQL compatibility): `...`
		if c == '`' {
			hasCode = true
			advance(src[i])
			i++
			closed := false
			for i < n {
				if src[i] == '`' {
					advance(src[i])
					i++
					if i < n && src[i] == '`' {
						advance(src[i])
						i++
						continue
					}
					closed = true
					break
				}
				advance(src[i])
				i++
			}
			if !closed {
				res.Uncertain = true
				res.Reason = "unterminated backtick identifier"
			}
			continue
		}

		// Dollar-quoted string: $$...$$ or $tag$...$tag$
		if c == '$' {
			if tag, tagLen, ok := parseDollarTag(src[i:]); ok {
				hasCode = true
				for k := 0; k < tagLen; k++ {
					advance(src[i+k])
				}
				i += tagLen
				closed := false
				for i < n {
					if src[i] == '$' && strings.HasPrefix(src[i:], tag) {
						for k := 0; k < tagLen; k++ {
							advance(src[i+k])
						}
						i += tagLen
						closed = true
						break
					}
					advance(src[i])
					i++
				}
				if !closed {
					res.Uncertain = true
					res.Reason = "unterminated dollar-quoted string " + tag
				}
				continue
			}
		}

		// Semicolon terminates statement (unless inside a SQLite CREATE TRIGGER ... BEGIN ... END block).
		if c == ';' {
			if triggerDepth > 0 {
				advance(c)
				i++
				continue
			}
			endLine, endCol := line, col
			emit(i, endLine, endCol)
			advance(c)
			i++
			stmtStartOffset = i
			stmtStartLine, stmtStartCol = line, col
			hasCode = false
			leadWords = leadWords[:0]
			isTriggerStmt = false
			triggerDepth = 0
			continue
		}

		// Scan SQL keyword words to detect `CREATE [TEMP|TEMPORARY] TRIGGER ... BEGIN ... END`.
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {
			hasCode = true
			wStart := i
			for i < n && isIdentPart(src[i]) {
				advance(src[i])
				i++
			}
			word := strings.ToUpper(src[wStart:i])
			if len(leadWords) < 3 {
				leadWords = append(leadWords, word)
				if (len(leadWords) == 2 && leadWords[0] == "CREATE" && leadWords[1] == "TRIGGER") ||
					(len(leadWords) == 3 && leadWords[0] == "CREATE" && (leadWords[1] == "TEMP" || leadWords[1] == "TEMPORARY") && leadWords[2] == "TRIGGER") {
					isTriggerStmt = true
				}
			}
			if isTriggerStmt {
				switch word {
				case "BEGIN":
					if triggerDepth == 0 {
						triggerDepth = 1
					}
				case "CASE":
					if triggerDepth > 0 {
						triggerDepth++
					}
				case "END":
					if triggerDepth > 0 {
						triggerDepth--
					}
				}
			}
			continue
		}

		if !isSpaceByte(c) {
			hasCode = true
		}
		advance(c)
		i++
	}

	if triggerDepth > 0 && !res.Uncertain {
		res.Uncertain = true
		res.Reason = "unterminated trigger BEGIN...END block"
	}

	_ = stmtStartLine
	_ = stmtStartCol
	emit(n, line, col)
	return res
}

// StatementAt returns the statement containing the 1-based (line, col) cursor position.
func StatementAt(src string, line, col int) (*Statement, bool, string) {
	if line < 1 {
		line = 1
	}
	if col < 1 {
		col = 1
	}
	res := Split(src)
	if res.Uncertain {
		return nil, true, res.Reason
	}
	if len(res.Statements) == 0 {
		return nil, false, ""
	}

	offset := lineColToOffset(src, line, col)

	// Exact containment (including right on the trailing semicolon / end offset).
	for i := range res.Statements {
		st := &res.Statements[i]
		if offset >= st.StartOffset && offset <= st.EndOffset+1 {
			return st, false, ""
		}
	}

	// If cursor is on whitespace/comments inside a line with a single statement or just after a statement,
	// pick the closest preceding statement on the same line, or the next statement if before the first.
	for i := range res.Statements {
		st := &res.Statements[i]
		if line >= st.StartLine && line <= st.EndLine {
			return st, false, ""
		}
	}

	// Fallback: nearest statement before cursor, otherwise first statement.
	var prev *Statement
	for i := range res.Statements {
		st := &res.Statements[i]
		if st.StartOffset <= offset {
			prev = st
		}
	}
	if prev != nil {
		return prev, false, ""
	}
	return &res.Statements[0], false, ""
}

// DetectMutationKind performs a best-effort client-side check for common mutating SQL keywords.
// This is strictly an advisory UI safeguard (for confirmation prompts), NOT a security control.
func DetectMutationKind(sql string) (string, bool) {
	kw := leadingKeyword(sql)
	switch kw {
	case "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "REPLACE",
		"DROP", "ALTER", "CREATE", "TRUNCATE", "GRANT", "REVOKE",
		"VACUUM", "REINDEX", "CLUSTER", "COMMENT", "COPY", "CALL", "DO",
		"ATTACH", "DETACH":
		return kw, true
	case "WITH":
		// Check if CTE contains data-modifying statement.
		upper := stripCommentsAndStrings(sql)
		for _, m := range []string{"INSERT", "UPDATE", "DELETE", "MERGE"} {
			if containsWord(upper, m) {
				return "WITH/" + m, true
			}
		}
		return "", false
	default:
		return "", false
	}
}

func leadingKeyword(sql string) string {
	cleaned := strings.TrimSpace(stripLeadingComments(sql))
	cleaned = strings.TrimLeft(cleaned, "(")
	cleaned = strings.TrimSpace(cleaned)
	var b strings.Builder
	for i := 0; i < len(cleaned); i++ {
		c := cleaned[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {
			b.WriteByte(c)
		} else {
			break
		}
	}
	return strings.ToUpper(b.String())
}

func stripLeadingComments(s string) string {
	i := 0
	n := len(s)
	for i < n {
		for i < n && isSpaceByte(s[i]) {
			i++
		}
		if i+1 < n && s[i] == '-' && s[i+1] == '-' {
			i += 2
			for i < n && s[i] != '\n' {
				i++
			}
			continue
		}
		if i+1 < n && s[i] == '/' && s[i+1] == '*' {
			depth := 1
			i += 2
			for i < n && depth > 0 {
				if i+1 < n && s[i] == '/' && s[i+1] == '*' {
					depth++
					i += 2
				} else if i+1 < n && s[i] == '*' && s[i+1] == '/' {
					depth--
					i += 2
				} else {
					i++
				}
			}
			continue
		}
		break
	}
	return s[i:]
}

func stripCommentsAndStrings(s string) string {
	var b strings.Builder
	n := len(s)
	for i := 0; i < n; {
		c := s[i]
		if c == '-' && i+1 < n && s[i+1] == '-' {
			i += 2
			for i < n && s[i] != '\n' {
				i++
			}
			b.WriteByte(' ')
			continue
		}
		if c == '/' && i+1 < n && s[i+1] == '*' {
			depth := 1
			i += 2
			for i < n && depth > 0 {
				if i+1 < n && s[i] == '/' && s[i+1] == '*' {
					depth++
					i += 2
				} else if i+1 < n && s[i] == '*' && s[i+1] == '/' {
					depth--
					i += 2
				} else {
					i++
				}
			}
			b.WriteByte(' ')
			continue
		}
		if c == '\'' {
			i++
			for i < n {
				if s[i] == '\'' {
					i++
					if i < n && s[i] == '\'' {
						i++
						continue
					}
					break
				}
				i++
			}
			b.WriteByte(' ')
			continue
		}
		if c == '$' {
			if tag, tagLen, ok := parseDollarTag(s[i:]); ok {
				i += tagLen
				for i < n {
					if s[i] == '$' && strings.HasPrefix(s[i:], tag) {
						i += tagLen
						break
					}
					i++
				}
				b.WriteByte(' ')
				continue
			}
		}
		b.WriteByte(byte(unicode.ToUpper(rune(c))))
		i++
	}
	return b.String()
}

func containsWord(s, word string) bool {
	idx := 0
	for {
		pos := strings.Index(s[idx:], word)
		if pos < 0 {
			return false
		}
		start := idx + pos
		end := start + len(word)
		leftOK := start == 0 || !isIdentPart(s[start-1])
		rightOK := end == len(s) || !isIdentPart(s[end])
		if leftOK && rightOK {
			return true
		}
		idx = start + 1
	}
}

func parseDollarTag(s string) (string, int, bool) {
	if len(s) < 2 || s[0] != '$' {
		return "", 0, false
	}
	if s[1] == '$' {
		return "$$", 2, true
	}
	// First character of a dollar-quote tag cannot be a digit (so $1 is a positional param).
	if !isDollarTagStart(s[1]) {
		return "", 0, false
	}
	for i := 2; i < len(s); i++ {
		if s[i] == '$' {
			return s[:i+1], i + 1, true
		}
		if !isDollarTagPart(s[i]) {
			return "", 0, false
		}
	}
	return "", 0, false
}

func isDollarTagStart(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

func isDollarTagPart(c byte) bool {
	return isDollarTagStart(c) || (c >= '0' && c <= '9')
}

func isIdentPart(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$'
}

func isSpaceByte(c byte) bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'
}

func offsetToLineCol(src string, offset int) (int, int) {
	if offset < 0 {
		offset = 0
	}
	if offset > len(src) {
		offset = len(src)
	}
	line, col := 1, 1
	for i := 0; i < offset; i++ {
		if src[i] == '\n' {
			line++
			col = 1
		} else {
			col++
		}
	}
	return line, col
}

func lineColToOffset(src string, targetLine, targetCol int) int {
	line, col := 1, 1
	for i := 0; i < len(src); i++ {
		if line == targetLine && col == targetCol {
			return i
		}
		if src[i] == '\n' {
			if line == targetLine {
				return i
			}
			line++
			col = 1
		} else {
			col++
		}
	}
	return len(src)
}
