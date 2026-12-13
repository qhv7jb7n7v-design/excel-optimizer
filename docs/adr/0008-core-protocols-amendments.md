# ADR-0008 — Дополнения к ADR-0007

- **Статус:** **предложено** (13.12.2026), утверждает владелец
- **Роль:** разработчик ядра · задача графика 1.4
- **Основание:** дизайн [1.4](../design/1.4-format-layer.md) (решения Р-3, Р-4, раздел «Журнал реализации»), два ревью задачи 1.4 (вне репозитория)
- **Касается:** `PreflightResult`, `PartReadError`, `WriteBlocker`, `LimitKind`, `ReadLimits`, поведение `preflight`, JSON-форма enum с ассоциированными значениями. ADR-0007 не заменяется: всё, что здесь не названо, остаётся в силе.

## Контекст

Реализация задачи 1.4 и ревью потребовали изменить публичную форму типов, а ADR-0007 разрешает это только через ADR. Изменения уже в коде.

## Решение

### 1. `PreflightResult.package` (дополняет п. 6)

```swift
public let package: (any ReadOnlyPackage)?   // nil вместе с context
```

Анализаторы читают тот же открытый файл, что и Preflight. Повторное открытие — лишняя работа и окно, в котором файл могут подменить.

### 2. `PartReadError.io(errno:)` (дополняет п. 7)

```swift
case io(errno: Int32)   // отказал диск, а не данные
```

`unavailableReason` — `.malformed`: отдельной причины в `UnavailableReason` не вводим. Без этого случая отказ диска выглядел бы как битый deflate. `errno: 0` — файл укоротился после открытия.

### 3. `io` в Preflight отклоняет файл целиком

Если после определения формата любое чтение Preflight (`.rels`, список листов) заканчивается `io`, результат — тот же, что при `io` в самом F-01: `unsupported`, `reason = "io.io"`, находка `F-01.formatRejected`, `context` и `package` равны `nil`.

Отказ диска ничего не говорит о файле. Частичный ответ выдал бы ложные находки («повреждён `.rels`», «имя листа не читается»), а с 0.2 — и ложные «сироты».

Правило действует только в Preflight. Ошибка `io` у части во время анализа обрабатывается по п. 7 ADR-0007: поле `unavailable`, находка, остальные части анализируются.

### 4. `WriteBlocker.localHeaderMismatch` (дополняет п. 5)

```swift
case localHeaderMismatch
```

CRC или размеры локального заголовка ZIP (без бита 3) расходятся с центральным каталогом. Разные программы читают такой файл по-разному, а сырая копия перенесла бы расхождение в результат. Находка — `F-02.localHeaderMismatch`, вердикт — `analysisOnly`. В обоих корпусах не встретилось.

### 5. Лимит числа связей (дополняет `ReadLimits`, п. 6)

```swift
public var maxRelationships = 200_000   // во всём пакете
```

Байтового лимита на `.rels` мало: связь занимает в памяти во много раз больше, чем в XML, и файл в несколько мегабайт давал сотни мегабайт графа. В корпусах максимум — 3 734 связи на книгу. Байтовый лимит (8 × `maxMetadataPartBytes` на все `.rels`) остаётся.

`.rels`, с которым число связей превысило бы лимит, не берётся целиком: он попадает в `unreadableRelationshipParts` с `limitExceeded(.total)`, обход продолжается. Блокер записи для нечитаемых `.rels` решается вместе с Р-11 в ADR ChangeSet (начало 0.2).

### 6. Прочее из ревью первой части 1.4

- `LimitKind` — ещё два случая: `depth`, `namespaces`.
- `ReadLimits` — ещё `maxXMLDepth = 256`, `maxUnknownNamespaces = 4_096`, `maxBytesAfterXMLError = 64 МиБ`.

### 7. JSON-форма enum с ассоциированными значениями (уточняет пп. 2, 4 и 8)

Синтезированный `Codable` давал `{"part":{"_0":"/xl/…"}}`: имя `_0` ничего не говорит и зависит от того, есть ли у значения метка в Swift. У каждого такого типа — своя реализация: объект с дискриминатором `kind` (имя случая) и именованными полями.

| Тип | `kind` | Поля |
|---|---|---|
| `TextArgument` | `integer` | `value` |
| | `byteCount` | `bytes` |
| | `part` | `part` |
| | `sensitive` | `text` — объект `SensitiveText` (`value`, `sensitivity`), редактирование прежнее |
| | `literal` | `token` |
| `ObjectRef` | `part` | `part` |
| | `relationship` | `source`, `id` |
| | `sheet` | `sheet` — объект `SheetKey` |
| | `imageUsage` | `source`, `relationshipId` |
| `SheetKey` | `part` | `part` |
| | `tabIndex` | `tabIndex` |
| `PartOwner` | `workbook`, `sharedBetweenSheets`, `unreachable` | — |
| | `sheet` | `sheet` — имя части листа |

```json
{"kind":"part","part":"/xl/worksheets/sheet1.xml"}
{"kind":"sheet","sheet":{"kind":"tabIndex","tabIndex":2}}
```

- Неизвестный `kind` при декодировании — `DecodingError.dataCorrupted`, а не пропуск и не значение по умолчанию.
- Новый enum с ассоциированными значениями, попадающий в отчёт, получает ту же форму. Тест ищет `"_0"` во всех эталонах отчётов.
- `Observed` (ADR-0007, п. 3) и `status` / `statusMessage` модуля (дизайн 1.5, п. 2.2) не меняются: у них уже своя явная форма.
- `reportFormatVersion` остаётся `1`: ни один выпуск прежнюю форму не отдавал.

## Последствия

- F-05 (задача 1.5) строится на `PreflightResult.package`.
- `switch` по `PartReadError`, `WriteBlocker` и `LimitKind` обязан учитывать новые случаи; тексты RU/EN нужны и для `localHeaderMismatch`.
- Новых зависимостей нет.
