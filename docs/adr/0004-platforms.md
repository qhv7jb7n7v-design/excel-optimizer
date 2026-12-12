# ADR-0004 — Платформы: `XLPackage` и `XLCore` собираются на macOS и Linux

- **Статус:** **принято 12.12.2026** (12.12.2026), утверждает владелец
- **Роль:** архитектор · задача графика 1.2
- **Основание:** Implementation.md, п. 3.1 и раздел 4; ревью техкарт, A3-3 и О-6 (вне репозитория); план spikes, «Окружение» (вне репозитория); spikes 1 (вне репозитория) и 2 (вне репозитория), разделы о Linux
- **Касается:** структура SwiftPM-пакета, CI (задача 1.3), fuzzing (с 0.2)

## Контекст

Продукт поставляется только для macOS 15+ на arm64 (НФТ-7 бэклога). Linux нужен не пользователям, а разработке:

- fuzzing (libFuzzer) работает в Linux-контейнере `swift:6.x`, в тулчейне Xcode его нет (Implementation.md, п. 3.3);
- дешёвая автоматическая проверка, что Format layer и Core не тянут платформенные фреймворки.

Анализатор A-03 зависит от ImageIO, а хеши SHA-256 нужны и в Core: L1 и V-02 сравнивают хеши частей, редактирование экспорта по О-6 — HMAC-SHA-256. Spikes 1–2 писались под ограничения Linux, но собрать их на Linux было негде: контейнерной среды на машине нет.

## Варианты

| | А. Всё только macOS | Б. `XLPackage` и `XLCore` — macOS + Linux | В. Все библиотеки, включая `XLModules`, — macOS + Linux |
| --- | --- | --- | --- |
| Fuzzing в контейнере | нет | да: ZIP, XML, граф, лимиты | да |
| Цена | 0 | Linux-джоба CI 1,5 ч (уже в графике) + дисциплина импортов | + своя замена ImageIO для A-03 и последующих модулей картинок |
| Риск | слои незаметно срастаются с AppKit/CryptoKit | различия Foundation на Linux | большой объём без пользы для продукта |

## Решение

**Вариант Б.** Таргеты `XLPackage` и `XLCore` (и их тесты) собираются и проходят тесты на macOS и Linux. `XLModules`, `xlopt` и `ExcelOptimizerApp` — только macOS. Для fuzzing отдельный таргет `XLFuzz` зависит только от `XLPackage` и `XLCore` и собирается только на Linux.

### Что разрешено импортировать в `XLPackage` и `XLCore` (белый список)

| Импорт | Зачем |
| --- | --- |
| `Foundation` (или `FoundationEssentials`) | `Data`, `URL`, `FileHandle`, `JSONEncoder` |
| `Synchronization` | `Mutex`, `Atomic` (общий бюджет распаковки, ADR-0007) |
| `Dispatch` | только если без него нельзя; по умолчанию — Swift Concurrency |
| `Crypto` (swift-crypto) | SHA-256, HMAC-SHA-256 |
| `CXML`, `CZlib` (system-library-таргеты) | libxml2, zlib |
| `CLibdeflate` (вендоринг, ADR-0002) | deflate PKG-001, с 0.2 |
| `Darwin` / `Glibc` / `Musl` | только внутри `#if canImport(...)` в папке `Platform/` (`pread`, `fsync`, `rename`) |
| `XLPackage` | в `XLCore` |

Всё остальное запрещено, в том числе:

| Запрещено | Чем заменять |
| --- | --- |
| `CryptoKit` | `import Crypto` (swift-crypto). На Apple-платформах он сам переходит на CryptoKit, на Linux использует BoringSSL |
| `ImageIO`, `CoreGraphics` | в Core не нужны. Чтение заголовков PNG IHDR / JPEG SOF / GIF LSD для защиты от бомб — свой код в `XLModules` (ревью A3-2); ImageIO — только в `XLModules` |
| `AppKit`, `UIKit`, `SwiftUI`, `Combine` | в Core не нужны; правило «Core не импортирует SwiftUI» расширяется на любые UI-фреймворки |
| `OSLog` / `os` (`Logger`) | протокол `CoreLog: Sendable` в `XLCore`; реализацию на `os.Logger` передаёт приложение, CLI — свою на stderr |
| `UniformTypeIdentifiers` | типы файлов определяет F-01 по содержимому, не по UTI |
| `Foundation.XMLParser` (`FoundationXML`) | SAX2 libxml2 (ADR-0003) |
| `String(localized:)`, `Bundle.module` для текстов | Core хранит ключ и аргументы (`LocalizedText`, ADR-0007); строки разрешает App или CLI через String Catalog |

### swift-crypto — новая зависимость

- Пакет `apple/swift-crypto`, Apache-2.0, только продукт `Crypto`. Версия закрепляется в `Package.resolved`; обновление — через PR с прогоном тестов.
- Используется везде, где нужен хеш, в том числе в `XLModules` (A-03 `sha256`): один API на весь проект, а не CryptoKit в модулях и swift-crypto в Core.
- В сборке для macOS кода BoringSSL нет: на Apple-платформах swift-crypto — обёртка над CryptoKit (по документации swift-crypto; размер бинарника **не проверен** — замерить в 1.3).
- Альтернатива — своя реализация SHA-256 и HMAC (≈ 200 строк). Отвергнута: криптографию не пишем сами, а тесты векторов NIST стоили бы столько же, сколько подключение пакета.

### Прочие правила кода для Linux

- Никаких предположений об arm64. CI на Linux идёт на x86-64. Поля ZIP читаются явным little-endian декодированием, без `load(as:)` невыровненной памяти.
- Module map libxml2 использует `pkgConfig: "libxml-2.0"` и `providers: [.apt(["libxml2-dev"])]`; zlib — `.apt(["zlib1g-dev"])`. На macOS заголовки берутся из SDK (spike 2 собирался без `pkg-config` с безвредным предупреждением).
- Различия API libxml2 разных версий закрываются `#if` по `LIBXML_VERSION` (ADR-0003).
- Нет `FileManager.default` в глобальных `let` и прочего глобального изменяемого состояния: оно ломает strict concurrency одинаково на обеих платформах.

### Как это проверяется в CI (задача 1.3)

1. **Linux-джоба** (`ubuntu-latest`, контейнер `swift:<та же минорная версия, что на macOS>`): `swift build --target XLCore` и `swift test --filter "XLPackageTests|XLCoreTests"`. Падение — красный CI.
2. **Проверка импортов** (`Tools/check-imports.sh`, ≈ 20 строк, запускается и на macOS, и на Linux): по файлам `Sources/XLPackage/**` и `Sources/XLCore/**` собираются строки `import X` (в том числе `@preconcurrency import`, `@_exported import`) и сравниваются с белым списком выше. `Darwin`/`Glibc`/`Musl` допускаются только в `Sources/*/Platform/`. Белый список надёжнее чёрного: новый фреймворк Apple не проскочит.
3. **Граф зависимостей** (`swift package show-dependencies --format json` + тот же скрипт): `XLPackage` зависит только от `CXML`, `CZlib`, `CLibdeflate`, `Crypto`; `XLCore` — ещё от `XLPackage`. Ни один из них не зависит от `XLModules`.
4. **macOS-джоба** собирает и тестирует всё, включая `XLModules` и `xlopt`.

## Последствия

- В графике изменений нет: Linux-джоба (1,5 ч) уже входит в задачу 1.3. Скрипт импортов — +0,25 ч там же.
- Fuzzing начинается с 0.2 (Implementation.md, п. 3.3) на таргете `XLFuzz`.
- `XLModules` на Linux не собирается. Если когда-нибудь понадобится fuzzing анализаторов, их XML-часть придётся отделить от ImageIO. В 0.1 это не нужно.
- В Linux-джобе впервые проверяются: сборка libxml2 через `pkg-config`, сигнатура обработчика ошибок libxml2 ≥ 2.12, детерминизм libdeflate (ADR-0002) и одинаковость golden JSON на обеих платформах (ADR-0007, правило округления `Double`).
- **Предложения в документы (правит режиссёр после утверждения):**
  - Plan.md, таблица стека: CryptoKit → «swift-crypto (`Crypto`; на macOS — поверх CryptoKit)».
  - Roles.md и агент `core-dev`: в стеке «CryptoKit» → «swift-crypto»; добавить «`XLPackage`/`XLCore` — только белый список импортов ADR-0004».
  - `CLAUDE.md`, «Стек»: то же.
