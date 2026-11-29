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
    return { screen = { getSize = function() return { w = 600, h = 800 } end } }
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

print(string.format("\nИтого: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
