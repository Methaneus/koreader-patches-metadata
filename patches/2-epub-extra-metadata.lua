--[[
  2-epub-extra-metadata.lua

  Extracts from EPUB OPF (EPUB2 + EPUB3):
    - illustrator / translator / photographer / editor
      (dc:creator & dc:contributor)
        * EPUB2: opf:role / role on the element
        * EPUB3: <meta refines="#id" property="role">trl|ill|pht|edt</meta>
    - subtitle (EPUB3 title-type=subtitle, dc:subtitle, calibre:title_type)
      A second dc:title is used only as a conservative fallback when no
      title-type (or similar) signal is present, there are exactly two
      titles, and the second looks like a subtitle.

  XML entities are unescaped. Dublin Core / meta elements are matched
  with whatever namespace prefix the OPF uses.

  Writes into book sidecar custom_metadata.lua → custom_props

  Re-parses when the EPUB file size or mtime changes (stored in
  custom_props._epub_extra_sig).

  Does not run CoverBrowser extractBookInfo on the UI thread.
  Native covers/metadata stay CoverBrowser's background extractor.
  After that extractor (or when BookInfo / CreDocument asks), this
  patch parses the OPF once and sets custom_props._epub_extra_done.

  Folder open: scans EPUBs that are not yet marked done and parses
  OPF only, one file per UI tick. A newer folder request replaces a
  scan that is still running (latest folder wins).
]]

-- =============================================================================
-- Pure helpers (no KOReader dependencies; used by standalone tests)
-- =============================================================================

local function utf8_char(n)
    if type(n) ~= "number" then return "" end
    n = math.floor(n)
    if n < 0 or n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF) then
        return ""
    end
    if n < 0x80 then
        return string.char(n)
    elseif n < 0x800 then
        return string.char(0xC0 + math.floor(n / 0x40), 0x80 + (n % 0x40))
    elseif n < 0x10000 then
        return string.char(
            0xE0 + math.floor(n / 0x1000),
            0x80 + (math.floor(n / 0x40) % 0x40),
            0x80 + (n % 0x40))
    else
        return string.char(
            0xF0 + math.floor(n / 0x40000),
            0x80 + (math.floor(n / 0x1000) % 0x40),
            0x80 + (math.floor(n / 0x40) % 0x40),
            0x80 + (n % 0x40))
    end
end

local XML_ENTITIES = {
    amp = "&",
    lt = "<",
    gt = ">",
    quot = '"',
    apos = "'",
    nbsp = string.char(0xC2, 0xA0),
}

local function unescape_xml(s)
    if type(s) ~= "string" or s == "" then return s or "" end
    s = s:gsub("&#[xX]([0-9A-Fa-f]+);", function(hex)
        return utf8_char(tonumber(hex, 16))
    end)
    s = s:gsub("&#([0-9]+);", function(dec)
        return utf8_char(tonumber(dec, 10))
    end)
    s = s:gsub("&([a-zA-Z][a-zA-Z0-9]*);", function(name)
        return XML_ENTITIES[name:lower()] or ("&" .. name .. ";")
    end)
    return s
end

local function ci(word)
    return (word:gsub("%a", function(c)
        return "[" .. c:upper() .. c:lower() .. "]"
    end))
end

local DC_NS = {
    ["http://purl.org/dc/elements/1.1/"] = true,
    ["http://purl.org/dc/elements/1.0/"] = true,
    ["http://purl.org/dc/terms/"] = true,
}

local OPF_NS = {
    ["http://www.idpf.org/2007/opf"] = true,
    ["http://openebook.org/namespaces/oeb-package/1.0/"] = true,
}

local function trim_uri(uri)
    uri = unescape_xml(uri or "")
    uri = uri:match("^%s*(.-)%s*$") or uri
    return uri:lower()
end

local function collect_namespaces(opf)
    local dc_prefixes = { dc = true, dcterms = true, dc11 = true }
    local opf_prefixes = { opf = true, epub = true }
    local default_is_dc, default_is_opf = false, false
    local saw_dc_xmlns, saw_opf_xmlns = false, false

    local function note(prefix, uri)
        uri = trim_uri(uri)
        if prefix == "" then
            if DC_NS[uri] then
                default_is_dc = true
                saw_dc_xmlns = true
            end
            if OPF_NS[uri] or uri:find("idpf.org", 1, true) then
                default_is_opf = true
                saw_opf_xmlns = true
            end
            return
        end
        prefix = prefix:lower()
        if DC_NS[uri] then
            dc_prefixes[prefix] = true
            saw_dc_xmlns = true
        end
        if OPF_NS[uri] or uri:find("idpf.org", 1, true) then
            opf_prefixes[prefix] = true
            saw_opf_xmlns = true
        end
    end

    for prefix, uri in opf:gmatch('xmlns:([%w%-]+)%s*=%s*"([^"]*)"') do
        note(prefix, uri)
    end
    for prefix, uri in opf:gmatch("xmlns:([%w%-]+)%s*=%s*'([^']*)'") do
        note(prefix, uri)
    end
    for uri in opf:gmatch('xmlns%s*=%s*"([^"]*)"') do
        note("", uri)
    end
    for uri in opf:gmatch("xmlns%s*=%s*'([^']*)'") do
        note("", uri)
    end

    return {
        dc_prefixes = dc_prefixes,
        opf_prefixes = opf_prefixes,
        default_is_dc = default_is_dc,
        default_is_opf = default_is_opf,
        saw_dc_xmlns = saw_dc_xmlns,
        saw_opf_xmlns = saw_opf_xmlns,
    }
end

local function each_element(xml, local_name, fn)
    -- Keep document order when prefixed and unprefixed elements are mixed.
    -- In particular, a self-closing calibre meta has no closing tag to consume.
    for qname, attrs, start in xml:gmatch("<([%w_.:%-]+)([^>]*)>()") do
        local prefix, name = qname:match("^([^:]+):(.+)$")
        if (name or qname):lower() == local_name and not attrs:find("/%s*$") then
            local close = xml:find("</" .. qname:gsub("(%W)", "%%%1") .. "%s*>", start)
            if close and fn(prefix or "", attrs, xml:sub(start, close - 1)) then
                return
            end
        end
    end
end

local function each_empty_or_open_tag(xml, local_name, fn)
    local name = ci(local_name)
    local pref_attrs = "<([%w%-%.]+):" .. name .. "(%s[^>]*)/?>"
    for prefix, attrs in xml:gmatch(pref_attrs) do
        fn(prefix, attrs)
    end
    local pref_bare = "<([%w%-%.]+):" .. name .. "/>"
    for prefix in xml:gmatch(pref_bare) do
        fn(prefix, "")
    end
    local un_attrs = "<" .. name .. "(%s[^>]*)/?>"
    for attrs in xml:gmatch(un_attrs) do
        fn("", attrs)
    end
    local un_bare = "<" .. name .. "/>"
    for _ in xml:gmatch(un_bare) do
        fn("", "")
    end
end

local function xml_attr(tag, name)
    if not tag or not name then return nil end
    local patt = ci(name)
    local val = tag:match(patt .. '%s*=%s*"([^"]*)"')
             or tag:match(patt .. "%s*=%s*'([^']*)'")
    if val then return unescape_xml(val) end
    return nil
end

local function extract_text(inner)
    if not inner then return "" end
    local text = inner:gsub("<[^>]+>", "")
    text = unescape_xml(text)
    text = text:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    return text
end

local function normalize_role(role)
    if not role then return nil end
    role = role:lower():match("^%s*(.-)%s*$") or ""
    role = role:gsub("^marc:relators:", "")
    if role == "ill" or role == "illustrator" then return "illustrator" end
    if role == "trl" or role == "translator" then return "translator" end
    if role == "pht" or role == "photographer" then return "photographer" end
    if role == "edt" or role == "editor" then return "editor" end
    return nil
end

local function empty_extra()
    return { illustrators = {}, translators = {}, photographers = {}, editors = {}, subtitle = nil }
end

local function extra_from_custom_props(c)
    if type(c) ~= "table" then return nil end
    local illustrators = c.illustrators
    if type(illustrators) ~= "table" then
        illustrators = {}
    end
    local translators = c.translators
    if type(translators) ~= "table" then
        translators = {}
    end
    local photographers = c.photographers
    if type(photographers) ~= "table" then
        photographers = {}
    end
    local editors = c.editors
    if type(editors) ~= "table" then
        editors = {}
    end
    return {
        illustrators = illustrators,
        translators = translators,
        photographers = photographers,
        editors = editors,
        subtitle = (type(c.subtitle) == "string" and c.subtitle ~= "") and c.subtitle or nil,
        epub_series = type(c.epub_series) == "string" and c.epub_series or nil,
    }
end

local function parse_opf_extra(opf)
    local out = empty_extra()
    if not opf or opf == "" then return out end

    opf = opf:gsub("<!%-%-.-%-%->", "")
    local ns = collect_namespaces(opf)
    -- A manifest resource or a nested OPF collection can have its own metadata.
    -- A package's metadata is its first metadata element.
    each_element(opf, "metadata", function(_, _, inner)
        opf = inner
        return true
    end)

    local function is_dc_element(prefix)
        prefix = (prefix or ""):lower()
        if prefix == "" then return ns.default_is_dc end
        if ns.dc_prefixes[prefix] then return true end
        -- Sloppy OPFs often omit xmlns; accept any prefixed DC-like element.
        if not ns.saw_dc_xmlns then return true end
        return false
    end

    local function is_meta_element(prefix)
        prefix = (prefix or ""):lower()
        if prefix == "" then return true end
        if ns.opf_prefixes[prefix] then return true end
        if not ns.saw_opf_xmlns then return true end
        return false
    end

    local people = {}
    local people_list = {}

    local function add_person(attrs, inner, kind)
        local id = xml_attr(attrs, "id")
        local name = extract_text(inner)
        if name == "" then return end
        local role_attr = normalize_role(xml_attr(attrs, "opf:role") or xml_attr(attrs, "role"))
        local person = { name = name, role = role_attr, kind = kind }
        table.insert(people_list, person)
        if id then people[id] = person end
    end

    each_element(opf, "creator", function(prefix, attrs, inner)
        if is_dc_element(prefix) then add_person(attrs, inner, "creator") end
    end)
    each_element(opf, "contributor", function(prefix, attrs, inner)
        if is_dc_element(prefix) then add_person(attrs, inner, "contributor") end
    end)

    local function apply_role_refinement(refines, role_value)
        if not refines or not role_value then return end
        local id = refines:match("^#(.*)$") or refines
        local person = people[id]
        if not person then return end
        local role = normalize_role(role_value)
        if role then person.role = role end
    end

    local collections, series, positions = {}, {}, {}
    each_element(opf, "meta", function(prefix, attrs, inner)
        if not is_meta_element(prefix) then return end
        local prop = (xml_attr(attrs, "property") or ""):lower()
        local refines = xml_attr(attrs, "refines")
        if prop == "role" or prop:match("[:%-]role$") then
            apply_role_refinement(refines or "", extract_text(inner))
        elseif prop == "belongs-to-collection" and not refines then
            local id = xml_attr(attrs, "id")
            local name = extract_text(inner)
            if id and name ~= "" then
                table.insert(collections, { id = id, name = name })
            end
        elseif refines then
            local id = refines:match("^#(.+)$")
            if id and prop == "collection-type" and not xml_attr(attrs, "scheme") then
                series[id] = extract_text(inner):lower() == "series"
            elseif id and prop == "group-position" then
                positions[id] = extract_text(inner)
            end
        end
    end)
    local lines = {}
    for _, collection in ipairs(collections) do
        if series[collection.id] then
            local position = positions[collection.id]
            local line = collection.name
            if position and position ~= "" then line = line .. " #" .. position end
            table.insert(lines, line)
        end
    end
    if #lines > 0 then out.epub_series = table.concat(lines, "\n") end
    each_empty_or_open_tag(opf, "meta", function(prefix, attrs)
        if not is_meta_element(prefix) then return end
        local prop = (xml_attr(attrs, "property") or xml_attr(attrs, "name") or ""):lower()
        if prop == "role" or prop:match("[:%-]role$") then
            apply_role_refinement(xml_attr(attrs, "refines") or "", xml_attr(attrs, "content") or "")
        end
    end)

    local seen = { illustrator = {}, translator = {}, photographer = {}, editor = {} }
    local buckets = {
        illustrator = out.illustrators,
        translator = out.translators,
        photographer = out.photographers,
        editor = out.editors,
    }
    for _, person in ipairs(people_list) do
        local bucket = buckets[person.role]
        if bucket then
            local key = person.name:lower()
            if not seen[person.role][key] then
                seen[person.role][key] = true
                table.insert(bucket, person.name)
            end
        end
    end

    local titles_by_id = {}
    local titles_in_order = {}
    each_element(opf, "title", function(prefix, attrs, inner)
        if not is_dc_element(prefix) then return end
        local id = xml_attr(attrs, "id")
        local text = extract_text(inner)
        if text ~= "" then
            table.insert(titles_in_order, text)
            if id then titles_by_id[id] = text end
        end
    end)

    local saw_title_type = false
    local function consider_title_type(prop, content, refines)
        prop = (prop or ""):lower()
        content = (content or ""):lower()
        content = content:match("^%s*(.-)%s*$") or content
        if prop == "title-type" or prop == "calibre:title_type" or prop:match("title%-type$") then
            saw_title_type = true
            if content == "subtitle" and not out.subtitle then
                local id = (refines or ""):match("^#(.*)$") or refines
                if id and titles_by_id[id] then
                    out.subtitle = titles_by_id[id]
                end
            end
        end
    end

    each_element(opf, "meta", function(prefix, attrs, inner)
        if not is_meta_element(prefix) then return end
        consider_title_type(
            xml_attr(attrs, "property") or xml_attr(attrs, "name") or "",
            extract_text(inner),
            xml_attr(attrs, "refines") or "")
    end)
    each_empty_or_open_tag(opf, "meta", function(prefix, attrs)
        if not is_meta_element(prefix) then return end
        consider_title_type(
            xml_attr(attrs, "property") or xml_attr(attrs, "name") or "",
            xml_attr(attrs, "content") or "",
            xml_attr(attrs, "refines") or "")
    end)

    if not out.subtitle then
        each_element(opf, "subtitle", function(_, _, inner)
            if out.subtitle then return end
            local text = extract_text(inner)
            if text ~= "" then out.subtitle = text end
        end)
    end

    -- Conservative fallback: 2nd dc:title is a subtitle only when there is
    -- no title-type (or similar) signal, there are exactly two titles, they
    -- differ, and the second is not already contained in the first.
    if not out.subtitle and not saw_title_type and #titles_in_order == 2 then
        local first, second = titles_in_order[1], titles_in_order[2]
        if second ~= first then
            local first_l, second_l = first:lower(), second:lower()
            if not first_l:find(second_l, 1, true) then
                out.subtitle = second
            end
        end
    end

    return out
end

local function sig_equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    return a.size == b.size and a.mtime == b.mtime
end

local EXPORT = {
    unescape_xml = unescape_xml,
    parse_opf_extra = parse_opf_extra,
    normalize_role = normalize_role,
    sig_equal = sig_equal,
    empty_extra = empty_extra,
}

-- =============================================================================
-- KOReader integration (skipped in standalone tests)
-- =============================================================================

local ok_logger, logger = pcall(require, "logger")
if not ok_logger then
    return EXPORT
end

local DocSettings = require("docsettings")
local _ = require("gettext")
local EXTRA_VERSION = 2 -- Earlier sidecars used true and did not extract series.

-- filepath → parsed extras (or false if OPF missing / empty extras)
local extras_cache = {}
-- filepath → true after a completed extras pass (success or give-up)
local extras_done = {}
-- filepath → { size, mtime } from the pass that filled extras_done
local extras_sig = {}
-- filepath → true while a pass is running (blocks re-entrant zip opens)
local extras_busy = {}

local function is_epub(file)
    if type(file) ~= "string" or file == "" then return false end
    local lower = file:lower()
    -- Longest suffix first so ".kepub.epub" wins over ".epub"
    if lower:sub(-11) == ".kepub.epub" then return true end
    if lower:sub(-6) == ".kepub" then return true end
    if lower:sub(-5) == ".epub" then return true end
    return false
end

local function get_lfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

local function file_signature(filepath)
    local lfs = get_lfs()
    if not lfs or type(filepath) ~= "string" or filepath == "" then return nil end
    local attr = lfs.attributes(filepath)
    if type(attr) ~= "table" then return nil end
    return { size = attr.size, mtime = attr.modification }
end

local function read_custom_props(filepath)
    local custom_file = DocSettings:findCustomMetadataFile(filepath)
    if not custom_file then return nil, nil end
    local s = DocSettings.openSettingsFile(custom_file)
    return s and s:readSetting("custom_props") or nil, s
end

local function remember_done(filepath, extra, sig)
    extras_done[filepath] = true
    extras_cache[filepath] = extra or false
    if sig then extras_sig[filepath] = sig end
end

local function stamp_signature(filepath, sig)
    if not sig then return end
    local custom, settings = read_custom_props(filepath)
    if not settings then
        settings = DocSettings.openSettingsFile()
        custom = {}
    end
    custom = custom or {}
    custom._epub_extra_done = EXTRA_VERSION
    custom._epub_extra_sig = { size = sig.size, mtime = sig.mtime }
    settings:saveSetting("custom_props", custom)
    pcall(function() settings:flushCustomMetadata(filepath) end)
end

-- Cheap skip: memory first, then custom_metadata.lua flag (not metadata.*.lua).
-- Re-parse when the EPUB size or mtime no longer matches the stored signature.
local function already_done(filepath)
    local sig = file_signature(filepath)

    if extras_done[filepath] then
        local cached_sig = extras_sig[filepath]
        if not sig or not cached_sig or sig_equal(sig, cached_sig) then
            return true, extras_cache[filepath]
        end
        extras_done[filepath] = nil
        extras_cache[filepath] = nil
        extras_sig[filepath] = nil
    end

    local c = read_custom_props(filepath)
    if c and c._epub_extra_done == EXTRA_VERSION then
        local stored = c._epub_extra_sig
        if not stored then
            -- Pre-signature sidecar: stamp the current file and trust the cache.
            if sig then
                stamp_signature(filepath, sig)
            end
            local extra = extra_from_custom_props(c)
            remember_done(filepath, extra, sig)
            return true, extra
        end
        if not sig or sig_equal(stored, sig) then
            local extra = extra_from_custom_props(c)
            remember_done(filepath, extra, sig or stored)
            return true, extra
        end
        -- File changed since the last extract.
        return false, nil
    end
    return false, nil
end

local function extract_named(reader, path)
    if not path or path == "" then return nil end
    local data = reader:extractToMemory(path)
    if data and data ~= "" then return data end
    -- Some archives store the same member with backslashes or a leading ./
    local alt = path:gsub("^%./", ""):gsub("/", "\\")
    if alt ~= path then
        data = reader:extractToMemory(alt)
        if data and data ~= "" then return data end
    end
    return nil
end

local function get_opf_from_epub(filepath)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    if not reader:open(filepath) then
        logger.warn("epub-extra-metadata: archive open failed:", reader.err or filepath)
        return nil
    end

    local function finish(opf)
        reader:close()
        return opf
    end

    -- Fast path: pull container.xml by name, then the OPF by name.
    -- Avoids listing every image in a large EPUB.
    local container_xml = extract_named(reader, "META-INF/container.xml")
    local opf_path
    if container_xml then
        opf_path = container_xml:match('full%-path%s*=%s*"([^"]+)"')
                or container_xml:match("full%-path%s*=%s*'([^']+)'")
        if opf_path then
            opf_path = opf_path:gsub("^%./", ""):gsub("\\", "/")
        end
    end
    if opf_path then
        local opf = extract_named(reader, opf_path)
        if opf then return finish(opf) end
    end

    -- Fallback: walk entries only until we have container.xml and/or an .opf
    local opf_candidates = {}
    local found_container = container_xml ~= nil
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local p = entry.path:gsub("\\", "/")
            if not found_container and (p == "META-INF/container.xml" or p:match("META%-INF/container%.xml$")) then
                container_xml = reader:extractToMemory(entry.path) or container_xml
                found_container = container_xml ~= nil
            elseif p:lower():match("%.opf$") then
                table.insert(opf_candidates, entry.path)
            end
            if found_container and #opf_candidates > 0 then
                break
            end
        end
    end

    if not opf_path and container_xml then
        opf_path = container_xml:match('full%-path%s*=%s*"([^"]+)"')
                or container_xml:match("full%-path%s*=%s*'([^']+)'")
        if opf_path then
            opf_path = opf_path:gsub("^%./", ""):gsub("\\", "/")
        end
    end
    if not opf_path and #opf_candidates > 0 then
        opf_path = opf_candidates[1]
    end

    if opf_path then
        local opf = extract_named(reader, opf_path)
        if opf then return finish(opf) end
        -- Last resort: match the listed zip member name exactly
        for i = 1, #opf_candidates do
            if opf_candidates[i]:gsub("\\", "/") == opf_path
                    or opf_candidates[i] == opf_path then
                opf = reader:extractToMemory(opf_candidates[i])
                if opf then return finish(opf) end
            end
        end
        if #opf_candidates > 0 then
            opf = reader:extractToMemory(opf_candidates[1])
            if opf then return finish(opf) end
        end
    end

    return finish(nil)
end

local function save_extra_metadata(filepath, extra, sig)
    if not extra then return end

    local custom_file = DocSettings:findCustomMetadataFile(filepath)
    local settings
    if custom_file then
        settings = DocSettings.openSettingsFile(custom_file)
    else
        settings = DocSettings.openSettingsFile()
    end
    if not settings then
        logger.warn("epub-extra-metadata: could not open settings for", filepath)
        return
    end

    local custom_props = settings:readSetting("custom_props") or {}

    if not settings:readSetting("doc_props") then
        local doc_settings = DocSettings:hasSidecarFile(filepath) and DocSettings:open(filepath)
        local doc_props = doc_settings and doc_settings:readSetting("doc_props") or {}
        settings:saveSetting("doc_props", doc_props)
    end

    if extra.subtitle and extra.subtitle ~= "" then
        custom_props.subtitle = extra.subtitle
    end
    if extra.illustrators and #extra.illustrators > 0 then
        custom_props.illustrator = table.concat(extra.illustrators, "; ")
        custom_props.illustrators = extra.illustrators
    end
    if extra.translators and #extra.translators > 0 then
        custom_props.translator = table.concat(extra.translators, "; ")
        custom_props.translators = extra.translators
    end
    if extra.photographers and #extra.photographers > 0 then
        custom_props.photographer = table.concat(extra.photographers, "; ")
        custom_props.photographers = extra.photographers
    end
    if extra.editors and #extra.editors > 0 then
        custom_props.editor = table.concat(extra.editors, "; ")
        custom_props.editors = extra.editors
    end
    custom_props.epub_series = extra.epub_series
    -- Mark done even when OPF had no extra fields, so we do not re-parse forever
    custom_props._epub_extra_done = EXTRA_VERSION
    if sig then
        custom_props._epub_extra_sig = { size = sig.size, mtime = sig.mtime }
    end

    settings:saveSetting("custom_props", custom_props)
    local ok = settings:flushCustomMetadata(filepath)
    if ok then
        logger.info("epub-extra-metadata: saved", filepath,
            "subtitle=", tostring(custom_props.subtitle),
            "translator=", tostring(custom_props.translator),
            "illustrator=", tostring(custom_props.illustrator),
            "photographer=", tostring(custom_props.photographer),
            "editor=", tostring(custom_props.editor))
    else
        logger.warn("epub-extra-metadata: flushCustomMetadata failed for", filepath)
    end
end

local function extract_and_cache(filepath)
    if not is_epub(filepath) then return end
    if extras_busy[filepath] then return extras_cache[filepath] end

    local done, cached = already_done(filepath)
    if done then return cached or nil end

    extras_busy[filepath] = true

    local extra
    local sig = file_signature(filepath)
    local ok, err = pcall(function()
        local opf = get_opf_from_epub(filepath)
        if not opf then
            logger.warn("epub-extra-metadata: no OPF for", filepath)
            extra = empty_extra()
        else
            extra = parse_opf_extra(opf)
            logger.info("epub-extra-metadata: parsed", filepath,
                "subtitle=", tostring(extra.subtitle),
                "translators=", #extra.translators,
                "illustrators=", #extra.illustrators,
                "photographers=", #extra.photographers,
                "editors=", #extra.editors)
        end
        save_extra_metadata(filepath, extra, sig)
    end)

    extras_busy[filepath] = nil

    if not ok then
        logger.warn("epub-extra-metadata: extract failed for", filepath, err)
        -- Do not set done: a later call (e.g. after a transient I/O error) may work.
        return nil
    end

    remember_done(filepath, extra, sig)
    return extra
end

local function apply_extra_to_props(props, extra)
    if not extra then return props end
    props = props or {}
    props.epub_series = extra.epub_series
    if extra.subtitle then props.subtitle = extra.subtitle end
    if extra.illustrators and #extra.illustrators > 0 then
        props.illustrator = table.concat(extra.illustrators, "; ")
    end
    if extra.translators and #extra.translators > 0 then
        props.translator = table.concat(extra.translators, "; ")
    end
    if extra.photographers and #extra.photographers > 0 then
        props.photographer = table.concat(extra.photographers, "; ")
    end
    if extra.editors and #extra.editors > 0 then
        props.editor = table.concat(extra.editors, "; ")
    end
    return props
end

local function get_bookinfomanager()
    local ok, BIM = pcall(require, "bookinfomanager")
    if ok and BIM then return BIM end
    ok, BIM = pcall(require, "plugins/coverbrowser.koplugin/bookinfomanager")
    if ok and BIM then return BIM end
    return nil
end

-- ---------- BookInfo / CreDocument hooks ----------

local BookInfo = require("apps/filemanager/filemanagerbookinfo")
local orig_getDocProps = BookInfo.getDocProps
function BookInfo:getDocProps(file, book_props, no_open_document)
    local props = orig_getDocProps(self, file, book_props, no_open_document)
    if is_epub(file) then
        local ok, extra = pcall(extract_and_cache, file)
        if ok then
            props = apply_extra_to_props(props, extra)
        end
    end
    return props
end

local CreDocument = require("document/credocument")
local orig_getProps = CreDocument.getProps
function CreDocument:getProps()
    local props = orig_getProps(self)
    if self.file and is_epub(self.file) then
        local ok, extra = pcall(extract_and_cache, self.file)
        if ok then
            props = apply_extra_to_props(props, extra)
        end
    end
    return props
end

if BookInfo.props then
    local seen = {}
    for _, k in ipairs(BookInfo.props) do seen[k] = true end
    for _, k in ipairs({ "subtitle", "illustrator", "translator", "photographer", "editor", "epub_series" }) do
        if not seen[k] then table.insert(BookInfo.props, k) end
    end
end
if BookInfo.prop_text then
    BookInfo.prop_text.subtitle = _("Subtitle:")
    BookInfo.prop_text.illustrator = _("Illustrator(s):")
    BookInfo.prop_text.translator = _("Translator(s):")
    BookInfo.prop_text.photographer = _("Photographer(s):")
    BookInfo.prop_text.editor = _("Editor(s):")
    BookInfo.prop_text.epub_series = _("EPUB series:")
end

-- ---------- CoverBrowser hooks ----------
-- getBookInfo is called for every visible tile. Do not open the EPUB there.
-- extractBookInfo runs in CoverBrowser's background subprocess: parse OPF then.

local function patch_bookinfomanager()
    local BookInfoManager = get_bookinfomanager()
    if not BookInfoManager then return end
    if BookInfoManager._epub_extra_patched then return end
    BookInfoManager._epub_extra_patched = true

    if BookInfoManager.extractBookInfo then
        local orig = BookInfoManager.extractBookInfo
        function BookInfoManager.extractBookInfo(self, filepath, ...)
            local ret = orig(self, filepath, ...)
            if filepath then
                pcall(extract_and_cache, filepath)
            end
            return ret
        end
    end
end
pcall(patch_bookinfomanager)

local userpatch = require("userpatch")
if userpatch.registerPatchPluginFunc then
    userpatch.registerPatchPluginFunc("coverbrowser", function()
        pcall(patch_bookinfomanager)
    end)
end

-- ---------- Folder open: OPF extras only, books not yet marked done ----------

local SCAN_ON_FOLDER_OPEN = true
local SCAN_MAX_FILES = 20
local SCAN_YIELD_EVERY = 1

local scan_running = false
local scan_pending_path = nil

if SCAN_ON_FOLDER_OPEN then
    local FileManager = require("apps/filemanager/filemanager")
    local lfs = require("libs/libkoreader-lfs")

    local function scan_folder_pending_extras(path)
        if type(path) ~= "string" or path == "" then return end
        if scan_running then
            -- Latest folder wins; the running scan switches on its next tick.
            scan_pending_path = path
            return
        end

        local list = {}
        local ok, iter, dir_obj = pcall(lfs.dir, path)
        if not ok then return end
        for name in iter, dir_obj do
            if name ~= "." and name ~= ".." then
                local full = path .. "/" .. name
                if is_epub(full) and not extras_done[full] then
                    local attr = lfs.attributes(full, "mode")
                    if attr == "file" then
                        local done = already_done(full)
                        if not done then
                            table.insert(list, full)
                            if #list >= SCAN_MAX_FILES then break end
                        end
                    end
                end
            end
        end
        if #list == 0 then
            -- Still honour a folder that was queued while we looked at this one.
            if scan_pending_path then
                local next_path = scan_pending_path
                scan_pending_path = nil
                scan_folder_pending_extras(next_path)
            end
            return
        end

        logger.info("epub-extra-metadata: folder scan", #list, "books pending extras in", path)

        local UIManager = require("ui/uimanager")
        local i = 1
        scan_running = true

        local function step()
            if scan_pending_path then
                local next_path = scan_pending_path
                scan_pending_path = nil
                scan_running = false
                logger.info("epub-extra-metadata: folder scan superseded, switching to", next_path)
                scan_folder_pending_extras(next_path)
                return
            end
            if i > #list then
                scan_running = false
                logger.info("epub-extra-metadata: folder scan done")
                return
            end
            local fp = list[i]
            i = i + 1
            if not extras_busy[fp] and not extras_done[fp] then
                pcall(extract_and_cache, fp)
            end
            if i <= #list or scan_pending_path then
                if SCAN_YIELD_EVERY <= 1 or (i % SCAN_YIELD_EVERY) == 0 then
                    UIManager:nextTick(step)
                else
                    step()
                end
            else
                scan_running = false
                logger.info("epub-extra-metadata: folder scan done")
            end
        end

        UIManager:nextTick(step)
    end

    if FileManager.showFiles and not FileManager._epub_extra_scan_hook then
        local orig_showFiles = FileManager.showFiles
        function FileManager:showFiles(path, ...)
            local ret = orig_showFiles(self, path, ...)
            local UIManager = require("ui/uimanager")
            UIManager:nextTick(function()
                pcall(scan_folder_pending_extras, path)
            end)
            return ret
        end
        FileManager._epub_extra_scan_hook = true
    end

    -- showFiles only constructs FM. Later folder moves use changeToPath.
    local ok_fc, FileChooser = pcall(require, "ui/widget/filechooser")
    if ok_fc and FileChooser and FileChooser.changeToPath and not FileChooser._epub_extra_scan_hook then
        local orig_change = FileChooser.changeToPath
        function FileChooser:changeToPath(path, ...)
            local ret = orig_change(self, path, ...)
            local folder = path
            if type(folder) ~= "string" or folder == "" then
                folder = self.path
            end
            local UIManager = require("ui/uimanager")
            UIManager:nextTick(function()
                pcall(scan_folder_pending_extras, folder)
            end)
            return ret
        end
        FileChooser._epub_extra_scan_hook = true
    end
end

logger.info("epub-extra-metadata: patch loaded")

return EXPORT
