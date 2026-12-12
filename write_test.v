module cssbundling

import os
import time

fn new_output_case() !string {
	dir := os.join_path(os.temp_dir(), 'cssbundling_output_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	return dir
}

fn test_write_atomic_many_writes_all_files() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	a := os.join_path(dir, 'a.css')
	b := os.join_path(dir, 'sub', 'b.css')
	write_atomic_many([
		OutputFile{
			path:    a
			content: '.a {}\n'
		},
		OutputFile{
			path:    b
			content: '.b {}\n'
		},
	])!
	assert os.read_file(a)! == '.a {}\n'
	assert os.read_file(b)! == '.b {}\n'
}

fn test_write_atomic_many_rejects_duplicate_paths() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'a.css')
	write_atomic_many([
		OutputFile{
			path:    path
			content: 'a'
		},
		OutputFile{
			path:    path
			content: 'b'
		},
	]) or {
		assert err.msg().contains('duplicate output path')
		return
	}
	assert false, 'duplicate paths must be rejected'
}

fn test_write_atomic_many_rejects_a_directory_target() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	target := os.join_path(dir, 'out.css')
	os.mkdir_all(target)!
	write_atomic_many([
		OutputFile{
			path:    target
			content: 'a'
		},
	]) or {
		assert err.msg().contains('output path is a directory')
		return
	}
	assert false, 'directory targets must be rejected'
}

fn test_write_atomic_many_cleans_stale_temp_files() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	out := os.join_path(dir, 'out.css')
	stale := '${out}.tmp.999.1'
	os.write_file(stale, 'old')!
	st := os.stat(stale)!
	os.utime(stale, st.atime, st.mtime - 7200)!

	write_atomic_many([
		OutputFile{
			path:    out
			content: 'new\n'
		},
	])!
	assert !os.exists(stale)
	assert os.read_file(out)! == 'new\n'
}

fn test_write_atomic_many_rejects_an_empty_path() ! {
	write_atomic_many([
		OutputFile{
			path:    ''
			content: 'a'
		},
	]) or {
		assert err.msg().contains('empty output path')
		return
	}
	assert false, 'empty paths must be rejected'
}

fn test_write_atomic_many_rejects_normalized_duplicates() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'a.css')
	same := os.join_path(dir, 'sub', '..', 'a.css')
	write_atomic_many([
		OutputFile{
			path:    path
			content: 'a'
		},
		OutputFile{
			path:    same
			content: 'b'
		},
	]) or {
		assert err.msg().contains('duplicate output path')
		return
	}
	assert false, 'normalized duplicate paths must be rejected'
}

fn test_write_atomic_errors_are_stable() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	sub := os.join_path(dir, 'sub')
	os.write_file(sub, 'not a directory')!
	path := os.join_path(sub, 'out.css')
	mut first := ''
	write_atomic(path, 'a') or { first = err.msg() }
	mut second := ''
	write_atomic(path, 'a') or { second = err.msg() }
	assert first != ''
	assert first == second
	assert first.contains(sub)
}

fn test_write_atomic_rejects_an_empty_path() ! {
	write_atomic('', 'a') or {
		assert err.msg().contains('empty output path')
		return
	}
	assert false, 'empty paths must be rejected'
}

fn test_write_atomic_rejects_a_directory_target() ! {
	dir := new_output_case()!
	defer { os.rmdir_all(dir) or {} }
	target := os.join_path(dir, 'out.css')
	os.mkdir_all(target)!
	write_atomic(target, 'a') or {
		assert err.msg().contains('output path is a directory')
		return
	}
	assert false, 'directory targets must be rejected'
}
