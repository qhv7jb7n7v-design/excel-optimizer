# Excel Optimizer analysis report

## File

- Name: pos\_links.xlsx
- Size: 4.0 KB
- SHA-256: 2f6c4cc0f2420052622cead3ea4201f9950b06d20d678a31c0d16484b2082538
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Analysis only: no optimized copy can be made.**

An optimized copy cannot be saved because:

- a relationship points to a part that is not in the file

## Summary

- Errors: 0, warnings: 4, notes: 3
- Modules completed: 9, failed: 0, skipped: 0

## Problems

### The workbook may not open

- Sheet Sheet1: formulas with a link the workbook does not have: 2. The workbook may not open in Excel. First addresses: A2, A3.
  - What it can lead to: A formula refers to a link to another workbook that is not in the file. In our check Excel did not open such a workbook.
  - What to do: Take the workbook from a backup, or create it again in the program it came from.
  - Objects: /xl/worksheets/sheet1.xml

### Links

- The list of external links in the workbook does not match the links in the file.
  - What it can lead to: Excel may repair the workbook when it opens it.
  - What to do: Open the workbook in Excel and check its links.
- Links to other workbooks or sources: 2.
  - What it can lead to: The workbook depends on other files; without them values may become stale.
  - What to do: Check that every link is still needed.
  - Objects: /xl/externalLinks/externalLink1.xml; /xl/externalLinks/externalLink3.xml
- Sheet Sheet1: formulas that take data from other workbooks: 5. First addresses: A1, A2, A3, A4, A5.
  - What it can lead to: When the other workbooks are not in place, the formulas show the last saved value.
  - What to do: Check the links: Data, Edit Links.
  - Objects: /xl/worksheets/sheet1.xml

### Names

- Names and links are not removed: the list of external links is damaged.
  - What it can lead to: Unused names and links cannot be removed from this workbook.
  - What to do: Open the workbook in Excel and check its links.

### File

- A relationship from /xl/workbook.xml points to a part that is not in the file.
  - What it can lead to: Excel may repair the workbook when it opens it.
  - What to do: Open the workbook in Excel and save it again.
  - Objects: relationship rIdL2 of /xl/workbook.xml

## File findings

No findings.

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 1.8 KB | 44.5% | 1.1 KB | 2.8 KB | 5 |
| External links | 773 B | 19.2% | 485 B | 854 B | 2 |
| Styles and theme | 623 B | 15.4% | 521 B | 1.7 KB | 1 |
| Sheets | 454 B | 11.3% | 330 B | 699 B | 1 |
| Workbook | 365 B | 9% | 259 B | 503 B | 1 |
| ZIP records | 22 B | 0.5% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/worksheets/sheet1.xml | Sheets | 454 B | 699 B |
| /\[Content\_Types\].xml | Package structure | 408 B | 978 B |
| /xl/externalLinks/externalLink3.xml | External links | 387 B | 427 B |
| /xl/externalLinks/externalLink1.xml | External links | 386 B | 427 B |
| /xl/externalLinks/\_rels/externalLink3.xml.rels | Package structure | 374 B | 335 B |
| /xl/externalLinks/\_rels/externalLink1.xml.rels | Package structure | 373 B | 335 B |
| /xl/\_rels/workbook.xml.rels | Package structure | 367 B | 889 B |
| /xl/workbook.xml | Workbook | 365 B | 503 B |
| /\_rels/.rels | Package structure | 275 B | 296 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 454 B | 699 B |

Unaccounted bytes: 0 B

#### Warnings

- `A-01.brokenRelationship` — A relationship from /xl/workbook.xml points to a part that is not in the file.
  - Objects: relationship rIdL2 of /xl/workbook.xml

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Sheet1 | worksheet | visible | — | 0 | 0 | 0 |

#### Defined names

Total: 1, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

| Part | Kind | Address |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.xml | workbook | 86367504f3966255 |
| /xl/externalLinks/externalLink3.xml | workbook | ce1016939a51dc28 |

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

#### Warnings

- `A-02.externalReferenceMismatch` — The list of external links in the workbook does not match the links in the file.

#### Notes

- `A-02.externalLinksPresent` — Links to other workbooks or sources: 2.
  - Objects: /xl/externalLinks/externalLink1.xml; /xl/externalLinks/externalLink3.xml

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

In the file: 521 B; before compression: 1.7 KB; share of the file: 12.9%.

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

#### Defined names

| Item | Count |
| --- | ---: |
| All names | 1 |
| Broken (reference to something deleted, \#REF!) | 0 |
| Point to other workbooks | 1 |
| Hidden | 0 |

Nothing is offered for removal:

- The list of external links is damaged.

A copy of this workbook with these removals cannot be written (see the verdict above).

#### Warnings

- `A-06.linkListBroken` — Names and links are not removed: the list of external links is damaged.

### A-07

Completed

#### External links

| Number | Part | Address | Use | Compressed |
| --- | --- | --- | --- | ---: |
| — | /xl/externalLinks/externalLink1.xml | 86367504f3966255 | — | 449 B |
| — | /xl/externalLinks/externalLink3.xml | ce1016939a51dc28 | — | 451 B |

No findings.

### A-08

Completed

#### Formulas and errors in cells

| Item | Cells | Sheets |
| --- | ---: | ---: |
| Cells with formulas | 6 |  |
| Link the workbook does not have | 2 | 1 |
| Reference to another workbook | 3 | 1 |
| Reference to another workbook through a name | 1 | 1 |
| Reference to another workbook by its path | 1 | 1 |

#### Warnings

- `A-08.lostLinks` — Sheet Sheet1: formulas with a link the workbook does not have: 2. The workbook may not open in Excel. First addresses: A2, A3.
  - Objects: /xl/worksheets/sheet1.xml

#### Notes

- `A-08.externalFormulas` — Sheet Sheet1: formulas that take data from other workbooks: 5. First addresses: A1, A2, A3, A4, A5.
  - Objects: /xl/worksheets/sheet1.xml

### GSHEET-001

Completed

No findings.
