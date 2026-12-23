package updates_tests

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import updates ".."
import "../../setup"

@(private = "file")
BUILD :: 7

@(private = "file")
NOT_A_PROGRAM :: "only the bytes of an update"

@(private = "file")
fetched :: proc(t: ^testing.T, shop: ^Shop, latest: string) -> (reached: bool, problem: string) {
	feed, opened := shop_open(shop, latest, transmute([]u8)string(NOT_A_PROGRAM))
	if !testing.expect(t, opened) do return
	defer shop_close(shop)
	f := updates.Fetch {
		source = {build = BUILD, feed = feed},
	}
	return updates.fetch(&f)
}

@(private = "file")
offer :: proc(build: int, setup := NOT_A_PROGRAM) -> string {
	return latest_text(release_of(build, transmute([]u8)setup))
}

@(test)
the_same_or_an_older_build_is_left_alone :: proc(t: ^testing.T) {
	for build in ([?]int{BUILD, BUILD - 1, 1}) {
		shop: Shop
		reached, problem := fetched(t, &shop, offer(build))
		testing.expect(t, reached)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, shop.asked, 1)
	}
}

@(test)
only_the_file_the_release_describes_is_run :: proc(t: ^testing.T) {
	shop: Shop
	_, problem := fetched(t, &shop, offer(BUILD + 1))
	testing.expect_value(t, problem, updates.NOT_INSTALLED)
	testing.expect_value(t, shop.asked, 2)

	for other in ([?]string{"only the bytes of an UPDATE", "only the bytes", NOT_A_PROGRAM + " and more"}) {
		shop = {}
		_, problem = fetched(t, &shop, offer(BUILD + 1, other))
		testing.expectf(t, problem == updates.DAMAGED, "%q: %s", other, problem)
	}
}

@(test)
a_download_that_stops_partway_is_not_run :: proc(t: ^testing.T) {
	shop: Shop
	feed, opened := shop_open(&shop, offer(BUILD + 1), transmute([]u8)string(NOT_A_PROGRAM))
	if !testing.expect(t, opened) do return
	defer shop_close(&shop)
	sync.atomic_store(&shop.promised, len(NOT_A_PROGRAM) + 100)
	f := updates.Fetch {
		source = {build = BUILD, feed = feed},
	}
	reached, problem := updates.fetch(&f)
	testing.expect(t, reached)
	testing.expect_value(t, problem, updates.CUT_OFF)
}

@(test)
a_download_stops_when_kura_quits :: proc(t: ^testing.T) {
	Run :: struct {
		fetch:   updates.Fetch,
		problem: string,
	}
	shop: Shop
	feed, opened := shop_open(&shop, offer(BUILD + 1), transmute([]u8)string(NOT_A_PROGRAM))
	if !testing.expect(t, opened) do return
	defer shop_close(&shop)
	sync.atomic_store(&shop.promised, len(NOT_A_PROGRAM) + 100)
	sync.atomic_store(&shop.stalls, true)
	run := Run{fetch = {source = {build = BUILD, feed = feed}}}
	worker := thread.create_and_start_with_poly_data(&run, proc(run: ^Run) {
		_, run.problem = updates.fetch(&run.fetch)
	})
	defer thread.destroy(worker)
	for sync.atomic_load(&shop.asked) < 2 && !thread.is_done(worker) do time.sleep(time.Millisecond)
	started := time.tick_now()
	updates.fetch_stop(&run.fetch)
	thread.join(worker)
	testing.expectf(t, time.tick_since(started) < 5 * time.Second, "stopping took %v", time.tick_since(started))
	testing.expect(t, run.problem != "")
}

@(test)
a_release_that_makes_no_sense_is_refused :: proc(t: ^testing.T) {
	good := release_of(BUILD + 1, transmute([]u8)string(NOT_A_PROGRAM))
	odd, huge, bare := good, good, good
	odd.tag = "v0.1.8/../x"
	huge.size = updates.SETUP_MOST + 1
	bare.sha256 = ""
	for latest in ([?]string{latest_text(odd), latest_text(huge), latest_text(bare), "{}", "<html>"}) {
		shop: Shop
		reached, problem := fetched(t, &shop, latest)
		testing.expect(t, !reached)
		testing.expect_value(t, problem, updates.UNREADABLE)
	}
}

@(test)
a_release_without_a_windows_app_changes_nothing :: proc(t: ^testing.T) {
	shop: Shop
	reached, problem := fetched(t, &shop, latest_text(release_of(BUILD + 1, nil), "Kura-Other.zip"))
	testing.expect(t, reached)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, shop.asked, 1)
}

@(test)
no_answer_and_a_missing_release_are_told_apart :: proc(t: ^testing.T) {
	shop: Shop
	feed, opened := shop_open(&shop, offer(BUILD), nil)
	if !testing.expect(t, opened) do return
	f := updates.Fetch {
		source = {build = BUILD, feed = feed},
	}
	f.source.feed.latest = "/elsewhere"
	reached, problem := updates.fetch(&f)
	testing.expect(t, !reached)
	testing.expect_value(t, problem, updates.UNAVAILABLE)
	shop_close(&shop)
	reached, problem = updates.fetch(&f)
	testing.expect(t, !reached)
	testing.expect_value(t, problem, updates.OFFLINE)
}

@(test)
only_an_installed_release_build_goes_online_and_only_to_github :: proc(t: ^testing.T) {
	place, _ := setup.place_default()
	installed := setup.join(place.folder, setup.APP_EXE)
	testing.expect_value(t, updates.source_for(0, installed), updates.Source{})
	testing.expect_value(t, updates.source_for(BUILD, `C:\elsewhere\kuraapp.exe`), updates.Source{})
	source := updates.source_for(BUILD, installed)
	testing.expect_value(t, source.build, BUILD)
	testing.expect(t, source.feed.secure && source.feed.asks == "api.github.com" && source.feed.downloads == "github.com")
}
