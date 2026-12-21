package net

import "core:strconv"
import "core:strings"

Endpoint :: struct {
	host:   string,
	port:   u16,
	bearer: string,
}

Target :: enum u8 {
	Library,
	Control,
}

LOOPBACK :: "127.0.0.1"

UNRESERVED :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

@(private = "file")
HEX := "0123456789ABCDEF"

parse_host_port :: proc(text: string) -> (host: string, port: u16, ok: bool) {
	authority := text
	if slash := strings.index_byte(authority, '/'); slash >= 0 do authority = authority[:slash]
	colon := strings.last_index_byte(authority, ':')
	if colon <= 0 do return
	host = authority[:colon]
	if strings.has_prefix(host, "[") && strings.has_suffix(host, "]") do host = host[1:len(host) - 1]
	number, parsed := strconv.parse_uint(authority[colon + 1:], 10)
	if !parsed || number == 0 || number > 65535 do return
	return host, u16(number), host != ""
}

parse_base_url :: proc(url: string) -> (e: Endpoint, ok: bool) {
	rest := strings.trim_prefix(url, "http://")
	if len(rest) == len(url) do return
	e.host, e.port = parse_host_port(rest) or_return
	return e, true
}

parse_control :: proc(address: string) -> (e: Endpoint, ok: bool) {
	rest := strings.trim_prefix(address, "tcp://")
	if len(rest) == len(address) do return
	at := strings.last_index_byte(rest, '@')
	if at <= 0 do return
	e.bearer = rest[:at]
	e.host, e.port = parse_host_port(rest[at + 1:]) or_return
	return e, e.host == LOOPBACK
}

encode :: proc(raw: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(raw) * 3, allocator)
	for i in 0 ..< len(raw) {
		c := raw[i]
		if strings.index_byte(UNRESERVED, c) >= 0 {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX[c >> 4])
			strings.write_byte(&b, HEX[c & 15])
		}
	}
	return strings.to_string(b)
}

encode_path :: proc(parts: ..string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for part in parts {
		strings.write_byte(&b, '/')
		strings.write_string(&b, encode(part, context.temp_allocator))
	}
	return strings.to_string(b)
}
