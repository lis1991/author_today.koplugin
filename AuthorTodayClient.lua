--[[
AuthorTodayClient.lua — HTTP-клиент Author.Today для плагина author_today.koplugin.

Работа с сервисом построена по образцу:
  - веб-ридер https://author.today/reader/{workId}/chapter?id={chapterId} —
    JSON с зашифрованным текстом главы и ключом в заголовке reader-secret
    (порт логики AuthorTodayExtractor by Ox90, MIT);
  - мобильный API https://api.author.today (Bearer-токен):
    /v1/account/login-by-password, /v1/account/current-user,
    /v1/account/user-library?page=&pageSize=, /v1/work/{id}/details,
    /v1/account/refresh-token;
  - обмен токена на веб-cookie: GET /account/login-cookie-by-token?token=...

Поддерживаются три способа входа: логин+пароль (включая 2FA-код из письма),
ручной ввод Bearer-токена и вход по cookie-файлу — выгрузка кук author.today
из браузера (расширения «Get cookies.txt»/«EditThisCookie»). В cookie-режиме
токен API не нужен: полки читаются со страниц /u/{login}/library (ATWebParse),
userId для расшифровки — из app.init("profileLibrary", …), главы скачиваются
веб-эндпоинтами с кукой LoginCookie. Между запросами выдерживается пауза
(request_delay, по умолчанию 0.8 c) — сервис ограничивает частоту обращений.
]]

-- Общие KOReader-модули: логгер — из ATUtils (единая заглушка вне KOReader);
-- socketutil/ffi/util — необязательные, с локальными заглушками.
local ATUtils = require("ATUtils")
local logger = ATUtils.logger
local socketutil_ok, socketutil = pcall(require, "socketutil")
local ffiutil_ok, ffiutil = pcall(require, "ffi/util")
if not ffiutil_ok then ffiutil = { sleep = function(s) end } end

local https = require("ssl.https")
local ltn12 = require("ltn12")

local ATWebParse = require("ATWebParse")
local ATImageConv = require("ATImageConv")
local Storage = require("AuthorTodayStorage")

local AuthorTodayClient = {
    WEB = "https://author.today",
    API = "https://api.author.today",
    WEB_JAR_KEY = "https://author.today",  -- ключ jar куки для сайта (domainOf(WEB))
    USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    REQUEST_RETRIES = 3,
    LIBRARY_PAGE_SIZE = 20,
    LIBRARY_MAX_PAGES = 60,
    LIBRARY_WEB_MAX_PAGES = 40,  -- ~30 книг на страницу сайта
}

-- ------------------------------------------------------------------
-- HTTP-ядро
-- ------------------------------------------------------------------

AuthorTodayClient.cookies = nil   -- domain -> { name = value }
AuthorTodayClient._last_request = nil

function AuthorTodayClient:_loadCookies()
    if self.cookies == nil then
        self.cookies = Storage:read("cookies") or {}
    end
    return self.cookies
end

function AuthorTodayClient:_persistCookies()
    Storage:write("cookies", self.cookies or {})
end

-- Разбор строки Set-Cookie (LuaSec склеивает несколько заголовков через ", ").
-- Возвращает список { name = ..., value = ... }.
local function parseSetCookie(set_cookie_value)
    local parts = {}
    local in_expires, buffer = false, ""
    for part in set_cookie_value:gmatch("[^,;]+") do
        local trimmed = part:match("^%s*(.-)%s*$")
        if trimmed:lower():find("^expires=") then
            in_expires = true
            buffer = trimmed
        elseif in_expires then
            buffer = buffer .. "," .. trimmed
            if trimmed:find(" ") then
                parts[#parts + 1] = buffer
                in_expires, buffer = false, ""
            end
        else
            parts[#parts + 1] = trimmed
        end
    end
    if buffer ~= "" then parts[#parts + 1] = buffer end

    local params = { domain = true, expires = true, httponly = true, ["max-age"] = true,
        partioned = true, path = true, samesite = true, secure = true }
    local cookies, current = {}, nil
    for _, part in ipairs(parts) do
        local name, value = part:match("([^=]+)=?(.*)")
        name = name and ATUtils.trim(name) or part
        if value ~= nil and value ~= "" and not params[name:lower()] then
            if current then cookies[#cookies + 1] = current end
            current = { name = name, value = ATUtils.trim(value) }
        end
    end
    if current then cookies[#cookies + 1] = current end
    return cookies
end

local function domainOf(url)
    return url:match("^(https?://[^/]+)")
end

--[[
Выполняет запрос с телом-приёмником по умолчанию и возвращает
{ result, body }: result — ответ performRequest, body — собранная строка.
Общая обёртка для всех GET/POST-вызовов с текстовым ответом.
]]
function AuthorTodayClient:_fetchBody(opts)
    local sink, sink_table = ltn12.sink.table({})
    opts.sink = opts.sink or sink
    local result = self:performRequest(opts)
    return result, table.concat(sink_table or {})
end

function AuthorTodayClient:_sleepBeforeRequest()
    local delay = tonumber(Storage:read("request_delay")) or 0.8
    -- разрешение os.time() — 1 сек; пауза округляется вверх до целой секунды
    local wait = math.max(1, math.ceil(delay))
    if wait > 0 and self._last_request then
        local elapsed = os.time() - self._last_request
        if elapsed < wait then ffiutil.sleep(wait - elapsed) end
    end
    self._last_request = os.time()
end

--[[
Выполняет HTTPS-запрос с повторами, cookie и обработкой редиректов.
opts: { url, method, headers, body (строка), sink (ltn12), binary }
Возвращает { ok, status, headers, body? }.
]]
function AuthorTodayClient:performRequest(opts, attempt)
    attempt = attempt or 1
    self:_sleepBeforeRequest()

    local headers = {}
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    headers["User-Agent"] = headers["User-Agent"] or self.USER_AGENT

    local cookies = self:_loadCookies()[domainOf(opts.url)]
    if cookies and next(cookies) then
        local parts = {}
        for name, value in pairs(cookies) do parts[#parts + 1] = name .. "=" .. value end
        if parts[1] then headers["Cookie"] = table.concat(parts, "; ") end
    end

    if opts.body then
        headers["Content-Length"] = tostring(#opts.body)
    end

    local sink = opts.sink or ltn12.sink.table({})
    local request = {
        url = opts.url,
        method = opts.method or "GET",
        headers = headers,
        sink = sink,
        source = opts.body and ltn12.source.string(opts.body) or nil,
        protocol = "any",
        options = "all",
    }

    if socketutil_ok and socketutil.set_timeout then
        if opts.binary then
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        else
            socketutil:set_timeout(socketutil.DEFAULT_BLOCK_TIMEOUT, socketutil.DEFAULT_TOTAL_TIMEOUT)
        end
    end

    logger.dbg("author_today.koplugin: request", opts.method or "GET", opts.url)
    local response, status, response_headers = https.request(request)

    if socketutil_ok and socketutil.reset_timeout then socketutil:reset_timeout() end

    -- сохраняем cookie из ответа
    if type(response_headers) == "table" and response_headers["set-cookie"] then
        local domain = domainOf(opts.url)
        local jar = self:_loadCookies()
        jar[domain] = jar[domain] or {}
        for _, cookie in ipairs(parseSetCookie(response_headers["set-cookie"])) do
            jar[domain][cookie.name] = cookie.value
        end
        self:_persistCookies()
    end

    -- редиректы 301/302
    if (status == 301 or status == 302) and response_headers and response_headers.location then
        local location = response_headers.location
        if location:sub(1, 1) == "/" then
            location = domainOf(opts.url) .. location
        end
        if attempt < self.REQUEST_RETRIES then
            opts.url = location
            return self:performRequest(opts, attempt + 1)
        end
    end

    -- 401 от мобильного API: токен истёк. Cookie-режим — выдача нового
    -- токена по веб-сессии (/account/bearer-token), токен-режим — refresh.
    -- Повторяем запрос один раз, только если токен реально поменялся.
    if status == 401 and opts.url and opts.url:find(self.API, 1, true)
        and not opts.auth_retried and attempt <= self.REQUEST_RETRIES then
        local prepared = self:ensureApiToken()
        if prepared.ok and prepared.changed then
            opts.auth_retried = true
            return self:performRequest(opts, attempt + 1)
        end
    end

    if response == 1 then
        return { ok = status >= 200 and status < 300, status = status, headers = response_headers }
    end

    if attempt < self.REQUEST_RETRIES then
        ffiutil.sleep(1)
        return self:performRequest(opts, attempt + 1)
    end

    logger.err("author_today.koplugin: request failed", opts.url, tostring(status))
    return { ok = false, status = status, error = "Сеть недоступна или сервер не отвечает" }
end

function AuthorTodayClient:getJSON(url, headers)
    local result, body = self:_fetchBody({ url = url, headers = headers })
    if not result.ok then
        return { ok = false, status = result.status, error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, _, err = ATUtils.json.decode(body)
    if not decoded then
        -- страница с защитой DDoS-Guard приходит как HTML
        -- (литеральный поиск: «ddos-guard» без паттерн-эскейпа, см. ATWebParse)
        if body:find("ddos-guard", 1, true) or body:find("Just a moment", 1, true) then
            return { ok = false, error = "Запрос заблокирован защитой сайта (DDoS-Guard). Попробуйте позже." }
        end
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(err) }
    end
    return { ok = true, data = decoded, body = body }
end

-- ------------------------------------------------------------------
-- Авторизация
-- ------------------------------------------------------------------

function AuthorTodayClient:apiHeaders()
    local token = Storage:read("api_token")
    return {
        ["Authorization"] = token and token ~= "" and ("Bearer " .. token) or "Bearer guest",
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json",
    }
end

-- Сохраняет данные пользователя после успешного входа (общий шаг для
-- всех способов входа). login — имя входа сайта (для адресов /u/{login}),
-- оно же user_name в cookie-режиме.
function AuthorTodayClient:_saveUserInfo(user)
    Storage:write("user_id", user.id)
    Storage:write("user_name", user.name)
    if user.login then Storage:write("user_login", user.login) end
end

--[[
Вход по логину и паролю. code — код из письма при двухфакторной проверке.
Результат: { ok, user } | { ok = false, need_code = true, twoFactorType } | { ok = false, error }
]]
function AuthorTodayClient:loginPassword(login, password, code)
    local payload = { login = login, password = password }
    if code then payload.code = code end
    local trusted = Storage:read("trusted_code")
    if trusted and trusted ~= "" then payload.trustedCode = trusted end

    local request_result, response_body = self:_fetchBody({
        url = self.API .. "/v1/account/login-by-password",
        method = "POST",
        headers = {
            ["Authorization"] = "Bearer guest",
            ["Content-Type"] = "application/json",
            ["Accept"] = "application/json",
        },
        body = ATUtils.json.encode(payload),
    })
    if not request_result.ok then
        return { ok = false, error = "Ошибка входа (HTTP " .. tostring(request_result.status) .. ")" }
    end
    local decoded, _, err = ATUtils.json.decode(response_body)
    if not decoded then
        return { ok = false, error = "Некорректный ответ при входе: " .. tostring(err) }
    end

    if not decoded.token then
        if decoded.twoFactorEnabled then
            return { ok = false, need_code = true, twoFactorType = decoded.twoFactorType or "Email" }
        end
        return { ok = false, error = decoded.message or "Вход не выполнен. Проверьте логин и пароль." }
    end

    Storage:write("api_token", decoded.token)
    if decoded.trustedCode then Storage:write("trusted_code", decoded.trustedCode) end

    local user_result = self:getCurrentUser()
    if user_result.ok then
        self:_saveUserInfo(user_result.user)
        Storage:write("login", login)
        if password then Storage:write("password", password) end
        return { ok = true, user = user_result.user }
    end
    return { ok = true }
end

--[[
Вход по готовому Bearer-токену (например, скопированному из Android-приложения).
Значение можно вставлять целиком — «сырым» куском: из JSON-обёртки
({"access_token":…,"refresh_token":…}), URL-encoded формы
(access_token=…&refresh_token=…) или полной строки куки at-token=…
access_token извлекается автоматически. Чистый токен используется как есть.
]]

-- URL-decode для «сырых» вставок (куки и формы приходят percent-encoded).
local function urlDecode(value)
    return (value:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end):gsub("+", " "))
end

-- Пытается найти access_token в произвольной вставке. Возвращает nil,
-- если распознать не удалось (тогда вставка используется как есть).
local function extractAccessToken(raw)
    if type(raw) ~= "string" then return nil end
    local value = ATUtils.trim(raw)
    if value == "" then return nil end

    -- 1) JSON целиком: {"access_token":"…","refresh_token":"…","expires_in":…}
    --    или страница /account/bearer-token: {"userId":…,"token":"…","expires":…}
    local ok, decoded = pcall(ATUtils.json.decode, value)
    if ok and type(decoded) == "table" then
        if type(decoded.access_token) == "string" and decoded.access_token ~= "" then
            return decoded.access_token
        end
        if type(decoded.token) == "string" and decoded.token ~= "" then
            return decoded.token
        end
    end

    -- 2) URL-encoded форма или кука: access_token=…&refresh_token=…
    local unescaped = value:find("%%", 1, true) and urlDecode(value) or value
    local token = unescaped:match("access_token=([^&;%s]+)")
    if token and ATUtils.trim(token) ~= "" then
        return ATUtils.trim(token)
    end

    -- 3) кусок выгрузки кук: …at-token=<значение>… — рекурсивно разбираем значение
    local cookie_value = value:match("at%-token%s*=%s*([^;%s]+)")
    if cookie_value and cookie_value ~= value then
        return extractAccessToken(cookie_value) or cookie_value
    end
    return nil
end

function AuthorTodayClient:loginWithToken(token)
    local raw = token
    local extracted = extractAccessToken(raw)
    if extracted then token = extracted end
    -- срок действия — из JSON-обёртки (страница /account/bearer-token:
    -- {"userId":…,"token":"…","expires":"…"} или OAuth-ответ с .expires):
    -- по нему плагин заранее обновляет токен (см. ensureApiToken)
    local ok, decoded = pcall(ATUtils.json.decode, ATUtils.trim(tostring(raw)))
    local expires = ok and type(decoded) == "table" and decoded.expires or nil
    Storage:write("api_token_expires", type(expires) == "string" and expires ~= "" and expires or nil)
    Storage:write("api_token", token)
    local user_result = self:getCurrentUser()
    if not user_result.ok then
        Storage:write("api_token", "")
        return { ok = false, error = user_result.error or "Токен не принят сервером" }
    end
    self:_saveUserInfo(user_result.user)
    return { ok = true, user = user_result.user }
end

function AuthorTodayClient:refreshToken()
    local token = Storage:read("api_token")
    if not token or token == "" then return { ok = false, error = "Нет токена" } end
    local result, response_body = self:_fetchBody({
        url = self.API .. "/v1/account/refresh-token",
        method = "POST",
        headers = self:apiHeaders(),
        body = "{}",
    })
    if not result.ok then return { ok = false, error = "Не удалось обновить токен" } end
    local decoded = ATUtils.json.decode(response_body)
    if decoded and decoded.token then
        Storage:write("api_token", decoded.token)
        if decoded.expires then
            Storage:write("api_token_expires", decoded.expires)
        end
        return { ok = true, token = decoded.token }
    end
    return { ok = false, error = "Сервер не вернул новый токен" }
end

--[[
Истёк ли сохранённый Bearer-токен (поле expires со страницы bearer-token /
refresh-token). Без известного срока считаем токен живым — протухший
обновит ветка 401.
]]
function AuthorTodayClient:apiTokenExpired()
    local expires = Storage:read("api_token_expires")
    if not expires or expires == "" then return false end
    local t = ATUtils.parseIsoDate(expires)
    if not t then return false end
    return os.time() >= t
end

--[[
Bearer-токен по веб-сессии (куки): GET author.today/account/bearer-token
возвращает готовый AccessToken { userId, token, issued, expires } — каждый
запрос выдаёт свежий токен сроком на 24 часа. Благодаря этому cookie-вход
получает полный доступ к мобильному API: даты чтения/обновления, циклы,
жанры и формы библиотеки, готовая FB2 с сервера.
]]
function AuthorTodayClient:fetchBearerTokenByCookies()
    local result, body = self:_fetchBody({
        url = self.WEB .. "/account/bearer-token",
        headers = { ["Accept"] = "application/json" },
    })
    if not result.ok then
        return { ok = false,
            error = "Не удалось открыть страницу bearer-токена: "
                .. (result.error or ("HTTP " .. tostring(result.status)))
                .. " (проверьте куки)" }
    end
    local decoded = ATUtils.json.decode(body)
    if not (type(decoded) == "table" and type(decoded.token) == "string"
        and decoded.token ~= "") then
        return { ok = false, error = "Страница bearer-токена не вернула токен — веб-сессия истекла, импортируйте куки заново" }
    end
    Storage:write("api_token", decoded.token)
    Storage:write("api_token_expires", decoded.expires)
    if decoded.userId then Storage:write("user_id", decoded.userId) end
    return { ok = true, token = decoded.token, expires = decoded.expires }
end

--[[
Рабочий Bearer-токен перед запросом к API: в cookie-режиме — выдача токена
по кукам (если его нет или срок истёк), в токен-режиме — refresh по
истечении срока. changed = true — токен поменялся, запрос стоит повторить.
]]
function AuthorTodayClient:ensureApiToken()
    if Storage:read("web_mode") then
        if (Storage:read("api_token") or "") ~= "" and not self:apiTokenExpired() then
            return { ok = true, changed = false }
        end
        local result = self:fetchBearerTokenByCookies()
        if result.ok then return { ok = true, changed = true } end
        return result
    end
    if (Storage:read("api_token") or "") == "" then
        return { ok = false, error = "Не выполнен вход — нет Bearer-токена" }
    end
    if self:apiTokenExpired() then
        local refreshed = self:refreshToken()
        if refreshed.ok then return { ok = true, changed = true } end
        return refreshed
    end
    return { ok = true, changed = false }
end

function AuthorTodayClient:getCurrentUser()
    local result = self:getJSON(self.API .. "/v1/account/current-user", self:apiHeaders())
    if not result.ok then
        -- код ошибки API приходит в поле code/message JSON-конверта
        local code = result.data and result.data.code
        return { ok = false, error = (type(code) == "string" and code or result.error) }
    end
    return { ok = true, user = {
        id = result.data.id,
        name = result.data.fio or result.data.userName or result.data.login,
        login = result.data.userName or result.data.login,
    } }
end

-- Проверяет авторизацию, при необходимости обновляет токен. Данные логина/пароля
-- не хранятся в памяти клиента — всё читается из Storage.
function AuthorTodayClient:ensureAuth()
    -- cookie-режим: авторизация — это живая веб-сессия по кукам
    if Storage:read("web_mode") then
        local check = self:checkWebSession()
        if check.ok then return { ok = true, user = check.user } end
        return { ok = false, error = check.error }
    end
    local user = self:getCurrentUser()
    if user.ok then
        self:_saveUserInfo(user.user)
        return { ok = true, user = user.user }
    end
    local refreshed = self:refreshToken()
    if refreshed.ok then
        user = self:getCurrentUser()
        if user.ok then
            self:_saveUserInfo(user.user)
            return { ok = true, user = user.user }
        end
    end
    local login = Storage:read("login")
    local password = Storage:read("password")
    if login ~= "" and password ~= "" then
        local logged = self:loginPassword(login, password)
        if logged.ok then return { ok = true, user = logged.user } end
        if logged.need_code then
            return { ok = false, need_code = true, error = "Требуется код двухфакторной проверки" }
        end
        return { ok = false, error = logged.error }
    end
    return { ok = false, error = "Нет активного входа. Выполните вход в настройках плагина." }
end

function AuthorTodayClient:logout()
    Storage:write("api_token", "")
    Storage:write("trusted_code", "")
    Storage:write("web_mode", nil)
    Storage:write("user_id", nil)
    Storage:write("user_name", nil)
    self.cookies = {}
    Storage:write("cookies", {})
end

-- ------------------------------------------------------------------
-- Веб-сессия (cookies) и страницы ридера
-- ------------------------------------------------------------------

--[[
Готовит веб-cookie: тёпл-up запрос главной (DDoS-Guard) и обмен API-токена
на cookie через /account/login-cookie-by-token. В cookie-режиме (вход по
файлу кук) токен не нужен — достаточно куки LoginCookie в jar.
]]
function AuthorTodayClient:ensureWebSession()
    local home = self:performRequest({ url = self.WEB .. "/" })
    if not home.ok then
        return { ok = false, error = "Сайт author.today недоступен" }
    end
    local token = Storage:read("api_token")
    if not token or token == "" then
        local jar = self:_loadCookies()[self.WEB_JAR_KEY] or {}
        if jar.LoginCookie and Storage:read("web_mode") then
            return { ok = true }
        end
        return { ok = false, error = "Нет токена API для получения веб-сессии" }
    end
    local result = self:performRequest({
        url = self.WEB .. "/account/login-cookie-by-token?token=" .. token,
        headers = { ["Accept"] = "application/json" },
    })
    if not result.ok then
        return { ok = false, error = "Не удалось получить веб-сессию (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

-- Главная страница ридера: содержит userId, список глав и метаданные книги.
function AuthorTodayClient:fetchReaderPage(work_id)
    local result, html = self:_fetchBody({
        url = string.format("%s/reader/%s", self.WEB, tostring(work_id)),
        headers = { ["Accept"] = "text/html" },
    })
    if not result.ok then
        return { ok = false, error = "Страница книги недоступна (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true, html = html }
end

-- ------------------------------------------------------------------
-- Вход по cookie-файлу (веб-сессия без токена API)
-- ------------------------------------------------------------------

-- GET HTML-страницы сайта; куки подставляются из jar автоматически.
function AuthorTodayClient:fetchWebPage(url)
    local result, html = self:_fetchBody({
        url = url,
        headers = {
            ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        },
    })
    if not result.ok then
        return nil, result.error or ("HTTP " .. tostring(result.status))
    end
    return html
end

--[[
Импорт выгрузки куки author.today (Netscape или JSON). Требуется кука
LoginCookie — веб-сессия сайта. Куки сохраняются в jar и Storage.
]]
function AuthorTodayClient:importCookieJar(text)
    local parsed = ATWebParse.parseCookieJar(text)
    if not parsed.ok then
        return { ok = false, error = parsed.error or "Не удалось разобрать файл кук" }
    end
    if not parsed.has_login then
        return { ok = false,
            error = "В файле нет куки LoginCookie — войдите на сайте в браузере и выгрузите куки заново" }
    end
    local jar = self:_loadCookies()
    jar[self.WEB_JAR_KEY] = parsed.cookies
    self:_persistCookies()
    logger.dbg("author_today.koplugin: imported cookie jar,", parsed.count, "cookies")
    return { ok = true, count = parsed.count }
end

--[[
Проверка веб-сессии по кукам и определение пользователя: логин — с главной
страницы (ссылка «Моя библиотека»), userId — со страницы библиотеки
(app.init "profileLibrary"); userId нужен для расшифровки глав.
]]
function AuthorTodayClient:checkWebSession()
    local home_html, home_err = self:fetchWebPage(self.WEB .. "/")
    if not home_html then
        return { ok = false, error = "Сайт author.today недоступен (" .. tostring(home_err) .. ")" }
    end
    local login, logged_in = ATWebParse.parseHomepageLogin(home_html)
    if not logged_in then
        return { ok = false,
            error = "Куки не авторизуют: сессия сайта истекла. Войдите на сайте в браузере и выгрузите куки заново" }
    end

    local lib_url = login and (self.WEB .. "/u/" .. login .. "/library") or nil
    if not lib_url then
        return { ok = false, error = "Не удалось определить логин по кукам" }
    end
    local lib_html, lib_err = self:fetchWebPage(lib_url)
    if not lib_html then
        return { ok = false, error = "Страница библиотеки недоступна (" .. tostring(lib_err) .. ")" }
    end
    local parsed = ATWebParse.parseLibraryPage(lib_html)
    if not parsed.user_id then
        return { ok = false, error = "Не удалось определить userId по кукам" }
    end

    Storage:write("web_mode", true)
    self:_saveUserInfo({ id = parsed.user_id, name = login, login = login })
    return { ok = true, user = { id = parsed.user_id, name = login, login = login } }
end

-- ------------------------------------------------------------------
-- Главы
-- ------------------------------------------------------------------

--[[
Скачивает и расшифровывает главу. Возвращает { ok, html } — HTML-фрагмент главы.
]]
function AuthorTodayClient:fetchChapter(work_id, chapter_id, user_id)
    local url = string.format("%s/reader/%s/chapter?id=%s&_=%d",
        self.WEB, tostring(work_id), tostring(chapter_id), os.time() * 1000)
    local result, body = self:_fetchBody({
        url = url,
        headers = {
            ["Accept"] = "application/json, text/javascript, */*; q=0.01",
            ["X-Requested-With"] = "XMLHttpRequest",
            ["Referer"] = string.format("%s/reader/%s", self.WEB, tostring(work_id)),
        },
    })
    if not result.ok then
        return { ok = false, error = "Глава недоступна (HTTP " .. tostring(result.status) .. ")" }
    end
    local decoded, _, err = ATUtils.json.decode(body)
    if not decoded then
        return { ok = false, error = "Некорректный ответ при скачивании главы: " .. tostring(err) }
    end
    if not decoded.isSuccessful then
        local message = type(decoded.messages) == "table" and decoded.messages[1] or nil
        if message and message:lower() == "unadulted" then
            return { ok = false, error = "Контент 18+: подтвердите возраст на сайте (откройте главу в браузере)" }
        end
        return { ok = false, error = "Глава недоступна: " .. (message or "сервер отказал в доступе") }
    end
    local secret = result.headers and result.headers["reader-secret"]
    if not secret then
        return { ok = false, error = "Сервер не передал ключ расшифровки (reader-secret)" }
    end
    if not user_id then
        user_id = Storage:read("user_id")
    end
    if not user_id then
        return { ok = false, error = "Не известен userId для расшифровки текста" }
    end
    local ok, html = pcall(ATUtils.decryptChapterText, decoded.data.text, secret, tostring(user_id))
    if not ok then
        return { ok = false, error = "Ошибка расшифровки главы: " .. tostring(html) }
    end
    return { ok = true, html = html }
end

-- ------------------------------------------------------------------
-- Библиотека и метаданные книги (мобильный API)
-- ------------------------------------------------------------------

--[[
Библиотека через инкрементальный diff (/v1/account/user-library-diff):
первый вызов (без library_api_sync) возвращает все книги, дальше — только
изменения с прошлого раза. В отличие от /user-library не обрезается на 500
записях и несёт все поля WorkMetaInfo — даты чтения/обновления/добавления,
цикл, жанры, форму, завершённость (это источник данных для сортировок и
фильтров библиотеки).
]]
function AuthorTodayClient:getLibraryDiff(last_sync_iso)
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, error = prepared.error or "Нет рабочего Bearer-токена" }
    end
    local result = self:getJSON(string.format(
        "%s/v1/account/user-library-diff?lastSyncTime=%s",
        self.API, last_sync_iso or "2000-01-01T00:00:00Z"), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить библиотеку" }
    end
    local data = result.data or {}
    return {
        ok = true,
        works = data.updatedWorksInLibrary or {},
        deleted_ids = data.deletedWorkIds or {},
    }
end

--[[
Библиотека в cookie-режиме: страницы /u/{login}/library?tab=… (вход по кукам),
полки tab=reading|saved|finished (нижний регистр состояния), пагинация по
rel="next" (параметр tab в ссылке сайт не сохраняет — дописываем сами).
Формат элементов тот же, что у мобильного API:
{ id, title, authorFIO, coverUrl, inLibraryState }.
]]
function AuthorTodayClient:getUserLibraryFromWeb()
    local login = Storage:read("user_name")
    if not login or login == "" then
        return { ok = false, error = "Неизвестен логин (сначала выполните вход по кукам)" }
    end

    local works_by_id = {}
    for _, state in ipairs({ "Reading", "Saved", "Finished" }) do
        local tab = state:lower()
        local url = string.format("%s/u/%s/library?tab=%s", self.WEB, login, tab)
        for _ = 1, self.LIBRARY_WEB_MAX_PAGES do
            local html, err = self:fetchWebPage(url)
            if not html then
                return { ok = false,
                    error = "Не удалось загрузить страницу библиотеки (" .. tostring(err) .. ")" }
            end
            local parsed = ATWebParse.parseLibraryPage(html)
            for _, work in ipairs(parsed.works) do
                local key = tostring(work.id)
                if not works_by_id[key] then
                    works_by_id[key] = {
                        id = work.id,
                        title = work.title,
                        authorFIO = work.authors,
                        coverUrl = work.cover_url,
                        inLibraryState = ATWebParse.shelfFromState(work.state) or state,
                    }
                end
            end
            if not parsed.next_page then break end
            url = parsed.next_page:sub(1, 1) == "/" and (self.WEB .. parsed.next_page) or parsed.next_page
            if not url:find("tab=", 1, true) then
                url = url .. (url:find("?", 1, true) and "&" or "?") .. "tab=" .. tab
            end
        end
    end

    local works = {}
    for _, work in pairs(works_by_id) do works[#works + 1] = work end
    table.sort(works, function(a, b) return tostring(a.id) < tostring(b.id) end)
    return { ok = true, works = works }
end

-- Сырой GET (скачивание файлов сервера): { ok, status, body }.
function AuthorTodayClient:getRaw(url, headers)
    local result, body = self:_fetchBody({ url = url, headers = headers })
    if not result.ok then
        return { ok = false,
            status = result.status,
            error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    return { ok = true, status = result.status, body = body }
end

--[[
Каталог жанров сайта: GET /v1/work/genres (один запрос, кешируется в
genres_cache). Ответ — { id, parentId, title, code, workCount }; для фильтра
библиотеки нужны id и названия.
]]
function AuthorTodayClient:getGenres()
    local result = self:getJSON(string.format("%s/v1/work/genres", self.API), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить список жанров" }
    end
    local genres = {}
    for _, genre in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(genre) == "table" and genre.id and genre.title then
            genres[#genres + 1] = { id = tonumber(genre.id) or genre.id, title = tostring(genre.title) }
        end
    end
    return { ok = true, genres = genres }
end

--[[
Готовая FB2-книга с сервера: GET /v1/work/{id}/download?type=fb2 (один запрос
вместо скачивания всех глав). withoutImages=true — без картинок в главах.
Платную/недоступную книгу сервер не отдаст — тогда вызывающий код собирает
файл из глав сам. Ответ проверяется на FB2-XML: страницей отказа сервер
подменяет файл.
]]
function AuthorTodayClient:downloadWorkFB2(work_id, without_images)
    local url = string.format("%s/v1/work/%s/download?type=fb2&withoutImages=%s",
        self.API, tostring(work_id), without_images and "true" or "false")
    local result = self:getRaw(url, self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Сервер не отдал готовую FB2" }
    end
    if not ATUtils.looksLikeFb2(result.body) then
        return { ok = false, error = "Сервер вернул не FB2 — соберём файл из глав сами" }
    end
    return { ok = true, data = result.body }
end

function AuthorTodayClient:getWorkDetails(work_id)
    local result = self:getJSON(string.format("%s/v1/work/%s/details?recommendationsCount=0",
        self.API, tostring(work_id)), self:apiHeaders())
    if not result.ok then
        local data = result.data
        if type(data) == "table" and data.code == "NotFound" then
            return { ok = false, error = "Книга не найдена (id " .. tostring(work_id) .. ")" }
        end
        return { ok = false, error = result.error or "Не удалось получить данные книги" }
    end
    return { ok = true, details = result.data }
end

-- ------------------------------------------------------------------
-- Изображения (обложка и картинки в главах)
-- ------------------------------------------------------------------

function AuthorTodayClient:mimeFromHeaders(headers, url)
    local mime = headers and headers["content-type"] or nil
    if mime then mime = mime:match("([^;%s]+)") end
    if not mime or mime == "" then
        local ext = url:lower():match("%.(%a+)$")
        mime = ({ png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg",
            gif = "image/gif", webp = "image/webp", bmp = "image/bmp" })[ext or ""]
    end
    return mime or "image/jpeg"
end

--[[
Скачивает бинарный файл (обложку или картинку главы).

Порт метода AuthorTodayExtractor (Ox90, MIT): URL предварительно
адаптируется против webp (format=jpeg / вырезание format=webp), затем
скачанные байты сверяются по магическим байтам и webp конвертируется в PNG.
Возвращает { ok, data = "сырые байты", mime, converted? }.
]]
function AuthorTodayClient:downloadImage(url)
    url = ATImageConv.adaptImageUrl(url)
    local result, data = self:_fetchBody({
        url = url,
        headers = { ["Accept"] = ATImageConv.IMAGE_ACCEPT },
        binary = true,
    })
    if not result.ok then
        return { ok = false, error = "Не удалось скачать изображение (HTTP " .. tostring(result.status) .. ")" }
    end
    if #data == 0 then return { ok = false, error = "Изображение пустое" } end
    local prepared = ATImageConv.ensureEmbeddable(data,
        self:mimeFromHeaders(result.headers, url), Storage:getCacheDir())
    return {
        ok = true,
        data = prepared.data,
        mime = prepared.mime,
        converted = prepared.converted,
    }
end

-- ------------------------------------------------------------------
-- Статус чтения (мобильный API)
-- ------------------------------------------------------------------

--[[
Ставит книги на полку — «статус чтения» в терминах сайта (WorkInLibraryState):
"Reading" («Читаю»), "Saved" («Отложено»), "Finished" («Прочитано»), "None"
(удалить из библиотеки). Не более 100 id за запрос (400 иначе).
]]
function AuthorTodayClient:setLibraryState(work_ids, state)
    local ids = {}
    for _, id in ipairs(work_ids or {}) do
        local number = tonumber(id)
        if number then ids[#ids + 1] = number end
    end
    if #ids == 0 then return { ok = false, error = "Нет id книг" } end
    if #ids > 100 then return { ok = false, error = "Не более 100 id за запрос" } end
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:_fetchBody({
        url = self.API .. "/v1/account/update-library-state",
        method = "POST",
        headers = self:apiHeaders(),
        body = ATUtils.json.encode({ workIds = ids, state = state }),
    })
    if not result.ok then
        return { ok = false, status = result.status,
            error = "Не удалось изменить полку (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

--[[
Прогресс чтения с сервера — только книги, читавшиеся после lastSyncTime (ISO UTC).
Возвращает { ok, progress = { [workId] = { chapterId, chapterProgress (%), lastReadTime } } }.
При синхронизации библиотеки те же поля (inLibraryState, lastReadTime,
lastChapterProgress) уже приходят в user-library-diff — этот метод для случаев,
когда нужна только позиция без полного списка.
]]
function AuthorTodayClient:getReadingProgress(last_sync_iso)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:getJSON(string.format("%s/v1/account/reading-progress?lastSyncTime=%s",
        self.API, last_sync_iso or "2000-01-01T00:00:00Z"), self:apiHeaders())
    if not result.ok then
        -- 403 InvalidLocalTime — часы устройства опережают серверные
        return { ok = false, error = result.error or "Не удалось получить прогресс чтения" }
    end
    local progress = {}
    for _, item in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(item) == "table" and item.workId ~= nil then
            progress[tostring(item.workId)] = {
                chapterId = item.chapterId,
                chapterProgress = tonumber(item.chapterProgress),
                lastReadTime = item.lastReadTime,
            }
        end
    end
    return { ok = true, progress = progress }
end

--[[
Отправляет позицию чтения книги (POST /v1/reader/update-progress).
work_progress — доля 0..1 по формуле сервера (сумма длин прочитанных частей к
сумме длин всех частей); chapter_progress — проценты 0..100, как в ответе
reading-progress (единица в запросе документацией не указана).
]]
function AuthorTodayClient:updateProgress(work_id, chapter_id, work_progress, chapter_progress)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:_fetchBody({
        url = self.API .. "/v1/reader/update-progress",
        method = "POST",
        headers = self:apiHeaders(),
        body = ATUtils.json.encode({
            workId = tonumber(work_id),
            chapterId = tonumber(chapter_id),
            workProgress = work_progress,
            chapterProgress = chapter_progress,
        }),
    })
    if not result.ok then
        return { ok = false, error = "Не удалось отправить прогресс (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

-- ------------------------------------------------------------------
-- Страницы сайта: книга, цикл, подборки, подписки (окна «О книге»)
-- ------------------------------------------------------------------

-- GET HTML-страницы сайта с разбором DDoS-Guard-заглушки: заглушка приходит
-- с HTTP 200, но контента в ней нет — сообщаем об этом явно, а не «пусто».
function AuthorTodayClient:_fetchSitePage(url)
    local html, err = self:fetchWebPage(url)
    if not html then
        return { ok = false, error = tostring(err or "страница недоступна") }
    end
    if ATWebParse.isChallengePage(html) then
        return { ok = false,
            error = "Запрос заблокирован защитой сайта (DDoS-Guard). Попробуйте позже." }
    end
    return { ok = true, html = html }
end

--[[
Страница книги /work/{id} (общедоступна): «Впервые опубликовано», «Скачали»,
просмотры, лайки, теги, аннотация, примечания автора — то, чего нет в
/v1/work/{id}/details. Разбор — ATWebParse.parseWorkPage.
]]
function AuthorTodayClient:getWorkWebPage(work_id)
    local page = self:_fetchSitePage(string.format("%s/work/%s", self.WEB, tostring(work_id)))
    if not page.ok then return page end
    return { ok = true, web = ATWebParse.parseWorkPage(page.html) }
end

--[[
Статистика чтения книги: GET author.today/work/work-stats?workId={id} —
тот же запрос, что делает вкладка «Статистика» страницы книги (публичный,
веб-домен, не мобильный API). Возвращает
{ totalCount, readingCount, savedCount, finishedCount, dislikedCount } —
«Добавили в библиотеку», «Читаю/слушаю», «Отложено на потом», «Прочитано»,
«Не интересно». «Скачали» этим запросом не отдаётся — только страница книги.
]]
function AuthorTodayClient:getWorkStats(work_id)
    local result = self:getJSON(string.format("%s/work/work-stats?workId=%s",
        self.WEB, tostring(work_id)),
        { ["Accept"] = "application/json, text/javascript, */*; q=0.01",
          ["X-Requested-With"] = "XMLHttpRequest" })
    if not result.ok then
        return { ok = false, error = result.error or "Статистика недоступна" }
    end
    local data = result.data and result.data.data or nil
    if result.data and result.data.isSuccessful == false then
        return { ok = false, error = "Сайт не отдал статистику книги" }
    end
    if type(data) ~= "table" then
        return { ok = false, error = "Некорректный ответ статистики" }
    end
    return { ok = true, stats = {
        library_count = tonumber(data.totalCount),
        reading_count = tonumber(data.readingCount),
        saved_count = tonumber(data.savedCount),
        finished_count = tonumber(data.finishedCount),
        disliked_count = tonumber(data.dislikedCount),
    } }
end

-- Страница цикла /work/series/{id} (разбор — ATWebParse.parseSeriesPage).
function AuthorTodayClient:getSeriesPage(series_id)
    local page = self:_fetchSitePage(
        string.format("%s/work/series/%s", self.WEB, tostring(series_id)))
    if not page.ok then return page end
    return { ok = true, series = ATWebParse.parseSeriesPage(page.html) }
end

-- Страница подборки /collection/{id} (page ≥ 2 → ?page=N).
function AuthorTodayClient:getCollectionPage(collection_id, page)
    local url = string.format("%s/collection/%s", self.WEB, tostring(collection_id))
    if page and page > 1 then url = url .. "?page=" .. tostring(page) end
    local result = self:_fetchSitePage(url)
    if not result.ok then return result end
    return { ok = true, collection = ATWebParse.parseCollectionPage(result.html) }
end

--[[
Подборки, в которые входит книга: /work/{id}/collections (страница книги,
вкладка «Подборки»). Карточки на ней — той же разметки «<div class="collection">»,
что и списки /u/{login}/collections, поэтому разбор — parseCollectionCards.
Пустая книга отвечает страницей «пока никто не добавил» — cards.collections
будет пуст, вызывающий код показывает это сообщением.
]]
function AuthorTodayClient:getWorkCollectionsPage(work_id)
    local result = self:_fetchSitePage(
        string.format("%s/work/%s/collections", self.WEB, tostring(work_id)))
    if not result.ok then return result end
    return { ok = true, cards = ATWebParse.parseCollectionCards(result.html) }
end

-- Страница пользователя: suffix — «collections», «user-collections»,
-- «following», «works», «series», «library?tab=…», «» (профиль).
function AuthorTodayClient:getUserPage(login, suffix, page)
    local url = string.format("%s/u/%s/%s", self.WEB, tostring(login),
        suffix or "")
    url = url:gsub("/+$", "")
    if page and page > 1 then
        url = url .. (url:find("?", 1, true) and "&" or "?") .. "page=" .. tostring(page)
    end
    return self:_fetchSitePage(url)
end

-- Карточки подборок автора/подписок: suffix «collections» (созданные) или
-- «user-collections» (подписки).
function AuthorTodayClient:getCollectionCards(login, suffix)
    local page = self:getUserPage(login, suffix)
    if not page.ok then return page end
    return { ok = true, cards = ATWebParse.parseCollectionCards(page.html) }
end

-- Подписки на людей /u/{login}/following (page ≥ 2 → ?page=N).
function AuthorTodayClient:getFollowingPage(login, page)
    local result = self:getUserPage(login, "following", page)
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseFollowingPage(result.html) }
end

-- Профиль автора /u/{login}.
function AuthorTodayClient:getProfilePage(login)
    local result = self:getUserPage(login, "")
    if not result.ok then return result end
    return { ok = true, profile = ATWebParse.parseProfilePage(result.html) }
end

-- Произведения автора /u/{login}/works (page ≥ 2 → ?page=N).
function AuthorTodayClient:getAuthorWorksPage(login, page)
    local result = self:getUserPage(login, "works", page)
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseAuthorWorksPage(result.html) }
end

-- Циклы автора /u/{login}/series.
function AuthorTodayClient:getAuthorSeriesPage(login)
    local result = self:getUserPage(login, "series")
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseAuthorSeriesPage(result.html) }
end

-- Библиотека пользователя /u/{login}/library?tab=… (разбор — parseLibraryPage).
function AuthorTodayClient:getUserLibrary(login, tab)
    local result = self:getUserPage(login, "library?tab=" .. tostring(tab or "reading"))
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseLibraryPage(result.html) }
end

--[[
Мета-информация по списку книг одним запросом:
GET /v1/work/meta-info?ids[0]=…&ids[1]=… (документированный метод мобильного
API, модель WorkMetaInfo). Нужно окнам циклов/подборок: полка, статус,
автор, размер каждой книги — без запроса по каждой. До 100 id (как у
update-library-state — сервер ограничивает длину запроса).
]]
function AuthorTodayClient:getWorkMetaInfoBatch(ids)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local parts = {}
    for index, id in ipairs(ids or {}) do
        local number = tonumber(id)
        if number then parts[#parts + 1] = "ids[" .. (index - 1) .. "]=" .. tostring(number) end
    end
    if #parts == 0 then return { ok = false, error = "Нет id книг" } end
    if #parts > 100 then
        return { ok = false, error = "Не более 100 id за запрос" }
    end
    local result = self:getJSON(string.format("%s/v1/work/meta-info?%s",
        self.API, table.concat(parts, "&")), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить данные книг" }
    end
    local works = {}
    for _, work in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(work) == "table" and work.id ~= nil then
            works[tostring(work.id)] = work
        end
    end
    return { ok = true, works = works }
end

return AuthorTodayClient
