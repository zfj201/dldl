-- Runtime adapter for the live 登神长阶 Lua module.
local M = {}

function M.bind(Gameplay, installed)
    local patches = {}
    local function patch(obj, name, wrapper)
        if not obj or type(obj[name]) ~= 'function' then return end
        local p = {obj = obj, name = name, old = rawget(obj, name)}
        p.new = wrapper(p.old)
        obj[name] = p.new
        patches[#patches + 1] = p
    end
    local function restore()
        for i = #patches, 1, -1 do
            local p = patches[i]
            if rawget(p.obj, p.name) == p.new then rawset(p.obj, p.name, p.old) end
        end
        if installed.gameplay_climb and installed.gameplay_climb.planner == Gameplay then
            installed.gameplay_climb.planner = nil
        end
    end

    local old_planner = rawget(_G, 'GameplayClimbAutoPlanner')
    rawset(_G, 'GameplayClimbAutoPlanner', Gameplay)

    -- 官方客户端默认从第一个倍率开始。保留用户已经选过的倍率，
    -- 只把首次打开时的默认倍率改为 10 次。
    patch(rawget(_G, 'GameplayModel'), 'getSoulRingSelectIndex', function(old)
        return function(self, ...)
            local selected = rawget(self, '_soulRingSelectIndex')
            if selected == nil then return Gameplay.DEFAULT_SEARCH_INDEX end
            return old(self, ...)
        end
    end)

    installed.gameplay_climb = {
        planner = Gameplay,
        default_search_num = Gameplay.DEFAULT_SEARCH_NUM,
        default_search_index = Gameplay.DEFAULT_SEARCH_INDEX,
    }
    local old_detach = installed.detach
    installed.detach = function()
        restore()
        if rawget(_G, 'GameplayClimbAutoPlanner') == Gameplay then rawset(_G, 'GameplayClimbAutoPlanner', old_planner) end
        old_detach()
    end
    return installed.gameplay_climb
end

return M
