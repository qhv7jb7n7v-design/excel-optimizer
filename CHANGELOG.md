# Changelog

Все заметные изменения по версиям. Подробные release notes (RU/EN) — в [docs/release-notes/](docs/release-notes/).
Нумерация — [SemVer](https://semver.org/lang/ru/).

All notable changes by version. Full release notes (RU/EN) are in [docs/release-notes/](docs/release-notes/).

## [0.5.0] — не выпущена / unreleased

«Диагностика»: программа показывает, что в книге не так, и убирает лишние стили ячеек. / “Diagnostics”: the app shows
what is wrong in a workbook and removes unneeded cell styles.

- Раздел «Проблемы» вместо «Находок»: по темам, с «чем грозит» / «почему важно» и «что делать»; в JSON — тема каждой
  проблемы. / “Problems” instead of “Findings”: by topic, with what it can lead to (or why it matters) and what to do; the
  topic of each is in the JSON.
- STYLE-003: удаление неиспользуемых стилей ячеек; в книгах с макросами — с подтверждением `macrosMayUseStyleNames`,
  имена из текста макросов остаются. / STYLE-003: removal of unused cell styles; in workbooks with macros it needs the
  confirmation `macrosMayUseStyleNames`, and names found in the text of macros stay.
- STYLE-002: объединение одинаковых стилей ячеек, подтверждение `namedStyleMerge`, в книгах с макросами ещё и `macrosMayUseStyleNames`. / STYLE-002: merging of identical cell
  styles, confirmation `namedStyleMerge`, in workbooks with macros `macrosMayUseStyleNames` as well.
- Анализ стилей (A-04), формул (A-08) и книг из Google Sheets (GSHEET-001). Формулы программа не исправляет. / Analysis of
  styles (A-04), formulas (A-08) and workbooks from Google Sheets (GSHEET-001). Formulas are not repaired.
- Предупреждение перед сохранением, если книга может не открыться в Excel. / A notice before saving if the workbook may
  not open in Excel.
- «Открыть в Excel» на экране результата; «Новые версии…» в меню и строка о версии старше 60 дней; сама программа в сеть
  не ходит. / “Open in Excel” on the result screen; “New Versions…” in the menu and a line about a version older than 60
  days; the app itself does not go online.
- Окна сохранения копии и отчёта ждут, пока закроется список имён или другой лист, и только потом открываются. / The
  windows that save a copy or a report wait until the list of names or another sheet has closed.
- Сохранённый список имён содержит все имена и связи, а не только показанные. Связи, которые остаются, не спрашивают
  подтверждения. / The saved list of names holds all names and links, not only those shown. Links that stay are not asked
  about.
- Меньше лишних отказов при удалении имён и связей и при проверке копии. / Fewer needless refusals when names and links
  are removed and when a copy is checked.
- Строже: цепочка вычислений спрашивает подтверждение и тогда, когда настройки расчёта не читаются ясно; пороги
  условного форматирования учитываются как формулы; другие части файла не принимаются за настройки принтера; листы
  макросов Excel 4 узнаются надёжнее. / Stricter: the calculation chain asks for a confirmation also when the calculation
  settings cannot be read clearly; thresholds of conditional formats count as formulas; other parts of the file are not
  taken for printer settings; Excel 4 macro sheets are recognized more reliably.
- `xlopt anonymize` (экспериментальная): копии реже повреждаются, разные имена остаются разными, переписывается больше
  служебных мест; файл с комментариями в ZIP отклоняется. / `xlopt anonymize` (experimental): fewer damaged copies,
  different names stay different, more places are rewritten; a file with comments in its ZIP is refused.

## [0.4.0]

«Имена и связи»: удаление имён и внешних связей, которыми в книге ничто не пользуется. Исправления, готовившиеся как
0.3.1, вошли сюда. / “Names and Links”: removal of the defined names and external links that nothing in the workbook uses.
The fixes prepared as 0.3.1 are included.

- NAME-001: удаление неиспользуемых имён по группам — битые, ведущие в другие книги, обычные, скрытые; всегда с
  подтверждением `definedNameRemoval`, для обычных и скрытых — ещё и `plainNameRemoval`. Имена ищутся и в макросах, и в
  запросах Power Query. / NAME-001: removal of unused names by group (broken, pointing to other workbooks, ordinary,
  hidden), always with the confirmation `definedNameRemoval`; ordinary and hidden ones also need `plainNameRemoval`. Names
  are searched for in macros and Power Query queries too.
- LINK-001: удаление внешних связей, на которые ничто не ссылается, вместе с сохранёнными данными; подтверждение
  `externalLinkRemoval`. / LINK-001: removal of external links that nothing refers to, with their saved data; confirmation
  `externalLinkRemoval`.
- В приложении — список всего, что можно удалить, с поиском и сохранением в файл. / In the app, a list of everything that
  can be removed, with search and saving to a file.
- `xlopt validate` не считает удалённые неиспользуемые имена и связи отличием, показывает их число и список; полный
  список — `--removed-list`, и в `xlopt optimize` тоже. / `xlopt validate` does not count removed unused names and links
  as a difference and shows their number and a list; `--removed-list`, also in `xlopt optimize`, writes the full list.
- Имена и внешние связи в анализе (A-06, A-07). / Names and external links in the analysis (A-06, A-07).
- Справка RU/EN ([docs/help/](docs/help/)). / Help in Russian and English.
- Приложение не зависает, если диск долго не отвечает: ожидание видно, и его можно отменить. Выход во время записи
  требует подтверждения и дожидается уборки. / The app does not hang when a disk is slow to answer: the wait is shown and
  can be cancelled. Quitting during a write asks for a confirmation and waits for the clean-up.
- Операция предлагается, только если её части можно и изменить, и потом проверить; части в UTF-16 и повторы в служебных
  частях больше не срывают всю оптимизацию. / An operation is offered only if its parts can be both edited and checked
  afterwards; parts in UTF-16 and repeated entries in the package metadata no longer stop the whole optimization.
- Связь не удаляется, пока её называет любая другая часть книги. / A relationship is not removed while any other part of
  the workbook names it.
- Листы, таблицы, сводные, примечания, миниатюра, настройки принтера и макросы узнаются по содержимому, а не только по
  тому, как их называет файл. / Sheets, tables, pivot tables, notes, the thumbnail, printer settings and macros are
  recognized by their content, not only by what the file calls them.
- Проверка копии отказывает, если пропала связь или объявление части, которая осталась. / The check of the copy refuses
  it if a relationship or a declaration of a part that stays is gone.
- Книга, где одна связь повторена тысячи раз, больше не останавливает анализ и оптимизацию. / A workbook that repeats
  one relationship thousands of times no longer stalls the analysis and the optimization.
- Очень однообразный лист больше не теряет экономию и не останавливает запись из-за предела сжатия, с которым `xlopt`
  читает файлы: начало листа остаётся несжатым, ровно столько, сколько нужно. / A very uniform sheet no longer loses its
  saving, nor stops the write, because of the compression limit with which `xlopt` reads files: just enough of its
  beginning stays uncompressed.
- Книга, где в `styles.xml` список стилей записан дважды, больше не остаётся без копии: строки, высоту которых нельзя
  определить, просто не меняются. / A workbook whose `styles.xml` has a list of styles twice no longer goes without a
  copy: the rows whose height cannot be told are left alone.
- RANGE-003 объединяет одинаковые правила условного форматирования за один проход: раньше в редких случаях часть
  находилась только при повторном запуске на копии. / RANGE-003 merges identical conditional formatting rules in one
  pass: in rare cases some used to be found only when the copy was optimized again.
- Копия листа с большой правкой записывается быстрее: размер, нужный только для отчёта, считается рядом с проверкой
  копии. / A copy with a large changed sheet is written faster: a size that only the report needs is measured beside the
  check of the copy.

## [0.3.0]

«Диапазоны»: меньше пустого на листах и сравнение листов перед сохранением. / “Ranges”: less emptiness on the sheets, and
a comparison of the sheets before saving.

- **Новое по умолчанию:** `xlopt optimize` без `--only` удаляет и пустые ячейки за данными; отказаться —
  `--skip RANGE-001`. / **New by default:** `xlopt optimize` without `--only` also removes empty cells past the data; to
  keep them, use `--skip RANGE-001`.
- RANGE-001: удаление пустых ячеек за данными, в которых ничего не видно; в книгах с макросами — с подтверждением. /
  RANGE-001: removal of empty cells past the data that show nothing; with confirmation in workbooks with macros.
- RANGE-002: снятие формата, заранее заданного для пустых строк за данными, с подтверждением; у пустых столбцов — только
  если от него не зависит высота строк. / RANGE-002: removal of the format set in advance for empty rows past the data,
  with confirmation; for empty columns, only if the row heights do not depend on it.
- Листы без данных по умолчанию не меняются; их очистка — отдельная операция `RANGE-001.noData` с подтверждением
  `blankSheetFormats`: форматы бланков и шаблонов пропадут. / Sheets without data are not changed by default; cleaning
  them is a separate operation, `RANGE-001.noData`, with the confirmation `blankSheetFormats`: blank forms and templates
  lose their formats.
- В книгах с макросами удаление пустых ячеек и снятие формата требуют и подтверждения `usedRangeChange`. / In workbooks
  with macros the removal of empty cells and of formats also needs the confirmation `usedRangeChange`.
- RANGE-003: объединение одинаковых правил условного форматирования, с подтверждением. Если в одном элементе у разных
  правил одинаковый `priority`, на этом листе правила не меняются: какое Excel применит первым, зависит от числа правил
  на листе. / RANGE-003: merging
  of identical conditional formatting rules, with confirmation. If different rules of one element share a `priority`,
  the rules of that sheet stay as they are: which one Excel applies first depends on how many rules the sheet has.
- Сравнение листов копии с исходным файлом перед сохранением (L2) и команда `xlopt validate`. / A comparison of the
  sheets of the copy with the original file before saving (L2), and the `xlopt validate` command.
- **Изменение против 0.2:** `xlopt optimize` и `xlopt anonymize` отказывают с кодом 73, если расширение `--out` не такое,
  как у исходного файла; раньше копия записывалась. / **Changed since 0.2:** `xlopt optimize` and `xlopt anonymize` refuse
  with code 73 if `--out` does not have the extension of the original file; before, the copy was written.
- Копия не сжимается сильнее предела, с которым её читает сам `xlopt`: иначе на очень однообразных листах он мог бы
  отказаться читать собственную копию, хотя данные в ней целы. Если уложиться в предел нельзя, `xlopt optimize` ничего не
  записывает, завершается с кодом 4 и называет часть; операцию, которая её меняет, можно исключить через `--skip`. / A
  copy is not compressed beyond the limit with which `xlopt` itself reads it: otherwise, with very uniform sheets, it could
  refuse to read its own copy, although the data in it is intact. If the limit cannot be met, `xlopt optimize` writes
  nothing, exits with code 4 and names the part; `--skip` leaves out the operation that changes it.
- **Исправление:** цепочка вычислений удаляется, только если это действительно она; раньше в повреждённой книге могла
  удалиться другая часть. Так же проверяются миниатюра и настройки принтера. / **Fix:** the calculation chain is removed
  only if it really is one; before, another part of a damaged workbook could be removed. The thumbnail and the printer
  settings are checked in the same way.
- Анализ диапазонов листов и правил условного форматирования (A-05). / Analysis of sheet ranges and conditional
  formatting rules (A-05).
- План показывает три числа; отчёт об оптимизации сохраняется из приложения. В отчёте об оптимизации теперь могут быть
  имена листов. / The plan shows three figures; the optimization report can be saved from the app. An optimization
  report may now contain the names of sheets.

## [0.2.0]

«Упаковка»: уменьшенная копия книги. / “Packaging”: a smaller copy of a workbook.

- `xlopt optimize` и раздел «Оптимизация» в приложении: PKG-001, PKG-003, META-001, точная оценка до записи,
  проверка копии (L1). / `xlopt optimize` and the Optimization section in the app: PKG-001, PKG-003, META-001, an
  exact estimate before writing, a check of the copy (L1).
- `xlopt anonymize` (экспериментальная; некоторые копии Excel открывает с восстановлением). / `xlopt anonymize`
  (experimental; Excel opens some copies with a repair).

## [0.1.0]

Первая публичная версия «Рентген»: только анализ. / The first public version, “X-ray”: analysis only.

- Проверка формата (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb на уровне пакета; отказ для .xls и
  зашифрованных книг). / Format check (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb at package level;
  .xls and encrypted workbooks are rejected).
- Карта веса, структура книги, картинки, находки. / Weight map, workbook structure, images, findings.
- Приложение для macOS 15+ (Apple silicon) и командная строка `xlopt analyze`; отчёт в Markdown (RU/EN) и JSON. /
  App for macOS 15+ (Apple silicon) and the `xlopt analyze` command line; Markdown (RU/EN) and JSON reports.

[0.4.0]: docs/release-notes/0.4.0.md
[0.3.0]: docs/release-notes/0.3.0.md
[0.2.0]: docs/release-notes/0.2.0.md
[0.1.0]: docs/release-notes/0.1.0.md
