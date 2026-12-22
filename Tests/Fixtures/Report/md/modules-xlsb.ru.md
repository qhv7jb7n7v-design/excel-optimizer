# Отчёт анализа Excel Optimizer

## Файл

- Имя: pos\_xlsb\_structure.xlsb
- Размер: 4,2 КБ
- SHA-256: 65cdbbc95d7bd91cb46cca28d756c145fc4d37498e957ef3e27d746e7d3a0ca6
- Тип: двоичная книга Excel (.xlsb)
- Отчёт создан xlopt 0.0.0-test

## Вердикт

**Только анализ: оптимизированную копию создать нельзя.**

Оптимизированную копию сохранить нельзя, потому что:

- у части нет типа содержимого

## Сводка

- Ошибок: 0, предупреждений: 7, замечаний: 4
- Модулей выполнено: 4, с ошибкой: 0, пропущено: 0

## Находки по файлу

Находок нет.

## Модули

### A-01

Выполнен

#### Вес по категориям

| Категория | Вес | Доля файла | Сжатый | Несжатый | Части |
| --- | ---: | ---: | ---: | ---: | ---: |
| Структура пакета | 2,2 КБ | 53 % | 1,4 КБ | 3,9 КБ | 6 |
| Сводные таблицы | 730 Б | 17,3 % | 192 Б | 296 Б | 4 |
| Листы | 396 Б | 9,4 % | 24 Б | 18 Б | 3 |
| Книга | 213 Б | 5,1 % | 107 Б | 304 Б | 1 |
| Внешние связи | 149 Б | 3,5 % | 5 Б | 16 Б | 1 |
| Макросы (VBA) | 125 Б | 3 % | 15 Б | 512 Б | 1 |
| Таблицы | 121 Б | 2,9 % | 5 Б | 16 Б | 1 |
| Примечания и комментарии | 113 Б | 2,7 % | 5 Б | 16 Б | 1 |
| Стили и тема | 108 Б | 2,6 % | 6 Б | 64 Б | 1 |
| Служебные записи ZIP | 22 Б | 0,5 % | 0 Б | 0 Б | 0 |

#### Самые тяжёлые части

| Часть | Категория | Вес | Несжатый |
| --- | --- | ---: | ---: |
| /xl/\_rels/workbook.bin.rels | Структура пакета | 421 Б | 1,1 КБ |
| /xl/worksheets/\_rels/sheet1.bin.rels | Структура пакета | 414 Б | 836 Б |
| /\[Content\_Types\].xml | Структура пакета | 399 Б | 786 Б |
| /xl/externalLinks/\_rels/externalLink1.bin.rels | Структура пакета | 378 Б | 487 Б |
| /xl/pivotTables/\_rels/pivotTable1.bin.rels | Структура пакета | 344 Б | 326 Б |
| /xl/timelines/timeline1.xml | Сводные таблицы | 305 Б | 248 Б |
| /\_rels/.rels | Структура пакета | 276 Б | 296 Б |
| /xl/workbook.bin | Книга | 213 Б | 304 Б |
| /xl/pivotCache/pivotCacheDefinition1.bin | Сводные таблицы | 159 Б | 16 Б |
| /xl/externalLinks/externalLink1.bin | Внешние связи | 149 Б | 16 Б |

#### Листы по весу

| Лист | Вес | Несжатый |
| --- | ---: | ---: |
| Данные | 1,7 КБ | 1,5 КБ |
| Скрытый | 132 Б | 6 Б |
| Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx | 132 Б | 6 Б |

Неучтённые байты: 0 Б

#### Предупреждения

- `A-01.noContentType` — У части /xl/comments1.bin не указан тип содержимого.
  - Объекты: /xl/comments1.bin
- `A-01.noContentType` — У части /xl/externalLinks/externalLink1.bin не указан тип содержимого.
  - Объекты: /xl/externalLinks/externalLink1.bin
- `A-01.noContentType` — У части /xl/pivotCache/pivotCacheDefinition1.bin не указан тип содержимого.
  - Объекты: /xl/pivotCache/pivotCacheDefinition1.bin
- `A-01.noContentType` — У части /xl/pivotTables/pivotTable1.bin не указан тип содержимого.
  - Объекты: /xl/pivotTables/pivotTable1.bin
- `A-01.noContentType` — У части /xl/slicers/slicer1.bin не указан тип содержимого.
  - Объекты: /xl/slicers/slicer1.bin
- `A-01.noContentType` — У части /xl/styles.bin не указан тип содержимого.
  - Объекты: /xl/styles.bin
- `A-01.noContentType` — У части /xl/tables/table1.bin не указан тип содержимого.
  - Объекты: /xl/tables/table1.bin

### A-02

Выполнен

Только уровень пакета (.xlsb): содержимое листов не читается.

#### Листы

| Лист | Вид | Видимость | Диапазон | Таблицы | Сводные | Диаграммы |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Данные | лист | виден | нет данных (двоичная часть .xlsb) | 1 | 1 | 0 |
| Скрытый | лист | скрыт | нет данных (двоичная часть .xlsb) | 0 | 0 | 0 |
| Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx | лист | очень скрыт | нет данных (двоичная часть .xlsb) | 0 | 0 | 0 |

#### Имена

нет данных (двоичная часть .xlsb)

#### Макросы

- Макросы: да
- Проект VBA подписан: нет

#### Внешние связи

| Часть | Вид | Адрес |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.bin | нет данных (двоичная часть .xlsb) | ddb0643c379a1319 |

Адреса заменены хешами.

#### Стили

нет данных (двоичная часть .xlsb)

#### Замечания

- `A-02.externalLinksPresent` — Связи с другими книгами или источниками: 1.
  - Объекты: /xl/externalLinks/externalLink1.bin
- `A-02.hiddenSheets` — Скрытые листы: 1.
  - Объекты: /xl/worksheets/sheet2.bin
- `A-02.veryHiddenSheets` — «Очень скрытые» листы (их нет в списке команды «Показать» в Excel): 1.
  - Объекты: /xl/worksheets/sheet3.bin

### A-03

Выполнен

Картинок нет.

Находок нет.

### A-05

Выполнен

#### За пределами данных

Ни один лист не проверен.

#### Условное форматирование

Ни один лист не проверен.

#### Не проверено

- Данные: диапазоны: двоичный лист .xlsb; правила: двоичный лист .xlsb
- Скрытый: диапазоны: двоичный лист .xlsb; правила: двоичный лист .xlsb
- Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx: диапазоны: двоичный лист .xlsb; правила: двоичный лист .xlsb

#### Замечания

- `RANGE-001.binaryWorkbook` — Двоичная книга (.xlsb): диапазоны листов и условное форматирование не проверялись.
