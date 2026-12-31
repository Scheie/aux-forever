select(2, ...) 'aux.core.slash'

local aux = require 'aux'
local post = require 'aux.tabs.post'
local info = require 'aux.util.info'
local scan = require 'aux.core.scan'
local money = require 'aux.util.money'

function status(enabled)
	return (enabled and aux.color.green'on' or aux.color.red'off')
end

-- auxForever: /aux memory. How much memory aux uses, and how many items its price history holds
-- (the part that grows over time). Measured only when asked: updating the game's memory figures
-- takes a moment.
function M.memory_report()
    UpdateAddOnMemoryUsage()
    local kilobytes = GetAddOnMemoryUsage('auxForever') or 0
    local items = 0
    for _ in pairs(aux.faction_data and aux.faction_data.history or empty) do
        items = items + 1
    end
    local text = format('auxForever uses %.1f MB of memory; price history for %d items (prices not seen for %d days are forgotten)', kilobytes / 1024, items, require('aux.core.history').FORGET_DAYS)
    local known, _, left, done = info.item_list_progress()
    text = text .. format('; item list %d items', known) .. (done and '' or format(', still checking (%d numbers left)', left))
    -- The game's number includes garbage (tables no longer used, such as each Sniper round's item
    -- list) that Lua frees a little at a time. One full cleanup, only when asked (a short pause),
    -- shows what aux really keeps.
    if pcall(collectgarbage, 'collect') then
        UpdateAddOnMemoryUsage()
        text = text .. format('. After a cleanup: %.1f MB; the rest was garbage the game frees over time', (GetAddOnMemoryUsage('auxForever') or 0) / 1024)
    end
    return text
end

-- /aux memory detail: how many entries aux's main stores hold, to find one that keeps growing
function M.memory_detail()
    local known, seen, deals, markets = require('aux.tabs.sniper').memory_counts()
    local cached, today = require('aux.core.history').memory_counts()
    local searches, records = require('aux.tabs.search').memory_counts()
    return {
        format('Sniper: %d items known, %d seen last round, %d deals, %d markets read', known, seen, deals, markets),
        format('History: %d usual prices cached, %d items seen today', cached, today),
        format('Search: %d searches kept, %d result rows', searches, records),
        format('Post: listings kept for %d items', require('aux.tabs.post').memory_counts()),
        format('Tooltips: %d items checked', require('aux.core.tooltip').memory_counts()),
        format('Events: %d listeners, %d running tasks', aux.listener_count(), aux.thread_count()),
    }
end

_G.SLASH_AUX1 = '/aux'
_G.SLASH_AUX2 = '/auxforever'
function SlashCmdList.AUX(command)
	if not command then return end
	local arguments = aux.tokenize(command)
    local tooltip_settings = aux.character_data.tooltip
    if arguments[1] == 'settings' or arguments[1] == 'config' or arguments[1] == 'options' then
        -- 0.9 (FB-057, LLanwrst, jebbush): open Options > AddOns > auxForever anywhere
        aux.open_settings()
    elseif arguments[1] == 'scale' and tonumber(arguments[2]) then
	    aux.change_window_scale(tonumber(arguments[2]))
	    aux.print('scale ' .. aux.color.blue(floor(aux.account_data.scale * 100 + .5) .. '%') .. ' (70% to 150%)')
    elseif arguments[1] == 'debug' and arguments[2] == 'list' then
        if not info.auction_house_open() then
            aux.print('Open the auction house first.')
        else
            scan.measure_item_list()
        end
    elseif arguments[1] == 'debug' and arguments[2] == 'keys' then
        if not info.auction_house_open() then
            aux.print('Open the auction house first.')
        else
            scan.measure_key_search()
        end
    elseif arguments[1] == 'sniper' and (arguments[2] == 'watch' or arguments[2] == 'early' or arguments[2] == 'quick' or arguments[2] == 'bids' or arguments[2] == 'copies') then
        -- 0.9.2: the Sniper's speed-ups (tabs/sniper/core.lua: watch list, early checks, unchecked
        -- trade goods); a change applies from the next round, judged afresh
        local field = 'sniper_' .. arguments[2]
        aux.account_data[field] = not aux.account_data[field]
        require('aux.tabs.sniper').settings_changed()
        local names = {watch = 'watch list', early = 'early checks', quick = 'unchecked trade goods', bids = 'bid deals', copies = 'every auction that is a deal'}
        aux.print('sniper ' .. names[arguments[2]] .. ' ' .. status(aux.account_data[field]))
    elseif arguments[1] == 'whisper' then
        -- 0.9.2: Whisper seller (gui/buy_bar.lua), every part of it:
        -- /aux whisper [on|off|percent <n>|round gold|silver|none|hours <n>|min <gold>|template <text>|template reset]
        local buy_bar = require('aux.gui.buy_bar')
        local data = aux.account_data
        local what, value = arguments[2], tonumber(arguments[3])
        local template = strmatch(command, '^%s*whisper%s+template%s+(.-)%s*$')
        if what == 'on' or what == 'off' then
            data.whisper_button = what == 'on'
            aux.print('Whisper: the button is ' .. status(data.whisper_button) .. '.')
        elseif what == 'percent' and value and value >= 0 and value < 100 then
            data.whisper_percent = value
            aux.print(format('Whisper: offers %s%% under the price.', value))
        elseif what == 'round' and (arguments[3] == 'gold' or arguments[3] == 'silver' or arguments[3] == 'none') then
            data.whisper_round = arguments[3]
            aux.print('Whisper: offers are rounded down to ' .. (arguments[3] == 'none' and 'the copper' or 'whole ' .. arguments[3]) .. '.')
        elseif what == 'hours' and value and value >= 0 then
            data.whisper_hours = value
            aux.print(format('Whisper: a seller asked about an item needs Shift to be asked again for %s hours.', value))
        elseif what == 'min' and value and value >= 0 then
            data.whisper_min = value
            aux.print(format('Whisper: the button shows for prices from %sg.', value))
        elseif template and strlower(template) == 'reset' then
            data.whisper_template = nil
            aux.print('Whisper: the text is back to: ' .. buy_bar.WHISPER_TEMPLATE)
        elseif template and template ~= '' then
            data.whisper_template = template
            aux.print('Whisper: the text is now: ' .. template)
        else
            aux.print('Whisper seller [' .. status(data.whisper_button ~= false) .. ']')
            aux.print(format('- percent [%s%%] (the offer, under the price)', data.whisper_percent or 15))
            aux.print('- round [' .. (data.whisper_round or 'gold') .. '] (gold, silver or none)')
            aux.print(format('- hours [%s] (before a seller can be asked about an item again without Shift)', data.whisper_hours or 24))
            aux.print(format('- min [%sg] (the button shows from this price)', data.whisper_min or 0))
            aux.print('- template [' .. (data.whisper_template or buy_bar.WHISPER_TEMPLATE) .. ']')
            aux.print('  (%item, %offer, %price, %pct; template reset for the built-in text)')
            aux.print('/aux whisper on|off, percent <n>, round <gold|silver|none>, hours <n>, min <gold>, template <text>')
        end
    elseif arguments[1] == 'fullscan' and arguments[2] == 'early' then
        -- 0.9.2: a Full scan before the 15 minutes are up, to test whether Forever's server allows it
        if not info.auction_house_open() then
            aux.print('Open the auction house first.')
        else
            aux.start_full_scan(false, true)
        end
    elseif arguments[1] == 'sniper' and arguments[2] == 'priority' then
        -- 0.9.2 build 6: /aux sniper priority [add <links or names; separated>|remove <name>|clear]
        local sniper = require('aux.tabs.sniper')
        local action, rest = strmatch(command, '^%s*sniper%s+priority%s+(%a+)%s*(.-)%s*$')
        action = action and strlower(action)
        if action == 'add' then
            local added = sniper.priority_add(rest)
            aux.print(#added > 0 and ('Sniper priority: added ' .. table.concat(added, ', ') .. '.') or 'Sniper priority: nothing new to add.')
        elseif action == 'remove' then
            aux.print(sniper.priority_remove(rest) and ('Sniper priority: removed ' .. rest .. '.') or ('Sniper priority: ' .. rest .. ' is not on the list.'))
        elseif action == 'clear' then
            sniper.priority_clear()
            aux.print('Sniper priority: the list is empty.')
        else
            local names = sniper.priority_list()
            aux.print(format('Sniper priority (%d): %s', #names, #names > 0 and table.concat(names, ', ') or 'none. Add with /aux sniper priority add <item links or names; separated by ;>'))
            if not aux.account_data.sniper_watch then
                aux.print('It is used by the watch list, which is off: /aux sniper watch')
            end
        end
    elseif arguments[1] == 'debug' and arguments[2] == 'sniper' then
        for _, line in ipairs(require('aux.tabs.sniper').debug_report()) do
            aux.print(line)
        end
    elseif arguments[1] == 'price' then
        -- auxForever (0.5): /aux price <item link or exact name>
        local target = strmatch(command, '^%s*price%s+(.-)%s*$') or ''
        local item_id, suffix_id
        if strfind(target, 'item:', 1, true) then
            item_id, suffix_id = info.parse_link(target)
        elseif target ~= '' then
            -- a typed full name with its ending works too (0.8, review H-002, finding 6)
            item_id, suffix_id = info.split_ending(target), 0
        end
        if not item_id then
            aux.print('Usage: /aux price followed by an item link (Shift-click the item) or its exact name.')
        else
            local item_info = info.item(item_id)
            aux.print('Price data for ' .. (item_info and item_info.link or ('item ' .. item_id)) .. ':')
            local key = strfind(target, 'item:', 1, true) and info.link_price_key(target) or info.price_key(item_id, target)
            for _, line in ipairs(require('aux.core.history').report(key, function(amount) return money.to_string(amount, true) end)) do
                aux.print('  ' .. line)
            end
        end
    elseif arguments[1] == 'memory' then
        aux.print(memory_report())
        if arguments[2] == 'detail' then
            for _, line in ipairs(memory_detail()) do
                aux.print(line)
            end
        end
    elseif arguments[1] == 'debug' then
        aux.account_data.debug_timing = not aux.account_data.debug_timing
        aux.print('search timing log ' .. status(aux.account_data.debug_timing) .. (aux.account_data.debug_timing and ': a summary prints in chat after each search' or ''))
    elseif arguments[1] == 'ignore' and arguments[2] == 'owner' then
	    aux.account_data.ignore_owner = not aux.account_data.ignore_owner
        aux.print('ignore owner ' .. status(aux.account_data.ignore_owner))
    elseif arguments[1] == 'action' and arguments[2] == 'shortcuts' then
        aux.account_data.action_shortcuts = not aux.account_data.action_shortcuts
        aux.print('action shortcuts ' .. status(aux.account_data.action_shortcuts))
    elseif arguments[1] == 'post' and arguments[2] == 'full' and arguments[3] == 'scan' then
        aux.account_data.post_full_scan = not aux.account_data.post_full_scan
        aux.print('post full scan ' .. status(aux.account_data.post_full_scan))
    elseif arguments[1] == 'post' and arguments[2] == 'bid' then
        -- 0.8.2.2 (FB-052, joker2206): "on" turned it off, since only unit and stack were known and
        -- the help list showed it like an on/off switch. "on" means per unit (gear is one item per
        -- auction on Forever, so unit and stack are the same there); a word it does not know changes
        -- nothing and lists the choices.
        local choice = ({ on = 'unit', unit = 'unit', stack = 'stack', off = false })[strlower(arguments[3] or '')]
        if choice == nil then
            aux.print('post bid [' .. aux.color.blue(aux.account_data.post_bid or 'off') .. ']: type /aux post bid on, /aux post bid off, /aux post bid unit or /aux post bid stack')
        else
            aux.account_data.post_bid = choice or nil
            post.apply_bid_layout()
            aux.refresh_settings()
            aux.print('post bid ' .. aux.color.blue(aux.account_data.post_bid or 'off'))
        end
    elseif arguments[1] == 'buy' and arguments[2] == 'confirm' then
        -- 0.8.2.2 (FB-049): the same as the switch in Settings; on or off, or no word to switch it
        local word = strlower(arguments[3] or '')
        if word == 'on' or word == 'off' then
            aux.set_buy_confirm(word == 'on')
        else
            aux.set_buy_confirm(not aux.account_data.buy_confirm)
        end
        aux.print('buy confirm ' .. status(aux.account_data.buy_confirm) .. (aux.account_data.buy_confirm and ': Buy shows the price, a second click on Confirm buys' or ': one click on Buy buys'))
    elseif arguments[1] == 'buy' and arguments[2] == 'quantity' then
        -- 0.9 build 4 (FB-066, user_ivpyccljovcjne72): default Search buy bar quantity (1 or stack)
        local word = strlower(arguments[3] or '')
        if word == '1' or word == 'one' or word == 'single' then
            aux.set_buy_default('1')
        elseif word == 'stack' or word == 'max' or word == 'full' then
            aux.set_buy_default('stack')
        else
            aux.print('buy quantity [' .. aux.color.blue(aux.account_data.buy_default == 'stack' and 'stack' or '1') .. ']: type /aux buy quantity 1 or /aux buy quantity stack')
            return
        end
        aux.print('buy quantity ' .. aux.color.blue(aux.account_data.buy_default == 'stack' and 'stack' or '1') .. (aux.account_data.buy_default == 'stack' and ': Search buy bar starts at a full stack' or ': Search buy bar starts at 1'))
    elseif arguments[1] == 'right' and arguments[2] == 'click' and arguments[3] == 'post' then
        -- 0.9 (FB-062, rokstar8872, deep_structure): right-click bag item always opens Post
        local word = strlower(arguments[4] or '')
        if word == 'on' or word == 'off' then
            aux.set_right_click_post(word == 'on')
        else
            aux.set_right_click_post(not aux.account_data.right_click_post)
        end
        aux.print('right click post ' .. status(aux.account_data.right_click_post) .. (aux.account_data.right_click_post and ': right-clicking a bag item always opens Post' or ': right-clicking a bag item uses the current tab'))
    elseif arguments[1] == 'auto' and arguments[2] == 'scan' then
        -- 0.9 (FB-032, Chawitsch): auto Full scan when the auction house opens
        local word = strlower(arguments[3] or '')
        if word == 'on' or word == 'off' then
            aux.set_auto_full_scan(word == 'on')
        else
            aux.set_auto_full_scan(not aux.account_data.auto_full_scan)
        end
        aux.print('auto scan ' .. status(aux.account_data.auto_full_scan) .. (aux.account_data.auto_full_scan and ': starts a Full scan when the auction house opens, and again each time the cooldown is over while it is open' or ''))
    elseif arguments[1] == 'crafting' and arguments[2] == 'cost' then
        -- 0.9 (FB-061, LLanwrst): show or hide the Professions Materials / profit line
        local word = strlower(arguments[3] or '')
        if word == 'on' or word == 'off' then
            aux.set_crafting_cost(word == 'on')
        else
            aux.set_crafting_cost(not aux.account_data.crafting_cost)
        end
        aux.print('crafting cost ' .. status(aux.account_data.crafting_cost))
    elseif arguments[1] == 'post' and arguments[2] == 'duration' and post_duration_code(arguments[3]) then
        -- Forever: accepts the hours of the auction house's options (e.g. 12, 24, 48)
        aux.account_data.post_duration = post_duration_code(arguments[3])
        aux.refresh_settings()
        aux.print('post duration ' .. aux.color.blue(info.duration_hours(aux.account_data.post_duration) .. 'h'))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'value' then
	    tooltip_settings.value = not tooltip_settings.value
        aux.refresh_settings()
        aux.print('tooltip value ' .. status(tooltip_settings.value))
    elseif arguments[1] == 'tooltip' and (arguments[2] == 'percent' or arguments[2] == 'usually') then
	    tooltip_settings.usually = not tooltip_settings.usually
        aux.refresh_settings()
        aux.print('tooltip percent of usual ' .. status(tooltip_settings.usually))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'crate' then
	    tooltip_settings.crate = not tooltip_settings.crate
        aux.refresh_settings()
        aux.print('tooltip crate ' .. status(tooltip_settings.crate))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'stack' then
        -- 0.9 (FB-058, jebbush; Tyler): full stack prices by default, hold Shift for 1 item
        local word = strlower(arguments[3] or '')
        if word == 'on' or word == 'off' then
            tooltip_settings.stack = word == 'on'
        else
            tooltip_settings.stack = not tooltip_settings.stack
        end
        aux.refresh_settings()
        aux.print('tooltip stack ' .. status(tooltip_settings.stack) .. (tooltip_settings.stack and ': full stack by default, hold Shift for 1 item' or ': 1 item by default, hold Shift for the stack'))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'bought' then
	    tooltip_settings.bought = not tooltip_settings.bought
        aux.refresh_settings()
        aux.print('tooltip last bought ' .. status(tooltip_settings.bought))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'daily' then
	    tooltip_settings.daily = not tooltip_settings.daily
        aux.refresh_settings()
        aux.print('tooltip daily ' .. status(tooltip_settings.daily))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'merchant' and arguments[3] == 'buy' then
	    tooltip_settings.merchant_buy = not tooltip_settings.merchant_buy
        aux.refresh_settings()
        aux.print('tooltip merchant buy ' .. status(tooltip_settings.merchant_buy))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'merchant' and arguments[3] == 'sell' then
	    tooltip_settings.merchant_sell = not tooltip_settings.merchant_sell
        aux.refresh_settings()
        aux.print('tooltip merchant sell ' .. status(tooltip_settings.merchant_sell))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'disenchant' and arguments[3] == 'value' then
	    tooltip_settings.disenchant_value = not tooltip_settings.disenchant_value
        aux.refresh_settings()
        aux.print('tooltip disenchant value ' .. status(tooltip_settings.disenchant_value))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'disenchant' and arguments[3] == 'distribution' then
	    tooltip_settings.disenchant_distribution = not tooltip_settings.disenchant_distribution
        aux.refresh_settings()
        aux.print('tooltip disenchant distribution ' .. status(tooltip_settings.disenchant_distribution))
    elseif arguments[1] == 'tooltip' and arguments[2] == 'money'  and arguments[3] == 'icons' then
	    tooltip_settings.money_icons = not tooltip_settings.money_icons
        aux.refresh_settings()
        aux.print('tooltip money icons ' .. status(tooltip_settings.money_icons))
    elseif arguments[1] == 'clear' and arguments[2] == 'item' and arguments[3] == 'cache' then
	    aux.clear_item_cache()
    elseif arguments[1] == 'opacity' and tonumber(arguments[2]) then
        aux.set_background_opacity(tonumber(arguments[2]) / 100)
        aux.print('background opacity ' .. aux.color.blue(floor(aux.account_data.background_opacity * 100 + .5) .. '%') .. ' (50% to 100%)')
    elseif arguments[1] == 'undercut' then
        if arguments[2] == 'on' or arguments[2] == 'off' then
            post.set_undercut_mode(arguments[2] == 'on')
        end
        -- E6 in docs/forever-auction-house.md: said of the modern auction house, not yet seen on Forever
        aux.print('Undercutting on Forever: on the modern auction house, the newest of several listings at one price is said to sell first. This is not yet confirmed on Forever.')
        aux.print('If it holds, posting at the cheapest price sells just as fast as going below it, and keeps prices from sliding.')
        aux.print('auxForever matches the cheapest price by default. Undercut mode (the goblin on the Post tab) goes one step below it.')
        aux.print('For gear, buyers pick the listing themselves.')
        aux.print('Undercut mode [' .. status(aux.account_data.post_undercut) .. '] - /aux undercut on|off (it starts off each time the auction house opens)')
    elseif arguments[1] == 'clear' and arguments[2] == 'post' then
        aux.clear_post_data()
	else
		aux.print('Usage:')
        aux.print('- settings (open Options > AddOns > auxForever; aliases: config, options)')
        aux.print('- scale [' .. aux.color.blue(aux.account_data.scale) .. ']')
		aux.print('- ignore owner [' .. status(aux.account_data.ignore_owner) .. ']')
        aux.print('- action shortcuts [' .. status(aux.account_data.action_shortcuts) .. ']')
        aux.print('- post full scan [' .. status(aux.account_data.post_full_scan) .. ']')
        aux.print('- post bid [' .. aux.color.blue(aux.account_data.post_bid or 'off') .. '] (on, off, unit or stack)')
        aux.print('- buy confirm [' .. status(aux.account_data.buy_confirm) .. ']')
        aux.print('- buy quantity [' .. aux.color.blue(aux.account_data.buy_default == 'stack' and 'stack' or '1') .. '] (1 or stack)')
        aux.print('- right click post [' .. status(aux.account_data.right_click_post) .. ']')
        aux.print('- auto scan [' .. status(aux.account_data.auto_full_scan) .. ']')
        aux.print('- crafting cost [' .. status(aux.account_data.crafting_cost) .. ']')
        aux.print('- post duration [' .. aux.color.blue(info.duration_hours(aux.account_data.post_duration) .. 'h') .. ']')
        aux.print('- undercut [' .. status(aux.account_data.post_undercut) .. ']')
        aux.print('- sniper watch [' .. status(aux.account_data.sniper_watch) .. '] (between full rounds, only items that can be a deal)')
        aux.print('- sniper early [' .. status(aux.account_data.sniper_early) .. '] (check deals while the item list arrives)')
        aux.print('- sniper quick [' .. status(aux.account_data.sniper_quick) .. '] (list trade good deals unchecked, read on click)')
        aux.print('- sniper bids [' .. status(aux.account_data.sniper_bids) .. '] (also list bids that are a deal, ending within 2 hours)')
        aux.print('- sniper copies [' .. status(aux.account_data.sniper_copies) .. '] (a row for every auction of an item that is a deal, not only the cheapest)')
        aux.print('- sniper priority [' .. aux.color.blue(#require('aux.tabs.sniper').priority_list() .. ' items') .. '] (add, remove, clear: asked about first by the watch list)')
        aux.print('- opacity [' .. aux.color.blue(floor(aux.account_data.background_opacity * 100 + .5) .. '%') .. ']')
		aux.print('- tooltip value [' .. status(tooltip_settings.value) .. ']')
		aux.print('- tooltip percent [' .. status(tooltip_settings.usually) .. ']')
		aux.print('- tooltip daily [' .. status(tooltip_settings.daily) .. ']')
		aux.print('- tooltip bought [' .. status(tooltip_settings.bought) .. '] (what you last paid at the auction house)')
		aux.print('- tooltip crate [' .. status(tooltip_settings.crate) .. ']')
		aux.print('- tooltip stack [' .. status(tooltip_settings.stack) .. ']')
		aux.print('- tooltip merchant buy [' .. status(tooltip_settings.merchant_buy) .. ']')
		aux.print('- tooltip merchant sell [' .. status(tooltip_settings.merchant_sell) .. ']')
		aux.print('- tooltip disenchant value [' .. status(tooltip_settings.disenchant_value) .. ']')
		aux.print('- tooltip disenchant distribution [' .. status(tooltip_settings.disenchant_distribution) .. ']')
        aux.print('- tooltip money icons [' .. status(tooltip_settings.money_icons) .. ']')
		aux.print('- clear item cache')
		aux.print('- debug [' .. status(aux.account_data.debug_timing) .. '] (search timing log)')
		aux.print('- debug list (times the item list of the whole auction house)')
		aux.print('- debug sniper (why the Sniper turned items down)')
		aux.print('- fullscan early (test: a Full scan before the 15 minutes are up)')
		aux.print('- whisper (Whisper seller: the offer percent and text)')
		aux.print('- debug keys (tries the one-request price check with your auctions)')
		aux.print('- memory (how much memory aux uses)')
		aux.print('- price <item> (what aux has recorded for an item)')
        aux.print('- clear post')
    end
end

function post_duration_code(hours)
    for code = 1, 3 do
        if tostring(info.duration_hours(code)) == hours then
            return code
        end
    end
end
