# Excel Optimizer analysis report

## File

- Name: pos\_xlsb\_structure.xlsb
- Size: 4.2 KB
- SHA-256: 65cdbbc95d7bd91cb46cca28d756c145fc4d37498e957ef3e27d746e7d3a0ca6
- Type: binary Excel workbook (.xlsb)
- Report by xlopt 0.0.0-test

## Verdict

**Analysis only: no optimized copy can be made.**

An optimized copy cannot be saved because:

- a part has no content type

## Summary

- Errors: 0, warnings: 7, notes: 4
- Modules completed: 7, failed: 0, skipped: 0

## Problems

### Links

- Links to other workbooks or sources: 1.
  - What it can lead to: The workbook depends on other files; without them values may become stale.
  - What to do: Check that every link is still needed.
  - Objects: /xl/externalLinks/externalLink1.bin

### Sheets

- Hidden sheets: 1.
  - What it can lead to: Hidden sheets may hold data you do not expect to pass on.
  - What to do: Check them before sending the file.
  - Objects: /xl/worksheets/sheet2.bin
- “Very hidden” sheets (not listed by Excel’s Unhide command): 1.
  - What it can lead to: Such sheets are not listed in Excel and may hold data you do not expect to pass on.
  - What to do: Check them in the VBA editor before sending the file.
  - Objects: /xl/worksheets/sheet3.bin

### File

- Cases: 7
  - The part /xl/comments1.bin has no content type.
  - The part /xl/externalLinks/externalLink1.bin has no content type.
  - The part /xl/pivotCache/pivotCacheDefinition1.bin has no content type.
  - The part /xl/pivotTables/pivotTable1.bin has no content type.
  - The part /xl/slicers/slicer1.bin has no content type.
  - The part /xl/styles.bin has no content type.
  - The part /xl/tables/table1.bin has no content type.
  - What it can lead to: Excel may repair the workbook when it opens it.
  - What to do: Open the workbook in Excel and save it again.
  - Objects: /xl/comments1.bin; /xl/externalLinks/externalLink1.bin; /xl/pivotCache/pivotCacheDefinition1.bin; /xl/pivotTables/pivotTable1.bin; /xl/slicers/slicer1.bin; /xl/styles.bin; /xl/tables/table1.bin

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 2.2 KB | 53% | 1.4 KB | 3.9 KB | 6 |
| PivotTables | 730 B | 17.3% | 192 B | 296 B | 4 |
| Sheets | 396 B | 9.4% | 24 B | 18 B | 3 |
| Workbook | 213 B | 5.1% | 107 B | 304 B | 1 |
| External links | 149 B | 3.5% | 5 B | 16 B | 1 |
| Macros (VBA) | 125 B | 3% | 15 B | 512 B | 1 |
| Tables | 121 B | 2.9% | 5 B | 16 B | 1 |
| Comments | 113 B | 2.7% | 5 B | 16 B | 1 |
| Styles and theme | 108 B | 2.6% | 6 B | 64 B | 1 |
| ZIP records | 22 B | 0.5% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/\_rels/workbook.bin.rels | Package structure | 421 B | 1.1 KB |
| /xl/worksheets/\_rels/sheet1.bin.rels | Package structure | 414 B | 836 B |
| /\[Content\_Types\].xml | Package structure | 399 B | 786 B |
| /xl/externalLinks/\_rels/externalLink1.bin.rels | Package structure | 378 B | 487 B |
| /xl/pivotTables/\_rels/pivotTable1.bin.rels | Package structure | 344 B | 326 B |
| /xl/timelines/timeline1.xml | PivotTables | 305 B | 248 B |
| /\_rels/.rels | Package structure | 276 B | 296 B |
| /xl/workbook.bin | Workbook | 213 B | 304 B |
| /xl/pivotCache/pivotCacheDefinition1.bin | PivotTables | 159 B | 16 B |
| /xl/externalLinks/externalLink1.bin | External links | 149 B | 16 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Данные | 1.7 KB | 1.5 KB |
| Скрытый | 132 B | 6 B |
| Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx | 132 B | 6 B |

Unaccounted bytes: 0 B

#### Warnings

- `A-01.noContentType` — The part /xl/comments1.bin has no content type.
  - Objects: /xl/comments1.bin
- `A-01.noContentType` — The part /xl/externalLinks/externalLink1.bin has no content type.
  - Objects: /xl/externalLinks/externalLink1.bin
- `A-01.noContentType` — The part /xl/pivotCache/pivotCacheDefinition1.bin has no content type.
  - Objects: /xl/pivotCache/pivotCacheDefinition1.bin
- `A-01.noContentType` — The part /xl/pivotTables/pivotTable1.bin has no content type.
  - Objects: /xl/pivotTables/pivotTable1.bin
- `A-01.noContentType` — The part /xl/slicers/slicer1.bin has no content type.
  - Objects: /xl/slicers/slicer1.bin
- `A-01.noContentType` — The part /xl/styles.bin has no content type.
  - Objects: /xl/styles.bin
- `A-01.noContentType` — The part /xl/tables/table1.bin has no content type.
  - Objects: /xl/tables/table1.bin

### A-02

Completed

Package level only (.xlsb): the contents of the sheets are not read.

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Данные | worksheet | visible | no data (binary .xlsb part) | 1 | 1 | 0 |
| Скрытый | worksheet | hidden | no data (binary .xlsb part) | 0 | 0 | 0 |
| Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx | worksheet | very hidden | no data (binary .xlsb part) | 0 | 0 | 0 |

#### Defined names

no data (binary .xlsb part)

#### Macros

- Macros: yes
- VBA project signed: no

#### External links

| Part | Kind | Address |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.bin | no data (binary .xlsb part) | ddb0643c379a1319 |

Addresses are replaced by hashes.

#### Styles

no data (binary .xlsb part)

#### Notes

- `A-02.externalLinksPresent` — Links to other workbooks or sources: 1.
  - Objects: /xl/externalLinks/externalLink1.bin
- `A-02.hiddenSheets` — Hidden sheets: 1.
  - Objects: /xl/worksheets/sheet2.bin
- `A-02.veryHiddenSheets` — “Very hidden” sheets (not listed by Excel’s Unhide command): 1.
  - Objects: /xl/worksheets/sheet3.bin

### A-03

Completed

No images.

No findings.

### A-04

Completed

No counts: in a binary workbook (.xlsb) only the weight of the styles is told.

#### Weight of the style table

In the file: 6 B; before compression: 64 B; share of the file: 0.1%.

No findings.

### A-05

Completed

#### Past the data

No sheet was checked.

#### Conditional formatting

No sheet was checked.

#### Not checked

- Данные: ranges: binary .xlsb sheet; rules: binary .xlsb sheet
- Скрытый: ranges: binary .xlsb sheet; rules: binary .xlsb sheet
- Very hidden xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx: ranges: binary .xlsb sheet; rules: binary .xlsb sheet

#### Notes

- `RANGE-001.binaryWorkbook` — Binary workbook (.xlsb): sheet ranges and conditional formatting are not checked.

### A-06

Completed

No findings.

### A-07

Completed

No findings.
