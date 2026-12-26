# SheetSlim analysis report

## File

- Name: pos\_name\_empty.xlsx
- Size: 4.5 KB
- SHA-256: 95cd566fd910ebeb9d2161d615b16bdf0f2f38a4ae04f8fc42e418d19e96c379
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 1, notes: 3
- Modules completed: 10, failed: 0, skipped: 0

## Problems

### The workbook may not open

- Warning: `A-09.emptyName` — Names that point to nothing: 1. For example: Value.
  - **What it can lead to**
    - Excel may say that the workbook is damaged and offer to repair it. Some content can be lost in the repair.
  - **What to do**
    - If nothing uses these names, try the removal of unused names (it needs your confirmation) and check the copy in Excel. Otherwise delete them in the program that made the workbook.
  - Objects: /xl/workbook.xml
  - Can be repaired: SheetSlim, “Repair the Workbook”

### Formulas

- `A-08.errorConstants` — Sheet Data: cells with an error and no formula: 1. First addresses: D3.
  - **Why it matters**
    - The cell holds the error itself: a formula was replaced with its result, or the cell is part of an array formula.
  - **What to do**
    - Enter the right value or a formula in these cells.
  - Objects: /xl/worksheets/sheet1.xml

### Names

- `A-06.unusedNames` — Defined names that nothing uses: 1 of 1.
  - **Why it matters**
    - Unused names clutter the name manager and may hold links to other workbooks.
  - **What to do**
    - Look through the list and remove what is not needed.
  - Can be fixed by: Removal of unused names

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Styles and theme | 1.3 KB | 28.5% | 1.1 KB | 3.5 KB | 2 |
| Package structure | 1.1 KB | 25.3% | 797 B | 2.5 KB | 3 |
| Properties and thumbnail | 801 B | 17.8% | 583 B | 1.1 KB | 2 |
| Sheets | 529 B | 11.8% | 405 B | 968 B | 1 |
| Workbook | 426 B | 9.5% | 320 B | 569 B | 1 |
| Shared strings | 302 B | 6.7% | 186 B | 319 B | 1 |
| ZIP records | 22 B | 0.5% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/theme/theme1.xml | Styles and theme | 660 B | 2.1 KB |
| /xl/styles.xml | Styles and theme | 620 B | 1.4 KB |
| /xl/worksheets/sheet1.xml | Sheets | 529 B | 968 B |
| /\[Content\_Types\].xml | Package structure | 446 B | 1.2 KB |
| /docProps/app.xml | Properties and thumbnail | 433 B | 655 B |
| /xl/workbook.xml | Workbook | 426 B | 569 B |
| /docProps/core.xml | Properties and thumbnail | 368 B | 482 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 360 B | 700 B |
| /\_rels/.rels | Package structure | 331 B | 587 B |
| /xl/sharedStrings.xml | Shared strings | 302 B | 319 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Data | 529 B | 968 B |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Data | worksheet | visible | A1:D4 | 0 | 0 | 0 |

#### Defined names

Total: 1, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

No external links.

#### Styles

| Item | Count |
| --- | ---: |
| Number formats | 1 |
| Fonts | 2 |
| Fills | 2 |
| Borders | 1 |
| Cell style formats | 1 |
| Cell formats | 4 |
| Differential formats (dxf) | 1 |
| Built-in cell styles | 1 |
| Custom cell styles | 0 |
| Custom table styles | 0 |

No findings.

### A-03

Completed

No images.

No findings.

### A-04

Completed

#### Cell styles

| Item | Count |
| --- | ---: |
| Styles in all | 1 |
| Built-in | 1 |
| Custom | 0 |
| Custom, used by no cell | 0 |
| Needed by tables only | 0 |
| Groups of styles with the same look | 0 |
| Extra copies in these groups | 0 |
| Can be merged once the unused are gone | 0 |

#### Lists of the style table

| List | In all | Unused | Repeated |
| --- | ---: | ---: | ---: |
| Cell formats | 4 | 3 | 0 |
| Formats of cell styles | 1 | 0 | 0 |
| Fonts | 2 | 0 | 0 |
| Fills | 2 | 0 | 0 |
| Borders | 1 | 0 | 0 |
| Custom number formats | 1 | 0 | 0 |
| Formats of rules and tables | 1 | 1 | 0 |
| Custom table styles | 0 | — | — |
| Custom slicer styles | 0 | — | — |

#### Weight of the style table

In the file: 518 B; before compression: 1.4 KB; share of the file: 11.5%.

Before compression, by section:

| Item | Uncompressed |
| --- | ---: |
| Formats of cell styles | 92 B |
| Names of cell styles | 84 B |
| Cell formats | 338 B |
| Formats of rules and tables | 135 B |
| Fonts | 237 B |
| Fills | 120 B |
| Borders | 87 B |
| Number formats | 75 B |
| Table styles | 100 B |
| Other | 147 B |

#### Notes

- `A-04.styleOverview` — Cell formats: 4; cell styles: 1; formats of rules and tables: 1.
  - Objects: /xl/styles.xml

### A-05

Completed

#### Past the data

No empty cells or formats set in advance past the data on the checked sheets.

#### Conditional formatting

No conditional formatting on the checked sheets.

No findings.

### A-06

Completed

#### Defined names

| Item | Count |
| --- | ---: |
| All names | 1 |
| Broken (reference to something deleted, \#REF!) | 0 |
| Point to other workbooks | 0 |
| Hidden | 0 |

#### Unused names

| Group | Count |
| --- | ---: |
| Broken | 0 |
| Point to other workbooks | 0 |
| Ordinary | 1 |
| Hidden | 0 |

#### List of unused names

| Name | Sheet | Group | Hidden |
| --- | --- | --- | --- |
| Value | — | Ordinary | no |

### A-07

Completed

No findings.

### A-08

Completed

#### Formulas and errors in cells

| Item | Cells | Sheets |
| --- | ---: | ---: |
| Cells with formulas | 0 |  |
| Error without a formula | 1 | 1 |

### A-09

Completed

There are reasons why Excel may not open the workbook. They are listed under “Problems”.

### GSHEET-001

Completed

No findings.
