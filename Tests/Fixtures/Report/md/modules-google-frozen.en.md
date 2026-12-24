# Excel Optimizer analysis report

## File

- Name: pos\_frozen.xlsx
- Size: 2.5 KB
- SHA-256: e23a2db8c34d7374adbca17c80be7a2cdce42cb308b3f1fb11f0a94fcfccf93b
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 2, notes: 2
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### Compatibility

- Sheet Sheet1: errors that Google Sheets saved as text: 1. First addresses: A4.
  - What it can lead to: For Excel this is plain text: IFERROR and ISERROR do not notice it, and an error will appear somewhere else.
  - What to do: Check these cells in Google Sheets: often the source spreadsheet cannot be reached.
  - Objects: /xl/worksheets/sheet1.xml
- Sheet Sheet1: frozen formulas from Google Sheets: 2, other cells of their results: 1 (functions: FILTER, QUERY). Excel shows the values as they were when the file was downloaded and will not update them. First addresses: A1, A4.
  - What it can lead to: The cell looks ordinary and shows no error, but it stays the same when the data change.
  - What to do: Replace these formulas with Excel formulas, or update the data in Google Sheets and download the workbook again.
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
| Package structure | 985 B | 39.7% | 645 B | 1.4 KB | 3 |
| Styles and theme | 623 B | 25.1% | 521 B | 1.7 KB | 1 |
| Sheets | 512 B | 20.6% | 388 B | 732 B | 1 |
| Workbook | 342 B | 13.8% | 236 B | 396 B | 1 |
| ZIP records | 22 B | 0.9% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 512 B | 732 B |
| /\[Content\_Types\].xml | Package structure | 383 B | 680 B |
| /xl/workbook.xml | Workbook | 342 B | 396 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 327 B | 424 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 512 B | 732 B |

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

In the file: 521 B; before compression: 1.7 KB; share of the file: 21%.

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
| Cells with formulas | 4 |  |

No findings.

### GSHEET-001

Completed

#### Formulas from Google Sheets

| Item | Cells | Sheets |
| --- | ---: | ---: |
| frozen formula | 2 | 1 |
| other cells of the results of frozen formulas | 1 | 1 |
| errors saved as text | 1 | 1 |

#### Functions of the frozen formulas

| Function | Cells |
| --- | ---: |
| FILTER | 1 |
| QUERY | 1 |

#### Warnings

- `GSHEET-001.frozenErrors` — Sheet Sheet1: errors that Google Sheets saved as text: 1. First addresses: A4.
  - Objects: /xl/worksheets/sheet1.xml
- `GSHEET-001.frozenFormulas` — Sheet Sheet1: frozen formulas from Google Sheets: 2, other cells of their results: 1 (functions: FILTER, QUERY). Excel shows the values as they were when the file was downloaded and will not update them. First addresses: A1, A4.
  - Objects: /xl/worksheets/sheet1.xml

#### Notes

- `GSHEET-001.origin` — The workbook was downloaded from Google Sheets.
