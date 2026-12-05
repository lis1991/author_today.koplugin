--[[
ATWebParse.lua — чистые парсеры для входа по cookie-файлу (веб-сессия).

Формат выгрузки куки:
  - Netscape («Get cookies.txt», curl -c): домен, флаг, путь, secure, expiry,
    имя, значение — поля через таб, комментарии начинаются с «#»;
  - JSON («EditThisCookie» и др.): массив объектов {name, value, domain}.

Страница «Моя библиотека» (https://author.today/u/{login}/library):
  - userId берётся из app.init("profileLibrary", {"userId":…, …}) —
    он нужен для расшифровки глав (ключ reader-secret + "@_@" + userId);
  - книги размечены карточками двух видов:
      полка «Читаю»:  <div class="workcard" data-work-id="…" data-work='{"id":…,"state":"reading",…}'>
                      <img src="https://cm.author.today/…" …> + workcard-title / workcard-authors;
      полки «Сохранённые»/«Прочитанные»: <div class="bookcard" id="work-…" data-work='{"id":…,"state":"saved|finished",…}'>
                      <img data-src="https://cm.author.today/…" …> + bookcard-title / bookcard-authors со <a>;
  - пагинация: <a href="…?page=N" rel="next"> (параметр tab в ссылке
    не сохраняется — вызывающий код должен дописать его сам).

Функции не выполняют сетевых запросов и тестируются офлайн (tests/run_tests.lua).
Общие помощники (декодирование сущностей, trim) берутся из ATUtils.
]]

local ATUtils = require("ATUtils")

local ATWebParse = { VERSION = "1.1.0" }

local SITE_DOMAIN = "author.today"

-- Декодирование HTML-сущностей — общая функция ATUtils (та же, что в
-- ATHTMLParser; урезанная локальная копия больше не нужна).
local decodeEntities = ATUtils.decodeEntities

-- ------------------------------------------------------------------
-- Cookie-файл
----------------------------------------------------------------

-- Строка Netscape-формата: домен \t флаг \t путь \t secure \t expiry \t имя \t значение
local function parseNetscapeLine(line)
    local fields = {}
    for field in (line .. "\t"):gmatch("([^\t]*)\t") do
        fields[#fields + 1] = field
    end
    if #fields < 7 then return nil end
    local domain, name = fields[1], fields[6]
    if not domain or not name or name == "" then return nil end
    if not domain:find(SITE_DOMAIN, 1, true) then return nil end
    local value = ATUtils.trim(fields[7])
    if value == "" then return nil end
    return name, value
end

--[[
Разбирает текст выгрузки куки (Netscape или JSON).
Возвращает { ok, cookies = { [имя] = значение }, count, has_login }.
]]
function ATWebParse.parseCookieJar(text)
    if type(text) ~= "string" or text:find("%S") == nil then
        return { ok = false, error = "Файл кук пуст" }
    end

    local cookies, count = {}, 0
    local trimmed = ATUtils.trim(text)

    if trimmed:sub(1, 1) == "[" then
        -- формат JSON: массив { name, value, domain }
        local decoded, _, err = ATUtils.json.decode(trimmed)
        if type(decoded) ~= "table" then
            return { ok = false, error = "Не удалось разобрать JSON: " .. tostring(err) }
        end
        for _, entry in ipairs(decoded) do
            if type(entry) == "table" and type(entry.name) == "string" and entry.value ~= nil then
                local domain = tostring(entry.domain or "")
                if domain:find(SITE_DOMAIN, 1, true) then
                    local value = tostring(entry.value)
                    if value ~= "" then
                        cookies[entry.name] = value
                        count = count + 1
                    end
                end
            end
        end
    else
        for line in text:gmatch("[^\r\n]+") do
            if line:sub(1, 1) ~= "#" then
                local name, value = parseNetscapeLine(line)
                if name then
                    cookies[name] = value
                    count = count + 1
                end
            end
        end
    end

    return {
        ok = true,
        cookies = cookies,
        count = count,
        has_login = cookies["LoginCookie"] ~= nil,
    }
end

-- ------------------------------------------------------------------
-- Страницы сайта
----------------------------------------------------------------

--[[
Главная страница: признак входа (ссылка выхода account/logoff) и логин
(ссылка «Моя библиотека» href="/u/{login}/library").
]]
function ATWebParse.parseHomepageLogin(html)
    if type(html) ~= "string" or html == "" then return nil, false end
    local login = html:match('href="/u/([%w%.%-_]+)/library"')
    local logged_in = html:find("account/logoff", 1, true) ~= nil
    return login, logged_in
end

--[[
Страница библиотеки (или главная): userId, активная вкладка, карточки книг,
ссылка на следующую страницу. works: { id, state, title, authors, cover_url }.
]]
function ATWebParse.parseLibraryPage(html)
    local result = { user_id = nil, active_tab = nil, works = {}, next_page = nil }
    if type(html) ~= "string" or html == "" then return result end

    -- userId/activeTab — общим разбором JS-полей ATUtils.extractJSField
    -- (та же логика, что и у parseReaderIndex: граница слова, обе кавычки,
    -- числа и строки), чтобы не держать отдельные regex-копии здесь.
    -- userId приходит числом из JSON — возвращаем строкой, как раньше.
    local user_id = ATUtils.extractJSField(html, "userId")
    result.user_id = user_id ~= nil and tostring(user_id) or nil
    result.active_tab = ATUtils.extractJSField(html, "activeTab")

    -- карточки двух видов: workcard (полка «Читаю») и bookcard (остальные).
    -- Граница карточки — div, у класса которого нет продолжения через дефис:
    -- `<div class="workcard-title">` не должен открывать новую карточку,
    -- поэтому после "workcard"/"bookcard" требуем пробел или кавычку.
    local CARD_WORK = '<div class="workcard[%s"]'
    local CARD_BOOK = '<div class="bookcard[%s"]'
    local pos = 1
    while true do
        local wc_pos = html:find(CARD_WORK, pos)
        local bc_pos = html:find(CARD_BOOK, pos)
        local start_pos = wc_pos and bc_pos and math.min(wc_pos, bc_pos) or (wc_pos or bc_pos)
        if not start_pos then break end

        local wc_next = html:find(CARD_WORK, start_pos + 10)
        local bc_next = html:find(CARD_BOOK, start_pos + 10)
        local chunk_end = (wc_next and bc_next and math.min(wc_next, bc_next)
            or wc_next or bc_next or (#html + 1)) - 1
        pos = chunk_end + 1

        local chunk = html:sub(start_pos, chunk_end)
        local datawork = chunk:match("data%-work='([^']*)'") or ""

        local id = chunk:match('data%-work%-id="(%d+)"')
            or chunk:match('id="work%-(%d+)"')
            or datawork:match('"id"%s*:%s*(%d+)')
        if id then
            local title = chunk:match('workcard%-title[^>]*>([^<]+)<')
            if not title then
                title = chunk:match('bookcard%-title.-<a[^>]*>([^<]+)</a>')
            end
            local authors = chunk:match('workcard%-authors[^>]*>([^<]+)<')
            if not authors then
                authors = chunk:match('bookcard%-authors.-<a[^>]*>([^<]+)</a>')
            end
            -- обложка: в workcard — src, в bookcard — data-src (lazyload);
            -- плейсхолдеры data:image/gif пропускаем сами паттерны cm.author.today
            local cover = chunk:match('img[^>]-data%-src="(https://cm%.author%.today/[^"]+)"')
                or chunk:match('img[^>]-src="(https://cm%.author%.today/[^"]+)"')

            result.works[#result.works + 1] = {
                id = tonumber(id) or id,
                state = datawork:match('"state"%s*:%s*"([%w_]+)"'),
                -- decodeEntities(nil) возвращает "": для отсутствующего
                -- названия подставляем заглушку до декодирования
                title = title and decodeEntities(title) or ("Книга " .. id),
                authors = authors and decodeEntities(authors) or "",
                cover_url = cover and decodeEntities(cover) or nil,
            }
        end
    end

    -- пагинация: ссылка rel="next" (href стоит перед rel внутри того же тега)
    local next_href = html:match('href="([^"]+)"[^>]-rel="next"')
    if not next_href then
        next_href = html:match('rel="next".-href="([^"]+)"')
    end
    if next_href then result.next_page = decodeEntities(next_href) end

    return result
end

----------------------------------------------------------------
-- Полки
----------------------------------------------------------------

--[[
Состояние из data-work ("reading"/"saved"/"finished") → имя полки,
используемое в настройках плагина и мобильном API.
]]
function ATWebParse.shelfFromState(state)
    if state == "reading" then return "Reading" end
    if state == "saved" then return "Saved" end
    if state == "finished" then return "Finished" end
    return nil
end

----------------------------------------------------------------
-- Страницы книги / цикла / подборок / подписок (страницы сайта)
----------------------------------------------------------------

--[[
Разметка «строк книг» на страницах сайта (страница книги — шапка,
цикл /work/series/{id}, подборка /collection/{id}, произведения автора
/u/{login}/works) одинаковая: div.book-row внутри с book-cover-wrapper
(ссылка /work/{id}), book-row-content → book-title / book-author /
book-genres / book-details (размер, доступ, статус, даты) / book-stats.

Функции ниже НЕ выполняют сетевых запросов и тестируются офлайн
(tests/run_tests.lua на синтетических страницах, повторяющих реальную
разметку author.today). HTML-сущности декодируются ATUtils.decodeEntities.
]]

-- Признак страницы-заглушки DDoS-Guard: контента на ней нет.
-- ВАЖНО: find с plain=true ищет литерал — «ddos-guard» без паттерн-эскейпа
-- (эскейп «ddos%-guard» в литеральном поиске никогда не совпадал бы —
-- старая проверка в getJSON так и не срабатывала).
function ATWebParse.isChallengePage(html)
    return type(html) == "string"
        and (html:find("ddos-guard", 1, true) ~= nil
            or html:find("Just a moment", 1, true) ~= nil)
end

-- HTML → читаемый текст: теги убираются, сущности декодируются,
-- пробелы схлопываются. nil/"" на входе → "".
local function toText(html)
    if type(html) ~= "string" or html == "" then return "" end
    -- смайлы сайта — картинки <img class="emojione" alt="🙂" …>: терять смайл
    -- нельзя (lossless), возвращаем в текст содержимое alt до среза тегов
    local text = html:gsub('<img[^>]*class="emojione"[^>]*>', function(tag)
        local alt = tag:match('alt="([^"]*)"') or tag:match("alt='([^']*)'")
        return (alt and alt ~= "") and alt or " "
    end)
    text = text:gsub("<script[%s%S]-</script>", " ")
        :gsub("<style[%s%S]-</style>", " ")
        :gsub("<[^>]+>", " ")
    text = ATUtils.decodeEntities(text)
    text = text:gsub("[\194][\160]", " ")       -- nbsp (UTF-8 C2 A0)
    text = text:gsub("%s+", " ")
    text = text:gsub("%s+,", ",")              -- «Фанфик , жанр» → «Фанфик, жанр»
    return ATUtils.trim(text)
end

-- Публичный алиас: main.lua использует его для аннотаций/примечаний,
-- пришедших HTML из мобильного API.
function ATWebParse.htmlToText(html) return toText(html) end

-- "844 484", "2 910" (в т.ч. с nbsp) → 844484; иначе nil.
local function parseNumber(text)
    if type(text) ~= "string" then return nil end
    local digits = text:gsub("%D", "")
    if digits == "" then return nil end
    return tonumber(digits)
end

-- "21,11" / "63.10" → число (авторские листы на сайте с запятой).
local function parseDecimal(text)
    if type(text) ~= "string" then return nil end
    local value = text:match("(%d+[%.,]%d+)")
    if not value then return parseNumber(text) end
    -- gsub возвращает два значения: скобки — чтобы tonumber получил строку
    return tonumber((value:gsub(",", ".")))
end

-- Список data-hint атрибутов фрагмента (полные числа лежат в подсказках,
-- видимый текст сокращён: «1,45М»).
local function hintValues(chunk)
    local hints = {}
    for hint in chunk:gmatch('data%-hint="([^"]*)"') do
        hints[#hints + 1] = hint
    end
    return hints
end

local function hintNumber(chunk, prefix)
    for _, hint in ipairs(hintValues(chunk)) do
        local value = hint:match("^" .. prefix .. "%s*·%s*(.+)$")
        if value then return parseNumber(value) end
    end
    return nil
end

-- Статус публикации из карточки: «весь текст», «в процессе», «не завершен»,
-- «завершен». Две формы разметки: label-бейдж (страница книги, шапка цикла)
-- и span с иконкой статуса (строки списков циклов/подборок/произведений).
local function statusLabelOf(chunk)
    local label = chunk:match('<span class="label label%-success">([%s%S]-)</span>')
        or chunk:match('<span class="label label%-primary">([%s%S]-)</span>')
        or chunk:match('<span class="label label%-default">([%s%S]-)</span>')
    if not label then
        -- строки списков: <span class="text-success"><i class="icon-check-bold book-status-icon"…></i> весь текст</span>
        label = chunk:match('<span[^>]*>.-<i class="icon%-[%w%-]+ book%-status%-icon[^>]*></i>%s*([%s%S]-)</span>')
    end
    return label and ATUtils.trim(toText(label)) or nil
end

-- Доступ из карточки: «Доступ: Бесплатно/Цена 169 ₽» либо «Свободный доступ».
local function accessLabelOf(chunk)
    local access_block = chunk:match('Доступ:%s*</span>([%s%S]-)</div>')
    if access_block then return ATUtils.trim(toText(access_block)) end
    if chunk:find("Свободный доступ", 1, true) then return "Свободный доступ" end
    return nil
end

-- дата из data-time внутри подсказки с заданным началом («Обновление »,
-- «Опубликован », «Добавлено в подборку: », «Завершено »).
local function hintTime(chunk, prefix)
    return chunk:match('data%-hint="' .. prefix .. '[^"]*"[^>]-data%-time="([^"]+)"')
end

--[[
Разбирает один фрагмент разметки div.book-row (см. шапку секции).
Возвращает таблицу; все поля кроме id могут отсутствовать:
  { id, order, title, author, author_login, genres, size, sheets,
    access, status, published_time, update_time, finish_time, added_time,
    views, likes, comments, reviews, annotation }
]]
local function parseBookRow(chunk)
    local row = {}
    local title_block = chunk:match('book%-title([%s%S]-)book%-author')
        or chunk:match('book%-title([%s%S]-)book%-genres')
    local source = title_block or chunk
    row.id = source:match('href="/work/(%d+)"')
    local raw_title = source:match("<a[^>]*>([%s%S]-)</a>")
    if raw_title then row.title = ATUtils.trim(toText(raw_title)) end
    -- строка без book-genres/book-author: название — первый непустой якорь
    -- с адресом этой книги (у якоря обложки — только <img>)
    if row.id and (not row.title or row.title == "") then
        for anchor_text in source:gmatch('href="/work/' .. tostring(row.id)
            .. '"[^>]*>([%s%S]-)</a>') do
            local candidate = ATUtils.trim(toText(anchor_text))
            if candidate ~= "" then
                row.title = candidate
                break
            end
        end
    end
    if title_block then
        row.order = parseNumber(title_block:match('label%-row%-index">(%d+)<'))
    end
    local author_block = chunk:match('book%-author([%s%S]-)</div>')
    if author_block then
        row.author_login = author_block:match('href="/u/([%w%.%-_]+)/works')
        local raw_author = author_block:match("<a[^>]*>([^<]-)</a>")
        if raw_author then row.author = ATUtils.trim(toText(raw_author)) end
    end
    local genres_block = chunk:match('<div[^>]*class="book%-genres"[^>]*>([%s%S]-)</div>')
    if genres_block then row.genres = ATUtils.trim(toText(genres_block)) end
    row.size = parseNumber(chunk:match('data%-hint="Размер[^"]*">([^<]+)<'))
    row.sheets = parseDecimal(chunk:match(',%s*([%d%,%.]+)%s*<abbr'))
    row.access = accessLabelOf(chunk)
    row.status = statusLabelOf(chunk)
    row.published_time = hintTime(chunk, "Впервые опубликовано")
        or chunk:match('Впервые опубликовано:%s*</span>.-data%-time="([^"]+)"')
    row.update_time = hintTime(chunk, "Обновление")
    row.finish_time = hintTime(chunk, "Завершено")
    row.added_time = hintTime(chunk, "Добавлено в подборку")
    row.views = hintNumber(chunk, "Просмотры")
    row.likes = hintNumber(chunk, "Понравилось")
    row.comments = hintNumber(chunk, "Комментарии")
    row.reviews = hintNumber(chunk, "Рецензии")
    local annotation = chunk:match('class="annotation"[^>]*>([%s%S]-)</div>')
        or chunk:match('class="annotation rich%-text%-content">([%s%S]-)</div>')
    if annotation then row.annotation = ATUtils.trim(toText(annotation)) end
    if not row.id then return nil end
    return row
end

-- Разбивает html на фрагменты карточек с данным началом разметки
-- (граница — следующая такая же карточка; приём тот же, что в
-- parseLibraryPage для workcard/bookcard).
local function chunkBy(html, marker)
    local chunks = {}
    if type(html) ~= "string" or html == "" then return chunks end
    local pos = 1
    while true do
        local start_pos = html:find(marker, pos)
        if not start_pos then break end
        local next_pos = html:find(marker, start_pos + #marker)
        local chunk_end = next_pos and (next_pos - 1) or #html
        pos = chunk_end + 1
        chunks[#chunks + 1] = html:sub(start_pos, chunk_end)
    end
    return chunks
end

local BOOK_ROW_MARKER = '<div class="book%-row[%s"]'

-- Ссылка на следующую страницу пагинации (общий приём с parseLibraryPage).
local function nextPageOf(html)
    if type(html) ~= "string" then return nil end
    local href = html:match('href="([^"]+)"[^>]-rel="next"')
        or html:match('rel="next".-href="([^"]+)"')
    return href and ATUtils.decodeEntities(href) or nil
end

--[[
Страница книги https://author.today/work/{id} (общедоступна):
  { title, author, author_login, genres, status, finish_time, size, sheets,
    series_id, series_title, series_number, published_time, downloaded,
    views, likes, reviews_count, collections_count, tags = {…},
    annotation, author_notes }
published_time («Впервые опубликовано») и downloaded («Скачали») —
из вкладки «Статистика» страницы; likes/views — из панели книги.
]]
function ATWebParse.parseWorkPage(html)
    local result = { tags = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    result.title = ATUtils.trim(toText(html:match('<h1 class="book%-title"[^>]*>([%s%S]-)</h1>')))
    local header = html:match('book%-meta%-panel([%s%S]-)book%-stats') or html
    result.author_login = header:match('href="/u/([%w%.%-_]+)/works"')
    local raw_author = header:match('book%-authors.-<a[^>]*>([^<]-)</a>')
    if raw_author then result.author = ATUtils.trim(toText(raw_author)) end
    local genres = header:match('<div[^>]*class="book%-genres"[^>]*>([%s%S]-)</div>')
    if genres then result.genres = ATUtils.trim(toText(genres)) end
    result.status = statusLabelOf(header)
    result.finish_time = hintTime(header, "Весь текст опубликован")
    result.size = parseNumber(header:match('data%-hint="Размер[^"]*">([^<]+)<'))
    result.sheets = parseDecimal(header:match(',%s*([%d%,%.]+)%s*<abbr'))
    local series_id, series_title = header:match('Цикл:%s*</span>%s*<a href="/work/series/(%d+)">([^<]+)</a>')
    if series_id then
        result.series_id = tonumber(series_id) or series_id
        result.series_title = ATUtils.trim(toText(series_title))
        result.series_number = parseNumber(header:match('series/%d+">[^<]-</a>.-#(%d+)'))
    end
    result.published_time = html:match('Впервые опубликовано.-data%-time="([^"]+)"')
    result.downloaded = parseNumber(html:match('Скачали%s*</div>.-<div class="col%-2">([^<]-)</div>'))
    result.views = hintNumber(html, "Просмотры")
    result.likes = parseNumber(html:match("likeCount:%s*(%d+)"))
    result.reviews_count = parseNumber(html:match('Рецензии</span>.-</span>%s*(%d+)'))
    result.collections_count = parseNumber(html:match('Подборки</span>.-</span>%s*(%d+)'))
    local tags_block = html:match('<span class="tags">([%s%S]-)</span>')
    if tags_block then
        for raw_tag in tags_block:gmatch("<a[^>]*>([^<]-)</a>") do
            local tag = ATUtils.trim(toText(raw_tag))
            if tag ~= "" then result.tags[#result.tags + 1] = tag end
        end
    end
    local annotation = html:match('id="tab%-annotation".-rich%-content[^>]*>([%s%S]-)</div>')
    if annotation then result.annotation = ATUtils.trim(toText(annotation)) end
    local notes = html:match('Примечания автора:</p>([%s%S]-)</div>')
    if notes then result.author_notes = ATUtils.trim(toText(notes)) end
    -- оглавление (вкладка «Оглавление» страницы книги): запасной источник
    -- списка глав, когда details мобильного API недоступен (cookie-режим)
    local chapters_block = html:match('id="tab%-chapters"([%s%S]-)</ul>')
    if chapters_block then
        result.chapters = {}
        for chapter_id, chapter_title in chapters_block:gmatch(
            'href="/reader/%d+/(%d+)"[^>]*>([%s%S]-)</a>') do
            result.chapters[#result.chapters + 1] = {
                id = chapter_id,
                title = ATUtils.trim(toText(chapter_title)),
            }
        end
    end
    return result
end

--[[
Страница цикла https://author.today/work/series/{id}:
  { title, author_login, status, published_time, updated_time,
    description, works = parseBookRow[] }
Порядок works — порядок цикла на сайте.
]]
function ATWebParse.parseSeriesPage(html)
    local result = { works = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    result.title = ATUtils.trim(toText(html:match('og:title" content="Цикл &#171;(.-)&#187;')
        or html:match('og:title" content="Цикл «(.-)»')))
    local description_block = html:match('collection%-description([%s%S]-)collection%-work%-list')
    if description_block then
        result.author_login = description_block:match('href="/u/([%w%.%-_]+)/series')
        result.status = statusLabelOf(description_block)
        result.published_time = hintTime(description_block, "Опубликован")
        result.updated_time = hintTime(description_block, "Обновление")
        -- описание — содержимое последнего «голого» <div> блока; при любой
        -- смене разметки остаётся запасной вариант og:description
        local description = description_block:match("</div>%s*<div>([%s%S]-)</div>")
        if description then result.description = ATUtils.trim(toText(description)) end
    end
    if not result.description then
        result.description = ATUtils.trim(toText(html:match('og:description" content="(.-)"')))
    end
    for _, chunk in ipairs(chunkBy(html, BOOK_ROW_MARKER)) do
        local row = parseBookRow(chunk)
        if row then result.works[#result.works + 1] = row end
    end
    return result
end

--[[
Страница подборки https://author.today/collection/{id}:
  { title, description, tags = {…}, works = parseBookRow[] (с added_time),
    next_page }
Порядок works — как на странице (сортировка сайта), added_time —
«Добавлено в подборку».
]]
function ATWebParse.parseCollectionPage(html)
    local result = { works = {}, tags = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    result.title = ATUtils.trim(toText(html:match('<h1 class="panel%-header">(.-)</h1>')))
    -- создатель подборки: на странице он только в <title> и meta description —
    -- «… Автор: Имя @login. Опубликовано: …» (разметка сайта одинакова для всех
    -- подборок); нужен для кнопки перехода к автору подборки
    local author_name, author_login = html:match("Автор:%s*(.-)%s*@([%w%.%-_]+)%.%s*Опубликовано")
    if author_login and author_login ~= "" then
        result.author_login = author_login
        result.author_name = ATUtils.trim(toText(author_name))
    end
    local description_block = html:match('collection%-description([%s%S]-)</div>%s*</div>')
    local description = description_block
        and description_block:match('rich%-text%-content">([%s%S]-)</div>')
    if description then result.description = ATUtils.trim(toText(description)) end
    local tags_block = html:match('<span class="collection%-tags">([%s%S]-)</span>')
    if tags_block then
        for raw_tag in tags_block:gmatch("<a[^>]*>([^<]-)</a>") do
            local tag = ATUtils.trim(toText(raw_tag))
            if tag ~= "" then result.tags[#result.tags + 1] = tag end
        end
    end
    for _, chunk in ipairs(chunkBy(html, BOOK_ROW_MARKER)) do
        local row = parseBookRow(chunk)
        if row then result.works[#result.works + 1] = row end
    end
    result.next_page = nextPageOf(html)
    return result
end

--[[
Карточки подборок со страниц /u/{login}/collections и /u/{login}/user-collections:
  { collections = { { id, title, author, works_count } }, next_page }
]]
function ATWebParse.parseCollectionCards(html)
    local result = { collections = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    for _, chunk in ipairs(chunkBy(html, '<div class="collection">')) do
        local id = chunk:match('href="/collection/(%d+)"')
        if id then
            local title = chunk:match('collection%-title.-<a[^>]*>([%s%S]-)</a>')
            local author = chunk:match('author%-fio[^>]*>([^<]-)</a>')
            result.collections[#result.collections + 1] = {
                id = tonumber(id) or id,
                title = ATUtils.trim(toText(title or "")),
                author = ATUtils.trim(toText(author or "")),
                works_count = parseNumber(chunk:match('icon%-book2"></i>%s*([%d%s%c]+)</div>')),
            }
        end
    end
    result.next_page = nextPageOf(html)
    return result
end

--[[
Страница подписок на людей /u/{login}/following:
  { users = { { login, name, rating, subscribers, works_count } }, next_page }
Числа берутся из data-hint подсказок карточки («Динамический рейтинг автора:
93 401, абсолютный: …», «Подписчиков и друзей: 3 294», «Произведений: 10»).
]]
function ATWebParse.parseFollowingPage(html)
    local result = { users = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    for _, chunk in ipairs(chunkBy(html, '<div class="profile%-card"')) do
        local login = chunk:match('href=%s*"?/u/([%w%.%-_]+)')
        if login then
            local name = chunk:match('profile%-name.-<span class="text%-truncate">(.-)</span>')
            local card = {
                login = login,
                name = ATUtils.trim(toText(name or "")),
            }
            for _, hint in ipairs(hintValues(chunk)) do
                local rating = hint:match("^Динамический рейтинг автора:%s*([%d%s%c]+)")
                if rating then card.rating = parseNumber(rating) end
                local subs = hint:match("^Подписчиков и друзей:%s*([%d%s%c]+)")
                if subs then card.subscribers = parseNumber(subs) end
                local works = hint:match("^Произведений:%s*([%d%s%c]+)")
                if works then card.works_count = parseNumber(works) end
            end
            result.users[#result.users + 1] = card
        end
    end
    result.next_page = nextPageOf(html)
    return result
end

--[[
Страница профиля /u/{login}:
  { login, name, status, about, rating, subscribers, friends, works_count }
about — «О себе» (текст без разметки); числа — из подсказок карточки профиля.
]]
function ATWebParse.parseProfilePage(html)
    local result = {}
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    result.login = html:match('og:url" content="https://author%.today/u/([%w%.%-_]+)"')
    local name = html:match('profile%-name with%-status.-<h1>%s*<a[^>]*>([^<]-)</a>')
    result.name = ATUtils.trim(toText(name or ""))
    local status = html:match('profile%-status">.-<span>(.-)</span>')
    if status then result.status = ATUtils.trim(toText(status)) end
    local about = html:match('about%-me.-rich%-content[^>]*>([%s%S]-)</div>')
    if about then result.about = ATUtils.trim(toText(about)) end
    for _, hint in ipairs(hintValues(html)) do
        local rating = hint:match("^Динамический рейтинг автора:%s*([%d%s%c]+)")
        if rating then result.rating = parseNumber(rating) end
        local subs = hint:match("^Подписчиков:%s*([%d%s%c]+)")
        if subs then result.subscribers = parseNumber(subs) end
        local friends = hint:match("^Друзей:%s*([%d%s%c]+)")
        if friends then result.friends = parseNumber(friends) end
        local works = hint:match("^Произведений:%s*([%d%s%c]+)")
        if works then result.works_count = parseNumber(works) end
    end
    return result
end

--[[
Страница произведений автора /u/{login}/works (сортировка и пагинация сайта):
  { works = parseBookRow[], next_page }
]]
function ATWebParse.parseAuthorWorksPage(html)
    local result = { works = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    for _, chunk in ipairs(chunkBy(html, BOOK_ROW_MARKER)) do
        local row = parseBookRow(chunk)
        if row then result.works[#result.works + 1] = row end
    end
    result.next_page = nextPageOf(html)
    return result
end

--[[
Страница циклов автора /u/{login}/series:
  { series = { { id, title, status, description } } }
]]
function ATWebParse.parseAuthorSeriesPage(html)
    local result = { series = {} }
    if type(html) ~= "string" or html == "" or ATWebParse.isChallengePage(html) then
        return result
    end
    for _, chunk in ipairs(chunkBy(html, '<article class="work%-series">')) do
        local id = chunk:match('href="/work/series/(%d+)"')
        if id then
            local title = chunk:match('<h2 class="title">.-<a[^>]*>([^<]-)</a>')
            local status = chunk:match('<span data%-hint="Цикл[^"]*"[^>]*>(.-)</span>')
            local description = chunk:match('class="description">%s*(.-)</div>')
            result.series[#result.series + 1] = {
                id = tonumber(id) or id,
                title = ATUtils.trim(toText(title or "")),
                status = status and ATUtils.trim(toText(status)) or nil,
                description = ATUtils.trim(toText(description or "")),
            }
        end
    end
    return result
end

return ATWebParse
