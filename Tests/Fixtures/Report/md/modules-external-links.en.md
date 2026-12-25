# SheetSlim analysis report

## File

- Name: pos\_external\_links.xlsx
- Size: 2.7 KB
- SHA-256: fd8e55049c5b5e66164c99514c712a5e71ac0e44ea878f0be334229614032ad2
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 0, notes: 1
- Modules completed: 10, failed: 0, skipped: 0

## Problems

### Links

- `A-02.externalLinksPresent` — Links to other workbooks or sources: 2.
  - **Why it matters**
    - The workbook depends on other files; without them values may become stale.
  - **What to do**
    - Check that every link is still needed.
  - Objects: /xl/externalLinks/externalLink1.xml; /xl/externalLinks/externalLink2.xml

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 1.4 KB | 51.3% | 875 B | 2.0 KB | 4 |
| External links | 642 B | 23.8% | 354 B | 529 B | 2 |
| Sheets | 326 B | 12.1% | 202 B | 306 B | 1 |
| Workbook | 321 B | 11.9% | 215 B | 384 B | 1 |
| ZIP records | 22 B | 0.8% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/externalLinks/\_rels/externalLink1.xml.rels | Package structure | 394 B | 510 B |
| /\[Content\_Types\].xml | Package structure | 370 B | 558 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 342 B | 605 B |
| /xl/externalLinks/externalLink2.xml | External links | 326 B | 273 B |
| /xl/worksheets/sheet1.xml | Sheets | 326 B | 306 B |
| /xl/workbook.xml | Workbook | 321 B | 384 B |
| /xl/externalLinks/externalLink1.xml | External links | 316 B | 256 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| S | 326 B | 306 B |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| S | worksheet | visible | A1 | 0 | 0 | 0 |

#### Defined names

Total: 0, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

| Part | Kind | Address |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.xml | workbook | ea4d0247146f8e00 |
| /xl/externalLinks/externalLink2.xml | DDE | — |

Addresses are replaced by hashes.

#### Styles

The file has no styles part.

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

#### External links

| Number | Part | Address | Use | Compressed |
| --- | --- | --- | --- | ---: |
| 1 | /xl/externalLinks/externalLink1.xml | ea4d0247146f8e00 | Used | 400 B |
| 2 | /xl/externalLinks/externalLink2.xml | — | Used | 182 B |

Links nothing refers to: 0 (0 B).

No findings.

### A-08

Completed

No findings.

### A-09

Completed

No known reason why Excel might not open the workbook was found.

No findings.

### GSHEET-001

Completed

No findings.
