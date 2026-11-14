    for (batches.items, 0..) |batch, batch_index| {
        const end = if (batch_index + 1 < batches.items.len) batches.items[batch_index + 1].start else tri.indices.len;
        var run = tri;
        run.indices = tri.indices[batch.start..end];
        try renderTriangles(run, batch.texture);
    }
