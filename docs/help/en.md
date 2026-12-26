# SheetSlim Help

[RU](ru.md) · **EN**

This help describes version 1.3. What changed from version to version is in the [changelog](../../CHANGELOG.md).

- [What the app does](#what-the-app-does)
- [Installation and first launch](#installation-and-first-launch)
- [Simple view](#simple-view)
- [Analyzing a workbook](#analyzing-a-workbook)
- [Problems](#problems)
- [Repairing a workbook](#repairing-a-workbook)
- [Styles](#styles)
- [A workbook from Google Sheets](#a-workbook-from-google-sheets)
- [Optimization in the advanced view](#optimization-in-the-advanced-view)
- [Confirmations](#confirmations)
- [Operations](#operations)
- [Special cases](#special-cases)
- [Checking the copy, and refusals](#checking-the-copy-and-refusals)
- [What saved reports contain](#what-saved-reports-contain)
- [The xlopt command line](#the-xlopt-command-line)
- [Updates](#updates)
- [Questions and problems](#questions-and-problems)

## What the app does

SheetSlim shows what takes up space in an Excel workbook and writes a smaller copy with the changes you choose. The
values, formulas and look of the sheets stay the same in the copy. If the check finds a difference, the copy is not saved.

If Excel may not open the workbook and the cause can be fixed, the app repairs a copy. Then only what you ticked changes in
it, see [Repairing a workbook](#repairing-a-workbook). In the same way it adapts a workbook downloaded from Google
Sheets for Excel, see [A workbook from Google Sheets](#a-workbook-from-google-sheets).

What the app never does:

- it never changes the original file: it is opened only for reading, and the result is always a new file;
- it never sends data: it does not go online itself, and only on your command opens the releases page in the browser;
- it never runs macros or opens the addresses of external images and links;
- it never performs medium-risk operations without your confirmation;
- it never fixes anything in the workbook that you did not tick.

What it cannot do:

- remove sheets, images, table and slicer styles or the formats of rules. The analysis shows them, but they stay in the copy.
  Of the styles, only cell styles are removed, see [Styles](#styles);
- repair every workbook that Excel does not open. The app fixes the causes it knows and only names some of them, see
  [Repairing a workbook](#repairing-a-workbook). Errors such as `#REF!` in formulas are only shown too;
- remove names and external links that the workbook uses;
- reduce the resolution or quality of images;
- promise that the workbook will open or calculate faster: we have not measured this. The one thing measured: the more
  unneeded cell styles there are, the longer Excel takes to save the workbook;
- check the copy in Excel for you. The “Open in Excel” button on the result screen only opens it; look at the copy before you
  replace the original with it. Excel opens a template as a new workbook.

| Format | What is available |
| --- | --- |
| .xlsx, .xlsm, .xltx, .xltm | analysis, all operations, repair and adaptation. Strict files: no repair or adaptation |
| .xlsb | analysis without the content of sheets; recompression, calculation chain, thumbnail |
| .xlam (add-in) | analysis only |
| .xls (Excel 97–2003) | not supported: save the workbook as .xlsx in Excel |
| with a password to open | not supported: remove the password in Excel |

## Installation and first launch

You need a Mac with Apple silicon (M1 or newer) and macOS 15 or newer.

1. Download `SheetSlim-<version>-macos-arm64.zip` from the
   [Releases](https://github.com/qhv7jb7n7v-design/sheetslim/releases) page and unpack it.
2. Move `SheetSlim.app` to the Applications folder.
3. Open the app. macOS warns that it cannot check it. Click “Done”, **not** “Move to Trash”.
4. Open “System Settings → Privacy & Security”, find the message about SheetSlim and click “Open Anyway”. Confirm
   with your password or Touch ID and click “Open Anyway” once more.

The warning appears because the app does not have a paid Apple signature. You need to allow it only once. To make sure
that the archive was downloaded intact, compare it with `SHA256SUMS`: the
[README](../../README.md#checking-the-checksum) explains how.

If the app does not open:

- **There is no “Open Anyway” button.** macOS shows it for about an hour after you try to open the app. Open the app
  once more, click “Done” and go back to “Privacy & Security”.
- **There is still no button, and it is a work Mac.** An administrator may have closed these settings. Ask them.
- **macOS says that the app is damaged.** Do not work around this message. Delete the file, download the archive again
  from the Releases page and compare the checksum.

## Simple view

At the first launch the app opens in the simple view. It leads you through steps: **Workbook → Findings → Permissions →
Copy**. If there is nothing to ask about, there is no “Permissions” step. If Excel may not open the workbook, the step
“Repair” takes the place of “Findings”, see [Repairing a workbook](#repairing-a-workbook). The main button is at the
bottom right, and Enter presses it. Esc goes “Back”, and during the analysis and the writing it cancels. A line at the
bottom of the screen says that the original file is not changed.

### Four steps

1. **Workbook.** Drag a workbook onto the window or click “Choose File…”. The app looks at what takes up space. This usually
   takes a few seconds. “Cancel” returns to this step.
2. **Findings.** How much the workbook weighs now and how much the copy will weigh, what the app removes and what stays
   the same. The details are under “What exactly we remove” and “What is wrong with the workbook”. While it says “≈ …,
   refining…”, the size is still being calculated; you can click “Next” already. If something could not be worked out, a
   yellow line says what: the app does not offer it.
3. **Permissions.** Questions about what may be removed only with your consent. No checkbox is ticked in advance, and you
   may tick nothing; in a signed workbook the line under the heading says: “The first line is required, the rest is up to
   you.” If there is nothing to save without a tick, the app says: “There is nothing to save yet: tick what
   else to remove.” If there is no point in ticking anything: “There is nothing to save: this does not make the workbook
   smaller.” The button “Save the Copy…” opens the window where you choose the place. If there is no such step,
   the button on “Findings” has this name.
4. **Copy.** The app suggests the name “Book (optimized).xlsx” and the folder of the original file, then writes the copy
   and compares it with the original workbook. “Cancel” stops the writing and returns to the previous step. Open the
   finished copy with “Open in Excel” or find it with “Show in Finder”. “Another workbook” starts again. The app did not
   open the copy in Excel: look at the main sheets before you replace the original with it.

### What the app does by itself

It carries out the low-risk [operations](#operations) without asking: those that are selected in advance in the advanced
view. Removing empty cells past the data is one of them (in workbooks with macros the app asks about it). **If the
workbook has a blank form that is still to be filled in**, deselect this operation in the advanced view, see [Blank
forms and templates](#blank-forms-and-templates).

### What it asks about

A checkbox with the consequence in the same line is your consent: there is no second confirmation window. The consent is
not remembered, the question is asked again next time. There are four questions at most. The app asks a question if the
gain is 100 KB or more, or 1% of the file or more (but not less than 10 KB). A question that helps to open the workbook,
or removes 1,000 unneeded styles or more, is asked even for a smaller gain.

| Question | When to leave it off |
| --- | --- |
| “Reset the format of empty rows and columns past the data.” The sheet will look the same | If you will add data below or to the right: you will have to set the format there again, and 00123 may turn into 123 |
| “Remove unused names” (and links to other workbooks). These are cell names that the workbook itself does not use | If another workbook, a Word document or a query refers to them: it will show an error |
| “Merge identical conditional formatting rules.” Cells will look the same | If you plan to change colors in separate areas: they will share one rule |
| “Reset printer settings on sheets”. Paper, orientation and margins stay | If you print from a special tray or on both sides: you will have to set that again. We have not tested printing |
| “Clean sheets and styles.” (in workbooks with macros). Unneeded empty cells are removed: a macro that looks for the last row, or reads the format of empty cells, may work differently. Styles that the workbook does not use are removed: a macro that refers to one of them by name will stop with an error | If you cannot check the macros on the copy |

A question may carry extra sentences: about macros, Power Query queries, ActiveX buttons and fields, formulas, or that the
macros could not be read. Read them before you tick. If you chose only a part of what the question is about in the
advanced view, it speaks only of what you chose. A checkbox is turned off if the exact calculation showed that it does not
make the workbook smaller.

Everything else is not turned into a question. A signed workbook also needs your consent to lose the signature, see
[Signed workbooks](#signed-workbooks).

### What it does not do

In the simple view the app does not offer to clean sheets without data, to remove ordinary and hidden names, to merge
identical styles, or to remove the calculation chain in a workbook with iterative calculation. You can do this in the
advanced view. If there is something to gain there, the “Permissions” step says under “Details”: “Up to … more can be
removed in the advanced view.”

### Simple and advanced view

The advanced view is the sections of the report in the sidebar and the list of operations with cards. The switch “Simple |
Advanced” is in the window toolbar. The same two items are in the “View” menu: ⌘1 for simple, ⌘2 for advanced. The app
remembers which view you chose.

- The selection of operations is shared: switching does not change it. When you return to the simple view, you are on the
  same step; if the “Permissions” step is no longer needed, on “Findings”.
- What you ticked in the advanced view and the simple view does not ask about is shown on the “Permissions” step under
  “Chosen by you in the advanced view”. You can untick it there.
- Consents given in the simple view are not carried over to the advanced view: there the
  [confirmation window](#confirmations) opens before saving.

## Analyzing a workbook

This section and the following ones about the report and the operations describe the advanced view (⌘2).

Drop a workbook on the window or click “Choose File…” (⌘O). The analysis writes nothing. Esc cancels it.
The sections of the report are listed in the sidebar.

**Overview** — whether the file can be worked with and roughly how much smaller it can be. The button “Optimize the
Workbook…” leads to the operations. There is no line about the gain if it is below 1%, and no button if there is nothing
to offer. “This workbook can only be inspected” means that a copy cannot be written; the reason is given there too. If
Excel may not open the workbook, a warning with the button “Show Problems” says so.

**Optimization** — the operations that can be carried out, see
[Optimization in the advanced view](#optimization-in-the-advanced-view).

**Weight Map** — what takes up space. An Excel file is an archive of parts: sheets, images, styles and so on.

- “Weight” — how much the part takes in the file, with the service records of the archive. This is the number that
  affects the size.
- “Compressed” — the same without the service records.
- “Uncompressed” — how much data it holds once unpacked. Sheets compress a lot, images hardly at all.
- “Share of file” — the contribution of a category to the total size. Start with the largest shares.
- “Unused” — nothing refers to the part. The app does not remove such parts.

**Structure** — sheets, hidden ones too, tables, PivotTables, charts, defined names, macros, external links, styles.

**Images** — sizes, exact duplicates and external images.

**Styles** — how many formats and styles the workbook has, how many are unused, how much space the style table takes.

**Problems** — what deserves your attention, see [Problems](#problems).

To save a report, choose “File → Export Report”, as Markdown (to read) or as JSON (for programs). It contains the names
of the file and the sheets: before you send it to anyone, see [what saved reports contain](#what-saved-reports-contain).

## Problems

The section gathers what deserves attention, by topic: “The workbook may not open”, formulas, compatibility, links,
names, styles, formatting, sheets, file. Cases of one kind are one line. Under the name of a problem there usually are:

- errors and warnings have “What it can lead to”, notes have “Why it matters”;
- “What to do”;
- “Can be fixed by”, if one of the operations does that. Without this line the optimization does not fix it. The causes that
  may keep Excel from opening the workbook are fixed by the [repair](#repairing-a-workbook), and Google formulas by the
  [adaptation](#a-workbook-from-google-sheets); their buttons are under them;
- “Details”: the code, the module and the addresses.

Levels: **error** — something in the file is broken or cannot be read; **warning** — a possible problem or a cause of extra
weight; **note** — good to know. Everything else the analysis noticed is folded into “Notes” below the section.

### “The workbook may not open in Excel”

It means that the workbook has something because of which Excel usually does not open a file or offers to repair it. The
app knows several dozen such reasons. For example: a sheet name or a text in a cell is too long, two merged areas
overlap, a filter or a frozen area is written wrongly, a sheet is missing from the file. Besides these there are
references to links and table columns that the workbook does not have, and Google Sheets formulas that Excel does not
accept. This is a warning, not a verdict: first try to open the original workbook.

- **It opens** — it does not need a repair. But to make such a workbook smaller in the app you still have to repair or
  adapt it first.
- **It does not open** — click “Repair the Workbook” or “Adapt for Excel”, see
  [Repairing a workbook](#repairing-a-workbook) and [A workbook from Google Sheets](#a-workbook-from-google-sheets).
  If it cannot be corrected, do what is written under the cause: for example, correct the named place in the program
  that made the workbook, take a backup copy, or correct the formulas in the Google spreadsheet and download it again.

The command `xlopt optimize` does not repair the workbook: it warns you before it writes, and the copy behaves like the
original workbook. Names are the exception: if the cause is in a name that nothing uses, the
[removal of unused names](#removal-of-unused-defined-names) may clear it. Check such a copy in Excel.

The app does not know every cause: no warning does not mean that the workbook is sure to open. `.xlsb` workbooks are
checked only in part.

### Errors in formulas

The app only shows formulas with errors: references to deleted cells, names that have lost their reference, references to
links the workbook does not have, errors saved in cells. Formulas of `.xlsb` workbooks are not checked.

## Repairing a workbook

If the app has found something in a workbook that may keep Excel from opening it, it offers to repair a copy. The original
file is not changed. The repair works for .xlsx, .xlsm, .xltx and .xltm; the app does not repair .xlsb workbooks and files
in the strict Open XML format (Strict).

### How to repair

1. **Workbook.** Open the file. If there is a cause, the next screen is called “Excel may not open this workbook” and lists
   what is in the way. In the advanced view, click “Repair the Workbook” in the “Problems” or “Optimization” section.
   If the workbook cannot be repaired, the button there is “Show the Reason”.
2. **Repair.** Under the heading “What we will fix” there are checkboxes. One is for all the fixes that do not change the
   data, formulas or look of the sheets, and there is one for each kind of noticeable change. The text under a checkbox says
   what will change and when to leave it off, and “Show the changes” opens a list: the place, before, after, what is lost.
   Nothing is ticked in advance.
3. Tick every line and click “Repair the Workbook”. **Every line has to be ticked:** one cause left may keep Excel from
   opening the workbook. Until then the button is not available. If you do not agree with a fix, correct that place in the
   program that made the workbook and open the file here again.
4. **Permissions.** The repaired workbook can be made smaller at once: the app asks what else to remove, as in the
   [simple view](#simple-view). You do not have to tick anything. If there is nothing to ask, you see “Now save the copy”
   instead of this step.
5. **Copy.** Click “Save the Copy…”. You get one file, both repaired and made smaller. The app suggests the name
   “Book (fixed).xlsx”, the same in the Russian and the English interface.

**Until you click “Save the Copy…”, there is no copy.** The app keeps the fixes in a temporary file and removes it after
saving, when you quit and when you open another workbook. “Cancel” stops the repair, and your ticks stay.

### What the app repairs

The table lists the names of the checkboxes. On the screen you see only those that your workbook needs.

| Checkbox | What changes | When to leave it off |
| --- | --- | --- |
| “Fix errors in how the file was written” | Data, formulas and the look of the sheets stay the same | There is no reason to leave it off |
| “Fix places where something is already gone” | Places that point to drawings, colors, texts or sheets that are not in the file. The app cannot bring back what is gone | You have an earlier copy with everything in place |
| “Fix an extra quote in a number format” | Only the format is corrected, the numbers stay the same | You cannot check on the copy how these numbers look |
| “Put a lost sheet back in place” | A sheet that is in the file, but that the workbook does not refer to, appears again | The sheet was deleted on purpose |
| “Fix drop-down lists” | The lists hold the same values. The function `INDIRECT` takes the place of a direct reference to a table: Excel does not follow the name inside it | You plan to rename the table: the list would stop working |
| “Cut headers and footers to 255 characters” | The end of the text will not be printed | You need the whole header or footer |
| “Replace a wrong font name” | The text may become a little wider or narrower | The print layout matters |
| “Calculate again the cells that hold something other than a number” | Excel calculates the whole workbook when it opens: today’s date and random numbers will be updated | You need the numbers calculated earlier |
| “Replace a wrong font size” | The main font size of the workbook is used | You know the right size |
| “Write the error #NUM! in place of values that are not numbers” | Formulas that use these cells will show an error too | You know the right numbers |
| “Use the standard colors and fonts” | Some cells may look different: the workbook’s own set is no longer in the file | You have an earlier copy of the workbook |
| “Shorten sheet names to 31 characters” | You can enter a name of your own. The app corrects the references to the sheet inside the workbook, but not in macros, queries and formulas that build the name from text | Another workbook refers to the sheet |
| “Give the names to each sheet separately” | On each sheet a name points to that sheet’s own cells | A name should point to one common sheet |
| “Shorten text that is too long for a cell” | The cell keeps the start, 32,767 characters. The full text stays in the original workbook | The workbook itself needs all of the text |
| “Replace the rounding function” | A similar function that Excel understands is used; the result may change | The number and the rounding step may have different signs |
| “Keep the numbers instead of formulas with a wrong address” | The cell keeps its last value, but it will not be calculated again | You know the right address |
| “Fill in empty table headings” | The headings get the names of the table columns | A heading should be different |
| “Replace the text in table headings” | The name of the table column replaces the text in the cell | The text in the cell is right |
| “Use the ordinary font where none is described” | Some cells may look different | You have an earlier copy with the right fonts |

In a signed workbook one more required line comes first: the signature of the copy will no longer be valid, see
[Signed workbooks](#signed-workbooks).

### What the app only names

If even one cause cannot be fixed, there is no repair: Excel might not open such a copy either. The screen is called “We
cannot repair this workbook” and shows where the cause is and what you can do yourself. This happens if:

- cells use formatting that is not in the file;
- the file still has a list of formulas that are no longer on the sheets;
- the name of a table looks like a cell address, T1 for example;
- one formula is written for many cells at once and names a sheet;
- a formula lacks a value that it needs, for example ROUND(A1) instead of ROUND(A1,0);
- a formula holds an address that makes no sense, and there is no last value to keep;
- a sheet name is longer than 31 characters, and not every reference to it can be corrected;
- two sheets have the same name;
- the workbook has a Google formula that nothing can replace, see
  [If the workbook cannot be adapted](#if-the-workbook-cannot-be-adapted);
- a part of the file cannot be read;
- there is more than one way to correct it, and the app does not know the right one;
- more than 500,000 places need a fix.

Correct these places in the program that made the workbook and open the file here again: SheetSlim will repair the rest, if
anything is left.

### What the app does not promise

- **That Excel will open the copy.** The app does not open the copy in Excel. It checks something else: the copy has no
  cause left that the app knows of, and apart from the fixes the values, formulas and look of the sheets are as in the
  original workbook. If this is not so, the copy is not saved. But Excel has more reasons to refuse a file than the app
  knows.
- **That what is gone will come back.** Drawings, texts and colors that are not in the file cannot be taken from anywhere.
- **That a fix will guess what you meant.** Look at the places from the list of changes in the copy.

If the copy does not open, there is a cause that the app does not know of. Let Excel repair the copy and compare the
result with the original workbook.

### The list of changes

It is the same for a repair and an adaptation. After saving, “What was changed” lists every fix: the place, before,
after, what is lost. The button “Save the Whole List…” writes it to a CSV file. If the list is long or holds the
shortened text of a cell, you can save it before the repair too. You do not have to: the copy does not depend on the
list.

**The file will hold sheet names, formulas and texts from the workbook**, including the full text of the long cells. Look
through it before you send it.

### If the repair did not work

The original file is intact, there is no copy, and your ticks are still there. The screen gives the reason:

- **After the repair one more cause was found**, or the corrected workbook could not be checked to the end. The app does not
  save such a copy.
- **Something that is not on the list would have changed.** This is a bug in SheetSlim, not in your workbook: [tell
  us](https://github.com/qhv7jb7n7v-design/sheetslim/issues), but do not attach the workbook or the list of changes.
- **There is not enough disk space.** The screen says how much is needed and how much is free.

## Styles

A workbook may collect thousands of cell styles that nothing uses: they come with sheets copied from other files. They do
not change how cells look, but they clutter the “Cell Styles” gallery, and the more there are, the longer Excel takes to
save the workbook. The file gets only a little smaller after the cleaning.

There are two operations: [removal of unused cell styles](#removal-of-unused-cell-styles) and
[merging of identical ones](#merging-of-identical-cell-styles). The other parts of the style table (fonts, fills, formats of
rules and tables) are only counted and shown.

## A workbook from Google Sheets

Google Sheets can save an Excel workbook, but it writes some formulas in another way than Excel reads them. Because of
this Excel may not open the workbook, or its cells may show `#NAME?` or a number that is no longer updated. The app
can adapt the workbook: write a copy where such formulas are changed. The original file is not changed.

### How to adapt

1. **Workbook.** In Google Sheets choose “File → Download → Microsoft Excel (.xlsx)” and open the file in SheetSlim. It is
   better to take the file straight from Google: if it was already saved in Excel, the app can change only frozen
   formulas.
2. **The start.** Click “Adapt for Excel”. The button is on the screen “Excel may not open this workbook” or on the
   “Findings” step, and in the advanced view in “Problems”. If there is no button, there is nothing to
   change, or the app cannot do it.
3. **Changes.** Under the heading “What we will change” there are checkboxes, one for each kind of change. “Show the
   changes” opens a list: the place, before, after. Nothing is ticked in advance. Tick every line and click “Adapt for
   Excel”: you cannot make only some of the changes.
4. **Permissions.** The workbook can be made smaller at once, as in the [simple view](#simple-view). You do not have
   to tick anything.
5. **Copy.** Click “Save the Copy…”. The app suggests the name itself: “Book (fixed).xlsx”.

If Excel can open the workbook as it is, you do not have to adapt it. “Back” returns to making it smaller; in the advanced
view, “Go Back to the Workbook without the Changes” does.

### What the app changes

On the screen you see only the checkboxes that your workbook needs.

| Checkbox | What changes | When to leave it off |
| --- | --- | --- |
| “Write cells the way Excel reads them” | The values and the meaning of the formulas stay the same. `MINIFS`, `IFS` and `LAMBDA` belong here, for example | There is no reason to leave it off |
| “Make formulas work again, though the answers may differ from Google” | Formulas such as `SORT` and `UNIQUE` calculate again. Each place says how the answer may differ | The answers have to be the same, and you cannot compare them with the Google spreadsheet |
| “Replace formulas with similar Excel formulas” | Descending sorts, ranges in `{…}` and some other formulas are written in another way | You cannot compare these cells with the Google spreadsheet |
| “Keep the last values instead of formulas” | The numbers and texts are the same but will not follow the data | You need the formulas in the copy: they stay only in the original workbook |
| “Bring back errors that became plain text” | A text such as `#N/A` becomes a real error, and sums with it show an error too | You need the sums without errors: correct the cells in Google first |

How the answer may differ:

- Excel may take “Anna” and “anna” for one and the same;
- texts and blank cells may be sorted in another order;
- blank cells may become zeros;
- a decimal number inside a text may look different: 25,5 instead of 25.5;
- if a formula fills several cells, the result stays in them and does not grow with the data.

Older versions of Excel lack some of the new functions and show `#NAME?`. Open the copy in Excel 2024 or Microsoft 365.

### What a frozen formula is

Not every Google formula has a counterpart in Excel. Google then puts a ready answer into the file, as it was on the
day of the export. This happens with `QUERY`, `IMPORTRANGE`, `GOOGLEFINANCE`. The cell looks as usual, but its value
no longer changes, even when the data do. In the copy only the value stays in place of such a formula, and the earlier
formula is in the list of changes.

If you need fresh data, update the spreadsheet in Google, download it again and adapt it once more. If a macro, a name or
another formula may look at a frozen formula, the app leaves it alone.

### What to look at yourself

The app does not change these places, it lists them under “Have a look yourself”. They do not keep the workbook from
opening:

- **`TEXT` with codes for dates and numbers.** A Russian Excel may show `yyyy` instead of 2026. If the workbook will be
  opened there, use Russian codes, for example `"ДД.ММ.ГГГГ"` and `"0,00"`.
- **Functions that Excel does not have,** such as `ISEMAIL`. There will be `#NAME?`. Use another formula or keep the value
  instead of it in the Google spreadsheet.
- **Functions that may work differently in Excel,** such as `REGEXEXTRACT`. Enter the formula in Excel again and
  compare the answer.
- **Pictures from a link** (`IMAGE`). Insert them in Excel again.
- **Formulas outside the cells:** in conditional formatting, data validation, names.

### What an adaptation does not promise

- **That the answers will match Google.** The app does not calculate the results of formulas or compare them with Google.
  Compare the places from the list with the spreadsheet yourself.
- **That Excel will open the copy.** The app checks that the copy has no cause that it knows of, and that apart from the
  changes everything is as in the original workbook. It does not open the copy in Excel.

### If the workbook cannot be adapted

The screen “We cannot adapt this workbook” appears if there is nothing to put in place of even one formula because of
which Excel may not open the workbook:

- the cell holds no answer, or it shows an error;
- the formula is not in a cell but in conditional formatting, data validation or a name;
- a sheet could not be read to the end;
- more than 500,000 places need a change.

Correct this in the Google spreadsheet, download it again and open it here. The app does not adapt files in the strict
Open XML format (Strict), .xlsb workbooks and .xlam add-ins: download the spreadsheet from Google as an ordinary
.xlsx.

### If the workbook is broken as well

When a workbook has both Google formulas and other causes for Excel not to open it, the app offers a
[repair](#repairing-a-workbook) first. One list holds both the broken places and those Google formulas because of
which the workbook may not open. Every line has to be ticked, and there is one copy.

The other Google formulas stay as they were, and the app says so below the list. To change them too, open the finished
copy here and click “Adapt for Excel”. The command `xlopt adapt` does everything at once.

## Optimization in the advanced view

1. Click “Optimize the Workbook…” on the “Overview” (or press ⇧⌘O). Low-risk operations are already selected.
   Medium-risk ones are not, and their cards are marked “needs confirmation”.
2. Select the operations you need. “Total of the selection” shows how large the file will be.
3. Click “Save an optimized copy…” (⌘S). If medium-risk operations are selected or the workbook is signed, the app asks
   you to confirm each consequence separately.
4. Choose a place. The app suggests the name “Book (optimized).xlsx”.
5. Open the copy in Excel and look at the main sheets. Only then decide what to do with the original.

After saving, the result screen says what was checked and shows the size before and after. Enter opens the copy in Excel
if it is on this Mac. “Change the Selection” leads back to the operations.

The savings of single operations cannot simply be added up: a part of them is shared. Trust “Total of the selection”.
While it is marked “approximately”, it is an estimate and may be too high; “exact” means that the size of the copy has
been calculated. The other sums are under “How it is counted”.

To save the optimization report, use the result screen (“Save report…”) or “File → Export Report → Optimization Report”.

## Confirmations

Medium-risk operations are marked “needs confirmation” and are not selected beforehand. They do not change the look of
the sheets or the values, but they may get in the way of later work. In the advanced view, before saving the app shows the
window “Confirm before saving”, where you tick each consequence separately. The [simple view](#simple-view) has
checkboxes on the “Permissions” step instead of the window. In `xlopt` you write a name after `--confirm` instead.

| In the window | When it is asked | What you risk | Name for `--confirm` |
| --- | --- | --- | --- |
| Digital signature | the workbook is signed, with any operation | the signature of the copy becomes invalid | `signedPackage` |
| Iterative calculation | the calculation chain is removed, and iterative calculation is on or could not be determined | the result may change after a recalculation | `iterativeCalculation` |
| Printer settings | printer settings are removed | the tray, two-sided printing and other driver settings are reset | `printerSettingsReset` |
| Used range | empty cells or formats are removed in a workbook with macros | a macro may go through fewer rows | `usedRangeChange` |
| Format for future input | formats of rows and columns past the data are removed | the format has to be set again, and 00123 entered later may turn into 123 | `futureInputFormat` |
| Sheets without data | sheets without data are cleaned | blank forms lose the formats set in advance | `blankSheetFormats` |
| Conditional formatting rules | identical rules are merged | editing a merged rule changes its whole range | `conditionalFormatMerge` |
| Remove unused names | names are removed | other workbooks, documents and queries that need them will show an error | `definedNameRemoval` |
| Remove ordinary and hidden names | the group “Ordinary” or “Hidden” is ticked | names for navigation and settings of add-ins are lost | `plainNameRemoval` |
| Remove unused external links | external links are removed | the values that the workbook remembered from the links are lost | `externalLinkRemoval` |
| Macros and style names | styles are removed or merged in a workbook with macros | a macro that refers to a style by name will stop with an error | `macrosMayUseStyleNames` |
| Merging styles | identical styles are merged | editing a merged style changes all its cells | `namedStyleMerge` |

If one of the consequences does not suit you, click “Do not do this” under it in this window of the advanced view: the
operations that need that confirmation are deselected. There is no such button for the signature.

The original file does not change: if a consequence shows up, go back to it.

## Operations

The sections are called as the operations are called in reports. The name on the card in the app is shorter; it is
given at the start of the section.

### Recompression of parts

Card: “Pack the file more tightly”.
`PKG-001`, low risk. The same data is compressed more tightly, the content of the parts does not change.

**When not to select it:** we know of no such case.

### Removal of the calculation chain (calcChain)

Card: “Remove the calculation chain”.
`PKG-003`, low risk. Removes an internal list with the order of calculation. Excel builds it again when it recalculates.
Formulas and values stay.

**When not to select it:** iterative calculation is on in the workbook and the result depends on the order of
recalculation. If such calculation is on, or this could not be determined, the risk is medium and the confirmation
`iterativeCalculation` is needed.

### Removal of the thumbnail

Card: “Remove the file preview image”.
`META-001.thumbnail`, low risk. Removes the preview image stored in the file.

**When not to select it:** the preview of the workbook in Finder matters to you. We have not checked how exactly Finder
shows a workbook without a thumbnail.

### Removal of printer settings

Card: “Reset printer settings”.
`META-001.printerSettings`, medium risk, confirmation `printerSettingsReset`. Removes printer driver settings, for
example the tray and two-sided printing. Paper size, orientation, scale and margins stay.

**When not to select it:** the workbook is printed with special printer settings. If you do select it, check printing on
the copy.

### Removal of empty cells past the data

Card: “Remove empty cells past the data”.
`RANGE-001`, low risk; medium in workbooks with macros. Removes empty cells below and to the right of the data that have
a format but show nothing on the sheet. They usually appear when a format was dragged over thousands of spare rows.
Cells with fills, borders, protection and visible alignment stay, and so do those that the height of a row depends on.
In workbooks with macros the confirmation `usedRangeChange` is needed.

**What you risk:** data entered there later may get the default format. You will have to set the format again, and 00123
may turn into 123.

**When not to select it:** data will still be entered into the prepared rows.

### Cleaning of sheets without data

Card: “Clean sheets without data”.
`RANGE-001.noData`, medium risk, confirmation `blankSheetFormats`. Does the same on sheets that have neither values nor
formulas. By default such sheets are not changed. In workbooks with macros the confirmation `usedRangeChange` is needed
as well.

**When not to select it:** the workbook has blank forms or templates, see
[Blank forms and templates](#blank-forms-and-templates).

### Removal of formats of rows and columns past the data

Card: “Remove the format of empty rows and columns past the data”.
`RANGE-002`, medium risk, confirmation `futureInputFormat`. Removes the format set for whole empty rows below the data;
for empty columns, only if the row heights do not depend on it. Column widths, row heights, fills and borders stay. The
format of a column that holds data does not change. In workbooks with macros the confirmation `usedRangeChange` is
needed as well. The operation tidies up and rarely saves space; the file may even grow a little.

**When not to select it:** columns have a format set in advance for future data, for example date or text.

### Merging of identical conditional formatting rules

Card: “Merge identical conditional formatting rules”.
`RANGE-003`, medium risk, confirmation `conditionalFormatMerge`. Identical rules, multiplied by copying rows, become one
rule with a common range. The file may not get smaller.

**When not to select it:** you are going to change identical rules in different places separately.

### Removal of unused defined names

Card: “Unused defined names”.
`NAME-001`, medium risk, confirmation `definedNameRemoval`. Removes names that nothing in the workbook itself uses. They
are in four groups, and the checkbox is on a group:

| Group | What it is | Ticked at first |
| --- | --- | --- |
| Broken | the name refers to something deleted, its formula has `#REF!` | yes |
| Point to other workbooks | the name refers to another file | yes |
| Ordinary | the other visible names | no |
| Hidden | names hidden from the Name Manager | no |

Ordinary and hidden names also need the confirmation `plainNameRemoval`. The card itself is not selected until you turn
it on. “Show the list…” opens the names: the name, the sheet, the group and what it refers to. The list holds everything
that can be removed, unticked groups included, and can be saved to a file. Link addresses and URLs in it are replaced by
hashes, but other text of a name, such as a server name or an e-mail address, stays readable: check the list before you
send it.

**What you risk:** references to these names from other workbooks, Word documents, queries and macros outside cannot be
checked. They will show an error. A name that a macro composes from pieces is not found. If formulas compose names from
pieces (INDIRECT, EVALUATE), only broken names are offered for removal. An address in HYPERLINK composed from pieces is
not recognized either: the name it leads to may be removed.

**When not to select:** the names were made for navigation, for another workbook or for an add-in.

### Removal of unused external links

Card: “Remove unused external links”.
`LINK-001`, medium risk, confirmation `externalLinkRemoval`. An external link is a reference to another workbook.
Removes the links that nothing refers to, with the values that the workbook remembered from them.

A link that only an unused name holds goes together with that name. While the name is not selected, the card says how
many links can be removed together with the names. The figure on the card is what the links add to the saving of the
selected names.

**When not to select:** you need the values remembered from the link and the other workbook itself is gone.

### Removal of unused cell styles

Card: “Remove unused cell styles”.
`STYLE-003`, low risk; medium in workbooks with macros, confirmation `macrosMayUseStyleNames`. Removes custom cell
styles that no cell uses and no table or PivotTable refers to by name. Built-in styles of Excel are not removed. A style
whose name stands in the text of a macro stays; if the macros could not be read, the program says so. Cells look the
same.

**What you risk:** a style name that a macro composes from pieces or takes from a cell is not seen, and such a macro will
stop with an error. Other workbooks and add-ins that take a style of this workbook by name cannot be checked.

**When not to select it:** the styles were prepared to be applied later.

### Merging of identical cell styles

Card: “Merge identical cell styles”.
`STYLE-002`, medium risk, confirmation `namedStyleMerge`, in workbooks with macros `macrosMayUseStyleNames` as well.
Cell styles that look the same become one. The built-in style stays. Cells look the same, but some of them will have
another style name.

**What you risk:** editing a merged style changes all its cells at once. Add-ins and macros that look a style up by name may
not find it or may get another answer. After a merge into the Normal style, Ctrl+End may stop earlier.

**When not to select it:** styles that look alike differ in meaning and you are going to change them separately. The operation
is not offered if the workbook has a `GET.CELL` or `EVALUATE` formula of Excel 4 macros. In workbooks with macros it is
enough that these words with a bracket stand in the text of a cell: a macro may run that too.

## Special cases

### Blank forms and templates

To the app, an empty form is a sheet that has no data, only formats. By default the app leaves it alone. If you select
“Cleaning of sheets without data”, the formats set in advance in the empty cells of the form are lost: you will have to
set them again, and 00123 may turn into 123. The visible formatting stays, so you will notice the loss only when you
enter data.

A form with headings or labels is already a sheet with data. Its empty cells below and to the right of the labels are
removed by `RANGE-001`, which is selected by default. **If such a form is still to be filled in, deselect that operation.**

### Workbooks with macros

Macros are copied unchanged. But a macro may look for the last row through `UsedRange` or `SpecialCells(xlLastCell)`, and
after the cleaning the used range may get smaller. That is why removing empty cells and formats in such workbooks needs
the confirmation `usedRangeChange`. After the optimization, run the main macros on the copy and compare the result.

If a macro refers to conditional formatting rules by number, check it after merging rules as well.

Names and external links are searched for in the text of the macros too. A name that a macro composes from pieces is not
found, and the same goes for a style name. If the text of the macros cannot be read, the only names removed are the
broken ones and those that point to other workbooks.

In the simple view the “Findings” step says: “This workbook has macros. We copy them unchanged and never run them.”
Everything that needs your consent only because of macros is gathered in one question, “Clean sheets and styles”. The
other questions stay separate, with a sentence added:

- resetting the format of empty rows and columns: “A macro that looks for the last row, or reads the format of empty
  cells, may work differently”;
- unused names: “A macro that puts such a name together from pieces may stop working”, and if links are removed too, “A
  macro that uses these links may stop working”;
- merging rules: “A macro that refers to rules by number may work differently”.

If the macros could not be read, the questions about names and about cleaning sheets and styles say so: it is not known
whether the macros need what the app will remove.

After saving, the app reminds you to run the main macros on the copy and compare the results.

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

In the simple view a signed workbook always has the “Permissions” step, and its first line is a required checkbox, “Save
the copy without a valid signature”. If there is nothing else to ask, the step is called “We need your consent”. Without
the tick the copy is not saved: the button “Save the Copy…” shows the hint “Tick the first line”.

### When Excel may not open the workbook

Instead of “Findings” the step “Repair” opens, with the heading “Excel may not open this workbook”. The workbook has to be
repaired first and can be made smaller then: both go into one copy. How this works is described in
[Repairing a workbook](#repairing-a-workbook), and what the warning itself means in
[“The workbook may not open in Excel”](#the-workbook-may-not-open-in-excel).

If the “Findings” step says “The cause is in the original workbook, and the copy will behave the same” instead, no
repair is offered for this workbook.

If it is all about Google formulas, the button is “Adapt for Excel” instead of “Repair the Workbook”, see
[A workbook from Google Sheets](#a-workbook-from-google-sheets).

### When the workbook cannot be optimized

Instead of the sizes, the “Findings” step shows “This workbook cannot be optimized”, the reason, what to do and the
button “Another workbook”. This happens with the old .xls format, a workbook with a password, a damaged file, a file
written with errors, a file whose extension does not match the content, an add-in, a file that is not an Excel workbook,
or a file that this version cannot read. The same goes for a workbook in which the name of a sheet file inside it has a
space: Excel does not open it (this is not about the name of the sheet). In most cases it helps to open the file in
Excel, save it again and open the new file here. For a workbook with a password, remove the password first. An add-in
can only be inspected in the advanced view.

### When the workbook is already compact

“This workbook is already compact. Nothing unneeded was found. There is no reason to save a copy.” This is not an error:
the app has nothing to remove in this workbook, or removing it would not make the file smaller. No copy is created, and
“Another workbook” starts again.

The app says the same if the copy would be only slightly smaller: by less than 10 KB and less than 1%. Then, or if there
is still something to remove in the advanced view, the second line is different: “It can hardly be made any smaller. There
is no reason to save a copy.” You can still save a copy in the advanced view.

If there is a noticeable gain left in the advanced view, the screen has another title, “The program can hardly make this
workbook smaller by itself”, and says below how much more can be removed there.

### When the plan could not be made

The “Findings” step shows “We could not make an optimization plan” and the reason. There is an “Another workbook”
button.

### When everything is turned off in the advanced view

If you turned off every action in the advanced view and there is nothing to tick in the simple view, the main button
does not work, and the line under it says: “Everything that can be removed is turned off in the advanced view. Tick at
least one action there.”

## Checking the copy, and refusals

The copy is first written to a temporary file and appears in the chosen folder only after the check:

- **File check:** the copy can be read, untouched parts match the original ones, the relationships between parts are
  intact, the original file has not changed.
- **Comparison of sheets:** if an operation changed cells, rows, columns or rules, the values, formulas and visible
  formatting are compared with the original ones. After names, links and styles are removed, the app checks that nothing
  refers to what is gone and that the cells look the same.

The check does not replace opening the copy in Excel: the app does not see how Excel itself will show the workbook. That
is why before a release we open copies of test and public workbooks in Excel. The copies made by version 1.0 were
checked in the Russian Excel for Mac, and none was damaged; version 1.1 wrote exactly the same copies of all the check
workbooks that 1.0 copied too. In the Russian Excel for Windows (16.0.14334, one computer) the copies of version 0.5
were checked: none was damaged either, but one difference was found: in a test workbook whose sheet has a row height of
its own, 17 rows without data became 1.1 points taller. Version 1.0 fixes this, but versions 1.0 and 1.1 have not been
checked in Excel for Windows yet. Not checked: the English Excel, printing and macros on Windows, and the app with
VoiceOver.

### When the check refuses the copy in the simple view

The screen “The copy is not saved” says what happened; the original file is intact.

- **The copy would differ from the original workbook.** The app does not save such a copy. When it can, the screen names
  the likely cause, one action.
- **“The copy came out with an error, so we did not save it.”** This is a bug in SheetSlim, not in your workbook.
  “Details” says which report you can attach if you write to us about the error: it holds the names of the file, sheets
  and tables and other names from the workbook, so look through it before you send it.

The button “Save Without It…” removes the named action and opens the window where you choose the place again. If the
action cannot be identified, several actions are named, the copy came out with an error or the refusal happens again,
the button is “Save Without Cleaning…”, and the screen says: “You can save a copy without cleaning: the file will only
be compressed.” “Back” returns to the step you saved from. If that copy is not saved after all (you close the window
where you choose the place, or cancel the writing), your earlier ticks come back.

### Why the copy was not saved

Whatever the refusal, the original file stays as it was. The app gives the reason on the screen and the technical side
in “Details”.

| What you see | What it means and what to do |
| --- | --- |
| “The result check failed” or “Copy not saved: the check found a difference” | There is no copy, and the original file is intact. Most likely this is an error in the app. Click “Change the Selection”, deselect the operations that change sheets, and [tell us](https://github.com/qhv7jb7n7v-design/sheetslim/issues) |
| “The copy cannot be saved” | The file is damaged or built in an unusual way and cannot be changed safely. The reason is in “Details” and on the “Overview”. Try to open the workbook in Excel, save it again and open the new file here |
| “The original file has changed” | It was saved after the analysis. Open it again |
| “It cannot be saved here” | You chose the original file itself, or the extension is not the same as its extension. Choose another name or place |
| “The copy could not be written” | There is too little space, a disk error, or this disk does not allow a safe write. Free some space or choose a folder on this Mac |
| “A part of the workbook cannot be read” | Most likely the file is damaged. Open it in Excel, save a copy and try with that copy |
| “Internal error” | This is an error in the app. Open the workbook again; if that does not help, deselect some of the operations and [tell us](https://github.com/qhv7jb7n7v-design/sheetslim/issues) |
| The button “Save an optimized copy…” is not available | No operation is selected, the selected ones do not make the file smaller, or the original file is still being checked. The reason is under the button |
| “There is nothing to optimize here” | The selected operations do not make the file smaller. No copy is created |

## What saved reports contain

Look a report through before you send it: the names of files and sheets may themselves tell too much.

| File | What it contains | What it does not |
| --- | --- | --- |
| Analysis report | the file name and the SHA-256; the names of sheets, tables and PivotTables, VBA code names; up to 200 unused names; up to five style names; the addresses of cells with problems (up to five in a line), the names of errors and functions | the path of the file; cell values; the text of formulas; the addresses of external links and images, which are replaced by hashes |
| Optimization report | the SHA-256; the sizes; what was done and what was not; the names of sheets | the file name and path; cell values; the removed names themselves, only their number |
| List of names and links (“Save the list…”, `--removed-list`) | the names, their sheets and what they contain; link addresses and URLs are replaced by hashes | cell values. But what a name contains stays readable: it may be a number, a text, a server name or an e-mail address |
| List of changes after a [repair](#repairing-a-workbook) or an [adaptation](#a-workbook-from-google-sheets) (“Save the Whole List…”) | the names of sheets and tables, addresses, formulas and texts before and after the fix, the full text of shortened cells | what was not changed |
| `xlopt validate` report | the names of both files, the names of the sheets that differ, the removed names | cell values |

The SHA-256 is a fingerprint of the file. The workbook cannot be restored from it, but it can show that two people have
the same file.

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

To repair a workbook that Excel may not open, first look at what would change:

```bash
xlopt repair Book.xlsx --lang en
```

Then accept the list and write the copy:

```bash
xlopt repair Book.xlsx --accept all --out "Book (fixed).xlsx" --list changes.csv
```

`all` leaves out the five kinds with which a part of the data or a formula is lost: `header`, `not-number`, `long-text`,
`rounding`, `address`. You have to name them yourself, for example `--accept all,long-text`; otherwise there is no copy (code
5), and the command says what is missing. Accept them only if the loss suits you: the earlier texts and formulas are written
in full by `--list`, while the screen shows only the length of a long text.

There is a copy only if everything is accepted; the first command names the kinds you need. The copy is made smaller at
once; with `--no-optimize` it is only repaired. `--sheet-name "old=new"` sets your own name for a sheet. The `--list`
file holds sheet names, formulas and texts of the workbook: look it through before you send it. More about the repair is
in [Repairing a workbook](#repairing-a-workbook).

To prepare a workbook downloaded from Google Sheets for Excel, first look at what would change:

```bash
xlopt adapt Book.xlsx --lang en
```

Then accept the list and write the copy:

```bash
xlopt adapt Book.xlsx --accept all,formula-to-value --out "Book (fixed).xlsx" --list changes.csv
```

`all` leaves out the three kinds that lose a formula or an earlier value: `formula-rewritten`, `formula-to-value`,
`error-value`. Name those that the first command lists. If the workbook is broken as well, the kinds of the repair are
on the list too. The `--list` file also holds the places to look at yourself. More is in [A workbook from Google
Sheets](#a-workbook-from-google-sheets).

Compare the original file and the copy:

```bash
xlopt validate Book.xlsx Book.small.xlsx --lang en
```

`validate` is meant for copies written by SheetSlim. If you save the copy again in Excel, the command may find
many differences: Excel renumbers styles and shared strings. It does not compare `.xlsb` workbooks. Nor
does it compare formats that show nothing now, such as a number format of an empty cell: data entered there later may look
different.

A repaired copy differs from the original workbook on purpose, and the code is 6. The report of `xlopt repair` says what was
changed.

With `--removed-list <file>` the command also writes the list of removed names and links; an existing file is replaced
only with `--overwrite`.

**No command replaces an existing file without `--overwrite`:** not a copy of the workbook, not a report, not the list of
what was removed. It ends with code 73 before it begins to work. The same if the folder cannot be written to.

**If you interrupt a command** (Ctrl+C, closing the terminal window), no unfinished file is left. If the copy is already
written by then, it stays, and its report is still written.

**Who can open the copy.** The copy gets the permissions of the original file, never wider ones. The macOS mark of a file
from the Internet is carried over too. Access lists (ACL) and other attributes are not. If something could not be carried
over, `xlopt` warns you. The report and the list of what was removed are no more open than the workbook either: they hold
the names of its sheets.

If the workbook may not open in Excel, `optimize` warns you before it writes the copy. The exit code does not depend on it.

If the check refuses the copy (code 6), `optimize` names the possible cause and suggests what to run again: with
`--skip` and the named operation, or with `--only PKG-001`, that is, with recompression only. The command repeats
nothing by itself.

If the confirmation of an operation is not given, `optimize` just leaves the operation out. Code 5 appears when the
operation is named in `--only` or the workbook is signed.

Exit codes:

| Code | What it means |
| --- | --- |
| 0 | done; for `optimize`, also a dry run or “nothing to optimize” (there is no copy then); for `validate`, no differences |
| 2 | the file was rejected or could not be read; for `validate`, it cannot be compared or the comparison is incomplete |
| 3 | `analyze`: one of the analysis modules ended with an error |
| 4 | `optimize`: a copy of this workbook cannot be written. `repair`, `adapt`: there is a cause that the app does not fix, or it does not change this format. `anonymize`: the copy cannot be made |
| 5 | a confirmation is needed, or `--accept` for `repair` and `adapt`; no copy was written |
| 6 | `optimize`, `repair`, `adapt`: the check failed, no copy was written; `validate`: the workbooks differ |
| 64 | wrong arguments |
| 70 | internal error |
| 73 | the copy, the list or the report was not written: a file with this name already exists and `--overwrite` was not given; the original file was named, `--out` has a different extension from the original, or there was a disk error |
| 74 | `optimize`, `repair`, `adapt`, `anonymize`: the copy is written, but the report or the list is not; `xlopt` says where the copy is |
| 130 | interrupted from the keyboard (Ctrl+C); 143 by SIGTERM, 129 by closing the terminal (SIGHUP) |

In scripts, check not only for code 0 but also that the copy exists: if there is nothing to reduce, no file is created.

There is also the `xlopt anonymize` command: a copy of the workbook with made-up data. **It is experimental** and does not
guarantee that none of your data is left in the copy. See the [README](../../README.md#anonymizing-xlopt-anonymize).

## Updates

The app does not check for updates itself. “SheetSlim → New Versions…” opens the releases page in the browser. When a
version is more than 60 days old, a line on the start screen reminds you; you can hide it until the next launch.

## Questions and problems

**Why does Excel show a different Ctrl+End?**
Ctrl+End goes to the last cell that Excel considers used, including an empty one with a format. If such cells were removed,
Ctrl+End lands closer to the data. The data itself is still there. Checked in Excel for Mac.

**Why does Ctrl+End still go far past the data?**
Something is left there that the app did not remove: a cell with a
fill, a row with a set height, a column with a format, or an empty cell that the height of a row depends on. The reason
is usually given in “What stays as it is, and why”.

**Why is this operation not offered?**
Expand “What stays as it is, and why” below the cards. Common reasons:

- there is nothing to reduce: for example, the copy is already optimized;
- the empty cells belong to a table, a PivotTable, a merged range or data validation, or have a note or a hyperlink;
- the empty cells have visible fills or borders, or the height of rows depends on them;
- a formula reads cell formats through `CELL`, or the workbook has Excel 4.0 macros;
- the workbook holds too many ranges, rules or formulas, or has unusually large tags: reading has limits;
- the sheet is not in UTF-8 or has unexpected markup: usually only that sheet is skipped;
- the calculation chain, the thumbnail or the printer settings are only called that in the file, but are another part;
- it is an `.xlsb` file: its sheets are neither checked nor changed;
- the name is used in the workbook, in a macro or a query, or it is a built-in name of Excel;
- a formula, a chart or a rule holds the external link, or a link that stays would get a new number in a place that is not
  edited;
- the sheet has no data: there is a separate operation for it;
- the list of styles is unusual, or a part that may name a style cannot be read;
- the file is available for analysis only.

**Why is an operation shown but not selected?**
It is marked “needs confirmation”: its risk is medium. Read the warning
and select it if you accept the consequence.

**Why did the file hardly get smaller?**
Look at the weight map. If the space is taken by images or by the data itself, there is almost nothing to reduce in this
version.

**Why did the copy get larger?**
This happens if the only operations selected are those that tidy up rather than save space: removal of formats, merging
of rules, removal of names. The plan says so before you save.

**The app says that the extension does not match the content.**
For example, a workbook with macros was renamed to `.xlsx`. Give it back the right extension (the app names it) and
open the file again.

**The file is rejected as damaged.**
Open it in Excel, agree to the repair, save a copy and open that copy here. SheetSlim does not repair a file when a part of
it cannot be read.

**The app says “We cannot repair this workbook”.**
There is at least one cause that it cannot fix, and with it Excel might not open the copy either. The screen says what is in
the way and what to do; more in [What the app only names](#what-the-app-only-names).

**The repaired copy did not open in Excel.**
There is a cause that the app does not know of. Let Excel repair the copy and compare the result with the original workbook.
Tell us what Excel said: this is how the app learns of new causes.

**Excel offers to repair the optimized copy.**
For a repaired copy, see the answer above. Otherwise check whether the original workbook opens: if the app said that [it
may not open](#the-workbook-may-not-open-in-excel), the cause is in it. If it opens, do not use the copy, and tell us.
The original file has not changed.

**How do I report a problem?**
Write to [Issues](https://github.com/qhv7jb7n7v-design/sheetslim/issues): the versions of macOS and SheetSlim,
what you did and what you saw. The page is public: do not attach work files or reports with names that must not be shown.
