package pe

import "core:encoding/endian"
import "core:slice"
import "core:strings"

SUBSYSTEM_WINDOWS :: 2

RESOURCE_GROUP_ICON :: 14

RESOURCE_VERSION :: 16

@(private = "file")
RESOURCE_MANIFEST :: 24

@(private = "file")
DIRECTORY_IMPORT :: 1

@(private = "file")
DIRECTORY_RESOURCE :: 2

@(private = "file")
DIRECTORY_DELAY_IMPORT :: 13

@(private = "file")
MAGIC_PE32_PLUS :: 0x20B

WINDOWS_DLLS := [?]string {
	"advapi32.dll",
	"bcrypt.dll",
	"bcryptprimitives.dll",
	"cabinet.dll",
	"combase.dll",
	"comctl32.dll",
	"crypt32.dll",
	"dwmapi.dll",
	"dwrite.dll",
	"gdi32.dll",
	"imm32.dll",
	"iphlpapi.dll",
	"kernel32.dll",
	"ntdll.dll",
	"ole32.dll",
	"oleaut32.dll",
	"propsys.dll",
	"psapi.dll",
	"secur32.dll",
	"shcore.dll",
	"shell32.dll",
	"shlwapi.dll",
	"synchronization.dll",
	"user32.dll",
	"userenv.dll",
	"uxtheme.dll",
	"version.dll",
	"winhttp.dll",
	"winmm.dll",
	"ws2_32.dll",
}

WINDOWS_WITHOUT_MEDIA_LACKS := [?]string{"mfplat.dll", "mfreadwrite.dll"}

Image :: struct {
	subsystem: int,
	imports:   []string,
	delayed:   []string,
	resources: []u32,
}

@(private = "file")
Section :: struct {
	address, size, offset: u32,
}

@(private = "file")
Reader :: struct {
	data:     []u8,
	sections: []Section,
}

part_of_windows :: proc(dll: string) -> bool {
	name := strings.to_lower(dll, context.temp_allocator)
	return strings.has_prefix(name, "api-ms-win-") || slice.contains(WINDOWS_DLLS[:], name)
}

strangers :: proc(image: Image, allocator := context.temp_allocator) -> []string {
	found := make([dynamic]string, allocator)
	for dll in image.imports do if !part_of_windows(dll) do append(&found, dll)
	for dll in image.delayed do if !part_of_windows(dll) && !slice.contains(WINDOWS_WITHOUT_MEDIA_LACKS[:], strings.to_lower(dll, context.temp_allocator)) do append(&found, dll)
	return found[:]
}

read :: proc(data: []u8, allocator := context.temp_allocator) -> (image: Image, ok: bool) {
	start := int(endian.get_u32(at(data, 0x3C) or_return, .Little) or_return)
	if string((at(data, start) or_return)[:4]) != "PE\x00\x00" do return
	coff := at(data, start + 4, 20) or_return
	section_count := int(endian.get_u16(coff[2:], .Little) or_return)
	optional_size := int(endian.get_u16(coff[16:], .Little) or_return)
	optional := at(data, start + 24, 112) or_return
	if (endian.get_u16(optional, .Little) or_return) != MAGIC_PE32_PLUS || len(optional) < optional_size do return
	image.subsystem = int(endian.get_u16(optional[68:], .Little) or_return)

	r := Reader {
		data     = data,
		sections = make([]Section, section_count, context.temp_allocator),
	}
	for &section, i in r.sections {
		header := at(data, start + 24 + optional_size + i * 40, 40) or_return
		section = {
			address = endian.get_u32(header[12:], .Little) or_return,
			size    = endian.get_u32(header[16:], .Little) or_return,
			offset  = endian.get_u32(header[20:], .Little) or_return,
		}
	}
	imports := make([dynamic]string, allocator)
	import_names(&r, directory(optional, DIRECTORY_IMPORT), 20, 12, &imports) or_return
	image.imports = imports[:]
	delayed := make([dynamic]string, allocator)
	import_names(&r, directory(optional, DIRECTORY_DELAY_IMPORT), 32, 4, &delayed) or_return
	image.delayed = delayed[:]
	image.resources = resource_kinds(&r, directory(optional, DIRECTORY_RESOURCE), allocator) or_return
	return image, true
}

resources_without_manifest :: proc(res: []u8, allocator := context.temp_allocator) -> (out: []u8, ok: bool) {
	kept := make([dynamic]u8, allocator)
	for rest := res; len(rest) > 0; {
		if len(rest) < 32 do return
		data_size := int(endian.get_u32(rest, .Little) or_return)
		header_size := int(endian.get_u32(rest[4:], .Little) or_return)
		length := (header_size + data_size + 3) &~ 3
		if header_size < 32 || data_size < 0 || length > len(rest) do return
		numbered := (endian.get_u16(rest[8:], .Little) or_return) == 0xFFFF
		kind := endian.get_u16(rest[10:], .Little) or_return
		if !numbered || kind != RESOURCE_MANIFEST do append(&kept, ..rest[:length])
		rest = rest[length:]
	}
	return kept[:], len(kept) > 0
}

@(private = "file")
at :: proc(data: []u8, offset: int, need := 4) -> (rest: []u8, ok: bool) {
	if offset < 0 || offset + need > len(data) do return
	return data[offset:], true
}

@(private = "file")
directory :: proc(optional: []u8, index: int) -> u32 {
	count, _ := endian.get_u32(optional[108:], .Little)
	if index >= int(count) || len(optional) < 120 + index * 8 do return 0
	address, _ := endian.get_u32(optional[112 + index * 8:], .Little)
	return address
}

@(private = "file")
mapped :: proc(r: ^Reader, address: u32) -> (rest: []u8, ok: bool) {
	for s in r.sections {
		if address >= s.address && address < s.address + s.size do return at(r.data, int(address - s.address + s.offset))
	}
	return
}

@(private = "file")
import_names :: proc(r: ^Reader, table: u32, stride, name_field: int, out: ^[dynamic]string) -> bool {
	if table == 0 do return true
	for rest := mapped(r, table) or_return; len(rest) >= stride; rest = rest[stride:] {
		address := endian.get_u32(rest[name_field:], .Little) or_return
		if address == 0 do return true
		text := mapped(r, address) or_return
		end := slice.linear_search(text, 0) or_return
		append(out, string(text[:end]))
	}
	return false
}

@(private = "file")
resource_kinds :: proc(r: ^Reader, table: u32, allocator := context.allocator) -> (kinds: []u32, ok: bool) {
	if table == 0 do return nil, true
	root := mapped(r, table) or_return
	if len(root) < 16 do return
	named := int(endian.get_u16(root[12:], .Little) or_return)
	numbered := int(endian.get_u16(root[14:], .Little) or_return)
	if len(root) < 16 + (named + numbered) * 8 do return
	kinds = make([]u32, numbered, allocator)
	for &kind, i in kinds do kind = endian.get_u32(root[16 + (named + i) * 8:], .Little) or_return
	return kinds, true
}
