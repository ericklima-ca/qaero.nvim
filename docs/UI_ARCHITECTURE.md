# Qaero.nvim UI Architecture

This document describes the architecture of `qaero.nvim`'s Neovim-native Lua frontend, including component responsibilities, state ownership, rendering lifecycle, action registry, adaptive layout management, semantic highlighting, asynchronous safety, and extension points.

---

## 1. Architectural Overview

`qaero.nvim` follows a strict split between **transport/database execution** (the persistent pure-Go `qaero-engine` subprocess speaking newline-delimited JSON-RPC 2.0) and **Neovim-native presentation** (Lua modules under `lua/qaero/`).

```text
lua/qaero/
├── core/
│   ├── state.lua          # Logical workspace state owner (independent of window/buf handles)
│   └── actions.lua        # Unified Contextual Action Registry, Command Palette & Dynamic Help
├── ui/
│   ├── theme.lua          # Semantic highlight groups & ColorScheme/transparency adaptation
│   ├── icons.lua          # Nerd Font & 100% pure-ASCII fallback icon registry
│   ├── components.lua     # Shared UI primitives (display width, CRLF safety, empty/loading/error, dialogs)
│   ├── layout.lua         # Adaptive multi-layout & dual-presentation (floating/docked) engine
│   ├── workspace.lua      # High-level SQL Studio & Connection Dashboard orchestrator
│   ├── picker.lua         # Unified searchable picker (native + optional Snacks/Telescope/fzf-lua)
│   └── menu.lua           # Reusable keyboard/mouse contextual popup & help sheet renderer
├── connections/
│   ├── init.lua           # Connection sessions, per-buffer bindings & categorized error reporting
│   ├── store.lua          # Layered profile store (config / user JSON / hash-trusted .qaero.json / ephemeral)
│   ├── dashboard.lua      # Compact Connection Dashboard (favorites, recents, quick actions)
│   ├── manager.lua        # Full Connections Manager dashboard
│   └── modal.lua          # Driver-aware connection wizard (URL paste, .env import, live test)
├── explorer/
│   └── init.lua           # 3-mode Explorer (Catalog / History / Saved) with PK/FK metadata & stale guards
├── editor/
│   ├── init.lua           # Async SQL execution, scope tracking, diagnostics & cancellation
│   ├── tabs.lua           # Persisted multi-tab SQL manager (modified badges, close guards, cursor/scroll)
│   └── gutter.lua         # Pure-Lua PG/SQLite active-statement gutter
├── results/
│   ├── init.lua           # 4-tab Output, viewport decoration provider, selection, columns, pinning & compare
│   ├── renderer.lua       # Fast-path grid layout, semantic value classification & exact serialization
│   ├── drawer.lua         # Multi-mode Record Inspector (Record | JSON | SQL, FK follow, record nav)
│   └── filter.lua         # Local SQL WHERE-predicate & plain-text filter engine
└── integrations/
    ├── cmp.lua            # Optional nvim-cmp schema-aware completion source
    ├── blink.lua          # Optional blink.cmp provider reusing qaero schema cache
    ├── which_key.lua      # Optional which-key keymap group hints
    ├── snacks.lua         # Optional Snacks.nvim picker adapter
    ├── telescope.lua      # Optional Telescope.nvim picker adapter
    └── fzf.lua            # Optional fzf-lua picker adapter
```

---

## 2. State Ownership (Logical vs. Presentation State)

Logical workspace state is owned by [`lua/qaero/core/state.lua`](../lua/qaero/core/state.lua) and is strictly separated from Neovim window IDs, buffer IDs, and extmarks:

- **Logical Workspace State (`core/state.lua`)**:
  - Active layout (`studio`, `editor`, `data`, `side_by_side`, `compare`) and presentation (`floating`, `docked`)
  - Panel visibility (`sidebar_visible`, `drawer_visible`), active pane, zoom state
  - Recent & favorite connection profile names (strictly non-secret)
  - Explorer node expansion state
  - Per-result-context column preferences (keyed by `profile + ordered column names/types` signature)
  - Session-only pinned result snapshots (`pinned_results`, bounded by `ui.results.max_pinned`, explicitly tagged `historical = true`, never persisted to disk)
  - Live Workspace Header & StatusBar telemetry (`execution_state`, `duration_ms`, `fetched_rows`, `displayed_rows`, `cell_row/col`, `selection_desc`, `filter_text`, `sort_desc`)
- **Presentation Handles (`ui/layout.lua`)**:
  - Floating or docked window handles, buffer attachments, backdrop float, autocmd group.
  - Because presentation handles are ephemeral wrappers around logical state + persistent buffers, switching between layouts (`studio` ↔ `editor` ↔ `data` ↔ `side_by_side` ↔ `compare`) or presentations (`floating` ↔ `docked`) never destroys SQL tabs, active results, or running queries.

---

## 3. Rendering Lifecycle & Viewport-Only Grid Highlighting

### Data Grid Performance Architecture

Large result sets (1,000–10,000+ rows) avoid eager per-cell extmark creation:

1. **`results/renderer.lua`** formats rows using a pure-Lua ASCII display-width fast path (`components.display_width`) with binary-searched multibyte/CJK/emoji truncation (`components.truncate_display`). When `lazy_highlights = true`, it skips allocating O(rows × cols) highlight tables and stores compact packed cell flags (`null | empty | truncated`).
2. **`results/init.lua`** registers a single Neovim **`nvim_set_decoration_provider`** (`qaero_results_decor`) that activates only for visible viewport lines (`topline..botline`) of the active `results_body` buffer.
3. On each redraw, `renderer.compute_line_highlights()` paints only visible lines with ephemeral extmarks for:
   - Alternating row tint (`QaeroGridAlternateRow`)
   - Row numbers (`QaeroRowNum`) and column/frozen separators (`QaeroBorder`, `QaeroGridFrozenSep`)
   - Semantic data types (`Number`, `String`, `Boolean`, `Date`, `Null`, `EmptyString`, `JSON`, `Binary`, `ForeignKey`, `Truncated`)
   - Active selection (`QaeroGridSelection`)
   - Active cursor cell (`QaeroGridCursorCell`)
4. Moving the cursor updates `(cursor_row, cursor_vis_col)` and triggers a window-scoped `nvim__redraw` without rebuilding the grid buffer.

---

## 4. Adaptive Layout Manager

[`lua/qaero/ui/layout.lua`](../lua/qaero/ui/layout.lua) computes pure, testable window geometries via `compute_geometry(screen_cols, screen_lines, opts)`:

- **5 Layouts**: `studio`, `editor`, `data`, `side_by_side`, `compare`.
- **2 Presentations**:
  - `floating`: Centered or maximized panes with an optional backdrop, a connection header, and a status bar for execution telemetry. The centered Studio draws a single outer frame when the terminal has room. Catalog, editor, and results share a surface with quiet dividers.
  - `docked`: Dedicated Neovim tabpage with native splits (`vsplit`/`split`) and winbars, preserving the user's coding tabpage untouched.
- **Responsive Degradation**:
  - Verified at `80×24`, `100×30`, `120×40`, `160×50`, and `200×60`.
  - Automatically omits outer header/statusbar below 22 rows, collapses sidebar below 72 cols, stacks `side_by_side` below 88 cols, and stacks `compare` below 76 cols so panes never become unusable.
- **Recovery**: `WinClosed` autocmds cleanly recover if the user manually closes any pane (`:q`) without leaving orphan floats.

---

## 5. Interaction Model & Contextual Action System

Qaero separates user interaction into three coordinated layers backed by a single action registry:

1. **Seven Global Ex Commands** (`plugin/qaero.lua` / `lua/qaero/commands.lua`): `:Qaero`, `:QaeroActions`, `:QaeroConnect [target]`, `:QaeroQuery [all]`, `:QaeroExplain[!]`, `:QaeroCancel`, and `:QaeroBuild`.
2. **Searchable Contextual Action Palette** (`:QaeroActions`, `a` in Results/Inspector/Dashboard, `A` in Explorer/Connections Manager, `<leader>d:` in Studio SQL tabs) backed by [`lua/qaero/ui/picker.lua`](../lua/qaero/ui/picker.lua).
3. **Contextual Buffer-Local & Opt-In Global Keymaps**, plus the independent programmatic Lua API (`require("qaero")`).

[`lua/qaero/core/actions.lua`](../lua/qaero/core/actions.lua) is the single source of truth for interactive Qaero workflows:

- Every action declares `id`, `title`, `description`, `category`, `panes`, effective shortcut metadata (`pane_keymaps` / `keymap_opt` / `cmd_hint`), `available(ctx)`, and `execute(ctx)`.
- **Originating Execution Context**: `actions.open_palette()` snapshots the originating window, buffer, cursor, Studio tab ID, connection profile, and Explorer node before opening the picker, ensuring invoked actions never target the picker buffer or another SQL tab.
- **Strict Availability**: `actions.execute(id, ctx)` validates availability first (e.g. restricting `workspace.open_file` to file-backed SQL buffers, `tab.*` actions to open Studio sessions, and `results.open` to active Studio/results states) and returns a clear reason rather than silently substituting another action.
- **Qaero Commands** shows live effective shortcuts, category filters, selected command descriptions, and availability. The `?` key opens the same native picker in Qaero panels. Studio SQL tabs keep Vim's backward search by default and can opt into commands with `ui.editor_question_palette`.
- **Optional pickers** still serve profile search, history search, and other list selections. The command palette uses the native picker to provide the same controls regardless of installed integrations.

---

## 6. Semantic Highlight Groups

Keep SQL, names, and values readable with the theme's primary foreground. Use secondary contrast for types, timings, and metadata. Focus belongs on the active tab, selected row, or selected cell. State colors belong on status symbols and badges so history entries and connection names stay legible. Keep frequent operations on pane shortcuts and expose the full command set through the same searchable palette.

[`lua/qaero/ui/theme.lua`](../lua/qaero/ui/theme.lua) defines all `Qaero*` highlight groups using `{ default = true }` links to native Neovim highlight groups and registers a `ColorScheme` autocmd:

- **Chrome**: `QaeroNormal`, `QaeroBorder`, `QaeroBorderFocused`, `QaeroTitle`, `QaeroTitleInactive`, `QaeroSeparator`, `QaeroStatusBar`, `QaeroBreadcrumb`, `QaeroHint`, `QaeroMuted`, `QaeroKeycap`, `QaeroButton`, `QaeroSection`, `QaeroAccent`.
- **Tabs & Status**: `QaeroTabActive`, `QaeroTabInactive`, `QaeroTabModified`, `QaeroTabRunning`, `QaeroStatusSuccess`, `QaeroStatusWarning`, `QaeroStatusError`, `QaeroStatusInfo`, `QaeroStatusRunning`.
- **Connections**: `QaeroConnectionActive`, `QaeroConnectionDisconnected`, `QaeroConnectionUncertain`, `QaeroConnectionProduction`, `QaeroConnectionReadOnly`.
- **Grid & Values**: `QaeroGridHeader`, `QaeroGridHeaderSorted`, `QaeroGridRow`, `QaeroGridAlternateRow`, `QaeroGridCursorRow`, `QaeroGridCursorCell`, `QaeroGridSelection`, `QaeroGridFrozenSep`, `QaeroRowNum`, `QaeroValueNumber`, `QaeroValueString`, `QaeroValueBoolean`, `QaeroValueDate`, `QaeroValueNull`, `QaeroValueEmptyString`, `QaeroValueJSON`, `QaeroValueBinary`, `QaeroValueForeignKey`, `QaeroValueTruncated`.
- **Explorer**: `QaeroTreeNode`, `QaeroTreeSelected`, `QaeroTreeSchema`, `QaeroTreeFolder`, `QaeroTreeTable`, `QaeroTreeView`, `QaeroTreeColumn`, `QaeroTreePrimaryKey`, `QaeroTreeForeignKey`, `QaeroTreeMeta`, `QaeroTreeCount`.

Light-theme contrast checks ensure `QaeroBorderFocused` stays readable even on built-in light colorschemes, and transparent backgrounds (`Normal.bg == nil`) are preserved without forcing opaque row fills.

---

## 7. Asynchronous Safety & Teardown

- **Stale-response guards**: Explorer `metadata.list` and `history.search` track per-node monotonic sequence counters (`req_seq`, `history_seq`) plus active `connection_id` checks; late or superseded responses are silently discarded.
- **Event routing**: `query.state` and `query.notice` notifications route to the owning query tab via `query_id` / `connection_id`, even when minimized or switched to another tab.
- **Buffer/window validity**: All asynchronous callbacks guard `nvim_buf_is_valid` / `nvim_win_is_valid` and sanitize `\r\n` line endings for cross-platform safety (macOS, Linux, Windows).

---

## 8. Extension Points

- **Custom Actions**: Call `require("qaero").actions.register({ id = "...", title = "...", category = "Custom", panes = { "editor" }, execute = function(ctx) ... end })` to add project-specific actions directly into Qaero Commands.
- **Highlight Overrides**: Define any `Qaero*` highlight group before or after `setup()` — `default = true` ensures user overrides are preserved across `ColorScheme` events.
- **Optional Integrations**: Configure `ui.picker = "auto" | "native" | "snacks" | "telescope" | "fzf"`, register `qaero.integrations.cmp` or `qaero.integrations.blink`, or enable `which-key` without introducing any mandatory dependencies.
