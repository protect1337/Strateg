local m={}

-- Shared descriptor: live values override catalog data, with explicit estimated
-- fallbacks for fields that the client resource manager does not expose.
function m.spec(name,raw,range)
    local level=name=="GrenadeLevel1" and 1 or name=="GrenadeLevel2" and 2 or nil
    if not level then return nil end
    raw=raw or {}
    local p=raw.ProjectileHitData or {}
    local function positive(a,b,fallback)
        if type(a)=="number" and a>0 then return a end
        if type(b)=="number" and b>0 then return b end
        return fallback
    end
    local aim=raw.aimRange or (raw.CustomQueryData and raw.CustomQueryData.Range)
    local actualDamage=positive(raw.damage,p.Damage or raw.Damage,nil)
    local actualRadius=positive(raw.radius,p.SplashRadius or raw.EffectRadius,nil)
    local actualCooldown=positive(raw.total,raw.Cooldown,nil)
    return {name=name,range=positive(aim,nil,range),radius=actualRadius or (level==1 and 3 or 4),damage=actualDamage or (level==1 and 75 or 100),cooldown=actualCooldown or (level==1 and 8 or 5),kind=tostring(raw.damageType or p.DamageType or raw.DamageType or "Explosive"),independent=raw.independent==true or raw.CustomQueryData~=nil,estimated=not (actualDamage and actualRadius and actualCooldown),manual=raw.manual or raw.IsManualAimAtGround or raw.IsManualAimAtPath or raw.ManualAimInfiniteRange,passive=raw.passive or raw.Passive,custom=raw.custom or raw.CustomTriggered}
end

function m.flight(origin,target)
    return 0.15+math.max(0.15,(target-origin).Magnitude/15,2*math.sqrt(math.abs(target.Y-origin.Y)/120))
end
local liveBias=0
function m.configureCalibration(bias)
    liveBias=math.clamp(tonumber(bias) or 0,-0.15,0.65)
end

function m.catalog(resources)
    local result={}
    for _,name in ipairs({"GrenadeLevel1","GrenadeLevel2"}) do
        if type(resources.GetTowerAbilityConfig)=="function" then
            local ok,cfg=pcall(resources.GetTowerAbilityConfig,name)
            if ok and type(cfg)=="table" then result[name]=cfg end
        end
    end
    return result
end

local function eligible(e)
    return e and e.hp>0 and not e.air and not e.invulnerable and not e.noDamage and not e.untargetable and not e.stasis
end

local function damageOf(t,e,raw,kind,ignore)
    local resist=ignore and 0 or ((e.resist or {})[tostring(kind)] or 0)
    if resist~=0 then resist=math.clamp(resist+(e.resistModifier or 0),0,1) end
    local d=raw*(1-resist)*(1-math.clamp(e.allReduction or 0,0,1))
    if e.maxDamage and e.maxDamage>=0 then d=math.min(d,e.maxDamage) end
    return math.max(0,d)
end

-- Discrete shots from current target assignments, not just nominal DPS.
local function ordinary(t,e,h,canHit)
    local d=damageOf(t,e,t.damage or 0,t.damageType,t.ignoreResistance)
    local size=math.max(1,t.burstSize or 1)
    local left=math.clamp(size-(t.burstIndex or 1)+1,1,size)
    if (t.burstReset or 0)<=0 then left=size end
    local at=math.max(0,t.nextAttack or 0)
    local interval=math.max(0.05,t.burstInterval or 0.05)
    if left<size then at=math.max(0,(t.burstReset or 0)-interval) end
    local n,landed=0,0
    while at<=h and n<96 do
        n+=1
        if not canHit or canHit(at) then landed+=1 end
        left-=1
        if left==0 then left=size at+=math.max(0.05,t.reload or 1)
        else at+=interval end
    end
    return landed*d
end

local observed={}
local lastMap,lastWave
function m.rank(s,physics,los,routes,limit,offset,reserved,focus)
    local out,ids={},{}
    local metrics={seen=0,ready=0,manual=0,passive=0,disabled=0,noTarget=0,lowValue=0,names={},budget=false,noCurrent=0,outOfRange=0,blockedLOS=0,stealthTarget=0}
    local began=os.clock()
    if lastMap~=s.map or lastWave~=s.wave then
        table.clear(observed) lastMap=s.map lastWave=s.wave
    end
    local gameSpeed=math.max(1,s.speed or 1)
    local enemies,assignments={},{}
    for id in pairs(observed) do if not s.enemies[id] then observed[id]=nil end end
    for id,e in pairs(s.enemies) do
        if eligible(e) then
            local r=routes[e.pathIndex]
            local pos=physics.vec(e.pos or e.pathPos)
            local path=physics.vec(e.pathPos or e.pos)
            local dist=r and physics.project(r,path)
            enemies[id]={e=e,p=pos,r=r,d=dist,progress=dist and dist/r.length or e.pathProgress or 0,offset=pos-path}
            local hp=e.hp+(e.shield or 0)
            local o=observed[id]
            if not o then observed[id]={at=s.time,hp=hp,rate=0}
            elseif s.time-o.at>=0.35 then
                local dt=math.max(0.05,(s.time-o.at)*gameSpeed)
                local delta=o.hp-hp
                local rate=delta>=0 and delta/dt or 0
                o.rate=(delta<0 or dt>2) and 0 or o.rate*0.35+rate*0.65
                o.at=s.time o.hp=hp
            end
        end
    end
    for id,t in pairs(s.towers) do
        if t.owned and t.type=="Ranger" then
            if t.abilities and (t.abilities.GrenadeLevel1 or t.abilities.GrenadeLevel2) then ids[#ids+1]=id end
            if not t.stunned and not t.attackDisabled and t.target and enemies[t.target] then
                local list=assignments[t.target] or {}
                list[#list+1]=t
                assignments[t.target]=list
            end
        end
    end
    table.sort(ids)
    if #ids==0 then return out,0,metrics end
    local function position(v,h)
        local e=v.e
        if e.stunned or e.stopped then return v.p end
        if h<=1.5 and e.predicted then
            -- GetPredictedPosition yields path coordinates.
            local a,b=physics.vec(e.predicted[1])+v.offset,physics.vec(e.predicted[2])+v.offset
            if h<=0.75 then return v.p:Lerp(a,math.clamp(h/0.75,0,1)) end
            return a:Lerp(b,math.clamp((h-0.75)/0.75,0,1))
        end
        if not v.r then return nil end
        local d=v.d+(e.speed or 0)*h*(e.reverse and -1 or 1)
        if d>=v.r.length then return nil end
        return physics.at(v.r,d)+v.offset
    end
    -- Bounded short-horizon joint gun forecast. Unlike a sum of the
    -- current target assignments, it can redirect later shots after a kill.
    -- The server's future target changes remain uncertain; this is a model.
    local jointAttempted=false
    local joint
    local function jointForecast()
        if jointAttempted then return joint end
        jointAttempted=true
        local deadline=os.clock()+0.0025
        local horizon=3.5
        local events={}
        local targets={}
        local state={}
        local histories={}
        for id,v in pairs(enemies) do
            state[id]=v.e.hp+(v.e.shield or 0)
            histories[id]={}
            targets[#targets+1]=v
        end
        if #targets>64 then metrics.jointFallback="enemy_count" return end
        table.sort(targets,function(a,b) return tostring(a.e.id)<tostring(b.e.id) end)
        local function event(at,t,order)
            events[#events+1]={at=at,t=t,order=order}
        end
        for id,t in pairs(s.towers) do
            if t.owned and t.type=="Ranger" and not t.stunned and not t.attackDisabled then
                local size=math.max(1,t.burstSize or 1)
                local left=math.clamp(size-(t.burstIndex or 1)+1,1,size)
                if (t.burstReset or 0)<=0 then left=size end
                local interval=math.max(0.05,t.burstInterval or 0.05)
                local at=math.max(0,t.nextAttack or 0)
                if left<size then at=math.max(0,(t.burstReset or 0)-interval) end
                if not t.target then at=math.max(at,0.15) end
                local n=0
                while at<=horizon and n<96 do
                    event(at,t,tostring(id))
                    n+=1 left-=1
                    if left==0 then left=size at+=math.max(0.05,t.reload or 1)
                    else at+=interval end
                end
            end
            if #events>1600 or os.clock()>deadline then metrics.jointFallback="event_budget" return end
        end
        for i,r in ipairs(reserved or {}) do
            local at=(r.impact-s.time)*gameSpeed
            if at>0 and at<=horizon and r.untilTime>s.time then
                events[#events+1]={at=at,hits=r.hits,order="0:"..i}
            end
        end
        table.sort(events,function(a,b)
            if a.at~=b.at then return a.at<b.at end
            return a.order<b.order
        end)
        local assigned={}
        local projected={}
        local origins={}
        local function point(v,at)
            local bucket=math.floor(at*20+0.5)
            local key=v.e.id
            local cache=projected[key]
            if not cache then cache={} projected[key]=cache end
            if cache[bucket]==nil then cache[bucket]=position(v,bucket/20) or false end
            return cache[bucket]
        end
        local function hit(id,amount,at)
            if not state[id] or state[id]<=0 or amount<=0 then return end
            state[id]=math.max(0,state[id]-amount)
            local h=histories[id]
            h[#h+1]={at=at,hp=state[id]}
        end
        local function canHit(t,v,at,origin)
            if not v or (state[v.e.id] or 0)<=0 or (v.e.stealth and not t.stealthDetection) then return false end
            local p=point(v,at)
            return p and (p-origin).Magnitude<=t.range and los(origin,p)
        end
        local function priority(t,v,at)
            local q=t.query or 0
            if q==2 then return state[v.e.id] end
            if q==3 then return -state[v.e.id] end
            local progress=v.progress
            if v.r then progress=(v.d+(v.e.speed or 0)*at*(v.e.reverse and -1 or 1))/math.max(1,v.r.length) end
            return q==1 and -progress or progress
        end
        for i,event in ipairs(events) do
            if i%12==0 and os.clock()>deadline then metrics.jointFallback="cpu_budget" return end
            if event.hits then
                for id,d in pairs(event.hits) do hit(id,d,event.at) end
            else
                local t=event.t
                local tid=event.order
                local origin=origins[tid]
                if not origin then origin=physics.vec(t.pos) origins[tid]=origin end
                local v=enemies[assigned[tid] or t.target or ""]
                if not canHit(t,v,event.at,origin) then
                    v=nil
                    local rank=-math.huge
                    for _,q in ipairs(targets) do
                        if canHit(t,q,event.at,origin) then
                            local score=priority(t,q,event.at)
                            if score>rank then rank=score v=q end
                        end
                    end
                    if v then
                        if assigned[tid] or t.target then metrics.jointRetargets=(metrics.jointRetargets or 0)+1 end
                        assigned[tid]=v.e.id
                    end
                end
                if v then hit(v.e.id,damageOf(t,v.e,t.damage or 0,t.damageType,t.ignoreResistance),event.at) end
            end
        end
        joint=histories
        metrics.jointEvents=#events
        return joint
    end
    local remainingCache={}
    local function remaining(v,h)
        local e=v.e
        local key=tostring(e.id)..":"..string.format("%.3f",h)
        if remainingCache[key]~=nil then return remainingCache[key] end
        local p=position(v,h)
        if not p then return 0 end
        local hp=e.hp+(e.shield or 0)
        if h<=3.5 then
            local forecast=jointForecast()
            if forecast then
                local history=forecast[e.id] or {}
                -- The forecast includes both planned grenades and gun shots.
                -- Do not subtract either a second time.
                local lo,hi=1,#history
                while lo<=hi do
                    local mid=math.floor((lo+hi)/2)
                    if history[mid].at<=h then lo=mid+1 else hi=mid-1 end
                end
                if hi>0 then hp=history[hi].hp end
                remainingCache[key]=hp
                return hp
            end
        end
        local shots=0
        for _,t in ipairs(assignments[e.id] or {}) do
            local origin=physics.vec(t.pos)
            if not e.stealth or t.stealthDetection then
                shots+=ordinary(t,e,h,function(at)
                    local point=position(v,at)
                    return point and (point-origin).Magnitude<=t.range and los(origin,point)
                end)
            end
        end
        local o=observed[e.id]
        local live=(o and s.time-o.at<0.7) and o.rate*h*0.75 or 0
        hp-=math.max(shots,live)
        for _,r in ipairs(reserved or {}) do
            if r.impact>s.time and r.untilTime>s.time and r.impact<=s.time+h/gameSpeed then hp-=r.hits[e.id] or 0 end
        end
        hp=math.max(0,hp)
        remainingCache[key]=hp
        return hp
    end
    local n=math.min(limit or 4,#ids)
    local cursor=(offset or 0)%#ids
    local visited={}
    for step=1,n do
        if step>1 and os.clock()-began>0.004 then metrics.budget=true break end
        local id
        if step==1 and focus and s.towers[focus] then id=focus
        else
            cursor=cursor%#ids+1
            id=ids[cursor]
        end
        if visited[id] then continue end
        visited[id]=true
        local t=s.towers[id]
        local origin=physics.vec(t.pos)
        local current=t.target and enemies[t.target]
        for name,a in pairs(t.abilities or {}) do
            metrics.names[tostring(name)]=true
            local lv= name=="GrenadeLevel1" and 1 or name=="GrenadeLevel2" and 2 or nil
            if not lv then continue end
            metrics.seen+=1
            if a.passive or a.custom then metrics.passive+=1 continue end
            if a.manual then metrics.manual+=1 continue end
            if a.disabled or t.stunned or t.attackDisabled then metrics.disabled+=1 continue end
            if (a.cooldown or math.huge)>0 then continue end
            metrics.ready+=1
            local spec=m.spec(name,a,t.range)
            local radius,damage=spec.radius,spec.damage
            local function canTarget(v)
                return v and (not v.e.stealth or t.stealthDetection) and (v.p-origin).Magnitude<=spec.range
                    and (spec.independent or los(origin,physics.vec(v.e.pathPos or v.e.pos)))
            end
            local currentValid=canTarget(current)
            if not currentValid then
                metrics.noTarget+=1
                if not current then metrics.noCurrent+=1
                elseif current.e.stealth and not t.stealthDetection then metrics.stealthTarget+=1
                elseif (current.p-origin).Magnitude>spec.range then metrics.outOfRange+=1
                else metrics.blockedLOS+=1 end
            end
            local choices,scores={},{}
            for _,v in pairs(enemies) do
                if canTarget(v) then
                    local hp=v.e.hp+(v.e.shield or 0)
                    local order={v.progress,-v.progress,hp,-hp}
                    for i,k in ipairs(order) do
                        if not scores[i] or k>scores[i] then scores[i]=k choices[i]=v end
                    end
                end
            end
            local function evaluate(v,wait)
                local initial=position(v,wait)
                if not initial or (initial-origin).Magnitude>spec.range then return nil end
                local baseFlight=m.flight(origin,initial)
                local flight=math.max(0.15,baseFlight+liveBias)
                local h=wait+flight
                local lead=position(v,h)
                if not lead then return nil end
                local fixed,tracked,robust,hits,count,finishGain=0,0,0,{},0,0
                for eid,q in pairs(enemies) do
                    local p=position(q,h)
                    if p then
                        local fixedHit=(p-initial).Magnitude<=radius*0.9
                        local trackedHit=(p-lead).Magnitude<=radius*0.9
                        if fixedHit or trackedHit then
                            local hp=remaining(q,h)
                            local d=math.min(hp,damageOf(t,q.e,damage,spec.kind,false))
                            if fixedHit then fixed+=d end
                            if trackedHit then tracked+=d end
                            if fixedHit and trackedHit and d>0 then
                                robust+=d count+=1 hits[eid]=d
                                local power=0
                                for _,gun in ipairs(assignments[eid] or {}) do
                                    power+=damageOf(gun,q.e,gun.damage or 0,gun.damageType,gun.ignoreResistance)*(gun.burstSize or 1)/math.max(0.1,(gun.reload or 1)+math.max(0,(gun.burstSize or 1)-1)*(gun.burstInterval or 0))
                                end
                                finishGain+=math.min(4,d/math.max(1,power))
                            end
                        end
                    end
                end
                -- Only count damage surviving both impact models and normal shots.
                if robust<=0 then return nil end
                local targetHP=remaining(v,h)
                if targetHP<=0 and robust<math.max(15,damage*0.25) then
                    metrics.dyingTarget=(metrics.dyingTarget or 0)+1
                    return nil
                end
                return {baseFlight=baseFlight,predictedImpactHP=targetHP,kind="ability",id=id,name=name,target=v.e.id,score=robust+4*finishGain,flight=flight,fixedValue=fixed,trackedValue=tracked,incrementalDamage=robust,hitCount=count,finishGain=finishGain,hits=hits,reason="marginal_grenade",aimRange=spec.range,radius=radius,damage=damage,cooldown=spec.cooldown,estimated=spec.estimated,independent=spec.independent}
            end
            local best=currentValid and evaluate(current,0) or nil
            -- A custom ability query is not the ordinary gun target. The target
            -- below is a forecast, not an instruction to the server. Without a
            -- current gun target, use the same predicted query modes as fallback.
            if spec.independent or not currentValid then
                local predicted=choices[(t.query or 0)+1] or choices[1]
                if predicted then
                    best=evaluate(predicted,0)
                    if best then
                        best.independent=true
                        best.reason="ability_query_grenade"
                        best.predictedTarget=true
                        metrics.fallback=(metrics.fallback or 0)+1
                    end
                end
            end
            local checked={}
            if currentValid then checked[current.e.id]=true end
            if not focus and not spec.independent and currentValid then
                for i,v in pairs(choices) do
                    if not checked[v.e.id] and i-1~=t.query then
                        checked[v.e.id]=true
                        local q=evaluate(v,0.35*math.max(1,s.speed or 1))
                        if q then
                            local cost=currentValid and ordinary(t,current.e,0.35*math.max(1,s.speed or 1)) or 0
                            q.score=math.max(0,q.score-cost)
                            if q.score>math.max(8,best and best.score*1.25 or 0) then
                                q.kind="target" q.query=i-1 q.priorQuery=t.query q.reason="grenade_retarget" q.abilityName=name
                                best=q
                            end
                        end
                    end
                end
            end
            if best then
                local laterTarget=enemies[best.target]
                local later=laterTarget and evaluate(laterTarget,0.75) or nil
                if best.kind=="ability" and laterTarget then
                    for _,wait in ipairs({0.5,1.0,1.5}) do
                        if os.clock()-began>0.003 then break end
                        local candidate=evaluate(laterTarget,wait)
                        if candidate and (not later or candidate.score>later.score) then later=candidate end
                    end
                end
                local finishing=best.predictedImpactHP>0 and best.hits[best.target] and best.hits[best.target]>=best.predictedImpactHP-0.01
                if later and best.kind=="ability" and not finishing and later.score>best.score*1.25+8 then metrics.lowValue+=1
                else out[#out+1]=best end
            else metrics.lowValue+=1 end
        end
    end
    table.sort(out,function(a,b) return a.score>b.score end)
    return out,cursor,metrics
end

return m
