# Tests/Corpus/public — sources

Unmodified test workbooks of three projects, for `PublicCorpusGoldenTests` (design 1.8, 3.2). Licenses: `docs/licensing.md`, `NOTICE`. Treat as untrusted data: some are fuzz samples and XML bombs, two carry macros.

| Folder | Repository | Commit | License |
| --- | --- | --- | --- |
| `calamine/` | https://github.com/tafia/calamine | `89850f232f0128fb886dc82201f9bb2c7c53dfbf` | MIT (`LICENSE-MIT.md`) |
| `closedxml/` | https://github.com/ClosedXML/ClosedXML | `057f5976c788d97e8eac86d1a528bd5411d9386e` | MIT (`LICENSE`) |
| `poi/` | https://github.com/apache/poi | `b36e5ca5a48c0da083183ebb931dfce62879a7c6` | Apache-2.0 (`LICENSE`, `NOTICE`) |

| File | Path in the project | Bytes | SHA-256 |
| --- | --- | --- | --- |
| `calamine/password_protected.xlsx` | `tests/password_protected.xlsx` | 14848 | `caae96225a5fbe2f33b0224d638de88ba37700e1af5f14e3b95a7e92aa96453f` |
| `calamine/zip_local_header_mismatch.xlsx` | `tests/zip_local_header_mismatch.xlsx` | 3599 | `f617e24156201d204b846e4d0a6d38dff2778f3aed018f8d55cb7194f1eec1e1` |
| `calamine/vba.xlsm` | `tests/vba.xlsm` | 12752 | `2fe9f89f4a969658c1e3f9b0e8c70ccb155840aa6ee1bad6b15df603f41da1c0` |
| `calamine/macro_sheets.xlsb` | `tests/macro_sheets.xlsb` | 10351 | `10b183c22f90e08ca3986e5f763037ca09c161fb167d5f77c80474e0b8655e9c` |
| `calamine/issues.xlsb` | `tests/issues.xlsb` | 19226 | `06c648de5529e022ef399a2b6ebc227040e9fdf71a0780e19e614f556bdb53d7` |
| `calamine/pivots.xlsx` | `tests/pivots.xlsx` | 34944 | `632407ef8f5a5b45d93781b78b303c662aeea83c11d43e04ce5b07da96595235` |
| `calamine/picture_richdata.xlsx` | `tests/picture_richdata.xlsx` | 185998 | `d530b333405b18ce9f29fcc5be54b7a7b0d3a9e1cdfea1d1b91f65991377c585` |
| `calamine/chart_sheet_range.xlsx` | `tests/chart_sheet_range.xlsx` | 15362 | `8d22ddf71ce21c014fd25c2f94f52b9023212d6db7d67973f4194a354f955907` |
| `calamine/too_small.xls` | `tests/too_small.xls` | 68 | `33570d24a4fecd1481c7fa944b54eddd8b1a1b30a3c873b3a6821d2eec558512` |
| `calamine/cfb_difat_oom.xls` | `tests/cfb_difat_oom.xls` | 512 | `b0ff76967dfbb4e4870c848a6365c74f361e48bfd98afed1a5ed378b0ab2a6a8` |
| `calamine/errors.xlsx` | `tests/errors.xlsx` | 9540 | `8d2b17a3170a47647f18798dc3dbe7504aaeb256f9b73485c69d103b0e0021f8` |
| `closedxml/Other/GoogleSheets/file1.xlsx` | `ClosedXML.Tests/Resource/Other/GoogleSheets/file1.xlsx` | 4705 | `2dad151f6761c66740cd5d5b20fb96f94e46edbfd9b46640ac7813fa2b404002` |
| `closedxml/TryToLoad/DialogSheet.xlsx` | `ClosedXML.Tests/Resource/TryToLoad/DialogSheet.xlsx` | 15031 | `d17c80f003b171a7575fe300c65f3dd0701abec548dfd1b2606694394144ff78` |
| `closedxml/TryToLoad/AllShapes.xlsx` | `ClosedXML.Tests/Resource/TryToLoad/AllShapes.xlsx` | 18773 | `0825843c36e586a7d012a8e1612020a9f008eb67f6693121aa9c06aa8682a046` |
| `closedxml/Other/Cubes/CubeFromRange-Input.xlsx` | `ClosedXML.Tests/Resource/Other/Cubes/CubeFromRange-Input.xlsx` | 86320 | `042ab4453b5a5829130853adf74106210cd7646071ff370a3a0fafae96579de3` |
| `closedxml/TryToLoad/FileWithButton.xlsm` | `ClosedXML.Tests/Resource/TryToLoad/FileWithButton.xlsm` | 11795 | `9ebbdd73078e8b1e6d5bbd82d3261a4b28c086ba2bacc0662d0a054f13986ef4` |
| `poi/poc-xmlbomb.xlsx` | `test-data/spreadsheet/poc-xmlbomb.xlsx` | 5240 | `5edcd16d3efccd3a8ae5e0bddd7ae5ed52abb0359ba71af81370cbf869ab8d56` |
| `poi/poc-shared-strings.xlsx` | `test-data/spreadsheet/poc-shared-strings.xlsx` | 109583 | `4f1e4ceab11073cd591712e5d4dbeb19a3894fd69134a910fcd6132ec9348599` |
| `poi/xmldsign/hello-world-signed.xlsx` | `test-data/xmldsign/hello-world-signed.xlsx` | 13072 | `22e2d0f6f1a413d011fbdeba4c386ce842570f1cffc66c4f85956137d86a8f1d` |
| `poi/test.xltx` | `test-data/spreadsheet/test.xltx` | 8566 | `9e1322b8e16429aaef818ced79d3a5b031dd593b13142708c186d82b92ec5178` |
| `poi/SimpleStrict.xlsx` | `test-data/spreadsheet/SimpleStrict.xlsx` | 9225 | `dd6d2142e4c440c5cfaa241aa48883bfc0a76742b4531102dd41aea2f7a4d2ad` |
| `poi/SampleSS.strict.xlsx` | `test-data/spreadsheet/SampleSS.strict.xlsx` | 10006 | `cbfff2096b33055de1686ae99ff649f78f3cc97d7271c242840be6b40837f6e6` |
| `poi/Simple.xlsb` | `test-data/spreadsheet/Simple.xlsb` | 9161 | `41b0c82bfa682f968d69e05e23137232d6c89ea4f24439786f0b779be319929b` |
| `poi/duplicate-filename.xlsx` | `test-data/spreadsheet/duplicate-filename.xlsx` | 10721 | `5aa65f91139a76cdd4d80e71e1483aa13e6d35ea1dd97017d61ff3d4849c7ba7` |
