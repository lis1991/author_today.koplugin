--[[
main.lua — точка входа KOReader-плагина author_today.koplugin.

Возможности (по образцу AO3Downloader.koplugin):
  - меню «Author.Today» в главном меню KOReader;
  - «Моя библиотека»: список книг аккаунта без скачивания; сортировка
    (по последним прочитанным, дате обновления автором, дате добавления,
    названию, автору, циклу); фильтры (полка, форма, жанр, завершённость);
    единый поиск по названию/автору/циклу; отметки книг для синхронизации;
    скачивание/обновление отдельной книги прямо из списка;
  - синхронизация: отмеченных книг или полок с сайта — всегда с подтверждением
    и показом количества книг, «молча» ничего не скачивается;
  - инкрементальные обновления: качаются только новые и изменённые главы
    (сравнение даты изменения главы и crc32 из кеша), FB2 пересобирается
    из кеша; HTML глав и обложки хранятся во временной папке кеша
    ({data}/cache/author_today), метаданные глав — meta.json (crc32 + дата
    изменения), готовый FB2 — в обычной папке загрузки;
  - изображения готовятся к встраиванию методом AuthorTodayExtractor
    (Ox90, MIT): у CDN запрашивается не-webp формат, скачанный webp
    перекодируется в PNG (порт FB2Image.convert);
  - per-book настройки (режим обновления, обложка, картинки) поверх глобальных;
  - список скачанных книг с действиями: открыть, обновить, настройки, удалить;
  - скачивание книги по URL/ID вне библиотеки (с подробной диагностикой ошибок);
  - плагин не «выбрасывает» пользователя: открытие книги в ридере всегда
    спрашивает «Операция потребует выхода из плагина — выполнить?»;
  - автосинхронизация при старте KOReader при наличии сети;
  - вход по логину+паролю (с 2FA), Bearer-токену (access_token извлекается
    автоматически — можно вставлять значение целиком) или cookie-файлу.

Навигация: все окна плагина — стек меню. На каждом уровне есть пункт
«← Назад», в корневом — «Закрыть Author.Today»; работает и штатная
кнопка закрытия окна (✕) в заголовке.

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
    _menu_stack = nil,      -- стек уровней меню: { { title, build } }
    _menu_container = nil,
    _menu_widget = nil,
    _lib = nil,             -- состояние браузера библиотеки (фильтр, сортировка)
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

-- ------------------------------------------------------------------
-- Общие помощники
-- ------------------------------------------------------------------

-- Распознаёт id книги из произвольной вставки: адрес страницы
-- (…/work/12345, …/reader/12345) или просто число.
local function parseWorkId(value)
    value = ATUtils.trim(value or "")
    if value == "" then return nil end
    return value:match("/work/(%d+)") or value:match("/reader/(%d+)")
        or value:match("^work/(%d+)") or value:match("^reader/(%d+)")
        or value:match("^%[?(%d+)%]?$")
end

-- Подписи полок Author.Today (inLibraryState / вкладки библиотеки сайта).
local SHELF_LABELS = {
    all = _("Все книги"),
    Reading = _("«Читаю»"),
    Saved = _("«Сохранённые»"),
    Finished = _("«Прочитанные»"),
}

local function shelfShortLabel(state)
    if state == "Reading" then return _("читаю")
    elseif state == "Saved" then return _("сохранённое")
    elseif state == "Finished" then return _("прочитано") end
    return nil
end

-- Форма произведения (workForm мобильного API, см. WorkForm Author.Today).
local WORK_FORM_LABELS = {
    Novel = _("Роман"),
    Story = _("Рассказ"),
    StoryBook = _("Сборник"),
    Poetry = _("Стихи"),
    Translation = _("Перевод"),
    Tale = _("Повесть"),
    Any = _("Любая форма"),
}

local function workFormLabel(value)
    return value and WORK_FORM_LABELS[value] or value
end

local SORT_LABELS = {
    last_read = _("по последним прочитанным"),
    updated = _("по дате обновления автором"),
    added = _("по дате добавления в библиотеку"),
    title = _("по названию"),
    author = _("по автору"),
    series = _("по циклу"),
}

local SORT_KEYS = { "last_read", "updated", "added", "title", "author", "series" }

local STATUS_LABELS = {
    finished = _("Завершённые"),
    ongoing = _("Онгоинг"),
}

-- «2025-03-01T12:34:56» → «01.03.2025»; nil, если распознать не удалось.
local function formatIsoDate(value)
    local date = value and tostring(value):match("^(%d%d%d%d%-%d%d%-%d%d)") or nil
    if not date then return nil end
    local year, month, day = date:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
    return day .. "." .. month .. "." .. year
end

-- Обогащает работу библиотеки данными манифеста (для скачанных книг плагин
-- знает форму/жанры/цикл/завершённость — они приходят с /work/{id}/details
-- при скачивании и нужны фильтрам даже в cookie-режиме). Возвращает копию,
-- кеш библиотеки не меняет.
local function enrichWork(work)
    local view = {}
    for key, value in pairs(work) do view[key] = value end
    local manifest = Storage:getWork(tostring(work.id))
    if manifest then
        view.seriesTitle = view.seriesTitle or manifest.series_title
        view.seriesOrder = view.seriesOrder or (manifest.series_order and manifest.series_order + 1)
        view.workForm = view.workForm or manifest.work_form
        if view.isFinished == nil and manifest.is_finished ~= nil then
            view.isFinished = manifest.is_finished
        end
        view.lastUpdateTime = view.lastUpdateTime or manifest.last_update_time
        if manifest.tags and #manifest.tags > 0 then
            view.tags = manifest.tags
        end
    end
    return view
end

-- Полки, разрешённые для синхронизации (настройки пользователя)
local function allowedShelves()
    return Storage:read("shelves") or {}
end

-- Выполняет callback сразу при наличии сети, иначе — откладывает до
-- подключения (KOReader сам предложит включить Wi-Fi).
local function connectedOrWait(callback)
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        NetworkMgr:runWhenConnected(callback)
        return false
    end
    callback()
    return true
end

-- Однострочный диалог ввода (общий для настроек)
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
-- Движок меню: стек с навигацией «назад»
-- ------------------------------------------------------------------

--[[
Каждый уровень меню — запись { title, build } в self._menu_stack, где build —
функция, возвращающая таблицу пунктов. Такой подход даёт:
  - пункт «← Назад» на каждом уровне (в корне — «Закрыть Author.Today»);
  - автоматическое обновление списка после изменения настроек/отметок —
    достаточно self:refreshMenu(), пункты пересобираются функцией build;
  - защиту от «пустого окна»: построение пунктов обёрнуто в pcall, при
    ошибке вместо пустого списка показывается текст ошибки.

Полноэкранный виджет (каноничный паттерн KOReader, как в readerbookmark.lua):
  - CenterContainer на весь экран с covers_fullscreen = true — перерисовка
    выполняется полным рефрешем и на e-ink не остаётся «призраков» книги;
  - Menu без width/height — по умолчанию занимает весь экран;
  - список пунктов передаётся строго в item_table (поля items у Menu нет).
]]
function AuthorToday:renderMenu()
    self:closeMenuWidget()
    if not self._menu_stack or #self._menu_stack == 0 then return end
    local entry = self._menu_stack[#self._menu_stack]

    local items = {}
    if #self._menu_stack > 1 then
        items[#items + 1] = {
            text = _("← Назад"),
            callback = function() self:popMenu() end,
        }
    else
        items[#items + 1] = {
            text = _("Закрыть Author.Today"),
            callback = function() self:closeMenu() end,
        }
    end

    local ok, built = pcall(entry.build, self)
    if not ok or type(built) ~= "table" then
        built = {
            {
                text = T(_("Ошибка построения меню: %1"),
                    ok and "неверный формат пунктов" or tostring(built)),
                callback = function() end,
            },
        }
    end
    for _, item in ipairs(built) do items[#items + 1] = item end

    local menu_container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    local menu = Menu:new{
        title = entry.title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        show_parent = menu_container,
    }
    -- close_callback вызывается Menu по кнопке закрытия окна; закрываем
    -- только «свой» контейнер (при перерисовке старый уже убран из поля).
    menu.close_callback = function()
        if self._menu_container ~= menu_container then return end
        self._menu_container = nil
        self._menu_widget = nil
        self._menu_stack = nil
        UIManager:close(menu_container)
    end
    table.insert(menu_container, menu)
    self._menu_container = menu_container
    self._menu_widget = menu
    UIManager:show(menu_container)
end

function AuthorToday:closeMenuWidget()
    if self._menu_container then
        UIManager:close(self._menu_container)
        self._menu_container = nil
        self._menu_widget = nil
    end
end

-- Корневое меню плагина: очищает стек и рисует новый уровень.
function AuthorToday:showMenu(title, build)
    self._menu_stack = { { title = title, build = build } }
    self:renderMenu()
end

-- Подменю: добавляет уровень поверх текущего (появляется «← Назад»).
function AuthorToday:openSubmenu(title, build)
    if not self._menu_stack or #self._menu_stack == 0 then
        return self:showMenu(title, build)
    end
    self._menu_stack[#self._menu_stack + 1] = { title = title, build = build }
    self:renderMenu()
end

-- Вернуться на уровень выше.
function AuthorToday:popMenu()
    if not self._menu_stack or #self._menu_stack == 0 then
        self:closeMenu()
        return
    end
    table.remove(self._menu_stack)
    if #self._menu_stack == 0 then
        self:closeMenu()
        return
    end
    self:renderMenu()
end

-- Перерисовать текущий уровень (после изменения настроек/отметок/списков).
function AuthorToday:refreshMenu()
    if self._menu_stack and #self._menu_stack > 0 then
        self:renderMenu()
    end
end

-- Перерисовать меню, если оно открыто (безопасно вызывать из диалогов).
function AuthorToday:refreshMenuSafe()
    self:refreshMenu()
end

-- Закрыть все окна плагина.
function AuthorToday:closeMenu()
    self:closeMenuWidget()
    self._menu_stack = nil
end

-- ------------------------------------------------------------------
-- Главное меню
-- ------------------------------------------------------------------

function AuthorToday:countSelectedWorks()
    local selected = Storage:read("selected_works") or {}
    local count = 0
    for _ in pairs(selected) do count = count + 1 end
    return count
end

-- Список отмеченных книг: обогащаем данными из кеша библиотеки и манифеста,
-- чтобы в прогрессе синхронизации показывались названия, а не только id.
function AuthorToday:getSelectedWorksList()
    local selected = Storage:read("selected_works") or {}
    local by_id = {}
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            by_id[tostring(work.id)] = work
        end
    end
    local list = {}
    for work_id in pairs(selected) do
        local work = by_id[work_id] or Storage:getWork(work_id) or {}
        list[#list + 1] = {
            id = work_id,
            title = work.title,
            authorFIO = work.authorFIO or work.author,
            inLibraryState = work.inLibraryState,
        }
    end
    return list
end

function AuthorToday:buildMainMenuItems()
    local items = {}
    local cache = Storage:read("library_cache")
    local lib_count = (cache and type(cache.works) == "table") and #cache.works or 0
    local downloaded_count = #Storage:listWorks()
    local selected_count = self:countSelectedWorks()

    items[#items + 1] = {
        text = T(_("Моя библиотека (%1)"), lib_count),
        callback = function()
            self:openLibraryBrowser()
        end,
    }
    items[#items + 1] = {
        text = T(_("Скачанные книги (%1)"), downloaded_count),
        callback = function()
            self:showDownloadedBooks()
        end,
    }
    items[#items + 1] = {
        text = T(_("Синхронизировать отмеченные (%1)"), selected_count),
        callback = function()
            self:syncMarked()
        end,
    }
    items[#items + 1] = {
        text = _("Синхронизировать полки с сайта"),
        callback = function()
            self:syncLibrary()
        end,
    }
    items[#items + 1] = {
        text = _("Скачать книгу по URL/ID"),
        callback = function()
            self:downloadByInputDialog()
        end,
    }
    items[#items + 1] = {
        text = _("Настройки"),
        callback = function()
            self:openSubmenu(_("Настройки Author.Today"), self.buildSettingsItems)
        end,
    }
    return items
end

function AuthorToday:showMainMenu()
    local user_name = Storage:read("user_name")
    local title = user_name and T(_("Author.Today — %1"), user_name) or _("Author.Today")
    self:showMenu(title, self.buildMainMenuItems)
end

-- ------------------------------------------------------------------
-- Синхронизация: подготовка и общая механика
-- ------------------------------------------------------------------

--[[
Подготовка синхронизации: проверка входа и (по умолчанию) веб-сессии.
Вызывать внутри Trapper:wrap. При ошибке показывает сообщение, сбрасывает
Trapper и возвращает false.
]]
function AuthorToday:prepareSync(need_session)
    if need_session == nil then need_session = true end
    Trapper:info(_("Author.Today: проверка входа…"))
    local auth = Client:ensureAuth()
    if not auth.ok then
        Trapper:reset()
        UIManager:show(InfoMessage:new{
            text = _("Author.Today: ") .. (auth.error or "?"), timeout = 5 })
        return false
    end
    if not need_session then return true end
    Trapper:info(_("Author.Today: открытие веб-сессии…"))
    local session = Client:ensureWebSession()
    if not session.ok then
        Trapper:reset()
        UIManager:show(InfoMessage:new{
            text = _("Author.Today: ") .. (session.error or "?"), timeout = 5 })
        return false
    end
    return true
end

-- Загружает библиотеку аккаунта (cookie-режим — со страниц сайта) и кладёт
-- её в кеш настроек: браузер библиотеки открывается мгновенно и офлайн.
-- Вызывать внутри Trapper:wrap. Возвращает { ok, works?, error? }.
function AuthorToday:fetchLibrary()
    Trapper:info(_("Author.Today: загрузка библиотеки…"))
    local library = Storage:read("web_mode") and Client:getUserLibraryFromWeb()
        or Client:getUserLibrary()
    if not library.ok then
        return { ok = false, error = library.error }
    end
    Storage:write("library_cache", { works = library.works, cached_at = os.time() })
    if self._lib then self._lib.works = library.works end
    return { ok = true, works = library.works }
end

-- Синхронизирует список книг (таблицы с полями id, title, …).
-- Вызывать внутри Trapper:wrap. Возвращает статистику и список ошибок.
function AuthorToday:syncWorksList(works)
    local stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    local failed_titles = {}
    local total = #works
    for index, lib_work in ipairs(works) do
        Trapper:info(T(_("Author.Today: книга %1/%2 — %3"),
            index, total, lib_work.title or tostring(lib_work.id)))
        local ok, err = self:syncOneWork(lib_work, stats)
        if not ok then
            stats.failed = stats.failed + 1
            failed_titles[#failed_titles + 1] =
                (lib_work.title or tostring(lib_work.id)) .. ": " .. (err or "?")
        end
    end
    return stats, failed_titles
end

function AuthorToday:buildSyncSummary(stats, failed_titles)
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
        if failed_titles and #failed_titles > 0 then
            summary = summary .. "\n\n" .. table.concat(failed_titles, "\n")
        end
    end
    return summary
end

function AuthorToday:showSyncSummary(stats, failed_titles)
    Trapper:reset()
    UIManager:show(InfoMessage:new{
        text = self:buildSyncSummary(stats, failed_titles),
        timeout = (stats.failed or 0) > 0 and 10 or 5,
    })
end

-- ------------------------------------------------------------------
-- Синхронизация полок с сайта (с подтверждением)
-- ------------------------------------------------------------------

--[[
«Синхронизировать полки с сайта»: сначала загружается список библиотеки,
считаются книги на выбранных полках, показывается подтверждение с числом
книг — и только после «Синхронизировать» начинается скачивание.
]]
function AuthorToday:syncLibrary()
    connectedOrWait(function()
        Trapper:wrap(function()
            if not self:prepareSync(false) then return end
            local library = self:fetchLibrary()
            if not library.ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{
                    text = _("Author.Today: ") .. (library.error or "?"), timeout = 6 })
                return
            end

            local shelves = allowedShelves()
            local selected = {}
            for _, work in ipairs(library.works) do
                local state = work.inLibraryState or "None"
                if shelves[state] then selected[#selected + 1] = work end
            end
            Trapper:reset()

            if #selected == 0 then
                UIManager:show(InfoMessage:new{
                    text = _("В библиотеке нет книг на выбранных полках.\nПроверьте: Настройки → полки «Читаю/Сохранённые/Прочитанные»."),
                    timeout = 6,
                })
                return
            end

            local shelf_names = {}
            for _, name in ipairs({ "Reading", "Saved", "Finished" }) do
                if shelves[name] then shelf_names[#shelf_names + 1] = SHELF_LABELS[name] end
            end

            UIManager:show(ConfirmBox:new{
                text = T(_("Полки (%1): найдено книг — %2.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных. Ничего не удаляется.\n\nЗапустить синхронизацию?"),
                    table.concat(shelf_names, ", "), #selected),
                ok_text = _("Синхронизировать"),
                cancel_text = _("Отмена"),
                ok_callback = function()
                    connectedOrWait(function()
                        Trapper:wrap(function()
                            if not self:prepareSync() then return end
                            local stats, failed = self:syncWorksList(selected)
                            Storage:write("library_last_sync", os.time())
                            self:refreshMenuSafe()
                            self:showSyncSummary(stats, failed)
                        end)
                    end)
                end,
            })
        end)
    end)
end

-- ------------------------------------------------------------------
-- Синхронизация отмеченных книг
-- ------------------------------------------------------------------

--[[
«Синхронизировать отмеченные»: только книги, отмеченные в «Моя библиотека».
Тоже с подтверждением — число книг видно до запуска.
]]
function AuthorToday:syncMarked()
    local selected_list = self:getSelectedWorksList()
    if #selected_list == 0 then
        UIManager:show(InfoMessage:new{
            text = _("Отмеченных книг нет.\nОтметьте их в «Моя библиотека»: тап по книге → «Отметить для синхронизации», или кнопками «Отметить показанные»."),
            timeout = 8,
        })
        return
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Отмечено книг: %1.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных.\n\nЗапустить синхронизацию?"), #selected_list),
        ok_text = _("Синхронизировать"),
        cancel_text = _("Отмена"),
        ok_callback = function()
            connectedOrWait(function()
                Trapper:wrap(function()
                    if not self:prepareSync() then return end
                    local stats, failed = self:syncWorksList(selected_list)
                    Storage:write("library_last_sync", os.time())
                    self:refreshMenuSafe()
                    self:showSyncSummary(stats, failed)
                end)
            end)
        end,
    })
end

-- Скачивает/обновляет одну книгу (из браузера библиотеки).
function AuthorToday:syncSingleWork(lib_work)
    connectedOrWait(function()
        Trapper:wrap(function()
            if not self:prepareSync() then return end
            local stats, failed = self:syncWorksList({ lib_work })
            self:refreshMenuSafe()
            self:showSyncSummary(stats, failed)
        end)
    end)
end

-- ------------------------------------------------------------------
-- Браузер библиотеки
-- ------------------------------------------------------------------

function AuthorToday:ensureLibraryState()
    if self._lib == nil then
        local cache = Storage:read("library_cache")
        self._lib = {
            works = (cache and type(cache.works) == "table") and cache.works or {},
            filter = "all",         -- полка: all | Reading | Saved | Finished
            sort = "last_read",     -- см. SORT_KEYS
            filter_form = nil,      -- workForm (nil = все формы)
            filter_genre = nil,     -- жанр/тег (nil = все жанры)
            filter_status = nil,    -- finished | ongoing (nil = все)
            query = nil,            -- единый поиск по названию/автору/циклу
        }
    end
    return self._lib
end

function AuthorToday:openLibraryBrowser()
    self:ensureLibraryState()
    self:openSubmenu(_("Моя библиотека"), self.buildLibraryItems)
end

function AuthorToday:buildFilterItems()
    local lib = self:ensureLibraryState()
    local sub = {}
    for _, key in ipairs({ "all", "Reading", "Saved", "Finished" }) do
        sub[#sub + 1] = {
            text = (lib.filter == key and "●  " or "     ") .. SHELF_LABELS[key],
            callback = function()
                lib.filter = key
                self:popMenu() -- вернуться к списку (он перерисуется с новым фильтром)
            end,
        }
    end
    return sub
end

function AuthorToday:buildSortItems()
    local lib = self:ensureLibraryState()
    local sub = {}
    for _, key in ipairs(SORT_KEYS) do
        sub[#sub + 1] = {
            text = (lib.sort == key and "●  " or "     ") .. SORT_LABELS[key],
            callback = function()
                lib.sort = key
                self:popMenu()
            end,
        }
    end
    return sub
end

-- Список доступных форм произведения по кешу библиотеки (+ данные манифеста).
function AuthorToday:availableWorkForms()
    local lib = self:ensureLibraryState()
    local forms, seen = {}, {}
    for _, work in ipairs(lib.works) do
        local form = enrichWork(work).workForm
        if form and form ~= "" and form ~= "Any" and not seen[form] then
            seen[form] = true
            forms[#forms + 1] = form
        end
    end
    table.sort(forms, function(a, b)
        return (workFormLabel(a) or "") < (workFormLabel(b) or "")
    end)
    return forms
end

function AuthorToday:buildFormFilterItems()
    local lib = self:ensureLibraryState()
    local sub = {
        {
            text = (lib.filter_form == nil and "●  " or "     ") .. _("Все формы"),
            callback = function()
                lib.filter_form = nil
                self:popMenu()
            end,
        },
    }
    local forms = self:availableWorkForms()
    if #forms == 0 then
        sub[#sub + 1] = {
            text = _("Формы появятся после обновления списка и скачивания книг (поле workForm приходит с деталями книги)."),
            callback = function() end,
        }
    end
    for _, form in ipairs(forms) do
        sub[#sub + 1] = {
            text = (lib.filter_form == form and "●  " or "     ") .. tostring(workFormLabel(form) or form),
            callback = function()
                lib.filter_form = form
                self:popMenu()
            end,
        }
    end
    return sub
end

-- Список жанров: теги из кеша библиотеки (+ теги скачанных книг из манифеста).
function AuthorToday:availableGenres()
    local lib = self:ensureLibraryState()
    local genres, seen = {}, {}
    for _, work in ipairs(lib.works) do
        local tags = enrichWork(work).tags or {}
        for _, tag in ipairs(tags) do
            if tag and tag ~= "" and not seen[tag] then
                seen[tag] = true
                genres[#genres + 1] = tag
            end
        end
    end
    table.sort(genres, function(a, b) return ATUtils.lower(a) < ATUtils.lower(b) end)
    return genres
end

function AuthorToday:buildGenreFilterItems()
    local lib = self:ensureLibraryState()
    local sub = {
        {
            text = (lib.filter_genre == nil and "●  " or "     ") .. _("Все жанры"),
            callback = function()
                lib.filter_genre = nil
                self:popMenu()
            end,
        },
        {
            text = (lib.filter_genre == "" and "●  " or "     ") .. _("Без жанра"),
            callback = function()
                lib.filter_genre = ""
                self:popMenu()
            end,
        },
    }
    local genres = self:availableGenres()
    if #genres == 0 then
        sub[#sub + 1] = {
            text = _("Жанры появятся после скачивания книг (теги приходят с деталями книги)."),
            callback = function() end,
        }
    end
    for _, genre in ipairs(genres) do
        sub[#sub + 1] = {
            text = (lib.filter_genre == genre and "●  " or "     ") .. genre,
            callback = function()
                lib.filter_genre = genre
                self:popMenu()
            end,
        }
    end
    if not Storage:read("web_mode") and #lib.works > 0 then
        sub[#sub + 1] = {
            text = _("Собрать жанры всех книг с сервера"),
            callback = function()
                self:collectGenresFromServer()
            end,
        }
    end
    return sub
end

function AuthorToday:buildStatusFilterItems()
    local lib = self:ensureLibraryState()
    local sub = {
        {
            text = (lib.filter_status == nil and "●  " or "     ") .. _("Все"),
            callback = function()
                lib.filter_status = nil
                self:popMenu()
            end,
        },
    }
    for _, key in ipairs({ "finished", "ongoing" }) do
        sub[#sub + 1] = {
            text = (lib.filter_status == key and "●  " or "     ") .. STATUS_LABELS[key],
            callback = function()
                lib.filter_status = key
                self:popMenu()
            end,
        }
    end
    return sub
end

-- Единый поиск: название, автор, цикл.
function AuthorToday:editLibrarySearch()
    local lib = self:ensureLibraryState()
    showInputDialog(_("Поиск по библиотеке"),
        lib.query or "",
        "фрагмент названия, имени автора или цикла", nil, function(value)
        value = ATUtils.trim(value or "")
        lib.query = value ~= "" and ATUtils.lower(value) or nil
        self:refreshMenuSafe()
    end)
end

-- Список работ, прошедших все фильтры и поиск (обогащённые копии).
function AuthorToday:filteredLibraryWorks()
    local lib = self:ensureLibraryState()
    local shown = {}
    for _, work in ipairs(lib.works) do
        if lib.filter == "all" or (work.inLibraryState or "") == lib.filter then
            local view = enrichWork(work)
            local tags = view.tags or {}
            local has_tags = #tags > 0
            local status_ok = true
            if lib.filter_status == "finished" then
                status_ok = view.isFinished == true
            elseif lib.filter_status == "ongoing" then
                status_ok = view.isFinished ~= true
            end
            local form_ok = lib.filter_form == nil
                or (view.workForm or "") == lib.filter_form
            local genre_ok = true
            if lib.filter_genre == "" then
                genre_ok = not has_tags
            elseif lib.filter_genre ~= nil then
                genre_ok = false
                for _, tag in ipairs(tags) do
                    if tag == lib.filter_genre then genre_ok = true break end
                end
            end
            if status_ok and form_ok and genre_ok
                and ATUtils.workMatchesQuery(view, lib.query) then
                shown[#shown + 1] = view
            end
        end
    end
    ATUtils.sortWorks(shown, lib.sort)
    return shown
end

function AuthorToday:buildLibraryItems()
    local lib = self:ensureLibraryState()
    local selected = Storage:read("selected_works") or {}
    local items = {}

    local shown = self:filteredLibraryWorks()

    local cache = Storage:read("library_cache")
    local cached_at = cache and cache.cached_at or nil
    local info = T(_("Книг: %1 • показано: %2 • отмечено: %3"),
        #lib.works, #shown, self:countSelectedWorks())
    if cached_at then
        info = info .. T(_(" • список от %1"), os.date("%d.%m.%Y %H:%M", cached_at))
    end
    items[#items + 1] = { text = info, callback = function() end }

    items[#items + 1] = {
        text = T(_("Фильтр: %1"), SHELF_LABELS[lib.filter]),
        callback = function()
            self:openSubmenu(_("Фильтр по полке"), self.buildFilterItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Сортировка: %1"), SORT_LABELS[lib.sort] or lib.sort),
        callback = function()
            self:openSubmenu(_("Сортировка"), self.buildSortItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Форма: %1"), lib.filter_form
            and tostring(workFormLabel(lib.filter_form) or lib.filter_form) or _("все")),
        callback = function()
            self:openSubmenu(_("Фильтр по форме"), self.buildFormFilterItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Жанр: %1"), lib.filter_genre == nil and _("все")
            or (lib.filter_genre == "" and _("без жанра") or lib.filter_genre)),
        callback = function()
            self:openSubmenu(_("Фильтр по жанру"), self.buildGenreFilterItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Статус: %1"), lib.filter_status == nil and _("все")
            or STATUS_LABELS[lib.filter_status]),
        callback = function()
            self:openSubmenu(_("Фильтр по завершённости"), self.buildStatusFilterItems)
        end,
    }
    items[#items + 1] = {
        text = lib.query and T(_("Поиск: «%1» (нажмите, чтобы изменить)"), lib.query)
            or _("Поиск по названию / автору / циклу"),
        callback = function()
            self:editLibrarySearch()
        end,
    }
    if lib.query or lib.filter_form or lib.filter_genre or lib.filter_status or lib.filter ~= "all" then
        items[#items + 1] = {
            text = _("Сбросить поиск и фильтры"),
            callback = function()
                lib.query = nil
                lib.filter_form = nil
                lib.filter_genre = nil
                lib.filter_status = nil
                lib.filter = "all"
                self:refreshMenu()
            end,
        }
    end
    items[#items + 1] = {
        text = _("Обновить список с сервера"),
        callback = function()
            self:refreshLibraryList()
        end,
    }
    items[#items + 1] = {
        text = T(_("Отметить показанные (%1)"), #shown),
        callback = function()
            local sel = Storage:read("selected_works") or {}
            for _, work in ipairs(shown) do sel[tostring(work.id)] = true end
            Storage:write("selected_works", sel)
            self:refreshMenu()
        end,
    }
    items[#items + 1] = {
        text = _("Снять все отметки"),
        callback = function()
            Storage:write("selected_works", {})
            self:refreshMenu()
        end,
    }

    if #shown == 0 then
        items[#items + 1] = {
            text = lib.works and #lib.works > 0
                and _("Ничего не найдено по текущим фильтрам и поиску.")
                or _("Список пуст. Нажмите «Обновить список с сервера» (нужна сеть)."),
            callback = function() end,
        }
        return items
    end

    for _, view in ipairs(shown) do
        local work_id = tostring(view.id)
        local is_selected = selected[work_id] and true or false
        local downloaded = Storage:getWork(work_id)
        local title = (view.authorFIO and view.authorFIO ~= ""
                and (view.authorFIO .. " — ") or "") .. (view.title or work_id)
        local suffix = ""
        if downloaded then suffix = suffix .. " • скачана" end
        local shelf = shelfShortLabel(view.inLibraryState)
        if shelf then suffix = suffix .. " • " .. shelf end
        if view.isFinished == false then suffix = suffix .. " • онгоинг" end
        local updated = formatIsoDate(view.lastUpdateTime or view.lastModificationTime)
        if updated then suffix = suffix .. " • обн. " .. updated end
        items[#items + 1] = {
            text = (is_selected and "[v] " or "[   ] ") .. title .. suffix,
            callback = function()
                self:openSubmenu(title, function()
                    return self:buildLibraryWorkItems(view)
                end)
            end,
        }
    end
    return items
end

-- Действия над одной книгой из браузера библиотеки.
function AuthorToday:buildLibraryWorkItems(lib_work)
    local work_id = tostring(lib_work.id)
    local selected = Storage:read("selected_works") or {}
    local downloaded = Storage:getWork(work_id)
    local items = {}

    -- сводка о книге: форма, цикл, статус, обновление, чтение
    -- (данные кеша библиотеки, дополненные манифестом скачанной книги)
    local view = enrichWork(lib_work)
    local info_lines = {}
    local form = workFormLabel(view.workForm)
    if form then info_lines[#info_lines + 1] = T(_("Форма: %1"), tostring(form)) end
    if view.seriesTitle and view.seriesTitle ~= "" then
        info_lines[#info_lines + 1] = T(_("Цикл: %1"), tostring(view.seriesTitle))
    end
    if view.isFinished ~= nil then
        info_lines[#info_lines + 1] = view.isFinished and _("Статус: завершена") or _("Статус: онгоинг")
    end
    local updated = formatIsoDate(view.lastUpdateTime or view.lastModificationTime)
    if updated then info_lines[#info_lines + 1] = T(_("Обновлено автором: %1"), updated) end
    local added = formatIsoDate(view.addedToLibraryTime)
    if added then info_lines[#info_lines + 1] = T(_("В библиотеке с %1"), added) end
    local last_read = formatIsoDate(view.lastReadTime)
    if last_read then info_lines[#info_lines + 1] = T(_("Последнее чтение: %1"), last_read) end
    items[#items + 1] = {
        text = #info_lines > 0 and table.concat(info_lines, "\n")
            or _("Подробные данные появятся после обновления списка с сервера."),
        callback = function() end,
    }

    items[#items + 1] = {
        text = downloaded and _("Синхронизировать (обновить книгу)") or _("Скачать книгу"),
        callback = function()
            self:syncSingleWork(lib_work)
        end,
    }
    items[#items + 1] = {
        text = selected[work_id]
            and _("Снять отметку синхронизации")
            or _("Отметить для синхронизации"),
        callback = function()
            local sel = Storage:read("selected_works") or {}
            if sel[work_id] then sel[work_id] = nil else sel[work_id] = true end
            Storage:write("selected_works", sel)
            self:refreshMenu()
        end,
    }
    if downloaded then
        items[#items + 1] = {
            text = _("Открыть книгу (потребует выхода из плагина)"),
            callback = function()
                self:openBook(downloaded.path, downloaded.title)
            end,
        }
        items[#items + 1] = {
            text = _("Настройки книги"),
            callback = function()
                local book_title = downloaded.title or work_id
                self:openSubmenu(T(_("Настройки книги — %1"), book_title), function()
                    return self:buildBookSettingsItems(work_id)
                end)
            end,
        }
        items[#items + 1] = {
            text = _("Удалить скачанный файл и кеш"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Удалить «%1» и её кеш?"), downloaded.title or work_id),
                    ok_text = _("Удалить"),
                    ok_callback = function()
                        pcall(os.remove, downloaded.path)
                        Storage:removeWorkCache(work_id)
                        Storage:removeWork(work_id)
                        self:refreshMenu()
                    end,
                })
            end,
        }
    else
        items[#items + 1] = {
            text = _("Настройки книги доступны после скачивания"),
            callback = function() end,
        }
    end
    return items
end

-- Обновление списка библиотеки с сервера (без скачивания книг).
function AuthorToday:refreshLibraryList()
    connectedOrWait(function()
        Trapper:wrap(function()
            if not self:prepareSync(false) then return end
            local library = self:fetchLibrary()
            Trapper:reset()
            if library.ok then
                self:refreshMenuSafe()
                UIManager:show(InfoMessage:new{
                    text = T(_("Список библиотеки обновлён: %1 книг."), #library.works),
                    timeout = 4,
                })
            else
                UIManager:show(InfoMessage:new{
                    text = _("Author.Today: ") .. (library.error or "?"), timeout = 6 })
            end
        end)
    end)
end

-- ------------------------------------------------------------------
-- Скачанные книги
-- ------------------------------------------------------------------

function AuthorToday:showDownloadedBooks()
    -- openSubmenu, а не showMenu: стек сохраняется, «← Назад» ведёт в корень
    self:openSubmenu(_("Скачанные книги"), self.buildDownloadedItems)
end

function AuthorToday:buildDownloadedItems()
    local works = Storage:listWorks()
    local items = {}
    if #works == 0 then
        items[#items + 1] = {
            text = _("Скачанных книг пока нет — используйте «Моя библиотека» или «Скачать книгу по URL/ID»"),
            callback = function() end,
        }
        return items
    end
    for _, work in ipairs(works) do
        local label = (work.author and work.author ~= ""
                and (work.author .. " — ") or "") .. (work.title or work.id)
        items[#items + 1] = {
            text = label,
            callback = function()
                self:openSubmenu(label, function()
                    return self:buildDownloadedWorkItems(work)
                end)
            end,
        }
    end
    return items
end

function AuthorToday:buildDownloadedWorkItems(work)
    local work_id = tostring(work.id)
    return {
        {
            text = _("Открыть книгу (потребует выхода из плагина)"),
            callback = function()
                self:openBook(work.path, work.title)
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
                self:openSubmenu(T(_("Настройки книги — %1"), work.title or work_id), function()
                    return self:buildBookSettingsItems(work_id)
                end)
            end,
        },
        {
            text = _("Удалить книгу и кеш"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Удалить «%1» и её кеш?"), work.title or work_id),
                    ok_text = _("Удалить"),
                    ok_callback = function()
                        pcall(os.remove, work.path)
                        Storage:removeWorkCache(work_id)
                        Storage:removeWork(work.id)
                        self:popMenu() -- назад к списку скачанных (уже без книги)
                    end,
                })
            end,
        },
    }
end

--[[
Открывает скачанный FB2 в ридере KOReader. Открытие книги полностью заменяет
экран плагина, поэтому по требованию пользователя операция всегда
подтверждается: «операция потребует выхода из плагина — выполнить?».
already_confirmed=true используется, когда пользователь уже ответил «да»
на тот же вопрос сразу после скачивания.
]]
function AuthorToday:openBook(path, title, already_confirmed)
    if not already_confirmed then
        UIManager:show(ConfirmBox:new{
            text = T(_("Операция «Открыть книгу» потребует выхода из плагина.\n\nОткрыть «%1»?"),
                title or tostring(path)),
            ok_text = _("Да"),
            cancel_text = _("Нет"),
            ok_callback = function()
                self:openBook(path, title, true)
            end,
        })
        return
    end
    self:closeMenu()
    local ReaderUI_ok, ReaderUI = pcall(require, "apps/reader/readerui")
    local ok = ReaderUI_ok and pcall(function()
        ReaderUI:showReader(path)
    end)
    if not ok then
        UIManager:show(InfoMessage:new{
            text = _("Не удалось открыть файл: ") .. tostring(path), timeout = 4 })
    end
end

-- Обновление одной книги (из списка скачанных).
function AuthorToday:updateOneWork(work_id)
    connectedOrWait(function()
        Trapper:wrap(function()
            if not self:prepareSync() then return end
            local stats, failed = self:syncWorksList({ { id = tostring(work_id) } })
            self:refreshMenuSafe()
            self:showSyncSummary(stats, failed)
        end)
    end)
end

-- ------------------------------------------------------------------
-- Настройки книги (per-book поверх глобальных)
-- ------------------------------------------------------------------

-- Универсальный подменю-выбор значения per-book настройки: по выбору
-- значение сохраняется и происходит возврат к настройкам книги.
function AuthorToday:buildChoiceItems(work_id, key, choices)
    local sub = {}
    for _, choice in ipairs(choices) do
        local current = select(1, Storage:workSetting(work_id, key))
        sub[#sub + 1] = {
            text = (current == choice.value and "●  " or "     ") .. choice.label,
            callback = function()
                Storage:setWorkSetting(work_id, key, choice.value)
                self:popMenu() -- назад к настройкам книги (обновлённым)
            end,
        }
    end
    return sub
end

function AuthorToday:buildBookSettingsItems(work_id)
    local work = Storage:getWork(work_id)
    local title = work and work.title or tostring(work_id)

    local mode_value = select(1, Storage:workSetting(work_id, "update_mode"))
    local cover_value = select(1, Storage:workSetting(work_id, "add_cover"))
    local images_value = select(1, Storage:workSetting(work_id, "add_images"))

    local mode_label = _("по умолчанию")
    if mode_value == "full" then mode_label = _("полная перекачка")
    elseif mode_value == "incremental" then mode_label = _("только новые главы") end
    local cover_label = cover_value == nil and _("по умолчанию")
        or (cover_value and _("вкл") or _("выкл"))
    local images_label = images_value == nil and _("по умолчанию")
        or (images_value and _("вкл") or _("выкл"))

    return {
        {
            text = T(_("Режим обновления: %1"), mode_label),
            callback = function()
                self:openSubmenu(T(_("Режим обновления — %1"), title), function()
                    return self:buildChoiceItems(work_id, "update_mode", {
                        { value = nil, label = _("По умолчанию (глобальный)") },
                        { value = "incremental", label = _("Только новые главы") },
                        { value = "full", label = _("Полная перекачка") },
                    })
                end)
            end,
        },
        {
            text = T(_("Обложка: %1"), cover_label),
            callback = function()
                self:openSubmenu(T(_("Обложка — %1"), title), function()
                    return self:buildChoiceItems(work_id, "add_cover", {
                        { value = nil, label = _("По умолчанию (глобальная настройка)") },
                        { value = true, label = _("Всегда качать") },
                        { value = false, label = _("Не качать") },
                    })
                end)
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), images_label),
            callback = function()
                self:openSubmenu(T(_("Картинки в главах — %1"), title), function()
                    return self:buildChoiceItems(work_id, "add_images", {
                        { value = nil, label = _("По умолчанию (глобальная настройка)") },
                        { value = true, label = _("Всегда качать") },
                        { value = false, label = _("Не качать") },
                    })
                end)
            end,
        },
        {
            text = _("Сбросить настройки книги"),
            callback = function()
                Storage:setWorkSetting(work_id, "update_mode", nil)
                Storage:setWorkSetting(work_id, "add_cover", nil)
                Storage:setWorkSetting(work_id, "add_images", nil)
                self:refreshMenu()
            end,
        },
    }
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
        description = _("Вставьте адрес страницы книги (…/work/12345, …/reader/12345) или числовой id."),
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
                        local work_id = parseWorkId(value)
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
            if not self:prepareSync() then return end
            local stats, failed = self:syncWorksList({
                { id = tostring(work_id), title = T(_("Книга %1"), work_id) },
            })
            local ok = (stats.fresh + stats.updated + stats.unchanged) > 0
            if not ok then
                Trapper:reset()
                UIManager:show(InfoMessage:new{
                    text = _("Ошибка скачивания: ") .. (failed and failed[1] or "?"),
                    timeout = 10,
                })
                return
            end
            Trapper:reset()
            local work = Storage:getWork(work_id)
            self:refreshMenuSafe()
            UIManager:show(ConfirmBox:new{
                text = T(_("Книга скачана: %1\n\nОткрыть её сейчас? Операция потребует выхода из плагина."),
                    work and work.title or tostring(work_id)),
                ok_text = _("Да"),
                cancel_text = _("Нет"),
                ok_callback = function()
                    if work and work.path then self:openBook(work.path, work.title, true) end
                end,
            })
        end)
    end)
end

-- ------------------------------------------------------------------
-- Настройки плагина
-- ------------------------------------------------------------------

function AuthorToday:buildSettingsItems()
    local shelves = Storage:read("shelves")
    local has_login = (Storage:read("login") or "") ~= ""
    local user_name = Storage:read("user_name")

    local account_title = user_name
        and T(_("Аккаунт: %1"), user_name)
        or (has_login and _("Аккаунт: не проверен") or _("Аккаунт: не выполнен вход"))

    return {
        {
            text = account_title,
            callback = function()
                self:openSubmenu(_("Аккаунт Author.Today"), self.buildAccountItems)
            end,
        },
        {
            text = T(_("Полка «Читаю»: %1"), shelves.Reading and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Reading = not shelves.Reading
                Storage:write("shelves", shelves)
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Полка «Сохранённые»: %1"), shelves.Saved and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Saved = not shelves.Saved
                Storage:write("shelves", shelves)
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Полка «Прочитанные»: %1"), shelves.Finished and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves.Finished = not shelves.Finished
                Storage:write("shelves", shelves)
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Режим обновления: %1"),
                Storage:read("update_mode") == "full" and _("полная перекачка") or _("только новые главы")),
            callback = function()
                local new_mode = Storage:read("update_mode") == "full" and "incremental" or "full"
                Storage:write("update_mode", new_mode)
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Обложки: %1"), Storage:read("add_cover") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_cover", not Storage:read("add_cover"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), Storage:read("add_images") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_images", not Storage:read("add_images"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Автосинк при старте KOReader: %1"), Storage:read("autosync") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("autosync", not Storage:read("autosync"))
                self:refreshMenu()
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
end

function AuthorToday:buildAccountItems()
    return {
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
            text = _("Войти по Bearer-токену API (можно вставить значение целиком)"),
            callback = function()
                self:editApiToken()
            end,
        },
        {
            text = _("Войти по cookie-файлу (выгрузка из браузера)"),
            callback = function()
                self:loginByCookieFile()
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
                            self:refreshMenuSafe()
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
                        self:refreshMenuSafe()
                    end,
                })
            end,
        },
    }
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
                        self:refreshMenuSafe()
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
                    self:refreshMenuSafe()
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
    showInputDialog(_("Bearer-токен API"),
        Storage:read("api_token"),
        "access_token целиком или целиком значение куки — плагин разберёт сам",
        nil, function(token)
        token = ATUtils.trim(token or "")
        if token == "" then return end
        connectedOrWait(function()
            Trapper:wrap(function()
                Trapper:info(_("Author.Today: проверка токена…"))
                local result = Client:loginWithToken(token)
                Trapper:reset()
                if result.ok then
                    self:refreshMenuSafe()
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

-- Вход по cookie-файлу: пользователь выгружает куки author.today из браузера
-- (расширения «Get cookies.txt»/«EditThisCookie» — в формате Netscape или JSON),
-- копирует файл на устройство и выбирает его в этом диалоге.
function AuthorToday:loginByCookieFile()
    local function importFromFile(path)
        local file = io.open(path, "rb")
        if not file then
            UIManager:show(InfoMessage:new{
                text = _("Не удалось открыть файл: ") .. tostring(path), timeout = 5 })
            return
        end
        local text = file:read("*a")
        file:close()
        connectedOrWait(function()
            Trapper:wrap(function()
                Trapper:info(_("Author.Today: импорт кук…"))
                local imported = Client:importCookieJar(text)
                if not imported.ok then
                    Trapper:reset()
                    UIManager:show(InfoMessage:new{
                        text = _("Куки не приняты: ") .. (imported.error or "?"), timeout = 6 })
                    return
                end
                Trapper:info(_("Author.Today: проверка веб-сессии…"))
                local result = Client:checkWebSession()
                Trapper:reset()
                if result.ok then
                    self:refreshMenuSafe()
                    UIManager:show(InfoMessage:new{
                        text = T(_("Вход по кукам выполнен: %1 (id %2).\nДоступны синхронизация полок и скачивание книг."),
                            result.user and result.user.name or "?",
                            tostring(result.user and result.user.id or "?")),
                        timeout = 6,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Куки не приняты: ") .. (result.error or "?"), timeout = 7 })
                end
            end)
        end)
    end

    local chooser_ok, PathChooser = pcall(require, "ui/widget/pathchooser")
    if chooser_ok and PathChooser then
        local ok_shown = pcall(function()
            UIManager:show(PathChooser:new{
                title = _("Выберите файл кук author.today"),
                select_file = true,
                select_directory = false,
                onConfirm = function(chosen)
                    importFromFile(chosen)
                end,
            })
        end)
        if ok_shown then return end
    end

    -- запасной вариант: ввод пути к файлу вручную
    showInputDialog(_("Путь к файлу кук author.today"), "", "например /mnt/ext1/cookies.txt", nil, function(value)
        local path = ATUtils.trim(value or "")
        if path ~= "" then importFromFile(path) end
    end)
end

function AuthorToday:editDownloadFolder()
    showInputDialog(_("Папка загрузки книг"), Storage:getDownloadFolder(), nil, nil, function(folder)
        folder = ATUtils.trim(folder)
        if folder ~= "" then
            Storage:write("download_folder", folder)
            ensureDir(folder)
        end
        self:refreshMenuSafe()
    end)
end

function AuthorToday:editRequestDelay()
    showInputDialog(_("Пауза между запросами (сек)"), tostring(Storage:read("request_delay")), "например 1", nil, function(value)
        local delay = tonumber(ATUtils.trim(value))
        if delay and delay >= 0.2 and delay <= 10 then
            Storage:write("request_delay", delay)
        end
        self:refreshMenuSafe()
    end)
end

-- ------------------------------------------------------------------
-- Автосинхронизация при старте
-- ------------------------------------------------------------------

-- Тихая синхронизация выбранных полок при старте KOReader: без подтверждения
-- (настройка «Автосинк» включается пользователем осознанно), инкрементальная —
-- обычно заканчивается ещё до загрузки обложек.
function AuthorToday:tryAutoSync()
    if not Storage:read("autosync") then return end
    connectedOrWait(function()
        Trapper:wrap(function()
            local auth_ok = self:prepareSync(false)
            if not auth_ok then return end
            local library = self:fetchLibrary()
            if not library.ok then
                Trapper:reset()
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
                return
            end
            if not self:prepareSync(true) then return end
            local stats, failed = self:syncWorksList(selected)
            Storage:write("library_last_sync", os.time())
            Trapper:reset()
            if stats.fresh + stats.updated > 0 then
                UIManager:show(InfoMessage:new{
                    text = self:buildSyncSummary(stats, failed),
                    timeout = 6,
                })
            end
        end)
    end)
end

-- ------------------------------------------------------------------
-- Синхронизация одной книги
-- ------------------------------------------------------------------

--[[
Синхронизирует одну книгу из библиотеки. Возвращает ok, err.
Запись о книге в манифесте создаётся/обновляется.

Кеш скачанного (HTML глав, обложка, meta.json) лежит во временной папке
кеша плагина (AuthorTodayStorage:getCacheDir), готовый FB2 — в папке загрузки.
meta.json хранит по каждой главе crc32 расшифрованного HTML и время её
последнего изменения на сайте — по ним инкрементальный режим находит
изменённые главы онгоинга без полной перекачки.
]]
function AuthorToday:syncOneWork(lib_work, stats)
    local work_id = tostring(lib_work.id)

    -- одноразовая миграция старого кеша (HTML лежал рядом с книгой)
    pcall(function() Storage:migrateWorkCache(work_id) end)

    -- метаданные книги: мобильный API, при неудаче — страница ридера;
    -- в cookie-режиме API недоступен (Bearer-токена нет), берём сразу ридер
    local details, chapters_remote, err
    local details_result
    if Storage:read("web_mode") then
        details_result = { ok = false, error = "cookie-режим: метаданные со страницы книги" }
    else
        details_result = Client:getWorkDetails(work_id)
    end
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
    local prev_entry = Storage:getWork(work_id)
    local add_cover = select(1, Storage:workSetting(work_id, "add_cover"))
    local add_images = select(1, Storage:workSetting(work_id, "add_images"))
    local mode = select(1, Storage:workSetting(work_id, "update_mode"))

    -- папка кеша книги (temp): HTML глав и обложка
    local cache_dir = Storage:getWorkCacheDir(work_id)

    -- обложка
    local cover = nil
    if add_cover then
        local cover_url = details.coverUrl
        if cover_url and cover_url:find("format=webp") then
            cover_url = cover_url:gsub("%?.*$", "")
        end
        if cover_url then
            local cover_path = cache_dir .. "/cover.img"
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

    -- какие главы качать: нет в кеше / изменилась дата изменения на сайте /
    -- изменилась длина текста (см. ATUtils.diffChapters)
    local cached_ids = Storage:getCachedChapterIds(work_id)
    local cached_meta = Storage:loadWorkMeta(work_id)
    local to_fetch = ATUtils.diffChapters(chapters_remote, cached_ids, mode, cached_meta)

    local failed_chapters = {}
    for i, chapter in ipairs(to_fetch) do
        Trapper:info(T(_("Author.Today: %1 — глава %2/%3"), details.title or work_id, i, #to_fetch))
        local chapter_result = Client:fetchChapter(work_id, chapter.id)
        if chapter_result.ok then
            writeFile(ATUtils.chapterCachePath(Storage:getCacheDir(), work_id, chapter.id), chapter_result.html)
            cached_ids[chapter.id] = true
            cached_meta[chapter.id] = {
                crc32 = ATUtils.crc32(chapter_result.html),
                update_time = chapter.lastModificationTime,
                text_length = tonumber(chapter.textLength),
                title = chapter.title,
            }
        else
            failed_chapters[#failed_chapters + 1] = chapter_result.error
        end
    end
    Storage:saveWorkMeta(work_id, cached_meta)

    -- сборка FB2 из всего кеша (в порядке сервера)
    local chapters_for_fb2 = {}
    local cached_any = 0
    for _, chapter in ipairs(chapters_remote) do
        if not (chapter.isAvailable == false or chapter.isDraft == true) then
            local path = ATUtils.chapterCachePath(Storage:getCacheDir(), work_id, chapter.id)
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
        -- подробная диагностика: почему не скачалось ни одной главы
        local drafts, hidden = 0, 0
        for _, chapter in ipairs(chapters_remote) do
            if chapter.isDraft == true then
                drafts = drafts + 1
            elseif chapter.isAvailable == false then
                hidden = hidden + 1
            end
        end
        local diag = T(_("Глав в книге: %1, доступно: %2, черновики: %3, недоступны: %4."),
            #chapters_remote, #chapters_remote - drafts - hidden, drafts, hidden)
        if #failed_chapters > 0 then
            diag = diag .. "\n" .. _("Первая ошибка: ") .. failed_chapters[1]
        end
        return false, diag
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
    if prev_entry and prev_entry.path and prev_entry.path ~= path then
        pcall(os.remove, prev_entry.path)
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
        in_library_state = lib_work.inLibraryState
            or (prev_entry and prev_entry.in_library_state),
        last_sync = os.time(),
        chapters = {},
        -- поля для фильтров и сортировок браузера библиотеки
        work_form = details.workForm,
        series_title = details.seriesTitle,
        series_order = details.seriesOrder,
        tags = details.tags or {},
        is_finished = details.isFinished,
        last_update_time = details.lastUpdateTime or details.lastModificationTime,
    }
    for _, chapter in ipairs(chapters_for_fb2) do
        manifest_entry.chapters[#manifest_entry.chapters + 1] = {
            id = chapter.id,
            title = chapter.title,
        }
    end
    Storage:saveWork(manifest_entry)

    if stats then
        local had_before = prev_entry ~= nil
        local fresh_chapters = #to_fetch - #failed_chapters
        if not had_before then
            stats.fresh = stats.fresh + 1
        elseif fresh_chapters > 0 or #failed_chapters == 0 then
            stats.updated = stats.updated + 1
        else
            stats.unchanged = stats.unchanged + 1
        end
    end

    if #failed_chapters > 0 then
        return true, nil -- книга скачана частично; ошибки глав не считаем фатальными
    end
    return true, nil
end

-- ------------------------------------------------------------------
-- Сбор жанров библиотеки с сервера (для фильтра по жанру)
-- ------------------------------------------------------------------

--[[
Жанры приходят только с /v1/work/{id}/details, поэтому для полноценного
фильтра по жанру их нужно собрать отдельно: для каждой книги без тегов
выполняется один запрос деталей, результат сохраняется в кеш библиотеки.
]]
function AuthorToday:collectGenresFromServer()
    connectedOrWait(function()
        Trapper:wrap(function()
            if not self:prepareSync(false) then return end
            local lib = self:ensureLibraryState()
            local cache = Storage:read("library_cache")
            local works = (cache and type(cache.works) == "table") and cache.works or lib.works

            local todo = {}
            for _, work in ipairs(works) do
                if not (work.tags and #work.tags > 0) then
                    todo[#todo + 1] = work
                end
            end
            Trapper:reset()

            if #todo == 0 then
                UIManager:show(InfoMessage:new{
                    text = _("Жанры всех книг уже известны."), timeout = 4 })
                return
            end

            UIManager:show(ConfirmBox:new{
                text = T(_("Для сбора жанров будет выполнено %1 запросов к сайту (по одному на книгу) — это может занять несколько минут. Запустить?"), #todo),
                ok_text = _("Собрать"),
                cancel_text = _("Отмена"),
                ok_callback = function()
                    connectedOrWait(function()
                        Trapper:wrap(function()
                            if not self:prepareSync(false) then return end
                            local collected, failed = 0, 0
                            for index, work in ipairs(todo) do
                                Trapper:info(T(_("Author.Today: жанры %1/%2 — %3"),
                                    index, #todo, work.title or tostring(work.id)))
                                local result = Client:getWorkDetails(tostring(work.id))
                                if result.ok then
                                    local details = result.details
                                    work.tags = details.tags or {}
                                    -- заодно дополняем данные для сортировок/фильтров
                                    work.workForm = work.workForm or details.workForm
                                    work.seriesTitle = work.seriesTitle or details.seriesTitle
                                    work.seriesOrder = work.seriesOrder or details.seriesOrder
                                    if work.isFinished == nil then
                                        work.isFinished = details.isFinished
                                    end
                                    work.lastUpdateTime = work.lastUpdateTime
                                        or details.lastUpdateTime
                                    collected = collected + 1
                                else
                                    failed = failed + 1
                                end
                            end
                            cache = Storage:read("library_cache")
                            if cache and type(cache.works) == "table" then
                                -- work — те же таблицы, что в кеше: сохраняем обновлённый кеш
                                Storage:write("library_cache", cache)
                            end
                            Trapper:reset()
                            self:refreshMenuSafe()
                            UIManager:show(InfoMessage:new{
                                text = T(_("Жанры собраны для %1 книг, ошибок: %2."), collected, failed),
                                timeout = 5,
                            })
                        end)
                    end)
                end,
            })
        end)
    end)
end

return AuthorToday
