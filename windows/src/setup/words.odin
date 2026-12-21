package setup

import "core:fmt"

REMOVE :: "Remove Kura from this PC?\n\nKura closes if it's open. Your images and settings stay where they are."

REMOVED :: "Kura was removed from this PC.\n\nYour images and settings are where they were."

NOT_INSTALLED :: "Kura isn't installed on this PC."

OPEN_NOW :: "Open it now?"

STILL_OPEN :: "Kura is still open. To use the new version, click Relaunch in Kura, or quit Kura and open it again."

installed_words :: proc(done: Installed, version: string) -> string {
	return fmt.tprintf("Kura %s is installed.\n\n%s", version, done.was_open ? STILL_OPEN : OPEN_NOW)
}

removed_words :: proc(found: bool, problem: string) -> string {
	if problem != "" do return problem
	return found ? REMOVED : NOT_INSTALLED
}
