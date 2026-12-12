local T = require("tap")
local Sync = require("fanqie.progress_sync")
local Client = require("fanqie.client")
local Async = require("fanqie.async")

local chapters = {
    { itemId = "101" },
    { itemId = "102" },
    { itemId = "103" },
    { itemId = "104" },
}
local baseline = {
    book_id = "123",
    item_id = "101",
    read_progress = 1250,
    read_timestamp = "100",
    read_timestamp_ms = "100000",
    item_progress_rate = "50",
}

local function reset()
    Sync._coordinator.attempts = {}
    Sync._coordinator.current = {}
    Sync._coordinator.documents = {}
    Sync._coordinator.bindings = {}
    Sync._coordinator.write_attempt = nil
    Sync._coordinator.next_id = 0
    Sync._coordinator.next_binding_id = 0
    Sync._coordinator.navigation_generation = 0
    Sync._coordinator.navigation_owner = nil
    Sync._coordinator.lookups = {}
end

local function intent(overrides)
    local value = {
        book_id = "123",
        item_id = "102",
        fraction = 0.5,
        timestamp = 101,
        chapters = chapters,
        baseline = baseline,
    }
    for key, item in pairs(overrides or {}) do value[key] = item end
    return value
end

local function fake_client(current, response)
    local client = setmetatable({ writes = 0, reads = 0 }, { __index = Client })
    client.fetch_app_read_progress = function(self)
        self.reads = self.reads + 1
        if self.writes == 0 then return current and { current } or {} end
        if self.after_sequence and #self.after_sequence > 0 then
            return { table.remove(self.after_sequence, 1) }
        end
        return self.after and { self.after } or {}
    end
    client.post_json = function(self, url, body, options)
        assert(url == "https://fanqienovel.com/api/reader/book/update_progress")
        assert(options.redirect == false)
        self.writes = self.writes + 1
        self.body = body
        return response or { code = 0 }
    end
    client.clear_shelf_cache = function(self) self.cleared = true end
    return client
end

local function plugin(settings)
    return {
        settings = settings or { get = function() return {} end },
        client = { clear_shelf_cache = function() end },
        showInfo = function() end,
        _exiting = false,
    }
end

local function mutable_client(initial)
    local client = setmetatable({ cloud = initial, writes = 0 }, { __index = Client })
    function client:fetch_app_read_progress()
        return self.cloud and { self.cloud } or {}
    end
    function client:post_json(_, body)
        local chapter_index
        for index, chapter in ipairs(chapters) do
            if tostring(chapter.itemId) == tostring(body.item_id) then
                chapter_index = index
                break
            end
        end
        self.writes = self.writes + 1
        self.cloud = {
            book_id = body.book_id,
            item_id = body.item_id,
            read_progress = body.read_progress,
            read_timestamp = body.read_timestamp,
            item_progress_rate =
                (body.read_progress / 10000 * #chapters - (chapter_index - 1)) * 100,
        }
        return { code = 0 }
    end
    function client:clear_shelf_cache() self.cleared = true end
    return client
end

local register_test = T.test
T.test = function(name, fn)
    register_test(name, function(t)
        reset()
        local ok, err = pcall(fn, t)
        reset()
        if not ok then error(err, 0) end
    end)
end

T.test("sync converts chapter fraction to book basis points and verifies the write", function(t)
    local client = fake_client(baseline)
    client.after = {
        book_id = "123", item_id = "102", read_progress = 3750,
        read_timestamp = "101", read_timestamp_ms = "101567",
        item_progress_rate = "50",
    }
    local result = client:update_read_progress(intent())
    t:eq(client.body.read_progress, 3750)
    t:eq(client.body.index, 0, "chapter ordinal must not become paragraph index")
    t:eq(client.writes, 1)
    t:eq(client.reads, 2)
    t:eq(result.status, "synced")
    t:eq(result.baseline, client.after)
    t:eq(client.cleared, true)
end)

T.test("same-attempt pending advances only across its own confirmed write", function(t)
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local client = mutable_client(baseline)
        local p = plugin()
        p.client = client
        local attempt = Sync.begin(p, "123", chapters,
            { ok = true, record = baseline })
        local binding = Sync.bind_document(p, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        Sync.queue_binding(p, binding, 0.5)
        Sync.queue_binding(p, binding, 0.8)

        local first = jobs[1].work()
        t:eq(first.status, "synced")
        jobs[1].done(true, first)
        t:eq(#jobs, 2)
        t:eq(jobs[2].work().status, "synced")
        jobs[2].done(true, { status = "synced", baseline = client.cloud })
        t:eq(client.writes, 2)
        t:eq(client.cloud.item_progress_rate, 80)
        t:eq(attempt.paused, false)
    end)
    Async.run = old_run
    t:ok(ok, tostring(err))
end)

T.test("behind consumes only the in-flight intent and drains a newer position", function(t)
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local cloud = {
            book_id = "123", item_id = "102", read_progress = 4500,
            read_timestamp = 100, item_progress_rate = 80,
        }
        local client = mutable_client(cloud)
        local p = plugin()
        p.client = client
        local attempt = Sync.begin(p, "123", chapters,
            { ok = true, record = cloud })
        local binding = Sync.bind_document(p, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        Sync.queue_binding(p, binding, 0.5)
        Sync.queue_binding(p, binding, 0.9)

        local first = jobs[1].work()
        t:eq(first.status, "behind")
        jobs[1].done(true, first)
        t:eq(#jobs, 2, "the later 90% position remains runnable")
        t:eq(jobs[2].work().status, "synced")
        jobs[2].done(true, { status = "synced", baseline = client.cloud })
        t:eq(client.writes, 1)
        t:ok(math.abs(client.cloud.item_progress_rate - 90) < 0.000001)
        t:eq(attempt.paused, false)
    end)
    Async.run = old_run
    t:ok(ok, tostring(err))
end)

T.test("chapter IDs use exact string identity across the full int64 range", function(t)
    t:ok(not Sync.same(
        { item_id = "7590666381444514329" },
        { item_id = "7590666381444514330" }))
    t:ok(Sync.same(
        { item_id = "7590666381444514329" },
        { item_id = "7590666381444514329" }))
end)

T.test("item_progress_rate always uses chapter-percent units", function(t)
    local cases = {
        { cloud = "0", local_fraction = 0.1, writes = 1 },
        { cloud = "0.5", local_fraction = 0.1, writes = 1 },
        { cloud = "1", local_fraction = 0.1, writes = 1 },
        { cloud = "50", local_fraction = 0.5, writes = 0 },
        { cloud = "100", local_fraction = 0.5, writes = 0 },
    }
    for _, case in ipairs(cases) do
        local current = {
            item_id = "101", read_progress = 100, read_timestamp = 100,
            item_progress_rate = case.cloud,
        }
        local client = fake_client(current)
        client.after = {
            item_id = "101", read_progress = 100, read_timestamp = 101,
            item_progress_rate = case.cloud,
        }
        local value = intent({ item_id = "101", fraction = case.local_fraction })
        value.baseline = current
        local result = client:update_read_progress(value)
        t:eq(client.writes, case.writes, "percent fixture=" .. case.cloud)
        if case.writes == 0 then t:eq(result.status, "behind") end
    end
end)

T.test("missing chapter percent uses whole-book position conservatively", function(t)
    local cloud = {
        item_id = "102", read_progress = 3750,
        read_timestamp = 100, item_progress_rate = nil,
    }
    local client = fake_client(cloud)
    local value = intent({ item_id = "102", fraction = 0.1, baseline = cloud })
    local result = client:update_read_progress(value)
    t:eq(result.status, "behind")
    t:eq(client.writes, 0)

    cloud.read_progress = nil
    client = fake_client(cloud)
    value.baseline = cloud
    result = client:update_read_progress(value)
    t:eq(result.status, "behind", "no ordering evidence must not overwrite")
    t:eq(client.writes, 0)
end)

T.test("fresh timestamp and millisecond evidence confirms a matched echo", function(t)
    local client = fake_client(baseline)
    client.after = {
        item_id = "102", read_progress = 3750,
        read_timestamp = 101, read_timestamp_ms = 101567,
    }
    t:eq(client:update_read_progress(intent()).status, "synced")
    t:eq(client.writes, 1)
end)

T.test("rounded stale readback retries GETs without repeating POST", function(t)
    local many = {}
    for index = 1, 1000 do many[index] = { itemId = tostring(10000 + index) } end
    local old = {
        item_id = "10001", read_progress = 1, read_timestamp = 100,
        item_progress_rate = 5,
    }
    local client = fake_client(old)
    client.after = {
        item_id = "10001", read_progress = 1, read_timestamp = 100,
        item_progress_rate = 5,
    }
    local value = {
        book_id = "123", item_id = "10001", fraction = 0.10,
        timestamp = 101, chapters = many, baseline = old,
    }
    t:eq(client:update_read_progress(value).status, "unconfirmed")
    t:eq(client.writes, 1, "an ambiguous accepted POST is never replayed")
    t:eq(client.reads, 1 + Sync.CONFIRM_READ_ATTEMPTS)
end)

T.test("a newer timestamp cannot confirm a contradictory chapter position", function(t)
    local many = {}
    for index = 1, 1000 do many[index] = { itemId = tostring(10000 + index) } end
    local old = {
        item_id = "10001", read_progress = 1, read_timestamp = 100,
        item_progress_rate = 5,
    }
    local client = fake_client(old)
    client.after = {
        item_id = "10001", read_progress = 1, read_timestamp = 101,
        item_progress_rate = 5,
    }
    local value = {
        book_id = "123", item_id = "10001", fraction = 0.10,
        timestamp = 101, chapters = many, baseline = old,
    }
    t:eq(client:update_read_progress(value).status, "unconfirmed")
    t:eq(client.writes, 1)
    t:eq(client.reads, 1 + Sync.CONFIRM_READ_ATTEMPTS)
end)

T.test("readback succeeds after a bounded later confirmation", function(t)
    local client = fake_client(baseline)
    client.after_sequence = {
        { item_id = "102", read_progress = 3750, read_timestamp = 100 },
        { item_id = "102", read_progress = 3750, read_timestamp = 101 },
    }
    t:eq(client:update_read_progress(intent()).status, "synced")
    t:eq(client.writes, 1)
    t:eq(client.reads, 3)
end)

T.test("phone edits including same-chapter changes prevent writes", function(t)
    for _, key in ipairs({
        "item_id", "read_timestamp", "read_timestamp_ms",
        "read_progress", "item_progress_rate",
    }) do
        local changed = {}
        for name, value in pairs(baseline) do changed[name] = value end
        changed[key] = key == "item_id" and "7590666381444514330" or "999"
        local client = fake_client(changed)
        t:eq(client:update_read_progress(intent()).status, "conflict")
        t:eq(client.writes, 0)
    end
end)

T.test("failed fresh opening revokes local and shared queue capability", function(t)
    reset()
    local fm, reader = plugin(), plugin()
    local old = Sync.begin(fm, "123", chapters, { ok = true, record = baseline })
    local binding = Sync.bind_document(fm, "/fanqie/old.html",
        { book_id = "123" }, chapters, 2)
    t:ok(old and binding)
    t:eq(Sync.begin(reader, "123", chapters, nil), nil)
    t:eq(fm._progress_sync, nil)
    t:eq(Sync.session_for(fm, "123"), nil)
    t:eq(Sync.queue_binding(reader, binding, 0.5), false,
        "the old document cannot authorize the failed new attempt")
end)

T.test("failed reopening keeps only an in-flight write for safe draining", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local fm, reader = plugin(), plugin()
        local attempt = Sync.begin(fm, "123", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(fm, attempt, { book_id = "123" }, chapters, 2, 0.5)
        t:eq(attempt.busy, true)
        Sync.begin(reader, "123", chapters, nil)
        t:eq(fm._progress_sync, nil)
        t:eq(Sync._coordinator.attempts[attempt.id], attempt)
        jobs[1].done(true, {
            status = "synced",
            baseline = { item_id = "102", read_progress = 3750, read_timestamp = 101 },
        })
        t:eq(Sync._coordinator.attempts[attempt.id], nil,
            "the old in-flight result drains once, then its references retire")
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("switching books drains the old book's last pending position before the new book", function(t)
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        local first_attempt = Sync.begin(first, "123", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(first, first_attempt,
            { book_id = "123" }, chapters, 2, 0.5)
        Sync.queue_session(first, first_attempt,
            { book_id = "123" }, chapters, 3, 0.2)
        local second_attempt = Sync.begin(second, "456", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(second, second_attempt,
            { book_id = "456" }, chapters, 2, 0.4)
        t:eq(#jobs, 1)

        jobs[1].done(true, {
            status = "synced",
            baseline = { item_id = "102", read_progress = 3750, read_timestamp = 101 },
        })
        t:eq(#jobs, 2)
        t:eq(first_attempt.intent.item_id, "103")
        t:eq(first_attempt.intent.book_id, "123")

        jobs[2].done(true, {
            status = "synced",
            baseline = { item_id = "103", read_progress = 5500, read_timestamp = 102 },
        })
        t:eq(#jobs, 3)
        t:eq(second_attempt.intent.book_id, "456")
    end)
    Async.run = old_run
    t:ok(ok, tostring(err))
end)

T.test("new verified attempt drops old pending and never rebases it", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        local old_attempt = Sync.begin(first, "123", chapters, { ok = true, record = baseline })
        Sync.queue_session(first, old_attempt, { book_id = "123" }, chapters, 2, 0.8)
        Sync.queue_session(first, old_attempt, { book_id = "123" }, chapters, 3, 0.9)
        t:eq(#jobs, 1)

        local phone = {
            item_id = "102", read_progress = 3500,
            item_progress_rate = 40, read_timestamp = 101,
        }
        local fresh = Sync.begin(second, "123", chapters, { ok = true, record = phone })
        t:eq(old_attempt.pending, nil, "superseded pending is discarded")
        Sync.queue_session(second, fresh, { book_id = "123" }, chapters, 2, 0.5)
        jobs[1].done(true, {
            status = "synced",
            baseline = { item_id = "102", read_progress = 3750, read_timestamp = 102 },
        })
        t:eq(#jobs, 2)
        t:eq(fresh.baseline, phone, "external phone baseline is not rebased")
        local captured
        fresh.client.update_read_progress = function(_, value)
            captured = value
            return { status = "synced", baseline = phone }
        end
        jobs[2].work()
        t:eq(captured.baseline, phone)
        t:eq(captured.item_id, "102")
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("own in-flight result may update a pre-write reopened baseline", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        Sync.begin(first, "123", chapters, { ok = true, record = baseline })
        Sync.queue_session(first, first._progress_sync,
            { book_id = "123" }, chapters, 2, 0.5)
        local fresh = Sync.begin(second, "123", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(second, fresh,
            { book_id = "123" }, chapters, 3, 0.4)
        local own = {
            item_id = "102", read_progress = 3750,
            item_progress_rate = 50, read_timestamp = 101,
        }
        jobs[1].done(true, { status = "synced", baseline = own })
        t:eq(fresh.baseline, own)
        t:eq(#jobs, 2)
        local captured
        second.client.update_read_progress = function(_, value)
            captured = value
            return { status = "synced", baseline = own }
        end
        jobs[2].work()
        t:eq(captured.baseline, own,
            "only the confirmed own write updates the pending precheck")
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("fresh reopen resets the old watermark", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local p = plugin()
        local attempt = Sync.begin(p, "123", chapters, { ok = true, record = baseline })
        Sync.queue_session(p, attempt, { book_id = "123" }, chapters, 2, 0.9)
        jobs[1].done(true, {
            status = "synced",
            baseline = {
                item_id = "102", read_progress = 4750,
                item_progress_rate = 90, read_timestamp = 101,
            },
        })
        local fresh = Sync.begin(p, "123", chapters, {
            ok = true,
            record = {
                item_id = "102", read_progress = 2750,
                item_progress_rate = 10, read_timestamp = 102,
            },
        })
        Sync.queue_session(p, fresh, { book_id = "123" }, chapters, 2, 0.5)
        t:eq(#jobs, 2)
        t:eq(fresh.last_fraction, nil)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("new verified attempt uses the new owner client after a paused failure", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local old_plugin, new_plugin = plugin(), plugin()
        local old_attempt = Sync.begin(old_plugin, "123", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(old_plugin, old_attempt,
            { book_id = "123" }, chapters, 2, 0.5)
        jobs[1].done(false, nil)

        local fresh = Sync.begin(new_plugin, "123", chapters,
            { ok = true, record = baseline })
        local used
        new_plugin.client.update_read_progress = function(_, value)
            used = value
            return { status = "synced", baseline = value.baseline }
        end
        Sync.queue_session(new_plugin, fresh,
            { book_id = "123" }, chapters, 2, 0.5)
        t:eq(fresh.owner, new_plugin)
        jobs[#jobs].work()
        t:ok(used)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("scheduler skips disabled owners and drains the next eligible book", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local state = { enabled = true }
        local shared = {
            get = function()
                return { upload_enabled = state.enabled }
            end,
        }
        local first = plugin()
        local second = plugin(shared)
        local third = plugin()
        local first_attempt = Sync.begin(first, "123", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(first, first_attempt,
            { book_id = "123" }, chapters, 2, 0.5)
        local second_attempt = Sync.begin(second, "456", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(second, second_attempt,
            { book_id = "456" }, chapters, 2, 0.4)
        local third_attempt = Sync.begin(third, "789", chapters,
            { ok = true, record = baseline })
        Sync.queue_session(third, third_attempt,
            { book_id = "789" }, chapters, 2, 0.3)
        state.enabled = false
        jobs[1].done(true, { status = "synced", baseline = baseline })
        t:eq(#jobs, 2)
        local captured
        third.client.update_read_progress = function(_, value)
            captured = value
            return { status = "synced", baseline = value.baseline }
        end
        jobs[2].work()
        t:eq(captured.book_id, "789")
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("a shared Settings opt-out blocks stale plugin preference tables", function(t)
    local previous_settings = package.loaded["fanqie.settings"]
    package.loaded["fanqie.settings"] = {
        is_upload_enabled = function() return false end,
    }
    local ok, err = pcall(function()
        local stale = plugin({
            get = function() return { upload_enabled = true } end,
        })
        t:eq(Sync.begin(stale, "123", chapters,
            { ok = true, record = baseline }), nil)
        t:eq(stale._progress_sync, nil)
    end)
    package.loaded["fanqie.settings"] = previous_settings
    t:ok(ok, tostring(err))
end)

T.test("closed bindings and drained attempts are removed from shared registries", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local fm, reader = plugin(), plugin()
        local attempt = Sync.begin(fm, "123", chapters,
            { ok = true, record = baseline })
        local binding = Sync.bind_document(fm, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        reader.ui = { document = { file = "/fanqie/102.html" } }
        t:ok(Sync.attach_document(binding, reader.ui.document))
        t:eq(Sync.binding_for_plugin(reader), binding)
        Sync.queue_binding(reader, binding, 0.5)
        Sync.unbind_document(reader, binding)
        t:eq(Sync.document("/fanqie/102.html"), nil)
        t:eq(fm._document_bindings, nil,
            "closing from ReaderUI releases the opener's local registry")
        jobs[1].done(true, {
            status = "synced",
            baseline = { item_id = "102", read_progress = 3750, read_timestamp = 101 },
        })
        t:eq(Sync._coordinator.attempts[attempt.id], nil)
        t:eq(Sync._coordinator.documents["/fanqie/102.html"], nil)
        t:eq(attempt.owner, nil)
        t:eq(attempt.chapters, nil)
        t:eq(fm._progress_sync, nil)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("same-path bindings stay attached to their exact document instance", function(t)
    local old = Sync.begin(plugin(), "123", chapters,
        { ok = true, record = baseline })
    local old_document = { file = "/fanqie/102.html" }
    local old_reader = plugin()
    old_reader.ui = { document = old_document }
    local old_binding = Sync.bind_document(old.owner, old_document.file,
        { book_id = "123" }, chapters, 2)
    t:ok(Sync.attach_document(old_binding, old_document))

    local fresh = Sync.begin(plugin(), "123", chapters,
        { ok = true, record = baseline })
    local new_document = { file = "/fanqie/102.html" }
    local new_reader = plugin()
    new_reader.ui = { document = new_document }
    local new_binding = Sync.bind_document(fresh.owner, new_document.file,
        { book_id = "123" }, chapters, 2)
    t:ok(Sync.attach_document(new_binding, new_document))

    t:eq(Sync.binding_for_plugin(old_reader), old_binding)
    t:eq(Sync.binding_for_plugin(new_reader), new_binding)
    Sync.unbind_document(old_reader, old_binding)
    t:eq(Sync.document("/fanqie/102.html"), new_binding,
        "closing the old document cannot remove the fresh path binding")
    t:eq(Sync.binding_for_plugin(new_reader), new_binding)
end)

T.test = register_test
