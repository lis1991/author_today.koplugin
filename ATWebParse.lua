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

return ATWebParse
