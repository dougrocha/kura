package make_lib

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

ROOT :: #directory

LIBRARY :: "vma_windows_x86_64.lib"

OBJECTS :: "../../build/deps/vma"

VSWHERE :: `C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe`

COMPILE :: "cl /nologo /c /EHsc /std:c++17 /MT /O2 /DNDEBUG /Brepro /experimental:deterministic /experimental:external /external:W0"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetPriorityClass :: proc(process: win.HANDLE, priority: win.DWORD) -> win.BOOL ---
}

native :: proc(parts: ..string) -> string {
	joined, _ := os.join_path(parts, context.allocator)
	full, _ := filepath.abs(joined, context.allocator)
	return full
}

find_vcvars :: proc() -> (path: string, ok: bool) {
	state, stdout, _, err := os.process_exec({command = {VSWHERE, "-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"}}, context.allocator)
	if err != nil || state.exit_code != 0 do return
	install := strings.trim_space(string(stdout))
	if install == "" do return
	path = strings.concatenate({install, `\VC\Auxiliary\Build\vcvars64.bat`})
	return path, os.exists(path)
}

main :: proc() {
	SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	if len(os.args) != 3 {
		fmt.eprintln("usage: make_lib <VulkanMemoryAllocator checkout> <Vulkan-Headers checkout>")
		os.exit(2)
	}
	vcvars, found := find_vcvars()
	if !found {
		fmt.eprintln("no Visual Studio C++ build tools found")
		os.exit(1)
	}
	allocator, headers := native(os.args[1], "include"), native(os.args[2], "include")
	objects := native(ROOT, OBJECTS)
	here := native(ROOT)
	script := fmt.tprintf(
		"@echo off\r\ncall \"%s\" >nul 2>nul || exit /b 1\r\ncd /d \"%s\" || exit /b 1\r\n%s /external:I \"%s\" /external:I \"%s\" /pathmap:\"%s\"=vma /pathmap:\"%s\"=vulkan /pathmap:\"%s\"=. /pathmap:\"%s\"=. \"%s\\vk_mem_alloc.cpp\" || exit /b 1\r\nlib /nologo /Brepro /out:\"%s\\%s\" vk_mem_alloc.obj || exit /b 1\r\n",
		vcvars,
		objects,
		COMPILE,
		allocator,
		headers,
		allocator,
		headers,
		here,
		objects,
		here,
		here,
		LIBRARY,
	)
	os.make_directory_all(objects)
	batch := native(objects, "make.bat")
	if os.write_entire_file(batch, script) != nil {
		fmt.eprintln("could not write", batch)
		os.exit(1)
	}
	process, err := os.process_start({command = {"cmd.exe", "/d", "/c", batch}, stdout = os.stdout, stderr = os.stderr})
	if err != nil do os.exit(1)
	state, _ := os.process_wait(process)
	if state.exit_code != 0 {
		fmt.eprintln("building", LIBRARY, "failed")
		os.exit(1)
	}
	fmt.println("built", native(ROOT, LIBRARY))
}
