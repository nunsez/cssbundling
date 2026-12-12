module cssbundling

import os
import time

// BundleErrorKind is the machine-readable reason a bundle failed.
pub enum BundleErrorKind {
	missing_file
	unreadable
	cycle
	path_outside_root
	remote_url
	invalid_position
	syntax
	unsupported_construct
}

// BundleError is the only error type returned by this module.
pub struct BundleError {
pub:
	kind    BundleErrorKind
	message string
	file    string
	line    int
	chain   []string
	// files lists the source files read before the error; the watcher keeps
	// them so a fix in any of them triggers a rebuild.
	files []string
}

// msg returns the message with the source location, when known. It satisfies
// `IError`; prefer `describe` when the result is rendered.
pub fn (e BundleError) msg() string {
	return e.describe()
}

// describe returns the message with the source location, when known.
pub fn (e BundleError) describe() string {
	if e.file == '' {
		return e.message
	}
	if e.line > 0 {
		return '${e.file}:${e.line}: ${e.message}'
	}
	return '${e.file}: ${e.message}'
}

// code returns the numeric value of `kind`, which `IError` requires. Classify
// with `kind`, never with the number. The value is offset by one so that no
// kind maps to 0, which some callers read as "no code".
pub fn (e BundleError) code() int {
	return int(e.kind) + 1
}

// label returns the fixture spelling of the error kind (`path-outside-root`).
pub fn (kind BundleErrorKind) label() string {
	return kind.str().replace('_', '-')
}

// BundleOptions configures one bundle run.
@[params]
pub struct BundleOptions {
pub:
	// root is the directory imports may not escape. Empty means the entry
	// directory.
	root string
}

// BundleOutput is the bundle plus every file read to produce it. The file
// list is what the dev watcher revalidates.
pub struct BundleOutput {
pub:
	// entry is the absolute path of the bundled entrypoint.
	entry string
	css   string
	files []string
}

// bundle inlines every top-level @import of entry. The root defaults to the
// entry directory, as BundleOptions states. The result carries the CSS and the
// absolute paths read, so a caller can invalidate its own cache.
pub fn bundle(entry string, opts BundleOptions) !BundleOutput {
	if !os.is_file(entry) {
		return BundleError{
			kind:    .missing_file
			message: 'not found'
			file:    entry
		}
	}
	entry_abs := os.real_path(entry)
	mut root := os.dir(entry_abs)
	if opts.root != '' {
		if !os.is_dir(opts.root) {
			return error('import root is not a directory: ${opts.root}')
		}
		root = os.real_path(opts.root)
	}
	mut ctx := BundleContext{
		root:  root
		entry: entry_abs
	}
	ctx.stack << entry_abs
	css := ctx.bundle_file(entry_abs, true) or {
		if err is BundleError {
			return err.with_files(ctx.files)
		}
		return err
	}
	return BundleOutput{
		entry: entry_abs
		css:   css
		files: ctx.files
	}
}

// bundle_many bundles several entrypoints with the same options, in order.
pub fn bundle_many(entries []string, opts BundleOptions) ![]BundleOutput {
	mut result := []BundleOutput{cap: entries.len}
	for entry in entries {
		result << bundle(entry, opts)!
	}
	return result
}

// bundle_to bundles entry and writes the result to output atomically. It
// returns the bundle, including the files it read.
pub fn bundle_to(entry string, output string, opts BundleOptions) !BundleOutput {
	if same_path(entry, output) {
		return error('output must differ from entry: ${output}')
	}
	out := bundle(entry, opts)!
	if output_conflicts(out.files, output) {
		return error('output would overwrite a source file: ${output}')
	}
	write_atomic(output, out.css)!
	return out
}

fn output_conflicts(files []string, output string) bool {
	for file in files {
		if same_path(file, output) {
			return true
		}
	}
	return false
}

fn same_path(a string, b string) bool {
	if a == b {
		return true
	}
	left := canonical_path(a)
	right := canonical_path(b)
	$if windows {
		return left.to_lower() == right.to_lower()
	} $else {
		return left == right
	}
}

// canonical_path resolves symlinks in the existing part of the path, so two
// spellings of the same not-yet-created file compare equal (e.g. /var vs
// /private/var on macOS).
fn canonical_path(path string) string {
	abs := os.norm_path(os.abs_path(path))
	if os.exists(abs) {
		return os.real_path(abs)
	}
	mut parent := os.dir(abs)
	mut rel := os.base(abs)
	for {
		if parent == '' || parent == abs {
			break
		}
		if os.exists(parent) {
			return os.join_path(os.real_path(parent), rel)
		}
		next := os.dir(parent)
		if next == parent {
			break
		}
		rel = os.join_path(os.base(parent), rel)
		parent = next
	}
	return abs
}

// with_files returns the error carrying the sources read before it. The list is
// what the watcher tracks, so a fix in any of them triggers a rebuild.
fn (e BundleError) with_files(files []string) BundleError {
	return BundleError{
		kind:    e.kind
		message: e.message
		file:    e.file
		line:    e.line
		chain:   e.chain
		files:   files
	}
}

// BundleContext is the recursive state of one bundle run.
struct BundleContext {
	root  string
	entry string
mut:
	stack []string
	files []string
}

fn (mut ctx BundleContext) bundle_file(path string, is_entry bool) !string {
	// Track the path before reading: a file that fails to read is still a source
	// whose change must trigger a rebuild, and `with_files` attaches the list to
	// every BundleError raised from here on.
	if path !in ctx.files {
		ctx.files << path
	}
	source := os.read_file(path) or {
		if !os.exists(path) {
			return BundleError{
				kind:    .missing_file
				message: 'not found'
				file:    path
			}
		}
		return BundleError{
			kind:    .unreadable
			message: 'cannot read: ${err.msg()}'
			file:    path
		}
	}
	return scan_file(source, path, is_entry, mut ctx)!
}

fn (mut ctx BundleContext) import_file(written string, importer string, line int) !string {
	lower := written.to_lower()
	if lower.starts_with('http://') || lower.starts_with('https://') || written.starts_with('//') {
		return BundleError{
			kind:    .remote_url
			message: written
			file:    importer
			line:    line
		}
	}
	if written == '' {
		return BundleError{
			kind:    .syntax
			message: 'empty @import url'
			file:    importer
			line:    line
		}
	}
	if is_absolute_url(written) {
		return BundleError{
			kind:    .path_outside_root
			message: '${written} is absolute; imports resolve against the importing file'
			file:    importer
			line:    line
		}
	}
	mut resolved := os.norm_path(os.join_path(os.dir(importer), written))
	if os.exists(resolved) {
		resolved = os.real_path(resolved)
	}
	if !ctx.inside_root(resolved) {
		return BundleError{
			kind:    .path_outside_root
			message: '${written} escapes the import root'
			file:    importer
			line:    line
		}
	}
	if !os.is_file(resolved) {
		return BundleError{
			kind:    .missing_file
			message: '${written} not found'
			file:    resolved
			line:    line
		}
	}
	if resolved in ctx.stack {
		index := ctx.stack.index(resolved)
		mut chain := []string{cap: ctx.stack.len - index + 1}
		for item in ctx.stack[index..] {
			chain << ctx.display(item)
		}
		chain << ctx.display(resolved)
		return BundleError{
			kind:    .cycle
			message: chain.join(' -> ')
			file:    importer
			line:    line
			chain:   chain
		}
	}
	ctx.stack << resolved
	defer {
		ctx.stack.pop()
	}
	return ctx.bundle_file(resolved, false)!
}

// is_absolute_url reports a url the bundler cannot resolve against the
// importing file: a site-root path, or a filesystem-absolute path on Windows.
// A protocol-relative `//host/...` is classified as remote_url before this.
fn is_absolute_url(written string) bool {
	if written.starts_with('/') {
		return true
	}
	$if windows {
		if written.starts_with('\\') {
			return true
		}
		if written.len >= 2 && written[1] == `:` {
			first := written[0]
			if (first >= `a` && first <= `z`) || (first >= `A` && first <= `Z`) {
				return true
			}
		}
	}
	return false
}

fn (ctx &BundleContext) inside_root(path string) bool {
	return same_path(path, ctx.root) || path_has_prefix(path, child_prefix(ctx.root))
}

fn (ctx &BundleContext) display(path string) string {
	if same_path(path, ctx.root) {
		return os.base(path)
	}
	prefix := child_prefix(ctx.root)
	if path_has_prefix(path, prefix) {
		return path[prefix.len..]
	}
	return path
}

// child_prefix returns the prefix that marks a path as a child of root.
fn child_prefix(root string) string {
	if root.ends_with(os.path_separator) {
		return root
	}
	return root + os.path_separator
}

// path_has_prefix reports whether path starts with prefix, ignoring case on
// Windows the way the filesystem does.
fn path_has_prefix(path string, prefix string) bool {
	if path.len < prefix.len {
		return false
	}
	$if windows {
		return path[..prefix.len].to_lower() == prefix.to_lower()
	} $else {
		return path[..prefix.len] == prefix
	}
}

// write_atomic writes content through a temp file in the same directory. The
// rename is atomic, but no fsync is issued, so a crash of the OS may lose the
// new bytes; durability is the caller's concern.
pub fn write_atomic(path string, content string) ! {
	if path == '' {
		return error('empty output path')
	}
	if os.is_dir(path) {
		return error('output path is a directory: ${path}')
	}
	cleanup_stale(path)
	dir := os.dir(path)
	if dir != '' && dir != '.' {
		os.mkdir_all(dir) or { return error('create ${dir}: ${err.msg()}') }
	}
	tmp := '${path}.tmp.${os.getpid()}.${time.now().unix_nano()}'
	os.write_file(tmp, content) or {
		os.rm(tmp) or {}
		return error('write ${path}: ${err.msg().replace(tmp, path)}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('replace ${path}: ${err.msg().replace(tmp, path)}')
	}
}

// BuildJob is one entrypoint and the file its bundle is written to.
pub struct BuildJob {
pub:
	entry string
	// root is the import boundary; empty means the entry directory.
	root   string
	output string
}

// bundle_jobs bundles every job in memory and validates the output set:
// outputs must differ from entries and from each other, and must not overwrite
// any source of any job. It writes nothing; use write_atomic_many() to commit.
pub fn bundle_jobs(jobs []BuildJob) ![]OutputFile {
	if jobs.len == 0 {
		return []OutputFile{}
	}
	mut seen := []string{cap: jobs.len}
	for job in jobs {
		if job.entry == '' {
			return error('empty entry path')
		}
		if job.output == '' {
			return error('empty output path')
		}
		if same_path(job.entry, job.output) {
			return error('output must differ from entry: ${job.output}')
		}
		if output_conflicts(seen, job.output) {
			return error('duplicate output path "${job.output}"')
		}
		seen << job.output
	}
	mut built := []BundleOutput{cap: jobs.len}
	mut outputs := []OutputFile{cap: jobs.len}
	for job in jobs {
		out := bundle(job.entry, root: job.root)!
		built << out
		outputs << OutputFile{
			path:    job.output
			content: out.css
			entry:   out.entry
			files:   out.files
		}
	}
	mut sources := []string{}
	for out in built {
		for file in out.files {
			if file !in sources {
				sources << file
			}
		}
	}
	for job in jobs {
		if output_conflicts(sources, job.output) {
			return error('output would overwrite a source file: ${job.output}')
		}
	}
	return outputs
}

// OutputFile is one target of write_atomic_many. entry and files are the
// provenance of content, so a caller can invalidate its own cache; write_atomic_many
// ignores them.
pub struct OutputFile {
pub:
	path    string
	content string
	// entry is the absolute path of the entrypoint that produced content.
	entry string
	// files lists the absolute paths read to produce content.
	files []string
}

// write_atomic_many writes several files as one best-effort transaction: all
// temp files are prepared first, existing outputs are backed up, then the temps
// are renamed. If a rename fails, the backups are restored.
pub fn write_atomic_many(files []OutputFile) ! {
	if files.len == 0 {
		return
	}
	mut seen := []string{}
	for file in files {
		if file.path == '' {
			return error('empty output path')
		}
		for key in seen {
			if same_path(key, file.path) {
				return error('duplicate output path "${file.path}"')
			}
		}
		seen << file.path
		if os.is_dir(file.path) {
			return error('output path is a directory: ${file.path}')
		}
	}

	for file in files {
		cleanup_stale(file.path)
	}

	mut temps := []string{cap: files.len}
	for file in files {
		dir := os.dir(file.path)
		if dir != '' && dir != '.' {
			os.mkdir_all(dir) or {
				remove_files(temps)
				return error('create ${dir}: ${err.msg()}')
			}
		}
		tmp := '${file.path}.tmp.${os.getpid()}.${time.now().unix_nano()}.${temps.len}'
		os.write_file(tmp, file.content) or {
			remove_files(temps)
			return error('write ${file.path}: ${err.msg().replace(tmp, file.path)}')
		}
		temps << tmp
	}

	mut backups := []string{cap: files.len}
	for file in files {
		if os.exists(file.path) {
			backup := '${file.path}.bak.${os.getpid()}.${time.now().unix_nano()}.${backups.len}'
			os.mv(file.path, backup) or {
				mut messages := restore_backups(files, backups)
				messages << 'backup ${file.path}: ${err.msg().replace(backup, file.path)}'
				remove_files(temps)
				return error(messages.join('; '))
			}
			backups << backup
		} else {
			backups << ''
		}
	}

	for i, file in files {
		os.mv(temps[i], file.path) or {
			mut messages := restore_backups(files, backups)
			messages << 'rename ${file.path}: ${err.msg().replace(temps[i], file.path)}'
			remove_files(temps[i..])
			return error(messages.join('; '))
		}
	}
	remove_files(backups)
}

fn restore_backups(files []OutputFile, backups []string) []string {
	mut messages := []string{}
	for i, backup in backups {
		if backup != '' {
			os.mv(backup, files[i].path) or {
				messages << 'restore ${files[i].path}: ${err.msg().replace(backup, files[i].path)}'
			}
		} else if os.exists(files[i].path) {
			// The target did not exist before this run; drop a partially
			// committed file so the failed transaction leaves no trace.
			os.rm(files[i].path) or {
				messages << 'remove ${files[i].path}: ${err.msg()}'
			}
		}
	}
	return messages
}

// cleanup_stale removes temp/backup files left by a crashed writer. Only files
// older than an hour are touched, so an active writer is never disturbed.
fn cleanup_stale(path string) {
	dir := os.dir(path)
	if dir == '' {
		return
	}
	base := os.base(path)
	names := os.ls(dir) or { return }
	now := time.now().unix()
	for name in names {
		if !is_own_temp_name(name, base) {
			continue
		}
		full := os.join_path(dir, name)
		st := os.stat(full) or { continue }
		if now - st.mtime > 3600 {
			os.rm(full) or {}
		}
	}
}

// is_own_temp_name reports whether name is a temp or backup file this module
// creates for base. The suffix is exactly `<pid>.<nano>` or
// `<pid>.<nano>.<index>`, so a user file that merely shares the prefix is never
// matched.
fn is_own_temp_name(name string, base string) bool {
	tmp_prefix := '${base}.tmp.'
	bak_prefix := '${base}.bak.'
	mut suffix := ''
	if name.starts_with(tmp_prefix) {
		suffix = name[tmp_prefix.len..]
	} else if name.starts_with(bak_prefix) {
		suffix = name[bak_prefix.len..]
	} else {
		return false
	}
	groups := suffix.split('.')
	if groups.len < 2 || groups.len > 3 {
		return false
	}
	for group in groups {
		if group == '' {
			return false
		}
		for c in group {
			if c < `0` || c > `9` {
				return false
			}
		}
	}
	return true
}

fn remove_files(paths []string) {
	for path in paths {
		if path != '' {
			os.rm(path) or {}
		}
	}
}
