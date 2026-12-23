package app_tests

import "core:testing"
import app ".."

@(test)
a_script_without_a_sandbox_never_opens :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	state.options.harness = "smoke.kscript"
	testing.expect_value(t, app.start(state), app.EXIT_USAGE)
}
