--[[
ATUtils.lua — чистая логика плагина author_today.koplugin, без зависимостей от KOReader.

Содержит:
  - utf8_decode / utf8_encode  — работа с UTF-8 в Lua 5.1
  - decryptChapterText         — расшифровка текста главы Author.Today (порт decryptText
                                 из AuthorTodayExtractor v1.12.1 by Ox90, MIT)
  - parseReaderIndex           — разбор app.init("readerIndex", {...}) страницы /reader/{id}
  - diffChapters               — список глав для скачивания (инкрементальный/полный режим)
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

remote_chapters — список { {id, title, textLength, isAvailable?, isDraft?}, ... }
cached_ids      — множество уже скачанных id (table: id -> true)
mode            — "incremental" (только новые) | "full" (все доступные заново)

Возвращает список глав для скачивания и суммарное число доступных глав.
]]
function ATUtils.diffChapters(remote_chapters, cached_ids, mode)
    local to_fetch, available_count = {}, 0
    for _, ch in ipairs(remote_chapters or {}) do
        local unavailable = ch.isAvailable == false
        local draft = ch.isDraft == true
        if not unavailable and not draft then
            available_count = available_count + 1
            if mode == "full" or not (cached_ids and cached_ids[tostring(ch.id)]) then
                to_fetch[#to_fetch + 1] = {
                    id = tostring(ch.id),
                    title = ch.title,
                    textLength = ch.textLength,
                }
            end
        end
    end
    return to_fetch, available_count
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

function ATUtils.trim(s)
    return tostring(s or ""):match("^%s*(.-)%s*$")
end

-- Полный путь к главе кеша: {folder}/{workId}/{chapterId}.html
function ATUtils.chapterCachePath(folder, work_id, chapter_id)
    return string.format("%s/%s/%s.html", folder, tostring(work_id), tostring(chapter_id))
end

return ATUtils
