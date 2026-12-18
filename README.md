# Excel Optimizer

**RU** · [EN](#english)

Нативное приложение для macOS, которое анализирует и безопасно оптимизирует файлы Excel: делает их меньше, чище и
надёжнее, не меняя того, что они делают. Исходный файл никогда не изменяется, данные не покидают Mac.

**Статус:** 0.1 «Рентген» (только анализ) в разработке. Готовы слой чтения (определение формата, ZIP, OPC-граф,
потоковый XML, `preflight()`) и `xlopt analyze`: отчёт в Markdown (RU/EN) или JSON. Пока в нём только проверка
формата и пакета; анализаторы структуры, веса и изображений — следующая задача. Остальные команды не реализованы.

**Требования:** macOS 15+, Apple Silicon, Swift 6.2+ (для ядра и `xlopt` достаточно Command Line Tools, для приложения
нужен Xcode 16+).

```bash
swift build
```

```bash
Tools/test.sh
```

```bash
swift run xlopt analyze <книга.xlsx> --lang ru
```

Все опции и коды выхода — `swift run xlopt analyze --help`. Файл только читается.

### Приложение

Пока это пустое окно: экраны появляются в задаче 1.7 (`docs/design/1.7-app-ui.md`). Проект — `App/`, экраны и view
models — таргет `XLApp`. Release-сборка в `.build/xcode/Build/Products/Release/ExcelOptimizer.app`, подпись ad-hoc,
App Sandbox и Hardened Runtime.

```bash
Tools/build-app.sh
```

```bash
Tools/check-app.sh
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

Провал: сигнал, код 70 или тайм-аут (120 с) на любом процессе; код 3; исходник изменился (SHA-256, mtime) или в его
папке появился файл; код выхода не совпал с вердиктом эталона F-01 (известные случаи — `KNOWN_EXIT`); SHA-256 не
совпал с манифестом или `gates.json`; в Markdown остался ключ текста; упал любой из Swift-наборов; в `summary.md`
попало слово из Markdown приватной книги. В `summary.md` и в выводе — только имена `cNNN`, имена открытых книг, коды и
числа. Параметры — `python3 -I Tools/corpus.py run --help`.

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

**Лицензия:** [FSL-1.1-MIT](LICENSE) — код открыт, конкурирующее коммерческое использование запрещено; через два года
каждая версия переходит в MIT. Сторонние компоненты — [docs/licensing.md](docs/licensing.md).

## English

A native macOS app that analyzes and safely optimizes Excel files: smaller, cleaner and more reliable without
changing what they do. The source file is never modified, and no data leaves your Mac.

**Status:** 0.1 "X-ray" (analysis only) in development. The reading layer and `xlopt analyze` work: a Markdown (RU/EN)
or JSON report, so far covering the format and the package only; the analyzers of structure, weight and images come
next. The other commands are not implemented.

**Requirements:** macOS 15+, Apple Silicon, Swift 6.2+. Command Line Tools are enough for the core and `xlopt`; the app
needs Xcode 16+.

Build with `swift build`, test with `Tools/test.sh`, build the app (an empty window so far)
with `Tools/build-app.sh`. Design documents in `docs/` are in Russian.

**License:** [FSL-1.1-MIT](LICENSE) — source available, competing commercial use is not allowed; each version becomes
MIT two years after its release. Third-party components: [docs/licensing.md](docs/licensing.md).
