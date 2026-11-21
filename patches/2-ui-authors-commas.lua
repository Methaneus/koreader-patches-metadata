--[[
  2-ui-authors-commas.lua

  Display-only: turn newline-separated author identity into a comma list
  on book cards / list rows.

  Does not change:
    - custom_props.authors (stays one person per line)
    - CoverBrowser SQLite authors column
    - Book information / author-browse identity

  CoverBrowser: returns a shallow copy of getBookInfo() so the cached
  row's authors field is not mutated.

  Load after 2-ui-authors-and-title.lua.
]]

local logger = require("logger")

local OPTIONS = {
    enabled = true,
    separator = ", ",
}

local function shallow_copy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do
        c[k] = v
    end
    return c
end

local function newlines_to_commas(s)
    if not OPTIONS.enabled then return s end
    if type(s) ~= "string" or s == "" then return s end
    if not s:find("\n", 1, true) and not s:find("\r", 1, true) then
        return s
    end
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    local parts = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" then
            parts[#parts + 1] = line
        end
    end
    if #parts == 0 then return s end
    return table.concat(parts, OPTIONS.separator)
end

local function get_bookinfomanager()
    local ok, BIM = pcall(require, "bookinfomanager")
    if ok and BIM then return BIM end
    ok, BIM = pcall(require, "plugins/coverbrowser.koplugin/bookinfomanager")
    if ok and BIM then return BIM end
    return nil
end

-- CoverBrowser mosaic / list labels read getBookInfo().authors
local function patch_bim()
    if not OPTIONS.enabled then return end
    local BIM = get_bookinfomanager()
    if not BIM or BIM._authors_commas_patched then return end
    BIM._authors_commas_patched = true

    if BIM.getBookInfo then
        local orig = BIM.getBookInfo
        function BIM.getBookInfo(self, filepath, ...)
            local info = orig(self, filepath, ...)
            if type(info) == "table" and type(info.authors) == "string" then
                -- Copy so CoverBrowser's cached row is not mutated.
                info = shallow_copy(info)
                local display = newlines_to_commas(info.authors)
                info.authors_display = display
                info.authors = display
            end
            return info
        end
    end
end
pcall(patch_bim)

local function patch_get_book_data(mod, name)
    if not OPTIONS.enabled then return false end
    if type(mod) ~= "table" or type(mod.getBookData) ~= "function" then return false end
    if mod._authors_commas_patched then return true end
    local orig = mod.getBookData
    function mod.getBookData(...)
        local data = orig(...)
        if type(data) == "table" and type(data.authors) == "string" then
            -- Cards often use authors_display when present; keep authors
            -- as newlines for browse-by-author.
            data.authors_display = newlines_to_commas(data.authors)
        end
        return data
    end
    mod._authors_commas_patched = true
    logger.info("authors-commas: patched getBookData in", name or "?")
    return true
end

local function patch_metadata_source(mod, name)
    if not OPTIONS.enabled then return end
    if type(mod) ~= "table" or not mod.getMatchingFiles or mod._authors_commas_ms then
        return
    end
    mod._authors_commas_ms = true
    local orig = mod.getMatchingFiles
    function mod.getMatchingFiles(...)
        local files = orig(...)
        if type(files) ~= "table" then return files end
        for i = 1, #files do
            local row = files[i]
            if type(row) == "table" and type(row.authors) == "string" then
                row.authors_display = newlines_to_commas(row.authors)
            end
        end
        return files
    end
    logger.info("authors-commas: patched getMatchingFiles in", tostring(name))
end

local function patch_simpleui()
    if not OPTIONS.enabled then return end
    for name, mod in pairs(package.loaded) do
        if type(name) == "string" and type(mod) == "table" then
            if name:find("books_shared", 1, true) or name:find("simpleui", 1, true) then
                patch_get_book_data(mod, name)
            end
            if name:find("sui_metadata_source", 1, true)
                    or name:find("metadata_source", 1, true) then
                patch_metadata_source(mod, name)
            end
        end
    end
    for _, path in ipairs({
        "modules/module_books_shared",
        "plugins/simpleui.koplugin/modules/module_books_shared",
    }) do
        local ok, mod = pcall(require, path)
        if ok then patch_get_book_data(mod, path) end
    end
    pcall(function()
        local PluginLoader = require("pluginloader")
        local inst = PluginLoader:getPluginInstance("simpleui")
        if inst and inst.SH then
            patch_get_book_data(inst.SH, "simpleui.SH")
        end
    end)
    for _, req in ipairs({
        "features/library/sui_metadata_source",
        "plugins/simpleui.koplugin/features/library/sui_metadata_source",
    }) do
        local ok_ms, ms = pcall(require, req)
        if ok_ms then patch_metadata_source(ms, req) end
    end
end
pcall(patch_simpleui)

local userpatch = require("userpatch")
if userpatch.registerPatchPluginFunc then
    userpatch.registerPatchPluginFunc("coverbrowser", function()
        pcall(patch_bim)
    end)
    userpatch.registerPatchPluginFunc("simpleui", function()
        pcall(patch_simpleui)
    end)
end

local FileManager = require("apps/filemanager/filemanager")
if FileManager and FileManager.showFiles and not FileManager._authors_commas_fm then
    FileManager._authors_commas_fm = true
    local orig = FileManager.showFiles
    function FileManager:showFiles(...)
        pcall(patch_simpleui)
        return orig(self, ...)
    end
end

logger.info("authors-commas: patch loaded enabled=", tostring(OPTIONS.enabled))
