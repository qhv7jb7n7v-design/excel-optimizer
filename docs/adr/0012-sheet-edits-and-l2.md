# ADR-0012 – Правка листа по правилу, польза без байтов и валидация L2

- **Статус:** **принято** владельцем 22.12.2026 вместе с дизайном [3.2](../design/3.2-ranges.md)
- **Роль:** архитектор · задача графика 3.2 (реализация – T1–T5, T15, T17, T28 дизайна)
- **Основание:** ADR-0002 (кодеки), ADR-0003 (SAX2, лимиты), ADR-0007 (протоколы Core), ADR-0010 (закрытый список действий; `mayChange` и L2 оставлены до 0.3); техкарты [RANGE-001](../techcards/RANGE-001.md), [RANGE-002](../techcards/RANGE-002.md), [RANGE-003](../techcards/RANGE-003.md)
- **Дополняет** ADR-0010 и ADR-0007, не заменяет их: действия `delete`, `recompressIfSmaller`, `edit` и вход `Executor.rewrite` (ADR-0011) работают как раньше.

## Контекст

`PartAction.edit` умеет только вырезать элемент или атрибут по селектору с точным числом совпадений. Операциям 0.3 этого мало:

1. RANGE-001 удаляет до 27 млн ячеек книги. Их список не помещается в план, а смещения байтов в ChangeSet запрещены (ADR-0010).
2. Нужны замена значения (`dimension/@ref`, `sqref`) и вставка (разделение `conditionalFormatting`).
3. Три операции правят один лист. Строка может опустеть только от двух из них вместе.
4. У RANGE-002 и RANGE-003 польза не в байтах, а правило 0.2 «ничего не сэкономили – копию не пишем» их отменит.
5. L1 проверяет, что сделано запланированное. Она не проверяет, что план не меняет вид и значения.

## Варианты

| Вопрос | Варианты | Выбор |
| --- | --- | --- |
| Что хранит план | список диапазонов байтов · список ячеек · **правило и ожидаемые счётчики** | правило: план не зависит от байтов, а исполнитель, dry-run и L1 применяют его одним кодом |
| Где живёт применение правила | в модуле через протокол · **в XLCore** | XLCore: пишет только Core, модуль отдаёт данные, а не код |
| Замена и вставка | пересобирать XML листа · **заплатки по байтам** | заплатки: нетронутые байты сохраняются (НФТ-3) |
| L2 | повторить правило и сравнить · **нормальная форма листа своим кодом** | нормальная форма: ошибка в правиле не повторится в проверке |

## Решение

### 1. Новое действие

```swift
public enum PartAction { case delete, recompressIfSmaller, edit([XMLEdit]), editSheet(SheetEdit) }

public struct SheetEdit: Codable, Sendable, Hashable {
    public let elements: [XMLEdit]          // filled by the Planner only (META-001 pageSetup on the same sheet)
    public let basis: SheetBasis?           // required by `cells` and `lines`
    public let cells: CellTrim?             // RANGE-001
    public let lines: LineStyleTrim?        // RANGE-002
    public let formats: [FormatBlockEdit]   // RANGE-003, sorted by `block`
}

/// What both range operations rely on. Two opportunities on one sheet must carry equal bases.
public struct SheetBasis: Codable, Sendable, Hashable {
    public let boundary: DataBoundary       // RANGE-001 §2.1
    public let styleClasses: [UInt32]       // cellXfs index → class of the visible key; UInt32.max = unknown
    public let fonts: [StyleFont]           // cellXfs index → what its font does to the height of a row (RANGE-001 §2.3a)
    public let keep: [KeepArea]             // merges, links, comments, tables, pivots, formatReference; sorted
}

public struct StyleFont: Codable, Sendable, Hashable { public let face, size: UInt32 }   // .quiet, .unknown
public struct KeepArea: Codable, Sendable, Hashable { public let area: CellArea; public let reason: KeptReason }
public struct CellArea: Codable, Sendable, Hashable { public let firstRow, firstColumn, lastRow, lastColumn: Int }

public struct CellTrim: Codable, Sendable, Hashable {
    public let expected: CellTrimCounts
    public let clearsSheetWithoutData: Bool // RANGE-001.noData; true exactly when the boundary is empty
}
public struct CellTrimCounts: Codable, Sendable, Hashable { public let cells, rows: Int64 }

public struct LineStyleTrim: Codable, Sendable, Hashable {
    public let input: [CellArea]            // data validation: keeps a line style, not a cell
    public let expected: LineStyleCounts
}
public struct LineStyleCounts: Codable, Sendable, Hashable {
    public let rows, columns, removedColumns: Int64
    public let removedRowsAlone: Int64      // rows gone when RANGE-001 is not selected
    public let removedRowsWithCells: Int64  // all rows gone when both are selected
}

public struct FormatBlockEdit: Codable, Sendable, Hashable {
    public let block: Int                   // ordinal of the `conditionalFormatting` child of the worksheet
    public let rules: Int                   // cfRule count in the source block, checked
    public let groups: [FormatGroup]        // empty = the block goes; one = `sqref` replaced; more = split
}
public struct FormatGroup: Codable, Sendable, Hashable { public let sqref: String; public let rules: [Int] }
```

- `DataBoundary` и `KeptReason` объявлены в техкарте RANGE-001; живут в XLCore.
- Область действия всегда `.full`. Для `.xlsb`, листа не в UTF-8 и неожиданной разметки действие не создаётся.
- В отчёты и JSON-экспорт `SheetEdit` не попадает: в нём адреса книги.

### 2. Применение

`SheetCutter` (XLCore) читает лист один раз: SAX2 принимает решения, `XMLTagLexer` даёт байтовые границы, расхождение – отказ `desync`. Результат – `[SplicePatch]` и `SheetTally` (что и сколько удалено, байты по операциям). Заплатка – диапазон исходника и байты замены; пустой диапазон означает вставку. Счётчики не совпали с `expected` – `SpliceFailure.countsDiffer`, запись отменяется. `PatchedSource` отдаёт нетронутые байты как есть.

Пределы: 4 млн заплаток, 200 000 правил и 64 МиБ текста правил на лист. Сверх них операция не предлагается, а при записи – отказ.

### 3. Слияние

| На одном листе | Результат Planner |
| --- | --- |
| `edit` + `editSheet` | один `editSheet`, `edit` уходит в `elements` |
| `editSheet` + `editSheet` | объединение полей; `basis` равны или один из них `nil` |
| разные `basis` | `ConflictReason.basisDiffers` – ошибка кода, план не строится |
| одно и то же поле у двух операций | `ConflictReason.sameSheetField` |
| `editSheet` + `recompressIfSmaller` | как `edit` + `recompressIfSmaller` в ADR-0010 |
| `editSheet` + `delete` | `delete` |

Порядок выбора и порядок модулей на результат не влияют. Строка удаляется, если она пуста после всех выбранных операций.

### 4. Польза операции

```swift
public enum Benefit: String, Codable, Sendable { case size, tidy }        // OptimizationOpportunity.benefit, default .size
public enum SavingVerdict { case saves, nothingToGain, applies }          // applies: tidy, bytes ≤ 0
extension SavingsEstimate { public var isWorthWriting: Bool }             // any verdict ≠ nothingToGain
```

`tidy` – RANGE-002 и RANGE-003. `requireSaving` в Executor, CLI и приложение смотрят только на `isWorthWriting`. Без единого `saves` или `applies` копия, как и раньше, не пишется.

### 5. Атрибуция внутри `editSheet`

Доля PKG-001 – по ADR-0010 (Р-2). Остаток делится между правками листа по **вырезанным байтам до сжатия** (`SheetTally`), а не по числу элементов; минимум веса – 1, остаток деления – первому по `OpportunityID`. Оболочка строки, которую удалили только обе операции вместе, засчитывается RANGE-002, её ячейки – RANGE-001. Для частей только с `edit` правило ADR-0010 прежнее.

### 6. L2

```swift
public struct L2Report: Codable, Sendable, Hashable {
    public let sheetsChecked: Int
    public let differences: [L2Difference]  // at most 100, the count is exact
    public let differenceCount: Int
    public var passed: Bool { differenceCount == 0 }
}
public struct L2Difference: Codable, Sendable, Hashable {
    public let part: PartName; public let check: L2Check; public let row: Int?   // no values, no text
}
public enum L2Check: String, Codable, Sendable {
    case content, visibleStyle, rowAttributes, columnAttributes, otherElements, boundary, dimension
    case undeclaredChange, counts, formatRules, unreadable
}
```

- Место в Executor: после L1, до проверки `requireSaving` и фиксации. Проверяются части с `editSheet`. Остальные доказаны L1 (копия байтов или вырезание по селектору).
- Любое расхождение или ошибка самой проверки – `ExecutionError.semanticsChanged(L2Report)`, временный файл удаляется, код CLI 6.
- `ExecutionReport.l2: L2Report?`; `nil`, если `editSheet` не было.
- Код L2 не использует `SheetCutter`, ключи стилей и слияние правил модулей. Общие с ними только SAX2, ZIP и `FormulaLexer`.
- **Высота строк (дополнение 22.12.2026).** Excel при открытии измеряет строки по шрифтам их ячеек, пустых тоже (проверено, RANGE-001 п. 2.3а). Поэтому нормальная форма строки без закреплённой высоты включает набор шрифтов, которые её поднимают: самый крупный размер каждого начертания среди ячеек, стиля строки и стилей столбцов на свободных местах; форма столбцов — такой же набор для отсутствующей строки. Потеря или смена шрифта в наборе — отличие `rowAttributes` (`columnAttributes` у столбцов). Шрифты L2 читает из `styles.xml` своим кодом; `SheetBasis.fonts` нужен ему только для повторения объявленного правила.
- **Лист без данных (дополнение 22.12.2026, В-2 ревью 0.3).** Его чистит только `RANGE-001.noData` со своим подтверждением. План говорит об этом полем `CellTrim.clearsSheetWithoutData`; L2 сама находит границу и отказывает, если поле ей не соответствует, `SheetCutter` – тоже.

### 7. Общие данные анализа

`AnalysisContext.memo: AnalysisMemo` – хранилище «один ключ – одно вычисление» на время открытой книги. Одновременные запросы ждут одно вычисление; ошибка и отмена не запоминаются. Анализатор A-05 и три оптимизатора берут из него результаты проходов по листам.

### 8. Новые rawValue

| Тип | Значения |
| --- | --- |
| `WriteConfirmation` | `usedRangeChange`, `futureInputFormat`, `blankSheetFormats`, `conditionalFormatMerge` |
| `Benefit` | `size`, `tidy` |
| `SavingVerdict` | `applies` |
| `ConflictReason` | `basisDiffers`, `sameSheetField` |
| `L2Check` | список в п. 6 |

## Последствия

- Новый `case` в `PartAction`, `SavingVerdict` и `ExecutionError` ломает исчерпывающие `switch`; все места правит та задача, которая добавляет `case` (T4, T17, T28).
- `FormulaLexer` переезжает из XLModules в XLCore с доступом `package`.
- L1 для `editSheet` повторяет `SheetCutter` на исходнике и сравнивает байты. Ошибку самого правила она не видит, её ловит L2.
- Смена выбора теперь меняет содержимое листа, поэтому dry-run сжимает его заново для каждой новой комбинации. Кэш по ключу «часть + действие» прежний.
- Список действий остаётся закрытым: новое поле `SheetEdit` – новый ADR.
