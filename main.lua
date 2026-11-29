--[[
main.lua — точка входа KOReader-плагина author_today.koplugin.

Возможности (по образцу AO3Downloader.koplugin):
  - меню «Author.Today» в главном меню KOReader;
  - синхронизация избранного Author.Today: скачивание книг из библиотеки
    аккаунта в FB2 и обновление только новых глав;
  - per-book настройки (режим обновления, обложка, картинки) поверх глобальных;
  - список скачанных книг с действиями: открыть, обновить, перекачать, удалить;
  - скачивание книги по URL/ID вне библиотеки;
  - автосинхронизация при старте KOReader при наличии сети;
  - вход по логину+паролю (с поддержкой 2FA) или Bearer-токену.

Расшифровка и сборка FB2 повторяют логику AuthorTodayExtractor by Ox90 (MIT).
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local FFIUtil = require("ffi/util")
local T = FFIUtil.template
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local CenterContainer = require("ui/widget/container/centercontainer")
local Event = require("ui/event")
local Dispatcher = require("dispatcher")
local Trapper = require("ui/trapper")
local Screen = require("device").screen

local Client = require("AuthorTodayClient")
local Storage = require("AuthorTodayStorage")
local FB2 = require("AuthorTodayFB2")
local ATUtils = require("ATUtils")

local AuthorToday = WidgetContainer:extend{
    name = "author_today",
    is_doc_only = false,
    menu = nil,
    _autosync_scheduled = false,
}

-- ------------------------------------------------------------------
-- Файловые помощники
-- ------------------------------------------------------------------

local function dirname(path)
    return path:match("^(.*)/[^/]+") or "."
end

local function ensureDir(path)
    local ok, util = pcall(require, "util")
    if ok and util.makePath then
        util.makePath(path)
        return
    end
    -- резервный вариант: по одному уровню
    local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not lfs_ok then return end
    local parts = {}
    for part in path:gmatch("[^/]+") do parts[#parts + 1] = part end
    local current = path:sub(1, 1) == "/" and "" or nil
    for _, part in ipairs(parts) do
        current = current and (current .. "/" .. part) or part
        pcall(lfs.mkdir, current)
    end
end

local function writeFile(path, data)
    ensureDir(dirname(path))
    local file, err = io.open(path, "wb")
    if not file then return false, err end
    file:write(data)
    file:close()
    return true
end

local function readFile(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    return data
end

local function removeDirRecursively(path)
    local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not lfs_ok then return end
    local ok, entries = pcall(lfs.dir, path)
    if not ok then return end
    for _, entry in ipairs(entries or {}) do
        if entry ~= "." and entry ~= ".." then
            local full = path .. "/" .. entry
            local mode = lfs.attributes(full, "mode")
            if mode == "directory" then
                removeDirRecursively(full)
            else
                os.remove(full)
            end
        end
    end
    pcall(lfs.rmdir, path)
end

-- ------------------------------------------------------------------
-- Регистрация плагина
-- ------------------------------------------------------------------

function AuthorToday:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    -- автосинхронизация при старте KOReader; проверяем файловый менеджер
    -- в колбэке: к этому моменту FileManager полностью инициализирован
    if not self._autosync_scheduled then
        self._autosync_scheduled = true
        UIManager:scheduleIn(15, function()
            self._autosync_scheduled = false
            if self.ui and self.ui.file_chooser then
                self:tryAutoSync()
            end
        end)
    end
end

-- Регистрация пункта меню: вызывается KOReader у всех модулей,
-- зарегистрированных через registerToMainMenu (см. kindlemodshelf.me/koreaderplugindev).
-- Без условий по контексту — пункт доступен и в файловом менеджере, и при открытой книге.
function AuthorToday:addToMainMenu(menu_items)
    menu_items.author_today = {
        text = _("Author.Today"),
        sorting_hint = "more_tools",
        callback = function()
            self:showMainMenu()
        end,
    }
end

function AuthorToday:onDispatcherRegisterActions()
    Dispatcher:registerAction("author_today_open_menu", {
        category = "none",
        event = "OpenAuthorTodayMenu",
        title = _("Author.Today: открыть меню"),
        general = true,
    })
    Dispatcher:registerAction("author_today_sync", {
        category = "none",
        event = "AuthorTodaySync",
        title = _("Author.Today: синхронизировать библиотеку"),
        general = true,
    })
end

function AuthorToday:onOpenAuthorTodayMenu()
    self:showMainMenu()
end

function AuthorToday:onAuthorTodaySync()
    self:syncLibrary()
end

-- ------------------------------------------------------------------
-- Меню
-- ------------------------------------------------------------------

--[[
Полноэкранный список-меню (каноничный паттерн KOReader, как в
readerbookmark.lua: список закладок):
  - CenterContainer на весь экран с covers_fullscreen = true — подсказка
    UIManager, что окно занимает весь экран: перерисовка выполняется
    полным рефрешем и на e-ink не остаётся «призраков» открытой книги;
  - Menu без width/height — по умолчанию занимает весь экран;
  - список пунктов передаётся строго в item_table (поля items у Menu нет).
]]
function AuthorToday:showMenu(title, items)
    self:closeMenu()
    local menu_container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    local menu = Menu:new{
        title = title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        show_parent = menu_container,
    }
    -- close_callback вызывается Menu после каждого выбора пункта-листа,
    -- поэтому закрываем только «свой» контейнер: если колбэк пункта уже
    -- открыл новое меню (self.menu заменён), сюда попадать нельзя.
    menu.close_callback = function()
        if self.menu ~= menu_container then return end
        self.menu = nil
        self.menu_widget = nil
        UIManager:close(menu_container)
    end
    table.insert(menu_container, menu)
    self.menu = menu_container
    self.menu_widget = menu
    UIManager:show(menu_container)
end

-- Закрывает текущее меню плагина (если открыто)
function AuthorToday:closeMenu()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
        self.menu_widget = nil
    end
end

function AuthorToday:showMainMenu()
    local items = {
        {
            text = _("Синхронизировать избранное"),
            callback = function()
                self:closeMenu()
                self:syncLibrary()
            end,
        },
        {
            text = _("Скачанные книги"),
            callback = function()
                self:showDownloadedBooks()
            end,
        },
        {
            text = _("Скачать книгу по URL/ID"),
            callback = function()
                self:downloadByInputDialog()
            end,
        },
        {
            text = _("Настройки"),
            callback = function()
                self:showSettingsMenu()
            end,
        },
    }
    local user_name = Storage:read("user_name")
    self:showMenu(user_name and T(_("Author.Today — %1"), user_name) or _("Author.Today"), items)
end

-- ------------------------------------------------------------------
-- Синхронизация библиотеки
-- ------------------------------------------------------------------

local function connectedOrWait(callback)
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        NetworkMgr:runWhenConnected(callback)
        return false
    end
    return true
end

function AuthorToday:syncLibrary()
    connectedOrWait(function()
        Trapper:wrap(function()
            self:doSync()
        end)
    end)
end

function AuthorToday:tryAutoSync()
    if not Storage:read("autosync") then return end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then return end
    Trapper:wrap(function()
        self:doSync()
    end)
end

-- Полки, разрешённые для синхронизации (настройки пользователя)
local function allowedShelves()
    return Storage:read("shelves") or {}
end

function AuthorToday:doSync()
    -- 1. Авторизация
    Trapper:info(_("Author.Today: проверка входа…"))
    local auth = Client:ensureAuth()
    if not auth.ok then
        Trapper:reset()
        UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. auth.error, timeout = 5 })
        return
    end

    -- 2. Веб-сессия для страниц ридера
    Trapper:info(_("Author.Today: открытие веб-сессии…"))
    local session = Client:ensureWebSession()
    if not session.ok then
        Trapper:reset()
        UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. session.error, timeout = 5 })
        return
    end

    -- 3. Библиотека
    Trapper:info(_("Author.Today: загрузка библиотеки…"))
    local library = Client:getUserLibrary()
    if not library.ok then
        Trapper:reset()
        UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. library.error, timeout = 5 })
        return
    end

    local shelves = allowedShelves()
    local selected = {}
    for _, work in ipairs(library.works) do
        local state = work.inLibraryState or "None"
        if shelves[state] then selected[#selected + 1] = work end
    end

    if #selected == 0 then
        Trapper:reset()
        UIManager:show(InfoMessage:new{
            text = _("В библиотеке Author.Today нет книг на выбранных полках.\nПроверьте настройки полок."),
            timeout = 6,
        })
        return
    end

    -- 4. Обработка книг
    local total = #selected
    local stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    local failed_titles = {}

    for index, lib_work in ipairs(selected) do
        local work_id = tostring(lib_work.id)
        Trapper:info(T(_("Author.Today: книга %1/%2 — %3"), index, total, lib_work.title or work_id))
        local ok, err = self:syncOneWork(lib_work, stats)
        if not ok then
            stats.failed = stats.failed + 1
            failed_titles[#failed_titles + 1] = (lib_work.title or work_id) .. ": " .. (err or "?")
        end
    end

    Storage:write("library_last_sync", os.time())

    -- 5. Итог
    Trapper:reset()
    local summary
    if stats.failed == 0 and stats.updated == 0 and stats.fresh == 0 then
        summary = T(_("Author.Today: все книги (%1) актуальны."), stats.unchanged)
    else
        local lines = {}
        if stats.fresh > 0 then lines[#lines + 1] = T(_("скачано книг: %1"), stats.fresh) end
        if stats.updated > 0 then lines[#lines + 1] = T(_("обновлено книг: %1"), stats.updated) end
        if stats.unchanged > 0 then lines[#lines + 1] = T(_("без изменений: %1"), stats.unchanged) end
        if stats.failed > 0 then lines[#lines + 1] = T(_("ошибок: %1"), stats.failed) end
        summary = _("Author.Today синхронизация завершена: ") .. table.concat(lines, ", ")
        if #failed_titles > 0 then
            summary = summary .. "\n\n" .. table.concat(failed_titles, "\n")
        end
    end
    UIManager:show(InfoMessage:new{ text = summary, timeout = stats.failed > 0 and 10 or 5 })
end

--[[
Синхронизирует одну книгу из библиотеки. Возвращает ok, err.
Запись о книге в манифесте создаётся/обновляется.
]]
function AuthorToday:syncOneWork(lib_work, stats)
    local work_id = tostring(lib_work.id)

    -- метаданные книги: мобильный API, при неудаче — страница ридера
    local details, chapters_remote, err
    local details_result = Client:getWorkDetails(work_id)
    if details_result.ok then
        details = details_result.details
        chapters_remote = details.chapters or {}
    else
        err = details_result.error
        local page = Client:fetchReaderPage(work_id)
        if not page.ok then
            return false, err or page.error
        end
        local parsed = ATUtils.parseReaderIndex(page.html)
        if not parsed or not parsed.chapters then
            return false, err or "Не удалось получить список глав"
        end
        details = {
            id = parsed.workId or work_id,
            title = parsed.workTitle or lib_work.title,
            authorFIO = parsed.authorName or lib_work.authorFIO,
            workForm = parsed.workForm,
            coverUrl = lib_work.coverUrl,
            annotation = lib_work.annotation,
            tags = {},
        }
        chapters_remote = parsed.chapters
        details.chapters = chapters_remote
    end

    -- per-book настройки с глобальным фолбэком
    local work_entry = Storage:getWork(work_id) or {}
    local _, _ = work_entry
    local add_cover = select(1, Storage:workSetting(work_id, "add_cover"))
    local add_images = select(1, Storage:workSetting(work_id, "add_images"))
    local mode = select(1, Storage:workSetting(work_id, "update_mode"))

    -- папка кеша книги
    local folder = Storage:getDownloadFolder() .. "/" .. work_id

    -- обложка
    local cover = nil
    if add_cover then
        local cover_url = details.coverUrl
        if cover_url and cover_url:find("format=webp") then
            cover_url = cover_url:gsub("%?.*$", "")
        end
        if cover_url then
            local cover_path = folder .. "/cover.img"
            local data = readFile(cover_path)
            local mime = "image/jpeg"
            if mode == "full" or not data then
                local download = Client:downloadImage(cover_url)
                if download.ok then
                    data = download.data
                    mime = download.mime or mime
                    writeFile(cover_path, data)
                end
            end
            if data then cover = { data = data, mime = mime } end
        end
    end

    -- какие главы качать
    local cached_ids = Storage:getCachedChapterIds(work_id)
    local to_fetch, available_count = ATUtils.diffChapters(chapters_remote, cached_ids, mode)

    local failed_chapters = {}
    for i, chapter in ipairs(to_fetch) do
        Trapper:info(T(_("Author.Today: %1 — глава %2/%3"), details.title or work_id, i, #to_fetch))
        local chapter_result = Client:fetchChapter(work_id, chapter.id)
        if chapter_result.ok then
            writeFile(ATUtils.chapterCachePath(Storage:getDownloadFolder(), work_id, chapter.id), chapter_result.html)
            cached_ids[chapter.id] = true
        else
            failed_chapters[#failed_chapters + 1] = chapter_result.error
        end
    end

    -- сборка FB2 из всего кеша (в порядке сервера)
    local chapters_for_fb2 = {}
    local cached_any = 0
    for _, chapter in ipairs(chapters_remote) do
        if not (chapter.isAvailable == false or chapter.isDraft == true) then
            local path = ATUtils.chapterCachePath(Storage:getDownloadFolder(), work_id, chapter.id)
            local html = readFile(path)
            if html then
                cached_any = cached_any + 1
                chapters_for_fb2[#chapters_for_fb2 + 1] = {
                    id = tostring(chapter.id),
                    title = chapter.title,
                    html = html,
                }
            end
        end
    end

    if cached_any == 0 then
        return false, failed_chapters[1] or "Нет доступных глав"
    end

    local annotation_html = details.annotation or ""
    if details.authorNotes and details.authorNotes ~= "" then
        annotation_html = annotation_html .. "<p></p>" .. details.authorNotes
    end

    local work = {
        id = work_id,
        title = details.title or lib_work.title or ("Книга " .. work_id),
        author = details.authorFIO or lib_work.authorFIO or "",
        co_author = details.coAuthorFIO,
        series_title = details.seriesTitle,
        series_order = details.seriesOrder,
        work_form = details.workForm,
        tags = details.tags or {},
        annotation_html = annotation_html,
        cover = cover,
    }

    local xml_ok, xml = pcall(FB2.build, FB2, work, chapters_for_fb2, {
        add_cover = add_cover and cover ~= nil,
        add_images = add_images,
        fetch_image = function(url) return Client:downloadImage(url) end,
    })
    if not xml_ok or not xml then
        return false, "Ошибка сборки FB2: " .. tostring(xml)
    end

    local file_name = FB2:fileName(work)
    local path = Storage:getDownloadFolder() .. "/" .. file_name
    -- удалить старый файл, если имя изменилось
    local old_path = Storage:getWork(work_id) and Storage:getWork(work_id).path
    if old_path and old_path ~= path then
        pcall(os.remove, old_path)
    end
    local write_ok = writeFile(path, xml)
    if not write_ok then
        return false, "Не удалось записать файл " .. file_name
    end

    local manifest_entry = {
        id = work_id,
        title = work.title,
        author = work.author,
        path = path,
        in_library_state = lib_work.inLibraryState,
        last_sync = os.time(),
        chapters = {},
    }
    for _, chapter in ipairs(chapters_for_fb2) do
        manifest_entry.chapters[#manifest_entry.chapters + 1] = {
            id = chapter.id,
            title = chapter.title,
        }
    end
    Storage:saveWork(manifest_entry)

    if stats then
        local had_before = old_path ~= nil
        local fresh_chapters = #to_fetch - #failed_chapters
        if not had_before then
            stats.fresh = stats.fresh + 1
        elseif fresh_chapters > 0 or #failed_chapters == 0 then
            stats.updated = stats.updated + 1
        else
            stats.unchanged = stats.unchanged + 1
        end
    end

    local unused = available_count -- перечитано доступных глав (для отладки)
    if #failed_chapters > 0 then
        return true, nil -- книга скачана частично; ошибки глав не считаем фатальными
    end
    return true, nil, unused
end

-- ------------------------------------------------------------------
-- Скачанные книги
-- ------------------------------------------------------------------

function AuthorToday:showDownloadedBooks()
    local works = Storage:listWorks()
    if #works == 0 then
        UIManager:show(InfoMessage:new{
            text = _("Скачанных книг пока нет.\nИспользуйте «Синхронизировать избранное» или «Скачать книгу по URL/ID»."),
            timeout = 5,
        })
        return
    end
    local items = {}
    for _, work in ipairs(works) do
        local label = (work.author and work.author ~= "" and work.author .. " — " or "") .. (work.title or work.id)
        items[#items + 1] = {
            text = label,
            callback = function()
                self:showBookActions(work)
            end,
        }
    end
    self:showMenu(_("Скачанные книги") .. " (" .. #works .. ")", items)
end

function AuthorToday:showBookActions(work)
    local items = {
        {
            text = _("Открыть книгу"),
            callback = function()
                self:openBook(work.path)
            end,
        },
        {
            text = _("Обновить книгу"),
            callback = function()
                self:updateOneWork(work.id)
            end,
        },
        {
            text = _("Настройки книги"),
            callback = function()
                self:showBookSettings(work.id)
            end,
        },
        {
            text = _("Удалить книгу"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Удалить «%1» и её кеш?"), work.title or work.id),
                    ok_text = _("Удалить"),
                    ok_callback = function()
                        pcall(os.remove, work.path)
                        removeDirRecursively(Storage:getDownloadFolder() .. "/" .. tostring(work.id))
                        Storage:removeWork(work.id)
                        self:showDownloadedBooks()
                    end,
                })
            end,
        },
    }
    self:showMenu(work.title or _("Книга"), items)
end

function AuthorToday:openBook(path)
    self:closeMenu()
    local ReaderUI_ok, ReaderUI = pcall(require, "apps/reader/readerui")
    local ok = ReaderUI_ok and pcall(function()
        ReaderUI:showReader(path)
    end)
    if not ok then
        UIManager:show(InfoMessage:new{ text = _("Не удалось открыть файл: ") .. tostring(path), timeout = 4 })
    end
end

-- Обновление одной книги (например, из списка скачанных)
function AuthorToday:updateOneWork(work_id)
    connectedOrWait(function()
        Trapper:wrap(function()
            local auth = Client:ensureAuth()
            if not auth.ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. auth.error, timeout = 5 })
                return
            end
            local session = Client:ensureWebSession()
            if not session.ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. session.error, timeout = 5 })
                return
            end
            local stats = {}
            local ok, err = self:syncOneWork({ id = work_id }, stats)
            Trapper:reset()
            if ok then
                UIManager:show(InfoMessage:new{ text = _("Книга обновлена."), timeout = 4 })
            else
                UIManager:show(InfoMessage:new{ text = _("Ошибка обновления: ") .. (err or "?"), timeout = 6 })
            end
        end)
    end)
end

-- ------------------------------------------------------------------
-- Настройки книги (per-book поверх глобальных)
-- ------------------------------------------------------------------

function AuthorToday:showBookSettings(work_id)
    local work = Storage:getWork(work_id)
    local title = work and work.title or tostring(work_id)

    local mode_value = select(1, Storage:workSetting(work_id, "update_mode"))
    local cover_value = select(1, Storage:workSetting(work_id, "add_cover"))
    local images_value = select(1, Storage:workSetting(work_id, "add_images"))

    local function marker(value, current) return value == current and "  ●  " or "      " end

    local items = {
        {
            text = T(_("Режим обновления: %1"), mode_value == "full" and _("полная перекачка") or _("только новые главы")),
            callback = function()
                self:showMenu(T(_("Режим обновления — %1"), title), {
                    {
                        text = _("По умолчанию (глобальный)"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "update_mode", nil)
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Только новые главы"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "update_mode", "incremental")
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Полная перекачка"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "update_mode", "full")
                            self:showBookSettings(work_id)
                        end,
                    },
                })
            end,
        },
        {
            text = T(_("Обложка: %1"), cover_value and _("вкл") or _("выкл")),
            callback = function()
                self:showMenu(T(_("Обложка — %1"), title), {
                    {
                        text = _("По умолчанию (глобальная настройка)"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_cover", nil)
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Всегда качать"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_cover", true)
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Не качать"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_cover", false)
                            self:showBookSettings(work_id)
                        end,
                    },
                })
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), images_value and _("вкл") or _("выкл")),
            callback = function()
                self:showMenu(T(_("Картинки в главах — %1"), title), {
                    {
                        text = _("По умолчанию (глобальная настройка)"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_images", nil)
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Всегда качать"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_images", true)
                            self:showBookSettings(work_id)
                        end,
                    },
                    {
                        text = _("Не качать"),
                        callback = function()
                            Storage:setWorkSetting(work_id, "add_images", false)
                            self:showBookSettings(work_id)
                        end,
                    },
                })
            end,
        },
        {
            text = _("Сбросить настройки книги"),
            callback = function()
                Storage:setWorkSetting(work_id, "update_mode", nil)
                Storage:setWorkSetting(work_id, "add_cover", nil)
                Storage:setWorkSetting(work_id, "add_images", nil)
                self:showBookSettings(work_id)
            end,
        },
    }
    local unused_marker = marker
    self:showMenu(T(_("Настройки книги — %1"), title), items)
end

-- ------------------------------------------------------------------
-- Скачивание по URL/ID
-- ------------------------------------------------------------------

function AuthorToday:downloadByInputDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Скачивание книги Author.Today"),
        input = "",
        input_hint = "https://author.today/work/12345 или 12345",
        description = _("Введите адрес страницы книги или её числовой id."),
        buttons = {
            {
                {
                    text = _("Отмена"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Скачать"),
                    callback = function()
                        local value = dialog:getInputText() or ""
                        UIManager:close(dialog)
                        local work_id = value:match("/work/(%d+)") or value:match("^%s*(%d+)%s*$")
                        if not work_id then
                            UIManager:show(InfoMessage:new{
                                text = _("Не удалось распознать id книги. Пример: author.today/work/12345"),
                                timeout = 6,
                            })
                            return
                        end
                        self:downloadWorkById(work_id)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function AuthorToday:downloadWorkById(work_id)
    connectedOrWait(function()
        Trapper:wrap(function()
            local auth = Client:ensureAuth()
            if not auth.ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. auth.error, timeout = 5 })
                return
            end
            local session = Client:ensureWebSession()
            if not session.ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = _("Author.Today: ") .. session.error, timeout = 5 })
                return
            end
            local stats = {}
            local ok, err = self:syncOneWork({ id = work_id, title = "Книга " .. work_id }, stats)
            Trapper:reset()
            if ok then
                local work = Storage:getWork(work_id)
                UIManager:show(InfoMessage:new{
                    text = _("Книга скачана: ") .. (work and work.path or work_id),
                    timeout = 6,
                })
            else
                UIManager:show(InfoMessage:new{ text = _("Ошибка скачивания: ") .. (err or "?"), timeout = 6 })
            end
        end)
    end)
end

-- ------------------------------------------------------------------
-- Настройки плагина
-- ------------------------------------------------------------------

function AuthorToday:showSettingsMenu()
    local shelves = Storage:read("shelves")
    local has_login = (Storage:read("login") or "") ~= ""
    local user_name = Storage:read("user_name")

    local account_title = user_name
        and T(_("Аккаунт: %1"), user_name)
        or (has_login and _("Аккаунт: не проверен") or _("Аккаунт: не выполнен вход"))

    local items = {
        {
            text = account_title,
            callback = function()
                self:showAccountMenu()
            end,
        },
        {
            text = T(_("Полка «Читаю»: %1"), shelves.Reading and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Reading = not shelves.Reading
                Storage:write("shelves", shelves)
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Полка «Сохранённые»: %1"), shelves.Saved and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Saved = not shelves.Saved
                Storage:write("shelves", shelves)
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Полка «Прочитанные»: %1"), shelves.Finished and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Finished = not shelves.Finished
                Storage:write("shelves", shelves)
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Режим обновления: %1"),
                Storage:read("update_mode") == "full" and _("полная перекачка") or _("только новые главы")),
            callback = function()
                local new_mode = Storage:read("update_mode") == "full" and "incremental" or "full"
                Storage:write("update_mode", new_mode)
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Обложки: %1"), Storage:read("add_cover") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_cover", not Storage:read("add_cover"))
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), Storage:read("add_images") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_images", not Storage:read("add_images"))
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Автосинк при старте KOReader: %1"), Storage:read("autosync") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("autosync", not Storage:read("autosync"))
                self:showSettingsMenu()
            end,
        },
        {
            text = T(_("Папка загрузки: %1"), Storage:getDownloadFolder()),
            callback = function()
                self:editDownloadFolder()
            end,
        },
        {
            text = T(_("Пауза между запросами: %1 c"), tostring(Storage:read("request_delay"))),
            callback = function()
                self:editRequestDelay()
            end,
        },
    }
    self:showMenu(_("Настройки Author.Today"), items)
end

function AuthorToday:showAccountMenu()
    local items = {
        {
            text = _("Войти по логину и паролю"),
            callback = function()
                self:editLoginPassword()
            end,
        },
        {
            text = _("Ввести код 2FA (если запрошен сайтом)"),
            callback = function()
                self:edit2FACode()
            end,
        },
        {
            text = _("Войти по Bearer-токену API"),
            callback = function()
                self:editApiToken()
            end,
        },
        {
            text = _("Проверить вход"),
            callback = function()
                connectedOrWait(function()
                    Trapper:wrap(function()
                        Trapper:info(_("Author.Today: проверка входа…"))
                        local auth = Client:ensureAuth()
                        Trapper:reset()
                        if auth.ok then
                            UIManager:show(InfoMessage:new{
                                text = T(_("Вход выполнен: %1 (id %2)"),
                                    auth.user and auth.user.name or "?",
                                    auth.user and tostring(auth.user.id) or "?"),
                                timeout = 5,
                            })
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("Ошибка входа: ") .. (auth.error or "?"),
                                timeout = 6,
                            })
                        end
                    end)
                end)
            end,
        },
        {
            text = _("Выйти из аккаунта"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Выйти из аккаунта Author.Today на этом устройстве?"),
                    ok_callback = function()
                        Client:logout()
                        self:showSettingsMenu()
                    end,
                })
            end,
        },
    }
    self:showMenu(_("Аккаунт Author.Today"), items)
end

local function showInputDialog(title, value, hint, text_type, on_ok)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = value or "",
        input_hint = hint,
        text_type = text_type,
        buttons = {
            {
                {
                    text = _("Отмена"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Сохранить"),
                    is_enter_key = true,
                    callback = function()
                        local text = dialog:getInputText()
                        UIManager:close(dialog)
                        on_ok(text)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function AuthorToday:editLoginPassword()
    showInputDialog(_("Логин Author.Today"), Storage:read("login"), "nickname или e-mail", nil, function(login)
        Storage:write("login", ATUtils.trim(login))
        showInputDialog(_("Пароль Author.Today"), "", "пароль", "password", function(password)
            Storage:write("password", password or "")
            connectedOrWait(function()
                Trapper:wrap(function()
                    Trapper:info(_("Author.Today: вход…"))
                    local result = Client:loginPassword(Storage:read("login"), Storage:read("password"))
                    Trapper:reset()
                    if result.ok then
                        UIManager:show(InfoMessage:new{
                            text = _("Вход выполнен.") .. (result.user and result.user.name and (" " .. result.user.name) or ""),
                            timeout = 4,
                        })
                    elseif result.need_code then
                        UIManager:show(InfoMessage:new{
                            text = _("Требуется код двухфакторной проверки. Введите его: Меню → Настройки → Аккаунт → Ввести код 2FA."),
                            timeout = 8,
                        })
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("Ошибка входа: ") .. (result.error or "?"),
                            timeout = 6,
                        })
                    end
                end)
            end)
        end)
    end)
end

function AuthorToday:edit2FACode()
    showInputDialog(_("Код двухфакторной проверки"), "", "код из письма", nil, function(code)
        local login = Storage:read("login")
        local password = Storage:read("password")
        if login == "" or password == "" then
            UIManager:show(InfoMessage:new{
                text = _("Сначала сохраните логин и пароль в настройках аккаунта."),
                timeout = 5,
            })
            return
        end
        connectedOrWait(function()
            Trapper:wrap(function()
                Trapper:info(_("Author.Today: вход с кодом…"))
                local result = Client:loginPassword(login, password, ATUtils.trim(code))
                Trapper:reset()
                if result.ok then
                    UIManager:show(InfoMessage:new{ text = _("Вход выполнен."), timeout = 4 })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Ошибка входа: ") .. (result.error or "?"),
                        timeout = 6,
                    })
                end
            end)
        end)
    end)
end

function AuthorToday:editApiToken()
    showInputDialog(_("Bearer-токен API"), Storage:read("api_token"), "токен из приложения", nil, function(token)
        token = ATUtils.trim(token or "")
        if token == "" then return end
        connectedOrWait(function()
            Trapper:wrap(function()
                Trapper:info(_("Author.Today: проверка токена…"))
                local result = Client:loginWithToken(token)
                Trapper:reset()
                if result.ok then
                    UIManager:show(InfoMessage:new{
                        text = T(_("Токен принят. Пользователь: %1"),
                            result.user and result.user.name or "?"),
                        timeout = 5,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Токен не принят: ") .. (result.error or "?"),
                        timeout = 6,
                    })
                end
            end)
        end)
    end)
end

function AuthorToday:editDownloadFolder()
    showInputDialog(_("Папка загрузки книг"), Storage:getDownloadFolder(), nil, nil, function(folder)
        folder = ATUtils.trim(folder)
        if folder ~= "" then
            Storage:write("download_folder", folder)
            ensureDir(folder)
        end
        self:showSettingsMenu()
    end)
end

function AuthorToday:editRequestDelay()
    showInputDialog(_("Пауза между запросами (сек)"), tostring(Storage:read("request_delay")), "например 1", nil, function(value)
        local delay = tonumber(ATUtils.trim(value))
        if delay and delay >= 0.2 and delay <= 10 then
            Storage:write("request_delay", delay)
        end
        self:showSettingsMenu()
    end)
end

return AuthorToday
