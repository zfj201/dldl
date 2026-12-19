-- Runtime adapter and limited-activity task for 登神长阶.
-- Keep a dedicated row ID. Herb uses -2101768 in the same limited-activity category.
local M = {TYPE = -2101770, POS = -2101767}
local reasons = {
    connection_unavailable = '连接不可用',
    not_open = '活动未开放或已结束',
    activity_data_timeout = '活动数据加载超时',
    search_timeout = '魂兽探索响应超时',
    search_result_unconfirmed = '魂兽探索结果待确认',
    climb_data_timeout = '攀登地图加载超时',
    no_path = '当前没有可执行的攀登路径',
    climb_step_rejected = '攀登请求被服务器拒绝',
    climb_result_timeout = '攀登结果确认超时',
    runtime_error = '执行异常',
    cancelled = '已中断',
}

function M.bind(Gameplay, installed)
    local controller = GameplayController:getInstance()
    local model = controller:getModel()
    local helper = OneKeyBurdenController:getInstance()
    local user_default = cc.UserDefault:getInstance()
    local clock = GlobalTimeTicket:getInstance()
    local global_event = GlobalEvent:getInstance()
    local patches = {}
    local window
    local timer
    local active
    local row = {
        id = M.POS,
        title = '登神长阶·魂兽探索与长期最优攀登',
        is_title = true,
        is_single_select = true,
        option_list = {{'开启', TRUE}, {'关闭', FALSE}},
        default_option = FALSE,
    }

    local function now()
        return GameNet:getInstance():getTime()
    end

    local function roleKey()
        local role = RoleController:getInstance():getRoleVo()
        if not role or not role.rid or not role.srv_id then return nil end
        return tostring(role.srv_id) .. ':' .. tostring(role.rid)
    end

    local function enabledKey()
        return 'dldl_gameplay_climb_v1:' .. assert(roleKey()) .. ':enabled'
    end

    local function stopTimer()
        if timer then
            clock:remove(timer)
            timer = nil
        end
    end

    local function restoreSkipAnim()
        if active and active.old_skip_anim ~= nil then
            model:setSkipAnim(active.old_skip_anim)
            active.old_skip_anim = nil
        end
    end

    local function finish(status, reason)
        local a = active
        if not a then return end
        stopTimer()
        restoreSkipAnim()
        active = nil
        if a.done then
            a.status = status
            a.reason = reason
            a.done(a)
        end
    end

    local function safe(fn)
        local ok, err = pcall(fn)
        if not ok then
            print('[dldl_gameplay_climb] ' .. tostring(err))
            finish('error', 'runtime_error')
        end
    end

    local function patch(obj, name, wrapper)
        if not obj or type(obj[name]) ~= 'function' then return end
        -- The game keeps many controller methods on a base class. Read the
        -- resolved method for the wrapper, and keep rawget only for restore.
        local old = obj[name]
        local own = rawget(obj, name)
        local new = wrapper(old)
        obj[name] = new
        patches[#patches + 1] = {obj = obj, name = name, own = own, new = new}
    end

    local function openActivity(tab_id)
        if type(controller.openClimbMain) ~= 'function' then
            finish('error', 'activity_entry_unavailable')
            return
        end
        controller:openClimbMain(tab_id)
    end

    local function chooseSearchNum(energy)
        if energy >= 10 then return 10 end
        if energy >= 5 then return 5 end
        if energy >= 1 then return 1 end
        return 0
    end

    local function fallbackNode(info, floor_list)
        local current_floor = tonumber(info and info.floor) or 0
        local current_power = tonumber(info and (info.power or info.combat_power or info.fight)) or 0
        local next_floor, next_list
        for _, floor_info in ipairs(floor_list or {}) do
            local floor = tonumber(floor_info.floor) or 0
            if floor > current_floor and (not next_floor or floor < next_floor) then
                next_floor = floor
                next_list = floor_info.clod_list
            end
        end
        if not next_list then return nil end
        local chosen
        for _, raw in ipairs(next_list) do
            local event_id = tonumber(raw.event_id) or 0
            local event = tonumber(raw.event_type) or 0
            local power = tonumber(raw.event_power or raw.power or raw.fight) or 0
            local enemy = event ~= 0 and GameplayConst.isEnemyEvt(event)
            if not enemy or current_power > power then
                local candidate = {floor = next_floor, clod_id = tonumber(raw.clod_id) or 0,
                    event_id = event_id, event_power = power, power_type = tonumber(raw.power_type) or 0,
                    evt_type = event}
                if not chosen or candidate.evt_type == GameplayConst.GameClimbEvtType.Medicine then
                    chosen = candidate
                    if candidate.evt_type == GameplayConst.GameClimbEvtType.Medicine then break end
                end
            end
        end
        return chosen
    end

    local function requestClimbStep(a, info)
        local floor_list = model:getFloorList()
        local plan = Gameplay.buildPlan(info, floor_list)
        local node = plan and plan.path[1] or fallbackNode(info, floor_list)
        if not node or not node.clod_id or node.clod_id == 0 then
            finish('partial', 'no_path')
            return
        end
        -- The planner already checks stage connectivity and combat power using
        -- the live map. The client's convenience predicates can lag one packet
        -- behind, so they are not used as an additional gate here.
        a.step_floor = node.floor
        a.step_clod = node.clod_id
        a.previous_floor = tonumber(info.floor) or 0
        a.step_ack = false
        a.step_rejected = false
        a.info_seen = false
        a.map_seen = false
        a.refresh_requested = false
        a.phase = 'climb_request'
        a.deadline = now() + 8
        -- This is the normal manual climb protocol. It does not enter the
        -- official auto runner and does not require 神行特权.
        controller:send15133(node.clod_id)
    end

    local function step()
        local a = active
        if not a then return end
        if not GameNet:getInstance():IsServerConnect() then
            finish('partial', 'connection_unavailable')
            return
        end
        if not model:isOpening() or not model:canPlay() then
            finish('partial', 'not_open')
            return
        end

        local info = model:getClimbInfo()
        if a.phase == 'open' then
            if not a.open_requested then
                a.open_requested = true
                openActivity(GameplayConst.ClimbTabId.SOUL_RING)
            end
            if info and model:getFloorList() then
                a.phase = 'search'
            elseif now() >= a.deadline then
                finish('partial', 'activity_data_timeout')
            end
            return
        end

        if a.phase == 'search' then
            if a.search_inflight then
                if now() >= a.deadline then
                    finish('partial', 'search_timeout')
                end
                return
            end
            if not info then
                a.phase = 'open'
                a.open_requested = false
                a.deadline = now() + 10
                return
            end
            local num = chooseSearchNum(tonumber(info.energy) or 0)
            if num == 0 then
                a.phase = 'climb_open'
                a.open_requested = false
                a.deadline = now() + 10
                openActivity(GameplayConst.ClimbTabId.CLIMB)
                return
            end
            if a.old_skip_anim == nil then
                a.old_skip_anim = model:getSkipAnim()
                model:setSkipAnim(true)
            end
            a.search_inflight = true
            a.last_energy = tonumber(info.energy) or 0
            a.deadline = now() + 8
            controller:send15134(num)
            return
        end

        if a.phase == 'refresh' then
            if not a.refresh_requested then
                a.refresh_requested = true
                controller:send15131()
            end
            local energy = info and tonumber(info.energy) or nil
            if energy and energy < a.last_energy then
                a.phase = 'search'
                a.refresh_requested = false
                a.deadline = now() + 8
                return
            end
            if now() >= a.deadline then
                finish('partial', 'search_result_unconfirmed')
            end
            return
        end

        if a.phase == 'climb_open' then
            if not info or not model:getFloorList() then
                if now() >= a.deadline then
                    finish('partial', 'climb_data_timeout')
                end
                return
            end
            requestClimbStep(a, info)
            return
        end

        if a.phase == 'climb_request' then
            local floor = info and tonumber(info.floor) or nil
            if a.step_rejected then
                finish('partial', 'climb_step_rejected')
                return
            end
            if a.step_ack or (floor and floor > a.previous_floor) then
                a.phase = 'climb_refresh'
                a.refresh_requested = false
                a.deadline = now() + 8
                return
            end
            if now() >= a.deadline then
                finish('partial', 'climb_result_timeout')
            end
            return
        end

        if a.phase == 'climb_refresh' then
            if not a.refresh_requested then
                a.refresh_requested = true
                controller:send15131()
                controller:send15132()
            end
            local floor = info and tonumber(info.floor) or nil
            if a.info_seen and a.map_seen and floor and floor >= a.step_floor then
                a.phase = 'climb_open'
                a.refresh_requested = false
                a.deadline = now() + 8
                return
            end
            if now() >= a.deadline then
                finish('partial', 'climb_result_timeout')
            end
        end
    end

    local function restore()
        stopTimer()
        if active then
            active.done = nil
            restoreSkipAnim()
            active = nil
        end
        for i = #patches, 1, -1 do
            local p = patches[i]
            if rawget(p.obj, p.name) == p.new then
                rawset(p.obj, p.name, p.own)
            end
        end
        local rows = OneKeyBurdenConst.SimplifyTypeList[M.TYPE]
        if rows then
            for i = #rows, 1, -1 do
                if rows[i] == row then table.remove(rows, i) end
            end
        end
    end

    local old_planner = rawget(_G, 'GameplayClimbAutoPlanner')
    rawset(_G, 'GameplayClimbAutoPlanner', Gameplay)

    -- Keep the user's manual selection. Only an untouched first opening gets
    -- the requested default of 10 soul beasts.
    patch(rawget(_G, 'GameplayModel'), 'getSoulRingSelectIndex', function(old)
        return function(self, ...)
            local selected = rawget(self, '_soulRingSelectIndex')
            if selected == nil then return Gameplay.DEFAULT_SEARCH_INDEX end
            return old(self, ...)
        end
    end)

    -- Manual climbing uses the normal 15133 protocol. The official runner is
    -- deliberately never started, so 神行特权 is not part of this task.
    patch(controller, 'on15133', function(old)
        return function(obj, data)
            old(obj, data)
            if not active or active.phase ~= 'climb_request' or not data then return end
            local code = tonumber(data.code)
            if data.code == TRUE or code == 1 then
                active.step_ack = true
            elseif code == 0 then
                active.step_rejected = true
            end
        end
    end)

    -- The result event is followed by a fresh 15131 query so the next batch
    -- uses the server-confirmed remaining energy.
    local result_binding = global_event:Bind(GameplayEvent.OnClimbSoulRingResultUpdate, function()
        if active and active.phase == 'search' and active.search_inflight then
            active.search_inflight = false
            active.phase = 'refresh'
            active.refresh_requested = false
            active.deadline = now() + 8
        end
    end)
    local info_binding = global_event:Bind(GameplayEvent.OnGameClimbInfoUpdate, function()
        if active and active.phase == 'climb_refresh' then
            local info = model:getClimbInfo()
            if info and active.step_floor and tonumber(info.floor) >= active.step_floor then
                active.info_seen = true
            end
        end
    end)
    local map_binding = global_event:Bind(GameplayEvent.OnGameClimbMapListUpdate, function()
        if active and active.phase == 'climb_refresh' then
            active.map_seen = model:getFloorList() ~= nil
        end
    end)

    local rows = OneKeyBurdenConst.SimplifyTypeList[M.TYPE]
    assert(rows, 'limited activity category is not installed')
    rows[#rows + 1] = row

    patch(OneKeyBurdenMainWindow, 'getPosExecuteData', function(old)
        return function(w, t, c)
            local data = old(w, t, c)
            if c and c.id == M.POS then
                data.is_open = roleKey() and user_default:getBoolForKey(enabledKey(), false) and TRUE or FALSE
            end
            return data
        end
    end)

    patch(helper, 'sender31601', function(old)
        return function(obj, groups)
            for _, group in ipairs(groups) do
                if group.type == M.TYPE then
                    for _, item in ipairs(group.type_list or {}) do
                        if item.pos == M.POS and roleKey() then
                            user_default:setBoolForKey(enabledKey(), item.is_open == TRUE)
                            user_default:flush()
                        end
                    end
                end
            end
            return old(obj, groups)
        end
    end)

    patch(OneKeyBurdenAutoWindow, 'updateDataList', function(old)
        return function(w, data)
            local item = w.execute_request_list[w.execute_index]
            if item and item.type == M.TYPE and item.pos == M.POS then return end
            return old(w, data)
        end
    end)

    patch(OneKeyBurdenAutoWindow, 'requestTask', function(old)
        return function(w)
            local item = w.execute_request_list[w.execute_index]
            if not item or item.type ~= M.TYPE or item.pos ~= M.POS then
                return old(w)
            end
            if active then return end
            window = w
            active = {
                done = function(a)
                    window = nil
                    item.gameplay_climb = a
                    if a.status == 'cancelled' then
                        w.is_execute_finish = true
                        helper:sender31604(w.operate_type, 0)
                        w.stop_btn_lb:setString('关闭')
                        w:updateLoopList()
                    else
                        installed.voyage.advance(w, {type = M.TYPE, pos = M.POS, args = {}})
                    end
                end,
                phase = 'open',
                deadline = now() + 10,
                search_inflight = false,
            }
            timer = clock:add(function() safe(step) end, 0.5)
            safe(step)
        end
    end)

    patch(OneKeyBurdenAutoWindow, 'close_callback', function(old)
        return function(w, ...)
            if window == w and active then
                finish('cancelled', 'cancelled')
                window = nil
            end
            return old(w, ...)
        end
    end)

    patch(OneKeyBurdenAutoItem, 'setData', function(old)
        return function(cell, data, index)
            old(cell, data, index)
            if not data or data.pos ~= M.POS then return end
            cell.title_lb:setFontSize(24)
            cell.title_lb:setString(row.title)
            cell.un_finish_node:setVisible(false)
            cell.item_scrollview:setVisible(false)
            if not cell.limited_label then
                cell.limited_label = createRichLabel(19, cc.c4b(101, 77, 70, 255), cc.p(0, 1),
                    cc.p(20, cell.Height - 48), 2, nil, 570):addTo(cell.root_wnd)
            end
            local result = data.gameplay_climb or {}
            local text = reasons[result.reason] or result.reason or (active and '执行中' or '尚未执行')
            if result.status == 'done' then text = '已完成：' .. text end
            cell.limited_label:setVisible(true)
            cell.limited_label:setString(text)
        end
    end)

    local old_detach = installed.detach
    installed.detach = function()
        global_event:UnBind(result_binding)
        global_event:UnBind(info_binding)
        global_event:UnBind(map_binding)
        restore()
        if rawget(_G, 'GameplayClimbAutoPlanner') == Gameplay then
            rawset(_G, 'GameplayClimbAutoPlanner', old_planner)
        end
        old_detach()
    end

    installed.gameplay_climb = {
        planner = Gameplay,
        default_search_num = Gameplay.DEFAULT_SEARCH_NUM,
        default_search_index = Gameplay.DEFAULT_SEARCH_INDEX,
        row = row,
        type = M.TYPE,
        pos = M.POS,
    }
    return installed.gameplay_climb
end

return M
