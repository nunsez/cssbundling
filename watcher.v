module cssbundling

import crypto.sha256
import os
import sync
import time

// WatcherErrorFn receives rebuild errors. It is called only when the error text
// changes, not on every retry, and outside the watcher locks. Rebuild errors run
// on the watcher thread; an initial build error runs on the caller of
// new_watcher()/add(). A callback on the watcher thread must not call stop().
pub type WatcherErrorFn = fn (name string, message string)

// WatcherRecoverFn is called when an entrypoint goes from an error back to a
// successful rebuild. It runs on the thread that rebuilt the entry (the watcher
// thread or a caller of revalidate()), so it must not call stop() there.
pub type WatcherRecoverFn = fn (name string)

fn default_watcher_error(name string, message string) {
	eprintln('[cssbundling] ${name}: ${message}')
}

fn default_watcher_recovery(name string) {
	eprintln('[cssbundling] ${name}: recovered')
}

// WatcherEntry describes one entrypoint watched by Watcher.
@[params]
pub struct WatcherEntry {
pub:
	// name is the cache key. It defaults to entry.
	name   string
	entry  string
	root   string
	output string
}

// WatcherOptions configures the dev watcher and the entrypoints it watches.
@[params]
pub struct WatcherOptions {
pub:
	// interval is the poll period. Zero means 250 ms.
	interval time.Duration
	entries  []WatcherEntry
	// on_error overrides the default stderr logger.
	on_error ?WatcherErrorFn
	// on_recover overrides the default stderr logger.
	on_recover ?WatcherRecoverFn
}

// FileStamp is the revalidation key of one source file. mtime and ctime are in
// seconds, like os.stat exposes them; size covers same-second edits of a
// different length, and mode catches a permission change (such as a fix on an
// unreadable source) without depending on the clock.
struct FileStamp {
	path  string
	mtime i64
	size  u64
	mode  u32
	ctime i64
}

// ErrorChange is a deferred on_error/on_recover notification.
struct ErrorChange {
	name     string
	previous string
	current  string
}

// WatcherEntryState is the cache of one entrypoint.
struct WatcherEntryState {
	entry    string
	root     string
	output   string
	css      string
	revision string
	files    []FileStamp
mut:
	last_error  string
	write_error string
	dirty       bool
	retry_delay time.Duration
	retry_at    i64
}

// EntryView is one entrypoint as the conflict check sees it: its paths and the
// sources it reads, plus whether its last build succeeded, which tells an
// existing source apart from an import target that does not exist yet.
struct EntryView {
	name    string
	entry   string
	output  string
	sources []string
	healthy bool
}

// entry_conflict returns the first configuration conflict of candidate with the
// entries in set, or an empty string. candidate_index is the index of candidate
// in set, or -1 when it is not part of it. A self-conflict (an output equal to
// the candidate's own entry) is checked here; a self-source conflict is the
// caller's, because it is a build result, not a configuration conflict.
fn entry_conflict(set []EntryView, candidate EntryView, candidate_index int) string {
	if candidate.entry == '' {
		return 'watcher entry path is empty'
	}
	if candidate.output != '' && same_path(candidate.entry, candidate.output) {
		return 'watcher output must differ from entry "${candidate.entry}"'
	}
	for j, other in set {
		if j == candidate_index {
			continue
		}
		if other.name == candidate.name {
			return 'watcher entry "${candidate.name}" already exists'
		}
		if candidate.output != '' && other.output != '' && same_path(other.output, candidate.output) {
			return 'watcher output "${candidate.output}" is already used by "${other.name}"'
		}
		if candidate.output != '' && same_path(other.entry, candidate.output) {
			return 'watcher output "${candidate.output}" would overwrite entry "${other.name}"'
		}
		if other.output != '' && same_path(candidate.entry, other.output) {
			return 'watcher entry "${candidate.name}" would be overwritten by output of "${other.name}"'
		}
		if candidate.output != '' {
			for source in other.sources {
				if same_path(source, candidate.output) {
					if other.healthy {
						return 'watcher output "${candidate.output}" would overwrite a source file of another entry'
					}
					return 'watcher output "${candidate.output}" would be imported by an entry'
				}
			}
		}
		if other.output != '' {
			for source in candidate.sources {
				if same_path(source, other.output) {
					return 'watcher entry "${candidate.name}" reads another entry output'
				}
			}
		}
	}
	return ''
}

// Watcher keeps the last good bundle of every entrypoint in memory and
// rebuilds it from one background watcher when a source file changes.
pub struct Watcher {
mut:
	interval      time.Duration
	mutex         sync.RwMutex
	rebuild_mutex sync.Mutex
	entries       map[string]WatcherEntryState
	on_error      ?WatcherErrorFn
	on_recover    ?WatcherRecoverFn
	running       bool
	stopping      bool
	wg            sync.WaitGroup
}

// new_watcher builds every entry synchronously, without starting the
// watcher. Tests and short-lived tools use it; servers use start_watcher.
pub fn new_watcher(opts WatcherOptions) !&Watcher {
	validate_watcher_entries(opts.entries)!
	mut states := validate_watcher_sources(opts.entries)!
	mut w := &Watcher{
		interval:   if opts.interval > 0 { opts.interval } else { 250 * time.millisecond }
		entries:    map[string]WatcherEntryState{}
		on_error:   opts.on_error
		on_recover: opts.on_recover
	}
	for i, entry in opts.entries {
		w.add_built(entry, mut states[i])!
	}
	return w
}

// start_watcher builds every entry and starts the polling watcher thread.
pub fn start_watcher(opts WatcherOptions) !&Watcher {
	mut w := new_watcher(opts)!
	w.start()
	return w
}

// add builds one entrypoint and adds it to the cache. It returns the cache key.
// Bundle and write errors are stored in the entry state (and reported through
// on_error), so the watcher can recover when the source changes. Invalid
// configuration (empty path, output equal to entry, duplicate name or output,
// output that is another entry or another entry's source/import target) is an
// error.
pub fn (mut w Watcher) add(opts WatcherEntry) !string {
	return w.add_built(opts, mut build_initial_state(opts))
}

// add_built stores an entry whose initial build already ran. new_watcher passes
// the states produced by validate_watcher_sources(), so every entrypoint is
// bundled once instead of twice.
fn (mut w Watcher) add_built(opts WatcherEntry, mut state WatcherEntryState) !string {
	name := watcher_name(opts)
	w.rebuild_mutex.lock()
	candidate := EntryView{
		name:    name
		entry:   opts.entry
		output:  state.output
		sources: state.files.map(it.path)
		healthy: state.last_error == ''
	}
	message := entry_conflict(w.entry_views(''), candidate, -1)
	if message != '' {
		w.rebuild_mutex.unlock()
		return error(message)
	}
	if state.output != '' && state.last_error == '' {
		write_atomic(state.output, state.css) or {
			state.last_error = error_text(err)
			state.write_error = state.last_error
			state.dirty = true
		}
	}
	w.mutex.lock()
	w.entries[name] = state
	w.mutex.unlock()
	w.rebuild_mutex.unlock()

	if state.last_error != '' {
		w.notify_error_change(name, '', state.last_error)
	}
	return name
}

// start launches the watcher thread once. Entries may be added before or after;
// a call made while stop() is in progress is ignored.
pub fn (mut w Watcher) start() {
	w.mutex.lock()
	if w.running || w.stopping {
		w.mutex.unlock()
		return
	}
	w.running = true
	w.wg.add(1)
	w.mutex.unlock()
	spawn watch_loop(mut w)
}

// remove drops an entrypoint from the cache. It stops watching and writing for
// it and leaves its output file as it is; an unknown name is an error.
pub fn (mut w Watcher) remove(name string) ! {
	w.rebuild_mutex.lock()
	defer { w.rebuild_mutex.unlock() }
	w.mutex.lock()
	defer { w.mutex.unlock() }
	if name !in w.entries {
		return error('unknown watcher entry "${name}"')
	}
	w.entries.delete(name)
}

// css returns the last good bundle for name. It never touches the filesystem.
pub fn (mut w Watcher) css(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.css
}

// revision returns a content hash of the cached bundle of name, for cache
// busting. It changes only when the bundle changes; an empty revision means no
// bundle is available yet, which is what has_bundle() reports.
pub fn (mut w Watcher) revision(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.revision
}

// last_error returns the most recent rebuild error of name, or an empty string.
// It covers both a bundle failure and a failed output write; use write_error to
// tell them apart.
pub fn (mut w Watcher) last_error(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.last_error
}

// write_error returns the pending output write error of name, or an empty
// string. A non-empty value means css() is ahead of the output file and the
// write is being retried; a bundle failure leaves it empty.
pub fn (mut w Watcher) write_error(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.write_error
}

// has_bundle reports whether name has a bundle that can be served. It is false
// only until the first successful build (or a recovered last-good output); an
// empty stylesheet is a bundle, so check has_bundle instead of css() == ''.
pub fn (mut w Watcher) has_bundle(name string) !bool {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.revision != ''
}

// files returns the absolute paths that entry name tracks, in read order. A fix
// in any of them triggers a rebuild; an unknown name is an error.
pub fn (mut w Watcher) files(name string) ![]string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.files.map(it.path)
}

// entry returns the absolute path of the entrypoint of name. The watcher
// resolves it once, so a later chdir does not change what it reads.
pub fn (mut w Watcher) entry(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.entry
}

// output returns the absolute output path of name, or an empty string when the
// entry has no output. It is resolved once, like entry().
pub fn (mut w Watcher) output(name string) !string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	state := w.entries[name] or { return error('unknown watcher entry "${name}"') }
	return state.output
}

// rebuild rebuilds one entrypoint now, whatever its file stamps say, and returns
// its current error text. It is the single-entry counterpart of revalidate().
pub fn (mut w Watcher) rebuild(name string) !string {
	w.rebuild_mutex.lock()
	w.mutex.rlock()
	state := w.entries[name] or {
		w.mutex.runlock()
		w.rebuild_mutex.unlock()
		return error('unknown watcher entry "${name}"')
	}
	w.mutex.runlock()
	change := w.rebuild_entry(name, state)
	w.rebuild_mutex.unlock()
	w.notify_error_change(change.name, change.previous, change.current)
	return change.current
}

// names returns the sorted cache keys.
pub fn (mut w Watcher) names() []string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	if w.entries.len == 0 {
		return []string{}
	}
	mut names := w.entries.keys()
	names.sort()
	return names
}

// stop asks the watcher to exit and waits for it.
pub fn (mut w Watcher) stop() {
	w.mutex.lock()
	if w.stopping {
		w.mutex.unlock()
		w.wg.wait()
		return
	}
	if !w.running {
		w.mutex.unlock()
		return
	}
	w.running = false
	w.stopping = true
	w.mutex.unlock()
	w.wg.wait()
	w.mutex.lock()
	w.stopping = false
	w.mutex.unlock()
}

// revalidate rebuilds every entry whose tracked files changed. It is public so
// tests and tools can drive the cache synchronously.
pub fn (mut w Watcher) revalidate() {
	w.rebuild_mutex.lock()
	notifications := w.revalidate_locked()
	w.rebuild_mutex.unlock()
	for notification in notifications {
		w.notify_error_change(notification.name, notification.previous, notification.current)
	}
}

fn (mut w Watcher) revalidate_locked() []ErrorChange {
	w.mutex.rlock()
	if w.entries.len == 0 {
		w.mutex.runlock()
		return []ErrorChange{}
	}
	entries := w.entries.clone()
	w.mutex.runlock()

	mut notifications := []ErrorChange{}
	for name, state in entries {
		changed := stamps_changed(state.files)
		if changed {
			notifications << w.rebuild_entry(name, state)
		} else if state.dirty && (state.retry_at == 0 || time.now().unix_milli() >= state.retry_at) {
			notifications << w.retry_write(name, state)
		}
	}
	return notifications
}

fn watcher_name(opts WatcherEntry) string {
	return if opts.name == '' { opts.entry } else { opts.name }
}

fn validate_watcher_entries(entries []WatcherEntry) ! {
	views := watcher_entry_views(entries)
	for i, view in views {
		message := entry_conflict(views, view, i)
		if message != '' {
			return error(message)
		}
	}
}

// watcher_entry_views turns the configured entries into conflict views before
// any of them is built, so the views carry no sources yet.
fn watcher_entry_views(entries []WatcherEntry) []EntryView {
	mut views := []EntryView{cap: entries.len}
	for entry in entries {
		views << EntryView{
			name:    watcher_name(entry)
			entry:   entry.entry
			output:  entry.output
			healthy: true
		}
	}
	return views
}

// validate_watcher_sources builds every entrypoint once and checks the output
// set against the sources of every other entry. It returns the built states, so
// new_watcher does not bundle the same tree a second time.
fn validate_watcher_sources(entries []WatcherEntry) ![]WatcherEntryState {
	mut states := []WatcherEntryState{cap: entries.len}
	for entry in entries {
		states << build_initial_state(entry)
	}
	views := watcher_state_views(entries, states)
	for i, view in views {
		message := entry_conflict(views, view, i)
		if message != '' {
			return error(message)
		}
	}
	return states
}

// watcher_state_views turns the built states into conflict views. healthy marks
// an entry whose build succeeded, so its sources are existing files rather than
// import targets that do not exist yet.
fn watcher_state_views(entries []WatcherEntry, states []WatcherEntryState) []EntryView {
	mut views := []EntryView{cap: entries.len}
	for i, entry in entries {
		state := states[i]
		views << EntryView{
			name:    watcher_name(entry)
			entry:   state.entry
			output:  state.output
			sources: state.files.map(it.path)
			healthy: state.last_error == ''
		}
	}
	return views
}

// entry_views returns the current entries as conflict views, skipping exclude.
fn (mut w Watcher) entry_views(exclude string) []EntryView {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	mut views := []EntryView{cap: w.entries.len}
	for name, state in w.entries {
		if name == exclude {
			continue
		}
		views << EntryView{
			name:    name
			entry:   state.entry
			output:  state.output
			sources: state.files.map(it.path)
			healthy: state.last_error == ''
		}
	}
	return views
}

fn (mut w Watcher) other_entry_files(name string) []string {
	w.mutex.rlock()
	defer { w.mutex.runlock() }
	mut files := []string{}
	for other_name, other in w.entries {
		if other_name == name {
			continue
		}
		files << other.entry
		for file in other.files {
			files << file.path
		}
	}
	return files
}

// entry_state builds one cache entry. Every constructor goes through it, so a
// new field is added in one place instead of every recovery path.
fn entry_state(entry string, root string, output string, css string, revision string, files []FileStamp, last_error string, write_error string, dirty bool, retry_delay time.Duration, retry_at i64) WatcherEntryState {
	return WatcherEntryState{
		entry:       entry
		root:        root
		output:      output
		css:         css
		revision:    revision
		files:       files
		last_error:  last_error
		write_error: write_error
		dirty:       dirty
		retry_delay: retry_delay
		retry_at:    retry_at
	}
}

// canonical_entry resolves the paths a watcher stores, so a rebuild does not
// depend on the process working directory. An empty path stays empty: it is a
// configuration error, not a path relative to the current directory.
fn canonical_entry(path string) string {
	if path == '' {
		return ''
	}
	return canonical_path(path)
}

fn build_initial_state(opts WatcherEntry) WatcherEntryState {
	entry := canonical_entry(opts.entry)
	root := canonical_entry(opts.root)
	output := canonical_entry(opts.output)
	out := bundle(entry, root: root) or {
		last_good := if output != '' { os.read_file(output) or { '' } } else { '' }
		return entry_state(entry, root, output, last_good, if last_good != '' {
			sha256.hexhash(last_good)
		} else {
			''
		}, refresh_stamps([file_stamp(entry)], err), error_text(err), '', false, 0, 0)
	}
	if output != '' && output_conflicts(out.files, output) {
		return entry_state(entry, root, output, out.css, sha256.hexhash(out.css), out.files.map(file_stamp(it)), 'output would overwrite a source file: ${output}',
			'', false, 0, 0)
	}
	return entry_state(entry, root, output, out.css, sha256.hexhash(out.css), out.files.map(file_stamp(it)), '', '', false, 0, 0)
}

fn (mut w Watcher) rebuild_entry(name string, snapshot WatcherEntryState) ErrorChange {
	out := bundle(snapshot.entry, root: snapshot.root) or {
		message := error_text(err)
		previous := w.store_error(name, snapshot, message, refresh_stamps(snapshot.files, err))
		return ErrorChange{
			name:     name
			previous: previous
			current:  message
		}
	}
	if snapshot.output != '' && output_conflicts(out.files, snapshot.output) {
		message := 'output would overwrite a source file: ${snapshot.output}'
		previous := w.store_error(name, snapshot, message, out.files.map(file_stamp(it)))
		return ErrorChange{
			name:     name
			previous: previous
			current:  message
		}
	}
	candidate := EntryView{
		name:    name
		entry:   snapshot.entry
		output:  snapshot.output
		sources: out.files
		healthy: true
	}
	message := entry_conflict(w.entry_views(name), candidate, -1)
	if message != '' {
		mut stamps := out.files.map(file_stamp(it))
		for file in w.other_entry_files(name) {
			stamps << file_stamp(file)
		}
		previous := w.store_error(name, snapshot, message, stamps)
		return ErrorChange{
			name:     name
			previous: previous
			current:  message
		}
	}

	mut write_error := ''
	mut dirty := false
	if snapshot.output != '' {
		write_atomic(snapshot.output, out.css) or {
			write_error = error_text(err)
			dirty = true
		}
	}

	mut previous := ''
	w.mutex.lock()
	if current := w.entries[name] {
		if current.entry == snapshot.entry {
			previous = current.last_error
			w.entries[name] = entry_state(snapshot.entry, snapshot.root, snapshot.output, out.css, sha256.hexhash(out.css), out.files.map(file_stamp(it)), write_error,
				write_error, dirty, 0, 0)
		}
	}
	w.mutex.unlock()
	return ErrorChange{
		name:     name
		previous: previous
		current:  write_error
	}
}

fn (mut w Watcher) store_error(name string, snapshot WatcherEntryState, message string, files []FileStamp) string {
	mut previous := ''
	w.mutex.lock()
	if current := w.entries[name] {
		if current.entry == snapshot.entry {
			previous = current.last_error
			w.entries[name] = entry_state(snapshot.entry, snapshot.root, snapshot.output, current.css, current.revision, files, message, current.write_error,
				current.dirty, current.retry_delay, current.retry_at)
		}
	}
	w.mutex.unlock()
	return previous
}

fn (mut w Watcher) retry_write(name string, snapshot WatcherEntryState) ErrorChange {
	mut write_error := ''
	if snapshot.output != '' {
		write_atomic(snapshot.output, snapshot.css) or {
			write_error = error_text(err)
		}
	}

	mut delay := time.Duration(0)
	mut retry_at := i64(0)
	if write_error != '' {
		delay = if snapshot.retry_delay == 0 { w.interval } else { snapshot.retry_delay * 2 }
		if delay > 30 * time.second {
			delay = 30 * time.second
		}
		retry_at = time.now().unix_milli() + delay.milliseconds()
	}

	mut previous := ''
	mut next_last := write_error
	w.mutex.lock()
	if current := w.entries[name] {
		if current.entry == snapshot.entry {
			previous = current.last_error
			// A write retry clears only a write error. A bundle error stays
			// until the bundle itself recovers.
			next_last = if current.last_error == current.write_error {
				write_error
			} else {
				current.last_error
			}
			w.entries[name] = entry_state(current.entry, current.root, current.output, current.css, current.revision, current.files, next_last, write_error,
				write_error != '', delay, retry_at)
		}
	}
	w.mutex.unlock()
	return ErrorChange{
		name:     name
		previous: previous
		current:  next_last
	}
}

fn (w &Watcher) notify_error_change(name string, previous string, current string) {
	if current == previous {
		return
	}
	if current == '' {
		if callback := w.on_recover {
			callback(name)
		} else {
			default_watcher_recovery(name)
		}
		return
	}
	if callback := w.on_error {
		callback(name, current)
	} else {
		default_watcher_error(name, current)
	}
}

fn error_text(err IError) string {
	if err is BundleError {
		return err.describe()
	}
	return err.msg()
}

fn refresh_stamps(files []FileStamp, err IError) []FileStamp {
	mut next := []FileStamp{cap: files.len + 1}
	mut known := map[string]bool{}
	for stamp in files {
		next << file_stamp(stamp.path)
		known[stamp.path] = true
	}
	if err is BundleError {
		for path in err.files {
			if path != '' && !known[path] {
				next << file_stamp(path)
				known[path] = true
			}
		}
		if err.file != '' && !known[err.file] {
			next << file_stamp(err.file)
		}
	}
	return next
}

fn watch_loop(mut w Watcher) {
	defer { w.wg.done() }
	for {
		w.mutex.lock()
		running := w.running
		interval := w.interval
		w.mutex.unlock()
		if !running {
			return
		}
		w.revalidate()
		w.mutex.lock()
		still_running := w.running
		w.mutex.unlock()
		if !still_running {
			return
		}
		time.sleep(interval)
	}
}

fn file_stamp(path string) FileStamp {
	st := os.stat(path) or {
		return FileStamp{
			path:  path
			mtime: 0
			size:  0
			mode:  0
			ctime: 0
		}
	}
	return FileStamp{
		path:  path
		mtime: st.mtime
		size:  st.size
		mode:  st.mode
		ctime: st.ctime
	}
}

fn stamps_changed(stamps []FileStamp) bool {
	for stamp in stamps {
		now := file_stamp(stamp.path)
		if now.mtime != stamp.mtime || now.size != stamp.size || now.mode != stamp.mode
			|| now.ctime != stamp.ctime {
			return true
		}
	}
	return false
}
