#+build windows
package probe_tray

import "core:fmt"
import "core:os"
import "core:time"
import win "core:sys/windows"
import "core:thread"
import "../../tools/verify"

main :: proc() {
	SetErrorMode(NO_CRASH_DIALOGS)
	SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	if len(os.args) > 1 {
		if os.args[1] != "--inside" {
			usage()
			os.exit(2)
		}
		os.exit(inside_main())
	}
	thread.create_and_start(proc() {
		time.sleep(4 * time.Minute)
		fmt.println("FAIL  the probe did not finish in time")
		os.exit(3)
	})
	r: verify.Report
	code, problem := run_inside()
	verify.expect(&r, code == 0 && problem == "", "tray checks in a private window station exited with %d%s", code, problem)

	before := real_registry()
	root := test_root()
	registry_checks(&r, root)
	refused_write_checks(&r, root)
	handover_checks(&r, root)
	remove_test_root(&r, root)
	verify.expect(&r, real_registry() == before, "the real Run key, its Task Manager switches and the real kura:// class are unchanged")
	os.exit(verify.summary(&r) ? 0 : 1)
}
