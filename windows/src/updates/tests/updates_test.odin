package updates_tests

import "core:sync"
import "core:testing"
import updates ".."
import "../../setup"

@(private = "file")
BUILD :: 7

@(private = "file")
NOT_A_PROGRAM :: "only the bytes of an update"

@(private = "file")
fetched :: proc(t: ^testing.T, shop: ^Shop, manifest: updates.Manifest) -> (reached: bool, problem: string) {
	feed, opened := shop_open(shop, manifest, transmute([]u8)string(NOT_A_PROGRAM))
	if !testing.expect(t, opened) do return
	defer shop_close(shop)
	f := updates.Fetch {
		source = {build = BUILD, feed = feed},
	}
	return updates.fetch(&f)
}

@(private = "file")
manifest_for :: proc(build: int, setup := NOT_A_PROGRAM) -> updates.Manifest {
	return updates.manifest_of(build, "abc123", transmute([]u8)setup)
}

@(test)
the_same_or_an_older_build_is_left_alone :: proc(t: ^testing.T) {
	for build in ([?]int{BUILD, BUILD - 1, 1}) {
		shop: Shop
		reached, problem := fetched(t, &shop, manifest_for(build))
		testing.expect(t, reached)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, shop.asked, 1)
	}
}

@(test)
only_the_file_the_manifest_describes_is_run :: proc(t: ^testing.T) {
	shop: Shop
	_, problem := fetched(t, &shop, manifest_for(BUILD + 1))
	testing.expect_value(t, problem, updates.NOT_INSTALLED)
	testing.expect_value(t, shop.asked, 2)

	for other in ([?]string{"only the bytes of an UPDATE", "only the bytes", NOT_A_PROGRAM + " and more"}) {
		shop = {}
		_, problem = fetched(t, &shop, manifest_for(BUILD + 1, other))
		testing.expectf(t, problem == updates.DAMAGED, "%q: %s", other, problem)
	}
}

@(test)
a_download_that_stops_partway_is_not_run :: proc(t: ^testing.T) {
	shop: Shop
	feed, opened := shop_open(&shop, manifest_for(BUILD + 1), transmute([]u8)string(NOT_A_PROGRAM))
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
a_manifest_that_names_another_file_is_refused :: proc(t: ^testing.T) {
	odd := manifest_for(BUILD + 1)
	odd.file = "..\\Kura-Setup-8.exe"
	huge := manifest_for(BUILD + 1)
	huge.size = updates.SETUP_MOST + 1
	bare := manifest_for(BUILD + 1)
	bare.sha256 = ""
	for manifest in ([?]updates.Manifest{odd, huge, bare, {}}) {
		shop: Shop
		reached, problem := fetched(t, &shop, manifest)
		testing.expect(t, !reached)
		testing.expect_value(t, problem, updates.UNREADABLE)
	}
}

@(test)
no_answer_and_a_missing_release_are_told_apart :: proc(t: ^testing.T) {
	shop: Shop
	feed, opened := shop_open(&shop, manifest_for(BUILD), nil)
	if !testing.expect(t, opened) do return
	f := updates.Fetch {
		source = {build = BUILD, feed = feed},
	}
	f.source.feed.folder = "/elsewhere/"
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
	testing.expect_value(t, updates.preview_for(0, installed), updates.Source{})
	testing.expect_value(t, updates.preview_for(BUILD, `C:\elsewhere\kuraapp.exe`), updates.Source{})
	source := updates.preview_for(BUILD, installed)
	testing.expect_value(t, source.build, BUILD)
	testing.expect(t, source.feed.secure && source.feed.host == "github.com")
}
