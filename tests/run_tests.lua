--[[
run_tests.lua — простой тестовый раннер плагина author_today.koplugin (без зависимостей).

Запуск из корня репозитория (или из tests/):
    lua tests/run_tests.lua
    luajit tests/run_tests.lua

Тесты чистой логики выполняются на реальных данных:
  - расшифровка главы против эталона, снятого с author.today (tests/fixtures);
  - разбор страницы /reader/{id} (app.init readerIndex);
  - парсер HTML и сборка FB2 (сохранение текста внутри <span>, обложка, картинки);
  - инкрементальный diff глав (включая сверку по дате изменения и crc32);
  - crc32, сортировки и поиск библиотеки, конвертация URL картинок;
  - cookie-файл (Netscape/JSON) и карточки страницы библиотеки;
  - meta.json кеша глав и миграция старого кеша (Storage);
  - меню плагина (main.lua на заглушках KOReader): построение всех меню,
    структура библиотеки «меню → Открыть список → чистый список», поведение
    закрытия окон (выбор пункта НЕ закрывает плагин — регрессия багов).

Вне KOReader (тесты) Storage работает на заглушке LuaSettings и TMPDIR.
]]

local function setup_package_path()
    local here = arg and arg[0] or "tests/run_tests.lua"
    local root = here:match("^(.*)tests[/\\]run_tests%.lua$") or ""
    if root == "" then root = "./" end
    package.path = root .. "?.lua;" .. root .. "tests/?.lua;" .. package.path
end

setup_package_path()

-- Заглушка LuaSettings: вне KOReader хранит настройки в памяти.
package.preload["luasettings"] = function()
    local LuaSettings = {}
    local last = nil
    function LuaSettings:open(path)
        if not last then
            local data = {}
            last = {
                readSetting = function(_, key) return data[key] end,
                saveSetting = function(_, key, value) data[key] = value end,
                flush = function() end,
            }
        end
        return last
    end
    return LuaSettings
end

-- Заглушка libkoreader-lfs: через shell (io.popen в тестовом Lua недоступен).
-- Повторяет контракт lfs: dir возвращает итератор, attributes(path, "mode").
package.preload["libs/libkoreader-lfs"] = function()
    local function esc(path)
        return tostring(path):gsub("'", "'\\''")
    end

    -- выполняет команду и возвращает строки stdout (через временный файл)
    local function shell_lines(cmd)
        local marker = os.tmpname()
        os.execute(cmd .. " > '" .. esc(marker) .. "' 2>/dev/null")
        local lines = {}
        local file = io.open(marker, "r")
        if file then
            for line in file:lines() do
                lines[#lines + 1] = line
            end
            file:close()
        end
        os.remove(marker)
        return lines
    end

    local lfs = {}
    function lfs.attributes(path, kind)
        local lines = shell_lines("if [ -d '" .. esc(path) .. "' ]; then echo directory;"
            .. " elif [ -f '" .. esc(path) .. "' ]; then echo file; fi")
        if kind == "mode" then
            return lines[1] ~= "" and lines[1] or nil
        end
        return nil
    end
    function lfs.dir(path)
        local entries = shell_lines("ls -1A '" .. esc(path) .. "'")
        local index = 0
        return function()
            index = index + 1
            return entries[index]
        end
    end
    function lfs.mkdir(path)
        os.execute("mkdir '" .. esc(path) .. "' 2>/dev/null")
        return true
    end
    function lfs.rmdir(path)
        os.execute("rmdir '" .. esc(path) .. "' 2>/dev/null")
        return true
    end
    return lfs
end

local ATUtils = require("ATUtils")
local ATHTMLParser = require("ATHTMLParser")
local ATWebParse = require("ATWebParse")
local ATImageConv = require("ATImageConv")
local HTML2FB2Lib = require("HTML2FB2Lib")
local Storage = require("AuthorTodayStorage")
local FB2Builder = require("AuthorTodayFB2")

local passed, failed = 0, 0
local function check(name, condition, extra)
    if condition then
        passed = passed + 1
        print("  PASS  " .. name)
    else
        failed = failed + 1
        print("  FAIL  " .. name .. (extra and ("  (" .. tostring(extra) .. ")") or ""))
    end
end

local function readFile(path)
    local file = io.open(path, "rb")
    if not file then error("cannot read fixture: " .. path) end
    local data = file:read("*a")
    file:close()
    return data
end

local function group(name)
    print("\n== " .. name .. " ==")
end

-- ------------------------------------------------------------------

group("UTF-8 decode/encode")

local roundtrip = ATUtils.utf8_encode(ATUtils.utf8_decode("Привет мир — 😀 café"))
check("roundtrip cyrillic+emoji", roundtrip == "Привет мир — 😀 café", roundtrip)

local points = ATUtils.utf8_decode("Ёё")
check("decode length", #points == 2)
check("decode codepoint", points[1] == 0x401 and points[2] == 0x451)

check("utf8_char astral", ATUtils.utf8_char(0x1F600) == "\240\159\152\128")
check("utf8_char bmp", ATUtils.utf8_char(0x430) == "\208\176")

group("Расшифровка главы (реальные данные author.today)")

local encrypted_json = ATUtils.json.decode(readFile("tests/fixtures/chapter_encrypted.json"))
local expected_html = readFile("tests/fixtures/chapter_expected.html")
check("fixture loaded", encrypted_json and encrypted_json.data and encrypted_json.data.text ~= nil)

local decrypted = ATUtils.decryptChapterText(
    encrypted_json.data.text, "7c6901af934b3d2a6bf48e33b11d5e31", "42737")
check("byte-exact match with reference", decrypted == expected_html,
    "len=" .. #decrypted .. " vs " .. #expected_html)
check("contains russian text", decrypted:find("Асклепиос") ~= nil)
check("contains html paragraphs", decrypted:find("^<p>") ~= nil)

-- синтетический тест пары суррогатов (эмодзи): шифруем вручную тем же XOR'ом
local function xor_u16(a, b)
    local res, bit = 0, 1
    while a > 0 and b > 0 do
        if a % 2 ~= b % 2 then res = res + bit end
        a = math.floor(a / 2); b = math.floor(b / 2); bit = bit * 2
    end
    if a > 0 then res = res + a * bit end
    if b > 0 then res = res + b * bit end
    return res
end
do
    local plaintext_units = { 0x0041, 0xD83D, 0xDE00, 0x0042 } -- "A😀B"
    local key = "k3"
    local cipher = {}
    for i, unit in ipairs(plaintext_units) do
        cipher[i] = xor_u16(unit, key:byte((i - 1) % #key + 1))
    end
    -- кодируем "зашифрованные" единицы как сервер (UTF-8 BMP-кодов)
    local cipher_string = ATUtils.utf8_encode(cipher)
    local result = ATUtils.decryptChapterText(cipher_string, key:reverse():reverse(), "0")
    -- ключ собирается как reverse(secret).."@_@"..userId; secret="k3" → ключ "3k@_@0"
    local expected_key = "3k@_@0"
    local recipher = {}
    for i, unit in ipairs(plaintext_units) do
        recipher[i] = xor_u16(unit, expected_key:byte((i - 1) % #expected_key + 1))
    end
    result = ATUtils.decryptChapterText(ATUtils.utf8_encode(recipher), "k3", "0")
    check("surrogate pair emoji restored", result == "A😀B", result)
end

group("Разбор страницы /reader/{id}")

local sample_html = readFile("tests/fixtures/reader_index_sample.html")
local parsed = ATUtils.parseReaderIndex(sample_html)
check("userId parsed", parsed and parsed.userId == 42737)
check("workId parsed", parsed and parsed.workId == 342061)
check("workForm parsed", parsed and parsed.workForm == "Novel")
check("workTitle parsed", parsed and parsed.workTitle == "Скульптор Фантазии. Том 1",
    parsed and parsed.workTitle or "nil")
check("authorName parsed", parsed and parsed.authorName == "Кай")
check("chapters parsed", parsed and parsed.chapters and #parsed.chapters == 46,
    parsed and parsed.chapters and #parsed.chapters or "nil")
check("first chapter title", parsed.chapters[1].title == "Глава 1. Зарождение.")
check("chapter ids are strings", type(parsed.chapters[1].id) == "string" and parsed.chapters[1].id == "3138560")

group("HTML-парсер")

local nodes = ATHTMLParser.parse(
    '<p><span>- Текст.</span><span> </span></p>' ..
    '<p><em>«Я хочу жить»</em></p>' ..
    '<p>Ссылка: <a href="/work/123">книга</a> &amp; &#171;цитата&raquo;</p>' ..
    '<img src="https://cm.example/x.jpg?format=webp"><br>' ..
    '<blockquote><p>Цитата</p></blockquote>' ..
    '<script>alert(1)</script><style>body{}</style>'
)
local function find_name(nodes, name)
    for _, node in ipairs(nodes) do
        if type(node) == "table" and node.name == name then return node end
    end
    return nil
end
check("root has P nodes", find_name(nodes, "P") ~= nil)
local first_p = nodes[1]
check("P wraps span transparently", type(first_p.childNodes[1]) == "table"
    and first_p.childNodes[1].name == "SPAN"
    and first_p.childNodes[1].childNodes[1] == "- Текст.",
    tostring(first_p.childNodes[1]))
local em_p = find_name(nodes, "P")
local em_found = false
for _, node in ipairs(nodes) do
    if type(node) == "table" then
        for _, child in ipairs(node.childNodes) do
            if type(child) == "table" and child.name == "EM" then em_found = true end
        end
    end
end
check("EM inside P", em_found)
local img = find_name(nodes, "IMG")
check("IMG present with src", img and img.attributes.src ~= nil)
check("BR present", find_name(nodes, "BR") ~= nil)
check("BLOCKQUOTE present", find_name(nodes, "BLOCKQUOTE") ~= nil)
check("SCRIPT skipped", find_name(nodes, "SCRIPT") == nil)

local a_p = nodes[3]
check("entity &amp; decoded", type(a_p.childNodes[1]) == "string" and a_p.childNodes[1]:find("Ссылка:", 1, true) ~= nil)

group("Сборка FB2")

local chapter_html = expected_html
local work = {
    id = "342061",
    title = "Тестовая книга",
    author = "Кай",
    series_title = "Тест-серия",
    series_order = 0,
    work_form = "Novel",
    tags = { "фантастика" },
    annotation_html = "<p>Аннотация <em>тест</em>.</p>",
    cover = { data = "FAKEPNGDATA", mime = "image/png" },
}

local xml = FB2Builder:build(work, {
    { id = "3138560", title = "Глава 1", html = chapter_html },
}, { add_cover = true, add_images = false, fetch_image = function() return { ok = false } end })

check("fb2 has book-title", xml:find("<book-title>Тестовая книга</book-title>", 1, true) ~= nil)
check("fb2 has author", xml:find("<nickname>Кай</nickname>", 1, true) ~= nil)
check("fb2 has coverpage", xml:find("<coverpage>", 1, true) ~= nil)
check("fb2 has cover binary", xml:find('id="cover.png"', 1, true) ~= nil)
check("fb2 has annotation", xml:find("<annotation>", 1, true) ~= nil)
check("fb2 has sequence", xml:find('name="Тест-серия" number="1"', 1, true) ~= nil)
check("fb2 span text preserved", xml:find("<p>- Посещение до 5 вечера, юноша. ", 1, true) ~= nil)
check("fb2 chapter images dropped when disabled", xml:find('<binary id="image1', 1, true) == nil
    and xml:find('<image l:href="#image1', 1, true) == nil)
check("fb2 src-url", xml:find("https://author.today/work/342061", 1, true) ~= nil)

-- курсив внутри главы (на синтетическом фрагменте)
local xml_em = FB2Builder:build({ id = "7", title = "Т", author = "А" }, {
    { id = "1", title = "Гл", html = "<p><em>«Я хочу жить»</em></p>" },
}, { add_cover = false, add_images = false })
check("fb2 emphasis kept", xml_em:find("<emphasis>«Я хочу жить»</emphasis>", 1, true) ~= nil)

-- картинки в главах: включены, fetch_image возвращает фейк
local xml2 = FB2Builder:build(work, {
    { id = "1", title = "Гл", html = '<p>текст</p><img src="https://cm.example/x.jpg?format=webp"><p>конец</p>' },
}, { add_cover = true, add_images = true, fetch_image = function(url)
    return { ok = true, data = "BINARYDATA", mime = "image/jpeg" }
end })
check("fb2 image binary added", xml2:find('<binary content-type="image/jpeg" id="image1.jpg">', 1, true) ~= nil)
check("fb2 image reference added", xml2:find('<image l:href="#image1.jpg">', 1, true) ~= nil)

-- рассказ с одной главой: заголовок главы пустой
local xml3 = FB2Builder:build({ id = "5", title = "Рассказ", author = "Автор", work_form = "Story" }, {
    { id = "9", title = "Глава", html = "<p>История.</p>" },
}, { add_cover = false, add_images = false })
check("story has no chapter title", xml3:find("<title><p>Глава</p></title>", 1, true) == nil)
check("story text present", xml3:find("<p>История.</p>", 1, true) ~= nil)

local file_name = FB2Builder:fileName(work)
check("file name pattern", file_name == "Кай - Тестовая книга (at342061).fb2", file_name)

group("Diff глав")

local remote = {
    { id = 1, title = "г1" },
    { id = 2, title = "г2", isDraft = true },
    { id = 3, title = "г3", isAvailable = false },
    { id = 4, title = "г4" },
}
local to_fetch, available = ATUtils.diffChapters(remote, { ["1"] = true }, "incremental")
check("incremental: 1 new chapter", #to_fetch == 1 and to_fetch[1].id == "4")
check("available count skips draft/locked", available == 2)

local to_fetch_full = select(1, ATUtils.diffChapters(remote, { ["1"] = true }, "full"))
check("full: refetch all available", #to_fetch_full == 2)

local empty = select(1, ATUtils.diffChapters(remote, { ["1"] = true, ["4"] = true }, "incremental"))
check("incremental: nothing new", #empty == 0)

group("Diff глав: сверка изменений по meta.json")

-- глава уже в кеше, дата изменения на сайте не менялась — не перекачивается
local meta = { ["1"] = { update_time = "2025-01-01T10:00:00Z", text_length = 100 } }
local remote_changed = {
    { id = 1, title = "г1", lastModificationTime = "2025-01-01T10:00:00Z", textLength = 100 },
}
local unchanged = select(1, ATUtils.diffChapters(remote_changed, { ["1"] = true }, "incremental", meta))
check("unchanged chapter not refetched", #unchanged == 0, tostring(#unchanged))

-- автор переписал главу (изменилась дата) — перекачивается
meta["1"].update_time = "2025-01-01T10:00:00Z"
remote_changed[1].lastModificationTime = "2025-02-02T11:30:00Z"
local rewritten = select(1, ATUtils.diffChapters(remote_changed, { ["1"] = true }, "incremental", meta))
check("changed update_time refetched", #rewritten == 1 and rewritten[1].id == "1")

-- изменилась длина текста (даты нет — cookie-режим) — перекачивается
meta["1"].update_time = nil
remote_changed[1].lastModificationTime = nil
remote_changed[1].textLength = 250
local reweighted = select(1, ATUtils.diffChapters(remote_changed, { ["1"] = true }, "incremental", meta))
check("changed textLength refetched", #reweighted == 1)

-- без meta.json (старая установка) глава считается неизменной
local no_meta = select(1, ATUtils.diffChapters(remote_changed, { ["1"] = true }, "incremental", nil))
check("no meta: chapter kept", #no_meta == 0)

group("CRC32")

check("crc32 empty", ATUtils.crc32("") == 0, tostring(ATUtils.crc32("")))
check("crc32 vector 123456789", ATUtils.crc32("123456789") == 3421780262,
    tostring(ATUtils.crc32("123456789")))
check("crc32 vector test", ATUtils.crc32("test") == 3632233996,
    tostring(ATUtils.crc32("test")))
check("crc32 chapter fixture", ATUtils.crc32(expected_html) == 1038274754,
    tostring(ATUtils.crc32(expected_html)))

group("Нижний регистр с кириллицей")

check("lower cyrillic", ATUtils.lower("Мир-ПОСТ Ёжик") == "мир-пост ёжик",
    ATUtils.lower("Мир-ПОСТ Ёжик"))
check("lower ascii", ATUtils.lower("AbC") == "abc")

group("Сортировки библиотеки")

local function ids_of(works, key, dir)
    local out = {}
    for _, w in ipairs(ATUtils.sortWorks(works, key, dir)) do out[#out + 1] = tostring(w.id) end
    return table.concat(out, ",")
end

local lib_works = {
    { id = 1, title = "Бета", authorFIO = "Аа", lastReadTime = "2024-01-01",
      seriesTitle = "Цикл Б", seriesOrder = 2, addedToLibraryTime = "2023-01-01" },
    { id = 2, title = "Альфа", authorFIO = "Бб", lastReadTime = "2025-01-01",
      addedToLibraryTime = "2024-01-01", lastUpdateTime = "2025-06-01" },
    { id = 3, title = "Гамма", authorFIO = "Аа" },
    { id = 4, title = "Дельта", authorFIO = "Вв", addedToLibraryTime = "2022-05-05",
      lastUpdateTime = "2025-02-02", seriesTitle = "Цикл А", seriesOrder = 1 },
}
check("sort last_read: свежепрочитанные сверху, без даты в конец",
    ids_of(lib_works, "last_read") == "2,1,3,4", ids_of(lib_works, "last_read"))
check("sort updated: свежие обновления сверху, без даты в конец",
    ids_of(lib_works, "updated") == "2,4,1,3", ids_of(lib_works, "updated"))
check("sort added: свежедобавленные сверху", ids_of(lib_works, "added") == "2,1,4,3",
    ids_of(lib_works, "added"))
check("sort title", ids_of(lib_works, "title") == "2,1,3,4", ids_of(lib_works, "title"))
check("sort author: по автору, затем названию", ids_of(lib_works, "author") == "1,3,2,4",
    ids_of(lib_works, "author"))
check("sort series: по циклу и порядку, без цикла в конец", ids_of(lib_works, "series") == "4,1,2,3",
    ids_of(lib_works, "series"))
check("sortWorks не меняет исходный список", lib_works[1].id == 1)

-- направление сортировки: asc переворачивает порядок, без даты — всё равно в конец
check("sort last_read asc: старые чтения сверху, без даты в конец",
    ids_of(lib_works, "last_read", "asc") == "1,2,3,4", ids_of(lib_works, "last_read", "asc"))
check("sort updated asc: старые обновления сверху",
    ids_of(lib_works, "updated", "asc") == "4,2,1,3", ids_of(lib_works, "updated", "asc"))
check("sort added asc: старые добавления сверху",
    ids_of(lib_works, "added", "asc") == "4,1,2,3", ids_of(lib_works, "added", "asc"))
check("sort title desc: Я→А", ids_of(lib_works, "title", "desc") == "4,3,1,2",
    ids_of(lib_works, "title", "desc"))
check("sort author desc: Я→А по автору и названию", ids_of(lib_works, "author", "desc") == "4,2,3,1",
    ids_of(lib_works, "author", "desc"))
check("sort series desc: циклы Я→А, порядок книг внутри цикла сохранён",
    ids_of(lib_works, "series", "desc") == "1,4,2,3", ids_of(lib_works, "series", "desc"))

group("Единый поиск")

local q = ATUtils.lower("пост")
check("search: по названию", ATUtils.workMatchesQuery({ title = "Мир-Пост" }, q))
check("search: по автору", ATUtils.workMatchesQuery({ authorFIO = "Постников" }, q))
check("search: по циклу", ATUtils.workMatchesQuery({ seriesTitle = "ПОСТ-Скриптум" }, q))
check("search: соавтор", ATUtils.workMatchesQuery({ coAuthorFIO = "Пост" }, q))
check("search: промах", not ATUtils.workMatchesQuery({ title = "Книга" }, q))
check("search: nil-название не ломает перебор",
    ATUtils.workMatchesQuery({ title = nil, authorFIO = "Постников" }, q))
check("search: пустой запрос — всё проходит", ATUtils.workMatchesQuery({ title = "Книга" }, nil))

group("Конвертация изображений (порт AuthorTodayExtractor)")

check("adaptImageUrl: путь .webp → format=jpeg",
    ATImageConv.adaptImageUrl("https://cm.author.today/a/b.webp")
        == "https://cm.author.today/a/b.webp?format=jpeg",
    tostring(ATImageConv.adaptImageUrl("https://cm.author.today/a/b.webp")))
check("adaptImageUrl: format=webp вырезается, остальные параметры сохраняются",
    ATImageConv.adaptImageUrl("https://cm.author.today/a.jpg?width=100&format=webp&height=200")
        == "https://cm.author.today/a.jpg?width=100&height=200",
    tostring(ATImageConv.adaptImageUrl("https://cm.author.today/a.jpg?width=100&format=webp&height=200")))
check("adaptImageUrl: чистый URL не меняется",
    ATImageConv.adaptImageUrl("https://cm.author.today/a.jpg?width=100")
        == "https://cm.author.today/a.jpg?width=100")
check("sniffMime: jpeg", ATImageConv.sniffMime("\255\216\255\224\0\16\0\0\0\0\0\0") == "image/jpeg")
check("sniffMime: png", ATImageConv.sniffMime("\137PNG\13\10\26\10\0\0\0\0") == "image/png")
check("sniffMime: webp", ATImageConv.sniffMime("RIFF\0\0\0\0WEBPVP8 ") == "image/webp")
check("sniffMime: gif", ATImageConv.sniffMime("GIF89a\0\0\0\0\0\0") == "image/gif")
check("sniffMime: unknown", ATImageConv.sniffMime("\0\0\0\0\0\0\0\0\0\0\0\0") == nil)
check("isWebp", ATImageConv.isWebp("RIFF\0\0\0\0WEBPVP8 ") and not ATImageConv.isWebp("\255\216\255\224"))

group("Прочее")

check("safeFilename", ATUtils.safeFilename('Книга: "Т" *1* ?') == "Книга_ _Т_ _1_ _")
check("safeFilename trims dots", ATUtils.safeFilename("..name..") == "name")
check("chapterCachePath", ATUtils.chapterCachePath("/books", 12, 34) == "/books/12/34.html.cache")

-- распознавание готовой FB2 с сервера: XML — да, страница отказа — нет
check("looksLikeFb2: xml-начало",
    ATUtils.looksLikeFb2('<?xml version="1.0" encoding="utf-8"?>\n<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">x') == true)
check("looksLikeFb2: сразу FictionBook",
    ATUtils.looksLikeFb2('<FictionBook xmlns="x">y</FictionBook>') == true)
check("looksLikeFb2: html-страница отказа",
    ATUtils.looksLikeFb2('<!DOCTYPE html><html><head><title>Ошибка</title></head><body>доступ ограничен</body></html>') == false)
check("looksLikeFb2: пустой/короткий ответ", ATUtils.looksLikeFb2("<a>") == false
    and ATUtils.looksLikeFb2(nil) == false)
check("decodeJSString", ATUtils.decodeJSString("a\\nb\\u0041") == "a\nbA")

group("JSON-кодек")

local json = ATUtils.json
local decoded_json = json.decode('{"a": 1, "b": [true, false, null], "c": {"d": "x\\u0041\\n"}}')
check("json nested decode", decoded_json
    and decoded_json.a == 1
    and decoded_json.b[1] == true and decoded_json.b[2] == false and decoded_json.b[3] == nil
    and decoded_json.c.d == "xA\n", tostring(decoded_json and decoded_json.c and decoded_json.c.d))

local surrogate = json.decode('"\\ud83d\\ude00"')
check("json surrogate pair", surrogate == "😀", tostring(surrogate))

local number_variants = { json.decode("42"), json.decode("-3.25"), json.decode("1e2") }
check("json numbers", number_variants[1] == 42 and number_variants[2] == -3.25 and number_variants[3] == 100)

check("json top-level null", json.decode("null") == nil)
check("json rejects trailing data", json.decode("{} x") == nil)
check("json rejects garbage", json.decode("nope") == nil)

-- порядок ключей в pairs() не определён, поэтому проверяем через обратный decode
local encoded_obj = json.decode(json.encode({ login = "user", password = "pass\"1\\2", code = nil }))
check("json encode payload escapes + nil skip", encoded_obj ~= nil
    and encoded_obj.login == "user"
    and encoded_obj.code == nil
    and encoded_obj.password == "pass\"1\\2",
    encoded_obj and tostring(encoded_obj.password))
local roundtrip_value = { a = { 1, 2, "три" }, b = false }
check("json encode/decode roundtrip", json.decode(json.encode(roundtrip_value)).a[3] == "три")

-- ------------------------------------------------------------------

group("Cookie-файл: Netscape и JSON")

local netscape_text = readFile("tests/fixtures/cookie_jar_netscape.txt")
local netscape_jar = ATWebParse.parseCookieJar(netscape_text)
check("netscape: parsed", netscape_jar.ok == true)
check("netscape: 5 cookies of author.today (comments skipped, alien domain filtered)",
    netscape_jar.count == 5, tostring(netscape_jar.count))
check("netscape: has LoginCookie", netscape_jar.has_login == true)
check("netscape: LoginCookie value",
    netscape_jar.cookies.LoginCookie == "fake_login_cookie_value_0123456789abcdef")
check("netscape: session cookie (expiry 0) imported",
    netscape_jar.cookies.CSRFToken == "fake_csrf_token_value")
check("netscape: alien domain not imported", netscape_jar.cookies == nil
    or netscape_jar.cookies.alien_value_not_imported == nil)

local json_jar_text = readFile("tests/fixtures/cookie_jar_json.json")
local json_jar = ATWebParse.parseCookieJar(json_jar_text)
check("json: parsed", json_jar.ok == true)
check("json: 3 cookies of author.today", json_jar.count == 3, tostring(json_jar.count))
check("json: has LoginCookie", json_jar.has_login == true)
check("json: LoginCookie value", json_jar.cookies.LoginCookie == "fake_login_json_value")

local no_login_jar = ATWebParse.parseCookieJar("author.today\tFALSE\t/\tFALSE\t0\tAT_RRG\tno_login_here")
check("netscape: no LoginCookie detected", no_login_jar.ok == true and no_login_jar.has_login == false)

check("empty text rejected", ATWebParse.parseCookieJar("   \n ").ok == false)
check("garbage json rejected", ATWebParse.parseCookieJar("[broken").ok == false)

group("Веб-библиотека: главная и страница полок")

local home_html = readFile("tests/fixtures/homepage_logged_in.html")
local login_name, logged_in = ATWebParse.parseHomepageLogin(home_html)
check("homepage: logged in", logged_in == true)
check("homepage: login extracted", login_name == "testuser", tostring(login_name))

local anon_html = "<html><body><a href='/account/login'>Вход</a><a href='/top/users'>Топ</a></body></html>"
local anon_login, anon_logged = ATWebParse.parseHomepageLogin(anon_html)
check("homepage anonymous: not logged in", anon_logged == false and anon_login == nil,
    tostring(anon_login))

local lib_html = readFile("tests/fixtures/library_page.html")
local lib = ATWebParse.parseLibraryPage(lib_html)
check("library: userId extracted", lib.user_id == "42737", tostring(lib.user_id))
check("library: active tab", lib.active_tab == "reading", tostring(lib.active_tab))
check("library: 4 cards parsed", #lib.works == 4, tostring(#lib.works))

local w1 = lib.works[1]
check("workcard: id", w1 and w1.id == 564935, tostring(w1 and w1.id))
check("workcard: state", w1 and w1.state == "reading")
check("workcard: title with entity decoded", w1 and w1.title == "Тест & Книга", tostring(w1 and w1.title))
check("workcard: authors", w1 and w1.authors == "Автор Один")
check("workcard: cover from src, entities decoded",
    w1 and w1.cover_url == "https://cm.author.today/content/2026/03/15/a1.jpg?width=153&height=200&rmode=max",
    tostring(w1 and w1.cover_url))

local w3 = lib.works[3]
check("bookcard: id from attr id=\"work-…\"", w3 and w3.id == 597739, tostring(w3 and w3.id))
check("bookcard: state saved", w3 and w3.state == "saved")
check("bookcard: title from <a>", w3 and w3.title == "Чужая судьба", tostring(w3 and w3.title))
check("bookcard: authors from <a>", w3 and w3.authors == "Полина Галинская", tostring(w3 and w3.authors))
check("bookcard: cover from data-src (gif placeholder skipped)",
    w3 and w3.cover_url == "https://cm.author.today/content/2026/05/25/b1.jpg?width=153&height=200&rmode=max",
    tostring(w3 and w3.cover_url))

local w4 = lib.works[4]
check("bookcard: finished state", w4 and w4.state == "finished" and w4.title == "Третья книга")

check("library: next page link", lib.next_page == "/u/testuser/library?page=2", tostring(lib.next_page))

local empty_lib = ATWebParse.parseLibraryPage("")
check("library: empty html no crash", empty_lib.user_id == nil and #empty_lib.works == 0
    and empty_lib.next_page == nil)

check("shelfFromState reading", ATWebParse.shelfFromState("reading") == "Reading")
check("shelfFromState saved", ATWebParse.shelfFromState("saved") == "Saved")
check("shelfFromState finished", ATWebParse.shelfFromState("finished") == "Finished")
check("shelfFromState unknown", ATWebParse.shelfFromState("any") == nil)

group("Кеш: meta.json и миграция (Storage)")

local META_WORK = "test_meta_work"
local download_dir = Storage:getDownloadFolder()
local cache_dir = Storage:getWorkCacheDir(META_WORK)

-- чистим остатки прошлых прогонов
Storage:removeWorkCache(META_WORK)
Storage:ensureDir(download_dir .. "/" .. META_WORK)
Storage:writeFile(download_dir .. "/" .. META_WORK .. "/111.html", "<p>старая глава</p>")
Storage:writeFile(download_dir .. "/" .. META_WORK .. "/cover.img", "COVERBYTES")

local migrated = Storage:migrateWorkCache(META_WORK)
check("migration: файлы перенесены", migrated == true)
check("migration: глава в новой папке под .html.cache",
    Storage:readFile(cache_dir .. "/111.html.cache") == "<p>старая глава</p>"
    and Storage:readFile(cache_dir .. "/111.html") == nil)

-- регрессия «PocketBook считает html кеша книгами»: старые имена файлов
-- в кеше переименовываются миграцией расширений
Storage:writeFile(cache_dir .. "/222.html", "<p>ещё глава</p>")
local renamed = Storage:migrateChapterExtensions(META_WORK)
check("migrateChapterExtensions: переименована 1 глава", renamed == 1, tostring(renamed))
check("migrateChapterExtensions: новое имя на месте",
    Storage:readFile(cache_dir .. "/222.html.cache") == "<p>ещё глава</p>"
    and Storage:readFile(cache_dir .. "/222.html") == nil)
check("migration: обложка в новой папке",
    Storage:readFile(cache_dir .. "/cover.img") == "COVERBYTES")
check("migration: meta.json построен с crc32",
    Storage:loadWorkMeta(META_WORK)["111"]
        and Storage:loadWorkMeta(META_WORK)["111"].crc32 == ATUtils.crc32("<p>старая глава</p>"))
check("migration: старая папка удалена",
    Storage:isDir(download_dir .. "/" .. META_WORK) == false)

-- перезапись meta.json полными метаданными
local work_meta = {
    ["111"] = { crc32 = ATUtils.crc32("<p>старая глава</p>"), update_time = "2025-01-01T10:00:00Z",
        text_length = 16, title = "Глава 1" },
    ["222"] = { crc32 = 1, update_time = nil, text_length = 5, title = "Глава 2" },
}
Storage:saveWorkMeta(META_WORK, work_meta)
local loaded_meta = Storage:loadWorkMeta(META_WORK)
check("meta.json: roundtrip crc32/даты/длины",
    loaded_meta["111"].crc32 == ATUtils.crc32("<p>старая глава</p>")
        and loaded_meta["111"].update_time == "2025-01-01T10:00:00Z"
        and loaded_meta["111"].text_length == 16
        and loaded_meta["222"].title == "Глава 2",
    tostring(loaded_meta["111"].update_time))
check("meta.json: пустая загрузка без файла", next(Storage:loadWorkMeta("no_such_work")) == nil)

Storage:removeWorkCache(META_WORK)
check("removeWorkCache: папка удалена", Storage:isDir(cache_dir) == false)

-- ------------------------------------------------------------------

group("Меню плагина (main.lua на заглушках KOReader)")

-- Заглушки KOReader-модулей: только то, что нужно main.lua для построения
-- меню. Меню-виджет копирует ключевое поведение Menu:onMenuSelect — выбор
-- пункта без sub_item_table завершается вызовом close_callback (окно
-- остаётся открытым) — именно это поведение вызвало «выкидывание из плагина».
package.preload["gettext"] = function()
    return function(text)
        if type(text) ~= "string" then return tostring(text) end
        return text
    end
end
package.preload["ffi/util"] = function()
    local ffiutil = {}
    function ffiutil.template(str, ...)
        local result = tostring(str)
        for i = 1, select("#", ...) do
            local value = select(i, ...)
            -- function-форма: заменяем литерал «%i», не трактуя замену как паттерн
            result = result:gsub("%%" .. i, function() return tostring(value) end)
        end
        return result
    end
    function ffiutil.sleep() end
    return ffiutil
end
local stub_uimanager = {
    _window_stack = {},
    show = function(self, widget)
        self._window_stack[#self._window_stack + 1] = widget
    end,
    close = function(self, widget)
        for i = #self._window_stack, 1, -1 do
            if self._window_stack[i] == widget then table.remove(self._window_stack, i) end
        end
    end,
    scheduleIn = function() end,
    unschedule = function() end,
    forceRePaint = function() end,
    setDirty = function() end,
    nextTick = function(self, action) action() end,
    preventStandby = function() end,
    allowStandby = function() end,
}
package.preload["ui/uimanager"] = function() return stub_uimanager end
package.preload["ui/trapper"] = function()
    return {
        wrap = function(_, func) return pcall(func) end,
        info = function() return true end,
        reset = function() return true end,
        clear = function() end,
        isWrapped = function() return false end,
    }
end
package.preload["device"] = function()
    return { screen = {
        getSize = function() return { w = 600, h = 800 } end,
        getWidth = function() return 600 end,
        getHeight = function() return 800 end,
    } }
end
package.preload["dispatcher"] = function()
    return { registerAction = function() end }
end
package.preload["ui/event"] = function()
    return { new = function(_, o) return o or {} end }
end
package.preload["ui/network/manager"] = function()
    return { isConnected = function() return true end,
        runWhenConnected = function(_, cb) cb() end }
end
package.preload["socketutil"] = function()
    return { set_timeout = function() end, reset_timeout = function() end }
end
package.preload["ssl.https"] = function()
    return { request = function() return nil, "stub: no network", nil end }
end
package.preload["ltn12"] = function()
    local ltn12 = { sink = {}, source = {} }
    function ltn12.sink.table(t)
        return function(chunk) if chunk then t[#t + 1] = chunk end end
    end
    function ltn12.source.string(s)
        return function() local chunk = s; s = nil; return chunk end
    end
    return ltn12
end
package.preload["ui/widget/infomessage"] = function()
    return { new = function(_, o) return o or {} end }
end
package.preload["ui/widget/inputdialog"] = function()
    local InputDialog = {}
    function InputDialog:new(o)
        o = o or {}
        function o:getInputText() return "" end
        function o:onShowKeyboard() end
        return o
    end
    return InputDialog
end
package.preload["ui/widget/confirmbox"] = function()
    local ConfirmBox = {}
    function ConfirmBox:new(o)
        o = o or {}
        stub_uimanager:show(o)
        return o
    end
    return ConfirmBox
end
package.preload["ui/widget/menu"] = function()
    local Menu = {}
    function Menu:new(o)
        o = o or {}
        setmetatable(o, { __index = Menu })
        return o
    end
    function Menu:selectItem(item)
        if item.callback then item.callback() end
        if item.sub_item_table == nil and self.close_callback then
            self.close_callback()
        end
    end
    return Menu
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    local WidgetContainer = {}
    function WidgetContainer:extend(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    function WidgetContainer:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    return WidgetContainer
end
package.preload["ui/widget/container/centercontainer"] = function()
    return { new = function(_, o) return o or {} end }
end

local AuthorToday = require("main")
local plugin = setmetatable({}, { __index = AuthorToday })

-- Регрессия «Ошибка построения меню»: все построители возвращают таблицы
-- (падение давал вызов gettext-«_» в теле цикла «for _, …»).
local menu_builds = {
    { "buildMainMenuItems", function() return plugin:buildMainMenuItems() end },
    { "buildSettingsItems", function() return plugin:buildSettingsItems() end },
    { "buildAccountItems", function() return plugin:buildAccountItems() end },
    { "buildLibraryItems", function() return plugin:buildLibraryItems() end },
    { "buildShelfItems", function() return plugin:buildShelfItems() end },
    { "buildSortItems", function() return plugin:buildSortItems() end },
    { "buildStatusFilterItems", function() return plugin:buildStatusFilterItems() end },
    { "buildFormFilterItems", function() return plugin:buildFormFilterItems() end },
    { "buildGenreFilterItems", function() return plugin:buildGenreFilterItems() end },
    { "buildLibraryListItems", function() return plugin:buildLibraryListItems() end },
    { "buildDownloadedItems", function() return plugin:buildDownloadedItems() end },
}
for _, build in ipairs(menu_builds) do
    local ok, built = pcall(build[2])
    check("меню строится: " .. build[1], ok and type(built) == "table", tostring(built))
end

-- Регрессия «исчезло название полок в настройках» («Полка %1: пропускать»):
-- незаполненные шаблоны «%1»/«%2» не должны попадать в подписи пунктов ни
-- одного меню (источник бага — «for key in ipairs» даёт индексы, не значения).
for _, build in ipairs(menu_builds) do
    local ok, built = pcall(build[2])
    if ok and type(built) == "table" then
        local leftover
        for _, item in ipairs(built) do
            local text = tostring(item.text or "")
            if text:find("%%1") or text:find("%%2") then leftover = text end
        end
        check("нет незаполненных шаблонов в " .. build[1], leftover == nil, tostring(leftover))
    end
end

-- В настройках тумблеры полок подписаны именами полок (SHELF_LABELS).
local settings_text = {}
for _, item in ipairs(plugin:buildSettingsItems()) do
    settings_text[#settings_text + 1] = tostring(item.text)
end
settings_text = table.concat(settings_text, "\n")
check("в настройках есть тумблер «Читаю»", settings_text:find("«Читаю»", 1, true) ~= nil)
check("в настройках есть тумблер «Отложено» (бывшая «Сохранённые»)",
    settings_text:find("«Отложено»", 1, true) ~= nil
    and settings_text:find("«Сохранённые»", 1, true) == nil)
check("в настройках есть тумблер «Прочитанные»", settings_text:find("«Прочитанные»", 1, true) ~= nil)
check("в настройках есть тумблер «Отмеченные»", settings_text:find("«Отмеченные»", 1, true) ~= nil)
-- полка «Отмеченные» включена по умолчанию (в т.ч. для старых установок
-- без этого флага в настройках — проверяем через текст тумблера)
Storage:write("shelves", { Reading = true, Saved = true, Finished = false })
do
    local old_texts = {}
    for _, item in ipairs(plugin:buildSettingsItems()) do
        old_texts[#old_texts + 1] = tostring(item.text)
    end
    check("«Отмеченные» синхронизируется по умолчанию (старые установки)",
        table.concat(old_texts, "\n"):find("«Отмеченные»: синхронизировать", 1, true) ~= nil)
    Storage:write("shelves", nil)
    plugin:buildSettingsItems() -- пересоздать с дефолтами
end

-- Регрессия «Меню "синхронизировать полки с сайта" убрать».
local root_items = plugin:buildMainMenuItems()
local root_text = {}
for _, item in ipairs(root_items) do root_text[#root_text + 1] = tostring(item.text) end
root_text = table.concat(root_text, "\n")
check("в корневом меню нет «Синхронизировать полки с сайта»",
    root_text:find("полки с сайта", 1, true) == nil)
check("в корневом меню есть «Моя библиотека»",
    root_text:find("Моя библиотека", 1, true) ~= nil)
check("в корневом меню есть «Настройки»",
    root_text:find("Настройки", 1, true) ~= nil)

-- Меню библиотеки: компактные строки-открытия подменю, «Открыть список» внизу.
-- Регрессии: «убрать фильтры формы и жанра из библиотеки», «у полки и
-- сортировки пропало подменю» (встроенные строки-радио раздували меню
-- на два экрана).
local lib_menu = plugin:buildLibraryItems()
local lib_text = {}
for _, item in ipairs(lib_menu) do lib_text[#lib_text + 1] = tostring(item.text) end
lib_text = table.concat(lib_text, "\n")
check("меню библиотеки заканчивается «Открыть список»",
    tostring(lib_menu[#lib_menu].text):find("Открыть список", 1, true) ~= nil)
local has_book_row = false
for _, item in ipairs(lib_menu) do
    local text = tostring(item.text)
    if text:find("[   ] ", 1, true) or text:find("[v] ", 1, true) then has_book_row = true end
end
check("в меню библиотеки нет строк книг", not has_book_row)
check("в меню библиотеки есть строка «Полка:»", lib_text:find("Полка: ", 1, true) ~= nil)
check("в меню библиотеки есть строка «Сортировка:»", lib_text:find("Сортировка: ", 1, true) ~= nil)
-- Фильтры формы и жанра вернулись и работают через мобильный API
-- (workForm и genreId приходят в каждой книге user-library); в cookie-режиме
-- строки-заглушки не показываются вовсе.
check("в меню библиотеки есть строка «Форма:» (API-режим)", lib_text:find("Форма: ", 1, true) ~= nil)
check("в меню библиотеки есть строка «Жанр:» (API-режим)", lib_text:find("Жанр: ", 1, true) ~= nil)
Storage:write("web_mode", true)
plugin._lib = nil
local cookie_lib_text = {}
for _, item in ipairs(plugin:buildLibraryItems()) do
    cookie_lib_text[#cookie_lib_text + 1] = tostring(item.text)
end
cookie_lib_text = table.concat(cookie_lib_text, "\n")
Storage:write("web_mode", nil)
plugin._lib = nil
check("в cookie-режиме без веб-сессии нет строки «Форма:»", cookie_lib_text:find("Форма: ", 1, true) == nil)
check("в cookie-режиме без веб-сессии нет строки «Жанр:»", cookie_lib_text:find("Жанр: ", 1, true) == nil)

-- в cookie-режиме с веб-сессией (user_name задан) Bearer выдаётся по кукам,
-- поэтому строки формы/жанра показываются и там
Storage:write("web_mode", true)
Storage:write("user_name", "tester")
plugin._lib = nil
local cookie_session_text = {}
for _, item in ipairs(plugin:buildLibraryItems()) do
    cookie_session_text[#cookie_session_text + 1] = tostring(item.text)
end
cookie_session_text = table.concat(cookie_session_text, "\n")
Storage:write("web_mode", nil)
Storage:write("user_name", nil)
plugin._lib = nil
check("cookie-режим с сессией: строка «Форма:» есть",
    cookie_session_text:find("Форма: ", 1, true) ~= nil)
check("cookie-режим с сессией: строка «Жанр:» есть",
    cookie_session_text:find("Жанр: ", 1, true) ~= nil)

-- Подменю жанра: без каталога — явная кнопка загрузки (не пустая заглушка),
-- с каталогом — радио-список жанров.
plugin._lib = nil
Storage:write("genres_cache", nil)
local genre_menu_empty = plugin:buildGenreFilterItems()
local has_fetch_button = false
for _, item in ipairs(genre_menu_empty) do
    if tostring(item.text):find("Загрузить список жанров") then has_fetch_button = true end
end
check("подменю жанра без каталога: кнопка «Загрузить список жанров»", has_fetch_button)
Storage:write("genres_cache", { fetched_at = os.time(),
    items = { { id = 7, title = "фэнтези" }, { id = 3, title = "Романтика" } } })
local genre_menu = plugin:buildGenreFilterItems()
check("подменю жанра с каталогом: «Все жанры» + жанры каталога", #genre_menu == 3,
    "пунктов: " .. tostring(#genre_menu))

-- Фильтр по жанру и форме: книги сопоставляются по genreId (WorkMetaInfo).
Storage:write("genres_cache", { fetched_at = os.time(),
    items = { { id = 7, title = "фэнтези" }, { id = 3, title = "Романтика" } } })
Storage:write("library_cache", { works = {
    { id = 1, title = "А", authorFIO = "X", inLibraryState = "Reading",
      genreId = 7, workForm = "Novel" },
    { id = 2, title = "Б", authorFIO = "X", inLibraryState = "Reading",
      firstSubGenreId = 7, workForm = "Story" },
    { id = 3, title = "В", authorFIO = "X", inLibraryState = "Reading",
      genreId = 3, workForm = "Novel" },
}, cached_at = os.time() })
plugin._lib = nil
plugin:ensureLibraryState().filter = "all"
plugin._lib.filter_genre = 7
local genre_match = plugin:filteredLibraryWorks()
check("жанровый фильтр: найдены обе книги с жанром 7",
    #genre_match == 2 and genre_match[1].id == 1 and genre_match[2].id == 2,
    "найдено: " .. tostring(#genre_match))
plugin._lib.filter_genre = nil
plugin._lib.filter_form = "Novel"
local form_match = plugin:filteredLibraryWorks()
check("фильтр формы: только Novel", #form_match == 2
    and form_match[1].id == 1 and form_match[2].id == 3,
    "найдено: " .. tostring(#form_match))
plugin._lib.filter_form = nil
check("enrichWork: название жанра из каталога",
    plugin:filteredLibraryWorks()[1].genre_titles and
    plugin:filteredLibraryWorks()[1].genre_titles[1] == "фэнтези")

-- Подменю сортировки: 6 ключей + направление (по возрастанию/по убыванию).
plugin._lib = nil
local sort_menu = plugin:buildSortItems()
local sort_text = {}
for _, item in ipairs(sort_menu) do sort_text[#sort_text + 1] = tostring(item.text) end
sort_text = table.concat(sort_text, "\n")
check("в подменю сортировки есть ключ «по циклу»", sort_text:find("по циклу", 1, true) ~= nil)
check("в подменю сортировки есть «По возрастанию»",
    sort_text:find("По возрастанию", 1, true) ~= nil)
check("в подменю сортировки есть «По убыванию»",
    sort_text:find("По убыванию", 1, true) ~= nil)

-- Чистый список книг: сводка + строки книг (по кешу библиотеки).
Storage:write("library_cache", { works = {
    { id = 101, title = "Книга один", authorFIO = "Автор",
      inLibraryState = "Reading", lastUpdateTime = "2025-06-01T10:00:00Z" },
    { id = 102, title = "Книга два", authorFIO = "Автор", inLibraryState = "Saved" },
}, cached_at = os.time() })
Storage:write("selected_works", { ["101"] = true })
plugin._lib = nil -- состояние браузера перечитывает кеш библиотеки
local list_items = plugin:buildLibraryListItems()
local book_rows = 0
for _, item in ipairs(list_items) do
    local text = tostring(item.text)
    if text:find("[   ] ", 1, true) or text:find("[v] ", 1, true) then book_rows = book_rows + 1 end
end
check("список: две строки книг", book_rows == 2, tostring(book_rows))
check("список: первая строка — сводка «Показано»",
    tostring(list_items[1].text):find("Показано", 1, true) ~= nil)
check("список: отмеченная книга помечена [v]",
    tostring(list_items[2].text):find("[v] ", 1, true) ~= nil,
    tostring(list_items[2].text))

-- Регрессия «Синхронизация выкидывает из плагина»: выбор пункта оставляет
-- меню открытым, настоящее закрытие окна (✕/свайп/тап мимо) разбирает стек.
plugin:showMainMenu()
local rendered_root = plugin._menu_container and plugin._menu_container[1] or nil
check("главное меню отрисовано", rendered_root ~= nil)
if rendered_root then
    local chosen
    for _, item in ipairs(rendered_root.item_table) do
        if tostring(item.text):find("Синхронизировать отмеченные") then chosen = item end
    end
    rendered_root:selectItem(chosen)
    check("меню не закрывается после выбора пункта",
        plugin._menu_stack ~= nil and #plugin._menu_stack == 1)
    rendered_root.close_callback()
    check("настоящее закрытие окна разбирает стек меню", plugin._menu_stack == nil)
end

-- Навигация: «Моя библиотека» открывает меню вида; строка «Полка: …»
-- открывает подменю полок, выбор полки возвращается в меню библиотеки.
plugin._lib = nil
plugin:showMainMenu()
rendered_root = plugin._menu_container[1]
local lib_entry
for _, item in ipairs(rendered_root.item_table) do
    if tostring(item.text):find("Моя библиотека") then lib_entry = item end
end
rendered_root:selectItem(lib_entry)
check("меню библиотеки открыто уровнем выше", plugin._menu_stack ~= nil
    and #plugin._menu_stack == 2)
local shelf_row
for _, item in ipairs(plugin._menu_container[1].item_table) do
    if tostring(item.text):find("Полка: ") then shelf_row = item end
end
if shelf_row then
    shelf_row.callback()
    check("строка «Полка:» открывает подменю", plugin._menu_stack ~= nil
        and #plugin._menu_stack == 3)
    local saved_row
    for _, item in ipairs(plugin._menu_container[1].item_table) do
        if tostring(item.text):find("«Отложено»") then saved_row = item end
    end
    if saved_row then
        saved_row.callback()
        check("выбор полки возвращает в меню библиотеки", plugin._menu_stack ~= nil
            and #plugin._menu_stack == 2)
        check("полка «Отложено» выбрана", plugin._lib and plugin._lib.filter == "Saved")
    else
        check("строка-радио «Отложено» найдена в подменю полок", false)
    end
else
    check("строка «Полка:» найдена в меню библиотеки", false)
end
plugin:closeMenu()

-- ------------------------------------------------------------------
-- API-обновление библиотеки (user-library-diff) и сортировки на реальных
-- форматах сервера: живой ответ API содержит ISO-даты с дробной частью
-- разной длины («.01Z», «.523Z»), lastReadTime заполнен не у всех книг.
-- ------------------------------------------------------------------

check("parseIsoDate: полный ISO сервера", ATUtils.parseIsoDate("2026-11-28T19:08:35.01Z") ~= nil)
check("parseIsoDate: дата без времени", ATUtils.parseIsoDate("2024-01-01") ~= nil)
check("parseIsoDate: мусор/пусто", ATUtils.parseIsoDate("abc") == nil
    and ATUtils.parseIsoDate(nil) == nil and ATUtils.parseIsoDate("") == nil)

-- сортировка по последнему чтению: реальные ISO-строки, дробная часть
-- разной длины; без даты — в конец
local real_iso = {
    { id = 1, lastReadTime = "2026-11-28T19:08:35.01Z" },
    { id = 2, lastReadTime = "2026-11-28T19:12:03.31Z" },
    { id = 3, lastReadTime = "2026-11-01T10:00:00.523Z" },
    { id = 4 },
}
check("sort last_read (реальный ISO сервера): 2,1,3,4",
    ids_of(real_iso, "last_read") == "2,1,3,4", ids_of(real_iso, "last_read"))

-- слияние библиотеки с diff-ответом: обновление на месте, новые в конец,
-- удалённые — прочь
local merged, fresh = ATUtils.mergeLibraryDiff(
    { { id = 1, title = "старая 1" }, { id = 2, title = "старая 2" } },
    { { id = 2, title = "обновлённая 2" }, { id = 3, title = "новая 3" } },
    { 1 })
check("merge diff: 2 книги после удаления+добавления", #merged == 2, tostring(#merged))
check("merge diff: обновление на месте", merged[1].id == 2
    and merged[1].title == "обновлённая 2")
check("merge diff: новая книга в конце", merged[2].id == 3 and fresh == 1, tostring(fresh))
local only_new = ATUtils.mergeLibraryDiff(nil, { { id = 5, title = "x" } }, nil)
check("merge diff: пустой кеш — все новые", #only_new == 1 and only_new[1].id == 5)

-- полка «Отмеченные»: только книги с отметкой «синхронизировать отмеченные»
Storage:write("library_cache", { works = {
    { id = 1, title = "А", authorFIO = "X", inLibraryState = "Reading" },
    { id = 2, title = "Б", authorFIO = "X", inLibraryState = "Saved" },
    { id = 3, title = "В", authorFIO = "X", inLibraryState = "Finished" },
}, cached_at = os.time() })
Storage:write("selected_works", { ["2"] = true, ["3"] = true })
plugin._lib = nil
plugin:ensureLibraryState().filter = "Marked"
local marked_shelf = plugin:filteredLibraryWorks()
check("полка «Отмеченные»: только отмеченные", #marked_shelf == 2
    and marked_shelf[1].id == 2 and marked_shelf[2].id == 3, tostring(#marked_shelf))
plugin._lib.filter = "all"
check("подменю полок: 5 пунктов (все/Читаю/Отложено/Прочитанные/Отмеченные)",
    #plugin:buildShelfItems() == 5, tostring(#plugin:buildShelfItems()))

-- синхронизация полок: отмеченные книги попадают в синк даже если их полка
-- выключена; не отмеченные книги с выключенной полкой — нет
local sync_sel = plugin:filterWorksByShelves({
    { id = 1, inLibraryState = "Reading" },
    { id = 2, inLibraryState = "Saved" },
    { id = 3, inLibraryState = "Finished" }, -- полка Finished выключена, id3 отмечена
    { id = 4, inLibraryState = "None" },     -- не на полке и не отмечена
})
check("синк полок: полки + отмеченные", #sync_sel == 3
    and sync_sel[1].id == 1 and sync_sel[2].id == 2 and sync_sel[3].id == 3,
    tostring(#sync_sel))
Storage:write("library_cache", nil)
Storage:write("selected_works", nil)
plugin._lib = nil

-- Регрессии «фильтрация по статусу не работает» и «сортировки не происходит»:
-- точный сценарий пользователя — на полке «Читаю» N книг, из них часть
-- онгоинги; из мобильного API приходит isFinished (WorkMetaInfo), при входе
-- по кукам статус известен только для скачанных книг, и isFinished == nil —
-- это «статус неизвестен», а не «онгоинг» (прежде фильтр показывал все
-- книги подряд).
local works_fixture = {
    { id = 2000, title = "Полочная книга", authorFIO = "Автор",
      inLibraryState = "Saved", isFinished = false,
      addedToLibraryTime = "2024-06-06", lastUpdateTime = "2024-06-07" },
}
local status_plan = { false, false, false, false, false, true, true, nil, nil, nil }
local added_plan = { "2024-01-05", "2025-03-01", "2023-07-07", nil, "2025-01-01",
    "2024-11-11", "2022-02-02", "2024-04-04", "2025-05-05", "2023-09-09" }
local updated_plan = { "2025-01-10", "2024-06-06", "2025-03-03", nil, "2024-12-12",
    "2025-02-20", "2023-03-03", "2024-10-10", "2025-06-06", "2023-01-01" }
for i = 1, 10 do
    works_fixture[#works_fixture + 1] = {
        id = 1000 + i,
        title = string.format("Книга %02d", i),
        authorFIO = "Автор",
        inLibraryState = "Reading",
        isFinished = status_plan[i],
        addedToLibraryTime = added_plan[i],
        lastUpdateTime = updated_plan[i],
    }
end
Storage:write("library_cache", { works = works_fixture, cached_at = os.time() })
plugin._lib = nil
plugin:ensureLibraryState().filter = "Reading" -- сценарий пользователя: полка «Читаю»

local function shown_ids()
    local out = {}
    for _, view in ipairs(plugin:filteredLibraryWorks()) do out[#out + 1] = tostring(view.id) end
    return table.concat(out, ",")
end

check("полка «Читаю»: 10 книг (книга с другой полки не показана)",
    #plugin:filteredLibraryWorks() == 10, tostring(#plugin:filteredLibraryWorks()))
plugin._lib.filter_status = "ongoing"
local ongoing = plugin:filteredLibraryWorks()
check("онгоинг: только известные не-завершённые (5; неизвестные не считаются)",
    #ongoing == 5, "показано: " .. tostring(#ongoing))
plugin._lib.filter_status = "finished"
check("завершённые: 2", #plugin:filteredLibraryWorks() == 2)
plugin._lib.filter_status = nil

plugin._lib.sort = "added"
check("сортировка по дате добавления: новые сверху (по умолчанию)",
    shown_ids() == "1009,1002,1005,1006,1008,1001,1010,1003,1007,1004", shown_ids())
plugin._lib.sort_dir = "asc"
check("сортировка по дате добавления, по возрастанию: старые сверху",
    shown_ids() == "1007,1003,1010,1001,1008,1006,1005,1002,1009,1004", shown_ids())
plugin._lib.sort_dir = nil
plugin._lib.sort = "updated"
check("сортировка по дате обновления: без даты — в конец",
    shown_ids() == "1009,1003,1006,1001,1005,1008,1002,1007,1010,1004", shown_ids())
plugin._lib.sort = "last_read"
check("last_read без данных: сохраняется исходный порядок",
    shown_ids() == "1001,1002,1003,1004,1005,1006,1007,1008,1009,1010", shown_ids())

-- уборка за разделом
Storage:write("library_cache", nil)
Storage:write("genres_cache", nil)
Storage:write("selected_works", nil)

-- ------------------------------------------------------------------

group("Эмодзи и каомодзи — lossless (расшифровка, страница, FB2)")

-- Сервер отдаёт КАЖДУЮ UTF-16 единицу как \uXXXX (стиль .NET JavaScriptSerializer,
-- так закодирован fixture chapter_encrypted.json). JSON-декодер собирает
-- \uD83D\uDE00 в одну кодовую точку — для зашифрованных единиц это ошибка:
-- регрессия «Привет 😀 мир» → «Привет 𧹑 Ѫѥь» (ключ съезжает после эмодзи).
local function utf16_units(s)
    local units = {}
    for _, cp in ipairs(ATUtils.utf8_decode(s)) do
        if cp >= 0x10000 then
            local v = cp - 0x10000
            units[#units + 1] = 0xD800 + math.floor(v / 0x400)
            units[#units + 1] = 0xDC00 + v % 0x400
        else
            units[#units + 1] = cp
        end
    end
    return units
end
local function server_json_string(units)
    local out = { '"' }
    for _, u in ipairs(units) do
        if u >= 0x20 and u < 0x7F then
            local c = string.char(u)
            if c == '"' or c == '\\' then out[#out + 1] = '\\' end
            out[#out + 1] = c
        else
            out[#out + 1] = string.format("\\u%04x", u)
        end
    end
    out[#out + 1] = '"'
    return table.concat(out)
end
local function encrypt_like_server(plaintext, key)
    local cipher = {}
    for i, u in ipairs(utf16_units(plaintext)) do
        cipher[i] = xor_u16(u, key:byte((i - 1) % #key + 1))
    end
    return server_json_string(cipher)
end
do
    local secret, user = "7c6901af934b3d2a6bf48e33b11d5e31", "42737"
    local key = secret:reverse() .. "@_@" .. user
    local cases = {
        "A😀B",
        "Привет 😀 мир",
        "каомодзи: (｡◕‿◕｡) ヽ(´▽`)/ ヾ(⌐■_■)ノ♪",
        "семья 👨‍👩‍👧‍👦 и флаг 🇷🇺 и variation ❤️ и ❤",
        "x😀y😀z",
    }
    for _, plain in ipairs(cases) do
        local decoded = ATUtils.json.decode('{"data":{"text":' .. encrypt_like_server(plain, key) .. '}}')
        local got = ATUtils.decryptChapterText(decoded.data.text, secret, user)
        check("серверный \\uXXXX: «" .. plain .. "»", got == plain, got)
    end
end
check("decodeJSString: пара суррогатов -> эмодзи",
    ATUtils.decodeJSString("\\ud83d\\ude00") == "\240\159\152\128")
check("decodeJSString: не-пара не склеивается",
    ATUtils.decodeJSString("\\u0041\\u0042") == "AB")
check("decodeJSString: одиночный BMP как раньше",
    ATUtils.decodeJSString("\\u0419\\u0446") == "Йц")

do
    local emoji, heart_vs = "\240\159\152\128", "\226\157\164\239\184\143"
    local zwj = "\240\159\145\168\226\128\141\240\159\145\169\226\128\141\240\159\145\167\226\128\141\240\159\145\169"
    local kaomoji = "(｡◕‿◕｡) ヾ(⌐■_■)ノ♪"
    local html = "<p>" .. emoji .. " " .. kaomoji .. " &#128512; &#x1F609; &amp; "
        .. zwj .. " " .. heart_vs .. "<br/>конец</p>"
    local doc = HTML2FB2Lib.Document.new({ title = "T " .. emoji, authors = { "A" } })
    HTML2FB2Lib.Parser.new(doc):chapter("Гл " .. kaomoji, { childNodes = ATHTMLParser.parse(html) })
    local xml = doc:to_string()
    check("FB2: эмодзи и сущности &#128512;/&#x1F609; сохранены",
        xml:find(emoji, 1, true) and xml:find("\240\159\152\137", 1, true))
    check("FB2: каомодзи, ZWJ-цепочка, ❤️+VS16 сохранены",
        xml:find(kaomoji, 1, true) and xml:find(zwj, 1, true) and xml:find(heart_vs, 1, true))
    check("FB2: &amp; экранирован, <br/> -> empty-line",
        xml:find("&amp;", 1, true) and xml:find("<empty-line/>", 1, true))
    check("FB2: эмодзи в названии книги и главы",
        xml:find("<book-title>T " .. emoji .. "</book-title>", 1, true)
        and xml:find("<title><p>Гл " .. kaomoji .. "</p></title>", 1, true))
    check("FB2: нет CESU-8 (невалидного UTF-8)",
        xml:find("\237\160[\128-\191]", 1) == nil and xml:find("\237\176[\128-\191]", 1) == nil)
end

group("Статус чтения: глава по позиции (textLength)")

do
    local chapters = {
        { id = 1, textLength = 1000 },                 -- 0..1000
        { id = 2, textLength = 3000, isDraft = true },  -- черновик не считается
        { id = 3, textLength = 1000 },                 -- 1000..2000
        { id = 4, textLength = 2000 },                 -- 2000..4000
        { id = 5, textLength = 500 },                  -- 4000..4500
    }
    local index, within = ATUtils.chapterForProgress(chapters, 0)
    check("0% -> первая глава, 0%", index == 1 and within == 0, tostring(index) .. "/" .. tostring(within))
    index, within = ATUtils.chapterForProgress(chapters, 0.1)  -- 450 -> глава 1, 45%
    check("10% -> глава 1, 45%", index == 1 and math.abs(within - 45) < 0.01, tostring(index) .. "/" .. tostring(within))
    index, within = ATUtils.chapterForProgress(chapters, 0.3)  -- 1350 -> глава 3, 35%
    check("30% -> глава 3 (черновик пропущен), 35%", index == 3 and math.abs(within - 35) < 0.01)
    index, within = ATUtils.chapterForProgress(chapters, 0.5)  -- 2250 -> глава 4, 12.5%
    check("50% -> глава 4, 12.5%", index == 4 and math.abs(within - 12.5) < 0.01)
    index, within = ATUtils.chapterForProgress(chapters, 1)
    check("100% -> последняя глава, 100%", index == 5 and within == 100, tostring(index) .. "/" .. tostring(within))
    index, within = ATUtils.chapterForProgress(chapters, 0.999)
    check("99.9% -> последняя глава", index == 5)
    check("без глав -> nil", ATUtils.chapterForProgress({}, 0.5) == nil)
    check("все длины 0 -> nil", ATUtils.chapterForProgress({ { id = 1 } }, 0.5) == nil)
    check("нет позиции -> nil", ATUtils.chapterForProgress(chapters, nil) == nil)
    local ids = {}
    for i, ch in ipairs(chapters) do ids[i] = ch.id end
    check("список глав не изменён", table.concat(ids, ",") == "1,2,3,4,5")
end

group("Статус чтения: клиент, DocSettings, отправка при синхронизации")

do
    local Client = require("AuthorTodayClient")
    local orig_fetch, orig_token, orig_json = Client._fetchBody, Client.ensureApiToken, Client.getJSON
    local captured = {}
    Client.ensureApiToken = function() return { ok = true } end
    Client._fetchBody = function(_, opts)
        captured[#captured + 1] = opts
        return { ok = true, status = 200 }, ""
    end

    captured = {}
    local result = Client:setLibraryState({ "12", "не-число", 7 }, "Finished")
    local body = ATUtils.json.decode(captured[1].body)
    check("setLibraryState: POST update-library-state, id числами, мусор отфильтрован",
        result.ok and captured[1].url == Client.API .. "/v1/account/update-library-state"
        and body.state == "Finished" and #body.workIds == 2 and body.workIds[1] == 12 and body.workIds[2] == 7,
        captured[1].body)

    captured = {}
    local many = {}
    for i = 1, 101 do many[i] = i end
    result = Client:setLibraryState(many, "Reading")
    check("setLibraryState: >100 id — отказ без запроса", not result.ok and #captured == 0, result.error)

    captured = {}
    result = Client:updateProgress("123", "45", 0.5, 20)
    body = ATUtils.json.decode(captured[1].body)
    check("updateProgress: POST reader/update-progress с позицией",
        result.ok and captured[1].url == Client.API .. "/v1/reader/update-progress"
        and body.workId == 123 and body.chapterId == 45 and body.workProgress == 0.5
        and body.chapterProgress == 20, captured[1].body)

    captured = {}
    Client.getJSON = function(_, url)
        captured[#captured + 1] = { url = url }
        return { ok = true, data = {
            { workId = 5, chapterId = 9, chapterProgress = "42.5", lastReadTime = "2026-01-01T00:00:00Z" },
            { workId = 6, chapterId = nil, chapterProgress = nil, lastReadTime = nil },
            "мусор",
        } }
    end
    result = Client:getReadingProgress("2025-01-01T00:00:00Z")
    check("getReadingProgress: lastSyncTime в URL, прогресс по workId",
        result.ok and result.progress["5"].chapterProgress == 42.5
        and result.progress["5"].chapterId == 9 and result.progress["6"] ~= nil
        and captured[1].url:find("lastSyncTime=2025%-01%-01T00:00:00Z") ~= nil, captured[1].url)

    Client._fetchBody, Client.ensureApiToken, Client.getJSON = orig_fetch, orig_token, orig_json
end

do
    -- require кеширует модуль: сбрасываем package.loaded перед каждой заглушкой
    local function use_docsettings(stub)
        package.loaded["docsettings"] = nil
        package.preload["docsettings"] = stub
    end
    use_docsettings(function()
        local DocSettings = {}
        function DocSettings:open(path)
            return { readSetting = function(_, key)
                return ({ percent_finished = 0.42, doc_pages = 300, last_page = 126 })[key]
            end }
        end
        return DocSettings
    end)
    local progress = Storage:readLocalProgress("/books/test.fb2")
    check("readLocalProgress: percent_finished/doc_pages/last_page из DocSettings",
        progress and progress.percent == 0.42 and progress.pages == 300 and progress.last_page == 126)
    use_docsettings(function()
        local DocSettings = {}
        function DocSettings:open() return { readSetting = function() return "не число" end } end
        return DocSettings
    end)
    check("readLocalProgress: нечисловой процент -> nil", Storage:readLocalProgress("/x.fb2") == nil)
    use_docsettings(nil)
    check("readLocalProgress: без модуля -> nil", Storage:readLocalProgress("/x.fb2") == nil)
end

group("Статус чтения: parseIsoDate с поясом, progressForChapter, sidecar")

-- «Z» теперь означает истинный epoch: os.date("!…", t) → parseIsoDate — тождество,
-- поэтому сравнение «серверное время против os.time()» не зависит от часового
-- пояса устройства (раньше сдвигалось на offset, и сайт всегда выглядел «свежее»).
do
    local ok_roundtrip = true
    for _, t in ipairs({ 100000000, 1234567890, os.time() - 86400 * 400, os.time() + 86400 * 400 }) do
        if ATUtils.parseIsoDate(os.date("!%Y-%m-%dT%H:%M:%SZ", t)) ~= t then ok_roundtrip = false end
    end
    check("parseIsoDate: «Z» — истинный epoch (круговой обход)", ok_roundtrip)
    check("parseIsoDate: «+03:00» эквивалентен UTC минус 3 часа",
        ATUtils.parseIsoDate("2026-01-01T13:00:00+03:00") == ATUtils.parseIsoDate("2026-01-01T10:00:00Z"))
    check("parseIsoDate: «-05:00» эквивалентен UTC плюс 5 часов",
        ATUtils.parseIsoDate("2026-01-01T05:00:00-05:00") == ATUtils.parseIsoDate("2026-01-01T10:00:00Z"))
    check("parseIsoDate: дробные секунды проглатываются",
        ATUtils.parseIsoDate("2026-01-01T10:00:00.123Z") == ATUtils.parseIsoDate("2026-01-01T10:00:00Z"))
    check("parseIsoDate: дата без суффикса — «локальная» полночь",
        ATUtils.parseIsoDate("2024-01-01")
            == os.time({ year = 2024, month = 1, day = 1, hour = 0, min = 0, sec = 0, isdst = false }))
end

do
    local chapters = {
        { id = 1, textLength = 1000 },
        { id = 2, textLength = 3000, isDraft = true },
        { id = 3, textLength = 1000 },
        { id = 4, textLength = 2000 },
        { id = 5, textLength = 500 },
    } -- всего 4500 «читаемых» знаков, черновик веса не даёт
    local fraction = ATUtils.progressForChapter
    check("глава 3 @ 0% -> 1000/4500", math.abs(fraction(chapters, 3, 0) - 1000 / 4500) < 1e-9)
    check("глава 4 @ 50% -> 3000/4500 (строки вместо чисел)",
        math.abs(fraction(chapters, "4", "50") - 3000 / 4500) < 1e-9)
    check("глава 1 @ 100% -> 1000/4500", math.abs(fraction(chapters, 1, 100) - 1000 / 4500) < 1e-9)
    check("глава 5 @ 100% -> конец книги", math.abs(fraction(chapters, 5, 100) - 1) < 1e-9)
    check("глава-черновик -> nil", fraction(chapters, 2, 50) == nil)
    check("чужая глава -> nil", fraction(chapters, 99, 50) == nil)
    check("проценты зажимаются в 0..100",
        fraction(chapters, 1, -5) == 0 and math.abs(fraction(chapters, 1, 150) - 1000 / 4500) < 1e-9)
    check("нет id главы -> nil", fraction(chapters, nil, 50) == nil)
    check("пустая книга -> nil", fraction({}, 1, 50) == nil)
    local index, within = ATUtils.chapterForProgress(chapters, 0.3) -- глава 3, 35%
    local back = fraction(chapters, chapters[index].id, within)
    check("chapterForProgress/progressForChapter взаимно обратны", math.abs(back - 0.3) < 1e-9)
end

do
    local saved, flushes = {}, 0
    package.loaded["docsettings"] = nil
    package.preload["docsettings"] = function()
        local DocSettings = {}
        function DocSettings.findSidecarFile(_, path)
            return "/books/.test.fb2.sdr/metadata.fb2.lua"
        end
        function DocSettings:open(path)
            return {
                saveSetting = function(_, key, value) saved[#saved + 1] = { key, value } end,
                delSetting = function(_, key) saved[#saved + 1] = { "del:" .. key } end,
                flush = function() flushes = flushes + 1 end,
            }
        end
        return DocSettings
    end
    package.loaded["libs/libkoreader-lfs"] = nil
    package.preload["libs/libkoreader-lfs"] = function()
        return { attributes = function(_, what)
            return what == "modification" and 1700000000 or nil
        end }
    end
    check("writeLocalProgress: percent_finished + last_percent, last_xpointer удалён, flush",
        Storage:writeLocalProgress("/books/test.fb2", 0.37) == true and flushes == 1
        and saved[1][1] == "percent_finished" and saved[1][2] == 0.37
        and saved[2][1] == "last_percent" and saved[2][2] == 0.37
        and saved[3][1] == "del:last_xpointer")
    check("writeLocalProgress: доля вне 0..1 -> nil", Storage:writeLocalProgress("/x.fb2", 1.5) == nil)
    check("localProgressTimestamp: mtime sidecar-файла",
        Storage:localProgressTimestamp("/books/test.fb2") == 1700000000)
    package.preload["docsettings"], package.preload["libs/libkoreader-lfs"] = nil, nil
    package.loaded["docsettings"], package.loaded["libs/libkoreader-lfs"] = nil, nil
    check("localProgressTimestamp: без модулей -> nil", Storage:localProgressTimestamp("/x.fb2") == nil)
end

-- ------------------------------------------------------------------
-- Двусторонняя синхронизация статуса чтения (syncReadingStatus)
-- ------------------------------------------------------------------

do
    local Client = require("AuthorTodayClient")
    local orig_progress, orig_stamp = Storage.readLocalProgress, Storage.localProgressTimestamp
    local orig_write, orig_push, orig_state =
        Storage.writeLocalProgress, Client.updateProgress, Client.setLibraryState
    local orig_open = plugin._bookIsOpen
    local local_percent, local_time, written, calls, book_open = nil, nil, {}, {}, false
    Storage.readLocalProgress = function(_, path) return local_percent and { percent = local_percent } or nil end
    Storage.localProgressTimestamp = function() return local_time end
    Storage.writeLocalProgress = function(_, path, fraction)
        written[#written + 1] = { path, fraction }
        return true
    end
    Client.updateProgress = function(_, work_id, chapter_id, work_progress, chapter_progress)
        calls[#calls + 1] = { "progress", work_id, chapter_id, work_progress, chapter_progress }
        return { ok = true }
    end
    Client.setLibraryState = function(_, ids, state)
        calls[#calls + 1] = { "state", ids[1], state }
        return { ok = true }
    end
    plugin._bookIsOpen = function() return book_open end

    local details = { chapters = {
        { id = 101, textLength = 1000 }, { id = 102, textLength = 3000 },
    } } -- всего 4000: глава 101 = 0..25%, глава 102 @33.3333% = 50%, @73.3333% = 80%
    local path = "/books/book (at1).fb2"
    local iso_at = function(epoch) return os.date("!%Y-%m-%dT%H:%M:%SZ", epoch) end
    local now = os.time()

    Storage:write("push_reading_status", false)
    local_percent = 0.5
    check("статус выключен в настройках — ничего не происходит",
        plugin:syncReadingStatus("1", details, path, "Saved", nil) == nil
        and #calls == 0 and #written == 0)

    Storage:write("push_reading_status", true)
    calls = {}
    local pushed = plugin:syncReadingStatus("1", details, path, "Saved", nil)
    check("начатая книга: позиция + полка «Читаю», запись для манифеста",
        pushed and math.abs(pushed.percent - 0.5) < 1e-9 and pushed.at > 0 and #calls == 2
        and calls[1][1] == "progress" and calls[1][2] == "1" and calls[1][3] == 102
        and calls[1][4] == 0.5 and math.abs(calls[1][5] - 33.33) < 0.01
        and calls[2][1] == "state" and calls[2][2] == "1" and calls[2][3] == "Reading",
        table.concat({ tostring(calls[1] and calls[1][3]), tostring(calls[2] and calls[2][3]) }, "/"))

    calls = {}
    pushed = plugin:syncReadingStatus("1", details, path, "Reading", { pushed_percent = 0.5 })
    check("позиция не изменилась, полка та же — запросов нет",
        pushed == nil and #calls == 0 and #written == 0)

    calls = {}
    local_percent = 0.99
    pushed = plugin:syncReadingStatus("1", details, path, "Reading", { pushed_percent = 0.5 })
    check("дочитана (99%), статус книги неизвестен: полка «Читаю», не «Прочитано»",
        pushed and pushed.percent == 0.99 and #calls == 1
        and calls[1][1] == "progress" and calls[1][3] == 102
        and math.abs(calls[1][5] - 98.67) < 0.01,
        tostring(calls[1] and calls[1][3]))

    -- Правило онгоинга: «Прочитано» ставится только завершённым книгам
    local finished_details = { isFinished = true, chapters = details.chapters }
    local ongoing_details = { isFinished = false, chapters = details.chapters }

    calls = {}
    local_percent = 0.99
    pushed = plugin:syncReadingStatus("1", finished_details, path, "Reading", { pushed_percent = 0.5 })
    check("дочитана (99%), книга завершена автором: полка «Прочитано»",
        pushed and #calls == 2 and calls[2][3] == "Finished",
        tostring(calls[2] and calls[2][3]))

    calls = {}
    pushed = plugin:syncReadingStatus("1", ongoing_details, path, "Saved", nil)
    check("онгоинг дочитан до конца доступных глав: остаётся в «Читаю»",
        pushed and #calls == 2 and calls[2][3] == "Reading",
        tostring(calls[2] and calls[2][3]))

    calls = {}
    pushed = plugin:syncReadingStatus("1", ongoing_details, path, "Finished", { pushed_percent = 0.99 })
    check("онгоинг стоит в «Прочитанных» (старая версия плагина): полку не трогаем",
        pushed == nil and #calls == 0)

    calls = {}
    pushed = plugin:syncReadingStatus("1", details, path, "Finished", { pushed_percent = 0.99 })
    check("уже «Прочитано» и позиция та же — запросов нет",
        pushed == nil and #calls == 0 and #written == 0)

    calls = {}
    local_percent = 0
    check("книга не открывалась (0%) — ничего не шлём",
        plugin:syncReadingStatus("1", details, path, "Saved", nil) == nil and #calls == 0)
    local_percent = nil
    check("нет sidecar — ничего не шлём",
        plugin:syncReadingStatus("1", details, path, "Saved", nil) == nil and #calls == 0)

    -- Подсекция 1: сервер новее — усыновляем его позицию, запросов нет
    calls = {}
    written = {}
    local_percent = 0.8
    local_time = now
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", { pushed_percent = 0.8 },
        { lastReadTime = iso_at(now + 86400), lastChapterId = 102, lastChapterProgress = 33.3333 })
    check("сервер читали позже: позиция принята в sidecar, запросов нет",
        pushed and math.abs(pushed.percent - 0.5) < 0.001 and pushed.at == now + 86400
        and #calls == 0 and #written == 1 and math.abs(written[1][2] - 0.5) < 0.001
        and written[1][1] == path,
        tostring(written[1] and written[1][2]))

    calls = {}
    written = {}
    local_percent = nil
    local_time = nil
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", nil,
        { lastReadTime = iso_at(now - 86400), lastChapterId = 101, lastChapterProgress = 50 })
    check("книга здесь не открывалась, сервер читал — усыновляем позицию",
        pushed and math.abs(pushed.percent - 0.125) < 0.001 and pushed.at == now - 86400
        and #calls == 0 and #written == 1)

    calls = {}
    written = {}
    local_percent = 0.8
    local_time = now
    book_open = true
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", nil,
        { lastReadTime = iso_at(now + 86400), lastChapterId = 102, lastChapterProgress = 50 })
    check("книга открыта прямо сейчас — sidecar не трогаем, сервер не затираем",
        pushed == nil and #calls == 0 and #written == 0)
    book_open = false

    calls = {}
    written = {}
    local_percent = 0.5 -- совпадает с серверной (глава 102 @ 33.3333% = 50%)
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", nil,
        { lastReadTime = iso_at(now + 86400), lastChapterId = 102, lastChapterProgress = 33.3333 })
    check("сервер новее, но позиция та же (±0.5%) — sidecar не переписываем",
        pushed == nil and #calls == 0 and #written == 0)

    calls = {}
    written = {}
    local_percent = 0.8
    local_time = now + 2 * 86400 -- sidecar-штамп свежее сервера
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", { pushed_percent = 0.5 },
        { lastReadTime = iso_at(now + 86400), lastChapterId = 102, lastChapterProgress = 50 })
    check("sidecar-штамп новее сервера: усыновления нет, локаль отправляем",
        pushed and pushed.percent == 0.8 and #calls == 2 and #written == 0)

    -- усыновить не удалось (нет KOReader-модулей), локаль старше сервера:
    -- СТАРУЮ позицию отправлять нельзя — затёрли бы свежую серверную
    calls = {}
    written = {}
    Storage.writeLocalProgress = function() return nil end
    local_time = now
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", { pushed_percent = 0.8 },
        { lastReadTime = iso_at(now + 86400), lastChapterId = 102, lastChapterProgress = 50 })
    check("усыновить не удалось, локаль старше — ничего не отправляем",
        pushed == nil and #calls == 0 and #written == 0)
    Storage.writeLocalProgress = function(_, path, fraction)
        written[#written + 1] = { path, fraction }
        return true
    end

    -- сервер новее по времени, но позиция совпадает с локальной — тихо
    calls = {}
    written = {}
    local_time = now - 86400
    pushed = plugin:syncReadingStatus("1", details, path, "Saved", { pushed_percent = 0.8 },
        { lastReadTime = iso_at(now), lastChapterId = 102, lastChapterProgress = 73.3333 })
    check("сервер новее по времени, позиция совпадает — тихо, без записи",
        pushed == nil and #calls == 0 and #written == 0)

    -- Подсекция 2: локаль новее — отправляем
    calls = {}
    local_time = nil
    pushed = plugin:syncReadingStatus("1", details, path, "Saved",
        { pushed_percent = 0.5, pushed_at = now - 86400 },
        { lastReadTime = iso_at(now - 2 * 86400) })
    check("локальная позиция свежее серверной — отправляем",
        pushed and pushed.percent == 0.8 and #calls == 2 and calls[2][3] == "Reading")

    calls = {}
    local_percent = 0.5
    pushed = plugin:syncReadingStatus("1", details, path, "Finished",
        { pushed_percent = 0.3, pushed_at = now }, { lastReadTime = iso_at(now - 86400) })
    check("перечитывание «Прочитанной»: позицию шлём, полку не откатываем",
        pushed and pushed.percent == 0.5 and #calls == 1 and calls[1][1] == "progress")

    calls = {}
    local_percent = 0.3
    pushed = plugin:syncReadingStatus("1", details, path, "Finished",
        { pushed_percent = 0.99, pushed_at = now }, nil)
    check("перечитывание «Прочитанной» с меньшего процента: позицию шлём, полку не откатываем",
        pushed and pushed.percent == 0.3 and #calls == 1 and calls[1][1] == "progress")

    Storage.readLocalProgress, Storage.localProgressTimestamp = orig_progress, orig_stamp
    Storage.writeLocalProgress, Client.updateProgress, Client.setLibraryState =
        orig_write, orig_push, orig_state
    plugin._bookIsOpen = orig_open
end

-- Тумблер в настройках и приём прогресса с сервера (страница книги, список)
do
    local texts = {}
    for _, item in ipairs(plugin:buildSettingsItems()) do texts[#texts + 1] = tostring(item.text) end
    texts = table.concat(texts, "\n")
    check("в настройках есть тумблер «Синхронизировать статус чтения»",
        texts:find("Синхронизировать статус чтения (позиция и полка, обе стороны): вкл", 1, true) ~= nil, texts)

    -- сводка о книге переехала на страницу «О книге»: первая строка меню
    -- книги — кнопка перехода (по требованию пользователя)
    local view = { id = 777, title = "Книга", inLibraryState = "Reading",
        lastReadTime = "2026-01-02T10:00:00Z", lastChapterProgress = 37.5 }
    local items = plugin:buildLibraryWorkItems(view)
    check("меню книги: первая строка — кнопка «О книге»",
        tostring(items[1].text):find("О книге", 1, true) ~= nil, tostring(items[1].text))
    local info_items = plugin:buildBookInfoItems({
        work_id = "777", lib_work = view, view = view,
        details = { isFinished = false, workForm = "Novel", price = 0,
            textLength = 160000, tags = { "фэнтези" },
            chapters = { { id = 1, title = "Глава 1", textLength = 8000 } } },
        web = { published_time = "2026-03-01T10:00:00Z" },
        stats = { library_count = 100, reading_count = 50, saved_count = 20,
            finished_count = 30 },
    })
    local info_text = {}
    for _, item in ipairs(info_items) do info_text[#info_text + 1] = tostring(item.text) end
    info_text = table.concat(info_text, "\n")
    check("страница книги: «Прогресс на сервере: 37%»",
        info_text:find("Прогресс на сервере: 37%", 1, true) ~= nil, info_text)
    check("страница книги: форма, статус онгоинга, доступ, размер и а.л.",
        info_text:find("Форма: Роман", 1, true) ~= nil
        and info_text:find("Статус: онгоинг", 1, true) ~= nil
        and info_text:find("бесплатно", 1, true) ~= nil
        and info_text:find("Размер: 160,00к зн.", 1, true) ~= nil
        and info_text:find("(4,00 а.л.)", 1, true) ~= nil, info_text)
    check("страница книги: дата публикации и оглавление из API",
        info_text:find("Опубликовано: 01.03.2026", 1, true) ~= nil
        and info_text:find("Оглавление (1)", 1, true) ~= nil
        and info_text:find("дата завершения: — (книга не завершена)", 1, true) ~= nil, info_text)
    check("страница книги: статистика чтения",
        info_text:find("в библиотеках: 100", 1, true) ~= nil
        and info_text:find("читают: 50", 1, true) ~= nil
        and info_text:find("прочитано: 30", 1, true) ~= nil, info_text)
    check("страница книги: теги и дата завершения для завершённой книги",
        info_text:find("Теги: фэнтези", 1, true) ~= nil, info_text)
    local finished_info_text = {}
    for _, item in ipairs(plugin:buildBookInfoItems({
        work_id = "778", lib_work = { id = 778, title = "Готовая" },
        view = { id = 778, title = "Готовая" },
        details = { isFinished = true, finishTime = "2026-05-01T09:00:00Z" },
    })) do finished_info_text[#finished_info_text + 1] = tostring(item.text) end
    finished_info_text = table.concat(finished_info_text, "\n")
    check("страница книги: дата завершения у завершённой книги",
        finished_info_text:find("Весь текст опубликован: 01.05.2026", 1, true) ~= nil,
        finished_info_text)

    local row = plugin:buildLibraryBookRow(view, {})
    check("строка списка: «сервер: 37%»", tostring(row.text):find("сервер: 37%", 1, true) ~= nil, row.text)
    view.lastChapterProgress = nil
    row = plugin:buildLibraryBookRow(view, {})
    check("без прогресса на сервере — суффикса нет", tostring(row.text):find("сервер:", 1, true) == nil)
end

-- ------------------------------------------------------------------
-- Парсеры страниц сайта: «О книге», циклы, подборки, подписки, авторы
-- ------------------------------------------------------------------

group("Парсеры страниц сайта (окна О книге / циклов / подборок / подписок)")

do
    local ATWebParse = require("ATWebParse")
    local read_fixture = function(name)
        local file = io.open("tests/fixtures/" .. name, "r")
        if not file then error("fixture missing: " .. name) end
        local text = file:read("*a")
        file:close()
        return text
    end

    check("isChallengePage: заглушка DDoS-Guard распознана",
        ATWebParse.isChallengePage('<body data-ddg-origin="true">'
            .. '<script src="/.well-known/ddos-guard/js-challenge/index.js"></script></body>')
        and not ATWebParse.isChallengePage("<html>обычный текст</html>"))
    check("htmlToText: теги и сущности убраны",
        ATWebParse.htmlToText("<p>А&nbsp;&amp;&nbsp;Б</p>") == "А & Б",
        ATWebParse.htmlToText("<p>А&nbsp;&amp;&nbsp;Б</p>"))

    local web = ATWebParse.parseWorkPage(read_fixture("web_work_page.html"))
    check("страница книги: название, автор, логин",
        web.title == "Тестовая книга" and web.author == "Тест Автор"
        and web.author_login == "testauthor",
        tostring(web.title) .. "/" .. tostring(web.author))
    check("страница книги: жанры, статус, дата завершения",
        web.genres == "Роман / Фанфик, Боевая фантастика" and web.status == "весь текст"
        and web.finish_time == "2025-02-02T12:57:22.4630000Z", tostring(web.genres))
    check("страница книги: размер, а.л., цикл с номером тома",
        web.size == 844484 and math.abs(web.sheets - 21.11) < 1e-9
        and web.series_id == 40573 and web.series_title == "Тестовый цикл"
        and web.series_number == 2, tostring(web.size))
    check("страница книги: опубликовано, скачали, просмотры, лайки",
        web.published_time == "2024-04-12T16:40:18.1830000Z" and web.downloaded == 2910
        and web.views == 376971 and web.likes == 2069, tostring(web.downloaded))
    check("страница книги: рецензии, подборки, теги",
        web.reviews_count == 3 and web.collections_count == 5
        and web.tags[1] == "worm" and web.tags[2] == "фантастика",
        table.concat(web.tags, ","))
    check("страница книги: аннотация и примечания автора без разметки",
        web.annotation == "Краткая аннотация тестовой книги."
        and web.author_notes == "Тестовые примечания автора.",
        tostring(web.annotation))
    check("страница книги: оглавление из вкладки «Оглавление»",
        web.chapters ~= nil and #web.chapters == 3
        and web.chapters[1].id == "9001" and web.chapters[1].title == "Глава 1. Начало."
        and web.chapters[3].title == "Интерлюдия",
        tostring(web.chapters and #web.chapters))

    local series = ATWebParse.parseSeriesPage(read_fixture("web_series_page.html"))
    check("страница цикла: название, автор, статус, даты",
        series.title == "Тестовый цикл" and series.author_login == "testauthor"
        and series.status == "не завершен"
        and series.published_time == "2024-04-12T16:40:18.1830000Z"
        and series.updated_time == "2024-09-12T09:04:50.5230000Z",
        tostring(series.title))
    check("страница цикла: описание из блока (meta — запасной вариант)",
        series.description == "Описание тестового цикла из блока описания.",
        tostring(series.description))
    check("страница цикла: две книги в порядке цикла",
        #series.works == 2 and series.works[1].id == "101" and series.works[1].order == 1
        and series.works[2].id == "102" and series.works[2].order == 2,
        tostring(#series.works))
    check("страница цикла: поля книги (автор, размер, доступ, статус, аннотация)",
        series.works[1].title == "Первая книга цикла" and series.works[1].author == "Тест Автор"
        and series.works[1].size == 100500 and math.abs(series.works[1].sheets - 2.51) < 1e-9
        and series.works[1].access == "Бесплатно" and series.works[1].status == "весь текст"
        and series.works[1].finish_time == "2025-01-01T00:00:00.0000000Z"
        and series.works[1].annotation == "Аннотация первой книги цикла.",
        tostring(series.works[1].access))
    check("страница цикла: платная книга — «Цена 169 ₽», онгоинг",
        series.works[2].access == "Цена 169 ₽" and series.works[2].status == "в процессе",
        tostring(series.works[2].access))

    local collection = ATWebParse.parseCollectionPage(read_fixture("web_collection_page.html"))
    check("страница подборки: название, описание, теги",
        collection.title == "Тестовая подборка"
        and collection.description == "Книги о магических школах. Вторая абзац описания."
        and collection.tags[1] == "фэнтези" and collection.tags[2] == "академия",
        tostring(collection.description))
    check("страница подборки: автор (создатель) распознан",
        collection.author_login == "testauthor" and collection.author_name == "Тест Автор",
        tostring(collection.author_login) .. "/" .. tostring(collection.author_name))
    check("страница подборки: две книги с датой добавления и пагинацией",
        #collection.works == 2 and collection.works[1].id == "201"
        and collection.works[1].added_time == "2026-11-06T10:19:58.2230000Z"
        and collection.works[1].author == "Автор Бета"
        and collection.next_page == "/collection/6137?page=2",
        tostring(collection.next_page))

    local cards = ATWebParse.parseCollectionCards(read_fixture("web_collection_cards.html"))
    check("карточки подборок: две карточки с числом книг",
        #cards.collections == 2 and cards.collections[1].id == 6137
        and cards.collections[1].title == "Первая тестовая подборка"
        and cards.collections[1].works_count == 57 and cards.collections[2].works_count == 187,
        tostring(#cards.collections))

    local following = ATWebParse.parseFollowingPage(read_fixture("web_following_page.html"))
    check("подписки: два пользователя с числами из подсказок",
        #following.users == 2 and following.users[1].login == "beta_author"
        and following.users[1].name == "Новиков Артем"
        and following.users[1].rating == 93401 and following.users[1].subscribers == 3294
        and following.users[1].works_count == 10
        and following.users[2].login == "gamma_author"
        and following.next_page == "/u/testauthor/following?page=2",
        tostring(following.users[1].rating))

    local profile = ATWebParse.parseProfilePage(read_fixture("web_profile_page.html"))
    check("профиль: логин, имя, статус, описание о себе",
        profile.login == "testauthor" and profile.name == "Тест Автор"
        and profile.status == "Как же я устал"
        and profile.about == "Депрессивный читака и писака. ТГ: https://t.me/at_test",
        tostring(profile.about))
    check("профиль: рейтинг автора из подсказки", profile.rating == 106518)

    local works = ATWebParse.parseAuthorWorksPage(read_fixture("web_author_works_page.html"))
    check("произведения автора: две книги",
        #works.works == 2 and works.works[1].id == "301" and works.works[2].id == "302",
        tostring(#works.works))
    check("произведения автора: название из якоря, размер, даты",
        works.works[1].title == "Большая книга" and works.works[1].size == 2524148
        and math.abs(works.works[1].sheets - 63.10) < 1e-9
        and works.works[1].published_time == "2026-03-15T13:31:23.1070000Z"
        and works.works[1].update_time == "2026-11-29T16:09:57.4170000Z",
        tostring(works.works[1].title))
    check("произведения автора: доступ, статус и счётчики из подсказок",
        works.works[1].access == "Свободный доступ" and works.works[1].status == "в процессе"
        and works.works[1].views == 1446042 and works.works[1].likes == 4305
        and works.works[1].comments == 19600 and works.works[1].reviews == 1,
        tostring(works.works[1].likes))
    check("произведения автора: аннотация без разметки",
        works.works[1].annotation == "Умереть и переродиться. Получить Гачу.",
        tostring(works.works[1].annotation))
    check("произведения автора: книга без доп. блоков не ломает разбор",
        works.works[2].title == "Маленькая книга" and works.works[2].size == 40000
        and works.works[2].status == "весь текст" and works.works[2].annotation == nil)

    check("пустые входы: nil/заглушка → пустые результаты",
        #ATWebParse.parseWorkPage(nil).tags == 0
        and #ATWebParse.parseSeriesPage("").works == 0
        and #ATWebParse.parseCollectionCards(read_fixture("web_work_page.html") and
            '<html><title>DDoS-Guard</title></html>').collections == 0)
end

group("Новые окна плагина: меню и действия")

do
    -- корневое меню: новые пункты
    local root_text = {}
    for _, item in ipairs(plugin:buildMainMenuItems()) do
        root_text[#root_text + 1] = tostring(item.text)
    end
    root_text = table.concat(root_text, "\n")
    check("в корневом меню есть «Подборки»",
        root_text:find("Подборки", 1, true) ~= nil, root_text)
    check("в корневом меню есть «Люди, на которых я подписан»",
        root_text:find("Люди, на которых я подписан", 1, true) ~= nil, root_text)

    -- меню книги: кнопка «О книге» + пункт возврата онгоинга
    local items = plugin:buildLibraryWorkItems({ id = 901, title = "Онгоинг в прочитанных",
        isFinished = false, inLibraryState = "Finished" })
    local texts = {}
    for _, item in ipairs(items) do texts[#texts + 1] = tostring(item.text) end
    texts = table.concat(texts, "\n")
    check("меню книги: первая строка — кнопка страницы книги",
        tostring(items[1].text):find("О книге", 1, true) ~= nil)
    check("меню книги: онгоинг в «Прочитанных» — пункт возврата в «Читаю»",
        texts:find("Вернуть в «Читаю»", 1, true) ~= nil, texts)

    items = plugin:buildLibraryWorkItems({ id = 902, title = "Завершённая",
        isFinished = true, inLibraryState = "Finished" })
    texts = {}
    for _, item in ipairs(items) do texts[#texts + 1] = tostring(item.text) end
    texts = table.concat(texts, "\n")
    check("меню книги: завершённая книга — пункта возврата нет",
        texts:find("Вернуть в «Читаю»", 1, true) == nil, texts)

    -- строка списка цикла/подборки: суффиксы полки/онгоинга/размера
    local row = plugin:workRowMenuItem({ id = 903, title = "Книга окна цикла",
        author = "Тест Автор", inLibraryState = "Reading", isFinished = false,
        size = 100500 }, "2. ")
    local row_text = tostring(row.text)
    check("строка окна цикла: префикс, полка, онгоинг, размер в двух форматах",
        row_text:find("^2%. Тест Автор — Книга окна цикла") ~= nil
        and row_text:find("читаю", 1, true) ~= nil
        and row_text:find("онгоинг", 1, true) ~= nil
        and row_text:find("100,50к зн. (2,51 а.л.)", 1, true) ~= nil, row_text)

    -- окно подборки: сортировки (по автору и по добавлению, оба направления)
    local state = {
        collection_id = 1, title = "Сортировочная", rows = {
            { id = 201, title = "Бета", author = "Автор Бета", added_time = "2026-03-01T00:00:00Z" },
            { id = 202, title = "Альфа", author = "Автор Альфа", added_time = "2026-02-01T00:00:00Z" },
            { id = 203, title = "Гамма", author = "ветеран", added_time = "2026-01-01T00:00:00Z" },
        },
        sort = "added_desc", page = 1, next_page = nil, loaded_pages = 1,
        description = "Описание", tags = { "тег" },
        load_more = function() end,
    }
    local function collection_texts(sort_value)
        state.sort = sort_value
        local list = {}
        for _, item in ipairs(plugin:buildCollectionItems(state)) do
            list[#list + 1] = tostring(item.text)
        end
        return table.concat(list, "\n")
    end
    local text_asc = collection_texts("author_asc")
    check("подборка: сортировка по автору А→Я",
        text_asc:find("Автор Альфа — Альфа") ~= nil
        and text_asc:find("Автор Альфа — Альфа") < text_asc:find("Автор Бета — Бета")
        and text_asc:find("вотеран", 1, true) == nil
        and text_asc:find("ветеран — Гамма") ~= nil
        and text_asc:find("ветеран — Гамма") > text_asc:find("Автор Бета — Бета"), text_asc)
    local text_desc = collection_texts("author_desc")
    check("подборка: сортировка по автору Я→А",
        text_desc:find("ветеран — Гамма") ~= nil
        and text_desc:find("ветеран — Гамма") < text_desc:find("Автор Бета — Бета"), text_desc)
    local text_added = collection_texts("added_desc")
    check("подборка: по добавлению — новые сверху",
        text_added:find("Бета") ~= nil and text_added:find("Бета") < text_added:find("Альфа"), text_added)
    local text_added_asc = collection_texts("added_asc")
    check("подборка: по добавлению — старые сверху",
        text_added_asc:find("Гамма") ~= nil and text_added_asc:find("Гамма") < text_added_asc:find("Альфа"),
        text_added_asc)
    check("подборка: описание, теги и строка сортировки в меню",
        text_asc:find("Описание подборки", 1, true) ~= nil
        and text_asc:find("Сортировка: ", 1, true) ~= nil, text_asc)

    -- карточки подборок
    local card_items = plugin:buildCollectionCardItems({ collections = {
        { id = 6137, title = "Первая тестовая подборка", author = "Тест Автор", works_count = 57 },
    } })
    check("список подборок: карточка с числом книг и автором",
        tostring(card_items[1].text):find("Первая тестовая подборка (57)", 1, true) ~= nil
        and tostring(card_items[1].text):find("Тест Автор", 1, true) ~= nil,
        tostring(card_items[1] and card_items[1].text))
    card_items = plugin:buildCollectionCardItems({ collections = {} })
    check("список подборок: пустой список не падает",
        tostring(card_items[1].text):find("Подборок нет", 1, true) ~= nil)

    -- окно автора
    local author_items = plugin:buildAuthorItems({
        login = "testauthor", name = "Тест Автор", status = "Как же я устал",
        about = "Депрессивный читака и писака.", rating = 106518, subscribers = 2184,
    }, "testauthor")
    local author_text = {}
    for _, item in ipairs(author_items) do author_text[#author_text + 1] = tostring(item.text) end
    author_text = table.concat(author_text, "\n")
    check("окно автора: описание о себе и четыре раздела",
        author_text:find("Базовое описание о себе", 1, true) ~= nil
        and author_text:find("Произведения автора", 1, true) ~= nil
        and author_text:find("Циклы автора", 1, true) ~= nil
        and author_text:find("Подборки автора", 1, true) ~= nil
        and author_text:find("Его библиотека", 1, true) ~= nil, author_text)
    check("окно автора: рейтинг и подписчики",
        author_text:find("рейтинг автора 106518", 1, true) ~= nil
        and author_text:find("подписчиков 2184", 1, true) ~= nil, author_text)

    -- библиотека автора: три полки
    local lib_items = plugin:buildAuthorLibraryItems("testauthor")
    local lib_text = {}
    for _, item in ipairs(lib_items) do lib_text[#lib_text + 1] = tostring(item.text) end
    lib_text = table.concat(lib_text, "\n")
    check("библиотека автора: полки «Читаю», «Отложено», «Прочитанные»",
        lib_text:find("«Читаю»", 1, true) ~= nil and lib_text:find("«Отложено»", 1, true) ~= nil
        and lib_text:find("«Прочитанные»", 1, true) ~= nil, lib_text)
end

group("Клиент: страницы сайта и статистика")

do
    local Client = require("AuthorTodayClient")
    local orig_webpage, orig_json, orig_token = Client.fetchWebPage, Client.getJSON, Client.ensureApiToken
    local captured = {}

    captured = {}
    Client.ensureApiToken = function() return { ok = true } end
    Client.fetchWebPage = function(_, url)
        captured[#captured + 1] = url
        return "<html><h1>ok</h1></html>", nil
    end
    local result = Client:getWorkWebPage("101")
    check("getWorkWebPage: GET страницы книги",
        result.ok and captured[1] == Client.WEB .. "/work/101"
        and result.web ~= nil, captured[1])

    captured = {}
    Client.fetchWebPage = function()
        return '<html><script src="/.well-known/ddos-guard/js-challenge/view.js"></script></html>', nil
    end
    result = Client:getWorkWebPage("101")
    check("getWorkWebPage: заглушка DDoS-Guard → понятная ошибка",
        not result.ok and tostring(result.error):find("DDoS%-Guard") ~= nil, tostring(result.error))

    captured = {}
    Client.fetchWebPage = function(_, url)
        captured[#captured + 1] = url
        return "<html>series</html>", nil
    end
    result = Client:getCollectionPage("6137", 2)
    check("getCollectionPage: страница 2 → ?page=2",
        result.ok and captured[1] == Client.WEB .. "/collection/6137?page=2", captured[1])
    captured = {}
    result = Client:getCollectionPage("6137")
    check("getCollectionPage: без страницы — URL чистый",
        result.ok and captured[1] == Client.WEB .. "/collection/6137", captured[1])

    captured = {}
    Client.fetchWebPage = function(_, url)
        captured[#captured + 1] = url
        return "<html>following</html>", nil
    end
    result = Client:getFollowingPage("testauthor", 1)
    check("getFollowingPage: /u/{login}/following",
        result.ok and captured[1] == Client.WEB .. "/u/testauthor/following"
        and result.page ~= nil, captured[1])
    captured = {}
    Client.fetchWebPage = function(_, url)
        captured[#captured + 1] = url
        return "<html>library</html>", nil
    end
    result = Client:getUserLibrary("testauthor", "reading")
    check("getUserLibrary: /u/{login}/library?tab=reading",
        result.ok and captured[1] == Client.WEB .. "/u/testauthor/library?tab=reading", captured[1])

    captured = {}
    Client.getJSON = function(_, url)
        captured[#captured + 1] = url
        return { ok = true, data = { isSuccessful = true, data = {
            totalCount = 6016, readingCount = 3549, savedCount = 1018,
            finishedCount = 1449, dislikedCount = 547 } } }
    end
    result = Client:getWorkStats("101")
    check("getWorkStats: публичный запрос вкладки «Статистика»",
        result.ok and captured[1] == Client.WEB .. "/work/work-stats?workId=101"
        and result.stats.library_count == 6016 and result.stats.reading_count == 3549
        and result.stats.saved_count == 1018 and result.stats.finished_count == 1449
        and result.stats.disliked_count == 547, captured[1])
    Client.getJSON = function()
        return { ok = true, data = { isSuccessful = false, messages = { "нет" } } }
    end
    result = Client:getWorkStats("101")
    check("getWorkStats: отказ сайта → ошибка без исключения",
        not result.ok and result.error ~= nil, tostring(result.error))

    captured = {}
    Client.getJSON = function(_, url)
        captured[#captured + 1] = url
        return { ok = true, data = {
            { id = 101, title = "Первая", inLibraryState = "Reading" },
            { id = 102, title = "Вторая", inLibraryState = nil },
        } }
    end
    result = Client:getWorkMetaInfoBatch({ "101", 102 })
    check("getWorkMetaInfoBatch: ids[0]/ids[1] в URL, карты по строковому id",
        result.ok and captured[1] == Client.API .. "/v1/work/meta-info?ids[0]=101&ids[1]=102"
        and result.works["101"].inLibraryState == "Reading" and result.works["102"] ~= nil,
        captured[1])
    result = Client:getWorkMetaInfoBatch({})
    check("getWorkMetaInfoBatch: без id — отказ без запроса",
        not result.ok and #captured == 1, tostring(result.error))

    Client.fetchWebPage, Client.getJSON, Client.ensureApiToken =
        orig_webpage, orig_json, orig_token
end

-- ------------------------------------------------------------------

group("Размер в двух форматах (к/м зн. + а.л., по требованию пользователя)")

do
    local function size_line(textLength)
        local items = plugin:buildBookInfoItems({
            work_id = "801", lib_work = { id = 801, title = "Размерная" },
            view = { id = 801 }, details = { textLength = textLength },
        })
        for _, item in ipairs(items) do
            local text = tostring(item.text)
            if text:find("Размер: ", 1, true) then return text end
        end
        return nil
    end
    -- диапазоны из требования: 1…999 как есть; 1000… → «1,00к…» и «1,00м…»
    -- с сотыми через запятую (как у а.л., требование 2026-12: «405,00к зн.
    -- (10,12 а.л.)» нагляднее целых тысяч); второй формат — а.л.
    check("500 зн. — как есть", (size_line(500) or ""):find("Размер: 500 зн.", 1, true) ~= nil,
        tostring(size_line(500)))
    check("999 зн. — как есть", (size_line(999) or ""):find("Размер: 999 зн.", 1, true) ~= nil,
        tostring(size_line(999)))
    check("1000 → 1,00к зн.", (size_line(1000) or ""):find("Размер: 1,00к зн.", 1, true) ~= nil,
        tostring(size_line(1000)))
    check("12345 → 12,35к зн.", (size_line(12345) or ""):find("Размер: 12,35к зн.", 1, true) ~= nil,
        tostring(size_line(12345)))
    check("405000 → 405,00к зн. (10,12 а.л.)",
        size_line(405000) == "Размер: 405,00к зн. (10,12 а.л.)", tostring(size_line(405000)))
    check("999949 → 999,95к зн. (граница перед м)",
        (size_line(999949) or ""):find("999,95к зн.", 1, true) ~= nil, tostring(size_line(999949)))
    check("999999 → 1,00м зн. (без «1000,00к»)",
        (size_line(999999) or ""):find("Размер: 1,00м зн.", 1, true) ~= nil,
        tostring(size_line(999999)))
    check("1000000 → 1,00м зн.", (size_line(1000000) or ""):find("Размер: 1,00м зн.", 1, true) ~= nil,
        tostring(size_line(1000000)))
    check("123456789 → 123,46м зн.", (size_line(123456789) or ""):find("Размер: 123,46м зн.", 1, true) ~= nil,
        tostring(size_line(123456789)))
    -- оба формата в одной строке на точном значении
    check("оба формата: 160000 → «160,00к зн. (4,00 а.л.)»",
        size_line(160000) == "Размер: 160,00к зн. (4,00 а.л.)", tostring(size_line(160000)))
    -- оглавление: размер главы в человеко-читаемом виде
    local toc_items = plugin:buildBookTOCItems({
        work_id = "802",
        details = { chapters = { { id = 1, title = "Глава 1", textLength = 8000 } } },
    })
    check("оглавление: размер главы «8,00к зн.»",
        tostring(toc_items[1].text):find("8,00к зн.", 1, true) ~= nil, tostring(toc_items[1].text))
end

group("Разбивка длинных строк «О книге» (по строке на факт, без подменю)")

do
    local info_items = plugin:buildBookInfoItems({
        work_id = "810", lib_work = { id = 810, title = "Строки" },
        view = { id = 810, lastReadTime = "2026-01-02T10:00:00Z", lastChapterProgress = 37.5 },
        details = { likeCount = 5, commentCount = 7, collectionCount = 2,
            textLength = 123456, tags = { "а", "б", "в", "г", "д" } },
        web = { views = 10, published_time = "2026-03-01T10:00:00Z" },
        stats = { library_count = 1, reading_count = 2, saved_count = 3, finished_count = 4 },
    })
    local texts, joined_found = {}, false
    for _, item in ipairs(info_items) do
        local text = tostring(item.text)
        if text:find(" • ", 1, true) then joined_found = true end
        texts[#texts + 1] = text
    end
    local all = table.concat(texts, "\n")
    check("страница книги: ни одной объединённой строки «•»", not joined_found, all)
    check("страница книги: счётчики — по строке на факт",
        all:find("Нравится: 5", 1, true) ~= nil and all:find("Комментарии: 7", 1, true) ~= nil
        and all:find("В подборках: 2", 1, true) ~= nil and all:find("Просмотры: 10", 1, true) ~= nil, all)
    check("страница книги: статистика чтения — по строке на факт",
        all:find("Статистика чтения — в библиотеках: 1", 1, true) ~= nil
        and all:find("\nчитают: 2", 1, true) ~= nil and all:find("\nотложено: 3", 1, true) ~= nil
        and all:find("\nпрочитано: 4", 1, true) ~= nil, all)
    check("страница книги: чтение — по строке на факт",
        all:find("Последнее чтение: 02.01.2026", 1, true) ~= nil
        and all:find("Прогресс на сервере: 37%", 1, true) ~= nil, all)
    check("страница книги: теги в несколько строк (по три)",
        all:find("Теги: а, б, в", 1, true) ~= nil and all:find("\nг, д", 1, true) ~= nil, all)
end

group("Кнопки «Назад» и «На главную» в каждом меню")

do
    plugin:showMainMenu()
    local root_texts = {}
    for _, item in ipairs(plugin._menu_widget.item_table) do
        root_texts[#root_texts + 1] = tostring(item.text)
    end
    local root_all = table.concat(root_texts, "\n")
    check("корень: «Закрыть Author.Today», кнопки «На главную» нет",
        root_texts[1] == "Закрыть Author.Today" and root_all:find("На главную", 1, true) == nil,
        root_all)
    plugin:openSubmenu("Тестовое подменю", function()
        return { infoItem("строка") }
    end)
    local sub_texts = {}
    for _, item in ipairs(plugin._menu_widget.item_table) do
        sub_texts[#sub_texts + 1] = tostring(item.text)
    end
    check("подменю: «← Назад» и «На главную»",
        sub_texts[1] == "← Назад" and sub_texts[2] == "На главную",
        table.concat(sub_texts, "\n"))
    plugin:closeMenu()
end

group("Меню книги: полный список действий в любом списке")

do
    local items = plugin:buildLibraryWorkItems({ id = 907, title = "Полное меню",
        inLibraryState = "Reading" })
    local texts = {}
    for _, item in ipairs(items) do texts[#texts + 1] = tostring(item.text) end
    local all = table.concat(texts, "\n")
    check("меню книги: кнопка описания — ровно «О книге: подробная страница»",
        all:find("О книге: подробная страница", 1, true) ~= nil
        and all:find("данные, оглавление", 1, true) == nil, all)
    check("меню книги: переход к автору", all:find("Перейти к автору", 1, true) ~= nil, all)
    check("меню книги: переход к циклу", all:find("Перейти к циклу (серии)", 1, true) ~= nil, all)
    check("меню книги: переход к подборкам книги",
        all:find("Подборки, в которые входит книга", 1, true) ~= nil, all)
    check("меню книги: смена полки с текущим значением",
        all:find("Изменить полку: читаю", 1, true) ~= nil, all)
    check("меню книги: отметка синхронизации и скачивание",
        all:find("Отметить для синхронизации", 1, true) ~= nil
        and all:find("Скачать книгу", 1, true) ~= nil, all)
end

do
    -- скачанная книга: то же полное меню плюс открыть/настройки/удалить
    local path = Storage:tmpRoot() .. "/at_test_908.fb2"
    local f = io.open(path, "wb") f:write("fb2") f:close()
    Storage:saveWork({ id = "908", title = "Скачанная", author = "Тест Автор",
        path = path, in_library_state = "Reading" }, true)
    local items = plugin:buildDownloadedWorkItems(Storage:getWork("908"))
    local texts = {}
    for _, item in ipairs(items) do texts[#texts + 1] = tostring(item.text) end
    local all = table.concat(texts, "\n")
    check("меню скачанной книги: полный список действий",
        all:find("О книге: подробная страница", 1, true) ~= nil
        and all:find("Перейти к автору", 1, true) ~= nil
        and all:find("Перейти к циклу (серии)", 1, true) ~= nil
        and all:find("Подборки, в которые входит книга", 1, true) ~= nil
        and all:find("Изменить полку: ", 1, true) ~= nil
        and all:find("Синхронизировать (обновить книгу)", 1, true) ~= nil
        and all:find("Открыть книгу", 1, true) ~= nil
        and all:find("Настройки книги", 1, true) ~= nil
        and all:find("Удалить", 1, true) ~= nil, all)
    Storage:removeWork("908")
    os.remove(path)
end

do
    -- подменю «Полка книги»: три полки сайта и снятие с библиотеки
    local shelf_items = plugin:buildWorkShelfItems("910")
    local texts = {}
    for _, item in ipairs(shelf_items) do texts[#texts + 1] = tostring(item.text) end
    local all = table.concat(texts, "\n")
    check("полка книги: три полки сайта и «убрать из библиотеки»",
        all:find("«Читаю»", 1, true) ~= nil and all:find("«Отложено»", 1, true) ~= nil
        and all:find("«Прочитанные»", 1, true) ~= nil
        and all:find("Убрать из библиотеки сайта", 1, true) ~= nil, all)
end

do
    -- окно подборки: кнопка автора и описание без авто-закрытия
    local state = {
        collection_id = 2, title = "С автором", rows = {},
        sort = "added_desc", page = 1, loaded_pages = 1,
        description = "Описание тестовой подборки.",
        author_login = "testauthor", author_name = "Тест Автор",
    }
    local items = plugin:buildCollectionItems(state)
    local texts = {}
    for _, item in ipairs(items) do texts[#texts + 1] = tostring(item.text) end
    local all = table.concat(texts, "\n")
    check("окно подборки: есть переход к автору подборки",
        all:find("Страница автора подборки — Тест Автор", 1, true) ~= nil, all)
    for _, item in ipairs(items) do
        if tostring(item.text):find("Описание подборки", 1, true) then
            stub_uimanager._window_stack = {}
            item.callback()
            local shown = stub_uimanager._window_stack[#stub_uimanager._window_stack]
            check("описание подборки: окно без таймаута — не исчезает само",
                shown ~= nil and shown.text ~= nil and shown.timeout == nil,
                tostring(shown and shown.timeout))
        end
    end
end

group("Lossless: \\uXXXX-эскейпы и emojione-смайлы")

do
    local html_reader = [==[workId: 623310,
        workForm: "Tale",
        authorName: 'Александр \u0027\u0027Котобус\u0027\u0027 Горбов',
        workTitle: "\u0425\u0442\u043E\u043D\u044C \u043C\u043E\u0445\u043D\u0430\u0442\u044B\u0439",
        chapters: [{"id": 5962591, "title": "Глава 1", "textLength": 1000}]]==]
    local parsed = ATUtils.parseReaderIndex(html_reader)
    check("readerIndex: \\u0027 в имени автора декодирован («странные наборы символов» больше не попадают в имя файла)",
        parsed.authorName == "Александр ''Котобус'' Горбов", tostring(parsed.authorName))
    check("readerIndex: название с \\uXXXX декодировано",
        parsed.workTitle == "Хтонь мохнатый", tostring(parsed.workTitle))
    check("extractJSField: одинарные кавычки тоже расшифровываются",
        ATUtils.extractJSField("a: 1, authorName: 'Иванов \\u0027Лёха\\u0027', b: 2", "authorName")
            == "Иванов 'Лёха'",
        tostring(ATUtils.extractJSField("a: 1, authorName: 'Иванов \\u0027Лёха\\u0027', b: 2", "authorName")))

    local smiley = "\240\159\153\130"  -- 🙂 U+1F642
    check("htmlToText: emojione-смайл заменён alt-текстом",
        ATWebParse.htmlToText('<p>Погода <img class="emojione" alt="'
            .. smiley .. '" src="/distCommon/emojione/assets/N/png/64/1f642.png"> хорошая</p>')
            == "Погода 🙂 хорошая")
    local nodes = ATHTMLParser.parse('<p><img class="emojione" alt="' .. smiley .. '" src="/e.png"></p>')
    check("ATHTMLParser: emojione → текстовый узел",
        type(nodes[1].childNodes[1]) == "string" and nodes[1].childNodes[1] == smiley,
        tostring(type(nodes[1] and nodes[1].childNodes and nodes[1].childNodes[1])))
    local nodes2 = ATHTMLParser.parse('<p><img src="https://x/y.jpg"></p>')
    check("ATHTMLParser: обычная картинка не превращается в текст",
        type(nodes2[1].childNodes[1]) == "table" and nodes2[1].childNodes[1].name == "IMG")
    local ann = FB2Builder:buildAnnotation('<p>Ура <img class="emojione" alt="' .. smiley .. '" src="/e.png"></p>')
    local ann_xml = ann and ann:xml() or ""
    check("FB2: аннотация с emojione сохраняет смайл, картинка не подставляется",
        ann_xml:find(smiley, 1, true) ~= nil and ann_xml:find("<image", 1, true) == nil, ann_xml)
end

group("Синхронизация: пропуск неизменённых книг (lastModificationTime)")

do
    local Client = require("AuthorTodayClient")
    local orig = {
        details = Client.getWorkDetails, fb2 = Client.downloadWorkFB2,
        reader = Client.fetchReaderPage, chapter = Client.fetchChapter,
        image = Client.downloadImage,
    }
    local calls = { fb2 = 0, chapters = 0 }
    local remote_stamp = "2026-11-30T02:00:17.357Z"
    local function stub_details(_, id)
        return { ok = true, details = {
            id = tonumber(id), title = "Серверная книга", authorFIO = "Тест Автор",
            workForm = "Novel", tags = {}, lastModificationTime = remote_stamp,
            chapters = { { id = 11, title = "Глава 1", textLength = 1000 } },
        } }
    end
    Client.ensureApiToken = function() return { ok = true } end
    Client.getWorkDetails = stub_details
    Client.downloadWorkFB2 = function(_, _, without_images)
        calls.fb2 = calls.fb2 + 1
        return { ok = true, data = "<?xml version=\"1.0\"?><FictionBook>серверная fb2</FictionBook>" }
    end
    Client.fetchChapter = function()
        calls.chapters = calls.chapters + 1
        return { ok = true, html = "<p>глава</p>" }
    end
    Client.downloadImage = function() return { ok = false, error = "no images" } end

    -- файл прошлой синхронизации (настоящий, чтобы проверка «файл на месте» прошла)
    local prev_path = Storage:tmpRoot() .. "/at_test_991_prev.fb2"
    local f = io.open(prev_path, "wb") f:write("fb2") f:close()
    Storage:saveWork({
        id = "991", title = "Серверная книга", author = "Тест Автор",
        path = prev_path, server_built = true, chapters = {},
        server_without_images = true,
        last_modification_time = "2026-11-30T02:00:17.357Z",
    }, true)

    local stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    local ok, err = plugin:syncOneWork({ id = "991", title = "Серверная книга" }, stats)
    check("неизменённая книга не скачивается заново (счёт «без изменений»)",
        ok and stats.unchanged == 1 and calls.fb2 == 0 and calls.chapters == 0,
        ("ok=%s unchanged=%s fb2=%s err=%s"):format(tostring(ok),
            tostring(stats.unchanged), tostring(calls.fb2), tostring(err)))

    -- изменившаяся дата изменения — книга качается
    remote_stamp = "2026-12-01T00:00:00.0000000Z"
    stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    ok, err = plugin:syncOneWork({ id = "991", title = "Серверная книга" }, stats)
    check("изменившаяся книга скачивается (счёт «обновлено»)",
        ok and stats.updated == 1 and calls.fb2 == 1,
        ("ok=%s updated=%s fb2=%s err=%s"):format(tostring(ok),
            tostring(stats.updated), tostring(calls.fb2), tostring(err)))
    local manifest = Storage:getWork("991")
    check("манифест обновлённой книги хранит lastModificationTime",
        manifest ~= nil and manifest.last_modification_time == "2026-12-01T00:00:00.0000000Z",
        tostring(manifest and manifest.last_modification_time))
    check("манифест хранит параметр withoutImages серверной FB2",
        manifest ~= nil and manifest.server_without_images == true)

    -- \uXXXX-артефакт старой версии в манифесте — принудительная перекачка
    remote_stamp = "2026-11-30T02:00:17.357Z"
    Storage:saveWork({
        id = "992", title = "Серверная книга", path = prev_path,
        author = "Александр \\u0027\\u0027Котобус\\u0027\\u0027 Горбов",
        server_built = true, chapters = {}, server_without_images = true,
        last_modification_time = "2026-11-30T02:00:17.357Z",
    }, true)
    stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    ok, err = plugin:syncOneWork({ id = "992", title = "Серверная книга" }, stats)
    check("манифест с \\uXXXX-артефактами перекачивается (чистое имя файла)",
        ok and stats.updated == 1 and calls.fb2 == 2,
        ("ok=%s updated=%s fb2=%s err=%s"):format(tostring(ok),
            tostring(stats.updated), tostring(calls.fb2), tostring(err)))

    -- собранная из глав книга без даты (cookie-режим) и без новых глав — пропуск
    local prev2_path = Storage:tmpRoot() .. "/at_test_993_prev.fb2"
    f = io.open(prev2_path, "wb") f:write("fb2") f:close()
    Storage:saveWork({
        id = "993", title = "Книга из глав", author = "Тест Автор",
        path = prev2_path, chapters = { { id = 21, title = "Глава 1" } },
        built_add_cover = true, built_add_images = false,
        last_modification_time = "2026-11-30T02:00:17.357Z",
    }, true)
    Client.getWorkDetails = function() return { ok = false, error = "нет API" } end
    Client.fetchReaderPage = function(_, id)
        -- cookie-режим: страница ридера без дат изменения книги
        return { ok = true, html = [==[workId: 993,
            workForm: "Novel",
            authorName: 'Тест Автор',
            workTitle: "Книга из глав",
            chapters: [{"id": 21, "title": "Глава 1", "textLength": 1000}]]==] }
    end
    stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0 }
    ok, err = plugin:syncOneWork({ id = "993", title = "Книга из глав" }, stats)
    check("книга из глав без новых глав не пересобирается (счёт «без изменений»)",
        ok and stats.unchanged == 1 and calls.fb2 == 2 and calls.chapters == 0,
        ("ok=%s unchanged=%s fb2=%s err=%s"):format(tostring(ok),
            tostring(stats.unchanged), tostring(calls.fb2), tostring(err)))

    -- юнит-проверки workUnchangedSince (файл пересоздаём: предыдущие прогоны
    -- могли удалить его при переименовании скачанной книги)
    f = io.open(prev_path, "wb") f:write("fb2") f:close()
    local details_u = { lastModificationTime = "2026-11-30T02:00:17.357Z" }
    local prev_u = { path = prev_path, last_modification_time = "2026-11-30T02:00:17.357Z",
        server_built = true, server_without_images = true }
    check("workUnchangedSince: равные даты → пропуск",
        plugin:workUnchangedSince(prev_u, details_u, true, "incremental", true, false) == true)
    check("workUnchangedSince: сервер новее → скачать",
        plugin:workUnchangedSince(prev_u, { lastModificationTime = "2026-12-01T00:00:00Z" },
            true, "incremental", true, false) == false)
    check("workUnchangedSince: полная перекачка → скачать",
        plugin:workUnchangedSince(prev_u, details_u, true, "full", true, false) == false)
    check("workUnchangedSince: файл удалён → скачать",
        plugin:workUnchangedSince({ path = "/tmp/at_no_such_file.fb2",
            last_modification_time = "2026-11-30T02:00:17.357Z", server_without_images = true },
            details_u, true, "incremental", true, false) == false)
    check("workUnchangedSince: сменились настройки картинок → скачать",
        plugin:workUnchangedSince(prev_u, details_u, true, "incremental", true, true) == false)

    -- очистка
    Storage:removeWork("991") Storage:removeWork("992") Storage:removeWork("993")
    pcall(os.remove, prev_path) pcall(os.remove, prev2_path)
    local written = Storage:getWork("991")
    if written and written.path then pcall(os.remove, written.path) end
    written = Storage:getWork("992")
    if written and written.path then pcall(os.remove, written.path) end
    Client.getWorkDetails, Client.downloadWorkFB2 = orig.details, orig.fb2
    Client.fetchReaderPage, Client.fetchChapter, Client.downloadImage =
        orig.reader, orig.chapter, orig.image
end

-- ------------------------------------------------------------------

group("Обход всех пунктов всех меню на живых страницах сайта (аудит зависаний)")

--[[
Регрессия «зависание на „Описание подборки (показать)“» (2026-12): окно
длинного текста без height уводит InfoMessage в автоподбор шрифта KOReader'а
(кадр выше экрана, перевёрстка на каждый шаг) — на части сборок это зависало
интерфейс до принудительного закрытия. Обходчик имитирует читателя: проходит
по всем меню (включая окна подборки/цикла/автора) на живых страницах сайта
(скачаны браузерным UA с куками пользователя), выбирает КАЖДЫЙ пункт и
проверяет: (а) ни один колбэк не падает и меню строится без ошибок;
(б) любой диалог длинного текста (>250 зн.) показывается в скроллируемом
окне с height; (в) описание живой подборки — lossless (без HTML/сущностей).
Подменяется только сеть (fetchWebPage → фикстуры); парсеры, построители и
колбэки — боевые. Сеть в заглушках не блокирует, «зависание» здесь = ошибка
или диалог без height.
]]

-- (а) Регрессия зависания БЕЗ сети: длинный текст описания обязан показываться
-- в скроллируемом окне с height (InfoMessage без height зависал интерфейс).
do
    local long_desc = ("Подборка с очень длинным описанием. "):rep(120)
    local items = plugin:buildCollectionItems({
        collection_id = 1, title = "Тестовая подборка", description = long_desc,
        rows = {}, tags = { "тег1", "тег2" }, sort = "added_desc", loaded_pages = 0,
    })
    local desc_item
    for _, item in ipairs(items) do
        if tostring(item.text) == "Описание подборки (показать)" then desc_item = item end
    end
    local ok, err = pcall(desc_item and desc_item.callback or function() end)
    local dialog = stub_uimanager._window_stack[#stub_uimanager._window_stack]
    check("регрессия зависания: описание — скроллируемое окно (height задан)",
        ok and type(dialog) == "table" and dialog.height ~= nil
            and type(dialog.text) == "string" and #dialog.text > 1000,
        tostring(type(dialog) == "table" and dialog.height or (err or "height нет")))
    stub_uimanager._window_stack = {}
end

do
    -- порядок важен: первое совпадение подстроки выигрывает (от частного к общему)
    local live_pages = {
        { key = "/work/series/29112",          fixture = "web_series_page_live.html" },
        { key = "/work/389803/collections",    fixture = "web_work_collections_live.html" },
        { key = "/work/623310",                fixture = "web_work_page_nocycle_live.html" },
        { key = "/work/389803",                fixture = "web_work_page_live.html" },
        { key = "/collection/8340",            fixture = "web_collection_page_live.html" },
        { key = "ATimur/series",               fixture = "web_author_series_live.html" },
        { key = "ATimur/works",                fixture = "web_author_works_live.html" },
        { key = "/u/ATimur",                   fixture = "web_author_page_live.html" },
        { key = "pmisha1991/library",          fixture = "web_library_page_live.html" },
        { key = "pmisha1991/following",        fixture = "web_following_page_live.html" },
        { key = "pmisha1991/collections",      fixture = "web_user_collections_live.html" },
        { key = "pmisha1991/user-collections", fixture = "web_user_collections_live.html" },
    }
    -- Фикстуры *_live.html — личные страницы пользователя (библиотека, подписки),
    -- в git не публикуются: без них живая часть группы пропускается (проверки (а)
    -- и все остальные группы работают и без них).
    local fixtures_ok = true
    for _, entry in ipairs(live_pages) do
        local file = io.open("tests/fixtures/" .. entry.fixture, "rb")
        if not file then fixtures_ok = false else file:close() end
    end
    if not fixtures_ok then
        print("  (обходчик: живые фикстуры *_live.html отсутствуют — живая часть группы пропущена)")
    else
    local Client = require("AuthorTodayClient")
    local orig_fetch_web = Client.fetchWebPage
    Client.fetchWebPage = function(_, url)
        local u = tostring(url)
        for _, entry in ipairs(live_pages) do
            if u:find(entry.key, 1, true) then
                return readFile("tests/fixtures/" .. entry.fixture)
            end
        end
        return nil, "обходчик: страница не заглушена: " .. u
    end
    -- вход «по кукам» без сети: логин известен заранее
    Storage:write("user_login", "pmisha1991")
    Storage:write("user_name", "pmisha1991")
    Storage:write("web_mode", true)
    Storage:write("library_cache", nil)
    plugin._lib = nil

    local walk = { selected = 0, menus = 0, errors = {}, visited = {} }
    local MAX_DEPTH = 6

    local function currentItems()
        local menu = plugin._menu_widget
        if menu and type(menu.item_table) == "table" then return menu.item_table end
        return nil
    end

    local function noteError(context, message)
        walk.errors[#walk.errors + 1] = context .. ": " .. tostring(message)
    end

    -- Диалоги длинного текста обязаны быть скроллируемыми (height задан):
    -- InfoMessage без height на тексте выше экрана — путь зависания 2026-12.
    -- Убираем показанные диалоги из стека заглушки, чтобы обход не переполнял его.
    local function checkLongDialogs(before_count)
        local stack = stub_uimanager._window_stack
        for index = before_count + 1, #stack do
            local widget = stack[index]
            local text = type(widget) == "table" and type(widget.text) == "string"
                and widget.text or nil
            if text and #text > 250 then
                walk.visited[#walk.visited + 1] = "диалог " .. tostring(#text) ..
                    " зн., height=" .. tostring(widget.height ~= nil)
                if widget.height == nil then
                    noteError("диалог длинного текста", "InfoMessage без height (" ..
                        tostring(#text) .. " зн.): " .. text:sub(1, 60) .. "…")
                end
            end
        end
        for index = #stack, before_count + 1, -1 do table.remove(stack, index) end
    end

    local function scanMenu(depth, path)
        if depth > MAX_DEPTH then return end
        local items = currentItems()
        if not items then return end
        walk.menus = walk.menus + 1
        local stack_entry = plugin._menu_stack and plugin._menu_stack[#plugin._menu_stack]
        walk.visited[#walk.visited + 1] = (stack_entry and tostring(stack_entry.title) or path)
        -- падение построителя renderMenu превращает в пункт с ошибкой
        for _, item in ipairs(items) do
            if tostring(item.text or ""):find("Ошибка построения меню", 1, true) then
                noteError("построение меню " .. path, tostring(item.text))
            end
        end
        local level = #(plugin._menu_stack or {})
        for index = 1, #items do
            local snapshot = currentItems()
            local item = snapshot and snapshot[index] or nil
            -- навигационные пункты пропускаем: «Закрыть» закрывает плагин,
            -- «← Назад»/«На главную» сворачивают меню — каждый проверен
            -- отдельными тестами (группа «Кнопки „Назад“ и „На главную“»),
            -- а обходчику они гасят всю ветку на первом же пункте
            local nav_item = item and tostring(item.text or "")
            if item and type(item.callback) == "function"
                and nav_item ~= "← Назад" and nav_item ~= "На главную"
                and nav_item ~= "Закрыть Author.Today" then
                local dialogs_before = #stub_uimanager._window_stack
                local ok, err = pcall(item.callback)
                walk.selected = walk.selected + 1
                if not ok then
                    noteError("пункт «" .. tostring(item.text) .. "» (" .. path .. ")", err)
                    plugin:closeMenu()
                    return
                end
                checkLongDialogs(dialogs_before)
                local stack_now = #(plugin._menu_stack or {})
                if stack_now == 0 then
                    return -- плагин закрыт этим пунктом
                end
                if stack_now > level then
                    -- открылось подменю — уйти вглубь и вернуться
                    scanMenu(depth + 1, path .. " > " .. tostring(item.text))
                    if #(plugin._menu_stack or {}) < level then return end -- «На главную»
                    plugin:popMenu()
                elseif stack_now < level then
                    return -- пункт свернул меню (например «На главную») — таблица устарела
                end
                -- stack_now == level: диалог или refreshMenu — продолжаем по индексам
            end
        end
    end

    -- 1) Живая подборка 8340 — точка зависания: окно, описание, обход всех пунктов.
    plugin:showMainMenu()
    plugin:openCollectionWindow(8340)
    local coll_items = currentItems() or {}
    local coll_texts = {}
    for _, item in ipairs(coll_items) do coll_texts[#coll_texts + 1] = tostring(item.text) end
    local coll_text = table.concat(coll_texts, "\n")
    check("живая подборка 8340: заголовок «Да здравствует новый монстр»",
        coll_text:find("Да здравствует новый монстр", 1, true) ~= nil, coll_text:sub(1, 160))
    check("живая подборка 8340: «Описание подборки (показать)» на месте",
        coll_text:find("Описание подборки (показать)", 1, true) ~= nil, coll_text:sub(1, 160))
    check("живая подборка 8340: 20 книг на первой странице",
        coll_text:find("Книг загружено: 20", 1, true) ~= nil, coll_text:sub(1, 160))
    check("живая подборка 8340: кнопка автора подборки (Timur2000)",
        coll_text:find("Timur2000", 1, true) ~= nil, coll_text:sub(1, 160))
    local desc_item
    for _, item in ipairs(coll_items) do
        if tostring(item.text) == "Описание подборки (показать)" then desc_item = item end
    end
    local dialogs_before = #stub_uimanager._window_stack
    local desc_ok, desc_err = pcall(desc_item and desc_item.callback or function() end)
    local dialog = stub_uimanager._window_stack[#stub_uimanager._window_stack]
    check("описание подборки: колбэк без ошибки", desc_ok, tostring(desc_err))
    check("описание подборки: диалог скроллируемый (height задан) — регрессия зависания",
        type(dialog) == "table" and dialog.height ~= nil,
        tostring(type(dialog) == "table" and dialog.height or "height нет"))
    check("описание подборки: текст lossless — без HTML и сущностей, живое содержание",
        type(dialog) == "table" and type(dialog.text) == "string"
            and #dialog.text > 1000
            and dialog.text:find("<p>", 1, true) == nil
            and dialog.text:find("&quot;", 1, true) == nil
            and dialog.text:find("Подборка книг с героями, попавшими в тела злодеев", 1, true) ~= nil,
        type(dialog) == "table" and type(dialog.text) == "string" and dialog.text:sub(1, 80) or "нет текста")
    stub_uimanager._window_stack = {}
    scanMenu(2, "Подборка 8340")
    plugin:closeMenu()

    -- 2) Живой цикл 29112 и автор ATimur — окна строятся и обходятся.
    plugin:showMainMenu()
    plugin:openCycleWindow(29112)
    local cycle_items = currentItems() or {}
    local cycle_text = {}
    for _, item in ipairs(cycle_items) do cycle_text[#cycle_text + 1] = tostring(item.text) end
    check("живой цикл 29112: окно «Шин Кён» построено",
        table.concat(cycle_text, "\n"):find("Шин Кён", 1, true) ~= nil,
        table.concat(cycle_text, "\n"):sub(1, 160))
    scanMenu(2, "Цикл 29112")
    plugin:closeMenu()

    plugin:showMainMenu()
    plugin:openAuthorWindow("ATimur")
    local author_title = plugin._menu_stack and plugin._menu_stack[#plugin._menu_stack]
    check("живой автор ATimur: окно «Автор — Timur2000» построено",
        author_title and tostring(author_title.title) == "Автор — Timur2000",
        tostring(author_title and author_title.title))
    scanMenu(2, "Автор ATimur")
    plugin:closeMenu()

    -- 3) Полный обход от главного меню: каждый пункт каждого меню.
    plugin:showMainMenu()
    scanMenu(1, "Главное")
    plugin:closeMenu()

    check("обход меню: ни одной ошибки построения и колбэков", #walk.errors == 0,
        table.concat(walk.errors, "\n"))
    print(string.format("  (обходчик: окон %d, пунктов выбрано %d)", walk.menus, walk.selected))
    check("обход меню: посещено достаточно окон", walk.menus >= 12, tostring(walk.menus))
    check("обход меню: выбрано достаточно пунктов", walk.selected >= 60, tostring(walk.selected))
    check("обход меню: посещено окно живой подборки",
        table.concat(walk.visited, "\n"):find("Да здравствует новый монстр", 1, true) ~= nil, "")
    check("обход меню: все длинные диалоги скроллируемые (height)",
        not table.concat(walk.visited, "\n"):find("height=false", 1, true),
        table.concat(walk.visited, "\n"):sub(1, 200))

    -- очистка
    Client.fetchWebPage = orig_fetch_web
    Storage:write("web_mode", nil)
    Storage:write("user_name", nil)
    Storage:write("user_login", nil)
    Storage:write("library_cache", nil)
    Storage:write("library_api_sync", nil)
    plugin._lib = nil
    end -- fixtures_ok
end

-- ------------------------------------------------------------------

print(string.format("\nИтого: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
