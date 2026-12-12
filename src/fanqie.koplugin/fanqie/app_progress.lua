-- Read-only App progress lookup; protocol verified against a live account.
local M = {}
M.URL = "https://api5-normal-sinfonlineb.fqnovel.com/reading/bookapi/read_progress/get/v1/"
M.BATCH_SIZE = 50

local function decimal_id(value)
    return type(value) == "string" and value:match("^[1-9]%d*$")
        and (#value < 19 or (#value == 19 and value <= "9223372036854775807"))
end

function M.build(book_ids, device_id, install_id)
    assert(#book_ids > 0 and #book_ids <= M.BATCH_SIZE, "Invalid progress batch size")
    assert(decimal_id(device_id) and decimal_id(install_id), "Invalid Android identity")
    for _, id in ipairs(book_ids) do
        assert(decimal_id(id), "Invalid progress book ID")
    end
    local query = "aid=1967&app_name=novelapp&device_platform=android"
        .. "&version_code=73932&version_name=7.3.9.32&device_id=" .. device_id .. "&iid=" .. install_id
    -- The RPC requires int64 JSON tokens. Lua numbers would round these IDs.
    local body = '{"book_ids":{"0":[' .. table.concat(book_ids, ",") .. ']}}'
    return M.URL .. "?" .. query, query, body
end

function M.headers(query, body, device_id)
    local argus = require("fanqie.argus")
    local crypto = require("fanqie.sign_crypto")
    local ts = os.time()
    local stub = crypto.md5_hex(body)
    return {
        ["User-Agent"] = "com.dragon.read/66732 (Linux; U; Android 10; zh_CN; Pixel 4 XL; Build/QD1A.190821.007;tt-ok/3.12.13.4-tiktok)",
        ["Content-Type"] = "application/json; charset=utf-8",
        ["x-ss-req-ticket"] = tostring(ts * 1000),
        ["x-khronos"] = tostring(ts),
        ["x-ss-stub"] = stub,
        ["x-argus"] = argus.get_sign(query, stub, ts, 1967, argus.LICENSE_ID, device_id, "", "551"),
        ["x-ladon"] = crypto.ladon(ts, argus.LICENSE_ID, 1967),
    }
end

function M.records(result, book_ids)
    assert(type(result) == "table" and tonumber(result.code) == 0
        and type(result.data) == "table", "App progress response failed")
    local wanted, out = {}, {}
    for _, id in ipairs(book_ids) do wanted[id] = true end
    for _, record in ipairs(result.data) do
        if type(record) == "table" and wanted[record.book_id]
            and tonumber(record.book_type) == 0 and decimal_id(record.item_id) then
            local ratio = tonumber(record.progress_rate)
            if not ratio or ratio ~= ratio or ratio < 0 or ratio > 1 then ratio = nil end
            local function scalar(value)
                if type(value) == "number" then
                    if value ~= value or value == math.huge or value == -math.huge then return nil end
                    return value
                end
                if type(value) == "string" and value ~= "" then
                    local parsed = tonumber(value)
                    if parsed and parsed == parsed and parsed ~= math.huge and parsed ~= -math.huge then
                        return parsed
                    end
                end
                return nil
            end
            out[#out + 1] = {
                book_id = tostring(record.book_id),
                item_id = tostring(record.item_id),
                read_progress = ratio and math.floor(ratio * 10000 + 0.5) or nil,
                read_timestamp = scalar(record.read_timestamp),
                read_timestamp_ms = scalar(record.read_timestamp_ms),
                item_progress_rate = scalar(record.item_progress_rate),
                progress_source = "app_batch",
            }
        end
    end
    return out
end

return M
