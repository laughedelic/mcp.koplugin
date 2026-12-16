--[[
    MCP Tools
    Implements MCP tools for interacting with the book
    Tools are callable functions that allow AI assistants to perform actions
--]]

local logger = require("logger")
local rapidjson = require("rapidjson")
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local MRTR = require("mcp_mrtr")

local MCPTools = {
    ui = nil,
    resources = nil,
}

-- Fuzzy text matching using regex
-- This helps match text when LLMs replace typographic characters with ASCII equivalents
-- e.g., smart quotes (') vs straight quotes ('), em-dashes (—) vs hyphens (-)
--
-- Simple approach: replace quotes, dashes and their typographic variants with a
-- regex wildcard (.). Other characters, including letters in any script, stay
-- literal, so a query in e.g. Cyrillic still matches only its own text.

-- ASCII punctuation that should be replaced with wildcards
-- These have typographic equivalents that LLMs often swap
local WILDCARD_PUNCTUATION = {
    ["'"] = true, -- straight single quote (has smart quote equivalents)
    ['"'] = true, -- straight double quote (has smart quote equivalents)
    ["-"] = true, -- hyphen-minus (has en-dash, em-dash equivalents)
}

-- Typographic (non-ASCII) quotes, dashes and spaces that LLMs often swap for
-- ASCII ones
local WILDCARD_TYPOGRAPHIC = {
    ["\226\128\152"] = true, ["\226\128\153"] = true, ["\226\128\154"] = true, ["\226\128\155"] = true, -- single quotes
    ["\226\128\156"] = true, ["\226\128\157"] = true, ["\226\128\158"] = true, ["\226\128\159"] = true, -- double quotes
    ["\194\171"] = true, ["\194\187"] = true, ["\226\128\185"] = true, ["\226\128\186"] = true, -- guillemets
    ["\226\128\144"] = true, ["\226\128\145"] = true, ["\226\128\146"] = true, ["\226\128\147"] = true, -- dashes
    ["\226\128\148"] = true, ["\226\128\149"] = true, ["\226\136\146"] = true,
    ["\226\128\178"] = true, ["\226\128\179"] = true, -- primes
    ["\194\160"] = true, ["\226\128\175"] = true, -- no-break spaces
}

-- Characters that need regex escaping (ECMAScript regex special chars)
local REGEX_SPECIAL_CHARS = "[\\^$.*+?()%[%]{}|]"

-- Convert a plain text query to a fuzzy regex pattern
-- Replaces punctuation and non-ASCII characters with "." wildcard
local function textToFuzzyRegex(text)
    if not text then return nil end

    local result = ""
    local i = 1
    local len = #text

    while i <= len do
        local byte = string.byte(text, i)

        if byte < 128 then
            -- ASCII character
            local char = text:sub(i, i)
            if WILDCARD_PUNCTUATION[char] then
                -- Replace with wildcard
                result = result .. "."
            elseif char:match(REGEX_SPECIAL_CHARS) then
                -- Escape regex special char
                result = result .. "\\" .. char
            else
                result = result .. char
            end
            i = i + 1
        else
            -- Non-ASCII (UTF-8 multi-byte): a wildcard only for typographic
            -- punctuation, otherwise the character itself
            local charLen = 1
            if byte >= 0xC0 and byte < 0xE0 then
                charLen = 2
            elseif byte >= 0xE0 and byte < 0xF0 then
                charLen = 3
            elseif byte >= 0xF0 then
                charLen = 4
            end
            local char = text:sub(i, i + charLen - 1)
            result = result .. (WILDCARD_TYPOGRAPHIC[char] and "." or char)
            i = i + charLen
        end
    end

    return result
end

function MCPTools:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function MCPTools:setUI(ui)
    self.ui = ui
    self.stats = self.stats or require("mcp_stats"):new()
    self.stats:setUI(ui)
end

function MCPTools:setResources(resources)
    self.resources = resources
end

--------------------------------------------------------------------------------
-- Helper: Get book context for enriching tool responses
--------------------------------------------------------------------------------

-- Format authors as a comma-separated string
local function formatAuthors(authors)
    if not authors then
        return nil
    elseif type(authors) == "string" then
        return authors
    elseif type(authors) == "table" then
        if #authors == 0 then return nil end
        return table.concat(authors, ", ")
    else
        return nil
    end
end

function MCPTools:getBookContext()
    if not self.ui or not self.ui.document then
        return nil
    end

    local doc = self.ui.document
    local props = doc:getProps()
    local current_page = self.ui:getCurrentPage()

    local context = {
        title = props.title or "Unknown",
        authors = formatAuthors(props.authors),
        current_page = current_page,
        total_pages = doc:getPageCount(),
    }

    -- Get current chapter
    if self.ui.toc and self.ui.toc.getTocTitleByPage then
        local chapter = self.ui.toc:getTocTitleByPage(current_page)
        if chapter and chapter ~= "" then
            context.chapter = chapter
        end
    end

    return context
end

function MCPTools:formatBookHeader(context)
    if not context then return "" end

    local header = ""
    if context.title then
        header = header .. "Book: " .. context.title
    end
    if context.authors then
        header = header .. " by " .. context.authors
    end
    if context.chapter then
        header = header .. "\nChapter: " .. context.chapter
    end
    header = header .. "\nPage " .. context.current_page .. " of " .. context.total_pages
    return header .. "\n\n"
end

function MCPTools:getContextResourceLink()
    -- Return a resource_link that clients can use to fetch the reading context
    -- This is simpler than embedded resources and doesn't require including content
    return {
        type = "resource_link",
        uri = "book://current/context",
        name = "Reading Context",
        description = "Current reading context including book metadata, chapter, page text, and selection",
        mimeType = "application/json",
    }
end

function MCPTools:list()
    local tools = {}

    -- Get current reading context (returns the book://current/context resource)
    table.insert(tools, {
        name = "get_reading_context",
        title = "Get reading context",
        description =
        "Get what the user is reading in KOReader right now: the book, chapter and page open on their e-reader, the page text, and the passage they selected (if any). This is the primary way to understand what the user is currently reading, and what they mean by \"this page\", \"this passage\", \"what I selected\" or a quote without a source.",
        inputSchema = {
            type = "object",
            properties = {
                extra_pages_before = {
                    type = "number",
                    description = "Number of pages before current page to include (default: 0, max: 5)",
                },
                extra_pages_after = {
                    type = "number",
                    description = "Number of pages after current page to include (default: 0, max: 5)",
                },
            },
        },
        -- Tool annotations for client decision-making
        annotations = {
            readOnlyHint = true,     -- Does not modify any data
            destructiveHint = false, -- No data is destroyed
            idempotentHint = true,   -- Same result if called multiple times
            openWorldHint = false,   -- Only accesses local book data
        },
    })

    -- Get book metadata (for clients that don't support resources)
    table.insert(tools, {
        name = "get_book_metadata",
        title = "Get book metadata",
        description =
        "Get full metadata about the currently open book (title, authors, language, series, description, format, page count, reading progress). Use this for detailed book information. The book://current/metadata resource provides the same data.",
        inputSchema = {
            type = "object",
            properties = {},
        },
        annotations = {
            readOnlyHint = true,
            destructiveHint = false,
            idempotentHint = true,
            openWorldHint = false,
        },
    })

    -- Reading statistics (works with or without an open book)
    table.insert(tools, {
        name = "get_reading_stats",
        title = "Get reading stats",
        description =
        "Get the user's reading statistics from KOReader: time and pages read today, over the last 7 and 30 days and all time, the current reading streak, a per-day breakdown, the most-read books, habits (average per active day, longest day, busiest weekday, peak hour), and for the open book its status, rating, highlight/note counts, time spent, average seconds per page and estimated time left. Use it for questions about reading habits, pace or when the book will be finished.",
        inputSchema = {
            type = "object",
            properties = {
                days = {
                    type = "number",
                    description = "Days of per-day breakdown to include (default: 7, max: 90)",
                },
            },
        },
        annotations = {
            readOnlyHint = true,
            destructiveHint = false,
            idempotentHint = true,
            openWorldHint = false,
        },
    })

    -- Read specific pages or chapters
    table.insert(tools, {
        name = "read_pages",
        title = "Read pages",
        description =
        "Read text content from specific pages. Use this to explore context beyond the current page, such as reading ahead, going back, or reading a specific chapter.",
        inputSchema = {
            type = "object",
            properties = {
                pages = {
                    type = "string",
                    description = "Page number or range to read (e.g., '5', '10-15'). Maximum 20 pages per request.",
                },
                chapter = {
                    type = "number",
                    description =
                    "Chapter index to read (from table of contents). Use get_reading_context to see the TOC. Takes precedence over 'pages' if both provided.",
                },
            },
        },
        annotations = {
            readOnlyHint = true,
            destructiveHint = false,
            idempotentHint = true,
            openWorldHint = false,
        },
    })

    -- Search in book
    table.insert(tools, {
        name = "search_book",
        title = "Search book",
        description = "Search for text in the current book",
        inputSchema = {
            type = "object",
            properties = {
                query = {
                    type = "string",
                    description = "Search query text",
                },
                case_sensitive = {
                    type = "boolean",
                    description = "Whether search should be case sensitive (default: false)",
                },
            },
            required = { "query" },
        },
        annotations = {
            readOnlyHint = true,
            destructiveHint = false,
            idempotentHint = true, -- Same search returns same results
            openWorldHint = false,
        },
    })

    -- Navigate to page
    table.insert(tools, {
        name = "goto_page",
        title = "Go to page",
        description = "Navigate to a specific page in the book",
        inputSchema = {
            type = "object",
            properties = {
                page = {
                    type = "number",
                    description = "Page number to navigate to (1-indexed)",
                },
            },
            required = { "page" },
        },
        annotations = {
            readOnlyHint = false,    -- Changes the current view state
            destructiveHint = false, -- No data is destroyed
            idempotentHint = true,   -- Going to page N multiple times has same result
            openWorldHint = false,
        },
    })

    -- Add note or highlight to text
    table.insert(tools, {
        name = "annotate",
        title = "Highlight or add note",
        description =
        "Add a highlight or note to text. Creates a highlight when note is omitted. Behavior depends on inputs: (1) No text/positions: uses the current UI selection (fails if none). (2) Only start/end positions: annotates that location (e.g. positions from search_book results; reflowable books only, use text for PDF and DjVu). (3) Only text: searches for the text in the book to find its position automatically.",
        inputSchema = {
            type = "object",
            properties = {
                note = {
                    type = "string",
                    description =
                    "Optional note text to attach to the highlight. If omitted, only a highlight is created.",
                },
                text = {
                    type = "string",
                    description =
                    "Optional: The exact text to highlight. If provided without positions, the text will be searched in the book to find its location.",
                },
                start = {
                    type = "string",
                    description = "Optional: Start position (XPointer) from search_book results.",
                },
                ["end"] = {
                    type = "string",
                    description = "Optional: End position (XPointer) from search_book results.",
                },
                note_format = {
                    type = "string",
                    enum = { "plain", "markdown", "html" },
                    description =
                    "Optional: Format of the note. Plain text by default. KOReader 2026.07 and later render markdown and HTML notes; older versions show them as plain text.",
                },
                if_note_exists = {
                    type = "string",
                    enum = { "replace", "append", "keep" },
                    description =
                    "Optional: What to do if this passage already has a different note. If omitted, the user is asked (when the client supports it).",
                },
            },
        },
        annotations = {
            readOnlyHint = false,    -- Creates data (annotations)
            -- Can replace an existing note (if_note_exists = "replace"), and
            -- directory reviews expect write tools to say so
            destructiveHint = true,
            idempotentHint = false,  -- Calling multiple times creates multiple annotations
            openWorldHint = false,
        },
    })

    -- The title also goes in the annotations, where some clients and
    -- directories look for it (it was there before tools had a title)
    for _, tool in ipairs(tools) do
        tool.annotations.title = tool.title
    end

    return tools
end

-- @param ctx table|nil: request context from the protocol layer
--        ({ modern, clientCapabilities, inputResponses, state (verified requestState) })
function MCPTools:call(name, arguments, ctx)
    if name == "get_reading_stats" then
        return self:getReadingStats(arguments)
    end

    if not self.ui or not self.ui.document then
        return {
            content = {
                {
                    type = "text",
                    text = "Error: No book is currently open",
                },
            },
            isError = true,
        }
    end

    -- Route to appropriate tool handler
    if name == "get_reading_context" then
        return self:getReadingContext(arguments)
    elseif name == "get_book_metadata" then
        return self:getBookMetadata(arguments)
    elseif name == "read_pages" then
        return self:readPages(arguments)
    elseif name == "search_book" then
        return self:searchBook(arguments)
    elseif name == "goto_page" then
        return self:gotoPage(arguments)
    elseif name == "annotate" then
        return self:annotate(arguments, ctx)
    else
        return nil -- Tool not found
    end
end

function MCPTools:getReadingContext(args)
    -- Return reading context as both structured data and text (for compatibility)
    -- plus a resource link (for clients that can subscribe to updates)

    if not self.ui or not self.ui.document then
        return {
            content = {
                { type = "text", text = "No document is currently open" },
            },
        }
    end

    args = args or {}
    local extra_pages_before = math.min(args.extra_pages_before or 0, 5)
    local extra_pages_after = math.min(args.extra_pages_after or 0, 5)

    local doc = self.ui.document
    local props = doc:getProps()
    local current_page = self.ui:getCurrentPage()
    local page_count = doc:getPageCount()

    -- Build structured context with sections:
    -- book: title, authors, total_pages
    -- chapter: name, start_page, end_page
    -- selection: text the user has selected (optional)
    -- current_page: number, text (with highlights marked inline)

    local context = {
        book = {
            title = props.title or "Unknown",
            authors = formatAuthors(props.authors),
            total_pages = page_count,
        },
    }

    -- Get current chapter info with page bounds
    local chapter_info = self:getChapterInfo(current_page)
    if chapter_info then
        context.chapter = chapter_info
    end

    -- Get selection if available (actual text selection only)
    if self.ui.highlight and self.ui.highlight.selected_text then
        local selected = self.ui.highlight.selected_text
        if selected.text and selected.text ~= "" then
            context.selection = selected.text
        end
    end

    -- Build current_page section with text (highlights marked inline)
    context.current_page = {
        number = current_page,
    }

    -- Get page text with highlights marked inline
    if self.resources then
        local pageText = self:getPageTextWithHighlights(current_page)
        if pageText and pageText ~= "" then
            context.current_page.text = pageText
        end
    end

    -- Add extra pages if requested (as a single text blob)
    if extra_pages_before > 0 or extra_pages_after > 0 then
        local extra_text = ""

        -- Pages before
        for i = extra_pages_before, 1, -1 do
            local page_num = current_page - i
            if page_num >= 1 then
                local pageText = self:getPageTextWithHighlights(page_num)
                if pageText and pageText ~= "" then
                    extra_text = extra_text .. "== Page " .. page_num .. " ==\n\n" .. pageText .. "\n\n"
                end
            end
        end

        -- Current page marker
        extra_text = extra_text .. "== Current page: " .. current_page .. " ==\n\n"
        if context.current_page.text then
            extra_text = extra_text .. context.current_page.text .. "\n\n"
        end

        -- Pages after
        for i = 1, extra_pages_after do
            local page_num = current_page + i
            if page_num <= page_count then
                local pageText = self:getPageTextWithHighlights(page_num)
                if pageText and pageText ~= "" then
                    extra_text = extra_text .. "== Page " .. page_num .. " ==\n\n" .. pageText .. "\n\n"
                end
            end
        end

        if extra_text ~= "" then
            context.pages_text = extra_text
            -- Remove current_page.text since it's in pages_text now
            context.current_page.text = nil
        end
    end

    -- Build text representation for clients without structured data support
    local textResponse = self:formatReadingContext(context)

    return {
        content = {
            { type = "text", text = textResponse },
            self:getContextResourceLink(),
        },
        structuredContent = context,
    }
end

function MCPTools:getReadingStats(args)
    if not self.stats then
        return { content = { { type = "text", text = "Error: reading statistics are not available" } }, isError = true }
    end
    local data, err = self.stats:getReadingStats(args and args.days)
    if not data then
        return { content = { { type = "text", text = "Error: " .. tostring(err) } }, isError = true }
    end
    return {
        content = { { type = "text", text = self.stats:formatText(data) } },
        structuredContent = data,
    }
end

function MCPTools:getBookMetadata(args)
    -- Return full book metadata for clients that don't support resources
    if not self.ui or not self.ui.document then
        return {
            content = {
                { type = "text", text = "No document is currently open" },
            },
        }
    end

    local doc = self.ui.document
    local props = doc:getProps()
    local DocSettings = require("docsettings")

    local metadata = {
        title = props.title or "Unknown",
        authors = formatAuthors(props.authors),
        language = props.language,
        series = props.series,
        keywords = props.keywords,
        description = props.description,
        file = doc.file,
        format = doc.file:match("%.([^.]+)$"),
        total_pages = doc:getPageCount(),
    }

    -- Get reading progress from settings
    local doc_settings = DocSettings:open(doc.file)
    if doc_settings then
        metadata.percent_finished = doc_settings:readSetting("percent_finished") or 0
        metadata.current_page = doc_settings:readSetting("last_page") or self.ui:getCurrentPage()
        local summary = doc_settings:readSetting("summary")
        if summary then
            metadata.status = summary.status
            metadata.rating = summary.rating
        end
    end

    -- Build text representation
    local textResponse = "Book Metadata\n" .. string.rep("=", 40) .. "\n\n"
    textResponse = textResponse .. "Title: " .. metadata.title .. "\n"
    if metadata.authors then
        textResponse = textResponse .. "Authors: " .. metadata.authors .. "\n"
    end
    if metadata.language then
        textResponse = textResponse .. "Language: " .. metadata.language .. "\n"
    end
    if metadata.series then
        textResponse = textResponse .. "Series: " .. metadata.series .. "\n"
    end
    if metadata.description then
        textResponse = textResponse .. "\nDescription:\n" .. metadata.description .. "\n"
    end
    textResponse = textResponse .. "\nFormat: " .. (metadata.format or "unknown") .. "\n"
    textResponse = textResponse .. "Pages: " .. metadata.total_pages .. "\n"
    textResponse = textResponse .. "Progress: " .. math.floor((metadata.percent_finished or 0) * 100) .. "%\n"
    if metadata.status then
        textResponse = textResponse .. "Status: " .. metadata.status .. "\n"
    end
    if metadata.rating then
        textResponse = textResponse .. "Rating: " .. metadata.rating .. "/5\n"
    end
    textResponse = textResponse .. "\nResource: book://current/metadata\n"

    return {
        content = {
            { type = "text", text = textResponse },
            {
                type = "resource_link",
                uri = "book://current/metadata",
                name = "Book Metadata",
                description = "Full metadata about the currently open book",
                mimeType = "application/json",
            },
        },
        structuredContent = metadata,
    }
end

-- Helper: Get chapter info with start/end pages
function MCPTools:getChapterInfo(page)
    local doc = self.ui.document
    local toc = doc:getToc()

    if not toc or #toc == 0 then
        return nil
    end

    -- Find the chapter containing the current page
    local current_chapter = nil
    local next_chapter_page = doc:getPageCount() + 1

    for i, item in ipairs(toc) do
        local chapter_page = item.page or 0
        if chapter_page <= page then
            current_chapter = {
                name = item.title or "",
                start_page = chapter_page,
                index = i,
            }
        end
        if chapter_page > page and not current_chapter then
            break
        end
        if current_chapter and chapter_page > page then
            next_chapter_page = chapter_page
            break
        end
    end

    if current_chapter then
        current_chapter.end_page = next_chapter_page - 1
        return current_chapter
    end

    return nil
end

-- Helper: Get all highlights on a page (for marking in text)
function MCPTools:getHighlightsForPage(page)
    local highlights = {}

    if self.ui.annotation and self.ui.annotation.annotations then
        for _, item in ipairs(self.ui.annotation.annotations) do
            if item.page == page then
                table.insert(highlights, {
                    text = item.text,
                    note = item.note,
                })
            end
        end
    end

    return highlights
end

-- Helper: Get page text with highlights marked inline using markdown
-- Format: text **highlighted text** text, or **highlighted text** (Note: note text) if there's a note
function MCPTools:getPageTextWithHighlights(page)
    if not self.resources then return nil end

    local pageText = self.resources:extractPageText(page)
    if not pageText or pageText == "" then return nil end

    return self:markHighlights(pageText, page)
end

-- Helper: Mark the highlights of a page in its text (see getPageTextWithHighlights).
-- Separate from reading the text, which is the slow part: text read earlier
-- can be marked again after a highlight or note changed.
function MCPTools:markHighlights(pageText, page)
    local highlights = self:getHighlightsForPage(page)
    if #highlights == 0 then return pageText end

    -- Sort highlights by length (longest first) to avoid partial replacements
    table.sort(highlights, function(a, b)
        return #(a.text or "") > #(b.text or "")
    end)

    -- Mark each highlight in the text
    for _, h in ipairs(highlights) do
        if h.text and h.text ~= "" then
            local replacement
            if h.note and h.note ~= "" then
                replacement = "**" .. h.text .. "** (Note: " .. h.note .. ")"
            else
                replacement = "**" .. h.text .. "**"
            end
            -- Simple string replacement (first occurrence). The replacement
            -- is given as a function, so a "%" in a highlight or note is
            -- kept as it is.
            local escaped_text = h.text:gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
            pageText = pageText:gsub(escaped_text, function() return replacement end, 1)
        end
    end

    return pageText
end

-- Helper: Format reading context as text for clients without structured data support
function MCPTools:formatReadingContext(context)
    local text = ""

    -- Book header
    if context.book then
        text = text .. context.book.title
        if context.book.authors then
            text = text .. " by " .. context.book.authors
        end
        text = text .. "\n"
    end

    -- Chapter info
    if context.chapter then
        text = text .. "Chapter: " .. context.chapter.name
        text = text .. " (pages " .. context.chapter.start_page .. "-" .. context.chapter.end_page .. ")\n"
    end

    -- If we have pages_text (extra pages were requested), use that
    if context.pages_text then
        text = text .. "\n" .. context.pages_text
    else
        -- Just current page
        if context.current_page then
            text = text .. "Page " .. context.current_page.number
            if context.book and context.book.total_pages then
                text = text .. " of " .. context.book.total_pages
            end
            text = text .. "\n\n"

            if context.current_page.text then
                text = text .. context.current_page.text
            end
        end
    end

    -- Selection (actual text selection)
    if context.selection then
        text = text .. "\n\n--- Selected text ---\n" .. context.selection
    end

    return text
end

function MCPTools:readPages(args)
    if not self.ui or not self.ui.document then
        return {
            content = {
                { type = "text", text = "No document is currently open" },
            },
        }
    end

    if not self.resources then
        return {
            content = {
                { type = "text", text = "Error: Resources not available" },
            },
            isError = true,
        }
    end

    local doc = self.ui.document
    local chapter_index = args.chapter and tonumber(args.chapter)
    local pages_range = args.pages

    -- Prefer chapter if specified
    if chapter_index then
        local contents = self.resources:read("book://current/chapters/" .. chapter_index)
        if contents and contents[1] then
            local result = contents[1]
            return {
                content = {
                    { type = "text", text = result.text or "No content available" },
                },
            }
        else
            return {
                content = {
                    { type = "text", text = "Error: Invalid chapter index or chapter not found" },
                },
                isError = true,
            }
        end
    end

    -- Fall back to pages range
    if pages_range then
        local contents = self.resources:read("book://current/pages/" .. pages_range)
        if contents and contents[1] then
            local result = contents[1]
            return {
                content = {
                    { type = "text", text = result.text or "No content available" },
                },
            }
        else
            return {
                content = {
                    { type = "text", text = "Error: Invalid page range" },
                },
                isError = true,
            }
        end
    end

    -- No valid input provided - give helpful error
    local page_count = doc:getPageCount()
    local current_page = self.ui:getCurrentPage()
    return {
        content = {
            { type = "text", text = "Please specify 'pages' (e.g., '5' or '10-15') or 'chapter' (index from TOC).\nCurrent page: " .. current_page .. " of " .. page_count },
        },
        isError = true,
    }
end

function MCPTools:searchBook(args)
    local query = args.query
    if not query or query == "" then
        return {
            content = {
                { type = "text", text = "Error: Empty search query" },
            },
            isError = true,
        }
    end

    local caseSensitive = args.case_sensitive or false
    local doc = self.ui.document

    -- Use KOReader's native findAllText for fulltext search
    -- This is the same method used by the built-in "Fulltext search" feature
    if doc.findAllText then
        local nb_context_words = 5 -- words before/after match for context
        local max_hits = 100       -- limit results
        local case_insensitive = not caseSensitive

        -- Convert query to a fuzzy regex pattern that matches both ASCII and typographic variants
        -- This handles cases where LLMs replace smart quotes with straight quotes or vice versa
        local fuzzyPattern = textToFuzzyRegex(query)
        local use_regex = true

        logger.dbg("MCP search: Using fuzzy regex pattern:", fuzzyPattern)
        local results = doc:findAllText(fuzzyPattern, case_insensitive, nb_context_words, max_hits, use_regex)

        if results and #results > 0 then
            -- Build structured results
            local structuredResults = {
                query = query,
                total_count = #results,
                results = {},
            }

            -- Add book context header for text response
            local bookContext = self:getBookContext()
            local resultText = self:formatBookHeader(bookContext)
            resultText = resultText .. "Found " .. #results .. " results:\n\n"

            for i, item in ipairs(results) do
                -- Get page number
                local pageno
                if doc.getPageFromXPointer and item.start then
                    pageno = doc:getPageFromXPointer(item.start)
                else
                    pageno = item.start or 0
                end

                -- Build structured result item
                local resultItem = {
                    page = pageno,
                    matched_text = item.matched_text or query,
                    context_before = item.prev_text,
                    context_after = item.next_text,
                }
                if item.start then
                    resultItem.start = tostring(item.start)
                end
                if item["end"] then
                    resultItem["end"] = tostring(item["end"])
                end
                table.insert(structuredResults.results, resultItem)

                -- Build text context
                local context = ""
                if item.prev_text then
                    context = context .. item.prev_text .. " "
                end
                context = context .. "**" .. (item.matched_text or query) .. "**"
                if item.next_text then
                    context = context .. " " .. item.next_text
                end

                resultText = resultText .. "Page " .. pageno .. ": " .. context

                -- Include XPointer positions for annotation support
                if item.start then
                    resultText = resultText .. "\n  start=" .. tostring(item.start)
                    if item["end"] then
                        resultText = resultText .. ", end=" .. tostring(item["end"])
                    end
                end

                resultText = resultText .. "\n\n"

                if i >= 20 then
                    resultText = resultText .. "... and " .. (#results - 20) .. " more results"
                    break
                end
            end
            return {
                content = {
                    { type = "text", text = resultText },
                    self:getContextResourceLink(),
                },
                structuredContent = structuredResults,
            }
        else
            return {
                content = {
                    { type = "text", text = "No results found for: " .. query },
                },
            }
        end
    end

    -- Fallback: for documents without findAllText, return an error
    return {
        content = {
            { type = "text", text = "Fulltext search is not available for this document type." },
        },
    }
end

function MCPTools:gotoPage(args)
    local page = tonumber(args.page)
    if not page then
        return {
            content = {
                { type = "text", text = "Error: Invalid page number" },
            },
            isError = true,
        }
    end

    local doc = self.ui.document
    local pageCount = doc:getPageCount()
    page = math.max(1, math.min(page, pageCount))

    -- Add current location to navigation history so "go back" works
    if self.ui.link and self.ui.link.addCurrentLocationToStack then
        self.ui.link:addCurrentLocationToStack()
    end

    -- Navigate to page using proper Event
    self.ui:handleEvent(Event:new("GotoPage", page))

    return {
        content = {
            { type = "text", text = "Navigated to page " .. page },
        },
    }
end

function MCPTools:annotate(args, ctx)
    -- This function adds a highlight or note to text
    -- If note is provided, it creates a highlight with a note
    -- If note is omitted, it creates just a highlight

    local Event = require("ui/event")

    local note_text = args.note
    local provided_text = args.text
    local arg_start = args.start
    local arg_end = args["end"]

    local doc = self.ui.document

    -- Get current selection if available
    local selected = nil
    if self.ui.highlight and self.ui.highlight.selected_text then
        selected = self.ui.highlight.selected_text
    end

    -- Determine what to highlight based on input combinations:
    -- 1. No text/positions: use current selection
    -- 2. Only positions (start/end): use those positions
    -- 3. Only text: search for it to find positions
    -- 4. Text + positions: use both as provided
    local text_to_highlight, start_pos, end_pos, pboxes
    local from_selection = false

    if arg_start and arg_end then
        -- Positions provided - use them. They are XPointers, which only
        -- reflowable (CRE) documents have.
        if self.ui.paging then
            return {
                content = {
                    { type = "text", text = "Error: start/end positions only work in reflowable books (EPUB, FB2, ...). For this book, pass the text to highlight instead." },
                },
                isError = true,
            }
        end
        if doc.isXPointerInDocument
            and not (doc:isXPointerInDocument(arg_start) and doc:isXPointerInDocument(arg_end)) then
            return {
                content = {
                    { type = "text", text = "Error: start or end is not a valid position in this book. Use the positions from search_book results." },
                },
                isError = true,
            }
        end
        start_pos = arg_start
        end_pos = arg_end
        -- Prefer the book's own text for the highlight over the model's copy
        local ok, book_text = pcall(doc.getTextFromXPointers, doc, start_pos, end_pos)
        text_to_highlight = (ok and book_text and book_text ~= "") and book_text or provided_text
    elseif provided_text then
        -- Only text provided - search for it to find positions
        if not doc.findAllText then
            return {
                content = {
                    { type = "text", text = "Error: Cannot search for text position - fulltext search not available for this document type" },
                },
                isError = true,
            }
        end

        -- Convert text to a fuzzy regex pattern that matches both ASCII and typographic variants
        -- This handles cases where LLMs replace smart quotes with straight quotes or vice versa
        local fuzzyPattern = textToFuzzyRegex(provided_text)
        local use_regex = true

        logger.dbg("MCP annotate: Using fuzzy regex pattern:", fuzzyPattern)
        local results = doc:findAllText(fuzzyPattern, true, 0, 5, use_regex)

        if not results or #results == 0 then
            return {
                content = {
                    { type = "text", text = "Error: Could not find the text in the book. Try using more distinctive words or check the exact spelling." },
                },
                isError = true,
            }
        end

        -- Use the first match
        local match = results[1]
        local found
        if self.ui.paging then
            found = self:pagingSelectionFromMatch(match)
        elseif match.start and match["end"] then
            found = { pos0 = match.start, pos1 = match["end"], text = match.matched_text }
        end
        if not found then
            return {
                content = {
                    { type = "text", text = "Error: Found the text but could not determine its position" },
                },
                isError = true,
            }
        end

        start_pos = found.pos0
        end_pos = found.pos1
        pboxes = found.pboxes
        text_to_highlight = found.text or match.matched_text or provided_text

        -- Warn if multiple matches found
        if #results > 1 then
            logger.dbg("MCP annotate: Multiple matches found for text, using first one")
        end
    elseif selected and selected.text and selected.text ~= "" then
        -- No text/positions provided - use current selection
        if not selected.pos0 or not selected.pos1 then
            return {
                content = {
                    { type = "text", text = "Error: Current selection is missing position information. Cannot add highlight without location data." },
                },
                isError = true,
            }
        end
        from_selection = true
        text_to_highlight = selected.text
        start_pos = selected.pos0
        end_pos = selected.pos1
    else
        return {
            content = {
                { type = "text", text = "Error: No text selected and no text or position information provided" },
            },
            isError = true,
        }
    end

    -- Check if annotation module is available (modern KOReader)
    if not self.ui.annotation then
        return {
            content = {
                { type = "text", text = "Error: Annotation module not available" },
            },
            isError = true,
        }
    end

    -- A retry answers a question about one passage of one book. If the
    -- selection or book changed since, the answer doesn't apply here.
    local passage = MRTR.digest({ doc.file or "", start_pos, end_pos })
    if ctx and ctx.state and ctx.state.s == "existing_note"
        and (type(ctx.state.x) ~= "table" or ctx.state.x.passage ~= passage) then
        return {
            content = {
                { type = "text", text = "The passage changed since the user was asked, so nothing was changed. Call annotate again without the previous answer." },
            },
            isError = true,
        }
    end
    -- The user's verified answer was to leave the note alone. Honor it even
    -- if the note or highlight changed meanwhile, so nothing gets written.
    if ctx and ctx.state and ctx.state.s == "existing_note" then
        local action, content = MRTR.getElicitResponse(ctx.inputResponses, "existing_note")
        if action == "decline" or action == "cancel"
            or (action == "accept" and content.choice == "Keep the existing note") then
            return {
                content = {
                    { type = "text", text = "Kept the existing note unchanged" },
                },
            }
        end
    end

    -- Check for duplicates using the annotation module's match function
    local annotations = self.ui.annotation.annotations or {}
    for i, existing in ipairs(annotations) do
        local matches = false
        if self.ui.rolling then
            -- For rolling documents, compare xpointers
            matches = existing.pos0 == start_pos and existing.pos1 == end_pos
        else
            -- For paging documents, compare position tables
            matches = existing.page == (self.ui.paging and start_pos.page or start_pos)
                and existing.pos0 and start_pos
                and existing.pos0.x == start_pos.x and existing.pos0.y == start_pos.y
                and existing.pos1 and end_pos
                and existing.pos1.x == end_pos.x and existing.pos1.y == end_pos.y
        end

        if matches then
            -- If a note is provided and different from existing, update it
            if note_text and note_text ~= "" and existing.note ~= note_text then
                local decision, prompt_result = self:resolveExistingNote(existing, note_text, args, ctx, passage)
                if prompt_result then
                    return prompt_result
                end
                if decision == "keep" then
                    return {
                        content = {
                            { type = "text", text = "Kept the existing note unchanged" },
                        },
                    }
                end
                local had_note = existing.note and existing.note ~= ""
                if decision == "append" and had_note then
                    self:writeNote(existing, existing.note .. "\n\n" .. note_text, args.note_format, true)
                else
                    self:writeNote(existing, note_text, args.note_format)
                end

                local verb = not had_note and "Added note to"
                    or (decision == "append" and "Appended to the note on" or "Replaced the note on")
                return {
                    content = {
                        { type = "text", text = verb .. " existing highlight" },
                    },
                }
            else
                -- Highlight already exists with same or no note
                return {
                    content = {
                        { type = "text", text = "A highlight already exists at this location" },
                    },
                }
            end
        end
    end

    -- Save through KOReader's own highlighter, so the highlight gets the
    -- user's default style and color, PDF page boxes, an EPUB CFI and the
    -- chapter title, and is written into the PDF file when the user enabled it
    local hl = self.ui.highlight
    if not (hl and hl.saveHighlight) then
        return {
            content = {
                { type = "text", text = "Error: Highlighting is not available for this document" },
            },
            isError = true,
        }
    end
    local ok, index
    if from_selection then
        ok, index = pcall(hl.saveHighlight, hl)
        -- Close the selection menu and clear the selection, as the UI does
        -- after highlighting
        if ok and index and hl.onClose then
            hl:onClose()
        end
    else
        -- saveHighlight() works on the current selection: put the passage
        -- there for the call, then restore whatever the user had selected
        local user_selection = hl.selected_text
        hl.selected_text = {
            pos0 = start_pos,
            pos1 = end_pos,
            text = text_to_highlight or "",
            pboxes = pboxes,
        }
        ok, index = pcall(hl.saveHighlight, hl)
        hl.selected_text = user_selection
    end
    local item = ok and index and self.ui.annotation.annotations[index]
    if not item then
        logger.warn("MCP annotate: saveHighlight failed:", ok and "no index" or index)
        return {
            content = {
                { type = "text", text = "Error: KOReader could not save the highlight at this location" },
            },
            isError = true,
        }
    end

    -- Add the note the way KOReader's note editor does
    if note_text and note_text ~= "" then
        self:writeNote(item, note_text, args.note_format)
    end
    UIManager:setDirty(self.ui.dialog, "ui")

    -- Build concise response message
    local response
    if note_text and note_text ~= "" then
        response = "Added highlight with note"
    else
        response = "Added highlight"
    end

    return {
        content = {
            { type = "text", text = response },
        },
    }
end

-- Turn a findAllText() match in a paged document (PDF, DjVu) into a selection
-- for saveHighlight(): native page positions, text and page boxes.
-- @return { pos0, pos1, text, pboxes } or nil
function MCPTools:pagingSelectionFromMatch(match)
    local page, boxes = match.start, match.boxes
    if type(page) ~= "number" or type(boxes) ~= "table" or #boxes == 0 then
        return nil
    end
    local first, last = boxes[1], boxes[#boxes]
    local pos0 = { page = page, x = first.x + first.w / 2, y = first.y + first.h / 2 }
    local pos1 = { page = page, x = last.x + last.w / 2, y = last.y + last.h / 2 }
    -- The match boxes are native page coordinates: read the text with
    -- reflow off, as KOReader does when it extends a highlight
    local doc = self.ui.document
    local configurable = doc.configurable
    local text_wrap = configurable and configurable.text_wrap
    if configurable then
        configurable.text_wrap = 0
    end
    local ok, sel = pcall(doc.getTextFromPositions, doc, pos0, pos1)
    if configurable then
        configurable.text_wrap = text_wrap
    end
    if not ok or type(sel) ~= "table" or type(sel.pboxes) ~= "table" or #sel.pboxes == 0 then
        logger.warn("MCP annotate: no page boxes for the match on page", page, ok and "" or sel)
        return nil
    end
    return {
        pos0 = sel.pos0 or pos0,
        pos1 = sel.pos1 or pos1,
        text = sel.text,
        pboxes = sel.pboxes,
    }
end

local NOTE_FORMATS = { plain = false, markdown = "md", html = "html" }

-- Set an annotation's note the way KOReader's note editor does: write it into
-- the PDF when that's enabled and keep the highlight/note counts right.
-- @param note_format "plain", "markdown", "html" or nil (plain, or the
--        current format when keep_format is set)
function MCPTools:writeNote(item, note, note_format, keep_format)
    local had_note = item.note and item.note ~= ""
    item.note = note
    local format = NOTE_FORMATS[note_format]
    if format ~= nil then
        item.note_format = format or nil
    elseif not keep_format then
        item.note_format = nil
    end
    if self.ui.highlight and self.ui.highlight.writePdfAnnotation then
        self.ui.highlight:writePdfAnnotation("content", item, note)
    end
    if had_note then
        self.ui:handleEvent(Event:new("AnnotationsModified", { item }))
    else
        self.ui:handleEvent(Event:new("AnnotationsModified",
            { item, nb_highlights_added = -1, nb_notes_added = 1 }))
    end
end

-- Decide what to do when annotate would overwrite an existing note.
-- Asks the user through elicitation when the client supports it (MCP
-- 2026-07-28 multi round-trip request); otherwise asks the model to choose.
-- @return decision ("replace", "append", "keep"), or nil and a tool result
--         to return instead (a question for the user or the model)
-- Longest prefix of `s` of at most `max_bytes` that doesn't split a UTF-8 character
local function utf8Prefix(s, max_bytes)
    if #s <= max_bytes then
        return s
    end
    local cut = max_bytes
    -- Step back over continuation bytes (10xxxxxx) to a character boundary
    while cut > 0 do
        local next_byte = s:byte(cut + 1)
        if not next_byte or next_byte < 0x80 or next_byte >= 0xC0 then
            break
        end
        cut = cut - 1
    end
    return s:sub(1, cut)
end
MCPTools._utf8Prefix = utf8Prefix

function MCPTools:resolveExistingNote(existing, note_text, args, ctx, passage)
    if not existing.note or existing.note == "" then
        return "replace"
    end
    local explicit = args.if_note_exists
    if explicit == "replace" or explicit == "append" or explicit == "keep" then
        return explicit
    end

    local CHOICES = {
        ["Replace it"] = "replace",
        ["Add the new note below it"] = "append",
        ["Keep the existing note"] = "keep",
    }

    if ctx and ctx.modern and MRTR.supportsFormElicitation(ctx.clientCapabilities) and MRTR.available() then
        local digest = MRTR.callDigest("tools/call", "annotate", args)
        -- The question is about this note on this passage: bind the state to
        -- both, so a changed note (or a replayed answer) asks again
        local context = { passage = passage, note = MRTR.digest(existing.note) }
        -- ctx.state was verified (signature, expiry, same call) by the protocol
        local state = ctx.state
        if state and state.s == "existing_note" and type(state.x) == "table"
            and state.x.passage == context.passage and state.x.note == context.note then
            local action, content = MRTR.getElicitResponse(ctx.inputResponses, "existing_note")
            if action == "accept" and CHOICES[content.choice] then
                return CHOICES[content.choice]
            elseif action == "decline" or action == "cancel" then
                return "keep"
            end
            -- No usable answer: ask again below
        end

        local preview = existing.note
        if #preview > 200 then
            preview = utf8Prefix(preview, 200) .. "…"
        end
        return nil, MRTR.elicitForm("existing_note",
            "This passage already has a note:\n\n" .. preview .. "\n\nWhat should happen to it?",
            {
                type = "object",
                properties = {
                    choice = {
                        type = "string",
                        title = "Existing note",
                        enum = { "Replace it", "Add the new note below it", "Keep the existing note" },
                        default = "Add the new note below it",
                    },
                },
                required = { "choice" },
            },
            MRTR.encodeState("existing_note", digest, context))
    end

    -- No way to ask the user directly: let the model ask and call again
    return nil, {
        content = {
            {
                type = "text",
                text = "This passage already has a different note: \"" .. existing.note .. "\". "
                    .. "Nothing was changed. Ask the user what to do, then call annotate again with "
                    .. "if_note_exists set to \"replace\", \"append\" or \"keep\".",
            },
        },
    }
end

return MCPTools
