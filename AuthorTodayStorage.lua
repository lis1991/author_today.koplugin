--[[
AuthorTodayStorage.lua — настройки, манифест скачанных книг и кеш плагина
author_today.koplugin.

Настройки и манифест — в LuaSettings-файле {settings dir}/author_today.lua:
  - учётные данные аккаунта (логин/пароль/токен/cookies);
  - глобальные настройки (полки, режим обновления, картинки, автосинк, папка);
  - манифест скачанных книг works = { [workId] = {...} }.

Per-book переопределения (update_mode / add_cover / add_images) хранятся в записи
книги: если не заданы, берётся глобальный параметр (см. workSetting).

Кеш скачивания (временные данные, см. getCacheDir):
  {cache}/{workId}/{chapterId}.html.cache — HTML скачанных глав (расширение
      .html.cache, а не .html: сканеры книг PocketBook считали служебные
      файлы «новыми книгами»);
  {cache}/{workId}/cover.img       — обложка;
  {cache}/{workId}/meta.json       — метаданные глав для сверки обновлений:
      { [chapterId] = { crc32, update_time, text_length, title } } —
      crc32 скачанного HTML и время последнего изменения главы на сайте.

FB2-книги (готовый результат) лежат в обычной папке загрузки —
см. getDownloadFolder.

Файловые помощники (ensureDir/writeFile/readFile/isDir/listDir/removeDir)
— единственная точка файловых операций плагина: main.lua и остальные
модули используют их, а не собственные копии.
]]

local DataStorage_ok, DataStorage = pcall(require, "datastorage")
local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")

local ATUtils = require("ATUtils")
local logger = ATUtils.logger

local AuthorTodayStorage = {
    SETTINGS_FILE = "author_today.lua",
    defaults = {
        version = 1,
        login = "",
        password = "",
        api_token = "",
        api_token_expires = nil,     -- срок действия api_token (ISO, AccessToken.expires)
        trusted_code = "",
        user_id = nil,
        user_name = nil,
        cookies = {},
        shelves = { Reading = true, Saved = true, Finished = false, Marked = true },
        library_api_sync = nil,      -- ISO-время последнего diff-обновления библиотеки
        update_mode = "incremental", -- глобальный режим: "incremental" | "full"
        add_cover = true,            -- глобально качать обложку
        add_images = false,          -- глобально качать картинки в главах
        autosync = false,            -- автосинхронизация при старте KOReader
        push_reading_status = true,  -- отправлять позицию/полку чтения на сервер при синхронизации
        request_delay = 0.8,         -- пауза между HTTP-запросами, сек
        download_folder = nil,       -- вычисляется лениво (см. getDownloadFolder)
        works = {},                  -- манифест скачанных книг
        library_cache = nil,         -- { works = {...}, cached_at = os.time() } — список библиотеки для браузера
        genres_cache = nil,          -- { fetched_at, items = { {id, title} } } — каталог жанров /v1/work/genres
        selected_works = {},         -- { [workId] = true } — отметки «синхронизировать отмеченные»
        library_last_sync = nil,
    },
}

-- Каталог для файлов вне KOReader (тесты): TMPDIR или /tmp.
local function tmpRoot()
    return os.getenv("TMPDIR") or "/tmp"
end

local function settingsPath()
    if DataStorage_ok then
        return DataStorage:getSettingsDir() .. "/" .. AuthorTodayStorage.SETTINGS_FILE
    end
    return tmpRoot() .. "/author_today.lua"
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
    self:saveSetting(key, value)
    self:flush()
    logger.dbg("author_today.koplugin: setting saved:", key)
end

-- Теми же данными, но без записи файла: flush() перезаписывает ВЕСЬ файл
-- настроек (вместе с library_cache на сотни/тысячи книг) — в цикле синхронизации
-- это мегабайты на каждую книгу. Вызывающий код сбрасывает файл один раз в конце.
function AuthorTodayStorage:saveSetting(key, value)
    self:open():saveSetting(key, value)
end

function AuthorTodayStorage:flush()
    self:open():flush()
end

-- ------------------------------------------------------------------
-- Манифест скачанных книг
-- ------------------------------------------------------------------

function AuthorTodayStorage:getWork(work_id)
    local works = self:read("works") or {}
    return works[tostring(work_id)]
end

-- no_flush = true — не писать файл настроек (пакетная запись в syncWorksList).
function AuthorTodayStorage:saveWork(work, no_flush)
    local works = self:read("works") or {}
    works[tostring(work.id)] = work
    if no_flush then self:saveSetting("works", works) else self:write("works", works) end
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
            folder = tmpRoot() .. "/author.today"
        end
    end
    return folder
end

--[[
Позиция чтения файла в KOReader — из sidecar-настроек документа (DocSettings:
{koreader}/settings/… или <book>.sdr), сам документ не открывается и не меняется.
Возвращает { percent = 0..1, pages?, last_page? } или nil, если файл ещё не
открывали / sidecar нет / KOReader-модуль недоступен (тесты).
percent_finished сохраняет ReaderView при каждом обновлении позиции.
]]
function AuthorTodayStorage:readLocalProgress(path)
    if type(path) ~= "string" or path == "" then return nil end
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or type(DocSettings) ~= "table" or type(DocSettings.open) ~= "function" then
        return nil
    end
    local ok_open, settings = pcall(DocSettings.open, DocSettings, path)
    if not ok_open or type(settings) ~= "table" then return nil end
    local ok_read, percent = pcall(settings.readSetting, settings, "percent_finished")
    if not ok_read or type(percent) ~= "number" then return nil end
    local _, pages = pcall(settings.readSetting, settings, "doc_pages")
    local _, last_page = pcall(settings.readSetting, settings, "last_page")
    return { percent = percent, pages = tonumber(pages), last_page = tonumber(last_page) }
end

--[[
Когда позицию меняли в последний раз — время изменения sidecar-файла (os.time).
Это честный «локальный» штамп для правила «самый свежий»: KOReader перезаписывает
sidecar при каждом закрытии книги/обновлении позиции, документ не открывается.
Даже простое «открыл и закрыл» обновляет штамп, но лишнюю отправку удерживает
правило «процент должен измениться» — см. syncReadingStatus в main.lua.
]]
function AuthorTodayStorage:localProgressTimestamp(path)
    if type(path) ~= "string" or path == "" then return nil end
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or type(DocSettings) ~= "table"
        or type(DocSettings.findSidecarFile) ~= "function" then
        return nil
    end
    local ok_file, sidecar = pcall(DocSettings.findSidecarFile, DocSettings, path)
    if not ok_file or type(sidecar) ~= "string" then return nil end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs or type(lfs) ~= "table" then return nil end
    local ok_attr, mtime = pcall(lfs.attributes, sidecar, "modification")
    if not ok_attr or type(mtime) ~= "number" then return nil end
    return mtime
end

--[[
Принять позицию с сервера: записать её в sidecar книги. Сам файл книги не
открывается и не меняется — lossless. Пишем:
  - percent_finished — доля 0..1 (статистика, статус книги, вёрстка не трогается);
  - last_percent     — тот же 0..1; это путь восстановления позиции CRE-документов
                       (FB2), когда last_xpointer отсутствует (см. ReaderRolling:
                       onReadSettings). Xpointer офлайн построить нельзя, поэтому
                       точный путь — через проценты: crengine прыгнет на ближайшую
                       позицию, при закрытии книги сохранит точный last_xpointer
                       и сам удалит устаревший last_percent;
  - last_xpointer    — удаляем, иначе KOReader восстановил бы СТАРУЮ позицию,
                       а не серверную.
Возвращает true при успехе, nil при неудаче (нет KOReader-модулей — тесты).
]]
function AuthorTodayStorage:writeLocalProgress(path, fraction)
    if type(path) ~= "string" or path == "" then return nil end
    fraction = tonumber(fraction)
    if not fraction or fraction < 0 or fraction > 1 then return nil end
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or type(DocSettings) ~= "table" or type(DocSettings.open) ~= "function" then
        return nil
    end
    local ok_open, settings = pcall(DocSettings.open, DocSettings, path)
    if not ok_open or type(settings) ~= "table"
        or type(settings.saveSetting) ~= "function" then
        return nil
    end
    local ok_write = pcall(function()
        settings:saveSetting("percent_finished", fraction)
        settings:saveSetting("last_percent", fraction)
        if settings.delSetting then settings:delSetting("last_xpointer") end
        settings:flush()
    end)
    if not ok_write then return nil end
    return true
end

-- ------------------------------------------------------------------
-- Файловые помощники (общие для всего плагина)
-- ------------------------------------------------------------------

-- Каталог для временных данных вне KOReader (тесты).
function AuthorTodayStorage:tmpRoot()
    return tmpRoot()
end

--[[
Создаёт каталог со всеми промежуточными уровнями.
В KOReader — util.makePath (если доступен), иначе lfs.mkdir по уровням;
вне KOReader (тесты) — mkdir -p.
]]
function AuthorTodayStorage:ensureDir(path)
    local util_ok, util = pcall(require, "util")
    if util_ok and util and util.makePath then
        util.makePath(path)
        return true
    end
    if lfs_ok then
        local parts = {}
        for part in path:gmatch("[^/]+") do parts[#parts + 1] = part end
        local current = path:sub(1, 1) == "/" and "" or nil
        for _, part in ipairs(parts) do
            current = current and (current .. "/" .. part) or part
            pcall(lfs.mkdir, current)
        end
        return true
    end
    -- вне KOReader и без lfs: mkdir -p
    if path and path ~= "" then
        os.execute("mkdir -p '" .. path:gsub("'", "'\\''") .. "'")
    end
    return false
end

-- Записывает байты в файл (каталог создаётся при необходимости).
-- Возвращает true или false, err.
function AuthorTodayStorage:writeFile(path, data)
    self:ensureDir(path:match("^(.*)/[^/]+") or ".")
    local file, err = io.open(path, "wb")
    if not file then return false, err end
    file:write(data)
    file:close()
    return true
end

-- Читает файл целиком; nil, если файла нет.
function AuthorTodayStorage:readFile(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    return data
end

-- Список файлов/папок каталога (без "." и ".."); nil, если каталог недоступен.
-- lfs.dir возвращает итератор, а не таблицу — собираем список вручную.
function AuthorTodayStorage:listDir(path)
    if not lfs_ok then return nil end
    local ok, iter, state = pcall(lfs.dir, path)
    if not ok or type(iter) ~= "function" then return nil end
    local list = {}
    for entry in iter, state do
        if entry ~= "." and entry ~= ".." then list[#list + 1] = entry end
    end
    return list
end

function AuthorTodayStorage:isDir(path)
    if lfs_ok then
        return lfs.attributes(path, "mode") == "directory"
    end
    return self:listDir(path) ~= nil
end

-- Рекурсивное удаление каталога (в KOReader lfs, в тестах os.remove/rm).
function AuthorTodayStorage:removeDir(path)
    local entries = self:listDir(path)
    if entries == nil then return end
    for _, entry in ipairs(entries) do
        local full = path .. "/" .. entry
        if self:isDir(full) then
            self:removeDir(full)
        else
            pcall(os.remove, full)
        end
    end
    if lfs_ok then
        pcall(lfs.rmdir, path)
    else
        os.execute("rmdir '" .. path:gsub("'", "'\\''") .. "' 2>/dev/null")
    end
end

-- ------------------------------------------------------------------
-- Кеш скачивания (временные данные: HTML глав, обложка, meta.json)
-- ------------------------------------------------------------------

-- Корневая папка кеша (semantics «temp»: можно чистить без потери книг).
function AuthorTodayStorage:getCacheDir()
    if DataStorage_ok then
        return DataStorage:getDataDir() .. "/cache/author_today"
    end
    return tmpRoot() .. "/author_today_cache"
end

function AuthorTodayStorage:getWorkCacheDir(work_id)
    return self:getCacheDir() .. "/" .. tostring(work_id)
end

--[[
Загружает meta.json книги: { [chapterId] = { crc32, update_time, text_length, title } }.
Файл может отсутствовать (старая установка) — возвращается пустая таблица.
]]
function AuthorTodayStorage:loadWorkMeta(work_id)
    local raw = self:readFile(self:getWorkCacheDir(work_id) .. "/meta.json")
    if not raw then return {} end
    local ok, decoded = pcall(ATUtils.json.decode, raw)
    if not ok or type(decoded) ~= "table" or type(decoded.chapters) ~= "table" then
        return {}
    end
    return decoded.chapters
end

function AuthorTodayStorage:saveWorkMeta(work_id, chapters_meta)
    local dir = self:getWorkCacheDir(work_id)
    self:ensureDir(dir)
    local payload = { version = 1, work_id = tostring(work_id), saved_at = os.time(), chapters = chapters_meta or {} }
    self:writeFile(dir .. "/meta.json", ATUtils.json.encode(payload))
end

-- Удаляет кеш книги (HTML глав, обложку, meta.json).
function AuthorTodayStorage:removeWorkCache(work_id)
    self:removeDir(self:getWorkCacheDir(work_id))
end

--[[
Миграция старого кеша (HTML главы и cover.img лежали в
{download_folder}/{workId}/ рядом с книгой) в папку кеша.
Заодно строит meta.json с crc32 скачанных глав (update_time неизвестен —
изменения отслеживаются по text_length). Возвращает true, если миграция была.
]]
function AuthorTodayStorage:migrateWorkCache(work_id)
    local old_dir = self:getDownloadFolder() .. "/" .. tostring(work_id)
    local new_dir = self:getWorkCacheDir(work_id)
    if not self:isDir(old_dir) then return false end

    local meta = self:loadWorkMeta(work_id)
    local moved = false
    self:ensureDir(new_dir)
    for _, entry in ipairs(self:listDir(old_dir) or {}) do
        if entry ~= "meta.json" then
            local source = old_dir .. "/" .. entry
            local data = self:readFile(source)
            if data then
                -- главы {id}.html переименовываем в {id}.html.cache при переносе
                local chapter_id = entry:match("^(%d+)%.html$")
                local target_name = chapter_id and (chapter_id .. ".html.cache") or entry
                self:writeFile(new_dir .. "/" .. target_name, data)
                pcall(os.remove, source)
                moved = true
                if chapter_id and not meta[chapter_id] then
                    meta[chapter_id] = { crc32 = ATUtils.crc32(data) }
                end
            end
        end
    end
    -- старую папку удаляем, если опустела
    self:removeDir(old_dir)
    if moved or next(meta) ~= nil then
        self:saveWorkMeta(work_id, meta)
    end
    return moved
end

--[[
Переименовывает главы старого кеша {id}.html в {id}.html.cache: сканеры книг
(PocketBook) принимали .html-файлы кеша за книги. Вызывается при синхронизации
книги, до чтения кеша. Возвращает число переименованных файлов.
]]
function AuthorTodayStorage:migrateChapterExtensions(work_id)
    local dir = self:getWorkCacheDir(work_id)
    if not self:isDir(dir) then return 0 end
    local renamed = 0
    for _, entry in ipairs(self:listDir(dir) or {}) do
        local chapter_id = entry:match("^(%d+)%.html$")
        if chapter_id then
            local source = dir .. "/" .. entry
            local target = dir .. "/" .. chapter_id .. ".html.cache"
            if os.rename(source, target) then
                renamed = renamed + 1
            else
                -- os.rename не всегда доступен (не все сборки Lua) — копия+удаление
                local data = self:readFile(source)
                if data and self:writeFile(target, data) then
                    pcall(os.remove, source)
                    renamed = renamed + 1
                end
            end
        end
    end
    return renamed
end

return AuthorTodayStorage
