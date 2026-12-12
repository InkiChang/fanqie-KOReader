local T = require("tap")
local Progress = require("fanqie.progress")

T.test("normalizes official progress response", function(t)
    t:eq(#Progress.records({ data = {
        { book_id = "book-1", item_id = "chapter-8", index = 0, read_progress = 4200 },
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
    t:eq(Progress.read_progress({ read_progress = 1 }), 0.0001, "one basis point is not completion")
    t:eq(Progress.read_progress({ read_progress = 0 }), 0)
    t:eq(Progress.read_progress({ read_progress = 10000 }), 1)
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

T.test("refresh resolves the progress item instead of treating index zero as chapter one", function(t)
    local client = shelf_client({ data = {
        { book_id = "123", item_id = "chapter-588", index = "0", read_progress = 8189 },
        { book_id = "456", item_id = "chapter-928", index = "0", read_progress = 8754 },
    } }, { { book_id = "123" }, { book_id = "456" } }, {
        { book_id = "123", item_id = "chapter-588", real_chapter_order = "588", serial_count = 718 },
        { book_id = "456", item_id = "chapter-928", real_chapter_order = 928, serial_count = 1060 },
    })
    local books = Bookshelf.get_shelf({ client = client }, true)
    t:eq(client.requested_books[1].item_id, "chapter-588")
    t:eq(books[1].item_id, "chapter-588")
    t:eq(books[1].read_chapters, 588)
    t:eq(books[1].progress, 0.8189)
    t:eq(books[1].progress_known, true)
    t:eq(books[2].read_chapters, 928)
    t:eq(books[2].progress, 0.8754)
end)

T.test("missing personal progress is unknown even when metadata returns chapter one", function(t)
    local client = shelf_client({ data = {} }, { { book_id = "123" } }, {
        { book_id = "123", item_id = "chapter-1", real_chapter_order = 1, index = 1, serial_count = 100 },
        { book_id = "456", real_chapter_order = 78, serial_count = 100 },
        { book_id = "789", serial_count = 100 },
    })
    local books = Bookshelf.get_shelf({ client = client }, true)
    t:eq(books[1].read_chapters, 0)
    t:eq(books[1].progress_known, false)
    t:eq(books[1].item_id, nil)
    t:eq(books[2].read_chapters, 0)
    t:eq(books[3].read_chapters, 0)
    t:eq(books[3].progress, 0)
end)

T.test("shelf chapter id survives missing web progress", function(t)
    local client = shelf_client({ data = {} }, {
        { book_id = "123", item_id = "chapter-78" },
    }, { { book_id = "123", item_id = "chapter-78", real_chapter_order = 78, serial_count = 100 } })
    local book = Bookshelf.get_shelf({ client = client }, true)[1]
    t:eq(client.requested_books[1].item_id, "chapter-78")
    t:eq(book.item_id, "chapter-78")
    t:eq(book.read_chapters, 78)
    t:eq(book.progress, 0.78)
end)

T.test("unrelated chapter metadata never overrides a personal progress item", function(t)
    local client = shelf_client({ data = {
        { book_id = "123", item_id = "chapter-78", index = 0, read_progress = 7800 },
    } }, { { book_id = "123" } }, {
        { book_id = "123", item_id = "chapter-1", real_chapter_order = 1, serial_count = 100 },
    })
    local book = Bookshelf.get_shelf({ client = client }, true)[1]
    t:eq(book.item_id, "chapter-78")
    t:eq(book.read_chapters, 0, "do not invent a chapter ordinal")
    t:eq(book.progress, 0.78, "preserve the verified whole-book fraction")
end)

T.test("failed progress response cannot overwrite shelf cache", function(t)
    local client = shelf_client({ code = -1, message = "请先登录", data = {} }, { { book_id = "123" } }, {})
    local ok, err = pcall(function() Bookshelf.get_shelf({ client = client }, true) end)
    t:ok(not ok, "login-required progress response raises")
    t:ok(type(err) == "table" and err.auth_expired == true,
        "login-required progress response is identifiable")
    t:eq(client.requested_books, nil)
end)

T.test("legacy progress writes are blocked at the API boundary", function(t)
    local requests = 0
    local client = {
        post_json = function()
            requests = requests + 1
            return { code = 0 }
        end,
    }
    local ClientModule = require("fanqie.client")
    setmetatable(client, { __index = ClientModule })
    t:eq(client.progress_upload_enabled, true)
    for _, value in ipairs({ 0, 0.8754, 1, 8754, 10000 }) do
        local ok, err = pcall(function()
            client:update_read_progress("123", "chapter-8", 7, value)
        end)
        t:ok(not ok and tostring(err):find("Legacy", 1, true), "explicitly refuses old upload format")
    end
    t:eq(requests, 0, "no cloud writes, including legacy retry calls")
end)

T.test("reader progress hooks leave pending uploads idle", function(t)
    local state = require("fanqie.state")
    local UIManager = require("ui/uimanager")
    local Async = require("fanqie.async")
    local old_book, old_chapters, old_index = state.current_book, state.current_chapters, state.current_chapter_index
    local old_schedule, old_run = UIManager.scheduleIn, Async.run
    local old_pending, old_pending_list = state.getPendingProgress, state.getPendingProgressList
    local attempts = 0
    local function unexpected()
        attempts = attempts + 1
        error("read-only progress must not schedule or retry uploads")
    end
    local ok, err = pcall(function()
        local plugin = dofile(__FANQIE_REPO_ROOT .. "/src/fanqie.koplugin/main.lua")
        local navigation = require("fanqie.reader_navigation")
        local getter_context = {
            ui = { view = { state = { page = 10 } },
                state = nil,
                document = { getPageCount = function() return 20 end } },
        }
        t:eq(plugin.getCurrentPageProgress(getter_context), 0.5,
            "main's effective getter uses the reader view page")
        getter_context.ui.view.state.page = nil
        t:eq(plugin.getCurrentPageProgress(getter_context), 0,
            "missing page state cannot fabricate page one")
        state.current_book = { book_id = "123" }
        state.current_chapters = { { itemId = "chapter-8" } }
        state.current_chapter_index = 1
        UIManager.scheduleIn, Async.run = unexpected, unexpected
        state.getPendingProgress, state.getPendingProgressList = unexpected, unexpected
        local context = { client = setmetatable({}, { __index = Client }), getCurrentPageProgress = unexpected }
        for _, module in ipairs({ plugin, navigation }) do
            module.syncCurrentProgress(context)
            module.retryPendingProgress(context)
        end
    end)
    state.current_book, state.current_chapters, state.current_chapter_index = old_book, old_chapters, old_index
    UIManager.scheduleIn, Async.run = old_schedule, old_run
    state.getPendingProgress, state.getPendingProgressList = old_pending, old_pending_list
    t:ok(ok, tostring(err))
    t:eq(attempts, 0)
end)
