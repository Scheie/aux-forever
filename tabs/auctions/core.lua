select(2, ...) 'aux.tabs.auctions'

local aux = require 'aux'
local scan = require 'aux.core.scan'
local scan_util = require 'aux.util.scan'
local info = require 'aux.util.info'

local tab = aux.tab 'Auctions'

-- Forever: the list comes from C_AuctionHouse.QueryOwnedAuctions and auctions are cancelled by ID.

function aux.event.AUX_LOADED()
    aux.event_listener('OWNED_AUCTIONS_UPDATED', function()
        refresh = true
        list_ready = true
    end)
    -- 0.7.1 (FB-016): a cancel counts once the auction house confirms it
    aux.event_listener('AUCTION_CANCELED', function(auction_id)
        if auction_id and cancelling[auction_id] then
            cancelling[auction_id] = nil
            cancelled[auction_id] = true
        end
        if aux.frame:IsShown() then
            aux.query_owned_auctions()
        end
    end)
    for _, event in ipairs{'AUCTION_HOUSE_AUCTION_CREATED', 'AUCTION_HOUSE_AUCTIONS_EXPIRED'} do
        aux.event_listener(event, function()
            if aux.frame:IsShown() then
                aux.query_owned_auctions()
            end
        end)
    end
end

function tab.OPEN()
    frame:Show()
    aux.query_owned_auctions()
    refresh = true
    -- prices are checked once the list is in, unless a check is recent
    auto_check = true
    -- 0.9.2 (Marcus): "in" means the auction house has answered this tab's request and every
    -- auction's item has loaded. The check used to start on the first frame, from the list the
    -- game still had (or the part of it whose items had loaded), so it missed auctions that only
    -- Check prices later found.
    list_ready = false
    opened_at = GetTime()
end

function tab.CLOSE()
    listing:SetSelectedRecord()
    frame:Hide()
end

-- how many of your auctions are not in the list yet (their item has not loaded)
function M.scan_auctions()
    local auctions, present = {}, {}
    for _, auction in scan.owner_auctions() do
        tinsert(auctions, auction)
        present[auction.auction_id or 0] = true
    end
    for id in pairs(cancelled) do
        if not present[id] then
            cancelled[id] = nil
        end
    end
    -- an auction that left your list while its cancel was waiting is gone: nothing more to say
    for id in pairs(cancelling) do
        if not present[id] then
            cancelling[id] = nil
        end
    end
    listing:SetDatabase(auctions)
    return max(0, C_AuctionHouse.GetNumOwnedAuctions() - #auctions)
end

-- auxForever (0.4): undercut check. Each item you sell is read once (about half a second per
-- item, only when the tab opens or Check prices is pressed, never in the background). For each
-- item it keeps the cheapest price of other sellers and how many other sellers list it at each
-- price. Another seller at your price ("tied") is shown, but only a lower price counts as undercut
-- (aux matches the lowest price by default; who sells first at one price is E6, Unknown).
CHECK_AGAIN = 120 -- seconds before opening the tab checks again by itself
LIST_WAIT = 5 -- seconds the check waits for the list to come in before it checks what is there

checks = {} -- item key text -> {lowest = cheapest other seller per item, at_price = {[price] = other sellers}}
-- 0.9.2 build 9 (Marcus): at one price the newest listing sells first, and the auction house does
-- not say which is newest. So aux counts what others list at your price: what was there when your
-- auction was first checked came before it (yours is newest, yellow, not cancelled), and more since
-- then means someone listed after you (undercut, red). Others' units for trade goods, auctions for
-- the rest. A sale and a new listing between two checks look like no change.
others_now = {} -- auction ID -> others at its price at the last check
-- 0.9.2 (Marcus): what others had at the price when the Post tab posted it (tabs/post/core.lua,
-- note_posted_price), so an auction first checked after someone matched it is undercut: 1 other at
-- your price when posted and 2 at the first check is one listed after yours. Several posts of one
-- item at one price: the newest counts, since an auction not seen before is the latest post (the
-- fewest made a cancel and post again at a price others had joined since read as undercut).
POSTED_KEEP = 48 * 60 * 60 -- the longest an auction lasts
function posted_others(key, price)
    local newest
    for _, posted in ipairs(aux.character_data.auction_posted or empty) do
        if posted.key == key and posted.price == price and time() - posted.at <= POSTED_KEEP
                and (not newest or posted.at >= newest.at) then
            newest = posted
        end
    end
    return newest and newest.others
end
local function match_base()
    aux.character_data.auction_match = aux.character_data.auction_match or {}
    return aux.character_data.auction_match -- auction ID -> fewest others at its price seen since it was posted
end

local function is_commodity(item_key)
    local key_info = item_key and C_AuctionHouse.GetItemKeyInfo(item_key)
    return type(key_info) == 'table' and key_info.isCommodity or false
end
checking = nil -- {done, total} while a check runs
checked_at = nil
cancelled = {} -- auction IDs the auction house confirmed cancelled, until the list no longer has them
-- auxForever (0.7.1, FB-016): a cancel sent but not yet confirmed. aux used to say "Cancelled"
-- as soon as it was sent; a cancel the server refused or never answered still read cancelled.
cancelling = {} -- auction ID -> GetTime() when the cancel was sent
CANCEL_TIMEOUT = 10 -- seconds without an answer before the row goes back to its status

local function key_text(item_key)
    return scan.item_key_string(item_key)
end

-- the price key an auction is checked under (info.price_key): gear with an ending by its name
local function check_key(record)
    return record.price_key or (record.item_search_key and key_text(record.item_search_key)) or record.item_id .. ':0'
end

-- auxForever (0.8, gear versions): gear with a random ending is checked against every listing of
-- its name, as Blizzard's Sell window does: the auction house keeps one name under several versions
-- with the same stats (Ritual Belt of Arcane Protection under four, seen 2026-10-17), and a check of
-- the exact version alone said "Only one listed" with others of the name for sale. Such gear is read
-- with a name search of the item (every version), anything else by its item key as before.
-- 0.9.2 (Marcus): only, an auction: just its item is checked (middle-click on its row)
function M.check_prices(only)
    -- 0.9.2: a click while a check runs is ignored (the button is off then). It used to start the
    -- check over, and stopping the old one cleared the new one's progress, so the line went back
    -- to "Prices checked ..." while it ran: the button looked dead.
    if checking then
        return
    end
    local keys, item_ids, queries, wanted, seen, highest, lowest = {}, {}, {}, {}, {}, {}, {}
    local mine = {} -- key -> {[price] = your units (trade goods) or auctions there}
    local only_key = only and only.item_search_key and check_key(only)
    for _, record in ipairs(listing.records or empty) do
        if record.sale_status ~= 1 and record.item_search_key and (not only or check_key(record) == only_key) then
            local key = check_key(record)
            local price = ceil(record.unit_buyout_price or 0)
            mine[key] = mine[key] or {}
            mine[key][price] = (mine[key][price] or 0) + (is_commodity(record.item_search_key) and (record.count or 1) or 1)
            highest[key] = max(highest[key] or 0, price)
            if price > 0 and (not lowest[key] or price < lowest[key]) then
                lowest[key] = price
            end
            if not wanted[key] then
                wanted[key] = true
                if key ~= record.item_id .. ':0' then
                    if not item_ids[record.item_id] then
                        item_ids[record.item_id] = true
                        local query = scan_util.item_query(record.item_id)
                        if query then tinsert(queries, query) end
                    end
                else
                    local k = key_text(record.item_search_key)
                    if not seen[k] then
                        seen[k] = true
                        tinsert(keys, record.item_search_key)
                    end
                end
            end
        end
    end
    if #queries == 0 and #keys == 0 then
        aux.print('Check prices: none of your auctions is for sale, so there is nothing to check.')
        return
    end
    local found = {}
    local by_name = #queries -- name searches (gear with an ending)
    -- 0.9.1: trade goods are first asked for all together, in one request (SearchForItemKeys): its
    -- lowest price per item is enough when it is below every one of yours, since then another seller
    -- undercut you by exactly that much (trade goods have no bids). Only the rest (lowest or tied,
    -- which needs who sells at your price, and items, whose lowest can be a bid) are read one by one.
    if #keys > 0 then
        if C_AuctionHouse.SearchForItemKeys then
            local remaining = {}
            tinsert(queries, 1, {item_keys = remaining})
            tinsert(queries, 1, {search_keys = keys, on_results = function(results)
                local by_key = {}
                for _, result in ipairs(results or empty) do
                    by_key[key_text(result.itemKey)] = result
                end
                -- why each item was or was not settled by this request (/aux debug prints it)
                local why = {}
                local function note(reason) why[reason] = (why[reason] or 0) + 1 end
                for _, item_key in ipairs(keys) do
                    local key = item_key.itemID .. ':0'
                    local result = by_key[key_text(item_key)]
                    local key_info = C_AuctionHouse.GetItemKeyInfo(item_key)
                    local unit = result and result.minPrice or 0
                    if key_info and key_info.isCommodity and unit > 0 and lowest[key] and unit < lowest[key] then
                        found[key] = {lowest = unit, at_price = {}}
                        note('undercut, settled')
                    else
                        tinsert(remaining, item_key)
                        if not results then note('no answer')
                        elseif not result then note('not in the answer')
                        elseif not key_info then note('item not loaded')
                        elseif not key_info.isCommodity then note('not a trade good')
                        elseif unit <= 0 then note('no lowest price')
                        else note('yours is lowest or tied') end
                    end
                end
                if aux.account_data.debug_timing then
                    local parts = {}
                    for reason, n in pairs(why) do tinsert(parts, n .. ' ' .. reason) end
                    sort(parts)
                    aux.print(format('Price check: one request for %d items (%s); %d answered%s. %s',
                        #keys, C_AuctionHouse.SearchForItemKeys and 'SearchForItemKeys' or '?',
                        results and #results or 0, results and '' or ' (no answer)', table.concat(parts, ', ')))
                end
                if checking and checking.total then
                    checking.total = checking.done + #remaining
                end
            end})
        else
            if aux.account_data.debug_timing then
                aux.print('Price check: this game has no C_AuctionHouse.SearchForItemKeys, so every item is read one by one.')
            end
            tinsert(queries, 1, {item_keys = keys})
        end
    end
    -- 0.8 (review H-002, finding 5): a name search reads every version of the item, so how many items
    -- are left is not known in advance; then only the count read so far is shown
    local progress = {done = 0, total = by_name == 0 and #keys or nil}
    scan.start{
        type = 'list',
        quiet = true,
        queries = queries,
        -- set once the scan it replaces (if any) has stopped, so that one's on_abort cannot clear it
        on_scan_start = function()
            checking = progress
        end,
        -- 0.9.1: a name search reads only the versions of your own endings ("Ritual Belt of the
        -- Owl" is not read for a Ritual Belt of the Bear); one whose name has not loaded is read
        skip_key = function(result)
            local key = info.item_key_price_key(result.itemKey)
            return key ~= nil and not wanted[key]
        end,
        -- 0.9.1: an item's pages stop once past your highest price for it: only cheaper listings
        -- (undercut) and listings at your price (tied) are counted, and the rows come cheapest first
        enough = function(item_key, unit_price)
            local key = info.item_key_price_key(item_key)
            local cap = key and highest[key]
            return cap ~= nil and cap > 0 and ceil(unit_price) > cap
        end,
        on_page_loaded = function()
            if checking then checking.done = checking.done + 1 end
        end,
        on_auction = function(record)
            local k = check_key(record)
            if not wanted[k] then return end
            local price = ceil(record.unit_buyout_price)
            if price <= 0 then return end
            local entry = found[k] or {at_price = {}}
            found[k] = entry
            -- 0.9.2 build 9: everything at the price, yours included (yours is taken off after)
            entry.units = entry.units or {}
            local units = record.commodity and (record.own and record.count or record.count + (record.own_count or 0)) or (record.auction_count or 1)
            entry.units[price] = (entry.units[price] or 0) + units
            -- trade goods: the search says which units are others', so your list (which can lag a
            -- cancel or a post by a moment) is not needed for them
            if record.commodity then
                entry.others = entry.others or {}
                entry.others[price] = (entry.others[price] or 0) + (record.own and 0 or record.count)
            end
            if record.own then return end
            if not entry.lowest or price < entry.lowest then
                entry.lowest = price
            end
            local mine = record.contains_own or (record.own_count or 0) > 0
            entry.at_price[price] = (entry.at_price[price] or 0) + max(1, (record.seller_count or 1) - (mine and 1 or 0))
        end,
        on_complete = function(result)
            if aux.account_data.debug_timing then
                aux.print(format('Price check done: %d reads one by one (each version of gear included), %d name searches for gear with an ending.', checking and checking.done or 0, by_name))
            end
            -- 0.8.2.1 (outside review, R-02): when part of the answer is missing (the item list did
            -- not fully arrive, or an item could not be read), an item nothing was found for is not
            -- "Lowest" or "Only one listed": it keeps what the last check said, or "Not checked",
            -- and the next time the tab opens it is checked again
            local whole = scan.saw_everything(result)
            for key in pairs(wanted) do
                if whole then
                    checks[key] = found[key] or {at_price = {}}
                else
                    checks[key] = found[key] or checks[key]
                end
            end
            checking = nil
            if whole and not only then
                checked_at = time()
            end
            -- 0.9.2 build 9: others at each auction's price, against the fewest seen since it was posted
            local base, present = match_base(), {}
            -- yours at each price, counted again now: a post or cancel made just before the check
            -- may have reached your list only while it ran (a new auction left out made it look
            -- like another seller's, and undercut)
            aux.wipe(mine)
            for _, record in ipairs(listing.records or empty) do
                local id = record.auction_id or 0
                if record.sale_status ~= 1 and record.item_search_key and not cancelled[id] and not cancelling[id] then
                    local key = check_key(record)
                    local price = ceil(record.unit_buyout_price or 0)
                    mine[key] = mine[key] or {}
                    mine[key][price] = (mine[key][price] or 0) + (is_commodity(record.item_search_key) and (record.count or 1) or 1)
                end
            end
            for _, record in ipairs(listing.records or empty) do
                local id = record.auction_id
                if id then present[id] = true end
                local key = record.item_search_key and check_key(record)
                local entry = key and wanted[key] and found[key]
                if id and entry and record.sale_status ~= 1 then
                    local price = ceil(record.unit_buyout_price or 0)
                    local others = entry.others and (entry.others[price] or 0)
                        or max(0, ((entry.units or empty)[price] or 0) - ((mine[key] or empty)[price] or 0))
                    others_now[id] = others
                    base[id] = min(others, base[id] or posted_others(key, price) or others)
                end
            end
            if whole then
                for id in pairs(base) do
                    if not present[id] then base[id] = nil end
                end
            end
            listing:UpdateRows()
        end,
        on_abort = function()
            checking = nil
        end,
    }
end

-- 'sold', 'cancelled', 'cancelling', 'bid', 'no buyout', 'unchecked', 'undercut' (and by how much),
-- or 'lowest'; the cheapest other price as the third value. 0.9.2 (Marcus): another seller at your
-- price listed after yours counts as undercut by 0 (how many others as the fourth value): the newest
-- listing at a price sells first, so yours waits behind theirs. Others at your price that were there
-- before it: 'newest' (build 9, see others_now).
function M.auction_status(record)
    if record.sale_status == 1 then
        return 'sold'
    elseif cancelled[record.auction_id or 0] then
        return 'cancelled'
    elseif cancelling[record.auction_id or 0] then
        return 'cancelling'
    elseif record.high_bidder then
        return 'bid'
    elseif (record.buyout_price or 0) <= 0 then
        return 'no buyout'
    end
    local check = record.item_search_key and checks[check_key(record)]
    if not check then
        return 'unchecked'
    end
    local price = ceil(record.unit_buyout_price)
    if check.lowest and check.lowest < price then
        return 'undercut', price - check.lowest, check.lowest
    elseif check.at_price[price] then
        local now, base = others_now[record.auction_id or 0], match_base()[record.auction_id or 0]
        if now and base and now > base then
            return 'undercut', 0, check.lowest, check.at_price[price]
        end
        return 'newest', nil, check.lowest, check.at_price[price]
    end
    return 'lowest', nil, check.lowest
end

-- the auctions in the order the table shows them
local function shown_records()
    local records = {}
    for _, info in ipairs(listing.rowInfo or empty) do
        for _, child in ipairs(info.children or empty) do
            tinsert(records, child.record)
        end
    end
    return records
end

function M.next_undercut()
    for _, record in ipairs(shown_records()) do
        if auction_status(record) == 'undercut' then
            return record
        end
    end
end

-- 0.9.2 (Marcus): with the gold of the auctions still for sale (listed) and of those sold, each at
-- its buyout, or its bid when it has none
function M.status_counts()
    local counts = {total = 0, listed_gold = 0, sold_gold = 0}
    for _, record in ipairs(listing.records or empty) do
        local status = auction_status(record)
        counts[status] = (counts[status] or 0) + 1
        counts.total = counts.total + 1
        local price = (record.buyout_price or 0) > 0 and record.buyout_price or max(record.high_bid or 0, record.bid_price or 0)
        if status == 'sold' then
            counts.sold_gold = counts.sold_gold + price
        elseif status ~= 'cancelled' and status ~= 'cancelling' then
            counts.listed_gold = counts.listed_gold + price
        end
    end
    return counts
end

do
    local locked = {}

    -- returns true when the cancel was sent
    function M.cancel_auction(record)
        record = record or (listing:GetSelection() or empty).record
        if not record or not record.auction_id or cancelling[record.auction_id] or GetTime() - (locked[record.auction_id] or 0) <= .5 or not C_AuctionHouse.CanCancelAuction(record.auction_id) then
            return
        end
        local cost = C_AuctionHouse.GetCancelCost(record.auction_id) or 0
        if cost > GetMoney() then
            UIErrorsFrame:AddExternalErrorMessage(ERR_NOT_ENOUGH_MONEY)
            return
        end
        local now = GetTime()
        locked[record.auction_id] = now
        cancelling[record.auction_id] = now
        C_AuctionHouse.CancelAuction(record.auction_id)
        listing:UpdateRows()
        return true
    end
end

-- a cancel with no answer in time: the row shows its real status again, and the player is told
function M.check_cancels()
    for id, sent in pairs(cancelling) do
        if GetTime() - sent >= CANCEL_TIMEOUT then
            cancelling[id] = nil
            local name = 'an auction'
            for _, record in ipairs(listing.records or empty) do
                if record.auction_id == id then
                    name = record.link or record.name
                    break
                end
            end
            aux.print('The auction house did not confirm cancelling ' .. name .. '. If it is still in your list, it is still for sale; select it and press Cancel again.')
            listing:UpdateRows()
            aux.query_owned_auctions()
        end
    end
end

-- Cancel undercut: one auction per click (the game needs a click for each cancel)
function M.cancel_next_undercut()
    local record = next_undercut()
    if record and cancel_auction(record) then
        listing:SetSelectedRecord(record)
    end
end

-- auxForever: the list follows the game's events; a slow refresh keeps time left current. aux used
-- to run a thread every frame all game long to rebuild it every second.
REFRESH_SECONDS = 10

function on_update()
    if refresh or GetTime() >= (next_refresh or 0) then
        refresh = false
        next_refresh = GetTime() + REFRESH_SECONDS
        local missing = scan_auctions()
        if missing > 0 then
            -- items still loading: read the list again soon
            next_refresh = GetTime() + .5
        end
        local ready = list_ready and missing == 0 or GetTime() - (opened_at or 0) >= LIST_WAIT
        -- 0.8.2 (FB-037): the check waits while a Full scan runs (it would stop it)
        if auto_check and ready and not scan.is_full_scan() then
            auto_check = false
            -- like the Sniper, the tab in front gets the requests: a search left running elsewhere
            -- stops. A recent check is reused unless an auction (newly posted) was never checked.
            if not checked_at or time() - checked_at >= CHECK_AGAIN or (status_counts().unchecked or 0) > 0 then
                check_prices()
            end
        end
    end

    -- the buttons and status lines, a few times a second
    if GetTime() >= (next_controls or 0) then
        next_controls = GetTime() + .2
        if next(cancelling) then
            check_cancels()
        end
        update_controls()
    end
end
