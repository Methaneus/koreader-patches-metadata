--[[
  2-epub-extra-metadata.lua

  Extracts from EPUB OPF (EPUB2 + EPUB3):
    - illustrator / translator / photographer / editor
      (dc:creator & dc:contributor)
        * EPUB2: opf:role / role on the element
        * EPUB3: <meta refines="#id" property="role">trl|ill|pht|edt</meta>
    - subtitle (title-type, dc:subtitle, 2nd dc:title)

  Writes into book sidecar custom_metadata.lua → custom_props

  Does not run CoverBrowser extractBookInfo on the UI thread.
  Native covers/metadata stay CoverBrowser's background extractor.
  After that extractor (or when BookInfo / CreDocument asks), this
  patch parses the OPF once and sets custom_props._epub_extra_done.

  Folder open: scans EPUBs that are not yet marked done and parses
  OPF only, one file per UI tick.
]]

local logger = require("logger")
local DocSettings = require("docsettings")
local _ = require("gettext")

-- filepath → parsed extras (or false if OPF missing / empty extras)
local extras_cache = {}
-- filepath → true after a completed extras pass (success or give-up)
local extras_done = {}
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

local function xml_attr(tag, name)
    return tag:match(name .. '%s*=%s*"([^"]*)"')
        or tag:match(name .. "%s*=%s*'([^']*)'")
end

local function extract_text(inner)
    if not inner then return "" end
    local text = inner:gsub("<[^>]+>", "")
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
    }
end

local function read_custom_props(filepath)
    local custom_file = DocSettings:findCustomMetadataFile(filepath)
    if not custom_file then return nil end
    local s = DocSettings.openSettingsFile(custom_file)
    return s and s:readSetting("custom_props") or nil
end

local function remember_done(filepath, extra)
    extras_done[filepath] = true
    extras_cache[filepath] = extra or false
end

-- Cheap skip: memory first, then custom_metadata.lua flag (not metadata.*.lua).
local function already_done(filepath)
    if extras_done[filepath] then
        return true, extras_cache[filepath]
    end
    local c = read_custom_props(filepath)
    if c and c._epub_extra_done then
        local extra = extra_from_custom_props(c)
        remember_done(filepath, extra)
        return true, extra
    end
    return false, nil
end

local function parse_opf_extra(opf)
    local out = empty_extra()
    if not opf or opf == "" then return out end

    local people = {}
    local people_list = {}

    local function add_person(tag, rest, kind)
        local id = xml_attr(tag, "id")
        local name = extract_text(rest)
        if name == "" then return end
        local role_attr = normalize_role(xml_attr(tag, "opf:role") or xml_attr(tag, "role"))
        local person = { name = name, role = role_attr, kind = kind }
        table.insert(people_list, person)
        if id then people[id] = person end
    end

    for tag, rest in opf:gmatch("<(dc:creator[^>]*)>(.-)</dc:creator>") do
        add_person(tag, rest, "creator")
    end
    for tag, rest in opf:gmatch("<(dc:contributor[^>]*)>(.-)</dc:contributor>") do
        add_person(tag, rest, "contributor")
    end

    local function apply_role_refinement(refines, role_value)
        if not refines or not role_value then return end
        local id = refines:match("^#(.*)$") or refines
        local person = people[id]
        if not person then return end
        local role = normalize_role(role_value)
        if role then person.role = role end
    end

    for tag, rest in opf:gmatch("<(meta[^>]*)>(.-)</meta>") do
        local prop = (xml_attr(tag, "property") or ""):lower()
        if prop == "role" then
            apply_role_refinement(xml_attr(tag, "refines") or "", extract_text(rest))
        end
    end
    for tag in opf:gmatch("<meta[^>]+/?>") do
        local prop = (xml_attr(tag, "property") or xml_attr(tag, "name") or ""):lower()
        if prop == "role" then
            apply_role_refinement(xml_attr(tag, "refines") or "", xml_attr(tag, "content") or "")
        end
    end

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

    -- subtitle
    local titles_by_id = {}
    local titles_in_order = {}
    for tag, rest in opf:gmatch("<(dc:title[^>]*)>(.-)</dc:title>") do
        local id = xml_attr(tag, "id")
        local text = extract_text(rest)
        if text ~= "" then
            table.insert(titles_in_order, text)
            if id then titles_by_id[id] = text end
        end
    end

    for tag, rest in opf:gmatch("<(meta[^>]*)>(.-)</meta>") do
        local prop = (xml_attr(tag, "property") or ""):lower()
        local refines = xml_attr(tag, "refines") or ""
        local content = extract_text(rest):lower()
        if prop == "title-type" and content == "subtitle" then
            local id = refines:match("^#(.*)$") or refines
            if id and titles_by_id[id] then
                out.subtitle = titles_by_id[id]
                break
            end
        end
    end
    if not out.subtitle then
        for tag in opf:gmatch("<meta[^>]+/?>") do
            local prop = (xml_attr(tag, "property") or xml_attr(tag, "name") or ""):lower()
            local refines = xml_attr(tag, "refines") or ""
            local content = (xml_attr(tag, "content") or ""):lower()
            if (prop == "title-type" or prop == "calibre:title_type") and content == "subtitle" then
                local id = refines:match("^#(.*)$") or refines
                if id and titles_by_id[id] then
                    out.subtitle = titles_by_id[id]
                    break
                end
            end
        end
    end
    if not out.subtitle then
        for rest in opf:gmatch("<dc:subtitle[^>]*>(.-)</dc:subtitle>") do
            local text = extract_text(rest)
            if text ~= "" then out.subtitle = text break end
        end
    end
    if not out.subtitle then
        for rest in opf:gmatch("<[%w%-]+:subtitle[^>]*>(.-)</[%w%-]+:subtitle>") do
            local text = extract_text(rest)
            if text ~= "" then out.subtitle = text break end
        end
    end
    if not out.subtitle and titles_in_order[2] then
        out.subtitle = titles_in_order[2]
    end

    return out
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

local function save_extra_metadata(filepath, extra)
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
    -- Mark done even when OPF had no extra fields, so we do not re-parse forever
    custom_props._epub_extra_done = true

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
        save_extra_metadata(filepath, extra)
    end)

    extras_busy[filepath] = nil

    if not ok then
        logger.warn("epub-extra-metadata: extract failed for", filepath, err)
        -- Do not set done: a later call (e.g. after a transient I/O error) may work.
        return nil
    end

    remember_done(filepath, extra)
    return extra
end

local function apply_extra_to_props(props, extra)
    if not extra then return props end
    props = props or {}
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
    for _, k in ipairs({ "subtitle", "illustrator", "translator", "photographer", "editor" }) do
        if not seen[k] then table.insert(BookInfo.props, k) end
    end
end
if BookInfo.prop_text then
    BookInfo.prop_text.subtitle = _("Subtitle:")
    BookInfo.prop_text.illustrator = _("Illustrator(s):")
    BookInfo.prop_text.translator = _("Translator(s):")
    BookInfo.prop_text.photographer = _("Photographer(s):")
    BookInfo.prop_text.editor = _("Editor(s):")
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

if SCAN_ON_FOLDER_OPEN then
    local FileManager = require("apps/filemanager/filemanager")
    local lfs = require("libs/libkoreader-lfs")

    local function scan_folder_pending_extras(path)
        if type(path) ~= "string" or path == "" then return end
        if scan_running then return end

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
        if #list == 0 then return end

        logger.info("epub-extra-metadata: folder scan", #list, "books pending extras in", path)

        local UIManager = require("ui/uimanager")
        local i = 1
        scan_running = true

        local function step()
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
            if i <= #list then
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
