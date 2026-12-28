package app

import "veil:ui"

DROP_LABEL :: "Drop to add"

DROP_OVERLAY := ui.id_root("drop overlay")

drop_overlay :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	if !c.drop_active do return
	colors, metrics := &c.theme.colors, &c.theme.metrics
	gap, top := metrics.pane_gap, metrics.title_bar_height
	style := ui.Float_Style {
		layer  = .Drag,
		anchor = ui.anchor_window({0.5, 0}, {0, top}, gap),
		enter  = ui.ANIM_NORMAL,
		exit   = ui.ANIM_EXIT,
		inert  = true,
	}
	style.width = ui.dip(ui.to_dip(c, frame.size.x) - 2 * gap)
	style.height = ui.dip(ui.to_dip(c, frame.size.y) - top - gap)
	style.align, style.justify = .Center, .Center
	if ui.float(c, DROP_OVERLAY, style) {
		area := ui.parent_box(c)
		area.paint = {
			fill         = ui.color_alpha(colors.accent, 0.08),
			stroke       = colors.accent,
			stroke_width = 2,
			radii        = metrics.pane_radius,
		}
		ui.box_describe(area, .Group, DROP_LABEL)
		if ui.row(c, {gap = 8, align = .Center, pad = ui.pad_xy(14, 8)}) {
			card := ui.parent_box(c)
			card.paint = {
				fill         = colors.popup,
				stroke       = colors.popup_border,
				stroke_width = 1,
				radii        = 8,
			}
			ui.icon(c, ui.ICON_ADD, 14, .Accent)
			ui.label(c, DROP_LABEL, .Strong)
		}
	}
}
