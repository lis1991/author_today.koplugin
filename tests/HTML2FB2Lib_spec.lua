local HTML2FB2Lib = require("HTML2FB2Lib")

local function contains(value, fragment)
    assert(value:find(fragment, 1, true), "не найдено: " .. fragment)
end

local document = HTML2FB2Lib.Document.new({
    title = "Тестовая книга",
    authors = { "Иван Автор" },
    source_url = "https://author.today/work/1",
    sequence = { name = "Тестовая серия", number = 1 },
})

local chapter = HTML2FB2Lib.Chapter.new("Глава 1")
chapter:add(HTML2FB2Lib.Element.new("p", "Текст & <разметка>"))
document:add_chapter(chapter)

local xml = document:to_string()
contains(xml, "<FictionBook")
contains(xml, "<book-title>Тестовая книга</book-title>")
contains(xml, "<sequence name=\"Тестовая серия\" number=\"1\">")
contains(xml, "Текст &amp; &lt;разметка&gt;")
contains(xml, "<section>")
