-- Pure planner and defaults for the live 登神长阶 client module.
local M = {
    DEFAULT_SEARCH_NUM = 10,
    DEFAULT_SEARCH_INDEX = 3,
}

local POWER_BASE = 1000
local POWER_TYPE_RATIO = 2
local SEGMENT_FLOOR_STEP = 5

local function value(tbl, key)
    if not tbl or key == nil then return nil end
    return tbl[key] ~= nil and tbl[key] or tbl[tostring(key)]
end

local function eventType(event_id, cfg)
    local all = cfg and cfg.data_evt_all or ClimbGodData.data_evt_all
    local item = value(all, event_id)
    return tonumber(item and item.event_type) or 0
end

local function linked(from_id, to_id, cfg)
    local stages = cfg and cfg.data_floor_stage or ClimbGodData.data_floor_stage
    local from_cfg, to_cfg = value(stages, from_id), value(stages, to_id)
    if not from_cfg or not to_cfg then return false end
    for _, a in ipairs(from_cfg.cell_list or {}) do
        for _, b in ipairs(to_cfg.cell_list or {}) do
            if a == b then return true end
        end
    end
    return false
end

local function node(floor, clod, cfg)
    local event_id = tonumber(clod.event_id) or 0
    local evt_type = eventType(event_id, cfg)
    if evt_type == 0 and event_id >= 1 and event_id <= 5 then evt_type = event_id end
    return {
        floor = floor,
        clod_id = tonumber(clod.clod_id) or 0,
        event_id = event_id,
        event_power = tonumber(clod.event_power) or 0,
        power_type = tonumber(clod.power_type) or 0,
        evt_type = evt_type,
    }
end

local function nextState(item, power)
    local amount = item.event_power
    if item.power_type == POWER_TYPE_RATIO then
        amount = math.ceil(power * amount / POWER_BASE)
    end
    if item.evt_type == GameplayConst.GameClimbEvtType.Medicine then
        return power + amount, 0, 0, amount, false
    end
    if item.evt_type == GameplayConst.GameClimbEvtType.Trap then
        local next_power = math.max(0, power - amount)
        return next_power, 0, amount, 0, true
    end
    return power, amount, 0, 0, false
end

local function better(a, b)
    if not a or #a.path == 0 then return false end
    if not b or #b.path == 0 then return true end

    -- The activity ranks by floor. A route that reaches a higher floor wins
    -- even when it has an unavoidable trap on the way.
    if a.end_floor ~= b.end_floor then return a.end_floor > b.end_floor end

    -- Preserve long-term progression at equal height. Bosses and accumulated
    -- enemy value represent rewards gained on the route.
    if a.bosses ~= b.bosses then return a.bosses > b.bosses end
    if a.final_power ~= b.final_power then return a.final_power > b.final_power end
    if a.exp ~= b.exp then return a.exp > b.exp end

    -- These are risk tie-breakers only. A trap is allowed when it buys a better
    -- reachable height, boss reward, or future soul-power state.
    if a.trap_loss ~= b.trap_loss then return a.trap_loss < b.trap_loss end
    if a.traps ~= b.traps then return a.traps < b.traps end
    return #a.path > #b.path
end

local function terminal(floor, power, exp, bosses, trap_loss, traps)
    return {
        path = {},
        end_floor = floor,
        final_power = power,
        exp = exp,
        bosses = bosses,
        trap_loss = trap_loss,
        traps = traps,
    }
end

local function search(floor, clod_id, power, exp, bosses, trap_loss, traps, target, floors, cfg)
    if floor >= target then
        return terminal(floor, power, exp, bosses, trap_loss, traps)
    end

    local next_floor = floors[floor + 1]
    if not next_floor or not next_floor.clod_list then
        return terminal(floor, power, exp, bosses, trap_loss, traps)
    end

    local best
    for _, raw in ipairs(next_floor.clod_list) do
        local item = node(floor + 1, raw, cfg)
        if item.evt_type ~= 0 and (clod_id == 0 or linked(clod_id, item.clod_id, cfg)) then
            -- An enemy that cannot be defeated is not a route. Including it as
            -- a blocked prefix can make a fake path look profitable later.
            local can_pass = not GameplayConst.isEnemyEvt(item.evt_type) or power > item.event_power
            if can_pass then
                local next_power, add_exp, add_trap_loss, _, is_trap = nextState(item, power)
                local add_boss = item.evt_type == GameplayConst.GameClimbEvtType.EnemyLeader and 1 or 0
                local sub = search(item.floor, item.clod_id, next_power,
                    exp + add_exp, bosses + add_boss, trap_loss + add_trap_loss,
                    traps + (is_trap and 1 or 0), target, floors, cfg)
                local candidate = {
                    path = {item},
                    end_floor = sub.end_floor,
                    final_power = sub.final_power,
                    exp = sub.exp,
                    bosses = sub.bosses,
                    trap_loss = sub.trap_loss,
                    traps = sub.traps,
                }
                for _, child in ipairs(sub.path) do candidate.path[#candidate.path + 1] = child end
                if better(candidate, best) then best = candidate end
            end
        end
    end

    return best or terminal(floor, power, exp, bosses, trap_loss, traps)
end

function M.buildPlan(climb_info, floor_list, cfg)
    if not climb_info or not floor_list then return nil end
    local current_floor = tonumber(climb_info.floor) or 0
    local current_clod = tonumber(climb_info.clod_id) or 0
    local current_power = tonumber(climb_info.power or climb_info.combat_power or climb_info.fight) or 0
    local floors, max_floor = {}, current_floor
    for _, item in ipairs(floor_list) do
        local floor = tonumber(item.floor) or 0
        floors[floor] = item
        if floor > max_floor then max_floor = floor end
    end
    if max_floor <= current_floor then return nil end

    -- Plan a short visible segment, then replan after the server confirms one
    -- ordinary climb step. This keeps the decision local to the current map.
    local step = tonumber(cfg and cfg.segment_step) or SEGMENT_FLOOR_STEP
    if step <= 0 then step = SEGMENT_FLOOR_STEP end
    local target = math.floor(current_floor / step) * step + step
    if target > max_floor then target = max_floor end
    local plan = search(current_floor, current_clod, current_power, 0, 0, 0, 0,
        target, floors, cfg)
    if not plan or #plan.path == 0 then return nil end
    plan.target_floor = target
    return plan
end

return M
