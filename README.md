# Excel Optimizer

**RU** · [EN](#english)

Нативное приложение для macOS, которое анализирует и безопасно оптимизирует файлы Excel: делает их меньше, чище и
надёжнее, не меняя того, что они делают. Исходный файл никогда не изменяется, данные не покидают Mac.

**Статус:** 0.1 «Рентген» (только анализ) в разработке. Готов слой чтения: определение формата, ZIP, OPC-граф,
потоковый XML, `preflight()`. Отчётов анализа ещё нет, команды `xlopt` отвечают «не реализовано».

**Требования:** macOS 15+, Apple Silicon, Swift 6.2+ (Command Line Tools достаточно).

```bash
swift build
```

```bash
Tools/test.sh
```

```bash
swift run xlopt --help
```

### Тесты корпуса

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

Скорость пути ZIP → inflate → SAX2 на одной части (release):

```bash
XLOPT_BENCH_FILE=<книга.xlsx> XLOPT_BENCH_PART=/xl/worksheets/sheet1.xml Tools/test.sh -c release --filter XLPackageBenchmarks
```

Проверки, которые выполняет CI: `Tools/check-imports.sh`, `Tools/format.sh --lint`, `Tools/lint.sh`.
Решения — `docs/adr/`, техкарты — `docs/techcards/`, фикстуры и их эталоны — `Tools/fixtures/README.md`.

**Лицензия:** [FSL-1.1-MIT](LICENSE) — код открыт, конкурирующее коммерческое использование запрещено; через два года
каждая версия переходит в MIT. Сторонние компоненты — [docs/licensing.md](docs/licensing.md).

## English

A native macOS app that analyzes and safely optimizes Excel files: smaller, cleaner and more reliable without
changing what they do. The source file is never modified, and no data leaves your Mac.

**Status:** 0.1 "X-ray" (analysis only) in development. The reading layer is ready: format detection, ZIP, the OPC
graph, streaming XML and `preflight()`. There are no analysis reports yet; `xlopt` commands answer "not implemented".

**Requirements:** macOS 15+, Apple Silicon, Swift 6.2+ (Command Line Tools are enough).

Build with `swift build`, test with `Tools/test.sh`. Design documents in `docs/` are in Russian.

**License:** [FSL-1.1-MIT](LICENSE) — source available, competing commercial use is not allowed; each version becomes
MIT two years after its release. Third-party components: [docs/licensing.md](docs/licensing.md).
