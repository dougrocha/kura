package verify

import "core:os"
import win "core:sys/windows"
import "vendor:directx/dxgi"

CASE_MEMORY :: 1 << 30

CASE_GPU_MEMORY :: 512 << 20

default_jobs :: proc() -> int {
	return jobs_for(os.get_processor_core_count(), free_memory(), free_gpu_memory())
}

jobs_for :: proc(cores: int, memory, gpu_memory: u64) -> int {
	return max(1, min(cores * 3 / 4, int(memory / CASE_MEMORY), int(gpu_memory / CASE_GPU_MEMORY)))
}

@(private = "file")
free_memory :: proc() -> u64 {
	status := win.MEMORYSTATUSEX {
		dwLength = size_of(win.MEMORYSTATUSEX),
	}
	win.GlobalMemoryStatusEx(&status)
	return status.ullAvailPhys
}

@(private = "file")
free_gpu_memory :: proc() -> (most: u64) {
	factory: ^dxgi.IFactory1
	if dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&factory)) != 0 do return
	defer factory->Release()
	adapter: ^dxgi.IAdapter1
	for i: u32 = 0; factory->EnumAdapters1(i, &adapter) == 0; i += 1 {
		defer adapter->Release()
		adapter3: ^dxgi.IAdapter3
		if adapter->QueryInterface(dxgi.IAdapter3_UUID, (^rawptr)(&adapter3)) != 0 do continue
		defer adapter3->Release()
		info: dxgi.QUERY_VIDEO_MEMORY_INFO
		if adapter3->QueryVideoMemoryInfo(0, .LOCAL, &info) != 0 do continue
		if info.Budget > info.CurrentUsage do most = max(most, info.Budget - info.CurrentUsage)
	}
	return
}
