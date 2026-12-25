# SheetSlim analysis report

## File

- Name: pos\_exact\_duplicates.xlsx
- Size: 5.0 KB
- SHA-256: b94a0f08c8f7bcdabcdeedad46978c52934c8b5d799de6bc31a407748694d490
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 0, notes: 1
- Modules completed: 10, failed: 0, skipped: 0

## Problems

### File

- `A-03.exactDuplicates` — Copies of one image: 2; the extra ones take 196 B.
  - **Why it matters**
    - The same picture takes space several times.
  - **What to do**
    - Insert the picture again from one source.
  - Objects: /xl/media/image1.png; /xl/media/image2.png

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 2.4 KB | 48.5% | 1.5 KB | 3.7 KB | 7 |
| Drawings and charts | 1.0 KB | 20.1% | 755 B | 2.3 KB | 2 |
| Sheets | 642 B | 12.9% | 394 B | 656 B | 2 |
| Images and media | 392 B | 7.9% | 164 B | 186 B | 2 |
| Workbook | 307 B | 6.2% | 201 B | 330 B | 1 |
| Properties and thumbnail | 202 B | 4.1% | 82 B | 93 B | 1 |
| ZIP records | 22 B | 0.4% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/drawings/drawing2.xml | Drawings and charts | 509 B | 1.4 KB |
| /xl/drawings/drawing1.xml | Drawings and charts | 494 B | 859 B |
| /\[Content\_Types\].xml | Package structure | 473 B | 1.5 KB |
| /xl/drawings/\_rels/drawing2.xml.rels | Package structure | 336 B | 426 B |
| /xl/drawings/\_rels/drawing1.xml.rels | Package structure | 327 B | 291 B |
| /xl/worksheets/\_rels/sheet1.xml.rels | Package structure | 325 B | 298 B |
| /xl/worksheets/\_rels/sheet2.xml.rels | Package structure | 325 B | 298 B |
| /xl/worksheets/sheet1.xml | Sheets | 321 B | 328 B |
| /xl/worksheets/sheet2.xml | Sheets | 321 B | 328 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 317 B | 438 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet2 | 1.7 KB | 2.6 KB |
| Sheet1 | 1.5 KB | 1.8 KB |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Sheet1 | worksheet | visible | — | 0 | 0 | 0 |
| Sheet2 | worksheet | visible | — | 0 | 0 | 0 |

#### Defined names

Total: 0, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

No external links.

#### Styles

The file has no styles part.

No findings.

### A-03

Completed

Images: 3, weight: 594 B

#### Heaviest images

| Part | Format | Weight | Pixels | PPI |
| --- | --- | ---: | ---: | ---: |
| /docProps/thumbnail.png | PNG | 202 B | 64 × 64 | no data (size on the sheet is unknown) |
| /xl/media/image1.png | PNG | 196 B | 64 × 64 | 96 |
| /xl/media/image2.png | PNG | 196 B | 64 × 64 | 96 |

#### Exact duplicates

Extra copies in all groups take: 196 B

- Extra copies take 196 B: /xl/media/image1.png; /xl/media/image2.png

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
