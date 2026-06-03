# Changelog

## [0.1.2] - 2026-06-03

### Fixed

- **Go to definition for constants and modules** — triggering go-to-def on an included module (e.g. `include Que::Failure::VariableRetry`) now navigates to the real gem source file instead of the `.rbi` stub. `RbiVisitor` captures the `# source://gem//path#line` comment that Tapioca writes above each `module`/`class` declaration and stores it in the index. `DefinitionListener#goto_constant` checks this index first, then falls back to the doc extractor's regex scan.

- **Gem path resolution uses `$LOAD_PATH` instead of `Gem::Specification`** — `resolve_source_uri` now searches `$LOAD_PATH` for entries matching `/gems/<gem-name>-<version>/`, then falls back to `Gem.path` directory scanning. `$LOAD_PATH` is fixed at process start and unaffected by Bundler state changes. Nil resolutions are not cached so transient startup failures retry on the next request.

- **Mixed `Location`/`LocationLink` response fixed** — after ruby-lsp finishes its full index it pushes `LocationLink` results for definitions it resolves itself. Pink-spoon was appending a plain `Location` for the same (or a different) file, producing a mixed array the LSP spec forbids and that Zed rejected with a deserialization error. `push_location` now checks whether the response already contains a result for the same URI and skips if so, keeping the response homogeneous.

- **Same-named method in wrong file** — for bare method calls with no explicit receiver, pink-spoon was trying `nesting_location` (a project-wide `Dir.glob` scan) before `current_file_location`. The glob sorts alphabetically, so a method shared across multiple `fetch.rb` files (e.g. `plates/.../fetch.rb` vs `licenses/.../fetch.rb`) resolved to the wrong one. The lookup order is now reversed: current file is checked first, and the project-wide scan only runs as a fallback.

- **Go to definition for local variables and parameters** — cmd+clicking a local variable (including method parameters used inside the body, e.g. `exception` in `exception.is_a?(…)`) now navigates to the `def` line where the parameter is declared. Previously this did nothing because ruby-lsp excludes `LocalVariableReadNode` from its definition node-type list, causing it to either find the parent `CallNode` (and then discard the target when the cursor was outside the method-name range) or return nothing at all. A `LocalVariableDefinitionFallback` module is prepended to `RubyLsp::Requests::Definition` at activation time: when the normal locate pass yields no target, it runs a second pass looking only for `LocalVariableReadNode`, wires up a fresh dispatcher and a `DefinitionListener` pointed at that node, and dispatches once. All parameter kinds are handled (`required`, `optional`, `rest`, `keyword`, `keyword_rest`, `block`).

- **`on_local_variable_read_node_enter` was private** — the method was defined after `private` in `DefinitionListener`, so the Prism dispatcher (which calls it from outside the object) raised `NoMethodError`. Moved above the `private` boundary.

- **`textDocument/diagnostic` null response** — the standalone server was returning `null` for pull-diagnostic requests, which Zed rejects with a `DocumentDiagnosticReportResult` deserialization error. The server now returns `{ kind: "full", items: [] }`.

### Added

- **Hover for local variables and parameters** — hovering a local variable now shows a tooltip: **`exception`** — *parameter*, **`retryable`** — *block parameter*, or **`x`** — *local variable*. Uses `LocalVarKindFinder` (a Prism visitor that tracks `DefNode`/`BlockNode` context to distinguish method params from block params) and walks the already-parsed AST from `nesting_nodes` so no extra file I/O is needed. The same `LocalVariableHoverFallback` prepend pattern is used to bypass ruby-lsp's `ALLOWED_TARGETS` restriction.

## [0.1.1] - 2026-06-02

### Updated

- Documentation.

## [0.1.0] - 2026-06-02

### Added

- **Hover** — shows the Sorbet sig for the method call under the cursor. Pulls YARD/RDoc comments from gem source and combines them with the sig. Follows `extend`/`include`/superclass chains so mixin and inherited methods resolve correctly.
- **Go to definition** — jumps to the `.rbi` definition of a method, or to gem source when a `# source://` comment is present. Also navigates local variables, instance variables, constants, `super`, and symbol-to-def.
- **Completion** — offers typed methods from RBI when the receiver type is known, plus RSpec DSL snippets (`describe`, `it`, `let`, `before`, etc.) with tab stops.
- **Code lens** — adds Run / Run in watch mode lenses next to RSpec `describe`, `context`, and `it` blocks.
- `bin/install-addon` — drop a stub into any project to load pink-spoon from a local checkout without publishing.
