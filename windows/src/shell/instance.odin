#+build windows
package shell

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import "core:unicode/utf8"

INSTANCE_CLASS :: "KuraInstance"
INSTANCE_PATIENCE :: 15 * time.Second
INSTANCE_RETRY :: 50 * time.Millisecond

LINK_SCHEME :: "kura://"
LINK_BYTES_MAX :: 4096
HANDOVER_BYTES_MAX :: 64 * 1024

@(private = "file")
HANDOVER_TAG :: 0x4B555241

Handover :: struct {
	show:  bool,
	links: []string,
}

Claim :: enum u8 {
	First,
	Handed_Over,
	Unanswered,
}

Instance_Desc :: struct {
	scope:       string,
	give:        Handover,
	replace:     bool,
	quiet:       bool,
	patience:    time.Duration,
	user:        rawptr,
	on_handover: proc(user: rawptr, given: Handover) -> bool,
}

Instance :: struct {
	mutex:       win.HANDLE,
	hwnd:        win.HWND,
	user:        rawptr,
	on_handover: proc(user: rawptr, given: Handover) -> bool,
	ctx:         runtime.Context,
}

@(private = "file")
MESSAGE_ALLOW :: 1

@(private = "file")
SMTO_ABORTIFHUNG :: 2

foreign import instance_kernel32 "system:Kernel32.lib"
foreign import instance_user32 "system:User32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign instance_kernel32 {
	CreateMutexW :: proc(attributes: ^win.SECURITY_ATTRIBUTES, owned: win.BOOL, name: win.LPCWSTR) -> win.HANDLE ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign instance_user32 {
	AllowSetForegroundWindow :: proc(pid: win.DWORD) -> win.BOOL ---
	ChangeWindowMessageFilterEx :: proc(hwnd: win.HWND, message: win.UINT, action: win.DWORD, status: rawptr) -> win.BOOL ---
}

instance_name :: proc(scope: string, allocator := context.temp_allocator) -> string {
	folded := strings.to_lower(scope, context.temp_allocator)
	slashed, _ := strings.replace_all(folded, "/", "\\", context.temp_allocator)
	return fmt.aprintf("Kura-%016x", hash.fnv64a(transmute([]u8)strings.trim_right(slashed, "\\")), allocator = allocator)
}

instance_claim :: proc(i: ^Instance, desc: Instance_Desc) -> Claim {
	name := instance_name(desc.scope)
	started := time.tick_now()
	for {
		if instance_take(i, desc, name) do return .First
		left := desc.patience - time.tick_since(started)
		if left <= 0 do return .Unanswered
		if !desc.replace && instance_give(name, desc, left) do return .Handed_Over
		time.sleep(INSTANCE_RETRY)
	}
}

instance_release :: proc(i: ^Instance) {
	win.SetWindowLongPtrW(i.hwnd, win.GWLP_USERDATA, 0)
	win.DestroyWindow(i.hwnd)
	win.CloseHandle(i.mutex)
	i^ = {}
}

is_kura_link :: proc(text: string) -> bool {
	if len(text) > LINK_BYTES_MAX || !utf8.valid_string(text) do return false
	if len(text) < len(LINK_SCHEME) || !strings.equal_fold(text[:len(LINK_SCHEME)], LINK_SCHEME) do return false
	for c in transmute([]u8)text do if c < ' ' || c == 0x7F do return false
	return true
}

handover_write :: proc(given: Handover, allocator := context.temp_allocator) -> []u8 {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, given.show ? 1 : 0)
	for link in given.links {
		if strings.builder_len(b) + len(link) + 1 > HANDOVER_BYTES_MAX do continue
		strings.write_string(&b, link)
		strings.write_byte(&b, 0)
	}
	return b.buf[:]
}

handover_read :: proc(bytes: []u8, allocator := context.temp_allocator) -> (given: Handover, ok: bool) {
	if len(bytes) == 0 || len(bytes) > HANDOVER_BYTES_MAX || bytes[0] > 1 do return
	given.show = bytes[0] == 1
	links := make([dynamic]string, allocator)
	rest := string(bytes[1:])
	for link in strings.split_iterator(&rest, "\x00") {
		if is_kura_link(link) do append(&links, link)
	}
	given.links = links[:]
	return given, true
}

@(private = "file")
instance_take :: proc(i: ^Instance, desc: Instance_Desc, name: string) -> bool {
	mutex := CreateMutexW(nil, false, win.utf8_to_wstring(strings.concatenate({`Local\`, name}, context.temp_allocator), context.temp_allocator))
	taken := win.GetLastError() == win.ERROR_ALREADY_EXISTS
	if mutex == nil do return false
	if taken {
		win.CloseHandle(mutex)
		return false
	}
	i^ = {
		mutex       = mutex,
		user        = desc.user,
		on_handover = desc.on_handover,
		ctx         = context,
	}
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	class := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = instance_proc,
		hInstance     = instance,
		lpszClassName = win.L(INSTANCE_CLASS),
	}
	win.RegisterClassExW(&class)
	i.hwnd = win.CreateWindowExW(0, win.L(INSTANCE_CLASS), win.utf8_to_wstring(name, context.temp_allocator), 0, 0, 0, 0, 0, win.HWND_MESSAGE, nil, instance, i)
	ChangeWindowMessageFilterEx(i.hwnd, win.WM_COPYDATA, MESSAGE_ALLOW, nil)
	return true
}

@(private = "file")
instance_give :: proc(name: string, desc: Instance_Desc, left: time.Duration) -> bool {
	hwnd := win.FindWindowExW(win.HWND_MESSAGE, nil, win.L(INSTANCE_CLASS), win.utf8_to_wstring(name, context.temp_allocator))
	if hwnd == nil do return false
	pid: win.DWORD
	win.GetWindowThreadProcessId(hwnd, &pid)
	if desc.give.show && !desc.quiet do AllowSetForegroundWindow(pid)
	bytes := handover_write(desc.give)
	data := win.COPYDATASTRUCT {
		dwData = HANDOVER_TAG,
		cbData = u32(len(bytes)),
		lpData = raw_data(bytes),
	}
	accepted: win.DWORD_PTR
	sent := win.SendMessageTimeoutW(hwnd, win.WM_COPYDATA, 0, win.LPARAM(uintptr(&data)), SMTO_ABORTIFHUNG, u32(max(time.duration_milliseconds(left), 1)), &accepted)
	return sent != 0 && accepted == 1
}

@(private = "file")
instance_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	if msg == win.WM_NCCREATE {
		create := (^win.CREATESTRUCTW)(rawptr(uintptr(lparam)))
		win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(create.lpCreateParams)))
	}
	i := (^Instance)(rawptr(uintptr(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA))))
	if msg != win.WM_COPYDATA || i == nil do return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	context = i.ctx
	data := (^win.COPYDATASTRUCT)(rawptr(uintptr(lparam)))
	if data == nil || data.dwData != HANDOVER_TAG || data.lpData == nil do return 0
	given, ok := handover_read(([^]u8)(data.lpData)[:data.cbData])
	return ok && i.on_handover(i.user, given) ? 1 : 0
}
