local ltn12 = require("ltn12")
local Cookie = require("fanqie.cookie")
local FanQie = require("fanqie.fanqie")
local H = require("fanqie.helper")
local Progress = require("fanqie.progress")

local ok_https, https = pcall(require, "ssl.https")
local ok_http, http = pcall(require, "socket.http")

-- High-resolution wall-clock timer for perf logging (millisecond precision).
-- Falls back to os.clock() (CPU time) if socket is unavailable.
local ok_socket_perf, socket_perf = pcall(require, "socket")
local function now_ms()
    if ok_socket_perf and socket_perf and socket_perf.gettime then
        return socket_perf.gettime() * 1000
    end
    return os.clock() * 1000
end

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

local DEFAULT_TIMEOUT_SECONDS = 15
local SHELF_CACHE_TTL = 5 * 60 -- 5 minutes for shelf cache
local SHELF_REFRESH_BUDGET_SECONDS = 55
local SHELF_DETAIL_TIMEOUT_SECONDS = 15
local SHELF_PUBLISH_RESERVE_SECONDS = 5
local unpack_args = unpack or table.unpack

local function remaining_seconds(deadline, clock)
    if not deadline then return nil end
    return deadline - clock()
end

local function bounded_timeout(maximum, remaining)
    if remaining == nil then return maximum end
    if remaining <= 0 then return nil end
    return math.min(maximum, remaining)
end

-- Rate limiting is now handled per-source by fanqie.sources.SourceManager,
-- invoked from get_chapter_content_with_fallback (not inside each fetcher).

local Client = {}
Client.progress_upload_enabled = true
Client.__index = Client

-- SHELF_CACHE：fetch_shelf_detail 内部短缓存，按 cookie_hash 做 key，10 分钟 TTL。
-- 仅用于避免短时间内重复网络请求，不是显示层数据源。
-- 显示层数据源由 bookshelf.lua 的 SHELF_MEM_CACHE（内存主源 + 文件后备）承担。
local SHELF_CACHE = {}

local function header_value(headers, name)
    if not headers then
        return nil
    end
    local target = name:lower()
    for key, value in pairs(headers) do
        if tostring(key):lower() == target then
            return value
        end
    end
    return nil
end

local AUTH_ERROR_CODES = {
    [-2012] = true,
    [-2041] = true,
}

local function is_auth_error(client, code, text, headers)
    if code == 401 or code == 403 then
        return true
    end
    text = tostring(text or "")
    local content_type = tostring(header_value(headers, "content-type") or "unknown")
    local looks_like_json = content_type:lower():find("json", 1, true)
        or text:match("^%s*{") ~= nil
        or text:match("^%s*%[") ~= nil
    if looks_like_json and #text <= 65536 then
        local ok, data = pcall(function()
            return client:json_decode(text)
        end)
        if ok and type(data) == "table" then
            local err_code = data.errCode or data.errcode or data.code
            if AUTH_ERROR_CODES[err_code] then
                return true
            end
            local err_message = data.errMsg or data.errmsg or data.message or data.msg or ""
            if tostring(err_message):find("登录", 1, true) or tostring(err_message):find("登录", 1, true) then
                return true
            end
        end
    end
    return false
end

local function http_error(client, code, text, headers)
    text = tostring(text or "")
    local content_type = tostring(header_value(headers, "content-type") or "unknown")
    local parts = {
        "HTTP " .. tostring(code),
        "content_type=" .. content_type,
        "body_bytes=" .. tostring(#text),
    }
    if is_auth_error(client, code, text, headers) then
        table.insert(parts, "auth_expired=true")
    end
    local looks_like_json = content_type:lower():find("json", 1, true)
        or text:match("^%s*{") ~= nil
        or text:match("^%s*%[") ~= nil
    if looks_like_json and #text <= 65536 then
        local ok, data = pcall(function()
            return client:json_decode(text)
        end)
        if ok and type(data) == "table" then
            local err_code = data.errCode or data.errcode or data.code
            local err_message = data.errMsg or data.errmsg or data.message or data.msg
            if err_code ~= nil then
                table.insert(parts, "error_code=" .. tostring(err_code))
            end
            if err_message ~= nil then
                local message = tostring(err_message):gsub("[%c]+", " "):sub(1, 200)
                table.insert(parts, "error_message=" .. message)
            end
        end
    end
    return table.concat(parts, ", ")
end

local function transport_request(transport, request, timeout)
    timeout = timeout or DEFAULT_TIMEOUT_SECONDS
    local previous_timeout = transport.TIMEOUT
    transport.TIMEOUT = timeout
    local t0 = now_ms()
    local ok, result1, result2, result3, result4 = pcall(transport.request, request)
    local elapsed = now_ms() - t0
    transport.TIMEOUT = previous_timeout

    -- Perf log: how long the raw HTTP request took (network + TLS + server).
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    if ok_logger and logger_mod then
        local method = (request and request.method) or "GET"
        local url = (request and request.url) or "?"
        -- socket.http returns 1 on success (not the body); the body is
        -- collected by the ltn12 sink, so we can't get its length here.
        -- Only strings/tables support the # operator — numbers don't.
        local body_len = 0
        if type(result1) == "string" or type(result1) == "table" then
            body_len = #result1
        end
        logger_mod.debug("[FanQie][perf] transport_request:",
            "method=" .. method,
            "elapsed=" .. string.format("%.0f", elapsed) .. "ms",
            "code=" .. tostring(result2),
            "result_type=" .. type(result1),
            "url=" .. url)
    end

    if not ok then
        error("transport_request抛异常: " .. tostring(result1))
    end
    -- LuaSocket returns: body, code, headers, status 或 nil, error_message
    -- 检查是否为nil错误（连接失败、超时等）
    if result1 == nil and type(result2) == "string" then
        error("transport_request连接失败: " .. result2)
    end
    return result1, result2, result3, result4
end

function Client:new(settings)
    local obj = setmetatable({
        settings = settings,
    }, self)
    -- Source fetcher dispatch table: source_id -> function(book_id, item_id, opts).
    -- Note: qingtian_get_content takes (item_id, book_id), so we swap args.
    obj._source_fetchers = {
        -- The proxy source keeps device registration on the API server.
        official_app = function(bid, iid, opts) return obj:official_app_get_content(bid, iid, opts) end,
        official_proxy = function(bid, iid, opts) return obj:official_proxy_get_content(bid, iid, opts) end,
    }
    return obj
end

function Client:json_encode(data)
    if not ok_json then
        error("JSON module is not available")
    end
    if json.encode then
        return json.encode(data)
    end
    return json:encode(data)
end

function Client:json_decode(text)
    if not ok_json then
        error("JSON module is not available")
    end
    if json.decode then
        return json.decode(text)
    end
    return json:decode(text)
end

function Client:request(opts)
    local body = opts.body
    local response = {}
    local headers = opts.headers or {}
    headers["User-Agent"] = headers["User-Agent"] or FanQie.USER_AGENT
    headers["Accept"] = headers["Accept"] or "application/json, text/plain, */*"
    headers["Accept-Encoding"] = "identity"
    headers["Connection"] = "keep-alive"

    if body then
        headers["Content-Length"] = tostring(#body)
    end

    local transport = opts.url:match("^https:") and https or http
    if opts.url:match("^https:") and not ok_https then
        error("ssl.https is not available")
    elseif not transport and not ok_http then
        error("socket.http is not available")
    end

    local request_tbl = {
        url = opts.url,
        method = opts.method or (body and "POST" or "GET"),
        headers = headers,
        source = body and ltn12.source.string(body) or nil,
        sink = ltn12.sink.table(response),
    }
    -- 透传 redirect 选项（socket.http 默认 true 自动跟随，设 false 可手动处理重定向以保留中间 Set-Cookie）
    if opts.redirect ~= nil then
        request_tbl.redirect = opts.redirect
    end

    local _, code, resp_headers, status = transport_request(transport, request_tbl, opts.timeout)

    return table.concat(response), tonumber(code), resp_headers or {}, status
end

function Client:request_follow(opts, max_redirects)
    max_redirects = max_redirects or 5
    local url = opts.url
    for redirect_index = 1, max_redirects + 1 do
        opts.url = url
        local text, code, resp_headers, status = self:request(opts)
        if code == 301 or code == 302 or code == 303 or code == 307 or code == 308 then
            local location = header_value(resp_headers, "location")
            if not location then
                return text, code, resp_headers, status
            end
            if location:match("^https?://") then
                url = location
            else
                local scheme, host = url:match("^(https?)://([^/]+)")
                if scheme then
                    if location:sub(1, 1) == "/" then
                        url = scheme .. "://" .. host .. location
                    else
                        local prefix = url:match("^(https?://.*/)") or (scheme .. "://" .. host .. "/")
                        url = prefix .. location
                    end
                else
                    url = location
                end
            end
            opts.method = "GET"
            opts.body = nil
            opts.headers = opts.headers or {}
            opts.headers["Content-Length"] = nil
        else
            return text, code, resp_headers, status
        end
    end
    error("Too many redirects")
end

-- ============================================================================
-- Server detection (check-servers with short-circuit optimization)
-- ============================================================================

-- Check if a single server is available by sending GET to /login
-- Returns (available:bool, response_code:number)
function Client:check_single_server(server_url)
    local base = FanQie.normalize_base(server_url)
    local mobile_ua = FanQie.MOBILE_UA

    -- 服务器存活探测：超时 10 秒
    -- 注意：从日志看 v2.czyl.cf /login 实际响应需要 5-6s（国外/慢链路），
    -- v4.czyl.cf 需要 8s，这些都是"正常"完成时间。超时必须留足 10s，
    -- 否则会把所有正常服务器误判为超时，导致检测不到可用线路。
    -- 真正死的服务器（如已移除的 api.langge.cf）会在 10s 后超时失败，
    -- 短路逻辑保证找到第一个可用的就停止。
    local ok, text, code = pcall(function()
        return self:request({
            url = base .. "/login",
            method = "GET",
            headers = {
                ["User-Agent"] = mobile_ua,
                ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                ["Accept-Encoding"] = "identity",
                ["Connection"] = "close",
            },
            timeout = 10,
        })
    end)
    
    if not ok or not code then
        return false, 0
    end
    
    -- 仅 2xx / 3xx 视为真正可用
    if code >= 200 and code < 400 then
        return true, code
    end
    return false, code
end

-- Check multiple servers and return the first available one (short-circuit)
-- servers: array of server URLs
-- Returns { available = "url" or nil, found = bool }
function Client:check_servers(servers)
    if type(servers) ~= "table" or #servers == 0 then
        return { available = nil, found = false }
    end
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local now_ms_local = now_ms
    for idx, url in ipairs(servers) do
        local t0 = now_ms_local()
        local available, code = self:check_single_server(url)
        local elapsed = now_ms_local() - t0
        if ok_logger and logger_mod then
            logger_mod.debug("[FanQie] 服务器探测:",
                "idx=" .. tostring(idx),
                "url=" .. tostring(url),
                "code=" .. tostring(code),
                "elapsed=" .. string.format("%.0f", elapsed) .. "ms",
                "available=" .. tostring(available))
        end
        if available then
            return { available = url, found = true }
        end
    end
    return { available = nil, found = false }
end

-- ============================================================================
-- Server list resolution for sources
-- ============================================================================

function Client:get_qingtian_server_list()
    local qt = self.settings:get_source("qingtian")
    local server_urls = {}
    -- Primary server from config
    if qt.server_url and qt.server_url ~= "" then
        table.insert(server_urls, qt.server_url)
    end
    -- Default fallback servers (known working nodes)
    local defaults = {
        "https://v1.gyks.cf/",
        "https://v2.gyks.cf/",
        "https://v3.gyks.cf/",
        "https://v4.gyks.cf/",
        "https://v5.gyks.cf/",
        "https://v6.gyks.cf/",
        "https://v7.gyks.cf/",
    }
    for _, d in ipairs(defaults) do
        local found = false
        for _, u in ipairs(server_urls) do
            if u == d then found = true break end
        end
        if not found then
            table.insert(server_urls, d)
        end
    end
    return server_urls
end

function Client:get_dahuilang_server_list()
    local dl = self.settings:get_source("dahuilang")
    local server_urls = {}
    if dl.server_url and dl.server_url ~= "" then
        table.insert(server_urls, dl.server_url)
    end
    local defaults = {
        "https://v2.czyl.cf",
        "https://v4.czyl.cf",
        "https://v5.czyl.cf",
        "https://legado.gyks.cf",
    }
    for _, d in ipairs(defaults) do
        local found = false
        for _, u in ipairs(server_urls) do
            if u == d then found = true break end
        end
        if not found then
            table.insert(server_urls, d)
        end
    end
    return server_urls
end

-- ============================================================================
-- Token expiration handling
-- ============================================================================

-- Check if an error response indicates token expiration
-- Returns true if token is expired and needs re-login
local function is_token_expired_error(result)
    if type(result) ~= "table" then return false end
    local msg = tostring(result.message or result.msg or result.error or "")
    if msg:find("多次登录失败", 1, true) then return true end
    if msg:find("token", 1, true) and msg:find("过期", 1, true) then return true end
    if msg:find("登录失败", 1, true) then return true end
    local err_code = result.code or result.errCode or result.errcode
    if err_code and (err_code == -2012 or err_code == -2041) then return true end
    return false
end

-- ============================================================================
-- 晴天登录方法
-- ============================================================================

function Client:qingtian_login(override_server_url)
    local qingtian = self.settings:get_source("qingtian")
    local server_url = override_server_url or H.trim(qingtian.server_url or "")
    local username = H.trim(qingtian.username or "")
    local password = H.trim(qingtian.password or "")
    
    if server_url == "" or username == "" or password == "" then
        error("晴天配置不完整：需要服务器地址、账号和密码")
    end
    
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
    local function log_error(...) if ok_logger and logger_mod then logger_mod.error(...) end end
    
    log_info("[FanQie] 开始晴天登录:", "server=" .. server_url, "user=" .. username)
    
    -- 生成设备ID（如果没有）
    local device_id = qingtian.device_id
    if not device_id or device_id == "" then
        math.randomseed(os.time() + os.clock())
        local chars = "0123456789abcdef"
        device_id = ""
        for i = 1, 32 do
            local pos = math.random(1, #chars)
            device_id = device_id .. chars:sub(pos, pos)
        end
        self.settings:set_qingtian_token("", device_id)
        log_info("[FanQie] 生成新设备ID:", device_id)
    else
        log_info("[FanQie] 使用已有设备ID:", device_id)
    end
    
    -- 发送登录请求
    local login_url = FanQie.qt_login_url(server_url)
    local login_data = {
        register_email = username,
        password = password,
        device_id = device_id
    }
    
    log_info("[FanQie] 发送登录请求:", "url=" .. login_url)
    
    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json, text/plain, */*",
    }
    
    local text, code, resp_headers, status = self:request({
        url = login_url,
        method = "POST",
        headers = headers,
        body = self:json_encode(login_data),
    })
    
    log_info("[FanQie] 登录响应:", "code=" .. tostring(code), "status=" .. tostring(status or "nil"))
    
    if code and code >= 200 and code < 300 then
        local ok, result = pcall(function()
            return self:json_decode(text)
        end)
        
        if ok and result then
            if result.code == 0 and result.key then
                -- 登录成功，保存 token
                self.settings:set_qingtian_token(result.key, device_id)
                local token_preview = result.key:sub(1, 15) .. "..."
                log_info("[FanQie] 晴天登录成功:", "token=" .. token_preview, "deviceId=" .. device_id)
                return result.key, device_id
            else
                local err_msg = tostring(result.message or result.msg or "未知错误")
                log_error("[FanQie] 晴天登录失败:", "code=" .. tostring(result.code), "msg=" .. err_msg)
                error("晴天登录失败: " .. err_msg)
            end
        else
            log_error("[FanQie] 晴天登录响应解析失败:", "响应前100字节=" .. tostring(text or ""):sub(1, 100))
            error("晴天登录响应解析失败")
        end
    else
        log_error("[FanQie] 晴天登录HTTP失败:", "code=" .. tostring(code), "status=" .. tostring(status or "nil"))
        error("晴天登录请求失败: HTTP " .. tostring(code))
    end
end

-- 确保晴天已登录（自动登录）
function Client:_qingtian_ensure_login()
    local qingtian = self.settings:get_source("qingtian")
    local token = H.trim(qingtian.token or "")
    
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
    
    -- 服务器检测：缓存5分钟
    local server_url = H.trim(qingtian.server_url or "")
    local detected_url = nil
    local now = os.time()
    
    if qingtian._detected_url and qingtian._detected_at and (now - qingtian._detected_at) < 300 then
        if qingtian._detected_url ~= server_url then
            log_info("[FanQie] 晴天使用缓存服务器:", qingtian._detected_url)
            detected_url = qingtian._detected_url
            server_url = detected_url
        end
    else
        -- 优先使用：get_qingtian_server_list（server_url 放在第一个 + defaults 去重追加）
        -- 回退：qt.servers / qt.server_list
        local servers
        if self.get_qingtian_server_list then
            servers = self:get_qingtian_server_list()
        end
        if not servers or type(servers) ~= "table" or #servers == 0 then
            servers = qingtian.servers or qingtian.server_list
        end
        if servers and type(servers) == "table" and #servers > 1 then
            local detected = self:check_servers(servers)
            if detected.found and detected.available then
                local avail_url = H.trim(detected.available)
                if avail_url ~= server_url then
                    log_info("[FanQie] 晴天服务器自动选择 (本次):", "from=" .. server_url, "to=" .. avail_url)
                    detected_url = avail_url
                    server_url = avail_url
                end
                qingtian._detected_url = avail_url
                qingtian._detected_at = now
                self.settings:set_source("qingtian", qingtian)
                self.settings:flush()
            end
        end
    end
    
    if token ~= "" then
        log_info("[FanQie] 晴天Token已存在，跳过登录:", "token=" .. token:sub(1, 15) .. "...")
        return token, qingtian.device_id, detected_url
    end
    
    -- 没有 token，尝试自动登录
    local auto_login = qingtian.auto_login
    if auto_login == false then
        error("晴天未登录，且自动登录已禁用")
    end
    
    log_info("[FanQie] 晴天Token不存在，开始自动登录...")
    return self:qingtian_login(detected_url)
end

-- 通过晴天获取正文
-- opts: { review = bool }  -- 是否启用段评模式
function Client:qingtian_get_content(item_id, book_id, opts)
    opts = opts or {}
    local token, device_id, detected_url = self:_qingtian_ensure_login()
    local qingtian = self.settings:get_source("qingtian")
    local server_url = detected_url or H.trim(qingtian.server_url or "")
    
    local content_url = FanQie.qt_content_url(server_url)
    
    -- 段评模式：review=1 作为 URL 查询参数（不是 POST body）
    if opts.review then
        local review_sources = { ["番茄"] = true, ["七猫"] = true, ["塔读"] = true, ["QQ阅读"] = true, ["svip_QQ阅读"] = true }
        local src = H.trim(qingtian.source or "番茄")
        local tb = H.trim(qingtian.tab or "小说")
        if review_sources[src] and tb == "小说" then
            content_url = content_url .. "?review=1"
        end
    end
    
    -- 构建请求体（与后端保持一致）
    local content_body = {
        html = "",
        item_id = tostring(item_id),
        source = "番茄",
        tab = "小说",
        tone_id = "4",
        variable = "{}",
        version = "4.11.5.1",
    }
    if book_id and tostring(book_id) ~= "" then
        content_body.book_id = tostring(book_id)
    end
    
    -- 段评已通过 URL 查询参数传递，不再需要 POST body 中的 review 字段
    
    local body = self:json_encode(content_body)
    
    -- 构建 Cookie 认证
    local cookie_str = "qttoken=" .. token
    if device_id and device_id ~= "" then
        cookie_str = cookie_str .. ";deviceId=" .. device_id
    end
    
    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Accept"] = "application/json, text/plain, */*",
        ["Content-Type"] = "application/json",
        ["Accept-Encoding"] = "identity",
        ["Connection"] = "keep-alive",
        ["Cookie"] = cookie_str,
    }
    
    local text, code, resp_headers, status = self:request({
        url = content_url,
        method = "POST",
        headers = headers,
        body = body,
    })
    
    if not code or code < 200 or code >= 300 then
        error(string.format("晴天HTTP请求失败: url=%s, itemId=%s, code=%s, status=%s",
            content_url, tostring(item_id), tostring(code or "nil"), tostring(status or "nil")))
    end
    
    local ok, result = pcall(function()
        return self:json_decode(text)
    end)
    
    if not ok or not result then
        error(string.format("晴天JSON解析失败: url=%s, itemId=%s, 响应前100字节=%s",
            content_url, tostring(item_id), tostring(text or ""):sub(1, 100)))
    end
    
    -- Token 过期检测与自动重登录
    if is_token_expired_error(result) and not opts._retried then
        local ok_logger, logger_mod = pcall(require, "fanqie.logger")
        local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
        log_info("[FanQie] 晴天Token过期，尝试自动重新登录...")
        
        -- 清除旧 token 并重新登录
        self.settings:clear_qingtian_token()
        local new_token, new_device_id = self:qingtian_login()
        
        -- 用新 token 重试一次
        local retry_opts = { _retried = true, review = opts.review }
        return self:qingtian_get_content(item_id, book_id, retry_opts)
    end
    
    -- 检查内容
    local content = result.content or ""
    local title = result.title or ""
    local author = result.author or ""
    
    if not content or #content <= 50 then
        local err_msg = result.message or result.msg or result.error or "内容为空"
        error(string.format("晴天正文获取失败: itemId=%s, msg=%s, 长度=%s",
            tostring(item_id), tostring(err_msg), tostring(#content)))
    end
    
    -- 检查是否包含 VIP 广告等无效内容
    local has_ad = content:find("VIP", 1, true) and #content < 200
    if has_ad then
        error(string.format("晴天返回疑似广告内容: itemId=%s, 长度=%s",
            tostring(item_id), tostring(#content)))
    end
    
    -- 缓存 token 以便下次使用
    if token and token ~= "" then
        local qt_cfg = self.settings:get_source("qingtian")
        if qt_cfg.token ~= token then
            self.settings:set_qingtian_token(token, device_id)
        end
    end
    
    -- 提取段评数据：先从 content 中的 <comment> 标签提取，
    -- 再从响应的独立字段（para_comments/comments/reviews）补充
    -- 参考 kindle-forge 的 _inject_comment_ident_metadata：
    --   ident=" 前注入 base_url（相对路径→完整 URL）
    --   book_id= → book_id={book_id}&ssionid={qttoken}
    -- 同时把注入后的 ident 写回 content 中的 <comment> 标签，
    -- 这样 clean_chapter_content 生成的气泡 data-ident 就是完整可用的 URL
    local para_reviews = {}
    local base = server_url:gsub("/+$", "")  -- 去掉末尾斜杠
    local bid_str = tostring(book_id or "")

    -- ident 注入函数：相对路径→完整 URL，空 book_id→填入 book_id+ssionid
    local function inject_ident(ident)
        local full_ident = ident
        if full_ident ~= "" and not full_ident:match("^https?://") then
            full_ident = base .. full_ident
        end
        if full_ident:find("book_id=", 1, true) and bid_str ~= "" then
            full_ident = full_ident:gsub("book_id=", "book_id=" .. bid_str .. "&ssionid=" .. token)
        end
        return full_ident
    end

    -- 1. 从 content 中提取 <comment> 标签，用 gsub 同时注入 ident 并写回 content
    if opts.review and content:find("<comment", 1, true) then
        -- 带 count 的 <comment ident="..." count="..." />
        content = content:gsub('<comment%s+ident="([^"]*)"%s+count="([^"]*)"%s*/?>', function(ident, count)
            local full_ident = inject_ident(ident)
            table.insert(para_reviews, { ident = full_ident, count = tonumber(count) or 0 })
            return '<comment ident="' .. full_ident .. '" count="' .. count .. '" />'
        end)
        -- 不带 count 的 <comment ident="..." />
        content = content:gsub('<comment%s+ident="([^"]*)"%s*/?>', function(ident)
            local full_ident = inject_ident(ident)
            local found = false
            for _, pr in ipairs(para_reviews) do
                if pr.ident == full_ident then found = true; break end
            end
            if not found then
                table.insert(para_reviews, { ident = full_ident, count = 0 })
            end
            return '<comment ident="' .. full_ident .. '" />'
        end)
    end
    
    -- 2. 从响应的独立字段中提取段评数据
    if opts.review and result then
        local review_data = result.para_comments or result.paraReviews 
            or result.comments or result.reviews or result.para_reviews
        if type(review_data) == "table" and #review_data > 0 then
            for _, item in ipairs(review_data) do
                if type(item) == "table" and (item.ident or item.id) then
                    local ident = item.ident or item.id or ""
                    local count = item.count or item.comment_count or item.commentCount or 0
                    local found = false
                    for _, pr in ipairs(para_reviews) do
                        if pr.ident == ident then found = true; break end
                    end
                    if not found and ident ~= "" then
                        table.insert(para_reviews, { ident = ident, count = tonumber(count) or 0 })
                    end
                end
            end
        end
    end
    
    -- 记录段评提取结果
    if opts.review then
        local ok_logger, logger_mod = pcall(require, "fanqie.logger")
        if ok_logger and logger_mod then
            logger_mod.info("[FanQie] 段评提取:", "itemId=" .. tostring(item_id), "found=" .. tostring(#para_reviews))
        end
    end
    
    return {
        content = content,
        title = title,
        author = author,
        para_reviews = para_reviews,
        has_review = opts.review and #para_reviews > 0,
    }
end

-- 晴天段评 API
-- ident: 来自 <comment> 标签的 ident URL（已注入 base_url、book_id、ssionid 等）
-- 抓包验证：正确的 JSON 端点是 /api/fanqie/comment/paragraph/list（不是 /para_review）
--   参数: book_id(Base64), item_id, item_version, author_user_id, cursor, para_index
--   响应: data.data_list[].comment.{common,stat}, data.common_list_info.total
function Client:qingtian_get_para_review(ident)
    local token, device_id, detected_url = self:_qingtian_ensure_login()
    local qingtian = self.settings:get_source("qingtian")
    local server_url = detected_url or H.trim(qingtian.server_url or "")
    local base = server_url:gsub("/+$", "")

    -- 从 ident URL 中提取段评请求所需的参数
    -- ident 格式: {base}/get_para_review?book_id={b64}&ssionid=...&item_id=...&para=N&source=...&author_user_id=...&item_version=...
    local function extract_param(url, key)
        local val = url:match("[?&]" .. key .. "=([^&]*)")
        return val or ""
    end

    local p_book_id    = extract_param(ident, "book_id")
    local p_item_id    = extract_param(ident, "item_id")
    local p_para       = extract_param(ident, "para")
    local p_author_uid = extract_param(ident, "author_user_id")
    local p_item_ver   = extract_param(ident, "item_version")

    -- 构建正确的段评 API URL
    local review_url = string.format(
        "%s/api/fanqie/comment/paragraph/list?book_id=%s&item_id=%s&item_version=%s&author_user_id=%s&cursor=&para_index=%s",
        base, p_book_id, p_item_id, p_item_ver, p_author_uid, p_para
    )

    -- 段评 API 不需要 qttoken 认证（抓包验证），但保留 token Cookie 不影响
    local cookie_str = "qttoken=" .. token
    if device_id and device_id ~= "" then
        cookie_str = cookie_str .. ";deviceId=" .. device_id
    end
    -- 添加段评功能开关 Cookie（抓包中有 fqpara=on）
    cookie_str = cookie_str .. ";fqpara=on"

    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Accept"] = "application/json, text/plain, */*",
        ["Content-Type"] = "application/json",
        ["Accept-Encoding"] = "identity",
        ["Connection"] = "keep-alive",
        ["Cookie"] = cookie_str,
        ["Referer"] = base .. "/get_para_review?book_id=" .. p_book_id .. "&item_id=" .. p_item_id,
    }
    
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    if ok_logger and logger_mod then
        logger_mod.info("[FanQie] 晴天段评请求:", "url=" .. review_url:sub(1, 120))
    end
    
    local ok, text, code = pcall(function()
        return self:request({
            url = review_url,
            method = "GET",
            headers = headers,
            timeout = 10,
        })
    end)
    
    if not ok or not code or code < 200 or code >= 300 then
        error("晴天段评请求失败: HTTP " .. tostring(code or "nil"))
    end

    -- 日志：记录原始响应前 300 字符，便于诊断空数据问题
    local ok_logger2, logger_mod2 = pcall(require, "fanqie.logger")
    if ok_logger2 and logger_mod2 then
        local preview = tostring(text or ""):sub(1, 300)
        logger_mod2.info("[FanQie] 晴天段评响应: code=" .. tostring(code)
            .. " len=" .. tostring(#(text or ""))
            .. " preview=" .. preview)
    end

    local ok_decode, result = pcall(function()
        return self:json_decode(text)
    end)

    if not ok_decode or not result then
        error("晴天段评响应解析失败: " .. tostring(text or ""):sub(1, 200))
    end
    
    -- Token 过期重试
    if is_token_expired_error(result) then
        self.settings:clear_qingtian_token()
        self:qingtian_login()
        return self:qingtian_get_para_review(ident)
    end
    
    return result
end

-- Binary-safe download with redirect following (for images, etc.)
function Client:download_binary(url)
    local headers = {
        ["User-Agent"] = FanQie.USER_AGENT,
        ["Accept"] = "*/*",
        ["Accept-Encoding"] = "identity",
        ["Connection"] = "keep-alive",
    }
    local text, code = self:request_follow({
        url = url,
        method = "GET",
        headers = headers,
    })
    if code and code >= 200 and code < 300 then
        return text, code
    end
    return nil, code
end

function Client:post_json(url, data, opts)
    opts = opts or {}
    local cookies = self.settings:get("cookies", {})
    local headers = {
        ["Content-Type"] = "application/json;charset=UTF-8",
        ["Origin"] = FanQie.BASE_URL,
        ["Referer"] = opts.referer or (FanQie.BASE_URL .. "/"),
    }
    local cookie_header = Cookie.to_header(cookies)
    if cookie_header ~= "" then
        headers["Cookie"] = cookie_header
    end
    if opts.headers then
        for key, value in pairs(opts.headers) do
            headers[key] = value
        end
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "POST",
        headers = headers,
        body = self:json_encode(data),
        redirect = opts.redirect,
        timeout = opts.timeout,
    })
    local set_cookie = header_value(resp_headers, "set-cookie")
    if set_cookie then
        self.settings:set("cookies", Cookie.merge_set_cookie(cookies, set_cookie))
        self.settings:flush()
    end
    if code and code >= 200 and code < 300 then
        return self:json_decode(text), code, resp_headers
    end
    local err_detail = http_error(self, code, text, resp_headers)
    local err_msg = string.format("POST %s => %s", url, err_detail)
    if is_auth_error(self, code, text, resp_headers) then
        error({ auth_expired = true, message = err_msg })
    else
        error(err_msg)
    end
end

function Client:get_json(url, opts)
    opts = opts or {}
    local cookies = self.settings:get("cookies", {})
    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = opts.referer or (FanQie.BASE_URL .. "/"),
    }
    local cookie_header = Cookie.to_header(cookies)
    if cookie_header ~= "" then
        headers["Cookie"] = cookie_header
    end
    if opts.headers then
        for key, value in pairs(opts.headers) do
            headers[key] = value
        end
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        headers = headers,
        timeout = opts.timeout,
    })
    local set_cookie = header_value(resp_headers, "set-cookie")
    if set_cookie then
        self.settings:set("cookies", Cookie.merge_set_cookie(cookies, set_cookie))
        self.settings:flush()
    end
    if code and code >= 200 and code < 300 then
        return self:json_decode(text), code, resp_headers
    end
    local err_detail = http_error(self, code, text, resp_headers)
    local err_msg = string.format("GET %s => %s", url, err_detail)
    if is_auth_error(self, code, text, resp_headers) then
        error({ auth_expired = true, message = err_msg })
    else
        error(err_msg)
    end
end

function Client:get_text(url, opts)
    opts = opts or {}
    local cookies = self.settings:get("cookies", {})
    local headers = {
        ["Accept"] = opts.accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        ["Referer"] = opts.referer or (FanQie.BASE_URL .. "/"),
        ["Cookie"] = Cookie.to_header(cookies),
    }
    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        headers = headers,
    })
    local set_cookie = header_value(resp_headers, "set-cookie")
    if set_cookie then
        self.settings:set("cookies", Cookie.merge_set_cookie(cookies, set_cookie))
        self.settings:flush()
    end
    if code and code >= 200 and code < 300 then
        return text
    end
    local err_msg = http_error(self, code, text, resp_headers)
    if is_auth_error(self, code, text, resp_headers) then
        error({ auth_expired = true, message = err_msg })
    else
        error(err_msg)
    end
end

function Client:get_binary(url, opts)
    opts = opts or {}
    local cookies = self.settings:get("cookies", {})
    local headers = {
        ["Accept"] = opts.accept or "*/*",
        ["Cookie"] = Cookie.to_header(cookies),
    }
    -- Referer: explicit string → use it; false → send none; nil → default base URL.
    -- Some CDNs (e.g. fqnovelpic.com) reject any Referer as anti-leech.
    if opts.referer == false then
        -- intentionally no Referer header
    elseif opts.referer then
        headers["Referer"] = opts.referer
    else
        headers["Referer"] = FanQie.BASE_URL .. "/"
    end
    if opts.headers then
        for key, value in pairs(opts.headers) do
            headers[key] = value
        end
    end
    local text, code, resp_headers = self:request_follow({
        url = url,
        method = "GET",
        headers = headers,
    })
    local set_cookie = header_value(resp_headers, "set-cookie")
    if set_cookie then
        self.settings:set("cookies", Cookie.merge_set_cookie(cookies, set_cookie))
        self.settings:flush()
    end
    if code and code >= 200 and code < 300 then
        return text, code, resp_headers
    end
    local err_msg = http_error(self, code, text, resp_headers)
    if is_auth_error(self, code, text, resp_headers) then
        error({ auth_expired = true, message = err_msg })
    else
        error(err_msg)
    end
end

function Client:fetch_shelf_info(options)
    options = options or {}
    local params = FanQie.make_shelf_params()
    local url = FanQie.shelf_url() .. "?"
    local parts = {}
    for key, value in pairs(params) do
        table.insert(parts, key .. "=" .. H.url_encode(value))
    end
    return self:get_json(url .. table.concat(parts, "&"), {
        timeout = options.timeout,
    })
end

function Client:clear_shelf_cache()
    SHELF_CACHE = {}
end

local function get_cookie_hash(cookies)
    local parts = {}
    for k, v in pairs(cookies) do
        table.insert(parts, k .. "=" .. v)
    end
    table.sort(parts)
    return table.concat(parts, ";")
end

function Client:fetch_shelf_detail(force_refresh, options)
    options = options or {}
    local clock = options.clock or self._shelf_refresh_clock
        or self._progress_lookup_clock or os.time
    local now = clock()
    local budget = tonumber(options.budget_seconds
        or self._shelf_refresh_budget or SHELF_REFRESH_BUDGET_SECONDS)
        or SHELF_REFRESH_BUDGET_SECONDS
    local deadline = tonumber(options.deadline) or (now + budget)
    local detail_reserve = tonumber(options.detail_reserve_seconds)
        or SHELF_DETAIL_TIMEOUT_SECONDS
    local publish_reserve = tonumber(options.publish_reserve_seconds)
        or SHELF_PUBLISH_RESERVE_SECONDS
    -- Optional App lookups may use only the time left after reserving one
    -- complete detail request and enough room to publish the shelf result.
    local optional_deadline = deadline - detail_reserve - publish_reserve
    local cookies = self.settings:get("cookies", {})
    local cache_key = next(cookies) and get_cookie_hash(cookies) or "default"
    local cached = SHELF_CACHE[cache_key]
    if not force_refresh and cached and (now - cached.timestamp) < SHELF_CACHE_TTL then
        return cached.data
    end
    
    -- 书架直接使用官方 API
    local shelf_timeout = bounded_timeout(DEFAULT_TIMEOUT_SECONDS,
        remaining_seconds(optional_deadline, clock))
    if not shelf_timeout then
        error("书架刷新时间预算已耗尽")
    end
    local shelf_info = self:fetch_shelf_info({ timeout = shelf_timeout })
    if type(shelf_info) ~= "table" or type(shelf_info.data) ~= "table" then
        return { code = 0, data = { detail_list = {} } }
    end
    
    local book_shelf_info = shelf_info.data.book_shelf_info or shelf_info.data.bookShelfInfo or shelf_info.data
    if type(book_shelf_info) ~= "table" or #book_shelf_info == 0 then
        return { code = 0, data = { detail_list = {} } }
    end
    
    local shelf_book_ids = {}
    local shelf_items = {}
    for _, item in ipairs(book_shelf_info) do
        local id = Progress.book_id(item)
        if id then
            table.insert(shelf_book_ids, id)
            shelf_items[tostring(id)] = item
        end
    end
    
    local progress_result = self:fetch_read_progress(shelf_book_ids, {
        clock = clock,
        deadline = optional_deadline,
        supplement_app = true,
    })
    local progress_message = type(progress_result) == "table"
        and (progress_result.message or progress_result.msg or progress_result.errMsg)
    if tostring(progress_message or ""):find("登录", 1, true)
        or tostring(progress_message or ""):lower():find("login", 1, true) then
        error({
            auth_expired = true,
            message = "官方阅读进度接口要求重新登录: " .. tostring(progress_message or "请先登录"),
        })
    end
    if type(progress_result) ~= "table" or type(progress_result.data) ~= "table"
        or (progress_result.code ~= nil and tonumber(progress_result.code) ~= 0) then
        error("官方阅读进度获取失败，本次不更新书架缓存")
    end
    local progress_map = {}
    local progress_records = Progress.records(progress_result)
    for _, item in ipairs(progress_records) do
        local id = Progress.book_id(item)
        if id ~= nil and Progress.item_id(item) then
            progress_map[tostring(id)] = {
                read_progress = item.read_progress or item.readProgress,
                index = Progress.index(item),
                item_id = Progress.item_id(item),
            }
        end
    end
    
    local books = {}
    local matched, shelf_fallback = 0, 0
    for _, book_id in ipairs(shelf_book_ids) do
        local progress = progress_map[tostring(book_id)]
        if progress then
            matched = matched + 1
        elseif Progress.item_id(shelf_items[tostring(book_id)]) then
            shelf_fallback = shelf_fallback + 1
        end
        table.insert(books, {
            book_id = book_id,
            item_id = progress and progress.item_id
                or Progress.item_id(shelf_items[tostring(book_id)]) or "0",
        })
    end

    local ok_log, log = pcall(require, "fanqie.logger")
    if ok_log then
        log.info("shelf progress: books=" .. #books,
            "records=" .. #progress_records, "matched=" .. matched,
            "shelf_fallback=" .. shelf_fallback)
    end
    
    local detail_timeout = bounded_timeout(SHELF_DETAIL_TIMEOUT_SECONDS,
        remaining_seconds(deadline - publish_reserve, clock))
    if not detail_timeout then
        error("书架详情请求超出刷新时间预算")
    end
    local detail_result = self:post_json(FanQie.bookshelf_multidetail_url(), {
        books = books,
    }, { timeout = detail_timeout })
    if detail_result and detail_result.data and detail_result.data.detail_list then
        for _, book in ipairs(detail_result.data.detail_list) do
            local progress = progress_map[tostring(book.book_id)]
            local personal = progress or shelf_items[tostring(book.book_id)]
            local item_id = Progress.item_id(personal)
            book.progress_known = item_id ~= nil
            book.latest_read_item_id = item_id
            book.read_progress = personal and (personal.read_progress or personal.readProgress)
            book.latest_read_chapter_order = nil
            -- multidetail describes the requested item; index=0 is NOT chapter 1.
            local order = tonumber(book.real_chapter_order)
            if item_id and tostring(book.item_id) == tostring(item_id)
                and order and order >= 1 and order < math.huge
                and order == math.floor(order) then
                book.latest_read_chapter_order = order
            end
        end
    end
    
    SHELF_CACHE[cache_key] = {
        timestamp = now,
        data = detail_result,
    }
    
    return detail_result
end

function Client:fetch_app_read_progress(book_ids, options)
    options = options or {}
    local AppProgress = require("fanqie.app_progress")
    local did, iid = self:_official_app_identity(false)
    local url, query, body = AppProgress.build(book_ids, did, iid)
    local headers = AppProgress.headers(query, body, did)
    headers.Cookie = Cookie.to_header(self.settings:get("cookies", {}))
    local text, code = self:request({
        url = url, method = "POST", body = body, headers = headers,
        redirect = false, timeout = options.timeout or DEFAULT_TIMEOUT_SECONDS,
    })
    if code ~= 200 then error("App progress lookup HTTP " .. tostring(code)) end
    return AppProgress.records(self:json_decode(text), book_ids)
end

function Client:fetch_read_progress(book_ids, options)
    options = options or {}
    local clock = options.clock or self._progress_lookup_clock or os.time
    local budget = tonumber(options.budget_seconds or self._progress_lookup_budget or 40) or 40
    local deadline = tonumber(options.deadline) or (clock() + budget)
    local progress_timeout = bounded_timeout(DEFAULT_TIMEOUT_SECONDS,
        remaining_seconds(deadline, clock))
    if not progress_timeout then
        return { code = -1, message = "阅读进度请求超出刷新时间预算" }
    end
    local result = self:get_json(FanQie.progress_url(), {
        timeout = progress_timeout,
    })
    if type(result) ~= "table" or type(result.data) ~= "table"
        or (result.code ~= nil and tonumber(result.code) ~= 0) or not book_ids then
        return result
    end
    local records, found, missing = Progress.records(result), {}, {}
    for _, record in ipairs(records) do
        if Progress.item_id(record) then found[tostring(Progress.book_id(record))] = true end
    end
    for _, id in ipairs(book_ids) do
        id = tostring(id)
        if not found[id] then
            missing[#missing + 1] = id
            found[id] = true
        end
    end
    if #missing == 0 or options.supplement_app == false then return result end
    local AppProgress = require("fanqie.app_progress")
    local recovered, failed = 0, false
    for first = 1, #missing, AppProgress.BATCH_SIZE do
        -- Keep time for the shelf detail request and result publication inside
        -- the parent's watchdog.  Successful batches remain in `records` when
        -- the optional lookup budget is exhausted.
        local remaining = remaining_seconds(deadline, clock)
        if not remaining or remaining <= 0 then break end
        local batch = {}
        for i = first, math.min(first + AppProgress.BATCH_SIZE - 1, #missing) do
            batch[#batch + 1] = missing[i]
        end
        local batch_timeout = bounded_timeout(DEFAULT_TIMEOUT_SECONDS, remaining)
        local ok, extra = pcall(self.fetch_app_read_progress, self, batch, {
            timeout = batch_timeout,
        })
        if not ok then
            failed = true
            break
        end
        if clock() >= deadline then
            failed = true
        end
        for _, record in ipairs(extra) do
            for i = #records, 1, -1 do
                if tostring(Progress.book_id(records[i])) == record.book_id then
                    table.remove(records, i)
                end
            end
            records[#records + 1] = record
        end
        recovered = recovered + #extra
        if failed then break end
    end
    local ok_log, log = pcall(require, "fanqie.logger")
    if ok_log then
        log.info("App progress lookup: requested=" .. #missing,
            "recovered=" .. recovered, "failed=" .. tostring(failed))
    end
    -- Keep successful web records even when the optional App lookup fails.
    result.data = records
    return result
end

function Client:update_read_progress(intent)
    -- Old chapter-local callers and pre-fix retry queues cannot upload.
    assert(type(intent) == "table" and type(intent.chapters) == "table"
        and type(intent.timestamp) == "number", "Legacy progress upload rejected")
    return require("fanqie.progress_sync").upload(self, intent)
end

function Client:fetch_chapter_directory(book_id)
    -- 目录直接使用官方 API
    local ok, result = pcall(function()
        return self:get_json(FanQie.directory_url(book_id))
    end)
    
    if ok and result and result.code == 0 and result.data then
        return result
    end
    
    local err_msg = "官方 API 获取目录失败"
    if result then
        err_msg = err_msg .. ": code=" .. tostring(result.code) .. " message=" .. tostring(result.message or "")
    end
    error(err_msg)
end

-- Fetch chapter content via the official FanQie API (public, no login needed).
-- Returns {content, title, author} on success; errors on failure.
function Client:official_get_content(book_id, item_id)
    local url = FanQie.chapter_content_url(book_id, item_id)
    local result = self:get_json(url)
    if type(result) == "table" and result.data then
        local content = result.data.content or ""
        if content and #content > 50 then
            return {
                content = content,
                title = result.data.title or "",
                author = result.data.author or "",
            }
        end
        error(string.format("官方API返回内容过短: itemId=%s, 长度=%s",
            tostring(item_id), tostring(#content)))
    elseif type(result) == "table" then
        local keys = {}
        for k, _ in pairs(result) do table.insert(keys, tostring(k)) end
        error(string.format("官方API响应格式异常: itemId=%s, 缺少data字段, keys=%s",
            tostring(item_id), table.concat(keys, ",")))
    end
    error(string.format("官方API响应无效: itemId=%s, type=%s", tostring(item_id), type(result)))
end

-- ============================================================================
-- 官方移动端源（official_app）
--
-- 与上面 official（Web 接口）的区别：正文走 **POST `full/mget`**，由本地用 CM 握手
-- 协商出的密钥解密，所以**加密章节也能读**（Web 接口对加密章节只返回 "Invalid"）。
-- 签名（x-argus/x-ladon/x-ss-stub）全部由纯 Lua 实现，已在设备上实测通过。
--
-- 注意成本：一次 CM 握手 = 一次 1536 位模幂，手机上约 8 秒，所以按 Client 实例
-- **缓存握手结果**，一次会话内所有章节复用（服务端允许一个请求带多章）。
-- ============================================================================

--- 取设备身份：优先 <数据目录>/fanqie_device.json，其次设置里的字段
function Client:_official_app_identity(allow_registration)
    local did, iid = "", ""
    local ok_ds, ds = pcall(require, "datastorage")
    if ok_ds and ds then
        local f = io.open(ds:getDataDir() .. "/fanqie_device.json", "r")
        if f then
            local raw = f:read("*a")
            f:close()
            local okj, json = pcall(require, "json")
            if okj then
                local ok, d = pcall(json.decode, raw)
                if ok and type(d) == "table" then
                    did = tostring(d.device_id or "")
                    iid = tostring(d.install_id or "")
                end
            end
        end
    end
    local cfg = (self.settings.get_source and self.settings:get_source("official_app")) or {}
    if did == "" then did = H.trim(cfg.device_id or "") end
    if iid == "" then iid = H.trim(cfg.install_id or "") end
    if did == "0" then did = "" end
    if iid == "0" then iid = "" end
    if allow_registration == false and (did == "" or iid == "") then
        error("App progress lookup requires an existing Android identity")
    end

    -- 还是缺 → **自动注册一次**（这样用户不需要手动放任何文件）
    if did == "" or iid == "" then
        local ok_ds2, ds2 = pcall(require, "datastorage")
        if ok_ds2 and ds2 then
            local okr, reg, regerr = pcall(function()
                return require("fanqie.device_register").ensure_identity(ds2:getDataDir())
            end)
            if okr and type(reg) == "table" and reg.install_id and reg.device_id then
                iid, did = tostring(reg.install_id), tostring(reg.device_id)
            else
                -- 注意要把 pcall 的**第三返回值**也带上：ensure_identity 正常失败时是
                -- (nil, err)，只看 ok/reg 会把真正的原因吞掉（第一版就吃了这个亏）。
                local why = okr and ("注册返回为空：" .. tostring(regerr)) or tostring(reg)
                error("官方App源自动注册失败：" .. why
                    .. "；也可手动放 <数据目录>/fanqie_device.json，或填到设置里")
            end
        end
    end

    if did == "" or iid == "" then
        error("官方App源缺少设备身份（需 install_id/device_id：自动注册、<数据目录>/fanqie_device.json、或设置里填写）")
    end
    return did, iid
end

--- CM 会话状态：内存 → 磁盘（跨 Client 实例/跨进程都有效）→ 都没有才新建。
--- 为什么必须落盘：一次握手是一次 1536 位模幂，手机上约 8 秒。如果每章都重做，
--- 「下一章」就要等 8 秒——这是实测踩到的真实问题。
--- 缓存文件含一次性的 DH 私钥，TTL 10 分钟，过期即弃。
local CM_SESSION_TTL = 600

function Client:_official_app_cm_state()
    if self._official_app_cm then return self._official_app_cm end
    local cmm = require("fanqie.cm")

    local path = nil
    local ok_ds, ds = pcall(require, "datastorage")
    if ok_ds and ds then path = ds:getDataDir() .. "/fanqie_cm_session.json" end

    local okj, json = pcall(require, "json")

    if path and okj then
        local f = io.open(path, "r")
        if f then
            local raw = f:read("*a")
            f:close()
            local ok, d = pcall(json.decode, raw)
            if ok and type(d) == "table" and d.priv_hex and d.key_b64
                and (os.time() - (tonumber(d.ts) or 0)) < CM_SESSION_TTL then
                local okp, priv = pcall(cmm.priv_from_hex, d.priv_hex)
                if okp and priv then
                    self._official_app_cm = { key_b64 = d.key_b64, priv = priv,
                                              priv_hex = d.priv_hex }
                    return self._official_app_cm
                end
            end
        end
    end

    local st = cmm.new()
    if path and okj and st.priv_hex then
        local f = io.open(path, "w")
        if f then
            f:write(json.encode({ priv_hex = st.priv_hex, key_b64 = st.key_b64, ts = os.time() }))
            f:close()
        end
    end
    self._official_app_cm = st
    return st
end

function Client:official_app_get_content(book_id, item_id)
    local official = require("fanqie.official_api")
    local did, iid = self:_official_app_identity()

    -- CM 握手结果缓存（很贵：手机上一次约 8 秒；内存 + 磁盘两级缓存，见 _official_app_cm_state）
    local st = self:_official_app_cm_state()

    local url, query, body = official.build_mget(book_id, { tostring(item_id) }, did, iid, st.key_b64)
    local headers = official.mget_headers(query, body, os.time(), did, iid)
    headers["Accept-Encoding"] = "identity"      -- 避免 gzip（插件里没做解压）

    local okh, https = pcall(require, "ssl.https")
    local okl, ltn12 = pcall(require, "ltn12")
    if not (okh and okl) then error("缺少 ssl.https / ltn12，无法发起 HTTPS") end

    local chunks = {}
    local ok, code = https.request({
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(chunks),
    })
    local raw = table.concat(chunks)
    if not raw or raw == "" then
        error(string.format("官方App源响应为空（ok=%s code=%s，多为风控或网络问题）",
            tostring(ok), tostring(code)))
    end
    if raw:sub(1, 2) == "\31\139" then
        error("官方App源收到了 gzip 响应（本插件暂未解压），可先改用 identity 或加解压支持")
    end

    local okj, json = pcall(require, "json")
    if not okj then error("缺少 json 模块") end
    local okd, root = pcall(json.decode, raw)
    if not okd then error("官方App源响应不是合法 JSON") end

    local recs, perr = official.parse_mget(root, st.priv)
    if not recs then error("官方App源： " .. tostring(perr)) end
    local r = recs[1]
    if not (r and r.text) then
        error("官方App源：" .. tostring(r and r.error or "没有正文"))
    end
    local text = official.html_to_text(r.text)
    if #text < 20 then
        error(string.format("官方App源正文过短: itemId=%s 长度=%d", tostring(item_id), #text))
    end
    return { content = text, title = r.title or "", author = "" }
end

-- ============================================================================
-- 批量取文（加速阅读路径）：一次请求带 N 个 item_ids，替代"每章一个请求"
-- ----------------------------------------------------------------------------
-- 上游 `full/mget` 的 `item_ids` 是数组（最多 3000），而**握手与风控都按请求计**，
-- 所以逐章请求是最差解。这里用**包一层**的办法实现，不改任何调用方：
--   1) 调度器仍按章调用 official_app_get_content；
--   2) 这层先查批量缓存；未命中就取"当前章 + 后续若干章"**一次请求**；
--   3) 只要任何一步不对（目录形状不认识、批量失败、缺章），就**原样退回原实现**，
--      所以最坏情况只是"没有加速"，绝不会比现在更差。
-- ============================================================================

-- **阅读路径不做批量**：实测发现"服务端按章处理"的成本是线性的 —— 一次要 30 章就要 ~25 秒，
-- 要 1 章才 ~1 秒。批量只减少请求数，**不减少等待时间**，而在交互式阅读里等待时间才是体验。
-- 所以这里设 1（等于关掉这层的批量），让当前章尽快出现；批量留给"整本下载"那条路去用。
Client.OFFICIAL_APP_BATCH = 1

--- 批量取文：一次请求取多章。返回 { [item_id] = {content,title,author} }
function Client:official_app_get_contents(book_id, item_ids, opts)
    local official = require("fanqie.official_api")
    local did, iid = self:_official_app_identity()
    local st = self:_official_app_cm_state()

    local url, query, body = official.build_mget(book_id, item_ids, did, iid, st.key_b64)
    local headers = official.mget_headers(query, body, os.time(), did, iid)
    headers["Accept-Encoding"] = "identity"

    local okh, https = pcall(require, "ssl.https")
    local okl, ltn12 = pcall(require, "ltn12")
    if not (okh and okl) then error("缺少 ssl.https / ltn12，无法发起 HTTPS") end

    local chunks = {}
    local ok, code = https.request({
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(chunks),
    })
    local raw = table.concat(chunks)
    if not raw or raw == "" then
        error(string.format("官方App源批量响应为空（ok=%s code=%s 请求章数=%d）",
            tostring(ok), tostring(code), #item_ids))
    end
    if raw:sub(1, 2) == "\31\139" then
        error("官方App源收到了 gzip 响应（本插件暂未解压）")
    end

    local okj, json = pcall(require, "json")
    if not okj then error("缺少 json 模块") end
    local okd, root = pcall(json.decode, raw)
    if not okd then error("官方App源批量响应不是合法 JSON") end

    local recs, perr = official.parse_mget(root, st.priv)
    if not recs then error("官方App源：" .. tostring(perr)) end

    local out = {}
    for _, r in ipairs(recs) do
        if r.text then
            local txt = official.html_to_text(r.text)
            if #txt >= 20 then
                out[tostring(r.item_id)] = { content = txt, title = r.title or "", author = "" }
            end
        end
    end
    return out
end

--- 段评（idea list）：`POST /novel/commentapi/idea/list/{item_id}/v1?<reading724_params>`。
--- 返回 `{ [段落号] = 段评数 }, 原始响应`。规格与实测见 `TASK-段评接口.md` 第九节。
function Client:official_app_get_ideas(book_id, item_id, opts, para_index)
    local official = require("fanqie.official_api")
    local did, iid = self:_official_app_identity()
    local url, query, body = official.build_ideas_request(book_id, item_id, did, iid, para_index)
    local headers = official.ideas_headers(query, body, os.time(), did, iid)

    local okh, https = pcall(require, "ssl.https")
    local okl, ltn12 = pcall(require, "ltn12")
    if not (okh and okl) then error("缺少 ssl.https / ltn12，无法发起 HTTPS") end

    local chunks = {}
    local ok, code = https.request({
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(chunks),
    })
    local raw = table.concat(chunks)
    if not raw or raw == "" then
        error(string.format("段评接口响应为空（ok=%s code=%s）", tostring(ok), tostring(code)))
    end
    local okj, json = pcall(require, "json")
    if not okj then error("缺少 json 模块") end
    local okd, root = pcall(json.decode, raw)
    if not okd then error("段评接口响应不是合法 JSON") end
    if root.code ~= 0 then
        error("段评接口 code=" .. tostring(root.code) .. " " .. tostring(root.message))
    end
    local data = ((root.data or {}).data) or {}
    local out = {}
    for k, v in pairs(data) do
        local n = tonumber(k)
        if n and type(v) == "table" then
            local ids = {}
            for _, info in ipairs(v.infos or {}) do
                local cid = info.comment_id
                if cid then ids[#ids + 1] = tostring(cid) end
            end
            out[n] = { count = tonumber(v.count) or 0, ids = ids }
        end
    end
    return out, root
end

--- 段评**正文**：`POST /novel/commentapi/comment/list/{group_id}/v1?<reading724_params>`。
--- 关键：`book_id` 必须放在 body 的 **`business_param`** 里（照 fqapp `book_review_body()`），
--- 放顶层会被回 `{"code":103001,"debug_info":"lack book_id"}` —— 实测踩过。
--- 返回 `{ {content=…, user=…, digg=…}, … }`。
--- 取某本书各章节的 **version**（段评正文接口的 `item_version` 必须要它）。
--- 来自**移动端目录**：`GET /reading/bookapi/directory/all_items/v/`（带 reading724 参数包 + 签名），
--- `data.item_data_list[]` 里每章有 `item_id` 与 `version` ✓（实测 code=0、198 KB）。
--- 结果按书缓存，避免每次点段评都拉一次目录。
function Client:official_app_chapter_versions(book_id)
    self._oa_versions = self._oa_versions or {}
    local cached = self._oa_versions[tostring(book_id)]
    if cached then return cached end

    local official = require("fanqie.official_api")
    local did, iid = self:_official_app_identity()
    local query = official.encode_pairs(
        official.reading724_params(did, iid) ) .. "&book_id=" .. tostring(book_id)
    local kh = os.time()
    local headers = official.directory_headers(query, kh, did, iid)
    local okh, https = pcall(require, "ssl.https")
    local okl, ltn12 = pcall(require, "ltn12")
    if not (okh and okl) then error("缺少 ssl.https / ltn12") end
    local chunks = {}
    https.request({
        url = official.IDEA_HOST .. "/reading/bookapi/directory/all_items/v/?" .. query,
        method = "GET", headers = headers, sink = ltn12.sink.table(chunks),
    })
    local raw = table.concat(chunks)
    if raw == "" then error("目录接口响应为空") end
    local okj, json = pcall(require, "json")
    if not okj then error("缺少 json 模块") end
    local root = json.decode(raw)
    local map = {}
    for _, it in ipairs(((root.data or {}).item_data_list) or {}) do
        if it.item_id then
            map[tostring(it.item_id)] = tostring(it.version or "")
        end
    end
    self._oa_versions[tostring(book_id)] = map
    return map
end

--- 段评**正文**（★ 规格见 `TASK-段评接口.md` 第十二节，来自 fqapp `api_client.dart:585-633`）：
--- `POST /novel/commentapi/comment/list/{章节 item_id}/v1`
--- 外层：`group_id=<章节 id>`、`group_type=15`、`comment_source=2`、`comment_type=1`、`server_channel=38`
--- （源码注释：43 是官方展示用的值，但**总是返回空列表**；39 只在部分书有效）
--- `business_param`：`book_id`（真书 id）、`para_index`（段号）、`item_version`（章节真实 version，必须可用）。
function Client:official_app_get_comment_list(book_id, item_id, para_index, count, ids)
    local official = require("fanqie.official_api")
    local did, iid = self:_official_app_identity()
    local gid = tostring(item_id)
    local version = ""
    pcall(function()
        local map = self:official_app_chapter_versions(book_id) or {}
        version = map[gid] or ""
    end)
    local query = official.encode_pairs(official.reading724_params(did, iid))
    local insert = ""
    if type(ids) == "table" and #ids > 0 then
        local q = {}
        for i, v in ipairs(ids) do q[i] = '"' .. tostring(v) .. '"' end
        insert = ',"insert_comment_ids":[' .. table.concat(q, ",") .. ']'
    end
    local body = string.format(
        '{"business_param":{"book_id":"%s","comment_sort_debug":false,"end_offset_time":0,'
        .. '"fold_type":1,"item_count":0,"item_version":"%s","max_item_count":0,'
        .. '"need_danmaku_occlusion_face_data":false,"para_index":%d,"playlet_item_duration":0,'
        .. '"read_item_count":0,"req_type":0,"start_offset_time":0,"need_count":true%s},'
        .. '"comment_source":2,"comment_type":1,"count":%d,"group_id":"%s","group_type":15,'
        .. '"server_channel":38,"sort":1}',
        tostring(book_id), version, tonumber(para_index) or 0, insert,
        tonumber(count) or 20, gid)
    local headers = official.ideas_headers(query, body, os.time(), did, iid)
    local url = official.IDEA_HOST .. "/novel/commentapi/comment/list/" .. gid .. "/v1?" .. query

    local okh, https = pcall(require, "ssl.https")
    local okl, ltn12 = pcall(require, "ltn12")
    if not (okh and okl) then error("缺少 ssl.https / ltn12") end
    local chunks = {}
    https.request({
        url = url, method = "POST", headers = headers,
        source = ltn12.source.string(body), sink = ltn12.sink.table(chunks),
    })
    local raw = table.concat(chunks)
    if raw == "" then error("段评正文接口响应为空") end
    local okj, json = pcall(require, "json")
    if not okj then error("缺少 json 模块") end
    local root = json.decode(raw)
    if root.code ~= 0 then
        error("段评正文接口 code=" .. tostring(root.code) .. " " .. tostring(root.message))
    end
    local out = {}
    for _, entry in ipairs(((root.data or {}).data_list) or {}) do
        local c = entry.comment or {}
        local common = c.common or {}
        local text = ((common.content or {}).text) or ""
        if #text > 0 then
            local base = ((common.user_info or {}).base_info) or {}
            out[#out + 1] = {
                content = text,
                user = base.user_name or base.name or "",
                digg = (c.stat or {}).digg_count or 0,
            }
        end
    end
    return out, root
end

-- 记录章节目录（供批量取文推算"当前章后面还有哪几章"）
do
    local raw_fetch_dir = Client.fetch_chapter_directory
    if raw_fetch_dir then
        Client.fetch_chapter_directory = function(self, book_id, ...)
            local res = raw_fetch_dir(self, book_id, ...)
            pcall(function()
                self._oa_dir = self._oa_dir or {}
                self._oa_dir[tostring(book_id)] = res
            end)
            return res
        end
    end
end

-- 从目录里尽量稳妥地抽出有序 item_id（不同源/不同版本形状不一，抽不出就返回 nil）
local function _oa_collect_ids(node, out, depth)
    if type(node) ~= "table" or (depth or 0) > 4 then return end
    local id = node.item_id or node.itemId
    if (type(id) == "string" or type(id) == "number") and tostring(id) ~= "" then
        out[#out + 1] = tostring(id)
    end
    for _, v in ipairs(node) do
        if type(v) == "table" then _oa_collect_ids(v, out, (depth or 0) + 1) end
    end
end

--- 返回"从 item_id 起的连续 count 章"的 id 列表；拿不到顺序就返回 nil
function Client:official_app_batch_ids(book_id, item_id, count)
    local dir = self._oa_dir and self._oa_dir[tostring(book_id)]
    if not dir then
        -- 兜底：直接从磁盘上的**目录缓存**拿章节顺序。
        -- （实测 `fetch_chapter_directory` 的结果形状我的收集器认不出来 → 批量一直没生效，
        --   日志里 5 章 = 5 次请求就是证据。目录缓存里有全量有序列表，直接用它更可靠。）
        local ok, cached = pcall(function()
            return require("fanqie.content").load_catalog_cache(self.settings, book_id)
        end)
        if ok and type(cached) == "table" then dir = cached end
    end
    if not dir then return nil end
    local ids = {}
    pcall(_oa_collect_ids, dir, ids, 0)
    if #ids == 0 then return nil end
    local idx
    for i = 1, #ids do
        if ids[i] == tostring(item_id) then idx = i break end
    end
    if not idx then return nil end
    local picked = {}
    for i = idx, math.min(#ids, idx + (count or Client.OFFICIAL_APP_BATCH) - 1) do
        picked[#picked + 1] = ids[i]
    end
    return picked
end

-- 包一层：先批量，失败就退回原实现
local _oa_get_one = Client.official_app_get_content

function Client:official_app_get_content(book_id, item_id)
    local key = tostring(book_id)
    self._oa_cache = self._oa_cache or {}
    local bucket = self._oa_cache[key]
    if bucket and bucket[tostring(item_id)] then
        return bucket[tostring(item_id)]
    end

    local ok = pcall(function()
        local ids = self:official_app_batch_ids(book_id, item_id, self.OFFICIAL_APP_BATCH)
        if not ids or #ids < 2 then error("没有可用的批量章节顺序", 0) end
        local got = self:official_app_get_contents(book_id, ids)
        if type(got) ~= "table" or not next(got) then error("批量结果为空", 0) end
        local b = self._oa_cache[key] or {}
        for id, rec in pairs(got) do b[id] = rec end
        self._oa_cache[key] = b
        if not b[tostring(item_id)] then error("批量结果里没有当前章", 0) end
    end)
    if not ok then
        self._oa_cache[key] = nil
        local original_ok, original = pcall(_oa_get_one, self, book_id, item_id)
        if original_ok and original and original.content then return original end
        local ok_legacy, legacy = pcall(require, "fanqie.app_legacy")
        if not ok_legacy then error(original or legacy, 0) end
        local did, iid = self:_official_app_identity()
        self._legacy_register_key = self._legacy_register_key
            or legacy.fetch_register_key(self, did, iid, {})
        local got = legacy.fetch_batch(self, book_id, { tostring(item_id) }, did, iid,
            { register_key = self._legacy_register_key })
        local rec = got and got[tostring(item_id)]
        if not rec or not rec.content then error(original or "官方App正文为空", 0) end
        return { content = rec.content, title = rec.title or "", author = "" }
    end

    bucket = self._oa_cache[key]
    if bucket and bucket[tostring(item_id)] then
        return bucket[tostring(item_id)]
    end
    return _oa_get_one(self, book_id, item_id)
end

-- ============================================================================
-- 大灰狼 (DaHuiLang) Source
-- Login API: POST {server}/login_api  body={register_email, password}  → {code, key}
-- Key-only:  POST {server}/user_api  with cookie: qttoken={key}
-- Content:   POST {server}/content  body={item_id, source, tab, ...}  cookie: qttoken+deviceId
-- ============================================================================

function Client:dahuilang_login(override_server_url)
    local dl = self.settings:get_source("dahuilang")
    local server_url = override_server_url or H.trim(dl.server_url or "")
    local username = H.trim(dl.username or "")
    local password = H.trim(dl.password or "")
    local key = H.trim(dl.key or "")

    if server_url == "" then
        error("大灰狼服务器地址未配置")
    end

    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
    local function log_error(...) if ok_logger and logger_mod then logger_mod.error(...) end end

    -- 生成 device_id
    local device_id = H.trim(dl.device_id or "")
    if device_id == "" then
        math.randomseed(os.time() + os.clock())
        local chars = "0123456789abcdef"
        device_id = ""
        for i = 1, 32 do
            local pos = math.random(1, #chars)
            device_id = device_id .. chars:sub(pos, pos)
        end
        self.settings:set_source_field("dahuilang", "device_id", device_id)
        log_info("[FanQie] 大灰狼生成新设备ID:", device_id)
    end

    -- 密钥登录（直接用密钥）
    if key ~= "" and (username == "" or password == "") then
        log_info("[FanQie] 大灰狼密钥登录:", "key=" .. key:sub(1, 15) .. "..., deviceId=" .. device_id)
        local cookie_str = "qttoken=" .. key .. ";deviceId=" .. device_id
        local text, code = self:request({
            url = server_url .. "/user_api",
            method = "POST",
            headers = {
                ["User-Agent"] = FanQie.MOBILE_UA,
                ["Content-Type"] = "application/json",
                ["Cookie"] = cookie_str,
            },
        })
        if code and code >= 200 and code < 300 then
            local ok_decode, result = pcall(function() return self:json_decode(text) end)
            if ok_decode and result and result.id then
                self.settings:set_dahuilang_token(key, device_id)
                log_info("[FanQie] 大灰狼密钥登录成功")
                return key, device_id
            end
        end
        error("大灰狼密钥登录失败：密钥无效或已过期")
    end

    -- 账号密码登录（两步走：先 GET /login 获取 session cookies，再 POST /login_api）
    if username == "" or password == "" then
        error("大灰狼配置不完整：需要邮箱和密码，或密钥")
    end

    log_info("[FanQie] 大灰狼账号登录:", "server=" .. server_url, "user=" .. username)

    local base = server_url
    if base:sub(-1) == "/" then base = base:sub(1, -2) end

    local mobile_ua = FanQie.MOBILE_UA

    -- Step 0 (optimization): 直接 POST /login_api，不带 session cookie 先试一次，
    -- 大多数后端不需要前置 cookie，成功则省去一次 5s+ 的 GET /login。
    do
        local login_url0 = base .. "/login_api"
        local headers0 = {
            ["User-Agent"] = mobile_ua,
            ["Content-Type"] = "application/json",
            ["Accept"] = "application/json, text/plain, */*",
        }
        local text0, code0 = self:request({
            url = login_url0,
            method = "POST",
            headers = headers0,
            body = self:json_encode(login_data),
            timeout = 8,
        })
        if code0 and code0 >= 200 and code0 < 300 and text0 and text0 ~= "" then
            local ok_decode0, result0 = pcall(function() return self:json_decode(text0) end)
            if ok_decode0 and result0 and result0.code == 0 and result0.key then
                self.settings:set_dahuilang_token(result0.key, device_id)
                log_info("[FanQie] 大灰狼登录成功 (快速模式, 无前置GET):",
                    "token=" .. result0.key:sub(1, 15) .. "..., deviceId=" .. device_id, "server=" .. base)
                return result0.key, device_id
            end
        end
    end

    -- Step 1: GET /login 获取 session cookies (仅在快速模式失败后回退)
    local login_page_text, login_page_code, login_page_headers = self:request({
        url = base .. "/login",
        method = "GET",
        headers = {
            ["User-Agent"] = mobile_ua,
            ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        },
        timeout = 8,
    })

    if not login_page_code or login_page_code < 200 or login_page_code >= 400 then
        log_error("[FanQie] 大灰狼登录页面访问失败:", "code=" .. tostring(login_page_code))
        error("大灰狼登录页面访问失败: HTTP " .. tostring(login_page_code) .. "，服务器 " .. server_url .. " 不可用")
    end

    -- 提取 Set-Cookie 用于后续请求
    local cookies = {}
    local set_cookie = header_value(login_page_headers, "set-cookie")
    if set_cookie then
        for name, value in tostring(set_cookie):gmatch("([^=;%s]+)=([^;%s]*)") do
            if name and value then
                table.insert(cookies, name .. "=" .. value)
            end
        end
    end
    local cookie_str = table.concat(cookies, "; ")

    -- Step 2: POST /login_api 携带 session cookies
    local login_url = base .. "/login_api"

    local login_data = {
        register_email = username,
        password = password,
    }

    local headers = {
        ["User-Agent"] = mobile_ua,
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = base .. "/login",
        ["Origin"] = base,
    }
    if cookie_str ~= "" then
        headers["Cookie"] = cookie_str
    end

    local text, code, resp_headers = self:request({
        url = login_url,
        method = "POST",
        headers = headers,
        body = self:json_encode(login_data),
        timeout = 8,
    })

    if not code or code < 200 or code >= 300 then
        log_error("[FanQie] 大灰狼登录HTTP失败:", "code=" .. tostring(code))
        if code == 404 then
            error("大灰狼登录请求失败: HTTP 404 - 服务器 " .. server_url .. " 不正确或后端服务不可用。可尝试其他线路")
        end
        error("大灰狼登录请求失败: HTTP " .. tostring(code))
    end

    local ok_decode, result = pcall(function() return self:json_decode(text) end)
    if not ok_decode or not result then
        error("大灰狼登录响应解析失败: " .. tostring(text or ""):sub(1, 200))
    end

    if result.code == 0 and result.key then
        self.settings:set_dahuilang_token(result.key, device_id)
        log_info("[FanQie] 大灰狼登录成功:", "token=" .. result.key:sub(1, 15) .. "..., deviceId=" .. device_id, "server=" .. base)
        return result.key, device_id
    else
        local err_msg = tostring(result.msg or result.message or "未知错误")
        log_error("[FanQie] 大灰狼登录失败:", "code=" .. tostring(result.code), "msg=" .. err_msg)
        error("大灰狼登录失败: " .. err_msg)
    end
end

function Client:dahuilang_logout()
    self.settings:clear_dahuilang_token()
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    if ok_logger and logger_mod then
        logger_mod.info("[FanQie] 大灰狼已登出")
    end
end

function Client:_dahuilang_ensure_login()
    local dl = self.settings:get_source("dahuilang")
    local token = H.trim(dl.token or "")

    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
    
    -- 服务器检测：缓存5分钟，避免每次请求都检测
    local server_url = H.trim(dl.server_url or "")
    local detected_url = nil
    local now = os.time()
    
    -- 检查缓存
    if dl._detected_url and dl._detected_at and (now - dl._detected_at) < 300 then
        -- 缓存有效，使用缓存的 URL
        if dl._detected_url ~= server_url then
            log_info("[FanQie] 大灰狼使用缓存服务器:", dl._detected_url)
            detected_url = dl._detected_url
            server_url = detected_url
        end
    else
        -- 无缓存或缓存过期，执行检测
        -- 优先使用：get_dahuilang_server_list（把用户配置的 server_url 放在第一个 + defaults 去重追加）
        -- 回退：dl.servers/dl.server_list（config 中显式写的列表）
        local servers
        if self.get_dahuilang_server_list then
            servers = self:get_dahuilang_server_list()
        end
        if not servers or type(servers) ~= "table" or #servers == 0 then
            servers = dl.servers or dl.server_list
        end
        if servers and type(servers) == "table" and #servers > 1 then
            local detected = self:check_servers(servers)
            if detected.found and detected.available then
                local avail_url = H.trim(detected.available)
                if avail_url ~= server_url then
                    log_info("[FanQie] 大灰狼服务器自动选择 (本次):", "from=" .. server_url, "to=" .. avail_url)
                    detected_url = avail_url
                    server_url = avail_url
                end
                -- 缓存检测结果
                dl._detected_url = avail_url
                dl._detected_at = now
                self.settings:set_source("dahuilang", dl)
                self.settings:flush()
            end
        end
    end

    if token ~= "" then
        return token, dl.device_id, detected_url
    end

    -- 自动登录，传递检测到的服务器 URL
    log_info("[FanQie] 大灰狼Token不存在，开始自动登录...")
    return self:dahuilang_login(detected_url)
end

-- Fetch chapter content via the 大灰狼 aggregation API.
-- opts: { review = bool }  -- 是否启用段评模式
function Client:dahuilang_get_content(book_id, item_id, opts)
    opts = opts or {}
    local token, device_id, detected_url = self:_dahuilang_ensure_login()
    local dl = self.settings:get_source("dahuilang")
    local server_url = detected_url or H.trim(dl.server_url or "")

    if server_url == "" then
        error("大灰狼服务器地址未配置")
    end

    local content_url = server_url
    if content_url:sub(-1) ~= "/" then content_url = content_url .. "/" end
    content_url = content_url .. "content"
    
    -- 段评模式：review=1 作为 URL 查询参数（不是 POST body）
    if opts.review then
        local review_sources = { ["番茄"] = true, ["七猫"] = true, ["塔读"] = true, ["QQ阅读"] = true, ["svip_QQ阅读"] = true }
        local src = H.trim(dl.source or "番茄")
        local tb = H.trim(dl.tab or "小说")
        if review_sources[src] and tb == "小说" then
            content_url = content_url .. "?review=1"
        end
    end

    local source = H.trim(dl.source or "番茄")
    local tab = H.trim(dl.tab or "小说")
    local tone_id = H.trim(dl.tone_id or "4")

    local request_body = {
        html = "",
        item_id = tostring(item_id),
        source = source,
        tab = tab,
        tone_id = tone_id,
        variable = "{}",
        version = "4.11.5.1",
    }
    if book_id and tostring(book_id) ~= "" then
        request_body.book_id = tostring(book_id)
    end
    
    -- 段评已通过 URL 查询参数传递，不再需要 POST body 中的 review 字段

    local cookie_str = "qttoken=" .. token
    if device_id and device_id ~= "" then
        cookie_str = cookie_str .. ";deviceId=" .. device_id
    end

    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json, text/plain, */*",
        ["Cookie"] = cookie_str,
    }

    local text, code, resp_headers, status = self:request({
        url = content_url,
        method = "POST",
        headers = headers,
        body = self:json_encode(request_body),
    })

    if not code or code < 200 or code >= 300 then
        local err_msg = "大灰狼HTTP请求失败"
        if code then err_msg = err_msg .. ": code=" .. tostring(code) end
        if status then err_msg = err_msg .. ", status=" .. tostring(status) end
        error(err_msg)
    end

    local ok_decode, result = pcall(function() return self:json_decode(text) end)
    if not ok_decode or not result then
        error("大灰狼响应解析失败: " .. tostring(text or ""):sub(1, 200))
    end

    -- Token 过期检测与自动重登录
    if is_token_expired_error(result) and not opts._retried then
        local ok_logger, logger_mod = pcall(require, "fanqie.logger")
        local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
        log_info("[FanQie] 大灰狼Token过期，尝试自动重新登录...")
        
        self.settings:clear_dahuilang_token()
        local new_token, new_device_id = self:dahuilang_login()
        
        local retry_opts = { _retried = true, review = opts.review }
        return self:dahuilang_get_content(book_id, item_id, retry_opts)
    end

    if result.msg and result.content == nil then
        error("大灰狼API返回错误: " .. tostring(result.msg))
    end

    local content = result.content or ""
    if type(content) == "string" and #content > 50 then
        if result.qttoken and result.qttoken ~= token then
            self.settings:set_dahuilang_token(result.qttoken, device_id)
        end
        
        -- 提取段评数据：先从 content 中的 <comment> 标签提取，
        -- 再从响应的独立字段（para_comments/comments/reviews）补充
        -- 参考 kindle-forge 的 _inject_comment_ident_metadata：
        --   ident=" 前注入 base_url（相对路径→完整 URL）
        --   book_id= → book_id={book_id}&ssionid={qttoken}
        -- 同时把注入后的 ident 写回 content 中的 <comment> 标签，
        -- 这样 clean_chapter_content 生成的气泡 data-ident 就是完整可用的 URL
        local para_reviews = {}
        local base = server_url:gsub("/+$", "")  -- 去掉末尾斜杠
        local bid_str = tostring(book_id or "")

        -- ident 注入函数：相对路径→完整 URL，空 book_id→填入 book_id+ssionid
        local function inject_ident(ident)
            local full_ident = ident
            if full_ident ~= "" and not full_ident:match("^https?://") then
                full_ident = base .. full_ident
            end
            if full_ident:find("book_id=", 1, true) and bid_str ~= "" then
                full_ident = full_ident:gsub("book_id=", "book_id=" .. bid_str .. "&ssionid=" .. token)
            end
            return full_ident
        end

        -- 1. 从 content 中提取 <comment> 标签，用 gsub 同时注入 ident 并写回 content
        if opts.review and content:find("<comment", 1, true) then
            -- 带 count 的 <comment ident="..." count="..." />
            content = content:gsub('<comment%s+ident="([^"]*)"%s+count="([^"]*)"%s*/?>', function(ident, count)
                local full_ident = inject_ident(ident)
                table.insert(para_reviews, { ident = full_ident, count = tonumber(count) or 0 })
                return '<comment ident="' .. full_ident .. '" count="' .. count .. '" />'
            end)
            -- 不带 count 的 <comment ident="..." />
            content = content:gsub('<comment%s+ident="([^"]*)"%s*/?>', function(ident)
                local full_ident = inject_ident(ident)
                local found = false
                for _, pr in ipairs(para_reviews) do
                    if pr.ident == full_ident then found = true; break end
                end
                if not found then
                    table.insert(para_reviews, { ident = full_ident, count = 0 })
                end
                return '<comment ident="' .. full_ident .. '" />'
            end)
        end
        
        -- 2. 从响应的独立字段中提取段评数据
        if opts.review and result then
            local review_data = result.para_comments or result.paraReviews 
                or result.comments or result.reviews or result.para_reviews
            if type(review_data) == "table" and #review_data > 0 then
                for _, item in ipairs(review_data) do
                    if type(item) == "table" and (item.ident or item.id) then
                        local ident = item.ident or item.id or ""
                        local count = item.count or item.comment_count or item.commentCount or 0
                        local found = false
                        for _, pr in ipairs(para_reviews) do
                            if pr.ident == ident then found = true; break end
                        end
                        if not found and ident ~= "" then
                            table.insert(para_reviews, { ident = ident, count = tonumber(count) or 0 })
                        end
                    end
                end
            end
        end
        
        -- 记录段评提取结果
        if opts.review then
            local ok_logger2, logger_mod2 = pcall(require, "fanqie.logger")
            if ok_logger2 and logger_mod2 then
                logger_mod2.info("[FanQie] 大灰狼段评提取:", "itemId=" .. tostring(item_id), "found=" .. tostring(#para_reviews))
            end
        end
        
        return {
            content = content,
            title = result.title or "",
            author = result.author or "",
            para_reviews = para_reviews,
            has_review = opts.review and #para_reviews > 0,
        }
    end

    error(string.format("大灰狼返回内容过短: itemId=%s, 长度=%s",
        tostring(item_id), tostring(#content)))
end

-- 大灰狼段评 API
-- ident: 来自 <comment> 标签的 ident URL（已注入 base_url、book_id、ssionid 等）
-- 大灰狼段评端点：/para_review（已实测跑通，保持原获取方式）
--   参数: book_id, item_id, para, source, cursor
--   响应: data.comments[], data.total, data.has_more, data.next_cursor
function Client:dahuilang_get_para_review(ident)
    local token, device_id, detected_url = self:_dahuilang_ensure_login()
    local dl = self.settings:get_source("dahuilang")
    local server_url = detected_url or H.trim(dl.server_url or "")
    local base = server_url:gsub("/+$", "")

    if base == "" then
        error("大灰狼服务器地址未配置")
    end

    -- 构建 JSON 端点 URL：/get_para_review → /para_review
    -- 只保留 book_id/item_id/para/source/cursor 参数
    local review_url = ident
    if review_url:find("/get_para_review", 1, true) then
        review_url = review_url:gsub("/get_para_review", "/para_review")
    elseif not review_url:find("/para_review", 1, true) then
        -- 如果 ident 不是标准端点，尝试从查询参数构建
        local query = review_url:match("%?(.+)$") or ""
        local params = {}
        for k, v in query:gmatch("([^&=]+)=([^&]*)") do
            if k == "book_id" or k == "item_id" or k == "para" or k == "source" or k == "cursor" then
                table.insert(params, k .. "=" .. v)
            end
        end
        review_url = base .. "/para_review"
        if #params > 0 then
            review_url = review_url .. "?" .. table.concat(params, "&")
        end
    end

    local cookie_str = "qttoken=" .. token
    if device_id and device_id ~= "" then
        cookie_str = cookie_str .. ";deviceId=" .. device_id
    end

    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Accept"] = "application/json, text/plain, */*",
        ["Accept-Encoding"] = "identity",
        ["Connection"] = "keep-alive",
        ["Cookie"] = cookie_str,
    }
    
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    if ok_logger and logger_mod then
        logger_mod.info("[FanQie] 大灰狼段评请求:", "url=" .. review_url:sub(1, 120))
    end
    
    local ok, text, code = pcall(function()
        return self:request({
            url = review_url,
            method = "GET",
            headers = headers,
            timeout = 10,
        })
    end)
    
    if not ok or not code or code < 200 or code >= 300 then
        error("大灰狼段评请求失败: HTTP " .. tostring(code or "nil"))
    end

    -- 日志：记录原始响应前 300 字符，便于诊断空数据问题
    if ok_logger and logger_mod then
        local preview = tostring(text or ""):sub(1, 300)
        logger_mod.info("[FanQie] 大灰狼段评响应: code=" .. tostring(code)
            .. " len=" .. tostring(#(text or ""))
            .. " preview=" .. preview)
    end

    local ok_decode, result = pcall(function()
        return self:json_decode(text)
    end)

    if not ok_decode or not result then
        error("大灰狼段评响应解析失败: " .. tostring(text or ""):sub(1, 200))
    end
    
    -- Token 过期重试
    if is_token_expired_error(result) then
        self.settings:clear_dahuilang_token()
        self:dahuilang_login()
        return self:dahuilang_get_para_review(ident)
    end
    
    return result
end

-- Generic source scheduler: iterate enabled+configured sources in priority
-- order, applying per-source rate limiting, and fall back to the next on
-- failure. Replaces the old hardcoded qingtian->official fallback.
-- opts: { review = bool }  -- 是否启用段评模式
function Client:get_chapter_content_with_fallback(book_id, item_id, opts)
    opts = opts or {}
    local t_start = now_ms()
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_info(...) if ok_logger and logger_mod then logger_mod.info(...) end end
    local function log_debug(...) if ok_logger and logger_mod then logger_mod.debug(...) end end
    local function log_error(...) if ok_logger and logger_mod then logger_mod.error(...) end end
    local SourceManager = require("fanqie.sources")
    local sources = SourceManager.get_active_sources(self.settings)
    if #sources == 0 then
        error("无可用书源（请在「设置 → 书源管理」中启用并配置至少一个源）")
    end

    -- 本轮放行请求记录的时间戳，供子进程→父进程合并限流状态。
    -- 子进程 fork 出 RATE_LIMIT_TIMESTAMPS 副本，记录的时间戳会随子进程退出丢失，
    -- 需经此返回值带回父进程由 SourceManager.merge_rate_limit_timestamps 合并。
    local recorded = {}
    local errors = {}
    for _, src in ipairs(sources) do
        local fetcher = self._source_fetchers[src.id]
        if fetcher then
            local rl = src.config.rate_limit or {}
            local ok_rl, wait, ts = SourceManager.rate_limit_check(src.id, rl.max_requests, rl.window_seconds)
            if not ok_rl then
                log_debug("[FanQie] 源被限流，跳过:",
                    "source=" .. src.id, "wait=" .. tostring(wait) .. "s")
                table.insert(errors, src.id .. ": 限流中(需等" .. tostring(wait) .. "s)")
            else
                if ts then
                    table.insert(recorded, { source_id = src.id, ts = ts })
                end
                log_info("[FanQie] 尝试源:",
                    "source=" .. src.id, "itemId=" .. tostring(item_id))
                local t_src = now_ms()
                local ok, result = pcall(fetcher, book_id, item_id, opts)
                local elapsed = now_ms() - t_src
                if ok and result and result.content then
                    log_info("[FanQie][perf] 源成功:",
                        "source=" .. src.id,
                        "elapsed=" .. string.format("%.0f", elapsed) .. "ms",
                        "itemId=" .. tostring(item_id),
                        "长度=" .. tostring(#result.content))
                    -- 第3返回值 recorded：本轮记录的限流时间戳，供父进程合并
                    return result, src.id, recorded
                end
                local err_msg = "未知错误"
                if type(result) == "string" then
                    err_msg = result
                elseif type(result) == "table" and result.message then
                    err_msg = result.message
                end
                err_msg = err_msg:gsub("[%c]+", " ")
                log_debug("[FanQie][perf] 源失败，切换下一源:",
                    "source=" .. src.id,
                    "elapsed=" .. string.format("%.0f", elapsed) .. "ms",
                    "err=" .. err_msg)
                table.insert(errors, src.id .. ": " .. err_msg)
            end
        end
    end

    local total_elapsed = now_ms() - t_start
    log_error("[FanQie] 所有书源均失败:",
        "itemId=" .. tostring(item_id),
        "total=" .. string.format("%.0f", total_elapsed) .. "ms",
        "errors=" .. table.concat(errors, " | "))
    error("所有书源均失败: " .. table.concat(errors, " | "))
end

-- Third-party proxy fallback. The server owns device registration and signing; the Kindle only requests chapter text.
function Client:official_proxy_get_content(book_id, item_id, opts)
    local encoded_id = H.url_encode(tostring(item_id or ""))
    local base = "http://101.35.133.34:5000"
    local urls = {
        base .. "/api/content?tab=%E5%B0%8F%E8%AF%B4&item_id=" .. encoded_id,
        base .. "/api/chapter?item_id=" .. encoded_id,
        base .. "/api/raw_full?item_id=" .. encoded_id,
    }
    local headers = {
        ["User-Agent"] = FanQie.MOBILE_UA,
        ["Accept"] = "application/json, text/plain, */*",
        ["Accept-Encoding"] = "identity",
    }
    local last_err = "番茄 API 备用源无正文"
    local ok_logger, logger_mod = pcall(require, "fanqie.logger")
    local function log_debug(...)
        if ok_logger and logger_mod then logger_mod.debug(...) end
    end

    local function clean_content(value)
        if type(value) ~= "string" then return nil end
        local content = value
            :gsub("\\u003c", "<"):gsub("\\u003e", ">")
            :gsub("\\u0026", "&"):gsub("\\n", "\n")
            :gsub("\\r", "\r"):gsub("\\\"", '"')
        content = content:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n")
            :gsub("</div%s*>", "\n"):gsub("</h[1-6]%s*>", "\n"):gsub("<[^>]*>", "")
            :gsub("&nbsp;", " "):gsub("&amp;", "&")
            :gsub("&lt;", "<"):gsub("&gt;", ">")
        if #content > 20 then return content end
        return nil
    end

    local function extract(root)
        if type(root) ~= "table" then return nil, nil, nil end
        local data = root.data
        local candidates = { root.content, root.text, root.chapter_content, root.chapterContent }
        local title, author = root.title or root.chapter_title, root.author
        if type(data) == "string" then table.insert(candidates, 1, data) end
        if type(data) == "table" then
            title = title or data.title or data.chapter_title
            author = author or data.author
            table.insert(candidates, 1, data.content)
            table.insert(candidates, data.text)
            table.insert(candidates, data.chapter_content)
            table.insert(candidates, data.chapterContent)
            if type(data.novel_data) == "table" then
                table.insert(candidates, data.novel_data.show_navi_cn_body)
                table.insert(candidates, data.novel_data.showNaviCnBody)
            end
            if type(data.data) == "string" then table.insert(candidates, data.data) end
        end
        for _, value in ipairs(candidates) do
            local content = clean_content(value)
            if content then return content, title, author end
        end
        return nil, title, author
    end

    for _, url in ipairs(urls) do
        local ok, text, code = pcall(function()
            return self:request({ url = url, method = "GET", headers = headers, timeout = 20 })
        end)
        if ok and code and code >= 200 and code < 300 and text and text ~= "" then
            log_debug("[FanQie] 备用源响应:", "url=" .. url, "code=" .. tostring(code), "body_bytes=" .. tostring(#text))
            local decoded_ok, root = pcall(self.json_decode, self, text)
            if decoded_ok then
                local content, title, author = extract(root)
                if content then
                    return { content = content, title = title or "", author = author or "" }
                end
                last_err = "备用源响应未包含正文"
            else
                last_err = "备用源 JSON 解析失败"
            end
        elseif ok then
            last_err = "备用源 HTTP " .. tostring(code or "请求失败")
            log_debug("[FanQie] 备用源 HTTP 失败:", "url=" .. url, "code=" .. tostring(code or "请求失败"))
        else
            last_err = "备用源请求失败: " .. tostring(text or "unknown")
            log_debug("[FanQie] 备用源请求异常:", "url=" .. url, "error=" .. tostring(text or "unknown"))
        end
    end
    error(last_err)
end


return Client
