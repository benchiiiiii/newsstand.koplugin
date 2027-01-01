-- Newsstand: EPUB export for saved articles.
--
-- Converts a saved article into a standalone .epub file that can be opened in
-- KOReader's regular reader (crengine) from the file manager or from a
-- "Saved Articles" view inside Newsstand.
--
-- Public API:
--   Epub.getPath(article)        → expected epub file path (string)
--   Epub.exists(article)         → true if the epub file is on disk
--   Epub.export(article)         → create / overwrite the epub, returns path or nil, err
--   Epub.remove(article)         → delete the epub file
--   Epub.list(articles)          → filtered list of {article, epub_path} for saved articles with epubs
--   Epub.openInReader(article)   → open the epub in KOReader's regular reader

local lfs         = require("libs/libkoreader-lfs")
local Archiver    = require("ffi/archiver")
local DocumentRegistry = require("document/documentregistry")
local Images      = require("modules/data/images")
local util        = require("util")
local logger      = require("logger")
local UIManager   = require("ui/uimanager")
local Screen      = require("device").screen
local Notification = require("ui/widget/notification")
local _           = require("gettext")

-- EPUBs live in /mnt/onboard/articles so they show up in KOReader's
-- regular bookshelf library alongside your other books.
local EPUB_DIR = "/mnt/onboard/articles"
lfs.mkdir(EPUB_DIR)

local Epub = {}

-- Escape text for use inside XML text nodes / attribute values.
local function xmlEscape(s)
    if not s then return "" end
    return tostring(s)
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&#39;")
end

-- Estimate reading time (~200 wpm) from an article's plain text.
local function readingTime(text)
    if not text or text == "" then return nil end
    local words = 0
    for _ in text:gmatch("%S+") do words = words + 1 end
    if words == 0 then return nil end
    return math.max(1, math.ceil(words / 200)) .. " min read"
end

-- Build a safe, truncated filename base from an article title.
local function safeFilename(title)
    title = title or _("Untitled")
    local name = util.getSafeFilename(title, nil, 80)
    if name == "" or name == "." or name == ".." then
        name = "untitled"
    end
    return name
end

-- Expected epub path for an article.  A stable per-article filename is cached
-- in article.epub_path so re-exports overwrite the same file instead of
-- creating duplicates.
function Epub.getPath(article)
    if article.epub_path then
        return EPUB_DIR .. "/" .. article.epub_path
    end
    local fname = safeFilename(article.title) .. ".epub"
    return EPUB_DIR .. "/" .. fname
end

function Epub.exists(article)
    local path = Epub.getPath(article)
    return lfs.attributes(path, "mode") == "file"
end

-- Remove the epub file for an article, if present.
function Epub.remove(article)
    local path = Epub.getPath(article)
    if lfs.attributes(path, "mode") == "file" then
        local ok, err = os.remove(path)
        if not ok then
            logger.warn("Newsstand: could not remove epub:", path, err)
            return false, err
        end
    end
    article.epub_path = nil
    return true
end

-- Rewrite localized (bare-filename) image srcs to the epub-internal path.
-- Matches both src="..." and src='...' and rewrites to images/<fname>, keeping
-- the original quote style.  Uses a single gsub with a quote backreference to
-- avoid nested quote literals that this Lua build chokes on.
local function rewriteImageSrcs(html)
    return (html:gsub('([Ss][Rr][Cc]%s*=%s*)(["\'])(.-)%2', function(eq, q, fname)
        return eq .. q .. 'images/' .. fname .. q
    end))
end

-- Build the self-contained XHTML document for the article.
local function buildContentHtml(article, body)
    if not body or body == "" then
        body = "<p>" .. xmlEscape(article.full_text or _("No content available.")) .. "</p>"
    end
    local title = xmlEscape(article.title or _("Untitled"))

    local meta_parts = {}
    if article.source and article.source ~= "" then
        meta_parts[#meta_parts + 1] = xmlEscape(article.source)
    end
    if article.author and article.author ~= "" then
        meta_parts[#meta_parts + 1] = xmlEscape(article.author)
    end
    local fmt_date = article.date and (
        article.date:match("%a+,%s+(%d+%s+%a+%s+%d+)")
        or article.date:match("(%d%d%d%d%-%d%d%-%d%d)")
    )
    if fmt_date then meta_parts[#meta_parts + 1] = xmlEscape(fmt_date) end
    local rt = readingTime(article.full_text)
    if rt then meta_parts[#meta_parts + 1] = xmlEscape(rt) end

    local meta = ""
    if #meta_parts > 0 then
        meta = '<p class="meta">' .. table.concat(meta_parts, " &middot; ") .. "</p>"
    end

    return string.format([[
<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml">
<head>
    <title>%s</title>
    <link href="stylesheet.css" rel="stylesheet" type="text/css"/>
</head>
<body>
    <h1>%s</h1>
    %s
    <hr/>
    %s
</body>
</html>
]], title, title, meta, body)
end

-- Export (create or overwrite) the epub for an article.
-- Returns the epub path on success, or nil + error message on failure.
function Epub.export(article)
    if not article then return nil, _("no article") end

    -- Constrain images, then localize remote ones (downloads if online) so the
    -- epub is self-contained.  Offline, remote images that were never cached
    -- are dropped rather than left as broken links.  When images_done is set
    -- (article_reader.download already constrained+localized), skip re-processing.
    local html = article.content or ""
    if not article.images_done then
        html = Images.constrainImages(html)
        if require("ui/network/manager"):isConnected() then
            html = Images.localizeImages(html)
        else
            html = html:gsub("<[Ii][Mm][Gg][^>]-[Ss][Rr][Cc]%s*=%s*[\"']https?://[^>]*>", "")
        end
    end

    local image_files = Images.referencedFilenames(html)
    html = rewriteImageSrcs(html)
    local content_html = buildContentHtml(article, html)

    -- Resolve a stable output path.
    local out_path, fname
    if article.epub_path then
        fname = article.epub_path
        out_path = EPUB_DIR .. "/" .. fname
    else
        local base = safeFilename(article.title)
        fname = base .. ".epub"
        out_path = EPUB_DIR .. "/" .. fname
        local n = 1
        while lfs.attributes(out_path, "mode") == "file" do
            fname = string.format("%s_%d.epub", base, n)
            out_path = EPUB_DIR .. "/" .. fname
            n = n + 1
            if n > 100 then return nil, _("too many files with the same title") end
        end
        article.epub_path = fname
    end

    local tmp_path = out_path .. ".tmp"
    local mtime = os.time()

    local epub = Archiver.Writer:new{}
    if not epub:open(tmp_path, "epub") then
        return nil, _("failed to open epub for writing")
    end

    local ok = true
    local function add(path, content)
        if not ok then return end
        if epub:addFileFromMemory(path, content, mtime) == nil then
            ok = false
        end
    end

    -- mimetype must be first and stored (uncompressed).
    epub:setZipCompression("store")
    add("mimetype", "application/epub+zip")

    -- Text parts: deflate.
    epub:setZipCompression("deflate")
    add("META-INF/container.xml", [[
<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
]])

    -- Stylesheet.
    add("OEBPS/stylesheet.css", [[
@page { margin: 0; }
body { font-family: serif; font-size: 1em; line-height: 1.5; text-align: justify; margin: 0; }
.content { margin: 0 1em 0 1.5em; padding-top: 0.5em; }
p { margin: 0.6em 0; }
h1 { font-weight: bold; margin: 0.8em 0 0.3em; }
img { max-width: 100% !important; height: auto !important; display: block !important; margin: 0.5em auto !important; }
.meta { font-size: 0.85em; margin: 0 0 0.8em; color: #666; }
hr { border: none; border-top: 1px solid #999999; margin: 0.8em 0 1em; }
]])

    -- Table of contents (NCX).
    local toc_title = xmlEscape(article.title or _("Untitled"))
    add("OEBPS/toc.ncx", string.format([[
<?xml version='1.0' encoding='utf-8'?>
<!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd">
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head>
    <meta name="dtb:uid" content="newsstand"/>
    <meta name="dtb:depth" content="1"/>
    <meta name="dtb:totalPageCount" content="0"/>
    <meta name="dtb:maxPageNumber" content="0"/>
  </head>
  <docTitle><text>%s</text></docTitle>
  <navMap>
    <navPoint id="navpoint-1" playOrder="1"><navLabel><text>%s</text></navLabel><content src="content.html"/></navPoint>
  </navMap>
</ncx>
]], toc_title, toc_title))

    -- OPF package.
    local cover_ref = ""
    if #image_files > 0 then
        cover_ref = string.format('<meta name="cover" content="img-1"/>')
    end
    local image_items = ""
    for i, fname in ipairs(image_files) do
        local ext = fname:match("%.(%a%a%a?%a?)$") or ""
        local mime = ({
            jpg = "image/jpeg", jpeg = "image/jpeg",
            png = "image/png", gif = "image/gif", svg = "image/svg+xml",
        })[ext:lower()] or "application/octet-stream"
        image_items = image_items .. string.format(
            '    <item id="img-%d" href="images/%s" media-type="%s"/>\n', i, fname, mime)
    end
    add("OEBPS/content.opf", string.format([[
<?xml version='1.0' encoding='utf-8'?>
<package xmlns="http://www.idpf.org/2007/opf"
    xmlns:dc="http://purl.org/dc/elements/1.1/"
    unique-identifier="bookid" version="2.0">
  <metadata>
    <dc:title>%s</dc:title>
    <dc:publisher>Newsstand</dc:publisher>
    %s
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="css" href="stylesheet.css" media-type="text/css"/>
    <item id="content" href="content.html" media-type="application/xhtml+xml"/>
    %s
  </manifest>
  <spine toc="ncx">
    <itemref idref="content"/>
  </spine>
</package>
]], toc_title, cover_ref, image_items))

    -- Images: stored (no compression) to spare CPU.
    epub:setZipCompression("store")
    for _, fname in ipairs(image_files) do
        local fpath = Images.IMAGE_DIR .. "/" .. fname
        local f = io.open(fpath, "rb")
        if f then
            local data = f:read("*a")
            f:close()
            if data then
                add("OEBPS/images/" .. fname, data)
            end
        else
            logger.dbg("Newsstand: epub image not on disk, skipping:", fname)
        end
    end

    -- Main content.
    epub:setZipCompression("deflate")
    add("OEBPS/content.html", content_html)

    epub:close()

    if not ok then
        os.remove(tmp_path)
        return nil, _("failed to write epub contents")
    end

    local ok_rename, err = os.rename(tmp_path, out_path)
    if not ok_rename then
        os.remove(tmp_path)
        return nil, err or _("failed to finalize epub")
    end

    logger.dbg("Newsstand: epub exported:", out_path)

    -- Register the EPUB in KOReader's library so it appears on the bookshelf
    -- and in collections.  Add to the "Articles" collection and mark status
    -- as "reading" so bookshelf shelves that filter by status pick it up.
    local ok_reg, reg_err = pcall(function()
        local ReadCollection = require("readcollection")
        local DocSettings = require("docsettings")
        -- Ensure the "Articles" collection exists before adding to it.
        if not ReadCollection.coll_settings["Articles"] then
            ReadCollection:addCollection("Articles")
        end
        ReadCollection:addItem(out_path, "Articles")
        local ds = DocSettings:open(out_path)
        ds:saveSetting("summary", {status = "reading"})
        ds:flush()
    end)
    if not ok_reg then
        logger.warn("Newsstand: could not register epub in library:", out_path, reg_err)
    end

    return out_path, nil
end

-- Open the article's epub in KOReader's regular reader (crengine).  Exports it
-- first if the epub file does not exist yet.
function Epub.openInReader(article)
    local path = Epub.getPath(article)
    if not Epub.exists(article) then
        local exported, err = Epub.export(article)
        if not exported then
            UIManager:show(Notification:new{
                text = _("Failed to create EPUB: ") .. (err or ""),
            })
            return false
        end
        path = exported
    end

    local document = DocumentRegistry:openDocument(path, nil)
    if not document then
        UIManager:show(Notification:new{
            text = _("Failed to open EPUB in reader"),
        })
        return false
    end

    local ReaderUI = require("apps/reader/readerui")
    UIManager:show(ReaderUI:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
        document = document,
    })
    return true
end

-- Return saved articles that have an epub file, as {article, epub_path}.
function Epub.list(articles)
    local result = {}
    for _, article in ipairs(articles) do
        if article.saved and Epub.exists(article) then
            table.insert(result, { article = article, epub_path = Epub.getPath(article) })
        end
    end
    return result
end

return Epub
