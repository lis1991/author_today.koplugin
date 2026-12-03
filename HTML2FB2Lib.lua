-- HTML2FB2Lib.lua
-- Lua port of HTML2FB2Lib.js v0.12.2 by Ox90.
-- Original work and this port are distributed under the MIT License.
--
-- Изменения в этом порту относительно оригинала (нужны для author_today.koplugin):
--   1. "#text"-элементы стали прозрачными контейнерами: неизвестные HTML-теги
--      (span, div, h2...) выводят своих детей, иначе текст глав терялся бы;
--   2. "image" считается имеющим значение в has_value() — ссылки на картинки
--      в главах больше не отбрасываются;
--   3. добавлена поддержка обложки: Document.new{coverpage=Image}, add_coverpage();
--   4. id картинок присваивается при разборе главы (Parser.image_counter),
--      чтобы ссылка <image l:href> совпадала с id binary.

local HTML2FB2Lib = { VERSION = "0.12.2-lua" }

local function escape(value)
    value = tostring(value or "")
    return value:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
        :gsub("\"", "&quot;"):gsub("'", "&apos;")
end

-- По 3 байта за шаг, 6-битные группы — через предвычисленные 2-символьные пары
-- (интернированные строки, без мусора), буфер сбрасывается чанками по 3 КБ входа,
-- чтобы таблица не росла до размера файла. Старая версия разворачивала каждый байт
-- в 8-символьную двоичную строку и конкатенировала её: ~8x памяти и ~8x медленнее.
local BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local base64_pairs -- [0..4095] -> два символа; заполняется при первом вызове

local function base64(data)
    if not base64_pairs then
        base64_pairs = {}
        for value = 0, 4095 do
            local high = math.floor(value / 64) + 1
            base64_pairs[value] = BASE64_ALPHABET:sub(high, high)
                .. BASE64_ALPHABET:sub(value % 64 + 1, value % 64 + 1)
        end
    end
    local out, buf = {}, {}
    local i, n = 1, #data
    while i <= n do
        local limit = math.min(i + 3 * 1024 - 1, n)
        for k = i, limit, 3 do
            local a, b, c = data:byte(k, k + 2)
            local trip = a * 0x10000 + (b or 0) * 0x100 + (c or 0)
            buf[#buf + 1] = base64_pairs[math.floor(trip / 4096)]
            if c then
                buf[#buf + 1] = base64_pairs[trip % 4096]
            elseif b then
                local third = math.floor(trip / 64) % 64 + 1
                buf[#buf + 1] = BASE64_ALPHABET:sub(third, third)
                buf[#buf + 1] = "="
            else
                buf[#buf + 1] = "=="
            end
        end
        out[#out + 1] = table.concat(buf)
        for j = 1, #buf do buf[j] = nil end
        i = limit + 1
    end
    return table.concat(out)
end

local Element = {}
Element.__index = Element

function Element.new(name, value, attributes)
    return setmetatable({ name = name, value = value, attributes = attributes or {}, children = {} }, Element)
end

function Element:add(child)
    if child then self.children[#self.children + 1] = child end
    return self
end

function Element:has_value()
    -- "image" добавлен: ссылка на картинку не имеет ни значения, ни детей,
    -- но должна попадать в FB2 (иначе картинки глав терялись)
    return self.name == "empty-line" or self.name == "image" or self.value ~= nil or #self.children > 0
end

function Element:xml()
    if self.name == "#text" then
        -- Прозрачный контейнер: неизвестные HTML-теги (span, div, h2...) попадают в
        -- "#text"-элементы, поэтому при наличии детей выводим их содержимое,
        -- иначе весь текст внутри <span> терялся бы.
        if #self.children > 0 then
            local parts = { self.value and escape(self.value) or "" }
            for _, child in ipairs(self.children) do parts[#parts + 1] = child:xml() end
            return table.concat(parts)
        end
        return escape(self.value)
    end
    local attributes = {}
    for key, value in pairs(self.attributes) do
        if value ~= nil and value ~= "" then attributes[#attributes + 1] = " " .. key .. "=\"" .. escape(value) .. "\"" end
    end
    table.sort(attributes)
    -- Накапливаем в таблице, а не «content = content .. child»: на большой книге
    -- цепочка конкатенаций даёт O(n²) копирований и сильный GC-шум.
    local parts = { "<", self.name, table.concat(attributes), ">" }
    if self.value then parts[#parts + 1] = escape(self.value) end
    for _, child in ipairs(self.children) do parts[#parts + 1] = child:xml() end
    if self.name == "empty-line" and #self.children == 0
        and (not self.value or escape(self.value) == "") then
        return "<empty-line/>"
    end
    parts[#parts + 1] = "</"
    parts[#parts + 1] = self.name
    parts[#parts + 1] = ">"
    return table.concat(parts)
end

local function text(value) return Element.new("#text", value) end
local function paragraph(value) return Element.new("p", value) end

local Author = {}
Author.__index = Author
function Author.new(value)
    local parts = {}
    for part in tostring(value or ""):gmatch("%S+") do parts[#parts + 1] = part end
    local self = setmetatable({}, Author)
    if #parts == 1 then self.nickname = parts[1]
    elseif #parts == 2 then self.first_name, self.last_name = parts[1], parts[2]
    elseif #parts > 2 then self.first_name, self.last_name = parts[1], parts[#parts]; self.middle_name = table.concat(parts, " ", 2, #parts - 1) end
    return self
end
function Author:xml(tag)
    local node = Element.new(tag or "author")
    for _, item in ipairs({ { "first-name", self.first_name }, { "middle-name", self.middle_name }, { "last-name", self.last_name }, { "nickname", self.nickname }, { "home-page", self.home_page } }) do
        if item[2] then node:add(Element.new(item[1], item[2])) end
    end
    return node
end
function Author:display_name()
    return self.nickname or table.concat({ self.first_name or "", self.middle_name or "", self.last_name or "" }, " "):gsub("%s+$", "")
end

local Image = {}
Image.__index = Image
function Image.new(data, mime_type)
    return setmetatable({ data = data, mime_type = mime_type, id = nil }, Image)
end
function Image:suffix()
    return ({ ["image/png"] = ".png", ["image/jpeg"] = ".jpg", ["image/gif"] = ".gif", ["image/webp"] = ".webp", ["image/bmp"] = ".bmp" })[self.mime_type] or ""
end
function Image:xml()
    return Element.new("image", nil, { ["l:href"] = "#" .. self.id })
end
function Image:binary_xml()
    return Element.new("binary", base64(self.data), { id = self.id, ["content-type"] = self.mime_type })
end

local Note = {}
Note.__index = Note
function Note.new(value, title)
    return setmetatable({ value = value or "", title = title, id = nil }, Note)
end
function Note:link_xml()
    return Element.new("a", "[" .. tostring(self.title) .. "]", { ["l:href"] = "#" .. self.id, type = "note" })
end
function Note:section_xml()
    local section = Element.new("section", nil, { id = self.id })
    local title = Element.new("title"):add(paragraph(self.title))
    return section:add(title):add(paragraph(self.value))
end

local Chapter = {}
Chapter.__index = Chapter
function Chapter.new(title)
    return setmetatable({ title = title, children = {} }, Chapter)
end
function Chapter:add(element) if element and element:has_value() then self.children[#self.children + 1] = element end return self end
function Chapter:xml()
    local section = Element.new("section")
    if self.title and self.title ~= "" then section:add(Element.new("title"):add(paragraph(self.title))) end
    for _, child in ipairs(self.children) do
        if child.name == "p" or child.name == "subtitle" or child.name == "image" or child.name == "empty-line" or child.name == "cite" then section:add(child)
        else section:add(paragraph():add(child)) end
    end
    return section
end

local Document = {}
Document.__index = Document
function Document.new(options)
    options = options or {}
    local self = setmetatable({}, Document)
    self.title = options.title or ""
    self.authors, self.genres, self.keywords, self.chapters, self.notes, self.binaries = {}, options.genres or {}, options.keywords or {}, {}, {}, {}
    self.annotation, self.date, self.sequence = options.annotation, options.date, options.sequence
    self.coverpage = options.coverpage
    self.source_url, self.program_name, self.language = options.source_url, options.program_name, options.language or "ru"
    self.history, self.id_prefix = options.history or {}, options.id_prefix or "h2f2l_"
    for _, author in ipairs(options.authors or {}) do self:add_author(author) end
    if self.coverpage then self:add_coverpage(self.coverpage) end
    return self
end
function Document:add_author(author) self.authors[#self.authors + 1] = getmetatable(author) == Author and author or Author.new(author); return self end
function Document:add_coverpage(image)
    if image then
        self.coverpage = image
        -- не дублировать binary, если обложка уже добавлена
        for _, existing in ipairs(self.binaries) do
            if existing == image then return self end
        end
        self.binaries[#self.binaries + 1] = image
    end
    return self
end
function Document:add_chapter(chapter) self.chapters[#self.chapters + 1] = chapter; return self end
function Document:add_note(note) self.notes[#self.notes + 1] = note; return note end
function Document:add_image(image) self.binaries[#self.binaries + 1] = image; return image end
function Document:_mark_ids()
    if self.coverpage and not self.coverpage.id then self.coverpage.id = "cover" .. self.coverpage:suffix() end
    for index, note in ipairs(self.notes) do note.id = note.id or "note" .. index; note.title = note.title or tostring(index) end
    -- id картинок уже присвоены при разборе (см. Parser:from_html); здесь — только fallback
    local image_index = 0
    for _, image in ipairs(self.binaries) do
        if image ~= self.coverpage then
            image_index = image_index + 1
            image.id = image.id or ("image" .. image_index .. image:suffix())
        end
    end
end
function Document:_book_id()
    local hash, source = 0, self.source_url or self.title
    for index = 1, #source do hash = (hash * 31 + source:byte(index)) % 2147483647 end
    return self.id_prefix .. tostring(hash)
end
function Document:to_string()
    self:_mark_ids()
    local title_info = Element.new("title-info")
    if #self.genres == 0 then title_info:add(Element.new("genre", "network_literature")) else for _, genre in ipairs(self.genres) do title_info:add(Element.new("genre", genre)) end end
    if #self.authors == 0 then title_info:add(Author.new("Неизвестный автор"):xml()) else for _, author in ipairs(self.authors) do title_info:add(author:xml()) end end
    title_info:add(Element.new("book-title", self.title))
    if self.annotation then title_info:add(self.annotation) end
    if #self.keywords > 0 then title_info:add(Element.new("keywords", table.concat(self.keywords, ", "))) end
    if self.date then title_info:add(Element.new("date", self.date, { value = self.date })) end
    if self.coverpage then title_info:add(Element.new("coverpage"):add(self.coverpage:xml())) end
    if self.sequence then title_info:add(Element.new("sequence", nil, { name = self.sequence.name, number = self.sequence.number })) end
    title_info:add(Element.new("lang", self.language))
    local document_info = Element.new("document-info"):add(Author.new("Ox90"):xml())
    if self.program_name then document_info:add(Element.new("program-used", self.program_name)) end
    if self.source_url then document_info:add(Element.new("src-url", self.source_url)) end
    document_info:add(Element.new("id", self:_book_id())):add(Element.new("version", "1.0"))
    local description = Element.new("description"):add(title_info):add(document_info)
    local body = Element.new("body")
    if self.title ~= "" then body:add(Element.new("title"):add(paragraph(self.title))) end
    for _, chapter in ipairs(self.chapters) do body:add(chapter:xml()) end
    local root = Element.new("FictionBook", nil, { xmlns = "http://www.gribuser.ru/xml/fictionbook/2.0", ["xmlns:l"] = "http://www.w3.org/1999/xlink" }):add(description):add(body)
    if #self.notes > 0 then local notes = Element.new("body", nil, { name = "notes" }):add(Element.new("title"):add(paragraph("Примечания"))); for _, note in ipairs(self.notes) do notes:add(note:section_xml()) end; root:add(notes) end
    for _, image in ipairs(self.binaries) do root:add(image:binary_xml()) end
    return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" .. root:xml()
end

local Parser = {}
Parser.__index = Parser
function Parser.new(document) return setmetatable({ document = document, image_counter = 0 }, Parser) end
function Parser:from_html(node)
    if type(node) == "string" then return text(node) end
    local name = tostring(node.name or node.tagName or node.tag or ""):upper()
    local attributes = node.attributes or node.attr or {}
    local children = node.childNodes or node.children or node.nodes or node.child or {}
    local map = { P = "p", LI = "p", SUBTITLE = "subtitle", BLOCKQUOTE = "cite", U = "emphasis", EM = "emphasis", EMPHASIS = "emphasis", I = "emphasis", S = "strikethrough", DEL = "strikethrough", STRIKE = "strikethrough", STRONG = "strong", B = "strong", SUB = "sub", SUP = "sup" }
    if name == "SCRIPT" or name == "STYLE" then return nil end
    if name == "BR" then return Element.new("empty-line") end
    if name == "HR" then return paragraph("---") end
    -- id присваивается сразу: ссылка <image l:href> строится в момент разбора главы,
    -- до вызова Document:to_string()/_mark_ids()
    if name == "IMG" then
        local image = Image.new(attributes.data or "", attributes["data-mime"] or attributes.type or "image/jpeg")
        self.image_counter = self.image_counter + 1
        image.id = "image" .. tostring(self.image_counter) .. image:suffix()
        self.document:add_image(image)
        return image:xml()
    end
    local element = Element.new(map[name] or (name == "A" and "a") or "#text", nil, name == "A" and { ["l:href"] = attributes.href or attributes["l:href"] or "" } or {})
    if element.name == "#text" and node.text then element.value = node.text end
    for _, child in ipairs(children) do local converted = self:from_html(child); if converted then element:add(converted) end end
    return element
end
function Parser:chapter(title, root)
    local chapter = Chapter.new(title)
    local nodes = root.childNodes or root.children or root.nodes or root.child or { root }
    for _, node in ipairs(nodes) do local element = self:from_html(node); if element then chapter:add(element) end end
    self.document:add_chapter(chapter)
    return chapter
end

HTML2FB2Lib.Element = Element
HTML2FB2Lib.Author = Author
HTML2FB2Lib.Image = Image
HTML2FB2Lib.Note = Note
HTML2FB2Lib.Chapter = Chapter
HTML2FB2Lib.Document = Document
HTML2FB2Lib.Parser = Parser
HTML2FB2Lib.base64 = base64
return HTML2FB2Lib
