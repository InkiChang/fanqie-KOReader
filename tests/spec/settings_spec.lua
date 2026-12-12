local T = require("tap")

local previous_preload = package.preload["luasettings"]
local previous_loaded = package.loaded["luasettings"]
local previous_settings = package.loaded["fanqie.settings"]
local previous_state = package.loaded["fanqie.settings_state"]
local previous_upload_enabled = previous_state and previous_state.upload_enabled
local stores = {}
package.preload["luasettings"] = function()
    local M = {}
    function M:open(path)
        local data = stores[path] or {}
        stores[path] = data
        local obj = { data = data }
        function obj:has(key) return self.data[key] ~= nil end
        function obj:readSetting(key, default)
            if self.data[key] == nil then return default end
            return self.data[key]
        end
        function obj:saveSetting(key, value) self.data[key] = value end
        function obj:flush() end
        return obj
    end
    return M
end
package.loaded["luasettings"] = nil
package.loaded["fanqie.settings"] = nil
local Settings = require("fanqie.settings")

local function new_settings()
    stores = {}
    local s = Settings:new()
    return s
end

T.test("config sync opt-out applies when persisted settings are empty", function(t)
    local s = new_settings()
    local ok = s:apply_config({ sync = { upload_enabled = false } })
    t:ok(ok)
    t:eq(s:get("sync").upload_enabled, false)
end)

T.test("partial persisted sync table does not hide config opt-out", function(t)
    local s = new_settings()
    s.store.data.sync = { pull_on_open = false }
    s:apply_config({ sync = { upload_enabled = false } })
    t:eq(s:get("sync").upload_enabled, false)
    t:eq(s:get("sync").pull_on_open, false)
end)

T.test("normal config preserves explicit user preference while force reload replaces it", function(t)
    local s = new_settings()
    local sync = s:get("sync")
    sync.upload_enabled = true
    s:set("sync", sync)
    s:apply_config({ sync = { upload_enabled = false } })
    t:eq(s:get("sync").upload_enabled, true)
    s:apply_config({ sync = { upload_enabled = false } }, { force = true })
    t:eq(s:get("sync").upload_enabled, false)
end)

T.test("upload opt-out is shared across cached Settings instances", function(t)
    local first = new_settings()
    local second = Settings:new()
    second.store.data = { sync = { upload_enabled = true } }
    local sync = first:get("sync")
    sync.upload_enabled = false
    first:set("sync", sync)
    t:eq(second:get("sync").upload_enabled, true,
        "the old instance still has its cached table")
    t:eq(second:is_upload_enabled(), false,
        "runtime upload state must not depend on the cached table")
    t:eq(Settings.is_upload_enabled(), false)
end)

T.test("a stale cached table cannot revive upload state during config reload", function(t)
    local s = new_settings()
    s:set_upload_enabled(false)
    s.store.data.sync = {
        upload_enabled = true,
        pull_on_open = false,
    }
    s:apply_config({ sync = { pull_on_open = true } })
    t:eq(s:get("sync").upload_enabled, false)
    t:eq(s:get("sync").pull_on_open, false,
        "an explicit persisted preference still wins over normal config")
end)

T.test("partial cache and shelf tables distinguish raw values from defaults", function(t)
    local s = new_settings()
    s.store.data.cache = { show_annotations = false }
    s.store.data.shelf = { sort_order = "title_asc" }
    s:apply_config({ cache = { pre_download_chapters = 10 } })
    t:eq(s:get("cache").pre_download_chapters, 10)
    t:eq(s:get("cache").show_annotations, false)
    s:apply_config({ cache = { pre_download_chapters = 3 } })
    t:eq(s:get("cache").pre_download_chapters, 10)
    s:apply_config({ shelf = { sort_order = "time_desc" } })
    t:eq(s:get("shelf").sort_order, "title_asc")
end)

package.preload["luasettings"] = previous_preload
package.loaded["luasettings"] = previous_loaded
package.loaded["fanqie.settings"] = previous_settings
if previous_state then
    previous_state.upload_enabled = previous_upload_enabled
else
    package.loaded["fanqie.settings_state"] = nil
end
