select(2, ...) 'aux.tabs.sniper'

local aux = require 'aux'
local info = require 'aux.util.info'
local money = require 'aux.util.money'
local scan = require 'aux.core.scan'
local history = require 'aux.core.history'
local buy_bar = require 'aux.gui.buy_bar'
local filter_util = require 'aux.util.filter'

local tab = aux.tab 'Sniper'

-- auxForever: the Sniper. It reads the item list of the whole auction house again and again (one
-- round took 8.5 seconds for 7718 items on Forever, Tyler's /aux debug list, 2026-10-04) and lists
-- the items whose lowest price is a deal. The list only knows each item's lowest price, which may
-- be a bid, so an item that looks like a deal is opened (one request) to check its real auctions.
-- Only checked auctions are listed, and they are what the buy bar buys.
-- It runs only while its tab is open: the Sniper, searches and posting share the game's request
-- limit. Closing the tab holds it; closing the auction house stops it.

AUCTION_CUT = aux.AUCTION_CUT -- the auction house cut, one number for every tab (aux-addon.lua)
MIN_DAYS = 3 -- days of price history needed before a price can be a deal against the usual price
-- seconds between rounds. 2.5 from 0.4.1 (Tyler's compromise between speed and memory garbage), 1
-- since 0.8.2.2 (FB-055, Tyler): a round is mostly waiting on the auction house (20 to 50 ms of aux's
-- own work for 8,000 items, measured in the test harness), and new deals were seen too late
ROUND_PAUSE = 1
MAX_DEALS = 100
-- 0.9.2 build 7 (Marcus): every auction of an item that is a deal gets its own row (/aux sniper
-- copies), the cheapest one and at most this many more. Trade goods stay one row: the buy bar
-- already buys every unit that is a deal.
MAX_COPIES = 20
ALERT_GAP = 10 -- seconds: at most one sound per this long, however many deals turn up
-- 0.8.2 (FB-028): a deal read this many seconds ago or less goes straight to the buy bar when
-- clicked, without reading its auctions again (one request less between the sound and the purchase;
-- a player reported over 30 seconds). Buying still never spends more than shown: a trade good's
-- price is confirmed only at or below it, and an item's auction has a fixed buyout.
FRESH_SECONDS = 15

running = false -- Start was pressed
active = false -- a round is under way
round = 0
last_count, last_seconds = nil, nil
deals = {} -- one record per item: the cheapest checked auction, with deal_* fields

local known = {} -- item key text -> the lowest price already judged
-- 0.9.2 (bid deals): item key text -> GetTime() when an item whose bid would be a deal, but with
-- too much time left, is opened again (its list price may never change while its time runs down)
local bid_recheck = {}
BID_MAX_DURATION = 2 -- time left bands a bid deal may have: 1 Short (under 30m), 2 Medium (30m-2h)
BID_RECHECK = 15 * 60
-- 0.8.2 (FB-036): item key text -> {market, at}: today's market as last read (market_now), so the
-- next rounds do not open an item again and again while its price only moves along a flat market
local markets = {}
MARKET_MEMORY = 15 * 60 -- seconds a read market is trusted for that
local seen_items = {} -- during a round: item key text -> lowest price on the list
-- 0.8.2 build 2 (FB-036, Swiftwren's Invoker's Cord): during a round, item ID -> the list's entry for
-- a gear version (an item key with a suffix number), or a list of them when one ID has several.
-- Versions of one name have the same stats (docs/forever-auction-house.md), so when one is opened as
-- a possible deal, the others are read too and count toward today's market. One table every round.
local versions = {}
-- 0.8.2 build 3 (review H-008, finding 2): price key -> today's market from the last Full scan, the
-- same rule as market_now with the cheapest price left out (rest_market), so the round's check on the
-- item list need not open an item whose price is the normal one. It replaced price history's latest
-- price, which counts the cheapest listing as the market for items with 40 units or fewer (a snipe
-- already up during the Full scan was hidden all day) and was rewritten by the Sniper's own reads.
local scan_markets = {}
local scan_markets_at -- GetTime() of the Full scan they come from
SCAN_MARKET_TRUST = 2 * 60 * 60 -- seconds a Full scan's markets are trusted for that
local next_round_at
local judged_day -- the day (history.today) the items in known were judged on
local last_alert -- GetTime() of the last sound
local checked -- the selected deal, as the buy bar shows it
local show_deal -- the buy bar for a deal (below, with the buying)

-- 0.8.2 build 7 (H-009 and H-010, Tyler: "I find it very jarring that we stop the entire search when
-- someone highlights something"): only a live gear deal holds the rounds while it is selected. Its
-- purchase is taken from the item's latest search (Tyler, 0.4.1: Buy did nothing after the rounds
-- had searched other items), so no other search may run between its read and the click. Trade
-- goods are bought by item ID and the buy bar asks the server for a price first (rounds searched
-- other items while they were bought in 0.4.1, and that worked), and a gone deal cannot be bought:
-- with those selected the rounds go on.
local function holding()
    return checked and not checked.commodity and not checked.deal_gone and not checked.deal_checking
end

-- the item key text of the selected deal while it can still be bought: the rounds do not open it
-- again, which would put a new record in its place and drop the player's selection (H-010, finding 1)
local function selected_live_key()
    return checked and not checked.deal_gone and not checked.deal_checking and checked.deal_key
end
checking = nil -- during a round: {done, total} possible deals being opened
deals_changed = false -- the table is redrawn soon (throttled) while a round finds deals

-- The deal rule. unit_price: lowest price per item; usual: the usual price (nil without history);
-- vendor: what a vendor pays for one; days: days of price history; percent, min_profit: the
-- player's settings. Returns why it is a deal ('vendor' or 'usual'), the profit per item and the
-- percent of the usual price; nil when it is not a deal.
-- Below vendor price is a deal without any history (a sure profit). Otherwise the price must be at
-- most percent of the usual price and the usual price must rest on MIN_DAYS days of history, so a
-- thin price history does not fake deals. Either way the profit per item (after the auction house
-- cut when reselling) must be at least min_profit, which hides trivial finds.
-- The usual price used here is never below the vendor price.
-- 0.8.2 (FB-036, reported by Swiftwren): market is today's market for the item, from its listings
-- just read (market_now; nil when they say nothing). The usual price is a slow average of past days,
-- and after Forever launched prices fell faster than it follows: a material listed by hundreds at
-- one price showed as "4% of usual", and a "deal" bought there could only be relisted at a loss.
-- When today's market is lower, the deal is judged against it instead, and the reason is 'market'.
function M.judge(unit_price, usual, vendor, days, percent, min_profit, market)
    vendor = vendor or 0
    if not unit_price or unit_price <= 0 then
        return
    end
    local reference = usual and usual > 0 and max(usual, vendor) or nil
    if vendor > 0 and unit_price < vendor then
        if vendor - unit_price >= min_profit then
            return 'vendor', vendor - unit_price, reference and aux.round(100 * unit_price / reference) or nil
        end
        return
    end
    if not reference or (days or 0) < MIN_DAYS then
        return
    end
    local reason = 'usual'
    if market and market > 0 and max(market, vendor) < reference then
        reference, reason = max(market, vendor), 'market'
    end
    local profit = floor(reference * (1 - AUCTION_CUT)) - unit_price
    local pct = 100 * unit_price / reference
    if pct <= percent and profit >= min_profit then
        return reason, profit, aux.round(pct)
    end
end

-- 0.9.1: why judge said no, in judge's own order, for /aux debug sniper. Returns the reason and the
-- percent of the price judged against (nil when there was none).
function M.why_not(unit_price, usual, vendor, days, percent, min_profit, market)
    vendor = vendor or 0
    if not unit_price or unit_price <= 0 then
        return 'no price'
    end
    local reference = usual and usual > 0 and max(usual, vendor) or nil
    if vendor > 0 and unit_price < vendor then
        return 'below vendor, profit too small', reference and aux.round(100 * unit_price / reference) or nil
    end
    if not reference then
        return 'no usual price'
    end
    local pct = aux.round(100 * unit_price / reference)
    if (days or 0) < MIN_DAYS then
        return 'fewer than ' .. MIN_DAYS .. ' days of history', pct
    end
    if market and judge(unit_price, usual, vendor, days, percent, min_profit) then
        return 'today\'s market is lower', pct
    end
    if 100 * unit_price / reference > percent then
        return 'price above your percent', pct
    end
    return 'profit too small', pct
end

-- /aux debug sniper: what the Sniper did with every item since Start (or a settings change)
local stats
local function reset_stats()
    stats = {since = time(), rounds = 0, watch_rounds = 0, items = 0, reasons = {}, candidates = 0, opened = {}, misses = {}}
    stats.time = new_split() -- every finished round's split, added up
    last_split = nil
end

-- 0.9.2: where a round's time goes, for /aux debug sniper. The item list (its requests: one per
-- page, resends included) and the possible deals opened (one request each, more for gear versions)
-- are counted apart, so it shows which of the two makes a round slow.
function M.new_split()
    return {list_seconds = 0, list_requests = 0, opened = 0, open_seconds = 0, open_requests = 0}
end
round_split = new_split() -- the round under way
last_split = nil -- the last finished round
reset_stats()

local function tally(t, reason)
    t[reason] = (t[reason] or 0) + 1
end

-- the closest misses (lowest percent) with enough history to count, at most 8
local function note_miss(key, reason, pct, unit_price, where)
    if not pct or reason == 'no usual price' then
        return
    end
    local misses = stats.misses
    if #misses >= 8 and pct >= misses[#misses].pct then
        return
    end
    for i = #misses, 1, -1 do
        if misses[i].key == key then
            tremove(misses, i)
        end
    end
    tinsert(misses, {key = key, reason = reason, pct = pct, price = unit_price, where = where})
    sort(misses, function(a, b) return a.pct < b.pct end)
    while #misses > 8 do
        tremove(misses)
    end
end

function M.debug_report()
    local lines = {}
    local function add(text) tinsert(lines, text) end
    -- the saved variables (the global aux), not this module's aux
    local faction_key = format('%s|%s', aux.realm_name(), UnitFactionGroup 'player')
    local history_lines, complete_lines = 0, 0
    for _, line in pairs(aux.faction_data.history) do
        history_lines = history_lines + 1
        local today_units = strmatch(line, '^%d+#%d*#%d*#(%d+)') and 1 or 0
        local _, past = gsub(strmatch(line, '^[^#]*#[^#]*#[^#]*#[^#]*#(.*)$') or '', '%d+@%d+@%d+', '')
        if today_units + past >= MIN_DAYS then
            complete_lines = complete_lines + 1
        end
    end
    add(format('Sniper since %s: %d rounds, %d items judged. Realm "%s", faction table %s; %d items in price history, %d with %d+ days.',
        date('%H:%M', stats.since), stats.rounds, stats.items, aux.realm_name(),
        _G.aux.faction[faction_key] == aux.faction_data and 'matches' or 'DOES NOT match',
        history_lines, complete_lines, MIN_DAYS))
    local percent, min_profit = aux.account_data.sniper_percent, aux.account_data.sniper_profit
    add(format('Settings: at most %d%%, profit at least %s. Most days of history seen: %d (needs %d).',
        percent, money.to_string(min_profit, true), history_days, MIN_DAYS))
    -- 0.9.2: where the rounds' time goes
    local function split_line(label, split, rounds)
        rounds = max(1, rounds)
        local other = max(0, (split.seconds or 0) - split.list_seconds - split.open_seconds)
        return format('%s %.1fs: item list %.1fs (%.1f requests), opened %.1f possible deals %.1fs (%.1f requests), other %.1fs',
            label, (split.seconds or 0) / rounds, split.list_seconds / rounds, split.list_requests / rounds,
            split.opened / rounds, split.open_seconds / rounds, split.open_requests / rounds, other / rounds)
    end
    if last_split then
        add(split_line(last_watch_round and 'Last round (watch list)' or 'Last round (full)', last_split, 1))
        add(split_line('Average round', stats.time, stats.rounds))
    end
    local function onoff(on, off_why)
        return on and (off_why or 'on') or 'off'
    end
    add(format('Speed-ups: watch list %s (%d items, %d of %d rounds, a full round every %ds); early checks %s; unchecked trade goods %s.',
        onoff(aux.account_data.sniper_watch, not C_AuctionHouse.SearchForItemKeys and 'not in this game' or watch_off and 'off this visit (no answer)'
            or watch_size() + #deals > WATCH_MAX_KEYS and ('unused: more than ' .. WATCH_MAX_KEYS .. ' items') or nil),
        watch_size(), stats.watch_rounds, stats.rounds, FULL_ROUND_EVERY,
        onoff(aux.account_data.sniper_early, early_off and 'off this visit (list lost)' or nil),
        onoff(aux.account_data.sniper_quick)))
    add(format('Bid deals (Short or Medium time left): %s.', onoff(aux.account_data.sniper_bids)))
    add('Turned down on the item list:')
    for reason, n in pairs(stats.reasons) do
        add(format('  %s: %d', reason, n))
    end
    add(format('Possible deals opened: %d', stats.candidates))
    for reason, n in pairs(stats.opened) do
        add(format('  %s: %d', reason, n))
    end
    if stats.misses[1] then
        add('Closest misses:')
        for _, miss in ipairs(stats.misses) do
            local name = GetItemInfo(tonumber(strmatch(miss.key, '^%d+'))) or miss.key
            add(format('  %s at %s: %d%%, %s (%s)', name, money.to_string(miss.price, true), miss.pct, miss.reason, miss.where))
        end
    end
    return lines
end

-- 0.8.2 (FB-036): today's market for one item, from its listings. The units at the cheapest price
-- are the possible deal; the market is what the units above it ask: the middle price of their
-- cheapest quarter (MARKET_NOW_SHARE). Hundreds listed just above the cheapest price make that the
-- market; a few cheap units next to a normal market do not (price history's market price uses the
-- cheapest 5%, where 2 cheap units in a small listing already set it).
-- Review H-008 (Gemini, docs/reviews/2026-11-09-sniper-0.8.2.md):
-- - finding 1: a price that 3 or more sellers ask is the market, whatever is listed above it. It
--   was only checked when nothing was listed above, so 80 units from 6 sellers at 2s 10c next to one
--   at 22s were a "deal".
-- - finding 4: fewer than 3 units above the cheapest price are not a market. Two cheap listings 1c
--   apart, nothing else, hid a deal that adding 100 units at the usual price showed.
-- cheapest: the cheapest unit price; sellers: how many sellers ask it (0 when not known); others:
-- {price, units} of the units above it, any order (sorted here); total: their units. nil when the
-- listings say nothing more: one cheap auction alone is judged against the usual price, as before.
MARKET_NOW_SHARE = .25
MARKET_SELLERS = 3
MARKET_MIN_UNITS = 3
function M.rest_market(cheapest, sellers, others, total)
    if sellers >= MARKET_SELLERS then
        return cheapest
    end
    if total < MARKET_MIN_UNITS then
        return
    end
    sort(others, function(a, b) return a.price < b.price end)
    local middle = ceil(max(1, ceil(total * MARKET_NOW_SHARE)) / 2)
    local seen = 0
    for _, other in ipairs(others) do
        seen = seen + other.units
        if seen >= middle then
            return other.price
        end
    end
end

-- today's market from records just read (one item, every version of its name read; the player's own
-- left out). Costs no request: the Sniper reads a candidate's auctions anyway.
function M.market_now(records)
    local cheapest
    for _, record in ipairs(records or empty) do
        if not record.own and (record.buyout_price or 0) > 0 then
            local unit = ceil(record.unit_buyout_price)
            if not cheapest or unit < cheapest then
                cheapest = unit
            end
        end
    end
    if not cheapest then
        return
    end
    local others, total, sellers = {}, 0, 0
    for _, record in ipairs(records) do
        if not record.own and (record.buyout_price or 0) > 0 then
            local unit = ceil(record.unit_buyout_price)
            if unit > cheapest then
                local units = history.record_units(record)
                tinsert(others, {price = unit, units = units})
                total = total + units
            else
                sellers = sellers + max(1, record.seller_count or 1)
            end
        end
    end
    return rest_market(cheapest, sellers, others, total)
end

-- usual price, vendor price, days of history; nil when the client has not loaded the item yet
-- Runs for every item whose price changed (all of them in the first round), so it builds no tables:
-- the vendor price straight from the game, the history from its cache.
-- auxForever (0.6, Tyler): the Sniper is for making money, so
-- - gray (poor) items are never a deal: "gray items definitely cannot be in the sniper". They get
--   no usual price and no vendor price, so judge finds nothing, below vendor price included.
-- - the days counted are days of complete looks only (history.value_and_complete_days), so a usual
--   price resting on a few old asking prices cannot make a deal.
POOR = 0
function M.item_facts(key, item_id)
    local name, _, quality, _, _, _, _, _, _, _, sell_price = GetItemInfo(item_id)
    if not name then
        -- the game drops item data now and then; aux's own saved item list still has the vendor price
        info.request_item(item_id)
        local saved = info.item_info(item_id)
        if not saved then
            return
        end
        quality, sell_price = saved.quality, saved.sell_price
    end
    if quality == POOR then
        return nil, 0, 0
    end
    local usual, days = history.value_and_complete_days(key)
    if days > history_days then
        history_days = days
    end
    return usual, sell_price or 0, days
end

-- auxForever (0.6 build 9, Tyler): the most days of complete looks any item has, seen while judging
-- items (no extra work), and whether a whole round has been judged, so the notice below can say how
-- far the price history is from MIN_DAYS
history_days, history_days_known = 0, false
STALE_SECONDS = 2 * 24 * 60 * 60

-- The line next to the deal count: a warning when the last Full scan is more than two days old
-- (usual prices may be out of date), or, while the price history is too short for deals against
-- the usual price, how far along it is. nil when all is well. A warning, not a lock: below vendor
-- deals need no history, and the game allows a Full scan only once every 15 minutes (Tyler, build 9).
function M.history_notice(now, last_scan, days, known)
    if last_scan and last_scan > 0 and now - last_scan > STALE_SECONDS then
        local ago = floor((now - last_scan) / (24 * 60 * 60))
        return 'Your last Full scan was ' .. ago .. (ago == 1 and ' day' or ' days') .. ' ago. Usual prices may be out of date.', 'stale'
    end
    if (known or not last_scan or last_scan <= 0) and days < MIN_DAYS then
        return 'Deals against the usual price start after ' .. MIN_DAYS .. ' days of Full scans; you have ' .. days .. ' so far.', 'thin'
    end
end

local function settings()
    return aux.account_data.sniper_percent, aux.account_data.sniper_profit
end

function M.judge_record(record, market)
    local usual, vendor, days = item_facts(record.price_key or record.item_key, record.item_id)
    if usual == nil and vendor == nil then
        if not record.deal_key then
            return
        end
        -- a deal already found keeps the facts it was judged with while the game reloads the item
        -- (without this, every deal could vanish from the table at once and come back later)
        usual, vendor, days = record.deal_history, record.deal_vendor, record.deal_days
    end
    local percent, min_profit = settings()
    -- a deal already found is judged again (shown_deals) with the market it was found with
    return judge(deal_price(record), usual, vendor, days, percent, min_profit, market or record.deal_market)
end

-- 0.9.2 (bid deals): what one of a deal costs, its next bid for a bid deal, else its buyout
function M.deal_price(record)
    if record.deal_bid then
        return ceil(record.unit_bid_price)
    end
    return ceil(record.unit_buyout_price)
end

-- 0.9.2 (bid deals, /aux sniper bids): an auction of an opened item whose next bid is a deal. Only
-- auctions ending soon (Short or Medium time left) count: a cheap bid with a day left is outbid long
-- before it ends, and holds the gold meanwhile. Not for trade goods (no bids), the player's own
-- auctions, or one the player is already the high bidder on. The list's lowest price of an item
-- includes bids, so these come from items the round opens anyway: no extra requests. Returns the
-- cheapest such auction with judge's reason, profit and percent; and whether one would be a deal
-- if it had less time left (the item is opened again later, BID_RECHECK).
local function bid_deal(records, market, validator)
    if not aux.account_data.sniper_bids then
        return
    end
    local best, reason, profit, pct, later
    for _, record in ipairs(records) do
        if not record.own and not record.high_bidder and not record.commodity and (record.auction_count or 1) == 1 and (record.bid_price or 0) > 0
            and (record.buyout_price == 0 or record.bid_price < record.buyout_price)
            and (not validator or validator(record)) then
            record.deal_bid = true
            local r, p, c = judge_record(record, market)
            record.deal_bid = nil
            if r then
                if (record.duration or 9) > BID_MAX_DURATION then
                    later = true
                elseif not best or record.unit_bid_price < best.unit_bid_price then
                    best, reason, profit, pct = record, r, p, c
                end
            end
        end
    end
    return best, reason, profit, pct, later
end

local function find_deal(key)
    for i, deal in ipairs(deals) do
        if deal.deal_key == key and not deal.deal_copy then
            return deal, i
        end
    end
end

-- One sound for a burst of finds: the first round with a loose setting can find dozens of deals,
-- each opened one by one (about half a second each), and a sound per deal played over and over.
-- 0.9.2 (Marcus): the sound plays with the game in the background too. The game is silent there
-- unless "Sound in Background" is on (Sound_EnableSoundWhenGameIsInBG); it is turned on for the
-- sound's few seconds and then back to what it was, so the rest of the game stays silent.
local BG_CVAR, BG_SECONDS = 'Sound_EnableSoundWhenGameIsInBG', 4
local bg_restore -- the setting's value to put back, while it is turned on for a sound

local function restore_background_sound()
    if bg_restore ~= nil then
        pcall(SetCVar, BG_CVAR, bg_restore)
        bg_restore = nil
    end
end

function play_alert()
    if bg_restore == nil and GetCVar and GetCVar(BG_CVAR) == '0' then
        bg_restore = '0'
        pcall(SetCVar, BG_CVAR, '1')
        if C_Timer and C_Timer.After then
            C_Timer.After(BG_SECONDS, restore_background_sound)
        end
    end
    PlaySound(SOUNDKIT.RAID_WARNING or 8959, 'Master')
end

-- logging out within those seconds does not leave it on
do
    local logout = CreateFrame('Frame')
    logout:RegisterEvent('PLAYER_LOGOUT')
    logout:SetScript('OnEvent', restore_background_sound)
end

function M.alert()
    local now = GetTime()
    if last_alert and now - last_alert < ALERT_GAP then
        return
    end
    last_alert = now
    if aux.account_data.sniper_sound then
        play_alert()
    end
    if type(FlashClientIcon) == 'function' then
        FlashClientIcon()
    end
end

-- a deal no longer matching the settings (or no longer listed) stays in the list as gone
local function set_gone(deal)
    if deal and not deal.deal_gone then
        deal.deal_gone = true
        deal.deal_gone_at = time()
        deals_changed = true
    end
end

-- an item no longer a deal: its row and its other auctions' rows (copies)
local function set_all_gone(key)
    for _, deal in ipairs(deals) do
        if deal.deal_key == key then
            set_gone(deal)
        end
    end
end

-- 0.9.2 build 8 (Marcus): a possible deal shows at once, as a "checking" row from the item list,
-- while it waits to be opened; opening it puts the deal in its place (put_deal) or takes it away
-- (drop_checking). It cannot be bought until then. An item with a live deal keeps that row.
local function show_checking(result, key, market, reason, profit, pct, round_scope_id)
    local old = find_deal(key)
    if old and (not old.deal_gone or old.deal_checking) then
        return
    end
    local record = info.browse_record(result)
    if not record then
        return
    end
    for i = #deals, 1, -1 do
        if deals[i].deal_key == key and deals[i] ~= checked then
            tremove(deals, i)
        end
    end
    local usual, vendor, days = item_facts(record.price_key, record.item_id)
    record.deal_history, record.deal_vendor, record.deal_days = usual, vendor, days
    record.deal_usual = usual and (days or 0) >= MIN_DAYS and max(usual, vendor or 0) or nil
    record.deal_checking = true
    record.deal_key, record.deal_item_key, record.deal_scope = key, result.itemKey, round_scope_id
    record.deal_reason, record.deal_profit, record.deal_percent, record.deal_market = reason, profit, pct, market
    record.deal_found = time()
    tinsert(deals, record)
    deals_changed = true
end

-- the checking rows of an item (all of them without a key) once it was opened, or the round ended
-- before it was. 0.9.2 (Marcus): each stays as "no deal" until the list is cleared (Clear), so an
-- item that looked cheap but was not (a few cheap units in front of a wall, a market to buy out
-- and reset) can still be looked at
function drop_checking(key)
    for _, deal in ipairs(deals) do
        if deal.deal_checking and not deal.deal_quick and (not key or deal.deal_key == key) then
            deal.deal_checking = nil
            deal.deal_not_deal = true
            deal.deal_gone = true
            deals_changed = true
        end
    end
end

-- Open one item (inside the round) and keep its cheapest auction when it is a deal. price: its
-- lowest price on the list, which counts as judged once the item is open.
-- 0.9: round_reads caches each version read during the round so K versions of the same gear ending
-- take K requests instead of K*K.
function check_item(item_key, key, price, other_keys, round_reads, validator, round_scope_id)
    local function read_cached(ik)
        if not round_reads then
            return scan.read_item(ik)
        end
        local k = scan.item_key_string(ik)
        local cached = round_reads[k]
        if cached ~= nil then
            return cached or nil
        end
        local recs = scan.read_item(ik)
        round_reads[k] = recs or false
        return recs
    end
    local records = read_cached(item_key)
    if not records then
        known[key] = nil -- no answer: try again next round
        tally(stats.opened, 'no answer from the auction house')
        return
    end
    known[key] = price
    -- review H-008, finding 3: the other versions of a gear name are read too, so their real buyouts
    -- and amounts count toward today's market (the item list only knows each one's lowest price,
    -- which may be a bid or the player's own). Only the version opened can be bought from this deal.
    local listed = records
    if other_keys then
        listed = {}
        for _, record in ipairs(records) do tinsert(listed, record) end
        for _, other_key in ipairs(other_keys) do
            if scan.is_throttled() then
                known[key] = nil
                return
            end
            local other_records = read_cached(other_key)
            if scan.is_throttled() then
                known[key] = nil
                return
            end
            for _, record in ipairs(other_records or empty) do
                tinsert(listed, record)
            end
        end
    end
    local cheapest
    local tiers = {}
    for _, record in ipairs(records) do
        if not record.own and record.buyout_price > 0 and (not validator or validator(record)) then
            tinsert(tiers, record)
            if not cheapest or record.unit_buyout_price < cheapest.unit_buyout_price then
                cheapest = record
            end
        end
    end
    local old = find_deal(key)
    local market = market_now(listed)
    markets[key] = market and {market = market, at = GetTime()} or nil
    local reason, profit, pct
    if cheapest then
        reason, profit, pct = judge_record(cheapest, market)
    end
    if not reason then
        -- 0.9.2: no buyout deal; a bid ending soon may be one
        local bid, bid_reason, bid_profit, bid_pct, later = bid_deal(records, market, validator)
        bid_recheck[key] = later and not bid and GetTime() + BID_RECHECK or nil
        if bid then
            tally(stats.opened, 'deal (bid)')
            bid.deal_bid = true
            bid.deal_read_at = GetTime()
            bid.deal_list_price = price
            put_deal(bid, key, item_key, bid_reason, bid_profit, bid_pct, market, round_scope_id)
            return
        end
    end
    if not cheapest then
        tally(stats.opened, 'no buyout from another player')
        set_all_gone(key)
        return
    end
    if not reason then
        -- the list showed a bid, or the cheap one sold meanwhile
        local usual, vendor, days = item_facts(cheapest.price_key or cheapest.item_key, cheapest.item_id)
        local unit_price = ceil(cheapest.unit_buyout_price)
        local why, why_pct = why_not(unit_price, usual, vendor, days, aux.account_data.sniper_percent, aux.account_data.sniper_profit, market)
        tally(stats.opened, why)
        note_miss(key, why, why_pct, unit_price, 'opened')
        set_all_gone(key)
        return
    end
    tally(stats.opened, 'deal')
    sort(tiers, function(a, b) return a.unit_buyout_price < b.unit_buyout_price end)
    -- only the units that are a deal can be bought here: the buy bar offered 20 Ironweb Spider Silk
    -- where 7 were below vendor price and the rest cost more (Tyler, 0.4.1)
    for i = #tiers, 1, -1 do
        if not judge_record(tiers[i], market) then
            tremove(tiers, i)
        end
    end
    cheapest.deal_read_at = GetTime()
    cheapest.deal_list_price = price -- the item list's lowest price it was found at (Snooze all price)
    cheapest.deal_tiers = cheapest.commodity and tiers or nil
    put_deal(cheapest, key, item_key, reason, profit, pct, market, round_scope_id,
        not cheapest.commodity and aux.account_data.sniper_copies and tiers or nil)
end

-- a deal found (record: its cheapest auction, or for an unchecked trade good its list row) goes into
-- the table in place of the item's old one, with a sound when it is new or its price changed
-- the other auctions of an item that are a deal too (extras: the item's deals, cheapest first), each
-- a row of its own with the deal's facts; they replace the item's old ones. Returns true when one is new.
local function put_copies(record, key, extras)
    local before = {}
    for i = #deals, 1, -1 do
        local deal = deals[i]
        if deal.deal_copy and deal.deal_key == key then
            if not deal.deal_gone and deal.auction_id then
                before[deal.auction_id] = deal
            end
            tremove(deals, i)
        end
    end
    local new, count = false, 0
    for _, copy in ipairs(extras or empty) do
        if count >= MAX_COPIES then break end
        if copy ~= record and copy.auction_id ~= record.auction_id then
            local reason, profit, pct = judge_record(copy, record.deal_market)
            if reason then
                count = count + 1
                for _, field in ipairs{'deal_key', 'deal_item_key', 'deal_scope', 'deal_market', 'deal_usual',
                    'deal_history', 'deal_vendor', 'deal_days', 'deal_read_at', 'deal_list_price'} do
                    copy[field] = record[field]
                end
                copy.deal_copy = true
                -- its own row, apart from the item's other auctions at the same price
                copy.search_signature = (copy.search_signature or '') .. ':' .. (copy.auction_id or count)
                copy.deal_reason, copy.deal_profit, copy.deal_percent = reason, profit, pct
                local was = copy.auction_id and before[copy.auction_id]
                copy.deal_found = was and was.deal_found or time()
                copy.row_pin = was and was.row_pin
                new = new or not was
                tinsert(deals, copy)
            end
        end
    end
    return new
end

function put_deal(record, key, item_key, reason, profit, pct, market, round_scope_id, extras)
    -- 0.9.2 (Marcus): the item list's check on ignored words needs the item's name, which the game
    -- may not have loaded yet (then it let the item through); the deal read has it, so it is
    -- checked again here
    if aux.account_data.sniper_ignored_words[1] and ignored_word(record.name) then
        tally(stats.reasons, 'ignored')
        return
    end
    local old = find_deal(key)
    -- the usual price is only shown when it rests on enough history to be trusted
    local usual, vendor, days = item_facts(record.price_key or record.item_key, record.item_id)
    record.deal_history, record.deal_vendor, record.deal_days = usual, vendor, days
    if (days or 0) < MIN_DAYS then
        usual = nil
    end
    record.deal_key = key
    record.deal_item_key = item_key -- to read the item again when the deal is selected
    record.deal_scope = round_scope_id
    record.deal_reason = reason
    record.deal_market = market
    record.deal_profit = profit
    record.deal_percent = pct
    record.deal_usual = usual and max(usual, vendor or 0) or nil
    local same = old and not old.deal_gone and not old.deal_checking and not old.deal_bid == not record.deal_bid and deal_price(old) == deal_price(record)
    record.deal_found = same and old.deal_found or time()
    -- a row kept in place while a deal is selected stays there with the new read (H-010, finding 3)
    record.row_pin = old and old.row_pin
    if old then
        tremove(deals, aux.key(deals, old))
    end
    tinsert(deals, record)
    if checking then
        checking.found = checking.found + 1
    end
    local new_copy = put_copies(record, key, extras)
    trim_deals()
    deals_changed = true
    if not same or new_copy then
        alert()
    end
end

-- at most MAX_DEALS, the oldest go first, but never the selected deal or a row kept in place above
-- it (H-010, finding 3: one dropped from above moved the selected row up)
function M.trim_deals()
    local i = 1
    while #deals > MAX_DEALS and deals[i] do
        if deals[i] == checked or deals[i].row_pin or deals[i].deal_checking or deals[i].deal_not_deal then
            i = i + 1
        else
            tremove(deals, i)
        end
    end
end

-- One round's item list: judge every item whose lowest price changed, then open the ones that
-- look like a deal
-- the Full scan's prices of one item -> its market by the Sniper's rule (rest_market, the cheapest
-- price left out; how many sellers ask it is not kept by the scan, so that rule is not used here)
scan.on_full_scan_view(function(at, key, flat)
    if at ~= scan_markets_at then
        aux.wipe(scan_markets)
        scan_markets_at = at
        -- 0.8.2.1 (outside review, R-03): a Full scan changes what items are judged against (today
        -- becomes a day of complete looks, and its markets are new), but an item was judged again
        -- only when its listed price changed. On the third day of scans, the day deals against the
        -- usual price start, nothing already listed became a deal after the scan. The rounds wait
        -- while a Full scan runs, so everything is judged afresh in the round after it.
        aux.wipe(known)
    end
    local cheapest
    for i = 1, #flat, 2 do
        if not cheapest or flat[i] < cheapest then
            cheapest = flat[i]
        end
    end
    if not cheapest then
        return
    end
    local others, total = {}, 0
    for i = 1, #flat, 2 do
        if flat[i] > cheapest then
            tinsert(others, {price = flat[i], units = flat[i + 1]})
            total = total + flat[i + 1]
        end
    end
    scan_markets[key] = rest_market(cheapest, 0, others, total)
end)

-- today's market as far as the Sniper remembers it, for the round's check on the item list: the
-- market read when the item was last opened (kept MARKET_MEMORY) and the last Full scan's market for
-- its price key (kept SCAN_MARKET_TRUST). The lower counts. Review H-008, finding 5: a remembered
-- market is dropped as soon as the list's lowest price is above it, since the units that made it are
-- gone (a 55c snipe was refused against an 87c wall that had sold out).
local function remembered_market(key, price_key, price)
    local market
    local memory = markets[key]
    if memory then
        if GetTime() - memory.at >= MARKET_MEMORY or price > memory.market then
            markets[key] = nil
        else
            market = memory.market
        end
    end
    local scanned = price_key and scan_markets[price_key]
    if scanned and scan_markets_at and GetTime() - scan_markets_at < SCAN_MARKET_TRUST and price <= scanned then
        market = market and min(market, scanned) or scanned
    end
    return market
end

-- the other versions on this round's list of a gear candidate's name (item keys; nil: none)
local function other_versions(result, price_key)
    local entry = versions[result.itemKey.itemID]
    if type(entry) ~= 'table' or entry.itemKey then
        return
    end
    local keys
    for _, other in ipairs(entry) do
        if other ~= result and info.item_key_price_key(other.itemKey) == price_key then
            keys = keys or {}
            tinsert(keys, other.itemKey)
        end
    end
    return keys
end

-- 0.9 build 4 (FB-055, khorrs; Tyler): Narrower Sniper scopes and minimum quality.
-- Whole-AH browsing on Forever takes ~38s+ per round (Seen 2026-11-17); narrowing to a category,
-- a minimum quality, or a Search Favorite drops rounds to ~1-3s.
M.QUALITY_OPTIONS = {
    {1, 'Common+'},
    {2, 'Uncommon+'},
    {3, 'Rare+'},
    {4, 'Epic+'},
}

M.QUICK_SCOPES = {
    {kind = 'all', label = 'All'},
    {kind = 'category', name = 'Trade Goods', label = 'Trade Goods'},
    {kind = 'category', name = 'Consumables', label = 'Consumables'},
    {kind = 'category', name = 'Recipes', label = 'Recipes'},
}

local function strip_colors(text)
    if type(text) ~= 'string' then return '' end
    return gsub(gsub(text, '|c%x%x%x%x%x%x%x%x', ''), '|r', '')
end

local function find_category_index(name)
    if not (AuctionCategories and type(name) == 'string' and name ~= '') then
        return nil
    end
    local target = strlower(name)
    for i, cat in ipairs(AuctionCategories) do
        if not (cat.flags and cat.flags.WOW_TOKEN_FLAG) and type(cat.name) == 'string' and strlower(cat.name) == target then
            return i
        end
    end
end

function M.available_categories()
    local names = {}
    for _, cat in ipairs(AuctionCategories or empty) do
        if not (cat.flags and cat.flags.WOW_TOKEN_FLAG) and type(cat.name) == 'string' and cat.name ~= '' then
            tinsert(names, cat.name)
        end
    end
    return names
end

function M.favorite_scopes()
    local list = {}
    for _, entry in ipairs(aux.realm_data and aux.realm_data.favorite_searches or empty) do
        if type(entry.filter_string) == 'string' and entry.filter_string ~= '' then
            local clean = aux.trim(strip_colors(entry.prettified or entry.filter_string))
            tinsert(list, {
                kind = 'favorite',
                name = clean ~= '' and clean or entry.filter_string,
                filter_string = entry.filter_string,
            })
        end
    end
    return list
end

function M.get_scope()
    local s = aux.account_data and aux.account_data.sniper_scope
    if type(s) == 'table' and (s.kind == 'all' or s.kind == 'category' or s.kind == 'favorite') then
        return s
    end
    return {kind = 'all'}
end

function M.get_quality()
    local q = aux.account_data and tonumber(aux.account_data.sniper_quality) or 1
    return max(1, min(4, floor(q)))
end

function M.quality_label(q)
    q = max(1, min(4, floor(tonumber(q) or get_quality())))
    return QUALITY_OPTIONS[q] and QUALITY_OPTIONS[q][2] or 'Common+'
end

function M.scope_label(scope)
    scope = scope or get_scope()
    if scope.kind == 'category' and type(scope.name) == 'string' and scope.name ~= '' then
        return scope.name
    elseif scope.kind == 'favorite' then
        local label = aux.trim(strip_colors(scope.name or scope.filter_string or ''))
        if label ~= '' then
            return label
        end
    end
    return 'Everything'
end

function M.scope_id(scope, q)
    scope = scope or get_scope()
    q = max(1, min(4, floor(tonumber(q) or get_quality())))
    if scope.kind == 'category' and type(scope.name) == 'string' and scope.name ~= '' then
        return 'cat:' .. strlower(scope.name) .. ':' .. q
    elseif scope.kind == 'favorite' and type(scope.filter_string) == 'string' and scope.filter_string ~= '' then
        return 'fav:' .. scope.filter_string .. ':' .. q
    end
    return 'all:' .. q
end

function M.watch_summary(scope, q)
    scope = scope or get_scope()
    q = max(1, min(4, floor(tonumber(q) or get_quality())))
    if scope.kind == 'all' then
        if q <= 1 then
            return 'the whole auction house'
        end
        return 'all ' .. quality_label(q) .. ' items'
    end
    local label = scope_label(scope)
    return q > 1 and (label .. ' (' .. quality_label(q) .. ')') or label
end

function M.scope_queries(scope, q)
    scope = scope or get_scope()
    q = max(1, min(4, floor(tonumber(q) or get_quality())))
    if scope.kind == 'category' and type(scope.name) == 'string' and scope.name ~= '' then
        local class_idx = find_category_index(scope.name)
        if class_idx then
            return {{blizzard_query = {class = class_idx, quality = q}}}, scope_id(scope, q)
        end
    elseif scope.kind == 'favorite' and type(scope.filter_string) == 'string' and scope.filter_string ~= '' then
        local parsed = filter_util.queries(scope.filter_string)
        if parsed and #parsed > 0 then
            local queries = {}
            for _, pq in ipairs(parsed) do
                local bq = {}
                for k, v in pairs(pq.blizzard_query or empty) do
                    bq[k] = v
                end
                bq.quality = max(q, bq.quality or 1)
                tinsert(queries, {blizzard_query = bq, validator = pq.validator})
            end
            return queries, scope_id(scope, q)
        end
    end
    return {{blizzard_query = {quality = q}}}, 'all:' .. q
end

function M.same_scope(a, b)
    a = a or {kind = 'all'}
    b = b or {kind = 'all'}
    if a.kind ~= b.kind then return false end
    if a.kind == 'all' then return true end
    if a.kind == 'category' then return strlower(a.name or '') == strlower(b.name or '') end
    if a.kind == 'favorite' then return (a.filter_string or '') == (b.filter_string or '') end
    return false
end

local function scope_changed()
    aux.wipe(known)
    aux.wipe(markets)
    forget_watch()
    -- If currently running (mid-round or pausing between rounds), restart immediately so the player
    -- does not wait ~35s for an Everything round to finish before their narrow scope starts.
    if running then
        if active then
            scan.abort()
        end
        next_round_at = GetTime()
    end
    if update_scope_controls then
        update_scope_controls()
    end
    update_deals()
    update_controls()
end

function M.set_scope(scope)
    local clean
    if type(scope) == 'table' and scope.kind == 'category' and type(scope.name) == 'string' and scope.name ~= '' then
        clean = {kind = 'category', name = scope.name}
    elseif type(scope) == 'table' and scope.kind == 'favorite' and type(scope.filter_string) == 'string' and scope.filter_string ~= '' then
        clean = {kind = 'favorite', name = strip_colors(scope.name or scope.filter_string), filter_string = scope.filter_string}
    else
        clean = {kind = 'all'}
    end
    aux.account_data.sniper_scope = clean
    scope_changed()
end

function M.set_quality(q)
    aux.account_data.sniper_quality = max(1, min(4, floor(tonumber(q) or 1)))
    scope_changed()
end

-- 0.9.2 (Marcus): names and ignored words are compared in lower case with every kind of apostrophe
-- as ' (a curly one typed or pasted did not match the game's straight one, or the other way round)
local function fold(text)
    return (gsub(gsub(strlower(text), '\226\128[\152\153]', "'"), '`', "'"))
end

-- 0.9.1: the ignored word an item's name holds, if any
function ignored_word(name)
    if not name then return end
    local lower = fold(name)
    for _, word in ipairs(aux.account_data.sniper_ignored_words) do
        -- (words saved before 0.9.2 may hold a curly apostrophe)
        if strfind(lower, fold(word), 1, true) then
            return word
        end
    end
end

-- an item list entry's full name, the ending included ("Robe of the Hierophant"); nil until loaded
local function list_name(item_key)
    if (item_key.itemSuffix or 0) ~= 0 then
        local key_info = C_AuctionHouse.GetItemKeyInfo(item_key)
        return type(key_info) == 'table' and key_info.itemName or nil
    end
    return (GetItemInfo(item_key.itemID))
end

-- 0.9.1: whether a deal is snoozed (Snooze); an ended snooze is forgotten here
-- 0.9.2 (Snooze all price): an entry with a price holds only while the item list shows that exact
-- lowest price (price: the list's price now; nil when asked without one, as the Ignored list does)
local function snoozed(key, price)
    local entry = key and aux.account_data.sniper_snoozed[key]
    if not entry then return false end
    if time() < (entry['until'] or 0) then
        if entry.prices and price then
            return entry.prices[price] or false
        end
        return not (entry.price and price and entry.price ~= price)
    end
    aux.account_data.sniper_snoozed[key] = nil
    return false
end

-- 0.9.2 (speed, Marcus): the watch list. A full round reads the item list of the whole scope (about
-- 38s for Everything on Forever); most of its items can never be a deal at the player's settings
-- (gray, too little history, or worth too little for the minimum profit). Each full round adds the
-- item keys that can to watch, and the rounds between full ones ask for only those
-- (C_AuctionHouse.SearchForItemKeys), with the live deals' keys. A full round still comes every
-- FULL_ROUND_EVERY seconds for items listed since, and after a change of settings, scope or day.
-- Only for a scope of one query without a filter of its own (a Search Favorite with one is read in
-- full every round, as before). Two key searches in a row without an answer turn it off until the
-- auction house is opened again.
FULL_ROUND_EVERY = 2 * 60
WATCH_FAILURES = 2
-- 0.9.2 build 2: the first build sent every watched key in one request (thousands for Everything)
-- and the game disconnected. A watch list longer than WATCH_MAX_KEYS means full rounds, as without it.
-- 0.9.2 build 4: the watch list is asked for in batches of about this many keys, most promising
-- first (live deals, then items that looked like a deal before, then by what they are worth), and
-- each batch is judged and its deals opened before the next is sent: a deal in the first batch shows
-- after one request instead of after the whole round. The versions of one gear name share a batch
-- (their market is judged together), so a batch can be a little bigger. With small requests the
-- watch list can be longer.
WATCH_BATCH = 50
WATCH_MAX_KEYS = 1000
-- 0.9.2 build 5 (Marcus): a watch round no longer asks for the whole watch list. It asks for the
-- first batch (live deals, items that looked like a deal this session, then the most valuable) every
-- round, and for WATCH_COLD_BATCHES of the rest in turn, so the promising items are asked about every
-- few seconds instead of once per pass over the list. Every live deal is in a batch asked every round
-- (the round tells by it when a deal sold), so with many live deals the first batches are several.
WATCH_COLD_BATCHES = 2
local watch = {} -- item key text -> item key
local watch_value = {} -- item key text -> what one is worth at most (copper), for the order
local watch_hits = {} -- item key text -> how often it looked like a deal this session
-- 0.9.2 build 6 (Marcus): item key text -> its names, folded ({full, base}), for the priority list
local watch_names = {}
local watch_count = 0
local watch_scope -- the scope id the watch list is for
local last_full_at -- GetTime() of the last full round that got the whole list
local watch_failures = 0
local watch_cursor = 0 -- the batch of the rest the next watch round starts at
watch_off = false -- this visit: the key searches did not answer
early_off = false -- this visit: a list came back partial after early checks (below)

function M.watch_size()
    return watch_count
end

function forget_watch()
    aux.wipe(watch)
    aux.wipe(watch_value)
    aux.wipe(watch_names)
    watch_count = 0
    watch_scope = nil
    last_full_at = nil
    watch_cursor = 0
end

-- whether an item can ever be a deal at the minimum profit, whatever it is listed at (judge's rule
-- at the lowest price there is): what one is worth at most (copper), or nil when it cannot. An item
-- or gear name the game has not loaded yet is watched, worth 0 (last in the order).
local function worth_watching(price_key, item_id, min_profit)
    if not price_key then
        return 0
    end
    local usual, vendor, days = item_facts(price_key, item_id)
    if usual == nil and vendor == nil then
        return 0
    end
    vendor = vendor or 0
    local reference = usual and usual > 0 and (days or 0) >= MIN_DAYS and floor(max(usual, vendor) * (1 - AUCTION_CUT)) or 0
    local value = max(vendor, reference)
    if value - 1 >= min_profit then
        return value
    end
end

local function watching_on()
    return aux.account_data.sniper_watch and not watch_off and C_AuctionHouse.SearchForItemKeys ~= nil
end

-- 0.9.2 build 6 (Marcus): the priority list, items flipped with the most profit, asked about in the
-- first batch of every watch round after the live deals. Held by name in lower case: a gear name
-- without its ending ("ritual belt") holds every ending, one with it only that one.
function priority_item(key, item_key)
    local names = watch_names[key]
    if not names then
        local full, base = list_name(item_key), (GetItemInfo(item_key.itemID))
        if not (full or base) then
            return false -- not loaded yet: asked again next round
        end
        names = {full and fold(full), base and fold(base)}
        watch_names[key] = names
    end
    local priority = aux.account_data.sniper_priority
    return names[1] and priority[names[1]] or names[2] and priority[names[2]] or false
end

-- adds the names in text (item links, or names separated by ;); returns the names added
function M.priority_add(text)
    local added = {}
    local function add(name)
        name = strtrim(name or '')
        if strlen(name) > 0 and not aux.account_data.sniper_priority[fold(name)] then
            aux.account_data.sniper_priority[fold(name)] = name
            tinsert(added, name)
        end
    end
    local links = false
    for name in gmatch(text or '', '|h%[(.-)%]|h') do
        links = true
        add(name)
    end
    if not links then
        for name in gmatch((text or '') .. ';', '([^;]*);') do
            add(name)
        end
    end
    return added
end

function M.priority_remove(text)
    local name = strmatch(text or '', '|h%[(.-)%]|h') or strtrim(text or '')
    local key = fold(name)
    local had = aux.account_data.sniper_priority[key]
    aux.account_data.sniper_priority[key] = nil
    return had
end

function M.priority_clear()
    aux.wipe(aux.account_data.sniper_priority)
end

-- the names, sorted
function M.priority_list()
    local names = {}
    for _, name in pairs(aux.account_data.sniper_priority) do
        tinsert(names, name)
    end
    sort(names, function(a, b) return strlower(a) < strlower(b) end)
    return names
end

-- whether this round can be a watch round (queries: the scope's, as scope_queries gives them)
local function watch_round(queries, round_scope_id)
    return watching_on() and #queries == 1 and not queries[1].validator and watch_scope == round_scope_id
        and watch_count > 0 and watch_count + #deals <= WATCH_MAX_KEYS
        and last_full_at and GetTime() - last_full_at < FULL_ROUND_EVERY
end

-- The watch round's queries: one key search per batch (WATCH_BATCH), most promising first. A live
-- deal is always asked about, so the round can tell when it sold (one deal per key).
local function watch_queries()
    local groups, by_id = {}, {}
    local function add(key, item_key, score)
        local id = item_key.itemID
        local group = by_id[id]
        if not group then
            group = {score = score}
            by_id[id] = group
            tinsert(groups, group)
        end
        tinsert(group, item_key)
        group.score = max(group.score, score)
    end
    -- the order: live deals, then the priority list (/aux sniper priority), then items that looked
    -- like a deal this session, then by worth
    local TIER = 1e13
    local live = {}
    for _, deal in ipairs(deals) do
        if not deal.deal_gone and deal.deal_item_key and not live[deal.deal_key] then
            live[deal.deal_key] = true
            add(deal.deal_key, deal.deal_item_key, 3 * TIER)
        end
    end
    local priority = aux.account_data.sniper_priority
    local any_priority = next(priority) ~= nil
    for key, item_key in pairs(watch) do
        if not live[key] then
            local tier = any_priority and priority_item(key, item_key) and 2 * TIER
                or (watch_hits[key] or 0) > 0 and TIER or 0
            add(key, item_key, tier + min(watch_value[key] or 0, TIER - 1))
        end
    end
    sort(groups, function(a, b) return a.score > b.score end)
    local batches, batch = {}, nil
    for _, group in ipairs(groups) do
        if not batch or #batch > 0 and #batch + #group > WATCH_BATCH then
            batch = {}
            tinsert(batches, {watch_keys = batch})
        end
        for _, item_key in ipairs(group) do
            tinsert(batch, item_key)
        end
        if group.score >= 3 * TIER then
            batches[#batches].live = true
        end
    end
    -- every round: the first batch and any holding a live deal (they come first)
    local hot = 1
    while batches[hot + 1] and batches[hot + 1].live do
        hot = hot + 1
    end
    local queries = {}
    for i = 1, min(hot, #batches) do
        tinsert(queries, batches[i])
    end
    -- in turn: the rest
    local cold = #batches - hot
    for i = 1, min(WATCH_COLD_BATCHES, cold) do
        tinsert(queries, batches[hot + 1 + (watch_cursor + i - 1) % cold])
    end
    watch_cursor = cold > 0 and (watch_cursor + WATCH_COLD_BATCHES) % cold or 0
    return queries
end

-- 0.9.2 (speed): early checks. The item list comes a page at a time (about 500 items each); each
-- page is judged as it arrives and its possible deals are opened at once, so a deal on the second
-- page shows up before the sixteenth arrives. Gear with an ending waits for the whole list: its other
-- versions, which can sit on any page, count toward today's market (review H-008, finding 3). If a
-- list comes back partial after early checks, the auction house does not keep the list across them,
-- and they are off until it is opened again.
local function early_on()
    return aux.account_data.sniper_early and not early_off
end

-- 0.9.2 (speed): unchecked trade goods. A trade good has no bids, so its lowest price on the list is
-- a real buyout, and the buy bar asks the server for the price before buying anyway. When it looks
-- like a deal against a known market (one read or from the Full scan, so FB-036's check still
-- holds) and none of its units are the player's own, it is listed from the list without opening it
-- (one request less before the sound) and read when it is clicked. Off by default.
local function unchecked_deal(result, key, price, market, reason, profit, pct, round_scope_id)
    if not (aux.account_data.sniper_quick and market) or result.containsOwnerItem then
        return false
    end
    local key_info = C_AuctionHouse.GetItemKeyInfo(result.itemKey)
    if not (type(key_info) == 'table' and key_info.isCommodity) then
        return false
    end
    local record = info.browse_record(result)
    if not record then
        return false
    end
    record.commodity = true
    record.deal_unchecked = true
    record.deal_list_price = price
    put_deal(record, key, result.itemKey, reason, profit, pct, market, round_scope_id)
    known[key] = price
    tally(stats.opened, 'listed unchecked (trade good)')
    return true
end

-- Judge items of one round's item list (a page, or the whole list), adding those that look like a
-- deal to pending ({result, price_key, profit}). An item already in seen this round is skipped (the
-- whole list at the end holds the pages judged already). build_watch: a full round adds the items
-- worth watching to the watch list.
function judge_results(results, seen, pending, build_watch, round_scope_id)
    local percent, min_profit = settings()
    for i, result in ipairs(results) do
        local price = result.minPrice or 0
        local key = (result.totalQuantity or 0) > 0 and price > 0 and scan.item_key_string(result.itemKey)
        if key and not seen[key] then
            seen[key] = price
            -- gear versions by item ID (a number, no work for the rest; review H-008, finding 8)
            if (result.itemKey.itemSuffix or 0) ~= 0 then
                local id = result.itemKey.itemID
                local entry = versions[id]
                if not entry then
                    versions[id] = result
                elseif entry.itemKey then
                    versions[id] = {entry, result}
                else
                    tinsert(entry, result)
                end
            end
            local price_key
            if build_watch and not watch[key] then
                price_key = info.item_key_price_key(result.itemKey)
                local value = worth_watching(price_key, result.itemKey.itemID, min_profit)
                if value then
                    watch[key] = result.itemKey
                    watch_value[key] = value
                    watch_count = watch_count + 1
                end
            end
            -- the selected deal is not opened while it can be bought, and not marked judged: the
            -- first round after it is let go opens it (H-010, finding 1)
            -- 0.9.2: an item with a bid that was a deal but for its time left is opened again later
            local recheck = bid_recheck[key] and GetTime() >= bid_recheck[key]
            if recheck then
                bid_recheck[key] = nil
            end
            if not aux.account_data.sniper_ignored[key] and (known[key] ~= price or recheck) and key ~= selected_live_key() then
                -- 0.8: prices are kept per ending (info.price_key), the list's key is a version
                price_key = price_key or info.item_key_price_key(result.itemKey)
                local usual, vendor, days
                stats.items = stats.items + 1
                if price_key and price_key ~= key and aux.account_data.sniper_ignored[price_key] then
                    -- ignored by name (another version of an ignored gear name)
                    known[key] = price
                    tally(stats.reasons, 'ignored')
                elseif aux.account_data.sniper_ignored_words[1] and ignored_word(list_name(result.itemKey)) then
                    -- 0.9.1: its name holds an ignored word
                    known[key] = price
                    tally(stats.reasons, 'ignored')
                elseif snoozed(price_key, price) or snoozed(key, price) then
                    -- 0.9.1: snoozed; not marked judged, so it is looked at again once the snooze ends
                    tally(stats.reasons, 'snoozed')
                elseif price_key then
                    usual, vendor, days = item_facts(price_key, result.itemKey.itemID)
                else
                    tally(stats.reasons, 'gear name not loaded yet')
                end
                if usual ~= nil or vendor ~= nil then
                    -- a possible deal counts as judged only once it is opened (check_item): a round
                    -- stopped by a click on a deal left the rest marked judged, never opened, so
                    -- those deals were missed until their price changed (found with the slow test
                    -- auction house)
                    local market = remembered_market(key, price_key, price)
                    local reason, profit, pct = judge(price, usual, vendor, days, percent, min_profit, market)
                    if reason then
                        stats.candidates = stats.candidates + 1
                        watch_hits[key] = (watch_hits[key] or 0) + 1
                        if not unchecked_deal(result, key, price, market, reason, profit, pct, round_scope_id) then
                            tinsert(pending, {result = result, price_key = price_key, profit = profit})
                            show_checking(result, key, market, reason, profit, pct, round_scope_id)
                        end
                    else
                        local why, why_pct = why_not(price, usual, vendor, days, percent, min_profit, market)
                        tally(stats.reasons, why)
                        note_miss(key, why, why_pct, price, 'item list')
                        if not (market and judge(price, usual, vendor, days, percent, min_profit)) then
                            -- review H-008, finding 5: an item refused only because of a remembered
                            -- market is judged again next round (that memory may be gone by then);
                            -- one refused against the usual price waits for its price to change
                            known[key] = price
                        end
                    end
                elseif price_key then
                    tally(stats.reasons, 'item not loaded yet')
                end
            end
        end
        -- by the clock (0.8.2.1, outside review R-07), every 200 items without one
        aux.coro_slice(i, 200)
    end
end

-- Open the possible deals in pending (all of them, or with early only those without a gear ending),
-- taking them out of it. Each one is a request (and one per other version of a gear name): shown as
-- "checking 12 possible deals (3 done)" while it runs. Returns how many were opened.
-- 0.9.2: the biggest profit per item first, so the best deal of a burst (after a Full scan or a
-- settings change) is on screen before the small ones are opened
function open_candidates(pending, early, round_reads, validator, round_scope_id)
    local batch = {}
    for i = #pending, 1, -1 do
        if not early or (pending[i].result.itemKey.itemSuffix or 0) == 0 then
            tinsert(batch, tremove(pending, i))
        end
    end
    if not batch[1] then
        return 0
    end
    sort(batch, function(a, b) return a.profit > b.profit end)
    checking = {done = 0, total = #batch, found = 0}
    local t_open, requests_before = GetTime(), scan.requests_sent()
    local opened = 0
    open_batch = batch
    local i = 1
    while batch[i] do
        if scan.is_throttled() then
            break
        end
        open_index = i
        -- 0.9.2 (Marcus): a checking row selected meanwhile is read next
        local quick = quick_record
        if quick and (quick ~= checked or not quick.deal_checking) then
            quick.deal_quick, quick_record, quick = nil, nil, nil
        end
        if quick then
            for j = i + 1, #batch do
                if scan.item_key_string(batch[j].result.itemKey) == quick.deal_key then
                    tinsert(batch, i, tremove(batch, j))
                    break
                end
            end
        end
        local candidate = batch[i]
        local result = candidate.result
        local key = scan.item_key_string(result.itemKey)
        if quick and key == quick.deal_key then
            quick_record = nil
            checking.done = checking.done + 1
            open_batch = nil
            read_quick(quick, scan.read_item(result.itemKey))
            -- its buy is taken from this read, so nothing else is read while it is on the buy bar:
            -- the round stops (update, holding)
            while checked == quick and holding() do
                aux.coro_wait()
            end
            open_batch = batch
        -- selected while the round opened the ones before it
        elseif key ~= selected_live_key() then
            check_item(result.itemKey, key, result.minPrice, other_versions(result, candidate.price_key), round_reads, validator, round_scope_id)
            drop_checking(key)
            opened = opened + 1
            checking.done = checking.done + 1
        else
            checking.done = checking.done + 1
        end
        i = i + 1
    end
    open_batch = nil
    round_split.opened = round_split.opened + opened
    round_split.open_seconds = round_split.open_seconds + GetTime() - t_open
    round_split.open_requests = round_split.open_requests + scan.requests_sent() - requests_before
    checking = nil
    return opened
end

-- after a round: a deal whose item is gone from the list, or whose lowest price went up, sold.
-- If an item IS seen at a higher price, always mark it gone; when missing from a narrow round,
-- only mark deals from that scope (or all deals when watching Everything Common+) gone so narrowing
-- to Trade Goods does not falsely mark earlier Armor deals gone.
local function mark_gone(seen, round_scope_id)
    local was_gone = checked and checked.deal_gone
    local sees_all = not round_scope_id or round_scope_id == 'all:1'
    for _, deal in ipairs(deals) do
        local price = seen[deal.deal_key]
        if price then
            if price > deal_price(deal) then
                set_gone(deal)
            end
        elseif sees_all or not deal.deal_scope or deal.deal_scope == round_scope_id then
            set_gone(deal)
        end
    end
    -- the rounds go on while a trade good is selected: when it sold meanwhile, the buy bar says so
    -- at once instead of offering it (H-010, finding 1)
    if checked and checked.deal_gone and not was_gone and not buy_bar.busy() and not aux.bid_in_progress() then
        show_deal(checked)
    end
end

-- 0.8.2.1 (outside review, R-03): the day the items in known were judged on. The usual prices take
-- in the day that ended at midnight, so on a new day everything is judged again.
function M.forget_on_new_day(day)
    if day ~= judged_day then
        judged_day = day
        aux.wipe(known)
        -- 0.9.2: and the next round is a full one, since items may have reached MIN_DAYS
        last_full_at = nil
    end
end

-- 0.9.2 (speed): a round that took this long already gave the throttle its rest; the next starts at once
LONG_ROUND = 5
-- 0.9.2 build 5 (Marcus): a watch round is a few small requests, and every request waits for the
-- auction house to be ready anyway, so the next starts after WATCH_PAUSE instead of ROUND_PAUSE,
-- unless the auction house dropped a request in the last THROTTLE_CALM seconds
WATCH_PAUSE = .2
THROTTLE_CALM = 60
local last_drop_at -- GetTime() the auction house last dropped a request

function aux.event.AUX_LOADED()
    aux.event_listener('AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED', function()
        last_drop_at = GetTime()
    end)
end

local function round_pause(watching, result)
    if result and result.throttled then
        last_drop_at = GetTime()
    end
    if watching and not (last_drop_at and GetTime() - last_drop_at < THROTTLE_CALM) then
        return WATCH_PAUSE
    end
    return ROUND_PAUSE
end
last_watch_round = false -- whether the last finished round was a watch round

function start_round()
    active = true
    next_round_at = nil
    local t0 = GetTime()
    -- one table for every round: a new one per round was 7000+ entries of garbage each time
    aux.wipe(seen_items)
    local seen = seen_items
    forget_on_new_day(history.today())
    local got_list
    local round_count = 0
    local queries, round_scope_id = scope_queries()
    local watching = watch_round(queries, round_scope_id)
    -- a full round of a scope the watch list is not for starts it afresh
    local build_watch = not watching and watching_on() and #queries == 1 and not queries[1].validator
    if build_watch and watch_scope ~= round_scope_id then
        forget_watch()
        watch_scope = round_scope_id
    end
    if watching then
        queries = watch_queries()
    end
    round_split = new_split()
    local pending, round_reads = {}, {}
    local t_query, requests_before, open_seconds_before, open_requests_before, validator, early_opened
    scan.start{
        type = 'list',
        priority = scan.PRIORITY_WATCH,
        quiet = true,
        -- 0.8.2.2 (FB-055, Tyler): common quality and up; 0.9 build 4 (FB-055): narrowable by
        -- category, minimum quality, or Search Favorite.
        queries = queries,
        on_start_query = function(index)
            t_query, requests_before = GetTime(), scan.requests_sent()
            open_seconds_before, open_requests_before = round_split.open_seconds, round_split.open_requests
            validator = queries[index] and queries[index].validator
            early_opened = false
            aux.wipe(versions)
        end,
        on_list_page = function(page)
            judge_results(page, seen, pending, build_watch, round_scope_id)
            if early_on() and open_candidates(pending, true, round_reads, validator, round_scope_id) > 0 then
                early_opened = true
            end
        end,
        on_item_list = function(results, query, whole)
            -- the list's own time and requests, without the early checks made while it came in
            round_split.list_seconds = round_split.list_seconds + GetTime() - t_query - (round_split.open_seconds - open_seconds_before)
            round_split.list_requests = round_split.list_requests + scan.requests_sent() - requests_before - (round_split.open_requests - open_requests_before)
            if early_opened and not whole and not early_off and not scan.is_throttled() then
                early_off = true
                aux.print('Sniper: the auction house lost the item list while deals were checked early, so early checks are off until you open it again.')
            end
            got_list = true
            round_count = round_count + #results
            last_count = round_count
            -- pages that came without their event (and a list of one page) are judged here
            judge_results(results, seen, pending, build_watch, round_scope_id)
            open_candidates(pending, false, round_reads, validator, round_scope_id)
        end,
        on_complete = function(result)
            active = false
            checking = nil
            round_ended()
            -- 0.8.2.1 (outside review, R-01 and R-02): only a round that got the whole item list says
            -- what is gone. A round the auction house did not answer has seen nothing, and marked
            -- every deal gone; they stayed gone, since an item is opened again only when its price
            -- changes. A list that arrived in part did the same to the deals past its end.
            local whole = got_list and not (result and (result.no_list or result.partial_list))
            if watching then
                -- a batch without an answer counts as a failed key search
                if result and result.no_list and not result.throttled then
                    watch_failures = watch_failures + 1
                    if watch_failures >= WATCH_FAILURES then
                        watch_off = true
                        aux.print('Sniper: the auction house did not answer searches for the watch list, so every round reads the whole list until you open it again.')
                    end
                elseif got_list then
                    watch_failures = 0
                end
            elseif build_watch and whole then
                last_full_at = GetTime()
            end
            if got_list then
                round = round + 1
                stats.rounds = stats.rounds + 1
                if watching then
                    stats.watch_rounds = stats.watch_rounds + 1
                end
                last_watch_round = watching
                history_days_known = true
                last_seconds = GetTime() - t0
                round_split.seconds = last_seconds
                last_split = round_split
                for field, value in pairs(round_split) do
                    stats.time[field] = (stats.time[field] or 0) + value
                end
            end
            -- possible deals the round did not get to open (throttled, or the list stopped)
            drop_checking()
            if whole then
                mark_gone(seen, round_scope_id)
            end
            next_round_at = GetTime() + (got_list and last_seconds >= LONG_ROUND and 0 or round_pause(watching, result))
            deals_changed = true
        end,
        on_abort = function()
            active = false
            checking = nil
            round_ended()
            drop_checking()
            next_round_at = running and GetTime() + ROUND_PAUSE or nil
        end,
    }
end

function M.start()
    reset_stats()
    running = true
    next_round_at = GetTime()
    update_controls()
end

function M.stop()
    running = false
    next_round_at = nil
    if active then
        scan.abort()
    end
    active = false
    update_controls()
end

-- the settings changed: every item is judged again
function M.settings_changed()
    reset_stats()
    aux.wipe(known)
    aux.wipe(markets)
    aux.wipe(bid_recheck)
    -- 0.9.2: what is worth watching depends on the minimum profit
    forget_watch()
    update_deals()
end

function M.clear_deals()
    aux.wipe(deals)
    update_deals()
end

-- 0.8.2.1 (outside review, R-20): an item is ignored by its price key, which for gear is its name
-- with the ending. It was the auction house's version key, and one name can sit under several
-- versions with the same stats, so the other versions of an ignored staff kept showing. Entries
-- saved before (version keys) still count.
function M.ignore(record)
    if not record then return end
    local price_key = record.price_key or record.deal_key
    aux.account_data.sniper_ignored[price_key] = record.name
    for i = #deals, 1, -1 do
        if deals[i].deal_key == record.deal_key or (deals[i].price_key or deals[i].deal_key) == price_key then
            tremove(deals, i)
        end
    end
    update_deals()
end

function M.unignore_all()
    aux.wipe(aux.account_data.sniper_ignored)
    aux.wipe(aux.account_data.sniper_ignored_words)
    aux.wipe(known)
    update_deals()
end

-- 0.9.1: one ignored item back; its versions are judged again
function M.unignore(price_key)
    aux.account_data.sniper_ignored[price_key] = nil
    aux.wipe(known)
    update_deals()
end

-- the ignored items, {key, name} sorted by name
function M.ignored_items()
    local items = {}
    for key, name in pairs(aux.account_data.sniper_ignored) do
        tinsert(items, {key = key, name = type(name) == 'string' and name or key})
    end
    sort(items, function(a, b) return strlower(a.name) < strlower(b.name) end)
    return items
end

-- 0.9.1: ignores every item whose name holds the text ("of the hierophant", any case); the deals
-- already found that it covers go. Returns the word, or nil for one too short or already there.
function M.ignore_word(text)
    local word = fold(strtrim(text or ''))
    if strlen(word) < 3 then return end
    for _, known_word in ipairs(aux.account_data.sniper_ignored_words) do
        if known_word == word then return end
    end
    tinsert(aux.account_data.sniper_ignored_words, word)
    sort(aux.account_data.sniper_ignored_words)
    for i = #deals, 1, -1 do
        if deals[i].name and strfind(fold(deals[i].name), word, 1, true) then
            tremove(deals, i)
        end
    end
    update_deals()
    return word
end

function M.unignore_word(word)
    for i = #aux.account_data.sniper_ignored_words, 1, -1 do
        if aux.account_data.sniper_ignored_words[i] == word then
            tremove(aux.account_data.sniper_ignored_words, i)
        end
    end
    aux.wipe(known)
    update_deals()
end

function M.ignored_words()
    return aux.account_data.sniper_ignored_words
end

-- 0.9.1: hides a deal, and its item's other versions, for sniper_snooze_minutes
-- 0.9.2 (Snooze all price): at_price hides only this version at the item list's prices it was found
-- at; any other price shows it again at once. Marcus: every price of the item's rows counts (its
-- copies, trade good tiers), so buying the cheapest does not bring it back at the next one, and a
-- snooze still running gains the new prices.
local function add_snooze(record, at_price)
    local minutes = max(1, aux.account_data.sniper_snooze_minutes or 30)
    if at_price then
        local old = aux.account_data.sniper_snoozed[record.deal_key]
        local prices = old and time() < (old['until'] or 0) and old.prices or {}
        if old and old.price and time() < (old['until'] or 0) then
            prices[old.price] = true
        end
        local function add(price)
            if price and price > 0 then
                prices[ceil(price)] = true
            end
        end
        local function add_deal(deal)
            add(deal.deal_list_price)
            add(deal.unit_buyout_price)
            for _, tier in ipairs(deal.deal_tiers or empty) do
                add(tier.unit_buyout_price)
            end
        end
        add_deal(record)
        for i = #deals, 1, -1 do
            if deals[i].deal_key == record.deal_key then
                add_deal(deals[i])
                tremove(deals, i)
            end
        end
        aux.account_data.sniper_snoozed[record.deal_key] = {['until'] = time() + minutes * 60, name = record.name, prices = prices}
        return
    end
    local price_key = record.price_key or record.deal_key
    aux.account_data.sniper_snoozed[price_key] = {['until'] = time() + minutes * 60, name = record.name}
    for i = #deals, 1, -1 do
        if deals[i].deal_key == record.deal_key or (deals[i].price_key or deals[i].deal_key) == price_key then
            tremove(deals, i)
        end
    end
end

function M.snooze(record)
    if not record then return end
    add_snooze(record)
    update_deals()
end

-- 0.9.1: every deal still to buy in the list, snoozed at once (gone ones are only cleared away)
function M.snooze_all()
    for _, deal in ipairs(shown_deals()) do
        if not deal.deal_gone then
            add_snooze(deal)
        end
    end
    update_deals()
end

-- 0.9.2: every deal still to buy, each snoozed only at the price it is listed at now
function M.snooze_all_price()
    for _, deal in ipairs(shown_deals()) do
        if not deal.deal_gone then
            add_snooze(deal, true)
        end
    end
    update_deals()
end

function M.unsnooze(key)
    aux.account_data.sniper_snoozed[key] = nil
    update_deals()
end

-- the snoozed deals still waiting, {key, name, left (seconds)} soonest back first
function M.snoozed_items()
    local items = {}
    for key, entry in pairs(aux.account_data.sniper_snoozed) do
        if snoozed(key) then
            local name = entry.name or key
            local list = {}
            for price in pairs(entry.prices or empty) do
                tinsert(list, price)
            end
            sort(list)
            if entry.price then
                name = name .. ' at ' .. money.to_string(entry.price, true)
            elseif #list == 1 then
                name = name .. ' at ' .. money.to_string(list[1], true)
            elseif #list > 1 then
                name = name .. ' at ' .. money.to_string(list[1], true) .. ' to ' .. money.to_string(list[#list], true) .. ' (' .. #list .. ' prices)'
            end
            tinsert(items, {key = key, name = name, left = entry['until'] - time()})
        end
    end
    sort(items, function(a, b) return a.left < b.left end)
    return items
end

function M.set_snooze_minutes(minutes)
    aux.account_data.sniper_snooze_minutes = max(1, min(10080, floor(tonumber(minutes) or 30)))
end

-- 0.9.1: the ignore list as text to copy, one entry a line ("word of the hierophant", "item
-- 10104:of the elder = Councillor's Tunic of the Elder"); import_ignored reads it back
function M.export_ignored()
    local lines = {'# auxForever Sniper ignore list'}
    for _, word in ipairs(aux.account_data.sniper_ignored_words) do
        tinsert(lines, 'word ' .. word)
    end
    for _, item in ipairs(ignored_items()) do
        tinsert(lines, 'item ' .. item.key .. ' = ' .. item.name)
    end
    return table.concat(lines, '\n')
end

-- adds the entries in an exported text (nothing is taken away); returns how many were new
function M.import_ignored(text)
    local added = 0
    for raw in gmatch((text or '') .. '\n', '([^\r\n]*)\r?\n') do
        local line = strtrim(raw)
        local word = strmatch(line, '^word%s+(.+)$')
        local key, name = strmatch(line, '^item%s+(.-)%s+=%s+(.+)$')
        key = key or strmatch(line, '^item%s+(%S+)$')
        if word then
            if ignore_word(word) then added = added + 1 end
        elseif key and not aux.account_data.sniper_ignored[key] then
            aux.account_data.sniper_ignored[key] = name or key
            added = added + 1
            for i = #deals, 1, -1 do
                if deals[i].deal_key == key or (deals[i].price_key or deals[i].deal_key) == key then
                    tremove(deals, i)
                end
            end
        end
    end
    update_deals()
    return added
end

function M.ignored_count()
    return aux.size(aux.account_data.sniper_ignored) + #aux.account_data.sniper_ignored_words
end

-- The deals shown: those that pass the current settings, gone ones too (a 1c find from a looser
-- setting no longer clutters the list once the profit is set back to 5s)
function M.shown_deals()
    local shown = {}
    for _, deal in ipairs(deals) do
        if deal.deal_checking or deal.deal_not_deal or judge_record(deal) then
            tinsert(shown, deal)
        end
    end
    return shown
end

-- every frame while the tab is shown
function M.update()
    -- the Sniper owns the request limit while its tab is open: a search still running elsewhere stops
    if running and (buy_bar.busy() or aux.bid_in_progress() or refreshing or holding()) then
        -- a purchase talks to the auction house too: the round stops, and the next one waits until
        -- the purchase is done; a selected gear deal holds them too (holding, above)
        if active then
            scan.abort()
        end
        next_round_at = GetTime() + ROUND_PAUSE
    elseif running and not active and next_round_at and GetTime() >= next_round_at then
        if scan.is_full_scan() then
            -- 0.8.2 (FB-037): a round would stop the Full scan; the next try is a pause later
            next_round_at = GetTime() + ROUND_PAUSE
        else
            start_round()
        end
    end
    if GetTime() >= (next_controls or 0) then
        next_controls = GetTime() + .2
        update_controls()
    end
    update_selection()
    if quick_retry and not active then
        local quick = quick_retry
        quick_retry = nil
        if checked == quick and quick.deal_checking then
            show_deal(quick)
        else
            quick.deal_quick = nil
        end
    end
    -- deals found during a round show up at once, at most twice a second. 0.9.2 build 8 (Marcus):
    -- while the mouse is on the table, the rows there keep their places and new ones go in below
    -- (hover_pin); they used to wait until the mouse left
    local hovering = frame.listing.list:IsMouseOver()
    if deals_changed and GetTime() >= (next_deals or 0) then
        next_deals = GetTime() + .5
        deals_changed = false
        if hovering and not hover_pinned then
            hover_pin()
        end
        update_deals()
    end
    if hover_pinned and not hovering then
        hover_unpin()
    end
    -- "found 20s ago" keeps counting
    if GetTime() >= (next_refresh or 0) then
        next_refresh = GetTime() + 1
        listing:UpdateRows()
    end
end

function aux.event.CLOSE()
    running = false
    active = false
    next_round_at = nil
    -- review H-008, finding 5: markets read are for this visit only
    aux.wipe(markets)
    -- 0.9.2: a speed-up turned off for a visit is tried again on the next
    watch_off, early_off, watch_failures = false, false, 0
end

function tab.OPEN()
    frame:Show()
    buy_bar.attach(frame.listing)
    if running and not active then
        next_round_at = GetTime()
    end
    update_deals()
    update_controls()
end

function tab.CLOSE()
    -- held: the rounds carry on when the tab is open again
    if active or refreshing then
        scan.abort()
    end
    refreshing = nil
    active = false
    next_round_at = nil
    listing:SetSelectedRecord()
    buy_bar.attach_default()
    frame:Hide()
end

-- the status next to Start / Stop
function M.status()
    if not running then
        return 'Stopped', 'Start watches ' .. watch_summary() .. ' for deals'
    end
    if buy_bar.busy() or aux.bid_in_progress() then
        return 'Watching', 'waits while you buy'
    elseif refreshing then
        return 'Watching', 'checking the selected deal...'
    elseif holding() then
        return 'Holding', 'while this item is selected, so Buy works; click it again to go on'
    end
    local done = round > 0 and format('round %d, %s items in %.1fs', round, last_count or 0, last_seconds or 0) or 'first round'
    -- 0.9.2: a round of the watch list only (see watch_round)
    local watched = last_watch_round and ' (watch list)' or ''
    if checking and checking.total > 0 then
        return 'Watching', format('%s%s; checking %d possible %s (%d done, %d found)', done, watched, checking.total, checking.total == 1 and 'deal' or 'deals', checking.done, checking.found or 0)
    elseif round == 0 then
        return 'Watching', 'first round, reading the item list...'
    end
    return 'Watching', format('round %d, %s items in %.1fs%s', round, last_count or 0, last_seconds or 0, watched)
end

-- buying

refreshing = nil -- the gear deal being read again before it can be bought

-- Tyler, 0.4.1: gear deals could not be bought from the Sniper (the button did nothing), while gear
-- from the Search tab and trade goods from the Sniper could. Likely cause: the rounds search other
-- items between finding a deal and the click, and the auction house takes a purchase of an auction
-- from the latest search of its item. So a selected gear deal is read again first (one request),
-- the rounds hold while a gear deal is selected (holding, at the top), and the purchase itself stays
-- on the player's click.

local show_item_bar, show_commodity_bar

-- what a deal takes over from another auction of its item found at the shown price or lower
PRICE_FIELDS = {'auction_id', 'auction_count', 'buyout_price', 'unit_buyout_price', 'bid_price', 'unit_bid_price',
    'blizzard_bid', 'unit_blizzard_bid', 'start_price', 'high_bid', 'min_increment', 'raw_min_bid', 'raw_bid', 'raw_buyout',
    'high_bidder', 'owner', 'seller_count', 'duration', 'item_search_key'}

-- Read a deal's item again when it is selected; the buy bar offers it once that answer is in.
-- Gear: the same auction, or another one at the shown price or lower. Trade goods: the units that
-- are still a deal, at today's counts (4 of 5 trade good buys failed with "Internal auction error"
-- on deals found minutes earlier, Tyler, 0.4.1).
-- 0.9.2 (Marcus): a checking row read on its own (selected before the round opened it) is a deal
-- row from now on, with the auction read; the buy bar decides with the price it shows
function quick_checked(record)
    if record.deal_checking then
        record.deal_checking, record.deal_quick = nil, nil
        record.deal_read_at = GetTime()
        local reason, profit, pct = judge_record(record, record.deal_market)
        if reason then
            record.deal_reason, record.deal_profit, record.deal_percent = reason, profit, pct
        end
        deals_changed = true
    end
end

-- the auction a deal is bought from, from a fresh read (fresh: others' auctions): the same one, or
-- another at the shown price or lower (never more than shown), but not one another row of the item
-- shows (0.9.2 build 7, copies)
local function pick_auction(record, fresh)
    local taken = {}
    for _, deal in ipairs(deals) do
        if deal ~= record and deal.deal_key == record.deal_key and not deal.deal_gone and deal.auction_id then
            taken[deal.auction_id] = true
        end
    end
    local found
    for _, auction in ipairs(fresh) do
        if record.auction_id and auction.auction_id == record.auction_id then
            return auction
        elseif not taken[auction.auction_id] and ceil(auction.unit_buyout_price) <= ceil(record.unit_buyout_price)
                and (not found or auction.unit_buyout_price < found.unit_buyout_price) then
            found = auction
        end
    end
    return found
end

-- the deal takes on the auction found, prices included
local function take_auction(record, found)
    if found.auction_id ~= record.auction_id then
        for _, field in ipairs(PRICE_FIELDS) do
            record[field] = found[field]
        end
        info.signatures(record)
        -- the profit and the percent shown belong to the new price
        local reason, profit, pct = judge_record(record)
        if reason then
            record.deal_reason, record.deal_profit, record.deal_percent = reason, profit, pct
        end
        deals_changed = true
    end
end

-- 0.9.2 (Marcus): a checking row selected during a round, read by the round (records: the item's
-- auctions, nil when the read failed)
function read_quick(record, records)
    if checked ~= record then
        record.deal_quick = nil
        return
    end
    if not records then
        record.deal_quick = nil
        buy_bar.show_note(record.name, 'The auction house did not answer in time. Click the row to try again.', aux.color.red)
        return
    end
    local fresh = {}
    for _, auction in ipairs(records) do
        if not auction.own and auction.buyout_price > 0 then
            tinsert(fresh, auction)
        end
    end
    local found = pick_auction(record, fresh)
    if found then
        take_auction(record, found)
        quick_checked(record)
        show_item_bar(record)
    else
        record.deal_checking, record.deal_quick, record.deal_not_deal = nil, nil, true
        set_gone(record)
        buy_bar.show_note(record.name, 'Not a deal once its auctions were read', aux.color.red)
    end
end

local function refresh_deal(record)
    local item_key = record.deal_item_key or record.item_search_key
    -- review H-008, finding 6: gear only when nothing else was searched since (see scan.last_read_is)
    local fresh = record.deal_read_at and GetTime() - record.deal_read_at <= FRESH_SECONDS
        and (record.commodity or scan.last_read_is(item_key))
    -- 0.9.2 (Marcus): nor a trade good listed unchecked: the buy bar's price request is its check
    if not item_key or fresh or record.commodity and record.deal_unchecked then
        if record.commodity then show_commodity_bar(record) else show_item_bar(record) end
        return
    end
    if active then
        scan.abort()
    end
    refreshing = record
    buy_bar.show_note(record.name, record.commodity and 'Checking what is left...' or 'Checking the auction...')
    local fresh = {}
    scan.start{
        type = 'list',
        quiet = true,
        no_view = true,
        queries = {{item_keys = {item_key}}},
        on_auction = function(auction)
            if not auction.own and (auction.buyout_price > 0 or record.deal_bid) then
                tinsert(fresh, auction)
            end
        end,
        on_complete = function(result)
            if refreshing ~= record then return end
            refreshing = nil
            if record.commodity then
                local tiers = {}
                local market = market_now(fresh)
                for _, tier in ipairs(fresh) do
                    if judge_record(tier, market) then
                        tinsert(tiers, tier)
                    end
                end
                sort(tiers, function(a, b) return a.unit_buyout_price < b.unit_buyout_price end)
                if tiers[1] then
                    quick_checked(record)
                    record.deal_tiers = tiers
                    -- 0.9.2: an unchecked trade good (listed from the item list) is checked now
                    if record.deal_unchecked then
                        record.deal_unchecked = nil
                        deals_changed = true
                    end
                    record.deal_read_at = GetTime()
                    if checked == record then
                        show_commodity_bar(record)
                    end
                    return
                end
            elseif record.deal_bid then
                -- 0.9.2: a bid deal is that auction only, at its next bid now (someone may have bid)
                for _, auction in ipairs(fresh) do
                    if auction.auction_id == record.auction_id then
                        for _, field in ipairs(PRICE_FIELDS) do
                            record[field] = auction[field]
                        end
                        info.signatures(record)
                        local reason, profit, pct = judge_record(record)
                        if reason and not record.high_bidder then
                            record.deal_reason, record.deal_profit, record.deal_percent = reason, profit, pct
                            record.deal_read_at = GetTime()
                            deals_changed = true
                            if checked == record then
                                show_item_bar(record)
                            end
                        else
                            set_gone(record)
                            if checked == record then
                                buy_bar.show_note(record.name, record.high_bidder and 'You are the high bidder' or 'Outbid: no longer a deal', aux.color.red)
                            end
                        end
                        return
                    end
                end
            else
                local found = pick_auction(record, fresh)
                if found then
                    -- 0.8.2.1 (outside review, R-14): the deal takes on the auction found, prices
                    -- included. Only its auction ID was taken, so when the one found was cheaper,
                    -- Buy sent the old, higher buyout with the new ID: more than that auction asks.
                    -- The button now shows and sends exactly what the auction found costs.
                    take_auction(record, found)
                    quick_checked(record)
                    if checked == record then
                        show_item_bar(record)
                    end
                    return
                end
            end
            -- 0.9: a timed-out or throttled read did not prove the deal sold; leave it clickable
            if not scan.saw_everything(result) then
                record.deal_quick = nil
                if checked == record then
                    buy_bar.show_note(record.name, 'The auction house did not answer in time. Click the row to try again.', aux.color.red)
                end
                return
            end
            if record.deal_checking then
                record.deal_checking, record.deal_quick, record.deal_not_deal = nil, nil, true
            end
            set_gone(record)
            if checked == record then
                buy_bar.show_note(record.name, record.deal_not_deal and 'Not a deal once its auctions were read'
                    or record.deal_unchecked and 'Not a deal once its listings were read'
                    or record.deal_bid and 'The auction ended or was bought out' or 'Sold before you could buy it', aux.color.red)
            end
        end,
        on_abort = function()
            if refreshing == record then
                refreshing = nil
            end
            record.deal_quick = nil
        end,
    }
end

local keep_bought_message

quick_record = nil -- a checking row selected during a round, read next by it (open_candidates)
open_batch, open_index = nil, nil -- the round's possible deals being opened, and which one now

quick_retry = nil -- a checking row the round ended before reading: read on its own (update)

-- a round's end: a checking row it was to read next is read on its own, once the round is over
function round_ended()
    open_batch, open_index = nil, nil
    local quick = quick_record
    quick_record = nil
    if quick and checked == quick and quick.deal_checking then
        quick_retry = quick
    elseif quick then
        quick.deal_quick = nil
    end
end

-- whether the round has yet to open the item
function batch_has(key)
    for j = (open_index or 1) + 1, #(open_batch or empty) do
        if scan.item_key_string(open_batch[j].result.itemKey) == key then
            return true
        end
    end
end

function show_deal(record)
    if record.deal_checking then
        -- 0.9.2 (Marcus): a possible deal can be bought before the round gets to it. A trade good is
        -- bought by item and quantity (the buy bar asks the server for the exact price first), so
        -- its bar shows at once, unread. Gear needs its auction: the round reads it next when it is
        -- still to come in the round's batch, else it is read now (the round's end leaves it be).
        record.commodity = record.is_commodity
        if record.commodity then
            record.deal_checking, record.deal_unchecked = nil, true
            deals_changed = true
            show_commodity_bar(record)
        elseif active and open_batch and batch_has(record.deal_key) then
            record.deal_quick = true
            quick_record = record
            buy_bar.show_note(record.name, 'Reading its auctions next...')
        else
            record.deal_quick = true
            refresh_deal(record)
        end
    elseif record.deal_gone then
        buy_bar.show_note(record.name, record.deal_not_deal and 'Not a deal once its auctions were read' or record.deal_bought and 'Bought' or record.deal_bid_placed and 'Bid placed: the Bids tab shows whether you win'
            or record.deal_bid and 'Gone: outbid, ended or bought out' or 'Gone: sold or relisted')
    else
        refresh_deal(record)
    end
end

function show_commodity_bar(record)
        local item_info = info.item(record.item_id)
        buy_bar.show_commodity{
            item_id = record.item_id,
            name = record.name,
            texture = record.texture,
            quality = record.quality,
            max_stack = item_info and item_info.max_stack or 1,
            -- the bar starts at the deal's units, not at 1 as on the Search tab (0.8.2.2)
            whole_deal = true,
            tiers = function() return record.deal_gone and {} or record.deal_tiers or {record} end,
            on_success = function(n)
                -- the cheapest units went first; check the item again in the next round
                known[record.deal_key] = nil
                local left, rest = n, {}
                for _, tier in ipairs(record.deal_tiers or {}) do
                    local taken = min(left, tier.count)
                    left = left - taken
                    if taken < tier.count then
                        info.set_commodity_count(tier, tier.count - taken)
                        tinsert(rest, tier)
                    end
                end
                record.deal_tiers = rest
                if not rest[1] or ceil(rest[1].unit_buyout_price) > ceil(record.unit_buyout_price) then
                    -- the deal's own price is bought up: the rounds go on
                    record.deal_bought = true
                    set_gone(record)
                    if checked == record then
                        keep_bought_message = true
                        listing:SetSelectedRecord()
                    end
                end
                update_deals()
            end,
            on_refresh = function()
                known[record.deal_key] = nil
                set_gone(record)
                update_deals()
            end,
        }
end

function show_item_bar(record)
        buy_bar.show_item{
            record = record,
            name = record.name,
            texture = record.texture,
            quality = record.quality,
            own = false,
            busy = function()
                return record.deal_gone or record.deal_bought or aux.bid_in_progress() or refreshing ~= nil
            end,
            on_buy = function(on_bought)
                aux.place_bid(record.auction_id, record.buyout_price, function()
                    do (on_bought or pass)() end
                    -- the next one at this price has a new auction ID: the next round finds it
                    record.deal_bought = true
                    known[record.deal_key] = nil
                    set_gone(record)
                    update_deals()
                    -- bought: the rounds go on, without wiping the green "Bought ..." message
                    if checked == record then
                        keep_bought_message = true
                        listing:SetSelectedRecord()
                    end
                end, function(error)
                    set_gone(record)
                    update_deals()
                    if error == 'timeout' then
                        buy_bar.show_message('No answer from the auction house yet', 'It may still go through: check your mail before buying again', aux.color.red)
                    end
                end, record)
            end,
            on_bid = function()
                aux.place_bid(record.auction_id, record.bid_price, function()
                    known[record.deal_key] = nil
                    -- 0.9.2: shown as "bid placed" (the Bids tab follows it from here)
                    record.deal_bid_placed = true
                    set_gone(record)
                    update_deals()
                end, nil, record)
            end,
        }
end

-- a click on the deal that is already selected lets it go, and the rounds go on
function M.click_deal(record)
    if record and record == checked then
        listing:SetSelectedRecord()
    end
end

-- 0.8.2 build 7 (H-010, finding 3): the rounds go on while a deal is selected, so new deals and
-- sold ones change the table. The selected row and every row above it keep their places (row_pin:
-- 1, 2, ..., whatever the table is sorted by; a row above that sells dims where it is), and new
-- deals go in below it. When it is let go, the table sorts as usual again.
local function pin_rows(record)
    for _, deal in ipairs(deals) do
        deal.row_pin = nil
    end
    if not record then
        return
    end
    for i, row in ipairs(listing.rowInfo or empty) do
        local shown = row.children[1].record
        shown.row_pin = i
        if shown == record then
            return
        end
    end
end

hover_pinned = false -- the rows are kept in place while the mouse is on the table

function hover_pin()
    hover_pinned = true
    for i, row in ipairs(listing.rowInfo or empty) do
        row.children[1].record.row_pin = i
    end
end

-- the mouse left the table: it sorts again (but the selected row and those above it keep their places)
function hover_unpin()
    hover_pinned = false
    pin_rows(checked)
    deals_changed = true
end

function update_selection()
    local selection = listing:GetSelection()
    if selection and selection.record ~= checked then
        keep_bought_message = nil
        checked = selection.record
        pin_rows(checked)
        show_deal(checked)
    elseif not selection and checked then
        checked = nil
        pin_rows()
        deals_changed = true
        if keep_bought_message then
            keep_bought_message = nil
            buy_bar.clear_keeping_message()
        else
            buy_bar.clear()
        end
    end
end

local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- /aux memory detail: what the Sniper keeps
function M.memory_counts()
    return count(known), count(seen_items), #deals, count(markets) + count(scan_markets)
end
