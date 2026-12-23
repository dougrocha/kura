package net_tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import "core:time"
import "../../model"
import net ".."

@(private = "file")
silent_server :: proc(t: ^testing.T) -> (listener: win.SOCKET, port: u16) {
	started: win.WSADATA
	win.WSAStartup(0x202, &started)
	listener = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP)
	at := win.sockaddr_in {
		sin_family = win.ADDRESS_FAMILY(win.AF_INET),
		sin_addr   = win.in_addr{s_addr = transmute(u32)[4]u8{127, 0, 0, 1}},
	}
	size := i32(size_of(at))
	testing.expect_value(t, win.bind(listener, cast(^win.SOCKADDR_STORAGE_LH)&at, size), 0)
	testing.expect_value(t, win.listen(listener, 64), 0)
	testing.expect_value(t, win.getsockname(listener, cast(^win.SOCKADDR_STORAGE_LH)&at, &size), 0)
	return listener, u16(at.sin_port)
}

@(test)
closing_never_waits_for_a_silent_server :: proc(t: ^testing.T) {
	listener, port := silent_server(t)
	defer win.closesocket(listener)
	answers := new(int, runtime.heap_allocator())
	defer free(answers, runtime.heap_allocator())
	c: net.Client
	testing.expect(t, net.client_init(&c, {post = proc(user: rawptr, msg: model.Msg) {
			sync.atomic_add((^int)(user), 1)
			net.reply_free(msg_arena(msg))
		}, user = answers}))
	for generation in u64(1) ..= 8 do net.submit(&c, {generation = generation}, model.Get_Images{}, {host = "127.0.0.1", port = port})
	time.sleep(50 * time.Millisecond)
	started := time.tick_now()
	net.client_destroy(&c)
	testing.expectf(t, time.tick_since(started) < time.Second, "closing took %v", time.tick_since(started))
}

@(test)
an_answer_cut_short_of_its_length_is_a_failure :: proc(t: ^testing.T) {
	HEAD :: "HTTP/1.1 200 OK\r\ncontent-length: 100\r\nconnection: close\r\n"
	dir, err := os.make_directory_temp("", "kura-cut-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	listener, port := silent_server(t)
	defer win.closesocket(listener)
	h := harness_make(t, {}, {files_dir = dir})
	defer harness_free(h)
	Case :: struct {
		args:   model.Http_Args,
		answer: string,
	}
	cases := [?]Case {
		{model.Get_Images{}, HEAD + "content-type: application/json\r\n\r\n[]"},
		{model.Get_File{file_url = "/images/a/file", name = "cat", purpose = .Copy}, HEAD + "content-type: image/gif\r\n\r\nGIF89a"},
	}
	for c, i in cases {
		net.submit(&h.state.net, {generation = u64(i + 1)}, c.args, {host = "127.0.0.1", port = port})
		peer := win.accept(listener, nil, nil)
		asked: [2048]u8
		testing.expect(t, win.recv(peer, &asked, i32(len(asked)), 0) > 0)
		answer := transmute([]u8)c.answer
		testing.expect_value(t, win.send(peer, raw_data(answer), i32(len(answer)), 0), i32(len(answer)))
		win.closesocket(peer)
		msg, _ := next_reply(h)
		_, failed := msg.(model.Request_Failed)
		testing.expectf(t, failed, "half an answer to %v gave %v", c.args, msg)
		net.reply_free(msg_arena(msg))
	}
}

@(test)
a_pairing_link_stays_open_until_it_is_stopped_or_the_server_hangs_up :: proc(t: ^testing.T) {
	ANSWER :: "HTTP/1.1 200 OK\r\ncontent-type: application/x-ndjson\r\ntransfer-encoding: chunked\r\n\r\n29\r\n{\"link\":\"kura://pair?address=a:1&key=b\"}\n\r\n"
	listener, port := silent_server(t)
	defer win.closesocket(listener)
	h := harness_make(t, {}, {})
	defer harness_free(h)
	for by_us, i in ([2]bool{true, false}) {
		tag := model.Request_Tag{call = model.Post_Sync_Pairing, generation = u64(i + 1)}
		net.submit(&h.state.net, tag, model.Post_Sync_Pairing{}, {host = "127.0.0.1", port = port})
		peer := win.accept(listener, nil, nil)
		asked: [2048]u8
		testing.expect(t, win.recv(peer, &asked, i32(len(asked)), 0) > 0)
		answer := transmute([]u8)string(ANSWER)
		testing.expect_value(t, win.send(peer, raw_data(answer), i32(len(answer)), 0), i32(len(answer)))

		msg, _ := next_reply(h)
		started, shown := msg.(model.Pairing_Started)
		testing.expectf(t, shown, "wanted the link, got %v", msg)
		testing.expect_value(t, started.link, "kura://pair?address=a:1&key=b")
		shut := msg_arena(msg)
		virtual.arena_destroy(shut)

		if by_us {
			net.stop(&h.state.net, model.Post_Sync_Pairing, 7)
			net.stop(&h.state.net, model.Get_Images, tag.generation)
			net.stop(&h.state.net, model.Post_Sync_Pairing, tag.generation)
			testing.expect(t, win.recv(peer, &asked, i32(len(asked)), 0) <= 0, "the connection stays open")
		}
		win.closesocket(peer)
		msg, _ = next_reply(h)
		failed, ended := msg.(model.Request_Failed)
		testing.expectf(t, ended, "wanted the end, got %v", msg)
		testing.expect_value(t, failed.error.code, by_us ? "cancelled" : "hung_up")
		testing.expect(t, shut.curr_block == nil, "nothing is written into a link's memory once its owner is done with it")
		net.reply_free(shut)
		net.reply_free(msg_arena(msg))
	}
}
