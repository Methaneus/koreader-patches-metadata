--[[
  2-ui-authors-and-title.lua

  Library display of fields written by 2-epub-extra-metadata.lua:
    - authors + illustrator / translator / photographer / editor
      (one person per line)
    - Title: Subtitle (optional)

  Display-only: role-suffixed authors and "Title: Subtitle" are computed
  in memory and are not written to custom_props.authors / custom_props.title.
  A one-time migration restores any values this patch previously stored
  there (identified via _plain_authors / _plain_title).

  Identity / author-browse always uses newlines between people.
  Comma-separated card labels live in 2-ui-authors-commas.lua.

  Status bar:
    - "Book title" stays the regular title.
    - "Full title" is a separate item (Title: Subtitle when enabled).
]]

local logger = require("logger")
local DocSettings = require("docsettings")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local gettext = require("gettext")
-- Do not bind gettext to `_`: `for _, i in ipairs` would shadow it.

-- =============================================================================
-- OPTIONS
-- =============================================================================

local OPTIONS = {
    -- Person roles go into the author identity (newlines).
    -- The subtitle row only controls Title: Subtitle, not author lines.
    roles = {
        {
            enabled     = true,
            id          = "illustrator",
            label       = gettext("Illustrator"),
            custom_keys = { "illustrators", "illustrator" },
        },
        {
            enabled     = true,
            id          = "translator",
            label       = gettext("Translator"),
            custom_keys = { "translators", "translator" },
        },
        {
            enabled     = true,
            id          = "photographer",
            label       = gettext("Photographer"),
            custom_keys = { "photographers", "photographer" },
        },
        {
            enabled     = true,
            id          = "editor",
            label       = gettext("Editor"),
            custom_keys = { "editors", "editor" },
        },
        {
            enabled     = true,
            id          = "subtitle",
            label       = gettext("Subtitle"),
            custom_keys = { "subtitle" },
        },
    },

    -- Where combined title is injected (ignored if subtitle row is disabled)
    use_full_title_in_library      = true,
    use_full_title_in_coverbrowser = true,
    use_full_title_in_simpleui     = true,
}

local TITLE_SEPARATOR = ": "

local function shallow_copy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do
        c[k] = v
    end
    return c
end

local function role_spec(id)
    for i = 1, #OPTIONS.roles do
        local r = OPTIONS.roles[i]
        if r.id == id then return r end
    end
    return nil
end

local function role_enabled(id)
    local r = role_spec(id)
    return r and r.enabled and true or false
end

local function person_roles()
    local out = {}
    for i = 1, #OPTIONS.roles do
        local r = OPTIONS.roles[i]
        if r.enabled and r.id ~= "subtitle" then
            out[#out + 1] = r
        end
    end
    return out
end

-- =============================================================================
-- Sidecar (read custom_metadata.lua; display values are not written back)
-- =============================================================================

-- filepath → custom_props. Re-read from disk until extras has marked done.
local custom_cache = {}
-- filepath → true after a legacy display-metadata migration attempt
local migrated = {}
-- Assigned later, once identity/title helpers exist.
local migrate_legacy_display_props

local function read_custom_from_disk(filepath)
    if not filepath then return {}, nil end
    local ok, custom_file = pcall(DocSettings.findCustomMetadataFile, DocSettings, filepath)
    if not ok or not custom_file then return {}, nil end
    local ok2, settings = pcall(DocSettings.openSettingsFile, custom_file)
    if not ok2 or not settings then return {}, nil end
    return settings:readSetting("custom_props") or {}, settings
end

local function read_custom_props(filepath)
    if not filepath then return {} end
    if migrate_legacy_display_props then
        migrate_legacy_display_props(filepath)
    end
    local cached = custom_cache[filepath]
    if cached and cached._epub_extra_done then
        return cached
    end
    local custom = read_custom_from_disk(filepath)
    custom_cache[filepath] = custom
    return custom
end

-- =============================================================================
-- Name lists
-- =============================================================================

local function trim(s)
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function word_count(s)
    local n = 0
    for _ in s:gmatch("%S+") do n = n + 1 end
    return n
end

-- "Jane Doe, John Smith"     → two authors
-- "Doe, Jane"                → one author (Last, First)
-- "Doe, Jane, Smith, John"   → two authors (Last, First pairs)
local function split_comma_names(chunk)
    local tokens = {}
    for t in (chunk .. ","):gmatch("(.-),") do
        t = trim(t)
        if t ~= "" then tokens[#tokens + 1] = t end
    end
    if #tokens <= 1 then
        return tokens
    end
    local multiword, single = 0, 0
    for i = 1, #tokens do
        if word_count(tokens[i]) >= 2 then
            multiword = multiword + 1
        else
            single = single + 1
        end
    end
    if multiword == #tokens then
        return tokens
    end
    if single == #tokens and #tokens % 2 == 0 then
        local paired = {}
        for i = 1, #tokens, 2 do
            paired[#paired + 1] = tokens[i] .. ", " .. tokens[i + 1]
        end
        return paired
    end
    return { chunk }
end

local function split_authors(s)
    if not s or s == "" then return {} end
    if type(s) == "table" then
        local out = {}
        for i = 1, #s do
            local n = trim(s[i])
            if n ~= "" then out[#out + 1] = n end
        end
        return out
    end
    s = tostring(s):gsub("\r\n", "\n")
    s = s:gsub("%s+[Aa][Nn][Dd]%s+", "\n")
    s = s:gsub("%s+&%s+", "\n")
    s = s:gsub(";", "\n")
    if s:find("\n", 1, true) then
        local chunks = {}
        for chunk in (s .. "\n"):gmatch("(.-)\n") do
            chunk = trim(chunk)
            if chunk ~= "" then
                local parts = split_comma_names(chunk)
                for i = 1, #parts do
                    chunks[#chunks + 1] = parts[i]
                end
            end
        end
        return chunks
    end
    return split_comma_names(trim(s))
end

local function strip_role_suffix(name)
    return (name:gsub("%s*%(%s*[^)]+%)%s*$", ""))
end

local function list_from_custom(custom, keys)
    if not custom then return {} end
    local out = {}
    for i = 1, #keys do
        local v = custom[keys[i]]
        if type(v) == "table" then
            for j = 1, #v do
                local n = tostring(v[j]):gsub("^%s+", ""):gsub("%s+$", "")
                if n ~= "" then out[#out + 1] = n end
            end
        elseif type(v) == "string" and v ~= "" then
            local parts = split_authors(v)
            for j = 1, #parts do
                out[#out + 1] = parts[j]
            end
        end
        if #out > 0 then break end
    end
    return out
end

local function join_identity(names)
    return table.concat(names, "\n")
end

local function build_identity_list(filepath, authors, custom)
    custom = custom or read_custom_props(filepath)
    local seen = {}
    local names = {}

    local plain = custom._plain_authors
    if (not plain or plain == "") and authors then
        plain = authors
    end
    local split = split_authors(plain or authors or "")
    for i = 1, #split do
        local core = strip_role_suffix(split[i])
        local key = core:lower()
        if not seen[key] then
            seen[key] = true
            names[#names + 1] = core
        end
    end

    local roles = person_roles()
    for r = 1, #roles do
        local role = roles[r]
        local role_names = list_from_custom(custom, role.custom_keys)
        for i = 1, #role_names do
            local core = strip_role_suffix(role_names[i])
            local labelled = core .. " (" .. role.label .. ")"
            local key = core:lower()
            if not seen[key] then
                seen[key] = true
                names[#names + 1] = labelled
            else
                local rkey = labelled:lower()
                if not seen[rkey] then
                    seen[rkey] = true
                    names[#names + 1] = labelled
                end
            end
        end
    end
    return names, custom, plain
end

local function get_bookinfomanager()
    local ok, BIM = pcall(require, "bookinfomanager")
    if ok and BIM then return BIM end
    ok, BIM = pcall(require, "plugins/coverbrowser.koplugin/bookinfomanager")
    if ok and BIM then return BIM end
    return nil
end

local function write_bookinfo_authors(filepath, identity)
    if not filepath or not identity then return end
    local BIM = get_bookinfomanager()
    if BIM and BIM.setBookInfoProperties then
        pcall(BIM.setBookInfoProperties, BIM, filepath, { authors = identity })
    end
end

-- filepath → { identity = "...", extras_done = bool }
local _applied = {}

local function apply_authors(filepath, authors)
    if not filepath then return authors end
    local custom_now = read_custom_props(filepath)
    local extras_done = custom_now._epub_extra_done and true or false
    local prev = _applied[filepath]
    if prev and prev.extras_done == extras_done then
        return prev.identity
    end

    local names = build_identity_list(filepath, authors)
    if #names == 0 then return authors end
    local identity = join_identity(names)
    _applied[filepath] = { identity = identity, extras_done = extras_done }

    -- Display-only: do not persist identity into custom_props.authors
    -- or CoverBrowser's authors column.
    return identity
end

-- =============================================================================
-- Title helpers
-- =============================================================================

local function combine_title(title, subtitle)
    if not title or title == "" then return title or "" end
    if not subtitle or subtitle == "" then return title end
    local suffix = TITLE_SEPARATOR .. subtitle
    if title:sub(-#suffix) == suffix then return title end
    return title .. suffix
end

-- Restore official custom_props.authors / .title if this patch previously
-- overwrote them. Only touch values we can identify as our own (the marker
-- keys _plain_authors / _plain_title, and a current value that still matches
-- the plain original or the combined display string we would have written).
-- A later user edit of authors/title is left alone; the marker is still dropped.
migrate_legacy_display_props = function(filepath)
    if not filepath or migrated[filepath] then return end
    migrated[filepath] = true

    local custom, settings = read_custom_from_disk(filepath)
    if not settings or type(custom) ~= "table" then
        custom_cache[filepath] = custom or {}
        return
    end
    if custom._plain_authors == nil and custom._plain_title == nil then
        custom_cache[filepath] = custom
        return
    end

    local changed = false
    local doc_props = settings:readSetting("doc_props")
    if type(doc_props) ~= "table" then doc_props = {} end

    if custom._plain_authors ~= nil then
        local plain = custom._plain_authors
        local current = custom.authors
        local names = build_identity_list(filepath, plain, custom)
        local ours = join_identity(names)
        if current == nil or current == "" or current == plain or current == ours then
            if type(plain) == "string" and plain ~= "" then
                if doc_props.authors == plain then
                    custom.authors = nil
                else
                    custom.authors = plain
                end
                write_bookinfo_authors(filepath, plain)
            else
                custom.authors = nil
            end
        end
        custom._plain_authors = nil
        changed = true
    end

    if custom._plain_title ~= nil then
        local plain = custom._plain_title
        local current = custom.title
        local combined = combine_title(plain, custom.subtitle)
        if current == nil or current == "" or current == plain or current == combined then
            if type(plain) == "string" and plain ~= "" then
                if doc_props.title == plain then
                    custom.title = nil
                else
                    custom.title = plain
                end
            else
                custom.title = nil
            end
        end
        custom._plain_title = nil
        changed = true
    end

    if changed then
        settings:saveSetting("custom_props", custom)
        pcall(function() settings:flushCustomMetadata(filepath) end)
        logger.info("authors-and-title: migrated legacy display metadata for", filepath)
    end
    custom_cache[filepath] = custom
end

local function subtitle_of(filepath, custom)
    if not role_enabled("subtitle") then return nil end
    custom = custom or read_custom_props(filepath)
    local s = custom.subtitle
    if type(s) == "string" then
        s = s:match("^%s*(.-)%s*$")
        if s ~= "" then return s end
    end
    return nil
end

local function plain_title_of(filepath, current_title, custom)
    custom = custom or read_custom_props(filepath)
    if custom._plain_title and custom._plain_title ~= "" then
        return custom._plain_title
    end
    local t = current_title
    local sub = custom.subtitle
    if t and sub and sub ~= "" then
        local suffix = TITLE_SEPARATOR .. sub
        if t:sub(-#suffix) == suffix then
            t = t:sub(1, -#suffix - 1)
        end
    end
    if t and t ~= "" then return t end
    if filepath then
        return filemanagerutil.splitFileNameType(filepath)
    end
    return ""
end

local function full_title_for(filepath, current_title, _persist_for_simpleui)
    if not role_enabled("subtitle") then
        return current_title
    end
    local custom = read_custom_props(filepath)
    local sub = subtitle_of(filepath, custom)
    local plain = plain_title_of(filepath, current_title, custom)
    if not sub then
        return current_title or plain
    end
    -- _persist_for_simpleui is accepted for call-site compatibility but is
    -- ignored: combined title is display-only and is not written to
    -- custom_props.title. Hooks already inject it into SimpleUI views.
    local combined = combine_title(plain, sub)
    return combined
end

local function apply_titles_to_props(props, filepath, persist_simpleui)
    if not props or not filepath then return props end
    local custom = read_custom_props(filepath)
    local plain = plain_title_of(filepath, props.title, custom)
    if plain and plain ~= "" then
        props.display_title = plain
    end
    if role_enabled("subtitle") and OPTIONS.use_full_title_in_library then
        props.full_title = full_title_for(filepath, props.title, persist_simpleui)
    end
    return props
end

-- =============================================================================
-- BookInfo
-- =============================================================================

local ok_bi, BookInfo = pcall(require, "apps/filemanager/filemanagerbookinfo")
if ok_bi and BookInfo then
    if BookInfo.extendProps and not BookInfo._authors_title_patched then
        local orig = BookInfo.extendProps
        function BookInfo.extendProps(props, filepath)
            props = orig(props, filepath) or props or {}
            if filepath then
                props.authors = apply_authors(filepath, props.authors)
                apply_titles_to_props(props, filepath, false)
            end
            return props
        end
        BookInfo._authors_title_patched = true
    end
    if BookInfo.getDocProps and not BookInfo._authors_title_gdp then
        local orig = BookInfo.getDocProps
        function BookInfo.getDocProps(self, file, book_props, no_open_document)
            local props = orig(self, file, book_props, no_open_document)
            if type(props) == "table" then
                local fp = file
                if type(fp) ~= "string" and self and self.file then fp = self.file end
                if type(fp) == "string" then
                    props = shallow_copy(props)
                    props.authors = apply_authors(fp, props.authors)
                    apply_titles_to_props(props, fp, false)
                end
            end
            return props
        end
        BookInfo._authors_title_gdp = true
    end
end

-- =============================================================================
-- CoverBrowser
-- =============================================================================

local function patch_bim()
    local BIM = get_bookinfomanager()
    if not BIM or BIM._authors_title_patched then return end
    BIM._authors_title_patched = true

    if BIM.getBookInfo then
        local orig = BIM.getBookInfo
        function BIM.getBookInfo(self, filepath, ...)
            local info = orig(self, filepath, ...)
            if type(info) == "table" and filepath then
                -- Copy so we do not mutate CoverBrowser's cached row.
                info = shallow_copy(info)
                info.authors = apply_authors(filepath, info.authors)
                if role_enabled("subtitle") and OPTIONS.use_full_title_in_coverbrowser then
                    info.title = full_title_for(filepath, info.title, false) or info.title
                end
            end
            return info
        end
    end
    if BIM.getDocProps then
        local orig = BIM.getDocProps
        function BIM.getDocProps(self, filepath, ...)
            local props = orig(self, filepath, ...)
            if type(props) == "table" and filepath then
                props = shallow_copy(props)
                props.authors = apply_authors(filepath, props.authors)
                if role_enabled("subtitle") and OPTIONS.use_full_title_in_coverbrowser then
                    props.title = full_title_for(filepath, props.title, false) or props.title
                end
            end
            return props
        end
    end
end
pcall(patch_bim)

-- =============================================================================
-- SimpleUI
-- =============================================================================

local function patch_metadata_source(mod, name)
    if type(mod) ~= "table" or not mod.getMatchingFiles or mod._authors_title_ms then
        return
    end
    mod._authors_title_ms = true
    local orig = mod.getMatchingFiles
    function mod.getMatchingFiles(...)
        local files = orig(...)
        if type(files) ~= "table" then return files end
        for i = 1, #files do
            local row = files[i]
            local fp = row.fullpath or row.file or row.filepath
            if fp then
                if row.authors then
                    row.authors = apply_authors(fp, row.authors)
                end
                if row.title and role_enabled("subtitle") and OPTIONS.use_full_title_in_simpleui then
                    row.title = full_title_for(fp, row.title, false) or row.title
                end
            end
        end
        return files
    end
    logger.info("authors-and-title: patched getMatchingFiles in", tostring(name))
end

local function patch_get_book_data(mod, name)
    if type(mod) ~= "table" or type(mod.getBookData) ~= "function" then return false end
    if mod._authors_title_patched then return true end
    local orig = mod.getBookData
    function mod.getBookData(filepath, prefetched, ...)
        local data = orig(filepath, prefetched, ...)
        if type(data) ~= "table" then return data end
        local fp = filepath
        if type(fp) ~= "string" then
            fp = data.file or data.filepath or data.path
        end
        if fp then
            data.authors = apply_authors(fp, data.authors)
            if role_enabled("subtitle") and OPTIONS.use_full_title_in_simpleui then
                local combined = full_title_for(fp, data.title, true)
                if combined and combined ~= "" then
                    data.title = combined
                end
            end
        end
        return data
    end
    mod._authors_title_patched = true
    logger.info("authors-and-title: patched getBookData in", name or "?")
    return true
end

local function patch_simpleui()
    local patched = false
    for name, mod in pairs(package.loaded) do
        if type(name) == "string" and type(mod) == "table" then
            if name:find("sui_metadata_source", 1, true)
                    or name:find("metadata_source", 1, true) then
                patch_metadata_source(mod, name)
            end
            if name:find("books_shared", 1, true) or name:find("simpleui", 1, true) then
                if patch_get_book_data(mod, name) then patched = true end
            end
        end
    end
    for _, path in ipairs({
        "modules/module_books_shared",
        "plugins/simpleui.koplugin/modules/module_books_shared",
    }) do
        local ok, mod = pcall(require, path)
        if ok and patch_get_book_data(mod, path) then patched = true end
    end
    pcall(function()
        local PluginLoader = require("pluginloader")
        local inst = PluginLoader:getPluginInstance("simpleui")
        if inst and inst.SH and patch_get_book_data(inst.SH, "simpleui.SH") then
            patched = true
        end
    end)
    for _, req in ipairs({
        "features/library/sui_metadata_source",
        "plugins/simpleui.koplugin/features/library/sui_metadata_source",
    }) do
        local ok_ms, ms = pcall(require, req)
        if ok_ms then patch_metadata_source(ms, req) end
    end
    return patched
end
pcall(patch_simpleui)

-- =============================================================================
-- Status bar: keep Book title plain, add Full title
-- =============================================================================

local ReaderFooter = require("apps/reader/modules/readerfooter")

ReaderFooter.default_settings = ReaderFooter.default_settings or {}
if ReaderFooter.default_settings.book_full_title == nil then
    ReaderFooter.default_settings.book_full_title = false
end
if ReaderFooter.default_settings.book_full_title_max_width_pct == nil then
    ReaderFooter.default_settings.book_full_title_max_width_pct =
        ReaderFooter.default_settings.book_title_max_width_pct or 30
end

local orig_book_title_gen = ReaderFooter.textGeneratorMap and ReaderFooter.textGeneratorMap.book_title
if ReaderFooter.textGeneratorMap then
    ReaderFooter.textGeneratorMap.book_title = function(footer)
        local filepath = footer.ui and footer.ui.document and footer.ui.document.file
        local current = footer.ui and footer.ui.doc_props and
            (footer.ui.doc_props.title or footer.ui.doc_props.display_title)
        local text = plain_title_of(filepath, current)
        if (not text or text == "") and orig_book_title_gen then
            return orig_book_title_gen(footer)
        end
        return footer:getFittedText(text, footer.settings.book_title_max_width_pct)
    end

    ReaderFooter.textGeneratorMap.book_full_title = function(footer)
        local filepath = footer.ui and footer.ui.document and footer.ui.document.file
        local current = footer.ui and footer.ui.doc_props and
            (footer.ui.doc_props.title or footer.ui.doc_props.display_title)
        local text
        if role_enabled("subtitle") then
            text = full_title_for(filepath, current, false)
        else
            text = plain_title_of(filepath, current)
        end
        return footer:getFittedText(text, footer.settings.book_full_title_max_width_pct
            or footer.settings.book_title_max_width_pct)
    end
end

local orig_textOptionTitles = ReaderFooter.textOptionTitles
function ReaderFooter:textOptionTitles(option)
    if option == "book_full_title" then
        return gettext("Full title")
    end
    return orig_textOptionTitles(self, option)
end

local orig_set_mode_index = ReaderFooter.set_mode_index
function ReaderFooter:set_mode_index()
    orig_set_mode_index(self)
    local found, title_at = false, nil
    for i, name in ipairs(self.mode_index) do
        if name == "book_full_title" then found = true end
        if name == "book_title" then title_at = i end
    end
    if not found then
        local insert_at = title_at and (title_at + 1) or (#self.mode_index + 1)
        table.insert(self.mode_index, insert_at, "book_full_title")
        self.mode_nb = (self.mode_nb or #self.mode_index) + 1
        if self.mode_list then
            for i = 0, #self.mode_index do
                if self.mode_index[i] then
                    self.mode_list[self.mode_index[i]] = i
                end
            end
        end
    end
end

local function item_label(item)
    if type(item) ~= "table" then return nil end
    if type(item.text) == "string" and item.text ~= "" then return item.text end
    if type(item.text_func) == "function" then
        local ok, label = pcall(item.text_func, item)
        if ok and type(label) == "string" then return label end
    end
    return nil
end

local function label_is(label, ...)
    if type(label) ~= "string" then return false end
    local low = label:lower()
    for i = 1, select("#", ...) do
        local want = select(i, ...)
        if want and (label == want or low:find(tostring(want):lower(), 1, true)) then
            return true
        end
    end
    return false
end

local function list_already_has_full_title(list)
    for i = 1, #list do
        if list[i] and list[i]._is_full_title_item then return true end
    end
    return false
end

local function make_full_title_toggle(footer)
    return {
        _is_full_title_item = true,
        text = gettext("Full title"),
        text_func = function()
            return gettext("Full title")
        end,
        help_text = gettext("Title: Subtitle when a subtitle exists, otherwise the regular title."),
        checked_func = function()
            return footer.settings and footer.settings.book_full_title == true
        end,
        callback = function()
            footer.settings.book_full_title = not footer.settings.book_full_title
            if footer.set_has_no_mode then pcall(footer.set_has_no_mode, footer) end
            if footer.updateFooterTextGenerator then pcall(footer.updateFooterTextGenerator, footer) end
            if footer.refreshFooter then
                pcall(footer.refreshFooter, footer, true)
            elseif footer.onUpdateFooter then
                pcall(footer.onUpdateFooter, footer, true)
            end
        end,
    }
end

local function closed_option(item)
    if type(item) ~= "table" then return nil end
    local fn = item.checked_func or item.text_func
    if type(fn) ~= "function" then return nil end
    if not debug or type(debug.getupvalue) ~= "function" then
        if not ReaderFooter._full_title_upvalue_warned then
            ReaderFooter._full_title_upvalue_warned = true
            logger.warn("authors-and-title: debug.getupvalue is unavailable; "
                .. "Full title menu insert will use item labels only")
        end
        return nil
    end
    local ok, result = pcall(function()
        local i = 1
        while true do
            local name, val = debug.getupvalue(fn, i)
            if not name then return nil end
            if name == "option" and type(val) == "string" then return val end
            i = i + 1
        end
    end)
    if not ok then
        if not ReaderFooter._full_title_upvalue_warned then
            ReaderFooter._full_title_upvalue_warned = true
            logger.warn("authors-and-title: could not inspect footer menu upvalues:", result)
        end
        return nil
    end
    return result
end

local function inject_into_item_list(list, footer)
    if type(list) ~= "table" or list_already_has_full_title(list) then
        return list_already_has_full_title(list)
    end
    local book_i, chapter_i, nested = nil, nil, 0
    for i, item in ipairs(list) do
        if item and (item.sub_item_table or item.sub_item_table_func) then
            nested = nested + 1
        end
        local opt = closed_option(item)
        local lab = item_label(item)
        if opt == "book_title" or label_is(lab, gettext("Book title"), "Book title") then
            book_i = i
        end
        if opt == "book_chapter" or label_is(lab, gettext("Chapter title"), "Chapter title") then
            chapter_i = i
        end
    end
    if nested > 0 then return false end
    if not book_i and not chapter_i then return false end
    local at = book_i and (book_i + 1) or chapter_i
    table.insert(list, at, make_full_title_toggle(footer))
    return true
end

local walk_menu_tree
local function wrap_sub_func(item, footer)
    if type(item) ~= "table" or type(item.sub_item_table_func) ~= "function" then return end
    if item._full_title_wrapped then return end
    local orig_fn = item.sub_item_table_func
    item.sub_item_table_func = function(...)
        local t = orig_fn(...)
        walk_menu_tree(t, footer, {})
        return t
    end
    item._full_title_wrapped = true
end

walk_menu_tree = function(node, footer, seen)
    if type(node) ~= "table" then return false end
    seen = seen or {}
    if seen[node] then return false end
    seen[node] = true

    local injected = inject_into_item_list(node, footer)

    for _, item in ipairs(node) do
        if type(item) == "table" then
            if type(item.sub_item_table) == "table" then
                if walk_menu_tree(item.sub_item_table, footer, seen) then
                    injected = true
                end
            end
            wrap_sub_func(item, footer)
        end
    end

    for k, v in pairs(node) do
        if type(k) == "string" and type(v) == "table" then
            if type(v.sub_item_table) == "table" then
                if walk_menu_tree(v.sub_item_table, footer, seen) then
                    injected = true
                end
            end
            wrap_sub_func(v, footer)
        end
    end
    return injected
end

local orig_addToMainMenu = ReaderFooter.addToMainMenu
function ReaderFooter:addToMainMenu(menu_items)
    orig_addToMainMenu(self, menu_items)
    pcall(walk_menu_tree, menu_items, self, {})
end

local orig_footer_init = ReaderFooter.init
function ReaderFooter:init(...)
    orig_footer_init(self, ...)
    if self._full_title_instance_wrapped then return end
    self._full_title_instance_wrapped = true
    local inst_orig = self.addToMainMenu
    if type(inst_orig) == "function" then
        self.addToMainMenu = function(this, menu_items)
            inst_orig(this, menu_items)
            pcall(walk_menu_tree, menu_items, this, {})
        end
    end
end

local function patch_alt_status_bar()
    local ok, ReaderCoptListener = pcall(require, "apps/reader/modules/readercoptlistener")
    if not ok or not ReaderCoptListener or not ReaderCoptListener.getAltStatusBarMenu then
        return
    end
    if ReaderCoptListener._full_title_alt_patched then return end
    ReaderCoptListener._full_title_alt_patched = true

    local orig_get = ReaderCoptListener.getAltStatusBarMenu
    function ReaderCoptListener:getAltStatusBarMenu()
        local menu = orig_get(self)
        local items = menu and menu.sub_item_table
        if not items then return menu end

        local function full_title_item()
            return {
                text = gettext("Full title"),
                help_text = gettext("Title: Subtitle when a subtitle exists, otherwise the regular title."),
                checked_func = function()
                    return G_reader_settings:isTrue("cre_header_full_title")
                end,
                callback = function()
                    local on = not G_reader_settings:isTrue("cre_header_full_title")
                    G_reader_settings:saveSetting("cre_header_full_title", on)
                    if on then
                        if not self._full_title_header_fn then
                            self._full_title_header_fn = function()
                                local filepath = self.ui and self.ui.document and self.ui.document.file
                                local current = self.ui and self.ui.doc_props and self.ui.doc_props.title
                                if role_enabled("subtitle") then
                                    return full_title_for(filepath, current, false) or ""
                                end
                                return plain_title_of(filepath, current) or ""
                            end
                        end
                        local present = false
                        for _, fn in ipairs(self.additional_header_content or {}) do
                            if fn == self._full_title_header_fn then present = true break end
                        end
                        if not present and self.addAdditionalHeaderContent then
                            self:addAdditionalHeaderContent(self._full_title_header_fn)
                        end
                    else
                        if self._full_title_header_fn and self.removeAdditionalHeaderContent then
                            self:removeAdditionalHeaderContent(self._full_title_header_fn)
                        end
                    end
                    if self.updatePageInfoOverride then
                        self:updatePageInfoOverride()
                    end
                    if self.headerRefresh then
                        self:headerRefresh()
                    end
                end,
            }
        end

        local inserted = false
        for i, item in ipairs(items) do
            if item and item.text == gettext("Book title") then
                table.insert(items, i + 1, full_title_item())
                inserted = true
                break
            end
        end
        if not inserted then
            table.insert(items, full_title_item())
        end
        return menu
    end

    local orig_read = ReaderCoptListener.onReadSettings
    function ReaderCoptListener:onReadSettings(config)
        orig_read(self, config)
        if G_reader_settings:isTrue("cre_header_full_title") then
            self._full_title_header_fn = self._full_title_header_fn or function()
                local filepath = self.ui and self.ui.document and self.ui.document.file
                local current = self.ui and self.ui.doc_props and self.ui.doc_props.title
                if role_enabled("subtitle") then
                    return full_title_for(filepath, current, false) or ""
                end
                return plain_title_of(filepath, current) or ""
            end
            if self.addAdditionalHeaderContent then
                self:addAdditionalHeaderContent(self._full_title_header_fn)
            end
            if self.updatePageInfoOverride then
                self:updatePageInfoOverride()
            end
        end
    end
end
pcall(patch_alt_status_bar)

-- =============================================================================
-- Delayed attach
-- =============================================================================

local userpatch = require("userpatch")
if userpatch.registerPatchPluginFunc then
    userpatch.registerPatchPluginFunc("coverbrowser", function()
        pcall(patch_bim)
    end)
    userpatch.registerPatchPluginFunc("simpleui", function()
        pcall(patch_simpleui)
        local UIManager = require("ui/uimanager")
        UIManager:nextTick(function()
            pcall(patch_simpleui)
        end)
        UIManager:scheduleIn(2, function()
            pcall(patch_simpleui)
        end)
    end)
end

local FileManager = require("apps/filemanager/filemanager")
if FileManager and FileManager.showFiles and not FileManager._authors_title_fm then
    FileManager._authors_title_fm = true
    local orig = FileManager.showFiles
    function FileManager:showFiles(...)
        pcall(patch_simpleui)
        return orig(self, ...)
    end
end

logger.info("authors-and-title: patch loaded subtitle=",
    tostring(role_enabled("subtitle")),
    "illustrator=", tostring(role_enabled("illustrator")),
    "translator=", tostring(role_enabled("translator")),
    "photographer=", tostring(role_enabled("photographer")),
    "editor=", tostring(role_enabled("editor")))
