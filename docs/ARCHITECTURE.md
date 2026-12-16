# Architecture

This document explains how `markdown-table-wrap.nvim` works internally. Public
configuration and commands belong in `README.md` and Vim help; released behavior
and release procedure belong in `CHANGELOG.md` and `PUBLISHING.md`.

## System Boundary

The plugin recognizes GFM-style pipe tables in supported Markdown buffers and
presents wrapped, width-aware rendered views. It is not a complete Markdown
renderer and does not format Source. The original Markdown buffer is the only
canonical document; every rendered representation is derived and disposable.

The four modes are views with different ownership:

| Mode | Buffer ownership | Rendering mechanism | Intended role |
| --- | --- | --- | --- |
| Source | User's real buffer | None | Canonical editing and native Neovim behavior |
| Inline | Source buffer | Extmarks and virtual lines/text | Read near the original lines without changing buffers |
| Reader | Unlisted `acwrite` scratch buffer | Real rendered lines plus authoritative overlay extmarks | Full-document reading, search, selection, yank, and Source-aware actions |
| Float | Disposable scratch buffer/window | Rendered table under the cursor | Short focused preview |

## Main Data Flow

```text
Source buffer
  │ changedtick + lines
  ▼
discovery.lua ── candidate ranges ──► parser.lua
                                        │
                         markdown.lua ◄──┤ cell inline tokens
                                        │
                     source-spanned table model
                                        │
                                        ▼
                         render.lua + wrap.lua + width.lua
                                        │
                   rendered lines + semantic chunks + Source mapping
                         ┌──────────────┼──────────────┐
                         ▼              ▼              ▼
                      inline.lua     reader.lua     Float in render.lua
                         └──────────────┬──────────────┘
                                        ▼
                        context.lua → actions.lua → links.lua
```

`cache.lua` sits beside discovery, parsing, inline-token parsing, and layout.
It accelerates repeated derivation but never becomes the authority for Source
text or user intent.

## Module Responsibilities

| Module | Responsibility |
| --- | --- |
| `init.lua` | Public API, per-Source policy/overrides, lifecycle orchestration, refresh scheduling, and high-level view selection |
| `config.lua` | Owns immutable configuration defaults, validates/normalizes copies for `setup()`, and diagnoses unknown fixed option names |
| `commands.lua` | Registers public user commands and stable global `<Plug>` action mappings against the public API |
| `discovery.lua` | Finds candidate table ranges through deterministic Lua or explicit optional Tree-sitter discovery; records backend/fallback diagnostics |
| `parser.lua` | Validates table structure and builds exact table/row/cell/delimiter Source models from a live buffer or a pure line array |
| `utf8.lua` / `pipes.lua` / `fence.lua` / `container.lua` | Provide the shared tolerant byte scanner, structural pipe/code-span rules, fenced-code mask, and blockquote-prefix mapping used by discovery, parsing, navigation, wrapping, and rendering |
| `markdown.lua` | Tokenizes supported inline Markdown inside cells and retains Source/render coordinates and target metadata |
| `wrap.lua` | Wraps styled cell content at display-width-safe character boundaries while retaining token and Source metadata |
| `width.lua` | Unicode display-width measurement, padding, alignment, and repeated border characters |
| `render.lua` | Allocates column widths and produces rendered line objects, borders, semantic chunks, cell segments, and refreshable Float views |
| `inline.lua` | Owns Source-buffer extmarks, inline replace/insert presentation, window wrap restoration, and optional viewport offsets |
| `reader.lua` | Builds full-document Reader buffers, maps Reader lines/cells to Source, protects rendered tables from secondary Markdown parsing, and owns Reader lifecycle |
| `reader_io.lua` | Forwards Reader file-write arguments/ranges to Source and protects/resolves session-restored Reader URIs |
| `cell_ops.lua` | Resolves the logical Reader cell, performs exact Source-span yank/mutation operations, enters Source Insert for changes, and installs configurable cell mappings/fallbacks |
| `export.lua` | Resolves Source-backed cell/table identity, copies semantic rendered values, refuses ambiguous excess-cell tables, and serializes selected tables as TSV/CSV without Source mutation |
| `table_edit.lua` | Performs explicit, validated Source table rewrites (format, row/column structure, alignment) and isolated one-cell popup edits; never participates in automatic rendering |
| `context.lua` | Resolves any view to one mode-independent Source/table/cell/window context, including the rendered Float cell under the cursor |
| `actions.lua` | Dispatches mode-independent commands and safely leaves disposable views before buffer/window operations |
| `links.lua` | Extracts/classifies targets, resolves local paths/file URIs relative to Source, enforces the external-scheme allowlist, and supports custom resolution |
| `mappings.lua` | Captures, invokes, and restores user mappings without losing callback/expr/remap/keycode behavior |
| `cache.lua` | Owns changedtick/signature-keyed discovery, parse, and layout entries and global counters |
| `events.lua` | Emits normalized `User` events without exposing mutable internal tables |
| `inspect.lua` / `health.lua` | Report resolved context, mappings, backend, caches, modules, renderer coexistence, and configuration health |
| `theme.lua` | Defines and applies highlight presets and overrides |
| `nav.lua` | Logical cell movement across Source, Inline, Reader, and Float plus Source link fallback helpers |
| `types.lua` | LuaLS annotations for the public context, target, configuration, and source-spanned model contracts |

## Source-Spanned Model

`parser.parse_lines(lines, opts?)` is the pure adapter. `parser.parse_all(bufnr,
opts?)` adds live-buffer identity, changedtick, discovery backend, and cache use.
Models use 1-based line numbers and 0-based byte columns with exclusive end
columns, matching Neovim extmark conventions.

A table owns:

- stable identity and an exact Source span;
- header and body row metadata;
- a delimiter model and column alignments;
- normalized cells with `present=false` for missing cells;
- separately retained overflow cells for excess Source cells.

Every present cell retains raw text, rendered display text, inline tokens,
semantic spans, table/row/column identity, and its Source span. Wrapping copies
that identity into every rendered cell segment. This metadata is what allows
Reader cursor positions and view-independent actions to return to Source.

## Discovery And Parsing

Normal `discovery.backend = "auto"` intentionally chooses the Lua scanner. The
scanner skips fenced code and returns candidate ranges; `parser.lua` scans each
range until every valid table has been considered and remains responsible for
structural validation and Markdown block boundaries. Explicit
`"treesitter"` discovery may return pipe-table nodes, but missing, incompatible,
or unhelpful parsers fall back to Lua. Both paths feed the same parser and model.

Discovery, parsing, and navigation share one escaped-pipe/backtick scanner and
one fenced-code implementation. Blockquote rows are parsed after stripping
their container prefix, while cell and token columns are offset back to exact
physical Source bytes. Rendering adds a normalized visible quote prefix and
explicit Source formatting preserves containment. List containers remain a
conservative unsupported boundary until their continuation rules can provide
the same lossless span guarantee.

Inline Markdown is deliberately scoped to table-cell display semantics. The
tokenizer supports the documented code/link/emphasis/image/wiki/autolink forms,
but unmatched or unsupported syntax stays literal rather than being partially
concealed.

## Rendering And Geometry

Column geometry is computed in display cells, not bytes. Natural widths are
clamped by configured minimum/maximum values and then reduced to the available
window text width when `fit_to_window` is enabled. `wrap.lua` splits semantic
content without splitting a multibyte character and propagates token metadata
to each segment.

`render.render_table()` returns real lines and parallel line objects. A line
object carries semantic highlight chunks and rendered cell ranges. Reader uses
real lines so search and Visual selection/yank operate on rendered content,
then places one authoritative conceal/overlay extmark on each rendered table
line. The overlay
prevents the Reader's Markdown filetype or another renderer from reparsing
underscores and angle brackets and visually moving borders.

Rows with cells beyond the header retain those cells only in Source metadata.
The derived rendering appends a DiagnosticWarn line with the excess count so
the unsupported shape is visible instead of silently appearing complete.

## Reader Cell Operations And Selection

Reader line objects carry the same table/row/column identity on every wrapped
segment of a cell. `reader.cell_at_cursor()` gathers those segments into one
logical range and returns the exact Source span. `cell_ops.lua` is the only
mutation boundary for the Reader cell mappings:

```text
Reader cursor → logical rendered cell → Source span
       │                  │                 │
       ├─ guarded y/d + ic ─ native operator on exact Source selection
       ├─ v + ic ────────── rendered overlay; temporary y/d/c/p Source operators
       ├─ c + ic ────────── close Reader → exact Source cell change → Insert
       ├─ c + other motion ─ close Reader → native Source change operator
       └─ put / repeat ───── guarded one-span replacement → refresh Reader
```

`yic` copies the source slice, not the displayed label. Native Source
operators own named/numbered/clipboard/black-hole register behavior for yank,
delete, and change. `cic` completes and revalidates the Reader-to-Source
transition before queuing the native change, so deletion and typed insertion
form one undo block. Put/repeat replaces only the cell's one-line span and
flattens register newlines to spaces. Multi-line or synthetic missing cells are
rejected rather than causing an implicit row rewrite. Counts greater than one
are rejected before mutation until multi-cell ordering has an explicit model.

`vic` is installed as the `ic` Visual-mode text-object suffix after `v`.
Normal `y` and `d` are guarded Reader prefixes: they synchronously accept only
the configured cell suffix, preserving an earlier count/register, and cancel
any mismatch without allowing a native operator to touch rendered rows. This
prevents accidental `yj`/`yk` from copying borders and `dj`/`dk` from raising
E21 on the protected buffer. Native blockwise Visual mode is still used over
the rendered cell's first and last real lines. Blockwise
selection is deliberate: charwise Visual would include every column on
intermediate wrapped lines. Native `v`, `V`, and block Visual remain unchanged;
`reader.lua` mirrors
their active range into a higher-priority `Visual` virtual-text overlay because
the base table overlay otherwise hides the terminal's normal selection
feedback. The overlay namespace is cleared on movement out of Visual, Reader
close/abandon, and buffer cleanup. For a `vic` selection, the overlay uses each
rendered segment's own byte range instead of one shared rectangle; this keeps
CJK, wide icons, and variable UTF-8 byte lengths from highlighting the next
column's border. Temporary Visual `y`, `d`, `c`, `p`, and `P` mappings route a
logical `vic` session to the raw Source cell, then restore every previous
Visual mapping. Native Visual selections outside that session remain rendered
Reader operations. In normal mode the overlay adds no per-cell extmarks; only
the currently selected Reader lines are overlaid, so large Readers retain the
v0.4 one-authoritative-extmark-per-rendered-line baseline.

Successful delete/put operations record their Source changedtick and undo
sequence. A `cic` session brackets inserted text with two temporary Source
extmarks and records the replacement on `InsertLeave`. Reader's local `.`
mapping repeats that logical mutation while changedtick matches, or after undo
and redo return to the recorded undo sequence. Unrelated Source edits and an
undo without redo invalidate it and delegate to the captured or native Source
dot command. Source wipe clears repeat state.

## Rendered Copy And Export

Copy and export intentionally have different semantics from `yic` and native
Source yank:

```text
Source/Reader context → stable table/cell identity
  ├─ rendered cell → semantic display text (no Markdown delimiters/icons)
  ├─ rendered table → current layout lines, including borders
  └─ TSV/CSV export → parsed fields with format-specific escaping
```

`export.lua` always resolves the canonical Source buffer first. Reader and
Float may reuse their already-built rendered table, while Source and Inline
render on demand with the active window configuration. Clipboard writes update
the unnamed/yank registers and follow Neovim's `clipboard` option for `+`/`*`;
an API caller may explicitly force or suppress the additional system-register
write. No export path edits Source.
TSV uses C-style escapes for control characters, and CSV doubles embedded
quotes and quotes fields containing delimiters or line breaks. Structured
export refuses a table with excess Source cells before changing any register.

## Source Editing Companion

`table_edit.lua` is the explicit mutation boundary for structural table
operations. It is deliberately separate from `render.lua`, `reader.lua`, and
automatic refresh scheduling: rendering can only derive views, while a user
command or a named action must opt into a Source rewrite.

The pipeline is:

```text
current view → context/source resolution → parse current table
      │                  │                         │
      │                  │                         ├─ reject excess cells
      │                  │                         ├─ build normalized rows
      │                  │                         └─ preserve alignments
      │                  └─ leave Reader/Float (if needed)
      └─ canonical Source replacement → one undo step → normal refresh path
```

Formatting and row/column operations replace the table's complete physical
range in one `nvim_buf_set_lines()` call. This makes each command one normal
undo unit and avoids a partially rewritten delimiter or row. The formatter
uses the display width of raw Markdown Source text for padding and emits
parser-valid delimiter cells, so literal pipe columns stay aligned in Source.
Tables with excess Source cells are refused before any mutation; deleting the
final column is also refused. Header and delimiter positions cannot be used as
implicit body rows for delete/move operations. Missing normalized cells remain
empty and are never silently reconstructed from neighboring text.

`MarkdownTableEditCell` uses a nofile scratch float with the isolated
`markdown-table-wrap-cell` filetype only as a focused editor for one present,
one-line Source span. It is marked auxiliary so automatic preview ignores it.
Long content soft-wraps, and TextChanged resizes the window within a bounded
height. `<C-s>` commits the popup text with one
`nvim_buf_set_text()` range replacement; `Esc`/`q` discards it. The popup is not
an alternate document buffer, has no save path, and is always disposable. A
Reader or Float is closed before a commit so Neovim's normal Source undo,
modified flag, mappings, and integrations remain authoritative.

## State Model

There are several intentionally separate state layers:

- `M.config`: validated global configuration produced by `config.resolve()`
  during `setup()`; defaults and caller options are deep-copied before
  normalization. `init.lua` memoizes the effective read-only configuration per
  Source/override tuple; the public `get_buffer_config()` boundary still
  returns an isolated deep copy. Viewport cursor adjustment uses copy-on-write.
- `M.state`: high-level Float ownership and its originating-view snapshot plus
  per-Source mode, auto-preview, pause, viewport, refresh token, signature,
  mapping overrides, and per-window `'diff'` suspend records.
- `reader.lua`: Reader-buffer states, shared Source ownership, and temporary
  per-Source/per-window viewport snapshots. One Source may have multiple
  width-specific Reader windows; each state records the Source
  changedtick used to build its projection so cell actions can reject stale
  metadata safely. Logical cell segments and header lines are indexed during
  build, so cell actions and optional sticky-header updates do not scan the
  complete rendered document on every cursor move. Internal consumers use
  narrow, deep-copied summaries, line objects, cell segments, fallback
  mappings, or one rendered table; the complete-state snapshot remains a
  diagnostic boundary rather than a cursor-local hot path.
- `inline.lua`: active Source buffers/tables/configs, per-window saved wrap
  options and temporary window views, and viewport offsets.
- `cache.lua` / `discovery.lua`: derived data and diagnostics keyed by Source.

`paused` represents persistent user intent, not visibility:

```text
automatic Source ──open policy──► Reader
      ▲                              │
      │ native buffer/window leave  │
      └──────── Source unpaused ◄────┘

Reader ──explicit close/edit/disable──► Source paused
Source paused ──explicit preview/enable──► rendered view, pause cleared
```

Native Reader `BufHidden` cleanup calls `reader.abandon()` and deletes only the
disposable view. It must not set the Source pause flag.

Reader buffer deletion has two classes. Every deletion performed by
`reader.lua` (close, abandon, failed open stages, dependent cleanup) goes
through one internal helper that marks the buffer first. Any other unload of
a Reader buffer, issued while the Reader or its Source is current, is a user
or buffer-manager deletion (`:bdelete`, Snacks `bufdelete`) and means "close
this document": after a scheduled check confirms the Reader really stayed
unloaded (`:edit` reloads it instead), Source is paused, every window showing
it gets a replacement buffer, and Source receives a non-forced `:bdelete`. A
modified Source or a Source whose changedtick moved meanwhile is kept. `q`
and the other leave keys remain view-only. Leaving a Reader that other
windows still display switches only the acting window and keeps the shared
Reader state.

While a Source has dependent Readers, `reader.lua` observes it with
`nvim_buf_attach()` because `TextChanged` fires only for the current buffer.
`on_lines`/`on_reload` schedule a debounced, changedtick-guarded
`refresh_source()`; the watcher detaches itself once its ownership record is
released. `BufModifiedSet` (`OptionSet` for `modified` on Neovim 0.13+,
which removed it) and `BufWritePost` keep the Reader's modified
mirror aligned with Source. When the Source next
enters the same window, its changedtick-guarded Source/Reader viewport mapping
is restored before the normal debounced auto-preview policy runs again. Any
Source cursor, horizontal, vertical-scroll, or text change invalidates that
snapshot. Buffer-navigation actions use the same temporary-leave contract;
explicit close/edit still clears the snapshot and pauses Source. Inline saves
and restores its native window view around detach/attach and option changes.

Window-local `'diff'` is a third leave class, not pause and not `abandon()`.
`DiffUpdated` and `SafeState` sample each window's `'diff'` flag. A rising edge in a
Reader window calls `reader.close({ preserve_view = true })` without setting
`paused`, re-applies `:diffthis` after the buffer swap, and records the
window on `init.state.window_suspend`. A falling edge restores from that
record (manual Reader included). Automatic restoration uses the normal policy
checks but explicitly opens that window's Reader instead of refreshing a sibling
Reader or entering Source-scoped debounce. `SafeState` covers single-window and
identical-content comparisons with no `DiffUpdated`; it samples synchronously
at the safe input-loop boundary to avoid a scheduled-idle feedback loop.
Unchanged hunk updates are no-ops. Manual Reader entry checks diff before any
buffer preparation or policy mutation, preserving the active comparison.

Insert keys use a cancellable, temporary Source pause. The native key is placed
at the front of typeahead after the Source transition; InsertLeave releases only
that pause and respects automatic-preview policy. Explicit pause/disable,
repeated setup, and Source cleanup cancel its callback. Reader undo/redo leave
the disposable view and replay the counted key against Source's own mappings.

## Lifecycle And Scheduling

`setup()` asks `config.lua` for a validated configuration, clears derived
caches, invalidates scheduled refresh epochs, recreates one augroup, asks
`commands.lua` to register public commands/mappings, applies the theme, and
reconfigures surviving Reader views. Commands depend only on the public module
surface passed to their registrar; configuration resolution does not mutate
its defaults or the caller's option table. Repeated setup preserves explicit
per-Source pause, auto-preview, mode, and viewport policy; the one-shot
`reset_state = true` option clears those policies when an intentional reset is
needed. Derived signatures/config copies and transient visual state are always
invalidated.

Relevant content, entry, and resize lifecycle events are debounced per Source
buffer. Automatic refresh never acts in a floating window; plugin popups such
as LSP hover may use `filetype=markdown` but own their buffer. Plain `WinScrolled` movement does not rebuild a view because neither
Source text nor layout width changed. Each scheduled refresh captures the
Source's token and the global setup epoch; stale callbacks
exit without touching state, and unexpected callback failures are reported
without escaping the scheduled boundary. Text changes refresh visible dependent
Readers or recompute Inline. Resize events fan out to every affected visible
Reader and schedule each distinct visible Source/Inline buffer once, instead of
depending on whichever window happened to be current. Committed deletion releases
Reader/Inline state, caches, discovery status, mappings, pause state, viewport
state, and scheduled tokens. Window close restores Inline-owned options. Float
ownership is cleared before closing/deleting its disposable window and buffer,
so external window closes and Source/Float wipeout cannot leave stale buffer
identities behind.

`BufUnload` followed by delete/wipe commits a Source deletion, even if the same
buffer number is immediately reloaded. Ownership is invalidated synchronously;
dependent Reader window replacement is deferred until buffer managers finish,
preserving split windows. An unload without deletion is checked after the
operation so Source reload/rename and cancelled closes retain their identity.

Reader open snapshots Source cursor/window options, builds the complete derived
document, prepares a scratch buffer, and sets Source `bufhidden` to `hide` while
dependent Readers exist before switching the window to that unlisted protected
view. Build, scratch preparation, window transition, and final window
configuration are guarded stages. A failed stage restores Source
ownership/options and deletes the disposable scratch buffer. Refresh builds
against a copied configuration and commits lines, indexes, configuration, and
changedtick together; a failed projection update restores the previous
lines/overlay and always protects the Reader as non-modifiable. Explicit close
maps the Reader cursor back to Source, restores options and ownership, and
deletes the scratch buffer. `:write` in Reader delegates to the Source through
`BufWriteCmd`; the Reader never owns edits.

Reader file saves forward native file targets, bang, `++` arguments, save-as,
and mapped physical Source ranges. Session URIs encode a Source path rather
than relying on process-local buffer IDs; named restored placeholders resolve
to real Source, while legacy/unnamed or modified placeholders remain protected.
Only loaded placeholders are scanned: unloaded alternate names left by rename
must not resurrect an old Source. Native `:write !cmd` bypasses BufWriteCmd
under Neovim's default shell path and streams rendered text; users must enter
Source first for raw-Markdown shell operations. We do not change `shelltemp`.

Cell changes are the exception to the general “Reader is protected” rule only
in terms of their entry point: the Reader remains non-modifiable, while
`cell_ops.lua` selects the exact Source span inside `nvim_buf_call()` and lets
native yank/delete operators update registers and undo history before rebuilding
the disposable projection. `cic`/`c` deliberately close the Reader before
queuing native Source change so Insert mode, undo history, and buffer-local
plugins operate on the real Source buffer. The Reader transition and Source
changedtick are revalidated before that command is queued.

## Context, Actions, Links, And Mappings

All public interaction begins by resolving a context. The context identifies
the view, canonical Source, mapped Source cursor, table/cell metadata, window,
cache status, discovery backend, and effective configuration. Actions use this
context instead of branching on buffer names.

Explicit preview transitions also resolve before disposing a Reader or Float.
They restore the mapped Source cursor, construct the requested view from that
Source, and refocus the same logical cell when the destination supports it.
This keeps public preview commands valid in every derived view instead of
testing a scratch buffer's synthetic filetype. An active explicit Float is
also a scheduling boundary: automatic refresh callbacks for its Source exit
without replacing the Float, including a callback queued by the temporary
Reader-to-Source hop. Float creation records a small origin snapshot (mode,
Source cursor/cell, and pause intent). Its close keys and public close/toggle
actions consume that snapshot to restore Source, Reader, or Inline; view
transitions and Source-mutating actions explicitly discard it. Float refresh
preserves it.

Auto-preview enable/disable/toggle, Inline viewport toggle, and status always
resolve the current view through `context.lua` before reading or changing
policy. Derived buffer numbers must never become keys in the per-Source policy
tables.

File targets resolve relative to the Source path even when invoked from Reader
or Float. Actions that change buffers first dispose of the temporary view and
restore Source ownership. Reader passthrough mappings may run a named plugin
action, run a captured mapping in Source context, or leave Reader before
invocation. Captured mappings must be restored exactly. Local `file:` URIs use
the same Source-relative file path and remain inside Neovim. Other URI schemes
must be in the configured allowlist or be accepted by a custom resolver.

## Cache And Invalidation

Buffer-owned cache stages are independent:

- discovery: backend plus Source changedtick;
- parse: backend/cache policy plus Source changedtick;
- layout: table identity, Source changedtick, window text width, geometry
  options, border choices, row separators, and link rendering configuration;
- inline-token cache: bounded process-local cache keyed by input/reference
  signature.

Public parser/render cache values are copied at the boundary so callers cannot
mutate stored model state. Full-view construction uses an internal read-only
reference path to avoid copying complete parse and layout trees on every cache
hit; ownership transfers to the cache, and internal consumers must never mutate
those objects. Source wipe and repeated `setup()` clear owned entries. New
options that affect any derived output must be added to the corresponding
explicit signature.

## Scaling Constraints

Discovery and parsing are intended to be linear in Source size. Full Reader
cost is instead proportional to rendered output: a 4,000-line Source table may
become roughly 20,000 Reader lines after wrapping. Reader currently
materializes every line and line-object before opening and refreshes the whole
scratch buffer. One authoritative overlay extmark is installed per rendered
table line.

Optional sticky headers use only the Reader window's `winbar`; they never add
buffer lines or overlay extmarks. The previous window `winbar` is part of the
Reader transition snapshot and is restored when the cursor leaves a table or
the Reader closes.

Once built, `gg` and `G` are native buffer movements and do not trigger table
parsing. Initial build, full refresh, terminal redraw, and third-party Markdown
processing can still be perceptible for very large rendered documents. The
reference measurements and opt-in stress command live in
`docs/performance.md`; future viewport/lazy materialization must preserve exact
Source mapping, search/yank semantics, and renderer isolation.

Reader-local actions must scale with the data they consume. Cell selection and
refocus use `cell_segments`; link lookup copies one line object; context copies
only a scalar summary; rendered-table copy copies only that table. Calling the
full Reader state snapshot for any of those paths would make a single cursor
action proportional to all rendered lines and should be treated as a
performance regression.

## Extension Rules

- Add new table syntax in `parser.lua` and the classified fixture corpus before
  teaching a view to special-case it.
- Add inline syntax in `markdown.lua`, then verify wrapping and target metadata.
- Add a cross-mode user operation to `actions.lua` and expose it through
  context-aware entries in `commands.lua` rather than hard-coding mode-specific
  keys. Reader-only Source-span cell operations may stay in `cell_ops.lua`
  while their semantics are experimental, but must still use the shared
  context/source-span model and configurable mapping boundary.
- Add global defaults and normalization rules together in `config.lua`; never
  mutate the module's defaults or the caller-owned setup table.
- Add view-specific state to the owning view module; add only orchestration and
  per-Source policy to `init.lua`.
- Add cache signatures whenever output depends on a new option.
- Preserve exact Source identity and include lifecycle cleanup tests for every
  new disposable buffer, window, timer, namespace, or cache.
