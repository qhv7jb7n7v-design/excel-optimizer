# Фикстуры и Python-эталоны техкарт

Dev-инструменты, в поставку не входят. Фикстуры — в `Tests/Fixtures/`, техкарты — в `docs/techcards/`.

## Состав


| Техкарта | Задача | Статус |
| --- | --- | --- |
| [F-01 — Определение формата](../../docs/techcards/F-01.md) | 1.1 | **утверждено 12.12.2026** |
| [A-01 — Карта веса](../../docs/techcards/A-01.md) | 1.1 | **утверждено 12.12.2026** |
| [A-02 — Структура книги](../../docs/techcards/A-02.md) | 1.1 | **утверждено 12.12.2026** |
| [A-03 — Изображения](../../docs/techcards/A-03.md) | 1.1 | **утверждено 12.12.2026** |
| [PKG-001 — Пересжатие пакета](../../docs/techcards/PKG-001.md) | 2.1 | утверждена 18.12.2026 |
| [PKG-003 — Удаление calcChain](../../docs/techcards/PKG-003.md) | 2.1 | утверждена 18.12.2026 |
| [META-001 — Миниатюра и настройки принтера](../../docs/techcards/META-001.md) | 2.1 | утверждена 18.12.2026 |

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
python3 -I Tools/fixtures/make_pkg_fixtures.py Tests/Fixtures          # PKG-001, PKG-003, META-001; только stdlib
python3 -I Tools/fixtures/check_pkg.py Tests/Fixtures                  # 43/43: план, запись с raw-копией, L1
python3 -I Tools/fixtures/make_f07_fixtures.py Tests/Fixtures/F-07      # F-07 (анонимизатор): 13 pos_* + 6 neg_*; только stdlib
python3 -I Tools/fixtures/check_f07.py Tests/Fixtures/F-07              # 19/19: самопроверка исходников — маркеры на местах
# результат анонимизации (по одному файлу на фикстуру, имена те же): ни одного маркера ни в одном байте, структура та же
# python3 -I Tools/fixtures/check_f07.py Tests/Fixtures/F-07 --results <папка>
# книги из Excel (excel_*) — список в Tests/Fixtures/F-07/excel_todo.md, пока не созданы
# эталон операций 0.2 на одной книге (результат — новый файл, исходник не меняется):
# python3 -I Tools/fixtures/pkg_reference.py <книга> --ops PKG-003,META-001,PKG-001 --out <результат>
```
