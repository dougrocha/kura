package sys

import "base:runtime"
import "core:fmt"
import "core:sync"
import win "core:sys/windows"

foreign import crash_kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign crash_kernel32 {
	RtlLookupFunctionEntry :: proc(pc: u64, base: ^u64, history: rawptr) -> rawptr ---
	RtlVirtualUnwind :: proc(handler_type: u32, base, pc: u64, entry: rawptr, state: ^win.CONTEXT, handler: ^rawptr, frame: ^u64, pointers: rawptr) -> rawptr ---
}

CRASH_MARK :: "Kura crashed: "

@(private = "file")
CRASH_FRAMES :: 48

@(private = "file")
CRASH_SEARCH :: 32

@(private = "file")
CRASH_WAIT_MS :: 5000

@(private = "file")
crashed_thread: u32

crash_log :: proc() {
	win.SetUnhandledExceptionFilter(crash_write)
}

@(private = "file")
crash_write :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
	context = runtime.default_context()
	thread := win.GetCurrentThreadId()
	if other, first := sync.atomic_compare_exchange_strong(&crashed_thread, 0, thread); !first {
		if other != thread do win.Sleep(CRASH_WAIT_MS)
		return win.EXCEPTION_CONTINUE_SEARCH
	}
	record := info.ExceptionRecord
	line: [128]u8
	runtime.print_string(fmt.bprintf(line[:], "\n" + CRASH_MARK + "exception 0x%08X", record.ExceptionCode))
	if record.ExceptionCode == win.EXCEPTION_ACCESS_VIOLATION {
		doing := uintptr(record.ExceptionInformation[0])
		runtime.print_string(fmt.bprintf(line[:], ", %s 0x%x", doing == 0 ? "reading" : doing == 1 ? "writing" : "running", uintptr(record.ExceptionInformation[1])))
	}
	runtime.print_string(fmt.bprintf(line[:], ", thread %d\n", thread))

	at := info.ContextRecord^
	for _ in 0 ..< CRASH_FRAMES {
		crash_place(uintptr(at.Rip))
		base: u64
		if entry := RtlLookupFunctionEntry(at.Rip, &base, nil); entry != nil {
			handler: rawptr
			frame: u64
			RtlVirtualUnwind(0, base, at.Rip, entry, &at, &handler, &frame, nil)
		} else {
			for _ in 0 ..< CRASH_SEARCH {
				at.Rip = (^u64)(uintptr(at.Rsp))^
				at.Rsp += 8
				if RtlLookupFunctionEntry(at.Rip, &base, nil) != nil do break
			}
		}
		if at.Rip == 0 do break
	}
	return win.EXCEPTION_CONTINUE_SEARCH
}

@(private = "file")
crash_place :: proc(address: uintptr) {
	line: [win.MAX_PATH]u8
	region: win.MEMORY_BASIC_INFORMATION
	win.VirtualQuery(rawptr(address), &region, size_of(region))
	path: [win.MAX_PATH]u16
	length := region.AllocationBase == nil ? 0 : win.GetModuleFileNameW(win.HMODULE(region.AllocationBase), &path[0], len(path))
	if length == 0 {
		runtime.print_string(fmt.bprintf(line[:], "  0x%x\n", address))
		return
	}
	name := path[:length]
	#reverse for letter, at in name do if letter == '\\' {
		name = name[at + 1:]
		break
	}
	module: [win.MAX_PATH]u8
	runtime.print_string(fmt.bprintf(line[:], "  %s+0x%x\n", win.utf16_to_utf8_buf(module[:], name), address - uintptr(region.AllocationBase)))
}
