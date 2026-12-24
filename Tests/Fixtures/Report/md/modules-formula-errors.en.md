# Excel Optimizer analysis report

## File

- Name: pos\_saved\_errors.xlsx
- Size: 2.4 KB
- SHA-256: a4f128558fdbae9897aadc6b8b3cb2b0ab604593fbbe75a39fe0e8c4acf6c138
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 2, notes: 3
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### Formulas

- Sheet Sheet1: formulas with a lost reference (\#REF!): 1. First addresses: A2.
  - What it can lead to: The cell, sheet or column the formula referred to was deleted. Even when no error is shown, the result may be wrong.
  - What to do: The old address is not in the file: enter the reference again, or take the formula from an older copy.
  - Objects: /xl/worksheets/sheet1.xml
- Cases: 2
  - Sheet Sheet1: cells whose formula gave an error when the workbook was last saved: 1 (\#DIV/0!). First addresses: A1.
  - Sheet Sheet1: cells whose formula gave an error when the workbook was last saved: 2 (\#REF!, \#NAME?). First addresses: A3, A4.
  - What it can lead to: The error came from another cell or from the calculation. It may be gone after the next calculation.
  - What to do: Correct the formulas with lost references first: some of these errors follow from them. \#N/A is often intended.
  - Objects: /xl/worksheets/sheet1.xml
- Sheet Sheet1: cells with an error and no formula: 1. First addresses: A5.
  - What it can lead to: The cell holds the error itself: a formula was replaced with its result, or the cell is part of an array formula.
  - What to do: Enter the right value or a formula in these cells.
  - Objects: /xl/worksheets/sheet1.xml

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 985 B | 41.6% | 645 B | 1.4 KB | 3 |
| Styles and theme | 623 B | 26.3% | 521 B | 1.7 KB | 1 |
| Sheets | 441 B | 18.6% | 317 B | 637 B | 1 |
| Workbook | 294 B | 12.4% | 188 B | 284 B | 1 |
| ZIP records | 22 B | 0.9% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 441 B | 637 B |
| /\[Content\_Types\].xml | Package structure | 383 B | 680 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 327 B | 424 B |
| /xl/workbook.xml | Workbook | 294 B | 284 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 441 B | 637 B |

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

In the file: 521 B; before compression: 1.7 KB; share of the file: 22%.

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
| Lost reference (\#REF! in the formula) | 1 | 1 |
| Error without a formula | 1 | 1 |

#### Errors in the values of formulas when last saved

| Error | The formula itself is broken | From other cells or the calculation |
| --- | ---: | ---: |
| \#REF! | 1 | 1 |
| \#NAME? | 0 | 1 |
| \#DIV/0! | 0 | 1 |

#### Warnings

- `A-08.brokenReferences` — Sheet Sheet1: formulas with a lost reference (\#REF!): 1. First addresses: A2.
  - Objects: /xl/worksheets/sheet1.xml
- `A-08.savedErrors` — Sheet Sheet1: cells whose formula gave an error when the workbook was last saved: 2 (\#REF!, \#NAME?). First addresses: A3, A4.
  - Objects: /xl/worksheets/sheet1.xml

#### Notes

- `A-08.errorConstants` — Sheet Sheet1: cells with an error and no formula: 1. First addresses: A5.
  - Objects: /xl/worksheets/sheet1.xml
- `A-08.savedErrors` — Sheet Sheet1: cells whose formula gave an error when the workbook was last saved: 1 (\#DIV/0!). First addresses: A1.
  - Objects: /xl/worksheets/sheet1.xml

### GSHEET-001

Completed

No findings.
