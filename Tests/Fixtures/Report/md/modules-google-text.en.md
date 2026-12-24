# Excel Optimizer analysis report

## File

- Name: pos\_text\_format.xlsx
- Size: 2.6 KB
- SHA-256: 8b3d04ab1cbc47da139c77cc32dd5e9117d6120649350d01c3b2d202646ee9b8
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 0, notes: 3
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### Compatibility

- The workbook was downloaded from Google Sheets.
  - What it can lead to: Not every formula of Google Sheets works in Excel.
  - What to do: If no other compatibility problems are listed, there is nothing to do.
- Sheet Sheet1: TEXT formulas with a format code that Excel with Russian settings reads differently: 8 (another number without an error: 1, the code itself instead of a date: 3, \#VALUE!: 4). First addresses: A1, A2, A3, A4, A5.
  - What it can lead to: The result depends on the language of Excel. The case without an error is the most dangerous one: the number just looks different. Checked only in Excel with Russian settings.
  - What to do: If the workbook is opened in a Russian Excel, use the Russian codes: "ДД.ММ.ГГГГ", "0,00".
  - Objects: /xl/worksheets/sheet1.xml

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 985 B | 38% | 645 B | 1.4 KB | 3 |
| Styles and theme | 623 B | 24.1% | 521 B | 1.7 KB | 1 |
| Sheets | 617 B | 23.8% | 493 B | 1.4 KB | 1 |
| Workbook | 342 B | 13.2% | 236 B | 396 B | 1 |
| ZIP records | 22 B | 0.8% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 617 B | 1.4 KB |
| /\[Content\_Types\].xml | Package structure | 383 B | 680 B |
| /xl/workbook.xml | Workbook | 342 B | 396 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 327 B | 424 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 617 B | 1.4 KB |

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

In the file: 521 B; before compression: 1.7 KB; share of the file: 20.1%.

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
| Sheet1 | 1 | 0 | 0 |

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
| Cells with formulas | 15 |  |

No findings.

### GSHEET-001

Completed

#### Formulas from Google Sheets

| Item | Cells | Sheets |
| --- | ---: | ---: |
| TEXT: the code itself instead of a date (Russian Excel) | 3 | 1 |
| TEXT: \#VALUE! (Russian Excel) | 4 | 1 |
| TEXT: another number without an error (Russian Excel) | 1 | 1 |

#### Notes

- `GSHEET-001.origin` — The workbook was downloaded from Google Sheets.
- `GSHEET-001.textFormats` — Sheet Sheet1: TEXT formulas with a format code that Excel with Russian settings reads differently: 8 (another number without an error: 1, the code itself instead of a date: 3, \#VALUE!: 4). First addresses: A1, A2, A3, A4, A5.
  - Objects: /xl/worksheets/sheet1.xml
