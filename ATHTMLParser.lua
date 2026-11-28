--[[
ATHTMLParser.lua — лёгкий парсер HTML-фрагментов для плагина author_today.koplugin.

Преобразует HTML (например, расшифрованный текст главы Author.Today или аннотацию)
в дерево Lua-таблиц, совместимое с HTML2FB2Lib.Parser:

    { name = "P", attributes = { href = "..." }, childNodes = { "текст", { name = ... } } }

Текстовые узлы передаются как обычные Lua-строки (HTML2FB2Lib их принимает напрямую).

Возможности:
  - незакрытые/пересекающиеся теги, void-элементы (br, hr, img), самозакрытие <tag/>;
  - комментарии и <!DOCTYPE> отбрасываются;
  - содержимое script/style/head/svg и т.п. отбрасывается;
  - HTML-сущности (именованные и числовые) декодируются;
  - пробельные текстовые узлы между блоками игнорируются.

Чистая логика без зависимостей от KOReader.
]]

local ATHTMLParser = { VERSION = "1.0.0" }

local VOID_ELEMENTS = {
    area = true, base = true, br = true, col = true, embed = true, hr = true,
    img = true, input = true, link = true, meta = true, param = true,
    source = true, track = true, wbr = true,
}

local SKIP_CONTENT = {
    script = true, style = true, head = true, title = true, iframe = true,
    noscript = true, svg = true,
}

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

local function utf8_char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    elseif cp <= 0x10FFFF then
        return string.char(0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return "\xEF\xBF\xBD"
end

local function decode_entity(name)
    if not name or name == "" then return "" end
    local named = NAMED_ENTITIES[name:lower()]
    if named then return named end
    local hex = name:match("^#[xX]([%x]+)$")
    if hex then return utf8_char(tonumber(hex, 16) or 0xFFFD) end
    local dec = name:match("^#(%d+)$")
    if dec then return utf8_char(tonumber(dec) or 0xFFFD) end
    return "&" .. name .. ";" -- неизвестная сущность — вернуть как есть
end

function ATHTMLParser.decodeEntities(text)
    if not text or not text:find("&", 1, true) then return text or "" end
    return (text:gsub("&([%a#][^%s<>]*%p?)", function(raw)
        local name = raw:match("^(.-);") or raw
        return decode_entity(name)
    end))
end

local function clean_text(text)
    return (text:gsub("[\r\n\t]+", " "))
end

-- Разбирает строку атрибутов 'a="1" b=2 c' в таблицу (ключи в нижнем регистре).
local function parseAttributes(raw)
    local attributes = {}
    local pos = 1
    while pos <= #raw do
        local s, e, name = raw:find("([%w%-_:]+)", pos)
        if not name then break end
        pos = e + 1
        local value = ""
        local rest = raw:sub(pos)
        local eq = rest:match("^%s*=%s*")
        if eq then
            pos = pos + #eq
            local q = raw:sub(pos, pos)
            if q == '"' or q == "'" then
                local close = raw:find(q, pos + 1, true)
                if close then
                    value = raw:sub(pos + 1, close - 1)
                    pos = close + 1
                else
                    value = raw:sub(pos + 1)
                    pos = #raw + 1
                end
            else
                value = raw:match("^([^%s]+)", pos)
                local len = value and #value or 0
                pos = pos + len
            end
        end
        attributes[name:lower()] = ATHTMLParser.decodeEntities(value)
    end
    return attributes
end

--[[
Разбирает HTML-фрагмент. Возвращает список узлов верхнего уровня:
    { "текст", { name = "P", attributes = {...}, childNodes = {...} }, ... }
]]
function ATHTMLParser.parse(html)
    local root = { name = "#fragment", attributes = {}, childNodes = {} }
    local stack = { root }

    local function current() return stack[#stack] end

    local function append_text(text)
        if not text or text == "" then return end
        text = clean_text(text)
        if text:match("^%s+$") then return end
        current().childNodes[#current().childNodes + 1] = ATHTMLParser.decodeEntities(text)
    end

    local i, n = 1, #html
    while i <= n do
        local lt = html:find("<", i, true)
        if not lt then
            append_text(html:sub(i))
            break
        end
        if lt > i then
            append_text(html:sub(i, lt - 1))
        end

        local next_char = html:sub(lt + 1, lt + 1)

        if next_char == "!" then
            local comment_end = html:find("%-%->", lt, true)
            if html:sub(lt + 2, lt + 3) == "--" and comment_end then
                i = comment_end + 3
            else
                local close = html:find(">", lt, true)
                i = close and (close + 1) or (n + 1)
            end
        elseif next_char == "?" then
            local close = html:find("?>", lt, true)
            i = close and (close + 2) or (n + 1)
        elseif next_char ~= "/" and next_char == "" then
            append_text("<")
            i = lt + 1
        else
            local close = html:find(">", lt, true)
            if not close then
                append_text(html:sub(lt))
                break
            end
            local raw = html:sub(lt + 1, close - 1)
            i = close + 1

            if raw:sub(1, 1) == "/" then
                -- закрывающий тег: снимаем элементы до совпадения
                local name = raw:sub(2):match("^%s*([%w%-_:]+)")
                if name then
                    local lower = name:lower()
                    for s = #stack, 2, -1 do
                        if stack[s].name:lower() == lower then
                            for j = #stack, s, -1 do stack[j] = nil end
                            break
                        end
                    end
                end
            else
                local selfclosing = raw:sub(-1) == "/"
                if selfclosing then raw = raw:sub(1, -2) end
                local name = raw:match("^%s*([%w%-_:]+)")
                if not name then
                    -- некорректный тег — трактуем как текст
                    append_text("<" .. raw .. ">")
                else
                    local lower = name:lower()
                    if SKIP_CONTENT[lower] then
                        local end_pos = html:find("</%s*" .. lower, i)
                        if end_pos then
                            local gt = html:find(">", end_pos, true)
                            i = gt and (gt + 1) or (n + 1)
                        else
                            i = n + 1
                        end
                    else
                        local node = {
                            name = name:upper(),
                            attributes = parseAttributes(raw:sub(#name + 1)),
                            childNodes = {},
                        }
                        current().childNodes[#current().childNodes + 1] = node
                        if not VOID_ELEMENTS[lower] and not selfclosing then
                            stack[#stack + 1] = node
                        end
                    end
                end
            end
        end
    end

    return root.childNodes
end

--[[
Рекурсивно обходит дерево и для каждого узла IMG вызывает cb(img_node).
Колбэк может модифицировать узел; вернуть false — удалить IMG из дерева.
Возвращает новый список узлов.
]]
function ATHTMLParser.walkImages(nodes, cb)
    local result = {}
    for _, node in ipairs(nodes) do
        if type(node) == "table" then
            if node.name == "IMG" then
                if cb(node) ~= false then result[#result + 1] = node end
            else
                node.childNodes = ATHTMLParser.walkImages(node.childNodes or {}, cb)
                result[#result + 1] = node
            end
        else
            result[#result + 1] = node
        end
    end
    return result
end

return ATHTMLParser
