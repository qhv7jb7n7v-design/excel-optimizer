# Excel Optimizer analysis report

## File

- Name: pos\_places.xlsx
- Size: 4.1 KB
- SHA-256: c27961d834c49f67aa06a690f276ac6f4813cf67e461d16410bcf6930462a738
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 3, notes: 3
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### Formulas

- Cases: 3
  - Sheet1, data validation: formulas with a lost reference: 1.
  - Sheet1, chart: formulas with a lost reference: 1.
  - Sheet1, sparkline: formulas with a lost reference: 1.
  - What it can lead to: A chart, a data validation, a table or a control refers to something that is no longer there.
  - What to do: Open the sheet and set the source of the data again.
  - Objects: /xl/worksheets/sheet1.xml
- Sheet “Sheet1”: conditional formatting rules with \#REF! in a formula: 1. They probably never apply.
  - What it can lead to: The rule does not work as intended.
  - What to do: Check the rule in the conditional formatting manager.
  - Objects: /xl/worksheets/sheet1.xml

### Links

- Links to other workbooks or sources: 1.
  - What it can lead to: The workbook depends on other files; without them values may become stale.
  - What to do: Check that every link is still needed.
  - Objects: /xl/externalLinks/externalLink1.xml

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 1.7 KB | 42.9% | 1.1 KB | 2.5 KB | 5 |
| Sheets | 663 B | 16.3% | 539 B | 1.2 KB | 1 |
| Styles and theme | 623 B | 15.3% | 521 B | 1.7 KB | 1 |
| External links | 386 B | 9.5% | 242 B | 427 B | 1 |
| Workbook | 319 B | 7.9% | 213 B | 358 B | 1 |
| Drawings and charts | 305 B | 7.5% | 189 B | 295 B | 1 |
| ZIP records | 22 B | 0.5% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/worksheets/sheet1.xml | Sheets | 663 B | 1.2 KB |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /\[Content\_Types\].xml | Package structure | 421 B | 953 B |
| /xl/externalLinks/externalLink1.xml | External links | 386 B | 427 B |
| /xl/externalLinks/\_rels/externalLink1.xml.rels | Package structure | 373 B | 335 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 349 B | 579 B |
| /xl/worksheets/\_rels/sheet1.xml.rels | Package structure | 323 B | 292 B |
| /xl/workbook.xml | Workbook | 319 B | 358 B |
| /xl/charts/chart1.xml | Drawings and charts | 305 B | 295 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 1.3 KB | 1.8 KB |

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

| Part | Kind | Address |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.xml | workbook | 86367504f3966255 |

Addresses are replaced by hashes.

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

#### Notes

- `A-02.externalLinksPresent` — Links to other workbooks or sources: 1.
  - Objects: /xl/externalLinks/externalLink1.xml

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

In the file: 521 B; before compression: 1.7 KB; share of the file: 12.8%.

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
| Sheet1 | 1 | 0 | 1 |

#### Notes

- `RANGE-003.brokenReferences` — Sheet “Sheet1”: conditional formatting rules with \#REF! in a formula: 1. They probably never apply.
  - Objects: /xl/worksheets/sheet1.xml

### A-06

Completed

No findings.

### A-07

Completed

#### External links

| Number | Part | Address | Use | Compressed |
| --- | --- | --- | --- | ---: |
| 1 | /xl/externalLinks/externalLink1.xml | 86367504f3966255 | Used | 449 B |

Links nothing refers to: 0 (0 B).

No findings.

### A-08

Completed

#### Formulas and errors in cells

| Item | Cells | Sheets |
| --- | ---: | ---: |
| Cells with formulas | 1 |  |

#### Formulas outside the cells

| Place | Item | Count |
| --- | --- | ---: |
| conditional formatting | Lost reference (\#REF! in the formula) | 1 |
| data validation | Lost reference (\#REF! in the formula) | 1 |
| data validation | Reference to another workbook | 1 |
| chart | Lost reference (\#REF! in the formula) | 1 |
| sparkline | Lost reference (\#REF! in the formula) | 1 |

#### Warnings

- `A-08.brokenPlaces` — Sheet1, data validation: formulas with a lost reference: 1.
  - Objects: /xl/worksheets/sheet1.xml
- `A-08.brokenPlaces` — Sheet1, chart: formulas with a lost reference: 1.
  - Objects: /xl/worksheets/sheet1.xml
- `A-08.brokenPlaces` — Sheet1, sparkline: formulas with a lost reference: 1.
  - Objects: /xl/worksheets/sheet1.xml

### GSHEET-001

Completed

No findings.
