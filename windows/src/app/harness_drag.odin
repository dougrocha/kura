package app

import "core:fmt"
import "core:path/filepath"
import "../shell"
import "veil:uitest"

harness_drag_out :: proc(h: ^Harness, args: []string) -> uitest.Problem {
	app := h.app
	switch args[0] {
	case "drop":
		app.drag.files = proc(_: ^App, _: string, picture: Maybe(shell.Drag_Image)) -> shell.Drag_Result {
			return picture == nil ? .Failed : .Dropped
		}
	case "cancel", "none":
		app.drag.files = proc(_: ^App, _: string, _: Maybe(shell.Drag_Image)) -> shell.Drag_Result {
			return .Cancelled
		}
	case "own":
		app.drag.files = proc(app: ^App, path: string, _: Maybe(shell.Drag_Image)) -> shell.Drag_Result {
			object := shell.drag_data_object({path})
			return harness_offer(app, object, .Drop) ? .Dropped : .Refused
		}
	case:
		return fmt.tprintf("expected drop, cancel, own or none, got %q", args[0])
	}
	expected := len(args) == 2 ? args[1] : ""
	if (args[0] == "none") != (expected == "") do return "expected drag-out drop|cancel|own FILE, or drag-out none"
	dragged := fmt.tprint(filepath.base(app.drag.path))
	if !drag_run(app) do return expected == "" ? nil : fmt.tprintf("expected %q to be dragged, but nothing is", expected)
	if dragged != expected do return fmt.tprintf("expected %q to be dragged, got %q", expected, dragged)
	switch {
	case args[0] == "own" && app.drag.ended != .Refused:
		return "Kura took back its own picture"
	case app.drag.ended == .Failed:
		return "the drag has no picture"
	}
	return nil
}
