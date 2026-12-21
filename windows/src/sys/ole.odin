#+build windows
package sys

import win "core:sys/windows"

foreign import ole_ole32 "system:Ole32.lib"
foreign import ole_shell32 "system:Shell32.lib"
foreign import ole_shlwapi "system:Shlwapi.lib"

ole_CLIPFORMAT :: u16

ole_TYMED_HGLOBAL :: 1
ole_TYMED_ISTREAM :: 4

ole_DVASPECT_CONTENT :: 1

ole_DROPEFFECT_NONE :: 0
ole_DROPEFFECT_COPY :: 1
ole_DROPEFFECT_MOVE :: 2
ole_DROPEFFECT_LINK :: 4

ole_MK_LBUTTON :: 0x0001
ole_MK_RBUTTON :: 0x0002
ole_MK_MBUTTON :: 0x0010

ole_S_OK :: win.HRESULT(0)
ole_S_FALSE :: win.HRESULT(1)
ole_DRAGDROP_S_DROP :: win.HRESULT(0x00040100)
ole_DRAGDROP_S_CANCEL :: win.HRESULT(0x00040101)
ole_DRAGDROP_S_USEDEFAULTCURSORS :: win.HRESULT(0x00040102)
ole_DATA_S_SAMEFORMATETC :: win.HRESULT(0x00040130)
ole_E_NOTIMPL :: win.HRESULT(-2147467263)
ole_E_NOINTERFACE :: win.HRESULT(-2147467262)
ole_E_POINTER :: win.HRESULT(-2147467261)
ole_E_INVALIDARG :: win.HRESULT(-2147024809)
ole_E_OUTOFMEMORY :: win.HRESULT(-2147024882)
ole_DV_E_FORMATETC :: win.HRESULT(-2147221404)
ole_DV_E_TYMED :: win.HRESULT(-2147221399)
ole_OLE_E_ADVISENOTSUPPORTED :: win.HRESULT(-2147221501)

ole_FD_FILESIZE :: 0x00000040

ole_DSH_ALLOWDROPDESCRIPTIONTEXT :: 0x0001

ole_CFSTR_PREFERREDDROPEFFECT :: "Preferred DropEffect"
ole_CFSTR_PNG :: "PNG"
ole_CFSTR_JFIF :: "JFIF"
ole_CFSTR_FILEDESCRIPTORW :: "FileGroupDescriptorW"
ole_CFSTR_FILEDESCRIPTORA :: "FileGroupDescriptor"
ole_CFSTR_FILECONTENTS :: "FileContents"
ole_CFSTR_INETURLW :: "UniformResourceLocatorW"
ole_CFSTR_INETURLA :: "UniformResourceLocator"
ole_CFSTR_CAN_INCLUDE_IN_HISTORY :: "CanIncludeInClipboardHistory"
ole_CFSTR_CAN_UPLOAD_TO_CLOUD :: "CanUploadToCloudClipboard"
ole_CFSTR_IS_SHOWING_LAYERED :: "IsShowingLayered"
ole_CFSTR_OLE_PRIVATE_DATA :: "Ole Private Data"
ole_CFSTR_DATA_OBJECT :: "DataObject"

ole_FORMATETC :: struct {
	cfFormat: ole_CLIPFORMAT,
	ptd:      rawptr,
	dwAspect: u32,
	lindex:   i32,
	tymed:    u32,
}

ole_STGMEDIUM :: struct {
	tymed:          u32,
	using _:        struct #raw_union {
		hGlobal: win.HGLOBAL,
		pstm:    ^win.IStream,
		handle:  rawptr,
	},
	pUnkForRelease: ^win.IUnknown,
}

ole_DROPFILES :: struct {
	pFiles: u32,
	pt:     win.POINT,
	fNC:    win.BOOL,
	fWide:  win.BOOL,
}

ole_POINTL :: struct {
	x, y: i32,
}

ole_SIZEL :: struct {
	cx, cy: i32,
}

ole_FILEDESCRIPTORW :: struct {
	dwFlags:          u32,
	clsid:            win.GUID,
	sizel:            ole_SIZEL,
	pointl:           ole_POINTL,
	dwFileAttributes: u32,
	ftCreationTime:   win.FILETIME,
	ftLastAccessTime: win.FILETIME,
	ftLastWriteTime:  win.FILETIME,
	nFileSizeHigh:    u32,
	nFileSizeLow:     u32,
	cFileName:        [win.MAX_PATH]u16,
}

ole_FILEDESCRIPTORA :: struct {
	dwFlags:          u32,
	clsid:            win.GUID,
	sizel:            ole_SIZEL,
	pointl:           ole_POINTL,
	dwFileAttributes: u32,
	ftCreationTime:   win.FILETIME,
	ftLastAccessTime: win.FILETIME,
	ftLastWriteTime:  win.FILETIME,
	nFileSizeHigh:    u32,
	nFileSizeLow:     u32,
	cFileName:        [win.MAX_PATH]u8,
}

ole_SHDRAGIMAGE :: struct {
	sizeDragImage: win.SIZE,
	ptOffset:      win.POINT,
	hbmpDragImage: win.HBITMAP,
	crColorKey:    u32,
}

ole_IID_IDataObject := win.GUID{0x0000010E, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
ole_IID_IDropSource := win.GUID{0x00000121, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
ole_IID_IDropTarget := win.GUID{0x00000122, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
ole_CLSID_DragDropHelper := win.GUID{0x4657278A, 0x411B, 0x11D2, {0x83, 0x9A, 0x00, 0xC0, 0x4F, 0xD9, 0x18, 0xD0}}
ole_IID_IDropTargetHelper := win.GUID{0x4657278B, 0x411B, 0x11D2, {0x83, 0x9A, 0x00, 0xC0, 0x4F, 0xD9, 0x18, 0xD0}}
ole_IID_IDragSourceHelper2 := win.GUID{0x83E07D0D, 0x0C5F, 0x4163, {0xBF, 0x1A, 0x60, 0xB2, 0x74, 0x05, 0x1E, 0x40}}

ole_IEnumFORMATETC :: struct {
	using vtbl: ^ole_IEnumFORMATETC_Vtbl,
}

ole_IEnumFORMATETC_Vtbl :: struct {
	using iunknown: win.IUnknown_VTable,
	Next:           proc "system" (this: ^ole_IEnumFORMATETC, celt: u32, rgelt: [^]ole_FORMATETC, fetched: ^u32) -> win.HRESULT,
	Skip:           proc "system" (this: ^ole_IEnumFORMATETC, celt: u32) -> win.HRESULT,
	Reset:          proc "system" (this: ^ole_IEnumFORMATETC) -> win.HRESULT,
	Clone:          proc "system" (this: ^ole_IEnumFORMATETC, out: ^^ole_IEnumFORMATETC) -> win.HRESULT,
}

ole_IDataObject :: struct {
	using vtbl: ^ole_IDataObject_Vtbl,
}

ole_IDataObject_Vtbl :: struct {
	using iunknown:        win.IUnknown_VTable,
	GetData:               proc "system" (this: ^ole_IDataObject, format: ^ole_FORMATETC, medium: ^ole_STGMEDIUM) -> win.HRESULT,
	GetDataHere:           proc "system" (this: ^ole_IDataObject, format: ^ole_FORMATETC, medium: ^ole_STGMEDIUM) -> win.HRESULT,
	QueryGetData:          proc "system" (this: ^ole_IDataObject, format: ^ole_FORMATETC) -> win.HRESULT,
	GetCanonicalFormatEtc: proc "system" (this: ^ole_IDataObject, format_in: ^ole_FORMATETC, format_out: ^ole_FORMATETC) -> win.HRESULT,
	SetData:               proc "system" (this: ^ole_IDataObject, format: ^ole_FORMATETC, medium: ^ole_STGMEDIUM, release: win.BOOL) -> win.HRESULT,
	EnumFormatEtc:         proc "system" (this: ^ole_IDataObject, direction: u32, out: ^^ole_IEnumFORMATETC) -> win.HRESULT,
	DAdvise:               proc "system" (this: ^ole_IDataObject, format: ^ole_FORMATETC, flags: u32, sink: rawptr, connection: ^u32) -> win.HRESULT,
	DUnadvise:             proc "system" (this: ^ole_IDataObject, connection: u32) -> win.HRESULT,
	EnumDAdvise:           proc "system" (this: ^ole_IDataObject, out: ^rawptr) -> win.HRESULT,
}

ole_IDropSource :: struct {
	using vtbl: ^ole_IDropSource_Vtbl,
}

ole_IDropSource_Vtbl :: struct {
	using iunknown:    win.IUnknown_VTable,
	QueryContinueDrag: proc "system" (this: ^ole_IDropSource, escape_pressed: win.BOOL, key_state: u32) -> win.HRESULT,
	GiveFeedback:      proc "system" (this: ^ole_IDropSource, effect: u32) -> win.HRESULT,
}

ole_IDropTarget :: struct {
	using vtbl: ^ole_IDropTarget_Vtbl,
}

ole_IDropTarget_Vtbl :: struct {
	using iunknown: win.IUnknown_VTable,
	DragEnter:      proc "system" (this: ^ole_IDropTarget, data: ^ole_IDataObject, key_state: u32, pt: ole_POINTL, effect: ^u32) -> win.HRESULT,
	DragOver:       proc "system" (this: ^ole_IDropTarget, key_state: u32, pt: ole_POINTL, effect: ^u32) -> win.HRESULT,
	DragLeave:      proc "system" (this: ^ole_IDropTarget) -> win.HRESULT,
	Drop:           proc "system" (this: ^ole_IDropTarget, data: ^ole_IDataObject, key_state: u32, pt: ole_POINTL, effect: ^u32) -> win.HRESULT,
}

ole_IDropTargetHelper :: struct {
	using vtbl: ^ole_IDropTargetHelper_Vtbl,
}

ole_IDropTargetHelper_Vtbl :: struct {
	using iunknown: win.IUnknown_VTable,
	DragEnter:      proc "system" (this: ^ole_IDropTargetHelper, target: win.HWND, data: ^ole_IDataObject, pt: ^win.POINT, effect: u32) -> win.HRESULT,
	DragLeave:      proc "system" (this: ^ole_IDropTargetHelper) -> win.HRESULT,
	DragOver:       proc "system" (this: ^ole_IDropTargetHelper, pt: ^win.POINT, effect: u32) -> win.HRESULT,
	Drop:           proc "system" (this: ^ole_IDropTargetHelper, data: ^ole_IDataObject, pt: ^win.POINT, effect: u32) -> win.HRESULT,
	Show:           proc "system" (this: ^ole_IDropTargetHelper, show: win.BOOL) -> win.HRESULT,
}

ole_IDragSourceHelper2 :: struct {
	using vtbl: ^ole_IDragSourceHelper2_Vtbl,
}

ole_IDragSourceHelper2_Vtbl :: struct {
	using iunknown:       win.IUnknown_VTable,
	InitializeFromBitmap: proc "system" (this: ^ole_IDragSourceHelper2, image: ^ole_SHDRAGIMAGE, data: ^ole_IDataObject) -> win.HRESULT,
	InitializeFromWindow: proc "system" (this: ^ole_IDragSourceHelper2, window: win.HWND, pt: ^win.POINT, data: ^ole_IDataObject) -> win.HRESULT,
	SetFlags:             proc "system" (this: ^ole_IDragSourceHelper2, flags: u32) -> win.HRESULT,
}

@(default_calling_convention = "system")
foreign ole_ole32 {
	@(link_name = "OleInitialize")
	ole_OleInitialize :: proc(reserved: rawptr) -> win.HRESULT ---
	@(link_name = "OleUninitialize")
	ole_OleUninitialize :: proc() ---
	@(link_name = "RegisterDragDrop")
	ole_RegisterDragDrop :: proc(window: win.HWND, target: ^ole_IDropTarget) -> win.HRESULT ---
	@(link_name = "RevokeDragDrop")
	ole_RevokeDragDrop :: proc(window: win.HWND) -> win.HRESULT ---
	@(link_name = "DoDragDrop")
	ole_DoDragDrop :: proc(data: ^ole_IDataObject, source: ^ole_IDropSource, ok_effects: u32, effect: ^u32) -> win.HRESULT ---
	@(link_name = "ReleaseStgMedium")
	ole_ReleaseStgMedium :: proc(medium: ^ole_STGMEDIUM) ---
	@(link_name = "OleGetClipboard")
	ole_OleGetClipboard :: proc(data: ^^ole_IDataObject) -> win.HRESULT ---
	@(link_name = "OleSetClipboard")
	ole_OleSetClipboard :: proc(data: ^ole_IDataObject) -> win.HRESULT ---
	@(link_name = "CreateStreamOnHGlobal")
	ole_CreateStreamOnHGlobal :: proc(memory: win.HGLOBAL, delete_on_release: win.BOOL, stream: ^^win.IStream) -> win.HRESULT ---
	@(link_name = "GetHGlobalFromStream")
	ole_GetHGlobalFromStream :: proc(stream: ^win.IStream, memory: ^win.HGLOBAL) -> win.HRESULT ---
}

@(default_calling_convention = "system")
foreign ole_shell32 {
	@(link_name = "SHCreateStdEnumFmtEtc")
	ole_SHCreateStdEnumFmtEtc :: proc(count: u32, formats: [^]ole_FORMATETC, out: ^^ole_IEnumFORMATETC) -> win.HRESULT ---
}

@(default_calling_convention = "system")
foreign ole_shlwapi {
	@(link_name = "SHCreateMemStream")
	ole_SHCreateMemStream :: proc(data: [^]u8, size: u32) -> ^win.IStream ---
}

ole_succeeded :: #force_inline proc "contextless" (hr: win.HRESULT) -> bool {
	return hr >= 0
}

ole_release :: proc "contextless" (object: rawptr) {
	if object != nil {
		unknown := cast(^win.IUnknown)object
		unknown->Release()
	}
}
