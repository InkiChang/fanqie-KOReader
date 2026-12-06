local T = require("tap")
local Progress = require("fanqie.progress")

T.test("normalizes official progress response", function(t)
    t:eq(#Progress.records({ data = {
        { book_id = "book-1", item_id = "chapter-8", index = 7, read_progress = 0.42 },
    } }), 1, "unwraps progress list")

    local records = Progress.records({
        data = {
            ["book-2"] = { item_id = "chapter-12", index = 11, read_progress = 4200 },
        },
    })
    t:eq(#records, 1, "unwraps progress map")
    t:eq(tostring(Progress.book_id(records[1])), "book-2", "keeps map book id")
    t:eq(tostring(Progress.item_id(records[1])), "chapter-12", "reads item id from map")
    t:eq(Progress.index(records[1]), 11, "reads chapter index")
    t:eq(Progress.read_progress(records[1]), 0.42, "normalizes 0..10000 progress")

    local zero = { book_id = "book-3", item_id = "0", read_progress = 0 }
    t:ok(Progress.item_id(zero) == nil, "zero item id falls back safely")
    t:eq(Progress.read_progress({ read_progress = 65 }), 0.65, "normalizes percentage progress")
end)
