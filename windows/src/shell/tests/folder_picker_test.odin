#+build windows
package shell_tests

import "core:testing"
import shell ".."

@(test)
a_closed_picker_never_opens :: proc(t: ^testing.T) {
	picker: shell.Picker
	shell.picker_close(&picker)
	testing.expect(t, !shell.picker_open(&picker, {}, nil, nil))
	testing.expect(t, !picker.busy)
}
