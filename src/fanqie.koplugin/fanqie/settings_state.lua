local M = {
    upload_enabled = true,
}

function M.update_sync(sync)
    M.upload_enabled = type(sync) ~= "table"
        or sync.upload_enabled ~= false
end

function M.is_upload_enabled()
    return M.upload_enabled ~= false
end

return M
