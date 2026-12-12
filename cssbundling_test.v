module cssbundling

import os
import time

fn test_fixtures() ! {
	root := os.join_path(os.dir(@FILE), 'tests')
	mut cases := []string{}
	for name in os.ls(root)! {
		dir := os.join_path(root, name)
		if !os.is_dir(dir) {
			continue
		}
		assert os.is_file(os.join_path(dir, 'in.css')), '${name}: a fixture needs in.css'
		assert os.is_file(os.join_path(dir, 'out.css')), '${name}: a fixture needs out.css'
		cases << dir
	}
	cases.sort()

	for dir in cases {
		name := os.base(dir)
		entry := os.join_path(dir, 'in.css')
		expected := os.read_file(os.join_path(dir, 'out.css'))!

		if expected.starts_with('/* error: ') {
			expected_kind := expected.all_after('/* error: ').all_before('\n').trim_space()
			out := bundle(entry) or {
				if err is BundleError {
					assert err.kind.label() == expected_kind, '${name}: expected ${expected_kind}, got ${err.kind.label()} (${err.msg()})'
				} else {
					assert false, '${name}: unexpected error type: ${err.msg()}'
				}
				continue
			}
			assert false, '${name}: expected error ${expected_kind}, got bundle:\n${out.css}'
		} else {
			out := bundle(entry)!
			assert out.css == expected, '${name}: bundle mismatch\nexpected:\n${expected}\nactual:\n${out.css}'
		}
	}
}

fn test_bundle_error_carries_the_files_read_before_it() ! {
	root := os.join_path(os.dir(@FILE), 'tests', 'sad-cycle')
	bundle(os.join_path(root, 'in.css'), root: root) or {
		if err is BundleError {
			assert err.kind == .cycle
			assert err.files.len == 3
			assert err.files[0].ends_with('in.css')
			return
		}
		assert false, 'unexpected error type: ${err.msg()}'
	}
	assert false, 'sad-cycle must fail'
}

fn test_bundle_to_rejects_the_entry_as_output() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_to_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '.a {}\n')!
	bundle_to(entry, entry) or {
		assert err.msg().contains('output must differ from entry')
		return
	}
	assert false, 'bundle_to must not overwrite its entrypoint'
}

fn test_bundle_to_rejects_a_source_as_output() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_to_source_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	source := os.join_path(dir, 'a.css')
	os.write_file(source, '.a { color: red; }\n')!
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '@import "a.css";\n')!
	bundle_to(entry, source, root: dir) or {
		assert err.msg().contains('output would overwrite a source file')
		assert os.read_file(source)! == '.a { color: red; }\n'
		return
	}
	assert false, 'bundle_to must not overwrite a source file'
}

fn test_bundle_to_writes_the_output() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_to_ok_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '.a {}\n')!
	out := os.join_path(dir, 'out.css')
	result := bundle_to(entry, out)!
	assert result.css == '.a {}\n'
	assert result.entry == os.real_path(entry)
	assert os.read_file(out)! == '.a {}\n'
}

fn test_bundle_many_preserves_order() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_many_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	a := os.join_path(dir, 'a.css')
	b := os.join_path(dir, 'b.css')
	os.write_file(a, '.a {}\n')!
	os.write_file(b, '.b {}\n')!
	css := bundle_many([a, b], root: dir)!
	assert css.map(it.css) == ['.a {}\n', '.b {}\n']
}

fn test_bundle_jobs_builds_every_output_without_writing() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_jobs_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	a := os.join_path(dir, 'a.css')
	b := os.join_path(dir, 'b.css')
	out_a := os.join_path(dir, 'out-a.css')
	out_b := os.join_path(dir, 'out-b.css')
	os.write_file(a, '.a {}\n')!
	os.write_file(b, '.b {}\n')!
	outputs := bundle_jobs([
		BuildJob{
			entry:  a
			output: out_a
		},
		BuildJob{
			entry:  b
			output: out_b
		},
	])!
	assert outputs.len == 2
	assert outputs[0].path == out_a
	assert outputs[0].content == '.a {}\n'
	assert outputs[0].entry == os.real_path(a)
	assert outputs[0].files == [os.real_path(a)]
	assert outputs[1].path == out_b
	assert outputs[1].content == '.b {}\n'
	assert !os.exists(out_a)
	assert !os.exists(out_b)
}

fn test_bundle_jobs_rejects_duplicate_outputs() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_jobs_dup_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	a := os.join_path(dir, 'a.css')
	b := os.join_path(dir, 'b.css')
	out := os.join_path(dir, 'out.css')
	os.write_file(a, '.a {}\n')!
	os.write_file(b, '.b {}\n')!
	bundle_jobs([
		BuildJob{
			entry:  a
			output: out
		},
		BuildJob{
			entry:  b
			output: out
		},
	]) or {
		assert err.msg().contains('duplicate output')
		return
	}
	assert false, 'bundle_jobs must reject duplicate outputs'
}

fn test_bundle_jobs_rejects_an_output_that_is_another_jobs_source() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_bundle_jobs_source_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	a := os.join_path(dir, 'a.css')
	b := os.join_path(dir, 'b.css')
	source := os.join_path(dir, 'shared.css')
	out_b := os.join_path(dir, 'out-b.css')
	os.write_file(a, '.a {}\n')!
	os.write_file(source, '.shared { color: red; }\n')!
	os.write_file(b, '@import "shared.css";\n')!
	bundle_jobs([
		BuildJob{
			entry:  a
			output: source
		},
		BuildJob{
			entry:  b
			output: out_b
		},
	]) or {
		assert err.msg().contains('output would overwrite a source file')
		assert os.read_file(source)! == '.shared { color: red; }\n'
		return
	}
	assert false, 'bundle_jobs must reject an output that is another job source'
}

fn test_bundle_rejects_a_root_that_is_not_a_directory() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_root_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'in.css')
	os.write_file(entry, '.a {}\n')!
	bundle(entry, root: os.join_path(dir, 'missing')) or {
		assert err.msg().contains('import root is not a directory')
		return
	}
	assert false, 'a missing import root must be rejected'
}

fn test_unescape_css() {
	assert unescape_css('a.css') == 'a.css'
	assert unescape_css(r'x\)y.css') == 'x)y.css'
	assert unescape_css(r'a\ b.css') == 'a b.css'
	assert unescape_css(r'\41.css') == 'A.css'
	assert unescape_css(r'\41 .css') == 'A.css'
	assert unescape_css(r'a\\b.css') == r'a\b.css'
	assert unescape_css('a\\\nb.css') == 'ab.css'
	assert unescape_css(r'\0.css') == '\uFFFD.css'
	assert unescape_css(r'\D800.css') == '\uFFFD.css'
}

fn test_unreadable_source_is_a_bundle_error_with_its_path() ! {
	dir := os.join_path(os.temp_dir(), 'cssbundling_unreadable_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	mut ctx := BundleContext{
		root:  dir
		entry: dir
	}
	// A directory exists but cannot be read as a stylesheet, which is exactly
	// the unreadable case: it must be a BundleError and stay in ctx.files.
	ctx.bundle_file(dir, false) or {
		if err is BundleError {
			assert err.kind == .unreadable, 'reading a directory must be unreadable, got ${err.kind}'
			assert err.file == dir
			assert dir in ctx.files, 'an unreadable source must stay tracked for recovery'
			return
		}
		assert false, 'unexpected error type: ${err.msg()}'
	}
	assert false, 'reading a directory must fail'
}

fn test_bundle_error_describe_includes_location() {
	located := BundleError{
		kind:    .syntax
		message: 'bad'
		file:    'a.css'
		line:    2
	}
	assert located.describe() == 'a.css:2: bad'
	assert located.msg() == 'a.css:2: bad'
	unlocated := BundleError{
		kind:    .syntax
		message: 'bad'
	}
	assert unlocated.describe() == 'bad'
}

fn test_bundle_error_carries_the_line_of_an_import_resolution_failure() ! {
	root := os.join_path(os.dir(@FILE), 'tests')
	for name in ['sad-remote-url', 'sad-path-traversal', 'sad-missing-file', 'sad-cycle'] {
		dir := os.join_path(root, name)
		bundle(os.join_path(dir, 'in.css'), root: dir) or {
			if err is BundleError {
				assert err.line > 0, '${name}: expected a line, got ${err.line} (${err.describe()})'
				continue
			}
			assert false, '${name}: unexpected error type: ${err.msg()}'
		}
		assert false, '${name}: expected a bundle error'
	}
}

fn test_bundle_error_code_is_never_zero() {
	kinds := [
		BundleErrorKind.missing_file,
		.unreadable,
		.cycle,
		.path_outside_root,
		.remote_url,
		.invalid_position,
		.syntax,
		.unsupported_construct,
	]
	for kind in kinds {
		err := BundleError{
			kind: kind
		}
		assert err.code() > 0, '${kind}: code() must not be 0, which reads as "no code"'
	}
}

fn test_read_paren_group_keeps_an_escaped_paren() ! {
	mut cur := Cursor{
		text: r'(selector(a\)b))'
		i:    0
	}
	inner := cur.read_paren_group()!
	assert inner == r'selector(a\)b)', 'an escaped ) must not close the group: ${inner}'
	assert cur.at_end(), 'the cursor must stop after the group'
}
