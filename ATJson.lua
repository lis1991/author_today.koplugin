--[[
ATJson.lua — минимальный JSON-кодек для плагина author_today.koplugin.

Заменяет вендоренный dkjson: плагину нужны только decode/encode без lpeg.
Совместим с Lua 5.1–5.4 и LuaJIT. Интерфейс повторяет dkjson:

    ATJson.decode(str)        -> значение | nil, err
    ATJson.encode(value)      -> строка

Особенности:
  - decode: \uXXXX с парами суррогатов, все стандартные escape-последовательности,
    числа, true/false/null, вложенные массивы и объекты;
  - encode: escape управляющих символов и кавычек, таблицы-массивы и таблицы-объекты,
    nil-поля объектов пропускаются.

Конвенция внутреннего decodeValue: успех -> (значение, позиция последнего символа),
ошибка -> (nil). JSON null кодируется как (nil, позиция) — значение nil при
известной позиции считается валидным null.
]]

local ATJson = { VERSION = "1.0.0" }

local escapes = {
    ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
    b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
}

local function utf8_encode(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    elseif code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return string.char(0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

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
                out[#out + 1] = utf8_encode(code)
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
function ATJson.decode(text)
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
function ATJson.encode(value)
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
            for i = 1, #value do parts[i] = ATJson.encode(value[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local parts = {}
        for key, item in pairs(value) do
            if item ~= nil then
                parts[#parts + 1] = encodeString(tostring(key)) .. ":" .. ATJson.encode(item)
            end
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

return ATJson
