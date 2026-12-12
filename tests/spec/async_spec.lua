local T = require("tap")

local previous_preload = {
    ffi = package.preload.ffi,
    ["ffi/util"] = package.preload["ffi/util"],
    ["ui/uimanager"] = package.preload["ui/uimanager"],
    ["fanqie.logger"] = package.preload["fanqie.logger"],
}
local previous_loaded = {
    ffi = package.loaded.ffi,
    ["ffi/util"] = package.loaded["ffi/util"],
    ["ui/uimanager"] = package.loaded["ui/uimanager"],
    ["fanqie.logger"] = package.loaded["fanqie.logger"],
    ["fanqie.async"] = package.loaded["fanqie.async"],
}

local calls = {}
local now = 100
local manager = {}
local scheduled = {}
function manager:scheduleIn(_, callback)
    scheduled[#scheduled + 1] = callback
end

local original_difftime = os.difftime
local original_time = os.time
os.time = function() return now end
os.difftime = function() return 2 end

local function run_next()
    now = now + 2
    local callback = table.remove(scheduled, 1)
    if callback then callback() end
end

local ffi_util = {
    runInSubProcess = function() return 123, 45 end,
    writeToFD = function() return true end,
    readAllFromFD = function() return "" end,
    getNonBlockingReadSize = function() return 0 end,
    isSubProcessDone = function() return false end,
    terminateSubProcess = function(pid)
        calls[#calls + 1] = "kill:" .. tostring(pid)
    end,
}

package.preload.ffi = function()
    return { C = { close = function(fd) calls[#calls + 1] = "close:" .. tostring(fd) end } }
end
package.preload["ffi/util"] = function() return ffi_util end
package.preload["ui/uimanager"] = function() return manager end
package.preload["fanqie.logger"] = function()
    return { debug = function() end, warn = function() end }
end
package.loaded.ffi = nil
package.loaded["ffi/util"] = nil
package.loaded["ui/uimanager"] = nil
package.loaded["fanqie.logger"] = nil
package.loaded["fanqie.async"] = nil

local Async = require("fanqie.async")

T.test("async timeout terminates child before closing pipe", function(t)
    local callback_ok, callback_err
    now = 100
    calls = {}
    scheduled = {}
    Async.run(function() end, function(ok, _, err)
        callback_ok, callback_err = ok, err
    end, { timeout = 1 })
    run_next()

    t:eq(calls[1], "kill:123", "child is killed before pipe cleanup")
    t:eq(calls[2], "close:45", "pipe is closed without a blocking drain")
    t:eq(callback_ok, false, "timeout is reported to caller")
    t:eq(callback_err, "async timeout", "timeout error remains stable")
end)

T.test("document close may preserve an upload while cancelling other jobs", function(t)
    calls, scheduled = {}, {}
    local upload = Async.run(function() end, nil, { timeout = 60 })
    Async.run(function() end, nil, { timeout = 60 })
    Async.cancel_all(upload)
    t:eq(#calls, 2, "only the other child and pipe are cancelled")
    Async.cancel_all(nil, true)
    t:eq(#calls, 4, "full shutdown still cancels the preserved upload")
end)

T.test("owned cleanup cancels only that instance's non-upload work", function(t)
    calls, scheduled = {}, {}
    local first_owner, second_owner = {}, {}
    local upload = Async.run(function() end, nil, { owner = first_owner })
    upload._progress_upload = true
    local first_job = Async.run(function() end, nil, { owner = first_owner })
    local second_job = Async.run(function() end, nil, { owner = second_owner })

    Async.cancel_owned(first_owner, upload)
    t:eq(first_job._cancelled, true)
    t:eq(upload._cancelled, false,
        "authorized progress upload survives ordinary close")
    t:eq(second_job._cancelled, false,
        "another instance's task is outside the cleanup scope")
    t:eq(#calls, 2, "only the first owner's job is terminated and closed")

    Async.cancel_all(nil, true)
    t:eq(upload._cancelled, true)
    t:eq(second_job._cancelled, true)
end)

T.test("async quit cleanup cancels registered child processes", function(t)
    local quit_called = false
    local quit_manager = { quit = function(_, code)
        quit_called = true
        return code or 0
    end }
    Async.install_quit_cleanup(quit_manager)

    now = 200
    calls = {}
    scheduled = {}
    Async.run(function() end, nil, { timeout = 60 })
    local result = quit_manager:quit(7)

    t:ok(quit_called, "original UIManager quit is called")
    t:eq(result, 7, "quit return value is preserved")
    t:eq(calls[1], "kill:123", "active child is terminated before shutdown")
    t:eq(calls[2], "close:45", "active pipe is closed before shutdown")
    t:ok(Async.is_shutting_down(), "quit marks async runtime as shutting down")

    -- A callback that was already queued must not start a fresh subprocess
    -- after shutdown has begun.
    local before = #calls
    local skipped = Async.run(function() error("must not run") end, function()
        t:fail("shutdown task callback should not run")
    end)
    t:eq(skipped, nil, "new async work is rejected after shutdown")
    t:eq(#calls, before, "rejected work does not create another child")
end)

for key, value in pairs(previous_preload) do package.preload[key] = value end
for _, key in ipairs({ "ffi", "ffi/util", "ui/uimanager", "fanqie.logger", "fanqie.async" }) do
    package.loaded[key] = previous_loaded[key]
end
package.loaded["ui/uimanager"] = nil
require("koreader")
os.time = original_time
os.difftime = original_difftime
for _, key in ipairs({ "ffi", "ffi/util", "ui/uimanager", "fanqie.logger" }) do
    package.preload[key] = previous_preload[key]
end
