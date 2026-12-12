# AGENTS.md

For AI coding agents working on `cssbundling`. Human contributors read
`CONTRIBUTING.md`; it owns the gate, style, tests and commits. This file does not
repeat them — it adds the rules an agent gets wrong and the invariants that are
easy to break.

## Role

- `cssbundling` is a dependency-free V module: it inlines top-level CSS
  `@import`s and watches sources in development. It ships a library and a dev
  tool, not an application and not a build system.
- The boundary is part of the design. No HTTP, static serving, minifier,
  preprocessor, general CSS tokenizer, `url()` rewriting or `fsnotify`: those
  differ per consumer and live in the application (see *Boundary* in
  `CONTRIBUTING.md`). A task that needs to know what a route or a cache header is
  does not belong here — say so instead of implementing it.
- The author makes product decisions. API shape, a new public type or field, a
  new error kind and a changed signature are the author's call: ask instead of
  inventing.

## Where to look

| Source | Use it for |
| --- | --- |
| `README.md` | the public contract, the API and the error kinds |
| `CONTRIBUTING.md` | gate commands, boundary, fixture rules, tests, commits |
| `cssbundling.v` | public types, `bundle*`, `write_atomic*`, error helpers |
| `prelude.v` | parsing of the `@import` prelude: `layer` / `supports` / media |
| `scanner.v` | finding top-level `@import`, skipping comments, strings, blocks |
| `watcher.v` | `Watcher`, the polling loop, atomic output writes |
| `tests/<case>/` | golden fixtures: `in.css` + `out.css` (+ imported files) |
| `make.vsh` | the flows and their order; `v run make.vsh help` lists them |
| doc comments | the per-symbol contract; `v run make.vsh docs` renders them |

Keep a fact in one place. If a rule lives in `CONTRIBUTING.md` or `README.md`,
link to it rather than copying it here. The commit, test and API rules in
`CONTRIBUTING.md` (*Ground rules*, *Tests*, *Public API*) apply to agents too.

## Architecture you must preserve

- **One flat package.** `v.mod` says `name: 'cssbundling'` and every library file
  is a root file in `module cssbundling`. A new file is another root file; split
  into a package only when a file pulls in a backend or two unrelated consumers
  need the same helper.
- **One-way pipeline.** `bundle*` resolves the entry, `scanner` finds the
  top-level `@import` at-rules, `prelude` parses each prelude, and the result is
  assembled recursively. The scanner does not parse CSS declarations and the
  prelude parser does not read files. Keep that separation: a fix in one stage
  must not reach into another.
- **Scanner, not a tokenizer.** The scanner skips comments, strings and blocks
  only to find top-level `@import`. Do not grow it into a general CSS parser
  "while you are there"; that is a separate decision with its own cost.
- **`BundleError` is the error type of a bundle failure.** It carries `kind`,
  `message`, `file`, `line`, `chain` and `files`. Classify with `kind`, render
  with `describe()`. `msg()` and `code()` exist for `IError`; `msg()` must keep
  appending the location, and `code()` is never a classification channel. An
  **output** write or configuration failure is a plain `IError` without a
  `kind`; it never describes a problem in the CSS. A source that exists but
  cannot be read is `unreadable`, a `BundleError`, so its path stays in `files`.
- **`BundleError.files` is what keeps the watcher alive.** It lists every source
  read before the failure (including the one that failed to read), so a fix in
  any of them triggers a rebuild. Dropping a file from that list turns recovery
  into "restart the watcher".
- **Two channels, never merged.** `!` means the bundler could not produce a
  sheet; absence is a value — `Watcher.has_bundle(name)` is false before the
  first successful build, `last_error()` returns an empty string when healthy.
  `css()` alone cannot distinguish "not built" from an empty stylesheet, so
  `css() == ''` is not the absence check. Folding one into the other is a
  regression: it turns a broken build into an empty stylesheet served with 200.
- **Last good bundle wins.** A failed rebuild records the error, keeps the
  previous bundle and keeps watching. A broken initial build does not abort
  construction: an existing output file becomes the last good CSS. Never clear
  `css()` on a failure. A failed output write is the one case where the cache
  moves ahead: the new bundle stays cached, the error is recorded and the write
  is retried, so the file lags the cache and never the reverse.
- **Validation happens up front.** `new_watcher` validates the whole entry set
  (duplicate names/outputs, an output that is an entry or another entry's source
  or import target); `add()` validates against entries that already exist;
  `bundle_jobs` validates the whole job set before bundling. A late failure must
  not leave a half-written output set.
- **Writes are atomic and multi-output writes are transactional.**
  `write_atomic` writes a temp file and renames it. `write_atomic_many` prepares
  all temp files first, backs up existing outputs, and restores them if a rename
  fails. Do not write an output in place, and do not commit one output before the
  rest are ready.
- **State belongs to a value.** No `__global`, no `@[thread_local]`, no
  `-enable-globals` (the gate enforces this). A `Watcher` owns its state and its
  thread; the `sync.Mutex` inside it guards its own map and is the only lock in
  the module.
- **Fixtures are the specification.** `tests/<case>/in.css` + `out.css` define
  the expected output byte for byte, including wrapper order
  (`@layer` → `@supports` → `@media`), blank lines around a top-level `@layer`,
  `@charset` placement, BOM stripping and CRLF preservation. A behaviour change
  updates the fixtures in the same change.
- **`tests/happy-crlf/` is byte-exact.** `.gitattributes` marks it `-text`; do
  not re-save those files with an editor that strips CRLF.

## Gate

`v run make.vsh check` — `no-thread-state`, `check-md`, `fmt`, `vet`, `test`, in
that order. `v run make.vsh prod-test` is outside the gate and catches an
invariant that only exists as an `assert`. `v run make.vsh docs` proves the doc
comments render. Details and the full flow list: `CONTRIBUTING.md` and
`v run make.vsh help`.

## V gotchas

- **A library root does not build.** `v build .` fails with `project must include
  a main module`; that is expected. `v test .` and `v doc .` are the checks that
  apply.
- **`v test .` is recursive and the only correct form.** `v test ./...` is
  rejected (`Unrecognized test file '...'`).
- **`v vet -W` is part of the gate.** A `pub` symbol without a doc comment that
  starts with its name fails it.
- **`v check-md` compiles `v` fences.** A partial snippet (no `fn main`, a
  top-level `:=`) needs the `v okfmt` fence, which checks formatting only. Lines
  longer than 100 characters fail the check, including table rows.
- **`assert`s are stripped in `-prod`.** A library invariant is an explicit check
  that returns an error; only tests may `assert`.
- **V has no `!?T`.** A return type is either an option or a result. When an
  operation can both fail and legitimately return nothing, the absence travels
  inside the result, as `Watcher.has_bundle()` reporting false does.
- **`@[params]` structs are the options pattern.** `BundleOptions` and
  `WatcherOptions` are passed by name; adding a field with a zero-value meaning
  is compatible, changing the meaning of an existing field is not.
- **Fixtures are located from the source file**, not the working directory:
  `os.join_path(os.dir(@FILE), 'tests')`. Keep it that way; `v test` may run from
  any directory.
- **`make.vsh` runs in `@VMODROOT`** and drives flows through `x.imp`; a new flow
  is `ctx.add_flow(...)`, and a composite one lists its parts in `pre`.
- **Log with `err.msg()`**, never `'${err}'`: `IError.str()` appends
  `; code: N` and ignores the concrete `str()`.
