local T = require("tap")

if os.getenv("FANQIE_TEST_STRICT") == "1" then
    T.test("main progress integration requires KOReader UI stubs", function(t)
        t:skip("--strict intentionally disables the UI stub layer")
    end)
    return
end

local ui_manager = { scheduled = {}, closed = {}, visible = {} }
function ui_manager:scheduleIn(_, callback)
    self.scheduled[#self.scheduled + 1] = callback
end
function ui_manager:nextTick(callback)
    self.scheduled[#self.scheduled + 1] = callback
end
function ui_manager:show(widget)
    self.visible[widget] = true
end
function ui_manager:close(widget)
    self.closed[#self.closed + 1] = widget
    self.visible[widget] = nil
end
function ui_manager:forceRePaint() end
function ui_manager:broadcastEvent() end
package.loaded["ui/uimanager"] = ui_manager

local ffi_util = require("ffi/util")
local async_close_calls = {}
package.loaded["ffi"] = {
    C = {
        close = function(fd)
            async_close_calls[#async_close_calls + 1] = fd
        end,
    },
}
package.loaded["fanqie.async"] = nil

local Sync = require("fanqie.progress_sync")
local Async = require("fanqie.async")
local state = require("fanqie.state")
local previous_content = package.loaded["fanqie.content"]
local previous_bookshelf = package.loaded["fanqie.bookshelf"]
local previous_reader_navigation = package.loaded["fanqie.reader_navigation"]
local Content = {
    load_catalog_cache = function() return nil end,
    load_cache_index = function() return {} end,
    save_catalog_cache = function() end,
    save_cache_index = function() end,
}
package.loaded["fanqie.content"] = Content
package.loaded["fanqie.bookshelf"] = nil
package.loaded["fanqie.reader_navigation"] = nil
local Main = dofile(__FANQIE_REPO_ROOT .. "/src/fanqie.koplugin/main.lua")

local chapters = {
    { itemId = "101" },
    { itemId = "102" },
    { itemId = "103" },
}
local baseline = {
    item_id = "101", read_progress = 1000, read_timestamp = 100,
    item_progress_rate = 50,
}

local function reset()
    ui_manager.scheduled = {}
    ui_manager.closed = {}
    ui_manager.visible = {}
    async_close_calls = {}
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

local function plugin(overrides)
    local value = {
        ui = false,
        settings = { get = function() return {} end },
        client = { clear_shelf_cache = function() end },
        showInfo = function() end,
        showError = function() end,
        _exiting = false,
        _pre_download_generation = 0,
        _progress_lookup_generation = 0,
        _reader_navigation_task = nil,
    }
    for key, item in pairs(overrides or {}) do value[key] = item end
    return setmetatable(value, { __index = Main })
end

local async_runtime
local function configureAsyncTransport()
    async_runtime = {
        next_pid = 200,
        done = {},
        payloads = {},
        fd_to_pid = {},
        terminated = {},
        closed = {},
    }
    ffi_util.runInSubProcess = function(entry)
        local pid = async_runtime.next_pid
        local fd = pid + 1000
        async_runtime.next_pid = pid + 1
        async_runtime.fd_to_pid[fd] = pid
        entry(pid, fd)
        return pid, fd
    end
    ffi_util.writeToFD = function(fd, payload)
        async_runtime.payloads[fd] = payload
        return true
    end
    ffi_util.readAllFromFD = function(fd)
        local payload = async_runtime.payloads[fd]
        async_runtime.payloads[fd] = nil
        return payload or ""
    end
    ffi_util.getNonBlockingReadSize = function(fd)
        local pid = async_runtime.fd_to_pid[fd]
        return pid and async_runtime.done[pid] and async_runtime.payloads[fd]
            and #async_runtime.payloads[fd] or 0
    end
    ffi_util.isSubProcessDone = function(pid)
        return async_runtime.done[pid] == true
    end
    ffi_util.terminateSubProcess = function(pid)
        async_runtime.terminated[#async_runtime.terminated + 1] = pid
    end
    package.loaded["ffi"] = {
        C = {
            close = function(fd)
                async_runtime.closed[#async_runtime.closed + 1] = fd
            end,
        },
    }
    return async_runtime
end

local function drainScheduledCallbacks(limit)
    local rounds = 0
    while #ui_manager.scheduled > 0 and rounds < (limit or 20) do
        rounds = rounds + 1
        local callbacks = ui_manager.scheduled
        ui_manager.scheduled = {}
        for _, callback in ipairs(callbacks) do callback() end
    end
end

local register_test = T.test
local state_fields = {
    "current_book", "current_chapters", "current_chapter_index",
    "current_document_path", "current_document_book",
    "current_document_chapters", "current_document_chapter_index",
    "current_document_binding", "current_document_session",
    "document_opened", "single_document_mode", "active_menu",
    "pre_download_triggered", "is_downloading", "end_of_book_jumping",
    "chapter_download_task",
    "start_of_chapter_triggered", "last_page_number", "chapter_navigating",
}
T.test = function(name, fn)
    register_test(name, function(t)
        local saved = {}
        for _, key in ipairs(state_fields) do saved[key] = state[key] end
        reset()
        local ok, err = pcall(fn, t)
        reset()
        for _, key in ipairs(state_fields) do state[key] = saved[key] end
        if not ok then error(err, 0) end
    end)
end

T.test("effective main hook queues through a shared binding without local session", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local old_book, old_chapters, old_index = state.current_book,
        state.current_chapters, state.current_chapter_index
    local ok, err = pcall(function()
        local fm = plugin()
        local reader = plugin()
        Sync.begin(fm, "123", chapters, { ok = true, record = baseline })
        local binding = Sync.bind_document(fm, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        t:ok(binding)
        reader.ui = { document = { file = "/fanqie/102.html" } }
        t:ok(Sync.attach_document(binding, reader.ui.document))
        state.current_book = { book_id = "999" }
        state.current_chapters = { { itemId = "999" } }
        state.current_chapter_index = 1
        reader:syncCurrentProgress(0.5)
        t:eq(#jobs, 1)
        t:eq(rawget(reader, "_progress_sync"), nil)
        t:eq(fm._progress_sync.pending, nil)
        t:eq(fm._progress_sync.intent.book_id, "123")
        t:eq(fm._progress_sync.intent.item_id, "102")
    end)
    Async.run = old_run
    state.current_book, state.current_chapters, state.current_chapter_index =
        old_book, old_chapters, old_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("old document close queues only its captured identity and preserves new binding", function(t)
    reset()
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local old_path, old_binding, old_session = state.current_document_path,
        state.current_document_binding, state.current_document_session
    local ok, err = pcall(function()
        local fm, old_reader, new_reader = plugin(), plugin(), plugin()
        local old_attempt = Sync.begin(fm, "123", chapters,
            { ok = true, record = baseline })
        local old_binding = Sync.bind_document(fm, "/fanqie/old.html",
            { book_id = "123" }, chapters, 2)
        local new_attempt = Sync.begin(new_reader, "456", chapters,
            { ok = true, record = baseline })
        local new_binding = Sync.bind_document(new_reader, "/fanqie/new.html",
            { book_id = "456" }, chapters, 3)
        t:ok(old_binding and new_binding)
        old_reader.ui = {
            document = { file = "/fanqie/old.html" },
            view = { state = { page = 1 } },
        }
        new_reader.ui = {
            document = { file = "/fanqie/new.html" },
        }
        t:ok(Sync.attach_document(old_binding, old_reader.ui.document))
        t:ok(Sync.attach_document(new_binding, new_reader.ui.document))
        state.current_document_path = "/fanqie/new.html"
        state.current_document_binding = new_binding
        state.current_document_session = new_attempt
        old_reader:onCloseDocument()
        t:eq(#jobs, 1)
        t:eq(old_attempt.intent.book_id, "123")
        t:eq(old_attempt.intent.item_id, "102")
        t:eq(Sync.document("/fanqie/old.html"), nil)
        t:eq(rawget(fm, "_document_bindings"), nil,
            "the old ReaderUI close releases the FileManager binding")
        t:eq(Sync.document("/fanqie/new.html"), new_binding)
        t:eq(state.current_document_path, "/fanqie/new.html",
            "late old close must not clear the new document")
    end)
    Async.run = old_run
    state.current_document_path, state.current_document_binding,
        state.current_document_session = old_path, old_binding, old_session
    reset()
    t:ok(ok, tostring(err))
end)

T.test("close without a displayed document cannot reuse the newer global path", function(t)
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local old_path = state.current_document_path
    local ok, err = pcall(function()
        local p = plugin()
        local attempt = Sync.begin(p, "123", chapters,
            { ok = true, record = baseline })
        local binding = Sync.bind_document(p, "/fanqie/new.html",
            { book_id = "123" }, chapters, 2)
        t:ok(attempt and binding)
        state.current_document_path = "/fanqie/new.html"
        p:onCloseDocument()
        t:eq(#jobs, 0, "missing close identity must not queue another document")
        t:eq(Sync.document("/fanqie/new.html"), binding)
    end)
    Async.run = old_run
    state.current_document_path = old_path
    t:ok(ok, tostring(err))
end)

T.test("late close of an old ReaderUI cannot consume a same-path fresh binding", function(t)
    reset()
    local old_path, old_binding, old_session = state.current_document_path,
        state.current_document_binding, state.current_document_session
    local old_run = Async.run
    local jobs = {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    local ok, err = pcall(function()
        local fm, old_reader, new_reader, fresh_opener =
            plugin(), plugin(), plugin(), plugin()
        local old_attempt = Sync.begin(fm, "123", chapters,
            { ok = true, record = baseline })
        local old_binding = Sync.bind_document(fm, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        old_reader.ui = {
            document = { file = "/fanqie/102.html", getPageCount = function() return 10 end },
            view = { state = { page = 8 } },
        }
        t:ok(Sync.attach_document(old_binding, old_reader.ui.document))

        local fresh = Sync.begin(fresh_opener, "123", chapters,
            { ok = true, record = baseline })
        local fresh_binding = Sync.bind_document(fresh_opener, "/fanqie/102.html",
            { book_id = "123" }, chapters, 2)
        new_reader.ui = { document = { file = "/fanqie/102.html" } }
        t:ok(Sync.attach_document(fresh_binding, new_reader.ui.document))
        state.current_document_path = "/fanqie/102.html"
        state.current_document_binding = fresh_binding
        state.current_document_session = fresh

        t:eq(rawget(old_reader, "_progress_sync"), nil)
        t:eq(rawget(new_reader, "_progress_sync"), nil)
        old_reader:onCloseDocument()
        t:eq(#jobs, 0, "the superseded old document cannot queue into the fresh attempt")
        t:eq(fresh.intent, nil)
        t:eq(Sync.document("/fanqie/102.html"), fresh_binding)
        t:eq(state.current_document_binding, fresh_binding)
        t:eq(state.current_document_session, fresh)
        t:eq(old_binding.active, false)
        t:eq(old_attempt.bindings[old_binding.id], nil)
        t:eq(old_reader.ui.document._fanqie_progress_binding, nil)
    end)
    Async.run = old_run
    state.current_document_path, state.current_document_binding,
        state.current_document_session = old_path, old_binding, old_session
    reset()
    t:ok(ok, tostring(err))
end)

T.test("showReaderUI attaches the binding to the ReaderUI document instance", function(t)
    reset()
    local ReaderUI = require("apps/reader/readerui")
    local UIManager = require("ui/uimanager")
    local old_run, old_show = Async.run, ReaderUI.showReader
    local old_instance, old_next_tick = ReaderUI.instance, UIManager.nextTick
    local old_book, old_chapters, old_index = state.current_book,
        state.current_chapters, state.current_chapter_index
    local old_doc_path, old_doc_binding = state.current_document_path,
        state.current_document_binding
    local jobs, ticks = {}, {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    ReaderUI.showReader = function() end
    ReaderUI.instance = {}
    UIManager.nextTick = function(_, callback) ticks[#ticks + 1] = callback end
    local ok, err = pcall(function()
        local opener, reader = plugin(), plugin()
        Sync.begin(opener, "123", chapters, { ok = true, record = baseline })
        state.current_book = { book_id = "123" }
        state.current_chapters = chapters
        state.current_chapter_index = 2
        opener:showReaderUI("/fanqie/102.html", chapters[2])
        local binding = state.current_document_binding
        t:ok(binding)

        local document = { file = "/fanqie/102.html" }
        ReaderUI.instance = { document = document }
        ticks[#ticks]()
        t:eq(document._fanqie_progress_binding, binding)
        reader.ui = { document = document }
        reader:syncCurrentProgress(0.5)
        t:eq(#jobs, 1)
        t:eq(binding.attempt.intent.book_id, "123")
        t:eq(binding.attempt.intent.item_id, "102")
    end)
    Async.run, ReaderUI.showReader = old_run, old_show
    ReaderUI.instance, UIManager.nextTick = old_instance, old_next_tick
    state.current_book, state.current_chapters, state.current_chapter_index =
        old_book, old_chapters, old_index
    state.current_document_path, state.current_document_binding =
        old_doc_path, old_doc_binding
    reset()
    t:ok(ok, tostring(err))
end)

T.test("delayed same-path ReaderUI creation never attaches to the old instance", function(t)
    reset()
    local ReaderUI = require("apps/reader/readerui")
    local UIManager = require("ui/uimanager")
    local old_show = ReaderUI.showReader
    local old_instance, old_next_tick = ReaderUI.instance, UIManager.nextTick
    local old_book, old_chapters, old_index = state.current_book,
        state.current_chapters, state.current_chapter_index
    local old_doc_path, old_doc_binding = state.current_document_path,
        state.current_document_binding
    local ticks, after_open = {}, nil
    UIManager.nextTick = function(_, callback) ticks[#ticks + 1] = callback end
    ReaderUI.showReader = function(_, _, _, _, _, callback)
        after_open = callback
    end
    local ok, err = pcall(function()
        local fm, opener = plugin(), plugin()
        local old_attempt = Sync.begin(fm, "123", chapters,
            { ok = true, record = baseline })
        local old_document = { file = "/fanqie/102.html" }
        local old_binding = Sync.bind_document(fm, old_document.file,
            { book_id = "123" }, chapters, 2)
        t:ok(Sync.attach_document(old_binding, old_document))
        ReaderUI.instance = { document = old_document }

        Sync.begin(opener, "123", chapters,
            { ok = true, record = baseline })
        state.current_book = { book_id = "123" }
        state.current_chapters = chapters
        state.current_chapter_index = 2
        opener:showReaderUI(old_document.file, chapters[2])
        local fresh_binding = state.current_document_binding
        t:ok(fresh_binding and fresh_binding ~= old_binding)

        ticks[1]()
        t:eq(old_document._fanqie_progress_binding, old_binding,
            "the post-call tick still sees the old instance")
        t:eq(fresh_binding.document, nil)

        local new_document = { file = "/fanqie/102.html" }
        ReaderUI.instance = { document = new_document }
        after_open()
        ticks[#ticks]()
        t:eq(new_document._fanqie_progress_binding, fresh_binding)
        t:eq(old_document._fanqie_progress_binding, old_binding)
        t:eq(old_attempt.authorized, false)
    end)
    ReaderUI.showReader = old_show
    ReaderUI.instance, UIManager.nextTick = old_instance, old_next_tick
    state.current_book, state.current_chapters, state.current_chapter_index =
        old_book, old_chapters, old_index
    state.current_document_path, state.current_document_binding =
        old_doc_path, old_doc_binding
    reset()
    t:ok(ok, tostring(err))
end)

T.test("openChapter skips App lookup when upload is disabled", function(t)
    reset()
    local old_run = Async.run
    local runs, navigations = 0, 0
    Async.run = function() runs = runs + 1 end
    local p = plugin({
        settings = {
            get = function() return { upload_enabled = false } end,
        },
        checkNetwork = function() error("network check must be skipped") end,
        navigateToChapter = function() navigations = navigations + 1; return true end,
    })
    local ok, err = pcall(function()
        p:openChapter({ book_id = "123" }, chapters, 2)
        t:eq(runs, 0)
        t:eq(navigations, 1)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("openChapter offline fallback opens without an upload capability", function(t)
    reset()
    local old_run = Async.run
    local runs, navigations = 0, 0
    Async.run = function() runs = runs + 1 end
    local p = plugin({
        checkNetwork = function() return false end,
        navigateToChapter = function() navigations = navigations + 1; return true end,
    })
    local ok, err = pcall(function()
        p:openChapter({ book_id = "123" }, chapters, 2)
        t:eq(runs, 0)
        t:eq(navigations, 1)
        t:eq(Sync.session_for(p, "123"), nil)
        t:eq(Sync.bind_document(p, "/fanqie/offline.html",
            { book_id = "123" }, chapters, 2), nil)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("failed openBook fallback suppresses a duplicate progress lookup", function(t)
    reset()
    local old_run = Async.run
    local runs, navigations = 0, 0
    Async.run = function() runs = runs + 1 end
    local p = plugin({
        checkNetwork = function() return true end,
        navigateToChapter = function() navigations = navigations + 1; return true end,
    })
    local ok, err = pcall(function()
        p._skip_progress_lookup_for = "123"
        p:openChapter({ book_id = "123" }, chapters, 2)
        t:eq(runs, 0)
        t:eq(navigations, 1)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("openChapter lookup is superseded by the latest navigation", function(t)
    reset()
    local old_run = Async.run
    local jobs, navigations = {}, {}
    Async.run = function(work, done)
        local job
        job = {
            work = work,
            done = done,
            cancel = function() job.cancelled = true end,
        }
        jobs[#jobs + 1] = job
        return job
    end
    local ok, err = pcall(function()
        local p = plugin({
            checkNetwork = function() return true end,
            navigateToChapter = function(_, book)
                navigations[#navigations + 1] = book.book_id
                return true
            end,
        })
        p:openChapter({ book_id = "123" }, chapters, 2)
        p:openChapter({ book_id = "456" }, chapters, 3)
        t:eq(#jobs, 2)
        t:eq(jobs[1].cancelled, true)
        jobs[2].done(true, { ok = true, record = baseline })
        jobs[1].done(true, { ok = true, record = baseline })
        t:eq(#navigations, 1)
        t:eq(navigations[1], "456")
        t:eq(Sync.session_for(p, "456").book_id, "456")
        t:eq(Sync.session_for(p, "123"), nil)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("an active-session fast path supersedes an older cross-instance lookup", function(t)
    reset()
    local old_run = Async.run
    local jobs, navigations = {}, {}
    Async.run = function(work, done)
        local job = { work = work, done = done }
        job.cancel = function() job.cancelled = true end
        jobs[#jobs + 1] = job
        return job
    end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        first.checkNetwork = function() return true end
        first.navigateToChapter = function(_, book)
            navigations[#navigations + 1] = book.book_id
            return true
        end
        Sync.begin(second, "456", chapters, { ok = true, record = baseline })

        first:openChapter({ book_id = "123" }, chapters, 2)
        first:openChapter({ book_id = "456" }, chapters, 3)
        t:eq(jobs[1].cancelled, true)
        t:eq(navigations[1], "456")
        jobs[1].done(true, { ok = true, record = baseline })
        t:eq(#navigations, 1, "the stale lookup cannot navigate back to book 123")
        t:eq(Sync.session_for(first, "123"), nil)
    end)
    Async.run = old_run
    reset()
    t:ok(ok, tostring(err))
end)

T.test("old ReaderUI cleanup cannot cancel a newer instance's lookup", function(t)
    reset()
    local old_run = Async.run
    for _, cleanup in ipairs({ "onClose", "onCloseWidget" }) do
        reset()
        local jobs, navigations = {}, {}
        Async.run = function(work, done)
            local job = { work = work, done = done }
            job.cancel = function() job.cancelled = true end
            jobs[#jobs + 1] = job
            return job
        end
        local first, second = plugin(), plugin()
        for _, p in ipairs({ first, second }) do
            p.checkNetwork = function() return true end
            p.navigateToChapter = function(_, book)
                navigations[#navigations + 1] = book.book_id
                return true
            end
        end
        first:openChapter({ book_id = "123" }, chapters, 2)
        second:openChapter({ book_id = "456" }, chapters, 2)
        t:eq(jobs[1].cancelled, true, cleanup)
        first[cleanup](first)
        jobs[2].done(true, { ok = true, record = baseline })
        t:eq(#navigations, 1, cleanup)
        t:eq(navigations[1], "456", cleanup)
    end
    Async.run = old_run
    reset()
    t:ok(true)
end)

T.test("disabled-upload and preverified fast paths supersede older lookups", function(t)
    reset()
    local old_run = Async.run
    for _, mode in ipairs({ "disabled", "skip" }) do
        reset()
        local jobs, navigations = {}, {}
        Async.run = function(work, done)
            local job = { work = work, done = done }
            job.cancel = function() job.cancelled = true end
            jobs[#jobs + 1] = job
            return job
        end
        local enabled = true
        local p = plugin({
            settings = {
                get = function()
                    return { upload_enabled = enabled }
                end,
            },
            checkNetwork = function() return true end,
            navigateToChapter = function(_, book)
                navigations[#navigations + 1] = book.book_id
                return true
            end,
        })
        p:openChapter({ book_id = "123" }, chapters, 2)
        if mode == "disabled" then
            enabled = false
        else
            p._skip_progress_lookup_for = "456"
        end
        p:openChapter({ book_id = "456" }, chapters, 2)
        t:eq(jobs[1].cancelled, true, mode)
        t:eq(navigations[1], "456", mode)
        jobs[1].done(true, { ok = true, record = baseline })
        t:eq(#navigations, 1, mode .. " fast path must win")
        t:eq(Sync.session_for(p, "123"), nil, mode)
    end
    Async.run = old_run
    reset()
    t:ok(true)
end)

T.test("showing a cached catalog supersedes an older chapter lookup", function(t)
    reset()
    local old_run = Async.run
    local Menu = require("ui/widget/menu")
    local old_catalog = Content.load_catalog_cache
    local old_index = Content.load_cache_index
    local old_menu_new = rawget(Menu, "new")
    local jobs = {}
    Async.run = function(work, done)
        local job = { work = work, done = done }
        job.cancel = function() job.cancelled = true end
        jobs[#jobs + 1] = job
        return job
    end
    Content.load_catalog_cache = function() return chapters end
    Content.load_cache_index = function() return {} end
    rawset(Menu, "new", function(_, opts)
        return {
            page = 1,
            item_table = opts.item_table,
            onGotoPage = function() end,
        }
    end)
    local ok, err = pcall(function()
        local p = plugin({
            checkNetwork = function() return true end,
            navigateToChapter = function() return true end,
        })
        p:openChapter({ book_id = "123" }, chapters, 2)
        p:showChapterListing({ book_id = "456", title = "B" })
        t:eq(jobs[1].cancelled, true)
        jobs[1].done(true, { ok = true, record = baseline })
        t:eq(Sync.session_for(p, "123"), nil)
        t:eq(state.current_book.book_id, "456")
    end)
    Async.run = old_run
    Content.load_catalog_cache, Content.load_cache_index =
        old_catalog, old_index
    rawset(Menu, "new", old_menu_new)
    reset()
    t:ok(ok, tostring(err))
end)

T.test("interleaved openBook callbacks cannot reopen the stale selection", function(t)
    reset()
    local old_run = Async.run
    local old_catalog = Content.load_catalog_cache
    local old_save = Content.save_catalog_cache
    local jobs, opened = {}, {}
    Async.run = function(work, done)
        jobs[#jobs + 1] = { work = work, done = done }
        return jobs[#jobs]
    end
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    local ok, err = pcall(function()
        local p = plugin({
            patches_ok = true,
            checkNetwork = function() return true end,
            showBusy = function() end,
            closeBusy = function() end,
            openChapter = function(_, book)
                opened[#opened + 1] = book.book_id
                return true
            end,
        })
        p:openBook({ book_id = "123" })
        p:openBook({ book_id = "456" })
        jobs[1].done(true, {
            chapters = chapters,
            app_snapshot = nil,
            web_progress = nil,
        })
        t:eq(#opened, 0)
        jobs[2].done(true, {
            chapters = chapters,
            app_snapshot = { ok = true, record = baseline },
            web_progress = nil,
        })
        t:eq(#opened, 1)
        t:eq(opened[1], "456")
        t:eq(Sync.session_for(p, "456").book_id, "456")
    end)
    Async.run = old_run
    Content.load_catalog_cache, Content.save_catalog_cache = old_catalog, old_save
    reset()
    t:ok(ok, tostring(err))
end)

T.test("opening progress prefers verified App data and falls back to web only when empty", function(t)
    local p = plugin()
    local app = {
        ok = true,
        record = {
            book_id = "123", item_id = "103", read_progress = 5000,
            read_timestamp = 200,
        },
    }
    local web = {
        code = 0,
        data = {
            { book_id = "999", item_id = "999", read_progress = 9000,
              read_timestamp = 400 },
            { book_id = "123", item_id = "101", read_progress = 1000,
              read_timestamp = 100 },
        },
    }
    local selected = p:resolveOpeningProgress(app, web, true, "123")
    t:eq(selected.data[1].item_id, "103")

    local empty_app = { ok = true, record = nil }
    selected = p:resolveOpeningProgress(empty_app, web, true, "123")
    t:eq(selected.data[1].item_id, "101")

    selected = p:resolveOpeningProgress(app, nil, true, "123")
    t:eq(selected.data[1].item_id, "103")

    local wrong_app = {
        ok = true,
        record = {
            book_id = "456", item_id = "999", read_progress = 9000,
            read_timestamp = 500,
        },
    }
    selected = p:resolveOpeningProgress(wrong_app, web, true, "123")
    t:eq(selected.data[1].item_id, "101",
        "an App record for another book cannot replace the requested book")

    web.data[2].read_timestamp = 300
    selected = p:resolveOpeningProgress(app, web, true, "123")
    t:eq(selected.data[1].item_id, "101",
        "a clearly newer timestamped web position may supersede App")
    t:eq(p:resolveOpeningProgress(app, web, false, "123"), nil)
end)

T.test("repeated chapter click preserves the running download and releases its lock", function(t)
    local old_run = Async.run
    local old_find = Content.find_chapter_file
    local old_save = Content.save_cache_index
    local jobs = {}
    Async.run = function(work, done)
        local job = { work = work, done = done }
        job.cancel = function() job.cancelled = true end
        jobs[#jobs + 1] = job
        return job
    end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    local ok, err = pcall(function()
        local p = plugin({
            showBusy = function(self) self.busy = true end,
            closeBusy = function(self) self.busy = false end,
            showReaderUI = function(self)
                rawset(self, "opened", (rawget(self, "opened") or 0) + 1)
            end,
        })
        local book = { book_id = "123", cached_chapters = {} }

        t:ok(p:navigateToChapter(book, chapters, 2))
        local accepted_generation = Sync._coordinator.navigation_generation
        t:eq(#jobs, 1)
        t:eq(state.is_downloading, true)
        t:eq(p.busy, true)

        t:eq(p:navigateToChapter(book, chapters, 3), false,
            "a second click is rejected while the accepted download runs")
        t:eq(#jobs, 1, "the rejected click must not start another download")
        t:eq(Sync._coordinator.navigation_generation, accepted_generation,
            "the rejected click must not invalidate the accepted download")

        jobs[1].done(true, {
            path = "/fanqie/102.html",
            rate_info = {},
        })
        t:eq(state.is_downloading, false)
        t:eq(rawget(state, "chapter_download_task"), nil)
        t:eq(p.busy, false)
        t:eq(rawget(p, "opened"), 1)

        t:ok(p:navigateToChapter(book, chapters, 3),
            "navigation works again after the original download completes")
        t:eq(#jobs, 2)
        jobs[2].done(false, nil, "test cleanup")
    end)
    Async.run = old_run
    Content.find_chapter_file = old_find
    Content.save_cache_index = old_save
    reset()
    t:ok(ok, tostring(err))
end)

T.test("a stale chapter completion cannot clear a newer instance's download", function(t)
    local old_run = Async.run
    local old_find = Content.find_chapter_file
    local old_save = Content.save_cache_index
    local jobs = {}
    Async.run = function(work, done)
        local job = { work = work, done = done }
        job.cancel = function() job.cancelled = true end
        jobs[#jobs + 1] = job
        return job
    end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        for _, p in ipairs({ first, second }) do
            p.showBusy = function(self) self.busy = true end
            p.closeBusy = function(self) self.busy = false end
            p.showReaderUI = function(self)
                rawset(self, "opened", (rawget(self, "opened") or 0) + 1)
            end
        end
        local book = { book_id = "123", cached_chapters = {} }

        t:ok(first:navigateToChapter(book, chapters, 2))
        local old_job = jobs[1]
        first:onClose()
        t:eq(state.is_downloading, false,
            "closing the owning instance retires its lock")

        t:ok(second:navigateToChapter(book, chapters, 3))
        local fresh_job = jobs[2]
        t:eq(state.is_downloading, true)
        t:eq(second.busy, true)

        old_job.done(true, {
            path = "/fanqie/102.html",
            rate_info = {},
        })
        t:eq(state.is_downloading, true,
            "the stale completion must not release the newer lock")
        t:eq(second.busy, true)
        t:eq(rawget(second, "opened"), nil)
        t:eq(rawget(first, "opened"), nil)

        fresh_job.done(true, {
            path = "/fanqie/103.html",
            rate_info = {},
        })
        t:eq(state.is_downloading, false)
        t:eq(second.busy, false)
        t:eq(rawget(second, "opened"), 1)
    end)
    Async.run = old_run
    Content.find_chapter_file = old_find
    Content.save_cache_index = old_save
    reset()
    t:ok(ok, tostring(err))
end)

T.test("stale end-of-book completion cannot clear a newer navigation task", function(t)
    local old_run = Async.run
    local old_find = Content.find_chapter_file
    local old_save = Content.save_cache_index
    local jobs = {}
    Async.run = function(work, done)
        local job = { work = work, done = done }
        job.cancel = function() job.cancelled = true end
        jobs[#jobs + 1] = job
        return job
    end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    local ok, err = pcall(function()
        local first, second = plugin(), plugin()
        for _, p in ipairs({ first, second }) do
            p.showBusy = function(self) self.busy = true end
            p.closeBusy = function(self) self.busy = false end
            p.showReaderUI = function(self)
                rawset(self, "opened", (rawget(self, "opened") or 0) + 1)
            end
        end
        first.isCurrentDocFanqie = function() return true end
        local book = { book_id = "123", cached_chapters = {} }
        state.current_book = book
        state.current_chapters = chapters
        state.current_chapter_index = 1

        t:ok(first:onEndOfBook())
        t:eq(#jobs, 1)
        t:eq(state.is_downloading, true)
        t:eq(state.end_of_book_jumping, true)
        local old_job = jobs[1]

        first:onClose()
        t:eq(state.is_downloading, false)
        t:eq(state.end_of_book_jumping, false)

        t:ok(second:navigateToChapter(book, chapters, 3))
        local fresh_job = jobs[2]
        old_job.done(false, nil, "stale")
        t:eq(state.is_downloading, true,
            "a stale end-of-book callback cannot clear a newer download")
        t:eq(state.end_of_book_jumping, false)
        t:eq(second.busy, true)
        t:eq(rawget(second, "opened"), nil)

        fresh_job.done(true, {
            path = "/fanqie/103.html",
            rate_info = {},
        })
        t:eq(state.is_downloading, false)
        t:eq(rawget(second, "opened"), 1)
    end)
    Async.run = old_run
    Content.find_chapter_file = old_find
    Content.save_cache_index = old_save
    reset()
    t:ok(ok, tostring(err))
end)

T.test("stale chapter download closes only its own busy widget", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, _, chapter)
        return "/fanqie/" .. tostring(chapter.itemId) .. ".html", nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(self, path)
                opened[#opened + 1] = path
                rawset(self, "opened_path", path)
            end,
        })

        local book_a = { book_id = "123", cached_chapters = {} }
        t:ok(p:navigateToChapter(book_a, chapters, 2))
        local download_task = rawget(p, "_reader_navigation_task")
        local download_handle = download_task.handle
        local download_pid = download_handle.pid
        local download_widget = rawget(p, "_busy_widgets")[download_task]
        t:ok(ui_manager.visible[download_widget])

        p:openBook({ book_id = "456" })
        local open_pid = runtime.next_pid - 1
        local open_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[download_widget],
            "the older download widget remains visible while it runs")
        t:ok(ui_manager.visible[open_widget],
            "openBook installs a distinct busy widget")
        t:ok(open_widget ~= download_widget)

        runtime.done[download_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[download_widget], nil,
            "the stale chapter task closes the widget it created")
        t:eq(ui_manager.visible[open_widget], true,
            "the stale chapter task leaves the newer openBook busy visible")
        t:eq(rawget(p, "_busy_msg"), open_widget)
        t:eq(#opened, 0)

        runtime.done[open_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[open_widget], nil,
            "openBook closes its own widget before starting its chapter")
        local fresh_task = rawget(p, "_reader_navigation_task")
        local fresh_handle = fresh_task.handle
        local fresh_widget = rawget(p, "_busy_widgets")[fresh_task]
        t:ok(ui_manager.visible[fresh_widget])
        t:eq(#opened, 0)

        runtime.done[fresh_handle.pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[fresh_widget], nil)
        t:eq(next(ui_manager.visible), nil,
            "no busy widget is left after both generations finish")
        t:eq(rawget(p, "_busy_msg"), nil)
        t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
        t:eq(#(rawget(p, "_busy_widget_order") or {}), 0)
        t:eq(#opened, 1)
        t:eq(rawget(p, "opened_path"), "/fanqie/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("new openBook completion retires an older chapter download", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, book, chapter)
        return "/fanqie/" .. tostring(book.book_id) .. "/" .. tostring(chapter.itemId) .. ".html",
            nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            patches_ok = true,
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(self, path)
                opened[#opened + 1] = path
                rawset(self, "opened_path", path)
            end,
        })

        local book_a = { book_id = "123", cached_chapters = {} }
        t:ok(p:navigateToChapter(book_a, chapters, 2))
        local old_task = rawget(p, "_reader_navigation_task")
        local old_widget = rawget(p, "_busy_widgets")[old_task]
        local old_pid = old_task.handle.pid

        p:openBook({ book_id = "456", title = "B" })
        local open_pid = runtime.next_pid - 1
        local open_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[old_widget])
        t:ok(ui_manager.visible[open_widget])

        runtime.done[open_pid] = true
        drainScheduledCallbacks()
        t:ok(runtime.terminated[1] == old_pid,
            "the accepted B selection physically retires A")
        t:eq(ui_manager.visible[old_widget], nil)
        t:eq(ui_manager.visible[open_widget], nil)
        t:eq(state.is_downloading, true,
            "the accepted B chapter replaces A's shared lock")
        t:eq(state.current_book.book_id, "456")
        local fresh_task = rawget(p, "_reader_navigation_task")
        t:ok(fresh_task ~= nil and fresh_task ~= old_task)
        t:ok(ui_manager.visible[rawget(p, "_busy_widgets")[fresh_task]])
        t:eq(#opened, 0)

        runtime.done[old_pid] = true
        drainScheduledCallbacks()
        t:eq(rawget(p, "_reader_navigation_task"), fresh_task,
            "A's late completion cannot clear or replace B")
        t:eq(#opened, 0)

        runtime.done[fresh_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(state.is_downloading, false)
        t:eq(#opened, 1)
        t:eq(opened[1], "/fanqie/456/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("new instance openBook retires an old instance chapter lock", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, book, chapter)
        return "/fanqie/" .. tostring(book.book_id) .. "/" .. tostring(chapter.itemId) .. ".html",
            nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local function new_plugin()
            return plugin({
                patches_ok = true,
                settings = {
                    get = function(_, key)
                        if key == "sync" then
                            return { upload_enabled = false, pull_on_open = false }
                        end
                        return {}
                    end,
                },
                client = {},
                checkNetwork = function() return true end,
                showReaderUI = function(_, path)
                    opened[#opened + 1] = path
                end,
            })
        end
        local old_instance, new_instance = new_plugin(), new_plugin()

        t:ok(old_instance:navigateToChapter(
            { book_id = "123", cached_chapters = {} }, chapters, 2))
        local old_task = rawget(old_instance, "_reader_navigation_task")
        local old_pid = old_task.handle.pid

        new_instance:openBook({ book_id = "456", title = "B" })
        local open_pid = runtime.next_pid - 1
        runtime.done[open_pid] = true
        drainScheduledCallbacks()

        t:eq(old_task.handle._cancelled, true,
            "the old instance's navigation handle is retired")
        t:eq(runtime.terminated[1], old_pid)
        local fresh_task = rawget(new_instance, "_reader_navigation_task")
        t:ok(fresh_task ~= nil)
        t:eq(state.current_book.book_id, "456")
        t:eq(#opened, 0)

        runtime.done[fresh_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(#opened, 1)
        t:eq(opened[1], "/fanqie/456/101.html")
        t:eq(state.is_downloading, false)
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("a delayed openBook cannot revive after a newer openBook", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, book, chapter)
        return "/fanqie/" .. tostring(book.book_id) .. "/" .. tostring(chapter.itemId) .. ".html",
            nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            patches_ok = true,
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(_, path)
                opened[#opened + 1] = path
            end,
        })

        t:ok(p:navigateToChapter(
            { book_id = "123", cached_chapters = {} }, chapters, 2))
        local old_task = rawget(p, "_reader_navigation_task")
        local old_pid = old_task.handle.pid

        p:openBook({ book_id = "456", title = "B" })
        local b_pid = runtime.next_pid - 1
        p:openBook({ book_id = "789", title = "C" })
        local c_pid = runtime.next_pid - 1

        runtime.done[b_pid] = true
        drainScheduledCallbacks()
        t:eq(#opened, 0)
        t:eq(old_task.handle._cancelled, false,
            "a stale B completion must not retire anything")
        t:eq(state.current_book.book_id, "789")

        runtime.done[c_pid] = true
        drainScheduledCallbacks()
        t:ok(old_task.handle._cancelled)
        t:eq(runtime.terminated[1], old_pid)
        local fresh_task = rawget(p, "_reader_navigation_task")
        t:ok(fresh_task ~= nil)
        t:eq(#opened, 0)

        runtime.done[old_pid] = true
        drainScheduledCallbacks()
        t:eq(rawget(p, "_reader_navigation_task"), fresh_task)
        t:eq(#opened, 0)

        runtime.done[fresh_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(#opened, 1)
        t:eq(opened[1], "/fanqie/789/101.html",
            "only the latest accepted book reaches the reader")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("an offline openBook without cache preserves the running navigation", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    local fetched_book_id
    Content.fetch_chapter_html = function(_, _, book, chapter)
        fetched_book_id = book.book_id
        return "/fanqie/" .. tostring(book.book_id) .. "/" .. tostring(chapter.itemId) .. ".html",
            nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local old_instance = plugin({
            settings = { get = function() return {} end },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(_, path)
                opened[#opened + 1] = path
            end,
        })
        local offline_instance = plugin({
            patches_ok = true,
            settings = { get = function() return {} end },
            client = {},
            checkNetwork = function() return false end,
            showReaderUI = function(_, path)
                opened[#opened + 1] = path
            end,
        })

        t:ok(old_instance:navigateToChapter(
            { book_id = "123", cached_chapters = {} }, chapters, 2))
        local old_task = rawget(old_instance, "_reader_navigation_task")
        local generation = Sync._coordinator.navigation_generation
        local next_pid = runtime.next_pid

        offline_instance:openBook({ book_id = "456", title = "B" })
        t:eq(Sync._coordinator.navigation_generation, generation,
            "a rejected offline selection does not supersede A")
        t:eq(runtime.next_pid, next_pid, "the rejected selection starts no work")
        t:eq(old_task.handle._cancelled, false)
        t:eq(state.current_book.book_id, "123")

        runtime.done[old_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(fetched_book_id, "123")
        t:eq(#opened, 1)
        t:eq(opened[1], "/fanqie/123/102.html",
            "the already accepted A navigation can still complete")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("accepted openBook waits for an unrelated valid download lock", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, book, chapter)
        return "/fanqie/" .. tostring(book.book_id) .. "/" .. tostring(chapter.itemId) .. ".html",
            nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            patches_ok = true,
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(_, path)
                opened[#opened + 1] = path
            end,
        })
        local unrelated_download = { owner = {}, reader_task = nil }
        state.chapter_download_task = unrelated_download
        state.is_downloading = true

        p:openBook({ book_id = "456", title = "B" })
        local open_pid = runtime.next_pid - 1
        runtime.done[open_pid] = true
        drainScheduledCallbacks()

        t:eq(state.chapter_download_task, unrelated_download,
            "the accepted book never cancels unrelated valid work")
        t:eq(state.is_downloading, true)
        t:eq(#runtime.terminated, 0)
        t:eq(#opened, 0)

        state.chapter_download_task = nil
        state.is_downloading = false
        drainScheduledCallbacks()
        local fresh_task = rawget(p, "_reader_navigation_task")
        t:ok(fresh_task ~= nil)
        t:eq(#opened, 0)

        runtime.done[fresh_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(#opened, 1)
        t:eq(opened[1], "/fanqie/456/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("interleaved openBook requests release their own busy widgets", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, _, chapter)
        return "/fanqie/" .. tostring(chapter.itemId) .. ".html", nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(self, path)
                opened[#opened + 1] = path
                rawset(self, "opened_path", path)
            end,
        })

        p:openBook({ book_id = "123" })
        local first_pid = runtime.next_pid - 1
        local first_widget = rawget(p, "_busy_msg")
        p:openBook({ book_id = "456" })
        local second_pid = runtime.next_pid - 1
        local second_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[first_widget])
        t:ok(ui_manager.visible[second_widget])
        t:ok(first_widget ~= second_widget)

        runtime.done[first_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[first_widget], nil,
            "the stale first openBook releases its own widget")
        t:eq(ui_manager.visible[second_widget], true,
            "the stale first openBook leaves the current request visible")
        t:eq(rawget(p, "_busy_msg"), second_widget)
        t:eq(#opened, 0)

        runtime.done[second_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[second_widget], nil)
        local chapter_task = rawget(p, "_reader_navigation_task")
        local chapter_widget = rawget(p, "_busy_widgets")[chapter_task]
        t:ok(ui_manager.visible[chapter_widget])
        t:eq(#opened, 0)

        local chapter_handle = chapter_task.handle
        runtime.done[chapter_handle.pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[chapter_widget], nil)
        t:eq(next(ui_manager.visible), nil,
            "finishing the accepted openBook leaves no stale busy widget")
        t:eq(rawget(p, "_busy_msg"), nil)
        t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
        t:eq(#(rawget(p, "_busy_widget_order") or {}), 0)
        t:eq(#opened, 1)
        t:eq(rawget(p, "opened_path"), "/fanqie/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("legacy close cannot consume a newer owned busy widget", function(t)
    local p = plugin()
    local legacy_widget = p:showBusy("legacy")
    local owned_task = {}
    local owned_widget = p:showBusy("owned", owned_task)

    t:ok(ui_manager.visible[legacy_widget])
    t:ok(ui_manager.visible[owned_widget])
    t:ok(p:hasBusy())
    t:ok(p:hasBusy(owned_task))

    p:closeBusy()
    t:eq(ui_manager.visible[legacy_widget], nil)
    t:eq(ui_manager.visible[owned_widget], true)
    t:eq(rawget(p, "_busy_msg"), owned_widget)
    t:eq(p:hasBusy(), false)
    t:ok(p:hasBusy(owned_task))

    p:closeBusy()
    t:eq(ui_manager.visible[owned_widget], true,
        "a repeated legacy close is idempotent and still cannot touch owned work")

    p:closeBusy(owned_task)
    t:eq(next(ui_manager.visible), nil)
    t:eq(rawget(p, "_busy_msg"), nil)
    t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
end)

T.test("stale catalog lookup releases only its own busy widget", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, _, chapter)
        return "/fanqie/" .. tostring(chapter.itemId) .. ".html", nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            patches_ok = true,
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showReaderUI = function(self, path)
                opened[#opened + 1] = path
                rawset(self, "opened_path", path)
            end,
        })

        p:showChapterListing({ book_id = "123", title = "A" },
            { force_refresh = true })
        local catalog_pid = runtime.next_pid - 1
        local catalog_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[catalog_widget])

        p:openBook({ book_id = "456", title = "B" })
        local open_pid = runtime.next_pid - 1
        local open_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[catalog_widget])
        t:ok(ui_manager.visible[open_widget])
        t:ok(catalog_widget ~= open_widget)

        runtime.done[catalog_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[catalog_widget], nil,
            "the stale catalog lookup releases its own widget")
        t:eq(ui_manager.visible[open_widget], true,
            "the stale catalog lookup leaves the newer openBook UI visible")
        t:eq(rawget(p, "_busy_msg"), open_widget)
        t:eq(#opened, 0)

        runtime.done[open_pid] = true
        drainScheduledCallbacks()
        local chapter_task = rawget(p, "_reader_navigation_task")
        local chapter_widget = rawget(p, "_busy_widgets")[chapter_task]
        t:ok(ui_manager.visible[chapter_widget])
        t:eq(#opened, 0)

        runtime.done[chapter_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[chapter_widget], nil)
        t:eq(next(ui_manager.visible), nil)
        t:eq(#opened, 1)
        t:eq(rawget(p, "opened_path"), "/fanqie/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("stale bookshelf refresh releases only its own busy widget", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_save_catalog = Content.save_catalog_cache
    local old_find = Content.find_chapter_file
    local old_fetch_chapter = Content.fetch_chapter_html
    local old_fetch_catalog = Content.fetch_catalog
    local old_save_index = Content.save_cache_index
    Content.load_catalog_cache = function() return nil end
    Content.save_catalog_cache = function() end
    Content.find_chapter_file = function() return nil end
    Content.save_cache_index = function() end
    Content.fetch_catalog = function() return chapters end
    Content.fetch_chapter_html = function(_, _, _, chapter)
        return "/fanqie/" .. tostring(chapter.itemId) .. ".html", nil, nil, {}
    end
    local ok, err = pcall(function()
        local opened = {}
        local p = plugin({
            patches_ok = true,
            settings = {
                get = function(_, key)
                    if key == "sync" then
                        return { upload_enabled = false, pull_on_open = false }
                    end
                    return {}
                end,
            },
            client = {},
            checkNetwork = function() return true end,
            showBookList = function() end,
            get_shelf = function() return {} end,
            showReaderUI = function(self, path)
                opened[#opened + 1] = path
                rawset(self, "opened_path", path)
            end,
        })

        p:showBookshelf({ force_refresh = true })
        local shelf_pid = runtime.next_pid - 1
        local shelf_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[shelf_widget])

        p:openBook({ book_id = "456", title = "B" })
        local open_pid = runtime.next_pid - 1
        local open_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[shelf_widget])
        t:ok(ui_manager.visible[open_widget])
        t:ok(shelf_widget ~= open_widget)

        runtime.done[shelf_pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[shelf_widget], nil,
            "the stale shelf refresh releases its own widget")
        t:eq(ui_manager.visible[open_widget], true,
            "the stale shelf refresh cannot close the newer openBook widget")
        t:eq(rawget(p, "_busy_msg"), open_widget)
        t:eq(#opened, 0)

        runtime.done[open_pid] = true
        drainScheduledCallbacks()
        local chapter_task = rawget(p, "_reader_navigation_task")
        local chapter_widget = rawget(p, "_busy_widgets")[chapter_task]
        t:ok(ui_manager.visible[chapter_widget])
        t:eq(#opened, 0)

        runtime.done[chapter_task.handle.pid] = true
        drainScheduledCallbacks()
        t:eq(ui_manager.visible[chapter_widget], nil)
        t:eq(next(ui_manager.visible), nil)
        t:eq(#opened, 1)
        t:eq(rawget(p, "opened_path"), "/fanqie/101.html")
    end)
    Content.load_catalog_cache = old_catalog
    Content.save_catalog_cache = old_save_catalog
    Content.find_chapter_file = old_find
    Content.fetch_chapter_html = old_fetch_chapter
    Content.fetch_catalog = old_fetch_catalog
    Content.save_cache_index = old_save_index
    reset()
    t:ok(ok, tostring(err))
end)

T.test("cancelled catalog, shelf, and book download tasks release token widgets", function(t)
    local runtime = configureAsyncTransport()
    local old_catalog = Content.load_catalog_cache
    local old_fetch_catalog = Content.fetch_catalog
    Content.load_catalog_cache = function() return nil end
    Content.fetch_catalog = function() return chapters end
    local ok, err = pcall(function()
        local p = plugin({
            patches_ok = true,
            settings = { get = function() return {} end },
            client = {},
            checkNetwork = function() return true end,
            get_chapters = function() return chapters end,
            get_shelf = function() return {} end,
            showBookList = function() end,
        })

        p:showChapterListing({ book_id = "123", title = "A" },
            { force_refresh = true })
        local listing_pid = runtime.next_pid - 1
        local listing_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[listing_widget])
        p:onClose()
        t:eq(ui_manager.visible[listing_widget], nil,
            "ordinary close releases the cancelled catalog widget")
        t:ok(#runtime.terminated >= 1)
        t:eq(rawget(p, "_busy_msg"), nil)
        t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
        t:eq(next(ui_manager.visible), nil)
        drainScheduledCallbacks()
        t:eq(next(ui_manager.visible), nil)

        runtime.terminated = {}
        p:_startBookDownload({ book_id = "123", title = "A" })
        local download_pid = runtime.next_pid - 1
        local download_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[download_widget])
        p:onClose()
        t:eq(ui_manager.visible[download_widget], nil,
            "ordinary close releases the cancelled book download widget")
        t:eq(runtime.terminated[1], download_pid)
        t:eq(rawget(p, "_busy_msg"), nil)
        t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
        t:eq(next(ui_manager.visible), nil)
        drainScheduledCallbacks()
        t:eq(next(ui_manager.visible), nil)

        runtime.terminated = {}
        p:showBookshelf({ force_refresh = true })
        local shelf_pid = runtime.next_pid - 1
        local shelf_widget = rawget(p, "_busy_msg")
        t:ok(ui_manager.visible[shelf_widget])
        p:onClose()
        t:eq(ui_manager.visible[shelf_widget], nil,
            "ordinary close releases the cancelled shelf refresh widget")
        t:eq(runtime.terminated[1], shelf_pid)
        t:eq(rawget(p, "_busy_msg"), nil)
        t:eq(next(rawget(p, "_busy_widgets") or {}), nil)
        t:eq(next(ui_manager.visible), nil)
        drainScheduledCallbacks()
        t:eq(next(ui_manager.visible), nil)
    end)
    Content.load_catalog_cache = old_catalog
    Content.fetch_catalog = old_fetch_catalog
    reset()
    t:ok(ok, tostring(err))
end)

T.test("old ReaderUI close leaves a newer instance lookup running through real Async", function(t)
    local runtime = configureAsyncTransport()
    t:ok(Async.is_available(), "real Async subprocess path is active")

    local first, second = plugin(), plugin()
    local navigations = {}
    for _, p in ipairs({ first, second }) do
        p.checkNetwork = function() return true end
        p.navigateToChapter = function(_, book)
            navigations[#navigations + 1] = book.book_id
            return true
        end
        p.client = {
            fetch_app_read_progress = function(_, ids)
                return { {
                    book_id = ids[1],
                    item_id = "101",
                    read_progress = 1000,
                    read_timestamp = 100,
                } }
            end,
        }
    end

    t:ok(first:openChapter({ book_id = "123" }, chapters, 2))
    local first_request = rawget(first, "_progress_lookup_request")
    local first_handle = rawget(first, "_progress_lookup_handle")
    local first_pid = first_handle.pid
    t:eq(first_handle._owner, first)

    t:ok(second:openChapter({ book_id = "456" }, chapters, 2))
    local second_request = rawget(second, "_progress_lookup_request")
    local second_handle = rawget(second, "_progress_lookup_handle")
    t:eq(second_handle._owner, second)
    t:eq(first_request.handle._cancelled, true)
    t:eq(rawget(first, "_progress_lookup_request"), nil,
        "the invalidated request clears its local latch on cancellation")
    t:eq(#runtime.terminated, 1)
    t:eq(runtime.terminated[1], first_pid)

    local upload = Async.run(function() return true end, nil, {
        owner = first,
        kind = "progress_upload",
    })
    upload._progress_upload = true
    rawset(first, "_progress_upload_handle", upload)

    first:onClose()
    t:eq(second_handle._cancelled, false,
        "the old instance cannot cancel the newer lookup")
    t:eq(rawget(second, "_progress_lookup_request"), second_request)
    t:eq(Sync._coordinator.lookups[second_request], true)
    t:eq(upload._cancelled, false,
        "ordinary close still preserves an authorized upload")
    t:eq(#runtime.terminated, 1,
        "old cleanup does not terminate a newer lookup or upload")

    runtime.done[second_handle.pid] = true
    runtime.done[upload.pid] = true
    drainScheduledCallbacks()

    t:eq(#navigations, 1)
    t:eq(navigations[1], "456",
        "the surviving lookup completes and navigates the newer selection")
    t:eq(rawget(second, "_progress_lookup_request"), nil)
    t:eq(Sync._coordinator.lookups[second_request], nil)
    t:eq(Sync.navigation_is_current(second_request.generation), true)
    for _, pid in ipairs(runtime.terminated) do
        t:ok(pid ~= second_handle.pid,
            "the newer lookup child was never terminated")
        t:ok(pid ~= upload.pid,
            "the upload child was never terminated by ordinary close")
    end
end)

package.loaded["fanqie.content"] = previous_content
package.loaded["fanqie.bookshelf"] = previous_bookshelf
package.loaded["fanqie.reader_navigation"] = previous_reader_navigation
T.test = register_test
