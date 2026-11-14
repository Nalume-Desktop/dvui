                errdefer { _ = c.FT_Done_Face(face); }
                var transform: c.FT_Matrix = .{
                    .xx = @intFromFloat(@round(source.matrix[0] * 65536)),
                    .xy = @intFromFloat(@round(source.matrix[1] * 65536)),
                    .yx = @intFromFloat(@round(source.matrix[2] * 65536)),
                    .yy = @intFromFloat(@round(source.matrix[3] * 65536)),
                };
                c.FT_Set_Transform(face, &transform, null);
