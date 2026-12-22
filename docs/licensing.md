# Лицензии и совместимость

Код репозитория — **FSL-1.1-MIT** (`LICENSE`), правообладатель Stepan Popov, 2026. Текст — официальный шаблон
[getsentry/fsl.software](https://github.com/getsentry/fsl.software/blob/main/FSL-1.1-MIT.template.md) без изменений,
кроме года и имени. Каждая версия через два года после публикации становится доступна и под MIT.

Проверено 12.12.2026 по лицензиям, которые показывает GitHub, и по файлам в `.build/checkouts`. Это инженерная
проверка, а не юридическое заключение.

| Зависимость | Лицензия | Когда | В поставке | Что требуется | Совместимость |
| --- | --- | --- | --- | --- | --- |
| swift-crypto 5.2.0 | Apache-2.0 | 0.1 | да | приложить текст лицензии и `NOTICE.txt` | да |
| swift-asn1 1.7.6 (транзитивно) | Apache-2.0 | 0.1 | только если слинкован | то же | да |
| BoringSSL и XKCP внутри swift-crypto | свои разрешительные (см. пакет) | 0.1 | BoringSSL на Apple не нужен: `Crypto` там — обёртка над CryptoKit | приложить, если окажется в бинарнике | да |
| libxml2, zlib (системные) | MIT, zlib | 0.1 | нет, из macOS | — | да |
| libdeflate 1.27 | MIT | 0.2 | да (вендорен, `Sources/CLibdeflate`) | уведомление об авторских правах и текст (`NOTICE`, `Sources/CLibdeflate/COPYING`) | да |
| Sparkle | MIT-подобная, внутри компоненты BSD и zlib | 0.5 | да | весь его файл `LICENSE` целиком | да |
| SwiftLint | MIT | инструменты | нет | — | не распространяется |
| DocumentFormat.OpenXml 3.5.1 (и `DocumentFormat.OpenXml.Framework` 3.5.1, `System.IO.Packaging` 10.0.x), NuGet | MIT | только CI: `Tools/openxml-check` | нет | — | не распространяются |

**Вывод: несовместимостей нет.** Все зависимости разрешительные, copyleft среди них нет. FSL действует на наш код,
сторонний код остаётся под своими лицензиями — и сейчас, и после перехода в MIT.

**libdeflate** (задача 2.3, T1): v1.27, тег `v1.27`, commit `d168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3` из
https://github.com/ebiggers/libdeflate; SHA-256 `git archive --format=tar.gz v1.27` —
`cab4ec6cd4d4ff155292608332fc9d0cb9a0efe5572bb27731e0df5248187ce8`. Вендорены без изменений только компрессор,
`utils.c` и определение возможностей CPU (arm, x86, riscv — заголовок matchfinder); распаковщик, обёртки gzip/zlib,
adler32 и crc32 не берутся. Те же данные — в `Sources/CLibdeflate/VERSION`. Обновление — только через PR с прогоном
корпуса (ADR-0002, п. 7).

Обязательства к выпуску 0.1: положить тексты сторонних лицензий и `NOTICE` рядом с бинарниками релиза
(и в «О программе», когда появится приложение). При добавлении зависимости — ADR и новая строка в таблице.

## Открытые книги в `Tests/Corpus/public/` (задача 1.8, T4)

24 книги (619 398 байт) из тестовых наборов трёх проектов — для golden-тестов `PublicCorpusGoldenTests` в CI. Книги не
входят в поставку (ни в бинарник, ни в релиз): это тестовые данные репозитория. FSL на них не действует — каждая остаётся
под лицензией своего проекта; рядом с книгами лежат тексты лицензий (`calamine/LICENSE-MIT.md`, `closedxml/LICENSE`,
`poi/LICENSE`) и `poi/NOTICE` (Apache-2.0, раздел 4(d): `NOTICE` распространяется вместе с частями проекта), а
`Tests/Corpus/public/SOURCES.md` — коммит, путь в проекте и SHA-256 каждой книги. Книги не изменены (Apache-2.0, раздел
4(b), отметок об изменениях не требуется). MIT и Apache-2.0 разрешают распространение с уведомлением — с FSL-1.1-MIT
совместимо, copyleft нет.

Отбор (18.12.2026, по истории коммитов проектов на GitHub и по `docProps`): берём только файлы, которые сделали
разработчики проекта или авторы PR для теста, и минимальные примеры с тривиальным содержимым. Исключены — вложения из
баг-репортов с содержимым «из жизни» или неясного происхождения.

| Файл (`Tests/Corpus/public/…`) | Проект | Лицензия | Коммит / путь в проекте | Происхождение | Признак |
| --- | --- | --- | --- | --- | --- |
| `calamine/password_protected.xlsx` | calamine | MIT | `89850f2` `tests/password_protected.xlsx` | PR Aliaksandr Rahalevich, 2023 | шифрование (agile) |
| `calamine/zip_local_header_mismatch.xlsx` | calamine | MIT | `89850f2` `tests/zip_local_header_mismatch.xlsx` | сопровождающий (J. McNamara), 2026 | локальный заголовок ≠ центральный каталог |
| `calamine/vba.xlsm` | calamine | MIT | `89850f2` `tests/vba.xlsm` | автор проекта (J. Tuffe), 2016 | VBA |
| `calamine/macro_sheets.xlsb` | calamine | MIT | `89850f2` `tests/macro_sheets.xlsb` | PR #803, 2026 | .xlsb, макролист Excel 4.0 |
| `calamine/issues.xlsb` | calamine | MIT | `89850f2` `tests/issues.xlsb` | автор проекта, 2016 | .xlsb |
| `calamine/pivots.xlsx` | calamine | MIT | `89850f2` `tests/pivots.xlsx` | PR #559, синтетические данные | сводные таблицы |
| `calamine/picture_richdata.xlsx` | calamine | MIT | `89850f2` `tests/picture_richdata.xlsx` | PR #592/#652, абстрактный градиент | картинка в ячейке |
| `calamine/chart_sheet_range.xlsx` | calamine | MIT | `89850f2` `tests/chart_sheet_range.xlsx` (было `issue438.xlsx`) | минимальный пример к issue #438, данные «x, y» | лист-диаграмма |
| `calamine/too_small.xls` | calamine | MIT | `89850f2` `tests/too_small.xls` | PR #670, 68 байт | не таблица |
| `calamine/cfb_difat_oom.xls` | calamine | MIT | `89850f2` `tests/cfb_difat_oom.xls` | PR #762, 512 байт | битый CFB |
| `calamine/errors.xlsx` | calamine | MIT | `89850f2` `tests/errors.xlsx` | участник проекта, 2016, автор «test» | ошибки в ячейках |
| `closedxml/Other/GoogleSheets/file1.xlsx` | ClosedXML | MIT | `057f597` `ClosedXML.Tests/Resource/Other/GoogleSheets/file1.xlsx` | тестовый ресурс проекта, данные «test1, aaa» | Google Sheets |
| `closedxml/TryToLoad/DialogSheet.xlsx` | ClosedXML | MIT | `057f597` `…/TryToLoad/DialogSheet.xlsx` | сопровождающий (jahav), 2024 | лист-диалог |
| `closedxml/TryToLoad/AllShapes.xlsx` | ClosedXML | MIT | `057f597` `…/TryToLoad/AllShapes.xlsx` | сопровождающий (F. Botha), 2017 | фигуры |
| `closedxml/Other/Cubes/CubeFromRange-Input.xlsx` | ClosedXML | MIT | `057f597` `…/Other/Cubes/CubeFromRange-Input.xlsx` | сопровождающий (jahav), 2023 | OLAP-куб, сводная |
| `closedxml/TryToLoad/FileWithButton.xlsm` | ClosedXML | MIT | `057f597` `…/TryToLoad/FileWithButton.xlsm` | тестовый ресурс, автор «John Doe» | .xlsm, кнопка |
| `poi/poc-xmlbomb.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/poc-xmlbomb.xlsx` | разработчики POI, 2015 (проверки памяти) | XML-бомба |
| `poi/poc-shared-strings.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/poc-shared-strings.xlsx` | то же | огромные sharedStrings |
| `poi/xmldsign/hello-world-signed.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/xmldsign/hello-world-signed.xlsx` | тесты подписи POI, 2014 | цифровая подпись |
| `poi/test.xltx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/test.xltx` | тестовые данные с 2009, одна строка «test» | шаблон .xltx |
| `poi/SimpleStrict.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/SimpleStrict.xlsx` | разработчик POI (N. Burch), 2015 | Strict OOXML |
| `poi/SampleSS.strict.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/SampleSS.strict.xlsx` | то же | Strict OOXML (замена) |
| `poi/Simple.xlsb` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/Simple.xlsb` | разработчик POI, 2014 (bug 56800) | .xlsb |
| `poi/duplicate-filename.xlsx` | Apache POI | Apache-2.0 | `b36e5ca` `test-data/spreadsheet/duplicate-filename.xlsx` | разработчик POI (PJ Fanning), 2024, данные «v1» | повтор имени части в ZIP |

Исключены из черновика дизайна (раздел 8.1, 27 файлов):

| Файл | Почему | Чем покрыт признак |
| --- | --- | --- |
| `calamine/strict_iso_paths.xlsx` | вложение к PR с реальными данными предприятия (номера деталей) | `poi/SampleSS.strict.xlsx` |
| `calamine/backward_slash_part_name.xlsx` | вложение к issue #530 — реальный документ стороннего пользователя | своя фикстура `F-01/pos_xlsx_backslash_names.xlsx` |
| `poi/xssf-enum.xltx.xlsx` | шаблон Microsoft Office с чужим текстом, из баг-репорта | своя фикстура `F-01/pos_xlsm_as_xlsx_ext.xlsx` |
| `poi/poifs/protected_sha512.xlsx` | происхождение не установлено (bug 55544), содержимое зашифровано и не проверяется; признак тот же, что у `calamine/password_protected.xlsx` (agile, SHA-512, AES) | `calamine/password_protected.xlsx` |

Персональные данные: в `docProps` части книг — имена авторов-разработчиков, уже опубликованные в репозиториях проектов;
отчёты в golden JSON имена не содержат (профиль `userJSON`, адреса захешированы).
