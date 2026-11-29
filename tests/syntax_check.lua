-- Проверка синтаксиса всех модулей плагина (компиляция без выполнения)
local files = {
    "ATUtils.lua",       -- включает JSON-кодек (бывший ATJson.lua) и decodeEntities
    "ATHTMLParser.lua",
    "ATWebParse.lua",
    "ATImageConv.lua",
    "HTML2FB2Lib.lua",
    "AuthorTodayStorage.lua",
    "AuthorTodayClient.lua",
    "AuthorTodayFB2.lua",
    "main.lua",
    "_meta.lua",
}
local failed = 0
for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    if chunk then
        print("  OK    " .. f)
    else
        failed = failed + 1
        print("  FAIL  " .. f .. ": " .. tostring(err))
    end
end
if failed > 0 then os.exit(1) end
print("Все модули компилируются без ошибок.")
