# qaero.nvim

A polished, lightweight, keyboard-first database IDE inside Neovim (`0.11+`), pairing a Neovim-native Lua workspace with a persistent pure-Go database engine for PostgreSQL, SQLite, and Databricks SQL over newline-delimited JSON-RPC 2.0.

Zero mandatory UI dependencies. Zero startup overhead (`~0.44 ms`, engine spawns lazily on first database action). Full Nerd Font and pure-ASCII fallback support across macOS, Linux, and Windows.

---

## Visual Tour

### Integrated SQL Studio (`:Qaero`)

```text
 ● development / PostgreSQL / app / public                     [DEV]  Ready  [studio]
╭─ 1:DB Cat │ 2:Hist │ 3:Sav ─╮ ╭─ orders.sql ● │ analysis.sql + ──────────────────────╮
│ / Filter catalog...         │ │ 1▎ SELECT id, customer_id, total, status, notes      │
│                             │ │ 2▎ FROM public.orders                                │
│ ▾ ● development             │ │ 3▎ WHERE status = 'pending'                          │
│   ▾ public                  │ │ 4▎ ORDER BY total DESC;                              │
│     ▾ Tables (8)            │ ╰─ dev (app) · limit:1000 · <leader>dq Run · <M-h/l> ──╯
│       ▾ orders              │ ╭─ 1:Data (100) │ 2:Explain │ 3:Messages │ 4:Runs ─────╮
│         PK id        bigint │ │  # │ # id │ # customer_id │ .00 total ▼ │ Aa status  │
│         FK cust_id   bigint │ │────┼──────┼───────────────┼─────────────┼────────────│
│            total    numeric │ │  1 │ 1042 │           307 │     2499.90 │ pending    │
│            status   varchar │ │  2 │ 1035 │           319 │     2372.40 │ pending    │
│     ▸ Views (3)             │ │  3 │ 1028 │           331 │     2244.90 │ pending    │
╰─ ? Help · A Actions · / ────╯ ╰─ <CR> Inspect · y Copy · f Filter · s Sort · c Cols ─╯
 ✓ 100 rows fetched · 14 ms · Cell 2:3 (customer_id)          ? Help · a Actions · <M-d>
```

### Connection Dashboard (cold start via `:Qaero` or `:QaeroActions`)

```text
╭─────────────────────── Qaero ───────────────────────╮
│                                                     │
│                      Q A E R O                      │
│             Neovim-native SQL workspace             │
│                                                     │
│  CONNECTIONS                                        │
│    1  ★ ● development       PostgreSQL · dev        │
│    2    ○ azure_prod        PostgreSQL · PROD · RO  │
│    3    ○ playground        SQLite · dev            │
│                                                     │
│  ACTIONS                                            │
│    n  New connection            Wizard / URL / .env │
│    w  Restore workspace             Open SQL Studio │
│    c  Manage connections       Edit / Test / Delete │
│    h  Recent queries                 Search history │
│    d  Diagnostics                :checkhealth qaero │
╰─ <CR>/1-9 Connect · f Star · t Test · ? Help · q ───╯
```

### Multi-Mode Record Inspector (`v` or `<CR>` in Results)

```text
╭─ Row 3/100 │ 1:Record │ 2:JSON │ 3:SQL ──────────╮
│  public.orders                                   │
│                                                  │
│  # id (bigint)  [PK]                             │
│    1028                                          │
│                                                  │
│  # customer_id (bigint)  [FK -> customers.id gf] │
│    331                                           │
│                                                  │
│  .00 total (numeric)                             │
│    2244.90                                       │
│                                                  │
│  Aa notes (text)                                 │
│    NULL                                          │
╰─ h/l Rec · y Copy · / Find · gf Follow · q Close ╯
```

---

## Key Capabilities

- **Adaptive Multi-Layout Workspace (`:QaeroActions` → *Change workspace layout...*)**:
  - `studio`: Explorer + SQL Editor + Results (+ optional Record Inspector drawer)
  - `editor`: Maximized SQL Editor focus
  - `data`: Compact query context + maximized Results
  - `side_by_side`: SQL Editor left | Results right (for wide monitors)
  - `compare`: Side-by-side manual inspection of two Pinned Result Snapshots
  - **Dual Presentation (`floating` or `docked`)**: Toggle between centered/maximized floating overlay and a dedicated native-split tabpage via the Action Palette or `qaero.workspace.toggle_presentation()` without losing tabs, results, or running queries.
- **Unified Visual Design System**:
  - Automatic dark/light colorscheme adaptation (`ColorScheme` autocmd), transparent terminal background preservation, user override protection (`default = true`), and distinct focused vs. inactive panel borders (`QaeroBorderFocused`).
  - Full Nerd Font and 100% pure-ASCII fallback support (`ui.icons = "ascii"` or `false`).
  - Verified responsive degradation from `80×24` laptop/tmux splits up to `200×60` ultrawide displays.
- **Contextual Action System & Discoverability**:
  - **Qaero Commands** (`:QaeroActions`, `?` in Qaero panels, `<leader>d:` in Studio SQL tabs) searches and executes commands from the current pane. It shows active shortcuts, disabled reasons, and a description of the selected command. Press `Ctrl-g` to cycle categories.
  - Zero-dependency native fuzzy Picker (`ui.picker = "native"`), plus optional thin adapters for `Snacks.nvim`, `Telescope.nvim`, and `fzf-lua` (`ui.picker = "auto"`).
  - Optional `which-key.nvim` group registration, `nvim-cmp`, and `blink.cmp` schema-aware completion sources.
- **Database Explorer (`1:Catalog | 2:History | 3:Saved`)**:
  - Lazy hierarchical exploration with real `PK` and `FK` column indicators (both PostgreSQL and SQLite), right-aligned column types & nullability markers, optional `~row` catalog estimates, object counts, per-node stale-response guards, `K` object metadata/DDL preview, FK reference lookup, and fuzzy catalog search (`f` in Explorer or `:QaeroActions`).
- **High-Performance Semantic Result Grid**:
  - Viewport-only `nvim_set_decoration_provider` rendering highlights only visible rows — keeping 10,000-row results crisp and memory-lean.
  - Semantic value highlighting clearly distinguishes numbers, strings, booleans, dates/timestamps, `NULL`, empty strings (`""`), JSON, binary, foreign keys, and truncated values — without ever mutating underlying lossless cell values.
  - Logical cell navigation (`<Tab>`/`<S-Tab>`/`H`/`L`/`0`/`$`/`gc`), non-intrusive selection (`<Space>` rect, `x` cell, `V` row, `C` col), exact-value Copy Menu (`y`: cell, row, column, range, headers, CSV, TSV, JSON, Markdown), Column Management (`c`: resize, auto-fit, hide/restore, reorder, freeze, reset), local SQL `WHERE`-style filtering (`f` / `F`), sorting (`s`), Column Quick Stats (`S`), Pinned Result Snapshots (`p` / `P`), and side-by-side comparison (`P` or `:QaeroActions`).
- **Multi-Mode Record Inspector (`v` / `<CR>`)**:
  - Switch between `1:Record`, `2:JSON` (lossless pretty-printed preserving large `int64`/`numeric` precision), and `3:SQL` (PK-based SQL only when table provenance & PK identity are known).
  - Navigate records with `h`/`l`, search fields with `/`, copy fields (`y`) or records (`Y`), and follow real foreign-key relationships (`gf`) with `<C-o>` back navigation.
- **Database Engine**:
  - PostgreSQL (`pgx/v5`): local, Docker, remote, Azure Flexible Server (including URLs with unencoded `@`/`#` in passwords and `psql` / libpq clipboard paste), validated TLS, live `RAISE NOTICE` streaming, `EXPLAIN` / `EXPLAIN ANALYZE`, server-side cancellation, and `default_transaction_read_only = on`.
  - SQLite (`modernc.org/sqlite`, pure Go, zero CGO): local `.db`/`.sqlite`/`.sqlite3`, `:memory:`, `file:` URIs, `.env` imports, verbatim DDL, `EXPLAIN QUERY PLAN`, and `mode=ro` + `PRAGMA query_only = ON`.
  - Databricks SQL (official Go driver): browser OAuth, SQL warehouse JDBC URL import, Unity Catalog browsing and completion, query cancellation, and text `EXPLAIN`.
- **Safe Workspace Persistence**:
  - Persists open SQL tabs, cursor & scroll positions, layout, presentation, recent/favorite connections, explorer expansion, and per-schema column preferences under `~/.local/share/qaero/workspace/` (`0700`/`0600`).
  - **Strictly never persists** credentials, query result rows, or SQL text for `history = false` profiles, and **never auto-executes** restored SQL.

---

## Requirements

- Neovim `0.11+`
- Go `1.26.11+` (for building `qaero-engine` locally via `:QaeroBuild`)

---

## Installation (`lazy.nvim`)

```lua
return {
  "ericklima-ca/qaero.nvim",
  build = ":QaeroBuild", -- cross-platform (macOS, Linux, Windows)
  cmd = {
    "Qaero",
    "QaeroActions",
    "QaeroConnect",
    "QaeroQuery",
    "QaeroExplain",
    "QaeroCancel",
  },
  keys = {
    { "<M-d>", "<cmd>Qaero<cr>", desc = "Database Studio" },
    { "<leader>d:", "<cmd>QaeroActions<cr>", desc = "Database Actions" },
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
        path = "./app.db",
        environment = "development",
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
      layout = "studio",          -- "studio" | "editor" | "data" | "side_by_side" | "compare"
      presentation = "floating",  -- "floating" | "docked"
      theme = "auto",
      border = "rounded",
      icons = "nerd",             -- true | false | "nerd" | "ascii"
      breadcrumbs = true,
      contextual_help = true,
      editor_question_palette = false, -- true maps ? to Qaero Commands in Studio SQL tabs
      statusbar = true,
      dashboard = true,
      picker = "auto",            -- "auto" | "native" | "snacks" | "telescope" | "fzf"
      explorer = {
        enabled = true,
        width = 32,
        include_system = false,
        show_column_types = true,
        show_keys = true,
        show_row_counts = false,
      },
      results = {
        sticky_header = true,
        alternating_rows = true,
        semantic_highlighting = true,
        highlight_cursor_row = true,
        highlight_cursor_cell = true,
        show_row_numbers = true,
        max_pinned = 6,
      },
      persistence = {
        workspace = true,
        results = false,
      },
      keymaps = false,            -- set true for opt-in <leader>d* global mappings
    },
    results = {
      batch_size = 100,
      max_rows = 10000,
      max_cell_width = 48,
      show_types = false,
      null_display = "NULL",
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

Run `:checkhealth qaero` after installing to verify Neovim compatibility, `qaero-engine`, JSON-RPC handshake, resolved picker, and optional integrations.

---

## Commands & Workflows

Qaero follows a minimal three-layer interaction model: **global Ex commands for top-level operations, Qaero Commands (`:QaeroActions`) for contextual operations, and buffer-local keymaps for frequent actions.**

| Command | Purpose |
| --- | --- |
| `:Qaero` | Open or toggle the SQL Studio workspace (shows Connection Dashboard on cold start if enabled) |
| `:QaeroActions` | Open Qaero Commands for the focused pane |
| `:QaeroConnect [target]` | Connect to a saved profile, `postgres://`, `sqlite://`, `./database.db`, `:memory:`, or a Databricks warehouse JDBC URL (opens Connections Manager if omitted) |
| `:QaeroQuery [all]` | Execute the current statement (`:QaeroQuery`), visual selection (`:'<,'>QaeroQuery`), or full buffer (`:QaeroQuery all`) |
| `:QaeroExplain[!]` | Show `EXPLAIN` plan (`!` runs confirmed `EXPLAIN ANALYZE`) |
| `:QaeroCancel` | Cancel an active query or streaming export |
| `:QaeroBuild` | Build the `qaero-engine` binary cross-platform (macOS, Linux, Windows) |

### Core Workflows

- **Workspace & Layouts**: Toggle Studio with `:Qaero` (`<M-d>`), switch layouts (`studio`, `editor`, `data`, `side_by_side`, `compare`) or toggle floating/docked presentation via `:QaeroActions`, maximize/zoom non-editor panes with `z`/`Z`, and toggle the Explorer sidebar with `<C-b>`. Open a file-backed `.sql` buffer inside Studio via `:QaeroActions` (*Open current SQL file in Studio*) or open a standalone scratchpad outside Studio (*Open standalone SQL scratchpad*).
- **Connections & Project Trust**: Run `:QaeroConnect development`, `:QaeroConnect ./database.db`, or `:QaeroConnect :memory:` directly, or open the Connections Manager (`:QaeroConnect` with no arguments, or `:QaeroActions` → *Manage connections*) to add (`a`), edit (`e`), test (`t`), disconnect (`x`), delete (`D`), quick-connect URLs (`u`), or inspect and explicitly approve project `.qaero.json` files (`T` or `:QaeroActions` → *Trust project .qaero.json*).
- **Queries & SQL Tabs**: Run `:QaeroQuery` for the statement under the cursor, `:'<,'>QaeroQuery` for a visual selection, or `:QaeroQuery all` for the entire buffer (explicit `all` is required and rejected if combined with a visual range). Manage Studio tabs with `<leader>dN` (new tab), `<M-h>`/`<M-l>` (switch), `<leader>dR` (rename), `<leader>dS` (star/save), `<leader>dL` (row limit), and `<leader>dW` (close).
- **Schema Exploration & Results**: Navigate Explorer (`1:Catalog` / `2:History` / `3:Saved`), search tables with `f`, inspect rows in the Record Inspector (`<CR>` / `v`), filter (`f`), sort (`s`), copy exact values (`y`), pin (`p`), compare snapshots (`P` or `:QaeroActions`), and export (`e` or `:QaeroActions`).

---

### Connect to Databricks SQL

1. In Databricks, open your SQL warehouse’s **Connection details** and copy its JDBC URL.
2. In Qaero, open `:QaeroConnect` → **New connection** and press `u` to import the URL. You can also select **Databricks SQL** as the driver and enter the server hostname and HTTP path by hand.
3. Confirm the profile name and optional default catalog and schema. Press `t` to sign in with your browser and test, then `s` to save and connect. Pressing `s` directly tests before saving.
4. Reopen the saved connection with `:QaeroConnect <name>`. By default, OAuth tokens stay in memory and are discarded when the engine exits.

Turn on **Remember sign-in** before saving to reconnect after restarting Neovim. Qaero stores the refresh token in macOS Keychain, Linux Secret Service (`secret-tool`), or Windows Credential Manager. The profile stores the preference and connection settings. If the credential store is unavailable, Qaero uses browser sign-in and keeps the tokens in memory. To clear stored and in-memory credentials while keeping the profile, select **Forget Databricks sign-in** in `:QaeroActions` for that connection.

Browser sign-in uses Databricks’ built-in OAuth client and works without the Databricks CLI. JDBC import copies the endpoint and namespace settings. Your Databricks identity needs permission to use the warehouse, and Unity Catalog permissions control catalog visibility and table access, including read-only access.

## Keyboard Shortcuts Reference

### Studio Navigation & Tabs
- `<C-h/j/k/l>`: Spatial focus navigation across Studio panes
- `<C-b>`: Toggle Database Explorer
- `<leader>dN`: Create new persisted Studio SQL tab
- `<M-h>` / `<M-l>` (or `<leader>d[` / `<leader>d]`): Previous / next SQL tab
- `<leader>d<Tab>`: Switch to most recent SQL tab
- `<leader>d<` / `<leader>d>`: Reorder active SQL tab left / right
- `<leader>dR` / `<leader>dS` / `<leader>dL` / `<leader>dW`: Rename / Star / Cycle row limit / Close tab (confirms if modified)
- `<leader>d:` opens Qaero Commands from the SQL editor. `?` runs Vim’s backward search by default. Set `ui.editor_question_palette = true` to use `?` for commands in Studio SQL tabs.
- `z` / `Z` (non-editor panes): Maximize studio / Zoom focused pane
- `Esc` backs out one view at a time. Forms and pickers return to the window that opened them. The startup Dashboard stays open until you press `q` or choose a connection or workspace.

### Connections Manager (`qaero-connections`)
- `<CR>`: Connect / bind selected profile
- `a` / `e` / `t` / `x` / `D`: Add / Edit / Test / Disconnect / Delete profile
- `u` / `T`: Quick-connect URL / Explicitly trust project `.qaero.json`
- `m` opens the profile menu, `A` or `?` opens Qaero Commands, and `Esc` returns to the previous view. Press `/` in the Connection Dashboard to search all profiles.

### Database Explorer (`qaero-explorer`)
- `1` / `2` / `3` (or `H` / `L`): Switch `Catalog` / `History` / `Saved`
- `<CR>` / `l` / `h` / `<BS>` / `W`: Expand, step in, collapse, jump to parent, collapse all
- `o` / `b`: Browse table/view rows (attaches provenance for Inspector PK/FK support)
- `K` / `i`: Preview object metadata, columns (`PK`/`FK`), indexes, constraints, and DDL
- `/` / `f`: Inline tree filter / Fuzzy catalog search across schemas
- `g`: Generate SQL (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `CREATE`, `DROP`)
- `y` / `Y`: Copy qualified identifier / Copy `SELECT` query
- `a` / `e` / `d` / `t` / `c` / `x`: Add / Edit / Delete / Test / Connect / Disconnect
- `R`: Invalidate cache and refresh node
- `A` or `?` opens Qaero Commands. `m` opens the selected object’s context menu.

### Result Grid (`qaero-results`)
- `1` / `2` / `3` / `4`: Switch `Data` / `Explain` / `Messages` / `Runs`
- `<Tab>` / `<S-Tab>` / `H` / `L` / `0` / `$` / `gc`: Logical cell & column navigation / Jump to column
- `<Space>` / `x` / `V` / `C`: Rectangular range / cell / row / column selection
- `Esc` clears the selection first, returns from a pinned snapshot, or focuses the SQL editor.
- `<CR>` / `v`: Open & focus Multi-Mode Record Inspector (`Record` | `JSON` | `SQL`)
- `y` / `yy` / `yr` / `yc`: Copy Menu (exact values in all formats) / cell / row TSV / column
- `f` / `F` / `s`: Local SQL predicate filter (`tier = pro AND total > 200`) / Clear filter / Sort column
- `c` / `+` / `-` / `=` / `<` / `>`: Column management (resize, auto-fit, hide/restore, reorder, freeze, reset)
- `S`: Column quick statistics (`count`, `nulls`, `distinct`, `min`, `max`, `sum`, `avg`)
- `p` / `P`: Pin result snapshot / Manage or compare pinned snapshots
- `n` / `[` / `]` / `t` / `e`: Next batch / Multi-statement result sets / Toggle types row / Export
- `a` or `?` opens Qaero Commands.

### Record Inspector (`qaero-drawer`)
- `1` / `2` / `3` / `<Tab>`: Switch `Record` / `JSON` / `SQL` mode
- `h` / `l` (or `[` / `]`): Previous / Next record (synced with Results grid)
- `y` / `Y`: Copy exact field value / Copy full lossless record as JSON
- `/` / `<BS>`: Search fields / Clear search
- `gf` or `<CR>` follows a foreign key. `Esc` or `<C-o>` returns to the previous record. At the first record, `Esc` returns to Results.
- `a` / `m` / `?` / `q`: Actions / Help / Close & restore exact grid cell focus

---

## Public Lua API

```lua
local qaero = require("qaero")

qaero.open()                          -- open SQL Studio
qaero.close()                         -- hide/minimize SQL Studio
qaero.toggle()                        -- toggle Studio (or Dashboard on cold start)
qaero.dashboard()                     -- open Connection Dashboard

qaero.actions.open()                  -- open Qaero Commands
qaero.actions.execute("results.pin")  -- execute an action by ID (validates availability)
qaero.actions.register({ ... })       -- register custom contextual actions

qaero.workspace.set_layout("side_by_side")
qaero.workspace.set_presentation("docked")
qaero.workspace.focus("results")
qaero.workspace.toggle_panel("explorer")
qaero.workspace.open_file()           -- open current file-backed SQL buffer in Studio

qaero.connections.select()            -- open Connections Manager (qaero.connections() also works)
qaero.connections.trust_project()     -- sync and explicitly prompt to trust .qaero.json
qaero.results.inspect()               -- inspect current record
qaero.results.pin("Baseline")         -- pin current result snapshot
qaero.statusline()                    -- lualine / statusline component
```

---

## Optional Ecosystem Integrations

All integrations are strictly optional and never required at startup:

- **Statusline**: `require("qaero").statusline()`
- **`blink.cmp`** (e.g., LazyVim default):
  ```lua
  sources = {
    default = { "lsp", "path", "snippets", "buffer", "qaero" },
    providers = {
      qaero = { name = "Qaero", module = "qaero.integrations.blink" },
    },
  }
  ```
- **`nvim-cmp`**: Call `require("qaero.integrations.cmp").register()` and add `{ name = "qaero" }` to your sources.
- **SQL completion**: In a SQL buffer bound to a connection, both sources suggest names after `FROM`, `JOIN`, or a dot. Try `public.` in PostgreSQL or `main.` in SQLite for tables and views. PostgreSQL also suggests the connected database as a qualifier. SQLite suggests attached database names visible to the connection. Databricks suggests catalogs, schemas, and tables using the `catalog.schema.table` hierarchy. Typing an alias such as `t.` suggests its columns.
- **Pickers**: `ui.picker = "auto"` automatically uses `Snacks.nvim`, `Telescope.nvim`, or `fzf-lua` when loaded, or falls back to the built-in native picker. Set `ui.picker = "native"` to use the built-in picker for all lists. Qaero Commands uses the native picker for its category controls and live descriptions.
- **`which-key.nvim`**: Automatically registers `<leader>d` group metadata when `ui.keymaps = true` and `which-key` is loaded.
- **Formatters & AI assistants**: SQL tabs use native `filetype = "sql"`, so Treesitter, `conform.nvim`, SQL LSPs, and GitHub Copilot work naturally.

---

## Accessibility & Font Requirements

- Works **without Nerd Fonts**: set `ui.icons = "ascii"` (or `false`) for 100% pure-ASCII glyphs, arrows, and grid dividers.
- Adapts to **dark, light, high-contrast, and transparent** terminals via `ColorScheme` events without hardcoding a color palette.
- Never relies solely on color: `[PRODUCTION]`, `[READ ONLY]`, `[local]`, `[TRUNCATED]`, `PK`, `FK`, `NULL`, and `""` always carry explicit textual labels.

---

## Performance Benchmarks

Measured locally on Neovim `0.12.7` (Apple Silicon arm64) via `nvim --headless -u NONE -l tests/bench/run.lua`:

| Operation | Measured Result |
| --- | --- |
| Lazy startup (`plugin/qaero.lua`) | `0.436 ms` (`engine_loaded=false`) |
| Render 100 rows × 6 cols | `p50 = 0.60 ms`, `p95 = 0.70 ms` |
| Render 1,000 rows × 6 cols | `p50 = 4.69 ms`, `p95 = 5.52 ms` |
| Render 10,000 rows × 6 cols | `p50 = 42.45 ms`, `p95 = 43.45 ms` |
| Render 200 rows × 25 cols (wide) | `p50 = 3.89 ms`, `p95 = 3.99 ms` |
| Results buffer render (10,000 rows, viewport hl) | `p50 = 43.87 ms`, `p95 = 44.38 ms` (3.44× faster than eager highlights) |
| Cursor move in 1,000-row results | `p50 = 0.05 ms`, `p95 = 0.10 ms` |
| Workspace restore (5 persisted tabs) | `p50 = 1.60 ms`, `p95 = 1.89 ms` |
| SQLite cached `metadata.list` | `p50 = 0.02 ms`, `p95 = 0.05 ms` |
| Final Lua heap (after 10k-row bench) | `17.8 MB` (61.9% reduction vs. pre-redesign) |

---

## Configuration Compatibility

Existing configuration options remain backward compatible:
- Legacy `ui.layout = "horizontal" | "vertical"` continues to work in standalone split mode and normalizes cleanly to `"studio"` inside SQL Studio.
- Legacy `ui.float_border`, `ui.studio.sticky_header`, `ui.studio.persist_tabs`, and `ui.studio.sidebar_width` are automatically reconciled with the new `ui.border`, `ui.results.sticky_header`, `ui.persistence.workspace`, and `ui.explorer.width` fields.
- Calling `require("qaero").connections(opts)` continues to work alongside `require("qaero").connections.select(opts)`.

See [`docs/UI_ARCHITECTURE.md`](docs/UI_ARCHITECTURE.md) for architecture details and [`CHANGELOG.md`](CHANGELOG.md) for release notes.

---

## Development & Testing

```bash
make build             # Build local bin/qaero-engine
make test              # Run Go unit tests (-race) + Lua unit/integration tests
nvim --headless -u NONE -l tests/e2e/sqlite_run.lua  # Live SQLite E2E tests
make test-integration  # PostgreSQL integration tests (requires QAERO_TEST_PG_URL)
make test-e2e          # Live PostgreSQL E2E tests
make bench             # Reproducible startup, rendering & engine benchmarks
```
