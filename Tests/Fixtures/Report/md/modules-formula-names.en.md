# SheetSlim analysis report

## File

- Name: pos\_lost\_in\_names.xlsx
- Size: 4.8 KB
- SHA-256: e5dfa161f2840c2caac78d73ec3bef103c5020e1396ea319660dd4a322b5864d
- Type: Excel workbook (.xlsx), Transitional OOXML
- Report by xlopt 0.0.0-test

## Verdict

**Supported: the file can be analyzed and optimized.**

## Summary

- Errors: 0, warnings: 4, notes: 5
- Modules completed: 10, failed: 0, skipped: 0

## Problems

### The workbook may not open

- Warning: `A-08.lostColumns` — Names with a lost table column: 1.
  - **What it can lead to**
    - A formula or a name refers to a deleted column of a table: Table\[\#REF!\]. In our check Excel did not open such a workbook.
  - **What to do**
    - If nothing uses these names, try the removal of unused names (it needs your confirmation) and check the copy in Excel. Otherwise take the workbook from a backup, or create it again in the program it came from.
  - Objects: /xl/workbook.xml
- Warning: `A-08.lostLinks` — Names with a link the workbook does not have: 2.
  - **What it can lead to**
    - A formula or a name refers to a link to another workbook that is not in the file. In our check Excel did not open such a workbook.
  - **What to do**
    - If nothing uses these names, try the removal of unused names (it needs your confirmation) and check the copy in Excel. Otherwise take the workbook from a backup, or create it again in the program it came from.
  - Objects: /xl/workbook.xml

### Formulas

- Warning: `A-02.definedNamesWithRefError` — Defined names with \#REF! in their formula: 3.
  - **What it can lead to**
    - Formulas that use such a name give an error.
  - **What to do**
    - Delete the name or point it to the right cells.
  - Can be fixed by: Removal of broken names
- Warning: `A-08.brokenNames` — Sheet Sheet1: formulas with a name that has lost its reference: 1. First addresses: A2.
  - **What it can lead to**
    - The name the formula uses points to deleted cells.
  - **What to do**
    - Correct the name in the name manager: Formulas, Name Manager.
  - Objects: /xl/worksheets/sheet1.xml

### Links

- `A-02.externalLinksPresent` — Links to other workbooks or sources: 3.
  - **Why it matters**
    - The workbook depends on other files; without them values may become stale.
  - **What to do**
    - Check that every link is still needed.
  - Objects: /xl/externalLinks/externalLink1.xml; /xl/externalLinks/externalLink2.xml; /xl/externalLinks/externalLink3.xml
- `A-07.heldByNames` — External links held only by unused names: 1.
  - **Why it matters**
    - The links stay while the unused names refer to them.
  - **What to do**
    - Remove the unused names first.
  - Can be fixed by: Removal of unused names
- `A-07.unusedLinks` — External links that nothing refers to: 2 of 3 (902 B).
  - **Why it matters**
    - Excel may ask to update links when the workbook opens; saved data of other workbooks stays in the file.
  - **What to do**
    - Remove the links that are not needed.
  - Can be fixed by: Removal of unused external links

### Names

- `A-06.unusedNames` — Defined names that nothing uses: 6 of 7.
  - **Why it matters**
    - Unused names clutter the name manager and may hold links to other workbooks.
  - **What to do**
    - Look through the list and remove what is not needed.
  - Can be fixed by: Removal of unused names

## Modules

### A-01

Completed

#### Weight by category

| Category | Weight | Share of file | Compressed | Uncompressed | Parts |
| --- | ---: | ---: | ---: | ---: | ---: |
| Package structure | 2.2 KB | 45.4% | 1.3 KB | 3.3 KB | 6 |
| External links | 1.2 KB | 24.2% | 728 B | 1.3 KB | 3 |
| Styles and theme | 623 B | 13% | 521 B | 1.7 KB | 1 |
| Workbook | 436 B | 9.1% | 330 B | 825 B | 1 |
| Sheets | 378 B | 7.9% | 254 B | 440 B | 1 |
| ZIP records | 22 B | 0.5% | 0 B | 0 B | 0 |

#### Heaviest parts

| Part | Category | Weight | Uncompressed |
| --- | --- | ---: | ---: |
| /xl/styles.xml | Styles and theme | 623 B | 1.7 KB |
| /xl/workbook.xml | Workbook | 436 B | 825 B |
| /\[Content\_Types\].xml | Package structure | 413 B | 1.1 KB |
| /xl/externalLinks/externalLink2.xml | External links | 387 B | 427 B |
| /xl/externalLinks/externalLink3.xml | External links | 387 B | 427 B |
| /xl/externalLinks/externalLink1.xml | External links | 386 B | 427 B |
| /xl/worksheets/sheet1.xml | Sheets | 378 B | 440 B |
| /xl/externalLinks/\_rels/externalLink2.xml.rels | Package structure | 374 B | 335 B |
| /xl/externalLinks/\_rels/externalLink3.xml.rels | Package structure | 374 B | 335 B |
| /xl/externalLinks/\_rels/externalLink1.xml.rels | Package structure | 373 B | 335 B |

#### Sheets by weight

| Sheet | Weight | Uncompressed |
| --- | ---: | ---: |
| Sheet1 | 378 B | 440 B |

Unaccounted bytes: 0 B

No findings.

### A-02

Completed

#### Sheets

| Sheet | Kind | Visibility | Range | Tables | PivotTables | Charts |
| --- | --- | --- | --- | ---: | ---: | ---: |
| Sheet1 | worksheet | visible | — | 0 | 0 | 0 |

#### Defined names

Total: 7, hidden: 0, local: 0

#### Macros

- Macros: no

#### External links

| Part | Kind | Address |
| --- | --- | --- |
| /xl/externalLinks/externalLink1.xml | workbook | 86367504f3966255 |
| /xl/externalLinks/externalLink2.xml | workbook | cb5fc79e08e08670 |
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

In the file: 521 B; before compression: 1.7 KB; share of the file: 10.9%.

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
| All names | 7 |
| Broken (reference to something deleted, \#REF!) | 3 |
| Point to other workbooks | 3 |
| Hidden | 0 |

#### Unused names

| Group | Count |
| --- | ---: |
| Broken | 2 |
| Point to other workbooks | 3 |
| Ordinary | 1 |
| Hidden | 0 |

#### Why names stay

| Reason | Count |
| --- | ---: |
| Used in the workbook | 1 |

#### List of unused names

| Name | Sheet | Group | Hidden |
| --- | --- | --- | --- |
| Far | — | Point to other workbooks | no |
| Both | — | Point to other workbooks | no |
| Good | — | Point to other workbooks | no |
| Own | — | Ordinary | no |
| Heading | — | Broken | no |
| Dead | — | Broken | no |

### A-07

Completed

#### External links

| Number | Part | Address | Use | Compressed |
| --- | --- | --- | --- | ---: |
| 1 | /xl/externalLinks/externalLink1.xml | 86367504f3966255 | Only by unused names | 449 B |
| 2 | /xl/externalLinks/externalLink2.xml | cb5fc79e08e08670 | Not used | 451 B |
| 3 | /xl/externalLinks/externalLink3.xml | ce1016939a51dc28 | Not used | 451 B |

Links nothing refers to: 2 (902 B).

Once the unused names are removed: 3 (1.4 KB).

Of them held only by unused names: 1.

### A-08

Completed

#### Formulas and errors in cells

| Item | Cells | Sheets |
| --- | ---: | ---: |
| Cells with formulas | 2 |  |
| Name with a lost reference | 1 | 1 |

#### Formulas outside the cells

| Place | Item | Count |
| --- | --- | ---: |
| name | Link the workbook does not have | 2 |
| name | Lost table column | 1 |

### A-09

Completed

Other checks found reasons why Excel may not open the workbook: they are listed under “Problems”. This check found no more.

No findings.

### GSHEET-001

Completed

No findings.
