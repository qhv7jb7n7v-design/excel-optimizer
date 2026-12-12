# Excel Optimizer

**RU** · [EN](#english)

Нативное приложение для macOS, которое анализирует и безопасно оптимизирует файлы Excel: делает их меньше, чище и
надёжнее, не меняя того, что они делают. Исходный файл никогда не изменяется, данные не покидают Mac.

**Статус:** 0.1 «Рентген» (только анализ) в разработке. Пока есть каркас: пакеты, общие типы, CI.
Команды `xlopt` отвечают «не реализовано».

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

Проверки, которые выполняет CI: `Tools/check-imports.sh`, `Tools/format.sh --lint`, `Tools/lint.sh`.
Решения — `docs/adr/`, техкарты — `docs/techcards/`, фикстуры и их эталоны — `Tools/fixtures/README.md`.

**Лицензия:** [FSL-1.1-MIT](LICENSE) — код открыт, конкурирующее коммерческое использование запрещено; через два года
каждая версия переходит в MIT. Сторонние компоненты — [docs/licensing.md](docs/licensing.md).

## English

A native macOS app that analyzes and safely optimizes Excel files: smaller, cleaner and more reliable without
changing what they do. The source file is never modified, and no data leaves your Mac.

**Status:** 0.1 "X-ray" (analysis only) in development. So far there is a skeleton: packages, shared types, CI.
The `xlopt` commands answer "not implemented".

**Requirements:** macOS 15+, Apple Silicon, Swift 6.2+ (Command Line Tools are enough).

Build with `swift build`, test with `Tools/test.sh`. Design documents in `docs/` are in Russian.

**License:** [FSL-1.1-MIT](LICENSE) — source available, competing commercial use is not allowed; each version becomes
MIT two years after its release. Third-party components: [docs/licensing.md](docs/licensing.md).
