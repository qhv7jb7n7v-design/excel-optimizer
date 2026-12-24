# Excel Optimizer analysis report

## File

- Name: pos\_sheet\_states.xlsx
- Size: 2.7 KB
- SHA-256: fd8a01e5fc814ca26db526542eb7cd7a4b5d3ebd6e31a6b67c67775a0dc263b6
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 0, notes: 2
- Modules completed: 7, failed: 0, skipped: 0

## Problems

### Sheets

- Hidden sheets: 1.
  - What it can lead to: Hidden sheets may hold data you do not expect to pass on.
  - What to do: Check them before sending the file.
  - Objects: /xl/worksheets/sheet3.xml
- “Very hidden” sheets (not listed by Excel’s Unhide command): 1.
  - What it can lead to: Such sheets are not listed in Excel and may hold data you do not expect to pass on.
  - What to do: Check them in the VBA editor before sending the file.
  - Objects: /xl/worksheets/sheet4.xml

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sheets | 1.3 KB | 48.6% | 795 B | 1.2 KB | 4 |
| Package structure | 990 B | 37.3% | 650 B | 2.0 KB | 3 |
| Workbook | 351 B | 13.2% | 245 B | 467 B | 1 |
| ZIP records | 22 B | 0.8% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /\[Content\_Types\].xml | Package structure | 385 B | 966 B |
| /xl/workbook.xml | Workbook | 351 B | 467 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 330 B | 720 B |
| /xl/worksheets/sheet1.xml | Sheets | 326 B | 306 B |
| /xl/worksheets/sheet3.xml | Sheets | 326 B | 306 B |
| /xl/worksheets/sheet4.xml | Sheets | 326 B | 306 B |
| /xl/worksheets/sheet2.xml | Sheets | 313 B | 285 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Beta | 326 B | 306 B |
| Alpha | 326 B | 306 B |
| Gamma | 326 B | 306 B |
| Delta | 313 B | 285 B |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Beta | worksheet | hidden | A1 | 0 | 0 | 0 |
| Alpha | worksheet | visible | A1 | 0 | 0 | 0 |
| Gamma | worksheet | very hidden | A1 | 0 | 0 | 0 |
| Delta | worksheet | visible | — | 0 | 0 | 0 |

#### Defined names

Total: 0, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

No external links.

#### Styles

The file has no styles part.

#### Notes

- `A-02.hiddenSheets` — Hidden sheets: 1.
  - Objects: /xl/worksheets/sheet3.xml
- `A-02.veryHiddenSheets` — “Very hidden” sheets (not listed by Excel’s Unhide command): 1.
  - Objects: /xl/worksheets/sheet4.xml

### A-03

Completed

No images.

No findings.

### A-04

Completed

No counts: the workbook has no style table.

No findings.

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
