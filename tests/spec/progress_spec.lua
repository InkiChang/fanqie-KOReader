local T = require("tap")
local Progress = require("fanqie.progress")

T.test("normalizes official progress response", function(t)
    t:eq(#Progress.records({ data = {
        { book_id = "book-1", item_id = "chapter-8", index = 7, read_progress = 0.42 },
    } }), 1, "unwraps progress list")

    local records = Progress.records({
        data = {
            ["7240000000000000002"] = { item_id = "chapter-12", index = 11, read_progress = 4200 },
        },
    })
    t:eq(#records, 1, "unwraps progress map")
    t:eq(tostring(Progress.book_id(records[1])), "7240000000000000002", "keeps map book id")
    t:eq(tostring(Progress.item_id(records[1])), "chapter-12", "reads item id from map")
    t:eq(Progress.index(records[1]), 11, "reads chapter index")
    t:eq(Progress.read_progress(records[1]), 0.42, "normalizes 0..10000 progress")

    local zero = { book_id = "book-3", item_id = "0", read_progress = 0 }
    t:ok(Progress.item_id(zero) == nil, "zero item id falls back safely")
    t:eq(Progress.read_progress({ read_progress = 6500 }), 0.65, "normalizes 0..10000 progress")
    t:eq(Progress.index({ index = 0, real_chapter_order = 9 }), 0, "keeps zero-based index")
end)

T.test("chapter ordinal is not a zero-based index", function(t)
    t:eq(Progress.index({ real_chapter_order = 1 }), nil)
    t:eq(Progress.index({ real_chapter_order = 78 }), nil)
    t:eq(#Progress.records({ data = { metadata = { item_id = "ignored" } } }), 0)
    t:eq(#Progress.records({ code = -1, data = { { book_id = "123", index = 0 } } }), 0)
end)

local Bookshelf = require("fanqie.bookshelf")
local Client = require("fanqie.client")
local function shelf_client(progress, shelf, detail)
    local client = Client:new({ get = function(_, _, default) return default end })
    client.fetch_shelf_info = function() return { data = { book_shelf_info = shelf } } end
    client.fetch_read_progress = function() return progress end
    client.post_json = function(_, _, body)
        client.requested_books = body.books
        return { data = { detail_list = detail } }
    end
    return client
end

T.test("refresh retains official chapter and computes whole-book fraction", function(t)
    local client = shelf_client({ data = {
        { book_id = "123", item_id = "chapter-78", index = 77, read_progress = 0.5 },
    } }, { { book_id = "123" } }, {
        { book_id = "123", item_id = "0", real_chapter_order = 1, serial_count = 100 },
    })
    local book = Bookshelf.get_shelf({ client = client }, true)[1]
    t:eq(client.requested_books[1].item_id, "chapter-78")
    t:eq(book.item_id, "chapter-78")
    t:eq(book.read_chapters, 78)
    t:eq(book.progress, 0.775)
end)

T.test("missing progress does not turn chapter one into chapter two", function(t)
    local client = shelf_client({ data = {} }, { { book_id = "123" } }, {
        { book_id = "123", real_chapter_order = 1, index = 1, serial_count = 100 },
        { book_id = "456", real_chapter_order = 78, serial_count = 100 },
        { book_id = "789", serial_count = 100 },
    })
    local books = Bookshelf.get_shelf({ client = client }, true)
    t:eq(books[1].read_chapters, 1)
    t:eq(books[2].read_chapters, 78)
    t:eq(books[3].read_chapters, 0)
    t:eq(books[3].progress, 0)
end)

T.test("shelf chapter id survives missing web progress", function(t)
    local client = shelf_client({ data = {} }, {
        { book_id = "123", item_id = "chapter-78" },
    }, { { book_id = "123", real_chapter_order = 78, serial_count = 100 } })
    local book = Bookshelf.get_shelf({ client = client }, true)[1]
    t:eq(client.requested_books[1].item_id, "chapter-78")
    t:eq(book.item_id, "chapter-78")
end)

T.test("failed progress response cannot overwrite shelf cache", function(t)
    local client = shelf_client({ code = -1, message = "请先登录", data = {} }, { { book_id = "123" } }, {})
    local ok, err = pcall(function() Bookshelf.get_shelf({ client = client }, true) end)
    t:ok(not ok, "login-required progress response raises")
    t:ok(type(err) == "table" and err.auth_expired == true,
        "login-required progress response is identifiable")
    t:eq(client.requested_books, nil)
end)

T.test("progress upload uses the official 0..10000 unit", function(t)
    local captured
    local client = {
        post_json = function(_, _, body)
            captured = body
            return { code = 0 }
        end,
    }
    local ClientModule = require("fanqie.client")
    setmetatable(client, { __index = ClientModule })
    client:update_read_progress("123", "chapter-8", 7, 0.8754)
    t:eq(captured.read_progress, 8754, "fraction is converted before upload")
    client:update_read_progress("123", "chapter-8", 7, 8754)
    t:eq(captured.read_progress, 8754, "already scaled value is preserved")
end)
