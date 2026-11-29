--[[
ATUtils.lua — чистая логика плагина author_today.koplugin, без зависимостей от KOReader.

Содержит:
  - utf8_decode / utf8_encode / lower — работа с UTF-8 и кириллицей в Lua 5.1
  - decryptChapterText         — расшифровка текста главы Author.Today (порт decryptText
                                 из AuthorTodayExtractor v1.12.1 by Ox90, MIT)
  - parseReaderIndex           — разбор app.init("readerIndex", {...}) страницы /reader/{id}
  - diffChapters               — список глав для скачивания (новые/изменённые,
                                 сверка по дате изменения и meta.json)
  - crc32                      — zlib-crc32 для meta.json кеша глав
  - sortWorks / workMatchesQuery — сортировки (6 режимов) и единый поиск библиотеки
  - safeFilename               — безопасное имя файла
  - json                       — минимальный JSON-кодек (см. ATJson.lua)

Расшифровка: сервер отдаёт текст главы посимвольно (по UTF-16 единицам)
зашифрованным XOR'ом ключом reverse(reader-secret) .. "@_@" .. userId.
В Lua строки байтовые, поэтому единицы UTF-16 восстанавливаются из UTF-8,
XOR применяется к каждой единице, затем пары суррогатов собираются обратно.
]]

local ATJson = require("ATJson")

local ATUtils = { VERSION = "1.0.0", json = ATJson }

---------------------------------------------------------------
-- UTF-8
---------------------------------------------------------------

-- Декодирует UTF-8 строку в список кодовых точек (Lua 5.1-совместимо).
function ATUtils.utf8_decode(str)
    local points = {}
    local i, n = 1, #str
    while i <= n do
        local byte = str:byte(i)
        local cp, size
        if byte < 0x80 then
            cp, size = byte, 1
        elseif byte < 0xC0 then
            -- повреждённая последовательность: продолжение без начала
            cp, size = 0xFFFD, 1
        elseif byte < 0xE0 then
            cp, size = byte % 0x20, 2
        elseif byte < 0xF0 then
            cp, size = byte % 0x10, 3
        elseif byte < 0xF8 then
            cp, size = byte % 0x08, 4
        else
            cp, size = 0xFFFD, 1
        end
        local ok = i + size - 1 <= n
        if ok and size > 1 then
            for j = 1, size - 1 do
                local cont = str:byte(i + j)
                if not cont or cont < 0x80 or cont > 0xBF then ok = false break end
                cp = cp * 0x40 + (cont - 0x80)
            end
        end
        if ok then
            points[#points + 1] = cp
        else
            points[#points + 1] = 0xFFFD
            size = 1
        end
        i = i + size
    end
    return points
end

-- Кодирует одну кодовую точку в UTF-8 (nil для недопустимых значений).
function ATUtils.utf8_char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    elseif cp <= 0x10FFFF then
        return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return nil
end

-- Кодирует список кодовых точек в UTF-8 строку.
function ATUtils.utf8_encode(points)
    local parts = {}
    for _, cp in ipairs(points) do
        parts[#parts + 1] = ATUtils.utf8_char(cp) or "\xEF\xBF\xBD"
    end
    return table.concat(parts)
end

---------------------------------------------------------------
-- Расшифровка текста главы
---------------------------------------------------------------

local function xor_values(a, b)
    -- побитовый XOR без зависимости от LuaJIT bit (значения <= 0x10FFFF)
    local result, bitval = 0, 1
    while a > 0 and b > 0 do
        if a % 2 ~= b % 2 then result = result + bitval end
        a = math.floor(a / 2)
        b = math.floor(b / 2)
        bitval = bitval * 2
    end
    if a > 0 then result = result + a * bitval end
    if b > 0 then result = result + b * bitval end
    return result
end

--[[
Расшифровывает текст главы.

decryptText из AuthorTodayExtractor (JS):
    ss = secret.reverse() + "@_@" + userId
    result[pos] = fromCharCode(text.charCodeAt(pos) ^ ss.charCodeAt(pos % ss.length))

Аргумент text — UTF-8 строка, полученная после JSON-декодирования ответа
/reader/{workId}/chapter?id=...  (поле data.text).
]]
function ATUtils.decryptChapterText(text, secret, userId)
    if type(text) ~= "string" or text == "" then return "" end
    local key = tostring(secret or ""):reverse() .. "@_@" .. tostring(userId or "")
    if #key == 0 then error("decryptChapterText: пустой ключ расшифровки") end

    local units = ATUtils.utf8_decode(text)
    local klen = #key
    local key_bytes = {}
    for i = 1, klen do key_bytes[i] = key:byte(i) end

    local out = {}
    local i = 1
    while i <= #units do
        local unit = xor_values(units[i], key_bytes[(i - 1) % klen + 1])
        -- собрать пару суррогатов (эмодзи и редкие символы, U+10000+)
        if unit >= 0xD800 and unit <= 0xDBFF and i < #units then
            local low = xor_values(units[i + 1], key_bytes[i % klen + 1])
            if low >= 0xDC00 and low <= 0xDFFF then
                out[#out + 1] = 0x10000 + (unit - 0xD800) * 0x400 + (low - 0xDC00)
                i = i + 2
            else
                out[#out + 1] = 0xFFFD
                i = i + 1
            end
        elseif unit >= 0xD800 and unit <= 0xDFFF then
            out[#out + 1] = 0xFFFD
            i = i + 1
        else
            out[#out + 1] = unit
            i = i + 1
        end
    end
    return ATUtils.utf8_encode(out)
end

---------------------------------------------------------------
-- Разбор страницы /reader/{workId} (app.init("readerIndex", {...}))
---------------------------------------------------------------

-- Читает строку в кавычках, начиная с позиции кавычки; возвращает содержимое и позицию закрывающей.
local function readQuoted(s, start_pos, quote)
    local out = {}
    local i = start_pos + 1
    while i <= #s do
        local c = s:sub(i, i)
        if c == "\\" then
            out[#out + 1] = c .. s:sub(i + 1, i + 1)
            i = i + 2
        elseif c == quote then
            return table.concat(out), i
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return nil
end

-- Ищет значение ключа в JS-объекте (userId: 42737, workTitle: "…", workForm: "Novel").
-- Учитывает границу слова и обе формы кавычек; возвращает строку, число, true/false или nil.
local function extractJSField(source, field)
    local search_from = 1
    while true do
        local s, e = source:find(field .. "%s*:%s*", search_from)
        if not s then return nil end
        local before = s > 1 and source:sub(s - 1, s - 1) or ""
        if not before:match("[%w_]") then
            local rest = source:sub(e + 1)
            local first = rest:sub(1, 1)
            if first == '"' then
                local value = readQuoted(rest, 1, '"')
                if value then return ATUtils.decodeJSString(value) end
            elseif first == "'" then
                local value = rest:match("^'([^']*)'")
                if value then return value end
            else
                local number = rest:match("^(%-?%d+%.?%d*)")
                if number then return tonumber(number) end
                if rest:sub(1, 4) == "true" then return true end
                if rest:sub(1, 5) == "false" then return false end
            end
        end
        search_from = e + 1
    end
end

-- Декодирует JS/JSON строку без внешних кавычек (\uXXXX, \n, \" и т.п.).
function ATUtils.decodeJSString(s)
    local result = s:gsub("\\u(%x%x%x%x)", function(hex)
        return ATUtils.utf8_char(tonumber(hex, 16)) or ""
    end)
    local map = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", ['"'] = '"', ["'"] = "'", ["\\"] = "\\" }
    result = result:gsub("\\(.)", function(c) return map[c] or c end)
    return result
end

-- Находит сбалансированный массив [...] начиная с позиции открывающей скобки.
local function extractBalancedArray(source, open_pos)
    local depth = 0
    local in_string = false
    local quote, i = nil, open_pos
    local n = #source
    while i <= n do
        local c = source:sub(i, i)
        if in_string then
            if c == "\\" then
                i = i + 1
            elseif c == quote then
                in_string = false
            end
        else
            if c == '"' or c == "'" then
                in_string = true
                quote = c
            elseif c == "[" then
                depth = depth + 1
            elseif c == "]" then
                depth = depth - 1
                if depth == 0 then return source:sub(open_pos, i) end
            end
        end
        i = i + 1
    end
    return nil
end

--[[
Разбирает HTML страницы /reader/{workId}.

Возвращает таблицу:
    { userId, workId, workTitle, workForm, authorName, chapters = { {id, title, textLength}, ... } }
Любое поле может быть nil, если не найдено.
]]
function ATUtils.parseReaderIndex(html)
    if type(html) ~= "string" then return nil end
    local result = {}
    result.userId = extractJSField(html, "userId")
    result.workId = extractJSField(html, "workId")
    result.workForm = extractJSField(html, "workForm")

    local title = extractJSField(html, "workTitle")
    if title then result.workTitle = title end
    local author = html:match("authorName%s*:%s*'([^']*)'")
    if not author then author = extractJSField(html, "authorName") end
    if author then result.authorName = author end

    local pos = html:find("%f[%w_]chapters%s*:%s*%[")
    if pos then
        local open = html:find("[", pos, true)
        local array = extractBalancedArray(html, open)
        if array then
            local ok, decoded = pcall(ATJson.decode, array)
            if ok and type(decoded) == "table" then
                result.chapters = {}
                for _, ch in ipairs(decoded) do
                    if ch and ch.id then
                        result.chapters[#result.chapters + 1] = {
                            id = tostring(ch.id),
                            title = ch.title,
                            textLength = ch.textLength,
                        }
                    end
                end
            end
        end
    end
    return result
end

---------------------------------------------------------------
-- Diff глав
---------------------------------------------------------------

--[[
Считает, какие главы нужно скачать.

remote_chapters — список { {id, title, textLength, isAvailable?, isDraft?,
                            lastModificationTime?}, ... }
cached_ids      — множество уже скачанных id (table: id -> true)
mode            — "incremental" (только новые/изменённые) | "full" (все заново)
cached_meta     — метаданные кеша: { [id] = { update_time?, text_length? } }
                  (см. AuthorTodayStorage:loadWorkMeta). Глава перекачивается,
                  если она не в кеше, либо если у неё изменилась дата изменения
                  на сайте (lastModificationTime) или длина текста.

Возвращает список глав для скачивания и суммарное число доступных глав.
]]
function ATUtils.diffChapters(remote_chapters, cached_ids, mode, cached_meta)
    local to_fetch, available_count = {}, 0
    for _, ch in ipairs(remote_chapters or {}) do
        local unavailable = ch.isAvailable == false
        local draft = ch.isDraft == true
        if not unavailable and not draft then
            available_count = available_count + 1
            local id = tostring(ch.id)
            local needs_refetch = false
            if mode == "full" then
                needs_refetch = true
            elseif not (cached_ids and cached_ids[id]) then
                needs_refetch = true
            else
                local meta = cached_meta and cached_meta[id] or nil
                if meta then
                    -- глава уже в кеше: проверяем, не изменилась ли она на сайте
                    if meta.update_time and ch.lastModificationTime
                        and tostring(meta.update_time) ~= tostring(ch.lastModificationTime) then
                        needs_refetch = true
                    elseif meta.text_length and ch.textLength
                        and tonumber(meta.text_length) ~= tonumber(ch.textLength) then
                        needs_refetch = true
                    end
                end
                -- без метаданных (старый кеш без meta.json) считаем главу неизменной:
                -- недостающее доберётся миграцией или полной перекачкой
            end
            if needs_refetch then
                to_fetch[#to_fetch + 1] = {
                    id = id,
                    title = ch.title,
                    textLength = ch.textLength,
                    lastModificationTime = ch.lastModificationTime,
                }
            end
        end
    end
    return to_fetch, available_count
end

---------------------------------------------------------------
-- CRC32 (для meta.json кеша глав)
---------------------------------------------------------------

-- Стандартный zlib-crc32 (полином 0xEDB88320). Эталон: crc32("123456789") == 0xCBF43926.
-- Без битовых операторов (Lua 5.1-совместимо, как xor_values выше).
local crc32_table = nil
local function buildCrc32Table()
    local table_ = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c % 2 == 1 then
                c = xor_values(math.floor(c / 2), 0xEDB88320)
            else
                c = math.floor(c / 2)
            end
        end
        table_[i] = c
    end
    return table_
end

-- data — байтовая строка; возвращает число 0…4294967295.
function ATUtils.crc32(data)
    if not crc32_table then crc32_table = buildCrc32Table() end
    local crc = 0xFFFFFFFF
    for i = 1, #data do
        local index = xor_values(crc % 256, data:byte(i))
        crc = xor_values(math.floor(crc / 256), crc32_table[index])
    end
    return xor_values(crc, 0xFFFFFFFF)
end

---------------------------------------------------------------
-- Сортировка и поиск по библиотеке
---------------------------------------------------------------

--[[
Стабильная сортировка списка работ по ключу sort_key:
  "last_read" — по последним прочитанным (lastReadTime);
  "updated"   — по дате обновления автором (lastUpdateTime);
  "added"     — по дате добавления в библиотеку (addedToLibraryTime);
  "title"     — по названию;
  "author"    — по автору (затем названию);
  "series"    — по циклу (seriesTitle, затем порядку и названию).

Работы без значения даты/поля ставятся в конец в исходном порядке.
Даты приходят строками ISO — лексикографический порядок совпадает
с хронологическим; по датам сортировка убывающая (свежее сверху, как
на сайте), по текстовым полям — возрастающая. Исходный список не меняется.
]]
function ATUtils.sortWorks(works, sort_key)
    local shown = {}
    for _, work in ipairs(works) do shown[#shown + 1] = work end

    -- дата-сортировка убывающая; без даты — в конец; равные — исходный порядок
    local function cmp_dates_desc(a, b, keys)
        local va, vb = nil, nil
        for _, key in ipairs(keys) do
            va = va or a[key]
            vb = vb or b[key]
        end
        if va and vb and va ~= vb then return va > vb end
        if va and not vb then return true end   -- у b нет даты: b в конец
        if not va and vb then return false end
        return nil                              -- равенство/оба nil: исходный порядок
    end

    local function cmp_text(a, b, keys)
        local va, vb = "", ""
        for _, key in ipairs(keys) do
            va = va .. tostring(a[key] or "")
            vb = vb .. tostring(b[key] or "")
        end
        return ATUtils.lower(va) < ATUtils.lower(vb)
    end

    if sort_key == "last_read" or sort_key == "updated" or sort_key == "added" then
        local keys = sort_key == "last_read" and { "lastReadTime" }
            or sort_key == "updated" and { "lastUpdateTime", "lastModificationTime" }
            or { "addedToLibraryTime" }
        local order = {}
        for i, work in ipairs(shown) do order[work] = i end
        table.sort(shown, function(a, b)
            local result = cmp_dates_desc(a, b, keys)
            if result ~= nil then return result end
            -- равные даты/обе nil — сохраняем исходный порядок
            return order[a] < order[b]
        end)
    elseif sort_key == "series" then
        local order = {}
        for i, work in ipairs(shown) do order[work] = i end
        table.sort(shown, function(a, b)
            local sa, sb = tostring(a.seriesTitle or ""), tostring(b.seriesTitle or "")
            if sa == "" and sb ~= "" then return false end  -- без цикла — в конец
            if sb == "" and sa ~= "" then return true end
            if sa ~= sb then return ATUtils.lower(sa) < ATUtils.lower(sb) end
            local na, nb = tonumber(a.seriesOrder) or 0, tonumber(b.seriesOrder) or 0
            if na ~= nb then return na < nb end
            return order[a] < order[b]
        end)
    elseif sort_key == "title" then
        table.sort(shown, function(a, b) return cmp_text(a, b, { "title" }) end)
    else -- "author" и значение по умолчанию
        table.sort(shown, function(a, b)
            local fa, fb = ATUtils.lower(a.authorFIO or ""), ATUtils.lower(b.authorFIO or "")
            if fa ~= fb then return fa < fb end
            return ATUtils.lower(a.title or "") < ATUtils.lower(b.title or "")
        end)
    end
    return shown
end

--[[
Единый поиск: истинно, если запрос (уже в нижнем регистре) встречается в
названии, имени автора/соавтора или названии цикла.
]]
function ATUtils.workMatchesQuery(work, query_lower)
    if not query_lower or query_lower == "" then return true end
    -- поля перебираем по именам: конструктор {work.title, …} при nil-названии
    -- оставляет дыру в начале массива, и ipairs не видит остальные поля
    for _, key in ipairs({ "title", "authorFIO", "coAuthorFIO", "author", "seriesTitle" }) do
        local value = work[key]
        if value and ATUtils.lower(tostring(value)):find(query_lower, 1, true) then
            return true
        end
    end
    return false
end

---------------------------------------------------------------
-- Прочее
---------------------------------------------------------------

function ATUtils.safeFilename(name, max_len)
    local result = tostring(name or ""):gsub('[<>:"/\\|%?%*%c]', "_")
    result = result:gsub("%s+", " "):gsub("^%.+", ""):gsub("[%.%s]+$", "")
    if #result > (max_len or 120) then result = result:sub(1, max_len or 120) end
    if result == "" then result = "book" end
    return result
end

--[[
Нижний регистр с поддержкой кириллицы: встроенный string.lower в Lua
трогает только ASCII, а поиск и сортировка по книгам в основном по-русски.
Обрабатываются латиница, А-Я (U+0410…U+042F) и Ё→ё.
]]
function ATUtils.lower(str)
    local points = ATUtils.utf8_decode(tostring(str or ""))
    for i, cp in ipairs(points) do
        if (cp >= 0x41 and cp <= 0x5A) or (cp >= 0x410 and cp <= 0x42F) then
            points[i] = cp + 0x20
        elseif cp == 0x401 then
            points[i] = 0x451
        end
    end
    return ATUtils.utf8_encode(points)
end

function ATUtils.trim(s)
    return tostring(s or ""):match("^%s*(.-)%s*$")
end

-- Полный путь к главе кеша: {folder}/{workId}/{chapterId}.html
function ATUtils.chapterCachePath(folder, work_id, chapter_id)
    return string.format("%s/%s/%s.html", folder, tostring(work_id), tostring(chapter_id))
end

return ATUtils
