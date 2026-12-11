local T = require("tap")
local Sync = require("fanqie.progress_sync")
local Client = require("fanqie.client")
local Async = require("fanqie.async")

local chapters = { { itemId = "101" }, { itemId = "102" }, { itemId = "103" }, { itemId = "104" } }
local baseline = { book_id = "123", item_id = "101", read_progress = 1250,
    read_timestamp = "100", read_timestamp_ms = "100000", item_progress_rate = "50" }
local function intent()
    return { book_id = "123", item_id = "102", fraction = 0.5,
        timestamp = 101, chapters = chapters, baseline = baseline }
end
local function fake_client(current, response)
    local client = setmetatable({ writes = 0, reads = 0 }, { __index = Client })
    client.fetch_app_read_progress = function(self)
        self.reads = self.reads + 1
        if self.writes > 0 then return self.after and { self.after } or {} end
        return current and { current } or {}
    end
    client.post_json = function(self, url, body, opts)
        assert(url == "https://fanqienovel.com/api/reader/book/update_progress")
        assert(opts.redirect == false)
        self.writes = self.writes + 1
        self.body = body
        return response or { code = 0 }
    end
    client.clear_shelf_cache = function(self) self.cleared = true end
    return client
end

T.test("sync converts chapter fraction to book basis points and verifies the write", function(t)
    local client = fake_client(baseline)
    client.after = { book_id = "123", item_id = "102", read_progress = 3750, read_timestamp = "101" }
    local result = client:update_read_progress(intent())
    t:eq(client.body.read_progress, 3750)
    t:eq(client.body.index, 0, "chapter ordinal must not become paragraph index")
    t:eq(client.writes, 1)
    t:eq(client.reads, 2)
    t:eq(result.status, "synced")
    t:eq(result.baseline, client.after)
    t:eq(client.cleared, true)
end)

T.test("phone edits including same-chapter changes prevent writes", function(t)
    for _, key in ipairs({ "item_id", "read_timestamp", "read_timestamp_ms", "read_progress", "item_progress_rate" }) do
        local changed = {}
        for k, v in pairs(baseline) do changed[k] = v end
        changed[key] = "999"
        local client = fake_client(changed)
        t:eq(client:update_read_progress(intent()).status, "conflict")
        t:eq(client.writes, 0)
    end
end)

T.test("old chapters, backward pages and wrong device clocks do not overwrite cloud", function(t)
    local client = fake_client(baseline)
    local i = intent()
    i.item_id, i.fraction = "101", 0.4
    t:eq(client:update_read_progress(i).status, "behind")
    i = intent(); i.timestamp = 99
    t:eq(client:update_read_progress(i).status, "conflict")
    i = intent(); i.baseline = { item_id = "103" }
    client = fake_client(i.baseline)
    t:eq(client:update_read_progress(i).status, "behind")
    t:eq(client.writes, 0)
end)

T.test("a genuinely new book can create progress but a newly appeared cloud record conflicts", function(t)
    local i = intent(); i.baseline = nil
    local client = fake_client(nil)
    client.after = { item_id = "102", read_progress = 3750 }
    t:eq(client:update_read_progress(i).status, "synced")
    client = fake_client(baseline)
    t:eq(client:update_read_progress(i).status, "conflict")
    t:eq(client.writes, 0)
end)

T.test("missing success codes and mismatched readback never report success", function(t)
    for _, response in ipairs({ {}, { code = -1 }, { code = 0 } }) do
        local client = fake_client(baseline, response)
        client.after = { item_id = "103", read_progress = 5000 }
        t:eq(client:update_read_progress(intent()).status, "unconfirmed")
        t:eq(client.writes, 1, "no blind replay of a possibly accepted write")
    end
    local client = fake_client(baseline)
    client.fetch_app_read_progress = function() error("offline") end
    t:ok(not pcall(client.update_read_progress, client, intent()))
    t:eq(client.writes, 0)
end)

T.test("sync serializes uploads and coalesces only the newest pending position", function(t)
    local old = Async.run
    local jobs, notices = {}, 0
    local plugin = {
        client = { clear_shelf_cache = function() end },
        settings = { get = function() return {} end },
        showInfo = function() notices = notices + 1 end,
    }
    local ok, err = pcall(function()
        Async.run = function(work, done)
            local job = { work = work, done = done }
            jobs[#jobs + 1] = job
            return job
        end
        Sync.begin(plugin, "123", chapters, { ok = true, record = baseline })
        Sync.queue(plugin, { book_id = "123" }, chapters, 2, 0.5)
        Sync.queue(plugin, { book_id = "123" }, chapters, 2, 0.7)
        Sync.queue(plugin, { book_id = "123" }, chapters, 3, 0.2)
        t:eq(#jobs, 1)
        t:eq(plugin._progress_sync.pending.item_id, "103")
        jobs[1].done(true, { status = "synced", baseline = { item_id = "102" } })
        t:eq(#jobs, 2)
        t:eq(plugin._progress_sync.baseline.item_id, "102")
        jobs[2].done(true, { status = "conflict" })
        Sync.queue(plugin, { book_id = "123" }, chapters, 4, 1)
        t:eq(#jobs, 2)
        t:eq(notices, 1)
        t:eq(plugin._progress_sync.paused, true)
    end)
    Async.run = old
    t:ok(ok, tostring(err))
end)

T.test("unverified sessions, upload setting and shutdown prevent scheduling", function(t)
    local old = Async.run
    local calls = 0
    Async.run = function() calls = calls + 1 end
    local ok, err = pcall(function()
        local p = { settings = { get = function() return { upload_enabled = false } end } }
        Sync.begin(p, "123", chapters, nil)
        Sync.queue(p, { book_id = "123" }, chapters, 2, 1)
        Sync.begin(p, "123", chapters, { ok = true, record = baseline })
        Sync.queue(p, { book_id = "123" }, chapters, 2, 1)
        p.settings.get = function() return {} end
        p._exiting = true
        Sync.flush(p)
        t:eq(calls, 0)
    end)
    Async.run = old
    t:ok(ok, tostring(err))
end)

T.test("finishing a previous book releases the next book's queued upload", function(t)
    local old = Async.run
    local jobs = {}
    local p = { settings = { get = function() return {} end } }
    local ok, err = pcall(function()
        Async.run = function(work, done)
            jobs[#jobs + 1] = { done = done }
            return jobs[#jobs]
        end
        Sync.begin(p, "123", chapters, { ok = true, record = baseline })
        Sync.queue(p, { book_id = "123" }, chapters, 2, 1)
        Sync.begin(p, "456", chapters, { ok = true })
        Sync.queue(p, { book_id = "456" }, chapters, 1, 0.5)
        t:eq(#jobs, 1)
        jobs[1].done(true, { status = "synced", baseline = {} })
        t:eq(#jobs, 2)
        t:eq(p._progress_sync.book_id, "456")
        t:eq(p._progress_sync.baseline, nil, "old book cannot replace new book baseline")
    end)
    Async.run = old
    t:ok(ok, tostring(err))
end)
