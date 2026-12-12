# Contributing to cssbundling

`cssbundling` is a standalone V module: it inlines top-level CSS `@import`s into
one sheet and provides a dev-time watcher that rebuilds the sheet when a source
changes. It depends only on the V standard library and is used both as a library
(`bundle`, `bundle_to`, `bundle_jobs`) and as a development tool (`Watcher`).

Read `README.md` first: it is the public contract. This file is the process.

## Requirements

- V 0.5.3 or newer (`v version`).
- No dependencies. The root package imports `os`, `time`, `crypto.sha256` and
  `sync`; tests add `os` and `time`. A new dependency needs the author's
  decision before any code is written.

## Before you send a change

Run the gate from the repository root:

```sh
v run make.vsh check
```

`make.vsh` is the source of truth for the flows and their order; `v run make.vsh
help` lists them. A single flow can be rerun on its own, for example
`v run make.vsh test`. `check` runs:

- `no-thread-state` — fails on `__global`, `@[thread_local]` and
  `-enable-globals` in the tree. State belongs to a value, not to the process or
  the thread that happens to run it.
- `check-md` — fails on a markdown code block that does not compile or a line
  longer than 100 characters. Partial snippets use the `v okfmt` fence, which
  checks formatting only. `.vcheckignore` skips `bin/`, so the rendered docs
  from `make.vsh docs` cannot break the gate.
- `fmt` — `v fmt -verify .`; run `v fmt -w .` first.
- `vet` — `v vet -W .`: warnings are errors, so a public symbol without a doc
  comment fails the gate.
- `test` — `v test .`. It is recursive and the only correct form; `v test ./...`
  is rejected (`Unrecognized test file '...'`).

Two flows are deliberately outside the gate:

- `v run make.vsh prod-test` runs the same suite with `-prod`, so library
  `assert`s are stripped. Tests keep theirs, so an invariant that only exists as
  an `assert` in non-test code is a bug this run would miss — do not write one.
- `v run make.vsh docs` renders the public API to `bin/docs`, which proves the
  doc comments render. `v build .` fails by design on a library root (`project
  must include a main module`).

## Ground rules

These apply to every change, human or agent:

- Do not commit or push. `git commit` only on an explicit direct request;
  `git push` never.
- Do not delete files that existed before the task without confirmation.
- Do not add speculative types, fields, options or abstractions. Every public
  addition needs a named consumer in the current task.
- Never change a test or a fixture `out.css` to hide a failure. If a test fails
  for a reason unrelated to the change, report it and leave the code alone.
- Do not leave debug output, commented-out code or unused imports.

## Boundary

The module ships a bundler and a watcher, not a build system and not a web
server. Out of scope, permanently:

- HTTP, static serving, cache headers and compression. `revision()` is a content
  hash the caller may cache-bust with; the module never sets a header.
- Minification, autoprefixing, vendor prefixes, source maps.
- A general CSS tokenizer or parser: the scanner only finds top-level `@import`
  outside comments, strings and blocks. Grow it into a tokenizer only when a
  feature needs one.
- Preprocessors (Sass, Less, PostCSS syntax), `url()` rewriting, asset copying.
- Watching mechanisms other than polling: no `fsnotify`, no inotify, no
  platform-specific code.
- Project layout conventions: the caller decides which files are entries.

## Module layout

`v.mod` says `name: 'cssbundling'`, and the repository is one flat package at the
root:

- `cssbundling.v` — the public types (`BundleError`, `BundleErrorKind`,
  `BundleOptions`, `BundleOutput`, `BuildJob`, `OutputFile`), `bundle*`,
  `write_atomic*` and the error helpers.
- `prelude.v` — parses the `@import` prelude: `layer` / `supports` / media.
- `scanner.v` — finds top-level `@import` at-rules and skips comments, strings
  and blocks.
- `watcher.v` — `Watcher`, `WatcherOptions`, `WatcherEntry`, the polling loop and
  the atomic output writes.
- `tests/<case>/` — golden fixtures; see below.

A new file that belongs to the core is another root file. Split into a package
only when a file pulls in a backend or two unrelated consumers need the same
helper. Because the package is flat, tests reach private helpers directly; that
is a convenience, not a licence to make a helper `pub`.

## Fixtures

- One directory per case under `tests/`, named after the behaviour
  (`happy-layer-media`, `sad-cycle`). The entry is always `in.css`, the expected
  result is `out.css`, and the files `in.css` imports are inputs too.
- A case that must fail writes `/* error: <kind> */` to `out.css`, where
  `<kind>` is `BundleErrorKind.label()` (`path-outside-root`, `missing-file`, …).
- `tests/outside.css` is the target of `sad-path-traversal`; it lives outside the
  case directory on purpose.
- `tests/happy-crlf/` is byte-exact: `.gitattributes` marks its `*.css` files
  `-text` so Git never normalizes CRLF to LF. Do not re-save those files with an
  editor that strips CRLF.
- A new error kind needs a row in *Error kinds*. The fixture directory name
  states the behaviour; there is no separate case inventory to update. A kind
  that a fixture cannot produce portably (`unreadable` needs a read failure)
  is covered by a unit test instead.

## Formatting

- `v fmt -w .` on every `.v` file; tabs, LF endings, no manual alignment.
  `.editorconfig` states the same.
- Markdown is checked, not formatted: `check-md` fails on a line longer than 100
  characters and on a code block that does not compile. Match the wrapping of
  the surrounding file.

## Naming

- Follow the standard library for everything else; a new name that has a stdlib
  equivalent uses it.
- Constructors are `new_<thing>` (`new_watcher`) and the started variant says so
  (`start_watcher`). A variant that injects a dependency is
  `new_<thing>_with_<dep>`, so the plain name keeps the production default.
- A boolean predicate reads as a question: `has_bundle()`.
- Error kinds are `snake_case` enum values (`path_outside_root`); their fixture
  spelling is `label()`, which replaces `_` with `-`. Never hardcode the kebab
  spelling anywhere else.
- Free functions that depend on time or the filesystem take their inputs as
  arguments; do not read the clock deep inside a helper.

## Public API

- Every `pub fn`, `pub struct`, `pub const` and `pub enum` needs a doc comment
  that starts with its name. Doc comments are the input of
  `v run make.vsh docs`.
- A doc comment states the contract and its invariants — what the caller may
  rely on and what the function will not do. Two sentences unless the contract
  is genuinely complex.
- `BundleError` is the error type of a bundle failure: classify with `kind`,
  render with `describe()` (which appends `file:line` when known). `msg()` and
  `code()` exist for `IError`; never classify with the number. An **output**
  write or configuration failure — an empty or conflicting output path, a failed
  write, an unknown watcher entry — is a plain `IError` without a `kind`, because
  it does not describe a problem in the CSS. A source that exists but cannot be
  read is a bundle failure and is classified as `unreadable`, so the watcher
  keeps it in `files`.
- `BundleErrorKind` is frozen for 0.x. A new kind needs a fixture, a README row
  and a note in the changelog of the consuming project, because every consumer
  that switches on the enum must handle it.
- `BundleOptions` is a `@[params]` struct: adding a field with a zero-value
  meaning is compatible; changing the meaning of an existing field is not.

## Errors and absence

Two channels, never merged:

- `!` means the bundler could not produce a sheet: a missing file, an
  unreadable file, a cycle, a syntax error, an unsupported construct. The caller
  decides how to render it.
- Absence is a value: `Watcher.has_bundle(name)` is false until the first
  successful build, and `last_error()` returns an empty string when the entry is
  healthy. Neither is an error. `css()` alone cannot tell an unbuilt entry from
  an empty stylesheet, so do not use `css() == ''` as the absence check.

- Never put user-facing text in an error. The message describes the CSS problem;
  the application maps `kind` to text.
- Log with `err.msg()`, never `'${err}'`: `IError.str()` appends `; code: N`.
- No panics on user input. A library invariant is an explicit check that returns
  an error, never an `assert`: asserts are stripped in `-prod`. Tests are the
  exception.

## Concurrency and the watcher

- No global mutable state. A `Watcher` owns its state and its background thread;
  two watchers never share anything. The `sync.Mutex` inside `Watcher` guards its
  own map, and it is the only lock in the module.
- `new_watcher()` does not start the loop; `start_watcher()` does. `start()` may
  run before entries are added, and `add()` is safe while the loop runs.
- A failed rebuild keeps the last good bundle and records `last_error`. A broken
  initial build does not abort construction: an existing output file becomes the
  last good CSS, and the missing path stays watched for recovery. A failed
  output write is not a failed rebuild: the new bundle stays cached and is
  retried with backoff, so the file lags the cache, never the other way round.
- Every write is atomic (temp file + rename) and every multi-output write is
  transactional: all temp files first, existing outputs backed up, restored if a
  rename fails. Do not write an output in place.
- `stop()` is idempotent and must be called; a watcher left running keeps the
  process alive.

## Tests

- New behaviour needs a test; a test must assert something meaningful. If the
  test still passes with the change reverted, it is not testing the change.
- Tests live next to the sources as `<file>_test.v` in `module cssbundling`.
- Filesystem tests create a unique directory under `os.temp_dir()` with
  `os.getpid()` and `time.now().unix_nano()` in the name, and remove it with
  `defer { os.rmdir_all(dir) or {} }`. They never touch the repository tree.
- Time-dependent watcher tests use `touch_forward()` to move mtime by one second
  instead of sleeping for filesystem timestamp granularity. A test that needs the
  polling loop sets a small `interval` and waits for the condition with a
  bounded poll; there is no fixed `time.sleep` as a synchronisation primitive.
- Assert messages state the case first, then what was expected:
  `'a cycle was accepted: ${out}'`.
- A test that proves absence (no write, no rebuild, no error) needs an
  observation — a file that must not exist, a revision that must not change —
  not a comment.

## Commits

- One commit = one logical change.
- Message style: `area: short imperative summary`, for example
  `scanner: reject an unterminated url`.
- Do not commit binaries (`bin/`), editor metadata or `.env` files.
- Do not push to `main` directly; work on a branch.

## Releases

- `v.mod` holds the version; `LICENSE` is Apache-2.0 and matches `v.mod`.
- A release that changes a public signature or an error kind is batched, not
  dripped out: every consumer has to be updated once.
- `README.md` is the public contract; update it in the same change that alters
  behaviour, not after.

## Checklist

- [ ] `v run make.vsh check` passes
- [ ] `v run make.vsh prod-test` passes (asserts stripped from library code)
- [ ] `v run make.vsh docs` renders
- [ ] new public symbols have doc comments
- [ ] the change stays inside the boundary (no HTTP, minifier, tokenizer, fsnotify)
- [ ] `README.md` is updated when public behaviour changes
