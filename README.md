# koreader-patches-metadata
KOReader patches to read more metadata, and apply them to the relevant views. Compatible with SimpleUI.<br/>
AI-assisted coding.
<br/><br/>

## 2-epub-extra-metadata.lua
Extracts more metadata from epubs, and writes it to a custom file in the sidecar. Currently only extracts (because I only need/want) the following:
```
title type: subtitle
contributor types: translator, editor, illustrator, photographer
```
Only extracts from books without custom sidecar, and because it reads _all_ metadata on opening a folder (otherwise, you'd have to open the book first before it'd extract), the first time it can be SLOW. Doesn't add to anything without any of the next patches. Can be expanded to extract more, if desired.

Will only update once 20 new books or so are ready to extract, or when a new book is opened.
<br/><br/>

### 2-ui-authors-and-title.lua
**Requires 2-epub-extra-metadata.lua**<br/>
Patches native (and SimpleUI) views to inject extracted contributors (translator, editor, illustrator, photographer) in the author field.
```
Author field of The Witch's House: The Diary of Ellen:

with:    Fummy, Oguchi (Illustrator), vgperson (Translator)
Without: Fummy
```
It also uses a display title (Full Title), combining the title with the previously extracted subtitle.
```
Title field or Perfume: The Story of a Murderer:

With:    Perfume: The Story of a Murderer
Without: Perfume
```
Toggles in the patch to enable/disable (everything enabled by default) injection of subtitle, illustrator, translator. Option in Status Bar config to add Full Title to the status bar.

## 2-ui-authors-commas.lua
Comma-separated authors: Authors are separated by a comma, instead of a newline. Only newlines when overflow is required for word-wrapping.

## 2-lang-quotes.lua
_KOReader should have this build in if there's a lang tag in the element, but it didn't work for me. Might not be needed at all, further testing is necessary._<br/>
User-configurable automatic quote-tag localization (including nested) based on epub's embedded language tag. Examples:
```
LANGUAGE TAG: QUOTE, NESTED QUOTE
en-US, en-CA, en-AU: “Hello” / nested ‘…’
en-GB: ‘Hello’ / nested “…”
de, de-DE „Hallo“ / nested ‚…‘
```
Includes configurable fallback-style (default en-US). Matched case-insensitively, more specific keys win (en-GB > en).

This should be included in KOReader itself, but that supposedly only applies to lang modifiers in the tag, not based on the entire epub itself.

# Screenshots
### 2-ui-authors-with-roles.lua _with_ 2-ui-display-title-with-subtitle.lua
#### Commas:
<img src="/screenshots/comma%201.png" width="25%"/> <img src="/screenshots/comma%202.png" width="25%"/>

#### Newlines:
<img src="/screenshots/newline%201.png" width="25%"/> <img src="/screenshots/newline%202.png" width="25%"/>

#### Authors in author view:
<img src="/screenshots/author%20view.png" width="25%"/>
