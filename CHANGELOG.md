# Changelog

Все заметные изменения по версиям. Подробные release notes (RU/EN) — в [docs/release-notes/](docs/release-notes/).
Нумерация — [SemVer](https://semver.org/lang/ru/).

All notable changes by version. Full release notes (RU/EN) are in [docs/release-notes/](docs/release-notes/).

## [0.1.0]

Первая публичная версия «Рентген»: только анализ. / The first public version, “X-ray”: analysis only.

- Проверка формата (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb на уровне пакета; отказ для .xls и
  зашифрованных книг). / Format check (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb at package level;
  .xls and encrypted workbooks are rejected).
- Карта веса, структура книги, картинки, находки. / Weight map, workbook structure, images, findings.
- Приложение для macOS 15+ (Apple silicon) и командная строка `xlopt analyze`; отчёт в Markdown (RU/EN) и JSON. /
  App for macOS 15+ (Apple silicon) and the `xlopt analyze` command line; Markdown (RU/EN) and JSON reports.

[0.1.0]: docs/release-notes/0.1.0.md
