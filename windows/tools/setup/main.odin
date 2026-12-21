package setup_exe

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import "../../src/setup"

VERSION :: #config(KURA_VERSION, "0.0.0")

USAGE :: "usage: setup [--uninstall] [--quiet] [--folder <path> --start-menu <path> --registry <key under HKCU>]"

Options :: struct {
	uninstall:  bool,
	quiet:      bool,
	folder:     string,
	start_menu: string,
	registry:   string,
}

parse :: proc(args: []string) -> (o: Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		into: ^string
		switch args[i] {
		case setup.UNINSTALL_FLAG:
			o.uninstall = true
			continue
		case setup.QUIET_FLAG:
			o.quiet = true
			continue
		case setup.FOLDER_FLAG:
			into = &o.folder
		case setup.START_MENU_FLAG:
			into = &o.start_menu
		case setup.REGISTRY_FLAG:
			into = &o.registry
		case:
			return
		}
		i += 1
		if i >= len(args) do return
		into^ = args[i]
	}
	return o, true
}

place_of :: proc(o: Options) -> (setup.Place, bool) {
	if o.folder == "" && o.start_menu == "" && o.registry == "" do return setup.place_default()
	return setup.place_given(o.folder, o.start_menu, o.registry)
}

ask :: proc(text: string, kind: win.UINT) -> bool {
	answer := win.MessageBoxW(nil, win.utf8_to_wstring(text), win.L(setup.NAME), kind | win.MB_SETFOREGROUND)
	return answer == win.IDOK || answer == win.IDYES
}

tell :: proc(o: Options, text: string, icon: win.UINT) {
	if o.quiet {
		fmt.println(text)
	} else {
		ask(text, win.MB_OK | icon)
	}
}

run_install :: proc(o: Options, place: setup.Place, payload: setup.Payload) -> bool {
	done, problem := setup.install(payload, place, VERSION)
	if problem != "" {
		tell(o, problem, win.MB_ICONERROR)
		return false
	}
	switch {
	case o.quiet:
		fmt.printfln("Installed Kura %s in %s", VERSION, place.folder)
		if done.was_open do fmt.println(setup.STILL_OPEN)
	case done.was_open:
		tell(o, setup.installed_words(done, VERSION), win.MB_ICONINFORMATION)
	case ask(setup.installed_words(done, VERSION), win.MB_YESNO | win.MB_ICONINFORMATION):
		open_app(place)
	}
	return true
}

open_app :: proc(place: setup.Place) {
	app := setup.join(place.folder, setup.APP_EXE)
	win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(app), nil, win.utf8_to_wstring(place.folder), win.SW_SHOWNORMAL)
}

run_uninstall :: proc(o: Options, place: setup.Place) -> bool {
	if !o.quiet && !ask(setup.REMOVE, win.MB_OKCANCEL | win.MB_ICONQUESTION) do return true
	found, problem := setup.uninstall(place)
	tell(o, setup.removed_words(found, problem), problem == "" ? win.MB_ICONINFORMATION : win.MB_ICONERROR)
	return problem == ""
}

main :: proc() {
	o, ok := parse(os.args[1:])
	place: setup.Place
	if ok do place, ok = place_of(o)
	if !ok {
		tell(o, USAGE, win.MB_ICONERROR)
		os.exit(2)
	}
	payload, installs := setup.payload_own()
	done := o.uninstall || !installs ? run_uninstall(o, place) : run_install(o, place, payload)
	os.exit(done ? 0 : 1)
}
