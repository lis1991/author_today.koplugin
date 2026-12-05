--[[
ATUtils.lua — чистая логика плагина author_today.koplugin (без обязательных
зависимостей от KOReader; необязательные модули подключаются через pcall).

Содержит:
  - utf8_decode / utf8_char / utf8_encode — работа с UTF-8 в Lua 5.1
  - logger                    — общий KOReader-логгер или заглушка
  - json                      — минимальный JSON-кодек (decode/encode,
                                интерфейс dkjson; раньше отдельный ATJson.lua)
  - decodeEntities            — декодирование HTML-сущностей (именованных
                                и числовых)
  - decryptChapterText        — расшифровка текста главы Author.Today (порт
                                decryptText из AuthorTodayExtractor v1.12.1
                                by Ox90, MIT)
  - parseReaderIndex          — разбор app.init("readerIndex", {...}) страницы
                                /reader/{id}
  - extractJSField            — значение ключа в JS-объекте страницы
                                (используется и ATWebParse для userId/activeTab)
  - diffChapters              — список глав для скачивания (новые/изменённые,
                                сверка по дате изменения и meta.json)
  - crc32                     — zlib-crc32 для meta.json кеша глав
  - sortWorks / workMatchesQuery — сортировки (6 режимов, направление
                                asc/desc) и единый поиск
  - chapterForProgress        — глава по позиции чтения (доля 0..1) для
                                отправки статуса на сервер
  - progressForChapter        — обратное: доля книги (0..1) по позиции сервера
                                (id главы + %) для принятия позиции с сервера
  - safeFilename / lower / trim / chapterCachePath — мелкие помощники

Расшифровка: сервер отдаёт текст главы посимвольно (по UTF-16 единицам)
зашифрованным XOR'ом ключом reverse(reader-secret) .. "@_@" .. userId.
В Lua строки байтовые, поэтому единицы UTF-16 восстанавливаются из UTF-8,
XOR применяется к каждой единице, затем пары суррогатов собираются обратно.
]]

local ATUtils = { VERSION = "1.0.0" }

---------------------------------------------------------------
-- Необязательные KOReader-модули (вне KOReader — заглушки)
---------------------------------------------------------------

local logger_ok, logger = pcall(require, "logger")
ATUtils.logger = logger_ok and logger
    or { dbg = function() end, err = function() end }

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
-- JSON-кодек (раньше отдельный модуль ATJson.lua)
---------------------------------------------------------------

--[[
Минимальный JSON-кодек: заменяет вендоренный dkjson (lpeg не нужен).
Совместим с Lua 5.1–5.4 и LuaJIT. Интерфейс:

    ATUtils.json.decode(str)   -> значение | nil, err
    ATUtils.json.encode(value) -> строка

Особенности:
  - decode: \uXXXX с парами суррогатов, все стандартные escape-последовательности,
    числа, true/false/null, вложенные массивы и объекты;
  - encode: escape управляющих символов и кавычек, таблицы-массивы и таблицы-объекты,
    nil-поля объектов пропускаются.

Конвенция внутреннего decodeValue: успех -> (значение, позиция последнего символа),
ошибка -> (nil). JSON null кодируется как (nil, позиция) — значение nil при
известной позиции считается валидным null.
]]

local json = {}

local escapes = {
    ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
    b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
}

-- Декодирует строку в кавычках; pos указывает на открывающую кавычку.
-- Возвращает строку и позицию закрывающей кавычки или nil при ошибке.
local function decodeString(text, pos)
    local out = {}
    local i = pos + 1
    local len = #text
    while i <= len do
        local c = text:sub(i, i)
        if c == '"' then
            return table.concat(out), i
        elseif c == "\\" then
            local e = text:sub(i + 1, i + 1)
            local mapped = escapes[e]
            if mapped then
                out[#out + 1] = mapped
                i = i + 2
            elseif e == "u" then
                local code = tonumber(text:sub(i + 2, i + 5), 16)
                if not code then return nil end
                i = i + 6
                -- пара суррогатов -> одна кодовая точка
                if code >= 0xD800 and code <= 0xDBFF and text:sub(i, i + 1) == "\\u" then
                    local low = tonumber(text:sub(i + 2, i + 5), 16)
                    if low and low >= 0xDC00 and low <= 0xDFFF then
                        code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
                        i = i + 6
                    end
                end
                out[#out + 1] = ATUtils.utf8_char(code) or "\xEF\xBF\xBD"
            else
                return nil
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return nil -- строка не закрыта
end

local function skipWhitespace(text, pos)
    local _, last = text:find("^[ \t\r\n]*", pos)
    return (last or pos - 1) + 1
end

-- Декодирует число начиная с pos; возвращает число и позицию последнего символа.
local function decodeNumber(text, pos)
    local _, last, number = text:find("^(-?%d+%.?%d*[eE]?[+-]?%d*)", pos)
    if not number or number == "" then return nil end
    local value = tonumber(number)
    if not value then return nil end
    return value, last
end

local decodeValue -- forward declaration

decodeValue = function(text, pos)
    pos = skipWhitespace(text, pos)
    local c = text:sub(pos, pos)
    if c == "{" then
        local object = {}
        pos = skipWhitespace(text, pos + 1)
        if text:sub(pos, pos) == "}" then return object, pos end
        while true do
            pos = skipWhitespace(text, pos)
            if text:sub(pos, pos) ~= '"' then return nil end
            local key, key_end = decodeString(text, pos)
            if not key then return nil end
            pos = skipWhitespace(text, key_end + 1)
            if text:sub(pos, pos) ~= ":" then return nil end
            local value, value_end = decodeValue(text, pos + 1)
            if not value_end then return nil end
            object[key] = value
            pos = skipWhitespace(text, value_end + 1)
            local sep = text:sub(pos, pos)
            if sep == "}" then return object, pos end
            if sep ~= "," then return nil end
            pos = pos + 1
        end
    elseif c == "[" then
        local array = {}
        pos = skipWhitespace(text, pos + 1)
        if text:sub(pos, pos) == "]" then return array, pos end
        while true do
            local value, value_end = decodeValue(text, pos)
            if not value_end then return nil end
            array[#array + 1] = value
            pos = skipWhitespace(text, value_end + 1)
            local sep = text:sub(pos, pos)
            if sep == "]" then return array, pos end
            if sep ~= "," then return nil end
            pos = pos + 1
        end
    elseif c == '"' then
        return decodeString(text, pos)
    elseif text:sub(pos, pos + 3) == "true" then
        return true, pos + 3
    elseif text:sub(pos, pos + 4) == "false" then
        return false, pos + 4
    elseif text:sub(pos, pos + 3) == "null" then
        return nil, pos + 3
    else
        return decodeNumber(text, pos)
    end
end

--[[ Декодирует JSON-строку. Возвращает значение или nil + текст ошибки.
Топ-уровневый JSON null возвращается как nil без ошибки. ]]
function json.decode(text)
    if type(text) ~= "string" then return nil, "input is not a string" end
    local value, last = decodeValue(text, 1)
    if not last then return nil, "invalid json" end
    local after = skipWhitespace(text, last + 1)
    if after <= #text then return nil, "trailing data at position " .. after end
    return value
end

-- Escape строки для encode.
local function encodeString(value)
    local out = value:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' end
        if c == "\\" then return "\\\\" end
        if c == "\b" then return "\\b" end
        if c == "\f" then return "\\f" end
        if c == "\n" then return "\\n" end
        if c == "\r" then return "\\r" end
        if c == "\t" then return "\\t" end
        return string.format("\\u%04x", string.byte(c))
    end)
    return '"' .. out .. '"'
end

--[[ Кодирует значение в JSON-строку. ]]
function json.encode(value)
    local vtype = type(value)
    if value == nil then return "null" end
    if vtype == "boolean" then return tostring(value) end
    if vtype == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return "null" end
        if value == math.floor(value) and math.abs(value) < 2 ^ 53 then
            return string.format("%d", value)
        end
        return tostring(value)
    end
    if vtype == "string" then return encodeString(value) end
    if vtype == "table" then
        local is_array = #value > 0
        if is_array then
            local parts = {}
            for i = 1, #value do parts[i] = json.encode(value[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local parts = {}
        for key, item in pairs(value) do
            if item ~= nil then
                parts[#parts + 1] = encodeString(tostring(key)) .. ":" .. json.encode(item)
            end
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

ATUtils.json = json

---------------------------------------------------------------
-- HTML-сущности
---------------------------------------------------------------

local NAMED_ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    nbsp = "\xC2\xA0", ndash = "\xE2\x80\x93", mdash = "\xE2\x80\x94",
    hellip = "\xE2\x80\xA6", laquo = "\xC2\xAB", raquo = "\xC2\xBB",
    ldquo = "\xE2\x80\x9C", rdquo = "\xE2\x80\x9D", lsquo = "\xE2\x80\x98",
    rsquo = "\xE2\x80\x99", times = "\xC3\x97", middot = "\xC2\xB7",
    bull = "\xE2\x80\xA2", copy = "\xC2\xA9", reg = "\xC2\xAE",
    trade = "\xE2\x84\xA2", shy = "\xC2\xAD", zwnj = "",
    deg = "\xC2\xB0", plusmn = "\xC2\xB1", frac12 = "\xC2\xBD",
    frac14 = "\xC2\xBC", sup2 = "\xC2\xB2", sup3 = "\xC2\xB3",
    micro = "\xC2\xB5", sect = "\xC2\xA7", para = "\xC2\xB6",
}

local function decode_entity(name)
    if not name or name == "" then return "" end
    local named = NAMED_ENTITIES[name:lower()]
    if named then return named end
    local hex = name:match("^#[xX]([%x]+)$")
    if hex then return ATUtils.utf8_char(tonumber(hex, 16) or 0xFFFD) or "\xEF\xBF\xBD" end
    local dec = name:match("^#(%d+)$")
    if dec then return ATUtils.utf8_char(tonumber(dec) or 0xFFFD) or "\xEF\xBF\xBD" end
    return "&" .. name .. ";" -- неизвестная сущность — вернуть как есть
end

--[[ Декодирует HTML-сущности в тексте: именованные (&amp; &nbsp; …) и
числовые (&#171; &#x3C;). Распознаются только сущности с замыкающим «;» —
это безопасно для URL в атрибутах (&height=200 не трогается). Текст без «&»
возвращается как есть, неизвестные сущности не изменяются. ]]
function ATUtils.decodeEntities(text)
    if not text or not text:find("&", 1, true) then return text or "" end
    return (text:gsub("&([%a%d#][%w#]*;)", function(raw)
        return decode_entity(raw:match("^(.-);"))
    end))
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

Сервер кодирует каждую UTF-16 единицу отдельным \uXXXX (стиль .NET
JavaScriptSerializer — см. fixture chapter_encrypted.json). JSON-декодер
при этом собирает \uD83D\uDE00 в одну кодовую точку, хотя для зашифрованного
текста это две РАЗНЫЕ единицы с двумя байтами ключа: без обратного
разворачивания ключ «съезжает» и портит всю главу после первого эмодзи
(«Привет 😀 мир» → «Привет 𧹑 Ѫѥь»). Поэтому кодовые точки > 0xFFFF перед
XOR снова раскладываются в пару суррогатов — как в исходной строке JS.
]]
function ATUtils.decryptChapterText(text, secret, userId)
    if type(text) ~= "string" or text == "" then return "" end
    local key = tostring(secret or ""):reverse() .. "@_@" .. tostring(userId or "")
    if #key == 0 then error("decryptChapterText: пустой ключ расшифровки") end

    local units = {}
    for _, cp in ipairs(ATUtils.utf8_decode(text)) do
        if cp >= 0x10000 then
            local value = cp - 0x10000
            units[#units + 1] = 0xD800 + math.floor(value / 0x400)
            units[#units + 1] = 0xDC00 + value % 0x400
        else
            units[#units + 1] = cp
        end
    end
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
-- Ключ может быть «голым» (JS: userId: 42737) или в кавычках (JSON:
-- "userId":42737) — страницы сайта используют обе формы. Учитывает границу
-- слова и обе формы кавычек; возвращает строку, число, true/false или nil.
-- Публичная: единственный разбор JS-полей страниц сайта (используется и ATWebParse).
function ATUtils.extractJSField(source, field)
    local pattern = '["\']?' .. field .. '["\']?%s*:%s*'
    local search_from = 1
    while true do
        local s, e = source:find(pattern, search_from)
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
                if value then
                    -- та же расшифровка эскейпов, что у двойных кавычек:
                    -- authorName на /reader/{id} приходит в одинарных кавычках
                    -- с апострофами имени как \u0027 («Котобус»)
                    return ATUtils.decodeJSString(value)
                end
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

-- локальный алиас для parseReaderIndex (ниже): короткое имя без таблицы
local extractJSField = ATUtils.extractJSField

-- Декодирует JS/JSON строку без внешних кавычек (\uXXXX, \n, \" и т.п.).
function ATUtils.decodeJSString(s)
    -- сначала пары суррогатов: \uD83D\uDE00 -> один эмодзи в названии книги
    -- на странице /reader/{id}; по одному они дали бы два суррогата (CESU-8,
    -- невалидный UTF-8) и «битое» имя файла
    local result = s:gsub("\\u(%x%x%x%x)\\u(%x%x%x%x)", function(high, low)
        local hi, lo = tonumber(high, 16), tonumber(low, 16)
        if hi >= 0xD800 and hi <= 0xDBFF and lo >= 0xDC00 and lo <= 0xDFFF then
            return ATUtils.utf8_char(0x10000 + (hi - 0xD800) * 0x400 + (lo - 0xDC00)) or ""
        end
        return ATUtils.utf8_char(hi) .. "\\u" .. low
    end)
    result = result:gsub("\\u(%x%x%x%x)", function(hex)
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
    if author then
        -- имя автора приходит в одинарных кавычках с заэкранированными
        -- апострофами (\u0027): без расшифровки в имени файла книги остаются
        -- «странные наборы символов» вида «Александр \u0027\u0027Котобус\u0027\u0027 Горбов»
        author = ATUtils.decodeJSString(author)
    else
        author = extractJSField(html, "authorName")
    end
    if author then result.authorName = author end

    local pos = html:find("%f[%w_]chapters%s*:%s*%[")
    if pos then
        local open = html:find("[", pos, true)
        local array = extractBalancedArray(html, open)
        if array then
            local ok, decoded = pcall(json.decode, array)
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
Стабильная сортировка списка работ по ключу sort_key и направлению sort_dir:
  "last_read" — по последним прочитанным (lastReadTime);
  "updated"   — по дате обновления автором (lastUpdateTime);
  "added"     — по дате добавления в библиотеку (addedToLibraryTime);
  "title"     — по названию;
  "author"    — по автору (затем названию);
  "series"    — по циклу (seriesTitle, затем порядку и названию).

Направление: "desc" — по убыванию, "asc" — по возрастанию, nil — по умолчанию
(даты — по убыванию: свежее сверху, как на сайте; текстовые поля — по
возрастанию: А→Я). Работы без значения даты/поля ставятся в конец в исходном
порядке при обоих направлениях; порядок книг внутри цикла не переворачивается.
Исходный список не меняется.
]]
function ATUtils.sortWorks(works, sort_key, sort_dir)
    local shown = {}
    for _, work in ipairs(works) do shown[#shown + 1] = work end

    -- исходный порядок: используется для стабильности равных элементов
    local order = {}
    for i, work in ipairs(shown) do order[work] = i end

    local dates_desc = sort_dir ~= "asc"   -- даты: по умолчанию убывание
    local texts_desc = sort_dir == "desc"  -- тексты: убывание только явно

    -- дата-сортировка; без даты — в конец при любом направлении.
    -- Даты сравниваются числами (parseIsoDate): строковое сравнение ошибается
    -- на дробных секундах разной длины («.01Z» vs «.523Z»).
    local function cmp_dates(a, b, keys)
        local va, vb = nil, nil
        for _, key in ipairs(keys) do
            va = va or a[key]
            vb = vb or b[key]
        end
        local na, nb = ATUtils.parseIsoDate(va), ATUtils.parseIsoDate(vb)
        if na and nb and na ~= nb then
            if dates_desc then return na > nb else return na < nb end
        end
        if na and not nb then return true end   -- у b нет даты: b в конец
        if not na and nb then return false end
        return nil                              -- равенство/оба nil: исходный порядок
    end

    if sort_key == "last_read" or sort_key == "updated" or sort_key == "added" then
        local keys = sort_key == "last_read" and { "lastReadTime" }
            or sort_key == "updated" and { "lastUpdateTime", "lastModificationTime" }
            or { "addedToLibraryTime" }
        table.sort(shown, function(a, b)
            local result = cmp_dates(a, b, keys)
            if result ~= nil then return result end
            -- равные даты/обе nil — сохраняем исходный порядок
            return order[a] < order[b]
        end)
    elseif sort_key == "series" then
        table.sort(shown, function(a, b)
            local sa, sb = tostring(a.seriesTitle or ""), tostring(b.seriesTitle or "")
            if sa == "" and sb ~= "" then return false end  -- без цикла — в конец
            if sb == "" and sa ~= "" then return true end
            if sa ~= sb then
                local la, lb = ATUtils.lower(sa), ATUtils.lower(sb)
                if texts_desc then return la > lb else return la < lb end
            end
            local na, nb = tonumber(a.seriesOrder) or 0, tonumber(b.seriesOrder) or 0
            if na ~= nb then return na < nb end  -- порядок книг внутри цикла сохраняется
            return order[a] < order[b]
        end)
    elseif sort_key == "title" then
        table.sort(shown, function(a, b)
            local va, vb = ATUtils.lower(tostring(a.title or "")), ATUtils.lower(tostring(b.title or ""))
            if texts_desc then return va > vb else return va < vb end
        end)
    else -- "author" и значение по умолчанию
        table.sort(shown, function(a, b)
            local fa, fb = ATUtils.lower(a.authorFIO or ""), ATUtils.lower(b.authorFIO or "")
            if fa ~= fb then
                if texts_desc then return fa > fb else return fa < fb end
            end
            local ta, tb = ATUtils.lower(a.title or ""), ATUtils.lower(b.title or "")
            if texts_desc then return ta > tb else return ta < tb end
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
-- Позиция чтения → глава (для отправки прогресса на сервер)
---------------------------------------------------------------

--[[
Находит главу, в которой находится позиция percent (доля 0..1), по длинам
глав textLength — та же величина, из которой сервер считает WorkProgress
(sum(прочитанных частей) / sum(всех частей)). Черновики и недоступные главы
не учитываются. Возвращает индекс главы в списке и прогресс внутри главы
в % (0..100); nil, если позицию определить нельзя (нет глав или все длины 0).
]]
function ATUtils.chapterForProgress(chapters, percent)
    percent = tonumber(percent)
    if type(chapters) ~= "table" or #chapters == 0 or not percent or percent < 0 then return nil end
    local lengths, total = {}, 0
    for index, chapter in ipairs(chapters) do
        local length = 0
        if type(chapter) == "table" and not (chapter.isDraft == true or chapter.isAvailable == false) then
            length = tonumber(chapter.textLength) or 0
        end
        lengths[index] = length
        total = total + length
    end
    if total <= 0 then return nil end
    local target = math.min(percent, 1) * total
    local before = 0
    for index, length in ipairs(lengths) do
        if length > 0 then
            if target < before + length then
                return index, (target - before) / length * 100
            end
            before = before + length
        end
    end
    -- позиция в самом конце (percent >= 1): последняя глава с текстом
    for index = #lengths, 1, -1 do
        if lengths[index] > 0 then return index, 100 end
    end
    return nil
end

--[[
Обратная задача: позиция на сервере (id главы + проценты внутри главы, как в
user-library-diff / reading-progress) → доля книги 0..1. Знаменатель тот же,
что и у сервера (сумма textLength всех не-черновых глав), поэтому значение
совпадает с WorkProgress и пригодно для percent_finished в KOReader.
Возвращает nil, если главы нет в списке, она черновик/недоступна или все длины 0.
]]
function ATUtils.progressForChapter(chapters, chapter_id, chapter_percent)
    chapter_id = tonumber(chapter_id)
    if type(chapters) ~= "table" or #chapters == 0 or not chapter_id then return nil end
    local lengths, total, target_index = {}, 0, nil
    for index, chapter in ipairs(chapters) do
        local length = 0
        if type(chapter) == "table" and not (chapter.isDraft == true or chapter.isAvailable == false) then
            length = tonumber(chapter.textLength) or 0
        end
        lengths[index] = length
        total = total + length
        if type(chapter) == "table" and tonumber(chapter.id) == chapter_id then
            target_index = index
        end
    end
    if total <= 0 or not target_index or lengths[target_index] <= 0 then return nil end
    local before = 0
    for index = 1, target_index - 1 do before = before + lengths[index] end
    local percent = tonumber(chapter_percent) or 0
    percent = math.min(math.max(percent, 0), 100)
    return (before + lengths[target_index] * percent / 100) / total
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

--[[
Разбирает ISO-дату сервера («2026-11-28T19:08:35.01Z» — дробная часть
бывает разной длины) в число секунд. Часовой пояс у всех дат сервера один
(UTC), поэтому для сортировки достаточно согласованного сравнения чисел:
строковое сравнение ошибается на дробях разной длины внутри одной секунды.
Возвращает nil для пустых/нечитаемых значений.

Суффикс часового пояса учитывается: «Z» (+дробные секунды) и «±HH:MM» дают
НАСТОЯЩЕЕ мгновение (истинный epoch) — иначе сравнение «серверное время против
os.time()» сдвигалось на offset часового пояса устройства: прочитанное на сайте
всегда выглядело «свежее» локального чтения (или наоборот, в зависимости от
знака offset). Даты без суффикса остаются «локальными» (как раньше); их
сравнение между собой от этого не меняется.
]]
function ATUtils.parseIsoDate(value)
    if type(value) ~= "string" then return nil end
    local y, m, d, H, M, S, tail = value:match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
    if not y then
        -- дата без времени («2024-01-01») — полночь
        y, m, d, tail = value:match("^(%d%d%d%d)-(%d%d)-(%d%d)(.*)$")
        if not y then return nil end
        H, M, S = "00", "00", "00"
    end
    -- убрать дробные секунды, определить суффикс пояса
    tail = (tail or ""):gsub("^%.%d+", "")
    local suffix_offset = 0
    local has_suffix = false
    if tail == "Z" or tail == "z" then
        has_suffix = true
    else
        local sign, oh, om = tail:match("^([%+%-])(%d%d):?(%d%d)")
        if sign then
            has_suffix = true
            suffix_offset = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "-" and -1 or 1)
        end
    end
    local epoch = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d),
        hour = tonumber(H), min = tonumber(M), sec = tonumber(S), isdst = false })
    if not has_suffix then return epoch end
    -- os.time() прочёл компоненты как ЛОКАЛЬНОЕ время; на самом деле это UTC
    -- (или локальное время пояса ±HH:MM). Истинный epoch = прочитанное минус
    -- смещение устройства (и минус смещение суффикса).
    local now = os.time()
    local utc_offset = os.time(os.date("!*t", now)) - now
    return epoch - utc_offset - suffix_offset
end

--[[
Слияние библиотеки с инкрементальным ответом /user-library-diff:
  cache_works   — прежний список книг (library_cache.works);
  updated_works — updatedWorksInLibrary: обновлённые и новые книги;
  deleted_ids   — deletedWorkIds: id книг, убранных из библиотеки.
Возвращает новый список (обновлённые — на своих местах, новые — в конец)
и число новых книг.
]]
function ATUtils.mergeLibraryDiff(cache_works, updated_works, deleted_ids)
    local deleted = {}
    for _, id in ipairs(deleted_ids or {}) do deleted[tostring(id)] = true end
    local kept = {}
    for _, work in ipairs(cache_works or {}) do
        if type(work) == "table" and work.id ~= nil and not deleted[tostring(work.id)] then
            kept[#kept + 1] = work
        end
    end
    local by_id = {}
    for index, work in ipairs(kept) do by_id[tostring(work.id)] = index end
    local fresh = 0
    for _, work in ipairs(updated_works or {}) do
        if type(work) == "table" and work.id ~= nil then
            local key = tostring(work.id)
            if by_id[key] then
                kept[by_id[key]] = work
            else
                by_id[key] = #kept + 1
                kept[#kept + 1] = work
                fresh = fresh + 1
            end
        end
    end
    return kept, fresh
end

function ATUtils.trim(s)
    return tostring(s or ""):match("^%s*(.-)%s*$")
end

-- Полный путь к главе кеша: {folder}/{workId}/{chapterId}.html.cache
-- Расширение именно .html.cache (а не .html): системные сканеры книг
-- (PocketBook) считали служебные html-файлы кеша «новыми книгами».
function ATUtils.chapterCachePath(folder, work_id, chapter_id)
    return string.format("%s/%s/%s.html.cache", folder, tostring(work_id), tostring(chapter_id))
end

--[[
Похож ли загруженный файл на FB2 (XML с корневым элементом FictionBook), а не
на html-страницу ошибки/защиты. Используется при скачивании готовой книги
с /v1/work/{id}/download: сервер может ответить страницей отказа — тогда
плагин собирает файл из глав сам.
]]
function ATUtils.looksLikeFb2(data)
    if type(data) ~= "string" or #data < 16 then return false end
    local head = data:sub(1, 400)
    return head:find("<%?xml", 1, true) ~= nil
        or head:find("<FictionBook", 1, true) ~= nil
end

return ATUtils
