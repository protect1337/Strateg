local m = {}
local ps = game:GetService("Players")

function m.new(common, reader, ctx, log)
    local client = ps.LocalPlayer.PlayerScripts:WaitForChild("Client")
    local gc = client:WaitForChild("GameClass")
    local tc = require(gc:WaitForChild("TowerClass"))
    local gameClass = require(gc)
    local pc = require(client:WaitForChild("PlayerClass"))
    local net = require(common.NetworkingHandler)
    local place = net.GetFunction("PlaceTower")
    local upgrade = net.GetEvent("TowerUpgradeRequest")
    local sell = net.GetEvent("SellTower")
    local vote = net.GetEvent("SkipWaveVoteCast")
    local query = net.GetEvent("ChangeQueryType")
    local queryAcks={}
    local queryPending={}
    local queryTime={}
    local nu=require(common.NetworkingUtilities)
    net.GetEvent("TowerQueryTypeIndexChanged"):AttachCallback(function(data)
        for _,v in pairs(data) do
            local hash,index=nu.DecompressDoubleHash(v)
            queryAcks[hash]=index
        end
    end)
    local canVote = false
    local pending
    -- Purchases share one confirmed cash ledger; sales have independent
    -- per-tower locks and never reserve or pre-credit the refund.
    local pendingSales={}
    local pendingSkip
    local pendingAbilities={}
    local nextAbilityAt=0
    local nextAt = 0
    local votedWave
    local confirmedSkipWave
    local blocked = {}
    -- Retry only the failed multi-level transition as a single-level request.
    -- The authoritative current level and server price are still checked.
    local singleUpgrade = {}
    local x = {}

    net.GetEvent("SkipWaveVoteStateUpdate"):AttachCallback(function(data)
        canVote = data.VotingEnabled == true
    end)

    local function allowed(s)
        return s and s.running and s.difficulty == "Easy" and s.playerCount == 1
    end

    local function tower(id)
        for _, t in pairs(tc.GetTowers()) do
            if tostring(t.UniqueId) == id and t.IsAlive and t.OwnedByLocalPlayer and t.Type == "Ranger" then
                return t
            end
        end
    end

    local function key(a)
        local pos = a.pos
        return table.concat({a.kind, a.id or "", tostring(a.path or ""), a.name or "", pos and string.format("%.1f:%.1f:%.1f", pos.x, pos.y, pos.z) or ""}, "/")
    end

    local function report(a, status, reason)
        log.record("decisions", {event = "action", action = a, status = status, reason = reason})
        if status == "failed" then
            blocked[key(a)] = os.clock() + 1.5
            log.record("errors", {stage = "action", action = a, error = reason})
        end
    end

    function x.available(a)
        if a.id and pendingSales[a.id] then return false end
        if a.kind=="sell" and (pendingAbilities[a.id] or queryPending[a.id] or pending and pending.action.id==a.id) then return false end
        return (a.kind~="ability" or not pendingAbilities[a.id] and not queryPending[a.id]) and (not blocked[key(a)] or os.clock() >= blocked[key(a)])
    end

    function x.ready(s)
        for id,p in pairs(queryPending) do
            local t=s and s.towers[id]
            if queryAcks[p.hash]==p.action.query then
                local obj=tower(id)
                if obj then obj:SetQueryTypeIndex(p.action.query) end
                report(p.action,"confirmed","server_query_update")
                queryPending[id]=nil
            elseif t and p.action.target and t.target==p.action.target and t.target~=p.prior then
                local obj=tower(id)
                if obj then obj:SetQueryTypeIndex(p.action.query) end
                report(p.action,"observed","target_changed")
                queryPending[id]=nil
            elseif os.clock()>=p.deadline then
                report(p.action,"unconfirmed","query_update_missing")
                queryPending[id]=nil
            end
        end
        if not allowed(s) then
            pending = nil
            pendingSkip = nil
            table.clear(pendingAbilities)
            table.clear(pendingSales)
            return false
        end
        if pendingSkip then
            if s.wave~=pendingSkip.wave then
                confirmedSkipWave=pendingSkip.wave
                report(pendingSkip.action,"observed","wave_transition_after_vote")
                pendingSkip=nil
            elseif os.clock()>=pendingSkip.deadline then
                report(pendingSkip.action,"failed","skip_transition_timeout")
                pendingSkip=nil
            end
        end
        for id,p in pairs(pendingAbilities) do
            local t=s.towers[id]
            local ab=t and t.abilities[p.action.name]
            if ab and (ab.cooldown or 0)>p.cooldown+0.2 then
                report(p.action,"observed","client_cooldown_changed")
                pendingAbilities[id]=nil
            elseif not t or os.clock()>=p.deadline then
                report(p.action,"failed",not t and "ability_tower_missing" or "ability_confirmation_timeout")
                pendingAbilities[id]=nil
            end
        end
        for id,p in pairs(pendingSales) do
            if not s.towers[id] then
                report(p.action,"confirmed")
                pendingSales[id]=nil
            elseif os.clock()>=p.deadline then
                report(p.action,"failed","sale_confirmation_timeout")
                pendingSales[id]=nil
            end
        end
        if pending then
            local a = pending.action
            local confirmed = false
            local t = a.id and s.towers[a.id]
            if a.kind == "place" then
                for id, item in pairs(s.towers) do
                    if not pending.ids[id] and item.owned and item.type == "Ranger" and (ctx.physics.vec(item.pos) - ctx.physics.vec(a.pos)).Magnitude < 2 then
                        confirmed = true
                        break
                    end
                end
            elseif a.kind == "upgrade" then
                confirmed = t and (a.path == 1 and t.path1 or t.path2) >= pending.level + (pending.levels or 1)
            elseif a.kind == "sell" then
                confirmed = not t
            elseif a.kind == "ability" then
                local ab = t and t.abilities[a.name]
                confirmed = ab and (ab.cooldown or 0) > pending.cooldown
            end
            if confirmed then
                report(a, a.kind=="ability" and "observed" or "confirmed", a.kind=="ability" and "client_cooldown_changed" or nil)
                pending = nil
            elseif not pending.inflight and os.clock() >= pending.deadline then
                -- Record what the client actually saw; a timeout alone does
                -- not prove a server rejection or a failed purchase.
                if a.kind=="upgrade" then
                    if (pending.levels or 1)>1 and pending.upgradeKey then
                        singleUpgrade[pending.upgradeKey]=true
                    end
                    log.record("debug",{event="upgrade_confirmation",status="timeout",id=a.id,path=a.path,
                        levelBefore=pending.level,expectedLevel=pending.level+(pending.levels or 1),
                        observedLevel=t and (a.path==1 and t.path1 or t.path2),cashBefore=pending.cashBefore,
                        cashAfter=s.cash,elapsed=os.clock()-(pending.sentAt or os.clock()),wave=s.wave})
                end
                report(a, "failed", pending.rejectReason or "confirmation_timeout")
                pending = nil
            end
        end
        return not pending and os.clock() >= nextAt
    end

    function x.skipConfirmed(wi) return confirmedSkipWave==wi end
    function x.queryBusy(id) return queryPending[id]~=nil end
    function x.abilityBusy(id) return pendingSales[id]~=nil or pendingAbilities[id]~=nil or queryPending[id]~=nil or pending and pending.action.id==id end

    function x.canSkip(s)
        return canVote and not pendingSkip and next(pendingSales)==nil and votedWave ~= s.wave
    end

    function x.target(a,s)
        if not allowed(s) or not a or (s.wave<12 and a.reason~="grenade_retarget" and a.reason~="grenade_restore" and a.reason~="verified_query") or queryPending[a.id] or pendingSales[a.id] or pendingAbilities[a.id] or pending and pending.action.id==a.id or os.clock()-(queryTime[a.id] or -math.huge)<((a.reason=="grenade_restore" or a.reason=="verified_query") and 0.3 or 2) then return false end
        local t=tower(a.id)
        if not t or t.CustomQueryOptions or type(a.query)~="number" or a.query%1~=0 or a.query<0 or a.query>3 or t.QueryTypeIndex==a.query then return false end
        local ok=pcall(function()
            queryAcks[t.Hash]=nil
            query:FireServer(t.Hash,a.query)
        end)
        if not ok then return false end
        queryTime[a.id]=os.clock()
        queryPending[a.id]={hash=t.Hash,action=a,prior=s.towers[a.id] and s.towers[a.id].target,deadline=os.clock()+0.8}
        report(a,"sent")
        return true
    end

    function x.run(a,snapshot)
        if not a or a.kind == "hold" or not x.available(a) then return false end
        local s=snapshot
        if not s or a.kind=="skip" or os.clock()-s.time>0.15 then s=reader.read() end
        if not allowed(s) then return false end
        local ready=x.ready(s)
        if a.kind=="ability" then
            if x.abilityBusy(a.id) or os.clock()<nextAbilityAt then return false end
        elseif a.kind=="sell" then
            if not x.available(a) then return false end
        elseif not ready or a.id and pendingAbilities[a.id] then return false end
        if a.kind=="sell" and (s.wave<12 or pendingSkip) or a.kind=="skip" and s.wave<1 then return false end
        local player = pc.GetLocalPlayerWrapper()
        if not player or not player.Stats then return false end
        local stats = player.Stats
        local t = a.id and tower(a.id)
        local p = {action = a, wave = s.wave, deadline = os.clock() + 5, cashBefore=s.cash,sentAt=os.clock()}
        local ok, accepted, reason = pcall(function()
            if a.kind == "place" then
                local cfg = ctx.ranger.config
                local cost = cfg.UpgradePathData.BaseLevelData.Cost * gameClass.GetTowerCostMultiplier("Ranger")
                if not stats:HasCash(cost) or stats:MaxTowersReached() or player:TowerTypeLimitReached("Ranger") then return false, "placement_limit" end
                local pos = ctx.physics.vec(a.pos)
                if not ctx.placementHandler.Check(pos, cfg, ctx.team.GetLocalPlayerTeamIndex()) then return false, "invalid_placement" end
                p.ids = {}
                for id in pairs(s.towers) do p.ids[id] = true end
                p.placePos=pos
                return true
            elseif a.kind == "upgrade" then
                if not t then return false, "tower_missing" end
                local l = t.LevelHandler
                if t:IsRebuilding() or t:IsReviving() or not t.AbilityHandler:CanUpgrade() then return false, "tower_busy" end
                p.level = l:GetLevelOnPath(a.path)
                local seen=s.towers[a.id]
                local requested=(seen and (a.path==1 and seen.path1 or seen.path2) or p.level)+(a.levels or 1)
                if a.goal then requested=math.min(requested,(a.path==1 and a.goal.path1 or a.goal.path2) or requested) end
                if p.level>=requested then
                    p.already=true
                    return true
                end
                if p.level >= l:GetMaxPossibleLevel(a.path) then return false, "path_locked" end
                local levels = math.clamp(requested-p.level, 1, l:GetMaxPossibleLevel(a.path)-p.level)
                p.upgradeKey=tostring(a.path)..":"..tostring(p.level)..":"..tostring(levels)
                if levels>1 and singleUpgrade[p.upgradeKey] then levels=1 end
                local cost = l:GetLevelUpgradeCost(a.path, levels, t.BuffHandler:GetDiscount(), gameClass.GetTowerCostMultiplier(t.Type), t:GetDynamicPriceScalingData())
                if not stats:HasCash(cost) and levels>1 then
                    levels=1
                    cost=l:GetLevelUpgradeCost(a.path, levels, t.BuffHandler:GetDiscount(), gameClass.GetTowerCostMultiplier(t.Type), t:GetDynamicPriceScalingData())
                end
                if not stats:HasCash(cost) then return false, "cash" end
                a=table.clone(a)
                a.levels=levels a.price=cost
                p.action=a
                p.levels=levels
                upgrade:FireServer(t.Hash, a.path, levels)
                return true
            elseif a.kind == "sell" then
                if not t or t:IsRebuilding() or t:IsReviving() then return false, "tower_missing_or_busy" end
                sell:FireServer(t.Hash)
                return true
            elseif a.kind == "ability" then
                if not t then return false,"ability_tower_missing" end
                if queryPending[a.id] then return false,"ability_query_pending" end
                if not s.enemies[a.target] then return false,"ability_target_missing" end
                local target=s.enemies[a.target]
                local origin=ctx.physics.vec(s.towers[a.id].pos)
                local ab = t.AbilityHandler.Abilities[a.name]
                local cfg=ab and ab.Config
                local spec=ctx.ability.spec(a.name,s.towers[a.id].abilities[a.name],t:GetCurrentRange())
                if not spec then return false,"ability_model_missing" end
                if not a.predictedTarget and not spec.independent and (not t.CurrentTarget or tostring(t.CurrentTarget.UniqueId)~=a.target) then return false,"target_changed_before_grenade" end
                if (ctx.physics.vec(target.pos or target.pathPos)-origin).Magnitude>spec.range then return false,"ability_target_out_of_range" end
                if target.hp<=0 or target.air or target.invulnerable or target.noDamage or target.untargetable or target.stasis then return false,"ability_target_invalid" end
                a.actualGunTarget=t.CurrentTarget and tostring(t.CurrentTarget.UniqueId) or nil
                a.serverTargetKnown=not a.predictedTarget and not spec.independent
                if not cfg or cfg.Passive or cfg.CustomTriggered or cfg.IsManualAimAtGround or cfg.IsManualAimAtPath or cfg.ManualAimInfiniteRange then return false,"ability_not_automatic" end
                if not ab:CanUse() or type(ab.CanAfford)=="function" and not ab:CanAfford() then return false,"ability_unavailable" end
                p.cooldown=ab:GetCooldownRemaining()
                if p.cooldown>0 then return false,"ability_cooldown" end
                local used=ab:Use()
                return used~=false,"ability_rejected"
            elseif a.kind == "skip" then
                if not x.canSkip(s) or a.wave ~= s.wave then return false, "vote_unavailable" end
                local threat = 0
                for _, e in pairs(s.enemies) do threat += e.hp + (e.shield or 0) end
                if threat > (a.threat or 0) + math.max(8, (a.threat or 0) * 0.05) or s.lives < (a.lives or s.lives) then return false, "forecast_changed" end
                vote:FireServer(true)
                votedWave = s.wave
                return true
            end
            return false, "unknown_action"
        end)
        if a.kind=="ability" then nextAbilityAt=os.clock()+0.06
        elseif a.kind~="sell" then nextAt=os.clock()+0.06 end
        if not ok or not accepted then
            report(a, "failed", tostring(ok and reason or accepted))
            return false
        end
        if p.already then
            report(a,"observed","upgrade_already_at_requested_level")
            return true
        end
        p.deadline = os.clock() + (a.kind=="ability" and 1.0 or a.kind=="upgrade" and 1.5 or 5)
        if a.kind=="skip" then pendingSkip=p
        elseif a.kind=="ability" then pendingAbilities[a.id]=p
        elseif a.kind=="sell" then pendingSales[a.id]=p
        else pending=p end
        if a.kind=="place" then
            -- Lock the spending lane before a yielding RemoteFunction call.
            -- Other towers' sales, targeting and abilities continue meanwhile.
            p.inflight=true
            report(a,"sent")
            task.spawn(function()
                local success,accepted=pcall(function()
                    return place:InvokeServer(os.clock(),"Ranger",p.placePos,0)
                end)
                p.inflight=false
                if not success or not accepted then
                    p.rejectReason=success and "placement_rejected" or tostring(accepted)
                    p.deadline=os.clock()+0.5
                else
                    p.deadline=os.clock()+5
                end
            end)
        else report(a,"sent") end
        return true
    end

    return x
end

return m
