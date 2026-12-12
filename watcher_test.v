module cssbundling

import os
import time

fn new_temp_case() !string {
	dir := os.join_path(os.temp_dir(), 'cssbundling_watcher_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	return dir
}

// touch_forward advances mtime by one second, so the watcher sees a change
// without the test sleeping for the filesystem timestamp granularity.
fn touch_forward(path string) ! {
	st := os.stat(path)!
	os.utime(path, st.atime, st.mtime + 1)!
}

fn test_watcher_revalidates_mtime_and_size() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!

	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	mut bundled := w.css('app')!
	assert bundled == '.a { color: red; }\n'

	os.write_file(os.join_path(dir, 'a.css'), '.a { color: blue; }\n')!
	touch_forward(os.join_path(dir, 'a.css'))!
	w.revalidate()
	bundled = w.css('app')!
	assert bundled == '.a { color: blue; }\n'
	rebuild_error := w.last_error('app')!
	assert rebuild_error == ''
	w.stop()
}

fn test_watcher_revalidates_a_permission_change() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'a.css')
	os.write_file(path, '.a {}\n')!
	st := os.stat(path)!
	stamp := file_stamp(path)
	// Toggle the owner write bit: mode must invalidate the stamp even when mtime,
	// size and the second-granularity ctime do not move. This is how fixing an
	// unreadable source is noticed.
	toggled := st.mode ^ u32(0o200)
	os.chmod(path, int(toggled))!
	changed := stamps_changed([stamp])
	os.chmod(path, int(st.mode))!
	assert changed, 'a permission change must invalidate the stamp'
}

fn test_watcher_picks_up_changes() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!

	mut w := start_watcher(WatcherOptions{
		interval: 20 * time.millisecond
		entries:  [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	defer { w.stop() }
	initial := w.css('app')!
	assert initial == '.a { color: red; }\n'

	os.write_file(os.join_path(dir, 'a.css'), '.a { color: green; }\n')!
	touch_forward(os.join_path(dir, 'a.css'))!
	mut updated := false
	for _ in 0 .. 100 {
		if w.css('app')! == '.a { color: green; }\n' {
			updated = true
			break
		}
		time.sleep(20 * time.millisecond)
	}
	assert updated, 'watcher did not pick up the change'
}

fn test_watcher_can_start_before_adding_entries() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!

	mut w := new_watcher(WatcherOptions{ interval: 20 * time.millisecond })!
	w.start()
	defer { w.stop() }
	w.add(WatcherEntry{
		name:  'app'
		entry: entry
		root:  dir
	})!
	initial := w.css('app')!
	assert initial == '.a { color: red; }\n'

	os.write_file(os.join_path(dir, 'a.css'), '.a { color: blue; }\n')!
	touch_forward(os.join_path(dir, 'a.css'))!
	mut updated := false
	for _ in 0 .. 100 {
		if w.css('app')! == '.a { color: blue; }\n' {
			updated = true
			break
		}
		time.sleep(20 * time.millisecond)
	}
	assert updated, 'watcher did not start after an entry was added'
}

fn test_watcher_recovers_from_a_missing_import() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	initial := w.css('app')!
	assert initial == '.a { color: red; }\n'

	os.write_file(entry, '@import "missing.css";\n')!
	touch_forward(entry)!
	w.revalidate()
	kept := w.css('app')!
	assert kept == '.a { color: red; }\n', 'the last good bundle must survive'
	broken := w.last_error('app')!
	assert broken != ''

	os.write_file(os.join_path(dir, 'missing.css'), '.m { color: green; }\n')!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	rebuilt := w.css('app')!
	assert rebuilt == '.m { color: green; }\n'
	w.stop()
}

fn test_watcher_recovers_from_a_cycle() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '@import "b.css";\n.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '@import "a.css";\n.b { color: blue; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	cycle_error := w.last_error('app')!
	assert cycle_error.contains('a.css -> b.css')

	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	touch_forward(os.join_path(dir, 'b.css'))!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	bundled := w.css('app')!
	assert bundled.contains('.b { color: blue; }')
	assert bundled.contains('.a { color: red; }')
	w.stop()
}

fn test_watcher_starts_with_a_broken_entry_and_recovers() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	error_report := os.join_path(os.temp_dir(), 'cssbundling_watcher_error_${os.getpid()}.txt')
	recovery_report := os.join_path(os.temp_dir(), 'cssbundling_watcher_recovery_${os.getpid()}.txt')
	os.rm(error_report) or {}
	os.rm(recovery_report) or {}
	defer {
		os.rm(error_report) or {}
		os.rm(recovery_report) or {}
	}

	out := os.join_path(dir, 'out.css')
	os.write_file(out, '.old { color: gray; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "missing.css";\n')!
	mut w := new_watcher(WatcherOptions{
		on_error:   record_watcher_error
		on_recover: record_watcher_recovery
		entries:    [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: out
			},
		]
	})!
	kept := w.css('app')!
	assert kept == '.old { color: gray; }\n', 'the previous output must be kept'
	broken := w.last_error('app')!
	assert broken.contains('missing.css')
	assert os.read_file(error_report)!.contains('missing.css')
	assert os.read_file(out)! == '.old { color: gray; }\n'

	os.write_file(os.join_path(dir, 'missing.css'), '.m { color: green; }\n')!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	rebuilt := w.css('app')!
	assert rebuilt == '.m { color: green; }\n'
	assert os.read_file(out)! == '.m { color: green; }\n'
	assert os.read_file(recovery_report)! == 'app'
	w.stop()
}

fn test_watcher_handles_multiple_entrypoints() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "b.css";\n')!
	out_a := os.join_path(dir, 'out_a.css')
	out_b := os.join_path(dir, 'out_b.css')

	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: out_a
			},
			WatcherEntry{
				name:   'b'
				entry:  entry_b
				root:   dir
				output: out_b
			},
		]
	})!
	names := w.names()
	assert names == ['a', 'b']
	mut bundled_a := w.css('a')!
	assert bundled_a == '.a { color: red; }\n'
	mut bundled_b := w.css('b')!
	assert bundled_b == '.b { color: blue; }\n'
	assert os.read_file(out_a)! == '.a { color: red; }\n'
	assert os.read_file(out_b)! == '.b { color: blue; }\n'

	os.write_file(os.join_path(dir, 'b.css'), '.b { color: green; }\n')!
	touch_forward(os.join_path(dir, 'b.css'))!
	w.revalidate()
	bundled_a = w.css('a')!
	assert bundled_a == '.a { color: red; }\n'
	bundled_b = w.css('b')!
	assert bundled_b == '.b { color: green; }\n'
	assert os.read_file(out_a)! == '.a { color: red; }\n'
	assert os.read_file(out_b)! == '.b { color: green; }\n'
	w.stop()
}

fn record_watcher_error(name string, message string) {
	path := os.join_path(os.temp_dir(), 'cssbundling_watcher_error_${os.getpid()}.txt')
	os.write_file(path, '${name}\n${message}') or {}
}

fn record_watcher_recovery(name string) {
	path := os.join_path(os.temp_dir(), 'cssbundling_watcher_recovery_${os.getpid()}.txt')
	os.write_file(path, name) or {}
}

fn test_watcher_reports_errors_and_recovery() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	error_report := os.join_path(os.temp_dir(), 'cssbundling_watcher_error_${os.getpid()}.txt')
	recovery_report := os.join_path(os.temp_dir(), 'cssbundling_watcher_recovery_${os.getpid()}.txt')
	os.rm(error_report) or {}
	os.rm(recovery_report) or {}
	defer {
		os.rm(error_report) or {}
		os.rm(recovery_report) or {}
	}

	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		on_error:   record_watcher_error
		on_recover: record_watcher_recovery
		entries:    [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	healthy := w.last_error('app')!
	assert healthy == ''

	os.write_file(entry, '@import "missing.css";\n')!
	touch_forward(entry)!
	w.revalidate()
	broken := w.last_error('app')!
	assert broken.contains('missing.css')
	assert os.read_file(error_report)!.contains('missing.css')

	os.write_file(os.join_path(dir, 'missing.css'), '.m { color: green; }\n')!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	assert os.read_file(recovery_report)! == 'app'
	w.stop()
}

fn test_watcher_error_includes_location() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!

	os.write_file(entry, '@import "a.css"\n')!
	touch_forward(entry)!
	w.revalidate()
	location := w.last_error('app')!
	assert location.contains(entry)
	assert location.contains(':1:')
	w.stop()
}

fn test_watcher_retries_a_failed_output_write() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	sub := os.join_path(dir, 'sub')
	out := os.join_path(sub, 'out.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: out
			},
		]
	})!
	assert os.read_file(out)! == '.a { color: red; }\n'

	// Replace the output directory with a regular file, so the next write fails.
	os.rmdir_all(sub)!
	os.write_file(sub, 'blocked')!
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: blue; }\n')!
	touch_forward(os.join_path(dir, 'a.css'))!
	w.revalidate()
	write_error := w.last_error('app')!
	assert write_error != ''
	rebuilt := w.css('app')!
	assert rebuilt == '.a { color: blue; }\n'

	// Repair the directory: the dirty entry must retry without a source change.
	os.rm(sub)!
	os.mkdir_all(sub)!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	assert os.read_file(out)! == '.a { color: blue; }\n'
	w.stop()
}

fn test_watcher_rejects_the_entry_as_output() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '.a {}\n')!
	new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: entry
			},
		]
	}) or {
		assert err.msg().contains('output must differ from entry')
		return
	}
	assert false, 'watcher must not overwrite its entrypoint'
}

fn test_watcher_rejects_a_source_as_output() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	source := os.join_path(dir, 'a.css')
	os.write_file(source, '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: source
			},
		]
	})!
	refusal := w.last_error('app')!
	assert refusal.contains('output would overwrite a source file')
	assert os.read_file(source)! == '.a { color: red; }\n'
}

fn test_watcher_rejects_reading_another_entry_output() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "b.css";\n')!
	out_a := os.join_path(dir, 'out_a.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: out_a
			},
			WatcherEntry{
				name:  'b'
				entry: entry_b
				root:  dir
			},
		]
	})!
	assert os.read_file(out_a)! == '.a { color: red; }\n'

	os.write_file(entry_b, '@import "out_a.css";\n')!
	touch_forward(entry_b)!
	w.revalidate()
	refusal := w.last_error('b')!
	assert refusal.contains('another entry output')
	mut bundled := w.css('b')!
	assert bundled == '.b { color: blue; }\n'

	os.write_file(entry_b, '@import "b.css";\n')!
	touch_forward(entry_b)!
	w.revalidate()
	recovered := w.last_error('b')!
	assert recovered == ''
	bundled = w.css('b')!
	assert bundled == '.b { color: blue; }\n'
	w.stop()
}

fn test_watcher_rejects_an_output_that_another_entry_imports() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "out_a.css";\n')!
	out_a := os.join_path(dir, 'out_a.css')
	new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: out_a
			},
			WatcherEntry{
				name:  'b'
				entry: entry_b
				root:  dir
			},
		]
	}) or {
		assert err.msg().contains('imported')
		assert !os.exists(out_a)
		return
	}
	assert false, 'watcher must not write an output that another entry imports'
}

fn test_watcher_rejects_duplicate_outputs() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "b.css";\n')!
	out := os.join_path(dir, 'out.css')
	new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: out
			},
			WatcherEntry{
				name:   'b'
				entry:  entry_b
				root:   dir
				output: out
			},
		]
	}) or {
		assert err.msg().contains('already used')
		return
	}
	assert false, 'watcher must reject duplicate outputs'
}

fn test_watcher_rejects_an_output_that_is_another_entry() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "b.css";\n')!
	new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: entry_b
			},
			WatcherEntry{
				name:  'b'
				entry: entry_b
				root:  dir
			},
		]
	}) or {
		assert err.msg().contains('would overwrite entry')
		return
	}
	assert false, 'watcher must reject an output that is another entry'
}

fn test_watcher_rejects_an_output_that_is_another_source() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	os.write_file(os.join_path(dir, 'b.css'), '.b { color: blue; }\n')!
	entry_a := os.join_path(dir, 'a_in.css')
	entry_b := os.join_path(dir, 'b_in.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	os.write_file(entry_b, '@import "b.css";\n')!
	new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: os.join_path(dir, 'b.css')
			},
			WatcherEntry{
				name:  'b'
				entry: entry_b
				root:  dir
			},
		]
	}) or {
		assert err.msg().contains('another entry')
		assert os.read_file(os.join_path(dir, 'b.css'))! == '.b { color: blue; }\n'
		return
	}
	assert false, 'watcher must not overwrite another entry source'
}

fn test_watcher_detects_an_output_that_becomes_a_source() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	out := os.join_path(dir, 'out.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: out
			},
		]
	})!
	assert os.read_file(out)! == '.a { color: red; }\n'

	os.write_file(entry, '@import "a.css";\n@import "out.css";\n')!
	touch_forward(entry)!
	w.revalidate()
	refusal := w.last_error('app')!
	assert refusal.contains('overwrite a source file')
	assert os.read_file(out)! == '.a { color: red; }\n'

	os.write_file(entry, '@import "a.css";\n')!
	touch_forward(entry)!
	w.revalidate()
	recovered := w.last_error('app')!
	assert recovered == ''
	assert os.read_file(out)! == '.a { color: red; }\n'
	w.stop()
}

fn test_watcher_lists_the_tracked_files() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	files := w.files('app')!
	assert files.len == 2, 'a source and its import must be tracked: ${files}'
	assert files[0].ends_with('in.css')
	assert files[1].ends_with('a.css')
	assert os.is_abs_path(files[0]), 'tracked paths must be absolute: ${files[0]}'
	w.files('missing') or {
		assert err.msg().contains('unknown watcher entry')
		w.stop()
		return
	}
	assert false, 'an unknown entry must be an error'
}

fn test_watcher_rebuilds_one_entry_on_demand() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'app'
				entry: entry
				root:  dir
			},
		]
	})!
	// The stamps do not move, so only an explicit rebuild can see the change.
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: blue; }\n')!
	error_text_after := w.rebuild('app')!
	assert error_text_after == ''
	css_after := w.css('app')!
	assert css_after == '.a { color: blue; }\n'

	os.write_file(os.join_path(dir, 'a.css'), '@import "missing.css";\n')!
	broken := w.rebuild('app')!
	assert broken != '', 'a broken rebuild must report its error text'
	css_kept := w.css('app')!
	assert css_kept == '.a { color: blue; }\n', 'the last good bundle must survive'
	w.rebuild('missing') or {
		assert err.msg().contains('unknown watcher entry')
		w.stop()
		return
	}
	assert false, 'rebuilding an unknown entry must be an error'
}

fn test_watcher_removes_an_entry() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	out := os.join_path(dir, 'out.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: out
			},
		]
	})!
	names := w.names()
	assert names == ['app']
	w.remove('app')!
	names_after := w.names()
	assert names_after == []string{}

	mut read_error := ''
	w.css('app') or { read_error = err.msg() }
	assert read_error.contains('unknown watcher entry'), 'a removed entry must not be readable'

	mut second_remove := ''
	w.remove('app') or { second_remove = err.msg() }
	assert second_remove.contains('unknown watcher entry'), 'removing twice must fail'

	// A removed entry is no longer polled: its output must stay untouched.
	os.write_file(os.join_path(dir, 'a.css'), '.a { color: blue; }\n')!
	touch_forward(os.join_path(dir, 'a.css'))!
	w.revalidate()
	assert os.read_file(out)! == '.a { color: red; }\n', 'a removed entry must not be rebuilt'
	w.stop()
}

fn test_watcher_keeps_a_pending_write_after_a_bundle_error() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	src := os.join_path(dir, 'a.css')
	os.write_file(src, '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	sub := os.join_path(dir, 'sub')
	out := os.join_path(sub, 'out.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  entry
				root:   dir
				output: out
			},
		]
	})!
	defer { w.stop() }

	// Block the output directory, then rebuild: the bundle is cached, the write
	// fails and is scheduled for a retry.
	os.rmdir_all(sub)!
	os.write_file(sub, 'blocked')!
	os.write_file(src, '.a { color: blue; }\n')!
	touch_forward(src)!
	w.revalidate()
	write_error := w.last_error('app')!
	assert write_error != ''
	stored_write_error := w.write_error('app')!
	assert stored_write_error == write_error, 'a failed write must be visible as a write error'
	css_after_write_error := w.css('app')!
	assert css_after_write_error == '.a { color: blue; }\n'

	// A later bundle error must not drop the pending write.
	os.write_file(src, '@import "nope.css";\n/* pad */\n')!
	touch_forward(src)!
	w.revalidate()
	bundle_error := w.last_error('app')!
	assert bundle_error.contains('nope.css')
	pending_write_error := w.write_error('app')!
	assert pending_write_error != '', 'a bundle error must not drop the pending write error'

	// Repair the filesystem only; the pending write must still be retried.
	os.rm(sub)!
	os.mkdir_all(sub)!
	w.revalidate()
	assert os.read_file(out)! == '.a { color: blue; }\n', 'the pending write must survive a bundle error'
	kept_error := w.last_error('app')!
	assert kept_error.contains('nope.css'), 'a successful write retry must not clear a bundle error'
	cleared_write_error := w.write_error('app')!
	assert cleared_write_error == '', 'a successful write retry must clear the write error'
}

fn test_watcher_has_bundle_distinguishes_unbuilt_from_empty() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	empty := os.join_path(dir, 'empty.css')
	os.write_file(empty, '')!
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:  'empty'
				entry: empty
			},
		]
	})!
	defer { w.stop() }
	has_empty := w.has_bundle('empty')!
	assert has_empty, 'an empty stylesheet is a bundle'
	empty_css := w.css('empty')!
	assert empty_css == ''
	empty_error := w.last_error('empty')!
	assert empty_error == ''

	broken := os.join_path(dir, 'broken.css')
	os.write_file(broken, '@import "nope.css";\n')!
	w.add(WatcherEntry{
		name:  'broken'
		entry: broken
	})!
	has_broken := w.has_bundle('broken')!
	assert !has_broken, 'a broken first build must not look built'
	broken_css := w.css('broken')!
	assert broken_css == ''
	broken_error := w.last_error('broken')!
	assert broken_error != ''
}

fn test_watcher_resolves_entry_and_output_paths() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '.a {}\n')!
	// A path with .. resolves lexically, so the watcher must not depend on the
	// process working directory or on sub/ existing.
	aliased := os.join_path(dir, 'sub', '..', 'in.css')
	out := os.join_path(dir, 'out', '..', 'out.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'app'
				entry:  aliased
				output: out
			},
		]
	})!
	defer { w.stop() }
	stored_entry := w.entry('app')!
	stored_output := w.output('app')!
	assert stored_entry == os.real_path(entry)
	expected_output := os.join_path(os.real_path(dir), 'out.css')
	assert stored_output == expected_output
	assert os.is_file(expected_output), 'the output must be written at the resolved path'
}

fn test_watcher_add_validates_a_failed_entry_against_existing_sources() ! {
	dir := new_temp_case()!
	defer { os.rmdir_all(dir) or {} }
	source := os.join_path(dir, 'a.css')
	os.write_file(source, '.a { color: red; }\n')!
	entry_a := os.join_path(dir, 'in_a.css')
	os.write_file(entry_a, '@import "a.css";\n')!
	out_a := os.join_path(dir, 'out_a.css')
	mut w := new_watcher(WatcherOptions{
		entries: [
			WatcherEntry{
				name:   'a'
				entry:  entry_a
				root:   dir
				output: out_a
			},
		]
	})!
	defer { w.stop() }

	// The new entry cannot build, but its output still must not target a source
	// of the existing entry.
	entry_b := os.join_path(dir, 'in_b.css')
	os.write_file(entry_b, '@import "missing.css";\n')!
	w.add(WatcherEntry{
		name:   'b'
		entry:  entry_b
		root:   dir
		output: source
	}) or {
		assert err.msg().contains('would overwrite a source file of another entry'), 'unexpected error: ${err.msg()}'
		return
	}
	assert false, 'add() must validate a failed entry against existing sources'
}
