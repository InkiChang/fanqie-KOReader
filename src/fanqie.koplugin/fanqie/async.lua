-- fanqie/async.lua
-- 异步子进程执行模块：把阻塞的网络/IO 操作放到子进程，UI 线程通过
-- UIManager:scheduleIn 轮询管道，保持 KOReader 界面响应。
--
-- 设计参考 koreader frontend/ui/trapper.lua 的 runInSubProcess + pipe 模式
-- （见 trapper.lua dismissableRunInSubprocess），以及 assistant.koplugin
-- 的 backgroundRequest 用法。区别于 trapper 的是：本模块不依赖 TrapWidget，
-- 采用纯回调驱动（on_done），适合“后台静默执行”的进度上传 / 预下载场景。
--
-- 协议：子进程执行 work_func，把结果以 JSON 写入管道后关闭 fd：
--   成功: {"ok":true,"result":<可序列化值>}
--   失败: {"ok":false,"err":"<错误信息>"}
-- 父进程在 UI 线程轮询 getNonBlockingReadSize / isSubProcessDone，
-- 一次性 readAllFromFD 读取并解析，最后回调 on_done(ok, result, err)。
--
-- 不支持子进程时（Windows 测试环境 / 旧版无 fork）自动降级为
-- “延后同步执行”，保证功能可用，只是仍会短暂阻塞。

local ok_ffiutil, ffiutil = pcall(require, "ffi/util")
local ok_ffi, ffi = pcall(require, "ffi")
local ok_UIManager, UIManager = pcall(require, "ui/uimanager")
local ok_Log, Log = pcall(require, "fanqie.logger")

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

local Async = {}
local active_handles = {}
local shutting_down = false

--- 当前运行环境是否支持子进程（POSIX fork）。
function Async.is_available()
    return ok_ffiutil
        and ffiutil
        and type(ffiutil.runInSubProcess) == "function"
        and type(ffiutil.writeToFD) == "function"
        and type(ffiutil.readAllFromFD) == "function"
        and type(ffiutil.getNonBlockingReadSize) == "function"
        and type(ffiutil.isSubProcessDone) == "function"
end

local function close_fd(fd)
    if not fd or not (ok_ffi and ffi) then return end
    pcall(function() ffi.C.close(fd) end)
end

local function cancel_handles(predicate, force)
    -- cancel() removes entries from active_handles. Progress uploads are
    -- preserved during ordinary document switches and cancelled only during
    -- application shutdown. Snapshot the handles first so cleanup remains
    -- deterministic on Lua versions with weak pairs order.
    local handles = {}
    for handle in pairs(active_handles) do
        handles[#handles + 1] = handle
    end
    for _, handle in ipairs(handles) do
        if predicate(handle) and handle.cancel
            and (force or handle._progress_upload ~= true) then
            handle.cancel()
        end
    end
end

function Async.cancel_all(except, force)
    cancel_handles(function(handle) return handle ~= except end, force)
end

--- Cancel only tasks owned by one plugin/document instance.
-- This is used for ordinary ReaderUI/FileManager teardown. Global quit uses
-- cancel_all/begin_shutdown instead, so unrelated instances and their active
-- navigation work are left alone.
function Async.cancel_owned(owner, except, force)
    if owner == nil then return end
    cancel_handles(function(handle)
        return handle ~= except and handle._owner == owner
    end, force)
end

function Async.cancel(handle)
    if type(handle) == "table" and handle.cancel then
        handle.cancel()
    end
end

function Async.begin_shutdown()
    if shutting_down then return end
    shutting_down = true
    Async.cancel_all(nil, true)
end

function Async.is_shutting_down()
    return shutting_down
end

function Async.install_quit_cleanup(ui_manager)
    if not ui_manager or ui_manager._fanqie_quit_cleanup then return end
    local original_quit = ui_manager.quit
    if type(original_quit) ~= "function" then return end

    ui_manager._fanqie_quit_cleanup = true
    ui_manager.quit = function(manager, ...)
        Async.begin_shutdown()
        return original_quit(manager, ...)
    end
end

-- Lua 原生序列化：把子进程结果序列化为可 loadstring 的 Lua 表达式。
-- 之前用 JSON，但 rapidjson/dkjson 对纯字符串 key 的 hash table 编码时会
-- 丢成空 {}，导致 result.jar 跨子进程后变空（登录成功但 cookie 全丢）。
-- Lua 序列化能完整保留 table 结构，且 string.format("%q") 正确转义所有特殊字符。
local function lua_serialize(v)
    local t = type(v)
    if t == "string" then
        return string.format("%q", v)
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "nil" end
        return string.format("%.17g", v)
    elseif t == "boolean" then
        return tostring(v)
    elseif t == "nil" then
        return "nil"
    elseif t == "table" then
        local parts = {}
        for k, val in pairs(v) do
            local ks
            if type(k) == "string" then
                ks = string.format("[%q]", k)
            elseif type(k) == "number" then
                ks = "[" .. tostring(k) .. "]"
            else
                ks = nil  -- 跳过非 string/number key（function/userdata 等不支持）
            end
            if ks then
                table.insert(parts, ks .. "=" .. lua_serialize(val))
            end
        end
        return "{" .. table.concat(parts, ",") .. "}"
    else
        return "nil"
    end
end

local function lua_deserialize(s)
    if not s or s == "" then return nil end
    local load_func = loadstring or load
    if not load_func then return nil end
    local fn = load_func("return " .. s)
    if not fn then return nil end
    local ok, v = pcall(fn)
    if not ok then return nil end
    return v
end

-- 把任意错误信息清理成单行字符串，避免 JSON/协议被换行污染。
local function sanitize_err(err)
    local s = tostring(err or "unknown error")
    s = s:gsub("[%c]", " ")
    if #s > 1000 then s = s:sub(1, 1000) .. "..." end
    return s
end

--- 延后同步执行（降级路径）：在 UI 线程跑 work_func，立即回调。
local function run_sync(work_func, on_done, delay)
    if shutting_down then return nil end
    if not ok_UIManager or not UIManager then
        -- 连 UIManager 都没有，直接同步执行
        local ok, result = pcall(work_func)
        if on_done then
            if ok then on_done(true, result, nil)
            else on_done(false, nil, sanitize_err(result)) end
        end
        return nil
    end
    UIManager:scheduleIn(delay or 0, function()
        if shutting_down then return end
        local ok, result = pcall(work_func)
        if on_done and not shutting_down then
            if ok then on_done(true, result, nil)
            else on_done(false, nil, sanitize_err(result)) end
        end
    end)
    return nil
end

--- 在子进程中执行 work_func（无参闭包，返回可 JSON 序列化值或抛错），
--- 完成后在 UI 线程回调 on_done(ok, result, err)。
---
--- @param work_func function  子进程内执行的工作函数（闭包捕获的状态在 fork 时被继承）
--- @param on_done    function|nil  回调 function(ok, result, err)，在 UI 线程运行
--- @param opts       table|nil  { delay=0, poll_interval=0.125, timeout=60 }
--- @return handle|nil  返回句柄 { cancel=fn, pid=... }；降级同步时返回 nil
function Async.run(work_func, on_done, opts)
    opts = opts or {}
    local poll_interval = opts.poll_interval or 0.125
    local timeout = opts.timeout or 60
    local delay = opts.delay or 0

    -- KOReader may still dispatch a queued callback after broadcasting Close.
    -- Refuse new work once shutdown starts; callers are being torn down and a
    -- late callback could recreate dialogs or schedule more network activity.
    if shutting_down then
        if ok_Log then Log.debug("[async] shutdown in progress, skip new task") end
        return nil
    end

    if not Async.is_available() then
        if ok_Log then Log.debug("[async] 子进程不可用，降级同步执行") end
        return run_sync(work_func, on_done, delay)
    end

    -- 子进程入口：执行 work_func，把结果以 JSON 写回管道并关闭 fd。
    local function child_entry(pid, child_write_fd)
        local ok, result = pcall(work_func)
        local payload
        if ok then
            local enc = lua_serialize({ ok = true, result = result })
            -- 序列化失败时退化为纯成功标记
            payload = enc or '{ok=true,result=nil}'
        else
            local enc = lua_serialize({ ok = false, err = sanitize_err(result) })
            payload = enc or '{ok=false,err="encode failed"}'
        end
        if ok_Log then
            -- 只报长度：payload 里可能带登录相关的 cookie（例如扫码登录子进程回传的
            -- jar_str），打印内容等于把凭据写进用户要上传的 fanqie.log。
            Log.debug("[async] child payload len=" .. tostring(#payload))
        end
        -- writeToFD 第三参 true 表示写完关闭 fd，父进程 readAllFromFD 据此收到 EOF
        pcall(ffiutil.writeToFD, child_write_fd, payload, true)
    end

    local pid, parent_read_fd = ffiutil.runInSubProcess(child_entry, true) -- with_pipe = true
    if not pid then
        if ok_Log then Log.warn("[async] runInSubProcess 启动失败，降级同步") end
        return run_sync(work_func, on_done, delay)
    end

    local handle = {
        pid = pid,
        fd = parent_read_fd,
        _cancelled = false,
        _owner = opts.owner,
        _kind = opts.kind,
        _on_cancel = opts.on_cancel,
    }
    active_handles[handle] = true
    local start_clock = os.time()

    -- Kill first so closing/reading the pipe cannot wait on a blocked network task.
    local function cleanup(pid_ref, fd_ref)
        if pid_ref then
            local done_ok, done = pcall(ffiutil.isSubProcessDone, pid_ref)
            if not done_ok or not done then
                -- Never drain the pipe here: a blocked child may still own the
                -- write end and readAllFromFD would make KOReader wait forever.
                pcall(ffiutil.terminateSubProcess, pid_ref)
            end
        end
        close_fd(fd_ref)
        active_handles[handle] = nil
    end

    handle.cancel = function()
        if handle._cancelled then return end
        handle._cancelled = true
        cleanup(handle.pid, handle.fd)
        handle.pid = nil
        handle.fd = nil
        local on_cancel = handle._on_cancel
        handle._on_cancel = nil
        if on_cancel then pcall(on_cancel) end
    end

    -- 轮询函数：每次由 UIManager:scheduleIn 在 UI 线程唤醒。
    local function poll()
        if handle._cancelled or shutting_down then
            if not handle._cancelled then handle.cancel() end
            return
        end

        -- 超时检测
        if os.difftime(os.time(), start_clock) > timeout then
            if ok_Log then Log.warn("[async] 子进程超时", timeout, "s，终止") end
            cleanup(handle.pid, handle.fd)
            handle.fd = nil
            if on_done then on_done(false, nil, "async timeout") end
            return
        end

        local subprocess_done = ffiutil.isSubProcessDone(pid)
        local stuff_to_read = parent_read_fd
            and ffiutil.getNonBlockingReadSize(parent_read_fd) ~= 0

        if subprocess_done or stuff_to_read then
            local result_ok, result_val, result_err
            if stuff_to_read then
                local ret_str = ffiutil.readAllFromFD(parent_read_fd)
                handle.fd = nil
                active_handles[handle] = nil
                if ok_Log then
                    -- 同样只报长度：这条会把子进程回传的整体（可能含 cookie）打出来
                    Log.debug("[async] parent ret_str len=" .. tostring(ret_str and #ret_str or -1))
                end
                local decoded = ret_str and lua_deserialize(ret_str)
                if type(decoded) == "table" then
                    if decoded.ok then
                        result_ok, result_val = true, decoded.result
                    else
                        result_ok, result_err = false, decoded.err or "unknown error"
                    end
                else
                    -- Lua 反序列化失败：若子进程已正常退出，视作成功无返回值
                    if subprocess_done then
                        result_ok, result_val = true, nil
                    else
                        result_ok, result_err = false, "malformed subprocess output"
                    end
                end
            else
                -- 子进程退出但无任何输出（崩溃 / os.exit）
                if parent_read_fd then
                    pcall(ffiutil.readAllFromFD, parent_read_fd)
                    handle.fd = nil
                end
                active_handles[handle] = nil
                result_ok, result_err = false, "subprocess exited without output"
            end

            -- 若读取时子进程尚未退出（数据先于退出到达），安排稍后回收
            if not subprocess_done then
                local collect_pid = pid
                local collect
                collect = function()
                    if ffiutil.isSubProcessDone(collect_pid) then
                        -- 已回收
                    else
                        UIManager:scheduleIn(1, collect)
                    end
                end
                UIManager:scheduleIn(1, collect)
            end

            if on_done and not handle._cancelled then
                if result_ok then
                    on_done(true, result_val, nil)
                else
                    on_done(false, nil, result_err)
                end
            end
        else
            -- 未完成，继续轮询
            UIManager:scheduleIn(poll_interval, poll)
        end
    end

    UIManager:scheduleIn(delay, poll)
    return handle
end

return Async
