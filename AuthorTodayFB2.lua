--[[
AuthorTodayFB2.lua — сборка FB2-файла книги Author.Today для плагина author_today.koplugin.

Принимает метаданные книги (из /v1/work/{id}/details или parseReaderIndex) и список
глав с HTML-содержимым (из кеша или прямо из fetchChapter), скачивает картинки через
колбэк fetch_image и возвращает строку FB2 (порт логики AuthorTodayExtractor by Ox90).
]]

local HTML2FB2Lib = require("HTML2FB2Lib")
local ATHTMLParser = require("ATHTMLParser")
local ATUtils = require("ATUtils")

local AuthorTodayFB2 = { PROGRAM = "author_today.koplugin" }

-- Проверяет, стоит ли HTML-узел изображения скачивать (отбрасывает заглушки и data:URI)
local function isDownloadableImage(node)
    local src = node.attributes and node.attributes.src or nil
    if not src or src == "" then return nil end
    if src:match("^data:") then return nil end
    return src
end

-- Приводит HTML-узлы главы к виду, пригодному для FB2:
-- при add_images == false изображения удаляются, при true — заменяются бинарными данными.
function AuthorTodayFB2:processImages(nodes, add_images, fetch_image, counters)
    return ATHTMLParser.walkImages(nodes, function(node)
        local src = isDownloadableImage(node)
        if not src or not add_images then return false end
        local ok, image = pcall(fetch_image, src)
        if ok and image and image.ok then
            counters.images = counters.images + 1
            node.attributes.data = image.data
            node.attributes["data-mime"] = image.mime or "image/jpeg"
            node.attributes.src = nil
            return true
        end
        -- картинка недоступна: удаляем, чтобы не ломать FB2 пустым binary
        return false
    end)
end

-- Строит FB2-элемент аннотации из HTML-строки.
function AuthorTodayFB2:buildAnnotation(html)
    if not html or html == "" then return nil end
    local nodes = ATHTMLParser.parse(html)
    if #nodes == 0 then return nil end
    local annotation = HTML2FB2Lib.Element.new("annotation")
    -- заглушка документа: аннотация без бинарных картинок
    local parser = HTML2FB2Lib.Parser.new({
        add_image = function() end,
        image_counter = 0,
    })
    for _, node in ipairs(nodes) do
        if type(node) == "table" then
            local converted = parser:from_html(node)
            if converted then
                if converted.name == "p" then
                    annotation:add(converted)
                else
                    annotation:add(HTML2FB2Lib.Element.new("p"):add(converted))
                end
            end
        else
            annotation:add(HTML2FB2Lib.Element.new("p", tostring(node)))
        end
    end
    if #annotation.children == 0 then return nil end
    return annotation
end

--[[
Собирает FB2.

Параметры:
  work = { id, title, author, co_author, series_title, series_order, work_form,
           tags = {...}, annotation_html, cover = { data, mime } | nil }
  chapters = { { id, title, html }, ... } — главы в правильном порядке
  opts = { add_cover = bool, add_images = bool, fetch_image = func(url) -> {ok,data,mime} }

Возвращает строку FB2.
]]
function AuthorTodayFB2:build(work, chapters, opts)
    opts = opts or {}
    local add_cover = opts.add_cover ~= false and work.cover ~= nil
    local add_images = opts.add_images == true

    -- ВАЖНО: точечный вызов — Document:new() передавал бы класс как options
    local document = HTML2FB2Lib.Document.new({
        title = work.title or "Без названия",
        authors = {},
        genres = {},
        keywords = work.tags or {},
        source_url = string.format("https://author.today/work/%s", tostring(work.id or "")),
        program_name = self.PROGRAM,
        language = "ru",
        sequence = work.series_title and {
            name = work.series_title,
            number = work.series_order and tostring(work.series_order + 1) or nil,
        } or nil,
    })
    if work.author and work.author ~= "" then document:add_author(work.author) end
    if work.co_author and work.co_author ~= "" then document:add_author(work.co_author) end

    local annotation = self:buildAnnotation(work.annotation_html)
    if annotation then document.annotation = annotation end

    if add_cover and work.cover and work.cover.data then
        document:add_coverpage(HTML2FB2Lib.Image.new(work.cover.data, work.cover.mime or "image/jpeg"))
    end

    local counters = { images = 0 }
    local parser = HTML2FB2Lib.Parser.new(document)
    local single_story = work.work_form and work.work_form:lower() == "story" and #chapters == 1

    for _, chapter in ipairs(chapters) do
        local nodes = ATHTMLParser.parse(chapter.html or "")
        nodes = self:processImages(nodes, add_images, opts.fetch_image or function() return { ok = false } end, counters)
        -- Parser:chapter принимает корень с полем childNodes
        local title = chapter.title
        if single_story then title = "" end
        parser:chapter(title, { childNodes = nodes })
    end

    return document:to_string()
end

-- Имя файла книги: "Автор - Название (at{id}).fb2"
function AuthorTodayFB2:fileName(work)
    local parts = {}
    if work.author and work.author ~= "" then parts[#parts + 1] = work.author end
    if work.title and work.title ~= "" then parts[#parts + 1] = work.title end
    local name = table.concat(parts, " - ")
    if work.id then name = name .. " (at" .. tostring(work.id) .. ")" end
    return ATUtils.safeFilename(name) .. ".fb2"
end

return AuthorTodayFB2
