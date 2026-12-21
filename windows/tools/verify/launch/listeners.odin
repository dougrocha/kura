package launch

import "core:fmt"

foreign import iphlpapi "system:Iphlpapi.lib"

@(private = "file")
AF_INET :: 2

@(private = "file")
AF_INET6 :: 23

@(private = "file")
TCP_TABLE_OWNER_PID_LISTENER :: 3

@(private = "file")
UDP_TABLE_OWNER_PID :: 1

@(private = "file")
ERROR_INSUFFICIENT_BUFFER :: 122

@(private = "file")
Tcp_Row :: struct {
	state:       u32,
	local_addr:  [4]u8,
	local_port:  u32,
	remote_addr: u32,
	remote_port: u32,
	pid:         u32,
}

@(private = "file")
Tcp6_Row :: struct {
	local_addr:   [16]u8,
	local_scope:  u32,
	local_port:   u32,
	remote_addr:  [16]u8,
	remote_scope: u32,
	remote_port:  u32,
	state:        u32,
	pid:          u32,
}

@(private = "file")
Udp_Row :: struct {
	local_addr: [4]u8,
	local_port: u32,
	pid:        u32,
}

@(private = "file")
Udp6_Row :: struct {
	local_addr:  [16]u8,
	local_scope: u32,
	local_port:  u32,
	pid:         u32,
}

@(private = "file")
Read_Table :: #type proc "system" (table: rawptr, size: ^u32, sorted: i32, family: u32, class: i32, reserved: u32) -> u32

@(private = "file")
@(default_calling_convention = "system")
foreign iphlpapi {
	GetExtendedTcpTable :: proc(table: rawptr, size: ^u32, sorted: i32, family: u32, class: i32, reserved: u32) -> u32 ---
	GetExtendedUdpTable :: proc(table: rawptr, size: ^u32, sorted: i32, family: u32, class: i32, reserved: u32) -> u32 ---
}

Listener :: struct {
	pid:      u32,
	udp:      bool,
	address:  string,
	port:     int,
	loopback: bool,
}

@(private = "file")
rows_of :: proc($Row: typeid, read: Read_Table, family: u32, class: i32) -> (rows: []Row, ok: bool) {
	size: u32
	for _ in 0 ..< 4 {
		buffer := make([]u8, max(size, 4), context.temp_allocator)
		result := read(raw_data(buffer), &size, 0, family, class, 0)
		if result == 0 do return ([^]Row)(raw_data(buffer[4:]))[:(^u32)(raw_data(buffer))^], true
		if result != ERROR_INSUFFICIENT_BUFFER do return
	}
	return
}

@(private = "file")
port_of :: proc(raw: u32) -> int {
	return int((raw & 0xff) << 8 | (raw >> 8) & 0xff)
}

@(private = "file")
listener_v4 :: proc(a: [4]u8, port, pid: u32, udp: bool) -> Listener {
	return {pid = pid, udp = udp, address = fmt.tprintf("%d.%d.%d.%d", a[0], a[1], a[2], a[3]), port = port_of(port), loopback = a[0] == 127}
}

@(private = "file")
listener_v6 :: proc(a: [16]u8, port, pid: u32, udp: bool) -> Listener {
	loopback := true
	for b, i in a do loopback &&= b == (i == 15 ? 1 : 0)
	return {pid = pid, udp = udp, address = fmt.tprintf("[%x]", a), port = port_of(port), loopback = loopback}
}

listeners :: proc() -> (found: [dynamic]Listener, ok: bool) {
	found = make([dynamic]Listener, context.temp_allocator)
	tcp := rows_of(Tcp_Row, GetExtendedTcpTable, AF_INET, TCP_TABLE_OWNER_PID_LISTENER) or_return
	tcp6 := rows_of(Tcp6_Row, GetExtendedTcpTable, AF_INET6, TCP_TABLE_OWNER_PID_LISTENER) or_return
	udp := rows_of(Udp_Row, GetExtendedUdpTable, AF_INET, UDP_TABLE_OWNER_PID) or_return
	udp6 := rows_of(Udp6_Row, GetExtendedUdpTable, AF_INET6, UDP_TABLE_OWNER_PID) or_return
	for row in tcp do append(&found, listener_v4(row.local_addr, row.local_port, row.pid, false))
	for row in tcp6 do append(&found, listener_v6(row.local_addr, row.local_port, row.pid, false))
	for row in udp do append(&found, listener_v4(row.local_addr, row.local_port, row.pid, true))
	for row in udp6 do append(&found, listener_v6(row.local_addr, row.local_port, row.pid, true))
	return found, true
}

listeners_of :: proc(pid: u32) -> (found: [dynamic]Listener, ok: bool) {
	all := listeners() or_return
	found = make([dynamic]Listener, context.temp_allocator)
	for l in all do if l.pid == pid do append(&found, l)
	return found, true
}

listener_text :: proc(l: Listener) -> string {
	return fmt.tprintf("%s %s:%d", l.udp ? "UDP" : "TCP", l.address, l.port)
}
