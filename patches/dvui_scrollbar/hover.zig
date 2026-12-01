// Keep layout reservations and input handling stable while hiding only the thumb.
fn showScrollbar(self: *ScrollAreaWidget, direction: dvui.enums.Direction, bar_id: ?dvui.Id) bool {
    const overflow = switch (direction) {
        .vertical => self.si.vertical != .none and self.si.virtual_size.h > self.si.viewport.h + 0.001,
        .horizontal => self.si.horizontal != .none and self.si.virtual_size.w > self.si.viewport.w + 0.001,
    };
    if (!overflow) return false;
    if (bar_id) |id| {
        const offset = switch (direction) {
            .vertical => self.si.viewport.y,
            .horizontal => self.si.viewport.x,
        };
        const previous = dvui.dataGet(null, id, "_last_scroll_offset", f32);
        dvui.dataSet(null, id, "_last_scroll_offset", offset);
        // A dragged thumb remains visible until release, even outside its viewport.
        if (dvui.captured(id)) return true;
        if (previous) |value| {
            if (@abs(offset - value) > 0.001) dvui.timer(id, 700_000);
        }
        // Keep keyboard and programmatic movement visible even away from the pointer.
        if ((dvui.timerGet(id) orelse 0) > 0) return true;
    }
    const window = dvui.currentWindow();
    return self.hbox.data().borderRectScale().r.contains(window.mouse_pt) and
        dvui.clipGet().contains(window.mouse_pt) and
        window.subwindows.windowFor(window.mouse_pt) == dvui.subwindowCurrentId();
}

pub const zushell_hover_scrollbars_patch = true;
