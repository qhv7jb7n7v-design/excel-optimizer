# Changelog

Все заметные изменения по версиям. Подробные release notes (RU/EN) — в [docs/release-notes/](docs/release-notes/).
Нумерация — [SemVer](https://semver.org/lang/ru/).

All notable changes by version. Full release notes (RU/EN) are in [docs/release-notes/](docs/release-notes/).

## [1.3.0]

«Google Таблицы»: книгу, скачанную из Google Таблиц, программа адаптирует под Excel в копии. Каждую замену видно заранее и
отмечаете её вы. Уменьшение по-прежнему не меняет значения, формулы и вид. / “Google Sheets”: the app adapts, in a copy, a
workbook downloaded from Google Sheets for Excel. Every change is shown beforehand and ticked by you. Making a file smaller
still does not change values, formulas or the look.

### Приложение / The app

- Кнопка «Адаптировать под Excel» и шаг «Замены». Формулы Google записываются так, как их читает Excel, вместо застывших
  остаются значения. Копия сразу и уменьшается. / The button “Adapt for Excel” and the step “Changes”. Google formulas are
  written the way Excel reads them, and values take the place of frozen ones. The copy is made smaller at once.
- «Посмотрите сами»: места, которые программа не меняет, например `ТЕКСТ` с кодами дат и функции, которых в Excel нет. /
  “Have a look yourself”: the places that the app does not change, such as `TEXT` with date codes and functions that Excel
  does not have.
- Починка исправляет и формулы Google, из-за которых Excel может не открыть книгу. / The repair also corrects the Google
  formulas because of which Excel may not open the workbook.
- Файлы Strict, `.xlsb` и `.xlam` не адаптируются. / Strict, `.xlsb` and `.xlam` files are not adapted.
- Простой вид спрашивает и о том, что ускоряет Excel, даже если файл почти не станет меньше: об объединении одинаковых
  стилей, когда их больше тысячи. Появился вопрос о листах без данных. Если спрашивать не о чем, программа так и пишет. /
  The simple view also asks about what makes Excel faster even when the file hardly gets smaller: merging identical
  styles when there are more than a thousand. It now asks about sheets without data too. If there is nothing to ask, the
  app says so.
- Простой вид спрашивает и о неиспользуемых именах, которые ещё работают, сколько бы они ни весили. / The simple view
  also asks about unused names that still work, however little they weigh.
- После сохранения простой вид показывает, что убрано из книги: сколько пустых ячеек, стилей, имён, связей, повторов
  правил. / After saving, the simple view shows what was removed from the workbook: how many empty cells, styles, names,
  links and repeated rules.
- Списки «Подробнее» раскрываются нажатием на текст, а не только на треугольник. / The “Details” lists open with a click on
  the words, not only on the triangle.
- Исправлено: в 1.2.0 простой вид мог остаться на экране «Исправляем и проверяем…», хотя починка уже закончилась. / Fixed:
  in 1.2.0 the simple view could stay on “Fixing and checking…” although the repair was over.

### Проверка / Checks

- Адаптированная копия сравнивается с исходной книгой и со списком замен. Ответы формул программа не считает и с Google не
  сравнивает. / An adapted copy is compared with the original workbook and with the list of changes. The app does not
  calculate the answers of formulas or compare them with Google.
- Книга без листов или без единого видимого листа починенной копии не получает. / A workbook without sheets, or without a
  single visible one, gets no repaired copy.

### xlopt

- Новая команда `xlopt adapt`: показывает замены и места, на которые нужно посмотреть, а с `--accept` записывает копию. / A
  new command, `xlopt adapt`: it shows the changes and the places to look at and, with `--accept`, writes a copy.

## [1.2.0]

«Починка»: книгу, которую Excel может не открыть, программа чинит в копии. Каждую правку видно заранее, заметные
отмечаются отдельно. Уменьшение по-прежнему не меняет значения, формулы и вид. / “Repair”: the app repairs, in a copy, a
workbook that Excel may not open. Every fix is shown beforehand, and noticeable ones are ticked separately. Making a file
smaller still does not change values, formulas or the look.

### Приложение / The app

- Шаг «Починка» и кнопка «Починить книгу». Починка и уменьшение дают один файл, «Книга (fixed)». Список изменений можно
  сохранить. / The step “Repair” and the button “Repair the Workbook”. Repairing and making smaller give one file, “Book
  (fixed)”. The list of changes can be saved.
- Если известную причину исправить нельзя, копии нет, а экран говорит, что сделать вручную. Книги `.xlsb` не чинятся. / If
  a known cause cannot be fixed, there is no copy, and the screen says what to do by hand. `.xlsb` workbooks are not
  repaired.
- Книгу, которую Excel может не открыть, приложение уменьшает только после починки. / The app makes a workbook that Excel
  may not open smaller only after a repair.

### Проверка / Checks

- Починенная копия сравнивается с исходной книгой и со списком правок: лишнее отличие или оставшаяся известная причина –
  копия не сохраняется. / A repaired copy is compared with the original workbook and with the list of fixes: if there is
  another difference, or a known cause is left, the copy is not saved.
- Новые причины, по которым Excel может не открыть книгу. / More reasons why Excel may not open a workbook.

### xlopt

- Новая команда `xlopt repair`: показывает, что не так, а с `--accept` записывает копию. `--list` пишет список изменений. /
  A new command, `xlopt repair`: it shows what is wrong and, with `--accept`, writes a copy. `--list` writes the list of
  changes.
- Справка `validate` говорит, что починенная копия отличается намеренно (код 6). / The help of `validate` says that a
  repaired copy differs on purpose (code 6).

## [1.1.0]

«Простой вид»: программа ведёт по шагам и называет причину, по которой Excel может не открыть книгу. Новых операций нет,
чинить книги она пока не умеет. / “Simple View”: the app leads you through steps and names the reason why Excel may not
open a workbook. There are no new operations, and it cannot repair workbooks yet.

### Приложение / The app

- Простой вид: «Книга → Что нашли → Разрешения → Копия». Он открывается первым у всех. Прежний вид называется
  расширенным: переключатель вверху окна, ⌘1 и ⌘2 в меню «Вид». / The simple view: “Workbook → Findings → Permissions →
  Copy”. It opens first for everyone. The former view is called advanced: a switch at the top of the window, ⌘1 and ⌘2
  in the “View” menu.
- В простом виде программа задаёт не больше четырёх вопросов (и ещё один о подписи, если книга подписана). Последствие
  написано в той же строке, отметка и есть согласие. Если выигрыш – несколько килобайт, программа не спрашивает и
  говорит, что книга уже компактная. / In the simple view the app asks four questions at most (and one more about the
  signature if the workbook is signed). The consequence is in the same line, and a tick is the consent. For a gain of a
  few kilobytes the app does not ask and says that the workbook is already compact.
- В окне подтверждений расширенного вида от отдельного действия можно отказаться: «Не делать это». / In the
  confirmation window of the advanced view a single action can be refused: “Do not do this”.
- Окна сохранения, отказа и отчёта открываются на той книге, к которой относятся, в том числе когда программа не
  впереди. / The windows for saving, for refusals and for reports open on the workbook they belong to, also when the app
  is not in front.
- Если проверка не пропустила копию, экран, когда может, называет вероятную причину и предлагает сохранить без этого
  действия. / If the check refuses the copy, the screen names the likely cause when it can and offers to save without
  that action.

### Анализ, оптимизация и проверка / Analysis, optimization and checks

- 35 причин, по которым Excel может не открыть книгу: место, адреса и что делать. Они стоят первыми в простом виде, в
  «Проблемах» и в отчёте. Книги `.xlsb` проверяются лишь отчасти. / 35 reasons why Excel may not open a workbook: the
  place, the addresses and what to do. They come first in the simple view, in “Problems” and in the report. `.xlsb`
  workbooks are checked only in part.
- Число у операции – то, что она добавляет к обычному сжатию. Раньше у некоторых операций в него попадал и выигрыш от
  сжатия листа. / The figure of an operation is what it adds to ordinary compression. Before, for some operations it
  included the gain from compressing the sheet too.
- Книги с безвредными остатками старых записей (`[trash]`) теперь копируются, остатки остаются как есть. / Workbooks with
  harmless left-overs of old records (`[trash]`) are now copied, and the left-overs stay as they are.
- Книгу с пробелом в имени файла листа (внутри книги, не в названии листа) можно только анализировать: Excel её не
  открывает. 1.0 писала её копию. / A workbook with a space in the name of a sheet file (inside the workbook, not in the
  name of the sheet) is open for analysis only: Excel does not open it. 1.0 wrote a copy of it.
- В необычных книгах связь, имена, стили или миниатюра, которые нельзя безопасно удалить, реже мешают сохранить всю
  копию: они остаются как есть. / In unusual workbooks a link, names, styles or a thumbnail that cannot be removed safely
  keep the whole copy from being saved less often: they stay as they are.

### xlopt

- `optimize` с кодом 6 называет операции, из-за которых копия могла не пройти проверку, и подсказывает, как повторить без
  них или только со сжатием. / `optimize` with code 6 names the operations the refusal may come from and suggests how to
  run again without them or with compression only.

## [1.0.0]

«Стабильная»: новых операций нет. Экраны понятнее, книги со множеством стилей анализируются быстрее, необычные файлы
не мешают работе. / “Stable”: no new operations. The screens are clearer, workbooks with very many styles are analyzed
faster, and unusual files do not get in the way.

### Приложение / The app

- Новое имя: SheetSlim вместо Excel Optimizer. Команда `xlopt` прежняя. Старое приложение удалите сами: для macOS это
  другая программа. / A new name: SheetSlim instead of Excel Optimizer. The `xlopt` command is the same. Delete the old
  app yourself: to macOS it is a different one.
- «Обзор»: кнопка «Оптимизировать книгу…» и строка о том, на сколько примерно можно уменьшить файл (если это хотя бы
  1 %). Там же предупреждение, если Excel может не открыть книгу. Раздел «Оптимизация» стоит сразу после «Обзора». /
  “Overview”: the button “Optimize the Workbook…” and a line about how much smaller the file can be, roughly (if it is
  at least 1%). A warning is there too if Excel may not open the workbook. “Optimization” comes right after
  “Overview”.
- Карточки операций названы по тому, что они делают. Вместо уровня риска – пометка «нужно подтверждение» у тех
  операций, о которых программа спросит. Одна большая цифра итога, остальные – под «Как посчитано». Все причины, по
  которым что-то не меняется, – в одном списке «Что останется как есть и почему». / The cards of operations are named
  by what they do. Instead of a risk level, the operations the app will ask about are marked “needs confirmation”. One
  large figure for the total, the others under “How it is counted”. Every reason why something does not change is in
  one list, “What stays as it is, and why”.
- Экран результата говорит, что проверено: сначала листы, потом файл, и напоминает, что в Excel программа копию не
  открывала. Enter открывает копию в Excel. / The result screen says what was checked, the sheets first, then the
  file, and reminds you that the app did not open the copy in Excel. Enter opens the copy in Excel.
- Стартовый экран объясняет, что будет с книгой, а ход анализа описан простыми словами. / The start screen explains
  what will happen to the workbook, and the progress of the analysis is told in plain words.
- «Проблемы»: ошибки в ячейках названы так, как их показывает русский Excel (`#ПЕРЕНОС!`, `#ВЫЧИСЛ!`, `#ЗАНЯТО!` и
  другие, `#ССЫЛКА!` вместо `#REF!`). `#ДЕЛ/0!` и подобные ошибки больше не стоят под «Предупреждением» вместе с
  `#ИМЯ?`. / “Problems”: in Russian, errors in cells are called as the Russian Excel shows them. `#DIV/0!` and the
  like no longer stand under “Warning” together with `#NAME?`.

### Анализ, оптимизация и проверка / Analysis, optimization and checks

- Книги с тысячами стилей анализируются быстрее и занимают меньше памяти. / Workbooks with thousands of styles are
  analyzed faster and take less memory.
- Высота строк в Excel для Windows: на листе, где задана общая высота строк, в строке теперь остаётся одна пустая
  ячейка, а у строки без ячеек – её стиль. Раньше такие строки могли стать немного выше. `xlopt validate` тоже видит
  эту разницу, поэтому в копии такой книги, сделанной прежней версией, может назвать отличие. / Row heights in Excel
  for Windows: on a sheet with a row height of its own, one empty cell of a row now stays, and a row without cells
  keeps its style. Before, such rows could become slightly taller. `xlopt validate` sees this difference too, so it
  may report it for a copy of such a workbook made by an earlier version.
- Стиль ячейки, названный в сводной таблице или в незнакомой разметке, считается используемым и не удаляется. / A cell
  style named by a PivotTable or in unknown markup counts as used and is not removed.
- Объединение стилей: `GET.CELL` и `EVALUATE` ищутся там, где может стоять формула, и находятся в необычной записи. Те
  же слова в обычном тексте ячейки, фигуры или диаграммы больше не мешают, если в книге нет макросов. / Merging of
  styles: `GET.CELL` and `EVALUATE` are looked for where a formula may stand, and are found in an unusual notation
  too. The same words in the plain text of a cell, a shape or a chart no longer get in the way, unless the workbook
  has macros.
- Необычные файлы: у чтения появились новые пределы, в том числе для книг с необычно большими тегами, а долгое
  сравнение правил ограничено на всю книгу и сразу отменяется. То, что в пределы не поместилось, программа не меняет.
  Книга с редким устройством архива открывается только для анализа, а не заканчивается внутренней ошибкой. / Unusual
  files: reading has new limits, for workbooks with unusually large tags among others; the comparison of rules is
  limited for the whole workbook, and it is cancelled at once. What does not fit the limits is not changed. A workbook
  with a rare archive structure is open for analysis only instead of ending in an internal error.
- Имена и связи: часть файла больше не пропускается только потому, что названа картинкой, шрифтом или настройками
  принтера. Программа смотрит на её содержимое, и имя, найденное там, остаётся. / Names and links: a part of the file is
  no longer passed over just because it is called a picture, a font or printer settings. The app looks at what is in it,
  and a name found there stays.
- Если связанная с листом часть не читается в этих пределах, лист не чистится. / If a part related to a sheet cannot
  be read within these limits, the sheet is not cleaned.
- Если свойства документа (`docProps/app.xml`, `docProps/core.xml`) повреждены, удаление имён и связей не предлагается, а
  отчёт называет причину. Раньше из-за этого не сохранялась вся копия. / If the properties of the document
  (`docProps/app.xml`, `docProps/core.xml`) are damaged, the removal of names and links is not offered, and the report says
  why. Before, the whole copy was refused.
- Копия книги получает права исходного файла, не шире; пока она пишется, её может открыть только владелец. Отчёты и
  списки имён открыты не шире, чем сама книга, а при сравнении двух книг – чем более закрытая из них. Замена старого
  отчёта его прав не расширяет. / A copy of a workbook gets the permissions of the original file, never wider ones;
  while it is being written, only its owner can open it. Reports and lists of names are no more open than the
  workbook, and for two compared workbooks than the more closed of them. Replacing an old report does not widen its
  permissions.
- Комментарий в списке имён больше не называется повреждением части. / A comment in the list of names is no longer
  called damage.

### xlopt

- **`xlopt` не заменяет существующий файл без `--overwrite`: теперь и отчёт** (`--out` у `analyze`, `--report` у
  остальных). Без опции – код 73 до начала работы. Сценарии, которые пишут отчёт на место старого, нужно дополнить. /
  **`xlopt` does not replace an existing file without `--overwrite`, a report included** (`--out` of `analyze`,
  `--report` of the others). Without the option the code is 73, before the work begins. Scripts that write a report
  over an old one need the option.
- Новый код 74: копия записана, а отчёт или список удалённого – нет; `xlopt` скажет, где лежит копия. Папку отчёта он
  проверяет до начала работы. / New code 74: the copy is written, but the report or the list of what was removed is
  not; `xlopt` says where the copy is. It checks the folder of the report before it begins to work.
- Ctrl+C после записи копии больше не говорит «файл не записан»: копия остаётся, отчёт и список дописываются. SIGTERM
  и закрытие терминала прерывают работу так же: временный файл убирается, коды 143 и 129. / Ctrl+C after the copy is
  written no longer says that nothing was written: the copy stays, and the report and the list are still written.
  SIGTERM and closing the terminal interrupt the work in the same way: the temporary file is removed, the codes are
  143 and 129.
- `xlopt optimize` предупреждает, если книга может не открыться в Excel. / `xlopt optimize` warns if the workbook may not
  open in Excel.
- Копия получает и отметку macOS «файл из интернета», если она есть у исходного файла. / The copy also gets the macOS
  mark of a file from the Internet if the original has it.
- Управляющие символы и символы направления текста из имён в книге: в JSON записываются как `\uXXXX`, в Markdown
  заменяются. Адреса в именах не становятся ссылками в отчёте Markdown. / Control characters and characters that turn the
  direction of text in names from the workbook: written as `\uXXXX` in JSON, replaced in Markdown. Addresses in names do not
  become links in the Markdown report.
- Справка `validate` говорит, что невидимые форматы пустых ячеек не сравниваются. `xlopt --help --lang ru` показывает
  справку на нужном языке. / The help of `validate` says that formats of empty cells that show nothing are not
  compared. `xlopt --help --lang ru` shows the help in that language.

## [0.5.0]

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
