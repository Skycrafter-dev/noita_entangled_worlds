-- World rollback for the respawn system.
--
-- When a player respawns at their last Holy Mountain snapshot, the things *they* did to the world since that
-- snapshot are undone as well (terrain and liquids are not):
--   * items they picked up go back where they were lying (shop items back on the shelf, with their price),
--   * chests they opened come back (with the same loot seed), and the loot that is still lying around goes,
--   * gold nuggets they picked up reappear,
--   * enemies they killed are respawned where they died (by whichever peer owned the enemy),
--   * items that came back with them (because they are in the snapshot) but that they had dropped, thrown or
--     given to someone are removed from the world / the other player's inventory, so nothing is duplicated.
--
-- Duplicates are found through "life tokens": every item a player carries is marked with a component naming
-- that player and their current token. A new token is issued on every snapshot and every respawn. When a
-- player dies their current token is invalidated on every peer, and every peer removes items carrying it that
-- it owns (on the ground or in its own player's inventory) - now, and whenever such an item gets loaded later.

local rpc = net.new_rpc_namespace()

local module = {}

local KEY_TOKEN = "ew_rs_token"
local KEY_TOKEN_COUNTER = "ew_rs_token_counter"
local KEY_INVALID = "ew_rs_invalid"

local MARK_TAG = "ew_rs_marked"
local MARK_PREFIX = "ew_rsm_"

-- Tags that (between them) every pickable item has.
local ITEM_TAGS = { "item_pickup", "wand", "card_action", "potion", "item_physics" }
local SCAN_RADIUS = 160
-- An item that shows up in our inventory counts as picked up from the world if we saw it lying around this
-- recently.
local SEEN_RECENTLY = 30
local CHEST_LOOT_WINDOW = 90
local CHEST_LOOT_RADIUS = 96

-- Since the last snapshot (local player only):
local picked = {} -- { blob, world_state, x, y, gid, ent }
local chests = {} -- { file, x, y, rx, ry, frame, before, loot_gids, loot_ents }
local gold = {} -- { file, x, y }
-- Since each player's last snapshot, enemies they killed that this peer owned: kills[peer_id] = { {file, x, y} }
local kills = {}

local world_seen = {} -- entity -> { x, y, frame, gid, blob }
local prev_inventory = nil

local invalid = nil

local function load_invalid()
    if invalid ~= nil then
        return
    end
    invalid = {}
    for key in string.gmatch(GlobalsGetValue(KEY_INVALID, ""), "[^,]+") do
        invalid[key] = true
    end
end

local function add_invalid(peer_id, token)
    load_invalid()
    local key = peer_id .. "|" .. token
    if not invalid[key] then
        invalid[key] = true
        GlobalsSetValue(KEY_INVALID, GlobalsGetValue(KEY_INVALID, "") .. "," .. key)
    end
end

local function new_token()
    local n = (tonumber(GlobalsGetValue(KEY_TOKEN_COUNTER, "0")) or 0) + 1
    GlobalsSetValue(KEY_TOKEN_COUNTER, tostring(n))
    local token = tostring(n) .. "_" .. tostring(GameGetFrameNum())
    GlobalsSetValue(KEY_TOKEN, token)
    return token
end

local function live_token()
    return GlobalsGetValue(KEY_TOKEN, "")
end

local function get_var(ent, name)
    for _, v in ipairs(EntityGetComponentIncludingDisabled(ent, "VariableStorageComponent") or {}) do
        if ComponentGetValue2(v, "name") == name then
            return v
        end
    end
end

local function get_gid(ent)
    local var = get_var(ent, "ew_gid_lid")
    if var ~= nil then
        return ComponentGetValue2(var, "value_string")
    end
end

-- Entities that aren't tracked by entity sync yet are ours too.
local function owned_locally(ent)
    local var = get_var(ent, "ew_gid_lid")
    return var == nil or ComponentGetValue2(var, "value_bool")
end

local function get_mark(ent)
    local var = get_var(ent, MARK_PREFIX .. ctx.my_id)
    if var ~= nil then
        return ComponentGetValue2(var, "value_string")
    end
end

local function mark_recursive(ent, token)
    local name = MARK_PREFIX .. ctx.my_id
    local var = get_var(ent, name)
    if var == nil then
        EntityAddComponent2(ent, "VariableStorageComponent", { name = name, value_string = token })
    else
        ComponentSetValue2(var, "value_string", token)
    end
    EntityAddTag(ent, MARK_TAG)
    for _, child in ipairs(EntityGetAllChildren(ent) or {}) do
        if EntityGetFirstComponentIncludingDisabled(child, "ItemComponent") ~= nil then
            mark_recursive(child, token)
        end
    end
end

local function top_level_items(player)
    local items = {}
    for _, child in ipairs(EntityGetAllChildren(player) or {}) do
        local name = EntityGetName(child)
        if name == "inventory_quick" or name == "inventory_full" then
            for _, item in ipairs(EntityGetAllChildren(child) or {}) do
                items[item] = true
            end
        end
    end
    return items
end

-- Mark everything the local player carries with a fresh token. Called on snapshot and after respawn.
function module.mark_inventory(player)
    local token = new_token()
    for item, _ in pairs(top_level_items(player)) do
        mark_recursive(item, token)
    end
    prev_inventory = top_level_items(player)
end

local function marked_invalid(ent)
    for _, v in ipairs(EntityGetComponentIncludingDisabled(ent, "VariableStorageComponent") or {}) do
        local name = ComponentGetValue2(v, "name")
        if string.sub(name, 1, #MARK_PREFIX) == MARK_PREFIX then
            local key = string.sub(name, #MARK_PREFIX + 1) .. "|" .. ComponentGetValue2(v, "value_string")
            if invalid[key] then
                return true
            end
        end
    end
    return false
end

local function purge()
    load_invalid()
    if next(invalid) == nil then
        return
    end
    local my_player = ctx.my_player.entity
    for _, ent in ipairs(EntityGetWithTag(MARK_TAG) or {}) do
        if EntityGetIsAlive(ent) and marked_invalid(ent) then
            local root = EntityGetRootEntity(ent)
            if root == ent then
                if owned_locally(ent) then
                    EntityKill(ent)
                end
            elseif root == my_player then
                local parent_name = EntityGetName(EntityGetParent(ent))
                if parent_name == "inventory_quick" or parent_name == "inventory_full" then
                    EntityKill(ent)
                end
            end
        end
    end
end

local function remove_sync_marks(ent)
    EntityRemoveTag(ent, "ew_des")
    local var = get_var(ent, "ew_gid_lid")
    if var ~= nil then
        EntityRemoveComponent(ent, var)
    end
end

local function put_in_world(ent)
    EntitySetComponentsWithTagEnabled(ent, "enabled_in_hand", false)
    EntitySetComponentsWithTagEnabled(ent, "enabled_in_inventory", false)
    EntitySetComponentsWithTagEnabled(ent, "enabled_in_world", true)
    for _, com in ipairs(EntityGetAllComponents(ent) or {}) do
        if ComponentHasTag(com, "ew_remove_on_send") then
            EntityRemoveComponent(ent, com)
        end
    end
end

local function is_gold_nugget(ent)
    return EntityHasTag(ent, "gold_nugget")
end

local function items_near(x, y, radius, include_gold)
    local found = {}
    for _, tag in ipairs(ITEM_TAGS) do
        for _, ent in ipairs(EntityGetInRadiusWithTag(x, y, radius, tag) or {}) do
            if
                EntityGetRootEntity(ent) == ent
                and (include_gold or not is_gold_nugget(ent))
                and EntityGetFirstComponentIncludingDisabled(ent, "ItemComponent") ~= nil
            then
                found[ent] = true
            end
        end
    end
    return found
end

local function scan_world(px, py)
    local frame = GameGetFrameNum()
    for ent, _ in pairs(items_near(px, py, SCAN_RADIUS, false)) do
        local info = world_seen[ent]
        if info == nil then
            info = {}
            world_seen[ent] = info
            -- Buying strips everything tagged shop_cost (price, label), so shop items are saved as they sit.
            local cost = EntityGetFirstComponentIncludingDisabled(ent, "ItemCostComponent")
            if cost ~= nil then
                info.blob = util.serialize_entity(ent)
                info.cost = ComponentGetValue2(cost, "cost")
            end
        end
        info.x, info.y = EntityGetTransform(ent)
        info.frame = frame
        info.gid = get_gid(ent)
    end
    if frame % 60 == 0 then
        for ent, info in pairs(world_seen) do
            if frame - info.frame > 120 then
                world_seen[ent] = nil
            end
        end
    end
end

local function detect_pickups(player)
    local current = top_level_items(player)
    if prev_inventory == nil then
        prev_inventory = current
        return
    end
    local token = live_token()
    local frame = GameGetFrameNum()
    for item, _ in pairs(current) do
        if not prev_inventory[item] then
            local info = world_seen[item]
            if info ~= nil and frame - info.frame <= SEEN_RECENTLY and get_mark(item) ~= token then
                -- Serialized before marking, so the copy that goes back into the world isn't marked as ours.
                table.insert(picked, {
                    blob = info.blob or util.serialize_entity(item),
                    world_state = info.blob ~= nil,
                    x = info.x,
                    y = info.y,
                    gid = info.gid,
                    ent = item,
                    cost = info.cost,
                })
            end
            if token ~= "" then
                mark_recursive(item, token)
            end
        end
    end
    prev_inventory = current
end

local function watch_chest_loot()
    local frame = GameGetFrameNum()
    local token = live_token()
    for _, chest in ipairs(chests) do
        if frame - chest.frame <= CHEST_LOOT_WINDOW then
            for ent, _ in pairs(items_near(chest.x, chest.y, CHEST_LOOT_RADIUS, true)) do
                if not chest.before[ent] and get_mark(ent) ~= token then
                    chest.loot_ents[ent] = true
                    local gid = get_gid(ent)
                    if gid ~= nil then
                        chest.loot_gids[gid] = true
                    end
                end
            end
        end
    end
end

local last_purge = 0

function module.update(player)
    local frame = GameGetFrameNum()
    if frame % 3 == 0 then
        local x, y = EntityGetTransform(player)
        scan_world(x, y)
        detect_pickups(player)
        watch_chest_loot()
    end
    if frame - last_purge >= 60 then
        last_purge = frame
        purge()
    end
end

-- New snapshot: everything since the last one is now kept.
function module.on_snapshot(player)
    picked = {}
    chests = {}
    gold = {}
    module.mark_inventory(player)
end

local function chest_loot_of_restored_chests()
    local gids, ents = {}, {}
    for _, chest in ipairs(chests) do
        for gid, _ in pairs(chest.loot_gids) do
            gids[gid] = true
        end
        for ent, _ in pairs(chest.loot_ents) do
            ents[ent] = true
        end
    end
    return gids, ents
end

-- Called on the local player's peer after their entity was replaced by the snapshot.
function module.on_restore(new_player)
    local dead_token = live_token()
    module.mark_inventory(new_player)

    local loot_gids, loot_ents = chest_loot_of_restored_chests()

    local refund = 0
    for _, entry in ipairs(picked) do
        refund = refund + (entry.cost or 0)
        -- Loot of a chest that is coming back would just drop out of it again.
        if not ((entry.gid ~= nil and loot_gids[entry.gid]) or loot_ents[entry.ent]) then
            local ent = util.deserialize_entity(entry.blob, entry.x, entry.y)
            remove_sync_marks(ent)
            if not entry.world_state then
                put_in_world(ent)
            end
        end
    end

    local gid_list = {}
    for gid, _ in pairs(loot_gids) do
        table.insert(gid_list, gid)
    end
    if #gid_list ~= 0 then
        rpc.kill_owned_gids(gid_list)
    end
    for ent, _ in pairs(loot_ents) do
        if EntityGetIsAlive(ent) and EntityGetRootEntity(ent) == ent and owned_locally(ent) then
            EntityKill(ent)
        end
    end
    -- With shared gold the wallet isn't rolled back, so what went back on the shelf is refunded.
    if ctx.proxy_opt.share_gold and refund > 0 then
        local wallet = EntityGetFirstComponentIncludingDisabled(new_player, "WalletComponent")
        if wallet ~= nil then
            ComponentSetValue2(wallet, "money", ComponentGetValue2(wallet, "money") + refund)
        end
    end

    for _, chest in ipairs(chests) do
        if chest.file ~= "" then
            local ent = EntityLoad(chest.file, chest.x, chest.y)
            local seed = EntityGetFirstComponentIncludingDisabled(ent, "PositionSeedComponent")
            if seed ~= nil and chest.rx ~= -1 then
                ComponentSetValue2(seed, "pos_x", chest.rx)
                ComponentSetValue2(seed, "pos_y", chest.ry)
            end
        end
    end

    for _, nugget in ipairs(gold) do
        if nugget.file ~= "" then
            EntityLoad(nugget.file, nugget.x, nugget.y)
        end
    end

    picked = {}
    chests = {}
    gold = {}

    if dead_token ~= "" then
        rpc.world_rollback(dead_token)
    end
end

-- Called (on every peer) when a player takes a snapshot.
function module.on_peer_snapshot(peer_id)
    kills[peer_id] = nil
end

util.add_cross_call("ew_rs_gold", function(file, x, y, who, temporary)
    -- Gold that despawns on its own (dropped by enemies and chests) isn't brought back.
    if who == ctx.my_player.entity and not temporary then
        table.insert(gold, { file = file, x = x, y = y })
    end
end)

util.add_cross_call("ew_rs_chest", function(chest, who)
    if who ~= ctx.my_player.entity or not EntityGetIsAlive(chest) then
        return
    end
    local x, y = EntityGetTransform(chest)
    local rx, ry = -1, -1
    local seed = EntityGetFirstComponentIncludingDisabled(chest, "PositionSeedComponent")
    if seed ~= nil then
        rx = ComponentGetValue2(seed, "pos_x")
        ry = ComponentGetValue2(seed, "pos_y")
    end
    table.insert(chests, {
        file = EntityGetFilename(chest),
        x = x,
        y = y,
        rx = rx,
        ry = ry,
        frame = GameGetFrameNum(),
        before = items_near(x, y, CHEST_LOOT_RADIUS, true),
        loot_gids = {},
        loot_ents = {},
    })
end)

util.add_cross_call("ew_rs_death", function(ent, x, y, file, responsible)
    if ent == nil or not EntityGetIsAlive(ent) or not EntityHasTag(ent, "enemy") or not owned_locally(ent) then
        return
    end
    local tags = EntityGetTags(ent) or ""
    if
        string.find(tags, "boss")
        or string.find(tags, "ew_unique")
        or string.find(tags, "player_unit")
        or string.find(tags, "ew_peer")
        or string.find(tags, "polymorphed")
    then
        return
    end
    if responsible == nil or responsible == 0 then
        return
    end
    local player_data = player_fns.get_player_data_by_local_entity_id(responsible)
    if player_data == nil then
        return
    end
    local list = kills[player_data.peer_id]
    if list == nil then
        list = {}
        kills[player_data.peer_id] = list
    end
    table.insert(list, { file = file, x = x, y = y })
end)

rpc.opts_everywhere()
rpc.opts_reliable()
function rpc.world_rollback(dead_token)
    local peer_id = ctx.rpc_peer_id
    for _, kill in ipairs(kills[peer_id] or {}) do
        if kill.file ~= "" then
            EntityLoad(kill.file, kill.x, kill.y)
        end
    end
    kills[peer_id] = nil
    add_invalid(peer_id, dead_token)
    purge()
end

rpc.opts_everywhere()
rpc.opts_reliable()
function rpc.kill_owned_gids(gids)
    for _, gid in ipairs(gids) do
        local ent = ewext.find_by_gid(gid)
        if ent ~= nil and EntityGetIsAlive(ent) and EntityGetRootEntity(ent) == ent and owned_locally(ent) then
            EntityKill(ent)
        end
    end
end

return module
