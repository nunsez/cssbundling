# cssbundling

Inlines top-level CSS `@import`s into one sheet and, in development, rebuilds it
when a source changes. Standard library only.

## Bundling

```v okfmt
import cssbundling

out := cssbundling.bundle('styles/app.css')!
println(out.entry) // absolute path of the entrypoint
println(out.css)
println(out.files) // absolute paths read, for your own invalidation
```

Imports resolve relative to the **importing file**, and the entry directory is
the boundary imports may not escape. Widen it explicitly:

```v okfmt
out := cssbundling.bundle('styles/app.css', root: 'styles')!
```

For a production artifact, write it atomically; a failed write leaves the old
file in place. It returns the bundle, so the files it read are available too:

```v okfmt
out := cssbundling.bundle_to('styles/app.css', 'static/css/app.css')!
```

Several targets are validated as one set before anything is written, then
committed together — if a rename fails, the backups are restored:

```v okfmt
outputs := cssbundling.bundle_jobs([
	cssbundling.BuildJob{
		entry:  'styles/app.css'
		root:   'styles'
		output: 'static/css/app.css'
	},
	cssbundling.BuildJob{
		entry:  'styles/print.css'
		root:   'styles'
		output: 'static/css/print.css'
	},
])!
cssbundling.write_atomic_many(outputs)!
```

`bundle_jobs` rejects duplicate outputs and any output that is an entry or any
job's source. Each `OutputFile` carries the `entry` and `files` of the bundle it
came from, so the same list drives cache invalidation. `bundle_many` bundles
entries without writing and returns one `BundleOutput` per entry.

## Watching

`Watcher` builds every entrypoint, keeps the last good bundle in memory and
polls the sources (`mtime + size + mode + ctime`) from one background thread:

```v okfmt
fn on_css_error(name string, message string) {
	eprintln('[css] ${name}: ${message}')
}

mut watcher := cssbundling.start_watcher(cssbundling.WatcherOptions{
	entries:  [
		cssbundling.WatcherEntry{
			name:   'app'
			entry:  'styles/app.css'
			root:   'styles'
			output: 'static/css/app.css'
		},
	]
	on_error: on_css_error
})!
defer { watcher.stop() }

css := watcher.css('app')!
```

- `name` is the cache key (defaults to `entry`); `root` defaults to the entry
  directory; `output` is optional. `interval` defaults to 250 ms.
- A source is re-read when its `mtime` (whole seconds), size, mode or `ctime`
  changes, so an edit that keeps the timestamps and size inside the same second
  is not seen until the next write moves one of them. `mode` catches a permission
  change, such as fixing an unreadable source, without depending on the clock.
- A failed rebuild keeps the previous bundle and records `last_error(name)`
  (`file:line` when known). A broken first build does not abort construction: an
  existing output file becomes the last good CSS, and `has_bundle(name)` stays
  false until the first success — check it instead of `css() == ''`, because an
  empty stylesheet is a legitimate bundle.
- A failed **write** is not a failed rebuild: the new bundle stays in `css()` and
  in `revision()`, `last_error` records the write error, `write_error(name)`
  isolates it from a bundle failure, and the write is retried with backoff capped
  at 30 s. The output file lags the cache until a retry succeeds; the disk is
  never the source of truth for the cache.
- Errors and recoveries go to stderr with a `[cssbundling]` prefix unless
  `on_error` / `on_recover` override it. Callbacks fire when the error text
  changes, not on every retry, and must not call `stop()`.
- `start()` may run before entries exist; `add()` adds one at runtime and
  validates it against the existing set; `revalidate()` rebuilds synchronously;
  `stop()` is idempotent.
- `remove(name)` drops an entry and stops watching it, `rebuild(name)` rebuilds
  one entry now whatever its stamps say and returns its error text, and
  `files(name)` lists the absolute paths it tracks.
- `css(name)` is the last good bundle, `has_bundle(name)` says whether there is
  one to serve, `last_error(name)` the current error text, `write_error(name)`
  the pending output write error, `revision(name)` a content hash for cache
  busting, `names()` the sorted keys. An unknown name is an error, never an
  empty value.
- The whole entry set is validated up front: duplicate names or outputs, and an
  output that is an entry or another entry's source or import target.

```v okfmt
watcher.add(cssbundling.WatcherEntry{
	entry:  'styles/print.css'
	output: 'static/css/print.css'
})!
```

## Output

1. Every top-level `@import` is replaced by the recursively bundled sheet;
   imports inside a rule or at-rule are an error.
2. Wrapper order, outer to inner: `@layer` → `@supports` → `@media`. A bare
   `layer` becomes an anonymous `@layer { … }`.
3. A top-level `@layer` block gets a blank line before its closing `}` and, when
   content follows, after the block. Other inlined sheets add no blank lines;
   indentation before a replaced at-rule and the newline right after it are
   collapsed, so an extra blank line after an import is preserved.
4. `@charset` must be the first rule of the entry and is kept first; a UTF-8 BOM
   is stripped; CRLF is preserved.
5. Comments and formatting are kept as written — there is no minifier.

## Errors

`BundleError` is the error type of a bundle failure. `kind` is the
machine-readable reason, `describe()` appends `file:line`, `chain` lists the
import path of a cycle:

```v okfmt
_ := cssbundling.bundle('styles/app.css') or {
	if err is cssbundling.BundleError {
		eprintln('${err.kind}: ${err.describe()}')
		if err.kind == .cycle {
			eprintln(err.chain)
		}
	}
	return
}
```

| `kind` | Meaning |
|---|---|
| `missing_file` | an imported file does not exist |
| `unreadable` | a source exists but cannot be read |
| `cycle` | import cycle |
| `path_outside_root` | import escapes the root, or is an absolute url |
| `remote_url` | `http(s)://` or protocol-relative URL |
| `invalid_position` | `@import` inside a block or after a style rule, or a misplaced `@charset` |
| `syntax` | malformed at-rule (e.g. missing `;`) |
| `unsupported_construct` | cannot be inlined (`@charset` inside an imported sheet) |

An **output** write or configuration failure is a plain `IError` with no `kind`:
an empty or conflicting output path, a target that is a directory, a failed
write, an unknown watcher entry. Those never describe a problem in the CSS. A
source that exists but cannot be read is different: it is a bundle failure and
is classified as `unreadable`, so the watcher keeps it in `files`. Branch on
`err is BundleError` first and fall back to `err.msg()`:

```v okfmt
cssbundling.bundle_to('styles/app.css', 'static/css/app.css') or {
	if err is cssbundling.BundleError {
		eprintln('${err.kind}: ${err.describe()}')
	} else {
		eprintln(err.msg())
	}
}
```

`label()` renders the kebab-case spelling of a kind (`path-outside-root`).

## Development

```sh
v run make.vsh check   # no-thread-state, check-md, fmt, vet, test
v run make.vsh help    # every flow
```

The gate and the fixture contract are in `CONTRIBUTING.md`.