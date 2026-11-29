--[[
AuthorTodayStorage.lua — настройки и локальный манифест плагина author_today.koplugin.

Всё хранится в LuaSettings-файле {settings dir}/author_today.lua:
  - учётные данные аккаунта (логин/пароль/токен/cookies);
  - глобальные настройки (полки, режим обновления, картинки, автосинк, папка);
  - манифест скачанных книг works = { [workId] = {...} }.

Per-book переопределения (update_mode / add_cover / add_images) хранятся в записи
книги: если не заданы, берётся глобальный параметр (см. workSetting).
]]

local DataStorage_ok, DataStorage = pcall(require, "datastorage")
local logger_ok, logger = pcall(require, "logger")
if not logger_ok then logger = { dbg = function() end, err = function() end } end

local AuthorTodayStorage = {
    SETTINGS_FILE = "author_today.lua",
    defaults = {
        version = 1,
        login = "",
        password = "",
        api_token = "",
        trusted_code = "",
        user_id = nil,
        user_name = nil,
        cookies = {},
        shelves = { Reading = true, Saved = true, Finished = false },
        update_mode = "incremental", -- глобальный режим: "incremental" | "full"
        add_cover = true,            -- глобально качать обложку
        add_images = false,          -- глобально качать картинки в главах
        autosync = false,            -- автосинхронизация при старте KOReader
        request_delay = 0.8,         -- пауза между HTTP-запросами, сек
        download_folder = nil,       -- вычисляется лениво (см. getDownloadFolder)
        works = {},                  -- манифест скачанных книг
        library_cache = nil,         -- { works = {...}, cached_at = os.time() } — список библиотеки для браузера
        selected_works = {},         -- { [workId] = true } — отметки «синхронизировать отмеченные»
        library_last_sync = nil,
    },
}

local function settingsPath()
    if DataStorage_ok then
        return DataStorage:getSettingsDir() .. "/" .. AuthorTodayStorage.SETTINGS_FILE
    end
    return (os.getenv("TMPDIR") or "/tmp") .. "/author_today.lua"
end

function AuthorTodayStorage:open()
    if not self._settings then
        local LuaSettings = require("luasettings")
        self._settings = LuaSettings:open(settingsPath())
    end
    return self._settings
end

function AuthorTodayStorage:read(key, default)
    local value = self:open():readSetting(key)
    if value == nil then value = self.defaults[key] end
    if value == nil then value = default end
    return value
end

function AuthorTodayStorage:write(key, value)
    local settings = self:open()
    settings:saveSetting(key, value)
    settings:flush()
    logger.dbg("author_today.koplugin: setting saved:", key)
end

-- ------------------------------------------------------------------
-- Манифест скачанных книг
-- ------------------------------------------------------------------

function AuthorTodayStorage:getWork(work_id)
    local works = self:read("works") or {}
    return works[tostring(work_id)]
end

function AuthorTodayStorage:saveWork(work)
    local works = self:read("works") or {}
    works[tostring(work.id)] = work
    self:write("works", works)
end

function AuthorTodayStorage:removeWork(work_id)
    local works = self:read("works") or {}
    works[tostring(work_id)] = nil
    self:write("works", works)
end

-- Список книг, отсортированный по автору и названию.
function AuthorTodayStorage:listWorks()
    local works = self:read("works") or {}
    local list = {}
    for _, work in pairs(works) do list[#list + 1] = work end
    table.sort(list, function(a, b)
        if a.author ~= b.author then return (a.author or "") < (b.author or "") end
        return (a.title or "") < (b.title or "")
    end)
    return list
end

-- Множество id глав, уже находящихся в кеше.
function AuthorTodayStorage:getCachedChapterIds(work_id)
    local work = self:getWork(work_id)
    local ids = {}
    if work then
        for _, ch in ipairs(work.chapters or {}) do ids[tostring(ch.id)] = true end
    end
    return ids
end

-- ------------------------------------------------------------------
-- Per-book параметры с глобальным фолбэком
-- ------------------------------------------------------------------

function AuthorTodayStorage:workSetting(work_id, key)
    local work = self:getWork(work_id)
    if work and work[key] ~= nil then return work[key], true end
    return self:read(key), false
end

function AuthorTodayStorage:setWorkSetting(work_id, key, value)
    -- value == nil сбрасывает переопределение до глобального
    local work = self:getWork(work_id)
    if not work then return end
    work[key] = value
    self:saveWork(work)
end

function AuthorTodayStorage:getDownloadFolder()
    local folder = self:read("download_folder")
    if not folder or folder == "" then
        if DataStorage_ok then
            folder = DataStorage:getDataDir() .. "/author.today"
        else
            folder = (os.getenv("TMPDIR") or "/tmp") .. "/author.today"
        end
    end
    return folder
end

return AuthorTodayStorage
