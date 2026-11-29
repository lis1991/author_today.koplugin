--[[
run_tests.lua — простой тестовый раннер плагина author_today.koplugin (без зависимостей).

Запуск из корня репозитория (или из tests/):
    lua tests/run_tests.lua
    luajit tests/run_tests.lua

Тесты чистой логики выполняются на реальных данных:
  - расшифровка главы против эталона, снятого с author.today (tests/fixtures);
  - разбор страницы /reader/{id} (app.init readerIndex);
  - парсер HTML и сборка FB2 (сохранение текста внутри <span>, обложка, картинки);
  - инкрементальный diff глав;
  - cookie-файл (Netscape/JSON) и карточки страницы библиотеки.
]]

local function setup_package_path()
    local here = arg and arg[0] or "tests/run_tests.lua"
    local root = here:match("^(.*)tests[/\\]run_tests%.lua$") or ""
    if root == "" then root = "./" end
    package.path = root .. "?.lua;" .. root .. "tests/?.lua;" .. package.path
end

setup_package_path()

local ATUtils = require("ATUtils")
local ATHTMLParser = require("ATHTMLParser")
local ATWebParse = require("ATWebParse")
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

group("Прочее")

check("safeFilename", ATUtils.safeFilename('Книга: "Т" *1* ?') == "Книга_ _Т_ _1_ _")
check("safeFilename trims dots", ATUtils.safeFilename("..name..") == "name")
check("chapterCachePath", ATUtils.chapterCachePath("/books", 12, 34) == "/books/12/34.html")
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

-- ------------------------------------------------------------------

print(string.format("\nИтого: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
