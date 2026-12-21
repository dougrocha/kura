package app

import "veil:ui"

popups_draw :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	settings_card(app, c, frame)
	for i := 0; i < len(app.model.popups.sheets); i += 1 {
		sheet := app.model.popups.sheets[i]
		switch sheet.kind {
		case .Pairing:
			pairing_sheet(app, c)
		case .Enter_Address:
			address_sheet(app, c)
		case .Device_Details:
			device_details(app, c, sheet.fingerprint)
		case .Edit_Caption:
			caption_sheet(app, c, sheet.key)
		case .Confirm_Delete:
			delete_sheet(app, c, sheet.key)
		case .Replace_Text:
			replace_sheet(app, c, sheet.key)
		}
	}
	drop_overlay(app, c, frame)
	pairing_follow(app, c)
	link_prompt(app, c)
}
