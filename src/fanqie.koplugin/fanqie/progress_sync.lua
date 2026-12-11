local M = {}

local function same(a, b)
    if a == nil or b == nil then return a == b end
    for _, key in ipairs({ "item_id", "read_timestamp", "read_timestamp_ms", "read_progress", "item_progress_rate" }) do
        if tostring(a[key]) ~= tostring(b[key]) then return false end
    end
    return true
end
M.same = same

local function ordinal(chapters, item_id)
    for i, ch in ipairs(chapters) do
        if tostring(ch.itemId or ch.item_id) == tostring(item_id) then return i end
    end
end

function M.upload(client, intent)
    local current = client:fetch_app_read_progress({ intent.book_id })[1]
    if not same(current, intent.baseline) then
        return { status = "conflict" }
    end
    if current and intent.timestamp < (tonumber(current.read_timestamp) or 0) then
        return { status = "conflict" }
    end
    local idx = ordinal(intent.chapters, intent.item_id)
    assert(idx and #intent.chapters > 0, "Reading chapter is missing from directory")
    local fraction = tonumber(intent.fraction)
    assert(fraction and fraction >= 0 and fraction <= 1, "Invalid chapter progress")
    local cloud_idx = current and ordinal(intent.chapters, current.item_id)
    if current and (not cloud_idx or idx < cloud_idx) then return { status = "behind" } end
    if current and idx == cloud_idx then
        local cloud_fraction = tonumber(current.item_progress_rate)
        if cloud_fraction and fraction * 100 <= cloud_fraction then return { status = "behind" } end
    end
    local progress = math.floor((idx - 1 + fraction) / #intent.chapters * 10000 + 0.5)
    -- The web write endpoint consumes whole-book basis points, not page fraction.
    -- index is not a chapter ordinal; zero starts at the selected chapter.
    local ok, result = pcall(client.post_json, client, require("fanqie.fanqie").update_progress_url(), {
        book_id = intent.book_id, item_id = intent.item_id,
        read_progress = progress, index = 0,
        read_timestamp = tostring(intent.timestamp), genre_type = 0,
    }, { redirect = false, timeout = 15 })
    if not ok or type(result) ~= "table" or tonumber(result.code) ~= 0 then
        return { status = "unconfirmed" }
    end
    local read_ok, records = pcall(client.fetch_app_read_progress, client, { intent.book_id })
    local after = read_ok and records[1]
    if not after or tostring(after.item_id) ~= intent.item_id
        or tonumber(after.read_progress) ~= progress then
        return { status = "unconfirmed" }
    end
    client:clear_shelf_cache()
    return { status = "synced", baseline = after }
end

function M.begin(plugin, book_id, chapters, snapshot)
    plugin._progress_sync = nil
    if type(snapshot) ~= "table" or snapshot.ok ~= true then return end
    plugin._progress_sync = {
        book_id = tostring(book_id), chapters = chapters, baseline = snapshot.record,
    }
end

function M.flush(plugin)
    local session = plugin._progress_sync
    if not session or session.paused or session.busy or not session.pending or plugin._exiting then return end
    if plugin.settings:get("sync", {}).upload_enabled == false then return end
    if plugin._progress_upload_busy then return end
    local intent = session.pending
    session.pending = nil
    intent.baseline = session.baseline
    session.busy, plugin._progress_upload_busy = true, true
    plugin._progress_upload_handle = require("fanqie.async").run(function()
        return plugin.client:update_read_progress(intent)
    end, function(ok, result)
        session.busy, plugin._progress_upload_busy = false, false
        plugin._progress_upload_handle = nil
        if plugin._progress_sync ~= session then
            M.flush(plugin)
            return
        end
        local status = ok and type(result) == "table" and result.status or "unconfirmed"
        local log_ok, log = pcall(require, "fanqie.logger")
        if log_ok then log.info("progress upload: status=" .. status, "book=" .. session.book_id) end
        if status == "synced" then
            plugin.client:clear_shelf_cache()
            session.baseline = result.baseline
            session.last_item, session.last_fraction = intent.item_id, intent.fraction
        elseif status ~= "behind" then
            session.paused = true
            session.pending = nil
            if not plugin._exiting then
                plugin:showInfo(status == "conflict"
                    and "官方阅读记录已更新，本书已暂停上传。请重新打开书籍读取最新进度。"
                    or "阅读进度上传未能确认，本书已暂停上传。联网后请重新打开书籍，再继续阅读。")
            end
        end
        if not session.paused then M.flush(plugin) end
    end, { poll_interval = 0.2, timeout = 60 })
end

function M.queue(plugin, book, chapters, idx, fraction)
    local session = plugin._progress_sync
    if not session or session.paused or not book or tostring(book.book_id) ~= session.book_id then return end
    local chapter = chapters and chapters[idx]
    if not chapter then return end
    local id = tostring(chapter.itemId or chapter.item_id or "")
    if session.last_item == id and session.last_fraction >= fraction then return end
    session.pending = {
        book_id = session.book_id, item_id = id, chapters = chapters,
        fraction = fraction, timestamp = os.time(),
    }
    M.flush(plugin)
end

return M
