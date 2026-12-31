select(2, ...) 'aux.core.scan'

-- Forever: rewritten for the modern auction house (C_AuctionHouse).
--
-- Classic aux paged through results 50 auctions at a time. The modern auction house works in two steps:
--   1. a browse query returns one row per distinct item ("item key") matching the search
--   2. a search query per item key returns the individual auctions (or, for commodities, price tiers)
-- aux's scan callbacks are kept, with one "page" now meaning one item key. A full scan ("get_all")
-- uses C_AuctionHouse.ReplicateItems, which the server allows once every 15 minutes.

local aux = require 'aux'
local info = require 'aux.util.info'
local history = require 'aux.core.history'

M.REPLICATE_COOLDOWN = 15 * 60
-- 0.8.2 (FB-037, FB-027): how long a Full scan waits for the server's first answer. It was 2 minutes;
-- since Forever launched a player saw the list take more than 5 minutes to arrive, so the scan gave
-- up before the server answered ("i cant scan today", deep_structure).
M.REPLICATE_WAIT = 10 * 60
-- 0.9: Forever's AH throttle can freeze (IsThrottledMessageSystemReady stuck false, Seen 2026-11-20).
-- Give up after THROTTLE_TIMEOUT seconds with a clear message instead of hanging forever.
M.THROTTLE_TIMEOUT = 10
M.THROTTLE_TEXT = 'The auction house stopped accepting requests (its throttle is stuck). Try again in a moment, or /reload if Blizzard\'s auction house is stuck too.'

-- 0.9: scan priority so background/watch scans never kill an explicit user action or Full scan.
M.PRIORITY_BACKGROUND = 1 -- auto Full scan, background row refill
M.PRIORITY_WATCH = 2      -- Sniper rounds, Live auto-refreshes
M.PRIORITY_USER = 3       -- explicit Search, Post, Auctions, Buy refresh (default)

local TIMEOUT = 20

local state

-- auxForever: search timing log (/aux debug). While it is on, each search records where its time
-- goes and prints a summary when it ends, so slow searches can be measured instead of guessed.
local timing

local function timing_add(field, amount)
    if timing then
        timing[field] = timing[field] + (amount or 1)
    end
end

local function format_seconds(seconds)
    if seconds >= 60 then
        return format('%dm %02ds', floor(seconds / 60), floor(seconds % 60))
    end
    return format('%.1fs', seconds)
end

-- the summary lines for a finished (or stopped) search
function M.timing_report(t, total, stopped)
    local lines = {}
    local head = 'Search timing' .. (stopped and ' (stopped)' or '') .. ': ' .. format_seconds(total)
    if t.items > 0 then
        head = head .. format(' for %d %s, %.2fs each', t.items, t.items == 1 and 'item' or 'items', total / t.items)
    end
    tinsert(lines, head)
    local other = max(0, total - t.browse - t.answer - t.throttle - t.item_data)
    tinsert(lines, format('Waiting: item list %s, server answers %s, throttle %s, item data %s, other %s',
        format_seconds(t.browse), format_seconds(t.answer), format_seconds(t.throttle), format_seconds(t.item_data), format_seconds(other)))
    tinsert(lines, format('Answers: %d on time, %d after the 1s fallback, %d timed out (20s each), %d dropped and resent',
        t.event, t.cached, t.timeout, t.dropped))
    -- 0.8.2.1 build 2 (outside review, R-05): the game has an event of its own for "results arrived"
    -- (AUCTION_HOUSE_NEW_RESULTS_RECEIVED, made for addons: Code, Blizzard's documentation, build
    -- 70888; not seen in game). aux does not act on it yet. Counted here so that one /aux debug
    -- line says whether it also comes for the answers aux takes after its 1 second wait; if it
    -- does, aux can wait for it instead of guessing.
    if (t.requests or 0) > 0 then
        tinsert(lines, format('The game announced %d of %d answers itself, %d of the %d taken after the 1s fallback',
            t.signal or 0, t.requests, t.cached_signal or 0, t.cached))
    end
    if #t.slow > 0 then
        sort(t.slow, function(a, b) return a.seconds > b.seconds end)
        local parts = {}
        for i = 1, min(3, #t.slow) do
            tinsert(parts, format('%s %s', t.slow[i].name, format_seconds(t.slow[i].seconds)))
        end
        tinsert(lines, 'Slowest: ' .. table.concat(parts, ', '))
    end
    return lines
end

-- 0.8.2 (FB-027): the chat line when a Full scan ends, with how long it took and how much of that was
-- the auction house's answer, so slow scans can be measured in game without /aux debug. nil when
-- the scan got no answer (it printed why already).
function M.full_scan_summary(result, recorded)
    local full = result and result.full
    if not full or full.failed then
        return
    end
    local total = (full.server or 0) + (full.arriving or 0) + (full.reading or 0) + (full.items or 0)
    return format('Full scan complete: %d auctions recorded in %s (the auction house took %s to answer, %s to send the list; reading took %s).',
        recorded or full.auctions or 0, format_seconds(total), format_seconds(full.server or 0), format_seconds(full.arriving or 0),
        format_seconds((full.reading or 0) + (full.items or 0)))
end

function M.new_timing()
    return {t0 = GetTime(), items = 0, event = 0, cached = 0, timeout = 0, dropped = 0,
        browse = 0, answer = 0, throttle = 0, item_data = 0, slow = {}, requests = 0, signal = 0, cached_signal = 0}
end

local function timing_finish(stopped)
    if timing then
        for _, line in ipairs(timing_report(timing, GetTime() - timing.t0, stopped)) do
            aux.print(line)
        end
        timing = nil
    end
end

local SORTS = {
    {sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false},
    {sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false},
}

local SEARCH_SORTS = {
    {sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false},
}

local QUALITY_FILTERS = {
    [0] = Enum.AuctionHouseFilter.PoorQuality,
    Enum.AuctionHouseFilter.CommonQuality,
    Enum.AuctionHouseFilter.UncommonQuality,
    Enum.AuctionHouseFilter.RareQuality,
    Enum.AuctionHouseFilter.EpicQuality,
    Enum.AuctionHouseFilter.LegendaryQuality,
}

function aux.event.CLOSE()
	abort()
end

function M.is_scanning()
    return state ~= nil
end

-- the running scan's priority, 0 when none runs
function M.priority()
    return state and (state.priority or PRIORITY_USER) or 0
end

function M.is_throttled()
    return state ~= nil and state.result ~= nil and state.result.throttled == true
end

-- 0.8.2 build 3 (review H-008, finding 2): code that wants every item's prices from a Full scan (the
-- Sniper) registers f(at, key, flat): at is the same for every item of one scan, flat the unit prices
-- and units as history.market_price takes them
local view_handlers = {}
function M.on_full_scan_view(f)
    tinsert(view_handlers, f)
end

-- 0.8.2 (FB-037): a Full scan is running. Since launch the server can take minutes to answer one,
-- so scans that start by themselves (Sniper rounds, the Auctions tab's price check) wait for it
-- instead of stopping it.
function M.is_full_scan()
    return state ~= nil and state.params.get_all == true
end

function M.owner_auctions()
    local auctions = {}
    for i = 1, C_AuctionHouse.GetNumOwnedAuctions() do
        local owned = C_AuctionHouse.GetOwnedAuctionInfo(i)
        local record = owned and info.owned_record(owned)
        if record then
            auctions[i] = record
        end
    end
    return pairs(auctions)
end

function M.bidder_auctions()
    local auctions = {}
    for i = 1, C_AuctionHouse.GetNumBids() do
        local bid = C_AuctionHouse.GetBidInfo(i)
        local record = bid and info.bid_record(bid)
        if record then
            auctions[i] = record
        end
    end
    return pairs(auctions)
end

function M.start(params)
    local priority = params.priority or PRIORITY_USER
    if state then
        -- 0.9: a lower-priority scan (background refill, Sniper/Live round) never kills a running
        -- higher-priority scan (explicit user search, Post, Buy refresh, or Full scan).
        if priority < (state.priority or PRIORITY_USER) then
            do (params.on_abort or pass)() end
            return false
        end
        -- 0.8.2 (FB-037): a Full scan stopped before it finished leaves its prices incomplete, and the
        -- game still counts it; say so instead of losing it without a word
        if state.params.get_all and not params.get_all then
            aux.print('Full scan stopped by a new search before it finished, so its prices are incomplete. Run it again when the Full scan button lights up.')
        end
        abort()
    end
    do (params.on_scan_start or pass)() end
    local scan_state
    aux.coro_thread(function()
        state = {
            id = aux.coro_id(),
            params = params,
            priority = priority,
            listener_ids = {},
            views = {}, -- price key -> unit prices and counts seen so far in this scan
        }
        scan_state = state
        -- background scans (Sniper rounds, the Auctions tab's price check) set quiet: no chat lines
        timing = aux.account_data.debug_timing and not params.quiet and new_timing() or nil
        scan()
    end, function()
        -- an error stopped the scan: end it as if stopped, so nothing waits for it forever
        if state and state == scan_state then
            for id in pairs(state.listener_ids) do
                aux.kill_listener(id)
            end
            local on_abort = state.params.on_abort
            state = nil
            timing = nil
            aux.print('The search stopped because of an error. Please send the error text (BugSack) to the author.')
            do (on_abort or pass)() end
        end
    end)
    return true
end

function M.abort()
    if state then
        aux.coro_kill(state.id)
        for id in pairs(state.listener_ids) do
            aux.kill_listener(id)
        end
        local on_abort = state.params.on_abort
        state = nil
        timing_finish(true)
        do (on_abort or pass)() end
    end
end

-- What a finished scan hands to on_complete (outside review 2026-11-10, R-01 and R-02): how it went,
-- so the caller does not take part of the auction house for all of it.
--   no_list       an item list was asked for and the auction house did not answer
--   partial_list  an item list arrived only in part (a request for more of it failed)
--   unread        how many single items could not be read (nil: none)
--   throttled     the auction house throttle froze before a request could be sent
--   full          the Full scan's timings (replicate)
function complete()
    local on_complete = state.params.on_complete
    local unread, quiet, result = state.unread, state.params.quiet, state.result or {}
    result.unread = unread
    state = nil
    timing_finish()
    if not quiet then
        if result.throttled then
            aux.print(THROTTLE_TEXT)
        else
            if result.partial_list then
                aux.print(PARTIAL_LIST_TEXT)
            end
            if unread then
                aux.print(unread_text(unread))
            end
        end
    end
    do (on_complete or pass)(result) end
end

M.PARTIAL_LIST_TEXT = 'The auction house sent only part of the item list (it was slow to answer), so some items are missing. Search again (on the Post tab: Refresh) to read them all.'

-- whether a finished scan saw everything it asked for (result: what on_complete is handed)
function M.saw_everything(result)
    return not (result and (result.no_list or result.partial_list or result.unread or result.throttled))
end

-- an item list that did not arrive, or only in part, is noted on the scan's result
local function note_list(results, whole)
    state.result = state.result or {}
    if not results then
        state.result.no_list = true
        -- quiet scans (Sniper rounds, the Auctions tab's check) say nothing in chat
        if not state.params.quiet and not state.result.throttled then
            aux.print('the auction house did not respond to the search')
        end
    elseif not whole then
        state.result.partial_list = true
    end
end

-- auxForever (0.7.1, FB-014): an item the search could not read (the auction house did not
-- answer, or the game had not loaded the item in time) used to be skipped without a word, so a
-- search could miss items Blizzard's window shows. Now the search says so when it ends.
function note_unread()
    if state then
        state.unread = (state.unread or 0) + 1
    end
end

function M.unread_text(count)
    return format('%d %s could not be read in time (the auction house or the game was slow to answer). Search again to include %s.',
        count, count == 1 and 'item' or 'items', count == 1 and 'it' or 'them')
end

function get_query()
	return state.params.queries[state.query_index]
end

-- A callback may abort the scan (or start a new one). The aborted coroutine is killed at its next
-- yield, so yield right away instead of touching the state again.
function check_aborted(scan_state)
    if state ~= scan_state then
        aux.coro_wait()
    end
end

-- Starts listening for any of the given events before a request is sent; the returned
-- function waits until one arrives (and passes the optional predicate), the optional stop
-- function returns true, or the timeout runs out.
function listen(events, predicate)
    local received
    local ids = {}
    for _, event in ipairs(events) do
        local id = aux.event_listener(event, function(...)
            if not received and (not predicate or predicate(...)) then
                received = event
            end
        end)
        ids[id] = true
        state.listener_ids[id] = true
    end
    return function(timeout, stop)
        local t0 = GetTime()
        while not received and GetTime() - t0 < (timeout or TIMEOUT) and not (stop and stop(GetTime() - t0)) do
            aux.coro_wait()
        end
        for id in pairs(ids) do
            aux.kill_listener(id)
            state.listener_ids[id] = nil
        end
        return received
    end
end

-- Sends a request and waits for its answer; returns the event that answered it (or true when
-- cached results were used). A request the throttle system drops is sent again. The client does
-- not always fire the results event again for results it already holds, so if no event arrives
-- within a second but cached() reports results, those are used.
local requests_sent = 0

-- 0.9.2: requests sent so far (resends included), so a caller can count what one step cost
function M.requests_sent()
    return requests_sent
end

function request(send, events, match, cached)
    for _ = 1, 3 do
        requests_sent = requests_sent + 1
        local t_throttle = GetTime()
        if not wait_throttle() then
            timing_add('throttle', GetTime() - t_throttle)
            state.result = state.result or {}
            state.result.throttled = true
            return false
        end
        timing_add('throttle', GetTime() - t_throttle)
        local t_answer = GetTime()
        local dropped
        local drop_id = aux.event_listener('AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED', function()
            dropped = true
        end)
        state.listener_ids[drop_id] = true
        -- 0.9.2: the game's own "results arrived" event. When it comes and the results are there,
        -- they are taken at once instead of after the 1s fallback (an item read again often fires
        -- no results event of its own, so each such read waited a flat second). When the event
        -- never comes, nothing changes. Still counted for the timing log (see timing_report).
        local signalled
        local signal_id = aux.event_listener('AUCTION_HOUSE_NEW_RESULTS_RECEIVED', function()
            signalled = true
        end)
        state.listener_ids[signal_id] = true
        local wait = listen(events, match)
        send()
        local received = wait(TIMEOUT, function(elapsed)
            return dropped or (cached and (signalled or elapsed > 1) and cached())
        end)
        aux.kill_listener(drop_id)
        state.listener_ids[drop_id] = nil
        aux.kill_listener(signal_id)
        state.listener_ids[signal_id] = nil
        timing_add('answer', GetTime() - t_answer)
        timing_add('requests')
        if signalled then
            timing_add('signal')
        end
        if received then
            timing_add('event')
            return received
        elseif not dropped then
            local from_cache = cached and cached() or false
            timing_add(from_cache and 'cached' or 'timeout')
            if from_cache and signalled then
                timing_add('cached_signal')
            end
            return from_cache
        end
        timing_add('dropped')
    end
    return false
end

function wait_throttle()
    local t0 = GetTime()
    while not C_AuctionHouse.IsThrottledMessageSystemReady() do
        if GetTime() - t0 >= THROTTLE_TIMEOUT then
            return false
        end
        aux.coro_wait()
    end
    return true
end

function wait_item(item_id)
    if C_Item.IsItemDataCachedByID(item_id) then
        return true
    end
    info.request_item(item_id)
    local t0 = GetTime()
    while not C_Item.IsItemDataCachedByID(item_id) and GetTime() - t0 < 3 do
        aux.coro_wait()
    end
    timing_add('item_data', GetTime() - t0)
    return C_Item.IsItemDataCachedByID(item_id)
end

function same_item_key(a, b)
    return a and b
        and a.itemID == b.itemID
        and (a.itemLevel or 0) == (b.itemLevel or 0)
        and (a.itemSuffix or 0) == (b.itemSuffix or 0)
        and (a.battlePetSpeciesID or 0) == (b.battlePetSpeciesID or 0)
end

function item_key_info(item_key)
    local key_info = C_AuctionHouse.GetItemKeyInfo(item_key)
    if not key_info then
        local t0 = GetTime()
        listen({'ITEM_KEY_ITEM_INFO_RECEIVED'}, function(item_id) return item_id == item_key.itemID end)(3)
        timing_add('item_data', GetTime() - t0)
        key_info = C_AuctionHouse.GetItemKeyInfo(item_key)
    end
    return key_info
end

function category_filters(blizzard_query)
    if not AuctionCategories or not blizzard_query.class then
        return {}
    end
    local category = AuctionCategories[blizzard_query.class]
    if category and blizzard_query.subclass then
        category = category.subCategories and category.subCategories[blizzard_query.subclass]
        if category and blizzard_query.slot then
            category = category.subCategories and category.subCategories[blizzard_query.slot]
        end
    end
    return category and category.filters or {}, category and category.implicitFilter
end

function browse_query(blizzard_query)
    local filters = {}
    for quality = blizzard_query.quality or 0, 5 do
        tinsert(filters, QUALITY_FILTERS[quality])
    end
    if blizzard_query.usable then
        tinsert(filters, Enum.AuctionHouseFilter.UsableOnly)
    end
    -- as in Classic aux, exact matching is not used for weapons and armor because of random suffixes
    if blizzard_query.exact and blizzard_query.class ~= 1 and blizzard_query.class ~= 2 then
        tinsert(filters, Enum.AuctionHouseFilter.ExactMatch)
    end
    local item_class_filters, implicit_filter = category_filters(blizzard_query)
    if implicit_filter then
        tinsert(filters, implicit_filter)
    end
    return {
        searchString = blizzard_query.name or '',
        minLevel = blizzard_query.min_level or 0,
        maxLevel = blizzard_query.max_level or 0,
        filters = filters,
        itemClassFilters = item_class_filters,
        sorts = SORTS,
    }
end

-- auxForever: the item list of a query, one entry per item with only itemKey, totalQuantity,
-- minPrice and containsOwnerItem. Returns nil if the auction house did not answer, and as a second
-- value whether the whole list arrived: when a request for more of it fails, what came so far is
-- returned with false (it used to pass as the whole list, R-02).
-- 0.8.2 build 3 (review H-008, finding 6): the item key of the last item search sent (nil after an
-- item list). In 0.4.1 a gear deal could not be bought once other items had been searched after it
-- (Seen); the Sniper reads a gear deal again first unless its own search was the last one.
local last_read
function M.last_read_is(item_key)
    return same_item_key(last_read, item_key)
end

function browse_results(blizzard_query)
    local query = browse_query(blizzard_query)
    return list_results(function() C_AuctionHouse.SendBrowseQuery(query) end)
end

-- 0.9.1: the item list of the given item keys only, all of them in one request
-- (C_AuctionHouse.SearchForItemKeys), as browse_results returns it; nil when the game has no such
-- function or the auction house did not answer
function M.key_results(item_keys)
    if not C_AuctionHouse.SearchForItemKeys or #item_keys == 0 then
        return
    end
    return list_results(function() C_AuctionHouse.SearchForItemKeys(item_keys, SORTS) end)
end

-- 0.9.2: params.on_list_page(results) is handed each page of an item list as it arrives (the first
-- page, then what each request for more added), so a caller can act on it before the rest is in.
-- A page taken after the 1s fallback (its event never came) is not handed on; the caller gets the
-- whole list at the end as before and must look for what it has not seen. The callback may send
-- requests of its own (the Sniper opens possible deals); the list carries on after it.
function list_results(send)
    local events = {'AUCTION_HOUSE_BROWSE_RESULTS_UPDATED', 'AUCTION_HOUSE_BROWSE_RESULTS_ADDED', 'AUCTION_HOUSE_BROWSE_FAILURE'}
    local scan_state = state
    local on_page = state.params.on_list_page
    last_read = nil
    local added
    local added_id = aux.event_listener('AUCTION_HOUSE_BROWSE_RESULTS_ADDED', function(results)
        added = results
    end)
    state.listener_ids[added_id] = true
    local function stop_listening()
        aux.kill_listener(added_id)
        state.listener_ids[added_id] = nil
    end
    local answer = request(send, events)
    if not answer or answer == 'AUCTION_HOUSE_BROWSE_FAILURE' then
        stop_listening()
        return
    end
    -- how many results have come so far, kept from the pages so the list is not copied per page
    local first = C_AuctionHouse.GetBrowseResults()
    local count = #first
    if on_page then
        on_page(first)
        check_aborted(scan_state)
    end
    first = nil
    local whole = true
    while not C_AuctionHouse.HasFullBrowseResults() and not (state.result and state.result.throttled) do
        -- 0.9.2: a page whose event never came stalled the list for the whole TIMEOUT (20s); the
        -- list having grown (or being whole) counts as the answer after the 1s fallback
        local grown
        local function cached()
            if C_AuctionHouse.HasFullBrowseResults() then
                return true
            end
            grown = #C_AuctionHouse.GetBrowseResults()
            return grown > count
        end
        added = nil
        -- an item read by on_page is no longer the last search once the list carries on
        last_read = nil
        answer = request(function() C_AuctionHouse.RequestMoreBrowseResults() end, events, nil, cached)
        if not answer or answer == 'AUCTION_HOUSE_BROWSE_FAILURE' then
            whole = false
            break
        end
        if answer == 'AUCTION_HOUSE_BROWSE_RESULTS_ADDED' and added then
            count = count + #added
            if on_page then
                on_page(added)
                check_aborted(scan_state)
            end
        else
            count = grown or #C_AuctionHouse.GetBrowseResults()
        end
    end
    stop_listening()
    if state.result and state.result.throttled then
        whole = false
    end
    return C_AuctionHouse.GetBrowseResults(), whole
end

-- Returns the list of item keys matching the query, or nil if the auction house did not answer.
function browse(blizzard_query)
    local results = browse_results(blizzard_query)
    if not results then
        return
    end
    local item_keys = {}
    for _, result in ipairs(results) do
        tinsert(item_keys, result.itemKey)
    end
    return item_keys
end

-- auxForever: an item key as text, the same form as a record's item_key ("item:suffix")
function M.item_key_string(item_key)
    return item_key.itemID .. ':' .. (item_key.itemSuffix or 0)
end

-- the records of one item's rows, and how many rows could not be made because the game has not
-- loaded the item yet
local function read_rows(count, get, make)
    local records, missing = {}, 0
    for i = 1, count do
        local result = get(i)
        local record = result and make(result)
        if record then
            tinsert(records, record)
        elseif result then
            missing = missing + 1
        end
    end
    return records, missing
end

-- Returns the auction records for one item key, or nil if the auction house did not answer, and
-- whether every auction of the item was read (a failed request for more leaves the view incomplete:
-- auxForever 0.5, only complete views give a market price).
function search(item_key)
    local key_info = item_key_info(item_key)
    if not key_info then
        note_unread()
        return
    end
    last_read = item_key
    wait_item(item_key.itemID)
    -- 0.9.1: params.enough(item_key, unit price of the last row read) stops reading more pages once
    -- the rest cannot matter (the Auctions tab's undercut check needs nothing above your price). The
    -- rows come cheapest first; a view cut short is not complete, so it records no market price.
    local enough = state and state.params and state.params.enough

    local records, complete, rows = {}, true
    if key_info.isCommodity then
        local item_id = item_key.itemID
        local function match(id) return id == item_id end
        local events = {'COMMODITY_SEARCH_RESULTS_UPDATED', 'COMMODITY_SEARCH_RESULTS_ADDED'}
        local function cached()
            return C_AuctionHouse.HasFullCommoditySearchResults(item_id) or C_AuctionHouse.GetCommoditySearchResultsQuantity(item_id) > 0
        end
        if not request(function() C_AuctionHouse.SendSearchQuery(item_key, SEARCH_SORTS, true) end, events, match, cached) then
            note_unread()
            return
        end
        while not C_AuctionHouse.HasFullCommoditySearchResults(item_id) do
            if enough then
                local last = C_AuctionHouse.GetCommoditySearchResultInfo(item_id, C_AuctionHouse.GetNumCommoditySearchResults(item_id))
                if last and enough(item_key, last.unitPrice or 0) then
                    complete = false
                    break
                end
            end
            if not request(function() C_AuctionHouse.RequestMoreCommoditySearchResults(item_id) end, events, match) then
                complete = false
                break
            end
        end
        rows = function()
            return read_rows(C_AuctionHouse.GetNumCommoditySearchResults(item_id), function(i)
                return C_AuctionHouse.GetCommoditySearchResultInfo(item_id, i)
            end, info.commodity_record)
        end
    else
        local function match(key) return same_item_key(key, item_key) end
        local events = {'ITEM_SEARCH_RESULTS_UPDATED', 'ITEM_SEARCH_RESULTS_ADDED'}
        local function cached()
            return C_AuctionHouse.HasSearchResults(item_key)
                and (C_AuctionHouse.HasFullItemSearchResults(item_key) or C_AuctionHouse.GetItemSearchResultsQuantity(item_key) > 0)
        end
        if not request(function() C_AuctionHouse.SendSearchQuery(item_key, SEARCH_SORTS, true) end, events, match, cached) then
            note_unread()
            return
        end
        while not C_AuctionHouse.HasFullItemSearchResults(item_key) do
            if enough then
                local last = C_AuctionHouse.GetItemSearchResultInfo(item_key, C_AuctionHouse.GetNumItemSearchResults(item_key))
                if last and (last.buyoutAmount or 0) > 0 and enough(item_key, last.buyoutAmount / max(1, last.quantity or 1)) then
                    complete = false
                    break
                end
            end
            if not request(function() C_AuctionHouse.RequestMoreItemSearchResults(item_key) end, events, match) then
                complete = false
                break
            end
        end
        rows = function()
            return read_rows(C_AuctionHouse.GetNumItemSearchResults(item_key), function(i)
                return C_AuctionHouse.GetItemSearchResultInfo(item_key, i)
            end, info.item_search_record)
        end
    end
    local missing
    records, missing = rows()
    if missing > 0 then
        -- the game had not loaded the item yet (one it has never seen, on a busy server): wait up
        -- to 5 more seconds, reading the rows again twice a second
        info.request_item(item_key.itemID)
        local t0, next_try = GetTime(), GetTime() + .5
        while missing > 0 and GetTime() - t0 < 5 do
            aux.coro_wait()
            if GetTime() >= next_try then
                next_try = GetTime() + .5
                records, missing = rows()
            end
        end
        timing_add('item_data', GetTime() - t0)
    end
    if missing > 0 then
        note_unread()
        complete = false
    end
    return records, complete
end

-- auxForever (0.5): a complete view of one item is its market price for the day
-- 0.8 (review H-002, finding 1): one gear name can be listed under several versions, each read as a
-- search of its own. A scan adds up the views of one name (state.views), so the last version read
-- no longer replaces the others. A single version read on its own (a fast row opened, a Sniper
-- candidate) is not a complete look at gear with an ending, so it records only today's lowest.
local function has_ending(record)
    return record.price_key and record.price_key ~= record.item_id .. ':0'
end

local function record_view(records, complete, one_version)
    if not (complete and records and #records > 0) then
        return
    end
    if one_version and has_ending(records[1]) then
        return
    end
    history.record_view_of(records, state and state.views)
end

function process_auction(auction, page, total, collector)
    -- a fast mode row only knows the lowest price, which may be a bid: it is not price history
    if not auction.fast then
        history.process_auction(auction)
        if collector then
            history.collect(collector, auction)
        end
    end
    auction.page = page
    auction.blizzard_query = get_query().blizzard_query
    if not get_query().validator or get_query().validator(auction) then
        do (state.params.on_auction or pass)(auction, total) end
    end
end

function scan_item_keys(item_keys)
    local scan_state = state
    local blizzard_query = get_query().blizzard_query or empty
    local first_page = blizzard_query.first_page or 0
    local last_page = min(blizzard_query.last_page or math.huge, #item_keys - 1)
    -- 0.8 (review H-006, finding 3): the versions of one item add up to one price, written once the
    -- item's last version is in (an item ID whose versions are not all complete writes none)
    local left, held, partial = {}, {}, {}
    for page = first_page, last_page do
        local id = item_keys[page + 1].itemID
        left[id] = (left[id] or 0) + 1
    end
    for page = first_page, last_page do
        local t_item = GetTime()
        local item_id = item_keys[page + 1].itemID
        local records, complete = search(item_keys[page + 1])
        -- params.no_view: a read that is not a look at the whole item (the Sniper reading one version
        -- of a deal again before it is bought, review H-008) records no day price
        if complete and records and #records > 0 and not state.params.no_view then
            local key = history.record_view_of(records, state.views, true)
            if key then
                held[item_id] = held[item_id] or {}
                held[item_id][key] = true
            end
        elseif not complete then
            partial[item_id] = true
        end
        left[item_id] = left[item_id] - 1
        if left[item_id] == 0 and not partial[item_id] then
            for key in pairs(held[item_id] or empty) do
                history.write_view(state.views, key)
            end
        end
        if timing then
            timing.items = timing.items + 1
            local seconds = GetTime() - t_item
            if seconds > 1.5 then
                local key_info = C_AuctionHouse.GetItemKeyInfo(item_keys[page + 1])
                tinsert(timing.slow, {name = key_info and key_info.itemName or ('item ' .. item_keys[page + 1].itemID), seconds = seconds})
            end
        end
        do
            (state.params.on_page_loaded or pass)(
                page - first_page + 1,
                last_page - first_page + 1,
                max(0, #item_keys - 1),
                records and #records or 0
            )
        end
        check_aborted(scan_state)
        for _, record in ipairs(records or empty) do
            process_auction(record, page)
            check_aborted(scan_state)
        end
        do (state.params.on_page_scanned or pass)() end
        check_aborted(scan_state)
        if state.result and state.result.throttled then
            break
        end
    end
end

-- auxForever: fast mode. Each item of the list becomes one row with its lowest price and how many
-- are for sale, without opening it. Items in params.open (item key strings) are read in full
-- instead. Items the client has not loaded yet are asked for and added as they arrive.
function scan_item_list(results)
    local scan_state = state
    local open = state.params.open or empty
    local validator = get_query().validator
    local tooltip_text = get_query().tooltip_text
    local pending = {}
    local function read_full(item_key)
        local records, complete = search(item_key)
        record_view(records, complete, true)
        for _, record in ipairs(records or empty) do
            process_auction(record)
            check_aborted(scan_state)
        end
        -- 0.8.2 build 6 (Tyler: "This isnt returning items"): the table shows what was found at once;
        -- it was redrawn only every 100 items of the list, and a full read takes a request
        do (state.params.on_page_scanned or pass)() end
    end
    -- 0.9 build 4 (FB-064, RushJet1): random-suffix greens with Equip: stats ("of the Channeler",
    -- "of Healing", "of Shadow Protection") can come back from SetItemKey with 4+ lines (name, slot,
    -- required level) and no stat line. Only fall back to read_full when a suffixed item has no + or
    -- Equip: stat line (or shows <Random enchantment>) and has not already matched the validator.
    local function needs_suffix_tooltip(record)
        if (record.suffix_id or 0) == 0 and not has_ending(record) then
            return false
        end
        local lines = record.tooltip
        if not lines or #lines <= 1 then
            return true
        end
        local equip = ITEM_SPELL_TRIGGER_ONEQUIP or 'Equip:'
        local random_text = _G.ITEM_RANDOM_ENCHANT
        local has_stat = false
        for i = 2, #lines do
            local line = lines[i]
            if (random_text and strfind(line, random_text, 1, true)) or strfind(line, 'Random enchantment', 1, true) then
                return true
            end
            if strfind(line, '+', 1, true) or strfind(line, equip, 1, true) then
                has_stat = true
            end
        end
        return not has_stat
    end
    local function add(result)
        local record = info.browse_record(result)
        if not record then
            return false
        end
        -- 0.8.2 (FB-025) and 0.9 build 4 (FB-064): check tooltip text on the fast row first; only
        -- read individual auctions for suffixed gear whose fast tooltip is missing suffix stats.
        if tooltip_text and needs_suffix_tooltip(record) and not (validator and validator(record)) then
            read_full(result.itemKey)
            return true
        end
        record.validator = validator
        process_auction(record)
        return true
    end
    for i, result in ipairs(results) do
        if (result.totalQuantity or 0) > 0 then
            if open[item_key_string(result.itemKey)] then
                read_full(result.itemKey)
            elseif not add(result) then
                info.request_item(result.itemKey.itemID)
                tinsert(pending, result)
            end
            check_aborted(scan_state)
            if state.result and state.result.throttled then
                break
            end
        end
        if i % 100 == 0 then
            do (state.params.on_page_scanned or pass)() end
            aux.coro_wait()
            check_aborted(scan_state)
        end
    end
    local t0 = GetTime()
    while #pending > 0 and GetTime() - t0 < 5 do
        aux.coro_wait()
        check_aborted(scan_state)
        for i = #pending, 1, -1 do
            if add(pending[i]) then
                tremove(pending, i)
                check_aborted(scan_state)
            end
        end
    end
    for _ = 1, #pending do
        note_unread()
    end
    timing_add('items', #results)
    do (state.params.on_page_scanned or pass)() end
    check_aborted(scan_state)
end

-- auxForever: one item's auctions, for code running inside a scan (the sniper). They count as
-- price history like any search.
function M.read_item(item_key)
    local records, complete = search(item_key)
    for _, record in ipairs(records or empty) do
        history.process_auction(record)
    end
    record_view(records, complete, true)
    return records
end

function replicate()
    local scan_state = state
    local wait = listen({'REPLICATE_ITEM_LIST_UPDATE'})
    local t_request = GetTime()
    -- 0.8.2: what the Full scan's parts took, for its closing line (FB-027: measure before guessing)
    local result = {full = {}}
    state.result = result
    -- 0.9.2 (Marcus): /aux fullscan early tries before the 15 minutes are up, to see if Forever's
    -- server allows it. A try it does not answer leaves the time of the last real one as it was.
    local early, last_time = state.params.early, aux.account_data.replicate_time
    C_AuctionHouse.ReplicateItems()
    aux.account_data.replicate_time = time()
    -- the seconds waited so far, once a second, so a long wait does not look stuck
    local shown
    local answered = wait(REPLICATE_WAIT, function(elapsed)
        local second = floor(elapsed)
        if second ~= shown then
            shown = second
            do (state.params.on_wait or pass)(second) end
        end
    end)
    if early then
        local since = time() - (last_time or 0)
        aux.print(format('Early Full scan: the auction house %s, %d:%02d after the previous Full scan.',
            answered and format('answered in %d seconds', GetTime() - t_request) or 'did not answer',
            floor(since / 60), since % 60))
        if not answered then
            aux.account_data.replicate_time = last_time
        end
    end
    if not answered then
        result.full.failed = true
        aux.print(format('Full scan: the auction house did not answer within %d minutes, so nothing was recorded. It may be busy, or a Full scan ran recently (a Full scan by another addon counts too). The Full scan button lights up again 15 minutes after this try.', REPLICATE_WAIT / 60))
        return
    end
    result.full.server = GetTime() - t_request
    -- the list can arrive in several parts; wait until it stops growing
    local t_arriving = GetTime()
    local count, t0 = C_AuctionHouse.GetNumReplicateItems(), GetTime()
    while GetTime() - t0 < 2 do
        aux.coro_wait()
        if C_AuctionHouse.GetNumReplicateItems() ~= count then
            count, t0 = C_AuctionHouse.GetNumReplicateItems(), GetTime()
        end
    end
    result.full.arriving = GetTime() - t_arriving
    result.full.auctions = count
    local t_reading = GetTime()

    -- auxForever (0.5): each item's prices are gathered while the list is read and recorded once at
    -- the end (core/history.lua); the gathered numbers are dropped after that
    -- 0.8.2.1 (outside review 2026-11-10, R-07 to R-09, FB-027):
    -- - the read pauses by the clock (aux.coro_due), not every 100 auctions
    -- - without an on_auction callback no auction record is built: info.replicate_reader gives the
    --   price key, buyout and count, which is all the price history takes. on_progress(done, total)
    --   says how far it is, once per pause (the bar was redrawn for every auction).
    -- - listings the game has not loaded yet are asked about a share at a time, going round, not
    --   all of them every frame
    local collector = history.new_collector()
    local on_auction, on_progress = state.params.on_auction, state.params.on_progress or pass
    local read = info.replicate_reader()
    local pending, waiting, done = {}, {}, 0
    -- reads one listing; false while the game has not loaded it
    local function take(index, first)
        local item_id
        if on_auction then
            local record
            record, item_id = info.replicate_record(index)
            if record then
                process_auction(record, nil, count, collector)
                done = done + 1
                return true
            end
        else
            local key, buyout, units
            key, buyout, units, item_id = read(index)
            if key then
                if buyout > 0 then
                    history.process_price(key, buyout, units)
                    history.collect_price(collector, key, ceil(buyout / units), units)
                end
                done = done + 1
                return true
            end
            item_id = buyout -- read returns nil and the item ID
        end
        if first then
            pending[index] = item_id or true
            tinsert(waiting, index)
            if item_id then
                info.request_item(item_id)
            end
        end
        return false
    end
    for index = 0, count - 1 do
        take(index, true)
        check_aborted(scan_state)
        if aux.coro_due(index, 100) then
            on_progress(done, count)
            check_aborted(scan_state)
            aux.coro_wait()
        end
    end
    on_progress(done, count)
    check_aborted(scan_state)
    result.full.reading = GetTime() - t_reading
    -- items the client had not cached yet
    local t1 = GetTime()
    local at_index = 1
    while #waiting > 0 and GetTime() - t1 < 30 do
        aux.coro_wait()
        for i = 1, min(#waiting, 200) do
            if at_index > #waiting then
                at_index = 1
            end
            local index = waiting[at_index]
            if take(index) then
                pending[index] = nil
                waiting[at_index] = waiting[#waiting]
                waiting[#waiting] = nil
            else
                at_index = at_index + 1
            end
            check_aborted(scan_state)
            if aux.coro_due(i, 200) then
                break
            end
        end
        on_progress(done, count)
        check_aborted(scan_state)
    end
    result.full.items = GetTime() - t1
    result.full.recorded = done
    -- an item with auctions that never loaded was not seen completely: no market price for it
    for _, item_id in pairs(pending) do
        if item_id ~= true then
            collector.partial[item_id] = true
        end
    end
    local at = GetTime()
    history.finish_collector(collector, #view_handlers > 0 and function(key, flat)
        for _, f in ipairs(view_handlers) do
            f(at, key, flat)
        end
    end or nil)
    check_aborted(scan_state)
end

-- 0.9.1: /aux debug keys. Tries C_AuctionHouse.SearchForItemKeys with the items you are selling:
-- whether the game has it, how long one request takes, and what it says next to a full read of a
-- few of them (whether its lowest price counts your own auctions, and whether it can be a bid)
function M.measure_key_search()
    if state then
        aux.print('A search is running; try again when it is done.')
        return
    end
    if not C_AuctionHouse.SearchForItemKeys then
        aux.print('Key search: this game has no C_AuctionHouse.SearchForItemKeys.')
        return
    end
    local keys, seen, mine = {}, {}, {}
    for _, record in owner_auctions() do
        if record.sale_status ~= 1 and record.item_search_key then
            local k = item_key_string(record.item_search_key)
            if not seen[k] then
                seen[k] = true
                tinsert(keys, record.item_search_key)
            end
            local price = ceil(record.unit_buyout_price or 0)
            if price > 0 and (not mine[k] or price < mine[k]) then
                mine[k] = price
            end
        end
    end
    if #keys == 0 then
        aux.print('Key search: you have no auctions to try it with. Post something, open the Auctions tab, and try again.')
        return
    end
    local money = require 'aux.util.money'
    local function coins(amount)
        return amount and money.to_string(amount, true) or '-'
    end
    aux.coro_thread(function()
        state = {id = aux.coro_id(), params = {}, listener_ids = {}}
        local requests_before = requests_sent
        local t0 = GetTime()
        local results, whole = key_results(keys)
        local seconds, requests = GetTime() - t0, requests_sent - requests_before
        if not results then
            state = nil
            aux.print(format('Key search: no answer for %d items (%s, %d %s).', #keys, format_seconds(seconds), requests, requests == 1 and 'request' or 'requests'))
            return
        end
        aux.print(format('Key search: %d items asked, %d answered%s in %s (%d %s).', #keys, #results,
            whole and '' or ' (list incomplete)', format_seconds(seconds), requests, requests == 1 and 'request' or 'requests'))
        local by_key = {}
        for _, result in ipairs(results) do
            by_key[item_key_string(result.itemKey)] = result
        end
        -- up to 4 compared with a full read: cheapest of all, cheapest of other sellers
        for i = 1, min(4, #keys) do
            local key = keys[i]
            local k = item_key_string(key)
            local result = by_key[k]
            local key_info = C_AuctionHouse.GetItemKeyInfo(key)
            local name = key_info and key_info.itemName or ('item ' .. key.itemID)
            local records = search(key) or {}
            local any, other, bid_only
            for _, record in ipairs(records) do
                local price = ceil(record.unit_buyout_price or 0)
                if price > 0 then
                    any = min(any or price, price)
                    if not record.own then
                        other = min(other or price, price)
                    end
                elseif (record.unit_bid_price or 0) > 0 then
                    bid_only = min(bid_only or record.unit_bid_price, record.unit_bid_price)
                end
            end
            aux.print(format('  %s (%s): key search lowest %s, %s for sale%s; full read lowest %s, other sellers %s%s; yours %s',
                name, key_info and key_info.isCommodity and 'trade good' or 'item',
                coins(result and result.minPrice), result and result.totalQuantity or '-',
                result and result.containsOwnerItem and ', has yours' or '',
                coins(any), coins(other), bid_only and (', bid only ' .. coins(ceil(bid_only))) or '', coins(mine[k])))
        end
        state = nil
    end)
end

-- auxForever: /aux debug list. Times the item list of the whole auction house without opening any
-- item, which is what fast mode and the sniper would do: how long it takes and how big it is.
function M.measure_item_list()
    if state then
        aux.print('A search is running; try again when it is done.')
        return
    end
    aux.coro_thread(function()
        -- a scan state of its own, so no search starts meanwhile and Close stops it like a search
        state = {id = aux.coro_id(), params = {}, listener_ids = {}}
        local requests_before = requests_sent
        local t0 = GetTime()
        -- no pcall here: WoW's Lua 5.1 cannot pause (yield) inside one, and the request must wait
        local item_keys = browse({})
        local requests = requests_sent - requests_before
        state = nil
        if not item_keys then
            aux.print('Item list: the auction house did not answer.')
            return
        end
        aux.print(format('Item list of the whole auction house: %d items in %s (%d %s)', #item_keys, format_seconds(GetTime() - t0), requests, requests == 1 and 'request' or 'requests'))
    end)
end

function scan()
    local scan_state = state
    state.query_index = 1
	while get_query() do
		do (state.params.on_start_query or pass)(state.query_index) end
        check_aborted(scan_state)
        if state.params.get_all then
            replicate()
        elseif get_query().search_keys then
            -- 0.9.1: the item list of these item keys, handed to the query's own on_results (nil when
            -- it could not be had); a later query of the same scan can still take what it adds
            get_query().on_results(key_results(get_query().search_keys))
        elseif get_query().watch_keys and state.params.on_item_list then
            -- 0.9.2: the Sniper's watch list, an item list of these item keys handed on like a browse
            -- (on_list_page, on_item_list), so a round can read a few thousand keys instead of the
            -- whole auction house
            local results, whole = key_results(get_query().watch_keys)
            note_list(results, whole)
            if results then
                state.params.on_item_list(results, get_query(), whole)
            end
        elseif get_query().item_keys then
            scan_item_keys(get_query().item_keys)
        elseif state.params.fast or state.params.on_item_list then
            local t_browse = GetTime()
            local results, whole = browse_results(get_query().blizzard_query or empty)
            timing_add('browse', GetTime() - t_browse)
            if timing then
                timing.answer = max(0, timing.answer - (GetTime() - t_browse))
            end
            note_list(results, whole)
            if not results then
                -- said by note_list
            elseif state.params.on_item_list then
                state.params.on_item_list(results, get_query(), whole)
            else
                scan_item_list(results)
            end
        else
            local t_browse = GetTime()
            local results, whole = browse_results(get_query().blizzard_query or empty)
            timing_add('browse', GetTime() - t_browse)
            -- the item list's own request time is counted as item list, not as server answers
            if timing and results then
                timing.answer = max(0, timing.answer - (GetTime() - t_browse))
            end
            note_list(results, whole)
            if results then
                -- 0.8: params.skip_key leaves out items the caller needs only the lowest price of,
                -- which the item list already gives (the Post tab's other gear endings: one search
                -- each made a Merc Sword take about 25 requests, Tyler, build 7)
                local item_keys = {}
                for _, result in ipairs(results) do
                    if not (state.params.skip_key and state.params.skip_key(result)) then
                        tinsert(item_keys, result.itemKey)
                    end
                end
                scan_item_keys(item_keys)
            end
        end
        check_aborted(scan_state)
        if state.result and state.result.throttled then
            break
        end
        state.query_index = state.query_index + 1
    end
	complete()
end
