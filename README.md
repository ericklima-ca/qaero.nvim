# qaero.nvim

A lightweight, keyboard-first database management toolkit for Neovim (0.11+), built with a native Lua frontend and a persistent pure-Go database engine (`pgx/v5` for PostgreSQL + `modernc.org/sqlite` for SQLite) communicating over newline-delimited JSON-RPC 2.0 on stdio.

## Features

- **Floating SQL Studio**: Press `:Qaero` (or `<M-d>` / `<leader>dd`) to toggle a multi-pane floating workspace over your code — minimize/restore anytime without losing tabs, scroll position, or running queries, maximize (`z` / `:QaeroMaximize`), pane-zoom (`Z` / `:QaeroZoom`), or hide the sidebar (`<C-b>` / `:QaeroSidebar`).
- **Global persisted SQL tabs & active statement gutter**: Open multiple tabs (`:QaeroTabNew`, `:QaeroTabNext`/`Prev`, `:QaeroTabRename`, `:QaeroTabClose`, `:QaeroTabStar`) saved under `~/.local/share/qaero/workspace/` (`0700`/`0600`), while skipping on-disk SQL persistence for `history = false` profiles. A pure-Lua PostgreSQL parser highlights the active statement under your cursor with a `▎` gutter.
- **Minimalist borderless results with sticky headers & 4 output tabs**: Results stay pinned with a frozen Nerd Font type-icon header (synced horizontally via `WinScrolled`), row numbers (`#`), live Record Inspector Drawer (`v`), Column Quick Stats (`S`), and 4 output tabs: `1:Data`, `2:Explain`, `3:Messages` (with live PostgreSQL `RAISE NOTICE` streaming and `<CR>` jump-to-error-line), and `4:Runs` (in-session execution log).
- **3-mode Sidebar (`1:Catalog | 2:History | 3:Saved`)**: Browse connections → databases → schemas → objects with `/` live filtering, folder counts, and nvim-tree shortcuts; inspect date-grouped query history; or launch starred queries from `Saved`.
- **PostgreSQL & SQLite connectivity**:
  - **PostgreSQL**: Local, Docker, remote, and managed PostgreSQL (including Azure Database for PostgreSQL Flexible Server) with password authentication and validated TLS (`disable`, `allow`, `prefer`, `require`, `verify-ca`, `verify-full`, custom CA/client certificates).
  - **SQLite (pure Go, zero CGO)**: Local `.db`/`.sqlite`/`.sqlite3` files, `:memory:`, `sqlite:///...` / `file:...` URIs, `.env` imports (`DATABASE_URL="file:./dev.db"`), verbatim DDL from `sqlite_master`, `EXPLAIN QUERY PLAN` trees, capability-aware sidebar (`tables`, `views`, `triggers`), and strict read-only mode (`mode=ro` + `PRAGMA query_only = ON`).
- **Zero-cost lazy startup**: Registers `:Qaero*` commands without starting the Go engine or opening any database connections until first use.
- **Asynchronous SQL execution & cancellation**: Execute the current statement (using a PostgreSQL-aware tokenizer that respects `$tag$...$tag$`, single/escaped strings, and nested comments), visual selection, or entire buffer without blocking Neovim. Cancel long-running queries with `:QaeroCancel` (issues server-side PostgreSQL cancellation).
- **Multi-statement support**: Executes multiple statements sequentially and keeps every result set inspectable (`[` / `]`) without silently discarding earlier results.
- **Lossless typed result explorer**: Keeps structured values (`is_null`, exact `int8`/`numeric`/`jsonb`/`bytea`/`timestamp` text) completely separate from display formatting. Supports batch fetching (`n`), explicit truncation warnings, local sort (`s`) and filter (`f`), cell/record inspection (`<CR>` / `v`), and copying exact underlying values (`yy`, `yr`).
- **Explicit per-buffer context**: Every SQL buffer binds explicitly to a connection profile and displays connection, database, environment, and `[RO]` status. Switching explorer selection never silently rebinds an open SQL buffer.
- **Read-only & production safeguards**: Profiles with `readonly = true` enforce PostgreSQL `default_transaction_read_only = on` at the server session level alongside client-side confirmation prompts.
- **Local SQLite query history**: Searchable via `:QaeroHistory` or sidebar mode `2:History`, stored with `0700`/`0600` permissions, redacted errors, opt-out per profile (`history = false`), retention limits, and never storing credentials, parameters, or result rows.
- **Bounded & streaming exports**: Export loaded rows (file, clipboard, buffer) or run a full cancellable streaming export bypassing display limits to CSV, TSV, JSON (preserving exact integer/decimal precision), or Markdown tables.
- **Diagnostics, optional `nvim-cmp` source & `:checkhealth qaero`**: Inline `vim.diagnostic` markers on PostgreSQL error positions, optional schema/alias-aware completion via `require("qaero.integrations.cmp").register()`, and health checks that never expose secrets.
- **Ordinary Copilot compatibility**: Scratchpads and tabs use standard `filetype = "sql"`, so existing Copilot inline completions work out of the box with zero mandatory AI dependency.

## Requirements

- Neovim `0.11+`
- Go `1.24+` (for building the local `qaero-engine` binary from source)

## Installation (`lazy.nvim`)

```lua
return {
  "ericklima-ca/qaero.nvim",
  build = ":QaeroBuild", -- works cross-platform on Windows, macOS, and Linux (or ./scripts/build.sh / .\scripts\build.ps1)
  cmd = {
    "Qaero",
    "QaeroMaximize",
    "QaeroZoom",
    "QaeroSidebar",
    "QaeroOpenFile",
    "QaeroTabNew",
    "QaeroTabNext",
    "QaeroTabPrev",
    "QaeroTabRename",
    "QaeroTabClose",
    "QaeroTabStar",
    "QaeroConnect",
    "QaeroDisconnect",
    "QaeroTestConnection",
    "QaeroQuery",
    "QaeroQueryAll",
    "QaeroScratch",
    "QaeroExplorer",
    "QaeroFindTable",
    "QaeroResults",
    "QaeroHistory",
    "QaeroExport",
    "QaeroExplain",
    "QaeroCancel",
  },
  opts = {
    connections = {
      development = {
        driver = "postgres",
        url = { env = "DEV_DATABASE_URL" },
        environment = "development",
        tls = { mode = "prefer" },
      },
      local_sqlite = {
        driver = "sqlite",
        path = "./app.db", -- or ":memory:", or url = { dotenv = ".env", key = "DATABASE_URL" }
        environment = "development",
        readonly = false,
      },
      azure_prod = {
        driver = "postgres",
        host = "myserver.postgres.database.azure.com",
        port = 5432,
        database = "application",
        user = "app_reader",
        password = { env = "AZURE_PG_PASSWORD" },
        tls = { mode = "verify-full" },
        environment = "production",
        readonly = true,
        history = false,
        ai = false,
      },
    },
    ui = {
      layout = "horizontal",
      icons = "nerd",              -- "nerd" or "ascii"
      studio = {
        mode = "float", -- "float" | "maximized"
        width = 0.90,
        height = 0.88,
        backdrop = true,
        backdrop_blend = 35,
        sidebar_width = 32,
        editor_ratio = 0.48,
        drawer_ratio = 0.34,
        sticky_header = true,
        persist_tabs = true,
      },
      explorer = { enabled = true, width = 34 },
      keymaps = false, -- set true to enable default <leader>d* mappings
    },
    results = {
      batch_size = 100,
      max_rows = 10000,
      max_cell_width = 48,
      show_types = false,
    },
    query = {
      timeout_ms = 30000,
      confirm_mutations = true,
    },
    history = {
      enabled = true,
      max_entries = 1000,
      retain_days = 30,
      store_parameters = false,
    },
  },
}
```

Run `:checkhealth qaero` after installation to verify Neovim compatibility, the `qaero-engine` binary, and the JSON-RPC handshake.

## Managing Connections (Zero Restart)

Register databases directly inside Neovim without editing Lua config files:

- **Interactive floating modal**: Run `:QaeroAddConnection` (or press `a` in `:QaeroExplorer`, or choose `+ Add new connection...` inside `:QaeroConnect`):
  - Cycle **Driver** between `postgres` and `sqlite` (SQLite shows a clean file-path picker with tab completion and hides host/port/TLS fields).
  - Press `u` to **paste a connection URL or SQLite path** (`postgres://user:pass@host:5432/db`, `sqlite:///path/to/app.db`, `file:./dev.db`, `./app.db`, or `:memory:`) — auto-detects the driver and extracts credentials safely into OS Keychain or session prompt (never saved as plaintext).
  - Press `E` to **import from project `.env` / `.env.local`** — detects both PostgreSQL and SQLite (`DATABASE_URL="file:./dev.db"`, `SQLITE_PATH`) variables with redacted previews and stores only a safe `{ dotenv = ".env", key = "DATABASE_URL" }` reference.
  - Press `t` to **test connectivity** live inside the modal.
  - Press `s` to **save & connect** immediately.
- **Ephemeral quick-connect**: `:QaeroConnect postgres://user:pass@localhost:5432/mydb`, `:QaeroConnect ./app.db`, `:QaeroConnect sqlite:///tmp/app.sqlite`, or `:QaeroConnect :memory:` connects for the current session without writing anything to disk.
- **Layered profile stores**:
  1. Static `opts.connections` in Lua config (`{config}`)
  2. Persistent user store at `~/.local/share/qaero/connections.json` (`0600` perms, strictly non-secret metadata; `{user}`)
  3. Optional git-committable project `.qaero.json` (`{project}`), gated behind a one-time hash-verified trust prompt (`:QaeroTrustProject`) and never auto-connecting.
  4. Ephemeral session connections (`{ephemeral}`)
- **Credential providers**: OS Keychain (`macos-keychain` via `/usr/bin/security`, `windows-credential-manager` via Win32 `advapi32.dll`, `linux-secret-tool`), `{ env = "VAR" }`, `{ dotenv = ".env", key = "DATABASE_URL" }`, or `{ prompt = true }`.

## Commands

| Command | Action |
| --- | --- |
| `:Qaero` | Toggle Floating SQL Studio (minimize/restore without losing tabs or running queries) |
| `:QaeroMaximize` | Toggle Floating Studio between floating (`90%x88%`) and full-screen maximized |
| `:QaeroZoom [pane]` | Toggle single-pane zoom inside the Floating Studio (`editor` or `results`) |
| `:QaeroSidebar` | Toggle the 3-mode studio sidebar (`Catalog \| History \| Saved`) |
| `:QaeroOpenFile` | Open the current `.sql` file buffer inside the Floating Studio |
| `:QaeroTabNew [name]` | Create a new persisted SQL editor tab |
| `:QaeroTabNext` / `:QaeroTabPrev` | Switch to next / previous SQL editor tab |
| `:QaeroTabRename [name]` | Rename the active SQL editor tab |
| `:QaeroTabClose` | Close the active SQL editor tab |
| `:QaeroTabStar` | Save the active SQL tab as a starred query in `3:Saved` |
| `:QaeroConnect [profile\|url\|path]` | Select/connect a profile, add a new one, or quick-connect a `postgres://`, `sqlite://`, `./app.db`, or `:memory:` target |
| `:QaeroAddConnection` | Open interactive modal to register a new database |
| `:QaeroEditConnection [profile]` | Edit a saved/project connection profile |
| `:QaeroDeleteConnection [profile]` | Delete a saved/project profile (and optionally its OS Keychain secret) |
| `:QaeroTrustProject` | Inspect and approve a project-local `.qaero.json` file |
| `:QaeroDisconnect [profile]` | Disconnect an active profile |
| `:QaeroTestConnection [profile]` | Test connectivity and TLS without keeping a session open |
| `:QaeroQuery` | Execute current statement or visual selection (`:'<,'>QaeroQuery`) |
| `:QaeroQueryAll` | Execute all statements in the current buffer |
| `:QaeroScratch [profile]` | Open a new SQL scratchpad tab |
| `:QaeroExplorer` | Toggle schema explorer sidebar |
| `:QaeroFindTable [pattern]` | Search tables/views and browse, inspect, or generate SQL |
| `:QaeroResults` | Open or focus results window |
| `:QaeroHistory [query]` | Search local query history and open in a tab |
| `:QaeroExport [format]` | Export loaded rows or stream full query results (`csv`, `tsv`, `json`, `markdown`) |
| `:QaeroExplain[!]` | Show PostgreSQL `EXPLAIN` plan in the `Explain` tab (add `!` for confirmed `EXPLAIN ANALYZE`) |
| `:QaeroCancel` | Cancel active query or streaming export |

## Buffer-local Keymaps

Restricted strictly to Qaero plugin buffers (`qaero-explorer`, `qaero-results`, and Floating Studio tabs). Normal code buffers retain standard Neovim editing behavior.

### Floating Studio Navigation

- `<C-h>` / `<C-j>` / `<C-k>` / `<C-l>`: Trapped focus navigation between Sidebar, SQL Editor, Results, and Record Drawer
- `<C-b>`: Toggle left sidebar
- `<M-h>` / `<M-l>` (or `<leader>d[` / `<leader>d]`): Previous / next SQL tab
- `z` (explorer/results) / `:QaeroMaximize`: Toggle full-screen maximized studio
- `Z` (explorer/results) / `:QaeroZoom`: Toggle single-pane zoom
- `q` (explorer/results) / `:Qaero`: Minimize studio back to code

### 3-Mode Sidebar (`qaero-explorer` — nvim-tree style)

- `1` / `2` / `3`: Switch sidebar mode (`Catalog` / `History` / `Saved`)
- `/` / `<Esc>`: Live inline filter across objects, history, or saved queries
- `l` / `<Right>`: Expand node (or step into first child)
- `h` / `<Left>`: Collapse node (or jump to parent)
- `<CR>`: Toggle expand/collapse, inspect leaf, or open History/Saved query in a tab
- `o` / `b`: Open / browse bounded preview rows (table / view)
- `<BS>` / `W`: Collapse parent node / collapse all nodes
- `a`: Add new database connection (floating modal)
- `e` / `r`: Edit / rename selected connection profile
- `d`: Delete connection/history/saved entry (with prompt) or open a reviewable `DROP` SQL draft on a table/view
- `i` / `K` / `P`: Inspect metadata, columns, constraints, indexes, and DDL
- `g`: Generate SQL template (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `CREATE`, `DROP`)
- `s` / `n`: Open SQL tab bound to selected connection/schema
- `y` / `Y`: Copy qualified name (`"schema"."table"`) / copy `SELECT` query
- `t`: Live test selected connection & TLS
- `c` / `x`: Connect / disconnect profile
- `f`: Fuzzy find table/view (`:QaeroFindTable`)
- `R`: Refresh and invalidate cached metadata
- `m` / `M`: Contextual action menu / Connections Manager dashboard
- `?` / `g?`: Styled interactive help cheat-sheet

### Results (`qaero-results`)

- `1` / `2` / `3` / `4`: Switch output tab (`Data` / `Explain` / `Messages` / `Runs`)
- `v`: Toggle live right-hand Record Inspector Drawer (pretty-prints JSONB; `yy` copies field)
- `S`: Show Column Quick Stats popup (`count`, `nulls`, `distinct`, `min`, `max`, `sum`, `avg`)
- `<CR>`: Inspect full cell/record (`Data`), jump to PostgreSQL error line (`Messages`), or restore a previous run (`Runs`)
- `yy`: Copy exact underlying cell value (never truncated display text)
- `yr`: Copy full row as TSV
- `n`: Fetch next batch of rows from server
- `]` / `[`: Switch between result sets (multi-statement queries)
- `s`: Sort loaded rows by column under cursor
- `f` / `F`: Filter loaded rows with SQL predicates (e.g. `tier = pro AND total > 200`, `IS NULL`, `IN`, `BETWEEN`, `LIKE`) or plain text / clear filter
- `t`: Toggle column data types in header
- `e`: Export results
- `z` / `Z`: Maximize studio / Zoom results pane
- `?`: Show help

## Statusline & Optional `nvim-cmp` Integration

```lua
-- Statusline (also shows background running queries when studio is minimized):
require("qaero").statusline()

-- Optional schema-aware nvim-cmp source (tables after `schema.`, columns after `alias.`):
require("qaero.integrations.cmp").register()
-- Then include `{ name = "qaero" }` in your nvim-cmp sources.
```

`statusline()` returns e.g. `DB: azure_prod · application · [PRODUCTION] · [RO]` for bound SQL buffers, `󰆼 Qaero: running (1)...` when a background query is executing while the studio is minimized, or `""` otherwise.

## Security Model & Known Limitations (v0.1)

- **Secret handling**: Prefer `{ env = "VAR_NAME" }` or `{ prompt = true }` over plaintext credentials. Credentials are redacted from logs/errors and never written to query history or `:checkhealth` output.
- **Read-only profiles**: Database-enforced restricted roles / file permissions remain the primary security control. Setting `readonly = true` additionally instructs PostgreSQL to set `default_transaction_read_only = on` and opens SQLite with `mode=ro` + `PRAGMA query_only = ON`.
- **Client-side timing**: Elapsed durations shown in results represent client-observed time (including network & decoding), distinct from PostgreSQL `EXPLAIN ANALYZE` server execution time.
- **DDL inspection**: PostgreSQL table `CREATE TABLE` definitions are reconstructed from `pg_catalog` (clearly labeled), while SQLite definitions are read verbatim from `sqlite_master`.
- **Planned for later releases**: Interactive data editing, explicit pinned transactions, MySQL driver, Azure Entra ID authentication, session/lock monitoring, backup/restore wrappers, and optional CopilotChat adapter (see roadmap).

## Development, Testing & Benchmarks

```bash
make build             # Build local bin/qaero-engine
make test              # Run Go unit tests (-race) and headless Neovim Lua unit tests
make test-integration  # Run PostgreSQL integration tests (requires QAERO_TEST_PG_URL)
make test-e2e          # Run headless Neovim + real engine + PostgreSQL E2E tests
make bench             # Run local startup & rendering benchmarks
make build-release     # Cross-compile release binaries + SHA256SUMS into dist/
```
