# Фикстуры и Python-эталоны техкарт

Dev-инструменты, в поставку не входят. Фикстуры — в `Tests/Fixtures/`, техкарты — в `docs/techcards/`.

## Состав


| Техкарта | Задача | Статус |
| --- | --- | --- |
| [F-01 — Определение формата](../../docs/techcards/F-01.md) | 1.1 | **утверждено 12.12.2026** |
| [A-01 — Карта веса](../../docs/techcards/A-01.md) | 1.1 | **утверждено 12.12.2026** |
| [A-02 — Структура книги](../../docs/techcards/A-02.md) | 1.1 | **утверждено 12.12.2026** |
| [A-03 — Изображения](../../docs/techcards/A-03.md) | 1.1 | **утверждено 12.12.2026** |

Шаблон новой техкарты: [techcards/_template.md](../../docs/techcards/_template.md).

## Как пересобрать фикстуры

Команды запускаются из корня репозитория.

```sh
python3 Tools/fixtures/make_f01_fixtures.py Tests/Fixtures/F-01        # LibreOffice нужен для .xls и зашифрованных файлов
python3 Tools/fixtures/check_f01.py Tests/Fixtures/F-01                 # 39/39
# ответы f01_reference_detector.py по фикстурам A-01…A-03: Tests/Fixtures/other_cards_f01_reference.json,
# ключ «папка/имя», поля verdict и kind; обновлять при изменении этих фикстур или эталона
python3 Tools/fixtures/make_a01_fixtures.py Tests/Fixtures/A-01        # после F-01 (берёт оттуда ZIP64); openpyxl, Pillow, LibreOffice — по желанию
python3 Tools/fixtures/check_a01.py Tests/Fixtures/A-01                 # 25/25 (одна строка — фикстура A-02)
python3 Tools/fixtures/make_a03_fixtures.py Tests/Fixtures/A-03        # только stdlib
python3 Tools/fixtures/check_a03.py Tests/Fixtures/A-03                 # 17/17
python3 Tools/fixtures/make_a02_fixtures.py Tests/Fixtures/A-02        # после A-01 (берёт оттуда 2 книги в проверку); только stdlib
python3 Tools/fixtures/check_a02.py Tests/Fixtures/A-02                 # 22/22
```
