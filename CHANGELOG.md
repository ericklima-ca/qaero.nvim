# Changelog

All notable user-facing changes to `qaero.nvim` are documented in this file.

## v0.4.0 — Databricks SQL, Schema Completion & Studio Navigation

### Databricks SQL

- Connect to SQL warehouses by pasting a JDBC URL or entering the host and HTTP path. Browser OAuth uses Databricks’ built-in client and works without the Databricks CLI.
- Optionally remember sign-in across restarts through macOS Keychain, Linux Secret Service, or Windows Credential Manager. Use **Forget Databricks sign-in** to clear credentials while keeping the profile.
- Browse Unity Catalog, run and cancel queries, and view text `EXPLAIN` plans. Warehouse and Unity Catalog grants control access.

### SQL completion

- `blink.cmp` and `nvim-cmp` suggest names from the SQL buffer’s bound connection. Complete PostgreSQL schemas, SQLite database names, or Databricks catalogs and schemas, then drill down to tables and views. Table aliases support column suggestions.

### Studio and navigation

- `?` in Qaero panels opens the same searchable **Qaero Commands** palette as `:QaeroActions`. The palette shows categories, command descriptions, available shortcuts, and reasons for unavailable actions. SQL editors can opt in with `ui.editor_question_palette = true`.
- Search all saved connections from the Dashboard. `Esc` backs out of nested views and restores focus to the previous pane.
- Refined the floating Studio frame, pane tabs, query history summaries, and result grid highlighting using the active Neovim theme.

Building the engine from source requires Go `1.26.11` or newer.

## v0.3.0 — Streamlined 7-Command Surface & Unified Action Registry

### Breaking Changes
- Reduced the public Ex command surface from 38 commands to 7 (`:Qaero`, `:QaeroActions`, `:QaeroConnect [target]`, `:QaeroQuery [all]`, `:QaeroExplain[!]`, `:QaeroCancel`, `:QaeroBuild`) by hard-removing 31 redundant workspace, tab, connection, and results Ex commands in favor of the unified Action Palette and contextual keymaps.
- Consolidated full-buffer execution into `:QaeroQuery all` (with explicit validation rejecting unknown arguments or combining `all` with a visual range).
- Retired the standalone main command menu (`qaero.ui.menu.open_main_menu()`); `require("qaero").menu()` now opens the Contextual Action Palette (`qaero.actions.open()`).

### Action Registry, Keymaps & Reliability
- Completed unified Action Registry coverage (`workspace.open_file`, `editor.open_scratch`, `results.open`, `connection.quick_connect`, `connection.delete`, `connection.trust_project`), separated Studio `tab.new` from standalone `editor.open_scratch`, and decoupled connection actions from `commands.dispatch`.
- Preserved originating buffer, window, cursor, tab, profile, and explorer node context when executing actions from the Action Palette.
- Hardened project `.qaero.json` trust flow to always synchronize for the current directory before approval and surface sync errors explicitly.
- Updated opt-in `ui.keymaps` to preserve pre-existing user mappings and disabled entries (`false`), and updated Contextual Help (`?`) and the Action Palette to reflect effective active shortcuts rather than hardcoded defaults.
- Standardized contextual shortcuts (`<leader>dN` in Studio SQL tabs, `A` in Connections Manager, `m` in Record Inspector) and reorganized documentation around workflows.

## v0.2.1 — Layering, Native Input/Pickers & Minimal Chrome Polish

### Fixes & Layering
- Fixed floating window z-index layering across the entire workspace so Qaero Studio (`51`–`53`) sits cleanly above LazyVim's `Snacks.explorer` and default floats (`50`), while modals (`60`), menus (`65`), pickers (`80`/`81`), native inputs (`85`), and confirmation dialogs (`90`) stack predictably in front (with notifications `100+` and completion/`which-key` `1000+` unobstructed on top).
- Added native single-line floating text and masked password input (`ui.components.input()`, `zindex = 85`, `conceallevel = 2`, `concealcursor = "nvic"`, `undolevels = -1`, buffer wiped before close) and replaced all remaining `vim.ui.input` / `vim.ui.select` calls inside Qaero, eliminating dialogs rendering behind modals and the `[Fzf-lua] vim.ui.select already registered` warning.
- Widened the default Explorer sidebar from `32` to `40` columns (up to `48%` of Studio width), compacted tree indentation to 1 space per depth level, shortened constraint badges (`PRIMARY KEY` → `PK`), added interactive `>`/`<` (`+`/`-`) resizing persisted in workspace state, and added `ui.components.set_right_virt_text()` so right-aligned badges never overwrite field values or column names.

### UI Simplification
- De-cluttered the Connection Editor modal by removing repeated per-row hints, verbose labels, and duplicate headers/shortcuts, tightening width (`84` → `62`), and using crisp inline `‹ value ›` and `▸` indicators.
- Simplified SQL Studio chrome by removing stacked duplicate pane footers, idle `Ready` / `[DEVELOPMENT]` / `[studio]` / `Scope:` noise, Explorer's idle filter bar and redundant `(db)`/`[dev]` tags, and `(0)` counts on empty Results tabs; StatusBar now serves as the single quiet contextual shortcut bar.
- Streamlined Connection Dashboard, Connections Manager, Menus, and confirmation/picker footers.

## v0.2.0 — UI, UX & Developer Experience Redesign

### Visual Design System & Accessibility
- Added [`lua/qaero/ui/theme.lua`](lua/qaero/ui/theme.lua) with 50+ semantic `Qaero*` highlight groups, automatic `ColorScheme` re-adaptation, dark/light contrast handling, transparent background preservation, and focused vs. inactive pane border highlighting (`QaeroBorderFocused` / `QaeroTitleInactive`).
- Expanded [`lua/qaero/ui/icons.lua`](lua/qaero/ui/icons.lua) with `ui.icons = true | false | "nerd" | "ascii"` and 100% pure 7-bit ASCII fallbacks for Nerd-Font-free terminals.
- Added [`lua/qaero/ui/components.lua`](lua/qaero/ui/components.lua) standardizing empty states, loading/progress indicators, structured error states, safe keyboard-first confirmation dialogs, CRLF-safe buffer helpers, and Unicode/emoji display-width truncation.

### SQL Studio Workspace, Adaptive Layouts & Connection Dashboard
- Added logical workspace state separation in [`lua/qaero/core/state.lua`](lua/qaero/core/state.lua) so tabs, results, execution state, and preferences survive layout transitions and window recreation.
- Upgraded [`lua/qaero/ui/layout.lua`](lua/qaero/ui/layout.lua) with 5 layouts (`studio`, `editor`, `data`, `side_by_side`, `compare`), 2 presentations (`floating` and dedicated tabpage `docked`), persistent 1-line Workspace Header and contextual Workspace StatusBar, responsive degradation across `80×24` to `200×60` terminals, and graceful `WinClosed` recovery.
- Added compact Connection Dashboard ([`lua/qaero/connections/dashboard.lua`](lua/qaero/connections/dashboard.lua), `:QaeroDashboard`) with recent/favorite connections, `1`–`9` accelerators, live connection testing with categorized error feedback (DNS, timeout, auth, TLS, invalid DB, permission, configuration), and quick workspace actions.
- Enhanced query tabs ([`lua/qaero/editor/tabs.lua`](lua/qaero/editor/tabs.lua)) with modified indicators (`●`), unsaved-changes close confirmation, tab reordering (`<leader>d<` / `<leader>d>`), recent-tab switching (`<leader>d<Tab>`), narrow-terminal overflow windowing (`«` / `»`), and cursor/scroll persistence.

### Contextual Action System, Command Palette, Picker & Help
- Added unified Contextual Action Registry ([`lua/qaero/core/actions.lua`](lua/qaero/core/actions.lua)), searchable Command Palette (`:QaeroActions` / `a` / `<leader>d:`), and dynamic Contextual Help (`?`) generated directly from active actions.
- Added unified searchable Picker ([`lua/qaero/ui/picker.lua`](lua/qaero/ui/picker.lua)) with a zero-dependency native fuzzy picker and optional adapters for `Snacks.nvim`, `Telescope.nvim`, and `fzf-lua`.
- Added optional `which-key` group registration and `blink.cmp` completion provider alongside existing `nvim-cmp` support.
- Added complementary mouse support across Dashboard, Explorer, Results Grid, Picker, and Menus.

### Database Explorer
- Extended PostgreSQL and SQLite Go metadata drivers with backward-compatible foreign-key column metadata (`foreign_key`, `ref_schema`, `ref_table`, `ref_column`) and constraint column lists.
- Redesigned [`lua/qaero/explorer/init.lua`](lua/qaero/explorer/init.lua) with `PK`/`FK` badges, right-aligned column types & nullability markers, configurable metadata verbosity (`show_column_types`, `show_keys`, `show_row_counts`), per-node stale-response sequence guards, foreign-key reference lookup, and fuzzy catalog search via the unified Picker.

### Result Grid, Multi-Mode Record Inspector, Pinning & Comparison
- Switched [`lua/qaero/results/init.lua`](lua/qaero/results/init.lua) and [`lua/qaero/results/renderer.lua`](lua/qaero/results/renderer.lua) to viewport-only `nvim_set_decoration_provider` highlighting + pure-Lua ASCII display-width fast paths, reducing 10,000-row results render p95 from `152.62 ms` to `44.38 ms` (**3.44× faster**) and final Lua heap memory from `46.8 MB` to `17.8 MB` (**61.9% reduction**).
- Added semantic highlighting for numbers, strings, booleans, dates/timestamps, `NULL`, empty strings (`""`), JSON, binary, foreign keys, and truncated cells, plus alternating row shading and distinct cursor-cell highlighting.
- Added logical cell navigation (`<Tab>`/`<S-Tab>`/`H`/`L`/`0`/`$`/`gc`), non-intrusive selection modes (`<Space>` rect, `x` cell, `V` row, `C` col), discoverable exact-value Copy Menu (`y`), Column Management (`c` resize/auto-fit/hide/restore/reorder/freeze/reset), Pinned Result Snapshots (`p` / `P` / `:QaeroPin`), and side-by-side comparison (`:QaeroCompare`).
- Upgraded [`lua/qaero/results/drawer.lua`](lua/qaero/results/drawer.lua) into a multi-mode Record Inspector (`1:Record` | `2:JSON` lossless | `3:SQL` PK-safe) with `h`/`l` record navigation, `/` field search, `gf` foreign-key follow with `<C-o>` back stack, and exact focus restoration.

### Configuration, Persistence & Public API
- Added validated `ui.*` configuration options with full backward compatibility for existing `ui.studio.*` and `ui.float_border` settings.
- Expanded `session.json` (v2) to persist cursor/scroll positions, layout, presentation, favorites, recents, explorer expansion, and column preferences while strictly excluding credentials, result rows, and `history = false` SQL.
- Exposed stable public Lua API namespaces (`qaero.open/close/toggle/dashboard`, `qaero.actions.*`, `qaero.workspace.*`, `qaero.connections.*` + callable compat, `qaero.results.*`).
