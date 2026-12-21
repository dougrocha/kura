package app

import "../model"
import "../net"

net_endpoint :: proc(connection: model.Connection, target: net.Target) -> (e: net.Endpoint, err: model.Api_Error, ok: bool) {
	ready, is_ready := connection.(model.Ready)
	if !is_ready do return {}, {code = "unreachable", message = "Kura's server isn't running."}, false
	switch target {
	case .Library:
		if e, ok = net.parse_base_url(ready.url); !ok do return {}, {code = "bad_address", message = "Kura's server gave an address the app can't read."}, false
	case .Control:
		switch s in ready.sync {
		case model.Sync_Control:
			if e, ok = net.parse_control(s.address); !ok do return {}, {code = "bad_address", message = "Kura's sync server gave an address the app can't read."}, false
		case model.Sync_Off:
			return {}, {code = "sync_not_running", message = s.why != "" ? s.why : "Sync isn't running on this device."}, false
		}
	}
	return e, {}, true
}

http_effect :: proc(app: ^App, fx: model.Fx_Http) {
	endpoint, err, ok := net_endpoint(app.model.library.connection, net.target_of(fx.args))
	if ok do net.submit(&app.net, fx.tag, fx.args, endpoint)
	else do net.fail(&app.net, fx.tag, err)
}
