# Author.Today для KOReader

Плагин KOReader для просмотра библиотеки Author.Today, офлайн-кеширования доступных пользователю произведений и чтения локальных FB2.

## Структура

```text
_meta.lua                 Метаданные плагина KOReader
main.lua                  Точка входа, меню и библиотечный интерфейс
AuthorTodayClient.lua     Авторизация и HTTP/API Author.Today
AuthorTodayStorage.lua    Кеш, manifest, очередь и обновления
HTML2FB2Lib.lua           Полный Lua-порт HTML2FB2Lib.js
tests/                    Тестовые данные и проверки
```

## Лицензия

Проект распространяется по лицензии MIT.
