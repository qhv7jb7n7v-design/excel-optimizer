# ADR-0007 — Протоколы и общие типы Core

- **Статус:** **принято 12.12.2026** (12.12.2026), утверждает владелец
- **Роль:** архитектор · задача графика 1.2 (реализация — F-05, задача 1.5)
- **Основание:** ревью техкарт, О-1…О-7, F-1, F-2, A2-4, A3-1 (вне репозитория); модели результатов в техкартах [F-01, A-01, A-02, A-03](../techcards/); Plan.md, раздел «Архитектура Core Engine»; ADR-0001 (лимиты), ADR-0003 (лимит текста), ADR-0004 (`Crypto`, белый список импортов)
- **Касается:** `XLCore` (публичные протоколы и типы), все анализаторы, экспорт JSON, golden-тесты, CLI. Протоколы и `ObjectRef` после утверждения меняются только через ADR.
- **Номер 0006** зарезервирован за Sparkle (spike 5).

## Контекст

Plan.md задаёт `Analyzer.analyze(...) -> [OptimizationOpportunity]`. Анализаторам 0.1 это не подходит: A-01, A-02 и A-03 возвращают **отчёт** (`WeightMap`, `WorkbookStructure`, `ImagesReport`) и **находки**, а возможностей оптимизации в 0.1 нет совсем (ревью, О-1). Кроме того:

- граф связей, принадлежность частей и имена листов нужны трём модулям сразу; если их строит A-01, появляется скрытая зависимость между параллельными анализаторами (О-2);
- «нет в файле», «не смогли прочитать» и «эта версия не умеет» в техкартах кодируются по-разному: `Observed` в A-02, `nil` и булевы поля в A-01 и A-03 (О-3);
- `Finding` упоминают все четыре техкарты, но полей нет нигде, а у F-01 находок в модели нет вовсе (О-4, F-2);
- вердикт F-01 смешивает «что внутри» и «что с этим можно делать» (F-1);
- JSON должен быть стабильным для golden-тестов и не раскрывать адреса и имена при экспорте (О-6, О-7).

## Варианты

| | А. Протокол Plan.md как есть | Б. Протокол с отчётом и находками (О-1), контекст от Core (О-2) | В. Каждый анализатор — свободная функция, Core знает все типы отчётов |
| --- | --- | --- | --- |
| Отчёты 0.1 | некуда положить | `associatedtype Report` | да |
| Новый модуль без правки Core | да | да | **нет**: Core правится на каждый модуль |
| Параллельный запуск без скрытых зависимостей | да | да: граф готов до анализаторов | да |
| Готовность к 0.2+ | — | `opportunities` в выходе, пусто в 0.1 | — |

## Решение

**Вариант Б.** Ниже — Swift-сигнатуры для `XLCore`. Это контракт, а не готовый код: имена приватных полей, инициализаторы и `CodingKeys` уточняет реализация 1.5, а **публичную форму** меняют только через ADR.

Общие правила для всех типов:

- Swift 6, strict concurrency. Все модели — значимые типы, `Sendable`. Глобального изменяемого состояния нет.
- `Codable`, если тип хранится в отчёте. Отчёт модуля обязан быть только `Encodable`: golden сравнивается по байтам JSON, обратный разбор не нужен.
- Не-`Sendable` только объекты чтения (`PartStream`, контекст libxml2). Они создаются и живут внутри одной задачи (ADR-0003, п. 11).

### 1. Идентификаторы и тексты

```swift
/// Stable module identifier, e.g. "F-01", "A-02", "PKG-001".
public struct ModuleID: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String)
}

/// Normalized OPC part name; mapping to ZIP entry names (percent-encoding) is F-03's job.
/// Defined in XLPackage, re-exported by XLCore.
public struct PartName: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String
}

/// Localizable message: String Catalog key + typed arguments. Core never resolves it;
/// App and CLI do (ADR-0004: no String(localized:) in Core).
public struct LocalizedText: Codable, Sendable, Hashable {
    public let key: String                  // "finding.A-02.hiddenSheets"
    public let arguments: [TextArgument]
}

public enum TextArgument: Codable, Sendable, Hashable {
    case integer(Int64)
    case byteCount(Int64)                   // formatted per locale: "12,3 МБ" / "12.3 MB"
    case part(PartName)                     // never redacted: part names carry no user data
    case sensitive(SensitiveText)           // sheet, table, name, address: redacted per export policy
    case literal(String)                    // fixed technical token only, e.g. "ZIP64"
}
```

Аргумент с именем пользователя обязан быть `.sensitive`, иначе имя листа просочится в экспорт через текст находки (О-6). `literal` не берёт строк из файла — это правило ревью.

### 2. Чувствительные значения и экспорт

```swift
public enum Sensitivity: String, Codable, Sendable {
    case address    // external link / external image target
    case userName   // sheet, table, pivot, defined name, codeName
}

/// Holds the real value in memory; the JSON encoder hides it according to the export policy.
public struct SensitiveText: Codable, Sendable, Hashable {
    public let value: String
    public let sensitivity: Sensitivity
    // encode(to:) reads encoder.userInfo[.redaction] as? Redaction
}

public enum ExportProfile: String, Sendable {
    case interface      // full values; in-memory only, never written by xlopt
    case userJSON       // U-03, `xlopt analyze --json`: addresses hashed, names in clear
    case corpus         // `xlopt analyze --corpus`: addresses and names hashed
}

public struct Redaction: Sendable {
    public let profile: ExportProfile
    public let key: SymmetricKey?           // swift-crypto; HMAC-SHA-256 truncated to 16 hex; nil only for .interface
}

extension CodingUserInfoKey {
    public static let redaction: CodingUserInfoKey
}
```

| Значение | `interface` | `userJSON` | `corpus` |
| --- | --- | --- | --- |
| `address` | полностью | хеш (решения владельца по A-02 и A-03, 12.12.2026) | хеш |
| `userName` | полностью | полностью | хеш |
| `PartName` | полностью | полностью | полностью |

Ключ HMAC (ответ на вопрос, который ревью оставило открытым):

- для `corpus` — постоянный ключ, хранится локально рядом с корпусом (`corpus/private/.redaction-key`, никогда не в репозитории). Хеши стабильны между книгами одного корпуса;
- для `userJSON` — **случайный ключ на каждый запуск экспорта**, нигде не хранится. Внутри одного отчёта одинаковые адреса дают одинаковый хеш, а сопоставить отчёты между собой или перебрать адрес по словарю нельзя.

`SensitiveText` декодируется только из неотредактированного JSON. Отредактированный JSON обратно не читается, и это не нужно.

### 3. «Есть / нет / недоступно»: `Observed`

```swift
public enum Observed<Value: Codable & Sendable>: Codable, Sendable {
    case value(Value)
    case absent                             // not in the file (element optional and missing)
    case unavailable(UnavailableReason)     // in the file, but not readable / not by this version
}
extension Observed: Equatable where Value: Equatable {}
extension Observed: Hashable where Value: Hashable {}

public enum UnavailableReason: String, Codable, Sendable, CaseIterable {
    case binaryPart          // .xlsb level A (A-02)
    case malformed           // XML error, DTD, CRC mismatch in this part
    case limitExceeded       // ADR-0001 / ADR-0003 limits
    case partMissing         // relationship target not in the package
    case notInThisVersion    // known, not implemented yet (EMF frame, group scaling: A-03 → 0.4)
    case unknownDisplaySize  // image size on sheet could not be determined (A-03)
}
```

JSON (своя реализация `Codable`, ради стабильного и короткого golden):

| Случай | JSON |
| --- | --- |
| `.value(v)` | `v` |
| `.absent` | `null` |
| `.unavailable(r)` | `{"unavailable": "limitExceeded"}` |

Значение-объект с единственным ключом `unavailable` было бы неоднозначным. Таких типов в моделях нет, и тест F-05 это проверяет.

Где применять: только там, где разницу видит пользователь (список в сверке ниже). Внутренние ссылки, например `relationship` у сироты, остаются опционалами.

### 4. `ObjectRef` и находки

```swift
public enum SheetKey: Codable, Sendable, Hashable, Comparable {
    case part(PartName)                     // normal case: a sheet is identified by its part
    case tabIndex(Int)                      // part missing (A-02 sheetPartMissing)
}

/// Minimal set for 0.1 findings. Extended for optimizers only via ADR.
public enum ObjectRef: Codable, Sendable, Hashable, Comparable {
    case part(PartName)
    case relationship(source: PartName, id: String)
    case sheet(SheetKey)
    case imageUsage(source: PartName, relationshipId: String)
    // 0.3+: .styleRecord(collection:index:), .cellRange(sheet:ref:), .definedName(scope:name:)
}

/// Namespaced code: "<ModuleID>.<name>", e.g. "A-02.hiddenSheets". Not an enum: a new module
/// must not edit Core.
public struct FindingCode: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public let rawValue: String
    public init(module: ModuleID, name: String)
}

public enum Severity: String, Codable, Sendable, Comparable {
    case info
    case warning
    case error      // analysis of this module (or of the file, for F-01) was aborted
}

public struct Finding: Codable, Sendable, Hashable {
    public let code: FindingCode
    public let severity: Severity
    public let message: LocalizedText
    public let subjects: [ObjectRef]        // sorted; empty = whole workbook
}
```

`SheetKey` идентифицирует лист частью, а не `sheetId`: в .xlsb и при битом `r:id` `sheetId` бывает недоступен (A-02, О-5).

### 5. Формат: разделение вердикта F-01 (F-1)

```swift
/// What is inside the file. Rights are derived separately (FormatPolicy).
public enum ContainerVerdict: String, Codable, Sendable {
    case spreadsheet        // OPC package with a known SpreadsheetML / XLSB main part
    case encrypted, legacyXls, notSpreadsheet, corrupted, unsupported
}

public enum SpreadsheetKind: String, Codable, Sendable { case xlsx, xlsm, xltx, xltm, xlam, xlsb }
public enum Conformance: String, Codable, Sendable { case transitional, strict }

public struct FormatInfo: Codable, Sendable {
    public let verdict: ContainerVerdict
    public let kind: SpreadsheetKind?       // nil unless verdict == .spreadsheet
    public let mainPart: PartName?          // from /_rels/.rels, never hardcoded
    public let conformance: Conformance?    // by the officeDocument relationship type
    public let isSigned: Bool
    public let isZip64: Bool
    public let extensionMatchesContent: Bool
    public let diagnostics: [DiagnosticEntry]   // sorted array, not a dictionary (О-7)
}

public struct DiagnosticEntry: Codable, Sendable, Hashable { public let key, value: String }

public enum WriteScope: String, Codable, Sendable { case none, packageOnly, full }

public enum WriteBlocker: String, Codable, Sendable, CaseIterable {
    case extensionMismatch      // F-01 §9
    case addIn                  // .xlam: names and macros are used by other workbooks
    case backslashNames         // APPNOTE 4.4.17.1 violated
    case unaccountedBytes       // Excel opens only via repair (A-01, question 1)
    case crcMismatchInSource    // ADR-0001: raw copy would carry the damage silently
}

public enum WriteConfirmation: String, Codable, Sendable { case signedPackage }

public struct FormatPolicy: Codable, Sendable {
    public let canAnalyze: Bool
    public let writeScope: WriteScope       // by kind: xlsb → packageOnly, rejected → none
    public let writeBlockers: [WriteBlocker]          // non-empty → no write at all
    public let writeConfirmations: [WriteConfirmation]

    /// The single-word verdict of F-01 §13 for UI, CLI exit codes and the corpus manifest.
    public var displayVerdict: DisplayVerdict { get }
}

public enum DisplayVerdict: String, Codable, Sendable {
    case supported, packageOnly, analysisOnly
    case encrypted, legacyXls, notSpreadsheet, corrupted, unsupported
}
```

`displayVerdict` выводится однозначно: отказы — из `verdict`; иначе, если `writeBlockers` не пуст, — `analysisOnly`; иначе — по `writeScope`. Так таблица F-01, п. 13, не меняется: меняется только её представление в коде. `extensionMismatch` перестаёт быть вердиктом и становится блокером записи. Поэтому .xlsb под расширением .xlsx — это одновременно `packageOnly` по содержимому и «без записи» по блокеру. Двойного поля `extensionMismatch` (вердикт плюс `Bool`) больше нет.

Strict: `conformance == .strict` не блокирует запись. Условие «операции внутри листов — только при Strict-фикстурах» (F-01, п. 9) проверяет Plan для каждой операции с 0.3.

Смешанный пакет Strict/Transitional (F-2): F-01 его не обнаруживает. A-02 выдаёт находку `A-02.mixedConformance`, а Execution перед записью сам проверяет вариант каждой изменяемой части и главной части. В `FormatPolicy` этот блокер не попадает, потому что политика строится до анализаторов.

### 6. Контекст анализа: граф строит Core (О-2)

```swift
public struct AnalysisContext: Sendable {
    public let format: FormatInfo           // F-01
    public let policy: FormatPolicy         // F-01
    public let index: PackageIndex          // F-02: entries, footprints, methods, CRC, zip64, unaccounted ranges
    public let graph: PackageGraph          // F-03: content types, normalized relationships, reachability, orphans
    public let ownership: PartOwnership     // A-01 §2.7 definition, computed once
    public let sheets: SheetDirectory       // <sheets> of the main part or BrtBundleSh; read once (B-1)
    public let limits: ReadLimits
    public let budget: DecompressionBudget  // shared across all concurrent part reads
    public let log: any CoreLog             // ADR-0004
}

public enum PartOwner: Codable, Sendable, Hashable {
    case workbook                           // reachable from the root without any sheet
    case sheet(PartName)                    // reachable only through this sheet
    case sharedBetweenSheets                // reachable only through two or more sheets
    case unreachable                        // orphan
}

public struct PartOwnership: Sendable {
    public func owner(of part: PartName) -> PartOwner
    public func parts(ownedBy sheet: PartName) -> [PartName]   // sorted
    public var sharedBetweenSheets: [PartName] { get }         // sorted
}

public struct SheetDirectory: Sendable {
    public enum Source: String, Codable, Sendable { case workbookXML, bundleSh, partNamesOnly }
    public let source: Source
    public let orderKnown: Bool
    public let entries: [SheetEntry]        // tab order if orderKnown, else part-name order
}

public struct SheetEntry: Codable, Sendable, Hashable {
    public let index: Int?                  // tab position = localSheetId; nil only if !orderKnown
    public let name: Observed<SensitiveText>    // unavailable → UI shows the part name
    public let sheetId: Observed<UInt32>
    public let relationshipId: String?
    public let part: PartName?              // nil if the relationship target is missing
    public let kind: SheetKind?             // by relationship type
    public let state: Observed<SheetState>
}

public struct ReadLimits: Codable, Sendable {
    public var maxEntries = 100_000
    public var maxCentralDirectoryBytes: Int64 = 8 << 20
    public var maxMetadataPartBytes: Int64 = 8 << 20           // [Content_Types].xml, .rels
    public var maxPartUncompressedBytes: Int64 = 4 << 30       // decompression only
    public var maxCompressionRatio: Int64 = 1_000
    public var ratioCheckAfterBytes: Int64 = 64 << 20
    public var maxTotalUncompressedBytes: Int64 = 16 << 30     // per analysis
    public var defaultPrefixBytes: Int64 = 8 << 20
    public var maxTextAccumulationBytes = 1 << 20              // ADR-0003 rule 5
    public var xmlChunkBytes = 64 << 10
    public var maxConcurrentPartReads = 4                      // min(4, cores) at runtime (A2-5)
}

/// Thread-safe counter for the 16 GiB total limit (Synchronization.Atomic inside).
public final class DecompressionBudget: Sendable {
    public init(limit: Int64)
    /// Returns false once the limit is crossed; the caller marks the part limitExceeded.
    public func consume(_ bytes: Int64) -> Bool
}

public protocol CoreLog: Sendable {
    func debug(_ message: @autoclosure () -> String)
    func warning(_ message: @autoclosure () -> String)
}
```

`SheetKind` и `SheetState` переезжают из A-02 в Core без изменений.

Предварительная стадия Core (`Preflight`) выполняется до анализаторов, один раз:

```swift
public struct PreflightResult: Sendable {
    public let format: FormatInfo
    public let policy: FormatPolicy
    public let findings: [Finding]          // "F-01.*", "F-02.*", "F-03.*": backslashNames, unaccountedBytes, …
    public let context: AnalysisContext?    // nil when !policy.canAnalyze
}

public func preflight(_ file: URL, limits: ReadLimits, log: any CoreLog) async -> PreflightResult
```

Если `context == nil`, анализаторы не запускаются, а отчёт содержит формат и находку `F-01.formatRejected` (severity `error`). Сейчас эту находку в A-02 выдаёт каждый модуль сам; теперь она одна, от F-01.

### 7. Протокол анализатора (О-1)

```swift
public protocol AnalyzerReport: Encodable, Sendable {
    static var schemaVersion: Int { get }
}

public protocol Analyzer: Sendable {
    associatedtype Report: AnalyzerReport
    var id: ModuleID { get }
    /// Runs whenever policy.canAnalyze; the module itself degrades by context.format.kind
    /// (e.g. A-02 on .xlsb: Observed.unavailable(.binaryPart)).
    func analyze(_ package: ReadOnlyPackage, context: AnalysisContext) async throws -> AnalyzerOutput<Report>
}

public struct AnalyzerOutput<Report: AnalyzerReport>: Sendable {
    public let report: Report
    public let findings: [Finding]
    public let opportunities: [OptimizationOpportunity]   // always empty in 0.1
}

/// Read-only access; no write API exists on this type (НФТ-3).
public protocol ReadOnlyPackage: Sendable {
    func stream(_ part: PartName) throws(PartReadError) -> PartStream  // PartStream: non-Sendable, task-local
    func prefix(_ part: PartName, upTo bytes: Int64) throws(PartReadError) -> PartStream
}

public enum PartReadError: Error, Sendable, Equatable {
    case missing
    case limitExceeded(LimitKind)
    case crcMismatch, sizeMismatch, inflate
    case xml(line: Int, column: Int, offset: Int64)
    case dtdForbidden
    public var unavailableReason: UnavailableReason { get }   // the one mapping used by all modules
}

public enum LimitKind: String, Codable, Sendable { case partSize, ratio, total, text, prefix }
```

Поток ошибок:

- Ошибка части **не бросается** из `analyze`. Модуль ставит `unavailable(error.unavailableReason)` в поле и добавляет находку `<module>.partUnreadable` (warning). Анализ остальных частей продолжается (НФТ-10).
- `analyze` бросает только `CancellationError` и внутренние ошибки инварианта. Core превращает внутреннюю ошибку в статус модуля `failed`. Остальные модули продолжают работу, отчёт выходит с пометкой.
- `OptimizationOpportunity` в 0.1 остаётся в форме Plan.md и не используется. Её пересмотр — отдельный ADR в начале 0.2: там появятся `ChangeSet` и `mayChange` (ревью A2-1).

### 8. Сборка результатов и JSON (О-7)

```swift
public enum ModuleStatus: Codable, Sendable, Hashable {
    case completed
    case skipped(LocalizedText)             // reserved: module disabled by settings (not used in 0.1)
    case failed(LocalizedText)
}

public struct ModuleResult: Sendable {
    public let module: ModuleID
    public let schemaVersion: Int
    public let status: ModuleStatus
    public let report: (any AnalyzerReport)?   // nil unless completed
    public let findings: [Finding]
}

public struct WorkbookSnapshot: Sendable {
    public let format: FormatInfo
    public let policy: FormatPolicy
    public let preflightFindings: [Finding]
    public let modules: [ModuleResult]      // sorted by ModuleID
}

public enum ReportExport {
    public static let reportFormatVersion = 1
    public static func makeEncoder(_ redaction: Redaction) -> JSONEncoder
    // outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
}
```

Core запускает анализаторы через `TaskGroup` одной обобщённой функцией `run<A: Analyzer>(_:)`. Она открывает `any Analyzer` и стирает тип отчёта в `ModuleResult`. Реестр типов для декодирования не нужен (О-1).

Корень JSON-экспорта:

```json
{ "reportFormatVersion": 1, "xloptVersion": "0.1.0", "format": {…}, "policy": {…},
  "findings": […], "modules": [ { "module": "A-01", "schemaVersion": 1, "status": "completed",
  "report": {…}, "findings": […] } ] }
```

Правила стабильности:

1. Ключи сортируются (`.sortedKeys`), массивы — детерминированно. Находки — по `(code, subjects)`, части — по `PartName`, листы — в порядке вкладок.
2. **Словарей с ключом-`enum` в моделях нет.** `JSONEncoder` пишет их массивом `[k, v, k, v]`. Вместо них — массив структур с полем-ключом, отсортированный по ключу.
3. **`Double` в отчётах хранится как `Fixed1`** — целое число десятых, кодируется числом с одним знаком после запятой. Последние знаки `Double` различаются между macOS и Linux.

   ```swift
   public struct Fixed1: Codable, Sendable, Hashable, Comparable {
       public let tenths: Int64
       public init(rounding value: Double)   // .toNearestOrEven
   }
   ```

4. У каждого отчёта есть `static schemaVersion`, у A-01 — ещё `categoryTableVersion` внутри отчёта. В корне — `reportFormatVersion` и версия `xlopt`.
5. Отчёт хранит размеры в `Int64`, а не в отформатированных строках.

## Сверка с моделями результатов техкарт

Поведение и эталоны техкарт не меняются: меняются типы полей и место находок. Python-эталоны сравниваются с Swift-выводом через сопоставление полей в тестах 1.5, а не по байтам, поэтому их `expected.json` не трогаем.

### F-01 (`FormatInfo`)

| Поле техкарты | По ADR | Почему |
| --- | --- | --- |
| `verdict: FormatVerdict` (9 значений) | `verdict: ContainerVerdict` + `FormatPolicy.displayVerdict` | F-1: содержимое и права раздельно |
| `extensionMismatch: Bool` и вердикт `extensionMismatch` | `extensionMatchesContent: Bool` + `WriteBlocker.extensionMismatch` | одно понятие — одно поле |
| `isStrict: Bool` | `conformance: Conformance?` | `nil`, если файл не пакет |
| `hasBackslashNames: Bool` | `WriteBlocker.backslashNames` + находка `F-01.backslashNames` (warning) | право — в политике, объяснение — в находке |
| `reason: LocalizedText?` | находка `F-01.<причина>` | у F-01 не было находок (ревью, F-2) |
| `diagnostics: [String: String]` | `[DiagnosticEntry]`, отсортирован | О-7: стабильный JSON |
| `kind`, `mainPart`, `isSigned`, `isZip64` | без изменений | — |
| `schemaVersion` отсутствовал | `reportFormatVersion` в корне экспорта | `FormatInfo` — не отчёт модуля |

### A-01 (`WeightMap`)

| Поле | По ADR | Почему |
| --- | --- | --- |
| `categories: [WeightCategory: CategoryWeight]` | `[CategoryWeight]` с полем `category`, отсортирован | О-7, п. 2 |
| `findings` внутри отчёта | `AnalyzerOutput.findings` | одно место для находок всех модулей |
| `SheetWeight.name: String` + `nameFromWorkbook: Bool` | `name: Observed<SensitiveText>`; при `unavailable` интерфейс показывает имя части | О-3, О-6 |
| `SheetWeight.ownedParts`, `sharedBetweenSheets` | из `context.ownership` (A-01 их только суммирует) | О-2 |
| имена листов | из `context.sheets` (общий справочник, B-1) | один источник для A-01 и A-02 |
| `PartWeight.relationship: RelationshipKind?` | без изменений (внутренняя ссылка, `nil` у сироты) | О-3: опционал допустим |
| `unaccounted: [ByteRange]` | из `context.index`; находка `F-02.unaccountedBytes` (warning) выдаёт Preflight, а A-01 показывает байты на карте | один вердикт, без дубля |
| `fileSize`, `parts`, `zipStructureBytes`, `categoryTableVersion` | без изменений | — |

### A-02 (`WorkbookStructure`)

| Поле | По ADR | Почему |
| --- | --- | --- |
| `Observed`, `UnavailableReason` (локальные) | общие типы Core; причины дополнены | О-3 |
| `schemaVersion: Int` (поле) | `static schemaVersion` + поле в `ModuleResult` | одно место версии |
| `findings` внутри отчёта | `AnalyzerOutput.findings` | как у A-01 |
| `SheetInfo.index`, `sheetId`, `name`, `nameFromWorkbook`, `kind`, `state`, `part` | берутся из `context.sheets` (`SheetEntry`); `name: Observed<SensitiveText>`; `index == nil` только при `!orderKnown` | B-1, О-2 |
| `SheetInfo.codeName`, `TableInfo.name/displayName`, `PivotTableInfo.name`, `workbookCodeName` | `Observed<SensitiveText>` (`userName`) | О-6: хеш в `--corpus` |
| `ExternalLinkInfo.target: Observed<String>` | `Observed<SensitiveText>` (`address`) | хеш в любом JSON (решение владельца) |
| `VbaInfo.macroSheetCount`, `dialogSheetCount` | `MacroSummary` уровня книги: `vba: VbaInfo?`, `macroSheetCount`, `dialogSheetCount`, `hasMacros` | A2-4 (а) |
| находка `formatRejected` | `F-01.formatRejected` из Preflight | одна на файл |
| новая находка | `A-02.mixedConformance` (warning) | F-2 |
| `TableInfo.ref`, `SheetInfo.dimension` | `Observed<String>`: ссылки на ячейки не чувствительны | — |
| остальные поля | без изменений | — |

### A-03 (`ImagesReport`)

| Поле | По ADR | Почему |
| --- | --- | --- |
| нет `schemaVersion` | `static schemaVersion = 1` | О-7 |
| `findings` внутри отчёта | `AnalyzerOutput.findings` | как у A-01 |
| `sha256: String?` (`nil` сверх лимита) | `Observed<String>`: `unavailable(.limitExceeded)` | О-3 |
| `pixelSize: PixelSize?` (только растр) | `Observed<PixelSize>`: у векторного — `absent`, не прочитали — `unavailable(.malformed)` | О-3 |
| `vectorFrameMM: SizeMM?` | `Observed<SizeMM>`: в 0.1 — `unavailable(.notInThisVersion)` (решение владельца: кадр EMF/WMF — в 0.4) | О-3 |
| `effectivePPI: Double?` | `Observed<Fixed1>`: размер неизвестен — `unavailable(.unknownDisplaySize)` | О-3, О-7, п. 3 |
| `owner: PartOwner` («from A-01») | `context.ownership.owner(of:)`; картинка в ячейке — `.workbook` | О-2, A3-1 |
| `footprint` («from A-01») | из `context.index` | О-2 |
| `ExternalImageRef.target` | `SensitiveText` (`address`) | решение владельца по A-03 |
| `ImageUsage.displaySizeEMU: SizeEMU?` + `sizeSource` | без изменений: `sizeSource` уже различает «неизвестно» | — |
| `dpi: DPI?` | без изменений: справочное поле, `nil` = нет в файле | — |
| `isOrphan` | без изменений, равно `owner == .unreachable` | — |

Ни одно поле четырёх моделей не осталось без места в контракте, противоречий с утверждёнными решениями владельца нет.

## Последствия

- **F-05 (задача 1.5)** реализует этот контракт. Тесты F-05: стабильность JSON (один и тот же отчёт дважды — одинаковые байты, macOS и Linux — одинаковые байты); три профиля редактирования (имя листа не попадает в `corpus` ни через поле, ни через `LocalizedText`); `Observed` в JSON; `displayVerdict` воспроизводит таблицу F-01, п. 13, на всех фикстурах F-01.
- **Preflight** — это F-01 + F-02 + F-03 + `ownership` + `SheetDirectory`, то есть работа задачи 1.4. A-01 сокращается до раскладки по категориям: часть его эталона переезжает в Preflight (`tools/sheet_directory.py` уже общий). Оценки часов это не меняет: код тот же, меняется только место.
- `ObjectRef` и протоколы `Analyzer`, `ReadOnlyPackage`, `AnalysisContext` с этого момента меняются только через ADR. `Optimizer`, `ChangeSet`, `ValidationCheck`, отпечаток L2 с `mayChange` — отдельный ADR в начале 0.2.
- **Предложения в техкарты и документы (правит режиссёр после утверждения; в техкартах — при переносе в `docs/techcards/`):**
  - F-01, «Модель результата» — заменить на `FormatInfo` + `FormatPolicy` из раздела 5; п. 9 — «флаги ограничивают» → «`WriteBlocker` / `WriteConfirmation`».
  - A-01, A-02, A-03, «Модель результата» — по таблицам сверки; формулировки «из A-01» → «из контекста анализа (Core)».
  - A-02: `MacroSummary` (A2-4 а), находка `mixedConformance` (F-2), `formatRejected` — убрать из таблицы находок A-02.
  - Plan.md, «Архитектура Core Engine»: протокол `Analyzer` — по разделу 7; добавить стадию Preflight перед Analysis; `WorkbookSnapshot` — по разделу 8.
  - Бэклог, U-03: «в JSON-экспорте адреса — хеш со случайным ключом на каждый экспорт; имена листов и прочие имена — хеш только в корпусном режиме».
- **Вопрос владельцу:** ключ хеширования в пользовательском JSON — случайный на каждый экспорт (рекомендую: нельзя сопоставить два отчёта или перебрать адрес) или постоянный на установку (можно сравнивать отчёты одной книги до и после, но ключ надо хранить).
