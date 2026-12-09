-- Fast factorized allocation: game-derived geometry, enemy demand and upgrades.
-- This is a candidate generator, not the combat verifier.
local m={}
local function key(st) return st.path1*10+st.path2 end
local function family(e)
    return table.concat({tostring(e.type),tostring(e.stealth==true),tostring(e.air==true),tostring(e.noCash==true)},"|")
end
-- Names alone are NOT identities. SpawnSequence may override stealth, health
-- and shields. Preserve the original signature before combat changes HP/speed.
function m.signature(e)
    local resist={}
    for k,v in pairs(e.resist or {}) do resist[#resist+1]=tostring(k)..":"..tostring(v) end
    table.sort(resist)
    return table.concat({family(e),tostring(e.maxHp or e.hp),tostring(e.maxShield or e.shield or 0),tostring(e.speed or 1),tostring(e.allReduction or 0),tostring(e.maxDamage or -1),table.concat(resist,",")},"|")
end
function m.selfTest()
    local a={type="test",hp=100,speed=2,resist={Bullet=0.25}}
    local b=table.clone(a) b.stealth=true
    local d=table.clone(a) d.shield=50
    assert(m.signature(a)~=m.signature(b),"stealth variant collision")
    assert(m.signature(a)~=m.signature(d),"shield variant collision")
    assert(m.signature(a)==m.signature(table.clone(a)),"unstable enemy identity")
    return true
end
local function adjusted(raw,e,kind,ignore)
    local resist=ignore and 0 or math.clamp((e.resist or {})[tostring(kind)] or 0,0,1)
    local d=raw*(1-resist)*(1-math.clamp(e.allReduction or 0,0,1))
    if e.maxDamage and e.maxDamage>=0 then d=math.min(d,e.maxDamage) end
    return math.max(0,d)
end
local function exposure(p,after)
    local total,early=0,0
    for _,w in ipairs(p.windows) do
        local a=math.max(w.a,after or 0)
        if w.b>a then
            local n=w.b-a
            total+=n
            early+=n/(1+(a+w.b)/70)
        end
    end
    return total,early
end
-- Integrated discounted exposure. Unlike total route coverage, this
-- credits an attack window relative to the enemy's CURRENT position.
local function speedExposure(p,after,scale)
    after=after or 0
    scale=math.max(1,scale or 24)
    local sum=0
    for _,w in ipairs(p.windows) do
        local a=math.max(0,w.a-after)
        local b=w.b-after
        if b>a then
            sum+=scale*(1/(1+a/scale)-1/(1+b/scale))
        end
    end
    return sum
end
function m.new(c,route,idx,profile,sites,goals,base,spacing,grenadeSpec,summon1,summon2,slice)
    local x={}
    local count=#c.economy.config.Waves
    local types,typeIndex,families={},{},{}
    local function register(e)
        if not e or not e.type then return end
        local k=m.signature(e)
        local i=typeIndex[k]
        if not i then
            i=#types+1
            typeIndex[k]=i
            types[i]=e
            local f=family(e)
            local bucket=families[f] or {}
            families[f]=bucket
            bucket[#bucket+1]=i
            for _,child in ipairs(e.kids or {}) do register(child) end
        end
        return i
    end
    local function identify(e)
        local exact=typeIndex[e.capitalKey or m.signature(e)]
        if exact then return exact end
        -- Live snapshots contain residual shield and modified movement speed.
        -- Never substitute a non-stealth template for a stealth enemy.
        local bucket=families[family(e)]
        if not bucket then return nil end
        local best,err=nil,math.huge
        for _,i in ipairs(bucket) do
            local t=types[i]
            local hp=e.maxHp or e.hp
            local diff=math.abs((t.hp or 0)-hp)+math.abs((t.shield or 0)-(e.maxShield or e.shield or 0))*0.25
            if diff<err then best,err=i,diff end
        end
        return best
    end
    local waves={}
    for wi=1,count do
        local load,total={},0
        local w=c.forecast.wave(wi)
        for _,e in ipairs(w and w.groups or {}) do
            local i=register(e)
            if i then
                local hp=(e.hp+(e.shield or 0))*(e.count or 1)
                load[i]=(load[i] or 0)+hp
                total+=hp
                for _,kid in ipairs(e.kids or {}) do
                    local j=register(kid)
                    if j then
                        local h=(kid.hp+(kid.shield or 0))*(e.count or 1)
                        load[j]=(load[j] or 0)+h
                        total+=h
                    end
                end
            end
        end
        local events={}
        for _,ev in ipairs(w and w.events or {}) do
            local e=ev.enemy
            local i=register(e)
            if i then
                local at=ev.at or 0
                local duration=route.length/math.max(0.1,e.speed or 1)
                events[#events+1]={at=at,i=i,delta=1}
                events[#events+1]={at=at+duration,i=i,delta=-1}
            end
        end
        table.sort(events,function(a,b)
            if a.at~=b.at then return a.at<b.at end
            return a.delta<b.delta
        end)
        local concurrent,peak={},{}
        for _,ev in ipairs(events) do
            concurrent[ev.i]=(concurrent[ev.i] or 0)+ev.delta
            peak[ev.i]=math.max(peak[ev.i] or 0,concurrent[ev.i])
        end
        waves[wi]={load=load,total=total,peak=peak}
    end
    for _,list in ipairs({summon1,summon2}) do for _,e in ipairs(list) do register(e) end end
    local n=#types
    local demand={}
    for i,e in ipairs(types) do demand[i]=math.max(1,e.hp+(e.shield or 0)) end
    local byKey,rate,abilityRate,rangeAbility={}, {}, {}, {}
    for _,st in ipairs(goals) do
        local k=key(st)
        byKey[k]=st
        local gun,ability={},{}
        local g=grenadeSpec(st)
        if g and (g.manual or g.passive or g.custom) then g=nil end
        rangeAbility[k]=g
        for i,e in ipairs(types) do
            local allowed=not e.air and (not e.stealth or st.stealthDetection)
            local speed=math.max(0.1,e.speed or 1)
            local burst=math.max(1,st.burstSize or 1)
            local cycle=math.max(0.05,st.reload or 1)+(burst-1)*math.max(0.05,st.burstInterval or 0)
            gun[i]=allowed and math.min(demand[i],adjusted(st.damage or 0,e,st.damageType,st.ignoreResistance))*burst/cycle/speed or 0
            ability[i]=allowed and g and adjusted(g.damage*(g.estimated and 0.65 or 1),e,g.kind,false)/math.max(0.05,g.cooldown)/speed*0.7 or 0
        end
        rate[k]=gun abilityRate[k]=ability
    end
    -- Preserve sites from every section rather than only the entrance.
    local selected,seen={},{}
    local function pick(metric,limit)
        local sorted=table.clone(sites)
        table.sort(sorted,function(a,b)
            local av,bv=metric(a),metric(b)
            if av~=bv then return av>bv end
            return a.i<b.i
        end)
        local added=0
        for _,s in ipairs(sorted) do
            if not seen[s.i] and metric(s)>0 then
                seen[s.i]=true selected[#selected+1]=s.pos added+=1
                if added>=limit then break end
            end
        end
    end
    pick(function(s) return s.a.length end,36)
    pick(function(s) return s.b.length end,36)
    pick(function(s) return s.a.length/(1+s.a.first/35) end,24)
    -- Keep entrance-facing sites even if their full-route coverage is low.
    pick(function(s) return speedExposure(s.a,0,24) end,36)
    pick(function(s) return speedExposure(s.b,0,24) end,24)
    for sector=1,8 do
        pick(function(s) return (s.b.sectors[sector] or 0)+(s.a.sectors[sector] or 0) end,12)
        if slice then slice() end
    end
    local geometry={}
    local function shape(pos,st,currentSlice)
        local list=geometry[pos]
        if not list then list={} geometry[pos]=list end
        local k=key(st)
        if list[k] then return list[k] end
        local gun=profile(pos,st.range,idx,currentSlice)
        local a,b=exposure(gun)
        local g=rangeAbility[k]
        local grenade=g and profile(pos,g.range,idx,currentSlice,g.independent==true) or nil
        local d,e=0,0
        if grenade then d,e=exposure(grenade) end
        local v={gun=gun,grenade=grenade,length=a,early=b,gLength=d,gEarly=e,
            fast=speedExposure(gun,0,24),gFast=grenade and speedExposure(grenade,0,24) or 0}
        list[k]=v
        return v
    end
    local function nextStep(old,goal,batch,budget)
        if not old then return base end
        local a,b=old.path1,old.path2
        local function candidate(path)
            local target=path==1 and goal.path1 or goal.path2
            local from=path==1 and a or b
            for level=(batch and target or math.min(target,from+1)),from+1,-1 do
                local st=byKey[path==1 and level*10+b or a*10+level]
                if st and st.cost-old.cost<=budget then return st end
            end
        end
        local one,two=candidate(1),candidate(2)
        if not one then return two end
        if not two then return one end
        local function rank(st)
            return ((st.dps or 0)-(old.dps or 0)+0.2*(st.range-old.range))/math.max(1,st.cost-old.cost)
        end
        return rank(one)>=rank(two) and one or two
    end
    function x.choose(z,wi,age,opt,cap,chain,workSlice)
        local function pause() if workSlice then workSlice() end end
        local current,progress,weights,portfolio,urgency={}, {}, {}, {}, {}
        local required={}
        local threats={}
        local total=0
        for _,e in ipairs(z.enemies) do
            local i=identify(e)
            if i and not e.dead and not e.air then
                local hp=math.max(0,e.hp+(e.shield or 0))
                current[i]=(current[i] or 0)+hp
                progress[i]=(progress[i] or 0)+hp*(e.dist or 0)
                local eta=math.max(0.25,(route.length-(e.dist or 0))/math.max(0.1,e.speed or 1))
                urgency[i]=(urgency[i] or 0)+hp/(1+eta/12)
                if hp>0 and not e.invulnerable and not e.noDamage and not e.untargetable and not e.stasis then
                    threats[#threats+1]={i=i,e=e,hp=hp,eta=eta,dist=e.dist or 0,rank=hp/(1+eta/8)}
                end
                total+=hp
            end
        end
        local w=c.forecast.wave(wi)
        local terminal=wi==count and w and age>=w.last+1
        local speedMode=opt.speedPlacement==true
        -- Once final enemies appear, value time to damage instead of only
        -- exposure before the exit, even before the last scheduled spawn.
        local speedFinal=speedMode and wi==count and total>0
        if terminal and total<=0 then return end
        for i=1,n do
            local weight=0
            local need=demand[i]
            if not terminal then
                for off=0,(opt.lookAhead or 4)-1 do
                    local wave=waves[math.max(1,wi)+off]
                    if not wave then break end
                    local fraction=(wave.load[i] or 0)/math.max(1,wave.total)/(1+off*0.65)
                    if opt.throughputMode then
                        -- DPS needed to beat the travel deadline. The exposure
                        -- matrix itself already contains inverse speed.
                        fraction*=math.max(0.1,types[i].speed or 1)^0.65
                        local simultaneous=math.max(1,wave.peak[i] or 1)
                        need=math.max(need,demand[i]*(1+(simultaneous-1)*(opt.crowdFactor or 0.6))/(1+off*0.15))
                    end
                    weight+=fraction
                end
            end
            weight+=(opt.liveWeight or 0.8)*(current[i] or 0)/math.max(1,total)
            if terminal then weight+=2*(urgency[i] or 0)/math.max(1,total) end
            if opt.focusType==types[i].type then weight*=opt.focusWeight or 2 end
            required[i]=opt.throughputMode and math.max(need,current[i] or 0) or demand[i]
            weights[i]=weight
            portfolio[i]=0
            progress[i]=(progress[i] or 0)/math.max(1,current[i] or 0)
        end
        local function lengths(v,i)
            if speedFinal then
                local scale=math.max(1,(types[i].speed or 1)*8)
                local a=exposure(v.gun,progress[i])
                local b=speedExposure(v.gun,progress[i],scale)
                local d=v.grenade and exposure(v.grenade,progress[i]) or 0
                local e=v.grenade and speedExposure(v.grenade,progress[i],scale) or 0
                return a,b,d,e
            end
            if not terminal then return v.length,v.early,v.gLength,v.gEarly end
            local a,b=exposure(v.gun,progress[i])
            local d,e=0,0
            if v.grenade then d,e=exposure(v.grenade,progress[i]) end
            return a,b,d,e
        end
        for _,t in ipairs(z.towers) do
            pause()
            local k=key(t.st)
            local v=shape(t.pos,t.st,pause)
            for i=1,n do
                if weights[i]>0 then
                    local a,b,d,e=lengths(v,i)
                    if speedMode then
                        a=0.25*a+0.75*(speedFinal and b or v.fast)
                        d=0.25*d+0.75*(speedFinal and e or v.gFast)
                    end
                    portfolio[i]+=a*rate[k][i]+d*abilityRate[k][i]
                end
            end
        end
        local active={}
        for i=1,n do
            local hp=demand[i]
            weights[i]/=math.max(10,hp)^(opt.hpExponent or 0.5)
            weights[i]/=(1+portfolio[i]/required[i]*(opt.saturation or 0.3))^(opt.saturationPower or 1.5)
            if weights[i]>0 then active[#active+1]=i end
        end
        -- Factor the dot product out of the site loop: O(S*E+P*S), not O(P*S*E).
        local weightedGun,weightedAbility={},{}
        for _,st in ipairs(goals) do
            local k=key(st)
            local a,b=0,0
            for _,i in ipairs(active) do
                a+=weights[i]*rate[k][i]
                b+=weights[i]*abilityRate[k][i]
            end
            weightedGun[k]=a weightedAbility[k]=b
        end
        local early=terminal and 0 or opt.timeWeight or 0.6
        local earlyWeight=math.max(1.5,opt.speedWeight or 2.8)
        local function value(pos,st)
            local k=key(st)
            local v=shape(pos,st,pause)
            if speedMode and not speedFinal then
                return (0.25*v.length+earlyWeight*v.fast)*weightedGun[k]
                    +(0.25*v.gLength+earlyWeight*v.gFast)*weightedAbility[k]
            end
            if not terminal and not speedFinal then return (v.length+early*v.early)*weightedGun[k]+(v.gLength+early*v.gEarly)*weightedAbility[k] end
            local sum=0
            for _,i in ipairs(active) do
                local a,b,d,e=lengths(v,i)
                if speedFinal then
                    sum+=weights[i]*((0.15*a+earlyWeight*b)*rate[k][i]+(0.15*d+earlyWeight*e)*abilityRate[k][i])
                else
                    sum+=weights[i]*((a+early*b)*rate[k][i]+(d+early*e)*abilityRate[k][i])
                end
            end
            return sum
        end
        -- Remaining-path damage uses real speed, actual health and individual
        -- deadlines. This is a conservative screening heuristic; replay still
        -- checks bursts, targeting, healing, summons and cash exactly as before.
        local urgent={}
        if opt.deadlineMode and #threats>0 then
            table.sort(threats,function(a,b) return a.rank>b.rank end)
            local picked={}
            for _,q in ipairs(threats) do
                local bucket=q.i..":"..math.floor(q.dist/math.max(1,route.length)*4)
                if not picked[bucket] then
                    picked[bucket]=true urgent[#urgent+1]=q
                    if #urgent>=10 then break end
                end
            end
        end
        local function remaining(pos,st,q,delay,fast)
            local k=key(st)
            local geom=shape(pos,st,pause)
            local speed=math.max(0.1,q.e.speed or 1)
            if (q.e.sludgeUntil or 0)>z.time then speed*=1.8 end
            local from=q.dist+speed*(delay or 0)
            local a=exposure(geom.gun,from)
            local b=geom.grenade and exposure(geom.grenade,from) or 0
            if fast then
                local scale=speed*8
                a=0.15*a+earlyWeight*speedExposure(geom.gun,from,scale)
                b=0.15*b+earlyWeight*(geom.grenade and speedExposure(geom.grenade,from,scale) or 0)
                local discount=1/(1+(delay or 0)/8)^2
                a*=discount b*=discount
            end
            local templateSpeed=math.max(0.1,types[q.i].speed or 1)
            return (a*rate[k][q.i]+b*abilityRate[k][q.i])*templateSpeed/speed
        end
        local pressure,liveMass=0,0
        for _,q in ipairs(urgent) do
            local coverage=0
            for _,t in ipairs(z.towers) do
                pause()
                coverage+=remaining(t.pos,t.st,q,math.max(0,(t.stunUntil or 0)-z.time))
            end
            -- Other enemies consume firing time. Discount optimistic
            -- independent target damage instead of assuming unlimited service.
            q.coverage=coverage/(1+math.max(0,#z.enemies-1)*(opt.contention or 0.07))
            q.deficit=math.max(0,q.hp-q.coverage)
            q.weight=1/(1+q.eta/12)
            if opt.focusType==q.e.type then q.weight*=opt.focusWeight or 2 end
            pressure+=q.deficit*q.weight
            liveMass+=q.hp*q.weight
        end
        local urgentMode=#urgent>0 and pressure>math.max(8,math.min(z.lives*(opt.urgentRisk or 0.18),liveMass*(opt.urgentRisk and 0.35 or 0.12)))
        local function marginal(pos,old,goal,delay)
            local result=0
            for _,q in ipairs(urgent) do
                local before=old and remaining(pos,old,q,0,speedMode) or 0
                local after=old and math.min(before,remaining(pos,old,q,delay,speedMode)) or 0
                local improvement=remaining(pos,goal,q,delay,speedMode)-after
                result+=math.min(speedMode and q.hp or q.deficit,improvement)*q.weight
            end
            return result
        end
        local branchActive=opt.branchPick and z.branchStage~=opt.branchStart
        if chain and opt.commitChain and not branchActive and (not urgentMode or opt.throughputMode or terminal and opt.batchUpgrades) then
            for _,t in ipairs(z.towers) do
                if (t.pos-chain.pos).Magnitude<0.1 then
                    local goal=byKey[chain.path1*10+chain.path2]
                    if goal and goal.cost>t.st.cost and goal.cost-t.st.cost<=z.cash and goal.path1>=t.st.path1 and goal.path2>=t.st.path2 and (not terminal or value(t.pos,goal)>value(t.pos,t.st)) and (not urgentMode or not opt.throughputMode or marginal(t.pos,t.st,goal,0.9)>0) then
                        local step=nextStep(t.st,goal,opt.batchUpgrades,z.cash)
                        if step then return {v=t,pos=t.pos,step=step,goal=goal,query=opt.vectorQuery or 0} end
                    end
                    break
                end
            end
        end
        local best,bestRank,waitRank=nil,0,0
        local horizon=opt.capitalHorizon or 30
        local projected=math.max(0,z.cashRate or 0)*horizon
        local budget=z.cash+(wi<count and math.min((opt.reserve or 0)*math.max(250,z.cash*0.4),projected) or 0)
        local exponent=(terminal or speedFinal) and 0 or opt.priceExponent or 0.5
        local shortlist={}
        local groupOptions={}
        local function offer(item)
            local n=#shortlist
            if n>=24 and item.rank<=shortlist[n].rank then return end
            local j=n+1
            while j>1 and item.rank>shortlist[j-1].rank do
                shortlist[j]=shortlist[j-1] j-=1
            end
            shortlist[j]=item
            if #shortlist>24 then shortlist[25]=nil end
        end
        local function scan(t,pos)
            local old=t and t.st
            local cost0=old and old.cost or 0
            local oldValue=old and value(pos,old) or 0
            for j,goal in ipairs(goals) do
                if j%12==0 then pause() end
                local cost=goal.cost-cost0
                if cost>budget then break end
                if cost>0 and (not old or goal.path1>=old.path1 and goal.path2>=old.path2) then
                    local step=nextStep(old,goal,opt.batchUpgrades,z.cash)
                    if step and step.cost-cost0<=z.cash then
                        local gain=value(pos,goal)-oldValue
                        local missing=math.max(0,cost-z.cash)
                        local da=goal.path1-(old and old.path1 or 0)
                        local db=goal.path2-(old and old.path2 or 0)
                        local steps=(opt.batchUpgrades and ((da>0 and 1 or 0)+(db>0 and 1 or 0)) or da+db)+(old and 0 or 1)
                        local delay=missing/math.max(1,z.cashRate or 0)+0.45*steps
                        local rank=gain/math.max(1,cost)^exponent/(1+delay/18)
                        if not old then rank*=opt.siteBias or 1 end
                        if cost<=z.cash then
                            local item={v=t,pos=pos,step=step,goal=goal,query=opt.vectorQuery or 0,rank=rank,cost=cost,delay=delay}
                            if rank>bestRank then bestRank=rank best=item end
                            if urgentMode or branchActive then offer(item) end
                            if opt.groupPlacement and (not groupOptions[pos] or item.rank>groupOptions[pos].rank) then
                                groupOptions[pos]=item
                            end
                        elseif rank>waitRank then waitRank=rank end
                    end
                end
            end
        end
        for _,t in ipairs(z.towers) do pause() scan(t,t.pos) end
        if #z.towers<cap and z.cash>=base.cost then
            local candidates=selected
            if terminal or speedFinal then
                candidates={}
                for _,item in ipairs(sites) do candidates[#candidates+1]=item.pos end
            end
            for _,pos in ipairs(candidates) do
                pause()
                local free=true
                for _,t in ipairs(z.towers) do if (t.pos-pos).Magnitude<spacing-0.01 then free=false break end end
                if free then scan(nil,pos) end
            end
        end
        if urgentMode then
            -- Ensure immediate upgrades and placements compete with full chains.
            -- Add deadline-focused candidates that may have poor global value.
            local urgentBest,urgentRank=nil,0
            local function test(item)
                local old=item.v and item.v.st
                local benefit=marginal(item.pos,old,item.goal,item.delay)
                local rank=benefit/math.max(1,item.cost)^(terminal and 0 or opt.throughputMode and math.min(0.15,opt.priceExponent or 0.15) or 0.25)
                if rank>urgentRank then urgentBest,urgentRank=item,rank end
            end
            for _,item in ipairs(shortlist) do pause() test(item) end
            for _,t in ipairs(z.towers) do
                pause()
                local a,b=t.st.path1,t.st.path2
                for _,step in ipairs({byKey[(a+1)*10+b] or false,byKey[a*10+b+1] or false}) do
                    if step and step.cost>t.st.cost and step.cost-t.st.cost<=z.cash then
                        test({v=t,pos=t.pos,step=step,goal=step,query=t.pendingQuery or t.query or 0,cost=step.cost-t.st.cost,delay=0.45})
                    end
                end
            end
            if #z.towers<cap and z.cash>=base.cost then
                -- Top affordable final-site solutions must be evaluated using
                -- actual remaining route, not only the global-value shortlist.
                local urgentSites=selected
                if terminal or speedFinal then
                    urgentSites={}
                    for _,site in ipairs(sites) do urgentSites[#urgentSites+1]=site.pos end
                end
                for _,pos in ipairs(urgentSites) do
                    pause()
                    local free=true
                    for _,t in ipairs(z.towers) do if (t.pos-pos).Magnitude<spacing-0.01 then free=false break end end
                    if free then
                        for _,goal in ipairs(goals) do
                            if goal.cost>z.cash then break end
                            local commands=opt.batchUpgrades and (1+(goal.path1>0 and 1 or 0)+(goal.path2>0 and 1 or 0)) or (1+goal.path1+goal.path2)
                            test({pos=pos,step=base,goal=goal,query=opt.vectorQuery or 0,cost=goal.cost,delay=0.45*commands})
                        end
                    end
                end
            end
            if urgentBest and urgentRank>0 then return urgentBest end
        end
        -- Do not indefinitely save money when current enemies are already
        -- near the exit and a useful affordable investment exists.
        local emergency=false
        if best and total>0 and opt.emergencySpend then
            for _,i in ipairs(active) do
                if (urgency[i] or 0)>0 and portfolio[i]<demand[i]*0.8 and progress[i]>route.length*0.55 then emergency=true break end
            end
        end
        if wi<count and not emergency and not urgentMode and #z.towers>0 and z.cash>200 and waitRank>bestRank*(opt.portfolioWait or 1.35) then return end
        -- Bounded two-investment lookahead. The screening model allocates
        -- each tower's firing time to one sampled enemy per time bucket.
        -- It is a proposal generator; the full discrete wave replay decides.
        local function groupChoice()
            if not opt.groupPlacement or not best or z.cash<base.cost*2 then return nil end
            local options={}
            for _,item in pairs(groupOptions) do options[#options+1]=item end
            table.sort(options,function(a,b)
                if a.rank~=b.rank then return a.rank>b.rank end
                if a.pos.X~=b.pos.X then return a.pos.X<b.pos.X end
                if a.pos.Z~=b.pos.Z then return a.pos.Z<b.pos.Z end
                return a.pos.Y<b.pos.Y
            end)
            local pool,places,upgrades={},0,0
            for _,item in ipairs(options) do
                if item.v and upgrades<4 then
                    upgrades+=1 pool[#pool+1]=item
                elseif not item.v and places<6 then
                    places+=1 pool[#pool+1]=item
                end
                if #pool>=10 then break end
            end
            if #pool<2 then return nil end
            local samples={}
            local seen={}
            local function addSample(e,i,dist,spawn,weight,hp)
                if not i or not e or e.air or #samples>=6 then return end
                local speed=math.max(0.1,e.speed or 1)
                local d=math.max(0,dist or 0)
                local h=math.max(1,hp or (e.hp+(e.shield or 0)))
                if spawn>=20 then return end
                samples[#samples+1]={i=i,e=e,d=d,spawn=spawn,hp=h,speed=speed,weight=weight}
            end
            table.sort(threats,function(a,b)
                if a.rank~=b.rank then return a.rank>b.rank end
                return tostring(a.e.id)<tostring(b.e.id)
            end)
            for _,q in ipairs(threats) do
                local tag=q.i..":"..math.floor(q.dist/12)
                if not seen[tag] then
                    seen[tag]=true
                    addSample(q.e,q.i,q.dist,0,1.3,q.hp)
                    if #samples>=3 then break end
                end
            end
            -- Sample actual scheduled events, not a fictional constant stream.
            -- One representative per variant, keeping the earliest event.
            local function future(index,shift)
                local f=c.forecast.wave(index)
                if not f then return end
                local picked={}
                for _,ev in ipairs(f.events or {}) do
                    local e=ev.enemy
                    local i=identify(e)
                    local at=shift+(ev.at or 0)
                    if i and not e.air and at>=0 and at<20 and not picked[i] then
                        picked[i]=true
                        addSample(e,i,0,at,index==wi and 0.9 or 0.65)
                        if #samples>=6 then return end
                    end
                end
            end
            if wi>0 then future(wi,-age) end
            if wi<count and #samples<6 then
                local wait=wi==0 and math.max(0,(c.economy.config.SetUpTime or 15)-age)
                    or math.max(0,math.max(20.25,w and w.last or 0)-age)
                future(wi+1,wait)
            end
            if #samples==0 then return nil end
            local bins,dt=12,2
            local function matrix(pos,st,delay,old)
                local result={}
                local geom=shape(pos,st,pause)
                local prior=old and shape(pos,old,pause)
                local k=key(st)
                local oldKey=old and key(old)
                local function damage(g,sk,q,lo,hi)
                    if not g or hi<=lo then return 0 end
                    local from=q.d+q.speed*math.max(0,lo-q.spawn)
                    local to=q.d+q.speed*math.max(0,hi-q.spawn)
                    if from>=route.length then return 0 end
                    local function overlap(p)
                        local total=0
                        if p then
                            for _,v in ipairs(p.windows) do
                                total+=math.max(0,math.min(v.b,to)-math.max(v.a,from))
                            end
                        end
                        return total
                    end
                    local ratio=math.max(0.1,types[q.i].speed or 1)/q.speed
                    return (overlap(g.gun)*rate[sk][q.i]+overlap(g.grenade)*abilityRate[sk][q.i])*ratio
                end
                for b=1,bins do
                    local row={}
                    for j,q in ipairs(samples) do
                        local lo=math.max((b-1)*dt,q.spawn,delay)
                        local hi=b*dt
                        local d=damage(geom,k,q,lo,hi)
                        if old then d-=damage(prior,oldKey,q,lo,hi) end
                        row[j]=math.max(0,d)
                    end
                    result[b]=row
                end
                return result
            end
            local function residual()
                local hp={}
                for j,q in ipairs(samples) do hp[j]=q.hp end
                return hp
            end
            local function apply(row,hp,b)
                local chosen,rank
                for j,q in ipairs(samples) do
                    local d=math.min(hp[j],row[j] or 0)
                    if d>0 and q.spawn<b*dt then
                        local v=d*q.weight/math.max(1,q.hp)
                        if not rank or v>rank then chosen,rank=j,v end
                    end
                end
                if chosen then
                    local d=math.min(hp[chosen],row[chosen])
                    hp[chosen]-=d
                    return chosen,d
                end
            end
            local baselineRows={}
            local hp=residual()
            local towerRows={}
            for _,t in ipairs(z.towers) do
                pause()
                towerRows[#towerRows+1]=matrix(t.pos,t.st,math.max(0,(t.stunUntil or 0)-z.time))
            end
            for b=1,bins do
                local row={}
                for j=1,#samples do row[j]=0 end
                for _,m in ipairs(towerRows) do
                    local j,d=apply(m[b],hp,b)
                    if j then row[j]+=d end
                end
                baselineRows[b]=row
            end
            local function evaluate(a,b)
                local remain=residual()
                local loss=0
                for k=1,bins do
                    for j=1,#samples do remain[j]=math.max(0,remain[j]-baselineRows[k][j]) end
                    if a then apply(a[k],remain,k) end
                    if b then apply(b[k],remain,k) end
                    local tail=0
                    for j,q in ipairs(samples) do
                        if q.spawn<k*dt then
                            local fraction=remain[j]/q.hp
                            loss+=fraction*q.weight*dt
                            tail=math.max(tail,fraction*q.weight)
                        end
                    end
                    loss+=tail*dt
                end
                for j,q in ipairs(samples) do loss+=remain[j]/q.hp*q.weight*8 end
                return loss
            end
            local baseLoss=evaluate()
            if baseLoss<=0.01 then return nil end
            local rows,late,solo={},{},{}
            local bestItem,bestGain=nil,0
            for i,item in ipairs(pool) do
                pause()
                local old=item.v and item.v.st
                rows[i]=matrix(item.pos,item.goal,item.delay,old)
                solo[i]=baseLoss-evaluate(rows[i])
                local score=solo[i]/(1+item.cost/math.max(1,z.cash)*0.20)
                if score>bestGain then bestItem,bestGain=item,score end
            end
            local firstChoice=bestItem
            for i,a in ipairs(pool) do
                for j,b in ipairs(pool) do
                    if i~=j and a.cost+b.cost<=z.cash and
                        #z.towers+(a.v and 0 or 1)+(b.v and 0 or 1)<=cap and
                        (a.pos-b.pos).Magnitude>=spacing-0.01 then
                        pause()
                        if not late[j] then late[j]=matrix(b.pos,b.goal,b.delay+0.9,b.v and b.v.st) end
                        local gain=baseLoss-evaluate(rows[i],late[j])
                        local score=gain/(1+(a.cost+b.cost)/math.max(1,z.cash)*0.20)
                        if score>bestGain+0.01 and solo[i]>=-0.01 then
                            bestGain=score firstChoice=a
                        end
                    end
                end
            end
            if bestGain>0.02 and firstChoice then return firstChoice end
        end
        local group=groupChoice()
        if group then return group end
        if branchActive and best then
            local alternative=0
            for _,item in ipairs(shortlist) do
                if item.rank>=bestRank*0.8 and (item.v~=best.v or (item.pos-best.pos).Magnitude>spacing*1.5 or key(item.goal)~=key(best.goal)) then
                    alternative+=1
                    if alternative>=opt.branchPick-1 then return item end
                end
            end
        end
        return best
    end
    -- A beam boundary must retain combat-ready portfolios, not simply states
    -- with the most cash. The estimate ranks future coverage only; actual HP,
    -- income, leaks and time are measured by the discrete simulator.
    function x.readiness(z,wi,workSlice)
        local capacity={}
        for i=1,n do capacity[i]=0 end
        for _,t in ipairs(z.towers) do
            if workSlice then workSlice() end
            local k=key(t.st)
            local g=shape(t.pos,t.st,workSlice)
            for i=1,n do capacity[i]+=g.length*rate[k][i]+g.gLength*abilityRate[k][i] end
        end
        local sum,weight=0,0
        for j=math.max(1,wi),math.min(count,wi+2) do
            local w=waves[j]
            local discount=1/(1+(j-wi)*0.7)
            for i,h in pairs(w.load) do
                local importance=discount*h/math.max(1,w.total)
                local need=demand[i]*(1+0.65*math.max(0,(w.peak[i] or 1)-1))
                local ratio=capacity[i]/math.max(1,need)
                sum+=importance*math.log(1+math.min(4,ratio))
                weight+=importance
            end
        end
        return sum/math.max(0.001,weight)
    end
    -- Exact segment/sphere exit bound; intentionally ignores LOS for safe liquidation.
    local exitCache={}
    function x.expired(t,first)
        local k=key(t.st)
        local row=exitCache[t.pos]
        if not row then row={} exitCache[t.pos]=row end
        local bound=row[k]
        if bound==nil then
            local reach=0
            for _,st in ipairs(goals) do
                if st.path1>=t.st.path1 and st.path2>=t.st.path2 then
                    reach=math.max(reach,st.range)
                    local g=rangeAbility[key(st)]
                    if g then reach=math.max(reach,g.range) end
                end
            end
            reach+=2
            bound=-math.huge
            for i=2,#route.points do
                local a=route.points[i-1]
                local v=route.points[i]-a
                local len=v.Magnitude
                if len>0 then
                    local u=v/len
                    local q=t.pos-a
                    local center=q:Dot(u)
                    local h=(q-u*center).Magnitude
                    if h<=reach then
                        local d=math.sqrt(math.max(0,reach*reach-h*h))
                        if center+d>=0 and center-d<=len then
                            bound=math.max(bound,route.lengths[i-1]+math.min(len,center+d))
                        end
                    end
                end
            end
            row[k]=bound
        end
        return bound<first
    end
    return x
end
return m
