// Keep layout reservations and input handling stable while hiding only the thumb.
fn showScrollbar(self: *ScrollAreaWidget, direction: dvui.enums.Direction, bar_id: ?dvui.Id) bool {
    const overflow = switch (direction) {
        .vertical => self.si.vertical != .none and self.si.virtual_size.h > self.si.viewport.h + 0.001,
        .horizontal => self.si.horizontal != .none and self.si.virtual_size.w > self.si.viewport.w + 0.001,
    };
    if (!overflow) return false;
    // A dragged thumb remains visible until release, even outside its viewport.
    if (bar_id) |id| if (dvui.captured(id)) return true;
    const window = dvui.currentWindow();
    return self.hbox.data().borderRectScale().r.contains(window.mouse_pt) and
        dvui.clipGet().contains(window.mouse_pt) and
        window.subwindows.windowFor(window.mouse_pt) == dvui.subwindowCurrentId();
}

pub const zushell_hover_scrollbars_patch = true;
