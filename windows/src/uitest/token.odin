package uitest

import "core:fmt"
import "core:strings"

Token :: struct {
	head:   string,
	value:  string,
	quoted: bool,
}

token_text :: proc(token: Token, allocator := context.allocator) -> string {
	return strings.concatenate({token.head, token.value}, allocator)
}

scan_tokens :: proc(text: string, allocator := context.allocator) -> (tokens: []Token, problem: Problem) {
	found := make([dynamic]Token, allocator)
	at := 0
	for {
		for at < len(text) && is_blank(text[at]) do at += 1
		if at >= len(text) do break
		start := at
		for at < len(text) && !is_blank(text[at]) && !opens_quote(text, start, at) do at += 1
		token := Token {
			head = strings.clone(text[start:at], allocator),
		}
		if at < len(text) && text[at] == '"' {
			token.quoted = true
			token.value, at = scan_quoted(text, at, allocator) or_return
			if at < len(text) && !is_blank(text[at]) {
				return nil, fmt.aprintf(
					"expected a space after a closing quote, got `%s`",
					text[at:],
					allocator = allocator,
				)
			}
		}
		append(&found, token)
	}
	return found[:], nil
}

write_token :: proc(b: ^strings.Builder, text: string) {
	if text != "" && !strings.contains_any(text, " \t\r\n\"") {
		strings.write_string(b, text)
		return
	}
	write_quoted(b, text)
}

write_quoted :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			strings.write_byte(b, text[i])
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
scan_quoted :: proc(
	text: string,
	open: int,
	allocator := context.allocator,
) -> (
	value: string,
	after: int,
	problem: Problem,
) {
	b := strings.builder_make(allocator)
	for i := open + 1; i < len(text); i += 1 {
		if text[i] == '"' do return strings.to_string(b), i + 1, nil
		if text[i] != '\\' {
			strings.write_byte(&b, text[i])
			continue
		}
		i += 1
		if i >= len(text) do break
		switch text[i] {
		case '"', '\\':
			strings.write_byte(&b, text[i])
		case 'n':
			strings.write_byte(&b, '\n')
		case 'r':
			strings.write_byte(&b, '\r')
		case 't':
			strings.write_byte(&b, '\t')
		case:
			return "", 0, fmt.aprintf(
				`expected \", \\, \n, \r or \t in a quoted text, got \%s`,
				text[i:],
				allocator = allocator,
			)
		}
	}
	return "", 0, fmt.aprintf("expected a closing quote for `%s`", text[open:], allocator = allocator)
}

@(private = "file")
opens_quote :: proc(text: string, start, at: int) -> bool {
	return text[at] == '"' && (at == start || text[at - 1] == ':' || text[at - 1] == '~')
}

@(private = "file")
is_blank :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t'
}
