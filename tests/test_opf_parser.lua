-- Standalone tests for the OPF parser in 2-epub-extra-metadata.lua.
-- Run with: lua5.1 tests/test_opf_parser.lua   (or luajit)

local function script_dir()
    local src = debug.getinfo(1, "S").source
    if src:sub(1, 1) == "@" then
        local path = src:sub(2)
        return path:match("^(.*[/\\])") or "./"
    end
    return "./"
end

local root = script_dir() .. "../"
local patch = root .. "patches/2-epub-extra-metadata.lua"
local M = assert(loadfile(patch))()
assert(type(M) == "table" and type(M.parse_opf_extra) == "function",
    "patch did not export parse_opf_extra (logger may have loaded?)")

local failed = 0
local passed = 0

local function fail(msg)
    failed = failed + 1
    io.stderr:write("FAIL: " .. msg .. "\n")
end

local function ok(cond, msg)
    if cond then
        passed = passed + 1
    else
        fail(msg)
    end
end

local function eq(a, b, msg)
    if a == b then
        passed = passed + 1
    else
        fail(string.format("%s: expected %q, got %q", msg, tostring(b), tostring(a)))
    end
end

-- unescape
eq(M.unescape_xml("Dolce &amp; Gabbana"), "Dolce & Gabbana", "amp")
eq(M.unescape_xml("&lt;title&gt;"), "<title>", "lt/gt")
eq(M.unescape_xml("He said &quot;hi&quot;"), 'He said "hi"', "quot")
eq(M.unescape_xml("it&apos;s"), "it's", "apos")
eq(M.unescape_xml("A&#38;B"), "A&B", "decimal entity")
eq(M.unescape_xml("&#xE9;"), M.unescape_xml("&#233;"), "hex equals decimal e-acute")
ok(M.unescape_xml("&#xE9;") ~= "&#xE9;", "hex entity actually decoded")
eq(M.unescape_xml("Tom & Jerry"), "Tom & Jerry", "bare ampersand left alone")

-- EPUB2 roles + subtitle via 2nd title (conservative fallback)
local epub2 = [[
<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
    <dc:title>Perfume</dc:title>
    <dc:title>The Story of a Murderer</dc:title>
    <dc:creator opf:role="aut">Patrick Süskind</dc:creator>
    <dc:contributor opf:role="trl">John E. Woods</dc:contributor>
    <dc:contributor opf:role="ill">Some Artist</dc:contributor>
  </metadata>
</package>
]]
local r = M.parse_opf_extra(epub2)
eq(r.subtitle, "The Story of a Murderer", "epub2 conservative 2nd title")
eq(#r.translators, 1, "epub2 translator count")
eq(r.translators[1], "John E. Woods", "epub2 translator name")
eq(r.illustrators[1], "Some Artist", "epub2 illustrator")

-- A longer second title can still be a subtitle (e.g. Perfume / The Story of a Murderer)
local long_second = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>Perfume</dc:title>
  <dc:title>The Story of a Murderer</dc:title>
</package>
]]
eq(M.parse_opf_extra(long_second).subtitle, "The Story of a Murderer", "longer 2nd title still a subtitle")

-- Do not use 2nd title when a title-type exists but is not subtitle (e.g. collection)
local typed = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns="http://www.idpf.org/2007/opf">
  <dc:title id="t1">Book</dc:title>
  <dc:title id="t2">The Series</dc:title>
  <meta refines="#t1" property="title-type">main</meta>
  <meta refines="#t2" property="title-type">collection</meta>
</package>
]]
eq(M.parse_opf_extra(typed).subtitle, nil, "no fallback when title-type present")

-- EPUB3 title-type=subtitle + role refinements, unusual prefixes
local epub3 = [[
<package xmlns="http://www.idpf.org/2007/opf"
         xmlns:d="http://purl.org/dc/elements/1.1/">
  <metadata>
    <d:title id="main">The Witch&apos;s House</d:title>
    <d:title id="sub">The Diary of Ellen</d:title>
    <d:creator id="c1">Fummy</d:creator>
    <d:contributor id="c2">Oguchi</d:contributor>
    <d:contributor id="c3">vgperson</d:contributor>
    <d:contributor id="c4">Ed Ito</d:contributor>
    <d:contributor id="c5">Pat Photo</d:contributor>
    <meta refines="#sub" property="title-type">subtitle</meta>
    <meta refines="#c2" property="role">ill</meta>
    <meta refines="#c3" property="role">trl</meta>
    <meta refines="#c4" property="role">edt</meta>
    <meta refines="#c5" property="role">pht</meta>
  </metadata>
</package>
]]
r = M.parse_opf_extra(epub3)
eq(r.subtitle, "The Diary of Ellen", "epub3 title-type subtitle")
eq(r.illustrators[1], "Oguchi", "epub3 illustrator via refine")
eq(r.translators[1], "vgperson", "epub3 translator via refine")
eq(r.editors[1], "Ed Ito", "epub3 editor")
eq(r.photographers[1], "Pat Photo", "epub3 photographer")

-- title-type wins even if the 2nd title would also qualify
local both = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns="http://www.idpf.org/2007/opf">
  <dc:title id="a">Perfume</dc:title>
  <dc:title id="b">Ignored second</dc:title>
  <dc:title id="c">Real Subtitle</dc:title>
  <meta refines="#c" property="title-type">subtitle</meta>
</package>
]]
eq(M.parse_opf_extra(both).subtitle, "Real Subtitle", "title-type beats 2nd title")

-- dcterms prefix, role attribute, dc:subtitle, entities in names
local dcterms = [[
<metadata xmlns:dcterms="http://purl.org/dc/terms/" xmlns:opf="http://www.idpf.org/2007/opf">
  <dcterms:title>Main</dcterms:title>
  <dcterms:subtitle>An &amp; B</dcterms:subtitle>
  <dcterms:contributor opf:role="translator">Ren&eacute; Gros</dcterms:contributor>
</metadata>
]]
r = M.parse_opf_extra(dcterms)
eq(r.subtitle, "An & B", "dc:subtitle with amp, dcterms prefix")
ok(r.translators[1] ~= nil, "translator from dcterms+role")
ok(r.translators[1] and r.translators[1]:find("Gros", 1, true),
    "entity in translator name decoded: " .. tostring(r.translators[1]))

-- self-closing meta content= (calibre-style)
local calibre = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title id="t">Alpha</dc:title>
  <dc:title id="s">Beta</dc:title>
  <meta name="calibre:title_type" refines="#s" content="subtitle"/>
</package>
]]
eq(M.parse_opf_extra(calibre).subtitle, "Beta", "calibre title_type self-closing meta")

-- A publication can belong to different series at different positions, or at no position.
local memberships = [[
<package xmlns="http://www.idpf.org/2007/opf" xmlns:p="http://www.idpf.org/2007/opf">
  <metadata xmlns:other="urn:example:other">
    <meta name="calibre:series" content="Legacy choice"/>
    <meta id="a" property="belongs-to-collection">Lake &amp; Hill</meta>
    <meta refines="#b" property="group-position">2.10.1</meta>
    <p:meta refines="#c" property="collection-type">series</p:meta>
    <p:meta id="b" property="belongs-to-collection">Western District</p:meta>
    <meta id="c" property="belongs-to-collection">Unordered stories</meta>
    <meta refines="#b" property="collection-type">series</meta>
    <meta refines="#a" property="group-position">0</meta>
    <p:meta refines="#a" property="collection-type">series</p:meta>
    <meta refines="#c" property="belongs-to-collection" id="parent">Umbrella</meta>
    <meta refines="#parent" property="collection-type">series</meta>
    <meta id="set" property="belongs-to-collection">Boxed set</meta>
    <meta refines="#set" property="collection-type">set</meta>
    <meta id="unknown" property="belongs-to-collection">Unknown</meta>
    <other:meta refines="#unknown" property="collection-type">series</other:meta>
    <meta refines="#unknown" property="collection-type" scheme="custom:type">series</meta>
    <meta refines="#orphan" property="group-position">12</meta>
    <!-- <meta refines="#c" property="group-position">40</meta> -->
  </metadata>
  <collection role="index">
    <metadata>
      <meta id="different" property="belongs-to-collection">Resource index</meta>
      <meta property="collection-type" refines="#different">series</meta>
    </metadata>
  </collection>
</package>]]
eq(M.parse_opf_extra(memberships).epub_series, "Lake & Hill #0\nWestern District #2.10.1\nUnordered stories",
    "direct typed series in document order with independent optional positions")
eq(M.parse_opf_extra(calibre).epub_series, nil, "no additional series row for legacy-only metadata")
eq(M.parse_opf_extra([[<metadata>
    <meta id="box" property="belongs-to-collection">Box</meta>
    <meta refines="#box" property="collection-type">set</meta>
    <meta id="list" property="belongs-to-collection">Reading list</meta>
</metadata>]]).epub_series, nil, "untyped collections and sets are not series")

-- 2nd title already contained in the first should not be used
local contained = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>Perfume: The Story of a Murderer</dc:title>
  <dc:title>The Story of a Murderer</dc:title>
</package>
]]
eq(M.parse_opf_extra(contained).subtitle, nil, "2nd title already in first")

-- exactly 3 titles, no title-type: do not guess
local three = [[
<package xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>One</dc:title>
  <dc:title>Two</dc:title>
  <dc:title>Three</dc:title>
</package>
]]
eq(M.parse_opf_extra(three).subtitle, nil, "no fallback with 3 titles")

-- sig_equal
ok(M.sig_equal({ size = 10, mtime = 20 }, { size = 10, mtime = 20 }), "sig equal")
ok(not M.sig_equal({ size = 10, mtime = 20 }, { size = 11, mtime = 20 }), "sig size differs")
ok(not M.sig_equal({ size = 10, mtime = 20 }, { size = 10, mtime = 21 }), "sig mtime differs")
ok(not M.sig_equal(nil, { size = 1, mtime = 1 }), "sig nil")

-- empty / nil input
eq(M.parse_opf_extra("").subtitle, nil, "empty opf")
eq(#M.parse_opf_extra("").translators, 0, "empty translators")

print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
