-- Normalize the several response shapes used by the official progress API.
local M = {}

local WRAPPER_KEYS = {
    book_progress_info = true, bookProgressInfo = true,
    progress_list = true, progressList = true,
    list = true, items = true, records = true, data = true,
}

local function has_book_id(value)
    return type(value) == "table"
        and (value.book_id ~= nil or value.bookId ~= nil or value.bookID ~= nil)
end

local function append_records(value, out, seen)
    if type(value) ~= "table" or seen[value] then return end
    seen[value] = true

    if has_book_id(value) then
        out[#out + 1] = value
        return
    end

    local named = {
        "book_progress_info", "bookProgressInfo", "progress_list",
        "progressList", "list", "items", "records", "data",
    }
    for _, name in ipairs(named) do
        if type(value[name]) == "table" then
            append_records(value[name], out, seen)
        end
    end

    -- Other responses return { [book_id] = { item_id = ... } }.
    for key, child in pairs(value) do
        if type(child) == "table" then
            if has_book_id(child) then
                out[#out + 1] = child
            elseif WRAPPER_KEYS[key] then
                -- Named wrappers were already traversed above.
            else
                local child_copy = {}
                for k, v in pairs(child) do child_copy[k] = v end
                -- Numeric keys in an array are positions, not book IDs.
                -- String keys are the common { [book_id] = progress } shape.
                if type(key) == "string" and key:match("^%d+$")
                    and (child.item_id ~= nil or child.itemId ~= nil) then
                    child_copy.book_id = key
                end
                if child_copy.book_id ~= nil then
                    out[#out + 1] = child_copy
                end
            end
        end
    end
end

function M.records(result)
    local out = {}
    if type(result) == "table" and result.code ~= nil
        and tonumber(result.code) ~= 0 then return out end
    append_records(result, out, {})
    return out
end

function M.book_id(item)
    if type(item) ~= "table" then return nil end
    return item.book_id or item.bookId or item.bookID or item.id
end

function M.item_id(item)
    if type(item) ~= "table" then return nil end
    local candidates = {
        "latest_read_item_id", "latestReadItemId", "item_id", "itemId",
        "read_item_id", "readItemId",
    }
    for _, key in ipairs(candidates) do
        local value = item[key]
        if (type(value) == "string" or type(value) == "number")
            and tostring(value) ~= "" and tostring(value) ~= "0" then
            return value
        end
    end
    return nil
end

function M.index(item)
    if type(item) ~= "table" then return nil end
    -- real_chapter_order is a one-based ordinal, not a progress index.
    local value = tonumber(item.index or item.chapter_index or item.chapterIndex)
    if value and value >= 0 and value < math.huge and value == math.floor(value) then
        return value
    end
end

function M.read_progress(item)
    if type(item) ~= "table" then return nil end
    local value = tonumber(item.read_progress or item.readProgress or item.progress)
    if not value or value ~= value or math.abs(value) == math.huge then return nil end
    -- The plugin uploads 0..1. Older API responses may use 0..10000.
    if value > 1 then
        value = value / 10000
    end
    return math.max(0, math.min(value, 1))
end

return M
