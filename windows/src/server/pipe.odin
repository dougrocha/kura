package server

import "core:fmt"
import "core:sync"
import win "core:sys/windows"

@(private = "file")
pipe_serial: u64

Child_Pipes :: struct {
	stdin_child:  win.HANDLE,
	stdin:        win.HANDLE,
	output_child: win.HANDLE,
	output:       win.HANDLE,
}

open_pipes :: proc() -> (pipes: Child_Pipes, ok: bool) {
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	if !win.CreatePipe(&pipes.stdin_child, &pipes.stdin, &inheritable, 0) do return {}, false
	win.SetHandleInformation(pipes.stdin, win.HANDLE_FLAG_INHERIT, 0)

	serial := sync.atomic_add(&pipe_serial, 1)
	name := fmt.tprintf(`\\.\pipe\kura-server-%d-%d`, win.GetCurrentProcessId(), serial)
	wide := win.utf8_to_wstring(name, context.temp_allocator)
	open_mode := win.PIPE_ACCESS_INBOUND | win.FILE_FLAG_OVERLAPPED | win.FILE_FLAG_FIRST_PIPE_INSTANCE
	pipe_mode := win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS
	pipes.output = win.CreateNamedPipeW(wide, open_mode, pipe_mode, 1, 0, 64 * 1024, 0, nil)
	if pipes.output == win.INVALID_HANDLE_VALUE {
		pipes.output = nil
		close_pipes(&pipes)
		return {}, false
	}
	pipes.output_child = win.CreateFileW(wide, win.GENERIC_WRITE, 0, &inheritable, win.OPEN_EXISTING, 0, nil)
	if pipes.output_child == win.INVALID_HANDLE_VALUE {
		pipes.output_child = nil
		close_pipes(&pipes)
		return {}, false
	}
	return pipes, true
}

close_child_ends :: proc(pipes: ^Child_Pipes) {
	close_handle(&pipes.stdin_child)
	close_handle(&pipes.output_child)
}

close_pipes :: proc(pipes: ^Child_Pipes) {
	close_child_ends(pipes)
	close_handle(&pipes.stdin)
	close_handle(&pipes.output)
}

close_handle :: proc(handle: ^win.HANDLE) {
	if handle^ != nil do win.CloseHandle(handle^)
	handle^ = nil
}
