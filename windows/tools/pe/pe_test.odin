package pe

import "core:os"
import "core:slice"
import "core:testing"

@(test)
only_windows_own_dlls_pass :: proc(t: ^testing.T) {
	image := Image {
		imports = {"KERNEL32.dll", "api-ms-win-crt-heap-l1-1-0.dll", "VCRUNTIME140.dll", "MSVCP140.dll", "vulkan-1.dll"},
		delayed = {"MFPlat.DLL", "libwebp.dll"},
	}
	testing.expect(t, slice.equal(strangers(image), []string{"VCRUNTIME140.dll", "MSVCP140.dll", "vulkan-1.dll", "libwebp.dll"}))
	testing.expect(t, len(strangers({imports = {"MFPlat.DLL"}})) == 1, "a Windows without media features would not start it")
}

@(test)
this_program_reads_back :: proc(t: ^testing.T) {
	path, _ := os.get_executable_path(context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	image, ok := read(data)
	testing.expect(t, ok && slice.contains(image.imports, "KERNEL32.dll"))
	_, ok = read(data[:512])
	testing.expect(t, !ok, "half a program was read")
}

@(test)
the_manifest_alone_is_dropped :: proc(t: ^testing.T) {
	entry :: proc(kind: u8, size: u8) -> []u8 {
		out := make([]u8, (32 + int(size) + 3) &~ 3, context.temp_allocator)
		out[0], out[4], out[8], out[9], out[10] = size, 32, 0xFF, 0xFF, kind
		return out
	}
	icon, manifest, version := entry(3, 6), entry(24, 9), entry(16, 4)
	kept, ok := resources_without_manifest(slice.concatenate([][]u8{icon, manifest, version}, context.temp_allocator))
	testing.expect(t, ok && slice.equal(kept, slice.concatenate([][]u8{icon, version}, context.temp_allocator)))
	_, ok = resources_without_manifest(icon[:20])
	testing.expect(t, !ok)
}
