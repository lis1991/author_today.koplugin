#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Генерирует синтетические HTML-fixtures для тестов ATWebParse.

Разметка повторяет реальную author.today (проверено на живых страницах
/work/{id}, /work/series/{id}, /collection/{id}, /u/{login}/…).
Запуск: python3 tests/fixtures/build_fixtures.py
"""

F = {
    # ------------------------------------------------------------------
    "web_work_page.html": """<!DOCTYPE html>
<html>
<head>
<title>Тестовая книга — Author.Today</title>
<meta property="og:url" content="https://author.today/work/7001" />
</head>
<body>
<div class="book-meta-panel">
    <h1 class="book-title" itemprop="name">Тестовая книга</h1>
    <div class="book-authors">
        <span itemprop="author" itemscope="" itemtype="http://schema.org/Person">
        <a href="/u/testauthor/works">Тест Автор</a></span>
    </div>
    <div class="book-genres"><a href="/work/genre/novel">Роман</a> / <a href="/work/genre/fanfiction">Фанфик, Боевая фантастика</a></div>
    <div class="book-details">
        <span class="label label-success"> весь текст </span>
        <span class="hint-top" data-format="calendar" data-hint="Весь текст опубликован " data-time="2025-02-02T12:57:22.4630000Z"></span>
        <span class="hint-top" data-hint="Размер, кол-во знаков с пробелами">844 484 <noindex>зн.</noindex></span>, 21,11 <abbr class="hint-top" data-hint="Авторский лист - 40 000 печатных знаков">а.л.</abbr>
        <span class="text-muted">Цикл: </span> <a href="/work/series/40573">Тестовый цикл</a> <span class="series-number">#2</span>
    </div>
</div>
<div class="book-stats">
    <div class="row">
        <div class="col-xs-6"><span class="text-muted">Впервые опубликовано </div><div class="col-2"><span class="hint-top" data-format="calendar" data-time="2024-04-12T16:40:18.1830000Z"></span></div>
        <div class="col-xs-6"><span class="text-muted">Скачали </div><div class="col-2">2910</div>
    </div>
    <span data-hint="Просмотры · 376 971" class="hint-top-right"><i class="icon-eye"></i> 376K</span>
    <!-- ko component: { name: 'like-button', params: {targetId: 7001, likeCount: 2069, type: 'Work', disabled: false} } --><!-- /ko -->
    <span>Рецензии</span> <span class="text-muted">·</span> 3 </a> </li>
    <span>Подборки</span> <span class="text-muted">·</span> 5 </a> </li>
</div>
<span class="tags"><i class="icon-tags"></i> <a href="/work/tag/worm" title="worm">worm</a>, <a href="/work/tag/scifi" title="фантастика">фантастика</a> </span>
<div id="tab-annotation"><div class="rich-content rich-text-content"><p>Краткая аннотация тестовой книги.</p></div></div>
<div class="author-notes"><p>Примечания автора:</p><p>Тестовые примечания автора.</p></div>
<div id="tab-chapters">
<ul class="list-unstyled table-of-content">
<li><a href="/reader/7001/9001" rel="nofollow">Глава 1. Начало.</a></li>
<li><a href="/reader/7001/9002" rel="nofollow">Глава 2. Продолжение.</a></li>
<li><a href="/reader/7001/9003" rel="nofollow">Интерлюдия</a></li>
</ul>
</div>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_series_page.html": """<!DOCTYPE html>
<html>
<head>
<title>Цикл «Тестовый цикл»</title>
<meta property="og:title" content="Цикл «Тестовый цикл»" />
</head>
<body>
<div class="collection-description">
    <div class="mb-sm"><a data-pjax="" href="/u/testauthor/series">Тест Автор</a></div>
    <div class="mb">
        <span class="label label-default"> не завершен </span>
        <span class="stats-sep"></span>
        <span class="hint-top" data-format="calendar" data-hint="Опубликован " data-time="2024-04-12T16:40:18.1830000Z"></span>
        <span class="hint-top" data-format="calendar" data-hint="Обновление " data-time="2024-09-12T09:04:50.5230000Z"></span>
    </div>
    <div><p>Описание тестового цикла из блока описания.</p></div>
</div>
<div class="collection-work-list">
<div class="book-row wc-row">
    <div class="book-cover-wrapper"><div class="book-cover"><a class="book-cover-content" href="/work/101"><img src="https://cm.author.today/x.jpg" alt="" class="cover-image"></a></div></div>
    <div class="book-row-content">
        <div class="book-title"><span class="label label-default label-row-index">1</span> <a href="/work/101">Первая книга цикла</a></div>
        <div class="book-author"><a data-pjax="" href="/u/testauthor/works">Тест Автор</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="text-muted">Размер: </span> <span class="hint-top" data-hint="Размер, кол-во знаков с пробелами">100 500 <noindex>зн.</noindex></span>, 2,51 <abbr class="hint-top" data-hint="Авторский лист - 40 000 печатных знаков">а.л.</abbr></div>
                <div><span class="text-muted">Доступ: </span> <span class="text-success">Бесплатно</span></div>
            </div>
            <div class="col-xs-6">
                <div><span class="text-success"><i class="icon-check-bold book-status-icon text-success text-bold"></i> весь текст </span>
                <span class="stats-sep"></span>
                <span><span class="hint-top" data-format="calendar" data-hint="Завершено " data-time="2025-01-01T00:00:00.0000000Z"></span></span></div>
            </div>
        </div>
        <div data-bind="read-more: {}" class="annotation">Аннотация первой книги цикла.</div>
    </div>
</div>
<div class="book-row wc-row">
    <div class="book-cover-wrapper"><div class="book-cover"><a class="book-cover-content" href="/work/102"><img src="https://cm.author.today/y.jpg" alt="" class="cover-image"></a></div></div>
    <div class="book-row-content">
        <div class="book-title"><span class="label label-default label-row-index">2</span> <a href="/work/102">Вторая книга цикла</a></div>
        <div class="book-author"><a data-pjax="" href="/u/testauthor/works">Тест Автор</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="text-muted">Размер: </span> <span class="hint-top" data-hint="Размер, кол-во знаков с пробелами">200 000 <noindex>зн.</noindex></span>, 5,00 <abbr class="hint-top" data-hint="Авторский лист - 40 000 печатных знаков">а.л.</abbr></div>
                <div><span class="text-muted">Доступ: </span> <span class="text-danger">Цена 169 ₽</span></div>
            </div>
            <div class="col-xs-6">
                <div><span class="label label-primary"> в процессе </span></div>
            </div>
        </div>
    </div>
</div>
</div>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_collection_page.html": """<!DOCTYPE html>
<html>
<head>
<title>Тестовая подборка. Автор: Тест Автор @testauthor. Опубликовано: 1 янв. 2024 в 10:00</title>
</head>
<body>
<h1 class="panel-header">Тестовая подборка</h1>
<div class="panel panel-default">
<div class="collection-description">
    <h2 class="panel-title text-bold mb">О подборке</h2>
    <div class="rich-content rich-text-content"><p>Книги о магических школах.</p><p>Вторая абзац описания.</p></div>
    <span class="collection-tags"><i class="icon-tags"></i> <a href="/search?tags=fantasy" title="фэнтези">фэнтези</a>, <a href="/search?tags=academy" title="академия">академия</a> </span>
</div>
</div>
<div class="collection-work-list">
<div class="book-row wc-row">
    <div class="book-row-content">
        <div class="book-title"><a href="/work/201">Бета</a></div>
        <div class="book-author"><a data-pjax="" href="/u/beta_author/works">Автор Бета</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="hint-top" data-format="calendar" data-hint="Добавлено в подборку: " data-time="2026-11-06T10:19:58.2230000Z"></span></div>
            </div>
        </div>
    </div>
</div>
<div class="book-row wc-row">
    <div class="book-row-content">
        <div class="book-title"><a href="/work/202">Альфа</a></div>
        <div class="book-author"><a data-pjax="" href="/u/testauthor/works">Тест Автор</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="hint-top" data-format="calendar" data-hint="Добавлено в подборку: " data-time="2026-01-02T08:00:00.0000000Z"></span></div>
            </div>
        </div>
    </div>
</div>
</div>
<ul class="pagination"><li><a href="/collection/6137?page=2" rel="next">Следующая</a></li></ul>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_collection_cards.html": """<!DOCTYPE html>
<html>
<head><title>Подборки автора</title></head>
<body>
<div class="collection">
    <a class="collection-cover" href="/collection/6137"><img src="https://cm.author.today/c1.jpg" /></a>
    <div class="collection-title text-truncate"><a href="/collection/6137">Первая тестовая подборка</a></div>
    <footer>
        <a class="profile-avatar" href="/u/testauthor/collections"><img class="" src="https://cm.author.today/u1.jpg" /></a>
        <a class="author-fio text-truncate" href="/u/testauthor/collections">Тест Автор</a>
        <div class="collection-counters"><div class="meta-counters"><div class="meta-counters-group"><i class="icon-book2"></i> 57</div></div></div>
    </footer>
</div>
<div class="collection">
    <a class="collection-cover" href="/collection/6200"><img src="https://cm.author.today/c2.jpg" /></a>
    <div class="collection-title text-truncate"><a href="/collection/6200">Вторая тестовая подборка</a></div>
    <footer>
        <a class="profile-avatar" href="/u/beta_author/collections"><img class="" src="https://cm.author.today/u2.jpg" /></a>
        <a class="author-fio text-truncate" href="/u/beta_author/collections">Автор Бета</a>
        <div class="collection-counters"><div class="meta-counters"><div class="meta-counters-group"><i class="icon-book2"></i> 187</div></div></div>
    </footer>
</div>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_following_page.html": """<!DOCTYPE html>
<html>
<head><title>Люди, на которых я подписан</title></head>
<body>
<div class="profile-card" data-pjax>
    <div class="clearfix">
        <a href=/u/beta_author class="profile-avatar"><img src="https://cm.author.today/u1.jpg" /></a>
        <div class="card-content">
            <div class="user-info">
                <a href=/u/beta_author class="profile-name"> <span class="text-truncate">Новиков Артем</span> </a>
                <div class="mt-sm text-dark text-sm">
                    <span data-hint="Динамический рейтинг автора: 93 401, абсолютный: 152 000" class="hint-top-right"><i class="icon-author-rating text-bold"></i> 93,4K</span>
                    <span class="stats-sep"></span>
                    <span data-hint="Подписчиков и друзей: 3 294" class="hint-top"><i class="icon-favorite"></i> 3,3K</span>
                    <span class="stats-sep"></span>
                    <span data-hint="Произведений: 10" class="hint-top"><i class="icon-book2"></i> 10</span>
                </div>
            </div>
        </div>
    </div>
</div>
<div class="profile-card" data-pjax>
    <div class="clearfix">
        <a href=/u/gamma_author class="profile-avatar"><img src="https://cm.author.today/u2.jpg" /></a>
        <div class="card-content">
            <div class="user-info">
                <a href=/u/gamma_author class="profile-name"> <span class="text-truncate">Гамма Автор</span> </a>
                <div class="mt-sm text-dark text-sm">
                    <span data-hint="Динамический рейтинг автора: 12 000, абсолютный: 20 000" class="hint-top-right"><i class="icon-author-rating text-bold"></i> 12K</span>
                </div>
            </div>
        </div>
    </div>
</div>
<ul class="pagination"><li><a href="/u/testauthor/following?page=2" rel="next">Следующая</a></li></ul>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_profile_page.html": """<!DOCTYPE html>
<html>
<head>
<title>Тест Автор</title>
<meta property="og:url" content="https://author.today/u/testauthor" />
</head>
<body>
<div class="profile-card">
    <div class="profile-name with-status"><h1><a href="/u/testauthor">Тест Автор</a></h1></div>
    <div class="profile-status"><span>Как же я устал</span></div>
    <div class="profile-hints">
        <span data-hint="Динамический рейтинг автора: 106 518, абсолютный: 190 000"></span>
        <span data-hint="Подписчиков: 2 184"></span>
        <span data-hint="Друзей: 12"></span>
        <span data-hint="Произведений: 3"></span>
    </div>
</div>
<div class="about-me"><div class="rich-content rich-text-content"><p>Депрессивный читака и писака.</p><p>ТГ: https://t.me/at_test</p></div></div>
</body>
</html>
""",

    # ------------------------------------------------------------------
    "web_author_works_page.html": """<!DOCTYPE html>
<html>
<head><title>Произведения автора</title></head>
<body>
<div class="book-row wc-row">
    <div class="book-cover-wrapper"><div class="book-cover"><a class="book-cover-content" href="/work/301"><img src="https://cm.author.today/a.jpg" alt="" class="cover-image"></a></div></div>
    <div class="book-row-content">
        <div class="book-title"><a href="/work/301">Большая книга</a></div>
        <div class="book-author"><a data-pjax="" href="/u/testauthor/works">Тест Автор</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="text-muted">Размер: </span> <span class="hint-top" data-hint="Размер, кол-во знаков с пробелами">2 524 148 <noindex>зн.</noindex></span>, 63,10 <abbr class="hint-top" data-hint="Авторский лист - 40 000 печатных знаков">а.л.</abbr></div>
                <div>Свободный доступ</div>
            </div>
            <div class="col-xs-6">
                <div><span class="text-danger"><i class="icon-sync book-status-icon text-danger"></i> в процессе </span>
                <span class="stats-sep"></span>
                <span><span class="hint-top" data-format="calendar" data-hint="Впервые опубликовано " data-time="2026-03-15T13:31:23.1070000Z"></span></span>
                <span class="stats-sep"></span>
                <span><span class="hint-top" data-format="calendar" data-hint="Обновление " data-time="2026-11-29T16:09:57.4170000Z"></span></span></div>
            </div>
        </div>
        <div data-bind="read-more: {}" class="annotation">Умереть и переродиться. Получить Гачу.</div>
        <div class="book-stats">
            <span data-hint="Просмотры · 1 446 042"><i class="icon-eye"></i> 1,4M</span>
            <span data-hint="Понравилось · 4 305"><i class="icon-like"></i> 4,3K</span>
            <span data-hint="Комментарии · 19 600"><i class="icon-comments"></i> 19,6K</span>
            <span data-hint="Рецензии · 1"><i class="icon-feather"></i> 1</span>
        </div>
    </div>
</div>
<div class="book-row wc-row">
    <div class="book-cover-wrapper"><div class="book-cover"><a class="book-cover-content" href="/work/302"><img src="https://cm.author.today/b.jpg" alt="" class="cover-image"></a></div></div>
    <div class="book-row-content">
        <div class="book-title"><a href="/work/302">Маленькая книга</a></div>
        <div class="book-author"><a data-pjax="" href="/u/testauthor/works">Тест Автор</a></div>
        <div class="row book-details mb">
            <div class="col-xs-6">
                <div><span class="text-muted">Размер: </span> <span class="hint-top" data-hint="Размер, кол-во знаков с пробелами">40 000 <noindex>зн.</noindex></span>, 1,00 <abbr class="hint-top" data-hint="Авторский лист - 40 000 печатных знаков">а.л.</abbr></div>
            </div>
            <div class="col-xs-6">
                <div><span class="label label-success"> весь текст </span></div>
            </div>
        </div>
    </div>
</div>
</body>
</html>
""",
}

import io
import os

here = os.path.dirname(os.path.abspath(__file__))
for name, content in F.items():
    path = os.path.join(here, name)
    with io.open(path, "w", encoding="utf-8") as fh:
        fh.write(content)
    print("written", path, len(content.encode("utf-8")), "bytes")
