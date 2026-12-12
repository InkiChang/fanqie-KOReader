local LOG_MODULE = "[FanQie]"

local function safe_require(module_name, required)
    local ok, result = pcall(require, module_name)
    if not ok then
        if required then
            print(LOG_MODULE, "fatal: failed to load required module:", module_name, "-", result)
            return nil, false
        else
            print(LOG_MODULE, "warning: failed to load optional module:", module_name, "-", result)
            return nil, true
        end
    end
    return result, true
end

local WidgetContainer, ok = safe_require("ui/widget/container/widgetcontainer", true)
if not ok then return end

local lfs = safe_require("libs/libkoreader-lfs")

local Dispatcher = safe_require("dispatcher")

local UIManager = safe_require("ui/uimanager")

local InfoMessage = safe_require("ui/widget/infomessage")

local ConfirmBox = safe_require("ui/widget/confirmbox")

local InputDialog = safe_require("ui/widget/inputdialog")

local MultiInputDialog = safe_require("ui/widget/multiinputdialog")

local DataStorage = safe_require("datastorage")

local Menu = safe_require("ui/widget/menu")

local TextViewer = safe_require("ui/widget/textviewer")

local PathChooser = safe_require("ui/widget/pathchooser")

local Event = safe_require("ui/event")

local GestureRange = safe_require("ui/gesturerange")

local logger = safe_require("logger")

local ok_gettext, gettext = pcall(require, "gettext")
local _ = ok_gettext and gettext or function(text) return text end

local T_util = safe_require("ffi/util")
local T = T_util and T_util.template or nil

local util = safe_require("util")

-- Local libs
local Settings = safe_require("fanqie.settings")

local Client = safe_require("fanqie.client")

local Progress = safe_require("fanqie.progress")

local H = safe_require("fanqie.helper")

local Content = safe_require("fanqie.content")

local DownloadProgress = safe_require("fanqie.download_progress")

local FanQie = safe_require("fanqie.fanqie")

local Log = safe_require("fanqie.logger")

local Patches = safe_require("patches.core")

local Bookshelf = safe_require("fanqie.bookshelf")
local ReaderNavigation = safe_require("fanqie.reader_navigation")

-- 插件元信息（版本号、关于文案）：集中管理，避免多处维护不同步
local Info = safe_require("fanqie.info")

-- 异步子进程模块：把进度上传 / 预下载等阻塞网络操作移出 UI 线程，消除卡顿。
local Async = safe_require("fanqie.async")

local unpack_args = unpack or table.unpack

local function log_error(err)
    local text = tostring(err):gsub("[%c]+", " ")
    if #text > 500 then
        return text:sub(1, 500) .. "..."
    end
    return text
end

local function is_auth_error(err)
    return type(err) == "table" and err.auth_expired == true
end

local function display_error(err)
    if is_auth_error(err) then
        return _("登录已过期，请更新 Cookie\n\n请编辑 config.lua 文件，填入最新的 Cookie 值后重新启动插件。")
    end
    local text = tostring(err)
    text = text:match("^[^\r\n]+") or text
    if #text > 300 then
        return text:sub(1, 300) .. "..."
    end
    return text
end

-- Shared state across FileManager and ReaderUI instances
-- (KOReader creates separate WidgetContainer instances for each)
local ok_state, _state = pcall(require, "fanqie.state")
-- fallback_settings_ref 用于在 fallback _state 中也能持久化段评开关
local fallback_settings_ref = nil
if not ok_state then
    _state = {
        current_book = nil,
        current_chapters = nil,
        current_chapter_index = nil,
        current_document_path = nil,
        current_document_binding = nil,
        cached_directory = nil,
        enable_review = false,
        current_para_reviews = {},
        current_para_index = 0,
    }
    function _state.isReviewEnabled() return _state.enable_review == true end
    function _state.setReviewEnabled(v)
        _state.enable_review = v == true
        if fallback_settings_ref then
            pcall(function() fallback_settings_ref:setParaReviewEnabled(_state.enable_review) end)
        end
    end
    function _state.loadReviewState(settings)
        if not settings then return end
        fallback_settings_ref = settings
        local ok_val, val = pcall(function() return settings:getParaReviewEnabled() end)
        if ok_val and val == true then _state.enable_review = true end
    end
    function _state.getCurrentParaReviews() return _state.current_para_reviews or {} end
    function _state.setCurrentParaReviews(r) _state.current_para_reviews = r or {} end
    function _state.setCurrentParaIndex(i) _state.current_para_index = i or 0 end
    function _state.getCurrentParaIndex() return _state.current_para_index or 0 end
    function _state.clearParaReviews() _state.current_para_reviews = {}; _state.current_para_index = 0 end
    _state.chapter_navigating = false
    function _state.setChapterNavigating(v) _state.chapter_navigating = v == true end
    function _state.isChapterNavigating() return _state.chapter_navigating == true end
end

local function getCurrentChapterIndex()
    return _state.current_chapter_index or 0
end

local function beginReaderNavigationTask(plugin, kind)
    local task = { owner = plugin, kind = kind }
    rawset(plugin, "_reader_navigation_task", task)
    return task
end

local function readerNavigationTaskIsCurrent(plugin, task)
    return task and rawget(plugin, "_reader_navigation_task") == task
end

local function finishReaderNavigationTask(plugin, task, opts)
    if not readerNavigationTaskIsCurrent(plugin, task) then return false end
    rawset(plugin, "_reader_navigation_task", nil)
    opts = opts or {}
    if opts.clear_start then _state.start_of_chapter_triggered = false end
    if opts.clear_end then _state.end_of_book_jumping = false end
    if opts.clear_navigating then _state.setChapterNavigating(false) end
    return true
end

local function beginChapterDownloadTask(plugin, reader_task, end_of_book)
    local task = {
        owner = plugin,
        reader_task = reader_task,
        end_of_book = end_of_book == true,
    }
    _state.chapter_download_task = task
    _state.is_downloading = true
    return task
end

local function chapterDownloadTaskIsCurrent(plugin, task)
    return task and task.owner == plugin
        and _state.chapter_download_task == task
end

local function finishChapterDownloadTask(plugin, task)
    if not chapterDownloadTaskIsCurrent(plugin, task) then return false end
    _state.chapter_download_task = nil
    _state.is_downloading = false
    if task.end_of_book then _state.end_of_book_jumping = false end
    return true
end

local function cancelReaderNavigationTask(plugin)
    local task = rawget(plugin, "_reader_navigation_task")
    if not task then return false end
    if task.download then
        finishChapterDownloadTask(plugin, task.download)
    end
    rawset(plugin, "_reader_navigation_task", nil)
    if task.kind == "previous" then
        _state.start_of_chapter_triggered = false
    elseif task.kind == "end" then
        _state.end_of_book_jumping = false
    end
    _state.setChapterNavigating(false)
    plugin:closeBusy(task)
    return true
end

local function retireObsoleteReaderNavigation()
    local download_task = _state.chapter_download_task
    local reader_task = download_task and download_task.reader_task
    if not reader_task then return false end

    local handle = reader_task.handle
    if handle and not handle._cancelled and Async and Async.cancel then
        Async.cancel(handle)
        return true
    end

    -- Synchronous fallback/non-Async handles still own the shared lock even
    -- without a cancellable child process. Release exactly that task.
    local owner = reader_task.owner
    if download_task then finishChapterDownloadTask(owner, download_task) end
    finishReaderNavigationTask(owner, reader_task, {
        clear_start = true,
        clear_end = true,
        clear_navigating = true,
    })
    if owner and owner.closeBusy then owner:closeBusy(reader_task) end
    return true
end

local function getCachedChapters(self, book)
    if not book then
        return {}
    end
    if not book.cached_chapters then
        book.cached_chapters = Content.load_cache_index(self.settings, book.book_id) or {}
    end
    return book.cached_chapters
end

local function isSingleDocumentMode()
    -- 当前始终逐章打开 HTML，保留该钩子以兼容旧调用点。
    return false
end

local FanQiePlugin = WidgetContainer:extend{
    name = "fanqie",
    is_doc_only = false,
    fullname = "FanQie",
    version = Info and Info.version or "0.0.1",
}

-- Check if the active ReaderUI document is the fanqie chapter we opened.
-- Prevents event handlers (onEndOfBook, onCloseDocument, etc.) from
-- firing on unrelated documents the user may open afterwards.
function FanQiePlugin:isCurrentDocFanqie()
    if not (self.ui and self.ui.document) then return false end
    local doc_path = self.ui.document.file or self.ui.document.path
    if not doc_path then return false end
    return doc_path:lower():find('/fanqie/', 1, true) ~= nil
end

function FanQiePlugin:init()
    self.settings = Settings:new()
    Log.init(self.settings)
    self.client = Client:new(self.settings)
    self._exiting = false
    self._pre_download_generation = 0
    self._progress_lookup_generation = 0
    self._progress_lookup_handle = nil
    self._progress_lookup_request = nil
    if Async and Async.install_quit_cleanup then
        Async.install_quit_cleanup(UIManager)
    end
    self.patches_ok = Patches.verifyPatched()
    -- 尽早安装补丁（含 ReaderLink 段评链接拦截），确保已打开的书也能立即生效
    if not self.patches_ok then
        Patches.install()
        self.patches_ok = Patches.verifyPatched()
    end
    -- 加载持久化的段评开关（必须在加载 config 之前，让 config 不覆盖用户选择）
    if _state.loadReviewState then
        _state.loadReviewState(self.settings)
    end
    self:onDispatcherRegisterActions()
    self:loadConfigFile(true)
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    Log.info("plugin initialized:", "version=", self.version)
end

function FanQiePlugin:displayError(err)
    return display_error(err)
end

if Bookshelf then
    for k, v in pairs(Bookshelf) do
        FanQiePlugin[k] = v
    end
end

if ReaderNavigation then
    for k, v in pairs(ReaderNavigation) do
        FanQiePlugin[k] = v
    end
end

function FanQiePlugin:logInitError(step, err)
    local err_msg = log_error(err)
    if logger and logger.err then
        logger.err(LOG_MODULE, step .. ":", err_msg)
    end
    if Log and Log.error then
        Log.error(step .. ":", err_msg)
    end
    local file = io.open("/mnt/us/koreader/fanqie_init_error.log", "a")
    if file then
        file:write("[" .. os.date("%Y-%m-%d %H:%M:%S") .. "] " .. step .. ": " .. err_msg .. "\n")
        file:close()
    end
end

function FanQiePlugin:ensurePatchesInstalled()
    local Patches = require("patches.core")
    if not Patches.verifyPatched("ReaderToc") then
        Patches.install()
    end
end



function FanQiePlugin:onDispatcherRegisterActions()
    Dispatcher:registerAction("show_fanqie_bookshelf", {
        category = "none",
        event = "ShowFanQieBookshelf",
        title = _("番茄书架"),
        filemanager = true,
    })
    Dispatcher:registerAction("return_fanqie_toc", {
        category = "none",
        event = "ShowFanQieToc",
        title = _("返回番茄目录"),
        reader = true,
    })
end

function FanQiePlugin:safeCallback(label, callback)
    local self_ref = self
    return function(...)
        local args = { ... }
        local ok, err = xpcall(function()
            return callback(unpack_args(args))
        end, debug.traceback)
        if not ok then
            self_ref:closeBusy()
            if logger and logger.err then logger.err(LOG_MODULE, "action failed:", label, log_error(err)) end
            self_ref:showInfo(T(_("%1 failed:\n%2"), label, display_error(err)))
        end
    end
end

function FanQiePlugin:addToMainMenu(menu_items)
    if self.ui.document and _state.current_book and self:isCurrentDocFanqie() then
        menu_items.fanqie = {
            text = _("番茄小说"),
            sorting_hint = "tools",
            sub_item_table_func = function()
                return {
                    {
                        text = _("书架"),
                        callback = self:safeCallback(_("书架"), function()
                            self:showBookshelf()
                        end),
                    },
                    {
                        text = _("目录"),
                        callback = self:safeCallback(_("目录"), function()
                            self.ui:handleEvent(Event:new("ShowFanQieToc"))
                        end),
                    },
                    {
                        text = _("下载"),
                        callback = self:safeCallback(_("下载"), function()
                            local book = _state.current_book
                            if not book then self:showInfo(_("无书籍信息")); return end
                            local chapters = _state.current_chapters
                            if not chapters or #chapters == 0 then
                                -- 子进程获取目录，UI 线程保持响应
                                local busy_task = {
                                    owner = self,
                                    kind = "reader_download_catalog",
                                }
                                self:showBusy(_("正在获取目录..."), busy_task)
                                local client = self.client
                                local book_id = book.book_id
                                Async.run(function()
                                    local b = { book_id = book_id }
                                    return Content.fetch_catalog(client, b)
                                end, function(ok_cat, result, err)
                                    self:closeBusy(busy_task)
                                    if not ok_cat or type(result) ~= "table" or #result == 0 then
                                        self:showInfo(_("获取目录失败"))
                                        return
                                    end
                                    _state.current_chapters = result
                                    local Download = require("fanqie.download")
                                    Download.showOptionsDialog(self, book, result,
                                        { current_index = _state.current_chapter_index })
                                end, {
                                    owner = self,
                                    kind = "reader_download_catalog",
                                    on_cancel = function() self:closeBusy(busy_task) end,
                                    poll_interval = 0.3,
                                    timeout = 60,
                                })
                                return
                            end
                            local Download = require("fanqie.download")
                            Download.showOptionsDialog(self, book, chapters,
                                { current_index = _state.current_chapter_index })
                        end),
                    },
                    {
                        text = _("设置"),
                        sub_item_table_func = function()
                            return self:getSettingsMenuItems()
                        end,
                    },
                    {
                        text = _("缓存管理"),
                        sub_item_table_func = function()
                            return self:getCacheMenuItems()
                        end,
                    },
                    {
                        text = _("重新获取本章节"),
                        callback = self:safeCallback(_("重新获取本章节"), function()
                            self:reloadCurrentChapter()
                        end),
                    },
                    {
                        text = _("关于"),
                        callback = self:safeCallback(_("关于"), function()
                            self:showInfo(T(Info and Info.about_template or _("番茄小说插件 v%1"), self.version, self.settings:get_download_dir()))
                        end),
                    },
                }
            end,
        }
    else
        menu_items.fanqie = {
            text = _("番茄小说"),
            sorting_hint = "tools",
            sub_item_table_func = function()
                return self:getMainMenuItems()
            end,
        }
    end
end

-- ===========================================================================
-- 段评
-- ===========================================================================
-- 段评开关已移至「设置」页面（getSettingsMenuItems 中的"段评显示"），
-- 阅读时点击「重新获取本章节」会根据开关状态决定是否带段评获取正文。

-- 显示段评列表对话框
function FanQiePlugin:showParaReviewList()
    local reviews = _state.getCurrentParaReviews()
    if #reviews == 0 then
        self:showInfo(_("当前章节暂无段评数据"))
        return
    end
    
    -- 构建段评列表项
    local items = {}
    for i, pr in ipairs(reviews) do
        table.insert(items, {
            text = string.format("%d. %d条评论", i, pr.count or 0),
            callback = function()
                self:showParaReviewDetail(i)
            end,
        })
    end
    
    local menu = Menu:new{
        title = _("段评列表"),
        item_table = items,
        items_per_page = 20,
        is_borderless = true,
        is_popout = false,
        close_callback = function()
            _state.active_menu = nil
        end,
    }
    _state.active_menu = menu
    UIManager:show(menu)
end

-- 显示单段段评详情（从API获取评论数据）
function FanQiePlugin:showParaReviewDetail(index)
    -- App-source records may carry a real paragraph index.
    local reviews = _state.getCurrentParaReviews()
    local pr = reviews[index]
    if not pr or not pr.ident then
        -- 官方移动端源的情况：正文里**没有内嵌 <comment> 标签**，所以条目里没有 `ident`
        -- （`ident` 是老的 Web 源正文里带的东西）。直接按**段落号**去段评接口取，
        -- 不再依赖任何中间传递 —— 之前弹窗一直报"段评数据无效"就是卡在这个 `ident` 上。
        -- content.lua 把段评数据写在 **fanqie.state 模块**里，而 main.lua 的 `_state`
        -- 是另一个表 —— 这里显式去模块取，免得又出现"数据明明有却读不到"。
        do
            local ok_s, state_mod = pcall(require, "fanqie.state")
            if ok_s and state_mod and state_mod.getCurrentParaReviews then
                local m = state_mod.getCurrentParaReviews() or {}
                pr = pr or m[index]
            end
        end
        local book_id = _state.current_book and _state.current_book.book_id or ""
        if self.client and self.client.official_app_get_comment_list and book_id ~= "" then
            -- 该段的 comment_id 引用：优先用生成正文时带回来的；没有就**再问一次接口**，
            -- 这次带上 `para_index`（路由 `/chapters/{id}/paragraphs/{para}/reviews`）——
            -- 只有带 para_index 时，`infos` 里才会给出**这一段**的 comment_id。
            local ids = (type(pr) == "table" and pr.ids) or nil
            if (not ids or #ids == 0) and type(pr) == "table" and pr.item_id
                and self.client.official_app_get_ideas then
                local oki, idea = pcall(self.client.official_app_get_ideas, self.client,
                    book_id, tostring(pr.item_id), nil, tonumber(pr.paragraph_index or pr.para_index or index))
                local para_index = tonumber(pr.paragraph_index or pr.para_index or index) or index
                if oki and type(idea) == "table" and idea[para_index] and idea[para_index].ids then
                    ids = idea[para_index].ids
                    if Log then Log.info("[段评] 按段落补取 id 数:", tostring(#(ids or {}))) end
                elseif Log then
                    Log.warn("[段评] 按段落补取 id 失败:", tostring(idea))
                end
            end
            -- ★ 正确形态：`graph_id/group_id` 要用**章节 item_id**（不是 book_id），
            -- 并用章节真实 `item_version`（来自移动端目录）——见 TASK-段评接口.md 第十二节。
            local item_id = (type(pr) == "table" and tostring(pr.item_id or "")) or ""
            local ok, list = pcall(self.client.official_app_get_comment_list,
                self.client, book_id, item_id, tonumber(pr.paragraph_index or pr.para_index or index) or index, 20, ids)
            if ok and type(list) == "table" and #list > 0 then
                local lines = {}
                for i, c in ipairs(list) do
                    lines[#lines + 1] = string.format("%d. %s\n—— %s（%d 赞）",
                        i, tostring(c.content or ""), tostring(c.user ~= "" and c.user or "匿名"),
                        tonumber(c.digg) or 0)
                end
                self:showInfo(table.concat(lines, "\n\n"))
                return
            end
            if Log then Log.warn("[段评] 按段落取正文失败:", tostring(list)) end
        end
        self:showInfo(_("段评数据无效"))
        return
    end

    -- `ident` belongs to removed Web/大灰狼/晴天 sources.  Old cached
    -- records must never be routed through those endpoints again.
    if pr.item_id and self.client and self.client.official_app_get_comment_list then
        local book_id = _state.current_book and _state.current_book.book_id or ""
        local para_index = tonumber(pr.paragraph_index or pr.para_index or index) or index
        local ok, list = pcall(self.client.official_app_get_comment_list, self.client,
            book_id, tostring(pr.item_id), para_index, 20, pr.ids)
        if ok and type(list) == "table" and #list > 0 then
            local lines = {}
            for i, c in ipairs(list) do
                lines[#lines + 1] = string.format("%d. %s\n—— %s（%d 赞）",
                    i, tostring(c.content or ""), tostring(c.user ~= "" and c.user or "匿名"),
                    tonumber(c.digg) or 0)
            end
            self:showInfo(table.concat(lines, "\n\n"))
        else
            self:showInfo(_("官方段评暂时获取失败，请重新获取本章节后再试"))
        end
        return
    end

    self:showInfo(_("该章节使用了旧版段评缓存，请重新获取本章节"))
end

-- 显示段评详情弹窗（纯 UI 渲染，不做网络请求）
function FanQiePlugin:_displayParaReviewDetail(index, total_reviews, ok, result, err)
    local self = self
    -- 章节切换中：异步段评获取完成时可能已进入新章节，丢弃过期的段评弹窗
    if _state.isChapterNavigating() then
        if Log then Log.debug("[段评] _displayParaReviewDetail: 章节切换中，丢弃段评弹窗") end
        self:closeBusy()
        return
    end
    if not ok then
        if Log then Log.error("[段评] 获取失败:", tostring(err or result)) end
        self:closeBusy()
        self:showInfo(_("段评获取失败: ") .. tostring(err or result))
        return
    end

    -- 日志：记录 API 返回的原始结构，便于诊断
    if Log then
        local result_type = type(result)
        local comments_count = 0
        local total_val = 0
        if result_type == "table" then
            -- 新格式: result.data.data_list[]
            local dl = result.data and result.data.data_list
            if type(dl) == "table" then
                comments_count = #dl
                total_val = (result.data.common_list_info and result.data.common_list_info.total) or 0
            else
                -- 旧格式兼容: result.data.comments[]
                local c = result.comments
                if not c and type(result.data) == "table" then
                    c = result.data.comments or result.data
                end
                if type(c) == "table" then comments_count = #c end
                total_val = result.total
                    or (result.data and result.data.total) or 0
            end
        end
        Log.info("[段评] API返回: type=" .. result_type
            .. " comments=" .. comments_count
            .. " total=" .. tostring(total_val))
    end

    -- 解析评论列表（支持新格式 data_list 和旧格式 comments）
    local comments = nil
    local total = 0

    if type(result) == "table" and type(result.data) == "table" then
        -- 新格式: /api/fanqie/comment/paragraph/list
        -- data.data_list[].comment.{common,stat}
        -- data.common_list_info.{total,has_more,cursor}
        local data_list = result.data.data_list
        if type(data_list) == "table" and #data_list > 0 then
            comments = {}
            total = (result.data.common_list_info and result.data.common_list_info.total) or #data_list
            for _, item in ipairs(data_list) do
                local c = item.comment or item
                local common = c.common or {}
                local content = common.content or {}
                local user_info = common.user_info or {}
                local base_info = user_info.base_info or user_info
                local stat = c.stat or {}

                table.insert(comments, {
                    username = base_info.user_name or common.user_name or "匿名",
                    text = content.text or common.text or "",
                    like_count = stat.digg_count or 0,
                    reply_count = stat.reply_count or 0,
                    create_time = common.create_timestamp or common.create_time,
                    para_src = (c.expand and c.expand.para_src_content) or "",
                })
            end
        else
            -- 旧格式兼容: data.comments[]
            local c = result.data.comments
            if type(c) == "table" then
                comments = c
                total = result.data.total or #c
            end
        end
    elseif type(result) == "table" then
        -- 旧格式兼容: result.comments[]
        comments = result.comments
        total = result.total or 0
    end

    if type(comments) ~= "table" then comments = {} end
    if total == 0 then total = #comments end

    self:closeBusy()

    if #comments > 0 then
        local text_parts = {}
        for i, comment in ipairs(comments) do
            local username = tostring(comment.username or comment.user_name
                or (comment.user and comment.user.user_name)
                or (comment.user and comment.user.nick_name)
                or comment.nick_name or comment.nickname or "匿名")
            local content_text = tostring(comment.text or comment.content or "")
            local like_count = tonumber(comment.like_count or comment.likeCount or comment.digg_count) or 0
            local reply_count = tonumber(comment.reply_count or comment.replyCount) or 0
            local raw_time = comment.create_time or comment.create_at or comment.time or comment.create_timestamp
            local time_str = ""
            if type(raw_time) == "number" then
                -- create_timestamp 是秒级时间戳
                time_str = os.date("%Y-%m-%d %H:%M", raw_time)
            elseif raw_time then
                time_str = tostring(raw_time)
            end

            local header = string.format("%d. %s (赞%d 回复%d)", i, username, like_count, reply_count)
            if time_str ~= "" then
                header = header .. "  " .. time_str
            end
            table.insert(text_parts, header .. "\n" .. content_text)
        end

        local review_text = table.concat(text_parts, "\n\n")

        local buttons_table = {}
        local nav_row = {}
        if index > 1 then
            table.insert(nav_row, {
                text = _("上一段"),
                callback = function()
                    UIManager:close(self._para_viewer)
                    self:showParaReviewDetail(index - 1)
                end,
            })
        end
        if index < total_reviews then
            table.insert(nav_row, {
                text = _("下一段"),
                callback = function()
                    UIManager:close(self._para_viewer)
                    self:showParaReviewDetail(index + 1)
                end,
            })
        end
        if #nav_row > 0 then
            table.insert(buttons_table, nav_row)
        end
        table.insert(buttons_table, {
            {
                text = _("关闭"),
                callback = function()
                    UIManager:close(self._para_viewer)
                end,
            },
        })

        self._para_viewer = TextViewer:new{
            title = T(_("段评 %1/%2 (共%3条)"), tostring(index),
                tostring(total_reviews), tostring(total)),
            text = review_text,
            text_type = "book_info",
            justified = false,
            buttons_table = buttons_table,
        }
        UIManager:show(self._para_viewer)
    else
        self:showInfo(T(_("本条段评共 %1 条评论，暂无显示数据"), tostring(total)))
    end
end

-- 段评异步获取已迁移至 showParaReviewDetail / _displayParaReviewDetail


-- ============================================================================
-- 段评链接拦截
-- ============================================================================
-- KOReader 的 ReaderLink:showLinkBox() 在检测到 <a> 链接点击时，直接调用
-- self:onGotoLink()（方法调用，非事件广播），因此插件自身的 onGotoLink 永远
-- 收不到。ReaderLink:onGotoLink 不认识 fanqie-para: 协议，会报"无效或外部链接"。
--
-- 解决方案：通过 patches/core.lua 猴补丁 ReaderLink.onGotoLink，在原函数之前
-- 检查 fanqie-para: 前缀，匹配则派发 FanQieParaReview 事件给本插件。
function FanQiePlugin:onFanQieParaReview(idx)
    if not self:isCurrentDocFanqie() then return end
    if not idx then return end
    -- 章节切换中（onEndOfBook→navigateToChapter）：忽略段评请求，防止弹窗闪现
    if _state.isChapterNavigating() then
        if Log then Log.debug("[段评] onFanQieParaReview: 章节切换中，跳过 idx=" .. tostring(idx)) end
        return true
    end
    if Log then Log.info("[段评] onFanQieParaReview: idx=" .. tostring(idx)) end
    self:showParaReviewDetail(idx)
    return true
end

function FanQiePlugin:getMainMenuItems()
    local items = {
        {
            text = _("书架"),
            callback = self:safeCallback(_("书架"), function()
                self:showBookshelf()
            end),
        },
        {
            text = _("下载管理"),
            callback = self:safeCallback(_("下载管理"), function()
                self:showDownloadManager()
            end),
        },
        {
            text = _("设置"),
            sub_item_table_func = function()
                return self:getSettingsMenuItems()
            end,
        },
        {
            text = _("缓存管理"),
            sub_item_table_func = function()
                return self:getCacheMenuItems()
            end,
        },
    }
    
    -- Add "Reload current chapter" option only when reading a fanqie chapter
    if self:isCurrentDocFanqie() and _state.current_chapter_index and _state.current_chapter_index > 0 then
        table.insert(items, {
            text = _("重新获取本章节"),
            separator = true,
            callback = self:safeCallback(_("重新获取本章节"), function()
                self:reloadCurrentChapter()
            end),
        })
    end
    
    table.insert(items, {
        text = _("关于"),
        callback = self:safeCallback(_("关于"), function()
            UIManager:show(InfoMessage:new{
                text = T(Info and Info.about_template or _("番茄小说插件 v%1"), self.version, self.settings:get_download_dir()),
            })
        end),
    })
    
    return items
end

-- ===========================================================================
-- Settings menu
-- ===========================================================================

function FanQiePlugin:getSettingsMenuItems()
    return {
        {
            text = _("缓存目录"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showDownloadDirPicker(touchmenu_instance)
            end,
        },
        {
            text_func = function()
                local cache = self.settings:get("cache")
                local count = cache.pre_download_chapters or 3
                return T(_("预下载章节数: %1"), tostring(count))
            end,
            keep_menu_open = true,
            sub_item_table = {
                { text = "1",  keep_menu_open = true, callback = function() self:setPreDownloadCount(1) end,
                    checked_func = function() local c = self.settings:get("cache"); return (c and c.pre_download_chapters or 3) == 1 end },
                { text = "3",  keep_menu_open = true, callback = function() self:setPreDownloadCount(3) end,
                    checked_func = function() local c = self.settings:get("cache"); return (c and c.pre_download_chapters or 3) == 3 end },
                { text = "5",  keep_menu_open = true, callback = function() self:setPreDownloadCount(5) end,
                    checked_func = function() local c = self.settings:get("cache"); return (c and c.pre_download_chapters or 3) == 5 end },
                { text = "10", keep_menu_open = true, callback = function() self:setPreDownloadCount(10) end,
                    checked_func = function() local c = self.settings:get("cache"); return (c and c.pre_download_chapters or 3) == 10 end },
            },
        },
        
        {
            text = _("下载图片"),
            checked_func = function()
                local cache = self.settings:get("cache")
                return cache.download_book_images ~= false
            end,
            keep_menu_open = true,
            callback = function()
                local cache = self.settings:get("cache")
                cache.download_book_images = not (cache.download_book_images ~= false)
                self.settings:set("cache", cache)
                self.settings:flush()
            end,
        },
        {
            text = _("段评显示"),
            checked_func = function()
                return _state.isReviewEnabled()
            end,
            keep_menu_open = true,
            callback = function()
                _state.setReviewEnabled(not _state.isReviewEnabled())
            end,
        },
        {
            text = _("上传阅读进度"),
            checked_func = function()
                return self.settings:is_upload_enabled()
            end,
            keep_menu_open = true,
            callback = function()
                self.settings:set_upload_enabled(
                    not self.settings:is_upload_enabled())
                self:showInfo(_("设置已保存。重新打开书籍后生效，正在发送的请求可能已提交。"))
            end,
        },
        {
            text = _("读取进度同步"),
            checked_func = function()
                local sync = self.settings:get("sync", {})
                return sync.pull_on_open ~= false
            end,
            keep_menu_open = true,
            callback = function()
                local sync = self.settings:get("sync", {})
                self.settings:set_sync_field("pull_on_open",
                    not (sync.pull_on_open ~= false))
            end,
        },
        {
            text = _("重新加载配置文件"),
            keep_menu_open = true,
            callback = function()
                self:loadConfigFile(false, true)
            end,
        },
        {
            text = _("扫码登录"),
            keep_menu_open = false,
            callback = function()
                local QRLogin = require("fanqie.qrlogin")
                local qr = QRLogin:new(self.client, self.settings, self)
                qr:start()
            end,
        },
        {
            text = _("退出登录"),
            enabled_func = function()
                return self.settings:is_cookie_configured()
            end,
            keep_menu_open = true,
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("确定退出登录？将清除已保存的 Cookie。"),
                    ok_text = _("退出登录"),
                    ok_callback = function()
                        self.settings:set("cookies", {})
                        self.settings:flush()
                        self:showInfo(_("已退出登录"))
                    end,
                })
            end,
        },
        {
            text = _("书源管理"),
            sub_item_table_func = function()
                return self:getSourceMenuItems()
            end,
        },
        {
            text = _("调试日志"),
            sub_item_table_func = function()
                return self:getLogMenuItems()
            end,
        },
    }
end

-- ===========================================================================
-- Book source management
-- ===========================================================================

function FanQiePlugin:getSourceMenuItems()
    local SourceManager = require("fanqie.sources")
    local ordered = SourceManager.get_all_sources(self.settings)
    local items = {}
    for _i, src in ipairs(ordered) do
        local cfg = src.config
        local meta = src.meta
        local is_dev = meta.in_development == true
        local is_enabled = cfg.enabled ~= false
        local is_configured = SourceManager.is_configured(src.id, cfg, self.settings)
        local name = meta.name
        if is_dev then name = name .. _(" (开发中)") end
        if not is_configured and not is_dev then name = name .. _(" (未配置)") end
        local display_name = name
        table.insert(items, {
            text_func = function()
                local c = self.settings:get_source(src.id)
                local prefix = (c.enabled ~= false) and "●" or "○"
                return string.format("%s %s", prefix, display_name)
            end,
            enabled_func = function() return not is_dev end,
            keep_menu_open = true,
            sub_item_table_func = function()
                return self:getSourceDetailMenuItems(src.id)
            end,
        })
    end
    return items
end

function FanQiePlugin:getSourceDetailMenuItems(source_id)
    local SourceManager = require("fanqie.sources")
    local meta = SourceManager.REGISTRY[source_id]
    local items = {}

    -- Enable / disable toggle (dev sources lock this)
    if not meta.in_development then
        table.insert(items, {
            text_func = function()
                local c = self.settings:get_source(source_id)
                return c.enabled ~= false and _("禁用此源") or _("启用此源")
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local c = self.settings:get_source(source_id)
                self.settings:set_source_field(source_id, "enabled", c.enabled == false)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        })
    end

    -- Qingtian-specific: server / account / password + auto-login + login status
    if source_id == "qingtian" then
        table.insert(items, {
            text = _("服务器/账号设置"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showQingtianConfigDialog(touchmenu_instance)
            end,
        })
        table.insert(items, {
            text = _("检测可用线路"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showServerDetectionDialog("qingtian", touchmenu_instance)
            end,
        })
        table.insert(items, {
            text_func = function()
                local c = self.settings:get_source(source_id)
                return c.auto_login ~= false and _("自动登录: 开") or _("自动登录: 关")
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local c = self.settings:get_source(source_id)
                self.settings:set_source_field(source_id, "auto_login", c.auto_login == false)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        })
        table.insert(items, {
            text_func = function()
                local c = self.settings:get_source(source_id)
                local token = c.token or ""
                if token ~= "" then
                    return _("已登录 (点击退出)")
                else
                    return _("未登录")
                end
            end,
            enabled_func = function()
                local c = self.settings:get_source(source_id)
                return (c.token or "") ~= ""
            end,
            keep_menu_open = true,
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("确定退出晴天登录？\n将清除已保存的 token 和设备ID。"),
                    ok_text = _("退出登录"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        self.settings:clear_qingtian_token()
                        local SM = require("fanqie.sources")
                        SM.rate_limit_reset("qingtian")
                        UIManager:show(InfoMessage:new{
                            text = _("已退出晴天登录"), timeout = 2,
                        })
                    end,
                })
            end,
        })
    end

    -- DahuiLang-specific: config + login + logout
    if source_id == "dahuilang" then
        table.insert(items, {
            text = _("服务器/账号设置"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showDahuilangConfigDialog(touchmenu_instance)
            end,
        })
        table.insert(items, {
            text = _("检测可用线路"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showServerDetectionDialog("dahuilang", touchmenu_instance)
            end,
        })
        table.insert(items, {
            text_func = function()
                local c = self.settings:get_source(source_id)
                local token = c.token or ""
                if token ~= "" then
                    return _("已登录 (点击退出)")
                else
                    return _("未登录 (点击立即登录)")
                end
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local c = self.settings:get_source(source_id)
                local token = c.token or ""
                if token ~= "" then
                    -- 退出登录
                    UIManager:show(ConfirmBox:new{
                        text = _("确定退出大灰狼登录？\n将清除已保存的 token 和设备ID。"),
                        ok_text = _("退出登录"),
                        cancel_text = _("取消"),
                        ok_callback = function()
                            self.settings:clear_dahuilang_token()
                            local SM = require("fanqie.sources")
                            SM.rate_limit_reset("dahuilang")
                            UIManager:show(InfoMessage:new{
                                text = _("已退出大灰狼登录"), timeout = 2,
                            })
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end,
                    })
                else
                    -- 立即登录（子进程执行 HTTP 登录，不阻塞 UI 线程）
                    if Client then
                        local busy_task = {
                            owner = self,
                            kind = "dahuilang_login",
                        }
                        self:showBusy(_("正在登录..."), busy_task)
                        local settings = self.settings
                        Async.run(function()
                            local c = Client:new(settings)
                            c:dahuilang_login()
                            return true
                        end, function(ok_login, _result, err)
                            self:closeBusy(busy_task)
                            if ok_login then
                                UIManager:show(InfoMessage:new{
                                    text = _("大灰狼登录成功！"), timeout = 2,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = _("登录失败: ") .. tostring(err), timeout = 3,
                                })
                            end
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end, {
                            owner = self,
                            kind = "dahuilang_login",
                            on_cancel = function() self:closeBusy(busy_task) end,
                            delay = 0.1,
                            poll_interval = 0.2,
                            timeout = 30,
                        })
                    end
                end
            end,
        })
    end

    -- Rate limit setting (all sources)
    -- separator=true：在该项下方画横线，把"上移/下移"整组与上方配置项视觉分隔
    table.insert(items, {
        text_func = function()
            local c = self.settings:get_source(source_id)
            local rl = c.rate_limit or {}
            local mr = rl.max_requests or 0
            local ws = (rl.window_seconds or 0) > 0 and rl.window_seconds or 30
            if mr == 0 then
                return _("限流: 无限制")
            end
            return string.format(_("限流: %d次 / %ds"), mr, ws)
        end,
        separator = true,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            self:showSourceRateLimitDialog(source_id, touchmenu_instance)
        end,
    })

    -- Move up / down
    -- 修复返回书源列表顺序不刷新的 bug：KOReader TouchMenu 返回父页时默认用栈中缓存的
    -- 旧 item_table，不会重新调用 sub_item_table_func。这里给父页（书源列表）挂
    -- needs_refresh + refresh_func，再 backToUpperMenu 返回时即触发重建，立即看到新顺序。
    local function move_and_refresh(direction)
        return function(touchmenu_instance)
            self.settings:move_source(source_id, direction)
            if touchmenu_instance and touchmenu_instance.item_table_stack then
                local parent = touchmenu_instance.item_table_stack[#touchmenu_instance.item_table_stack]
                if parent then
                    parent.needs_refresh = true
                    parent.refresh_func = function()
                        return self:getSourceMenuItems()
                    end
                end
            end
            -- 返回书源列表，触发 needs_refresh → refresh_func 重建列表（新顺序立即生效）
            if touchmenu_instance and touchmenu_instance.backToUpperMenu then
                touchmenu_instance:backToUpperMenu()
            end
        end
    end

    table.insert(items, {
        text = _("上移"),
        separator = true,
        keep_menu_open = true,
        callback = move_and_refresh(-1),
    })
    table.insert(items, {
        text = _("下移"),
        keep_menu_open = true,
        callback = move_and_refresh(1),
    })

    return items
end

function FanQiePlugin:showQingtianConfigDialog(touchmenu_instance)
    if not MultiInputDialog then
        self:showInfo(_("系统不支持多输入对话框"))
        return
    end
    local cfg = self.settings:get_source("qingtian")
    local dialog
    dialog = MultiInputDialog:new{
        title = _("晴天聚合设置"),
        fields = {
            {
                description = _("服务器地址"),
                text = cfg.server_url or "",
                hint = "https://v1.gyks.cf/",
            },
            {
                description = _("账号（邮箱）"),
                text = cfg.username or "",
                hint = _("邮箱"),
            },
            {
                description = _("密码"),
                text = cfg.password or "",
                hint = _("密码"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        UIManager:close(dialog)
                        local server = H.trim(fields[1] or "")
                        local user = H.trim(fields[2] or "")
                        local pass = (fields[3] or "")
                        if server == "" then
                            self:showInfo(_("服务器地址不能为空"))
                            return
                        end
                        local new_cfg = self.settings:get_source("qingtian")
                        new_cfg.server_url = server
                        new_cfg.username = user
                        new_cfg.password = pass
                        -- 清除服务器检测缓存
                        new_cfg._detected_url = nil
                        new_cfg._detected_at = nil
                        -- Server/account changed -> clear token to force re-login
                        if new_cfg.token and new_cfg.token ~= "" then
                            new_cfg.token = ""
                            new_cfg.device_id = ""
                            local SM = require("fanqie.sources")
                            SM.rate_limit_reset("qingtian")
                        end
                        self.settings:set_source("qingtian", new_cfg)
                        if touchmenu_instance then
                            touchmenu_instance:updateItems()
                        end
                        UIManager:show(InfoMessage:new{
                            text = _("已保存，下次获取时自动登录"), timeout = 2,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function FanQiePlugin:showDahuilangConfigDialog(touchmenu_instance)
    if not MultiInputDialog then
        self:showInfo(_("系统不支持多输入对话框"))
        return
    end
    local cfg = self.settings:get_source("dahuilang")
    local dialog
    dialog = MultiInputDialog:new{
        title = _("大灰狼聚合设置"),
        fields = {
            {
                description = _("服务器地址"),
                text = cfg.server_url or "",
                hint = "https://legado.gyks.cf/",
            },
            {
                description = _("邮箱"),
                text = cfg.username or "",
                hint = _("账号密码登录（与密钥二选一）"),
            },
            {
                description = _("密码"),
                text = cfg.password or "",
                hint = _("密码"),
            },
            {
                description = _("密钥 (可选)"),
                text = cfg.key or "",
                hint = _("密钥登录（优先于账号密码）"),
            },
            {
                description = _("原始书源"),
                text = cfg.source or "番茄",
                hint = _("番茄/七猫/塔读等"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存并登录"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        UIManager:close(dialog)
                        local server = H.trim(fields[1] or "")
                        local user = H.trim(fields[2] or "")
                        local pass = H.trim(fields[3] or "")
                        local key = H.trim(fields[4] or "")
                        local source = H.trim(fields[5] or "")

                        if server == "" then
                            self:showInfo(_("服务器地址不能为空"))
                            return
                        end

                        local new_cfg = self.settings:get_source("dahuilang")
                        local need_relogin = false

                        new_cfg.server_url = server
                        new_cfg.username = user
                        new_cfg.password = pass
                        new_cfg.key = key
                        new_cfg.source = source ~= "" and source or "番茄"
                        -- 清除服务器检测缓存
                        new_cfg._detected_url = nil
                        new_cfg._detected_at = nil

                        -- If login credentials changed, force re-login
                        if new_cfg.token and new_cfg.token ~= "" then
                            local old_token = new_cfg.token
                            -- Check if credentials changed
                            if user ~= (cfg.username or "") or pass ~= (cfg.password or "") or key ~= (cfg.key or "") or server ~= (cfg.server_url or "") then
                                new_cfg.token = ""
                                new_cfg.device_id = ""
                                need_relogin = true
                            end
                        end

                        self.settings:set_source("dahuilang", new_cfg)
                        local SM = require("fanqie.sources")
                        SM.rate_limit_reset("dahuilang")
                        if touchmenu_instance then
                            touchmenu_instance:updateItems()
                        end

                        if need_relogin or new_cfg.token == "" then
                            -- 立即登录（子进程执行 HTTP 登录，不阻塞 UI 线程）
                            if Client then
                                local busy_task = {
                                    owner = self,
                                    kind = "dahuilang_login",
                                }
                                self:showBusy(_("正在登录..."), busy_task)
                                local settings = self.settings
                                Async.run(function()
                                    local c = Client:new(settings)
                                    c:dahuilang_login()
                                    return true
                                end, function(ok_login, _result, err)
                                    self:closeBusy(busy_task)
                                    if ok_login then
                                        UIManager:show(InfoMessage:new{
                                            text = _("大灰狼登录成功！"), timeout = 2,
                                        })
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = _("登录失败: ") .. tostring(err), timeout = 3,
                                        })
                                    end
                                    if touchmenu_instance then touchmenu_instance:updateItems() end
                                end, {
                                    owner = self,
                                    kind = "dahuilang_login",
                                    on_cancel = function() self:closeBusy(busy_task) end,
                                    delay = 0.1,
                                    poll_interval = 0.2,
                                    timeout = 30,
                                })
                            end
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("大灰狼配置已保存"), timeout = 2,
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function FanQiePlugin:showSourceRateLimitDialog(source_id, touchmenu_instance)
    if not InputDialog then
        self:showInfo(_("系统不支持输入对话框"))
        return
    end
    local cfg = self.settings:get_source(source_id)
    local rl = cfg.rate_limit or { max_requests = 0, window_seconds = 0 }
    local dialog
    dialog = InputDialog:new{
        title = _("限流设置"),
        input = tostring(rl.max_requests or 0),
        input_type = "number",
        description = _("格式: 最大请求数 / 时间窗口(秒)，0=无限制\n示例: 5/30 表示 30秒内最多5次"),
        buttons = {
            {
                {
                    text = _("取消"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存"),
                    is_enter_default = true,
                    callback = function()
                        local input = dialog:getInputText() or ""
                        UIManager:close(dialog)
                        local mr_str, win_str = input:match("^(%d+)%s*/%s*(%d+)$")
                        if not mr_str then
                            mr_str = input:match("^(%d+)$")
                            win_str = tostring(rl.window_seconds or 30)
                        end
                        if not mr_str then
                            self:showInfo(_("格式错误"))
                            return
                        end
                        local mr = tonumber(mr_str) or 0
                        local win = (tonumber(win_str) or 30)
                        if win <= 0 then win = 30 end
                        if mr < 0 then
                            self:showInfo(_("数值不能为负"))
                            return
                        end
                        local new_cfg = self.settings:get_source(source_id)
                        new_cfg.rate_limit = { max_requests = mr, window_seconds = win }
                        self.settings:set_source(source_id, new_cfg)
                        -- Reset this source's rate-limit state so the new config
                        -- takes effect immediately (old timestamps cleared).
                        local SM = require("fanqie.sources")
                        SM.rate_limit_reset(source_id)
                        if touchmenu_instance then
                            touchmenu_instance:updateItems()
                        end
                        UIManager:show(InfoMessage:new{
                            text = _("限流设置已保存"), timeout = 2,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function FanQiePlugin:showServerDetectionDialog(source_id, touchmenu_instance)
    local cfg = self.settings:get_source(source_id)
    local servers = cfg.servers or {}
    local source_name = source_id == "dahuilang" and _("大灰狼") or _("晴天")
    
    if #servers == 0 then
        self:showInfo(source_name .. _("服务器列表为空，请先在配置中添加服务器地址"))
        return
    end

    -- 持久 busy：检测期间 UI 保持响应（之前 InfoMessage timeout=1 会消失且 scheduleIn 仍阻塞 UI 线程）
    local busy_task = {
        owner = self,
        kind = "source_detection",
    }
    self:showBusy(source_name .. _("正在检测服务器..."), busy_task)

    -- 检测放到子进程：每条线路最多 10s 超时，N 条线路顺序探测原本会阻塞 UI 线程 N×10s
    local client = self.client
    local servers_copy = servers  -- 闭包捕获，子进程 fork 继承
    Async.run(function()
        local results = {}
        local available_count = 0
        for _, url in ipairs(servers_copy) do
            local ok, available, code = pcall(function()
                return client:check_single_server(url)
            end)
            if ok and available then
                table.insert(results, { url = url, available = true, code = code })
                available_count = available_count + 1
            else
                table.insert(results, { url = url, available = false, code = code or 0 })
            end
        end
        return { results = results, available_count = available_count, total = #servers_copy }
    end, function(ok, result, err)
        self:closeBusy(busy_task)
        if not ok or type(result) ~= "table" then
            self:showError(T(_("检测失败:\n%1"), display_error(err or result)))
            return
        end

        local results = result.results or {}
        local available_count = result.available_count or 0
        local total = result.total or #servers

        -- Build result text
        local result_lines = {}
        table.insert(result_lines, string.format(_("检测完成: %d/%d 可用"), available_count, total))
        table.insert(result_lines, "")

        for i, r in ipairs(results) do
            local status = r.available and "✓" or "✗"
            local short_url = r.url:gsub("^https?://", "")
            table.insert(result_lines, string.format("%s %s [%s]", status, short_url, r.available and _("可用") or _("不可用")))
        end

        local result_text = table.concat(result_lines, "\n")

        -- Show results with selection
        local MultiInputDialog = require("ui/widget/multiinputdialog")
        if not MultiInputDialog then
            -- Simple info dialog
            self:showInfo(result_text)
            return
        end

        local dialog
        dialog = MultiInputDialog:new{
            title = source_name .. _("线路检测结果"),
            fields = {
                {
                    description = _("检测结果"),
                    text = result_text,
                    readonly = true,
                    text_type = "multi-line",
                },
                {
                    description = _("选择可用服务器 (输入序号)"),
                    text = available_count > 0 and "1" or "",
                    hint = _("填入要使用的服务器序号 (1, 2, 3...)"),
                },
            },
            buttons = {
                {
                    {
                        text = _("关闭"),
                        callback = function() UIManager:close(dialog) end,
                    },
                    {
                        text = _("使用选中线路"),
                        is_enter_default = true,
                        enabled_func = function() return available_count > 0 end,
                        callback = function()
                            local fields = dialog:getFields()
                            UIManager:close(dialog)
                            local idx = tonumber(H.trim(fields[2] or ""))
                            if idx and idx >= 1 and idx <= #results and results[idx].available then
                                local new_cfg = self.settings:get_source(source_id)
                                new_cfg.server_url = results[idx].url
                                -- Clear token since server changed
                                new_cfg.token = ""
                                new_cfg.device_id = ""
                                -- Clear cached detection
                                new_cfg._detected_url = nil
                                new_cfg._detected_at = nil
                                self.settings:set_source(source_id, new_cfg)
                                self.settings:flush()
                                local SM = require("fanqie.sources")
                                SM.rate_limit_reset(source_id)
                                if touchmenu_instance then
                                    touchmenu_instance:updateItems()
                                end
                                local short = results[idx].url:gsub("^https?://", "")
                                UIManager:show(InfoMessage:new{
                                    text = string.format(_("已切换到: %s"), short),
                                    timeout = 2,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = _("无效的序号或该线路不可用"),
                                    timeout = 2,
                                })
                            end
                        end,
                    },
                },
            },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end, {
        owner = self,
        kind = "source_detection",
        on_cancel = function() self:closeBusy(busy_task) end,
        poll_interval = 0.3,
        timeout = 120,
    })
end

function FanQiePlugin:getLogMenuItems()
    return {
        {
            text_func = function()
                local advanced = self.settings:get("advanced", {})
                return advanced.developer_logs and _("调试日志: 开") or _("调试日志: 关")
            end,
            checked_func = function()
                local advanced = self.settings:get("advanced", {})
                return advanced.developer_logs == true
            end,
            keep_menu_open = true,
            callback = function()
                local advanced = self.settings:get("advanced", {})
                advanced.developer_logs = not (advanced.developer_logs == true)
                self.settings:set("advanced", advanced)
                self.settings:flush()
                if advanced.developer_logs then
                    Log.info("debug logging enabled")
                end
            end,
        },
        {
            text = _("查看日志文件"),
            keep_menu_open = true,
            callback = function()
                local log_path = Log.get_log_file_path()
                if not log_path then
                    self:showInfo(_("日志文件路径未初始化"))
                    return
                end
                if not lfs or not lfs.attributes(log_path, "mode") then
                    self:showInfo(_("日志文件不存在，开启调试日志后操作插件即可生成"))
                    return
                end
                -- Copy log to a temp location for safe viewing
                local tmp_dir = DataStorage:getDataDir() .. "/tmp"
                H.make_dir(tmp_dir)
                local tmp_path = tmp_dir .. "/fanqie_log_viewer.txt"
                local src = io.open(log_path, "r")
                if not src then
                    self:showInfo(_("无法读取日志文件"))
                    return
                end
                local content = src:read("*a")
                src:close()
                if #content > 20000 then
                    content = content:sub(-20000)
                end
                local dst = io.open(tmp_path, "w")
                if not dst then
                    self:showInfo(_("无法写入临时文件"))
                    return
                end
                dst:write(content)
                dst:close()
                -- Open with file manager / text viewer
                local FileManager = safe_require("ui/filemanager")
                if FileManager then
                    local fm = FileManager:new{
                        dimen = Screen:getDeviceScreenSize(),
                        covers_fullscreen = true,
                    }
                    -- Navigate to temp dir and open the file
                    -- Simpler approach: show in text viewer
                    local TextViewer = safe_require("ui/widget/textviewer")
                    if TextViewer then
                        UIManager:show(TextViewer:new{
                            title = _("FanQie 插件日志"),
                            text = content,
                        })
                    else
                        self:showInfo(_("日志已复制到: %1", tmp_path))
                    end
                else
                    self:showInfo(_("日志已复制到: %1", tmp_path))
                end
            end,
        },
        {
            text = _("清除日志"),
            keep_menu_open = true,
            callback = function()
                Log.clear_log()
                self:showInfo(_("日志已清除"))
            end,
        },
        {
            text = _("在文件管理器中查看"),
            keep_menu_open = true,
            callback = function()
                local log_path = Log.get_log_file_path()
                if not log_path then return end
                local dir = log_path:match("^(.*)/[^/]+$") or self.settings:get_download_dir()
                local FileManager = require("apps/filemanager/filemanager")
                local RUI = require("apps/reader/readerui")
                if RUI and RUI.instance then
                    RUI.instance:onClose()
                    UIManager:scheduleIn(0.1, function()
                        FileManager:showFiles(dir)
                    end)
                else
                    FileManager:showFiles(dir)
                end
            end,
        },
    }
end

function FanQiePlugin:setPreDownloadCount(n)
    local cache = self.settings:get("cache")
    cache.pre_download_chapters = n
    self.settings:set("cache", cache)
    self.settings:flush()
end

function FanQiePlugin:showDownloadDirPicker(touchmenu_instance)
    local path_chooser = PathChooser:new{
        select_file = false,
        path = self.settings:get_download_dir(),
        onConfirm = function(path)
            self.settings:set_download_dir(path)
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
            UIManager:show(InfoMessage:new{
                text = T(_("缓存目录已设置为:\n%1"), path),
                timeout = 2,
            })
        end,
    }
    UIManager:show(path_chooser)
end

-- ===========================================================================
-- Config file loading
-- ===========================================================================

function FanQiePlugin:loadConfigFile(silent, force)
    local plugin_path = self:getPluginPath()
    local config_path = plugin_path .. "/config.lua"
    
    local file = io.open(config_path, "r")
    if not file then return end
    file:close()
    
    local ok, config = pcall(dofile, config_path)
    if not ok or type(config) ~= "table" then return end
    
    pcall(function()
        self.settings:apply_config(config, { apply_preferences = true, force = force, override_existing = force })
    end)
    
    if not silent then
        UIManager:show(InfoMessage:new{
            text = _("config.lua loaded."), timeout = 2,
        })
    end
end

function FanQiePlugin:getPluginPath()
    local source = debug.getinfo(1, "S").source or ""
    local path = source:match("^@(.+)$") or source
    return path:match("^(.*)/[^/]+$") or "."
end

-- ===========================================================================
-- Network check
-- ===========================================================================

function FanQiePlugin:checkNetwork()
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        self:showInfo(_("未连接网络，请先开启 WiFi"))
        return false
    end
    return true
end



function FanQiePlugin:showBookList(books)
    -- 先关闭旧的书架菜单，避免后台刷新后两个书架 UI 叠在一起
    if self.book_list_menu then
        self:_cancelCoverLoading()
        UIManager:close(self.book_list_menu)
        self.book_list_menu = nil
    end

    local cover_cache_dir = self.settings:get_download_dir() .. "/covers"
    if H then H.make_dir(cover_cache_dir) end

    for _, book in ipairs(books) do
        if book.cover then
            local cover_filename = string.gsub(book.title, "[/\\:%*%?\"<>|]", "_") .. ".jpg"
            local cover_path = cover_cache_dir .. "/" .. cover_filename
            if H.file_exists(cover_path) then
                book.cover_path = cover_path
            end
        end
    end

    local ShelfView = require("fanqie.shelf_view")
    self.book_list_menu = ShelfView.show{
        title = _("番茄书架"),
        books = books,
        show_covers = true,
        on_select = function(book)
            self:_cancelCoverLoading()  -- 进入书籍时停止封面预下载，释放带宽给章节预下载
            self:showBookDetail(book)
        end,
        on_close = function()
            self:_cancelCoverLoading()
            self.book_list_menu = nil
            _state.active_menu = nil
        end,
        on_refresh = function()
            self:showBookshelf({ force_refresh = true })
        end,
        on_page_changed = function(page, first, last, current)
            self:_onShelfPage(books, current, page, first, last)
        end,
    }
    _state.active_menu = self.book_list_menu

    -- 后台批量预下载所有未缓存的封面（串行，避免阻塞 UI）
    self:_preloadAllCovers(books)
end

function FanQiePlugin:_cancelCoverLoading()
    self._cover_generation = (tonumber(self._cover_generation) or 0) + 1
    self._cover_preload_generation = (tonumber(self._cover_preload_generation) or 0) + 1
end

function FanQiePlugin:_onShelfPage(books, view, page, first, last)
    -- 只取消翻页级的封面下载，不影响 _preloadAllCovers 的全量预下载
    self._cover_generation = (tonumber(self._cover_generation) or 0) + 1
    local generation = self._cover_generation
    self:_cacheShelfPageCovers(books, view, page, first, last, generation, first)
end

function FanQiePlugin:_cacheShelfPageCovers(books, view, page, first, last, generation, index)
    index = index or first
    if generation ~= self._cover_generation or not view or view._miu_closed or tonumber(view.page or 1) ~= tonumber(page) then
        return
    end
    if index > last then return end

    local book = books[index]
    if not book or not book.cover or book.cover == "" then
        UIManager:scheduleIn(0.1, function()
            self:_cacheShelfPageCovers(books, view, page, first, last, generation, index + 1)
        end)
        return
    end

    if book.cover_path then
        UIManager:scheduleIn(0.1, function()
            self:_cacheShelfPageCovers(books, view, page, first, last, generation, index + 1)
        end)
        return
    end

    local cover_cache_dir = self.settings:get_download_dir() .. "/covers"
    if H then H.make_dir(cover_cache_dir) end
    local cover_filename = string.gsub(book.title, "[/\\:%*%?\"<>|]", "_") .. ".jpg"
    local cover_path = cover_cache_dir .. "/" .. cover_filename

    if H.file_exists(cover_path) then
        book.cover_path = cover_path
        local changed = false
        for _, entry in ipairs(view.item_table or {}) do
            if tostring(entry.book_id) == tostring(book.book_id or book.bookId) then
                if entry.cover_path ~= cover_path then
                    entry.cover_path = cover_path
                    changed = true
                end
                break
            end
        end
        if changed then
            view._suppress_page_callback = true
            pcall(view.updateItems, view, nil, true)
            view._suppress_page_callback = false
        end
        UIManager:scheduleIn(0.1, function()
            self:_cacheShelfPageCovers(books, view, page, first, last, generation, index + 1)
        end)
        return
    end

    local ok, _ = pcall(function()
        local data = self.client:get_binary(book.cover)
        local file = io.open(cover_path, "wb")
        if file then
            file:write(data)
            file:close()
            book.cover_path = cover_path
            local changed = false
            for _, entry in ipairs(view.item_table or {}) do
                if tostring(entry.book_id) == tostring(book.book_id or book.bookId) then
                    if entry.cover_path ~= cover_path then
                        entry.cover_path = cover_path
                        changed = true
                    end
                    break
                end
            end
            if changed then
                view._suppress_page_callback = true
                pcall(view.updateItems, view, nil, true)
                view._suppress_page_callback = false
            end
        end
    end)

    UIManager:scheduleIn(0.1, function()
        self:_cacheShelfPageCovers(books, view, page, first, last, generation, index + 1)
    end)
end

-- 后台批量预下载所有未缓存的封面（子进程执行，不阻塞 UI）
-- 使用独立的 _cover_preload_generation，不受翻页取消影响
function FanQiePlugin:_preloadAllCovers(books)
    self._cover_preload_generation = (tonumber(self._cover_preload_generation) or 0) + 1
    local generation = self._cover_preload_generation
    local cover_cache_dir = self.settings:get_download_dir() .. "/covers"
    if H then H.make_dir(cover_cache_dir) end
    local view = self.book_list_menu
    local client = self.client

    -- 更新 UI 中指定 book_id 的封面路径
    local function update_ui_cover(book_id, cover_path)
        if not view or view._miu_closed then return end
        local changed = false
        for _, entry in ipairs(view.item_table or {}) do
            if tostring(entry.book_id) == tostring(book_id) then
                if entry.cover_path ~= cover_path then
                    entry.cover_path = cover_path
                    changed = true
                end
                break
            end
        end
        if changed then
            view._suppress_page_callback = true
            pcall(view.updateItems, view, nil, true)
            view._suppress_page_callback = false
        end
    end

    local function preload_one(idx)
        if generation ~= self._cover_preload_generation then return end
        if not view or view._miu_closed then return end
        if idx > #books then return end

        local book = books[idx]
        if not book or not book.cover or book.cover == "" then
            UIManager:scheduleIn(0.05, function() preload_one(idx + 1) end)
            return
        end

        -- 已有缓存路径，跳过
        if book.cover_path then
            UIManager:scheduleIn(0.05, function() preload_one(idx + 1) end)
            return
        end

        local cover_filename = string.gsub(book.title, "[/\\:%*%?\"<>|]", "_") .. ".jpg"
        local cover_path = cover_cache_dir .. "/" .. cover_filename
        local book_id = book.book_id or book.bookId

        -- 文件已存在，设置路径并更新 UI
        if H.file_exists(cover_path) then
            book.cover_path = cover_path
            update_ui_cover(book_id, cover_path)
            UIManager:scheduleIn(0.05, function() preload_one(idx + 1) end)
            return
        end

        -- 子进程下载封面并写入文件，UI 线程零阻塞
        local url = book.cover
        Async.run(function()
            -- fork 继承 client/settings，子进程内同步下载并写文件
            local data = client:get_binary(url)
            local file = io.open(cover_path, "wb")
            if file then
                file:write(data)
                file:close()
                return { path = cover_path, book_id = tostring(book_id) }
            end
            return nil
        end, function(ok, result, err)
            if generation ~= self._cover_preload_generation then return end
            if ok and result and result.path then
                book.cover_path = result.path
                update_ui_cover(result.book_id, result.path)
            end
            -- 继续下一本（子进程已退出，无残留资源）
            UIManager:scheduleIn(0.05, function() preload_one(idx + 1) end)
        end, { owner = self, poll_interval = 0.125, timeout = 30 })
    end

    -- 延迟启动，给书架 UI 渲染让出时间
    UIManager:scheduleIn(0.5, function() preload_one(1) end)
end

function FanQiePlugin:showBookDetail(book)
    local cached = Content.load_cache_index(self.settings, book.book_id)
    local cache_count = 0
    for _ in pairs(cached) do cache_count = cache_count + 1 end

    local buttons = {
        {
            {
                text = _("开始阅读"),
                callback = function()
                    UIManager:close(_state.detail_dialog)
                    if _state.active_menu then
                        UIManager:close(_state.active_menu)
                        _state.active_menu = nil
                    end
                    self:openBook(book)
                end,
            },
            {
                text = _("章节目录"),
                callback = function()
                    UIManager:close(_state.detail_dialog)
                    if _state.active_menu then
                        UIManager:close(_state.active_menu)
                        _state.active_menu = nil
                    end
                    self:showChapterListing(book)
                end,
            },
        },
        {
            {
            text = _("下载"),
            callback = function()
                UIManager:close(_state.detail_dialog)
                -- 保留 active_menu（书架），后台运行关闭下载进度对话框后可回到书架
                -- 避免 UIManager 无 widget 导致 KOReader 退出
                self:_startBookDownload(book)
            end,
        },
        },
        {
            {
                text = _("清空本书缓存"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = T(_("确定清空《%1》的缓存?\n%2 章节将被删除。"), book.title or "未知", cache_count),
                        ok_text = _("清空"),
                        cancel_text = _("取消"),
                        ok_callback = function()
                            self.settings:clear_book_cache(book.book_id)
                            UIManager:close(_state.detail_dialog)
                            UIManager:show(InfoMessage:new{
                                text = _("缓存已清空"),
                            })
                        end,
                    })
                end,
            },
        },
        {
            {
                text = _("关闭"),
                callback = function()
                    UIManager:close(_state.detail_dialog)
                end,
            },
        },
    }

    local ButtonDialog = require("ui/widget/buttondialog")
    local info_text = string.format("%s\n进度: %d/%d", book.title or "未知", book.read_chapters or 0, book.total_chapters or 0)
    if cache_count > 0 then
        info_text = info_text .. string.format(" [缓存%d章]", cache_count)
    end
    if book.desc and #book.desc > 0 then
        local short_desc = book.desc:sub(1, 200)
        if #book.desc > 200 then short_desc = short_desc .. "..." end
        info_text = info_text .. "\n\n" .. short_desc
    end

    _state.detail_dialog = ButtonDialog:new{
        title = _("书籍详情"),
        title_align = "center",
        info_text = info_text,
        buttons = buttons,
    }
    UIManager:show(_state.detail_dialog)
end

-- 异步获取目录后打开下载对话框
function FanQiePlugin:_startBookDownload(book)
    local self_ref = self
    local book_id = book.book_id
    local Async_mod = Async

    local busy_task = { owner = self, kind = "book_download_catalog" }
    self:showBusy(_("正在获取目录..."), busy_task)

    local function fetch_and_show()
        if Async_mod and Async_mod.run then
            Async_mod.run(function()
                return self_ref:get_chapters(book_id)
            end, function(ok, chapters, err)
                self_ref:closeBusy(busy_task)
                if not ok or type(chapters) ~= "table" then
                    if Log then Log.error("fetch chapters failed:", log_error(err or chapters)) end
                    self_ref:showError(T(_("获取目录失败:\n%1"), display_error(err or chapters)))
                    return
                end
                -- 检查已缓存章节数量
                local cached_map = Content.load_cache_index(self_ref.settings, book_id) or {}
                local cached_count = 0
                for _ in pairs(cached_map) do cached_count = cached_count + 1 end
                require("fanqie.download").showOptionsDialog(self_ref, book, chapters, {
                    cached_count = cached_count,
                })
            end, {
                owner = self,
                kind = "book_download_catalog",
                on_cancel = function() self_ref:closeBusy(busy_task) end,
                poll_interval = 0.3,
                timeout = 60,
            })
        else
            local ok, chapters = pcall(function()
                return self_ref:get_chapters(book_id)
            end)
            self:closeBusy(busy_task)
            if not ok or type(chapters) ~= "table" then
                if Log then Log.error("fetch chapters failed:", log_error(chapters)) end
                self:showError(T(_("获取目录失败:\n%1"), display_error(chapters)))
                return
            end
            local cached_map = Content.load_cache_index(self.settings, book_id) or {}
            local cached_count = 0
            for _ in pairs(cached_map) do cached_count = cached_count + 1 end
            require("fanqie.download").showOptionsDialog(self, book, chapters, {
                cached_count = cached_count,
            })
        end
    end

    -- 有缓存目录时先显示，后台刷新
    local cached_catalog = Content.load_catalog_cache(self.settings, book_id)
    if cached_catalog and #cached_catalog > 0 then
        fetch_and_show()
    else
        fetch_and_show()
    end
end

-- ===========================================================================
-- Chapter listing
-- ===========================================================================

function FanQiePlugin:showChapterListing(book, opts)
    opts = opts or {}
    local Sync = require("fanqie.progress_sync")
    local navigation_generation = self:cancelProgressLookup()
    local force_refresh = opts.force_refresh == true
    -- remember_page: keep the user on the same page after a refresh
    local remember_page = opts.remember_page

    -- 构建并显示目录菜单（缓存命中与异步获取共用）
    local function display_chapters(chapters)
        if not chapters or #chapters == 0 then
            self:showInfo(_("未获取到章节"))
            return
        end

        _state.current_book = book
        _state.current_chapters = chapters

        -- 刷新内存缓存：预下载可能已更新文件但内存缓存未同步，
        -- 强制重新从文件加载确保目录对号准确
        _state.invalidateChapterIndexCache(book.book_id)
        local cached = Content.load_cache_index(self.settings, book.book_id)
        local current_idx = getCurrentChapterIndex()

        -- current_chapter_index 已在切章时正确更新，优先使用。
        -- 仅当 current_chapter_index 无效（首次打开/未设置）时，
        -- 才用 book.item_id（书架记录的上次阅读章节）回退定位。
        if (not current_idx or current_idx <= 0) and book.item_id then
            for i, chapter in ipairs(chapters) do
                if tostring(chapter.itemId) == tostring(book.item_id) then
                    current_idx = i
                    break
                end
            end
        end

        local items = {}
        local cached_map = {}
        if cached then
            for item_id, _ in pairs(cached) do
                cached_map[item_id] = true
            end
        end

        for i, chapter in ipairs(chapters) do
            local title = chapter.title or ("Chapter " .. tostring(i))
            local prefix = ""
            if i == current_idx then
                prefix = "▶ "
            elseif cached_map[tostring(chapter.itemId)] then
                prefix = "✓ "
            end
            table.insert(items, {
                text = prefix .. title,
                callback = function()
                    -- 先关闭目录菜单，避免切章时菜单闪现
                    if _state.active_menu then
                        UIManager:close(_state.active_menu)
                        _state.active_menu = nil
                    end
                    self:openChapter(book, chapters, i)
                end,
            })
        end

        local items_per_page = 12
        local initial_page = remember_page or 1

        if not remember_page and current_idx > 0 then
            items.current = current_idx
            initial_page = math.ceil(current_idx / items_per_page)
        end

        local plugin = self
        local chapter_menu = Menu:new{
            title = string.format("%s - 目录", book.title or book.book_id),
            item_table = items,
            items_per_page = items_per_page,
            is_borderless = true,
            is_popout = false,
            title_bar_left_icon = "appbar.menu",
            close_callback = function()
                if _state.active_menu == chapter_menu then
                    _state.active_menu = nil
                end
            end,
        }

        -- Wire up the title-bar left icon to open a small action menu.
        -- This icon is visible on every page of the chapter list, so the user
        -- can refresh from wherever they currently are.
        chapter_menu.onLeftButtonTap = function()
            local current_page = chapter_menu.page or 1
            local ButtonDialog = require("ui/widget/buttondialog")
            local action_dialog
            action_dialog = ButtonDialog:new{
                title = _("目录操作"),
                title_align = "center",
                buttons = {
                    {{
                        text = _("刷新目录"),
                        callback = function()
                            UIManager:close(action_dialog)
                            UIManager:close(chapter_menu)
                            _state.active_menu = nil
                            -- Re-open and stay on the same page after refresh
                            plugin:showChapterListing(book, {
                                force_refresh = true,
                                remember_page = current_page,
                            })
                        end,
                    }},
                    {{
                        text = _("关闭"),
                        callback = function()
                            UIManager:close(action_dialog)
                        end,
                    }},
                },
            }
            UIManager:show(action_dialog)
        end

        if initial_page > 1 then
            chapter_menu:onGotoPage(initial_page)
        end

        _state.active_menu = chapter_menu
        UIManager:show(chapter_menu)

        if force_refresh and not opts.silent then
            self:showInfo(_("目录已刷新"))
        end
    end

    -- Try persistent catalog cache first (so we don't hit the network every time)
    local chapters = nil
    if not force_refresh then
        chapters = Content.load_catalog_cache(self.settings, book.book_id)
        if chapters and #chapters > 0 then
            Log.debug("showChapterListing: using cached catalog, count =", #chapters)
        else
            chapters = nil
        end
    end

    -- 缓存命中：直接显示，不走网络
    if chapters and #chapters > 0 then
        display_chapters(chapters)
        return
    end

    -- 无缓存或强制刷新：子进程获取目录，UI 线程保持响应（不再卡顿）
    if not self:checkNetwork() then
        -- force_refresh 无网时回退到旧缓存
        if force_refresh then
            local cached = Content.load_catalog_cache(self.settings, book.book_id)
            if cached and #cached > 0 then
                display_chapters(cached)
                self:showInfo(_("无网络，显示缓存目录"))
                return
            end
        end
        return
    end
    local busy_task = { owner = self, kind = "chapter_listing" }
    self:showBusy(_("正在获取目录..."), busy_task)
    local client = self.client
    local settings = self.settings
    local book_id = book.book_id
    Async.run(function()
        -- 子进程内执行 HTTP 目录获取
        local b = { book_id = book_id }
        return Content.fetch_catalog(client, b)
    end, function(ok, result, err)
        self:closeBusy(busy_task)
        if self._exiting
            or not Sync.navigation_is_current(navigation_generation) then
            return
        end
        if not ok or type(result) ~= "table" then
            -- 获取失败：回退到旧缓存，不删除任何数据
            if force_refresh then
                local cached = Content.load_catalog_cache(settings, book.book_id)
                if cached and #cached > 0 then
                    display_chapters(cached)
                    self:showInfo(_("刷新失败，显示缓存目录"))
                    return
                end
            end
            self:showError(T(_("获取目录失败:\n%1"), display_error(err or result)))
            return
        end
        local fetched = result
        if #fetched == 0 then
            -- 空结果可能是 cookie 过期，回退到旧缓存
            if force_refresh then
                local cached = Content.load_catalog_cache(settings, book.book_id)
                if cached and #cached > 0 then
                    display_chapters(cached)
                    self:showInfo(_("获取数据为空，显示缓存目录"))
                    return
                end
            end
            self:showInfo(_("未获取到章节"))
            return
        end

        -- 获取成功：覆盖旧缓存
        Content.save_catalog_cache(settings, book_id, fetched)
        -- 同时更新内存缓存
        _state.setDirectoryCache(book_id, fetched)

        display_chapters(fetched)
    end, {
        owner = self,
        kind = "chapter_listing",
        on_cancel = function() self:closeBusy(busy_task) end,
        poll_interval = 0.3,
        timeout = 60,
    })
end

function FanQiePlugin:showJumpToChapter(book, chapters)
    local InputDialog = require("ui/widget/inputdialog")
    local total = #chapters

    local dialog
    dialog = InputDialog:new{
        title = _("跳转到章节"),
        input = tostring(getCurrentChapterIndex() > 0 and getCurrentChapterIndex() or 1),
        input_hint = string.format("(1-%d)", total),
        buttons = {
            {
                {
                    text = _("取消"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("跳转"),
                    is_enter_default = true,
                    callback = function()
                        local input = dialog:getInputText()
                        local idx = tonumber(input)
                        if idx and idx >= 1 and idx <= total then
                            UIManager:close(dialog)
                            self:openChapter(book, chapters, math.floor(idx))
                        else
                            UIManager:show(InfoMessage:new{
                                text = T(_("请输入 1 到 %1 之间的数字"), total),
                                timeout = 2,
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function FanQiePlugin:get_chapters(book_id)
    local book = { book_id = book_id }
    return Content.fetch_catalog(self.client, book)
end

-- ===========================================================================
-- Chapter reading & auto-jump next chapter
-- ===========================================================================

function FanQiePlugin:navigateToChapter(book, chapters, chapter_index, opts)
    opts = opts or {}
    local Sync = require("fanqie.progress_sync")
    local chapter = chapters[chapter_index]
    if not chapter then
        self:showInfo(_("章节不存在"))
        return false
    end

    -- 标记章节切换中：防止段评异步回调在切章后弹窗闪现
    _state.setChapterNavigating(true)

    if _state.is_downloading then
        -- 正在下载其它章节：给用户明确提示，而不是静默失败
        _state.setChapterNavigating(false)
        self:showInfo(_("正在下载中，请稍候再试"))
        return false
    end

    -- Only an accepted navigation supersedes lookup work. A rejected re-entry
    -- must leave the running download's generation and lock intact.
    local navigation_generation = self:cancelProgressLookup()
    _state.current_book = book
    _state.current_chapters = chapters

    -- 从全局状态获取段评开关，传递 review=true 给内容获取
    -- skip_cache_index=true：子进程不写共享索引，由父进程统一持久化
    local review_enabled = _state.isReviewEnabled()
    local fetch_opts = { skip_cache_index = true }
    if review_enabled then fetch_opts.review = true end

    local item_id = tostring(chapter.itemId)
    local cached_chapters = getCachedChapters(self, book)
    local existing_path = cached_chapters[item_id]

    -- 已缓存正文直接使用：段评数据缺失不触发重下（有些章节本就无段评）。
    -- 想要段评的用户可通过「重新获取本章节」手动重下（按当前段评开关决定是否带段评）。

    -- If not found in cache index, try to find file directly from filesystem
    if not existing_path or not H.file_exists(existing_path) then
        local found_path = Content.find_chapter_file(self.settings, book.book_id, item_id)
        if found_path then
            -- Update cache index with found file
            cached_chapters[item_id] = found_path
            Content.save_cache_index(self.settings, book.book_id, cached_chapters)
            existing_path = found_path
            if Log then Log.info("found cached chapter in filesystem:", item_id) end
        end
    end

    -- ── 单文档模式：整本书已经是**一个文档**（EPUB），"翻章"就等于在这本里继续往下翻页 ──
    -- 关键：**绝不能再打开 `chapter_*.html`**。一旦新开文档，KOReader 就会把它当成另一本书，
    -- 用户设置的字体/行距/边距全部回到默认（这正是最初那个痛点的根因），
    -- 也会在缓存里多出一份 `.sdr`（实测确认：每章一份）。
    -- pcall 兜底：万一 onNextPage 不可用，就照旧走下面的逐章逻辑，不会更差。
    if isSingleDocumentMode() and self.ui and self.ui.onNextPage then
        local function cur_page()
            local okp, p = pcall(function() return self.ui:getCurrentPage() end)
            if okp then return p end
            return nil
        end
        local before = cur_page()
        pcall(function() self.ui:onNextPage() end)
        local after = cur_page()
        _state.current_chapter_index = chapter_index
        _state.setChapterNavigating(false)

        if before == nil or after == nil or after ~= before then
            return true                      -- 正常翻页（或拿不到页码，就按翻页处理）
        end

        -- 页码没动 = 已经在这一本 EPUB 的最后一页 → **追加下一批章节并在同一路径上重建**，
        -- 然后再打开同一份 EPUB（路径不变 → 阅读位置/书签/字体设置全部保留）。
        if Log then Log.info("EPUB 已到末尾，追加下一批章节:", chapter_index) end
        pcall(function()
            local want = math.min(#chapters, chapter_index + 5)
            for i = chapter_index + 1, want do
                local ch = chapters[i]
                if type(ch) == "table" then
                    pcall(Content.fetch_chapter_html, self.client, self.settings, book, ch,
                        { skip_cache_index = true })
                end
            end
            local path, err = BookEpub.ensure_epub(self.settings.cache_dir, book, chapters,
                getCachedChapters(self, book),
                { settings = self.settings, backoff = self.epub_backoff or BookEpub.new_backoff() })
            if path then
                if Log then Log.info("EPUB 追加后重建完成:", path) end
                self:showReaderUI(path, chapters[chapter_index], true)
            elseif Log then
                Log.warn("EPUB 追加后重建失败:", tostring(err))
            end
        end)
        return true
    end

    if existing_path and H.file_exists(existing_path) then
        _state.current_chapter_index = chapter_index
        _state.pre_download_triggered = false
        -- 加载段评数据到全局状态
        if review_enabled then
            local reviews = Content.load_para_reviews_index(self.settings, book.book_id, item_id)
            _state.setCurrentParaReviews(reviews)
        end
        self:showReaderUI(existing_path, chapter)
        if opts.after_navigate then
            UIManager:scheduleIn(1.0, opts.after_navigate)
        end
        return true
    end

    local reader_task = beginReaderNavigationTask(self, "chapter")
    local download_task = beginChapterDownloadTask(self, reader_task)
    reader_task.download = download_task
    self:showBusy(T(_("正在下载: %1"), chapter.title or ""), reader_task)

    local b = { book_id = book.book_id, title = book.title, author = book.author }
    local client = self.client
    local settings = self.settings

    local function finish_task()
        local owns_lock = finishChapterDownloadTask(self, download_task)
        finishReaderNavigationTask(self, reader_task, { clear_navigating = true })
        self:closeBusy(reader_task)
        return owns_lock
    end

    -- 段评获取与章节正文下载一起在子进程执行，UI 线程仅轮询，不再卡顿
    local handle = Async.run(function()
        local path, ch, para_reviews, rate_info = Content.fetch_chapter_html(client, settings, b, chapter, fetch_opts)
        return { path = path, para_reviews = para_reviews, rate_info = rate_info }
    end, function(ok, result, err)
        if self._exiting
            or not Sync.navigation_is_current(navigation_generation)
            or not readerNavigationTaskIsCurrent(self, reader_task)
            or not chapterDownloadTaskIsCurrent(self, download_task) then
            finish_task()
            return
        end
        finish_task()

        if not ok or type(result) ~= "table" or not result.path then
            Log.error("navigateToChapter download failed:", tostring(err or result))
            self:showError(T(_(opts.error_message or "下载章节失败:\n%1"), display_error(err or result)))
            return
        end

        -- 合并子进程记录的限流时间戳到父进程状态（子进程记录会随退出丢失）
        local SourceManager = require("fanqie.sources")
        SourceManager.merge_rate_limit_timestamps(result.rate_info)

        local path = result.path
        local para_reviews = result.para_reviews

        local cc = getCachedChapters(self, book)
        cc[item_id] = path
        -- 父进程统一持久化完整索引
        Content.save_cache_index(settings, book.book_id, cc)

        -- 存储段评数据到全局状态
        if review_enabled and para_reviews then
            _state.setCurrentParaReviews(para_reviews)
        end

        _state.current_chapter_index = chapter_index
        _state.pre_download_triggered = false
        self:showReaderUI(path, chapter)

        if opts.after_navigate then
            UIManager:scheduleIn(1.0, opts.after_navigate)
        end
    end, {
        owner = self,
        kind = "chapter_download",
        on_cancel = finish_task,
        delay = 0.1,
        poll_interval = 0.2,
        timeout = 60,
    })
    reader_task.handle = handle

    return true
end

function FanQiePlugin:openChapter(book, chapters, chapter_index)
    local Sync = require("fanqie.progress_sync")
    local function navigate()
        return self:navigateToChapter(book, chapters, chapter_index, {
            error_message = "下载章节失败:\n%1",
        })
    end

    -- navigateToChapter owns the accepted/rejected decision. Do not advance
    -- the shared lookup generation for a click that will be rejected by the
    -- active download lock.
    if _state.is_downloading then return navigate() end
    local navigation_generation = self:cancelProgressLookup()

    local upload_enabled = self.settings:get("sync", {}).upload_enabled ~= false
    if not upload_enabled then
        self._skip_progress_lookup_for = nil
        Sync.revoke(self, book.book_id)
        return navigate()
    end
    if self._skip_progress_lookup_for == tostring(book.book_id) then
        self._skip_progress_lookup_for = nil
        return navigate()
    end
    self._skip_progress_lookup_for = nil
    if Sync.has_active_attempt(book.book_id) then return navigate() end

    if not self:checkNetwork() then
        Sync.begin(self, book.book_id, chapters, nil)
        return navigate()
    end

    local request = {
        book_id = tostring(book.book_id),
        chapters = chapters,
        chapter_index = chapter_index,
        book = book,
        plugin = self,
        generation = navigation_generation,
    }
    self._progress_lookup_request = request
    request.handle = Async.run(function()
        local ok, records = pcall(self.client.fetch_app_read_progress,
            self.client, { request.book_id })
        return { ok = ok, record = ok and records[1] or nil }
    end, function(ok, result)
        Sync.unregister_lookup(request)
        if self._exiting
            or not Sync.navigation_is_current(request.generation)
            or self._progress_lookup_request ~= request then
            return
        end
        self._progress_lookup_handle = nil
        self._progress_lookup_request = nil
        if ok and type(result) == "table" and result.ok then
            Sync.begin(self, request.book_id, request.chapters,
                { ok = true, record = result.record })
        else
            Sync.begin(self, request.book_id, request.chapters, nil)
            self:showInfo(_("未能核对官方进度，本次阅读暂不上传。联网后请重新打开书籍。"))
        end
        self:navigateToChapter(request.book, request.chapters,
            request.chapter_index, { error_message = "下载章节失败:\n%1" })
    end, {
        owner = self,
        kind = "progress_lookup",
        on_cancel = function()
            Sync.unregister_lookup(request)
            if self._progress_lookup_request == request then
                self._progress_lookup_request = nil
                rawset(self, "_progress_lookup_handle", nil)
            end
        end,
        poll_interval = 0.3,
        timeout = 15,
    })
    self._progress_lookup_handle = request.handle
    Sync.register_lookup(request)
    return true
end

function FanQiePlugin:cancelProgressLookup()
    local Sync = require("fanqie.progress_sync")
    local generation = Sync.begin_navigation(self)
    self._progress_lookup_generation = generation
    self._progress_lookup_request = nil
    rawset(self, "_progress_lookup_handle", nil)
    return generation
end

function FanQiePlugin:cancelProgressLookupIfOwned()
    local Sync = require("fanqie.progress_sync")
    local generation = Sync.cancel_navigation_if_owned(self)
    self._progress_lookup_generation = generation
    self._progress_lookup_request = nil
    rawset(self, "_progress_lookup_handle", nil)
    return generation
end

-- ===========================================================================
-- 整书 EPUB（第一阶段）
-- ===========================================================================

--- 把缓存里已有的章节组装成一个 EPUB 再打开（"一章 = 一本书"的病根）。
--- 只在「打开整本书」的入口调用；目录里点某一章不走这里（用户明确选了章节，
--- 那时必须服从用户的选择，不能把他丢回整书第 1 页）。
--- 返回 true  = 已按单文档路径打开（调用方不要再走逐章路径）
--- 返回 false = 开关关掉 / 可用章节不够 / 退避中 / 组装失败 → 回退逐章 HTML
function FanQiePlugin:tryOpenWholeBookEpub(book, chapters, chapter_index)
    -- **空实现**：整书 EPUB 单文档模式已移除（用户决定，2026-10-10）。
    -- 保留这个函数名只是为了让两个"打开整本书"的调用点不必改动 —— 它们拿到 false 就继续走逐章 HTML。
    return false
end

--[[ 以下为已移除实现的原文，仅作历史记录，不再执行（BookEpub 已删除）：
function FanQiePlugin:tryOpenWholeBookEpub_removed(book, chapters, chapter_index)
    if not BookEpub then return false end
    -- 整书单文档模式**开关关掉时直接退出**（默认关，见 settings.lua）。
    -- 这样下面那些"预取 / 跳章"逻辑一行都不会执行，阅读走既有的逐章 HTML 路径。
    if not self.settings:get("single_epub") then return false end
    if type(book) ~= "table" or type(chapters) ~= "table" or #chapters == 0 then return false end

    -- ── 先把"够建一本书"的前若干章拉到本地缓存 ─────────────────────────────
    -- 为什么必须有这一步：`ensure_epub` **只用已缓存的章节**建包；按需取文的模式下，
    -- 打开书时缓存里往往是空的 → 它返回 no_cached_chapters → **静默**回退逐章
    -- （`main.lua` 里那三条"不需要报"的原因之一，所以日志里什么都看不到）。
    -- 这就是"打开书仍是每章一本书"的真实原因。
    -- 失败一律静默（最坏情况＝退回逐章，与改动前一致）。
    local prefetched, want_n, last_err = 0, 0, nil
    pcall(function()
        local client = self.client or (Client and Client:new(self.settings))
        if not client then last_err = "没有可用 Client"; return end
        -- 只预取**开头几章**：目的是"让 EPUB 能建起来、开书够快"，不是"先把 30 章都下好"。
        -- 实测教训：预取 30 章即使走一次批量请求，服务端仍要花 ~25 秒（成本在服务端按章处理，
        -- 不在请求数上）——所以这里默认只取 3 章（约 3 秒），其余在阅读过程中再补。
        want_n = math.min(#chapters, tonumber(self.settings:get("single_epub_prefetch")) or 3)

        -- 诊断要放在**最前面**：上一版把诊断放在后面的分支里，结果 pcall 在前面就抛了异常、
        -- 诊断一行都没打出来（表现就是"0/3 章"却毫无原因）。现在无论后面发生什么，先落一行事实。
        if Log then
            local c1 = chapters[1]
            local keys = {}
            if type(c1) == "table" then
                for k, _ in pairs(c1) do keys[#keys + 1] = tostring(k) end
                table.sort(keys)
            end
            Log.info("EPUB 预取诊断: #chapters=", #chapters, "want=", want_n,
                "type(ch1)=", type(c1), "ch1.keys=", table.concat(keys, ","),
                "client=", tostring(client ~= nil),
                "batch_fn=", tostring(client and client.official_app_get_contents ~= nil))
        end

        -- 走**逐章**路径：它会把 cache_index / book.cached_chapters 一起维护好
        -- （批量保存省了这一步，结果 ensure_epub 看不到章节 → 又静默回退逐章、没有 EPUB）。
        local batch_ok = false
        -- ⚠️ 批量分支**关掉**：诊断行证明章节形状是对的（`ch1.keys` 里有 `itemId`、client 与批量函数都在），
        -- 可这一支仍然是 0 成功且不报错 —— 说明异常发生在批量调用前后、被外层 pcall 吞掉。
        -- 而"逐章取前几章"这条老路是**实测成功过**的（曾打出 `整书 EPUB 预取: 30 / 30 章`）。
        -- 所以这里直接走老路：不做批量、不做形状判断，最稳。
        if false and #ids > 1 and client.official_app_get_contents then
            local okg, got = pcall(client.official_app_get_contents, client, book.book_id, ids)
            if okg and type(got) == "table" and next(got) ~= nil then
                batch_ok = true
                for iid, rec in pairs(got) do
                    local ch = id2ch[iid]
                    if ch and rec and rec.content then
                        local ok2 = pcall(function()
                            local xhtml = rec.content
                            if Content.txt_to_xhtml then xhtml = Content.txt_to_xhtml(rec.content) end
                            Content.save_chapter_html(self.settings, book, ch, xhtml, {}, nil)
                        end)
                        if ok2 then prefetched = prefetched + 1 else last_err = "保存章节失败" end
                    end
                end
                if prefetched == 0 then last_err = "批量取回但一章都没保存成功" end
            else
                last_err = "批量取文失败"
            end
        end

        -- ② 批量不成 → 退回逐章取（慢，但一定能出内容；与改动前行为一致）
        if not batch_ok or prefetched == 0 then
            prefetched = 0
            -- 诊断：上一版 0 成功却查不出原因（连错误都没记），所以这里把"章节列表的形状"
            -- 和每次取章的错误都记下来，下一次日志就能直接定位。
            if Log then
                local c1 = chapters[1]
                local keys = {}
                if type(c1) == "table" then
                    for k, _ in pairs(c1) do keys[#keys + 1] = tostring(k) end
                    table.sort(keys)
                end
                Log.info("EPUB 预取诊断: #chapters=", #chapters, "type(ch1)=", type(c1),
                    "ch1.keys=", table.concat(keys, ","),
                    "client=", tostring(client ~= nil))
            end
            for i = 1, want_n do
                local ch = chapters[i]
                if ch then
                    local ok, ferr = pcall(Content.fetch_chapter_html, client, self.settings, book, ch,
                        { skip_cache_index = true })
                    if ok then
                        prefetched = prefetched + 1
                    else
                        last_err = "第" .. i .. "章取失败: " .. tostring(ferr)
                    end
                else
                    last_err = "第" .. i .. "章条目为空"
                end
            end
        end
        if prefetched > 0 and book.cached_chapters then
            pcall(Content.save_cache_index, self.settings, book.book_id, book.cached_chapters)
        end
    end)
    if Log then
        Log.info("整书 EPUB 预取:", prefetched, "/", want_n, "章", last_err and ("最后错误: " .. tostring(last_err)) or "")
    end

    self.epub_backoff = self.epub_backoff or BookEpub.new_backoff()
    local path, err, info = BookEpub.ensure_epub(
        self.settings.cache_dir, book, chapters, getCachedChapters(self, book), {
            settings = self.settings,
            backoff = self.epub_backoff,
        })
    info = info or {}

    if not path then
        -- 阈值不够 / 开关关掉 / 连续失败退避中 / 写不出来：静默回退逐章。
        -- 逐章路径自己会给用户可见的错误提示，这里只留一条日志。
        local reason = info.reason or "unknown"
        if reason ~= "below_min_chapters" and reason ~= "no_cached_chapters" and reason ~= "disabled" then
            if Log then Log.warn("整书 EPUB 未生成，回退逐章:", reason, tostring(err or "")) end
        end
        return false
    end

    if Log then
        Log.info("整书 EPUB:", tostring(info.action), tostring(info.reason),
            tostring(info.stats and info.stats.included), "章", path)
    end

    chapter_index = chapter_index or 1
    _state.current_book = book
    _state.current_chapters = chapters
    _state.current_chapter_index = chapter_index
    _state.pre_download_triggered = false

    -- 段评是按章存的，单文档里只有起始章的数据可用（限制见报告）
    local chapter = chapters[chapter_index]
    if _state.isReviewEnabled() and chapter then
        local item_id = tostring(chapter.itemId or chapter.item_id or "")
        if item_id ~= "" then
            _state.setCurrentParaReviews(
                Content.load_para_reviews_index(self.settings, book.book_id, item_id))
        end
    end

    -- ⚠️ 注意：`showReaderUI` 会**进入阅读器的事件循环（阻塞）**，它后面的代码要等用户
    -- 退出这本书才执行 —— 所以"打开之后再跳章"永远等不到。跳章必须**先注册好**再打开。
    -- （这就是之前日志里连一行跳章记录都没有的原因。）

    -- 打开后**跳到用户选的那一章**：按**标题匹配**文档目录（不依赖目录的层级/下标形状），
    -- 并且**重试两次**（文档加载完才拿得到 xpointer；KOReader 还会先恢复上次阅读位置）。
    -- 用到的都是 KOReader 自己的写法（GotoXPointer：readerlink.lua:898 / readerhighlight.lua:1100）。
    local want_title = chapter and chapter.title or nil
    local function jump_once(tag)
        -- 进入就记一行：否则 `self.ui` 还是 nil 时会静默抛异常，看起来像"回调没执行"
        if Log then Log.info("jump_once 进入:", tag, "self.ui=", tostring(self.ui ~= nil)) end
        local okj, errj = pcall(function()
            -- `self.ui.document` 时有时无（实测：同一个进程里既有 nil 也有可用的时候），
            -- 所以从 KOReader 自己的单例取当前阅读器实例，取不到再退回 self.ui。
            local okr, R = pcall(require, "apps/reader/readerui")
            local ui = nil
            if okr and R and R.instance and R.instance.document then
                ui = R.instance
            elseif self.ui and self.ui.document then
                ui = self.ui
            end
            if not ui then
                if Log then Log.warn("EPUB 跳章(" .. tag .. ")阅读器还没就绪") end
                return
            end
            local toc = ui.document:getToc()
            local target
            -- 我们生成的 EPUB 里章节条目名是 chapter_000N.xhtml（稳定可预测），
            -- 所以**优先按 href 匹配**；标题匹配只作退路（实测标题经常对不上）。
            local want_href = string.format("chapter_%04d", chapter_index)
            local function walk(list)
                if type(list) ~= "table" then return end
                for _, it in ipairs(list) do
                    if type(it) == "table" then
                        if not target and it.href and tostring(it.href):find(want_href, 1, true) then
                            target = it
                        end
                        if not target and it.xpointer and want_title and it.title
                            and tostring(it.title) == tostring(want_title) then
                            target = it
                        end
                        if it.sub_item_table then walk(it.sub_item_table) end
                    end
                end
            end
            walk(toc)
            if target then
                ui:handleEvent(require("ui/event"):new("GotoXPointer", target.xpointer))
                if Log then Log.info("EPUB 跳到章(" .. tag .. "):", tostring(want_title)) end
            elseif Log then
                Log.warn("EPUB 跳章(" .. tag .. ")未在目录里找到标题:", tostring(want_title))
            end
        end)
        if not okj and Log then Log.warn("jump_once 异常(" .. tag .. "):", tostring(errj)) end
    end
    -- 先**同步**跳一次（showReaderUI 返回时文档通常已经加载好），再留两次延迟重试。
    -- 实测：只靠 scheduleIn 时回调没被执行（日志里连一行都没有），所以必须有同步这一发。
    jump_once("sync")
    UIManager:scheduleIn(1.5, function() jump_once("1.5s") end)
    UIManager:scheduleIn(4.0, function() jump_once("4s") end)

    -- 最后才打开阅读器（它会阻塞到用户读完这本书）
    self:showReaderUI(path, chapter, true)
    return true
end
]]   -- ↑ 已移除的整书 EPUB 实现到此结束（不再执行）

function FanQiePlugin:showReaderUI(path, chapter, single_document)
    local ReaderUI = require("apps/reader/readerui")
    local Sync = require("fanqie.progress_sync")

    -- 章节切换已完成（新文档即将加载），清除导航标志
    _state.setChapterNavigating(false)

    -- 单文档整书模式：一份文档 = 整本书。章节级的翻章事件与进度回传必须关掉，
    -- 否则当前页比例会被当成某一章的进度上传给番茄（reader_navigation.lua 里早退）。
    _state.single_document_mode = single_document and true or false

    local document_book = _state.current_book
    local document_chapters = _state.current_chapters
    local document_chapter_index = _state.current_chapter_index
    local binding = Sync.bind_document(self, path, document_book,
        document_chapters, document_chapter_index)
    local previous_instance = ReaderUI.instance

    local function attach_document_binding()
        local instance = ReaderUI.instance
        local document = instance and instance.document
        local actual = document and (document.file or document.path)
        if binding and binding.active and instance ~= previous_instance and actual
            and tostring(actual) == tostring(path) then
            Sync.attach_document(binding, document)
        end
    end
    local function schedule_document_attachment()
        if UIManager and UIManager.nextTick then
            UIManager:nextTick(attach_document_binding)
        elseif UIManager and UIManager.scheduleIn then
            UIManager:scheduleIn(0, attach_document_binding)
        end
    end

    local ok, err = pcall(function()
        -- 不用 switchDocument（其内部先 onClose 再 showReader，中间 forceRePaint 会闪现书架）
        -- 直接用 showReader：doShowReader 在 nextTick 中关闭旧实例并打开新实例，无闪现
        if not ReaderUI.instance then
            UIManager:broadcastEvent(Event:new("SetupShowReader"))
        end
        ReaderUI:showReader(path, nil, true, nil, schedule_document_attachment)
    end)
    if not ok then
        Sync.unbind_document(self, binding)
        Log.error("showReaderUI failed:", log_error(err))
        self:showError(T(_("打开文档失败:\n%1"), display_error(err)))
        return
    end
    _state.current_document_path = path
    _state.current_document_book = _state.current_book
    _state.current_document_chapters = _state.current_chapters
    _state.current_document_chapter_index = _state.current_chapter_index
    _state.current_document_binding = binding
    _state.current_document_session = binding and binding.attempt or nil
    _state.document_opened = true

    schedule_document_attachment()
    
    if _state.current_book then
        UIManager:scheduleIn(1.0, function()
            if _state.current_book then
                getCachedChapters(self, _state.current_book)
            end
        end)
    end
end

-- Reload current chapter: delete cached file and re-download
function FanQiePlugin:reloadCurrentChapter()
    local book = _state.current_book
    local chapters = _state.current_chapters
    local current_idx = _state.current_chapter_index
    
    if not book or not chapters or not current_idx then
        self:showInfo(_("没有可重新获取的章节"))
        return
    end
    
    local chapter = chapters[current_idx]
    if not chapter then return end
    
    local item_id = tostring(chapter.itemId)
    local cached_chapters = getCachedChapters(self, book)
    local existing_path = cached_chapters[item_id]
    
    -- Delete cached file if exists
    if existing_path and H.file_exists(existing_path) then
        os.remove(existing_path)
        if Log then Log.info("deleted cached chapter:", item_id) end
    end
    
    -- Also try to delete from expected location
    local expected_path = Content.book_cache_dir(self.settings, book.book_id) .. "/chapter_" .. item_id .. ".html"
    if H.file_exists(expected_path) then
        os.remove(expected_path)
        if Log then Log.info("deleted expected chapter file:", item_id) end
    end

    -- 删除段评数据索引文件，确保重新获取
    local para_reviews_path = Content.book_cache_dir(self.settings, book.book_id) .. "/para_reviews_" .. item_id .. ".lua"
    if H.file_exists(para_reviews_path) then
        os.remove(para_reviews_path)
        if Log then Log.info("deleted para_reviews index:", item_id) end
    end
    _state.clearParaReviews()

    -- Clear cache index entry
    cached_chapters[item_id] = nil
    Content.save_cache_index(self.settings, book.book_id, cached_chapters)
    
    -- Re-download
    self:navigateToChapter(book, chapters, current_idx, {
        error_message = "重新获取章节失败:\n%1",
    })
end

function FanQiePlugin:preDownloadChapters(book, chapters, current_index)
    local cache = self.settings:get("cache")
    local pre_download_count = tonumber(cache.pre_download_chapters) or 3
    local total = #chapters

    if Log then
        Log.info("pre-download config:", "count=" .. tostring(pre_download_count),
            "current=" .. tostring(current_index), "total=" .. tostring(total),
            "range=" .. tostring(current_index + 1) .. "-" .. tostring(math.min(current_index + pre_download_count, total)))
    end

    if self._exiting or current_index >= total then return end

    self._pre_download_generation =
        (tonumber(rawget(self, "_pre_download_generation")) or 0) + 1
    local generation = self._pre_download_generation

    -- 段评模式：预下载也传递 review=true；skip_cache_index 由父进程统一持久化索引
    local review_enabled = _state.isReviewEnabled()
    local fetch_opts = { skip_cache_index = true }
    if review_enabled then fetch_opts.review = true end

    local cached_chapters = getCachedChapters(self, book)
    local client = self.client
    local settings = self.settings

    -- 顺序下载：每章在子进程执行（HTTP + 图片下载 + 落盘均在子进程），
    -- 父进程 UI 线程只做轻量轮询，不再因预下载卡顿阅读。
    local function download_one(offset)
        if self._exiting or self._pre_download_generation ~= generation then
            _state.pre_download_triggered = false
            return
        end

        if _state.is_downloading then
            -- 用户正在主动下载章节，稍后重试
            UIManager:scheduleIn(1.0, function()
                download_one(offset)
            end)
            return
        end

        if offset > pre_download_count or current_index + offset > total then
            _state.pre_download_triggered = false
            Log.debug("pre-download: batch completed")
            return
        end

        local target_idx = current_index + offset
        local chapter = chapters[target_idx]
        local item_id = tostring(chapter.itemId)

        local already_cached = cached_chapters[item_id] and H.file_exists(cached_chapters[item_id])
        -- 已缓存正文直接跳过：段评数据缺失不触发重下

        if already_cached then
            Log.debug("pre-download: chapter", target_idx, "already cached")
            UIManager:scheduleIn(0, function() download_one(offset + 1) end)
            return
        end

        Log.info("pre-download: starting download for chapter", target_idx)
        local b = { book_id = book.book_id, title = book.title, author = book.author }
        -- 预下载与用户跳章共用下载锁，但保留独立任务令牌，避免旧回调
        -- 在新任务开始后误清锁定状态。
        local download_task = beginChapterDownloadTask(self, nil)
        Async.run(function()
            -- 子进程内执行：抓取正文 + 段评 + 图片下载 + 保存 HTML
            -- skip_cache_index=true，不写共享 cache_index.lua（由父进程统一持久化）
            local path, _ch, _rev, rate_info = Content.fetch_chapter_html(client, settings, b, chapter, fetch_opts)
            return { path = path, rate_info = rate_info }
        end, function(ok, result, err)
            -- Only the task that owns the current lock may release it.
            finishChapterDownloadTask(self, download_task)
            local path = type(result) == "table" and result.path or nil
            if ok and path then
                -- 合并子进程记录的限流时间戳，保证后续预下载限流准确
                local SourceManager = require("fanqie.sources")
                SourceManager.merge_rate_limit_timestamps(result.rate_info)
                cached_chapters[item_id] = path
                -- 父进程统一持久化完整索引，避免与子进程争写
                Content.save_cache_index(settings, book.book_id, cached_chapters)
                Log.info("pre-download: completed chapter", target_idx)
            else
                Log.warn("pre-download: failed chapter", target_idx, ":", err)
            end
            -- 继续下一章
            UIManager:scheduleIn(0, function() download_one(offset + 1) end)
        end, {
            owner = self,
            kind = "pre_download",
            on_cancel = function()
                finishChapterDownloadTask(self, download_task)
                _state.pre_downloading = false
            end,
            poll_interval = 0.2,
            timeout = 60,
        })
    end

    -- Delay start so user sees the current chapter first
    UIManager:scheduleIn(2.0, function()
        if not self._exiting and self._pre_download_generation == generation then
            download_one(1)
        end
    end)
end

-- Get current page progress within the chapter (0.0 - 1.0)
function FanQiePlugin:getCurrentPageProgress()
    if not (self.ui and self.ui.view and self.ui.view.state and self.ui.document) then return 0 end
    local doc = self.ui.document
    local total_pages = doc.getPageCount and doc:getPageCount() or nil
    if not total_pages and doc.info then total_pages = doc.info.number_of_pages end
    local current_page = tonumber(self.ui.view.state.page)
    total_pages, current_page = tonumber(total_pages), current_page
    if not total_pages or total_pages <= 0 or not current_page or current_page < 1 then return 0 end
    return math.min(current_page / total_pages, 1.0)
end

function FanQiePlugin:getDocumentPageProgress(path)
    if not (self.ui and self.ui.document) then return nil end
    local current = self.ui.document.file or self.ui.document.path
    if path and current and tostring(current) ~= tostring(path) then return nil end
    return self:getCurrentPageProgress()
end

-- Sync reading progress to server (called on chapter end and document close)
-- 通过 Async 子进程上传，HTTP 请求在子进程执行，UI 线程仅做轻量轮询，
-- 不再阻塞界面（消除章节开始 / 每 10 页时的几秒卡顿）。
function FanQiePlugin:syncCurrentProgress(fraction)
    if self._exiting or isSingleDocumentMode() then return end
    local Sync = require("fanqie.progress_sync")
    local binding = Sync.binding_for_plugin(self)
    if not binding then return end
    local value = fraction or self:getDocumentPageProgress(binding.path)
    if value == nil then return end
    Sync.queue_binding(self, binding, value)
end

-- Retry pending progress reports when network is available
-- 每条待上传进度在子进程执行，顺序处理，UI 线程不阻塞。
function FanQiePlugin:retryPendingProgress()
    require("fanqie.progress_sync").retry(self)
end

function FanQiePlugin:onPageUpdate(pageno)
    -- 单文档模式：进度/预下载都是按章设计的，整书 EPUB 下全部关掉
    if isSingleDocumentMode() then
        return
    end
    if not _state.current_book or not _state.current_chapters then
        return
    end
    if not self:isCurrentDocFanqie() then
        return
    end

    if not self.ui or not self.ui.document then return end

    local doc = self.ui.document
    local total_pages = doc:getPageCount()
    if not total_pages or total_pages <= 0 then return end

    _state.last_page_number = pageno

    -- Only trigger pre-download after user has read past 50% of the chapter
    -- This avoids triggering immediately on chapter open for short chapters
    local progress = pageno / total_pages
    if progress > 0.5 and not _state.pre_download_triggered then
        _state.pre_download_triggered = true
        UIManager:scheduleIn(1.0, function()
            self:preDownloadChapters(_state.current_book, _state.current_chapters, _state.current_chapter_index)
        end)
    end

    if pageno % 10 == 0 then
        self:syncCurrentProgress()
    end
end

-- Handle "previous chapter" signal from patched ReaderPaging.
-- Triggered only when user presses "previous page" while on page 1.
function FanQiePlugin:onFanQiePrevChapter()
    -- 单文档模式：整书第 1 页回翻没有"上一章"可跳，交给阅读器自己处理
    if isSingleDocumentMode() then
        return false
    end
    if not _state.current_book or not _state.current_chapters then
        return false
    end
    if not self:isCurrentDocFanqie() then
        return false
    end

    if _state.start_of_chapter_triggered then
        return false
    end

    local Sync = require("fanqie.progress_sync")
    local navigation_generation = self:cancelProgressLookup()
    local current_idx = getCurrentChapterIndex()
    if current_idx <= 1 then
        UIManager:show(InfoMessage:new{
            text = _("已经是第一章了"),
            timeout = 3,
        })
        return true
    end

    _state.start_of_chapter_triggered = true
    _state.setChapterNavigating(true)

    local prev_idx = current_idx - 1
    local chapters = _state.current_chapters
    local book = _state.current_book
    local prev_chapter = chapters[prev_idx]
    if not prev_chapter then
        _state.start_of_chapter_triggered = false
        return true
    end
    local reader_task = beginReaderNavigationTask(self, "previous")

    local item_id = tostring(prev_chapter.itemId)
    local cached_chapters = getCachedChapters(self, book)
    local existing_path = cached_chapters[item_id]
    local path = existing_path

    -- 段评模式：段评开关决定首次下载是否带段评；已缓存正文直接用，缺段评不重下
    local review_enabled = _state.isReviewEnabled()
    local fetch_opts = { skip_cache_index = true }
    if review_enabled then fetch_opts.review = true end

    -- 下载完成后的跳章逻辑（缓存命中与异步下载共用）
    local function finish_prev(p)
        if self._exiting
            or not Sync.navigation_is_current(navigation_generation)
            or not readerNavigationTaskIsCurrent(self, reader_task) then
            return
        end
        finishReaderNavigationTask(self, reader_task, {
            clear_start = true,
            clear_navigating = true,
        })
        -- 加载段评数据
        if review_enabled then
            local reviews = Content.load_para_reviews_index(self.settings, book.book_id, item_id)
            _state.setCurrentParaReviews(reviews)
        end
        _state.current_chapter_index = prev_idx
        _state.pre_download_triggered = false
        _state.last_page_number = nil
        self:showReaderUI(p, prev_chapter)
        UIManager:scheduleIn(1.0, function()
            _state.start_of_chapter_triggered = false
            self:syncCurrentProgress()
            self:preDownloadChapters(book, chapters, prev_idx)
            self:retryPendingProgress()
        end)
    end

    if not existing_path or not H.file_exists(existing_path) then
        -- Try to find file directly from filesystem
        local found_path = Content.find_chapter_file(self.settings, book.book_id, item_id)
        if found_path then
            cached_chapters[item_id] = found_path
            Content.save_cache_index(self.settings, book.book_id, cached_chapters)
            path = found_path
        else
            self:showBusy(T(_("正在下载: %1"), prev_chapter.title or ""), reader_task)
            local b = { book_id = book.book_id, title = book.title, author = book.author }
            local client = self.client
            local settings = self.settings
            local function cleanup_stale()
                finishReaderNavigationTask(self, reader_task, {
                    clear_start = true,
                    clear_navigating = true,
                })
                self:closeBusy(reader_task)
            end
            Async.run(function()
                local path, _ch, _rev, rate_info = Content.fetch_chapter_html(client, settings, b, prev_chapter, fetch_opts)
                return { path = path, rate_info = rate_info }
            end, function(ok, result, err)
                if self._exiting
                    or not Sync.navigation_is_current(navigation_generation)
                    or not readerNavigationTaskIsCurrent(self, reader_task) then
                    cleanup_stale()
                    return
                end
                self:closeBusy(reader_task)
                if not ok or type(result) ~= "table" or not result.path then
                    finishReaderNavigationTask(self, reader_task, {
                        clear_start = true,
                        clear_navigating = true,
                    })
                    Log.error("onFanQiePrevChapter download failed:", tostring(err or result))
                    _state.start_of_chapter_triggered = false
                    _state.setChapterNavigating(false)
                    self:showError(T(_("加载上一章失败:\n%1"), display_error(err or result)))
                    return
                end
                local SourceManager = require("fanqie.sources")
                SourceManager.merge_rate_limit_timestamps(result.rate_info)
                local cc = getCachedChapters(self, book)
                cc[item_id] = result.path
                Content.save_cache_index(settings, book.book_id, cc)
                finish_prev(result.path)
            end, {
                owner = self,
                kind = "previous_chapter",
                on_cancel = cleanup_stale,
                delay = 0.1,
                poll_interval = 0.2,
                timeout = 60,
            })
            return true  -- 异步下载，完成后跳章
        end
    end

    finish_prev(path)
    return true
end

function FanQiePlugin:onEndOfBook()
    -- 单文档模式：翻到整书末尾不等于"某一章读完"，不能跳章也不能按章回传进度
    if isSingleDocumentMode() then
        return false
    end
    if not _state.current_book or not _state.current_chapters then
        return false
    end
    
    local is_fanqie = self:isCurrentDocFanqie()
    if not is_fanqie then
        return false
    end

    -- 重入保护：异步跳章期间，忽略末页重复触发的事件，避免重复下载下一章
    if _state.end_of_book_jumping then
        return true
    end

    local current_idx = getCurrentChapterIndex()
    local chapters = _state.current_chapters
    local book = _state.current_book
    local Sync = require("fanqie.progress_sync")
    local navigation_generation = self:cancelProgressLookup()

    self:syncCurrentProgress(1)

    local next_idx = current_idx + 1

    if next_idx > #chapters then
        UIManager:show(InfoMessage:new{
            text = _("已经是最后一章了"),
            timeout = 3,
        })
        return true
    end

    local next_chapter = chapters[next_idx]
    if not next_chapter then
        return true
    end
    local reader_task = beginReaderNavigationTask(self, "end")

    -- 下一章切换：段评获取与正文下载在子进程执行，UI 线程保持响应。
    -- busy 对话框期间界面不冻结；事件返回 true 使文档保持打开，
    -- 异步完成后由 finish_next 跳转下一章。
    _state.setChapterNavigating(true)
    local item_id = tostring(next_chapter.itemId)
    local review_enabled = _state.isReviewEnabled()
    local fetch_opts = { skip_cache_index = true }
    if review_enabled then fetch_opts.review = true end

    -- 下载完成后的跳章逻辑（缓存命中与异步下载共用）
    local function finish_next(p)
        if self._exiting
            or not Sync.navigation_is_current(navigation_generation)
            or not readerNavigationTaskIsCurrent(self, reader_task) then
            return
        end
        if reader_task.download then
            finishChapterDownloadTask(self, reader_task.download)
        end
        finishReaderNavigationTask(self, reader_task, {
            clear_end = true,
            clear_navigating = true,
        })
        self:closeBusy(reader_task)
        -- 加载段评数据
        if review_enabled then
            local reviews = Content.load_para_reviews_index(self.settings, book.book_id, item_id)
            _state.setCurrentParaReviews(reviews)
        end
        _state.current_chapter_index = next_idx
        _state.pre_download_triggered = false
        self:showReaderUI(p, next_chapter)
        UIManager:scheduleIn(1.0, function()
            self:preDownloadChapters(book, chapters, next_idx)
            self:retryPendingProgress()
        end)
    end

    -- 解析下一章缓存路径（已缓存正文直接用，缺段评不重下；文件系统回退查找）
    local function resolve_cached_path()
        local cached_chapters = getCachedChapters(self, book)
        local p = cached_chapters[item_id]
        if p and H.file_exists(p) then
            return p
        end
        local found = Content.find_chapter_file(self.settings, book.book_id, item_id)
        if found then
            local cc = getCachedChapters(self, book)
            cc[item_id] = found
            Content.save_cache_index(self.settings, book.book_id, cc)
            return found
        end
        return nil
    end

    -- 1) 快速路径：缓存命中直接跳章（同步完成，无需重入保护）
    local cached_path = resolve_cached_path()
    if cached_path then
        finish_next(cached_path)
        return true
    end

    -- 2) 异步下载路径：标记重入，避免末页重复触发下载同一章
    _state.end_of_book_jumping = true

    local b = { book_id = book.book_id, title = book.title, author = book.author }
    local client = self.client
    local settings = self.settings

    -- showBusy 幂等包装：等待路径可能已显示 busy，避免重复 show 泄漏对话框
    local function ensure_busy(text)
        if not self:hasBusy(reader_task) then
            self:showBusy(text, reader_task)
        end
    end

    -- 启动下载：同时置 is_downloading，让预下载 download_one 检测后延后重试，
    -- 避免与预下载争用同一书源限流配额 / 争写缓存索引。
    local function start_download()
        local download_task = beginChapterDownloadTask(self, reader_task, true)
        reader_task.download = download_task
        ensure_busy(T(_("正在下载: %1"), next_chapter.title or ""))
        local function cleanup_stale()
            if finishChapterDownloadTask(self, download_task) then
                finishReaderNavigationTask(self, reader_task, {
                    clear_end = true,
                    clear_navigating = true,
                })
                self:closeBusy(reader_task)
            end
        end
        Async.run(function()
            local path, _ch, _rev, rate_info = Content.fetch_chapter_html(client, settings, b, next_chapter, fetch_opts)
            return { path = path, rate_info = rate_info }
        end, function(ok, result, err)
            if self._exiting
                or not Sync.navigation_is_current(navigation_generation)
                or not readerNavigationTaskIsCurrent(self, reader_task)
                or not chapterDownloadTaskIsCurrent(self, download_task) then
                cleanup_stale()
                return
            end
            if not ok or type(result) ~= "table" or not result.path then
                Log.error("onEndOfBook download failed:", tostring(err or result))
                cleanup_stale()
                self:showError(T(_("加载下一章失败:\n%1"), display_error(err or result)))
                return
            end
            local SourceManager = require("fanqie.sources")
            SourceManager.merge_rate_limit_timestamps(result.rate_info)
            local cc = getCachedChapters(self, book)
            cc[item_id] = result.path
            Content.save_cache_index(settings, book.book_id, cc)
            finish_next(result.path)
        end, {
            owner = self,
            kind = "end_of_book_download",
            on_cancel = cleanup_stale,
            delay = 0.1,
            poll_interval = 0.2,
            timeout = 60,
        })
    end

    -- 若预下载正在进行（is_downloading=true），先等待其完成再决定是否需要自己下载：
    -- 预下载可能正在下载本章，完成后即可走缓存命中路径，避免重复下载。
    -- 每轮先查缓存，命中即跳；未命中且仍有下载在进行则继续等（最多 ~60s）。
    if _state.is_downloading then
        ensure_busy(T(_("正在准备: %1"), next_chapter.title or ""))
        local waits = 0
        local function wait_then_download()
            if self._exiting
                or not Sync.navigation_is_current(navigation_generation)
                or not readerNavigationTaskIsCurrent(self, reader_task) then
                finishReaderNavigationTask(self, reader_task, {
                    clear_end = true,
                    clear_navigating = true,
                })
                self:closeBusy(reader_task)
                return
            end
            -- 优先查缓存：预下载可能已缓存本章
            local p = resolve_cached_path()
            if p then
                finish_next(p)
                return
            end
            if _state.is_downloading then
                waits = waits + 1
                if waits > 120 then
                    -- 等待超时（is_downloading 异常卡死），强制自己下载
                    Log.warn("onEndOfBook: wait for is_downloading timeout, force download")
                    start_download()
                    return
                end
                UIManager:scheduleIn(0.5, wait_then_download)
                return
            end
            -- 无下载在进行且未缓存，自己下载
            start_download()
        end
        UIManager:scheduleIn(0.5, wait_then_download)
    else
        start_download()
    end
    return true  -- 事件已处理，文档保持打开，异步完成后跳章
end

function FanQiePlugin:onCloseDocument()
    local document = self.ui and self.ui.document
    local doc_path = document and (document.file or document.path) or nil
    if not doc_path or not tostring(doc_path):lower():find("/fanqie/", 1, true) then return end
    doc_path = tostring(doc_path)
    self._pre_download_generation =
        (tonumber(rawget(self, "_pre_download_generation")) or 0) + 1
    _state.pre_download_triggered = false
    -- Use the identity captured when this document was displayed.  Navigation
    -- may already have installed a new book in shared state by the time the old
    -- ReaderUI close callback arrives.
    local Sync = require("fanqie.progress_sync")
    local binding = Sync.binding_for_plugin(self, doc_path)
    if binding and not self._exiting and not isSingleDocumentMode()
        and self.settings:get("sync", {}).upload_on_close ~= false then
        local value = self:getDocumentPageProgress(doc_path)
        if value ~= nil then Sync.queue_binding(self, binding, value) end
    end
    Sync.unbind_document(self, binding)
    -- A late close callback for an old document must not clear the new one,
    -- even when both ReaderUI instances display the same path.
    if _state.current_document_binding == binding then
        _state.current_document_path = nil
        _state.current_document_book = nil
        _state.current_document_chapters = nil
        _state.current_document_chapter_index = nil
        _state.current_document_binding = nil
        _state.current_document_session = nil
        _state.setTocMenuOpen(false)
        _state.pre_download_triggered = false
        _state.last_page_number = nil
        _state.document_opened = false
        _state.setChapterNavigating(false)
    end
end

function FanQiePlugin:_closeMenus()
    if _state.active_menu then
        UIManager:close(_state.active_menu)
        _state.active_menu = nil
    end
    if _state.detail_dialog then
        UIManager:close(_state.detail_dialog)
        _state.detail_dialog = nil
    end
    if _state.toc_menu then
        UIManager:close(_state.toc_menu)
        _state.toc_menu = nil
    end
    _state.setTocMenuOpen(false)
end

function FanQiePlugin:onClose()
    -- A document/UI close can be part of ordinary navigation (for example,
    -- returning to the file manager). Invalidate this instance's work, but
    -- never cancel another FileManager/ReaderUI instance's active tasks.
    self._pre_download_generation = (self._pre_download_generation or 0) + 1
    self:cancelProgressLookupIfOwned()
    cancelReaderNavigationTask(self)
    _state.pre_download_triggered = false
    _state.pre_downloading = false
    if Async and Async.cancel_owned then
        Async.cancel_owned(self, self._progress_upload_handle)
    end
    self:closeAllBusy()
    self:_closeMenus()
end

function FanQiePlugin:onExit()
    if self._exiting then return end
    self._exiting = true
    self._pre_download_generation = (self._pre_download_generation or 0) + 1
    require("fanqie.progress_sync").cancel_all_navigation()
    cancelReaderNavigationTask(self)
    self._progress_lookup_request = nil
    rawset(self, "_progress_lookup_handle", nil)
    _state.pre_download_triggered = false
    _state.pre_downloading = false
    if Async then
        if Async.begin_shutdown then
            Async.begin_shutdown()
        elseif Async.cancel_all then
            Async.cancel_all(nil, true)
        end
    end
    self:closeAllBusy()
end

function FanQiePlugin:onRestart()
    self:onExit()
end

function FanQiePlugin:onRequestPowerOff()
    self:onExit()
end

function FanQiePlugin:onPowerOff()
    self:onExit()
end

function FanQiePlugin:onReboot()
    self:onExit()
end

function FanQiePlugin:onCloseWidget()
    self:cancelProgressLookupIfOwned()
    cancelReaderNavigationTask(self)
    if Async and Async.cancel_owned then
        Async.cancel_owned(self, self._progress_upload_handle)
    end
    self:closeAllBusy()
    self:_closeMenus()
end

function FanQiePlugin:onShowFanQieToc()
    if not (_state.current_book and _state.current_chapters) then
        return false
    end
    if not self:isCurrentDocFanqie() then
        return false
    end
    if not self.patches_ok then
        Patches.install()
        self.patches_ok = true
    end

    -- 单文档模式：目录照常能打开（点某一章会回到逐章路径），但不要按章回传进度
    if not isSingleDocumentMode() and not self._exiting then
        self:syncCurrentProgress()
    end
    -- Reuse showChapterListing so the reader-side TOC also gets the
    -- persistent catalog cache and the refresh button.
    self:showChapterListing(_state.current_book)
    return true
end

function FanQiePlugin:onShowFanQieBookshelf()
    if not (self.ui and self.ui.document) then
        self:showBookshelf()
    end
    return true
end

-- ===========================================================================
-- Cache management
-- ===========================================================================

function FanQiePlugin:getCacheMenuItems()
    local items = {}
    local stats = self.settings:get_cache_stats()
    local size_mb = stats.total_size / (1024 * 1024)

    table.insert(items, {
        text = string.format(_("缓存统计: %d 本书, %d 章节, %.1f MB"), stats.book_count, stats.chapter_count, size_mb),
        enabled_func = function() return false end,
    })
    table.insert(items, {
        text = _("查看缓存目录"),
        keep_menu_open = true,
        callback = function()
            local dir = self.settings:get_download_dir()
            local FileManager = require("apps/filemanager/filemanager")
            local RUI = require("apps/reader/readerui")
            if RUI and RUI.instance then
                RUI.instance:onClose()
                UIManager:scheduleIn(0.1, function()
                    FileManager:showFiles(dir)
                end)
            else
                FileManager:showFiles(dir)
            end
        end,
    })
    table.insert(items, {
        text = _("刷新章节缓存"),
        keep_menu_open = true,
        callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("确定刷新章节缓存?\n下次打开书籍时将重新获取最新章节列表。"),
                ok_text = _("刷新"),
                cancel_text = _("取消"),
                ok_callback = function()
                    _state.invalidateAllCache()
                    self:clearShelfCache()
                    UIManager:show(InfoMessage:new{
                        text = _("章节缓存已刷新"),
                    })
                end,
            })
        end,
    })
    table.insert(items, {
        text = _("清除全部缓存"),
        keep_menu_open = true,
        callback = function()
            UIManager:show(ConfirmBox:new{
                text = string.format(_("确定清除所有番茄小说缓存?\n%d 本书, %d 章节将被删除。"), stats.book_count, stats.chapter_count),
                ok_text = _("清除"),
                cancel_text = _("取消"),
                ok_callback = function()
                    self.settings:clear_all_cache()
                    self:clearShelfCache()
                    _state.invalidateAllCache()
                    UIManager:show(InfoMessage:new{
                        text = _("缓存已清除"),
                    })
                end,
            })
        end,
    })
    return items
end

-- ===========================================================================
-- Download management
-- ===========================================================================

function FanQiePlugin:showDownloadManager()
    local self_ref = self
    local dialog
    -- 定时刷新控制标志（Menu 关闭后停止刷新）
    local refresh_active = true

    -- 调试日志
    local task = _state.getDownloadTask()
    local history = _state.getDownloadHistory()
    if Log and Log.info then
        Log.info("[DownloadMgr] open: task=" .. tostring(task and task.book_title or "nil")
            .. " task_status=" .. tostring(task and task.status or "nil")
            .. " history_count=" .. tostring(#history))
    end

    -- 构建进度条文本（墨水屏友好的纯文本进度条）
    local function buildProgressText(current, total)
        if not total or total <= 0 then return "0%" end
        local pct = math.floor((current or 0) / total * 100)
        -- 10 格进度条，每格代表 10%
        local filled = math.floor(pct / 10)
        local bar = string.rep("█", filled) .. string.rep("░", 10 - filled)
        return string.format("%s %d%% (%d/%d)", bar, pct, current or 0, total)
    end

    -- 构建 Menu items
    local function buildItems()
        local items = {}
        local task = _state.getDownloadTask()
        if Log and Log.info then
            Log.info("[DownloadMgr] buildItems: task=" .. tostring(task and task.book_title or "nil")
                .. " status=" .. tostring(task and task.status or "nil"))
        end

        -- 当前下载任务
        if task and task.status == "downloading" then
            table.insert(items, {
                text = T(_("正在下载: 《%1》"), task.book_title or task.book_id or "未知"),
                enabled_func = function() return false end,
            })
            table.insert(items, {
                text = buildProgressText(task.current, task.total),
                enabled_func = function() return false end,
            })
            if task.chapter and task.chapter ~= "" then
                table.insert(items, {
                    text = T(_("当前: %1"), task.chapter),
                    enabled_func = function() return false end,
                    separator = true,
                })
            else
                table.insert(items, { text = "", separator = true })
            end
            table.insert(items, {
                text = _("取消下载"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = T(_("确定取消《%1》的下载?"), task.book_title or "未知"),
                        ok_text = _("确定"),
                        cancel_text = _("取消"),
                        ok_callback = function()
                            _state.clearDownloadTask()
                            self_ref:showInfo(_("已取消下载"))
                            -- 刷新列表
                            if dialog and dialog.updateItems then
                                dialog.item_table = buildItems()
                                dialog:updateItems()
                            end
                        end,
                    })
                end,
            })
            table.insert(items, { text = "", separator = true })
        else
            table.insert(items, {
                text = _("当前无下载任务"),
                enabled_func = function() return false end,
            })
            table.insert(items, { text = "", separator = true })
        end

        -- 历史下载记录
        local history = _state.getDownloadHistory()
        if #history > 0 then
            table.insert(items, {
                text = _("最近下载记录:"),
                enabled_func = function() return false end,
            })
            for i, h in ipairs(history) do
                local status_text = h.status == "completed" and _("完成")
                    or (h.status == "interrupted" and _("中断") or _("取消"))
                local time_str = h.end_time and os.date("%m-%d %H:%M", h.end_time) or ""
                table.insert(items, {
                    text = T(_("《%1》 - %2 %3"), h.book_title or h.book_id or "未知", status_text, time_str),
                    enabled_func = function() return false end,
                })
            end
            table.insert(items, { text = "", separator = true })
            table.insert(items, {
                text = _("清空历史记录"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("确定清空所有下载历史记录?"),
                        ok_text = _("确定"),
                        cancel_text = _("取消"),
                        ok_callback = function()
                            _state.clearDownloadHistory()
                            self_ref:showInfo(_("已清空历史记录"))
                            if dialog and dialog.updateItems then
                                dialog.item_table = buildItems()
                                dialog:updateItems()
                            end
                        end,
                    })
                end,
            })
        end

        if Log and Log.info then
            Log.info("[DownloadMgr] buildItems: items_count=" .. tostring(#items))
        end
        return items
    end

    dialog = Menu:new{
        title = _("下载管理"),
        item_table = buildItems(),
        is_borderless = true,
        is_popout = false,
        close_callback = function()
            refresh_active = false
            _state.active_menu = nil
        end,
    }
    _state.active_menu = dialog
    UIManager:show(dialog)

    -- 定时刷新当前下载进度（2秒间隔，墨水屏友好）
    local function refreshProgress()
        if not refresh_active then return end
        if not dialog then return end

        local task = _state.getDownloadTask()
        if task and task.status == "downloading" then
            -- 有下载任务，刷新列表
            dialog.item_table = buildItems()
            if dialog.updateItems then
                dialog:updateItems()
            end
            -- 继续定时刷新
            UIManager:scheduleIn(2, refreshProgress)
        else
            -- 下载完成或取消，最后刷新一次
            dialog.item_table = buildItems()
            if dialog.updateItems then
                dialog:updateItems()
            end
        end
    end

    -- 如果有下载任务，启动定时刷新
    local task = _state.getDownloadTask()
    if task and task.status == "downloading" then
        UIManager:scheduleIn(2, refreshProgress)
    end
end

function FanQiePlugin:getCacheSizeMB()
    local total = 0
    local dir = self.settings:get_download_dir()
    local ok = pcall(function()
        local function walk(path)
            for entry in lfs.dir(path) do
                if entry ~= "." and entry ~= ".." then
                    local full = path .. "/" .. entry
                    local attr = lfs.attributes(full)
                    if attr then
                        if attr.mode == "directory" then
                            walk(full)
                        else
                            total = total + attr.size
                        end
                    end
                end
            end
        end
        walk(dir)
    end)
    return total / (1024 * 1024)
end

function FanQiePlugin:clearAllCache()
    local dir = self.settings:get_download_dir()
    if not dir then
        self:showInfo(_("下载目录未设置"))
        return
    end

    local ProgressWidget = require("ui/widget/progresswidget")
    local progress = ProgressWidget:new{
        width = Screen:getWidth() - 100,
        height = 8,
    }
    local progress_dialog = InfoMessage:new{
        text = _("正在清除缓存..."),
        timeout = 0,
        dismissable = false,
        icon = "info",
        additional_widgets = { progress },
    }
    UIManager:show(progress_dialog)

    local total_files = 0
    local function count_files(path)
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                local full = path .. "/" .. entry
                local attr = lfs.attributes(full)
                if attr then
                    if attr.mode == "directory" then
                        count_files(full)
                    end
                    total_files = total_files + 1
                end
            end
        end
    end
    count_files(dir)

    local removed_count = 0
    local function remove_tree(path)
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                local full = path .. "/" .. entry
                local attr = lfs.attributes(full)
                if attr then
                    if attr.mode == "directory" then
                        remove_tree(full)
                        lfs.rmdir(full)
                    else
                        os.remove(full)
                    end
                    removed_count = removed_count + 1
                    if total_files > 0 then
                        progress:setProgress(removed_count / total_files)
                    end
                    UIManager:forceRePaint()
                end
            end
        end
    end

    pcall(remove_tree, dir)
    UIManager:close(progress_dialog)
    self:showInfo(string.format(_("缓存已清除\n共删除 %d 个文件"), removed_count))
end

-- ===========================================================================
-- Book opening (from bookshelf or direct)
-- ===========================================================================

-- 用缓存目录进入阅读（离线模式或网络获取失败时的回退路径）
function FanQiePlugin:_openBookWithCache(book, cached_chapters)
    if not cached_chapters or #cached_chapters == 0 then return end
    require("fanqie.progress_sync").begin(self, book.book_id, cached_chapters, nil)
    self._skip_progress_lookup_for = tostring(book.book_id)
    UIManager:scheduleIn(0.1, function()
        getCachedChapters(self, book)
    end)
    -- 从 book.item_id（书架中的上次阅读章节）找起始索引
    local start_index = 1
    if book.item_id then
        local target_item_id = tostring(book.item_id)
        for idx, ch in ipairs(cached_chapters) do
            if tostring(ch.itemId or ch.item_id) == target_item_id then
                start_index = idx
                break
            end
        end
    end
    -- 如果上次阅读的章节没有缓存，向后找第一个有缓存的章节
    local chapter_cache = Content.load_cache_index(self.settings, book.book_id)
    if chapter_cache then
        local start_item_id = tostring(cached_chapters[start_index].itemId or cached_chapters[start_index].item_id or "")
        if not chapter_cache[start_item_id] then
            if Log then Log.info("openBook: last read chapter not cached, finding next cached") end
            for idx = start_index, #cached_chapters do
                local item_id = tostring(cached_chapters[idx].itemId or cached_chapters[idx].item_id or "")
                if chapter_cache[item_id] then
                    start_index = idx
                    break
                end
            end
        end
    end
    if Log then Log.info("openBookWithCache: start_index=" .. start_index) end
    -- 缓存里的章节够多时打开组装好的整书 EPUB；否则（或组装失败）走逐章 HTML
    if self:tryOpenWholeBookEpub(book, cached_chapters, start_index) then return end
    self:openChapter(book, cached_chapters, start_index)
end

local function progress_timestamp(record)
    if type(record) ~= "table" then return nil end
    local seconds = tonumber(record.read_timestamp)
    local millis = tonumber(record.read_timestamp_ms)
    if seconds and millis then return math.max(seconds * 1000, millis) end
    if seconds then return seconds * 1000 end
    if millis then return millis end
end

function FanQiePlugin:resolveOpeningProgress(app_snapshot, web_progress, pull_progress, book_id)
    if not pull_progress then return nil end
    local app_record = app_snapshot and app_snapshot.ok and app_snapshot.record or nil
    local wanted = book_id and tostring(book_id)
        or (app_record and app_record.book_id and tostring(app_record.book_id))
    if app_record and wanted and app_record.book_id
        and tostring(app_record.book_id) ~= wanted then
        app_record = nil
    end
    local web_record
    for _, record in ipairs(Progress.records(web_progress or {})) do
        if Progress.item_id(record)
            and (not wanted or tostring(Progress.book_id(record)) == wanted) then
            web_record = record
            break
        end
    end

    local selected = app_record
    if web_record then
        local app_time = progress_timestamp(app_record)
        local web_time = progress_timestamp(web_record)
        if not selected or (app_time and web_time and web_time > app_time) then
            selected = web_record
        end
    end
    if not selected or not Progress.item_id(selected) then return nil end
    return { code = 0, data = { selected } }
end

function FanQiePlugin:openBook(book)
    -- Sessions live in progress_sync's shared coordinator; do not clear another
    -- ReaderUI/FileManager instance's in-flight upload here.
    if not self.patches_ok then
        Patches.install()
        self.patches_ok = true
    end
    local Sync = require("fanqie.progress_sync")

    -- 先尝试目录缓存（本地 IO，不阻塞）
    local cached_chapters = Content.load_catalog_cache(self.settings, book.book_id)
    local has_cache = cached_chapters and #cached_chapters > 0
    local network_available = self:checkNetwork()

    -- 无缓存 + 无网络：这次选择无法受理，不能使仍在执行的旧导航失效。
    if not has_cache and not network_available then
        return
    end

    -- From this point the new book selection is accepted. Supersede the shared
    -- lookup generation exactly once; rejected offline opens stay harmless.
    local navigation_generation = self:cancelProgressLookup()
    _state.current_book = book

    local function navigateWhenDownloadLockIsFree(run)
        retireObsoleteReaderNavigation()
        if not _state.is_downloading then
            run()
            return
        end

        local waits = 0
        local function retry()
            if self._exiting
                or not Sync.navigation_is_current(navigation_generation) then
                return
            end
            if _state.is_downloading then
                waits = waits + 1
                if waits > 300 then
                    self:showInfo(_("下载仍在进行，稍后请重新打开书籍"))
                    return
                end
                UIManager:scheduleIn(0.2, retry)
                return
            end
            run()
        end
        retry()
    end

    -- 有缓存 + 无网络：离线模式，直接用缓存打开，跳过云端进度同步
    if has_cache and not network_available then
        if Log then Log.info("openBook: offline mode, using cached chapters") end
        navigateWhenDownloadLockIsFree(function()
            self:_openBookWithCache(book, cached_chapters)
        end)
        return
    end

    -- 有网络（无论是否有缓存）：子进程获取目录（缓存未命中时）+ 阅读进度
    local busy_task = {
        owner = self,
        kind = "open_book",
        generation = navigation_generation,
    }
    self:showBusy(_("正在获取目录..."), busy_task)
    local client = self.client
    local settings = self.settings
    local book_id = book.book_id
    local sync_settings = settings:get("sync", {})
    local pull_progress = sync_settings.pull_on_open ~= false
    local upload_enabled = sync_settings.upload_enabled ~= false

    busy_task.handle = Async.run(function()
        -- 子进程：始终拉取最新目录（有缓存也刷新，获取新章节）；按设置拉取阅读进度
        local b = { book_id = book_id }
        local fetched = Content.fetch_catalog(client, b)
        local sync_snapshot = nil
        if upload_enabled or pull_progress then
            local ok_s, records = pcall(client.fetch_app_read_progress, client, { tostring(book_id) })
            if ok_s then sync_snapshot = { ok = true, record = records[1] } end
        end
        local web_progress = nil
        if pull_progress then
            local ok_p, result = pcall(function()
                return client:fetch_read_progress({ book_id }, { supplement_app = false })
            end)
            if ok_p then web_progress = result end
        end
        -- 多值打包成 table（Async.run work_func 只能返回单值）
        return {
            chapters = fetched,
            app_snapshot = sync_snapshot,
            web_progress = web_progress,
        }
    end, function(ok, result, err)
        -- Each openBook request owns a distinct widget. Close it even when the
        -- navigation generation is stale so a late request cannot leak a
        -- dialog or affect the newer request's busy state.
        self:closeBusy(busy_task)
        if self._exiting
            or not Sync.navigation_is_current(navigation_generation) then
            return
        end
        if not ok or type(result) ~= "table" then
            -- 获取失败：有缓存则回退到缓存进入阅读
            if has_cache then
                if Log then Log.warn("openBook: fetch failed, fallback to cached chapters") end
                navigateWhenDownloadLockIsFree(function()
                    self:_openBookWithCache(book, cached_chapters)
                end)
                return
            end
            self:showError(T(_("获取目录失败:\n%1"), display_error(err or result)))
            return
        end

        -- 优先用子进程新拉取的目录，回退到缓存
        local chapters = result.chapters or (has_cache and cached_chapters or nil)
        if not chapters or #chapters == 0 then
            -- 新目录为空（可能 cookie 过期）：有缓存则回退
            if has_cache then
                if Log then Log.warn("openBook: fetched empty chapters, fallback to cache") end
                navigateWhenDownloadLockIsFree(function()
                    self:_openBookWithCache(book, cached_chapters)
                end)
                return
            end
            self:showInfo(_("未获取到章节"))
            return
        end

        -- 持久化新拉取的目录（缓存命中时不重复写）
        if result.chapters and #result.chapters > 0 then
            Content.save_catalog_cache(settings, book_id, result.chapters)
            _state.setDirectoryCache(book_id, result.chapters)
        end

        UIManager:scheduleIn(0.1, function()
            getCachedChapters(self, book)
        end)

        if upload_enabled then
            Sync.begin(self, book_id, chapters, result.app_snapshot)
        else
            Sync.begin(self, book_id, chapters, nil)
        end
        if upload_enabled and (not result.app_snapshot or result.app_snapshot.ok ~= true) then
            self:showInfo(_("未能核对官方进度，本次阅读暂不上传。联网后请重新打开书籍。"))
        end
        -- 从云端进度中找到起始章节
        local start_index = 1
        local progress_matched = false
        local selected_progress = self:resolveOpeningProgress(
            result.app_snapshot, result.web_progress, pull_progress, book_id)
        if selected_progress and Progress then
            for _, item in ipairs(Progress.records(selected_progress)) do
                if tostring(Progress.book_id(item)) == tostring(book_id) then
                    local target_item_id = Progress.item_id(item)
                    if target_item_id then
                        for idx, ch in ipairs(chapters) do
                            if tostring(ch.itemId or ch.item_id) == tostring(target_item_id) then
                                start_index = idx
                                progress_matched = true
                                break
                            end
                        end
                    end
                    break
                end
            end
        end

        -- 云端进度未命中当前书籍时，回退到 book.item_id（书架中的上次阅读章节）
        if not progress_matched and book.item_id then
            local target_item_id = tostring(book.item_id)
            for idx, ch in ipairs(chapters) do
                if tostring(ch.itemId or ch.item_id) == target_item_id then
                    start_index = idx
                    break
                end
            end
            if start_index > 1 and Log then
                Log.info("openBook: cloud progress miss, fallback to book.item_id, start_index=" .. start_index)
            end
        end

        if start_index > #chapters then
            start_index = 1
        end

        navigateWhenDownloadLockIsFree(function()
            self._skip_progress_lookup_for = tostring(book_id)
            -- 缓存里的章节够多时打开组装好的整书 EPUB；否则（或组装失败）走逐章 HTML
            if self:tryOpenWholeBookEpub(book, chapters, start_index) then return end
            -- openBook already attempted the authoritative lookup, including the
            -- failed/offline-capability case. Enter the common reader path without
            -- issuing the same App request a second time.
            self:openChapter(book, chapters, start_index)
        end)
    end, {
        owner = self,
        kind = "open_book",
        on_cancel = function()
            self:closeBusy(busy_task)
        end,
        poll_interval = 0.3,
        timeout = 60,
    })
end

-- ===========================================================================
-- UI helpers
-- ===========================================================================

local function busyWidgetRegistry(plugin)
    local widgets = rawget(plugin, "_busy_widgets")
    if type(widgets) ~= "table" then
        widgets = {}
        rawset(plugin, "_busy_widgets", widgets)
    end
    local order = rawget(plugin, "_busy_widget_order")
    if type(order) ~= "table" then
        order = {}
        rawset(plugin, "_busy_widget_order", order)
    end
    return widgets, order
end

local LEGACY_BUSY_OWNER = {}

local function latestBusyWidget(widgets, order)
    for index = #order, 1, -1 do
        local owner = order[index]
        local widget = widgets[owner]
        if widget then return widget end
        table.remove(order, index)
    end
end

function FanQiePlugin:hasBusy(owner)
    if owner == nil then owner = LEGACY_BUSY_OWNER end
    local widgets = rawget(self, "_busy_widgets")
    return type(widgets) == "table" and widgets[owner] ~= nil
end

function FanQiePlugin:showBusy(text, owner)
    if owner == nil then owner = LEGACY_BUSY_OWNER end
    self:closeBusy(owner)

    local widgets, order = busyWidgetRegistry(self)
    local widget = InfoMessage:new{ text = text, norefresh = true }
    rawset(widget, "_fanqie_busy_owner", owner)
    widgets[owner] = widget
    order[#order + 1] = owner
    self._busy_msg = widget
    UIManager:show(widget)
    UIManager:forceRePaint()
    return widget
end

function FanQiePlugin:closeBusy(owner)
    if owner == nil then owner = LEGACY_BUSY_OWNER end
    local widgets, order = busyWidgetRegistry(self)
    local widget = widgets[owner]
    widgets[owner] = nil
    for index = #order, 1, -1 do
        if order[index] == owner then table.remove(order, index) end
    end
    if not widget then return end
    UIManager:close(widget)
    if self._busy_msg == widget then
        self._busy_msg = latestBusyWidget(widgets, order)
    end
end

function FanQiePlugin:closeAllBusy()
    local widgets, order = busyWidgetRegistry(self)
    local pending = {}
    for _, owner in ipairs(order) do
        if widgets[owner] then
            pending[#pending + 1] = widgets[owner]
            widgets[owner] = nil
        end
    end
    for owner in pairs(widgets) do widgets[owner] = nil end
    for index = #order, 1, -1 do order[index] = nil end
    self._busy_msg = nil
    for _, widget in ipairs(pending) do
        UIManager:close(widget)
    end
end

function FanQiePlugin:showInfo(text)
    UIManager:show(InfoMessage:new{ text = text })
end

function FanQiePlugin:showError(text)
    UIManager:show(InfoMessage:new{ text = text, norefresh = false })
end

return FanQiePlugin
