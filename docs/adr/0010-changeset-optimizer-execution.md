# ADR-0010 — ChangeSet, Optimizer, Execution и L1

- **Статус:** **принято** владельцем 18.12.2026 вместе с дизайном [2.2](../design/2.2-write-path.md) (Р-1…Р-7 — вариант А)
- **Роль:** архитектор · задача графика 2.2 (реализация — 2.3–2.5)
- **Основание:** ADR-0007, «Последствия» (`Optimizer`, `ChangeSet`, `ValidationCheck` — отдельный ADR в начале 0.2); ADR-0008, п. 5 (нечитаемые `.rels` — «вместе с Р-11»); ADR-0009, п. 2 (CRC части за лимитом сжатия — «до Execution»); техкарты [PKG-001](../techcards/PKG-001.md), [PKG-003](../techcards/PKG-003.md), [META-001](../techcards/META-001.md) (П-1…П-4, 18.12.2026)
- **Касается:** `XLCore` (публичные `Optimizer`, `OptimizationOpportunity`, `ChangeSet`, `WriteBlocker`, `WriteConfirmation`, `L1Check`/`L1Report`, `ExecutionError`, `OptimizationSession`), `XLPackage` (package-уровень: `ZipWriter`, `Deflater`, `XMLSplice` — без публичного API), `XLModules` (оптимизаторы), JSON-экспорт. ADR-0007/0008/0009 не заменяются: всё, что здесь не названо, остаётся в силе.

## Контекст

В 0.2 продукт впервые пишет файл. ADR-0007 оставил заглушку `OptimizationOpportunity` из Plan.md (`affected`, `estimate`, `dependsOn`, `conflictsWith`, `requiresConfirmation`, `validation`), которая не выражает: что именно меняется в пакете; как слить правки двух операций в одной части (`[Content_Types].xml` у PKG-003 и META-001); разные риски внутри одного модуля (META-001: миниатюра LOW, printerSettings MEDIUM); подтверждения, кроме `signedPackage`. Техкарты 0.2 предложили модели (`RecompressionPlan`, `PackageDeletion`, `PrinterSettingsDeletion`) и блокеры с ассоциированными значениями — их нужно свести к одному контракту.

## Варианты

| | А. Семантический ChangeSet + общий конвейер | Б. Оптимизатор сам готовит новые байты частей | В. Модели техкарт как есть, по типу на модуль |
| --- | --- | --- | --- |
| Кто сжимает и считает экономию | Core: один конвейер для dry-run и записи | модуль | модуль |
| Оценка против факта | совпадают до байта (один код) | расходятся, если модуль и Execution сжимают по-разному | то же |
| Слияние правок в одной части | правила по действиям | невозможно без повторного разбора байтов | код на пару модулей |
| Память | ничего не хранит | буферы частей в плане | — |
| Новый модуль 0.3+ | новые действия/селекторы через ADR | свободно, но без контроля | новый тип в Core |

## Решение

**Вариант А.**

### 1. Оптимизатор и возможность

`Optimizer.propose(package, context) → OptimizerOutput { opportunities, findings }`: только обнаружение, без сжатия и записи (НФТ-3 для этой стадии). `OptimizationOpportunity` заменяет заглушку Plan.md:

```swift
public struct OptimizationOpportunity: Codable, Sendable, Identifiable {
    public let id: OpportunityID                  // "PKG-001", "META-001.printerSettings"
    public let module: ModuleID
    public let risk: RiskLevel
    public let confirmations: [WriteConfirmation]
    public let selectedByDefault: Bool            // LOW → true, MEDIUM → false; HIGH is not offered automatically (НФТ-5)
    public let heuristic: SizeEstimate?
    public let changeSet: ChangeSet
}
```

Поля заглушки `affected`, `dependsOn`, `conflictsWith`, `validation`, `title`/`description` удаляются: пересечения следуют из `changeSet`, тексты — из ключей `op.<id>.*` (как находки, ADR-0007 п. 1), проверка — общая L1. `AnalyzerOutput.opportunities` (ADR-0007 п. 7) удаляется: анализаторы возможностей не дают.

### 2. ChangeSet

```swift
public struct ChangeSet: Codable, Sendable, Hashable { public let changes: [PartChange]; public let scope: WriteScope }
public struct PartChange: Codable, Sendable, Hashable { public let part: PartName; public let action: PartAction }
public enum PartAction { case delete, recompressIfSmaller, edit([XMLEdit]) }
public struct XMLEdit { public let selector: ElementSelector; public let removal: Removal; public let expectedMatches: Int }
public enum Removal { case element, attribute(XMLName) }
public enum ElementSelector {
    case relationship(id: String)
    case contentTypeOverride(part: PartName)
    case pageSetup(relationshipIds: [String])
}
```

- Байтовых смещений в ChangeSet нет: их вычисляет `XMLSplice` (лексер тегов + сверка с SAX2 libxml2, ADR-0003 остаётся единственным XML-движком) при dry-run и записи. Несовпадение числа совпадений с `expectedMatches` или рассинхрон лексера — отказ плана.
- Правятся только XML-части в UTF-8 того же варианта (Transitional/Strict), что главная часть.
- Новые действия и селекторы (0.3: правка ячеек, имён) — только новым ADR.

### 3. Слияние и порядок

Одно итоговое действие на часть: `delete` поглощает `recompressIfSmaller`; `edit` поглощает `recompressIfSmaller` (правленая часть всегда сжимается по ADR-0002); `edit` + `edit` объединяются; `delete` + `edit`, повтор селектора и пересечение диапазонов — конфликт (`PlanError`, ошибка оптимизатора). Правки 0.2 — удаления непересекающихся диапазонов, итог не зависит от порядка. Правило «PKG-001 последний» (Plan.md) выражается этими правилами.

### 4. Права записи

- `WriteBlocker` (строковое перечисление, ADR-0007 п. 5) получает `partWithoutContentType`, `brokenRelationship` (П-1 = А, считаются в Preflight по графу F-03) и `unreadableRelationships` (нечитаемый некорневой `.rels`, ADR-0008 п. 5 / Р-11 дизайна 1.4 — **при Р-3 = А**). Подробности — в уже существующих находках `A-01.noContentType`, `A-01.brokenRelationship`, `F-03.relationshipPartUnreadable`; ассоциированных значений у блокеров нет.
- `crcMismatchInSource` выставляет стадия `SourceIntegrity` (полная распаковка исходника с проверкой CRC и SHA-256 файла) до плана; находка `F-02.crcMismatch`.
- `WriteConfirmation` получает `iterativeCalculation` (PKG-003) и `printerSettingsReset` (META-001). Требуемые = подтверждения выбранных возможностей ∪ `policy.writeConfirmations`.
- `scope` возможности не выше `policy.writeScope` (.xlsb — только `packageOnly`).

### 5. Лимиты проверки целостности (ADR-0009 п. 2 — **при Р-4 = А**)

Распаковка ради CRC (в `SourceIntegrity` и L1) идёт без лимита степени сжатия: выход не хранится, поэтому степень сжатия не угрожает памяти. Действуют лимит части 4 ГиБ и бюджет проверки ≤ 16 ГиБ распакованных на файл. Анализ (0.1) сохраняет лимит 200:1. **Поправка 22.12.2026:** L1-2 отдельно отвергает результат (`partCRC` / `overReadLimit`), если часть в исходнике укладывается в лимит 200:1, а в результате нет (ADR-0009, п. 2).

### 6. Execution — единственный писатель

`execute(ExecutionRequest, source:, progress:) async throws(ExecutionError) -> ExecutionReport`: временный файл (CLI — рядом с целью; App — `itemReplacementDirectory` тома цели) → `ZipWriter` (raw-копия нетронутого, ADR-0001) → `fsync`/`F_FULLFSYNC` → L1 → проверка, что исходник не изменился (SHA-256) и цель — не исходник (путь, `device+inode`) → атомарная замена. Любой отказ — временный файл удаляется, цель не тронута. Dry-run (E-01) — тот же конвейер в счётчик байтов: оценка равна факту до байта.

### 7. L1 вместо `ValidationCheck`

```swift
public enum L1Check: String, Codable, Sendable, CaseIterable {
    case packageReadable, partCRC, entrySet, untouchedBytes, recompressedParts, editedParts, opcIntegrity, sourceUnchanged
}
public struct L1Report: Codable, Sendable, Equatable { public let passed: Bool; public let failures: [L1Failure]; … }
```

Заглушка `ValidationCheck` удаляется. Проверки по правкам XML — общий код Core по `XMLEdit`, а не код модулей. Отпечаток L2 и `mayChange` — ADR релиза 0.3.

### 7а. План для исполнения не десериализуется (ревью 0.2, М-13)

`ExecutionPlan` — публичный `Codable` (для отчётов и тестов), но `Executor.gate` доверяет его `requiredConfirmations` (вместе с `policy.writeConfirmations`). Поэтому **никакой код не декодирует `ExecutionPlan` из внешних данных** (файл, сеть, аргументы): план всегда строит `Planner` из предложений модулей. Нарушение этого правила обходит подтверждения MEDIUM (НФТ-5); при появлении такой потребности подтверждения пересчитываются заново по `changeSet`, а не берутся из плана.

### 8. JSON

Новые enum с ассоциированными значениями (`PartAction`, `ElementSelector`, `Removal`, `ExecutionError` в отчёте) — объект с `kind` и именованными полями (ADR-0008 §7). Отчёт оптимизации — свой корень `optimizationReportVersion: 1`; `reportFormatVersion` отчёта анализа не меняется, но снимки и golden-отчёты меняются там, где сработали новые блокеры (ожидаемое обновление эталонов).

## Последствия

- `switch` по `WriteBlocker` и `WriteConfirmation` учитывает новые случаи; тексты RU/EN — `md.blocker.*`, `confirm.*`, `op.<id>.*` (tech-writer, 2.7).
- `tdf100709.xlsx` и фикстуры `excel_*` в отчётах анализа становятся «только анализ» — снимок корпуса и G3 перегенерируются в задаче 2.3 (T4).
- Новая зависимость — `CLibdeflate` (v1.27, MIT), уже принятая ADR-0002; других нет.
- **Предложения в документы (правит режиссёр после утверждения):** Plan.md, «Архитектура Core Engine» — `Optimizer`/`ChangeSet`/L1 по этому ADR вместо формы Plan.md; бэклог V-01 — «L1-1…L1-8 дизайна 2.2»; техкарты PKG-001/PKG-003/META-001, «Модель результата» — ссылка на действия ChangeSet (типы техкарт остаются отчётами модулей); `docs/adr/README.md` — строка 0010.
- **Вопросы владельцу** — Р-1…Р-7 дизайна 2.2; на этот ADR влияют Р-3 (блокер `unreadableRelationships`) и Р-4 (лимиты проверки целостности).
