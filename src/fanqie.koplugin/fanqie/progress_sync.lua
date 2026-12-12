local M = {}

local coordinator = {
    attempts = {},
    current = {},
    documents = {},
    bindings = {},
    write_attempt = nil,
    next_id = 0,
    next_binding_id = 0,
    navigation_generation = 0,
    navigation_owner = nil,
    lookups = {},
}
M._coordinator = coordinator
M.CONFIRM_READ_ATTEMPTS = 3

local function number(value)
    local parsed = tonumber(value)
    if not parsed or parsed ~= parsed
        or parsed == math.huge or parsed == -math.huge then
        return nil
    end
    return parsed
end

local function numeric_scalar(value)
    if type(value) == "number" then return number(value) end
    if type(value) == "string" and value ~= "" then return number(value) end
    return nil
end

local function identifier(value)
    if type(value) == "string" or type(value) == "number" then
        return tostring(value)
    end
    return nil
end

local function same(a, b)
    if a == nil or b == nil then return a == b end
    if identifier(a.item_id) ~= identifier(b.item_id) then return false end
    for _, key in ipairs({
        "read_timestamp", "read_timestamp_ms", "read_progress", "item_progress_rate",
    }) do
        local av, bv = numeric_scalar(a[key]), numeric_scalar(b[key])
        if av == nil or bv == nil then
            if av ~= bv then return false end
        elseif av ~= bv then
            return false
        end
    end
    return true
end
M.same = same

local function ordinal(chapters, item_id)
    local wanted = identifier(item_id)
    for index, chapter in ipairs(chapters or {}) do
        if identifier(chapter.itemId or chapter.item_id) == wanted then
            return index
        end
    end
end

local function item_fraction(record)
    if not record then return nil end
    -- App item_progress_rate is a chapter percentage in [0, 100]. It is not
    -- interchangeable with the whole-book progress_rate in [0, 1].
    local percent = number(record.item_progress_rate)
    if not percent or percent < 0 or percent > 100 then return nil end
    return percent / 100
end

local function whole_position(record, chapters, chapter_index)
    if not record or not chapters or not chapter_index then return nil end
    local whole = number(record.read_progress)
    if not whole or whole < 0 or whole > 10000 then return nil end
    local fraction = whole / 10000 * #chapters - (chapter_index - 1)
    return math.max(0, math.min(1, fraction))
end

local function timestamp_ms(record)
    if not record then return nil end
    local seconds = number(record.read_timestamp)
    local millis = number(record.read_timestamp_ms)
    if seconds and millis then return math.max(seconds * 1000, millis) end
    if seconds then return seconds * 1000 end
    if millis then return millis end
end

local function fresh_readback(after, baseline, intent, progress)
    if not after or identifier(after.item_id) ~= identifier(intent.item_id)
        or number(after.read_progress) ~= progress then
        return false
    end

    local returned_fraction = item_fraction(after)
    local target = number(intent.fraction)
    if returned_fraction and target
        and math.abs(returned_fraction - target) >= 0.000001 then
        -- Whole-book progress is rounded for long books.  A newer timestamp
        -- cannot prove this write when an explicit chapter position still
        -- points at an older local position.
        return false
    end

    local returned_time = timestamp_ms(after)
    local baseline_time = timestamp_ms(baseline)
    if returned_time and (not baseline_time or returned_time > baseline_time) then
        return true
    end

    if returned_fraction then
        if target and math.abs(returned_fraction - target) < 0.000001 then
            local baseline_fraction = item_fraction(baseline)
            if not baseline_fraction
                or math.abs(returned_fraction - baseline_fraction) >= 0.000001 then
                return true
            end
        end
    end

    return false
end

local function read_confirmation(client, intent, progress)
    local last_error
    for _ = 1, M.CONFIRM_READ_ATTEMPTS do
        local ok, records = pcall(client.fetch_app_read_progress, client, { intent.book_id })
        if ok and type(records) == "table" then
            local after = records[1]
            if fresh_readback(after, intent.baseline, intent, progress) then
                return after
            end
        else
            last_error = records
        end
        if intent.after_confirm_read then
            pcall(intent.after_confirm_read)
        end
    end
    return nil, last_error
end

function M.upload(client, intent)
    local current = client:fetch_app_read_progress({ intent.book_id })[1]
    if not same(current, intent.baseline) then
        return { status = "conflict" }
    end
    if current and intent.timestamp < (number(current.read_timestamp) or 0) then
        return { status = "conflict" }
    end

    local chapter_index = ordinal(intent.chapters, intent.item_id)
    assert(chapter_index and #intent.chapters > 0,
        "Reading chapter is missing from directory")
    local fraction = number(intent.fraction)
    assert(fraction and fraction >= 0 and fraction <= 1, "Invalid chapter progress")

    local cloud_index = current and ordinal(intent.chapters, current.item_id)
    if current and (not cloud_index or chapter_index < cloud_index) then
        return { status = "behind", baseline = current }
    end
    if current and chapter_index == cloud_index then
        local cloud_fraction = item_fraction(current)
            or whole_position(current, intent.chapters, cloud_index)
        if not cloud_fraction then
            -- With no trustworthy ordering field, an existing same-chapter
            -- record must win. Guessing here could overwrite a newer device.
            return { status = "behind", baseline = current }
        end
        if fraction <= cloud_fraction then
            return { status = "behind", baseline = current }
        end
    end

    local progress = math.floor(
        (chapter_index - 1 + fraction) / #intent.chapters * 10000 + 0.5)
    local ok, result = pcall(client.post_json, client,
        require("fanqie.fanqie").update_progress_url(), {
            book_id = intent.book_id,
            item_id = intent.item_id,
            read_progress = progress,
            index = 0,
            read_timestamp = tostring(intent.timestamp),
            genre_type = 0,
        }, { redirect = false, timeout = 15 })
    if not ok or type(result) ~= "table" or tonumber(result.code) ~= 0 then
        return { status = "unconfirmed" }
    end

    local after = read_confirmation(client, intent, progress)
    if not after then return { status = "unconfirmed" } end
    client:clear_shelf_cache()
    return { status = "synced", baseline = after }
end

local function upload_enabled(plugin)
    local shared_enabled
    local ok_settings, Settings = pcall(require, "fanqie.settings")
    if ok_settings and type(Settings.is_upload_enabled) == "function" then
        local ok_state, enabled = pcall(Settings.is_upload_enabled)
        if ok_state then shared_enabled = enabled ~= false end
    end
    if shared_enabled == false then return false end
    if not plugin or not plugin.settings or not plugin.settings.get then
        return shared_enabled ~= false
    end
    local ok, sync = pcall(plugin.settings.get, plugin.settings, "sync", {})
    if not ok then return false end
    return type(sync) ~= "table" or sync.upload_enabled ~= false
end

local function attempt_runnable(attempt)
    return attempt and coordinator.attempts[attempt.id] == attempt
        and attempt.authorized and not attempt.paused and not attempt.retired
        and not attempt.busy and attempt.pending
        and not attempt.owner._exiting and upload_enabled(attempt.owner)
end

local function retire_if_idle(attempt)
    if not attempt or attempt.busy or attempt.pending then return false end
    local has_binding = false
    for _, binding in pairs(attempt.bindings or {}) do
        if binding.active then has_binding = true; break end
    end
    if has_binding then return false end
    coordinator.attempts[attempt.id] = nil
    if coordinator.current[attempt.book_id] == attempt then
        coordinator.current[attempt.book_id] = nil
    end
    attempt.authorized = false
    attempt.retired = true
    local owner = attempt.owner
    if owner and owner._progress_sync == attempt then
        owner._progress_sync = nil
    end
    attempt.owner = nil
    attempt.run_plugin = nil
    attempt.handle = nil
    attempt.intent = nil
    attempt.chapters = nil
    return true
end

local function schedule_next()
    if coordinator.write_attempt then return nil end
    for _, attempt in pairs(coordinator.attempts) do
        if attempt_runnable(attempt) then
            M.flush(attempt.owner, attempt)
            return attempt
        end
    end
    return nil
end

local function finish_attempt(attempt, ok, result)
    local intent = attempt.intent
    local runner = attempt.run_plugin or attempt.owner
    attempt.busy = false
    attempt.intent = nil
    attempt.handle = nil
    if coordinator.write_attempt == attempt then coordinator.write_attempt = nil end
    if runner then
        runner._progress_upload_busy = false
        runner._progress_upload_handle = nil
    end

    local status = ok and type(result) == "table" and result.status or "unconfirmed"
    local ok_log, log = pcall(require, "fanqie.logger")
    if ok_log then
        log.info("progress upload: status=" .. status, "book=" .. attempt.book_id)
    end

    if status == "synced" then
        attempt.baseline = result.baseline
        attempt.last_item = intent.item_id
        attempt.last_fraction = intent.fraction
        if attempt.pending
            and same(attempt.pending.baseline, intent.baseline) then
            -- This pending position was queued while our own write was in
            -- flight. Its preflight baseline is now stale only because of the
            -- write we just confirmed, so it is safe to advance conditionally.
            attempt.pending.baseline = result.baseline
        end
        local current = coordinator.current[attempt.book_id]
        if current and current ~= attempt
            and same(current.baseline, intent.baseline) then
            -- The reopening check happened while our own write was in flight
            -- and saw the pre-write baseline. Carry only this confirmed own
            -- result into the new attempt; an external change leaves it alone.
            current.baseline = result.baseline
            if current.pending and same(current.pending.baseline, intent.baseline) then
                current.pending.baseline = result.baseline
            end
        end
        if attempt.owner and attempt.owner.client
            and attempt.owner.client.clear_shelf_cache then
            attempt.owner.client:clear_shelf_cache()
        end
    elseif status == "behind" then
        attempt.baseline = result and result.baseline or attempt.baseline
        if attempt.pending
            and same(attempt.pending.baseline, intent.baseline) then
            -- The processed position was behind the cloud. A later queued
            -- position belongs to a separate event and must still be checked.
            attempt.pending.baseline = attempt.baseline
        end
    else
        attempt.paused = true
        attempt.pending = nil
        if attempt.owner and not attempt.owner._exiting
            and attempt.owner.showInfo then
            attempt.owner:showInfo(status == "conflict"
                and "官方阅读记录已更新，本书已暂停上传。请重新打开书籍读取最新进度。"
                or "阅读进度上传未能确认，本书已暂停上传。联网后请重新打开书籍，再继续阅读。")
        end
    end

    retire_if_idle(attempt)
    schedule_next()
end

local function supersede_current(book_id)
    local id = tostring(book_id)
    local old = coordinator.current[id]
    coordinator.current[id] = nil
    if not old then return end
    old.accept_new_bindings = false
    old.authorized = false
    old.superseded = true
    if old.owner then old.owner._progress_sync = nil end
    -- Queued positions belong to the superseded opening attempt. Keeping one
    -- would let it inherit a newer phone baseline silently.
    old.pending = nil
    retire_if_idle(old)
end

function M.begin(plugin, book_id, chapters, snapshot)
    local id = tostring(book_id)
    if type(snapshot) ~= "table" or snapshot.ok ~= true
        or not upload_enabled(plugin) then
        plugin._progress_sync = nil
        supersede_current(id)
        return nil
    end

    supersede_current(id)
    coordinator.next_id = coordinator.next_id + 1
    local attempt = {
        id = coordinator.next_id,
        book_id = id,
        chapters = chapters,
        baseline = snapshot.record,
        owner = plugin,
        client = plugin.client,
        authorized = true,
        accept_new_bindings = true,
        bindings = {},
        pending = nil,
        busy = false,
        paused = false,
    }
    coordinator.attempts[attempt.id] = attempt
    coordinator.current[id] = attempt
    plugin._progress_sync = attempt
    return attempt
end

function M.revoke(plugin, book_id)
    supersede_current(tostring(book_id))
    if plugin then plugin._progress_sync = nil end
end

function M.session_for(_plugin, book_id)
    local attempt = coordinator.current[tostring(book_id)]
    if attempt and attempt.authorized and not attempt.retired then return attempt end
end

function M.has_active_attempt(book_id)
    local attempt = M.session_for(nil, book_id)
    return attempt and attempt.accept_new_bindings == true or false
end

function M.bind_document(plugin, path, book, chapters, index)
    local attempt = M.session_for(plugin, book and book.book_id)
    if not attempt or not attempt.accept_new_bindings then return nil end
    local key = tostring(path)
    coordinator.next_binding_id = coordinator.next_binding_id + 1
    local binding = {
        id = coordinator.next_binding_id,
        path = key,
        book = book,
        chapters = chapters,
        index = index,
        attempt = attempt,
        active = true,
        plugins = plugin and { [plugin] = true } or {},
    }
    attempt.bindings[binding.id] = binding
    coordinator.bindings[binding.id] = binding
    coordinator.documents[key] = binding
    local bindings = rawget(plugin, "_document_bindings")
    if type(bindings) ~= "table" then
        bindings = {}
        rawset(plugin, "_document_bindings", bindings)
    end
    bindings[key] = binding
    return binding
end

function M.document(path)
    return path and coordinator.documents[tostring(path)] or nil
end

function M.attach_document(binding, document)
    if not binding or not binding.active or not document then return false end
    local attempt = binding.attempt
    if not attempt or coordinator.attempts[attempt.id] ~= attempt
        or not attempt.authorized or attempt.retired then
        return false
    end
    local previous = rawget(document, "_fanqie_progress_binding")
    if previous and previous ~= binding and previous.active then
        previous.document = nil
    end
    binding.document = document
    rawset(document, "_fanqie_progress_binding", binding)
    return true
end

function M.binding_for_plugin(plugin, path)
    local document = plugin and plugin.ui and plugin.ui.document
    if document then
        local binding = rawget(document, "_fanqie_progress_binding")
        if binding and binding.active
            and coordinator.bindings[binding.id] == binding
            and binding.document == document then
            return binding
        end
        -- A displayed document without a captured token must not borrow a
        -- newer binding that happens to use the same path.
        return nil
    end

    local actual = path
    if not actual then return nil end
    actual = tostring(actual)
    local bindings = plugin and rawget(plugin, "_document_bindings")
    local local_binding = type(bindings) == "table" and bindings[actual]
    if local_binding and local_binding.active then return local_binding end
end

local function unbind_document(plugin, binding)
    if not binding or not binding.active then return end
    binding.active = false
    local attempt = binding.attempt
    if attempt and attempt.bindings then
        if attempt.bindings[binding.id] == binding then
            attempt.bindings[binding.id] = nil
        end
    end
    if coordinator.bindings[binding.id] == binding then
        coordinator.bindings[binding.id] = nil
    end
    if coordinator.documents[binding.path] == binding then
        coordinator.documents[binding.path] = nil
    end
    if binding.document
        and rawget(binding.document, "_fanqie_progress_binding") == binding then
        rawset(binding.document, "_fanqie_progress_binding", nil)
    end
    binding.document = nil
    for owner in pairs(binding.plugins or {}) do
        local bindings = rawget(owner, "_document_bindings")
        if type(bindings) == "table" and bindings[binding.path] == binding then
            bindings[binding.path] = nil
            if next(bindings) == nil then
                rawset(owner, "_document_bindings", nil)
            end
        end
    end
    binding.plugins = nil
    binding.book = nil
    binding.chapters = nil
    retire_if_idle(attempt)
end
M.unbind_document = unbind_document

function M.queue_binding(plugin, binding, fraction)
    if not binding or not binding.active then return false end
    local attempt = binding.attempt
    if coordinator.attempts[attempt.id] ~= attempt or not attempt.authorized
        or attempt.paused or attempt.retired or attempt.owner._exiting
        or not upload_enabled(plugin) then
        return false
    end
    local value = number(fraction)
    if not value or value < 0 or value > 1 then return false end
    local chapter = binding.chapters and binding.chapters[binding.index]
    if not chapter then return false end
    local item_id = identifier(chapter.itemId or chapter.item_id)
    if not item_id then return false end
    if attempt.last_item == item_id and (attempt.last_fraction or -1) >= value then
        return false
    end

    attempt.pending = {
        book_id = attempt.book_id,
        item_id = item_id,
        chapters = binding.chapters,
        fraction = value,
        timestamp = os.time(),
        document_path = binding.path,
        baseline = attempt.baseline,
    }
    schedule_next()
    return true
end

function M.queue_session(plugin, attempt, book, chapters, index, fraction)
    if not attempt or not book
        or tostring(book.book_id) ~= attempt.book_id then
        return false
    end
    local chapter = chapters and chapters[index]
    if not chapter then return false end
    local path = "__synthetic__/" .. attempt.id .. "/" .. index
    local binding = {
        path = path, book = book, chapters = chapters, index = index,
        attempt = attempt, active = true,
    }
    attempt.bindings = attempt.bindings or {}
    attempt.bindings[path] = binding
    local queued = M.queue_binding(plugin, binding, fraction)
    attempt.bindings[path] = nil
    binding.active = false
    retire_if_idle(attempt)
    return queued
end

function M.queue(plugin, _book, _chapters, _index, fraction)
    local binding = M.binding_for_plugin(plugin)
    if binding then return M.queue_binding(plugin, binding, fraction) end
    return false
end

function M.flush(plugin, attempt)
    attempt = attempt or plugin._progress_sync
    if attempt and not attempt_runnable(attempt) then return false end
    if not attempt then
        attempt = schedule_next()
        return attempt ~= nil
    end
    if coordinator.write_attempt then return false end

    local intent = attempt.pending
    attempt.pending = nil
    attempt.intent = intent
    attempt.busy = true
    attempt.run_plugin = plugin
    coordinator.write_attempt = attempt
    plugin._progress_upload_busy = true
    plugin._progress_upload_handle = require("fanqie.async").run(function()
        return attempt.client:update_read_progress(intent)
    end, function(ok, result)
        finish_attempt(attempt, ok, result)
    end, {
        owner = plugin,
        kind = "progress_upload",
        poll_interval = 0.2,
        timeout = 60,
    })
    if plugin._progress_upload_handle then
        plugin._progress_upload_handle._progress_upload = true
    end
    attempt.handle = plugin._progress_upload_handle
    return true
end

function M.retry(plugin)
    return schedule_next()
end

function M.begin_navigation(plugin)
    coordinator.navigation_generation = coordinator.navigation_generation + 1
    coordinator.navigation_owner = plugin
    local lookups = {}
    for lookup in pairs(coordinator.lookups) do
        lookups[#lookups + 1] = lookup
    end
    coordinator.lookups = {}
    for _, lookup in ipairs(lookups) do
        lookup.cancelled = true
        if lookup.handle and lookup.handle.cancel then
            pcall(lookup.handle.cancel)
        end
    end
    return coordinator.navigation_generation
end

function M.cancel_navigation_if_owned(plugin)
    if coordinator.navigation_owner == plugin then
        return M.begin_navigation(nil)
    end
    for lookup in pairs(coordinator.lookups) do
        if lookup.plugin == plugin then
            return M.begin_navigation(nil)
        end
    end
    return coordinator.navigation_generation
end

function M.cancel_all_navigation()
    return M.begin_navigation(nil)
end

function M.navigation_is_current(generation)
    return generation == coordinator.navigation_generation
end

function M.register_lookup(lookup)
    if not lookup or lookup.generation ~= coordinator.navigation_generation then
        if lookup and lookup.handle and lookup.handle.cancel then
            pcall(lookup.handle.cancel)
        end
        return false
    end
    coordinator.lookups[lookup] = true
    return true
end

function M.unregister_lookup(lookup)
    if lookup then coordinator.lookups[lookup] = nil end
end

return M
