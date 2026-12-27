package uitest

import "base:intrinsics"
import "core:sync"
import win "core:sys/windows"
import "core:time"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	QueryThreadCycleTime :: proc(thread: win.HANDLE, cycles: ^u64) -> win.BOOL ---
}

CALIBRATION :: 20 * time.Millisecond

@(private = "file")
calibrated: sync.Once

@(private = "file")
cycles_per_ns: f64

thread_cpu :: proc() -> time.Duration {
	sync.once_do(&calibrated, proc() {
		start := time.tick_now()
		first := intrinsics.read_cycle_counter()
		for time.tick_since(start) < CALIBRATION {}
		cycles := intrinsics.read_cycle_counter() - first
		cycles_per_ns = f64(cycles) / f64(time.tick_since(start))
	})
	cycles: u64
	if !QueryThreadCycleTime(win.GetCurrentThread(), &cycles) do return 0
	return time.Duration(f64(cycles) / cycles_per_ns)
}
