module cssbundling

// BlockKind distinguishes a style rule from an at-rule block so an @import in
// the wrong place can report the right error.
enum BlockKind {
	style
	at_rule
}

// LineIndex maps a byte offset to a one-based line number in O(log n). A
// stylesheet is scanned once per file, so a precomputed index keeps a sheet
// with many imports from becoming quadratic in its length.
struct LineIndex {
	starts []int
}

fn new_line_index(text string) LineIndex {
	mut starts := []int{cap: 16}
	starts << 0
	for i, c in text {
		if c == `\n` {
			starts << i + 1
		}
	}
	return LineIndex{
		starts: starts
	}
}

fn (li LineIndex) line(index int) int {
	mut lo := 0
	mut hi := li.starts.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if li.starts[mid] <= index {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo + 1
}

// scan_file copies a stylesheet and replaces top-level @import at-rules with
// recursively bundled sheets.
fn scan_file(source string, file_path string, is_entry bool, mut ctx BundleContext) !string {
	text := strip_bom(source)
	eol := detect_eol(text)
	lines := new_line_index(text)
	last_content := last_content_index(text)
	mut out := []u8{cap: text.len}
	mut i := 0
	mut depth := 0
	mut blocks := []BlockKind{}
	mut stmt_start := 0
	mut seen_rule := false

	for i < text.len {
		c := text[i]

		if c == `/` && i + 1 < text.len && text[i + 1] == `*` {
			end := skip_comment(text, i) or {
				return syntax_error(lines, file_path, i, err.msg())
			}
			out << text[i..end].bytes()
			i = end
			continue
		}
		if c == `"` || c == `'` {
			end := skip_string(text, i) or { return syntax_error(lines, file_path, i, err.msg()) }
			out << text[i..end].bytes()
			i = end
			continue
		}
		if (c == `u` || c == `U`) && starts_url_function(text, i) {
			end := skip_url_group(text, i) or { return syntax_error(lines, file_path, i, err.msg()) }
			out << text[i..end].bytes()
			i = end
			continue
		}
		if c == `@` {
			name_start := i + 1
			mut name_end := name_start
			for name_end < text.len && is_ident_char(text[name_end]) {
				name_end++
			}
			name := text[name_start..name_end].to_lower()
			if name == 'import' {
				if depth > 0 {
					message := if blocks.len > 0 && blocks.last() == .at_rule {
						'@import inside an at-rule block'
					} else {
						'@import inside a style rule'
					}
					return BundleError{
						kind:    .invalid_position
						message: message
						file:    file_path
						line:    lines.line(i)
					}
				}
				if seen_rule {
					return BundleError{
						kind:    .invalid_position
						message: '@import after another rule'
						file:    file_path
						line:    lines.line(i)
					}
				}
				prelude := parse_import_prelude(text, name_end, file_path, i, lines) or {
					if err is BundleError {
						return err
					}
					return syntax_error(lines, file_path, i, err.msg())
				}
				trim_indent(mut out)
				content := ctx.import_file(prelude.url, file_path, lines.line(i))!
				out << wrap_import(content, prelude, eol).bytes()
				next := skip_after_import(text, prelude.end)
				if (prelude.anonymous_layer || prelude.layer != none) && next <= last_content {
					out << eol.bytes()
				}
				i = next
				stmt_start = i
				continue
			}
			if name == 'charset' {
				if depth > 0 {
					return BundleError{
						kind:    .invalid_position
						message: '@charset inside a block'
						file:    file_path
						line:    lines.line(i)
					}
				}
				if !is_entry {
					return BundleError{
						kind:    .unsupported_construct
						message: '@charset inside an imported sheet'
						file:    file_path
						line:    lines.line(i)
					}
				}
				if out.len > 0 {
					return BundleError{
						kind:    .invalid_position
						message: '@charset must be the first rule of the entry'
						file:    file_path
						line:    lines.line(i)
					}
				}
			}
			if depth == 0 && name !in ['charset', 'layer', 'import'] {
				seen_rule = true
			}
			out << text[i..name_end].bytes()
			i = name_end
			continue
		}
		if c == `;` {
			out << c
			i++
			stmt_start = i
			continue
		}
		if c == `{` {
			kind := if statement_is_at_rule(text, stmt_start, i) {
				BlockKind.at_rule
			} else {
				BlockKind.style
			}
			blocks << kind
			depth++
			if depth == 1 {
				seen_rule = true
			}
			out << c
			i++
			stmt_start = i
			continue
		}
		if c == `}` {
			if blocks.len > 0 {
				blocks.pop()
			}
			if depth > 0 {
				depth--
			}
			out << c
			i++
			stmt_start = i
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

fn wrap_import(content string, prelude ImportPrelude, eol string) string {
	mut out := content
	if out.len > 0 && out[out.len - 1] != `\n` {
		out += eol
	}
	if prelude.media != '' {
		out = '@media ${prelude.media} {${eol}${out}}${eol}'
	}
	if supports := prelude.supports {
		out = '@supports (${supports}) {${eol}${out}}${eol}'
	}
	if prelude.anonymous_layer {
		out = '@layer {${eol}${with_blank_line_before_close(out, eol)}}${eol}'
	} else if layer := prelude.layer {
		out = '@layer ${layer} {${eol}${with_blank_line_before_close(out, eol)}}${eol}'
	}
	return out
}

fn with_blank_line_before_close(content string, eol string) string {
	mut out := content
	if out.len == 0 || out[out.len - 1] != `\n` {
		out += eol
	}
	if !out.ends_with(eol + eol) {
		out += eol
	}
	return out
}

// trim_indent collapses the whitespace that precedes a replaced @import: a run
// that only indents the at-rule disappears, a run that follows content on the
// same line becomes one space.
fn trim_indent(mut out []u8) {
	mut cut := out.len
	for cut > 0 {
		b := out[cut - 1]
		if b == ` ` || b == `\t` {
			cut--
		} else {
			break
		}
	}
	if cut == out.len {
		return
	}
	after_newline := cut == 0 || out[cut - 1] == `\n`
	out = out[..cut]
	if !after_newline {
		out << ` `
	}
}

// last_content_index returns the index of the last non-whitespace character, or
// -1 for a sheet that is whitespace only. It is computed once per sheet so the
// check after every inlined @import stays O(1).
fn last_content_index(text string) int {
	mut i := text.len - 1
	for i >= 0 {
		c := text[i]
		if c != ` ` && c != `\t` && c != `\n` && c != `\r` {
			return i
		}
		i--
	}
	return -1
}

fn skip_after_import(text string, start int) int {
	mut i := start
	for i < text.len && (text[i] == ` ` || text[i] == `\t`) {
		i++
	}
	if i < text.len && text[i] == `\r` && i + 1 < text.len && text[i + 1] == `\n` {
		return i + 2
	}
	if i < text.len && text[i] == `\n` {
		return i + 1
	}
	return i
}

fn statement_is_at_rule(text string, start int, end int) bool {
	mut i := start
	for i < end {
		c := text[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			i++
			continue
		}
		if c == `/` && i + 1 < end && text[i + 1] == `*` {
			mut j := i + 2
			for j + 1 < end && !(text[j] == `*` && text[j + 1] == `/`) {
				j++
			}
			i = if j + 1 < end { j + 2 } else { end }
			continue
		}
		return c == `@`
	}
	return false
}

fn strip_bom(source string) string {
	if source.len >= 3 && source[0] == 0xEF && source[1] == 0xBB && source[2] == 0xBF {
		return source[3..]
	}
	return source
}

fn detect_eol(text string) string {
	if text.contains('\r\n') {
		return '\r\n'
	}
	return '\n'
}

fn skip_comment(text string, start int) !int {
	mut i := start + 2
	for i + 1 < text.len {
		if text[i] == `*` && text[i + 1] == `/` {
			return i + 2
		}
		i++
	}
	return error('unterminated comment')
}

fn starts_url_function(text string, start int) bool {
	if start > 0 && is_ident_char(text[start - 1]) {
		return false
	}
	if start + 4 > text.len {
		return false
	}
	return text[start..start + 4].to_lower() == 'url('
}

fn skip_url_group(text string, start int) !int {
	mut i := start + 4
	mut depth := 1
	for i < text.len {
		c := text[i]
		if c == `\\` {
			i += 2
			continue
		}
		if c == `"` || c == `'` {
			i = skip_string(text, i)!
			continue
		}
		if c == `/` && i + 1 < text.len && text[i + 1] == `*` {
			i = skip_comment(text, i)!
			continue
		}
		if c == `(` {
			depth++
		} else if c == `)` {
			depth--
			if depth == 0 {
				return i + 1
			}
		}
		i++
	}
	return error('unterminated url()')
}

fn skip_string(text string, start int) !int {
	quote := text[start]
	mut i := start + 1
	for i < text.len {
		c := text[i]
		if c == `\\` {
			i += 2
			continue
		}
		if c == quote {
			return i + 1
		}
		i++
	}
	return error('unterminated string')
}

fn is_ident_char(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
		|| c == `-` || c == `_`
}

fn is_ident_start(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `-` || c == `_`
}
