# koreader-patches-metadata

KOReader user patches that extract extra EPUB metadata (subtitle, translator, editor, illustrator, photographer) and show it in library views and the status bar. Compatible with CoverBrowser and SimpleUI.

AI-assisted coding.

These patches are tested against **KOReader v2026.07.1 stable**. They are written for that release and do not require later nightly-only APIs. Nightly builds should still work, but a new stable release is the point to re-test.

License: public domain (Unlicense). See [LICENSE](LICENSE).

## Install

1. Copy the patch files you want from `patches/` into `koreader/patches/` on the device (create the `patches` folder if it does not exist).
2. Restart KOReader.

Files must keep the `2-` prefix. KOReader loads same-priority patches in alphabetical order, which is also the required order:

| Load order | File | Needs |
| --- | --- | --- |
| 1 | `2-epub-extra-metadata.lua` | — |
| 2 | `2-lang-quotes.lua` | optional and independent |
| 3 | `2-ui-authors-and-title.lua` | `2-epub-extra-metadata.lua` |
| 4 | `2-ui-authors-commas.lua` | `2-ui-authors-and-title.lua` (load after it) |

You can install a subset: extra-metadata alone fills Book information fields but does not change list/card authors or titles; the UI patches do nothing useful without extra-metadata; lang-quotes can be used by itself.

## The patches

### `2-epub-extra-metadata.lua`

Reads the EPUB OPF (EPUB2 and EPUB3) and writes extra fields into the book's sidecar `custom_metadata.lua` → `custom_props`:

- subtitle (`title-type=subtitle`, `dc:subtitle`, or a conservative second `dc:title` when there is no better signal)
- contributor roles: translator, editor, illustrator, photographer (`dc:creator` / `dc:contributor`, EPUB2 `opf:role`, EPUB3 `meta` role refinements)
- EPUB 3 series memberships. **Book information → EPUB series** shows one line per series, with the book's position when supplied. With CoverBrowser enabled, **File search → Also search in book metadata** can find a book by any of those names. Library sorting still uses KOReader's primary series.

Extraction runs:

- when Book information or the document asks for properties
- in CoverBrowser's background extractor (not on every visible tile)
- when you open a folder: up to 20 books that are not yet done, one file per UI tick. If you move to another folder while a scan is running, the scan switches to the latest folder.

An older sidecar is refreshed once to collect series. Later scans reuse it until the EPUB's size or modification time changes. The first folder open on a large library can still be slow while new books are processed.

### `2-ui-authors-and-title.lua`

Requires `2-epub-extra-metadata.lua`. Display-only: it does **not** write combined authors or `Title: Subtitle` into KOReader's official `custom_props.authors` / `custom_props.title`.

- Injects enabled roles into the author identity, one person per line, labelled e.g. `vgperson (Translator)`.
- Optional display title: `Title: Subtitle` (Full Title).
- Status bar: "Book title" stays the regular title; "Full title" is a separate item under Status bar settings (and the alt status bar, when present).

Toggles are at the top of the file (`OPTIONS.roles`, `use_full_title_in_library`, `use_full_title_in_coverbrowser`, `use_full_title_in_simpleui`). Everything is enabled by default. Restart KOReader after editing.

If an earlier version of this patch wrote role-suffixed authors or a combined title into `custom_props` (marked with `_plain_authors` / `_plain_title`), this version restores the original values on first access and removes those marker keys.

### `2-ui-authors-commas.lua`

Load after `2-ui-authors-and-title.lua`. Display-only: shows authors as a comma-separated list on cards and list rows, wrapping only when the line is too long. Author identity and browse-by-author stay newline-separated.

Set `OPTIONS.enabled = false` or change `OPTIONS.separator` at the top of the file. Restart after editing.

### `2-lang-quotes.lua`

Optional and independent. Sets default quotation marks for `<q>` from the book's language (typography language tag, document language, or a custom language override).

KOReader already has per-language quotes in typography. Try **Typography rules → Book language** and enable **Respect embedded lang tags** first. Keep this patch if `<q>` marks still do not follow the book language.

The patch sets book-level quotes on `:root` / `html` / `body` and uses `content: open-quote` / `close-quote`, without `!important`, so in-document `lang=` can still override when typography respects embedded lang tags.

**Opt out:** set `OPTIONS.enabled = false` at the top of the file, or remove the file from `koreader/patches/`. Restart after editing. You can also add languages in `QUOTE_STYLES`. `OPTIONS.fallback_style` (default `en-US`) is used when the book language is missing or unknown; set it to `false` to leave quotes alone in that case.

## CoverBrowser and SimpleUI

- **CoverBrowser:** extra metadata is extracted in the background extractor. Author roles and full title are applied to a *copy* of `getBookInfo()` so the cached database row is not overwritten with display text.
- **SimpleUI:** the same display values are injected through SimpleUI's book-data hooks (`getBookData` / `getMatchingFiles`). Combined title is not persisted to `custom_props.title`.

## Uninstall

1. If you previously used an older `2-ui-authors-and-title.lua` that wrote display authors/titles into the sidecar: keep the new `2-ui-authors-and-title.lua` installed, open the affected folders or books once (so the migration can restore official `authors` / `title` and drop `_plain_authors` / `_plain_title`), then continue.
2. Delete the patch files from `koreader/patches/`.
3. Restart KOReader.

After that, library views use KOReader's normal authors and title. Extracted sidecar fields from `2-epub-extra-metadata.lua` (`subtitle`, `translator(s)`, `illustrator(s)`, `photographer(s)`, `editor(s)`, `epub_series`, `_epub_extra_done`, `_epub_extra_sig`) remain in `custom_metadata.lua` and are harmless. To drop them, delete those keys from the book's `custom_metadata.lua` (or remove that sidecar file if you do not need other custom metadata).

## Known limitations

- The OPF parser is regex-based. It unescapes XML entities and accepts common namespace prefixes, but it is not a full XML parser (CDATA, unusual entities, or heavily malformed OPF may be missed).
- A second `dc:title` is treated as a subtitle only when there is no `title-type` (or similar) signal, there are exactly two titles, and the second is not already part of the first. Some EPUBs that put a series or alternate title in a second `dc:title` can still be mis-labelled.
- Replacing an EPUB in place is detected via file size and mtime. A replacement with the exact same size and timestamp would not be re-parsed.
- Folder scans process at most 20 pending books per visit.
- `2-ui-authors-and-title.lua` and `2-ui-authors-commas.lua` hook SimpleUI by well-known module names; a renamed SimpleUI module might need a patch update.
- `2-lang-quotes.lua` only affects `<q>` (not typographic quotes already in the HTML text).

## Screenshots

Authors and title with commas:

<img src="/screenshots/comma%201.png" width="25%"/> <img src="/screenshots/comma%202.png" width="25%"/>

Authors on separate lines:

<img src="/screenshots/newline%201.png" width="25%"/> <img src="/screenshots/newline%202.png" width="25%"/>

Authors in author view:

<img src="/screenshots/author%20view.png" width="25%"/>

## Tests

The OPF parser can be checked without KOReader:

```sh
lua5.1 tests/test_opf_parser.lua
# or: luajit tests/test_opf_parser.lua
```

For a device check, open [Crossing the Meridian](tests/fixtures/crossing-the-meridian.epub). Book information should list **Tide Tables #4**, **Harbor Almanac #2.10.1**, and **Outer Shoals**. Search your books for `Outer Shoals` with book metadata enabled to find it by its unnumbered series.

Syntax check (LuaJIT, as used by KOReader):

```sh
luajit -bl patches/*.lua
luacheck patches tests/test_opf_parser.lua
```
