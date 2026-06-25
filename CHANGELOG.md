# Changelog

## [0.1.4] - 2026-06-19

### Fixed

- **Go-to-def for bare constants no longer lands in the wrong namespace** — hovering `Restrictions` in `Restrictions::CreditorRestrictor.new(...)` could navigate to `app/routes/restrictions/index.rb` (which defines `module Routes { module Restrictions }`) instead of `app/services/restrictions/creditor_restrictor.rb` (which defines `module Restrictions`). A line-by-line regex cannot distinguish a top-level `module Restrictions` from one nested inside `module Routes` — only a full parse can. Project files are now scanned with a `ConstantDefinitionFinder` Prism visitor that tracks the scope stack and matches only when the fully-qualified name equals the target.

- **Completion for core Ruby methods like `String#tr`, `String#encode`** — when the receiver resolves to a core Ruby type (String, Integer, Array, etc.) but the RBI index has no entries for it, `CompletionListener` now falls back to Ruby reflection (`klass.public_instance_methods`). Object/Kernel/BasicObject methods are subtracted so the list stays focused on the type's own interface. String offers ~131 methods, Array ~135.

- **Hover for core Ruby methods like `String#tr`, `String#encode`** — chained calls through core types (e.g. `input.to_s.tr(...).encode(...)`) produced no hover because two things broke in sequence: `follow_chain` returned nil for `to_s` on an unknown receiver (collapsing the whole chain), and even when the type was resolved as `"String"`, `DocExtractor#extract` found no source because built-in types have no gem on disk. `follow_chain` now returns `"String"` for `to_s`, `to_str`, and `inspect` on any receiver, and falls back to a known-correct return type for common `String` self-returning methods (`tr`, `encode`, `gsub`, `strip`, etc.) when the RBI index has no entry. `DocExtractor#extract` now falls back to `ri --format=markdown` when `find_location` returns nil, covering all core Ruby built-in methods.

- **Constant hover and go-to-def for project constants in parent-level files** — `DocExtractor#find_constant_location` previously required the file path to contain the full intermediate namespace (`feature_flags/constants/features`) derived from the constant's qualified name. This caused constants like `FeatureFlags::Constants::Features::GB_BACS_RBS_NON_SWEEPS_PAIN_TRANSFORMER_ENABLED` to go unresolved because they live in `lib/feature_flags/constants.rb`, not `lib/feature_flags/constants/features/*.rb`. The glob fallback now iterates progressively shorter namespace prefixes — trying the full path first (preserving false-positive safety for deep hierarchies like `Nexus::Gb::Bacs::...`), then shortening until a matching file is found.

- **Constant hover for gem constants defined via `T.let` in tapioca RBIs** — `RbiVisitor#visit_constant_write_node` was writing to `@const_locations` (an uninitialised ivar, nil at call time), causing a `NoMethodError` that was silently rescued in `parse_file`, which skipped the entire RBI file. The write now correctly targets `@const_sources`, which `parse_file` reads and propagates into `RbiIndex#@const_locations`. Go-to-def and hover for constants like `FeatureFlags::GB_BACS_... = T.let(...)` in tapioca-generated RBIs now work via the existing `const_source_for` path.

- **Rubocop directives no longer appear as hover documentation** — `read_comments` walked upward from a constant and included every `#`-prefixed line. A `# rubocop:enable Layout/LineLength` comment immediately above a constant was surfaced as its documentation. The upward walk now stops at directive comments matching `rubocop:`, `frozen_string_literal:`, `typed:`, `encoding:`, and `source://`.

### Added

- **`DocExtractor#extract_for_location`** — new public method that accepts an already-resolved `{ file:, line: }` hash and extracts YARD comments (or the declaration line as a code block) directly, bypassing the gem-hint heuristic. Used as a fallback in `HoverListener#serve_constant_hover` when `extract_for_constant` cannot locate the constant via file scanning.

- **RBI source-comment fallback for constant hover** — `HoverListener#serve_constant_hover` now chains through `RbiIndex#const_source_for` when the doc extractor's file scan returns nil. The resolved gem source location is passed to `DocExtractor#extract_for_location`, so hover picks up YARD comments (or the declaration line) from the real gem source for constants that exist only in tapioca RBIs.

## [0.1.3] - 2026-06-08

### Fixed

- **Go-to-def on bare constants now respects Ruby's lexical scope** — clicking a bare constant like `Worker` inside a deeply-nested class (`Acme::Billing::Payments::Processor`) previously queried the RBI index with just `"Worker"`, finding whatever class happened to be indexed under that name. The lookup now walks the enclosing namespace chain from innermost to outermost — trying `Acme::Billing::Payments::Processor::Worker`, then `Acme::Billing::Payments::Worker`, then `Acme::Billing::Worker`, and so on — stopping at the first hit and falling back to the bare name only if nothing is found in any enclosing scope. `DefinitionListener#goto_constant` drives this via a new private `lexical_candidates` helper.

- **`DocExtractor#find_constant_source` no longer picks the wrong file alphabetically** — when the RBI index has no source comment for a class, the extractor fell back to globbing `lib/**/*.rb` and returning the first alphabetical match. For a type like `Acme::Gb::Retrievals::Download`, that meant `lib/acme/au/retrievals/download.rb` was returned instead of `lib/acme/gb/retrievals/download.rb` because `au < gb`. Two changes fix this. First, the extractor now tries the Zeitwerk-conventional path (`lib/<namespace/components/in/snake_case>.rb`) first; for most project files this returns the right result immediately. Second, if the Zeitwerk path is absent, the glob fallback requires the file path to contain the full intermediate namespace directory (`/acme/gb/retrievals/`), so sibling namespaces like `acme/au/` are excluded. Single-file namespaces (`lib/my_gem.rb` for `MyGem::Foo`) are still matched via a path-ends-with check.

- **Hover and go-to-def for methods from included modules** — bare calls like `loggy_event_prefix` (no explicit receiver) now resolve when the method is defined in an `include`d or `extend`ed module. Two changes make this work. First, `qualified_type_from_nesting` builds the fully-qualified class name (`Core::Fintech::ApiClient`) by joining all enclosing module and class nodes, instead of taking only the innermost node's short name — fixing a bug where RBI lookups for nested classes always missed. Second, a new fallback walks the file's AST (already available in the nesting's `ProgramNode`) to collect every `include`/`extend`/`prepend` call, then tries the RBI index and gem source for each module in turn — so methods like `log_file` resolve even when the including class's RBI doesn't record the mixin relationship.


### Added

- **`described_class` hover and go-to-def** — hovering `described_class` in an RSpec file now shows `**described_class** → MyClass` (the constant passed to the outermost `describe` block), and go-to-def navigates to that class. `ConstantResolver` adds a `DescribedClassFinder` visitor that locates the `describe(MyClass)` argument. `described_class` is also added to the RSpec receiver allowlist so it appears in completion.

- **`described_class.new(...)` type resolution** — when `described_class` is used as the receiver of `.new` (e.g. inside a `let` block), the resolver now returns the described class as the instance type. This lets hover and completion on the resulting variable work as if the type were written explicitly.

- **WebMock / bare-call hover and go-to-def** — bare calls in specs that aren't in the hard-coded RSpec allowlist (`have_been_made`, `expect`, `a_request`, `stub_request`, etc.) now fall back to looking the method up in `RSpec::Core::ExampleGroup`'s mixin chain, then — if still not found — scanning every indexed RBI type via `RbiIndex#find_type_for_method`. This means hover and go-to-def work for WebMock matchers even when their module is not linked into the ExampleGroup mixin chain.

- **`have_been_made.once` chain resolution** — when a bare spec call is used as a receiver (`have_been_made.once`, `a_request(...).to_return(...)`), the resolver now follows the return type from the global RBI search, so chained method hover and completion work.

- **Block parameter type hover** (`do |req|`) — `on_local_variable_read_node_enter` now calls `ConstantResolver#infer_variable_type` and appends the inferred type to the tooltip when available: `**req** — *block parameter* \`WebMock::RequestSignature\``. Type inference for block params was extended to handle bare calls (no explicit receiver) by trying ExampleGroup then `find_type_for_method`, and to prefer the `yields(SomeType)` annotation in the sig over the element-extraction heuristic.

- **`yields(...)` parsing in RBI index** — `RbiVisitor` now extracts `yields(SomeType)` from sig strings into a new `@yields[type][method]` table. The new `yield_type_for` method walks the mixin chain like `return_type_for`, and `find_type_for_method` provides a global method-to-type reverse lookup with lazy caching.

- **Test helper constant go-to-def** (`Form3TestHelper::Stubs::SUBMIT_TRANSACTION_FILE`) — `DocExtractor` now also searches `spec/` and `test/` directories (alongside `lib/` and `app/`) when looking up constant, method, and ivar locations.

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
