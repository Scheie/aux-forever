select(2, ...) 'aux.core.session'

local aux = require 'aux'
local info = require 'aux.util.info'
local scan = require 'aux.core.scan'
local history = require 'aux.core.history'

-- 0.9.2 (Marcus): gold earned this session, per character, from the last Reset (kept across
-- logins and /reload). Per item (price key): units bought and what they cost, units sold and what
-- they brought after the auction house's cut. Profit is counted on units sold that were bought in
-- the session (at their average cost), else at the item's Last bought price; a sale of something
-- never bought through aux has no cost and counts as a sale only.
--
-- Where it comes from:
--   buys    aux's buy buttons (buyouts, trade goods) and won bids, as Last bought (core/history.lua)
--   sales   your auction list: an auction seen as sold for the first time (while the auction house
--           is open; one that sold while it was closed is seen the next time it opens)
--   mail    the auction house's invoices ("Auction won", "Auction successful") when the game has
--           loaded them (a mail opened, or read by a mail addon): buys and sales aux did not see,
--           such as bids won while offline or buys in Blizzard's window. One aux saw already is
--           matched to it by item name and amount and not counted twice.

local MAIL_DAYS = 30 -- an auction house mail's life; its arrival is told by the days it has left
local MAIL_SAME = 10 * 60 -- seconds two readings of one mail's arrival can differ by
local LIVE_KEEP = 3 * 24 * 60 * 60 -- seconds a buy or sale aux saw waits for its mail

local function data()
    local character = aux.character_data
    if not character then
        return
    end
    if not character.session then
        character.session = {since = time(), items = {}, sold_ids = {}, live = {}, mails = {}}
    end
    return character.session
end

local function item_entry(session, key, name)
    local entry = session.items[key]
    if not entry then
        entry = {name = name, bought = 0, cost = 0, sold = 0, net = 0}
        session.items[key] = entry
    end
    entry.name = entry.name or name
    return entry
end

-- a buy or sale aux saw itself, kept so its mail is not counted again
-- key, net: a sale's item and what aux reckoned it brings after the cut, put right when its mail comes
local function note_live(session, kind, name, gross, key, net)
    local now = time()
    for i = #session.live, 1, -1 do
        if now - session.live[i].at > LIVE_KEEP then
            tremove(session.live, i)
        end
    end
    tinsert(session.live, {kind = kind, name = strlower(name or ''), left = gross, gross = gross, key = key, net = net, at = now})
end

-- cost: copper for all units
function M.note_buy(key, name, units, cost, from_mail)
    local session = data()
    if not (session and key and cost and cost > 0) then
        return
    end
    local entry = item_entry(session, key, name)
    entry.bought = entry.bought + max(1, units or 1)
    entry.cost = entry.cost + cost
    if not from_mail and name then
        note_live(session, 'buy', name, cost)
    end
end

-- gross: what the buyer paid for all units; net: what comes by mail (after the cut)
function M.note_sale(key, name, units, gross, net, from_mail)
    local session = data()
    if not (session and key and gross and gross > 0) then
        return
    end
    local entry = item_entry(session, key, name)
    entry.sold = entry.sold + max(1, units or 1)
    entry.net = entry.net + net
    if not from_mail and name then
        note_live(session, 'sale', name, gross, key, net)
    end
end

function M.reset()
    local character = aux.character_data
    if not character then
        return
    end
    local old = character.session
    character.session = nil
    local session = data()
    -- what the old session saw stays seen: its sold auctions, and its buys and sales whose mail
    -- has not come yet (that mail is not counted in the new one)
    for id in pairs(old and old.sold_ids or {}) do
        session.sold_ids[id] = true
    end
    for _, entry in ipairs(old and old.live or {}) do
        tinsert(session.live, entry)
    end
    seed_sold(session)
end

-- sold auctions already in the list when a session starts belong to the one before; the list is
-- only known with the auction house open, else this waits for the first time it is
function seed_sold(session)
    if not info.auction_house_open() then
        session.seeded = nil
        return
    end
    for _, record in scan.owner_auctions() do
        local id = record.auction_id
        if record.sale_status == 1 and id and not session.sold_ids[id] then
            session.sold_ids[id] = true
            local gross = (record.buyout_price or 0) > 0 and record.buyout_price or record.high_bid or 0
            note_live(session, 'sale', record.name, gross)
        end
    end
    session.seeded = true
end

-- what one unit of an item cost (the session's buys, else Last bought), or nil
local function unit_cost(key, entry)
    if entry.bought > 0 then
        return entry.cost / entry.bought
    end
    return history.last_bought(key)
end

-- per item: profit on the units sold, or nil when their cost is not known
local function item_profit(key, entry)
    if entry.sold == 0 then
        return
    end
    local cost = unit_cost(key, entry)
    if not cost then
        return
    end
    return floor(entry.net - cost * entry.sold + .5)
end

-- {since, bought, cost, sold, net, profit, items = {{key, name, bought, cost, sold, net, profit}}}
-- items: the most profit or loss first, then the rest by gold moved
function M.summary()
    local session = data()
    if not session then
        return
    end
    local result = {since = session.since, bought = 0, cost = 0, sold = 0, net = 0, profit = 0, items = {}}
    for key, entry in pairs(session.items) do
        local profit = item_profit(key, entry)
        result.bought = result.bought + entry.bought
        result.cost = result.cost + entry.cost
        result.sold = result.sold + entry.sold
        result.net = result.net + entry.net
        result.profit = result.profit + (profit or 0)
        tinsert(result.items, {key = key, name = entry.name or key, bought = entry.bought, cost = entry.cost,
            sold = entry.sold, net = entry.net, profit = profit})
    end
    sort(result.items, function(a, b)
        local pa, pb = abs(a.profit or 0), abs(b.profit or 0)
        if pa ~= pb then
            return pa > pb
        end
        return a.cost + a.net > b.cost + b.net
    end)
    return result
end

-- the price key of an item known only by its name (a mail), or one made of the name
local function key_of_name(name)
    local id = info.split_ending(name)
    if id then
        return info.price_key(id, name)
    end
    return 'name:' .. strlower(name)
end

-- your auction list: auctions seen as sold for the first time
local function check_owned()
    local session = data()
    if not session then
        return
    end
    if not session.seeded then
        seed_sold(session)
        return
    end
    for _, record in scan.owner_auctions() do
        local id = record.auction_id
        if record.sale_status == 1 and id and not session.sold_ids[id] then
            session.sold_ids[id] = true
            local gross = (record.buyout_price or 0) > 0 and record.buyout_price or record.high_bid or 0
            note_sale(record.price_key or info.price_key(record.item_id, record.name), record.name,
                record.count, gross, floor(gross * (1 - aux.AUCTION_CUT)))
        end
    end
end

-- whether a mail's amount was a buy or sale aux saw already (and then it is used up)
local function seen_live(session, kind, name, amount)
    name = strlower(name)
    for _, entry in ipairs(session.live) do
        if entry.kind == kind and entry.name == name and entry.left >= amount - 1 then
            entry.left = entry.left - amount
            return entry
        end
    end
end

-- one mail in the inbox, if it is an auction house invoice the game has loaded
local function read_mail(index)
    local session = data()
    if not session or not GetInboxInvoiceInfo then
        return
    end
    local invoice_type, name, _, bid, _, _, consignment, _, _, _, count = GetInboxInvoiceInfo(index)
    if not (name and bid and bid > 0) or (invoice_type ~= 'buyer' and invoice_type ~= 'seller') then
        return
    end
    local _, _, _, subject, _, _, days_left = GetInboxHeaderInfo(index)
    if not days_left then
        return
    end
    local arrival = time() - (MAIL_DAYS - days_left) * 24 * 60 * 60
    if arrival < session.since - MAIL_SAME then
        return
    end
    -- each mail once, however often the inbox is read
    local signature = invoice_type .. '|' .. name .. '|' .. bid
    for _, mail in ipairs(session.mails) do
        if mail.signature == signature and abs(mail.arrival - arrival) < MAIL_SAME then
            return
        end
    end
    tinsert(session.mails, {signature = signature, arrival = arrival})
    -- 0.9.2 (Marcus): how many the amount was for. Without the invoice's count (Forever may not give
    -- it) a sale of several was one unit bringing the whole amount, and its profit was counted
    -- against the cost of one; the subject ends in the count then ("Auction successful: Name (5)")
    local units = type(count) == 'number' and count > 0 and count
        or tonumber(type(subject) == 'string' and strmatch(subject, '%((%d+)%)%s*$') or nil) or 1
    if invoice_type == 'buyer' then
        if not seen_live(session, 'buy', name, bid) then
            local key = key_of_name(name)
            note_buy(key, name, units, bid, true)
            -- 0.9.2 (Marcus): and it is Last bought (bought in Blizzard's window, or a bid won
            -- offline), unless something newer is
            if not strfind(key, '^name:') then
                history.note_bought(key, ceil(bid / units), arrival)
            end
        end
    else
        local live = seen_live(session, 'sale', name, bid)
        if not live then
            note_sale(key_of_name(name), name, units, bid, bid - (consignment or 0), true)
        elseif live.key and live.net and abs(live.gross - bid) <= 1 and session.items[live.key] then
            -- 0.9.2 (Marcus): the mail tells the real cut; aux's reckoning of it is put right
            local entry = session.items[live.key]
            entry.net = entry.net + (bid - (consignment or 0)) - live.net
            live.net = nil
        end
    end
end

local function read_inbox()
    for i = 1, GetInboxNumItems and GetInboxNumItems() or 0 do
        read_mail(i)
    end
end

function aux.event.AUX_LOADED()
    aux.event_listener('OWNED_AUCTIONS_UPDATED', check_owned)
    aux.event_listener('MAIL_INBOX_UPDATE', read_inbox)
    -- an invoice can be read once the mail's text is loaded (opened, or read by a mail addon)
    if GetInboxText then
        hooksecurefunc('GetInboxText', function(index)
            if index then
                read_mail(index)
            end
        end)
    end
end
