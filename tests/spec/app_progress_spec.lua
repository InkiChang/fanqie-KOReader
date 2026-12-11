local T = require("tap")
local App = require("fanqie.app_progress")
local Client = require("fanqie.client")
local Bookshelf = require("fanqie.bookshelf")
local Progress = require("fanqie.progress")

local function client_with_web(records)
    local client = Client:new({ get = function(_, _, default) return default end })
    client.get_json = function() return { code = 0, data = records } end
    return client
end

T.test("App lookup preserves int64 IDs as JSON numbers without rounding", function(t)
    local url, query, body = App.build({ "7590666381444514329" }, "123", "456")
    t:eq(body, '{"book_ids":{"0":[7590666381444514329]}}')
    t:eq(url, App.URL .. "?" .. query)
    t:ok(query:find("device_platform=android", 1, true))
    for _, invalid in ipairs({ "0", "01", "1]}", "1e5", "9223372036854775808", 123 }) do
        t:ok(not pcall(App.build, { invalid }, "123", "456"), "reject unsafe or inexact IDs")
    end
end)

T.test("App progress accepts only requested novel positions and uses whole-book ratio", function(t)
    local records = App.records({ code = 0, data = {
        { book_id = "123", book_type = "0", item_id = "456", progress_rate = "0.3550", item_progress_rate = "16.8092" },
        { book_id = "789", book_type = "1", item_id = "456" },
        { book_id = "999", book_type = "0", item_id = "456" },
        { book_id = "789", book_type = "0", item_id = "0" },
    } }, { "123", "789" })
    t:eq(#records, 1)
    t:eq(records[1].item_id, "456")
    t:eq(Progress.read_progress(records[1]), 0.355)
    t:ok(not pcall(App.records, { code = 1001, data = {} }, { "123" }))
end)

T.test("shelf supplements missing App records without overwriting web positions", function(t)
    local client = client_with_web({
        { book_id = "123", item_id = "101", read_progress = 8189 },
        { book_id = "456", item_id = "0" },
    })
    client.fetch_shelf_info = function()
        return { data = { book_shelf_info = { { book_id = "123" }, { book_id = "456" }, { book_id = "789" } } } }
    end
    client.fetch_app_read_progress = function(_, ids)
        t:eq(#ids, 2)
        t:eq(ids[1], "456")
        t:eq(ids[2], "789")
        return App.records({ code = 0, data = {
            { book_id = "456", book_type = "0", item_id = "202", progress_rate = "0.3550" },
        } }, ids)
    end
    client.post_json = function(_, _, body)
        t:eq(body.books[1].item_id, "101")
        t:eq(body.books[2].item_id, "202")
        t:eq(body.books[3].item_id, "0")
        return { data = { detail_list = {
            { book_id = "123", item_id = "101", real_chapter_order = 588, serial_count = 718 },
            { book_id = "456", item_id = "202", real_chapter_order = 278, serial_count = 783 },
            { book_id = "789", item_id = "303", real_chapter_order = 1, serial_count = 800 },
        } } }
    end
    local books = Bookshelf.get_shelf({ client = client }, true)
    t:eq(books[1].read_chapters, 588)
    t:eq(books[2].read_chapters, 278)
    t:eq(books[2].progress, 0.355)
    t:eq(books[3].progress_known, false)
end)

T.test("App failure preserves web progress without registering another device", function(t)
    local client = client_with_web({ { book_id = "123", item_id = "101" } })
    local called = 0
    client._official_app_identity = function(_, allow_registration)
        called = called + 1
        t:eq(allow_registration, false)
        error("missing identity")
    end
    local result = client:fetch_read_progress({ "123", "456" })
    t:eq(called, 1)
    t:eq(#result.data, 1)
    t:eq(result.data[1].item_id, "101")
    client:fetch_read_progress({ "123" })
    t:eq(called, 1, "no App lookup when web has the requested book")
end)

T.test("App lookup batches unique books and replaces invalid web records", function(t)
    local client = client_with_web({ { book_id = "123", item_id = "0" } })
    local ids = { "123", "123" }
    for i = 1, 50 do ids[#ids + 1] = tostring(1000 + i) end
    local sizes = {}
    client.fetch_app_read_progress = function(_, batch)
        sizes[#sizes + 1] = #batch
        if batch[1] == "123" then return { { book_id = "123", item_id = "456" } } end
        return {}
    end
    local result = client:fetch_read_progress(ids)
    t:eq(#sizes, 2)
    t:eq(sizes[1], 50)
    t:eq(sizes[2], 1)
    t:eq(#result.data, 1)
    t:eq(result.data[1].item_id, "456", "opening book must not stop at old item_id=0")
end)

T.test("App lookup uses only fixed read endpoint and disables redirects", function(t)
    local client = client_with_web({})
    client._official_app_identity = function() return "123", "456" end
    local old_headers, count = App.headers, 0
    App.headers = function() return {} end
    client.request = function(_, req)
        count = count + 1
        t:eq(req.method, "POST")
        t:eq(req.redirect, false)
        t:eq(req.url:match("^([^?]+)"), App.URL)
        t:eq(req.body, '{"book_ids":{"0":[789]}}')
        return "response", 200
    end
    client.json_decode = function() return { code = 0, data = {} } end
    local ok, result = pcall(client.fetch_app_read_progress, client, { "789" })
    App.headers = old_headers
    t:ok(ok, tostring(result))
    t:eq(count, 1)
end)
