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
| [RANGE-001 — Невидимое форматирование за данными](../../docs/techcards/RANGE-001.md) | 3.1 | на утверждении |
| [RANGE-002 — Стили строк и столбцов за данными](../../docs/techcards/RANGE-002.md) | 3.1 | на утверждении |
| [RANGE-003 — Дубли условного форматирования](../../docs/techcards/RANGE-003.md) | 3.1 | на утверждении |
| [NAME-001 — Неиспользуемые и битые имена](../../docs/techcards/NAME-001.md) | 4.1 | на утверждение |
| [LINK-001 — Неиспользуемые внешние связи](../../docs/techcards/LINK-001.md) | 4.1 | на утверждение |
| [A-09 — Почему Excel может не открыть книгу](../../docs/techcards/A-09.md) | 1.1 (релиз) | на утверждении |
| [REPAIR-001 — Починка книг, которые Excel не открывает](../../docs/techcards/REPAIR-001.md) | 1.2 (релиз) | утверждена |
| [A-04 — Анализ стилей](../../docs/techcards/A-04.md) | 5.1 | утверждена 23.12.2026 |
| [STYLE-003 — Неиспользуемые именованные стили](../../docs/techcards/STYLE-003.md) | 5.1 | утверждена 23.12.2026 |
| [O-06 — Чистка dxfs и слияние именованных стилей](../../docs/techcards/O-06.md) | 5.1 | утверждена 23.12.2026 |
| [GSHEET-002 — Адаптация книги из Google Таблиц](../../docs/techcards/GSHEET-002.md) | 1.3 (релиз) | рабочая |

Шаблон новой техкарты: [techcards/_template.md](../../docs/techcards/_template.md).

## Как пересобрать фикстуры

Команды запускаются из корня репозитория.

```sh
python3 Tools/fixtures/make_f01_fixtures.py Tests/Fixtures/F-01        # LibreOffice нужен для .xls и зашифрованных файлов
python3 Tools/fixtures/check_f01.py Tests/Fixtures/F-01                 # 40/40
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
# RANGE-001…003: генератор и проверка в одном файле, только stdlib; проверка — подкоманда `check` (без дефисов)
python3 -I Tools/fixtures/make_range001_fixtures.py Tests/Fixtures/RANGE-001
python3 -I Tools/fixtures/make_range001_fixtures.py check Tests/Fixtures/RANGE-001   # 31/31
python3 -I Tools/fixtures/make_range002_fixtures.py Tests/Fixtures/RANGE-002
python3 -I Tools/fixtures/make_range002_fixtures.py check Tests/Fixtures/RANGE-002   # 18/18 и подмена
python3 -I Tools/fixtures/make_range003_fixtures.py Tests/Fixtures/RANGE-003
python3 -I Tools/fixtures/make_range003_fixtures.py check Tests/Fixtures/RANGE-003   # 28/28 и 4 подмены
python3 -I Tools/fixtures/make_name001_fixtures.py Tests/Fixtures            # NAME-001 и LINK-001; только stdlib
python3 -I Tools/fixtures/make_name001_fixtures.py check Tests/Fixtures      # 43/43 и 9 подмен
# A-09: генератор и проверка в одном файле, только stdlib; проверка сверяет expected.json с Tools/a09_measure.py
python3 -I Tools/fixtures/make_a09_fixtures.py generate Tests/Fixtures/A-09
python3 -I Tools/fixtures/make_a09_fixtures.py check Tests/Fixtures/A-09             # 59/59 (58 своих и columns_overlap из RANGE-003)
python3 -I Tools/fixtures/make_a09_fixtures.py excel <новая папка>                  # копии и варианты по одному месту для проверки в Excel

# REPAIR-001: ожидания написаны вручную по карте, repair001_reference.py выводит то же из самой книги
python3 -I Tools/fixtures/make_repair001_fixtures.py generate Tests/Fixtures/REPAIR-001
python3 -I Tools/fixtures/make_repair001_fixtures.py check Tests/Fixtures/REPAIR-001   # 173 книги, 43 лишние правки
python3 -I Tools/fixtures/make_repair001_fixtures.py excel <новая папка>             # до и после, для проверки в Excel
# A-04, STYLE-003, O-06: один генератор и один эталон (style_reference.py), только stdlib; папки Tests/Fixtures/{A-04,STYLE-003,STYLE-002,O-06}
python3 -I Tools/fixtures/make_style_fixtures.py Tests/Fixtures
python3 -I Tools/fixtures/make_style_fixtures.py check Tests/Fixtures                 # 174/174: план, применение, L2-правила V-07 и подмены
python3 -I Tools/fixtures/make_style_speed_books.py <папка>                          # пары «до/после» для замеров скорости в Excel, вне репозитория
# GSHEET-002: книги «до» и «после» и отдельный эталон замен; второй командой – ответы эталона на формулы настоящих выгрузок,
# их сверяет тест realFormulasAgainstTheReference при XLOPT_GSHEET_PAIRS=<файл> (файл держать вне репозитория)
python3 -I Tools/fixtures/make_gsheet002_fixtures.py Tests/Fixtures/GSHEET-002
python3 -I Tools/fixtures/make_gsheet002_fixtures.py check Tests/Fixtures/GSHEET-002   # 52/52
python3 -I Tools/fixtures/make_gsheet002_reference.py <папка или книга> > <файл>
# эталоны: Tools/range001_measure.py, range002_measure.py, range003_measure.py, name001_measure.py (plan <книга>; только чтение)
# эталон операций 0.2 на одной книге (результат — новый файл, исходник не меняется):
# python3 -I Tools/fixtures/pkg_reference.py <книга> --ops PKG-003,META-001,PKG-001 --out <результат>
```
