# Excel Optimizer analysis report

## File

- Name: pos\_wont\_open.xlsx
- Size: 2.6 KB
- SHA-256: f0823d90d8e83ae4b4d476206bdda94b91170eff2a97451063eedf946c2619c3
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 2, notes: 2
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### The workbook may not open

- Sheet Sheet1: formulas from Google Sheets that may keep Excel from opening the workbook: 6 (SORT or FILTER without the service prefix; LAMBDA or LET parameter named like an address: r, c, r1c1; reference inside {…}). First addresses: A1, A2, A3, A10, A11.
  - What it can lead to: Google Sheets writes these formulas in a way Excel does not accept. In our check Excel did not open workbooks with such formulas.
  - What to do: Open the spreadsheet in Google Sheets, replace these formulas with their values or with other formulas, and download it again.
  - Objects: /xl/worksheets/sheet1.xml

### Compatibility

- Sheet Sheet1: formulas with a newer Excel function spelled the way Excel does not: 4 (BYROW, LAMBDA, LET, MAP). The cells will show \#NAME?. First addresses: A4, A7, A8, A13.
  - What it can lead to: After a recalculation Excel shows an error instead of the result, and a rule or a validation with such a function does not work.
  - What to do: Enter a newer function in the cell again, and Excel will spell it correctly. Replace a function only Google Sheets has with another formula.
  - Objects: /xl/worksheets/sheet1.xml
- The workbook was downloaded from Google Sheets.
  - What it can lead to: Not every formula of Google Sheets works in Excel.
  - What to do: If no other compatibility problems are listed, there is nothing to do.

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 985 B | 38.5% | 645 B | 1.4 KB | 3 |
| Styles and theme | 623 B | 24.3% | 521 B | 1.7 KB | 1 |
| Sheets | 589 B | 23% | 465 B | 1.2 KB | 1 |
| Workbook | 342 B | 13.4% | 236 B | 396 B | 1 |
| ZIP records | 22 B | 0.9% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 589 B | 1.2 KB |
| /\[Content\_Types\].xml | Package structure | 383 B | 680 B |
| /xl/workbook.xml | Workbook | 342 B | 396 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 327 B | 424 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 589 B | 1.2 KB |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Sheet1 | worksheet | visible | — | 0 | 0 | 0 |

#### Defined names

Total: 0, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

No external links.

#### Styles

| Item | Count |
| --- | ---: |
| Number formats | 0 |
| Fonts | 3 |
| Fills | 3 |
| Borders | 2 |
| Cell style formats | 1 |
| Cell formats | 9 |
| Differential formats (dxf) | 0 |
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
| Held by a table only | 0 |
| Groups of styles with the same look | 0 |
| Styles over one in each group | 0 |
| Can be merged once the unused are gone | 0 |

#### Lists of the style table

| List | In all | Unused | Repeated |
| --- | ---: | ---: | ---: |
| Cell formats | 9 | 8 | 0 |
| Formats of cell styles | 1 | 0 | 0 |
| Fonts | 3 | 0 | 0 |
| Fills | 3 | 0 | 0 |
| Borders | 2 | 0 | 0 |
| Custom number formats | 0 | 0 | 0 |
| Formats of rules and tables | 0 | 0 | 0 |
| Custom table styles | 0 | — | — |
| Custom slicer styles | 0 | — | — |

#### Weight of the style table

In the file: 521 B; before compression: 1.7 KB; share of the file: 20.3%.

Before compression, by section:

| Item | Uncompressed |
| --- | ---: |
| Formats of cell styles | 92 B |
| Names of cell styles | 84 B |
| Cell formats | 795 B |
| Fonts | 173 B |
| Fills | 228 B |
| Borders | 185 B |
| Other | 147 B |

#### Notes

- `A-04.styleOverview` — Cell formats: 9; cell styles: 1; formats of rules and tables: 0.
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

No findings.

### A-07

Completed

No findings.

### A-08

Completed

#### Formulas and errors in cells

| Item | Cells | Sheets |
| --- | ---: | ---: |
| Cells with formulas | 13 |  |

No findings.

### GSHEET-001

Completed

#### Formulas from Google Sheets

| Item | Cells | Sheets |
| --- | ---: | ---: |
| SORT or FILTER without the service prefix | 2 | 1 |
| LAMBDA or LET parameter named like an address: r, c, r1c1 | 3 | 1 |
| reference inside {…} | 1 | 1 |
| newer function without the service prefix (\#NAME?) | 4 | 1 |

#### Functions Excel does not recognize

| Function | Cells |
| --- | ---: |
| LAMBDA | 5 |
| LET | 2 |
| BYROW | 1 |
| FILTER | 1 |
| MAP | 1 |
| SORT | 1 |

#### Warnings

- `GSHEET-001.mayNotOpen` — Sheet Sheet1: formulas from Google Sheets that may keep Excel from opening the workbook: 6 (SORT or FILTER without the service prefix; LAMBDA or LET parameter named like an address: r, c, r1c1; reference inside {…}). First addresses: A1, A2, A3, A10, A11.
  - Objects: /xl/worksheets/sheet1.xml
- `GSHEET-001.unknownFunctions` — Sheet Sheet1: formulas with a newer Excel function spelled the way Excel does not: 4 (BYROW, LAMBDA, LET, MAP). The cells will show \#NAME?. First addresses: A4, A7, A8, A13.
  - Objects: /xl/worksheets/sheet1.xml

#### Notes

- `GSHEET-001.origin` — The workbook was downloaded from Google Sheets.
