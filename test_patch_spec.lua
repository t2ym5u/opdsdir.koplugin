-- The plugin patches KOReader's OPDSBrowser, whose API changed with KOReader's
-- "OPDS update" (2026-10-31): checkSyncDownload takes the catalog instead of
-- its index, fetchFeed takes extra headers and returns body, headers, code,
-- and per-catalog download/sync folders became native. These specs run the
-- patches against a stand-in for each flavour. The 2026-12-09 crash: the
-- long-press Sync handed an index to the new checkSyncDownload.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local shown
local function Class()
    local C = {}
    C.__index = C
    function C:extend(o) o = o or {}; o.__index = o; return setmetatable(o, self) end
    function C:new(o) o = o or {}; return setmetatable(o, self) end
    return C
end

local ButtonDialog = Class()

local function stubKOReader()
    shown = {}
    local UIManager = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function() end,
    }
    local stubs = {
        ["ui/bidi"] = { filepath = function(p) return p end },
        ["ui/widget/buttondialog"] = ButtonDialog,
        ["ui/widget/confirmbox"] = Class(),
        ["ui/widget/infomessage"] = Class(),
        ["ui/widget/inputdialog"] = Class(),
        ["ui/network/manager"] = { runWhenConnected = function(_, f) f() end },
        ["ui/uimanager"] = UIManager,
        ["ui/widget/container/widgetcontainer"] = Class(),
        ["logger"] = { info = function() end, warn = function() end },
        ["ffi/util"] = { template = function(s) return s end },
        ["ui/downloadmgr"] = Class(),
        ["gettext"] = setmetatable({}, { __call = function(_, s) return s end }),
    }
    for name, mod in pairs(stubs) do package.loaded[name] = mod end
end

-- A stand-in OPDSBrowser that records what reaches it.
local function newBrowser(native)
    local B = { calls = {} }
    function B:getCurrentDownloadDir() return "global" end
    function B:onMenuSelect() return true end
    function B:downloadFile() end
    function B:editCatalogFromInput() end
    function B:fillPendingSyncs(server) B.calls.fill = server end
    if native then
        function B:setCatalogDownloadDir() end
        function B:checkSyncDownload(server) B.calls.sync = server; self:fillPendingSyncs(server) end
        function B:fetchFeed(url, headers_only, extra)
            B.calls.extra = extra
            if headers_only then return { ["content-type"] = "x" } end
            if extra and extra["If-None-Match"] == "same" then return nil, { etag = "same" }, 304 end
            return "<feed/>", { etag = "E1" }, 200
        end
        function B:onMenuHold(item)
            local dialog = ButtonDialog:new{ buttons = {
                { { text = "Set sync folder" } },
                { { text = "Sync", callback = function()
                    self:checkSyncDownload(self.servers[item.idx - 1]) end } },
                {},
                { { text = "Set download folder" } },
                { { text = "Remove catalog" }, { text = "Catalog settings" } },
            } }
            package.loaded["ui/uimanager"]:show(dialog)
            return true
        end
    else
        function B:checkSyncDownload(idx)
            B.calls.sync = idx
            self:fillPendingSyncs(self.servers[idx - 1])
        end
        function B:fetchFeed(url, headers_only)
            if headers_only then return { ["content-type"] = "x" } end
            return "<feed/>"
        end
        function B:onMenuHold() return true end
    end
    return B
end

local function loadPlugin(browser)
    stubKOReader()
    package.loaded["opdsbrowser"] = browser
    local Plugin = dofile(DIR .. "main.lua")
    Plugin:new{}:init()
end

local function instance(B, server)
    return setmetatable({ paths = {}, servers = { server }, _manager = {} }, { __index = B })
end

local function labels(dialog)
    local t = {}
    for _i, row in ipairs(dialog.buttons) do
        for _j, b in ipairs(row) do t[#t + 1] = b.text end
    end
    return t
end

local function button(dialog, text)
    for _i, row in ipairs(dialog.buttons) do
        for _j, b in ipairs(row) do if b.text == text then return b end end
    end
end

describe("opdsdir on KOReader with native catalog folders", function()
    local B, server, self

    before_each(function()
        B = newBrowser(true)
        loadPlugin(B)
        server = { title = "Cat", url = "http://h/c.xml", encrypt_key = "k", download_dir = "/books/cat" }
        self = instance(B, server)
    end)

    it("hands the catalog itself to checkSyncDownload from the long-press Sync", function()
        self:onMenuHold({ idx = 2, text = "Cat" })
        button(shown[#shown], "Sync").callback()
        assert.are.equal(server, B.calls.sync)
        assert.are.equal(server, B.calls.fill)
    end)

    it("keeps KOReader's own long-press buttons and adds the key above the last row", function()
        self:onMenuHold({ idx = 2, text = "Cat" })
        local t = labels(shown[#shown])
        assert.are.same({ "Set sync folder", "Sync", "Set download folder" }, { t[1], t[2], t[3] })
        assert.truthy(t[4]:find("•", 1, true))
        assert.are.same({ "Remove catalog", "Catalog settings" }, { t[5], t[6] })
    end)

    it("leaves ButtonDialog as it found it", function()
        local before = rawget(ButtonDialog, "new")
        self:onMenuHold({ idx = 2, text = "Cat" })
        assert.are.equal(before, rawget(ButtonDialog, "new"))
    end)

    it("leaves the download folder to KOReader", function()
        assert.are.equal("global", self:getCurrentDownloadDir())
        self:onMenuSelect({ idx = 2 })
        assert.is_nil(self.root_catalog_download_dir)
        assert.are.equal("k", self.root_catalog_encrypt_key)
    end)

    it("passes the conditional headers through and returns body, headers, code", function()
        local body, headers, code = self:fetchFeed("http://h/c.xml", false, { ["If-None-Match"] = "E0" })
        assert.are.equal("E0", B.calls.extra["If-None-Match"])
        assert.are.equal("<feed/>", body)
        assert.are.equal("E1", headers.etag)
        assert.are.equal(200, code)
    end)

    it("does not try to decrypt a 304 or a HEAD request on an encrypted catalog", function()
        self.root_catalog_encrypt_key = "k"
        local body, _h, code = self:fetchFeed("http://h/c.xml.enc", false, { ["If-None-Match"] = "same" })
        assert.is_nil(body)
        assert.are.equal(304, code)
        local headers = self:fetchFeed("http://h/c.xml.enc", true)
        assert.are.equal("x", headers["content-type"])
        assert.are.equal(0, #shown) -- no "could not decrypt" message
    end)
end)

describe("opdsdir on KOReader v2026.07.2 and older", function()
    local B, server, self

    before_each(function()
        B = newBrowser(false)
        loadPlugin(B)
        server = { title = "Cat", url = "http://h/c.xml", encrypt_key = "k", download_dir = "/books/cat" }
        self = instance(B, server)
    end)

    it("hands the index to checkSyncDownload, as that version expects", function()
        self:onMenuHold({ idx = 2, text = "Cat" })
        button(shown[#shown], "Sync").callback()
        assert.are.equal(2, B.calls.sync)
        assert.are.equal(server, B.calls.fill)
    end)

    it("shows its own download-directory and key buttons", function()
        self:onMenuHold({ idx = 2, text = "Cat" })
        local t = labels(shown[#shown])
        assert.truthy(table.concat(t, "|"):find("/books/cat", 1, true))
        assert.truthy(table.concat(t, "|"):find("•", 1, true))
    end)

    it("puts the catalog's own folder first", function()
        self:onMenuSelect({ idx = 2 })
        assert.are.equal("/books/cat", self:getCurrentDownloadDir())
    end)

    it("still returns the plain body from fetchFeed", function()
        assert.are.equal("<feed/>", (self:fetchFeed("http://h/c.xml")))
    end)
end)
