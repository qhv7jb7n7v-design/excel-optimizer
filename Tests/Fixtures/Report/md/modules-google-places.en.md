# SheetSlim analysis report

## File

- Name: pos\_wont\_open\_places.xlsx
- Size: 3.2 KB
- SHA-256: f7e820a434259b662df5a27bc67453f4afbc9cad20d25b1f1bdc6cde3be3b767
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 4, notes: 2
- Modules completed: 10, failed: 0, skipped: 0

## Problems

### The workbook may not open

- Warning: `GSHEET-001.mayNotOpen` — Cases: 2
  - “Sheet1”, conditional formatting: formulas from Google Sheets that Excel does not accept: 1 (SORT or FILTER spelled the way Excel does not).
  - “Sheet1”, data validation: formulas from Google Sheets that Excel does not accept: 1 (SORT or FILTER spelled the way Excel does not).
  - **What it can lead to**
    - Google Sheets writes these formulas in a way Excel does not accept. In our check Excel did not open workbooks with such formulas.
  - **What to do**
    - Open the spreadsheet in Google Sheets, replace these formulas with their values or with other formulas, and download it again.
  - Objects: /xl/worksheets/sheet1.xml

### Compatibility

- Warning: `GSHEET-001.unknownFunctions` — Cases: 2
  - “Sheet1”, conditional formatting: formulas with a function Excel does not recognize: 1 (UNIQUE).
  - “Sheet1”, chart: formulas with a function Excel does not recognize: 1 (SORT).
  - **What it can lead to**
    - After a recalculation Excel shows an error instead of the result, and a rule or a validation with such a function does not work.
  - **What to do**
    - Enter a newer function in the cell again, and Excel will spell it correctly. Replace a function only Google Sheets has with another formula.
  - Objects: /xl/worksheets/sheet1.xml
- `GSHEET-001.origin` — The workbook was downloaded from Google Sheets.
  - **Why it matters**
    - Not every formula of Google Sheets works in Excel.
  - **What to do**
    - If no other compatibility problems are listed, there is nothing to do.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 1.3 KB | 41.8% | 839 B | 1.8 KB | 4 |
| Styles and theme | 623 B | 19.6% | 521 B | 1.7 KB | 1 |
| Sheets | 554 B | 17.5% | 430 B | 898 B | 1 |
| Workbook | 342 B | 10.8% | 236 B | 396 B | 1 |
| Drawings and charts | 307 B | 9.7% | 191 B | 294 B | 1 |
| ZIP records | 22 B | 0.7% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 554 B | 898 B |
| /\[Content\_Types\].xml | Package structure | 400 B | 804 B |
| /xl/workbook.xml | Workbook | 342 B | 396 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 327 B | 424 B |
| /xl/worksheets/\_rels/sheet1.xml.rels | Package structure | 323 B | 292 B |
| /xl/charts/chart1.xml | Drawings and charts | 307 B | 294 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 1.2 KB | 1.5 KB |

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
| Needed by tables only | 0 |
| Groups of styles with the same look | 0 |
| Extra copies in these groups | 0 |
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

In the file: 521 B; before compression: 1.7 KB; share of the file: 16.4%.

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

| Sheet | Rules | Repeated | With \#REF! |
| --- | ---: | ---: | ---: |
| Sheet1 | 3 | 0 | 0 |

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
| Cells with formulas | 1 |  |

No findings.

### A-09

Completed

Other checks found reasons why Excel may not open the workbook: they are listed under “Problems”. This check found no more.

No findings.

### GSHEET-001

Completed

#### Formulas from Google Sheets outside the cells

| Place | Item | Count |
| --- | --- | ---: |
| conditional formatting | SORT or FILTER spelled the way Excel does not | 1 |
| conditional formatting | newer function spelled the way Excel does not (\#NAME?) | 1 |
| data validation | SORT or FILTER spelled the way Excel does not | 1 |
| chart | SORT or FILTER spelled the way Excel does not | 1 |
