# Excel Optimizer Help

[RU](ru.md) · **EN**

This help describes version 0.4. What has changed is in the [release notes of 0.4.0](../release-notes/0.4.0.md#english).

- [What the app does](#what-the-app-does)
- [Installation and first launch](#installation-and-first-launch)
- [Analyzing a workbook](#analyzing-a-workbook)
- [Optimization](#optimization)
- [Operations](#operations)
- [Special cases](#special-cases)
- [Checking the copy, and refusals](#checking-the-copy-and-refusals)
- [The xlopt command line](#the-xlopt-command-line)
- [Questions and problems](#questions-and-problems)

## What the app does

Excel Optimizer shows what takes up space in an Excel workbook and writes a smaller copy with the changes you choose. The
values, formulas and look of the sheets stay the same in the copy. If the check finds a difference, the copy is not saved.

What the app never does:

- it never changes the original file: it is opened only for reading, and the result is always a new file;
- it never sends data: the app has no network calls;
- it never runs macros or opens the addresses of external images and links;
- it never performs medium-risk operations without your confirmation.

What it cannot do:

- remove sheets, styles or images. The analysis shows them, but they stay in the copy;
- remove names and external links that the workbook uses;
- reduce the resolution or quality of images;
- promise that the workbook will open or calculate faster: we have not measured this;
- open the workbook in Excel. Open the copy yourself before you replace the original with it.

| Format | What is available |
| --- | --- |
| .xlsx, .xlsm, .xltx, .xltm | analysis and all operations |
| .xlsb | analysis without the content of sheets; recompression, calculation chain, thumbnail |
| .xlam (add-in) | analysis only |
| .xls (Excel 97–2003) | not supported: save the workbook as .xlsx in Excel |
| with a password to open | not supported: remove the password in Excel |

## Installation and first launch

You need a Mac with Apple silicon (M1 or newer) and macOS 15 or newer.

1. Download `ExcelOptimizer-<version>-macos-arm64.zip` from the
   [Releases](https://github.com/qhv7jb7n7v-design/excel-optimizer/releases) page and unpack it.
2. Move `ExcelOptimizer.app` to the Applications folder.
3. Open the app. macOS warns that it cannot check it. Click “Done”, **not** “Move to Trash”.
4. Open “System Settings → Privacy & Security”, find the message about Excel Optimizer and click “Open Anyway”. Confirm
   with your password or Touch ID and click “Open Anyway” once more.

The warning appears because the app does not have a paid Apple signature. You need to allow it only once. To make sure
that the archive was downloaded intact, compare it with `SHA256SUMS`: the
[README](../../README.md#checking-the-checksum) explains how.

## Analyzing a workbook

Drop a workbook on the window or click “Choose File…” (⌘O). The analysis writes nothing. Esc cancels it.

**Overview** — whether the file can be worked with. “Analysis only” means that a copy cannot be written; the reason is in
the findings.

**Weight Map** — what takes up space. An Excel file is an archive of parts: sheets, images, styles and so on.

- “Compressed” — how much the part takes in the file. This is the number that affects the size.
- “Uncompressed” — how much data it holds once unpacked. Sheets compress a lot, images hardly at all.
- “Share of file” — its contribution to the total size. Start with the largest shares.
- “Unused” — nothing refers to the part. The app does not remove such parts.

**Structure** — sheets, hidden ones too, tables, PivotTables, defined names, macros, external links, styles.

**Images** — sizes, exact duplicates and external images.

**Findings** — what deserves your attention:

| Level | What it means |
| --- | --- |
| Error | something in the file is broken or cannot be read |
| Warning | a possible problem or a cause of extra weight |
| Note | good to know, nothing needs to be done |

A finding does not mean that the app will fix it. It fixes only what is listed in the “Optimization” section.

To save a report, choose “File → Export Report”. **The report contains the file name, the names of sheets, tables and
PivotTables, and the SHA-256 of the workbook.** It has no cell values. Look it through before you send it to anyone.

## Optimization

1. Scroll to the “Optimization” section (⇧⌘O). Low-risk operations are already selected, medium-risk ones are not.
2. Select the operations you need. “Total of the selection” shows how large the file will be.
3. Click “Save an optimized copy…” (⌘S). If medium-risk operations are selected or the workbook is signed, the app asks
   you to confirm each consequence separately.
4. Choose a place. The app suggests the name “Book (optimized).xlsx”.
5. Open the copy in Excel and look at the main sheets. Only then decide what to do with the original.

The savings of single operations cannot simply be added up: a part of them is shared. Trust “Total of the selection”.

To save the optimization report, use the result screen or “File → Export Report → Optimization Report”. **It contains the
names of sheets and the SHA-256 of the workbook,** but no file name and no cell values.

## Operations

### Recompression of parts

`PKG-001`, low risk. The same data is compressed more tightly, the content of the parts does not change.

**When not to select it:** we know of no such case.

### Removal of the calculation chain (calcChain)

`PKG-003`, low risk. Removes an internal list with the order of calculation. Excel builds it again when it recalculates.
Formulas and values stay.

**When not to select it:** iterative calculation is on in the workbook and the result depends on the order of
recalculation. If such calculation is on, or this could not be determined, the risk is medium and the confirmation
`iterativeCalculation` is needed.

### Removal of the thumbnail

`META-001.thumbnail`, low risk. Removes the preview image stored in the file.

**When not to select it:** the preview of the workbook in Finder matters to you. We have not checked how exactly Finder
shows a workbook without a thumbnail.

### Removal of printer settings

`META-001.printerSettings`, medium risk, confirmation `printerSettingsReset`. Removes printer driver settings, for example
the tray and two-sided printing. Paper size, orientation, scale and margins stay.

**When not to select it:** the workbook is printed with special printer settings. If you do select it, check printing on
the copy.

### Removal of empty cells past the data

`RANGE-001`, low risk; medium in workbooks with macros. Removes empty cells below and to the right of the data that have a
format but show nothing on the sheet. They usually appear when a format was dragged over thousands of spare rows. Cells
with fills, borders, protection and visible alignment stay, and so do those that the height of a row depends on. In
workbooks with macros the confirmation `usedRangeChange` is needed.

**What you risk:** data entered there later may get the default format. A date will then show as a number, and a code will
lose its leading zeros.

**When not to select it:** data will still be entered into the prepared rows.

### Cleaning of sheets without data

`RANGE-001.noData`, medium risk, confirmation `blankSheetFormats`. Does the same on sheets that have neither values nor
formulas. By default such sheets are not changed. In workbooks with macros the confirmation `usedRangeChange` is needed as
well.

**When not to select it:** the workbook has blank forms or templates, see
[Blank forms and templates](#blank-forms-and-templates).

### Removal of formats of rows and columns past the data

`RANGE-002`, medium risk, confirmation `futureInputFormat`. Removes the format set for whole empty rows below the data;
for empty columns, only if the row heights do not depend on it. Column widths, row heights, fills and borders stay. The
format of a column that holds data does not change. In workbooks with macros the confirmation `usedRangeChange` is needed as
well. The operation tidies up and rarely saves space; the file may even grow a little.

**When not to select it:** columns have a format set in advance for future data, for example date or text.

### Merging of identical conditional formatting rules

`RANGE-003`, medium risk, confirmation `conditionalFormatMerge`. Identical rules, multiplied by copying rows, become one
rule with a common range. The file may not get smaller.

**When not to select it:** you are going to change identical rules in different places separately.

### Removal of unused defined names

`NAME-001`, medium risk, confirmation `definedNameRemoval`. Removes names that nothing in the workbook itself uses. They
are in four groups, and the checkbox is on a group:

| Group | What it is | Ticked at first |
| --- | --- | --- |
| Broken | the name refers to something deleted, its formula has `#REF!` | yes |
| Point to other workbooks | the name refers to another file | yes |
| Ordinary | the other visible names | no |
| Hidden | names hidden from the Name Manager | no |

Ordinary and hidden names also need the confirmation `plainNameRemoval`. The card itself is not selected until you turn
it on. “Show the list…” opens the names: the name, the sheet, the group and what it refers to. The list holds everything that can be
removed, unticked groups included, and can be saved to a file. Link addresses and URLs in it are replaced by hashes, but
other text of a name, such as a server name or an e-mail address, stays readable: check the list before you send it.

**What you risk:** references to these names from other workbooks, Word documents, queries and macros outside cannot be
checked. They will show an error. A name that a formula or a macro composes from pieces (INDIRECT, EVALUATE) is not found. The
same goes for an address in HYPERLINK composed from pieces: it is not recognized, and the name it leads to may be removed.

**When not to select:** the names were made for navigation, for another workbook or for an add-in.

### Removal of unused external links

`LINK-001`, medium risk, confirmation `externalLinkRemoval`. An external link is a reference to another workbook. Removes
the links that nothing refers to, with the saved data of that workbook.

A link that only an unused name holds goes together with that name. While the name is not selected, the card says how
many links can be removed together with the names. The figure on the card is what the links add to the saving of the
selected names.

**When not to select:** you need the saved data of the other workbook and the workbook itself is gone.

## Special cases

### Blank forms and templates

To the app, an empty form is a sheet that has no data, only formats. By default the app leaves it alone. If you select
“Cleaning of sheets without data”, the formats in the empty cells of the form are lost: dates, numbers, leading zeros. The
visible formatting stays, so you will notice the loss only when you enter data.

A form with headings or labels is already a sheet with data. Its empty cells below and to the right of the labels are
removed by `RANGE-001`, which is selected by default. **If such a form is still to be filled in, deselect that operation.**

### Workbooks with macros

Macros are copied unchanged. But a macro may look for the last row through `UsedRange` or `SpecialCells(xlLastCell)`, and
after the cleaning the used range may get smaller. That is why removing empty cells and formats in such workbooks needs
the confirmation `usedRangeChange`. After the optimization, run the main macros on the copy and compare the result.

If a macro refers to conditional formatting rules by number, check it after merging rules as well.

Names and external links are searched for in the text of the macros too. A name that a macro composes from pieces is not
found. If the text of the macros cannot be read, the only names removed are the broken ones and those that point to other
workbooks.

### Conditional formatting

- Rules are merged if they have the same condition and format and the result in a cell does not depend on the range the
  rule applies to.
- Identical rules may stay if another rule acts between them on the same cells.
- Of the rules for duplicate and unique values, top and bottom, above and below average, only exact copies on the same
  range are removed.
- Color scales, data bars and icon sets do not change.
- Rules of PivotTables, rules with random numbers and rules whose formula could not be read are not merged.
- If the rules of a sheet are too complex to compare, they stay as they are on that sheet.

After the merge, editing a merged rule changes its whole range at once.

### Signed workbooks

A digital signature is valid only for an unchanged file. In any optimized copy it becomes invalid, so the app asks for the
confirmation `signedPackage`. The signature of the original file is not affected. If you need a signature, sign the copy
again.

## Checking the copy, and refusals

The copy is first written to a temporary file and appears in the chosen folder only after the check:

- **File check:** the copy can be read, untouched parts match the original ones, the relationships between parts are
  intact, the original file has not changed.
- **Comparison of sheets:** if an operation changed cells, rows, columns or rules, the values, formulas and visible
  formatting are compared with the original ones.

The check does not replace opening the copy in Excel: the app does not run Excel itself. Before the release of 0.4 we opened
copies in Excel for Mac, but not in Excel for Windows.

| What you see | What it means and what to do |
| --- | --- |
| “The result check failed” or “Copy not saved: the check found a difference” | There is no copy, and the original file is intact. Most likely this is an error in the app. Go back to the plan, deselect the operations that change sheets, and [tell us](https://github.com/qhv7jb7n7v-design/excel-optimizer/issues) |
| “The copy cannot be saved” | The file is built in an unusual way and cannot be changed safely. The reason is in the findings |
| “The original file has changed” | It was saved after the analysis. Open it again |
| “It cannot be saved here” | The name belongs to the original file or to a file that has just appeared, or the extension is not that of the original file. Choose another name or place |
| “The copy could not be written” | The message gives the reason. If there is too little space or the disk does not allow a safe write, choose another place. |
| “A part of the workbook cannot be read” | Most likely the file is damaged. Open it in Excel, save a copy and try with that copy |
| “There is nothing to optimize here” | The selected operations do not make the file smaller. No copy is created |

## The xlopt command line

`xlopt` does the same as the app. The [README](../../README.md#the-xlopt-command-line) describes how to install it.

A report on a workbook:

```bash
xlopt analyze Book.xlsx --lang en
```

The plan and the exact size of the copy, nothing is written:

```bash
xlopt optimize Book.xlsx --dry-run --lang en
```

A copy with all low-risk operations:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx
```

Keep the empty cells past the data:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --skip RANGE-001
```

Add medium-risk operations:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm futureInputFormat,conditionalFormatMerge
```

A workbook with macros:

```bash
xlopt optimize Book.xlsm --out Book.small.xlsm --confirm futureInputFormat,usedRangeChange
```

Remove unused names (broken ones and those that point to other workbooks) and external links, and write the list of what
was removed to a file:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm definedNameRemoval,externalLinkRemoval --removed-list removed.txt
```

Clean the sheets without data too, if none of them is a blank form:

```bash
xlopt optimize Book.xlsx --out Book.small.xlsx --confirm blankSheetFormats
```

`--skip RANGE-001` leaves out the cleaning of sheets without data too. `--out` must have the extension of the original file.

Compare the original file and the copy:

```bash
xlopt validate Book.xlsx Book.small.xlsx --lang en
```

`validate` is meant for copies written by Excel Optimizer. If you save the copy again in Excel, the command may find many
differences: Excel renumbers styles and shared strings. It does not compare `.xlsb` workbooks. Its
report contains the names of both files and of the sheets that differ.

With `--removed-list <file>` the command also writes the list of removed names and links; an existing file is replaced
only with `--overwrite`.

Exit codes:

| Code | What it means |
| --- | --- |
| 0 | done; for `optimize`, also a dry run or “nothing to optimize” (there is no copy then); for `validate`, no differences |
| 2 | the file was rejected or could not be read; for `validate`, it cannot be compared or the comparison is incomplete |
| 3 | `analyze`: one of the analysis modules ended with an error |
| 4 | `optimize`: a copy of this workbook cannot be written. `anonymize`: the copy cannot be made |
| 5 | a confirmation is needed |
| 6 | `optimize`: the check failed, no copy was written; `validate`: the workbooks differ |
| 64 | wrong arguments |
| 70 | internal error |
| 73 | the copy or the report was not written: the file already exists, it is the original file, `--out` has a different extension from the original, or there was a disk error |
| 130 | interrupted |

In scripts, check not only for code 0 but also that the copy exists: if there is nothing to reduce, no file is created.

There is also the `xlopt anonymize` command: a copy of the workbook with made-up data. **It is experimental** and does not
guarantee that none of your data is left in the copy. See the [README](../../README.md#anonymizing-xlopt-anonymize).

## Questions and problems

**Why does Excel show a different Ctrl+End?**
Ctrl+End goes to the last cell that Excel considers used, including an empty one with a format. If such cells were removed,
Ctrl+End lands closer to the data. The data itself is still there. Checked in Excel for Mac.

**Why does Ctrl+End still go far past the data?**
Something is left there that the app did not remove: a cell with a fill, a row with a set height, a column with a format,
or an empty cell that the height of a row depends on. The reason is usually given in “What will not be done, and why”.

**Why is this operation not offered?**
Expand “Not offered” and “What will not be done, and why”. Common reasons:

- there is nothing to reduce: for example, the copy is already optimized;
- the empty cells belong to a table, a PivotTable, a merged range or data validation, or have a note or a hyperlink;
- the empty cells have visible fills or borders, or the height of rows depends on them;
- a formula reads cell formats through `CELL`, or the workbook has Excel 4.0 macros;
- the workbook holds too many ranges, rules or formulas;
- the sheet is not in UTF-8 or has unexpected markup: usually only that sheet is skipped;
- the calculation chain, the thumbnail or the printer settings are only called that in the file, but are another part;
- it is an `.xlsb` file: its sheets are neither checked nor changed;
- the name is used in the workbook, in a macro or a query, or it is a built-in name of Excel;
- a formula, a chart or a rule holds the external link, or a link that stays would get a new number in a place that is not
  edited;
- the sheet has no data: there is a separate operation for it;
- the file is available for analysis only.

**Why is an operation shown but not selected?**
Its risk is medium. Read the warning and select it if you accept the consequence.

**Why did the file hardly get smaller?**
Look at the weight map. If the space is taken by images or by the data itself, there is almost nothing to reduce in this
version.

**Why did the copy get larger?**
This happens if only the removal of formats or the merging of rules is confirmed: they tidy up rather than save space. The
plan says so before you save.

**The app says that the extension does not match the content.**
For example, a workbook with macros was renamed to `.xlsx`. Give it back the right extension (the finding names it) and
open the file again.

**The file is rejected as damaged.**
Open it in Excel, agree to the repair, save a copy and open that copy here.

**Excel offers to repair the optimized copy.**
Do not use the copy, and tell us. The original file has not changed.

**How do I report a problem?**
Write to [Issues](https://github.com/qhv7jb7n7v-design/excel-optimizer/issues): the versions of macOS and Excel Optimizer,
what you did and what you saw. The page is public: do not attach work files or reports with names that must not be shown.
