-- End-to-end: readerIndex → список глав → сборка FB2 из 46 глав
-- (глава 1 — реальная расшифрованная из HAR; остальные — синтетические)
package.path = './?.lua;' .. package.path
local ATUtils = require('ATUtils')
local FB2Builder = require('AuthorTodayFB2')

local html = io.open('tests/fixtures/reader_index_sample.html', 'rb'):read('*a')
local parsed = ATUtils.parseReaderIndex(html)
assert(parsed.chapters and #parsed.chapters == 46)

local enc = ATUtils.json.decode(io.open('tests/fixtures/chapter_encrypted.json', 'rb'):read('*a'))
local real_chapter = ATUtils.decryptChapterText(enc.data.text, '7c6901af934b3d2a6bf48e33b11d5e31', tostring(parsed.userId))
assert(real_chapter == io.open('tests/fixtures/chapter_expected.html', 'rb'):read('*a'))

local chapters = {}
for i, ch in ipairs(parsed.chapters) do
    if i == 1 then
        chapters[#chapters + 1] = { id = ch.id, title = ch.title, html = real_chapter }
    else
        chapters[#chapters + 1] = {
            id = ch.id,
            title = ch.title,
            html = string.format('<p><span>Текст главы %d: %s.</span></p>', i, ch.title),
        }
    end
end

local xml = FB2Builder:build({
    id = tostring(parsed.workId),
    title = parsed.workTitle,
    author = parsed.authorName,
    work_form = parsed.workForm,
    tags = { 'фантастика', 'LitRPG' },
    annotation_html = '<p>Скульптор Фантазии — тестовая аннотация.</p>',
    cover = { data = 'COVERDATA', mime = 'image/jpeg' },
}, chapters, { add_cover = true, add_images = false })

local out = io.open('/tmp/e2e_book.fb2', 'wb')
out:write(xml)
out:close()
print('FB2 size:', #xml)
print('chapters in fb2:', select(2, xml:gsub('<section>', '')))
print('E2E OK')
