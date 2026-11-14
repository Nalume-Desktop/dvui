    const font_epoch = dvui.currentWindow().font_epoch;
    const epoch_old = dvui.dataGetPtrDefault(null, self.wd.id, "_font_epoch", u64, font_epoch);
    if (epoch_old.* != font_epoch) {
        self.cache_layout = false;
        self.state.sel_start_r = .{};
        self.state.sel_end_r = .{};
        self.state.click_num_pt = .{};
        inline for (.{ "__byte_pos", "__line_ascents", "_sel_start_r", "_sel_end_r", "_sel_move_cursor_updown_pt", "_click_num_pt" }) |key|
            dvui.dataRemove(null, self.wd.id, key);
    }
    epoch_old.* = font_epoch;
