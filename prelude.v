module cssbundling

// ImportPrelude is the parsed tail of an @import at-rule.
struct ImportPrelude {
	url             string
	layer           ?string
	anonymous_layer bool
	supports        ?string
	media           string
	end             int // index just past the terminating semicolon
}

// Cursor is a mutable index into a stylesheet string.
struct Cursor {
	text string
mut:
	i int
}

fn (c &Cursor) at_end() bool {
	return c.i >= c.text.len
}

fn (mut c Cursor) skip_ws_comments() ! {
	for c.i < c.text.len {
		ch := c.text[c.i]
		if ch == ` ` || ch == `\t` || ch == `\n` || ch == `\r` {
			c.i++
			continue
		}
		if ch == `/` && c.i + 1 < c.text.len && c.text[c.i + 1] == `*` {
			c.i = skip_comment(c.text, c.i)!
			continue
		}
		break
	}
}

fn (mut c Cursor) parse_string_value() !string {
	quote := c.text[c.i]
	start := c.i + 1
	mut j := start
	for j < c.text.len {
		ch := c.text[j]
		if ch == `\\` {
			j += 2
			continue
		}
		if ch == quote {
			c.i = j + 1
			return unescape_css(c.text[start..j])
		}
		j++
	}
	return error('unterminated string')
}

fn (mut c Cursor) parse_url_value() !string {
	c.i++ // (
	c.skip_ws_comments()!
	if c.i < c.text.len && (c.text[c.i] == `"` || c.text[c.i] == `'`) {
		value := c.parse_string_value()!
		c.skip_ws_comments()!
		if c.at_end() || c.text[c.i] != `)` {
			return error('missing ) in url()')
		}
		c.i++
		return value
	}
	start := c.i
	for c.i < c.text.len {
		ch := c.text[c.i]
		if ch == `\\` {
			c.i += 2
			continue
		}
		if ch == `)` {
			break
		}
		c.i++
	}
	if c.at_end() {
		return error('missing ) in url()')
	}
	value := unescape_css(c.text[start..c.i].trim_space())
	c.i++
	return value
}

// unescape_css resolves the escape sequences of a url or a quoted string: `\)`
// is a literal `)`, `\41` is `A`, and a backslash before a newline continues the
// value on the next line. The result is what the filesystem is looked up with.
fn unescape_css(value string) string {
	if !value.contains('\\') {
		return value
	}
	mut out := []u8{cap: value.len}
	mut i := 0
	for i < value.len {
		if value[i] != `\\` {
			out << value[i]
			i++
			continue
		}
		i++
		if i >= value.len {
			break
		}
		if value[i] == `\n` || value[i] == `\r` {
			i += if value[i] == `\r` && i + 1 < value.len && value[i + 1] == `\n` {
				2
			} else {
				1
			}
			continue
		}
		mut code := 0
		mut digits := 0
		for digits < 6 && i < value.len && is_hex_digit(value[i]) {
			code = code * 16 + hex_value(value[i])
			i++
			digits++
		}
		if digits > 0 {
			// A single whitespace after a hex escape belongs to the escape.
			if i < value.len && (value[i] == ` ` || value[i] == `\t` || value[i] == `\n`
				|| value[i] == `\r`) {
				i++
			}
			// A NUL or a surrogate is not a valid scalar value; the CSS syntax
			// spec maps both to U+FFFD.
			if code == 0 || (code >= 0xD800 && code <= 0xDFFF) {
				out << rune(0xFFFD).str().bytes()
			} else if code <= 0x10FFFF {
				out << rune(code).str().bytes()
			}
			continue
		}
		out << value[i]
		i++
	}
	return out.bytestr()
}

fn is_hex_digit(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `f`) || (c >= `A` && c <= `F`)
}

fn hex_value(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	return int((c | 0x20) - `a`) + 10
}

fn (mut c Cursor) read_paren_group() !string {
	if c.at_end() || c.text[c.i] != `(` {
		return error('expected (')
	}
	start := c.i + 1
	mut depth := 1
	c.i++
	for c.i < c.text.len {
		ch := c.text[c.i]
		if ch == `\\` {
			c.i += 2
			continue
		}
		if ch == `"` || ch == `'` {
			c.i = skip_string(c.text, c.i)!
			continue
		}
		if ch == `/` && c.i + 1 < c.text.len && c.text[c.i + 1] == `*` {
			c.i = skip_comment(c.text, c.i)!
			continue
		}
		if ch == `(` {
			depth++
		} else if ch == `)` {
			depth--
			if depth == 0 {
				inner := c.text[start..c.i]
				c.i++
				return inner
			}
		}
		c.i++
	}
	return error('unterminated parentheses')
}

fn (mut c Cursor) read_ident() string {
	start := c.i
	for c.i < c.text.len && is_ident_char(c.text[c.i]) {
		c.i++
	}
	return c.text[start..c.i]
}

fn (c &Cursor) starts_ident_ci(word string) bool {
	if c.i + word.len > c.text.len {
		return false
	}
	if c.text[c.i..c.i + word.len].to_lower() != word {
		return false
	}
	if c.i + word.len < c.text.len && is_ident_char(c.text[c.i + word.len]) {
		return false
	}
	return true
}

fn parse_import_prelude(text string, start int, file_path string, import_start int, idx LineIndex) !ImportPrelude {
	mut cur := Cursor{
		text: text
		i:    start
	}
	cur.skip_ws_comments()!
	if cur.at_end() {
		return syntax_error(idx, file_path, import_start, 'missing semicolon after @import')
	}

	mut url := ''
	ch := cur.text[cur.i]
	if ch == `"` || ch == `'` {
		url = cur.parse_string_value() or {
			return syntax_error(idx, file_path, cur.i, 'unterminated @import url')
		}
	} else if is_ident_start(ch) {
		word_start := cur.i
		word := cur.read_ident()
		if word.to_lower() != 'url' {
			return syntax_error(idx, file_path, word_start, 'invalid @import url')
		}
		cur.skip_ws_comments()!
		if cur.at_end() || cur.text[cur.i] != `(` {
			return syntax_error(idx, file_path, word_start, 'invalid @import url')
		}
		url = cur.parse_url_value() or {
			return syntax_error(idx, file_path, word_start, 'invalid url() in @import')
		}
	} else {
		return syntax_error(idx, file_path, cur.i, 'invalid @import url')
	}

	cur.skip_ws_comments()!

	mut layer := ?string(none)
	mut anonymous_layer := false
	if cur.starts_ident_ci('layer') {
		cur.i += 5
		cur.skip_ws_comments()!
		if !cur.at_end() && cur.text[cur.i] == `(` {
			inner := cur.read_paren_group() or {
				return syntax_error(idx, file_path, cur.i, 'unterminated layer()')
			}
			name := inner.trim_space()
			if name == '' {
				return syntax_error(idx, file_path, cur.i, 'empty layer name')
			}
			layer = name
		} else {
			anonymous_layer = true
		}
		cur.skip_ws_comments()!
	}

	mut supports := ?string(none)
	if cur.starts_ident_ci('supports') {
		cur.i += 8
		cur.skip_ws_comments()!
		if cur.at_end() || cur.text[cur.i] != `(` {
			return syntax_error(idx, file_path, cur.i, 'invalid supports()')
		}
		inner := cur.read_paren_group() or {
			return syntax_error(idx, file_path, cur.i, 'unterminated supports()')
		}
		value := inner.trim_space()
		if value == '' {
			return syntax_error(idx, file_path, cur.i, 'empty supports()')
		}
		supports = value
		cur.skip_ws_comments()!
	}

	media_start := cur.i
	mut paren_depth := 0
	for cur.i < cur.text.len {
		ch2 := cur.text[cur.i]
		if ch2 == `"` || ch2 == `'` {
			cur.i = skip_string(cur.text, cur.i) or {
				return syntax_error(idx, file_path, cur.i, 'unterminated string in @import')
			}
			continue
		}
		if ch2 == `/` && cur.i + 1 < cur.text.len && cur.text[cur.i + 1] == `*` {
			cur.i = skip_comment(cur.text, cur.i) or {
				return syntax_error(idx, file_path, cur.i, 'unterminated comment in @import')
			}
			continue
		}
		if ch2 == `(` {
			paren_depth++
		} else if ch2 == `)` {
			if paren_depth > 0 {
				paren_depth--
			}
		} else if ch2 == `;` && paren_depth == 0 {
			break
		} else if ch2 == `{` || ch2 == `}` {
			return syntax_error(idx, file_path, cur.i, 'missing semicolon after @import')
		}
		cur.i++
	}
	if cur.at_end() {
		return syntax_error(idx, file_path, import_start, 'missing semicolon after @import')
	}
	media := cur.text[media_start..cur.i].trim_space()
	cur.i++ // the semicolon

	return ImportPrelude{
		url:             url
		layer:           layer
		anonymous_layer: anonymous_layer
		supports:        supports
		media:           media
		end:             cur.i
	}
}

fn syntax_error(idx LineIndex, file_path string, index int, message string) IError {
	return BundleError{
		kind:    .syntax
		message: message
		file:    file_path
		line:    idx.line(index)
	}
}
