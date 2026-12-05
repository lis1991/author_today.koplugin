--[[
main.lua — точка входа KOReader-плагина author_today.koplugin.

Возможности (по образцу AO3Downloader.koplugin):
  - меню «Author.Today» в главном меню KOReader;
  - «Моя библиотека» в два шага: сначала меню вида (без списка книг) —
    полка (все/«Читаю»/«Отложено»/«Прочитанные»/«Отмеченные»), сортировка
    (по последним прочитанным, дате обновления автором, дате добавления,
    названию, автору, циклу — с направлением по возрастанию/убыванию),
    фильтр по завершённости, фильтры по форме и жанру (жанры — каталог
    /v1/work/genres; обе — только при входе по паролю/токену), единый поиск
    по названию/автору/циклу, отметки книг для синхронизации; внизу кнопка
    «Открыть список» — и уже там чистый список книг без меню; тап по книге —
    сводка и действия;
  - библиотека через мобильный API: /v1/account/user-library-diff —
    полный список (без обрезки /user-library на 500 записях) с датами
    чтения/обновления/добавления, циклом, жанрами и формой; при входе
    по кукам Bearer-токен выдаётся по веб-сессии одним запросом
    (author.today/account/bearer-token), протухший токен обновляется
    автоматически (refresh-token / повторная выдача по кукам);
  - синхронизация: отмеченных книг — всегда с подтверждением и показом
    количества книг, «молча» ничего не скачивается (полки используются
    автосинком при старте и жестом «Author.Today: синхронизировать
    библиотеку»); при входе по паролю/токену книга сначала скачивается
    готовой FB2 с сервера (/v1/work/{id}/download?type=fb2), при отказе
    сервера — собирается из глав локально;
  - инкрементальные обновления: качаются только новые и изменённые главы
    (сравнение даты изменения главы и crc32 из кеша), FB2 пересобирается
    из кеша; HTML глав и обложки хранятся во временной папке кеша
    ({data}/cache/author_today) в файлах {chapterId}.html.cache — чтобы
    сканеры книг PocketBook не считали их книгами, метаданные глав —
    meta.json (crc32 + дата изменения), готовый FB2 — в обычной папке
    загрузки;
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
local ATWebParse = require("ATWebParse")

local AuthorToday = WidgetContainer:extend{
    name = "author_today",
    is_doc_only = false,
    _menu_stack = nil,      -- стек уровней меню: { { title, build } }
    _menu_container = nil,
    _menu_widget = nil,
    _menu_item_busy = nil,  -- true между выбором пункта и его close_callback
    _lib = nil,             -- состояние браузера библиотеки (фильтр, сортировка)
    _autosync_scheduled = false,
}

-- ------------------------------------------------------------------
-- Общие помощники
-- ------------------------------------------------------------------

-- Короткие обёртки сообщений (вместо повторов UIManager:show(InfoMessage…)).
local function showInfo(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 5 })
end

-- Сообщение об ошибке с единым префиксом плагина.
local function showError(error_text, timeout)
    showInfo(_("Author.Today: ") .. (error_text or "?"), timeout)
end

-- Неинтерактивная строка меню: заголовки секций, сводки, подсказки.
-- ВАЖНО: не называть параметры таких функций «_» — имя _ занято gettext
-- (см. «Ошибка построения меню» в buildSettingsItems).
local function infoItem(text)
    return { text = text, callback = function() end }
end

-- Долгий текст (аннотация, примечания автора, описания цикла/подборки,
-- «О себе» автора, список ошибок синхронизации): окно фиксированной высоты
-- с прокруткой (закрытие — тап, timeout nil → не закрывается само).
-- ВАЖНО: InfoMessage без height на длинном тексте уходит в автоподбор шрифта
-- KOReader'а (кадр выше экрана → уменьшение шрифта по 1 с полной перевёрсткой
-- всего текста на каждый шаг); на части сборок это зависало интерфейс до
-- принудительного закрытия (нажатие «Описание подборки» 2026-12). Окно с
-- height рендерится через ScrollTextWidget — высота стабильна, текст
-- прокручивается свайпом, шрифт не уменьшается.
local function showLongInfo(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        height = Screen:getHeight() * 0.6,
        timeout = timeout,
    })
end

local function showTextInfo(text)
    showLongInfo(text)
end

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
-- «Saved» на сайте называется «Сохранённые», в плагине — «Отложено» (как её
-- называет пользователь); «Отмеченные» — локальная полка из отметок
-- «синхронизировать отмеченные» (selected_works), на сервере её нет.
local SHELF_LABELS = {
    all = _("Все книги"),
    Reading = _("«Читаю»"),
    Saved = _("«Отложено»"),
    Finished = _("«Прочитанные»"),
    Marked = _("«Отмеченные»"),
}

local function shelfShortLabel(state)
    if state == "Reading" then return _("читаю")
    elseif state == "Saved" then return _("отложено")
    elseif state == "Finished" then return _("прочитано")
    elseif state == "Marked" then return _("отмечено") end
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

-- Список вариантов сортировки для меню библиотеки (и тестов).
local function sortEntries()
    local entries = {}
    for _, key in ipairs(SORT_KEYS) do
        entries[#entries + 1] = { value = key, label = SORT_LABELS[key] }
    end
    return entries
end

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

-- Карта id жанра → название из кеша каталога /v1/work/genres (Storage
-- genres_cache; загружается по кнопке в подменю «Жанр»).
local function genreTitlesById()
    local cache = Storage:read("genres_cache")
    local map = {}
    if cache and type(cache.items) == "table" then
        for _, genre in ipairs(cache.items) do
            map[tonumber(genre.id) or genre.id] = tostring(genre.title)
        end
    end
    return map
end

-- Жанры книги из мобильного API: идентификаторы genreId/firstSubGenreId/
-- secondSubGenreId приходят прямо в списке библиотеки (WorkMetaInfo) —
-- сопоставление с каталогом жанров не требует запросов по каждой книге.
local function workGenreIds(source)
    local ids = {}
    for _, key in ipairs({ "genreId", "firstSubGenreId", "secondSubGenreId" }) do
        local gid = tonumber(source[key])
        if gid then ids[#ids + 1] = gid end
    end
    return ids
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
    -- жанры: из записи библиотеки; для скачанных книг — из манифеста
    local genre_ids = workGenreIds(work)
    if #genre_ids == 0 and manifest and type(manifest.genre_ids) == "table" then
        for _, gid in ipairs(manifest.genre_ids) do
            local num = tonumber(gid)
            if num then genre_ids[#genre_ids + 1] = num end
        end
    end
    view.genre_ids = genre_ids
    if #genre_ids > 0 then
        local by_id = genreTitlesById()
        local titles = {}
        for _, gid in ipairs(genre_ids) do
            if by_id[gid] then titles[#titles + 1] = by_id[gid] end
        end
        view.genre_titles = titles
    end
    return view
end

-- Полки, разрешённые для синхронизации (настройки пользователя).
-- У установок, сделанных до появления полки «Отмеченные», её флага в
-- настройках нет — считаем включённой (пользователь отмечает книги явно,
-- поэтому синхронизировать их по умолчанию безопасно и удобно).
local function allowedShelves()
    local shelves = Storage:read("shelves") or {}
    if shelves.Marked == nil then shelves.Marked = true end
    return shelves
end

-- Отметки «синхронизировать отмеченные»: { [workId] = true } (значение по
-- умолчанию — пустая таблица, см. Storage.defaults).
local function selectedWorks()
    return Storage:read("selected_works") or {}
end

-- Подпись книги в списках: «Автор — Название» (без автора, если пусто).
local function authorTitleLabel(author, title, fallback)
    return (author and author ~= "" and (author .. " — ") or "") .. (title or fallback or "")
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

-- Сетевая операция в Trapper-обёртке: общая оболочка для всех действий,
-- ходящих в сеть (при отсутствии сети — откладывается до подключения).
local function networkJob(callback)
    connectedOrWait(function()
        Trapper:wrap(callback)
    end)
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

ВАЖНО про close_callback: Menu:onMenuSelect вызывает close_callback ПОСЛЕ
выбора любого пункта без sub_item_table (меню при этом остаётся на экране).
Без обёртки колбэков это закрывало бы плагин целиком при каждом действии,
уходящем в Trapper/диалоги (синхронизация, вход, поиск) — «выкидывает из
плагина». Поэтому каждый колбэк помечает _menu_item_busy, а close_callback
разбирает стек только при настоящем закрытии окна (кнопка ✕, свайп, тап
мимо меню) или когда колбэк сам уже перерисовал меню.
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
        -- по требованию пользователя: в каждом меню, кроме главного, кроме
        -- «назад» есть кнопка возврата на главную страницу плагина
        items[#items + 1] = {
            text = _("На главную"),
            callback = function() self:showMainMenu() end,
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
            infoItem(T(_("Ошибка построения меню: %1"),
                ok and "неверный формат пунктов" or tostring(built))),
        }
    end
    for _, item in ipairs(built) do
        -- обёртка колбэка: пункт обрабатывается — меню не закрывать
        if type(item.callback) == "function" then
            local callback = item.callback
            item.callback = function()
                self._menu_item_busy = true
                callback()
            end
        end
        items[#items + 1] = item
    end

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
    -- close_callback вызывается Menu: (а) после выбора пункта — см. выше;
    -- (б) при настоящем закрытии окна. Разбираем стек только в случае (б).
    menu.close_callback = function()
        local item_busy = self._menu_item_busy
        self._menu_item_busy = nil
        if self._menu_container ~= menu_container or item_busy then return end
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
-- Безопасно вызывать из диалогов: если меню закрыто, ничего не рисует.
function AuthorToday:refreshMenu()
    if self._menu_stack and #self._menu_stack > 0 then
        self:renderMenu()
    end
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
    local count = 0
    for _ in pairs(selectedWorks()) do count = count + 1 end
    return count
end

-- Список отмеченных книг: обогащаем данными из кеша библиотеки и манифеста,
-- чтобы в прогрессе синхронизации показывались названия, а не только id.
function AuthorToday:getSelectedWorksList()
    local by_id = {}
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            by_id[tostring(work.id)] = work
        end
    end
    local list = {}
    for work_id in pairs(selectedWorks()) do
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
        text = _("Подборки (мои и подписки)"),
        callback = function()
            self:openCollectionsMenu()
        end,
    }
    items[#items + 1] = {
        text = _("Люди, на которых я подписан"),
        callback = function()
            self:openSubscriptionsMenu()
        end,
    }
    items[#items + 1] = {
        text = T(_("Синхронизировать отмеченные (%1)"), selected_count),
        callback = function()
            self:syncMarked()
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
        showError(auth.error)
        return false
    end
    if not need_session then return true end
    Trapper:info(_("Author.Today: открытие веб-сессии…"))
    local session = Client:ensureWebSession()
    if not session.ok then
        Trapper:reset()
        showError(session.error)
        return false
    end
    return true
end

--[[
Загружает библиотеку аккаунта и кладёт её в кеш настроек: браузер библиотеки
открывается мгновенно и офлайн. Вызывать внутри Trapper:wrap.

Основной путь — мобильный API /v1/account/user-library-diff: полный список
при первом обновлении, дальше только изменения (все 1149+ книг без обрезки
/user-library на 500 записях, с датами чтения/обновления/добавления, циклом,
жанрами и формой — данные для сортировок и фильтров). Токен для API есть при
входе по паролю/токену; в cookie-режиме он выдаётся по кукам одним запросом
(author.today/account/bearer-token). Если и там не вышло (сессия истекла) —
fallback на страницы сайта, но в них нет дат и циклов, о чём сообщаем.
Возвращает { ok, works?, error? }.
]]
function AuthorToday:fetchLibrary()
    Trapper:info(_("Author.Today: загрузка библиотеки…"))
    local diff = Client:getLibraryDiff(Storage:read("library_api_sync"))
    local works
    if diff.ok then
        local cache = Storage:read("library_cache") or { works = {} }
        works = ATUtils.mergeLibraryDiff(cache.works, diff.works, diff.deleted_ids)
        -- отметка времени для следующего инкрементального запроса (UTC ISO)
        Storage:write("library_api_sync", os.date("!%Y-%m-%dT%H:%M:%SZ", os.time()))
        Trapper:info(T(_("Author.Today: библиотека через API (%1 книг)"), #works))
    elseif Storage:read("web_mode") then
        local web = Client:getUserLibraryFromWeb()
        if not web.ok then
            return { ok = false, error = diff.error or web.error }
        end
        works = web.works
        Trapper:info(_("Author.Today: библиотека со страниц сайта — без дат и циклов; проверьте куки, чтобы включить API"))
    else
        return { ok = false, error = diff.error }
    end
    Storage:write("library_cache", { works = works, cached_at = os.time() })
    if self._lib then self._lib.works = works end
    return { ok = true, works = works }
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
    -- манифест писался без flush (см. Storage:saveWork): сбрасываем файл один раз
    Storage:flush()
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
    local summary = self:buildSyncSummary(stats, failed_titles)
    -- Короткий итог — всплывающее окно с таймаутом; список ошибок с названиями
    -- — то же скроллируемое окно, что и описания (см. showLongInfo): без
    -- таймаута (успеть прочитать) и без автоподбора шрифта на длинном тексте.
    if (failed_titles and #failed_titles >= 3) or #summary > 400 then
        showLongInfo(summary)
    else
        showInfo(summary, (stats.failed or 0) > 0 and 10 or 5)
    end
end

-- ------------------------------------------------------------------
-- Синхронизация полок (автосинк и жест «синхронизировать библиотеку»)
-- ------------------------------------------------------------------

-- Единый запуск синхронизации списка книг: проверка входа → скачивание →
-- итоговое сообщение. mark_last_sync — обновлять дату синхронизации библиотеки
-- (для одиночных книг не обновляется).
function AuthorToday:runSyncJob(works, mark_last_sync)
    networkJob(function()
        if not self:prepareSync() then return end
        local stats, failed = self:syncWorksList(works)
        if mark_last_sync then
            Storage:write("library_last_sync", os.time())
        end
        self:refreshMenu()
        self:showSyncSummary(stats, failed)
    end)
end

-- Подтверждение запуска синхронизации: число книг видно до старта.
-- Используется и для отмеченных книг, и для полок (жест/автосинк).
function AuthorToday:confirmSyncJob(text, works, mark_last_sync)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Синхронизировать"),
        cancel_text = _("Отмена"),
        ok_callback = function()
            self:runSyncJob(works, mark_last_sync)
        end,
    })
end

-- Книги на полках, разрешённых к синхронизации (настройки полок).
function AuthorToday:filterWorksByShelves(works)
    local shelves = allowedShelves()
    local marks = selectedWorks()
    local selected = {}
    for _, work in ipairs(works) do
        -- «Отмеченные» — локальная полка: книга попадает в синхронизацию,
        -- если стоит на одной из включённых полок сайта ИЛИ отмечена
        -- «синхронизировать отмеченные» (полка «Отмеченные» включена по
        -- умолчанию)
        if shelves[work.inLibraryState or "None"] or (shelves.Marked and marks[tostring(work.id)]) then
            selected[#selected + 1] = work
        end
    end
    return selected
end

--[[
Общая подготовка синхронизации полок: вход (без веб-сессии) → загрузка
библиотеки → выбор книг на разрешённых полках → сброс Trapper. При ошибке
или пустом выборе показывается сообщение (show_empty_message) и возвращается
{ ok = false }; при успехе — { ok = true, selected, shelves }.
Вызывать внутри Trapper:wrap.
]]
function AuthorToday:prepareShelfSync(show_empty_message)
    if not self:prepareSync(false) then return { ok = false } end
    local library = self:fetchLibrary()
    if not library.ok then
        Trapper:reset()
        showError(library.error, 6)
        return { ok = false }
    end
    local selected = self:filterWorksByShelves(library.works)
    Trapper:reset()
    if #selected == 0 then
        if show_empty_message then
            showInfo(_("В библиотеке нет книг на выбранных полках.\nПроверьте: Настройки → полки «Читаю/Отложено/Прочитанные/Отмеченные»."), 6)
        end
        return { ok = false }
    end
    return { ok = true, selected = selected, shelves = allowedShelves() }
end

--[[
Синхронизация полок: доступна как действие Dispatcher «Author.Today:
синхронизировать библиотеку» (жесты, профили) и как основа автосинхронизации
при старте. Сначала загружается список библиотеки, считаются книги на
выбранных полках, показывается подтверждение с числом книг — и только после
«Синхронизировать» начинается скачивание.
]]
function AuthorToday:syncLibrary()
    connectedOrWait(function()
        Trapper:wrap(function()
            local prep = self:prepareShelfSync(true)
            if not prep.ok then return end

            local shelf_names = {}
            for _, name in ipairs({ "Reading", "Saved", "Finished" }) do
                if prep.shelves[name] then shelf_names[#shelf_names + 1] = SHELF_LABELS[name] end
            end

            self:confirmSyncJob(T(_("Полки (%1): найдено книг — %2.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных. Ничего не удаляется.\n\nЗапустить синхронизацию?"),
                table.concat(shelf_names, ", "), #prep.selected), prep.selected, true)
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
        showInfo(_("Отмеченных книг нет.\nОтметьте их в «Моя библиотека»: тап по книге → «Отметить для синхронизации», или кнопками «Отметить показанные»."), 8)
        return
    end
    self:confirmSyncJob(T(_("Отмечено книг: %1.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных.\n\nЗапустить синхронизацию?"), #selected_list),
        selected_list, true)
end

-- Скачивает/обновляет одну книгу (из браузера библиотеки).
function AuthorToday:syncSingleWork(lib_work)
    self:runSyncJob({ lib_work })
end

-- ------------------------------------------------------------------
-- Браузер библиотеки
-- ------------------------------------------------------------------

function AuthorToday:ensureLibraryState()
    if self._lib == nil then
        local cache = Storage:read("library_cache")
        self._lib = {
            works = (cache and type(cache.works) == "table") and cache.works or {},
            filter = "all",         -- полка: all | Reading | Saved | Finished | Marked
            sort = "last_read",     -- см. SORT_KEYS
            sort_dir = nil,         -- направление: "asc" | "desc" (nil — по умолчанию)
            filter_form = nil,      -- workForm (nil = любая; только API-режим)
            filter_genre = nil,     -- id жанра из /v1/work/genres (nil = все; API-режим)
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

-- Пункты-«радиокнопки»: маркер «●» у выбранного значения. Выбор устанавливает
-- значение (set_value) и по умолчанию возвращается на предыдущий уровень
-- меню; с on_pick вместо возврата выполняет его (строки-радио прямо в меню
-- библиотеки перерисовывают меню без возврата).
function AuthorToday:radioItems(entries, current, set_value, on_pick)
    local items = {}
    for _, entry in ipairs(entries) do
        items[#items + 1] = {
            text = (current == entry.value and "●  " or "     ") .. entry.label,
            callback = function()
                set_value(entry.value)
                if on_pick then on_pick() else self:popMenu() end
            end,
        }
    end
    return items
end

-- Направление сортировки: явный выбор пользователя или естественное значение
-- по ключу (даты — по убыванию «новые сверху», названия/авторы — А→Я).
function AuthorToday:effectiveSortDir(sort_key)
    if self._lib and self._lib.sort_dir then return self._lib.sort_dir end
    return (sort_key == "last_read" or sort_key == "updated" or sort_key == "added")
        and "desc" or "asc"
end

-- Подпись строки «Сортировка: …» в меню библиотеки.
function AuthorToday:sortLabel()
    local lib = self:ensureLibraryState()
    local dir = self:effectiveSortDir(lib.sort)
    return T(_("%1 — %2"), SORT_LABELS[lib.sort] or lib.sort,
        dir == "desc" and _("по убыванию") or _("по возрастанию"))
end

-- Подменю «Полка»: выбор возвращает в меню библиотеки (radioItems → popMenu).
function AuthorToday:buildShelfItems()
    local lib = self:ensureLibraryState()
    return self:radioItems({
        { value = "all", label = SHELF_LABELS.all },
        { value = "Reading", label = SHELF_LABELS.Reading },
        { value = "Saved", label = SHELF_LABELS.Saved },
        { value = "Finished", label = SHELF_LABELS.Finished },
        { value = "Marked", label = SHELF_LABELS.Marked },
    }, lib.filter, function(value) lib.filter = value end)
end

-- Подменю «Сортировка»: ключ и направление (по возрастанию/по убыванию).
function AuthorToday:buildSortItems()
    local lib = self:ensureLibraryState()
    local items = {}
    items[#items + 1] = infoItem(_("Ключ:"))
    for _, item in ipairs(self:radioItems(sortEntries(), lib.sort,
        function(value) lib.sort = value end)) do
        items[#items + 1] = item
    end
    items[#items + 1] = infoItem(_("Направление: для дат — «новые/старые сверху», для названий и авторов — Я→А / А→Я."))
    for _, item in ipairs(self:radioItems({
        { value = "desc", label = _("По убыванию") },
        { value = "asc", label = _("По возрастанию") },
    }, self:effectiveSortDir(lib.sort), function(value) lib.sort_dir = value end)) do
        items[#items + 1] = item
    end
    return items
end

function AuthorToday:buildStatusFilterItems()
    local lib = self:ensureLibraryState()
    -- сколько книг с известным статусом: с мобильного API (вход по паролю/
    -- токену) isFinished приходит для всех; при входе по кукам — только для
    -- скачанных книг (из манифеста). Честно предупреждаем об этом.
    local known, total = 0, 0
    for _, work in ipairs(lib.works) do
        total = total + 1
        if enrichWork(work).isFinished ~= nil then known = known + 1 end
    end
    local items = self:radioItems({
        { value = nil, label = _("Все") },
        { value = "finished", label = STATUS_LABELS.finished },
        { value = "ongoing", label = STATUS_LABELS.ongoing },
    }, lib.filter_status, function(value) lib.filter_status = value end)
    if known < total then
        table.insert(items, 2, infoItem(T(_("Статус известен для %1 из %2 книг: при входе по кукам — только для скачанных; выполните вход по паролю/токену (Аккаунт → Вход), чтобы узнать статусы всех книг."),
            known, total)))
    end
    return items
end

-- Формы произведения (WorkForm мобильного API): статический список, форма
-- приходит в каждой книге user-library, поэтому подменю никогда не бывает
-- пустой заглушкой. Показывается только в API-режиме.
local FORM_FILTERS = {
    { value = "Novel", label = _("Роман") },
    { value = "Story", label = _("Рассказ") },
    { value = "StoryBook", label = _("Сборник") },
    { value = "Poetry", label = _("Стихи") },
    { value = "Translation", label = _("Перевод") },
    { value = "Tale", label = _("Повесть") },
}

function AuthorToday:buildFormFilterItems()
    local lib = self:ensureLibraryState()
    local entries = { { value = nil, label = _("Любая форма") } }
    for _, form in ipairs(FORM_FILTERS) do
        entries[#entries + 1] = { value = form.value, label = form.label }
    end
    return self:radioItems(entries, lib.filter_form, function(value) lib.filter_form = value end)
end

--[[
Подменю «Жанр»: каталог жанров сайта (один запрос /v1/work/genres, кешируется
в genres_cache). Книги сопоставляются по genreId/firstSubGenreId/
secondSubGenreId из списка библиотеки — без запросов по каждой книге.
Пока каталог не загружен, подменю показывает одну явную кнопку загрузки:
никаких пустых списков-заглушек (пользователь должен сразу понимать, что
делать).
]]
function AuthorToday:buildGenreFilterItems()
    local lib = self:ensureLibraryState()
    local cache = Storage:read("genres_cache")
    if not (cache and type(cache.items) == "table" and #cache.items > 0) then
        return {
            infoItem(_("Список жанров загружается с сервера одним запросом — нажмите кнопку ниже.")),
            {
                text = _("Загрузить список жанров с сервера"),
                callback = function()
                    self:ensureGenresFromServer()
                end,
            },
        }
    end

    local sorted = {}
    for _, genre in ipairs(cache.items) do sorted[#sorted + 1] = genre end
    table.sort(sorted, function(a, b)
        return ATUtils.lower(tostring(a.title)) < ATUtils.lower(tostring(b.title))
    end)
    local entries = { { value = nil, label = _("Все жанры") } }
    for _, genre in ipairs(sorted) do
        entries[#entries + 1] = { value = tonumber(genre.id), label = tostring(genre.title) }
    end
    local items = self:radioItems(entries, lib.filter_genre,
        function(value) lib.filter_genre = value end)

    -- жанры самих книг приходят вместе со списком библиотеки: если кеш
    -- собран старой версией плагина, подсказываем обновить список
    local with_genre, total = 0, 0
    for _, work in ipairs(lib.works) do
        total = total + 1
        if #workGenreIds(work) > 0 then with_genre = with_genre + 1 end
    end
    if with_genre == 0 and total > 0 then
        table.insert(items, 2, infoItem(_("Жанры книг приходят при «Обновить список с сервера» — после этого фильтр начнёт находить книги.")))
    end
    return items
end

-- Загружает каталог жанров с сервера (1 запрос) и перерисовывает меню.
function AuthorToday:ensureGenresFromServer()
    networkJob(function()
        if not self:prepareSync(false) then return end
        Trapper:info(_("Author.Today: загрузка списка жанров"))
        local result = Client:getGenres()
        Trapper:reset()
        if not result.ok then
            showInfo(T(_("Не удалось загрузить жанры: %1"), tostring(result.error)), 4)
            return
        end
        Storage:write("genres_cache", { fetched_at = os.time(), items = result.genres })
        self:refreshMenu()
        showInfo(T(_("Список жанров получен: %1."), #result.genres), 3)
    end)
end

-- Единый поиск: название, автор, цикл.
function AuthorToday:editLibrarySearch()
    local lib = self:ensureLibraryState()
    showInputDialog(_("Поиск по библиотеке"),
        lib.query or "",
        "фрагмент названия, имени автора или цикла", nil, function(value)
        value = ATUtils.trim(value or "")
        lib.query = value ~= "" and ATUtils.lower(value) or nil
        self:refreshMenu()
    end)
end

-- Список работ, прошедших все фильтры и поиск (обогащённые копии),
-- отсортированный по текущему ключу и направлению сортировки.
function AuthorToday:filteredLibraryWorks()
    local lib = self:ensureLibraryState()
    -- полка «Отмеченные» — локальные отметки «синхронизировать отмеченные»
    local marks = lib.filter == "Marked" and selectedWorks() or nil
    local shown = {}
    for _, work in ipairs(lib.works) do
        if lib.filter == "all"
            or (marks ~= nil and marks[tostring(work.id)])
            or (marks == nil and (work.inLibraryState or "") == lib.filter) then
            local view = enrichWork(work)
            -- Статус известен не для всех книг: с мобильного API (вход по
            -- паролю/токену) приходит isFinished, при входе по кукам — только
            -- для скачанных (из манифеста). Неизвестный статус не считается
            -- ни «онгоингом», ни «завершённой» — иначе фильтр «онгоинг»
            -- показывал все книги подряд (регрессия «показывает 202»).
            local status_ok = true
            if lib.filter_status == "finished" then
                status_ok = view.isFinished == true
            elseif lib.filter_status == "ongoing" then
                status_ok = view.isFinished == false
            end
            -- форма и жанр приходят только с мобильного API; в cookie-режиме
            -- строки фильтров не показываются, значения фильтров всегда nil
            local form_ok = lib.filter_form == nil
                or (view.workForm or "") == lib.filter_form
            local genre_ok = true
            if lib.filter_genre ~= nil then
                genre_ok = false
                for _, gid in ipairs(view.genre_ids or {}) do
                    if gid == lib.filter_genre then genre_ok = true break end
                end
            end
            if status_ok and form_ok and genre_ok
                and ATUtils.workMatchesQuery(view, lib.query) then
                shown[#shown + 1] = view
            end
        end
    end
    -- ВАЖНО: sortWorks возвращает отсортированную копию (исходный список
    -- не меняет) — результат ОБЯЗАН быть присвоен, иначе сортировка не
    -- применяется вовсе (регрессия «сортировки так и не происходит»).
    shown = ATUtils.sortWorks(shown, lib.sort, self:effectiveSortDir(lib.sort))
    return shown
end

--[[
Меню библиотеки: выбор вида без списка книг (по требованию пользователя).
Полка и сортировка — подменю (встроенные строки-радио раздували меню на два
экрана), статус и поиск — подменю; внизу кнопка «Открыть список» ведёт в
чистый список книг (buildLibraryListItems).
]]
function AuthorToday:buildLibraryItems()
    local lib = self:ensureLibraryState()
    local shown_count = #self:filteredLibraryWorks()
    local items = {}

    local cache = Storage:read("library_cache")
    local cached_at = cache and cache.cached_at or nil
    local info = T(_("Книг: %1 • отмечено: %2"), #lib.works, self:countSelectedWorks())
    if cached_at then
        info = info .. T(_(" • список от %1"), os.date("%d.%m.%Y %H:%M", cached_at))
    end
    items[#items + 1] = infoItem(info)

    items[#items + 1] = {
        text = T(_("Полка: %1"), SHELF_LABELS[lib.filter] or lib.filter),
        callback = function()
            self:openSubmenu(_("Полка библиотеки"), self.buildShelfItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Сортировка: %1"), self:sortLabel()),
        callback = function()
            self:openSubmenu(_("Сортировка"), self.buildSortItems)
        end,
    }
    items[#items + 1] = {
        text = T(_("Статус: %1"), lib.filter_status == nil and _("все")
            or STATUS_LABELS[lib.filter_status]),
        callback = function()
            self:openSubmenu(_("Фильтр по завершённости"), self.buildStatusFilterItems)
        end,
    }
    -- форма и жанр приходят с мобильного API: при входе по паролю/токену —
    -- всегда, в cookie-режиме — тоже (Bearer выдаётся по кукам одним
    -- запросом); строк не видно только когда веб-сессии нет вовсе
    if not Storage:read("web_mode") or (Storage:read("user_name") or "") ~= "" then
        items[#items + 1] = {
            text = T(_("Форма: %1"), lib.filter_form
                and tostring(workFormLabel(lib.filter_form) or lib.filter_form) or _("любая")),
            callback = function()
                self:openSubmenu(_("Фильтр по форме"), self.buildFormFilterItems)
            end,
        }
        local genre_label = _("любой")
        if lib.filter_genre then
            local titles = genreTitlesById()
            genre_label = titles[lib.filter_genre] or tostring(lib.filter_genre)
        end
        items[#items + 1] = {
            text = T(_("Жанр: %1"), genre_label),
            callback = function()
                self:openSubmenu(_("Фильтр по жанру"), self.buildGenreFilterItems)
            end,
        }
    end
    items[#items + 1] = {
        text = lib.query and T(_("Поиск: «%1» (нажмите, чтобы изменить)"), lib.query)
            or _("Поиск по названию / автору / циклу"),
        callback = function()
            self:editLibrarySearch()
        end,
    }
    if lib.query or lib.filter_status or lib.filter_form or lib.filter_genre
        or lib.filter ~= "all" then
        items[#items + 1] = {
            text = _("Сбросить поиск и фильтры"),
            callback = function()
                lib.query = nil
                lib.filter_status = nil
                lib.filter_form = nil
                lib.filter_genre = nil
                lib.filter = "all"
                self:refreshMenu()
            end,
        }
    end

    -- действия над списком
    items[#items + 1] = {
        text = _("Обновить список с сервера"),
        callback = function()
            self:refreshLibraryList()
        end,
    }
    items[#items + 1] = {
        text = T(_("Отметить показанные (%1)"), shown_count),
        callback = function()
            local sel = selectedWorks()
            for _, work in ipairs(self:filteredLibraryWorks()) do
                sel[tostring(work.id)] = true
            end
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

    -- внизу — переход к чистому списку книг
    items[#items + 1] = {
        text = T(_("Открыть список (%1)"), shown_count),
        callback = function()
            self:openLibraryList()
        end,
    }
    return items
end

-- Описание текущего вида библиотеки (информационная строка списка книг).
function AuthorToday:libraryViewLabel()
    local lib = self:ensureLibraryState()
    local label = SHELF_LABELS[lib.filter]
    if lib.filter_form then
        label = label .. T(_(" • форма: %1"), tostring(workFormLabel(lib.filter_form) or lib.filter_form))
    end
    if lib.filter_genre then
        local titles = genreTitlesById()
        label = label .. T(_(" • жанр: %1"), titles[lib.filter_genre] or tostring(lib.filter_genre))
    end
    if lib.filter_status then
        label = label .. " • " .. STATUS_LABELS[lib.filter_status]
    end
    if lib.query then
        label = label .. T(_(" • поиск: «%1»"), lib.query)
    end
    local dir = self:effectiveSortDir(lib.sort)
    return label .. T(_(" • %1, %2"), SORT_LABELS[lib.sort] or lib.sort,
        dir == "desc" and _("по убыванию") or _("по возрастанию"))
end

-- Открыть чистый список книг (из меню библиотеки).
function AuthorToday:openLibraryList()
    self:openSubmenu(_("Список книг"), self.buildLibraryListItems)
end

-- Строка одной книги в списке: отметка, «скачана», полка, онгоинг, дата.
function AuthorToday:buildLibraryBookRow(view, selected)
    local work_id = tostring(view.id)
    local downloaded = Storage:getWork(work_id)
    local title = authorTitleLabel(view.authorFIO, view.title, work_id)
    local suffix = ""
    if downloaded then suffix = suffix .. " • скачана" end
    local shelf = shelfShortLabel(view.inLibraryState)
    if shelf then suffix = suffix .. " • " .. shelf end
    if view.isFinished == false then suffix = suffix .. " • онгоинг" end
    local server_progress = tonumber(view.lastChapterProgress)
    if server_progress and server_progress > 0 then
        suffix = suffix .. " • сервер: " .. math.floor(server_progress) .. "%"
    end
    local updated = formatIsoDate(view.lastUpdateTime or view.lastModificationTime)
    if updated then suffix = suffix .. " • обн. " .. updated end
    return {
        text = (selected[work_id] and "[v] " or "[   ] ") .. title .. suffix,
        callback = function()
            self:openSubmenu(title, function()
                return self:buildLibraryWorkItems(view)
            end)
        end,
    }
end

--[[
Чистый список книг (по требованию пользователя — без меню управления):
информационная строка и книги текущего вида. Управление видом — в меню
библиотеки уровнем выше («← Назад»).
]]
function AuthorToday:buildLibraryListItems()
    local lib = self:ensureLibraryState()
    local shown = self:filteredLibraryWorks()
    local selected = selectedWorks()
    local items = {
        infoItem(T(_("Показано: %1 • %2"), #shown, self:libraryViewLabel())),
    }
    if #shown == 0 then
        items[#items + 1] = infoItem(lib.works and #lib.works > 0
            and _("Ничего не найдено по текущим фильтрам и поиску.")
            or _("Список пуст. В меню библиотеки нажмите «Обновить список с сервера» (нужна сеть)."))
        return items
    end
    for _, view in ipairs(shown) do
        items[#items + 1] = self:buildLibraryBookRow(view, selected)
    end
    return items
end

-- Ручной возврат онгоинга из «Прочитано» в «Читаю»: правило синхронизации
-- «Прочитано никогда не откатывается» не позволяет сделать это автоматически,
-- но книги, помеченные прочитанными старыми версиями плагина (до правила
-- онгоинга), пользователь может вернуть вручную. Показывается только для
-- онгоингов, стоящих в «Прочитанных».
function AuthorToday:ongoingRepairItem(view)
    if view.isFinished ~= false then return nil end
    if view.inLibraryState ~= "Finished" then return nil end
    local work_id = tostring(view.id)
    return {
        text = _("Вернуть в «Читаю» (книга ещё не завершена автором)"),
        callback = function()
            networkJob(function()
                local result = Client:setLibraryState({ work_id }, "Reading")
                Trapper:reset()
                if not result.ok then
                    showError(result.error or "Не удалось изменить полку", 6)
                    return
                end
                -- кеш библиотеки и манифест: чтобы списки сразу показали «Читаю»
                self:updateWorkShelfState(work_id, "Reading")
                self:refreshMenu()
                showInfo(_("Книга возвращена в «Читаю»."), 4)
            end)
        end,
    }
end

-- ------------------------------------------------------------------
-- Навигация и полка книги (общий блок меню книги)
-- ------------------------------------------------------------------

--[[
Полный список действий в меню каждой книги — где бы оно ни открывалось
(библиотека, список скачанных, окно цикла/подборки/список автора) —
по требованию пользователя включает и кнопки перехода:
  - к автору книги (authorUserName из details, запасной путь — страница книги);
  - к циклу (серии) книги;
  - к подборкам, в которые входит книга (/work/{id}/collections);
  - изменение полки на любую другую (Reading/Saved/Finished/убрать).
Кнопки идут после строки «О книге: подробная страница», перед действиями
скачивания. Данные для переходов берутся из сети только если их нет локально
(манифест/кеш библиотеки).
]]

-- Полки для «Изменить полку»: три полки сайта + снятие с полок («None»
-- — сервер удаляет книгу из библиотеки). Локальная полка «Отмеченные»
-- (selected_works) сюда не входит — ею управляют отметки синхронизации.
local WORK_SHELF_CHOICES = {
    { value = "Reading",  label = SHELF_LABELS.Reading },
    { value = "Saved",    label = SHELF_LABELS.Saved },
    { value = "Finished", label = SHELF_LABELS.Finished },
    { value = "None",     label = _("Убрать из библиотеки сайта") },
}

function AuthorToday:buildWorkNavigationItems(lib_work)
    local work_id = tostring(lib_work.id)
    local items = {}

    items[#items + 1] = {
        text = _("Перейти к автору"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: поиск автора книги…"))
                local login
                local details_result = Client:getWorkDetails(work_id)
                if details_result.ok and details_result.details.authorUserName then
                    login = details_result.details.authorUserName
                else
                    local web_result = Client:getWorkWebPage(work_id)
                    if web_result.ok then login = web_result.web.author_login end
                end
                Trapper:reset()
                if login and login ~= "" then
                    self:openAuthorWindow(login)
                else
                    showError(_("Не удалось определить автора книги."), 6)
                end
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Перейти к циклу (серии)"),
        callback = function()
            -- серия известна локально (манифест/кеш) — без сетевых запросов
            local manifest = Storage:getWork(work_id)
            local series_id = lib_work.seriesId
                or (manifest and manifest.series_id) or nil
            local series_title = lib_work.seriesTitle
                or (manifest and manifest.series_title) or nil
            if series_id then
                self:openCycleWindow(series_id, series_title, work_id)
                return
            end
            networkJob(function()
                Trapper:info(_("Author.Today: поиск цикла книги…"))
                local found_id, found_title
                local details_result = Client:getWorkDetails(work_id)
                if details_result.ok then
                    found_id = details_result.details.seriesId
                    found_title = details_result.details.seriesTitle
                end
                if not found_id then
                    local web_result = Client:getWorkWebPage(work_id)
                    if web_result.ok then
                        found_id = web_result.web.series_id
                        found_title = web_result.web.series_title
                    end
                end
                Trapper:reset()
                if found_id then
                    self:openCycleWindow(found_id, found_title, work_id)
                else
                    showInfo(_("У этой книги нет цикла."), 4)
                end
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Подборки, в которые входит книга"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборок книги…"))
                local result = Client:getWorkCollectionsPage(work_id)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 6)
                    return
                end
                if not (result.cards and result.cards.collections
                        and #result.cards.collections > 0) then
                    showInfo(_("Книга не входит ни в одну подборку."), 5)
                    return
                end
                self:openSubmenu(
                    T(_("Подборки с книгой «%1»"), lib_work.title or work_id),
                    function()
                        return self:buildCollectionCardItems(result.cards)
                    end)
            end)
        end,
    }

    items[#items + 1] = {
        text = T(_("Изменить полку: %1"),
            self:workShelfShortLabel(work_id, lib_work.inLibraryState)),
        callback = function()
            self:openSubmenu(T(_("Полка книги — %1"), lib_work.title or work_id),
                function()
                    return self:buildWorkShelfItems(work_id, lib_work.inLibraryState)
                end)
        end,
    }

    return items
end

-- Текущая полка книги: аргумент меню → манифест → кеш библиотеки.
-- current — состояние из строки списка (lib_work.inLibraryState), если кеша нет.
function AuthorToday:resolveWorkLibraryState(work_id, current)
    if current then return current end
    local manifest = Storage:getWork(work_id)
    if manifest and manifest.in_library_state then return manifest.in_library_state end
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tostring(work.id) == work_id then return work.inLibraryState end
        end
    end
    return nil
end

function AuthorToday:workShelfShortLabel(work_id, current)
    local state = self:resolveWorkLibraryState(work_id, current)
    local label = shelfShortLabel(state)
    return label or _("нет полки")
end

-- Подменю «Полка книги»: выбор меняет полку на сайте и обновляет локальные
-- данные; меню остаётся открытым — видно, что маркер переехал.
function AuthorToday:buildWorkShelfItems(work_id, current)
    return self:radioItems(WORK_SHELF_CHOICES, self:resolveWorkLibraryState(work_id, current),
        function(state) self:setWorkShelf(work_id, state) end,
        function() self:refreshMenu() end)
end

function AuthorToday:setWorkShelf(work_id, state)
    networkJob(function()
        local result = Client:setLibraryState({ work_id }, state)
        Trapper:reset()
        if not result.ok then
            showError(result.error or _("Не удалось изменить полку"), 6)
            return
        end
        -- «None» — книга снята с полок сайта (из локального кеша тоже уходит)
        self:updateWorkShelfState(work_id, state == "None" and nil or state)
        self:refreshMenu()
        showInfo(T(_("Полка изменена: %1"), state == "None"
            and _("убрана из библиотеки сайта")
            or (shelfShortLabel(state) or tostring(state))), 4)
    end)
end

-- Обновляет полку книги в кеше библиотеки и манифесте (без сети).
function AuthorToday:updateWorkShelfState(work_id, state)
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tostring(work.id) == work_id then work.inLibraryState = state end
        end
        Storage:write("library_cache", cache)
    end
    local manifest = Storage:getWork(work_id)
    if manifest then
        manifest.in_library_state = state
        Storage:saveWork(manifest)
    end
end

-- Общие действия над книгой: меню книги, «О книге», окна циклов/подборок/
-- списков автора. lib_work — таблица с id (и по возможности названием).
function AuthorToday:buildWorkActionItems(lib_work)
    local work_id = tostring(lib_work.id)
    local selected = selectedWorks()
    local downloaded = Storage:getWork(work_id)
    local items = {}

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
            local sel = selectedWorks()
            if sel[work_id] then sel[work_id] = nil else sel[work_id] = true end
            Storage:write("selected_works", sel)
            self:refreshMenu()
        end,
    }
    if downloaded then
        for _, action in ipairs(self:downloadedWorkActions(downloaded,
            _("Удалить скачанный файл и кеш"), function() self:refreshMenu() end)) do
            items[#items + 1] = action
        end
    else
        items[#items + 1] = infoItem(_("Настройки книги доступны после скачивания"))
    end
    return items
end

-- Меню одной книги — единый для всех списков, где бы книга ни открылась
-- (библиотека, окно цикла/подборки/автора, список скачанных): полный список
-- действий — «О книге», переходы к автору/циклу/подборкам, смена полки,
-- скачивание, отметка, действия скачанной книги.
function AuthorToday:buildLibraryWorkItems(lib_work)
    local items = {}

    -- страница «О книге» — первая строка меню (по требованию пользователя)
    items[#items + 1] = {
        text = _("О книге: подробная страница"),
        callback = function()
            self:openBookInfoPage(lib_work)
        end,
    }

    -- переходы: автор, цикл, подборки, полка (полный список — в каждом меню книги)
    for _, item in ipairs(self:buildWorkNavigationItems(lib_work)) do
        items[#items + 1] = item
    end

    -- возврат онгоинга в «Читаю» (книги, помеченные прочитанными раньше)
    local view = enrichWork(lib_work)
    local repair = self:ongoingRepairItem(view)
    if repair then items[#items + 1] = repair end

    for _, action in ipairs(self:buildWorkActionItems(lib_work)) do
        items[#items + 1] = action
    end
    return items
end

-- Обновление списка библиотеки с сервера (без скачивания книг).
function AuthorToday:refreshLibraryList()
    networkJob(function()
        if not self:prepareSync(false) then return end
        local library = self:fetchLibrary()
        Trapper:reset()
        if library.ok then
            self:refreshMenu()
            showInfo(T(_("Список библиотеки обновлён: %1 книг."), #library.works), 4)
        else
            showError(library.error, 6)
        end
    end)
end

-- ------------------------------------------------------------------
-- Страница книги («О книге»), циклы, подборки, подписки на авторов
-- ------------------------------------------------------------------

--[[
Новые окна (по требованию пользователя):

- «О книге» — отдельная страница из меню книги (первая строка-кнопка):
  форма, статус завершения, доступ, даты публикации/завершения, размер в
  знаках и авторских листах, теги, лайки/комментарии/награды, рецензии,
  аннотация, примечания автора, оглавление (независимо от скачивания),
  статистика чтения и переход в окно цикла.
  Данные: /v1/work/{id}/details (мобильный API) + публичная страница книги
  author.today/work/{id} («Впервые опубликовано», «Скачали», просмотры) +
  author.today/work/work-stats?workId= (счётчики «Добавили в библиотеку»,
  «Читаю/слушаю», «Отложено», «Прочитано» — тот же запрос, что делает
  вкладка «Статистика» страницы книги).
- Окно цикла /work/series/{id} — описание цикла, даты, список томов в
  порядке цикла; у каждой книги действия как в библиотеке.
- «Подборки (мои и подписки)» — /u/{login}/collections и
  /u/{login}/user-collections; окно подборки /collection/{id} — как окно
  цикла плюс сортировки (по автору и по порядку добавления, по возрастанию
  и по убыванию) и «Загрузить ещё» для пагинации сайта.
- «Люди, на которых я подписан» — /u/{login}/following; окно автора —
  описание о себе и кнопки: произведения, циклы, подборки, библиотека.

Страницы сайта публичны, поэтому запросы идут напрямую (куки сайта
подставляются автоматически); мобильный API — где есть токен.
]]

-- Авторские листы: на сайте 1 а.л. = 40 000 печатных знаков (на сайте
-- десятичная запятая — как на страницах author.today).
local function authorSheets(size)
    size = tonumber(size)
    if not size or size <= 0 then return nil end
    return (string.format("%.2f", size / 40000):gsub("%.", ","))
end

--[[
Объём книги в человеко-читаемом виде (по требованию пользователя):
  1…999          — «123 зн.»;
  1000…999949    — «1,00к зн.» … «999,95к зн.» (сотые доли через запятую);
  999950…        — «1,00м зн.» … (сотые доли через запятую).
Сотые — как у авторских листов («405,00к зн. (10,12 а.л.)» — нагляднее
целых тысяч: виден точный порядок и легко сопоставлять с а.л.).
Сопутствующий формат — авторские листы (см. authorSheets).
]]
local function formatCharCount(size)
    size = tonumber(size)
    if not size or size <= 0 then return nil end
    if size >= 999950 then
        -- 999 949 → «999,95к зн.», 999 950 → «1,00м зн.» (без «1000,00к»)
        return (string.format("%.2f", size / 1000000):gsub("%.", ",")) .. "м зн."
    elseif size >= 1000 then
        return (string.format("%.2f", size / 1000):gsub("%.", ",")) .. "к зн."
    end
    return tostring(math.floor(size)) .. " зн."
end

-- Объём в двух форматах: «312,50к зн. (7,82 а.л.)» — число знаков с сотыми
-- плюс авторские листы; без а.л., если размер неизвестен. sheets — готовое
-- значение из парсера сайта (строкой или числом), иначе считается из размера.
local function sizeLabel(size, sheets)
    local chars = formatCharCount(size)
    if not chars then return nil end
    local sheets_text
    if type(sheets) == "number" then
        -- на сайте десятичная запятая — как в authorSheets
        sheets_text = (string.format("%.2f", sheets):gsub("%.", ","))
    else
        sheets_text = sheets and tostring(sheets) or authorSheets(size)
    end
    if sheets_text then return chars .. T(_(" (%1 а.л.)"), sheets_text) end
    return chars
end

-- Разбивает сводку на несколько строк меню (один факт — одна строка).
-- KOReader обрезает длинную строку пункта меню (высота пункта ограничена),
-- поэтому объединённая через «•» строка «не влезает»: разбиваем на отдельные
-- короткие пункты того же меню — без подменю и без потери информации.
local function pushInfoRows(items, ...)
    for index = 1, select("#", ...) do
        local part = select(index, ...)
        if part and part ~= "" then items[#items + 1] = infoItem(tostring(part)) end
    end
end

-- Теги в несколько строк: по три тега на строку, первая строка с префиксом.
local function pushTagRows(items, tags)
    if type(tags) ~= "table" or #tags == 0 then return end
    local chunk, first = {}, true
    for index, tag in ipairs(tags) do
        chunk[#chunk + 1] = tostring(tag)
        if #chunk == 3 or index == #tags then
            items[#items + 1] = infoItem(first
                and _("Теги: ") .. table.concat(chunk, ", ")
                or table.concat(chunk, ", "))
            first = false
            chunk = {}
        end
    end
end

-- Доступ из данных API: isPurchased/price (₽ на устройствах может не
-- отобразиться шрифтом — пишем «руб.»).
local function accessLabelOfDetails(d)
    if not d then return nil end
    local price = tonumber(d.price)
    if d.isPurchased then
        return price and price > 0 and T(_("оплачено (%1 руб.)"), price) or _("оплачено")
    end
    if price == nil then return nil end
    if price == 0 then return _("бесплатно") end
    local label = T(_("платно, %1 руб."), price)
    if tonumber(d.freeChapterCount) and d.freeChapterCount > 0 then
        label = label .. T(_(", бесплатных глав: %1"), d.freeChapterCount)
    end
    return label
end

-- Сортировка списков окон подборки: по порядку добавления и по автору,
-- оба направления. Ключ-тайбрейк по id — table.sort требует строгий порядок.
local COLLECTION_SORTS = {
    { value = "added_desc", label = _("по порядку добавления — новые сверху") },
    { value = "added_asc",  label = _("по порядку добавления — старые сверху") },
    { value = "author_asc", label = _("по автору — А→Я") },
    { value = "author_desc", label = _("по автору — Я→А") },
}

local function sortCollectionRows(rows, sort_value)
    local sorted = {}
    for _, row in ipairs(rows) do sorted[#sorted + 1] = row end
    local id_of = function(row) return tonumber(row.id) or 0 end
    local author_of = function(row)
        return ATUtils.lower(tostring(row.author or row.authorFIO or ""))
    end
    local added_of = function(row)
        return ATUtils.parseIsoDate(tostring(row.added_time or "")) or 0
    end
    if sort_value == "added_desc" then
        table.sort(sorted, function(a, b)
            if added_of(a) ~= added_of(b) then return added_of(a) > added_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "added_asc" then
        table.sort(sorted, function(a, b)
            if added_of(a) ~= added_of(b) then return added_of(a) < added_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "author_asc" then
        table.sort(sorted, function(a, b)
            if author_of(a) ~= author_of(b) then return author_of(a) < author_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "author_desc" then
        table.sort(sorted, function(a, b)
            if author_of(a) ~= author_of(b) then return author_of(a) > author_of(b) end
            return id_of(a) < id_of(b)
        end)
    end
    return sorted
end

-- Строка одного списка («окно цикла/подборки/произведений автора»):
-- короткая сводка + тап открывает меню книги с действиями библиотеки.
function AuthorToday:workRowMenuItem(row, prefix)
    local lib_work = {
        id = row.id,
        title = row.title,
        authorFIO = row.author or row.authorFIO,
        inLibraryState = row.inLibraryState,
        isFinished = row.isFinished,
        lastUpdateTime = row.lastUpdateTime or row.update_time,
        lastChapterProgress = row.lastChapterProgress,
    }
    local label = (prefix or "") .. authorTitleLabel(lib_work.authorFIO, lib_work.title, tostring(row.id))
    local suffix = ""
    if Storage:getWork(tostring(row.id)) then suffix = suffix .. " • скачана" end
    local shelf = shelfShortLabel(lib_work.inLibraryState)
    if shelf then suffix = suffix .. " • " .. shelf end
    if lib_work.isFinished == false then suffix = suffix .. " • онгоинг" end
    -- объём в двух форматах (знаки человеко-читаемо + а.л.)
    if row.size then suffix = suffix .. " • " .. (sizeLabel(row.size, row.sheets) or tostring(row.size)) end
    return {
        text = label .. suffix,
        callback = function()
            self:openSubmenu(lib_work.title or tostring(row.id), function()
                return self:buildLibraryWorkItems(lib_work)
            end)
        end,
    }
end

-- Список строк книг с «Загрузить ещё» (страницы сайта отдают по ~20 книг).
local function buildRowListItems(rows, state, plugin)
    local items = {}
    if #rows == 0 then
        items[#items + 1] = infoItem(_("Список пуст."))
    end
    for _, row in ipairs(rows) do
        local prefix = ""
        if row.order then prefix = row.order .. ". " end
        items[#items + 1] = plugin:workRowMenuItem(row, prefix)
    end
    if state and state.next_page and state.load_more then
        items[#items + 1] = {
            text = T(_("Загрузить ещё (страница %1)"), (state.page or 1) + 1),
            -- load_more сам докачивает страницу, дописывает строки в свой
            -- список, обновляет state.next_page/state.page и перерисовывает меню
            callback = function()
                state.load_more()
            end,
        }
    end
    return items
end

-- Логин текущего пользователя для адресов /u/{login}/… (public pages).
-- В cookie-режиме он уже в user_name; в токен-режиме сохраняется как
-- user_login при входе/проверке (getCurrentUser → _saveUserInfo).
function AuthorToday:ownSiteLogin()
    local login = Storage:read("user_login")
    if login and login ~= "" then return login end
    if Storage:read("web_mode") then
        local name = Storage:read("user_name")
        if name and name ~= "" then return name end
    end
    local auth = Client:ensureAuth()
    if auth.ok and auth.user and auth.user.login and auth.user.login ~= "" then
        return auth.user.login
    end
    return nil
end

-- ------------------------------------------------------------------
-- «О книге»: страница книги
-- ------------------------------------------------------------------

-- Открытие страницы книги: свежие данные (API + публичная страница +
-- статистика чтения). Страница книги и статистика публичны — работают
-- и в cookie-режиме; details доступен при рабочем токене API.
function AuthorToday:openBookInfoPage(lib_work)
    local work_id = tostring(lib_work.id)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка страницы книги…"))
        local info = {
            work_id = work_id,
            lib_work = lib_work,
            view = enrichWork(lib_work),
        }
        local details_result = Client:getWorkDetails(work_id)
        if details_result.ok then info.details = details_result.details end
        local web_result = Client:getWorkWebPage(work_id)
        if web_result.ok then info.web = web_result.web end
        local stats_result = Client:getWorkStats(work_id)
        if stats_result.ok then info.stats = stats_result.stats end
        Trapper:reset()
        if not info.details and not info.web then
            showError(details_result.error or web_result.error
                or "Не удалось получить данные книги", 7)
            return
        end
        local title = (info.details and info.details.title)
            or (info.web and info.web.title)
            or lib_work.title or work_id
        self:openSubmenu(T(_("О книге — %1"), title), function()
            return self:buildBookInfoItems(info)
        end)
    end)
end

-- Строка сводки: соединяет непустые значения через « • ». Принимает
-- значения параметрами (а не таблицей): nil-«дыры» в конструкторе таблицы
-- обрывают ipairs, а select("#", ...) видит все аргументы.
local function joinedInfo(...)
    local values = {}
    for index = 1, select("#", ...) do
        local part = select(index, ...)
        if part and part ~= "" then values[#values + 1] = tostring(part) end
    end
    return #values > 0 and table.concat(values, " • ") or nil
end

function AuthorToday:buildBookInfoItems(info)
    local d, web, st = info.details, info.web, info.stats
    local items = {}

    -- форма / статус / доступ: один факт — одна строка (длинные объединённые
    -- строки обрезаются KOReader'ом — по требованию пользователя разбиваем,
    -- не урезая информацию и не создавая подменю)
    local form = d and d.workForm and workFormLabel(d.workForm) or nil
    local status_line
    if d and d.isFinished ~= nil then
        status_line = d.isFinished and _("завершена") or _("онгоинг")
    elseif web and web.status then
        status_line = web.status
    end
    pushInfoRows(items,
        form and T(_("Форма: %1"), form) or (web and web.genres and T(_("Форма/жанры: %1"), web.genres)),
        status_line and T(_("Статус: %1"), status_line),
        accessLabelOfDetails(d) or (web and web.access and T(_("Доступ: %1"), web.access))
    )
    if #items == 0 then
        items[#items + 1] = infoItem(_("Данные книги появятся после обновления."))
    end

    -- даты: публикация, завершение, обновление (тоже по строке на факт)
    local published = web and web.published_time
    local finish = d and d.finishTime or (web and web.finish_time)
    local updated = (d and (d.lastUpdateTime or d.lastModificationTime)) or nil
    pushInfoRows(items,
        published and T(_("Опубликовано: %1"), formatIsoDate(published) or published),
        (d and d.isFinished == false) and _("дата завершения: — (книга не завершена)")
            or (finish and T(_("Весь текст опубликован: %1"), formatIsoDate(finish) or finish)),
        updated and T(_("Обновлено: %1"), formatIsoDate(updated) or updated)
    )

    -- чтение в библиотеке: когда добавлена, когда читали, прогресс с сервера
    -- (то, что раньше было в сводке меню книги; источник — кеш библиотеки);
    -- раньше это была одна строка — не влезала, теперь по строке на факт
    local view = info.view
    pushInfoRows(items,
        view.addedToLibraryTime and T(_("В библиотеке с %1"),
            formatIsoDate(view.addedToLibraryTime) or view.addedToLibraryTime),
        view.lastReadTime and T(_("Последнее чтение: %1"),
            formatIsoDate(view.lastReadTime) or view.lastReadTime),
        tonumber(view.lastChapterProgress) and view.lastChapterProgress > 0
            and T(_("Прогресс на сервере: %1%"), math.floor(view.lastChapterProgress))
    )

    -- размер: два формата — количество знаков (человеко-читаемое) и а.л.
    local size = d and tonumber(d.textLength) or (web and web.size)
    if size then
        local size_label = T(_("Размер: %1"), formatCharCount(size) or tostring(size))
        local sheets = authorSheets(size)
        if sheets then size_label = size_label .. T(_(" (%1 а.л.)"), sheets) end
        items[#items + 1] = infoItem(size_label)
    end

    -- теги: в несколько строк (по три тега), без урезания
    local tags = (d and d.tags and #d.tags > 0 and d.tags)
        or (web and web.tags and #web.tags > 0 and web.tags)
    if tags then pushTagRows(items, tags) end

    -- лайки/комментарии/награды/рецензии/подборки/просмотры — по строке на факт
    local likes = d and tonumber(d.likeCount) or (web and web.likes)
    local comments = d and tonumber(d.commentCount)
    local rewards = d and tonumber(d.rewardCount)
    local reviews = d and tonumber(d.reviewCount) or (web and web.reviews_count)
    local in_collections = d and tonumber(d.collectionCount) or (web and web.collections_count)
    local views = web and web.views
    pushInfoRows(items,
        likes and T(_("Нравится: %1"), likes),
        comments and T(_("Комментарии: %1"), comments),
        rewards and rewards > 0 and T(_("Награды: %1"), rewards),
        reviews and T(_("Рецензии: %1"), reviews),
        in_collections and T(_("В подборках: %1"), in_collections),
        views and T(_("Просмотры: %1"), views)
    )

    -- статистика чтения (вкладка «Статистика» страницы книги): «Добавили
    -- в библиотеку», «Читаю / слушаю», «Отложено на потом», «Прочитано»,
    -- «Скачали» (только страница книги). Тоже по строке на факт.
    local stat_rows = {}
    if st then
        if st.library_count then stat_rows[#stat_rows + 1] = T(_("в библиотеках: %1"), st.library_count) end
        if st.reading_count then stat_rows[#stat_rows + 1] = T(_("читают: %1"), st.reading_count) end
        if st.saved_count then stat_rows[#stat_rows + 1] = T(_("отложено: %1"), st.saved_count) end
        if st.finished_count then stat_rows[#stat_rows + 1] = T(_("прочитано: %1"), st.finished_count) end
    end
    if web and web.downloaded then stat_rows[#stat_rows + 1] = T(_("скачали: %1"), web.downloaded) end
    if #stat_rows > 0 then
        for index, row in ipairs(stat_rows) do
            items[#items + 1] = infoItem(index == 1 and T(_("Статистика чтения — %1"), row) or row)
        end
    else
        items[#items + 1] = infoItem(_("Статистика чтения недоступна (сайт не отдал данные)."))
    end

    -- цикл
    local series_id = d and d.seriesId or (web and web.series_id)
    local series_title = (d and d.seriesTitle) or (web and web.series_title)
    if series_id then
        local series_label = series_title
            and T(_("Цикл: %1"), series_title)
            or T(_("Цикл №%1"), series_id)
        if web and web.series_number then
            series_label = series_label .. T(_(" (том %1)"), web.series_number)
        end
        items[#items + 1] = {
            text = series_label,
            callback = function()
                self:openCycleWindow(series_id, series_title, info.work_id)
            end,
        }
    end

    -- аннотация и примечания автора (полный текст отдельным окном)
    local annotation = (d and ATWebParse.htmlToText(d.annotation))
        or (web and web.annotation)
    if annotation and annotation ~= "" then
        items[#items + 1] = {
            text = _("Аннотация (показать)"),
            callback = function()
                showTextInfo(annotation)
            end,
        }
    end
    local notes = (d and ATWebParse.htmlToText(d.authorNotes))
        or (web and web.author_notes)
    if notes and notes ~= "" then
        items[#items + 1] = {
            text = _("Примечания автора (показать)"),
            callback = function()
                showTextInfo(notes)
            end,
        }
    end

    -- оглавление: независимо от того, скачана книга или нет (details API →
    -- страница книги → манифест скачанной книги)
    local chapters = (d and d.chapters)
        or (web and web.chapters)
        or nil
    local manifest = Storage:getWork(info.work_id)
    local chapter_count = chapters and #chapters
        or (manifest and manifest.chapters and #manifest.chapters)
    if chapter_count and chapter_count > 0 then
        items[#items + 1] = {
            text = T(_("Оглавление (%1)"), chapter_count),
            callback = function()
                self:openSubmenu(T(_("Оглавление — %1"), info.lib_work.title or info.work_id),
                    function()
                        return self:buildBookTOCItems(info)
                    end)
            end,
        }
    end

    -- возврат онгоинга в «Читаю» + общие действия книги
    local repair = self:ongoingRepairItem(info.view)
    if repair then items[#items + 1] = repair end
    for _, action in ipairs(self:buildWorkActionItems(info.lib_work)) do
        items[#items + 1] = action
    end
    return items
end

-- Оглавление книги: список глав с размером и признаками доступности.
function AuthorToday:buildBookTOCItems(info)
    local items = {}
    local chapters
    if info.details and info.details.chapters then
        chapters = info.details.chapters
    elseif info.web and info.web.chapters then
        chapters = info.web.chapters
    end
    if not (chapters and #chapters > 0) then
        -- запасной источник — манифест скачанной книги (только названия)
        local manifest = Storage:getWork(info.work_id)
        if manifest and manifest.chapters and #manifest.chapters > 0 then
            for index, chapter in ipairs(manifest.chapters) do
                items[#items + 1] = infoItem(T(_("%1. %2"), index, chapter.title or ""))
            end
            return items
        end
        return { infoItem(_("Оглавление недоступно.")) }
    end
    for index, chapter in ipairs(chapters) do
        local parts = { T(_("%1. %2"), index, chapter.title or "") }
        if tonumber(chapter.textLength) then
            -- объём главы человеко-читаемо (к/м зн. — как у размера книги)
            parts[#parts + 1] = formatCharCount(chapter.textLength)
        end
        if chapter.isDraft == true then parts[#parts + 1] = _("черновик") end
        if chapter.isAvailable == false then parts[#parts + 1] = _("недоступна") end
        items[#items + 1] = infoItem(table.concat(parts, " • "))
    end
    return items
end

-- ------------------------------------------------------------------
-- Окно цикла
-- ------------------------------------------------------------------

function AuthorToday:openCycleWindow(series_id, series_title, current_work_id)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка цикла…"))
        local result = Client:getSeriesPage(series_id)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local series = result.series
        -- полки/статусы книг цикла — одним запросом мобильного API (если
        -- токен работает; при неудаче остаются данные страницы цикла)
        if #series.works > 0 then
            local ids = {}
            if current_work_id then ids[#ids + 1] = current_work_id end
            for _, row in ipairs(series.works) do ids[#ids + 1] = row.id end
            local batch = Client:getWorkMetaInfoBatch(ids)
            if batch.ok then
                for _, row in ipairs(series.works) do
                    local meta = batch.works[tostring(row.id)]
                    if meta then
                        row.inLibraryState = meta.inLibraryState
                        row.isFinished = meta.isFinished
                        row.authorFIO = row.author or meta.authorFIO
                        row.lastUpdateTime = meta.lastUpdateTime
                    end
                end
            end
        end
        local state = {
            rows = series.works,
            page = 1,
            next_page = nil,       -- страница цикла отдаёт список целиком
        }
        local title = series.title or series_title or T(_("Цикл №%1"), series_id)
        self:openSubmenu(T(_("Цикл — %1"), title), function()
            local items = {}
            -- по требованию пользователя: 2-я строка меню цикла не влезала —
            -- разбиваем сводку на отдельные строки (по строке на факт)
            pushInfoRows(items,
                series.status and T(_("Статус: %1"), series.status),
                series.published_time and T(_("Опубликован: %1"),
                    formatIsoDate(series.published_time) or series.published_time),
                series.updated_time and T(_("Обновлён: %1"),
                    formatIsoDate(series.updated_time) or series.updated_time),
                T(_("Книг в цикле: %1"), #series.works)
            )
            if #items == 0 then
                items[#items + 1] = infoItem(T(_("Книг в цикле: %1"), #series.works))
            end
            if series.description and series.description ~= "" then
                items[#items + 1] = {
                    text = _("Описание цикла (показать)"),
                    callback = function()
                        showTextInfo(series.description)
                    end,
                }
            end
            if series.author_login then
                items[#items + 1] = {
                    text = _("Страница автора цикла"),
                    callback = function()
                        self:openAuthorWindow(series.author_login)
                    end,
                }
            end
            for _, item in ipairs(buildRowListItems(state.rows, state, self)) do
                items[#items + 1] = item
            end
            return items
        end)
    end)
end

-- ------------------------------------------------------------------
-- Подборки: мои и подписки
-- ------------------------------------------------------------------

function AuthorToday:openCollectionsMenu()
    networkJob(function()
        Trapper:info(_("Author.Today: определение логина…"))
        local login = self:ownSiteLogin()
        if not login then
            Trapper:reset()
            showError(_("Не удалось определить логин: выполните вход в настройках аккаунта."), 7)
            return
        end
        Trapper:info(_("Author.Today: загрузка подборок…"))
        local mine = Client:getCollectionCards(login, "collections")
        local subs = Client:getCollectionCards(login, "user-collections")
        Trapper:reset()
        if not mine.ok then
            showError(mine.error, 7)
            return
        end
        if not subs.ok then
            showError(subs.error, 7)
            return
        end
        self:openSubmenu(_("Подборки"), function()
            local items = {
                infoItem(T(_("Создано: %1 • подписок: %2"),
                    #mine.cards.collections, #subs.cards.collections)),
            }
            items[#items + 1] = {
                text = T(_("Созданные мной (%1)"), #mine.cards.collections),
                callback = function()
                    self:openSubmenu(_("Подборки, созданные мной"), function()
                        return self:buildCollectionCardItems(mine.cards)
                    end)
                end,
            }
            items[#items + 1] = {
                text = T(_("Подписки (%1)"), #subs.cards.collections),
                callback = function()
                    self:openSubmenu(_("Подписки на подборки"), function()
                        return self:buildCollectionCardItems(subs.cards)
                    end)
                end,
            }
            return items
        end)
    end)
end

-- Список карточек подборок (созданные / подписки).
function AuthorToday:buildCollectionCardItems(cards)
    local items = {}
    if #cards.collections == 0 then
        items[#items + 1] = infoItem(_("Подборок нет."))
        return items
    end
    for card_index, card in ipairs(cards.collections) do
        local label = T(_("%1 (%2)"), card.title ~= "" and card.title or ("Подборка " .. card.id),
            card.works_count or 0)
        if card.author and card.author ~= "" then
            label = label .. " • " .. card.author
        end
        items[#items + 1] = {
            text = label,
            callback = function()
                self:openCollectionWindow(card.id)
            end,
        }
    end
    return items
end

-- Окно подборки /collection/{id}: как окно цикла плюс сортировки списка
-- (по автору и по порядку добавления, по возрастанию и по убыванию)
-- и «Загрузить ещё» (страницы сайта).
function AuthorToday:openCollectionWindow(collection_id)
    local state = {
        collection_id = collection_id,
        rows = {},
        sort = "added_desc",
        page = 1,
        next_page = nil,
        loaded_pages = 0,
    }
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка подборки…"))
        local result = Client:getCollectionPage(collection_id, 1)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        state.title = result.collection.title
        state.description = result.collection.description
        state.tags = result.collection.tags
        -- создатель подборки — для кнопки перехода к автору
        state.author_login = result.collection.author_login
        state.author_name = result.collection.author_name
        state.rows = result.collection.works
        state.next_page = result.collection.next_page
        state.loaded_pages = 1
        state.load_more = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборки…"))
                local next_result = Client:getCollectionPage(collection_id, (state.page or 1) + 1)
                Trapper:reset()
                if not next_result.ok then
                    showError(next_result.error, 6)
                    return
                end
                for _, row in ipairs(next_result.collection.works or {}) do
                    state.rows[#state.rows + 1] = row
                end
                state.next_page = next_result.collection.next_page
                state.page = (state.page or 1) + 1
                state.loaded_pages = state.loaded_pages + 1
                self:refreshMenu()
            end)
        end
        self:openSubmenu(T(_("Подборка — %1"), state.title or tostring(collection_id)),
            function()
                return self:buildCollectionItems(state)
            end)
    end)
end

function AuthorToday:buildCollectionItems(state)
    local items = {}
    -- сводка — по строке на факт (длинные строки обрезаются KOReader'ом)
    pushInfoRows(items,
        state.title and T(_("«%1»"), state.title),
        T(_("Книг загружено: %1"), #state.rows),
        state.loaded_pages > 0 and T(_("страниц: %1"), state.loaded_pages)
    )
    if #items == 0 then
        items[#items + 1] = infoItem(T(_("Книг загружено: %1"), #state.rows))
    end
    if state.description and state.description ~= "" then
        items[#items + 1] = {
            text = _("Описание подборки (показать)"),
            callback = function()
                -- раньше showInfo(…, 0) закрывал окно мгновенно (timeout 0
                -- признавался «указан» и перекрывал пятисекундный дефолт);
                -- описание должно оставаться на экране, пока не закроет читатель
                showTextInfo(state.description)
            end,
        }
    end
    -- автор (создатель) подборки — по требованию пользователя: в подборках
    -- и циклах есть кнопка перехода к автору (у цикла она была уже)
    if state.author_login and state.author_login ~= "" then
        items[#items + 1] = {
            text = state.author_name and state.author_name ~= ""
                and T(_("Страница автора подборки — %1"), state.author_name)
                or _("Страница автора подборки"),
            callback = function()
                self:openAuthorWindow(state.author_login)
            end,
        }
    end
    if state.tags and #state.tags > 0 then
        -- теги подборки в несколько строк (как теги книги на «О книге»)
        pushTagRows(items, state.tags)
    end

    -- сортировка списка (радио-пункт с текущим значением)
    local sort_label
    for _, entry in ipairs(COLLECTION_SORTS) do
        if entry.value == state.sort then sort_label = entry.label end
    end
    items[#items + 1] = {
        text = T(_("Сортировка: %1"), sort_label or state.sort),
        callback = function()
            self:openSubmenu(_("Сортировка подборки"), function()
                return self:radioItems(COLLECTION_SORTS, state.sort, function(value)
                    state.sort = value
                end)
            end)
        end,
    }

    local sorted = sortCollectionRows(state.rows, state.sort)
    for _, item in ipairs(buildRowListItems(sorted, state, self)) do
        items[#items + 1] = item
    end
    return items
end

-- ------------------------------------------------------------------
-- Люди, на которых я подписан, и окно автора
-- ------------------------------------------------------------------

function AuthorToday:openSubscriptionsMenu()
    networkJob(function()
        Trapper:info(_("Author.Today: определение логина…"))
        local login = self:ownSiteLogin()
        if not login then
            Trapper:reset()
            showError(_("Не удалось определить логин: выполните вход в настройках аккаунта."), 7)
            return
        end
        Trapper:info(_("Author.Today: загрузка подписок…"))
        local result = Client:getFollowingPage(login, 1)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local state = {
            login = login,
            users = result.page.users,
            page = 1,
            next_page = result.page.next_page,
        }
        self:openSubmenu(_("Люди, на которых я подписан"), function()
            local items = {
                infoItem(T(_("Подписок: %1"), #state.users)),
            }
            if #state.users == 0 then
                items[#items + 1] = infoItem(_("Подписок на людей нет."))
            end
            for user_index, user in ipairs(state.users) do
                local label = T(_("%1 (@%2)"), user.name ~= "" and user.name or user.login, user.login)
                local counters = joinedInfo(
                    user.rating and T(_("рейтинг %1"), user.rating),
                    user.subscribers and T(_("подписчиков %1"), user.subscribers),
                    user.works_count and T(_("произведений %1"), user.works_count)
                )
                if counters then label = label .. " • " .. counters end
                items[#items + 1] = {
                    text = label,
                    callback = function()
                        self:openAuthorWindow(user.login)
                    end,
                }
            end
            if state.next_page then
                items[#items + 1] = {
                    text = T(_("Загрузить ещё (страница %1)"), state.page + 1),
                    callback = function()
                        networkJob(function()
                            Trapper:info(_("Author.Today: загрузка подписок…"))
                            local next_result = Client:getFollowingPage(state.login, state.page + 1)
                            Trapper:reset()
                            if not next_result.ok then
                                showError(next_result.error, 6)
                                return
                            end
                            for _, user in ipairs(next_result.page.users) do
                                state.users[#state.users + 1] = user
                            end
                            state.next_page = next_result.page.next_page
                            state.page = state.page + 1
                            self:refreshMenu()
                        end)
                    end,
                }
            end
            return items
        end)
    end)
end

-- Окно автора: описание о себе + произведения, циклы, подборки, библиотека.
function AuthorToday:openAuthorWindow(login)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка профиля…"))
        local result = Client:getProfilePage(login)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local profile = result.profile
        self:openSubmenu(T(_("Автор — %1"), profile.name ~= "" and profile.name or login),
            function()
                return self:buildAuthorItems(profile, login)
            end)
    end)
end

function AuthorToday:buildAuthorItems(profile, login)
    local items = {}
    local profile_line = joinedInfo(
        profile.name ~= "" and T(_("@%1"), login),
        profile.rating and T(_("рейтинг автора %1"), profile.rating),
        profile.subscribers and T(_("подписчиков %1"), profile.subscribers),
        profile.friends and T(_("друзей %1"), profile.friends)
    )
    if profile_line then items[#items + 1] = infoItem(profile_line) end
    if profile.status and profile.status ~= "" then
        items[#items + 1] = infoItem(T(_("Статус: %1"), profile.status))
    end
    items[#items + 1] = {
        text = _("Базовое описание о себе (показать)"),
        callback = function()
            showTextInfo(profile.about ~= "" and profile.about
                or _("Автор не заполнил описание."))
        end,
    }

    items[#items + 1] = {
        text = _("Произведения автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка произведений автора…"))
                local result = Client:getAuthorWorksPage(login, 1)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                local state = {
                    rows = result.page.works,
                    page = 1,
                    next_page = result.page.next_page,
                    load_more = function()
                        networkJob(function()
                            Trapper:info(_("Author.Today: загрузка произведений автора…"))
                            local next_result = Client:getAuthorWorksPage(login, (state.page or 1) + 1)
                            Trapper:reset()
                            if not next_result.ok then
                                showError(next_result.error, 6)
                                return
                            end
                            for _, row in ipairs(next_result.page.works or {}) do
                                state.rows[#state.rows + 1] = row
                            end
                            state.next_page = next_result.page.next_page
                            state.page = (state.page or 1) + 1
                            self:refreshMenu()
                        end)
                    end,
                }
                self:openSubmenu(_("Произведения автора"), function()
                    return buildRowListItems(state.rows, state, self)
                end)
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Циклы автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка циклов автора…"))
                local result = Client:getAuthorSeriesPage(login)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                local series_list = result.page.series
                self:openSubmenu(_("Циклы автора"), function()
                    local sub_items = {}
                    if #series_list == 0 then
                        sub_items[#sub_items + 1] = infoItem(_("Циклов нет."))
                    end
                    for series_index, series in ipairs(series_list) do
                        local label = series.title ~= "" and series.title
                            or T(_("Цикл №%1"), series.id)
                        if series.status and series.status ~= "" then
                            label = label .. T(_(" • %1"), series.status)
                        end
                        sub_items[#sub_items + 1] = {
                            text = label,
                            callback = function()
                                self:openCycleWindow(series.id, series.title)
                            end,
                        }
                    end
                    return sub_items
                end)
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Подборки автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборок автора…"))
                local result = Client:getCollectionCards(login, "collections")
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                self:openSubmenu(_("Подборки автора"), function()
                    return self:buildCollectionCardItems(result.cards)
                end)
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Его библиотека"),
        callback = function()
            self:openSubmenu(_("Библиотека автора"), function()
                return self:buildAuthorLibraryItems(login)
            end)
        end,
    }
    return items
end

-- Библиотека автора: полки сайта («Читаю»/«Отложено»/«Прочитанные»),
-- разбор — тот же parseLibraryPage, что и для своей библиотеки.
function AuthorToday:buildAuthorLibraryItems(login)
    local tabs = {
        { value = "reading",  label = SHELF_LABELS.Reading },
        { value = "saved",    label = SHELF_LABELS.Saved },
        { value = "finished", label = SHELF_LABELS.Finished },
    }
    local items = {
        infoItem(_("Полки библиотеки автора (библиотека должна быть открытой).")),
    }
    for tab_index, tab in ipairs(tabs) do
        items[#items + 1] = {
            text = tab.label,
            callback = function()
                networkJob(function()
                    Trapper:info(_("Author.Today: загрузка библиотеки автора…"))
                    local result = Client:getUserLibrary(login, tab.value)
                    Trapper:reset()
                    if not result.ok then
                        showError(result.error, 7)
                        return
                    end
                    local works = {}
                    for _, work in ipairs(result.page.works) do
                        works[#works + 1] = {
                            id = work.id,
                            title = work.title,
                            authorFIO = work.authors,
                            inLibraryState = ATWebParse.shelfFromState(work.state),
                        }
                    end
                    self:openSubmenu(T(_("Библиотека автора — %1"), tab.label), function()
                        local sub_items = { infoItem(T(_("Книг: %1"), #works)) }
                        if #works == 0 then
                            sub_items[#sub_items + 1] = infoItem(
                                _("Список пуст — возможно, библиотека закрыта настройками приватности."))
                        end
                        for _, work in ipairs(works) do
                            sub_items[#sub_items + 1] = self:workRowMenuItem(work)
                        end
                        return sub_items
                    end)
                end)
            end,
        }
    end
    return items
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
        items[#items + 1] = infoItem(_("Скачанных книг пока нет — используйте «Моя библиотека» или «Скачать книгу по URL/ID»"))
        return items
    end
    for _, work in ipairs(works) do
        local label = authorTitleLabel(work.author, work.title, work.id)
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

--[[
Подтверждение удаления скачанной книги: файл, кеш, запись манифеста.
after — что сделать после удаления (refreshMenu / popMenu в зависимости
от того, из какого списка удаляют).
]]
function AuthorToday:confirmRemoveWork(work, after)
    local work_id = tostring(work.id)
    UIManager:show(ConfirmBox:new{
        text = T(_("Удалить «%1» и её кеш?"), work.title or work_id),
        ok_text = _("Удалить"),
        ok_callback = function()
            pcall(os.remove, work.path)
            Storage:removeWorkCache(work_id)
            Storage:removeWork(work_id)
            if after then after() end
        end,
    })
end

--[[
Общие действия над скачанной книгой: открыть, настройки, удалить.
Используются и в браузере библиотеки, и в списке скачанных книг;
текст пункта удаления и действие после удаления зависят от списка.
]]
function AuthorToday:downloadedWorkActions(work, delete_label, after_delete)
    local work_id = tostring(work.id)
    return {
        {
            text = _("Открыть книгу (потребует выхода из плагина)"),
            callback = function()
                self:openBook(work.path, work.title)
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
            text = delete_label,
            callback = function()
                self:confirmRemoveWork(work, after_delete)
            end,
        },
    }
end

function AuthorToday:buildDownloadedWorkItems(work)
    -- тот же полный список действий, что и в библиотеке: «О книге», переходы
    -- к автору/циклу/подборкам, полка, обновление, отметка, открыть/настройки/
    -- удалить (buildWorkActionItems сам увидит скачанный манифест)
    return self:buildLibraryWorkItems({
        id = work.id,
        title = work.title,
        authorFIO = work.author,
        inLibraryState = work.in_library_state,
    })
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
        showInfo(_("Не удалось открыть файл: ") .. tostring(path), 4)
    end
end

-- ------------------------------------------------------------------
-- Настройки книги (per-book поверх глобальных)
-- ------------------------------------------------------------------

-- Универсальный подменю-выбор значения per-book настройки: по выбору
-- значение сохраняется и происходит возврат к настройкам книги.
function AuthorToday:buildChoiceItems(work_id, key, choices)
    local current = select(1, Storage:workSetting(work_id, key))
    return self:radioItems(choices, current, function(value)
        Storage:setWorkSetting(work_id, key, value)
    end)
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
                            showInfo(_("Не удалось распознать id книги. Пример: author.today/work/12345"), 6)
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
    networkJob(function()
        if not self:prepareSync() then return end
        local stats, failed = self:syncWorksList({
            { id = tostring(work_id), title = T(_("Книга %1"), work_id) },
        })
        local ok = (stats.fresh + stats.updated + stats.unchanged) > 0
        if not ok then
            Trapper:reset()
            showInfo(_("Ошибка скачивания: ") .. (failed and failed[1] or "?"), 10)
            return
        end
        Trapper:reset()
        local work = Storage:getWork(work_id)
        self:refreshMenu()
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
end

-- ------------------------------------------------------------------
-- Настройки плагина
-- ------------------------------------------------------------------

function AuthorToday:buildSettingsItems()
    local has_login = (Storage:read("login") or "") ~= ""
    local user_name = Storage:read("user_name")

    local account_title = user_name
        and T(_("Аккаунт: %1"), user_name)
        or (has_login and _("Аккаунт: не проверен") or _("Аккаунт: не выполнен вход"))

    local items = {
        {
            text = account_title,
            callback = function()
                self:openSubmenu(_("Аккаунт Author.Today"), self.buildAccountItems)
            end,
        },
    }
    -- тумблеры четырёх полок: одинаковая логика, разные подписи (SHELF_LABELS).
    -- ВАЖНО: фиктивная переменная цикла «for _, …» затеняет gettext-«_» в теле
    -- (вызов _() падает: number is not callable), а «for key in ipairs» даёт
    -- индексы 1..3 вместо значений — получалось «Полка %1» без названия
    -- полки. Поэтому числовой цикл: значение берётся по индексу.
    local shelves = allowedShelves()
    local shelf_keys = { "Reading", "Saved", "Finished", "Marked" }
    for shelf_index = 1, #shelf_keys do
        local shelf_state = shelf_keys[shelf_index]
        items[#items + 1] = {
            text = T(_("Полка %1: %2"), SHELF_LABELS[shelf_state],
                shelves[shelf_state] and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves[shelf_state] = not shelves[shelf_state]
                Storage:write("shelves", shelves)
                self:refreshMenu()
            end,
        }
    end
    for _, item in ipairs({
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
            text = T(_("Синхронизировать статус чтения (позиция и полка, обе стороны): %1"),
                Storage:read("push_reading_status") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("push_reading_status", not Storage:read("push_reading_status"))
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
    }) do
        items[#items + 1] = item
    end

    return items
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
                networkJob(function()
                    Trapper:info(_("Author.Today: проверка входа…"))
                    local auth = Client:ensureAuth()
                    Trapper:reset()
                    if auth.ok then
                        self:refreshMenu()
                        showInfo(T(_("Вход выполнен: %1 (id %2)"),
                            auth.user and auth.user.name or "?",
                            auth.user and tostring(auth.user.id) or "?"), 5)
                    else
                        showInfo(_("Ошибка входа: ") .. (auth.error or "?"), 6)
                    end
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
                        self:refreshMenu()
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
            networkJob(function()
                Trapper:info(_("Author.Today: вход…"))
                local result = Client:loginPassword(Storage:read("login"), Storage:read("password"))
                Trapper:reset()
                if result.ok then
                    self:refreshMenu()
                    showInfo(_("Вход выполнен.")
                        .. (result.user and result.user.name and (" " .. result.user.name) or ""), 4)
                elseif result.need_code then
                    showInfo(_("Требуется код двухфакторной проверки. Введите его: Меню → Настройки → Аккаунт → Ввести код 2FA."), 8)
                else
                    showInfo(_("Ошибка входа: ") .. (result.error or "?"), 6)
                end
            end)
        end)
    end)
end

function AuthorToday:edit2FACode()
    showInputDialog(_("Код двухфакторной проверки"), "", "код из письма", nil, function(code)
        local login = Storage:read("login")
        local password = Storage:read("password")
        if login == "" or password == "" then
            showInfo(_("Сначала сохраните логин и пароль в настройках аккаунта."), 5)
            return
        end
        networkJob(function()
            Trapper:info(_("Author.Today: вход с кодом…"))
            local result = Client:loginPassword(login, password, ATUtils.trim(code))
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(_("Вход выполнен."), 4)
            else
                showInfo(_("Ошибка входа: ") .. (result.error or "?"), 6)
            end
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
        networkJob(function()
            Trapper:info(_("Author.Today: проверка токена…"))
            local result = Client:loginWithToken(token)
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(T(_("Токен принят. Пользователь: %1"),
                    result.user and result.user.name or "?"), 5)
            else
                showInfo(_("Токен не принят: ") .. (result.error or "?"), 6)
            end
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
            showInfo(_("Не удалось открыть файл: ") .. tostring(path), 5)
            return
        end
        local text = file:read("*a")
        file:close()
        networkJob(function()
            Trapper:info(_("Author.Today: импорт кук…"))
            local imported = Client:importCookieJar(text)
            if not imported.ok then
                Trapper:reset()
                showInfo(_("Куки не приняты: ") .. (imported.error or "?"), 6)
                return
            end
            Trapper:info(_("Author.Today: проверка веб-сессии…"))
            local result = Client:checkWebSession()
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(T(_("Вход по кукам выполнен: %1 (id %2).\nДоступны синхронизация полок и скачивание книг."),
                    result.user and result.user.name or "?",
                    tostring(result.user and result.user.id or "?")), 6)
            else
                showInfo(_("Куки не приняты: ") .. (result.error or "?"), 7)
            end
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
            Storage:ensureDir(folder)
        end
        self:refreshMenu()
    end)
end

function AuthorToday:editRequestDelay()
    showInputDialog(_("Пауза между запросами (сек)"), tostring(Storage:read("request_delay")), "например 1", nil, function(value)
        local delay = tonumber(ATUtils.trim(value))
        if delay and delay >= 0.2 and delay <= 10 then
            Storage:write("request_delay", delay)
        end
        self:refreshMenu()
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
    networkJob(function()
        local prep = self:prepareShelfSync(false)
        if not prep.ok then return end
        if not self:prepareSync(true) then return end
        local stats, failed = self:syncWorksList(prep.selected)
        Storage:write("library_last_sync", os.time())
        Trapper:reset()
        if stats.fresh + stats.updated > 0 then
            -- тихая автосинхронизация: короткий итог — всплывающее с таймаутом;
            -- длинный список ошибок — скроллируемое окно (без автоподбора
            -- шрифта), тоже с таймаутом, чтобы не мешать чтению
            local summary = self:buildSyncSummary(stats, failed)
            if (failed and #failed >= 3) or #summary > 400 then
                showLongInfo(summary, 10)
            else
                showInfo(summary, 6)
            end
        end
    end)
end

-- ------------------------------------------------------------------
-- Синхронизация одной книги
-- ------------------------------------------------------------------

--[[
Двусторонняя синхронизация статуса чтения скачанной книги при синхронизации,
правило «самый свежий» (latest-wins):

ПОДСЕКЦИЯ 1. Сервер новее → принять позицию с сервера (сервер → книга).
  На сайте/в приложении читали позже, чем на устройстве (lastReadTime из
  user-library-diff позже sidecar-штампа, или книга здесь ещё не открывалась):
  серверная позиция (lastChapterId + lastChapterProgress) записывается в
  sidecar книги — Storage:writeLocalProgress — и при следующем открытии книга
  продолжится с места сервера. Файл книги не меняется, lossless. Книга,
  открытая прямо сейчас (ReaderUI.instance), не трогается: KOReader перезапишет
  sidecar своим состоянием при закрытии — усыновление бессмысленно и опасно.

ПОДСЕКЦИЯ 2. Локаль новее → отправить статус на сервер (книга → сервер):
  позицию (POST /v1/reader/update-progress) и полку (update-library-state):
  «Читаю», если книга начата, «Прочитано», если дочитана (≥ 98%) И книга
  завершена автором. Полка двигается только вперёд: «Прочитано» никогда
  не откатывается, полка, выбранная на сайте, не перезаписывается без
  реального прогресса чтения.

ПРАВИЛО ОНГОИНГА (по требованию пользователя): «Прочитано» ставится только
когда точно известно, что книга завершена (isFinished == true из /work/{id}/
details; запасной источник — isFinished из списка библиотеки). Онгоинг,
дочитанный до конца доступных глав (100% от скачанного файла), НЕ помечается
прочитанным: новая глава, вышедшая после синхронизации, не должна «тонуть» в
полке «Прочитанные». Такой книга остаётся в «Читаю» (или переезжает туда с
«Отложено») и ждёт статуса завершения от автора — когда автор завершит книгу,
следующая синхронизация сама отметит её прочитанной. Если статус книги
неизвестен вовсе (запасной путь через страницу ридера без данных API) — тоже
ждём: неизвестное не считается завершённым.

Позиция берётся из sidecar-настроек KOReader для FB2-файла (DocSettings,
percent_finished) — сам файл книги не открывается и не меняется. Глава — по
суммарной длине глав textLength (та же формула, что у сервера для WorkProgress),
поэтому запрос не требует открытого ReaderUI. Штампы сравниваются как истинные
epoch (parseIsoDate учитывает суффикс «Z»), с допуском ±60 сек на расхождение
часов устройства и сервера.

Изменённость позиции: доля сравнивается с прошлой записью в манифесте
(pushed_percent) — без реального чтения ни отправки, ни перезаписи sidecar.

Ошибки не фатальны: книга уже скачана. Возвращает запись для манифеста
{ percent = доля, at = epoch момента, который записан } или nil (тогда в
манифесте остаются прежние pushed_percent/pushed_at).
]]
function AuthorToday:syncReadingStatus(work_id, details, path, current_state, prev_entry, lib_work)
    if not Storage:read("push_reading_status") then return nil end
    local chapters = details.chapters or {}
    local pushed_before = prev_entry and tonumber(prev_entry.pushed_percent) or nil
    local pushed_at = prev_entry and tonumber(prev_entry.pushed_at) or nil

    local server_read_time = lib_work and lib_work.lastReadTime
        and ATUtils.parseIsoDate(lib_work.lastReadTime) or nil
    local server_fraction = lib_work and lib_work.lastChapterId ~= nil
        and ATUtils.progressForChapter(chapters, lib_work.lastChapterId,
            lib_work.lastChapterProgress) or nil

    local progress = Storage:readLocalProgress(path)
    local local_fraction = progress and tonumber(progress.percent)
    local local_time = Storage:localProgressTimestamp(path)

    -- -------------------------------------------------------------
    -- 1. Сервер новее: усыновляем его позицию
    -- -------------------------------------------------------------
    if server_fraction and server_read_time then
        local local_newer
        if local_time then
            local_newer = local_time + 60 >= server_read_time
        elseif pushed_at then
            local_newer = pushed_at + 60 >= server_read_time
        else
            local_newer = local_fraction ~= nil
        end
        local same_position = local_fraction ~= nil
            and math.abs(server_fraction - math.min(local_fraction, 1)) <= 0.005
        if not local_newer and not same_position and not self:_bookIsOpen()
            and Storage:writeLocalProgress(path, server_fraction) then
            return { percent = server_fraction, at = server_read_time }
        end
    end

    -- -------------------------------------------------------------
    -- 2. Локаль новее: отправляем позицию и полку
    -- -------------------------------------------------------------
    if not local_fraction or local_fraction <= 0 then return nil end
    local percent = math.min(local_fraction, 1)

    local local_newer
    if local_time and server_read_time then
        local_newer = local_time + 60 >= server_read_time
    elseif server_read_time then
        -- штампа sidecar нет (нет KOReader-модуля) — сверяемся с прошлой отправкой
        local_newer = not pushed_at or pushed_at + 60 >= server_read_time
    else
        local_newer = true
    end
    if not local_newer then return nil end

    if pushed_before and math.abs(percent - pushed_before) < 0.005 then
        return nil -- локально с прошлой отправки ничего не читали
    end

    local index, chapter_percent = ATUtils.chapterForProgress(chapters, percent)
    local chapter = index and chapters[index]
    if chapter then
        Client:updateProgress(work_id, chapter.id, percent, chapter_percent or 0)
    end
    -- Правило онгоинга: «Прочитано» — только завершённым книгам (см. шапку
    -- функции). Онгоинг на 100% остаётся в «Читаю» и ждёт статуса завершения
    -- от автора; «Прочитано» по-прежнему никогда не откатывается — онгоинг,
    -- попавший туда раньше (старые версии плагина), не трогаем автоматически,
    -- в меню книги есть ручной пункт «Вернуть в „Читаю“».
    local is_finished = details.isFinished
    if is_finished == nil and lib_work then is_finished = lib_work.isFinished end
    if percent >= 0.98 and is_finished == true then
        if current_state ~= "Finished" then
            Client:setLibraryState({ work_id }, "Finished")
        end
    elseif current_state ~= "Reading" and current_state ~= "Finished" then
        Client:setLibraryState({ work_id }, "Reading")
    end
    return { percent = percent, at = os.time() }
end

-- Книга открыта прямо сейчас? Усыновлять серверную позицию нельзя: KOReader
-- держит состояние в памяти и перезапишет sidecar при закрытии.
function AuthorToday:_bookIsOpen()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and type(ReaderUI) == "table" and ReaderUI.instance ~= nil
end

-- Существует ли файл (без чтения содержимого — io.open/close).
function AuthorToday:fileExists(path)
    if type(path) ~= "string" or path == "" then return false end
    local file = io.open(path, "rb")
    if file then file:close() return true end
    return false
end

-- Артефакты старых версий: «\u0027…» в имени автора/названии (эскейпы
-- JS-строк не декодировались — «странные наборы символов» в имени файла).
-- Такая запись манифеста считается устаревшей: книга перекачивается,
-- чтобы получить чистое имя файла и метаданные.
local function hasRawJSEscapes(text)
    return type(text) == "string" and text:find("\\u%x%x%x%x") ~= nil
end

--[[
Меняется ли книга с прошлой синхронизации? Сверяем lastModificationTime
(изменение текста/глав книги) с сохранённым при прошлой синхронизации.
Именно lastModificationTime, а НЕ lastUpdateTime: последний меняется от любой
активности вокруг книги (комментарии, оценки, просмотры), из-за чего
законченные, давно не редактировавшиеся книги перекачивались при каждом
запуске («обновлено 8 из 9»).

Пропуск возможен только если:
  - обе даты известны и серверная не новее сохранённой;
  - файл книги на месте (FB2 могли удалить, оставив кеш);
  - режим обновления не «полная перекачка»;
  - в манифесте нет \uXXXX-артефактов старых версий (нужно перекачать,
    чтобы имя файла стало авторским);
  - состав файла совпадает с текущими настройками: для серверной FB2 —
    параметр withoutImages (переключение «Картинки в главах» меняет запрос),
    для собранной из глав — настройки обложки/картинок, с которыми файл
    собирался последний раз.
]]
function AuthorToday:workUnchangedSince(prev_entry, details, use_server_fb2, mode, add_cover, add_images)
    if not prev_entry then return false end
    if mode == "full" then return false end
    if hasRawJSEscapes(prev_entry.author) or hasRawJSEscapes(prev_entry.title) then
        return false
    end
    local remote_stamp = ATUtils.parseIsoDate(details.lastModificationTime)
    local local_stamp = ATUtils.parseIsoDate(prev_entry.last_modification_time)
    if not remote_stamp or not local_stamp or remote_stamp > local_stamp then
        return false
    end
    if not self:fileExists(prev_entry.path) then return false end
    if use_server_fb2 then
        return prev_entry.server_without_images == (not add_images)
    end
    return prev_entry.built_add_cover == add_cover
        and prev_entry.built_add_images == add_images
end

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

    -- одноразовые миграции: старый кеш из папки загрузок и старые имена
    -- файлов глав ({id}.html → {id}.html.cache: сканеры PocketBook считали
    -- служебные html-файлы «новыми книгами»)
    pcall(function() Storage:migrateWorkCache(work_id) end)
    pcall(function() Storage:migrateChapterExtensions(work_id) end)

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

    -- per-book настройки с глобальным фолбэком (нужны и для проверки пропуска)
    local add_cover = select(1, Storage:workSetting(work_id, "add_cover"))
    local add_images = select(1, Storage:workSetting(work_id, "add_images"))
    local mode = select(1, Storage:workSetting(work_id, "update_mode"))

    local prev_entry = Storage:getWork(work_id)
    local prev_chapters = (prev_entry and prev_entry.chapters) or {}
    local use_server_fb2 = not Storage:read("web_mode")
        and ((prev_entry and prev_entry.server_built) or #prev_chapters == 0)

    -- ---------------------------------------------------------------
    -- Книга не менялась с прошлой синхронизации: не качаем и не
    -- пересобираем её заново (законченные и давно не редактировавшиеся
    -- книги больше не попадают в «обновлено» при каждом запуске).
    -- Статус чтения при этом синхронизируется как обычно (обе стороны).
    -- ---------------------------------------------------------------
    if self:workUnchangedSince(prev_entry, details, use_server_fb2, mode, add_cover, add_images) then
        Trapper:info(T(_("Author.Today: %1 — без изменений, пропускаем"),
            details.title or lib_work.title or work_id))
        local current_state = lib_work.inLibraryState
            or (prev_entry and prev_entry.in_library_state)
        local pushed = self:syncReadingStatus(work_id, details, prev_entry.path,
            current_state, prev_entry, lib_work)
        prev_entry.last_sync = os.time()
        prev_entry.in_library_state = current_state
        if details.lastModificationTime then
            prev_entry.last_modification_time = details.lastModificationTime
        end
        if pushed then
            prev_entry.pushed_percent = pushed.percent
            prev_entry.pushed_at = pushed.at
        end
        Storage:saveWork(prev_entry, true)
        if stats then stats.unchanged = stats.unchanged + 1 end
        return true, nil
    end

    -- ---------------------------------------------------------------
    -- Готовая FB2 с сервера (мобильный API): один запрос вместо скачивания
    -- всех глав. Берётся для новых книг и книг, которые уже были серверными;
    -- для книг с локальным кешем глав — обычное инкрементное обновление.
    -- Если сервер отказал (платная книга, защита и т.п.) — сборка из глав
    -- сама, код ниже (пожелание: «если сервер не дал скачать — делаем
    -- сборку файла сами»).
    -- ---------------------------------------------------------------
    if use_server_fb2 then
        local without_images = not add_images
        Trapper:info(T(_("Author.Today: %1 — скачивание FB2 с сервера"),
            details.title or lib_work.title or work_id))
        local server_fb2 = Client:downloadWorkFB2(work_id, without_images)
        if server_fb2.ok then
            local meta = {
                id = work_id,
                title = details.title or lib_work.title or ("Книга " .. work_id),
                author = details.authorFIO or lib_work.authorFIO or "",
                series_title = details.seriesTitle,
                series_order = details.seriesOrder,
            }
            local file_name = FB2:fileName(meta)
            local path = Storage:getDownloadFolder() .. "/" .. file_name
            if prev_entry and prev_entry.path and prev_entry.path ~= path then
                pcall(os.remove, prev_entry.path)
            end
            if Storage:writeFile(path, server_fb2.data) then
                -- книга стала серверной: локальный кеш глав (если был) больше
                -- не используется — удаляем, иначе он лежит мёртвым грузом в
                -- {data}/cache/author_today/{id} до явного удаления книги
                if prev_entry and not prev_entry.server_built then
                    Storage:removeWorkCache(work_id)
                end
                local current_state = lib_work.inLibraryState
                    or (prev_entry and prev_entry.in_library_state)
                local pushed = self:syncReadingStatus(work_id, details, path,
                    current_state, prev_entry, lib_work)
                Storage:saveWork({
                    id = work_id,
                    title = meta.title,
                    author = meta.author,
                    path = path,
                    in_library_state = current_state,
                    last_sync = os.time(),
                    chapters = {},          -- главы собраны сервером, локального кеша нет
                    server_built = true,
                    -- для пропуска неизменённых книг: параметр запроса и дата
                    -- изменения книги (lastUpdateTime меняется от активности
                    -- вокруг книги, для решения «качать ли» не годится)
                    server_without_images = without_images,
                    last_modification_time = details.lastModificationTime,
                    pushed_percent = pushed and pushed.percent
                        or (prev_entry and prev_entry.pushed_percent),
                    pushed_at = pushed and pushed.at or (prev_entry and prev_entry.pushed_at),
                    work_form = details.workForm,
                    series_id = details.seriesId,
                    series_title = details.seriesTitle,
                    series_order = details.seriesOrder,
                    tags = details.tags or {},
                    genre_ids = workGenreIds(details),
                    is_finished = details.isFinished,
                    last_update_time = details.lastUpdateTime or details.lastModificationTime,
                }, true)
                if stats then
                    if prev_entry then
                        stats.updated = stats.updated + 1
                    else
                        stats.fresh = stats.fresh + 1
                    end
                end
                return true, nil
            end
        end
        -- сервер не отдал файл — тихо переходим к сборке из глав
    end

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
            local data = Storage:readFile(cover_path)
            local mime = "image/jpeg"
            if mode == "full" or not data then
                local download = Client:downloadImage(cover_url)
                if download.ok then
                    data = download.data
                    mime = download.mime or mime
                    Storage:writeFile(cover_path, data)
                end
            end
            if data then cover = { data = data, mime = mime } end
        end
    end

    -- какие главы качать: нет в кеше / изменилась дата изменения на сайте /
    -- изменилась длина текста (см. ATUtils.diffChapters)
    local cache_root = Storage:getCacheDir()
    local cached_ids = Storage:getCachedChapterIds(work_id)
    local cached_meta = Storage:loadWorkMeta(work_id)
    local to_fetch = ATUtils.diffChapters(chapters_remote, cached_ids, mode, cached_meta)

    -- Все главы уже в кеше и не изменились, файл собран с теми же настройками
    -- и на месте — пересборка FB2 не нужна: не переписываем файл и не считаем
    -- книгу «обновлённой» (в cookie-режиме даты книги недоступны, а без
    -- этого проверки каждая синхронизация помечала все книги обновлёнными).
    -- ВАЖНО: если дата книги ПОМЕНЯЛАСЬ (аннотацию/название правили без
    -- изменения глав) — пересобираем, чтобы файл подхватил свежие метаданные,
    -- поэтому пропуск работает только при неизменной или неизвестной дате.
    local remote_stamp = ATUtils.parseIsoDate(details.lastModificationTime)
    local local_stamp = prev_entry and ATUtils.parseIsoDate(prev_entry.last_modification_time) or nil
    local dates_unknown = remote_stamp == nil or local_stamp == nil
    local skip_rebuild = #to_fetch == 0 and prev_entry and prev_entry.path
        and self:fileExists(prev_entry.path)
        and prev_entry.built_add_cover == add_cover
        and prev_entry.built_add_images == add_images
        and not hasRawJSEscapes(prev_entry.author) and not hasRawJSEscapes(prev_entry.title)
        and (self:workUnchangedSince(prev_entry, details, false, mode, add_cover, add_images)
            or dates_unknown)
    if skip_rebuild then
        Trapper:info(T(_("Author.Today: %1 — без изменений, пропускаем"),
            details.title or lib_work.title or work_id))
        local current_state = lib_work.inLibraryState
            or (prev_entry and prev_entry.in_library_state)
        local pushed = self:syncReadingStatus(work_id, details, prev_entry.path,
            current_state, prev_entry, lib_work)
        prev_entry.last_sync = os.time()
        prev_entry.in_library_state = current_state
        if details.lastModificationTime then
            prev_entry.last_modification_time = details.lastModificationTime
        end
        if pushed then
            prev_entry.pushed_percent = pushed.percent
            prev_entry.pushed_at = pushed.at
        end
        Storage:saveWork(prev_entry, true)
        if stats then stats.unchanged = stats.unchanged + 1 end
        return true, nil
    end

    local failed_chapters = {}
    for i, chapter in ipairs(to_fetch) do
        Trapper:info(T(_("Author.Today: %1 — глава %2/%3"), details.title or work_id, i, #to_fetch))
        local chapter_result = Client:fetchChapter(work_id, chapter.id)
        if chapter_result.ok then
            Storage:writeFile(ATUtils.chapterCachePath(cache_root, work_id, chapter.id), chapter_result.html)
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

    -- убрать кеш глав, которых больше нет в книге (удалены автором/модерацией):
    -- иначе файлы .html.cache живут в {cache}/{workId} бесконечно
    local remote_ids = {}
    for _, chapter in ipairs(chapters_remote) do remote_ids[tostring(chapter.id)] = true end
    for _, entry in ipairs(Storage:listDir(cache_dir) or {}) do
        local chapter_id = entry:match("^(%d+)%.html%.cache$")
        if chapter_id and not remote_ids[chapter_id] then
            pcall(os.remove, cache_dir .. "/" .. entry)
        end
    end

    -- сборка FB2 из всего кеша (в порядке сервера)
    local chapters_for_fb2 = {}
    local cached_any = 0
    for _, chapter in ipairs(chapters_remote) do
        if not (chapter.isAvailable == false or chapter.isDraft == true) then
            local path = ATUtils.chapterCachePath(cache_root, work_id, chapter.id)
            local html = Storage:readFile(path)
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
    local write_ok = Storage:writeFile(path, xml)
    if not write_ok then
        return false, "Не удалось записать файл " .. file_name
    end

    local current_state = lib_work.inLibraryState
        or (prev_entry and prev_entry.in_library_state)
    local pushed = self:syncReadingStatus(work_id, details, path,
        current_state, prev_entry, lib_work)
    local manifest_entry = {
        id = work_id,
        title = work.title,
        author = work.author,
        path = path,
        in_library_state = current_state,
        last_sync = os.time(),
        chapters = {},
        pushed_percent = pushed and pushed.percent or (prev_entry and prev_entry.pushed_percent),
        pushed_at = pushed and pushed.at or (prev_entry and prev_entry.pushed_at),
        -- для пропуска неизменённых книг: дата изменения книги и настройки,
        -- с которыми файл собран (смена настроек требует пересборки)
        built_add_cover = add_cover,
        built_add_images = add_images,
        last_modification_time = details.lastModificationTime,
        -- поля для фильтров и сортировок браузера библиотеки
        work_form = details.workForm,
        series_id = details.seriesId,
        series_title = details.seriesTitle,
        series_order = details.seriesOrder,
        tags = details.tags or {},
        genre_ids = workGenreIds(details),
        is_finished = details.isFinished,
        last_update_time = details.lastUpdateTime or details.lastModificationTime,
    }
    for _, chapter in ipairs(chapters_for_fb2) do
        manifest_entry.chapters[#manifest_entry.chapters + 1] = {
            id = chapter.id,
            title = chapter.title,
        }
    end
    Storage:saveWork(manifest_entry, true)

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

    -- ошибки отдельных глав не считаем фатальными: книга скачана (возможно, частично)
    return true, nil
end

return AuthorToday
