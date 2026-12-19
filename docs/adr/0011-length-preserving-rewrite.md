# ADR-0011 — Перезапись частей с сохранением длины

- **Статус:** **принято** владельцем 19.12.2026 вместе с дизайном [2.6](../design/2.6-anonymize.md) (АН-1 = Б, АН-2…АН-7 = А); текст черновика — раздел 4.4 дизайна
- **Роль:** архитектор · задача графика 2.6 (реализация — T1)
- **Основание:** правило 4 `CLAUDE.md` (пишет только Execution), ADR-0001 (raw-копия нетронутых частей, CRC всех частей в L1), ADR-0002 (кодеки), ADR-0003 (лимит текста), ADR-0010 (ChangeSet, Execution, L1); техкарта [F-07](../techcards/F-07.md)
- **Касается:** `XLCore` (`PartRewriter`, `RewritePlan`, `RewriteRequest`, `Executor.rewrite`, `RewriteReport`, `RewriteKind`, `RewriteError`, `RewriteAuditFailure`; новые случаи `ExecutionError`, `L1Check`, `L1Reason`), `XLModules` (анонимизатор — реализация `PartRewriter`). ADR-0010 не заменяется: путь оптимизации не меняется.

## Контекст

Анонимизатор (F-07) заменяет в книге текст, числа, имена и картинки, сохраняя устройство пакета. ChangeSet ADR-0010 описывает правки оптимизаторов закрытым списком селекторов с `expectedMatches`; миллионы замен значений в него не ложатся, и анонимизация — не возможность плана. Свой писатель у модуля нарушил бы правило 4. Пересериализация XML (F-10) — только в 0.3, и она не сохраняет нетронутые байты. Варианты и цена — раздел 4.1 дизайна 2.6.

## Решение

У Executor — второй вход: запрос на **перезапись частей той же длины**. Шаги те же, что у `Executor.execute` (дизайн 2.2, 4.1): ворота → цель ≠ исходник → место → SourceIntegrity → временный файл → писатель → `fsync` → L1 → аудит модуля → последняя проверка исходника и цели → атомарная фиксация. Публичный `PartAction` и ChangeSet не меняются.

```swift
// XLCore. `package`: ByteSink (XLPackage) — package-уровень, все пользователи — в этом пакете
package protocol PartRewriter: Sendable {
    /// Streams `part` from `source` to `sink`. Must write exactly as many bytes as the part has.
    /// When `sink.write` throws, stop and throw `.cancelled`.
    func rewrite(_ part: PartName, kind: RewriteKind, from source: some ByteSource, to sink: some ByteSink)
        throws(RewriteError)
    /// After L1, before commit: module-specific checks of the result (residue). Empty = passed.
    func audit(result: any ReadOnlyPackage) async throws -> [RewriteAuditFailure]
}

public enum RewriteKind: String, Sendable { case xml, image, devmode, filler }  // not Codable

package struct RewritePlan: Sendable {        // built by the module; the key lives only inside `rewriter`
    package let parts: [PartName: RewriteKind] // every other part is copied raw
    package let rewriter: any PartRewriter
}

package struct RewriteRequest: Sendable {
    package let plan: RewritePlan
    package let granted: Set<WriteConfirmation>  // signedPackage (П-4)
    package let destination: OutputDestination
    package let source: URL                      // as ExecutionRequest.source: target ≠ source, source unchanged
}

extension Executor {
    package static func rewrite(_ request: RewriteRequest, source: PreflightResult, progress: some ExecutionProgress)
        async throws(ExecutionError) -> RewriteReport
}
```

1. **Ворота.** `WriteBlocker` — как для записи (П-1, `crcMismatchInSource`, `unreadableRelationships`; `.xlam` — `addIn`). Меняется содержимое, поэтому нужна полная запись: `writeScope ≠ full` (`.xlsb`, «только анализ» F-01) — отказ `sourceNotWritable`. Подтверждения — `policy.writeConfirmations` (подписанная книга, П-4).
2. **Место на томе:** `размер исходника × 1,25 + 16 МиБ` — сжатый результат может быть больше исходного (дизайн 2.6, 3.4); `ENOSPC` при записи — `diskFull`.
3. **Задание «перезаписать»** в `PartTransformer`: запись части заменяется всегда (`replace(onlyIfSmaller: false)`), сжатие — по ADR-0002 по размеру части. До 256 МиБ — новое содержимое в памяти, libdeflate-9; приёмник ограничен длиной исходной части, лишний байт останавливает переписчик. Больше 256 МиБ — переписчик работает в своём потоке, потоковый zlib-6 тянет из очереди не более 4 кусков (`RewritePipe`). Распакованный размер нового содержимого ≠ исходному — `ExecutionError.rewriteLengthChanged(part)` **до** L1. Удалений нет; все прочие части копируются raw.
4. **Ошибки.** `ExecutionError` получает `rewriteLengthChanged(PartName)`, `rewriteFailed(PartName, RewriteError)`, `auditFailed([RewriteAuditFailure])`. `RewriteError`: `unsupportedEncoding`, `desync(tag:)`, `textTooLong(tag:)`, `unparseable`, `read(PartReadError)`, `cancelled`. Ни одна ошибка не несёт значений из книги — только имя части, номер тега и код; `RewriteAuditFailure` — код, часть, число. Ошибка самого аудита — отказ `auditFailed` с кодом `auditError` (fail closed).
5. **L1** (дизайн 2.6, раздел 6): L1-1…L1-4, L1-7, L1-8 — без изменений, L1-3 — набор и порядок записей равны исходным. Новые строки таблицы:
   - **L1-R1** `rewrittenLength`: распакованный размер переписанной части = исходному (`lengthChanged`); поля записи — как у заменённой (метод 8, без дескриптора: `headerFieldsDiffer`, `dataDescriptorKept`); CRC и размер против каталога — L1-2.
   - **L1-R2** `rewrittenXML` (только `RewriteKind.xml`): собственный байтовый классификатор L1 идёт по исходнику и результату одновременно; классы байтов (разметка / значение / объявление namespace) совпадают на каждой позиции, байты разметки и значения `xmlns`, `xmlns:*` равны. Значение — текстовый узел, содержимое CDATA и комментария, значение атрибута; разметка — всё остальное, включая объявление XML, инструкции, BOM. Результат разбирается SAX2 без ошибок. Причины: `markupChanged`, `namespaceChanged`, `notUTF8`, `malformedXML`, `sourceUnreadable`, `resultUnreadable`, `lengthChanged`.
   - L1-R3 (картинки) — задача T6, в `PartRewriter.audit` модуля.
6. **Аудит модуля** — после L1, до фиксации, по временному файлу (`ReadOnlyPackage` без лимита степени сжатия). Непустой список — отказ, временный файл удаляется.
7. **Ключ** живёт только внутри `PartRewriter`: не `Codable`, не в отчёте, не в логах. `RewritePlan` и `RewriteKind` не экспортируются; в `RewriteReport` вид части — строкой.

### Новые rawValue

| Тип | Значения |
| --- | --- |
| `L1Check` | `rewrittenLength`, `rewrittenXML` (в конце списка, после `sourceUnchanged`) |
| `L1Reason` | `lengthChanged`, `markupChanged`, `namespaceChanged`, `notUTF8` |
| `RewriteKind` | `xml`, `image`, `devmode`, `filler` |
| `RewriteAuditFailure.code` | `auditError` (Core); прочие — модуль (`residue`, `oldSheetName`, …) |

## Последствия

- Второй путь в Executor без второго писателя: атомарность, цель ≠ исходник, `fsync`, Sandbox-папка замены, L1-8 — общие с оптимизацией.
- L1-R2 не доверяет ни плану, ни лексеру модуля (`XMLRewrite`, T2): ошибку правил ловит независимый код. Сравнение событий SAX заменено равенством разметки и объявлений namespace: при них имена элементов и атрибутов и их namespace совпадают по построению, а XLCore не получает сырых имён namespace из libxml2.
- Неисчерпывающих `switch` по `L1Check`/`L1Reason` вне XLCore нет (только `rawValue`); по `ExecutionError` — `xlopt optimize` сопоставляет три новых случая как внутреннюю ошибку (оптимизация их не порождает).
- Протокол `PartRewriter` — уровня `package`: его реализации (XLModules) и вызов (xlopt, App) — в этом пакете.
