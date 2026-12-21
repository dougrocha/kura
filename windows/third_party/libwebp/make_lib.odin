package make_lib

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

ROOT :: #directory

LIBRARY :: "libwebp.lib"

OBJECTS :: "..\\..\\build\\deps\\libwebp"

LIBRARY_FROM_OBJECTS :: "..\\..\\..\\third_party\\libwebp\\libwebp.lib"

SOURCES :: [?]string {
	"src/dec/alpha_dec.c",
	"src/dec/buffer_dec.c",
	"src/dec/frame_dec.c",
	"src/dec/idec_dec.c",
	"src/dec/io_dec.c",
	"src/dec/quant_dec.c",
	"src/dec/tree_dec.c",
	"src/dec/vp8_dec.c",
	"src/dec/vp8l_dec.c",
	"src/dec/webp_dec.c",
	"src/demux/anim_decode.c",
	"src/demux/demux.c",
	"src/dsp/alpha_processing.c",
	"src/dsp/alpha_processing_sse2.c",
	"src/dsp/alpha_processing_sse41.c",
	"src/dsp/cpu.c",
	"src/dsp/dec.c",
	"src/dsp/dec_clip_tables.c",
	"src/dsp/dec_sse2.c",
	"src/dsp/dec_sse41.c",
	"src/dsp/filters.c",
	"src/dsp/filters_sse2.c",
	"src/dsp/lossless.c",
	"src/dsp/lossless_avx2.c",
	"src/dsp/lossless_sse2.c",
	"src/dsp/lossless_sse41.c",
	"src/dsp/rescaler.c",
	"src/dsp/rescaler_sse2.c",
	"src/dsp/upsampling.c",
	"src/dsp/upsampling_sse2.c",
	"src/dsp/upsampling_sse41.c",
	"src/dsp/yuv.c",
	"src/dsp/yuv_sse2.c",
	"src/dsp/yuv_sse41.c",
	"src/utils/bit_reader_utils.c",
	"src/utils/color_cache_utils.c",
	"src/utils/filters_utils.c",
	"src/utils/huffman_utils.c",
	"src/utils/palette.c",
	"src/utils/quant_levels_dec_utils.c",
	"src/utils/random_utils.c",
	"src/utils/rescaler_utils.c",
	"src/utils/thread_utils.c",
	"src/utils/utils.c",
}

COMPILE_FLAGS :: [?]string{"/nologo", "/c", "/O2", "/MT", "/Zl", "/GS-", "/W3", "/Brepro", "/experimental:deterministic", "/DNDEBUG", "/DWIN32", "/D_CRT_SECURE_NO_WARNINGS", "/DWIN32_LEAN_AND_MEAN", "/I."}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetPriorityClass :: proc(process: win.HANDLE, priority: win.DWORD) -> win.BOOL ---
}

run :: proc(command: []string, capture := false) -> (output: string, ok: bool) {
	description := os.Process_Desc {
		working_dir = ROOT,
		command     = command,
	}
	if !capture {
		description.stdout = os.stdout
		description.stderr = os.stderr
		process, err := os.process_start(description)
		if err != nil do return
		state, wait_err := os.process_wait(process)
		return "", wait_err == nil && state.exit_code == 0
	}
	state, stdout, _, err := os.process_exec(description, context.allocator)
	if err != nil || state.exit_code != 0 do return
	return strings.trim_space(string(stdout)), true
}

find_vcvars :: proc() -> (path: string, ok: bool) {
	vswhere := `C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe`
	install := run({vswhere, "-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"}, true) or_return
	if install == "" do return
	path = strings.concatenate({install, `\VC\Auxiliary\Build\vcvars64.bat`})
	return path, os.exists(path)
}

windows_path :: proc(path: string) -> string {
	clean, _ := filepath.clean(path, context.allocator)
	backslashed, _ := strings.replace_all(clean, "/", "\\", context.allocator)
	return backslashed
}

object_name :: proc(source: string) -> string {
	base := source[strings.last_index_byte(source, '/') + 1:]
	return strings.concatenate({strings.trim_suffix(base, ".c"), ".obj"})
}

main :: proc() {
	SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	vcvars, found := find_vcvars()
	if !found {
		fmt.eprintln("no Visual Studio C++ build tools found")
		os.exit(1)
	}
	objects_dir := strings.concatenate({ROOT, OBJECTS})
	if os.make_directory_all(objects_dir) != nil {
		fmt.eprintln("could not create", objects_dir)
		os.exit(1)
	}

	compile: strings.Builder
	for flag in COMPILE_FLAGS do fmt.sbprintln(&compile, flag)
	fmt.sbprintfln(&compile, "/pathmap:%s=.", windows_path(objects_dir))
	fmt.sbprintfln(&compile, "/pathmap:%s=.", windows_path(ROOT))
	fmt.sbprintfln(&compile, "/Fo%s\\", OBJECTS)
	for source in SOURCES do fmt.sbprintln(&compile, source)

	archive: strings.Builder
	fmt.sbprintln(&archive, "/nologo")
	fmt.sbprintln(&archive, "/Brepro")
	fmt.sbprintfln(&archive, "/out:%s", LIBRARY_FROM_OBJECTS)
	for source in SOURCES do fmt.sbprintln(&archive, object_name(source))

	script := fmt.tprintf(
		"@echo off\r\ncall \"%s\" >nul 2>nul || exit /b 1\r\ncl @%s\\compile.rsp || exit /b 1\r\ncd /d %s || exit /b 1\r\nlib @lib.rsp || exit /b 1\r\n",
		vcvars,
		OBJECTS,
		OBJECTS,
	)
	files := [?][2]string {
		{"compile.rsp", strings.to_string(compile)},
		{"lib.rsp", strings.to_string(archive)},
		{"make.bat", script},
	}
	for file in files {
		if os.write_entire_file(strings.concatenate({objects_dir, "/", file[0]}), file[1]) != nil {
			fmt.eprintln("could not write", file[0])
			os.exit(1)
		}
	}
	if _, ok := run({"cmd.exe", "/d", "/c", strings.concatenate({OBJECTS, "\\make.bat"})}); !ok {
		fmt.eprintln("building", LIBRARY, "failed")
		os.exit(1)
	}
	fmt.println("built", strings.concatenate({ROOT, LIBRARY}))
}
