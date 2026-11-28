-- Respawn: tells the mod which gold nuggets the local player picked up, so a respawn can bring them back.
local ew_rs_item_pickup = item_pickup
function item_pickup(entity_item, entity_who_picked, item_name)
    local x, y = EntityGetTransform(entity_item)
    local temporary = EntityGetFirstComponentIncludingDisabled(entity_item, "LifetimeComponent") ~= nil
    CrossCall("ew_rs_gold", EntityGetFilename(entity_item), x, y, entity_who_picked, temporary)
    ew_rs_item_pickup(entity_item, entity_who_picked, item_name)
end
