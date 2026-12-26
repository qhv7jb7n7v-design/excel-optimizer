# SheetSlim

**RU** · [EN](#english)

Приложение для macOS, которое анализирует файлы Excel, безопасно их уменьшает, чинит книги, которые Excel может не открыть, и адаптирует книги из Google Таблиц. Исходный файл только читается и никогда не изменяется, данные не покидают Mac.

- **Уменьшение** не меняет значения, формулы и вид листов.
- **Починка и адаптация** меняют в копии только то, что вы увидели в списке и отметили.

До версии 0.5 программа называлась Excel Optimizer. Excel – товарный знак Microsoft; SheetSlim не связан с Microsoft и
не одобрен ею.

## Что умеет версия 1.3 «Google Таблицы»

Приложение ведёт по шагам: книга, что нашли, разрешения, копия. Все операции и отчёты по отдельности — в расширенном
виде.

**Новое в 1.3.** Книгу, скачанную из Google Таблиц, программа адаптирует под Excel в копии: записывает формулы так, как их
читает Excel, а вместо «застывших» формул Google оставляет их значения. Каждый вид замен вы отмечаете сами. Ответы формул
программа не считает и с Google не сравнивает. Формулы `ТЕКСТ` с кодами дат и функции, которых в Excel нет, она только
показывает. Подробно — в [справке](docs/help/ru.md#книга-из-google-таблиц).

С версии 1.2 программа чинит копию книги, если нашла, из-за чего Excel может её не открыть, и умеет исправить все
найденные причины: ошибки в записи файла, слишком длинные имена листов и тексты, неверные форматы и шрифты, ссылки на то,
чего в файле уже нет. Каждое заметное изменение вы отмечаете сами. Некоторые причины программа только называет: например,
два листа с одним именем, оформление ячеек, которого в файле нет, нечитаемую часть файла. С такой причиной починенной
копии не будет. Саму копию в Excel программа не открывает, поэтому и не обещает, что Excel её откроет. Подробно — в
[справке](docs/help/ru.md#починка-книги).

Создаёт уменьшенную копию книги:

- **упаковка:** пересжимает части файла, удаляет цепочку вычислений, миниатюру и — с вашего согласия — настройки
  принтера;
- **пустые ячейки за данными**, в которых ничего не видно, удаляет; в книгах с макросами — только с подтверждением;
- **формат, заранее заданный для пустых строк за данными,** убирает — только с подтверждением. У пустых столбцов —
  лишь если от него не зависит высота строк, поэтому формат столбцов часто остаётся;
- **одинаковые правила условного форматирования** объединяет — только с подтверждением;
- **неиспользуемые имена и внешние связи** удаляет — только с подтверждением. Имена разделены на группы, а список всего,
  что можно удалить, виден заранее. Обращения к именам из других книг и документов проверить нельзя;
- **неиспользуемые стили ячеек** удаляет; в книгах с макросами — только с подтверждением;
- **одинаковые стили ячеек** объединяет — только с подтверждением.

Экономия видна до записи: в простом виде — на шаге «Что нашли», в расширенном «Обзор» говорит, на сколько примерно можно
уменьшить файл, а план показывает итог выбора.
Суммы экономии по отдельности, для выбранных и для всех предложенных операций, – под «Как посчитано». Копия проверяется
перед сохранением. Если операция меняла ячейки, строки, столбцы или правила, листы копии сравниваются с исходным файлом:
значения, формулы, видимое оформление. Удалённые имена и связи ещё раз ищутся во всей копии. При отличиях копия не
сохраняется.

Листы без данных по умолчанию не меняются. Их очистка — отдельная операция с подтверждением: если лист — бланк или
шаблон, его заготовленные форматы пропадут. В книгах с макросами удаление ячеек и снятие формата требуют ещё одного
подтверждения: макросы могут обработать меньше строк.

До записи приложение покажет:

- **проверку формата:** можно ли работать с файлом, и если нет — почему (повреждён, зашифрован, старый .xls и т. п.);
- **карту веса:** из чего состоит файл и что в нём занимает больше всего места;
- **структуру:** листы (в том числе скрытые и очень скрытые), таблицы, сводные таблицы, диаграммы, примечания, имена,
  макросы, внешние связи;
- **картинки:** формат, размер, разрешение, точные дубликаты и внешние картинки;
- **стили:** сколько в книге стилей и форматов и сколько места занимает их таблица;
- **проблемы** — по темам, с объяснением «чем грозит» и «что делать»: потерянные ссылки в формулах, следы выгрузки из
  Google Таблиц, несколько десятков причин, из-за которых Excel может не открыть книгу. Многие из этих причин и часть
  формул Google программа исправляет в копии, остальное из этого списка только показывает.

Отчёт анализа и отчёт об оптимизации можно сохранить в Markdown (на языке интерфейса) или JSON. То же самое делает
командная строка `xlopt`; ещё она чинит книги (`xlopt repair`), адаптирует
книги из Google Таблиц (`xlopt adapt`) и сравнивает две книги (`xlopt validate`).

| Формат | Что доступно в 1.3 |
| --- | --- |
| .xlsx, .xlsm, .xltx, .xltm | полный анализ, в том числе Strict Open XML; оптимизация; починка и адаптация, кроме Strict |
| .xlsb | анализ на уровне пакета: части, вес, листы, картинки; содержимое листов глубже структуры не разбирается; оптимизация упаковки. Диапазоны, правила, имена, связи, стили и формулы не проверяются и не меняются, `xlopt validate` такие книги не сравнивает. Починки и адаптации нет |
| .xlam | только анализ |
| .xls (Excel 97–2003) | отказ с советом сохранить как .xlsx |
| зашифрованные и защищённые паролем | отказ с советом снять пароль в Excel |

## Системные требования

- macOS 15 Sequoia или новее;
- Mac с процессором Apple (M1 и новее). Mac с процессором Intel не поддерживаются.

## Установка

Версии публикуются на странице [Releases](https://github.com/qhv7jb7n7v-design/sheetslim/releases). Файлы
версии:

| Файл | Что внутри |
| --- | --- |
| `SheetSlim-<версия>-macos-arm64.zip` | приложение `SheetSlim.app` |
| `xlopt-<версия>-macos-arm64.zip` | командная строка `xlopt`, `LICENSE`, `NOTICE` |
| `SHA256SUMS` | контрольные суммы двух архивов |

1. Скачайте архив и распакуйте его (двойной щелчок в Finder).
2. Перенесите `SheetSlim.app` в папку «Программы».

### Первый запуск

Приложение не подписано сертификатом Apple и не прошло нотаризацию: проект бесплатный, а подпись Apple платная. Оно
подписано локально (ad hoc), работает в песочнице App Sandbox и с Hardened Runtime. Поэтому при первом запуске macOS
предупредит, что не может проверить приложение, и не откроет его. Так бывает с любым приложением вне App Store без
подписи Apple.

На macOS 15 и новее:

1. Дважды щёлкните `SheetSlim.app`. В предупреждении нажмите «Готово» — **не** «Переместить в Корзину».
2. Откройте «Системные настройки → Конфиденциальность и безопасность» и прокрутите до раздела «Безопасность».
3. Рядом с сообщением об SheetSlim нажмите «Все равно открыть» и подтвердите паролем или Touch ID.
4. В следующем окне снова нажмите «Все равно открыть». Дальше приложение запускается как обычно.

Кнопка «Все равно открыть» видна примерно час после попытки запуска. Если её нет, откройте приложение ещё раз. Другие
случаи — в [справке](docs/help/ru.md#установка-и-первый-запуск).

Щелчок правой кнопкой → «Открыть» на macOS 15 и новее больше не обходит эту проверку — нужен путь через Системные
настройки.

### Командная строка `xlopt`

Распакуйте `xlopt-<версия>-macos-arm64.zip`. Если архив скачан браузером, у файла есть атрибут карантина, и macOS не
даст его запустить. Снимите атрибут (или разрешите запуск в «Конфиденциальность и безопасность», как выше):

```bash
xattr -d com.apple.quarantine xlopt
```

Дальше можно запускать `./xlopt` из этой папки или положить его в папку из `PATH`:

```bash
sudo install -m 755 xlopt /usr/local/bin/xlopt
```

### Обезличивание: `xlopt anonymize`

Копия книги, в которой тексты, числа, имена листов и картинки заменены выдуманными той же длины: чтобы показать
разработчику структуру и формулы файла, не показывая данные. Исходный файл не изменяется, данные не покидают Mac
(в коде нет сетевых вызовов, это проверяет CI).

> **Экспериментальная команда.** Проверка результата и аудит остатков не гарантируют, что в копии не осталось
> данных. Просмотрите копию перед публикацией или отправкой. Копию, сделанную с `--scrub-opaque`, Excel может не
> открыть. 17 проверенных копий без этой опции открылись в Excel для Mac и для Windows.

```bash
xlopt anonymize книга.xlsx --out обезличенная.xlsx
```

- `--out` обязателен: имя копии по умолчанию унесло бы имя исходника. Существующий файл заменяется только с
  `--overwrite`. Расширение должно быть как у исходного файла, иначе код 73, в том числе с `--overwrite`.
- `--key-file <путь>` — ключ 32 байта: та же книга и тот же ключ дают ту же копию байт в байт. Без него ключ новый на
  каждый запуск и нигде не сохраняется. У кого есть ключ, тот может проверять догадки по словарю — храните его как
  пароль.
- Макросы, вложенные объекты, картинки в ячейках, Power Query (`DataMashup`) и подписи прочитать нельзя, поэтому без
  `--scrub-opaque` такая книга отклоняется (код 4). С опцией они заполняются заполнителем: копия макросов и запросов
  Power Query лишится, Excel может предложить её восстановить. XML-части не в UTF-8 тоже отклоняются, кроме `customXml`
  в UTF-16: он обезличивается, как обычный XML. Файл с комментариями в ZIP тоже отклоняется: сохраните книгу в Excel
  заново. `.xlsb` не поддерживается: сохраните копию как `.xlsx`.
- Подписанная книга — только с `--confirm signedPackage`: подпись копии станет недействительной.
- Отчёт (`--format md|json`, `--report <путь>`) содержит только числа и имена частей пакета: ни одного значения книги и
  ни имени файла; там же — сколько текстов, чисел, формул, имён листов и адресов заменено. После записи копия
  проходит проверку результата (уровень 1) и аудит: поиск остатков заменённых слов, старых имён листов в формулах, формат и
  размер каждой картинки. Аудит ищет только то, что было заменено, поэтому не гарантирует отсутствия данных.
  Атрибуты, оставленные как есть, но способные хранить текст, перечислены в отчёте — просмотрите их перед отправкой
  файла. В JSON-отчёте поле `stability` равно `experimental`.
- Коды: 0 готово; 2 файл отклонён; 4 копию сделать нельзя; 5 нужно подтверждение; 6 проверка результата не пройдена,
  файл не записан; 64 неверные аргументы; 70 внутренняя ошибка; 73 цель отклонена или не записана; 74 копия записана, а
  отчёт – нет; 130 прервано.

### Проверка контрольной суммы

Положите `SHA256SUMS` рядом со скачанными архивами и выполните в этой папке:

```bash
shasum -a 256 -c SHA256SUMS --ignore-missing
```

Для каждого архива должно быть `OK`. Safari может сам распаковать скачанный архив и удалить его; тогда скачайте архив
ещё раз, например командой `curl -LO <адрес файла со страницы Releases>`.

## Как пользоваться

Подробная справка: что делает каждая операция, чем рискуете и что значат отказы — [docs/help/ru.md](docs/help/ru.md).

**Приложение.** Перетащите файл Excel в окно или нажмите «Выбрать файл…» (⌘O). Можно также открыть книгу в Finder через
«Открыть в программе → SheetSlim». Дальше нажимайте «Далее» и в конце «Сохранить копию…». Анализ можно отменить клавишей Esc. Каждое окно
показывает свой файл, новое окно — ⌘N.

Расширенный вид — ⌘2, обратно в простой — ⌘1. В расширенном к операциям ведёт кнопка «Оптимизировать книгу…» на «Обзоре»
(⇧⌘O), копию сохраняет ⌘S. Сохранить отчёт анализа: «Файл → Экспорт отчёта → Markdown…» (⇧⌘E) или «JSON…». Отчёт об
оптимизации — там же, в подменю «Отчёт оптимизации», или с экрана результата.

**Командная строка.**

```bash
xlopt analyze Книга.xlsx --lang ru
```

```bash
xlopt analyze Книга.xlsx --format json --out Книга.report.json
```

Все опции и коды возврата — `xlopt analyze --help`. Код 0 — отчёт готов, 2 — файл отклонён (отчёт всё равно выводится),
3 — один из модулей анализа завершился с ошибкой, 64 — неверные аргументы, 73 — отчёт не записан. `anonymize` описана выше,
`optimize`, `repair`, `adapt` и `validate` — ниже.

Общее для всех команд:

- Существующий файл — копия, отчёт или список — заменяется только с `--overwrite`. Без него команда ответит кодом 73 ещё
  до начала работы. Так же и с папкой, в которую нельзя записать.
- Ctrl+C, SIGTERM и закрытие окна терминала прерывают работу: недописанных файлов не остаётся, код 130, 143 или 129. Если
  копия уже записана, она остаётся, и отчёт о ней дописывается.
- Код 73 у `optimize` и `anonymize` значит, что копии нет. Код 74 — копия записана, а отчёт или список удалённого нет:
  команда назовёт, где лежит копия.
- У копии книги права исходного файла, но не шире, и та же отметка macOS «файл из интернета». Списки доступа (ACL) и
  другие атрибуты не переносятся. Если перенести не удалось, команда предупредит, но копию запишет.
- Язык: `--lang ru|en`, в том числе `xlopt --help --lang ru`.

#### `xlopt optimize`

Записывает оптимизированную копию; исходный файл не изменяется. По умолчанию применяются все операции низкого риска,
операции среднего риска — только с `--confirm <имена>` (`signedPackage`, `iterativeCalculation`, `printerSettingsReset`
и подтверждения из таблиц ниже):

```bash
xlopt optimize Книга.xlsx --dry-run                      # план и точный размер копии, ничего не записывается
xlopt optimize Книга.xlsx --out Книга.small.xlsx        # записать копию, отчёт «до/после» — в стандартный вывод
xlopt optimize Книга.xlsx --out Книга.small.xlsx --confirm printerSettingsReset --format json --report r.json
```

`--out` обязателен (кроме `--dry-run`); существующий `--out` не заменяется без `--overwrite`; `--out` — никогда не
исходный файл, в том числе жёсткая или символическая ссылка на него. Расширение `--out` должно быть как у исходного
файла, иначе код 73, в том числе с `--overwrite`: книгу с макросами под именем `.xlsx` Excel может не открыть. `--only`
и `--skip` принимают операции (`PKG-001`, `PKG-003`, `META-001.thumbnail`, `META-001.printerSettings` и операции из
таблиц ниже) или модули (`META-001`). Коды возврата: 0 — готово, пробный прогон или оптимизировать нечего; 2 — файл
отклонён; 4 — книгу нельзя записывать (в том числе повреждена часть исходного файла); 5 — нужно подтверждение (операция
названа в `--only` или книга подписана); 6 — проверка результата не пройдена, файл не записан; 64 — неверные аргументы;
70 — внутренняя ошибка; 73 — цель отклонена или не записана; 74 — копия записана, а отчёт или список – нет; 130 —
прервано. Отчёт выводится и при кодах 2, 4, 5, 6. Все опции — `xlopt optimize --help`. Отчёт содержит SHA-256 книги и
имена листов.

Если книга может не открыться в Excel, `optimize` до записи копии предупредит об этом в потоке ошибок, теми же словами,
что и приложение. На код возврата это не влияет.

Операции с листами:

| Операция | Что делает | Подтверждение (`--confirm`) |
| --- | --- | --- |
| `RANGE-001` | удаляет пустые ячейки за данными, в которых ничего не видно | только в книгах с макросами — `usedRangeChange`: макросы могут обработать меньше строк |
| `RANGE-001.noData` | удаляет такие же пустые ячейки на листах без данных | `blankSheetFormats`: если лист — бланк, его форматы (даты, числа, ведущие нули) пропадут; в книгах с макросами — ещё и `usedRangeChange` |
| `RANGE-002` | убирает формат, заранее заданный для пустых строк за данными; у пустых столбцов — только если от него не зависит высота строк | `futureInputFormat`: данные, введённые туда позже, могут получить обычный формат; в книгах с макросами — ещё и `usedRangeChange` |
| `RANGE-003` | объединяет одинаковые правила условного форматирования | `conditionalFormatMerge`: правка общего правила изменит весь его диапазон |

Имена и связи. Все операции — среднего риска:

| Операция | Что делает | Подтверждение (`--confirm`) |
| --- | --- | --- |
| `NAME-001.broken`, `NAME-001.external` | удаляет неиспользуемые имена: битые (ссылаются на удалённое, `#ССЫЛКА!`) и ведущие в другие книги | `definedNameRemoval` |
| `NAME-001.ordinary`, `NAME-001.hidden` | удаляет неиспользуемые обычные и скрытые имена | `definedNameRemoval` и `plainNameRemoval` |
| `LINK-001` | удаляет внешние связи (с другими книгами), на которые ничто не ссылается, вместе с сохранёнными данными | `externalLinkRemoval` |

Обращения к именам из других книг, документов и макросов проверить нельзя. `--only NAME-001` называет только первые две
группы. `--removed-list` пишет после копии тот же список удалённого, что и `xlopt validate`; адреса связей и URL в нём и в
отчёте заменены хешами, а остальной текст имени (имя сервера, адрес почты) виден: перед отправкой другим просмотрите
список. Существующий список без `--overwrite` не заменяется.

```bash
xlopt optimize Книга.xlsx --out Книга.small.xlsx --confirm definedNameRemoval,externalLinkRemoval --removed-list удалено.txt
```

Стили ячеек:

| Операция | Что делает | Подтверждение (`--confirm`) |
| --- | --- | --- |
| `STYLE-003` | удаляет неиспользуемые стили ячеек; имена, найденные в тексте макросов, остаются | только в книгах с макросами — `macrosMayUseStyleNames`: макрос, который собирает имя стиля из частей, остановится с ошибкой |
| `STYLE-002` | объединяет одинаковые стили ячеек | `namedStyleMerge`: правка общего стиля изменит все его ячейки; в книгах с макросами — ещё и `macrosMayUseStyleNames` |

**Изменение против 0.2.** `xlopt optimize` без `--only` теперь удаляет и пустые ячейки за данными (`RANGE-001`; в книгах
с макросами — только с подтверждением). Данные, введённые туда позже, могут получить обычный формат. Чтобы ячейки
остались, добавьте `--skip RANGE-001`:

```bash
xlopt optimize Книга.xlsx --out Книга.small.xlsx --skip RANGE-001
xlopt optimize Книга.xlsx --out Книга.small.xlsx --confirm futureInputFormat,conditionalFormatMerge
```

В книге с макросами (.xlsm, .xltm) `RANGE-001` и `RANGE-002` ждут и `usedRangeChange`:

```bash
xlopt optimize Книга.xlsm --out Книга.small.xlsm --confirm usedRangeChange                      # RANGE-001
xlopt optimize Книга.xlsm --out Книга.small.xlsm --confirm futureInputFormat,usedRangeChange    # RANGE-001 и RANGE-002
```

На листах без данных `RANGE-001` и `RANGE-002` ничего не меняют: в бланке или шаблоне заготовленный формат нужен. Если
бланков в книге нет, а пустых ячеек много, подтвердите очистку отдельно: файл может стать меньше.

```bash
xlopt optimize Книга.xlsx --out Книга.small.xlsx --confirm blankSheetFormats
```

`--skip RANGE-001` исключает и `RANGE-001.noData`. С `--only RANGE-001` она выбирается, только если дано её
подтверждение.

Операция среднего риска выбирается сама, когда даны все её подтверждения и её не исключили `--skip` или `--only`.
`RANGE-003` не объединяет правила «повторяющиеся» и «уникальные значения», «первые и последние», «выше и ниже
среднего»: удаляются только точные копии на том же диапазоне. Макросы, которые обращаются к правилам по номеру, после
объединения проверьте.

`RANGE-002`, `RANGE-003` и `NAME-001` наводят порядок и могут не уменьшить файл. Если вы их подтвердили, копия
сохраняется и без экономии; план и отчёт скажут, на сколько она больше. `--dry-run` считает размер копии точно, а
экономию операций по отдельности — иногда примерно.

#### `xlopt repair`

Чинит книгу, которую Excel может не открыть, в копии. Без `--accept` и `--out` только показывает, что не так, что изменится
и что теряется, и подсказывает нужные `--accept`:

```bash
xlopt repair Книга.xlsx --lang ru
```

Согласиться со списком, записать копию и полный список изменений:

```bash
xlopt repair Книга.xlsx --accept all --out "Книга (fixed).xlsx" --list изменения.csv
```

`all` не включает пять видов, при которых теряется часть данных или формула: `header`, `not-number`, `long-text`,
`rounding`, `address`. Их нужно назвать самому, например `--accept all,long-text`, иначе копии не будет (код 5), а команда
подскажет, чего не хватает. Соглашайтесь, только если потеря вам подходит: прежние тексты и формулы целиком записывает
`--list`, на экране длинный текст заменён его длиной.

- Копия записывается, только если согласие дано на всё. Осталась хоть одна известная причина — копии нет.
- Копия сразу и уменьшается: выполняются операции низкого риска, остальные — с `--confirm`, как у `optimize`. Только
  починить — `--no-optimize`.
- Своё имя для листа с длинным именем: `--sheet-name "старое=новое"`.
- В отчёте нет текстов ячеек и формул. В списке `--list` они есть: просмотрите его, прежде чем отправлять.
- Коды: 0 — готово, список показан или чинить нечего; 4 — есть причина, которую программа не исправляет; 5 — нужно
  согласие или подтверждение; 6 — проверка не пройдена, копии нет. Все коды — `xlopt repair --help`.

#### `xlopt adapt`

Готовит к работе в Excel книгу, скачанную из Google Таблиц. Без `--accept` и `--out` только показывает, что изменится, что
теряется и что посмотреть самим, и подсказывает нужные `--accept`:

```bash
xlopt adapt Книга.xlsx --lang ru
```

Согласиться со списком, записать копию и полный список изменений:

```bash
xlopt adapt Книга.xlsx --accept all,formula-to-value --out "Книга (fixed).xlsx" --list изменения.csv
```

`all` не включает три вида, при которых теряется формула или прежнее значение: `formula-rewritten` — похожая формула
Excel, `formula-to-value` — последнее значение вместо формулы, `error-value` — ошибка вместо текста с её названием.
Назовите те, что есть в списке первой команды, иначе копии не будет (код 5).

- Ответы формул программа не считает и с Google не сравнивает: сверьте места из списка сами.
- Если книга ещё и повреждена, починка входит в тот же список. `repair` из формул Google берёт только те, из-за которых
  Excel может не открыть книгу.
- Книги `.xlsb`, `.xlam` и файлы Strict не адаптируются (код 4).
- Остальное — как у `repair`: копия сразу уменьшается, `--no-optimize` это отключает, формулы и тексты есть только в
  `--list`. Коды — `xlopt adapt --help`.

#### `xlopt validate`

Сравнивает исходный файл и копию: значения, формулы, видимое оформление, ширину столбцов, высоту строк, условное
форматирование и остальные части. Форматы, которых сейчас не видно, например числовой формат пустой ячейки, не
сравниваются: данные, введённые туда позже, могут выглядеть иначе. Обе книги только читаются:

```bash
xlopt validate Книга.xlsx Книга.small.xlsx --lang ru
```

Команда сделана для копий, записанных `xlopt` или приложением. Книга, пересохранённая в Excel, покажет много отличий:
Excel перенумеровывает стили и общие строки. Книги `.xlsb` не сравниваются. Коды возврата: 0 — отличий нет; 6 — есть
отличия; 2 — файл нельзя сравнить или сравнение неполное (например, связь книги со стилями повторена); 64 — неверные
аргументы; 70 — внутренняя ошибка; 73 — отчёт не записан; 130 — прервано. Отчёт не показывает, что убрано намеренно:
пустые ячейки, формат пустых строк и столбцов, повторы одинаковых правил. Сравнение не заменяет открытие копии в Excel.
Отчёт содержит имена обоих файлов и имена листов с отличиями.

Починенная или адаптированная копия отличается от исходной книги намеренно, поэтому код будет 6. Что изменено, сказано в
отчёте `xlopt repair` или `xlopt adapt`, полный список — в файле `--list`.

## Приватность

- Файлы не покидают Mac: у приложения нет доступа к сети, телеметрии и журналов нет.
- Исходный файл открывается только для чтения. Приложение не может сохранить отчёт поверх анализируемой книги.
- **Сохранённый отчёт (Markdown или JSON) содержит имя файла, имена листов, таблиц и сводных таблиц, кодовые имена VBA,
  до 200 неиспользуемых имён, до пяти имён стилей, адреса ячеек с проблемами и SHA-256 книги.** Путь к файлу и значения
  ячеек в отчёт не попадают. Адреса внешних связей и внешних картинок заменены хешами, ключ для них новый при каждом
  сохранении.
- **Отчёт об оптимизации содержит SHA-256 книги и имена листов.** Имени файла, пути и значений ячеек в нём нет.
- **Список удалённых имён и связей содержит сами имена и их содержимое,** удалённые имена называет и отчёт
  `xlopt validate`. Адреса связей и URL в списке заменены хешами, остальной текст виден.
- **Список изменений после починки содержит имена листов, формулы и тексты ячеек** до и после исправления.
- Прежде чем отправлять любой отчёт другим, просмотрите его: имена файлов и листов сами могут раскрыть лишнее.

## Сообщить о проблеме

[Issues](https://github.com/qhv7jb7n7v-design/sheetslim/issues): версия macOS, версия SheetSlim, что
сделали и что увидели. Не прикладывайте конфиденциальные книги и отчёты по ним — опишите структуру словами или
приложите JSON-отчёт, если имена в нём можно показывать.

## Лицензия

[FSL-1.1-MIT](LICENSE) — исходный код открыт, конкурирующее коммерческое использование запрещено; через два года
после выпуска каждая версия переходит под лицензию MIT. Сторонние компоненты и тестовые данные — [NOTICE](NOTICE) и
[docs/licensing.md](docs/licensing.md).

## Разработка

Требования: macOS 15+, Apple Silicon, Swift 6.2+ (для ядра и `xlopt` достаточно Command Line Tools, для приложения
нужен Xcode 16+). Документы проекта в `docs/` — на русском.

```bash
swift build
```

```bash
Tools/test.sh
```

```bash
swift run xlopt analyze <книга.xlsx> --lang ru
```

Приложение: проект `App/`, экраны и view models — таргет `XLApp`. Release-сборка — в
`.build/xcode/Build/Products/Release/SheetSlim.app`, подпись ad hoc, App Sandbox и Hardened Runtime.
`Tools/build-app.sh` записывает в приложение дату коммита (`XLSourceDate`): от неё считается возраст версии. В сборке из
Xcode даты нет, и приложение о возрасте молчит.

```bash
Tools/build-app.sh
```

```bash
Tools/check-app.sh
```

Файлы версии (`.build/dist/<версия>/`: два архива и `SHA256SUMS`) собирает `Tools/package-release.sh`. Перед
выпуском — с `--release`: дерево без изменений, версия `xlopt` (`Sources/XLReport/Version.swift`) и приложения
(`MARKETING_VERSION`) совпадают. Скрипт распаковывает готовые архивы и проверяет их снова. В CI те же файлы
собираются на macOS 26 и запускаются на macOS 15 (задание `macos15`): сверка `xlopt analyze` с эталонами по всем
фикстурам и запуск приложения.

```bash
Tools/package-release.sh --release
```

### Эталоны отчётов

Отчёты по всем фикстурам лежат в `Tests/Fixtures/Report/` и сравниваются байт в байт на macOS и Linux. Правило
обновления:

1. Эталоны пишутся только локально; в CI (`CI=true`) тест с этой переменной падает.

   ```bash
   XLOPT_UPDATE_GOLDEN=1 Tools/test.sh
   ```

2. Обновление — отдельным коммитом с префиксом `golden:` и причиной; в ревью смотрится diff эталонов.
3. Удаление, переименование или смена смысла поля — `schemaVersion` модуля +1 (для корня отчёта —
   `reportFormatVersion` +1) в том же коммите. Новое поле версию не поднимает.
4. Тексты отчёта — в `Localization/*.xcstrings`; после правки выполнить `python3 -I Tools/strings.py generate`.
5. `Tests/Fixtures/Report/full/<набор>/<фикстура>.json` — полный отчёт `release01` (профиль `userJSON`, тестовый ключ) по каждой фикстуре F-01…A-03; тест `ReportFullGoldenTests` (`XLModulesTests`, только macOS). `XLOPT_UPDATE_GOLDEN=1` печатает список реально изменённых эталонов (`golden updated: …`); если изменилось больше 20 — в сообщении коммита `golden:` одна общая причина.
6. `Tests/Corpus/public/` — 24 открытые книги calamine, ClosedXML и Apache POI (MIT / Apache-2.0, без изменений, лицензии и `SOURCES.md` рядом, `NOTICE` в корне); `PublicCorpusGoldenTests` сверяет их отчёты с `Tests/Fixtures/Report/corpus/`, рендерит MD RU/EN и проверяет, что книга не изменилась. Новые книги — только синтетические тестовые файлы проектов с разрешающей лицензией, запись в `docs/licensing.md`.

### Тесты корпуса

**Одна команда (ворота, перед релизом и после правок в `Sources/`).** `Tools/corpus.py` собирает `xlopt` в release,
прогоняет каждую книгу корпуса отдельным процессом три раза (JSON `--corpus`, Markdown RU, Markdown EN), проверяет
инварианты, запускает Swift-наборы корпуса и пишет `corpus/runs/<дата>_<коммит>/` (`results.jsonl`, `summary.md`,
`reports/`) — всё вне репозитория. Код возврата ≠ 0 при провале. Около 6 минут на 290 книгах.

```bash
python3 -I Tools/corpus.py gate                     # набор gate-0.1 (25 + 25) → corpus/gates.json, один раз
head -c 32 /dev/urandom > corpus/private/.redaction-key; chmod 600 corpus/private/.redaction-key   # один раз
python3 -I Tools/corpus.py run --gate gate-0.1      # весь корпус; отчёт отдельно по набору ворот
python3 -I Tools/corpus.py run --only-gate --skip-swift   # быстро: только 50 книг набора, без Swift-наборов
```

Снимок отчётов (вне репозитория, `corpus/snapshots/current/`) принимается только явно. `diff` сравнивает прогон со
снимком по смыслу: по книге одна строка — вердикт, статусы модулей, коды находок (+/−), ключевые числа A-01…A-03,
число изменившихся прочих полей; пометки скорости (> 10 % и > 0,2 с) и памяти — только информативно. Значения из
книг не печатаются. Код возврата `diff` — 1, если отличается хотя бы одна книга.

```bash
python3 -I Tools/corpus.py diff <прогон>      # имя папки в corpus/runs/ или путь
python3 -I Tools/corpus.py accept <прогон>    # после просмотра diff; прогон с провалами — только с --force
```

Большие книги (НФТ-9, информативно для 0.1): синтетика 100 и 500 МБ делается детерминированно, замер — медиана трёх
запусков `xlopt analyze`, результат — `corpus/runs/baseline.json`; цель — ≤ 60 с и ≤ 1,5 ГБ памяти.

```bash
python3 -I Tools/fixtures/make_large.py --size-mb 100 --out corpus/synthetic/large-100mb.xlsx
python3 -I Tools/corpus.py bench corpus/synthetic/large-100mb.xlsx corpus/synthetic/large-500mb.xlsx
```

Сверка карты веса A-01 (ворота 0.1, ручная сверка на 10 книгах): `python3 -I Tools/corpus.py weightcheck` — байты частей по собственному разбору записей ZIP и `zipinfo -l` против `xlopt analyze --format json`; `--gate gate-0.1` — по всем ZIP-книгам набора.

Ворота 0.2 (задачи 2.8, 2.9: V-01, V-02, Q-02) — запись копии и независимая сверка с исходником по частям, вне
репозитория, копии удаляются сразу после проверки. `roundtrip` запускает `xlopt optimize --confirm <все>` (все LOW и
все MEDIUM) отдельным процессом и проверяет: код выхода (0, 2, 4 — ответы, прочие — провал), L1 из отчёта, размер и
SHA-256 исходника в отчёте, исчезнувшие части (только цели связей calcChain, printerSettings, thumbnail и пустые
`.rels`), сырые сжатые байты нетронутых частей, содержимое пережатых, правки (лист теряет только `r:id` удалённой
связи, `.rels` и `[Content_Types].xml` — только целые записи), `xlopt analyze` до и после по смыслу, повторный
`--dry-run` результата (нечего оптимизировать). `noop` пишет копию с пустым планом через `NoopCorpusTests` (в CLI пустой
выбор ничего не пишет) и сверяет все части побайтно, включая сжатые данные. `--compare` сравнивает с прошлым прогоном
до байта результата (детерминизм). `gate02` строит набор `gate-0.2` (100 книг) из строк полного `roundtrip`.

```bash
python3 -I Tools/corpus.py roundtrip --rows corpus/runs/<папка>/rt-1.jsonl          # оба корпуса
python3 -I Tools/corpus.py gate02 corpus/runs/<папка>/rt-1.jsonl                    # набор gate-0.2 → gates.json
python3 -I Tools/corpus.py roundtrip --gate gate-0.2 --only-gate --compare corpus/runs/<папка>/rt-1.jsonl
python3 -I Tools/corpus.py noop --release --gate gate-0.2 --rows corpus/runs/<папка>/noop-1.jsonl
```

Провал: сигнал, код 70 или тайм-аут (120 с) на любом процессе; код 3; исходник изменился (SHA-256, mtime) или в его
папке появился файл; код выхода не совпал с вердиктом эталона F-01 (известные случаи — `KNOWN_EXIT`); SHA-256 не
совпал с манифестом или `gates.json`; в Markdown остался ключ текста; упал любой из Swift-наборов; в `summary.md`
попало слово из Markdown приватной книги. В `summary.md` и в выводе — только имена `cNNN`, имена открытых книг, коды и
числа. Параметры — `python3 -I Tools/corpus.py run --help`.

Ворота 0.4 — имена и связи: `check04` запускает на каждой книге `optimize` со списком удалённого и `validate`, сверяет
удалённое и все части с эталоном и проверяет оценку и повторный прогон. `gate04` собирает набор `gate-0.4` (200 книг)
из строк пробного прогона.

```bash
python3 -I Tools/corpus.py check04 --offers --rows corpus/runs/<папка>/offers.jsonl   # только dry run
python3 -I Tools/corpus.py gate04 corpus/runs/<папка>/offers.jsonl                     # набор gate-0.4 → gates.json
python3 -I Tools/corpus.py check04 --gate gate-0.4 --only-gate --baseline <xlopt 0.3> --rows corpus/runs/<папка>/check04.jsonl
```

Корпуса настоящих книг лежат вне репозитория, в CI эти тесты пропускаются. Они читают все части каждой книги,
разбирают XML и проверяют инварианты (баланс байтов, повторяемость, исходник не изменён). Печатаются только имена
файлов и коды.

```bash
XLOPT_CORPUS_PRIVATE=<папка> XLOPT_CORPUS_PUBLIC=<папка> Tools/test.sh --filter CorpusTests
```

Сверка вердиктов с эталоном F-01: сначала получить его ответы по тем же файлам (имена файлов не должны повторяться),
потом добавить переменную `XLOPT_F01_REFERENCE`.

```bash
find <папка> -type f -name '*.xls*' -print0 | xargs -0 python3 -I Tools/fixtures/f01_reference_detector.py > <файл>.jsonl
```

Анализаторы A-01…A-03 по корпусам: инварианты, повторяемость и сверка ключевых метрик с Python-эталонами. Сначала
получить метрики эталонов по тем же папкам (в JSONL есть имена файлов — держать его вне репозитория):

```bash
python3 -I Tools/fixtures/corpus_metrics.py <папка> >> <файл>.jsonl
```

```bash
XLOPT_CORPUS_PRIVATE=<папка> XLOPT_CORPUS_PUBLIC=<папка> XLOPT_ANALYZER_REFERENCE=<файл>.jsonl Tools/test.sh --filter AnalyzerCorpus
```

Мутации байтов XML-частей фикстур идут в обычном прогоне выборочно; `XLOPT_MUTATION_FULL=1` берёт каждый байт.

Скорость анализа и разбора ссылок на картинки (release): `XLModulesBenchmarks` с `XLOPT_BENCH_FILE` и
`XLOPT_BENCH_PART`.

Скорость пути ZIP → inflate → SAX2 на одной части (release):

```bash
XLOPT_BENCH_FILE=<книга.xlsx> XLOPT_BENCH_PART=/xl/worksheets/sheet1.xml Tools/test.sh -c release --filter XLPackageBenchmarks
```

Проверки, которые выполняет CI: `Tools/check-imports.sh`, `Tools/format.sh --lint`, `Tools/lint.sh` (вместе с ним —
`Tools/check-report-types.sh` и `Tools/strings.py check`), `Tools/build-app.sh`, `Tools/check-app.sh`.
Решения — `docs/adr/`, техкарты — `docs/techcards/`, фикстуры и их эталоны — `Tools/fixtures/README.md`.

## English

A macOS app that analyzes Excel files, safely makes them smaller, repairs workbooks that Excel may not open and adapts
workbooks from Google Sheets. The source file is only read and never modified, and no data leaves your Mac.

- **Making a file smaller** does not change the values, the formulas or the look of the sheets.
- **A repair and an adaptation** change in the copy only what you saw in the list and ticked.

Up to version 0.5 the app was called Excel Optimizer. Excel is a trademark of Microsoft; SheetSlim is not affiliated with
or endorsed by Microsoft.

### What version 1.3 "Google Sheets" does

The app leads you through steps: workbook, findings, permissions, copy. All the operations and reports one by one are in the
advanced view.

**New in 1.3.** The app adapts, in a copy, a workbook downloaded from Google Sheets for Excel: it writes formulas the way
Excel reads them and keeps the values in place of “frozen” Google formulas. You tick each kind of change yourself. The app
does not calculate the answers of formulas or compare them with Google. Formulas with `TEXT` and date codes, and functions
that Excel does not have, are only shown. Details are in the [help](docs/help/en.md#a-workbook-from-google-sheets).

Since version 1.2 the app repairs a copy of a workbook if it has found what may keep Excel from opening it and can fix all
the causes it found: errors in how the file was written, sheet names and texts that are too long, wrong formats and fonts,
references to what is no longer in the file. You tick every noticeable change yourself. Some causes the app only names: for
example, two sheets with the same name, cell formatting that is not in the file, a part of the file that cannot be
read. With such a cause there is no repaired copy. The app does not open the copy in Excel, so it does not promise
that Excel will open it. Details are in the [help](docs/help/en.md#repairing-a-workbook).

It makes a smaller copy of a workbook:

- **packaging:** it recompresses the parts of the file and removes the calculation chain, the thumbnail and, with your
  consent, the printer settings;
- **empty cells past the data** that show nothing are removed; in workbooks with macros, only with confirmation;
- **the format set in advance for empty rows past the data** is removed, only with confirmation. For empty columns, only
  if the row heights do not depend on it, so column formats often stay;
- **identical conditional formatting rules** are merged, only with confirmation;
- **unused defined names and external links** are removed, only with confirmation. Names are in groups, and a list of
  everything that can be removed is shown beforehand. References to the names from other workbooks and documents cannot be
  checked;
- **unused cell styles** are removed; in workbooks with macros, only with confirmation;
- **identical cell styles** are merged, only with confirmation.

The saving is shown before writing: in the simple view on the “Findings” step; in the advanced view the “Overview” says
roughly how much smaller the file can be, and the plan gives the total of the selection. Two sums of the savings of each
operation alone, for the selected operations and for all the offered ones, are under “How it is counted”. The copy is
checked before it is saved. If an operation changed cells, rows, columns or rules, the sheets of the copy are compared
with the original file: values, formulas, visible formatting. Removed names and links are searched for once more in the
whole copy. If anything differs, the copy is not saved.

Sheets without data are not changed by default. Cleaning them is a separate operation with a confirmation: if a sheet is
a blank form or a template, its formats set in advance are lost. In workbooks with macros, removing cells and formats
needs one more confirmation: macros may go through fewer rows.

Before anything is written, the app shows:

- **format check:** whether the file can be worked with, and if not, why (damaged, encrypted, old .xls and so on);
- **weight map:** what the file consists of and what takes the most space;
- **structure:** sheets (hidden and very hidden too), tables, PivotTables, charts, notes and comments, defined names,
  macros, external links;
- **images:** format, size, resolution, exact duplicates and external images;
- **styles:** how many styles and formats the workbook has and how much space their table takes;
- **problems** — by topic, with what each can lead to and what to do: lost references in formulas, traces of an export
  from Google Sheets, several dozen reasons why Excel may not open the workbook. The app fixes many of these
  reasons and some of the Google formulas in a copy; everything else on this list it only shows.

The analysis report and the optimization report can be saved as Markdown (in the interface language) or JSON. The `xlopt`
command line does the same; it also repairs workbooks (`xlopt repair`), adapts workbooks from Google
Sheets (`xlopt adapt`) and compares two workbooks (`xlopt validate`).

| Format | In 1.3 |
| --- | --- |
| .xlsx, .xlsm, .xltx, .xltm | full analysis, Strict Open XML included; optimization; repair and adaptation, except Strict |
| .xlsb | package-level analysis: parts, weight, sheets, images; sheet content is not read beyond its structure; packaging optimization. Ranges, rules, names, links, styles and formulas are neither checked nor changed, and `xlopt validate` does not compare such workbooks. No repair or adaptation |
| .xlam | analysis only |
| .xls (Excel 97–2003) | rejected, with advice to save as .xlsx |
| encrypted and password-protected | rejected, with advice to remove the password in Excel |

### Requirements

- macOS 15 Sequoia or later;
- a Mac with Apple silicon (M1 or later). Intel Macs are not supported.

### Installation

Versions are published on the [Releases](https://github.com/qhv7jb7n7v-design/sheetslim/releases) page:

| File | Contents |
| --- | --- |
| `SheetSlim-<version>-macos-arm64.zip` | the app, `SheetSlim.app` |
| `xlopt-<version>-macos-arm64.zip` | the `xlopt` command line, `LICENSE`, `NOTICE` |
| `SHA256SUMS` | checksums of the two archives |

1. Download the archive and unpack it (double-click in Finder).
2. Move `SheetSlim.app` to the Applications folder.

#### First launch

The app is not signed with an Apple certificate and not notarized: the project is free, and Apple signing is paid. It
is signed locally (ad hoc) and runs in the App Sandbox with the Hardened Runtime. So on first launch macOS warns that
it cannot verify the app and does not open it. This happens with any app outside the App Store without Apple signing.

On macOS 15 and later:

1. Double-click `SheetSlim.app`. In the warning, click “Done” — **not** “Move to Trash”.
2. Open System Settings → Privacy & Security and scroll to the Security section.
3. Next to the message about SheetSlim, click “Open Anyway” and confirm with your password or Touch ID.
4. In the next window, click “Open Anyway” again. From then on the app opens as usual.

The “Open Anyway” button is there for about an hour after you try to open the app. If it is not, open the app once more.
Other cases are in the [help](docs/help/en.md#installation-and-first-launch).

Control-click → Open no longer bypasses this check on macOS 15 and later: use System Settings.

#### The `xlopt` command line

Unpack `xlopt-<version>-macos-arm64.zip`. If a browser downloaded the archive, the file carries the quarantine
attribute and macOS will not run it. Remove the attribute (or allow it in Privacy & Security, as above):

```bash
xattr -d com.apple.quarantine xlopt
```

Then run `./xlopt` from that folder, or put it in a folder on your `PATH`:

```bash
sudo install -m 755 xlopt /usr/local/bin/xlopt
```

#### Anonymizing: `xlopt anonymize`

A copy of a workbook in which texts, numbers, sheet names and images are replaced by made-up ones of the same
length: to show a developer the structure and the formulas of a file without showing the data. The source is never
changed and the data does not leave the Mac (the code has no network calls; CI checks that).

> **Experimental command.** The result check and the audit of left-overs do not guarantee that no data is
> left in the copy. Look the copy over before you publish or send it. Excel may not open a copy made with
> `--scrub-opaque`. The 17 copies we checked without this option opened in Excel for Mac and for Windows.

```bash
xlopt anonymize book.xlsx --out anonymized.xlsx
```

- `--out` is required: a default name would carry the name of the source. An existing file is replaced only with
  `--overwrite`. The extension must be that of the original file, otherwise the code is 73, with `--overwrite` too.
- `--key-file <path>` is a 32-byte key: the same book and key give the same copy byte for byte. Without it the key is
  new on every run and is kept nowhere. Whoever has the key can check guesses against a dictionary: keep it like a
  password.
- Macros, embedded objects, pictures in cells, Power Query (`DataMashup`) and signatures cannot be read, so without
  `--scrub-opaque` such a book is refused (code 4). With it they are filled with a filler: the copy loses the macros and
  Power Query queries, and Excel may offer to repair it. XML parts not in UTF-8 are refused too, except `customXml` in
  UTF-16: it is anonymized like ordinary XML. A file with comments in its ZIP is refused as well: save the book again in
  Excel. `.xlsb` is not supported: save a copy as `.xlsx`.
- A signed book needs `--confirm signedPackage`: the signature of the copy becomes invalid.
- The report (`--format md|json`, `--report <path>`) holds numbers and names of package parts only: no value of the
  book and no file name; it also counts the texts, numbers, formulas, sheet names and addresses replaced. The
  written copy goes through the result check (level 1) and the audit: left-overs of replaced words, old sheet names in
  formulas, the format and size of every image. The audit looks only for what was replaced, so it does not guarantee
  that no data is left. Attributes kept as they were that may hold text are listed in the report — look them over
  before you send the file. In the JSON report `stability` is `experimental`.
- Codes: 0 done; 2 the file is rejected; 4 the copy cannot be made; 5 a confirmation is needed; 6 the check of the
  result failed, nothing written; 64 wrong arguments; 70 internal error; 73 the target is refused or not written; 74 the
  copy is written, but its report is not; 130 interrupted.

#### Checking the checksum

Put `SHA256SUMS` next to the downloaded archives and run in that folder:

```bash
shasum -a 256 -c SHA256SUMS --ignore-missing
```

Each archive should say `OK`. Safari may unpack a downloaded archive and delete it; then download it again, for
example with `curl -LO <file address from the Releases page>`.

### How to use

Full help — what each operation does, what you risk and what a refusal means: [docs/help/en.md](docs/help/en.md).

**The app.** Drag an Excel file into the window or click “Choose File…” (⌘O). You can also use Open With → SheetSlim in
Finder. Then click
“Next” and, at the end, “Save the Copy…”. Esc cancels the analysis. Each window shows its own file; ⌘N opens a new one.

⌘2 opens the advanced view, ⌘1 returns to the simple one. In the advanced view, “Optimize the Workbook…” on the
“Overview” (⇧⌘O) leads to the operations, and ⌘S saves the copy. To save the analysis report: File → Export Report →
Markdown… (⇧⌘E) or JSON…. The optimization report is there too, in the Optimization Report submenu, and on the result
screen.

**The command line.**

```bash
xlopt analyze Book.xlsx --lang en
```

```bash
xlopt analyze Book.xlsx --format json --out Book.report.json
```

All options and exit codes: `xlopt analyze --help`. Exit code 0 — the report is made, 2 — the file is rejected (the
report is still printed), 3 — one of the analysis modules ended with an error, 64 — wrong arguments, 73 — the report was
not written. `anonymize` is described above, `optimize`, `repair`, `adapt` and `validate` below.

The same for all commands:

- An existing file (a copy, a report or a list) is replaced only with `--overwrite`. Without it the command ends with
  code 73 before it begins to work. The same for a folder that cannot be written to.
- Ctrl+C, SIGTERM and closing the terminal window interrupt the work: no unfinished file is left, and the code is 130, 143
  or 129. If the copy is already written, it stays, and its report is still written.
- Code 73 of `optimize` and `anonymize` means that there is no copy. Code 74: the copy is written, but the report or the
  list of what was removed is not; the command says where the copy is.
- A copy of a workbook has the permissions of the original file, never wider ones, and the same macOS mark of a file from
  the Internet. Access lists (ACL) and other attributes are not carried over. If something could not be carried over, the
  command warns you and still writes the copy.
- Language: `--lang ru|en`, also `xlopt --help --lang en`.

##### `xlopt optimize`

Writes an optimized copy; the source file is never changed. By default every low-risk operation is applied;
medium-risk ones only with `--confirm <names>` (`signedPackage`, `iterativeCalculation`, `printerSettingsReset`
and the confirmations of the tables below):

```bash
xlopt optimize Book.xlsx --dry-run                      # the plan and the exact size of the copy; nothing is written
xlopt optimize Book.xlsx --out Book.small.xlsx          # write the copy; the before/after report goes to stdout
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm printerSettingsReset --format json --report r.json
```

`--out` is required (except with `--dry-run`); an existing `--out` is not replaced without `--overwrite`; `--out` is
never the source, not even a hard or symbolic link to it. `--out` must have the extension of the original file,
otherwise the code is 73, with `--overwrite` too: Excel may not open a workbook with macros named `.xlsx`. `--only` and
`--skip` take operations (`PKG-001`, `PKG-003`, `META-001.thumbnail`, `META-001.printerSettings` and the operations of
the tables below) or modules (`META-001`). Exit codes: 0 — done, dry run, or nothing to optimize; 2 — the file is
rejected; 4 — the book may not be written (also when a part of the source is damaged); 5 — a confirmation is needed (the
operation is named in `--only`, or the workbook is signed); 6 — validation of the result failed, nothing is written; 64
— wrong arguments; 70 — internal error; 73 — the target is refused or not written; 74 — the copy is written, but its
report or list is not; 130 — interrupted. The report is printed with codes 2, 4, 5 and 6 too. All options: `xlopt
optimize --help`. The report contains the SHA-256 of the workbook and the names of sheets.

If the workbook may not open in Excel, `optimize` says so on standard error before it writes the copy, in the same words
as the app. The exit code does not depend on it.

Operations on sheets:

| Operation | What it does | Confirmation (`--confirm`) |
| --- | --- | --- |
| `RANGE-001` | removes empty cells past the data that show nothing | only in workbooks with macros, `usedRangeChange`: macros may go through fewer rows |
| `RANGE-001.noData` | removes the same kind of empty cells on sheets without data | `blankSheetFormats`: if a sheet is a blank form, its formats (dates, numbers, leading zeros) are lost; in workbooks with macros, `usedRangeChange` as well |
| `RANGE-002` | removes the format set in advance for empty rows past the data; for empty columns, only if the row heights do not depend on it | `futureInputFormat`: data entered there later may get the default format; in workbooks with macros, `usedRangeChange` as well |
| `RANGE-003` | merges identical conditional formatting rules | `conditionalFormatMerge`: editing a merged rule changes its whole range |

Names and links. All these operations are of medium risk:

| Operation | What it does | Confirmation (`--confirm`) |
| --- | --- | --- |
| `NAME-001.broken`, `NAME-001.external` | removes unused defined names: broken ones (they refer to something deleted, `#REF!`) and those that point to other workbooks | `definedNameRemoval` |
| `NAME-001.ordinary`, `NAME-001.hidden` | removes unused ordinary and hidden names | `definedNameRemoval` and `plainNameRemoval` |
| `LINK-001` | removes external links (to other workbooks) that nothing refers to, with their saved data | `externalLinkRemoval` |

References to the names from other workbooks, documents and macros cannot be checked. `--only NAME-001` names the first
two groups only. `--removed-list` writes, after the copy, the same list of what is gone as `xlopt validate`; link
addresses and URLs in it and in the report are replaced by hashes,
while other text of a name (a server name, an e-mail address) stays readable: check the list before you send it. An
existing list is not replaced without `--overwrite`.

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm definedNameRemoval,externalLinkRemoval --removed-list removed.txt
```

Cell styles:

| Operation | What it does | Confirmation (`--confirm`) |
| --- | --- | --- |
| `STYLE-003` | removes unused cell styles; names found in the text of macros stay | only in workbooks with macros, `macrosMayUseStyleNames`: a macro that composes a style name from pieces will stop with an error |
| `STYLE-002` | merges identical cell styles | `namedStyleMerge`: editing a merged style changes all its cells; in workbooks with macros, `macrosMayUseStyleNames` as well |

**Changed since 0.2.** `xlopt optimize` without `--only` now also removes empty cells past the data (`RANGE-001`; in
workbooks with macros, only with confirmation). Data entered there later may get the default format. To keep the cells,
add `--skip RANGE-001`:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --skip RANGE-001
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm futureInputFormat,conditionalFormatMerge
```

In a workbook with macros (.xlsm, .xltm) both `RANGE-001` and `RANGE-002` wait for `usedRangeChange`:

```bash
xlopt optimize Book.xlsm --out Book.small.xlsm --confirm usedRangeChange                      # RANGE-001
xlopt optimize Book.xlsm --out Book.small.xlsm --confirm futureInputFormat,usedRangeChange    # RANGE-001 and RANGE-002
```

On sheets without data `RANGE-001` and `RANGE-002` change nothing: a blank form or a template needs its formats. If the
workbook has no blank forms but many empty cells, confirm the cleaning separately: the file may get smaller.

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm blankSheetFormats
```

`--skip RANGE-001` leaves out `RANGE-001.noData` too. With `--only RANGE-001` it is selected only if its confirmation is
given.

A medium-risk operation is selected by itself once all its confirmations are given, unless `--skip` or `--only` leaves it
out. `RANGE-003` does not merge rules for duplicate and unique values, top and bottom, above and below average: only exact
copies on the same range are removed. Check macros that refer to rules by number after a merge.

`RANGE-002`, `RANGE-003` and `NAME-001` tidy the workbook up and may not make the file smaller. Once you confirm them,
the copy is saved even without a saving; the plan and the report say by how much it is larger. `--dry-run` gives the
exact size of the copy, but the savings of operations taken alone may be approximate.

##### `xlopt repair`

Repairs, in a copy, a workbook that Excel may not open. Without `--accept` and `--out` it only shows what is wrong, what
would change and what is lost, and names the `--accept` kinds you need:

```bash
xlopt repair Book.xlsx --lang en
```

To accept the list and write the copy and the full list of changes:

```bash
xlopt repair Book.xlsx --accept all --out "Book (fixed).xlsx" --list changes.csv
```

`all` leaves out the five kinds with which a part of the data or a formula is lost: `header`, `not-number`, `long-text`,
`rounding`, `address`. You have to name them yourself, for example `--accept all,long-text`; otherwise there is no copy (code
5), and the command says what is missing. Accept them only if the loss suits you: the earlier texts and formulas are written
in full by `--list`, while the screen shows only the length of a long text.

- The copy is written only if everything is accepted. If even one known cause is left, there is no copy.
- The copy is made smaller at once: low-risk operations are carried out, the others need `--confirm`, as in `optimize`. To
  repair only, add `--no-optimize`.
- Your own name for a sheet whose name is too long: `--sheet-name "old=new"`.
- The report holds no texts of cells or formulas. The list written by `--list` does: look it through before you send it.
- Codes: 0 — done, the list is shown, or nothing to repair; 4 — there is a cause the app does not fix; 5 — something is not
  accepted or confirmed; 6 — the check failed, no copy. All codes: `xlopt repair --help`.

##### `xlopt adapt`

Prepares a workbook downloaded from Google Sheets for Excel. Without `--accept` and `--out` it only shows what would
change, what is lost and what to look at yourself, and names the `--accept` kinds you need:

```bash
xlopt adapt Book.xlsx --lang en
```

To accept the list and write the copy and the full list of changes:

```bash
xlopt adapt Book.xlsx --accept all,formula-to-value --out "Book (fixed).xlsx" --list changes.csv
```

`all` leaves out the three kinds that lose a formula or an earlier value: `formula-rewritten` — a similar Excel formula,
`formula-to-value` — the last value in place of a formula, `error-value` — an error in place of the text that names
it. Name those that the first command lists; otherwise there is no copy (code 5).

- The app does not calculate the answers of formulas or compare them with Google: compare the listed places yourself.
- If the workbook is broken as well, its repair is on the same list. `repair` takes only the Google formulas because of
  which Excel may not open the workbook.
- `.xlsb`, `.xlam` and Strict files are not adapted (code 4).
- The rest is as in `repair`: the copy is made smaller at once unless you add `--no-optimize`, and only `--list` holds
  formulas and texts. Codes: `xlopt adapt --help`.

##### `xlopt validate`

Compares the original file with a copy: values, formulas, visible formatting, column widths, row heights, conditional
formatting and the other parts. Formats that show nothing now, such as a number format of an empty cell, are not
compared: data entered there later may look different. Both workbooks are only read:

```bash
xlopt validate Book.xlsx Book.small.xlsx --lang en
```

It is made for copies written by `xlopt` or the app. A workbook saved again in Excel shows many differences, because
Excel renumbers styles and shared strings. `.xlsb` workbooks are not compared. Exit codes: 0 — no differences; 6 — there
are differences; 2 — a file cannot be compared, or the comparison is incomplete (for example, the relationship to the
styles is repeated); 64 — wrong arguments; 70 — internal error; 73 — the report was not written; 130 — interrupted. The
report does not show what was removed on purpose: empty cells, formats of empty rows and columns, repeats of identical
rules. The comparison does not replace opening the copy in Excel. The report contains the names of both files and of the
sheets that differ.

A repaired or adapted copy differs from the original workbook on purpose, so the code is 6. The report of `xlopt
repair` or `xlopt adapt` says what was changed, and the full list is in the `--list` file.

### Privacy

- Files never leave your Mac: the app has no network access, no telemetry and no logs.
- The source file is opened read-only. The app cannot save a report over the workbook it analyzes.
- **A saved report (Markdown or JSON) contains the file name, the names of sheets, tables and PivotTables, VBA code
  names, up to 200 unused defined names, up to five style names, the addresses of cells with problems and the SHA-256 of
  the workbook.** The file path and cell values are not included. Addresses of external links and external images are
  replaced with hashes under a new key on each save.
- **An optimization report contains the SHA-256 of the workbook and the names of sheets.** It holds no file name, no path
  and no cell values.
- **The list of removed names and links contains the names and what they refer to,** and an `xlopt validate` report names
  them too. Link addresses and URLs in the list are replaced with hashes; other text stays readable.
- **The list of changes after a repair contains sheet names, formulas and cell texts** before and after the fix.
- Look any report over before you share it: the names of files and sheets may themselves reveal too much.

### Reporting a problem

[Issues](https://github.com/qhv7jb7n7v-design/sheetslim/issues): your macOS version, the SheetSlim
version, what you did and what you saw. Do not attach confidential workbooks or their reports — describe the
structure in words, or attach the JSON report if the names in it can be shown.

### License

[FSL-1.1-MIT](LICENSE) — source available, competing commercial use is not allowed; each version becomes MIT two
years after its release. Third-party components and test data: [NOTICE](NOTICE) and
[docs/licensing.md](docs/licensing.md).

### Development

Requirements: macOS 15+, Apple silicon, Swift 6.2+. Command Line Tools are enough for the core and `xlopt`; the app
needs Xcode 16+. Build with `swift build`, test with `Tools/test.sh`, build the app with `Tools/build-app.sh` and the
release files with `Tools/package-release.sh --release`. Design documents in `docs/` are in Russian; the Russian
section above lists the development commands in full.
