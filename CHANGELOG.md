# Changelog

Все заметные изменения по версиям. Подробные release notes (RU/EN) — в [docs/release-notes/](docs/release-notes/).
Нумерация — [SemVer](https://semver.org/lang/ru/).

All notable changes by version. Full release notes (RU/EN) are in [docs/release-notes/](docs/release-notes/).

## [0.2.0]

«Упаковка»: уменьшенная копия книги. / “Packaging”: a smaller copy of a workbook.

- `xlopt optimize` и раздел «Оптимизация» в приложении: PKG-001, PKG-003, META-001, точная оценка до записи,
  проверка копии (L1). / `xlopt optimize` and the Optimization section in the app: PKG-001, PKG-003, META-001, an
  exact estimate before writing, a check of the copy (L1).
- `xlopt anonymize` (экспериментальная; некоторые копии Excel открывает с восстановлением). / `xlopt anonymize`
  (experimental; Excel opens some copies with a repair).

## [0.1.0]

Первая публичная версия «Рентген»: только анализ. / The first public version, “X-ray”: analysis only.

- Проверка формата (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb на уровне пакета; отказ для .xls и
  зашифрованных книг). / Format check (.xlsx, .xlsm, .xltx, .xltm, .xlam, Strict Open XML; .xlsb at package level;
  .xls and encrypted workbooks are rejected).
- Карта веса, структура книги, картинки, находки. / Weight map, workbook structure, images, findings.
- Приложение для macOS 15+ (Apple silicon) и командная строка `xlopt analyze`; отчёт в Markdown (RU/EN) и JSON. /
  App for macOS 15+ (Apple silicon) and the `xlopt analyze` command line; Markdown (RU/EN) and JSON reports.

[0.2.0]: docs/release-notes/0.2.0.md
[0.1.0]: docs/release-notes/0.1.0.md
