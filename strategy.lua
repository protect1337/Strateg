local m={version="adaptive-v41"}

function m.new(c,routes,los,spots,initSlice)
    local x={}
    local cfg=c.economy.config
    local maxWave=#cfg.Waves
    local stats={}
    local base=c.ranger.stats(0,0)
    local radius=base.radius or 1.5
    local spacing=radius*2+0.005
    for _,v in ipairs(c.ranger.all()) do stats[v.path1*10+v.path2]=v end
    local maxRange=base.range
    for _,st in pairs(stats) do maxRange=math.max(maxRange,st.range) end
    local abilityCatalog=c.ability.catalog(c.resources)
    local grenadeSpecs={}
    local function grenadeSpec(st)
        if st.path2<4 then return nil end
        local name=st.path2==5 and "GrenadeLevel2" or "GrenadeLevel1"
        local key=st.path1*10+st.path2
        if not grenadeSpecs[key] then grenadeSpecs[key]=c.ability.spec(name,abilityCatalog[name],st.range) end
        return grenadeSpecs[key]
    end
    local profiles={}
    local routePoints={}
    for idx,r in pairs(routes) do
        local p={}
        for d=0,math.ceil(r.length) do
            if initSlice and d%32==0 then initSlice() end
            p[d]=c.physics.at(r,d)
        end
        routePoints[idx]=p
    end
    local function profile(pos,range,idx,slice,independent)
        local k=string.format("%.3f:%.3f:%.3f:%.2f:%s:%s",pos.X,pos.Y,pos.Z,range,tostring(idx),tostring(independent==true))
        if profiles[k] then return profiles[k] end
        local hit={}
        local length,first=0,math.huge
        for d,p in pairs(routePoints[idx]) do
            if slice and d%32==0 then slice() end
            if (p-pos).Magnitude<=range-0.2 and (independent or los(pos,p)) then
                hit[d]=true
                length+=1
                first=math.min(first,d)
            end
        end
        local windows={}
        local sectors={}
        local routeLength=routes[idx].length
        local open
        for d=0,math.ceil(routeLength) do
            if hit[d] and d<routeLength then
                if not open then open=d end
                local bin=math.min(8,1+math.floor(d/math.max(1,routeLength)*8))
                sectors[bin]=(sectors[bin] or 0)+math.min(1,routeLength-d)
            elseif open then
                windows[#windows+1]={a=open,b=math.min(d,routeLength)}
                open=nil
            end
        end
        local v={hit=hit,length=length,first=first,windows=windows,sectors=sectors,pos=pos,range=range}
        profiles[k]=v
        return v
    end
    local function tail(p,d,stride,last)
        local key="tail"..stride
        local a=p[key]
        if not a then
            a={}
            for i=last,0,-1 do a[i]=(p.hit[i] and stride or 0)+(a[i+stride] or 0) end
            p[key]=a
        end
        return a[d] or 0
    end
    local siteProfiles={}
    -- Allocate each time bucket according to the actual query mode.  The
    -- occupancy model is a shortlist heuristic; discrete combat validates it.
    local function priority(mode,d,hp)
        if mode==1 then return -d elseif mode==2 then return hp elseif mode==3 then return -hp end
        return d
    end
    local function allocate(buckets,result,width,mode,slice)
        for k,bucket in pairs(buckets) do
            if slice then slice() end
            local entries={}
            local total=0
            for id,v in pairs(bucket) do
                local occupied=math.min(width,v.mass,v.support)
                if occupied>1e-6 then
                    entries[#entries+1]={id=id,v=v,occupied=occupied,rank=priority(mode,v.progress/v.mass,v.hp)}
                    total+=occupied
                end
            end
            table.sort(entries,function(a,b)
                if a.rank~=b.rank then return a.rank>b.rank end
                return a.id<b.id
            end)
            local left=width
            for _,item in ipairs(entries) do
                local seconds=mode==-1 and item.occupied*math.min(1,width/math.max(1e-6,total)) or math.min(left,item.occupied)
                left=math.max(0,left-seconds)
                local v=result[item.id]
                v.seconds+=seconds
                v.enemySeconds+=item.v.mass
                v.earlySeconds+=seconds/(1+k*width/30)
            end
        end
        return result
    end
    local function fireBudget(p,wi,detect,slice,mode)
        mode=mode or 0
        p.fireBudget=p.fireBudget or {}
        local key=tostring(wi)..":"..tostring(detect==true)..":"..mode
        if p.fireBudget[key] then return p.fireBudget[key] end
        local w=c.forecast.wave(wi)
        local result={}
        if not w then return result end
        local buckets={}
        local width=2
        local function square(x) return math.max(0,x)^2*0.5 end
        for gi,g in ipairs(w.groups or {}) do
            result[gi]={seconds=0,enemySeconds=0,earlySeconds=0}
            if not g.air and (not g.stealth or detect) then
                local speed=math.max(0.1,g.speed or 1)
                local n=math.max(1,g.count or 1)
                local first,last=g.first or 0,g.last or 0
                for _,v in ipairs(p.windows) do
                    local a,b=v.a/speed,v.b/speed
                    local start,finish=first+a,last+b
                    local function integral(t)
                        if last-first<0.0001 then return n*math.clamp(t-start,0,b-a) end
                        return n/(last-first)*(square(t-first-a)-square(t-last-a)-square(t-first-b)+square(t-last-b))
                    end
                    for k=math.floor(start/width),math.ceil(finish/width)-1 do
                        if slice and k%16==0 then slice() end
                        local lo,hi=k*width,(k+1)*width
                        local mass=math.max(0,integral(hi)-integral(lo))
                        if mass>0.00001 then
                            local bucket=buckets[k] or {}
                            buckets[k]=bucket
                            local item=bucket[gi] or {mass=0,support=0,progress=0,hp=g.hp+(g.shield or 0)}
                            bucket[gi]=item
                            local mid=math.clamp((lo+hi)*0.5,start,finish)
                            local earliest=math.clamp(mid-b,first,last)
                            local latest=math.clamp(mid-a,first,last)
                            local progress=math.clamp((mid-(earliest+latest)*0.5)*speed,v.a,v.b)
                            item.mass+=mass
                            item.support+=math.max(0,math.min(hi,finish)-math.max(lo,start))
                            item.progress+=progress*mass
                        end
                    end
                end
            end
            if slice then slice() end
        end
        allocate(buckets,result,width,mode,slice)
        p.fireBudget[key]=result
        return result
    end
    local minPrice=base.cost
    for _,st in pairs(stats) do
        for _,n in ipairs({stats[(st.path1+1)*10+st.path2] or false,stats[st.path1*10+st.path2+1] or false}) do
            if n and n.cost>st.cost then minPrice=math.min(minPrice,n.cost-st.cost) end
        end
    end
    local goals=c.ranger.all()
    table.sort(goals,function(a,b)
        if a.cost~=b.cost then return a.cost<b.cost end
        return a.path1*10+a.path2<b.path1*10+b.path2
    end)
    local function bossKids(name)
        local out={}
        local ok,ability=pcall(c.resources.GetEnemyAbilityConfig,name)
        if not ok or not ability then return out end
        for _,g in ipairs(ability.SpawnEnemies or {}) do
            local ok2,v=pcall(c.resources.GetEnemyConfig,g.EnemyType)
            if ok2 and v then
                local resist={}
                for _,d in pairs(v.DamageReductionTable or {}) do resist[tostring(d.DamageType)]=d.DamageReduction end
                for i=1,g.Count or 0 do
                    out[#out+1]={type=g.EnemyType,hp=v.Health,shield=v.Shield or 0,speed=v.Speed,resist=resist,noCash=v.NoCash,stealth=v.Stealth,air=v.AirUnit,offset=g.MaxSpawnOffsetStuds or 0}
                end
            end
        end
        return out
    end
    local summon1=bossKids("PlagueDoctorSummonFirst")
    local summon2=bossKids("PlagueDoctorSummon")
    local bossDataOK=#summon1==15 and #summon2==14
    local policies={}
    -- No level, upgrade branch, or tower-count target is a policy parameter.
    for i=1,36 do
        policies[i]={allocator=5,grenades=true,capitalHorizon=({18,30,50,75})[(i-1)%4+1],lookAhead=({2,3,5})[(i-1)%3+1],priceExponent=({0.35,0.65,0.9})[(i-1)%3+1],timeWeight=({0.15,0.4,0.75})[(math.floor((i-1)/3))%3+1],portfolioWait=({1,1.3,1.7})[(math.floor((i-1)/4))%3+1],risk=({0.85,1,1.2})[(i-1)%3+1],siteBreadth=({4,6,8})[(i-1)%3+1],querySearch=i%4~=0,commitChain=i%3~=0,fast=i%3~=1,earlySkip=false,skipDelay=({0,3,8,15})[(i-1)%4+1]}
    end
    -- Independent capital-allocation starts: explore complete investments
    -- with different cost sensitivity, not a preferred tower tier or branch.
    for i=1,3 do
        local p=table.clone(policies[i])
        p.capitalMode=true
        p.capitalHorizon=({45,70,95})[i]
        p.lookAhead=({3,4,5})[i]
        p.priceExponent=({0.10,0.25,0.55})[i]
        p.portfolioWait=1.05
        p.siteBreadth=8
        p.querySearch=true p.commitChain=true p.fast=false
        table.insert(policies,i,p)
    end
    -- Diverse, map-independent allocation policies. Parameters are not plans.
    -- The first configurations came from the offline mathematical experiment.
    local roots={
        {2,-0.045381,0.21177,12,1.0347,999,1,1.25,0.35,0.68736,0.39224,1.5651,1.0552},
        {8,0.29014,2.4831,4,0.3258,5,0,2,0.18,0.62508,0.5772,2.1042,1.4231},
        {6,0.41764,0.67055,12,0.71011,12,0,0.75,0.08,0.50302,0.20467,2.4211,1.2814},
        {4,0.30683,0.29515,6,0.75489,999,1,1.25,0.08,0.47472,0.44457,1.224,1.5762},
        {7,0.49614,0.45966,6,0.73727,25,0,3,0.18,0.65371,0.31355,2.0686,1.1785},
        {4,0.43438,0.2413,9,0.07886,0,1,0.75,0.18,0.62486,0.1291,1.7863,1.1967},
        {7,0.1379,0.41121,12,0.92088,25,1,2,0.35,0.8443,0.3761,1.5864,1.4507},
        {7,0.25334,0.60177,4,0.16141,999,0,1.25,0.18,0.55859,0.95739,2.2523,1.2246},
        {8,0.41093,0.33535,6,0.8851,0,1,1.25,0.18,0.37498,0.49419,2.2141,1.1532},
        {5,0.0083027,0.91601,12,1.2084,5,1,2,0.35,0.48074,0.27008,2.1745,1.2086},
        {8,0.16433,0.50491,4,0.37983,12,1,0.75,0.18,0.19549,1.4327,2.4552,1.1267},
        {2,0.28972,0.8245,4,0.9732,999,1,3,0.18,0.10163,0.16948,1.7008,1.5243},
    }
    local function vectorPolicy(a,i)
        return {allocator=6,vectorMode=true,grenades=true,capitalHorizon=75,lookAhead=a[1],priceExponent=a[2],timeWeight=a[3],reserve=a[4],liveWeight=a[5],fast=a[6]<999,skipDelay=a[6],commitChain=a[7]==1,investInterval=a[8],skipResidual=a[9],hpExponent=a[10],saturation=a[11],saturationPower=a[12],portfolioWait=a[13],vectorQuery=0,siteBias=1,emergencySpend=i%4==0,querySearch=false,earlySkip=false}
    end
    local vectorRoots={}
    for i,a in ipairs(roots) do vectorRoots[#vectorRoots+1]=vectorPolicy(a,i) end
    for i=1,42 do
        local a={2+(i*5)%7,0.05+(i*17%19)*0.043,0.15+(i*11%21)*0.125,({0,2,4,6,9,12})[i%6+1],0.1+(i*13%19)*0.085,({0,5,12,25,999,999})[i%6+1],i%3==0 and 0 or 1,({0.75,1.25,2,3})[i%4+1],({0.08,0.18,0.35})[i%3+1],0.2+(i*7%13)*0.05,0.08+(i*13%17)*0.12,0.8+(i*11%15)*0.12,1.05+(i*3%13)*0.065}
        vectorRoots[#vectorRoots+1]=vectorPolicy(a,i)
    end
    for i=#vectorRoots,1,-1 do table.insert(policies,1,vectorRoots[i]) end
    local capitalByRoute={}
    local dt=0.05
    local earlyLimit=cfg.StartingLives*0.10
    local stressEarlyLimit=cfg.StartingLives*0.15
    -- Easy speed objective: reserve 80% of starting HP for model error.
    -- Below the floor a winner remains a fallback, not a preferred speedrun.
    local speedFloor=cfg.StartingLives
    local function speedRank(time,lives,earlyLoss,moves)
        -- A no-leak winner is a feasible solution. Among those solutions,
        -- compare elapsed simulation time, not cash, HP margin or move count.
        return time+math.max(0,speedFloor-lives)*10000
    end
    local function settings(policy,wi)
        local a=policy
        for _,patch in ipairs(policy.repairs or {}) do
            if wi>=patch.from and wi<=patch.to then a=patch end
        end
        return a
    end
    local function sameSettings(a,b)
        if a==b then return true end
        for k,v in pairs(a) do if k~="repairs" and k~="skipAges" and k~="from" and k~="to" and b[k]~=v then return false end end
        for k,v in pairs(b) do if k~="repairs" and k~="skipAges" and k~="from" and k~="to" and a[k]~=v then return false end end
        return true
    end
    local function copyList(a)
        local b={}
        for i,v in ipairs(a) do b[i]=table.clone(v) end
        return b
    end
    local function copyState(a)
        local b=table.clone(a)
        b.towers=copyList(a.towers)
        b.enemies=copyList(a.enemies)
        b.moves=table.clone(a.moves)
        b.history=table.clone(a.history)
        b.skips=table.clone(a.skips)
        return b
    end
    local prepared
    local function simulate(s,idx,policy,stress,replay,notify,parent,keep,replaySkips,live,endAt)
        local r=routes[idx]
        local slice=s.runtimeSlice
        local function pause() if slice then slice() end end
        local z={cash=cfg.StartingCash,lives=cfg.StartingLives,towers={},enemies={},moves={},history={},skips={},time=0,loss=0,earlyLoss=0,spent=0,income=0,bonuses=0}
        local cap=(s.towerLimit and s.towerLimit>0) and s.towerLimit or 140
        local cursor=1
        local blockedMove
        local serial=0
        local nextBuy=0
        local unknown=0
        local sludge={}
        local pending={}
        local fires={}
        local danger=0
        local hpDamage,shieldDamage,paidDamage,sludgeHits=0,0,0,0
        local checkpoints={}
        local firstWave=1
        local initialCash=cfg.StartingCash
        local last=math.ceil(r.length)
        if not live and keep and parent and parent.checkpoints and policy.grenades==parent.p.grenades then
            for wi=0,maxWave-1 do
                local cp=parent.checkpoints[wi]
                if not cp or not sameSettings(settings(policy,wi),settings(parent.p,wi)) or (policy.skipAges and policy.skipAges[wi])~=(parent.p.skipAges and parent.p.skipAges[wi]) then break end
                checkpoints[wi]=cp
                firstWave=wi+1
            end
            local cp=checkpoints[firstWave-1]
            if cp then
                z=copyState(cp.z)
                sludge=copyList(cp.sludge)
                pending=copyList(cp.pending)
                fires=copyList(cp.fires)
                danger=cp.danger or 0
                serial,nextBuy,unknown=cp.serial,cp.nextBuy,cp.unknown
                hpDamage,shieldDamage,paidDamage,sludgeHits=cp.hpDamage,cp.shieldDamage,cp.paidDamage,cp.sludgeHits
            end
        end
        local function checkpoint(wi)
            if not keep then return end
            checkpoints[wi]={z=copyState(z),sludge=copyList(sludge),pending=copyList(pending),fires=copyList(fires),danger=danger,serial=serial,nextBuy=nextBuy,unknown=unknown,hpDamage=hpDamage,shieldDamage=shieldDamage,paidDamage=paidDamage,sludgeHits=sludgeHits}
        end
        local function add(e,d)
            local a=table.clone(e)
            a.capitalKey=c.capital.signature(e)
            serial+=1
            a.id=serial
            a.dist=math.clamp(d or 0,0,r.length)
            a.speed=(a.speed or 1)*(stress and 1.05 or 1)
            a.shield=a.shield or 0
            a.cashLeft=a.hp
            if stress and a.complex and a.type~="Plague Doctor" then a.hp*=1.1 end
            if a.type=="Plague Doctor" and not bossDataOK then unknown+=1 end
            a.resist=a.resist or {}
            a.born=z.time
            a.healAt=z.time+12+0.9167
            a.summonAt=z.time+7+0.75
            -- Calibrated against observed Plague Doctor ability signals and
            -- movement snapshots. Count only conservative lower-bound pauses.
            if a.type=="Plague Doctor" then
                a.abilityMotion=true
                a.sprayAt=z.time+5
                a.stunCastAt=z.time+12.5
                a.summonAt=z.time+9.5
                a.birdAt=z.time+10
                a.motionLockUntil=z.time
            end
            a.smokeAt=math.huge
            a.summons=0
            a.smoke=false
            a.maxHp=a.maxHp or a.hp
            z.enemies[#z.enemies+1]=a
        end
        local function free(pos)
            for _,t in ipairs(z.towers) do if (t.pos-pos).Magnitude<spacing-0.01 then return false end end
            return true
        end
        local nearest={}
        local indexed=0
        local function sites()
            local list=siteProfiles[idx]
            if not list then
                list={}
                for i,item in ipairs(spots) do
                    if i%16==0 then pause() end
                    local p=item.pos
                    local a=profile(p,base.range,idx,slice)
                    local b=profile(p,maxRange,idx,slice)
                    if b.length>0 then list[#list+1]={i=i,pos=p,a=a,b=b} end
                end
                siteProfiles[idx]=list
            end
            for j=indexed+1,#z.towers do
                local pos=z.towers[j].pos
                for i,item in ipairs(list) do nearest[i]=math.min(nearest[i] or math.huge,(pos-item.pos).Magnitude) end
            end
            indexed=#z.towers
            return list
        end
        local function install(pos,upper)
            if not pos or not free(pos) or z.cash<base.cost or #z.towers>=cap then return false end
            z.cash-=base.cost
            z.spent+=base.cost
            local t={pos=pos,st=base,profile=profile(pos,base.range,idx,slice),upper=upper,query=0,nextShot=z.time+0.45,left=base.burstSize,active=z.time+0.45}
            z.towers[#z.towers+1]=t
            return t,base.cost
        end
        local function upgrade(t,st)
            local cost=st.cost-t.st.cost
            if cost<=0 or cost>z.cash then return false end
            if st.path1<t.st.path1 or st.path2<t.st.path2 then return false end
            z.cash-=cost
            z.spent+=cost
            if st.path2==5 and t.st.path2<5 then t.fireAt=z.time+0.3 end
            if st.path2>=4 and t.st.path2<st.path2 then t.grenadeAt=z.time+0.3 end
            t.grenadeSpec=grenadeSpec(st)
            t.st=st
            t.liveAbility=false
            t.profile=profile(t.pos,st.range,idx,slice)
            t.left=st.burstSize
            t.active=z.time+0.3
            t.nextShot=math.max(t.active,math.min(t.nextShot,z.time+st.reload))
            t.lastShot=nil
            return t,cost
        end
        local function setQuery(t,mode)
            if mode~=nil and mode~=(t.pendingQuery or t.query or 0) then t.pendingQuery=mode t.queryAt=z.time+0.45 end
        end
        local function allocator()
            if not capitalByRoute[idx] then
                capitalByRoute[idx]=c.capital.new(c,r,idx,profile,sites(),goals,base,spacing,grenadeSpec,summon1,summon2,slice)
            end
            return capitalByRoute[idx]
        end
        local function saleFront(wi,age)
            local w=c.forecast.wave(wi)
            if wi~=maxWave or not w or age<w.last+1 or #pending>0 or #z.enemies==0 then return end
            local first=math.huge
            for _,e in ipairs(z.enemies) do
                if e.reverse then return end
                if not e.dead then
                    first=math.min(first,math.max(0,e.dist-(e.type=="Plague Doctor" and 24 or 6)))
                end
            end
            return first<math.huge and first or nil
        end
        local function liquidate(t,wi,age,record,front)
            local first=front or saleFront(wi,age)
            if not first or not allocator().expired(t,first) then return false end
            local refund=c.ranger.sellRefund(t.st.cost)
            if refund<=0 then return false end
            for j,v in ipairs(z.towers) do
                if v==t then
                    table.remove(z.towers,j)
                    table.clear(nearest) indexed=0
                    z.cash+=refund z.refunds=(z.refunds or 0)+refund
                    if z.fundedChain and (z.fundedChain.pos-t.pos).Magnitude<0.1 then z.fundedChain=nil end
                    if record then z.moves[#z.moves+1]={kind="sell",wave=wi,age=age,pos=c.physics.pack(t.pos),path1=t.st.path1,path2=t.st.path2,refund=refund,price=0} end
                    return true
                end
            end
            return false
        end
        local function purchase(wi,age)
            pause()
            if replay then
                local a=replay[cursor]
                if not a or a.wave>wi or a.wave==wi and (a.age or 0)>age+1e-6 then return end
                local p=c.physics.vec(a.pos)
                local t
                for _,v in ipairs(z.towers) do if (v.pos-p).Magnitude<0.1 then t=v break end end
                if a.kind=="sell" then
                    if not t or liquidate(t,wi,age,false) then cursor+=1 blockedMove=nil
                    else blockedMove={wave=wi,age=age,index=cursor,required=0,cash=z.cash,pos=a.pos,path1=a.path1,path2=a.path2} end
                    return
                end
                local st=stats[a.path1*10+a.path2]
                if not st then return end
                local success
                if a.kind=="target" then
                    if t and t.st.path1==a.path1 and t.st.path2==a.path2 then success=t end
                elseif t then
                    -- Multi-level requests are atomic on one path, exactly
                    -- like the executor's existing UpgradeTower command.
                    if st.path1==t.st.path1 or st.path2==t.st.path2 then success=upgrade(t,st) end elseif st.cost==base.cost then success=install(p,a.upper) end
                if success then setQuery(success,a.query) cursor+=1 blockedMove=nil
                else blockedMove={wave=wi,age=age,index=cursor,required=t and st.cost-t.st.cost or st.cost,cash=z.cash,pos=a.pos,path1=a.path1,path2=a.path2} end
                return
            end
            if z.cash<base.cost and #z.towers==0 then return end
            local opt=settings(policy,wi)
            if opt.vectorMode then
                local elapsed=math.max(dt,z.time-(z.cashSampleAt or z.time-dt))
                local earned=math.max(0,z.income-(z.cashSampleIncome or z.income))
                local alpha=1-math.exp(-elapsed/6)
                z.cashRate=(z.cashRate or 0)*(1-alpha)+earned/elapsed*alpha
                z.cashSampleAt=z.time z.cashSampleIncome=z.income
                -- Sales are allowed independently of the investment wake-up.
                -- Replay uses the same conservative bound and actual game sell rate.
                local front=saleFront(wi,age)
                if front then
                    for j=#z.towers,1,-1 do
                        if liquidate(z.towers[j],wi,age,true,front) then return end
                    end
                end
                if z.time<(z.portfolioAt or 0) and wi>0 then return end
                if z.cash<minPrice then return end
                local choice=allocator().choose(z,wi,age,opt,cap,z.fundedChain,pause)
                z.fundedChain=nil
                z.portfolioAt=z.time+(opt.investInterval or 1.25)
                if not choice then return end
                local t,cost
                if choice.v then t,cost=upgrade(choice.v,choice.step)
                else t,cost=install(choice.pos,choice.goal.path1>=choice.goal.path2) end
                if t then
                    if opt.branchPick then z.branchStage=opt.branchStart end
                    setQuery(t,choice.query)
                    if opt.commitChain and choice.goal.cost>t.st.cost and choice.goal.cost-t.st.cost<=z.cash then
                        z.fundedChain={pos=t.pos,path1=choice.goal.path1,path2=choice.goal.path2,query=choice.query,wave=wi}
                    end
                    z.portfolioAt=z.time+0.45
                    z.moves[#z.moves+1]={wave=wi,age=age,pos=c.physics.pack(t.pos),path1=t.st.path1,path2=t.st.path2,price=cost,upper=t.upper,query=choice.query,finalChain=wi==maxWave}
                end
                return
            end
            local elapsed=math.max(dt,z.time-(z.cashSampleAt or z.time-dt))
            local earned=math.max(0,z.income-(z.cashSampleIncome or z.income))
            local alpha=1-math.exp(-elapsed/6)
            z.cashRate=(z.cashRate or 0)*(1-alpha)+earned/elapsed*alpha
            z.cashSampleAt=z.time
            z.cashSampleIncome=z.income
            if wi>0 and z.time<(z.portfolioAt or 0) then return end
            -- No need to rebuild the whole portfolio when neither cash nor a
            -- scheduled target check can produce an action.
            if wi>0 and z.cash<minPrice and (opt.querySearch==false or z.time<(z.nextQuerySearch or 0)) then return end
            z.portfolioAt=z.time+1.35
            -- Complete a funded, previously selected investment only while it
            -- remains reachable and in the same wave. No tier is preferred.
            local chain=z.fundedChain
            if chain then
                local v
                for _,t in ipairs(z.towers) do if (t.pos-chain.pos).Magnitude<0.1 then v=t break end end
                local goal=stats[chain.path1*10+chain.path2]
                local a,b=v and v.st.path1,v and v.st.path2
                if opt.commitChain and chain.wave==wi and v and goal and goal.cost>v.st.cost and goal.cost-v.st.cost<=z.cash and goal.path1>=a and goal.path2>=b then
                    local candidates={goal.path1>a and stats[(a+1)*10+b] or false,goal.path2>b and stats[a*10+b+1] or false}
                    local bestStep,bestScore
                    local w=c.forecast.wave(math.max(1,wi))
                    for _,step in ipairs(candidates) do
                        if step then
                            local prof=profile(v.pos,step.range,idx,slice)
                            local value=0
                            for _,g in ipairs(w and w.groups or {}) do
                                if not g.air and (not g.stealth or step.stealthDetection) then
                                    local resist=step.ignoreResistance and 0 or math.clamp((g.resist or {})[tostring(step.damageType)] or 0,0,1)
                                    value+=math.min(g.hp+(g.shield or 0),step.dps*(1-resist)*prof.length/math.max(0.1,g.speed or 1))*(g.count or 1)
                                end
                            end
                            if not bestStep or value>bestScore then bestStep,bestScore=step,value end
                        end
                    end
                    local useful=wi<maxWave
                    if not useful then
                        local prof=profile(v.pos,goal.range,idx,slice)
                        local delay=0.45*(goal.path1+goal.path2-a-b)
                        for _,e in ipairs(z.enemies) do
                            if not e.dead and not e.air and (not e.stealth or goal.stealthDetection) and tail(prof,math.min(last,math.floor(e.dist+(e.speed or 1)*delay+0.5)),1,last)>0 then useful=true break end
                        end
                    end
                    if useful and bestStep then
                        local t,cost=upgrade(v,bestStep)
                        if t then
                            setQuery(t,chain.query)
                            z.portfolioAt=z.time+0.45
                            z.moves[#z.moves+1]={wave=wi,age=age,pos=c.physics.pack(t.pos),path1=t.st.path1,path2=t.st.path2,price=cost,upper=t.upper,query=chain.query,finalChain=wi==maxWave}
                            if t.st.cost>=goal.cost then z.fundedChain=nil end
                            return
                        end
                    end
                end
                z.fundedChain=nil
            end
            local horizon=opt.capitalHorizon or 30
            local final=wi==maxWave
            local function adjusted(raw,e,kind,ignore)
                local resist=ignore and 0 or math.clamp((e.resist or {})[tostring(kind)] or 0,0,1)
                local v=raw*(1-resist)*(1-math.clamp(e.allReduction or 0,0,1))
                if e.maxDamage and e.maxDamage>=0 then v=math.min(v,e.maxDamage) end
                return v
            end
            local impactCache={}
            local function impact(st,p,e,delay)
                local cache=impactCache[p]
                if not cache then cache={} impactCache[p]=cache end
                local key=st.path1..":"..st.path2..":"..e.id..":"..math.floor(delay*20+0.5)
                local prior=cache[key]
                if prior then return prior[1],prior[2] end
                if e.air or e.stealth and not st.stealthDetection then return 0 end
                local speed=math.max(0.1,e.speed or 1)
                if (e.sludgeUntil or 0)>z.time then speed*=1.8 end
                local d=e.dist or 0
                local n=math.max(1,st.burstSize or 1)
                local interval=math.max(dt,st.burstInterval or dt)
                local reload=math.max(dt,st.reload)
                local cycle=reload+(n-1)*interval
                local nextShot=delay
                local shots=0
                for _,v in ipairs(p.windows) do
                    local a=math.max(delay,(v.a-d)/speed,nextShot)
                    local b=(v.b-d)/speed
                    if a<b then
                        local span=b-a
                        local full=math.floor(span/cycle)
                        local rem=span-full*cycle
                        local partial=math.min(n,math.max(0,math.ceil(rem/interval-1e-6)))
                        shots+=full*n+partial
                        if partial>0 then nextShot=a+full*cycle+(partial-1)*interval+(partial==n and reload or interval)
                        else nextShot=a+full*cycle end
                    end
                end
                local damage=shots*math.min(e.hp+(e.shield or 0),adjusted(st.damage,e,st.damageType,st.ignoreResistance))
                local grenadeDamage=0
                local g=grenadeSpec(st)
                if g and not g.manual and not g.passive and not g.custom then
                    local gp=profile(p.pos,g.range,idx,slice,g.independent==true)
                    local ready=delay
                    local casts=0
                    for _,v in ipairs(gp.windows) do
                        local a=math.max(delay,ready,(v.a-d)/speed)
                        local b=(v.b-d)/speed-0.5
                        if a<b then
                            local count=math.ceil((b-a)/g.cooldown)
                            casts+=count ready=a+count*g.cooldown
                        end
                    end
                    grenadeDamage=casts*adjusted(g.damage*(g.estimated and 0.65 or 1),e,g.kind,false)
                end
                cache[key]={damage,grenadeDamage}
                return damage,grenadeDamage
            end
            -- Competition is local to each tower's firing windows, rather than
            -- proportional to the number of enemies on the entire map.
            local liveCache={}
            local occupancyCache={}
            local activeEnemies={}
            for _,e in ipairs(z.enemies) do
                if not e.dead and not e.air and not e.invulnerable and not e.noDamage and not e.untargetable and not e.stasis then activeEnemies[#activeEnemies+1]=e end
            end
            local function liveBudget(p,detect,mode)
                local cache=liveCache[p]
                if not cache then cache={} liveCache[p]=cache end
                local key=tostring(detect==true)..":"..mode
                if cache[key] then return cache[key] end
                local width=2
                local buckets,result={},{}
                local geometry=occupancyCache[p]
                if not geometry then geometry={} occupancyCache[p]=geometry end
                local detectKey=tostring(detect==true)
                local cached=geometry[detectKey]
                if cached then
                    buckets=cached
                    for _,e in ipairs(activeEnemies) do result[e.id]={seconds=0,enemySeconds=0,earlySeconds=0} end
                else
                for i,e in ipairs(activeEnemies) do
                    result[e.id]={seconds=0,enemySeconds=0,earlySeconds=0}
                    if not e.stealth or detect then
                        local speed=math.max(0.1,e.speed or 1)
                        if (e.sludgeUntil or 0)>z.time then speed*=1.8 end
                        for _,v in ipairs(p.windows) do
                            local a=math.max(0,(v.a-e.dist)/speed)
                            local b=(v.b-e.dist)/speed
                            if a<b then
                                for k=math.floor(a/width),math.ceil(b/width)-1 do
                                    if k%16==0 then pause() end
                                    local lo,hi=math.max(a,k*width),math.min(b,(k+1)*width)
                                    local mass=math.max(0,hi-lo)
                                    if mass>1e-6 then
                                        local bucket=buckets[k] or {} buckets[k]=bucket
                                        local item=bucket[e.id] or {mass=0,support=0,progress=0,hp=e.hp+(e.shield or 0)}
                                        bucket[e.id]=item
                                        item.mass+=mass item.support+=mass
                                        item.progress+=(e.dist+speed*(lo+hi)*0.5)*mass
                                    end
                                end
                            end
                        end
                    end
                    if i%16==0 then pause() end
                end
                geometry[detectKey]=buckets
                end
                allocate(buckets,result,width,mode,slice)
                cache[key]=result
                return result
            end
            local function liveDamage(st,p,e,delay,mode)
                local gun,grenade=impact(st,p,e,delay)
                if (gun or 0)<=0 and (grenade or 0)<=0 then return 0 end
                local v=liveBudget(p,st.stealthDetection,mode)[e.id]
                local result=(gun or 0)*(v and math.clamp(v.seconds/math.max(1e-6,v.enemySeconds),0,1) or 0)
                if (grenade or 0)>0 then
                    local g=grenadeSpec(st)
                    local gp=profile(p.pos,g.range,idx,slice,g.independent==true)
                    local a=liveBudget(gp,st.stealthDetection,g.independent and -1 or mode)[e.id]
                    if a then result+=grenade*math.clamp(a.seconds/math.max(1e-6,a.enemySeconds),0,1) end
                end
                return result
            end
            local urgent={}
            local byType={}
            danger=0
            for _,e in ipairs(z.enemies) do
                if not e.dead and not e.air then
                    pause()
                    local demand=e.hp+(e.shield or 0)+(e.extra or 0)
                    local eta=math.max(0.1,(r.length-e.dist)/math.max(0.1,e.speed or 1))
                    local weight=1+2*math.max(0,1-eta/30)
                    local q={e=e,demand=demand,covered=0,weight=weight,eta=eta,deficit=demand,rank=demand*weight/math.sqrt(eta)}
                    urgent[#urgent+1]=q
                    local key=tostring(e.type)
                    if not byType[key] or q.rank>byType[key].rank then byType[key]=q end
                end
            end
            local function order(a,b) if a.rank~=b.rank then return a.rank>b.rank end return a.e.id<b.e.id end
            table.sort(urgent,order)
            local picked,selected={},{}
            local types={}
            for _,q in pairs(byType) do types[#types+1]=q end
            table.sort(types,order)
            for i=1,math.min(6,#types) do picked[#picked+1]=types[i] selected[types[i].e.id]=true end
            for _,q in ipairs(urgent) do
                if #picked>=12 then break end
                if not selected[q.e.id] then picked[#picked+1]=q selected[q.e.id]=true end
            end
            urgent=picked
            -- Refine only the most relevant live threats; the complete combat
            -- loop still processes every enemy and every shot.
            danger=0
            for _,q in ipairs(urgent) do
                local capacity=0
                for _,v in ipairs(z.towers) do
                    pause()
                    capacity+=liveDamage(v.st,v.profile,q.e,0,v.pendingQuery or v.query or 0)
                end
                q.covered=capacity q.deficit=math.max(0,q.demand-capacity)
                danger=math.max(danger,q.deficit/math.max(1,q.demand)*q.weight)
            end
            local future={}
            local firstWave=math.max(1,wi)
            local nextAge=wi==0 and (cfg.SetUpTime or 15) or math.max(0,(cfg.Waves[wi].CustomWaveTime or 60)-age)
            local waveStart=wi==0 and nextAge or -age
            for offset=0,(opt.lookAhead or 3)-1 do
                local index=firstWave+offset
                local w=c.forecast.wave(index)
                if not w then break end
                for gi,g in ipairs(w.groups or {}) do
                    if not g.air then
                        local n=g.count or 1
                        local fraction=1
                        if wi>0 and index==wi then
                            if age>=(g.last or 0) then fraction=0
                            elseif age>(g.first or 0) then fraction=math.clamp(((g.last or 0)-age)/math.max(0.01,(g.last or 0)-(g.first or 0)),0,1) end
                        end
                        if fraction>0 then
                            local hp=g.hp+(g.shield or 0)+(g.extra or 0)
                            future[#future+1]={e=g,gi=gi,wi=index,n=n,fraction=fraction,demand=hp*n*fraction,weight=1/(1+offset),start=waveStart}
                        end
                    end
                end
                waveStart+=(cfg.Waves[index].CustomWaveTime or 60)
            end
            local function futurePower(st,p,g,mode)
                p.power=p.power or {}
                local key=g.wi..":"..g.gi..":"..st.path1..":"..st.path2..":"..mode
                local v=p.power[key]
                if not v then
                    local b=fireBudget(p,g.wi,st.stealthDetection,slice,mode)[g.gi]
                    local rate=math.min(g.e.hp+(g.e.shield or 0),adjusted(st.damage,g.e,st.damageType,st.ignoreResistance))*math.max(1,st.burstSize or 1)/math.max(dt,st.reload+(math.max(1,st.burstSize or 1)-1)*math.max(dt,st.burstInterval or dt))
                    local capacity=b.seconds*rate
                    local early=b.earlySeconds*rate
                    local ability=grenadeSpec(st)
                    if ability and not ability.manual and not ability.passive and not ability.custom then
                        local gp=profile(p.pos,ability.range,idx,slice,ability.independent==true)
                        local a=fireBudget(gp,g.wi,st.stealthDetection,slice,ability.independent and -1 or mode)[g.gi]
                        local splash=math.clamp(a.enemySeconds/math.max(1,a.seconds),1,3)
                        local rate=adjusted(ability.damage*(ability.estimated and 0.65 or 1),g.e,ability.kind,false)/ability.cooldown*splash
                        capacity+=a.seconds*rate early+=a.earlySeconds*rate
                    end
                    v={damage=capacity,early=early}
                    p.power[key]=v
                end
                return v.damage*g.fraction,v.early*g.fraction
            end
            local portfolio={}
            for i,g in ipairs(future) do
                local sum,early=0,0
                for _,v in ipairs(z.towers) do
                    local a,b=futurePower(v.st,v.profile,g,v.pendingQuery or v.query or 0)
                    sum+=a early+=b
                end
                portfolio[i]=sum
            end
            if z.coverageWave~=wi then
                local detail={}
                for i,g in ipairs(future) do
                    local seconds=math.max(1,(g.e.last or 0)-(g.e.first or 0)+r.length/math.max(0.1,g.e.speed or 1))
                    detail[#detail+1]={wave=g.wi,type=g.e.type,demand=g.demand,estimatedCapacity=portfolio[i],requiredAverageDPS=g.demand/seconds,estimatedAverageDPS=portfolio[i]/seconds,deficit=math.max(0,g.demand-portfolio[i])}
                end
                z.coverageWave=wi
                z.coverageBudget={routeLength=r.length,towers=#z.towers,cash=z.cash,groups=detail}
            end
            -- No penalty for overlapping arcs.  A dense high-coverage group
            -- competes on the same damage and cash objective as distributed sites.
            local income=math.max(1,z.cashRate or 0)
            local nextBonus=wi<maxWave and c.economy.bonus(wi+1) or 0
            local function funding(price)
                local missing=math.max(0,price-z.cash)
                local wait=missing/income
                if nextBonus>0 and wait>nextAge then wait=nextAge+math.max(0,missing-income*nextAge-nextBonus)/income end
                return wait
            end
            local function gain(old,oldP,st,p,delay,oldMode,mode,coarse)
                pause()
                local current,futureValue,norm,early=0,0,0,0
                for _,q in ipairs(urgent) do
                    local oldNow=old and liveDamage(old,oldP,q.e,0,oldMode) or 0
                    local oldAfter=old and math.min(oldNow,liveDamage(old,oldP,q.e,delay,oldMode)) or 0
                    local oldBefore=oldNow-oldAfter
                    local newD
                    if coarse then
                        local a,b=impact(st,p,q.e,delay)
                        newD=(a or 0)+(b or 0)
                    else
                        newD=liveDamage(st,p,q.e,delay,mode)
                    end
                    -- Existing defense remains active until the upgrade; compare
                    -- both alternatives against the same full-horizon baseline.
                    local residual=math.max(0,q.demand-math.max(0,q.covered-oldNow))
                    local marginal=math.min(residual,oldBefore+newD)-math.min(residual,oldNow)
                    local focus=opt.focusType==q.e.type and (opt.focusWeight or 1) or 1
                    current+=marginal*q.weight*focus
                    if final then early+=math.max(0,marginal)*0.02/math.max(1,q.eta) end
                end
                for i,g in ipairs(future) do
                    local oldD,oldEarly=0,0
                    if old then oldD,oldEarly=futurePower(old,oldP,g,oldMode) end
                    local newD,newEarly=futurePower(st,p,g,mode)
                    local available=math.clamp(1-math.max(0,delay-g.start-(g.e.first or 0))/math.max(1,(g.e.last or 0)-(g.e.first or 0)+r.length/math.max(0.1,g.e.speed or 1)),0,1)
                    local residual=math.max(0,g.demand-math.max(0,portfolio[i]-oldD))
                    local focus=opt.focusType==g.e.type and (opt.focusWeight or 1) or 1
                    futureValue+=g.weight*focus*(math.min(residual,newD)-math.min(residual,oldD))*available/math.max(1,g.n*g.fraction)^0.65
                    early+=g.weight*(math.min(residual,newEarly)-math.min(residual,oldEarly))*available/math.max(1,g.n*g.fraction)^0.65
                    norm+=g.weight
                end
                return current/math.max(1,#urgent)+futureValue/math.max(1,norm)+early/math.max(1,norm)*(opt.timeWeight or 0.4)
            end
            local chosen,waiting
            local shortlistNow,shortlistWait={},{}
            local upgradeNow,upgradeWait={},{}
            local function retainCandidate(list,item)
                local at=#list+1
                for i,v in ipairs(list) do if item.rank>v.rank then at=i break end end
                local limit=4
                if at<=limit then table.insert(list,at,item) if #list>limit then table.remove(list) end end
            end
            local function consider(v,pos,step,goal,slotPrice)
                local old=v and v.st
                local price=step.cost-(old and old.cost or 0)
                if price>z.cash and z.cash<minPrice then return end
                local cost=goal.cost-(old and old.cost or 0)
                if price<=0 or cost<price then return end
                local wait=funding(cost)
                if wait>horizon or final and cost>z.cash then return end
                local delay=wait+0.45*(goal.path1+goal.path2-(old and old.path1+old.path2 or 0)+(v and 0 or 1))
                local discount=math.max(0,1-delay/horizon)
                local oldMode=v and (v.pendingQuery or v.query or 0) or 0
                local prof=profile(pos,goal.range,idx,slice)
                local benefit=gain(old,v and v.profile,goal,prof,delay,oldMode,oldMode,true)
                local factor=final and discount/(1+cost/math.max(1,z.cash)*0.15) or discount/math.max(1,cost+(slotPrice or 0))^(opt.priceExponent or 0.85)
                local rank=benefit*factor
                -- Retain a small set for the expensive live-target calculation.
                -- A positive optimistic score is enough to qualify.
                if rank<=0 then return end
                local item={v=v,pos=pos,step=step,goal=goal,rank=rank,wait=wait,query=oldMode,benefit=benefit,delay=delay,factor=factor,profile=prof}
                if cost<=z.cash and price<=z.cash then
                    retainCandidate(opt.capitalMode and v and upgradeNow or shortlistNow,item)
                else retainCandidate(opt.capitalMode and v and upgradeWait or shortlistWait,item) end
            end
            for _,v in ipairs(z.towers) do
                pause()
                local a,b=v.st.path1,v.st.path2
                local one,two=stats[(a+1)*10+b],stats[a*10+b+1]
                local mode=v.pendingQuery or v.query or 0
                local rank1=one and gain(v.st,v.profile,one,profile(v.pos,one.range,idx,slice),0.45,mode,mode,true)/math.max(1,one.cost-v.st.cost) or -math.huge
                local rank2=two and gain(v.st,v.profile,two,profile(v.pos,two.range,idx,slice),0.45,mode,mode,true)/math.max(1,two.cost-v.st.cost) or -math.huge
                for _,goal in ipairs(goals) do
                    if goal.cost>v.st.cost and goal.path1>=a and goal.path2>=b then
                        local step1=goal.path1>a and one or nil
                        local step2=goal.path2>b and two or nil
                        local step=step1 or step2
                        if step1 and step2 then
                            if rank2>rank1 then step=step2 end
                        end
                        if step then consider(v,v.pos,step,goal) end
                    end
                end
            end
            if #z.towers<cap and z.cash>=base.cost then
                local ranked={}
                for i,item in ipairs(sites()) do
                    if i%32==0 then pause() end
                    if (nearest[i] or math.huge)>=spacing-0.01 then
                        local a,b,live=item.a.length,item.b.length,0
                        local near=nearest[i] or math.huge
                        local overlap=0
                        for _,v in ipairs(z.towers) do
                            if (v.pos-item.pos).Magnitude<=spacing*2.5 then
                                local shared=0
                                for j,length in pairs(item.b.sectors) do shared+=math.min(length,v.profile.sectors[j] or 0) end
                                overlap=math.max(overlap,shared)
                            end
                        end
                        local cluster=(a+0.6*b+overlap)/(1+math.max(0,near-spacing)/spacing)
                        for _,q in ipairs(urgent) do
                            local d=math.floor(q.e.dist+0.5)
                            live+=q.weight*(tail(item.a,d,1,last)+0.4*tail(item.b,d,1,last))
                        end
                        ranked[#ranked+1]={pos=item.pos,a=a,b=b,cluster=cluster,early=a/(1+item.a.first/30),live=live/math.max(1,#urgent),index=i}
                    end
                end
                local slotPrice=final and 0 or z.cash/math.max(1,math.min(cap-#z.towers,#ranked))*0.2
                local shortlist={}
                local breadth=opt.siteBreadth or 6
                local function pick(field)
                    table.sort(ranked,function(a,b) if a[field]~=b[field] then return a[field]>b[field] end return a.index<b.index end)
                    local count=0
                    for _,item in ipairs(ranked) do
                        local distinct=true
                        for _,pos in ipairs(shortlist) do if (pos-item.pos).Magnitude<0.1 then distinct=false break end end
                        if distinct and item[field]>0 then shortlist[#shortlist+1]=item.pos count+=1 end
                        if count>=math.max(1,math.floor(breadth/4)) then break end
                    end
                end
                pick("cluster") pick("a") pick("b") pick("early") pick("live")
                for _,pos in ipairs(shortlist) do
                    pause()
                    for _,goal in ipairs(goals) do consider(nil,pos,base,goal,slotPrice) end
                end
            end
            local function refine(list)
                local best
                for _,item in ipairs(list) do
                    pause()
                    local v=item.v
                    local old=v and v.st
                    local oldP=v and v.profile
                    local oldMode=item.query
                    local benefit=gain(old,oldP,item.goal,item.profile,item.delay,oldMode,oldMode)
                    if opt.querySearch~=false then
                        for q=0,3 do
                            if q~=oldMode then
                                local alternative=gain(old,oldP,item.goal,item.profile,item.delay+0.45,oldMode,q)
                                if alternative>benefit+0.01 then benefit=alternative item.query=q end
                            end
                        end
                    end
                    item.benefit=benefit item.rank=benefit*item.factor
                    if item.rank>0 and (not best or item.rank>best.rank) then best=item end
                end
                return best
            end
            chosen=refine(shortlistNow)
            waiting=refine(shortlistWait)
            if opt.capitalMode then
                local u=refine(upgradeNow)
                local w=refine(upgradeWait)
                if u and (not chosen or u.rank>chosen.rank) then chosen=u end
                if w and (not waiting or w.rank>waiting.rank) then waiting=w end
            end
            local choice=chosen
            local threatened=danger>(opt.risk or 1)
            if waiting and chosen and not final and not threatened and waiting.rank>chosen.rank*(opt.portfolioWait or 1.3) and waiting.wait<horizon*0.45 then choice=nil end
            -- Target-only changes compete independently of money.  Require a
            -- meaningful gain and time to observe the new mode before changing again.
            if opt.querySearch~=false and wi>0 and #activeEnemies>0 and z.time>=(z.nextQuerySearch or 0) then
                z.nextQuerySearch=z.time+4
                local bestQuery
                local queryTowers={}
                for _,v in ipairs(z.towers) do
                    pause()
                    local score=0
                    for _,q in ipairs(urgent) do
                        if tail(v.profile,math.floor(q.e.dist+0.5),1,last)>0 then score+=1+q.deficit/math.max(1,q.demand) end
                    end
                    if score>0 then queryTowers[#queryTowers+1]={v=v,score=score*v.st.dps} end
                end
                table.sort(queryTowers,function(a,b) return a.score>b.score end)
                for i=1,math.min(4,#queryTowers) do
                    local v=queryTowers[i].v
                    pause()
                    local oldMode=v.pendingQuery or v.query or 0
                    if not v.pendingQuery then
                        for q=0,3 do
                            if q~=oldMode then
                                local benefit=gain(v.st,v.profile,v.st,v.profile,0.45,oldMode,q)
                                if benefit>math.max(8,v.st.damage*0.15) and (not bestQuery or benefit>bestQuery.benefit) then
                                    bestQuery={tower=v,mode=q,benefit=benefit}
                                end
                            end
                        end
                    end
                end
                if bestQuery and (not choice or bestQuery.benefit>choice.benefit*0.8) then
                    local v=bestQuery.tower
                    setQuery(v,bestQuery.mode)
                    z.moves[#z.moves+1]={kind="target",wave=wi,age=age,pos=c.physics.pack(v.pos),path1=v.st.path1,path2=v.st.path2,price=0,upper=v.upper,query=bestQuery.mode}
                    return
                end
            end
            local t,cost
            if choice then
                if choice.v then t,cost=upgrade(choice.v,choice.step)
                else t,cost=install(choice.pos,choice.goal.path1>=choice.goal.path2) end
            end
            if not t then
                -- Wake sooner when a previously identified useful purchase becomes affordable.
                local wait=waiting and waiting.wait or 2.5
                z.portfolioAt=z.time+math.clamp(wait,1.35,3.0)
            end
            if t then
                setQuery(t,choice.query)
                if opt.commitChain and choice.goal.cost>t.st.cost and choice.goal.cost-t.st.cost<=z.cash then
                    z.fundedChain={pos=t.pos,path1=choice.goal.path1,path2=choice.goal.path2,query=choice.query,wave=wi}
                end
                z.portfolioAt=z.time+0.45
                z.moves[#z.moves+1]={wave=wi,age=age,pos=c.physics.pack(t.pos),path1=t.st.path1,path2=t.st.path2,price=cost,upper=t.upper,query=choice.query,finalChain=final}
            end
        end
        local function hit(e,damage,kind,ignore,wi)
            if e.dead or damage<=0 then return end
            local resist=ignore and 0 or math.clamp(e.resist[tostring(kind)] or 0,0,1)
            local v=damage*(1-resist)*(1-math.clamp(e.allReduction or 0,0,1))*(stress and 0.85 or 1)
            if e.maxDamage and e.maxDamage>=0 then v=math.min(v,e.maxDamage) end
            local sh=math.min(e.shield,v)
            e.shield-=sh
            local hp=math.min(e.hp,v-sh)
            e.hp-=hp
            hpDamage+=hp
            shieldDamage+=sh
            if not e.noCash then
                local paid=math.min(e.cashLeft or 0,hp)
                e.cashLeft=math.max(0,(e.cashLeft or 0)-paid)
                paidDamage+=paid
                local earned=c.economy.income(wi,paid)*(stress and 0.95 or 1)
                z.cash+=earned
                z.income+=earned
            end
            if e.hp<=0.0001 then
                e.dead=true
                c.physics.sludgeAdd(sludge,e,r,z.time)
                for _,kid in ipairs(e.kids or {}) do
                    if (kid.delay or 0)>0 then
                        pending[#pending+1]={e=kid,d=e.dist,at=z.time+kid.delay}
                    else add(kid,e.dist) end
                end
            end
        end
        if live then
            firstWave=live.wave
            z.cash=s.cash
            initialCash=s.cash
            z.lives=s.lives
            z.time=live.age
            nextBuy=z.time
            for wi=1,firstWave-1 do
                z.history[wi]=live.history and live.history[wi] or {wave=wi,lives=s.lives,loss=0,time=0}
            end
            for _,e in pairs(s.enemies or {}) do
                local er=routes[e.pathIndex]
                if not er then unknown+=1 continue end
                local v=table.clone(e)
                v.kids=c.forecast.children and c.forecast.children(e.type) or e.kids
                local d=c.physics.project(er,c.physics.vec(e.pathPos))
                if er~=r then d=d/math.max(1,er.length)*r.length end
                add(v,d)
                local q=z.enemies[#z.enemies]
                q.burnUntil=z.time+math.max(0,e.burn and e.burn.Burn or 0)
                q.burnTick=z.time
                q.healAt=z.time+(e.bossHealIn or 12)
                -- A live boss's phase is not known precisely from the snapshot.
                -- Do not grant speculative extra firing time in a live rollout.
                q.abilityMotion=false
                q.smoke=e.smokeHealed or false
                if q.smoke then q.smokeAt=z.time end
            end
            for _,v in pairs(s.towers or {}) do
                if v.owned and v.type=="Ranger" then
                    local st=stats[v.path1*10+v.path2]
                    if not st then unknown+=1 continue end
                    local pos=c.physics.vec(v.pos)
                    local interval=math.max(dt,v.burstInterval or st.burstInterval or dt)
                    local left=math.clamp((st.burstSize or 1)-(v.burstIndex or 1)+1,1,st.burstSize or 1)
                    if (v.burstReset or 0)<=0 then left=st.burstSize end
                    local lastShot=z.time+(v.burstReset or 0)-2*interval
                    local shot=z.time+math.max(0,v.nextAttack or 0)
                    if left<st.burstSize then shot=math.max(z.time,lastShot+interval) end
                    local stun=0
                    for _,b in pairs(v.debuffs or {}) do if b.type=="Stun" or b.type=="Freeze" then stun=math.max(stun,b.remaining or 0) end end
                    if v.stunned and stun==0 then stun=1 end
                    local up=v.path1>v.path2
                    local t={pos=pos,st=st,profile=profile(pos,st.range,idx,slice),upper=up,nextShot=shot+stun,left=left,active=z.time,stunUntil=z.time+stun,lastShot=lastShot,query=v.query or 0,fireAt=z.time+(v.abilities and v.abilities.M203 and v.abilities.M203.cooldown or 0),grenadeAt=z.time+(v.abilities and (v.abilities.GrenadeLevel2 or v.abilities.GrenadeLevel1) and (v.abilities.GrenadeLevel2 or v.abilities.GrenadeLevel1).cooldown or 0)}
                    local name=v.abilities and (v.abilities.GrenadeLevel2 and "GrenadeLevel2" or v.abilities.GrenadeLevel1 and "GrenadeLevel1")
                    t.grenadeSpec=name and c.ability.spec(name,v.abilities[name],v.range) or nil
                    t.liveAbility=true
                    z.towers[#z.towers+1]=t
                end
            end
            table.sort(z.towers,function(a,b)
                if a.pos.X~=b.pos.X then return a.pos.X<b.pos.X end
                if a.pos.Z~=b.pos.Z then return a.pos.Z<b.pos.Z end
                return a.pos.Y<b.pos.Y
            end)
        elseif not checkpoints[0] then
            for i=1,12 do purchase(0,0) end
            z.time=cfg.SetUpTime or 15
            checkpoint(0)
        end
        local endWave=math.min(maxWave,endAt or (live and live.endWave) or maxWave)
        for wi=firstWave,endWave do
            if s.cancel and s.cancel() then return end
            local w=c.forecast.wave(wi)
            unknown+=w.unknown or 0
            local currentLive=live and wi==live.wave
            local bonus=currentLive and 0 or c.economy.bonus(wi)
            z.cash+=bonus
            z.bonuses+=bonus
            local start=currentLive and 0 or z.time
            local event=1
            local firstStep=currentLive and math.ceil(live.age/dt-1e-6) or 0
            if currentLive then
                while event<=#w.events and w.events[event].at<=live.age do event+=1 end
            end
            local lossBefore=z.loss
            local leakByType={}
            local grenadeBefore=z.grenadeCount or 0
            local skipped=false
            local limit=math.max(w.last or 0,cfg.Waves[wi].CustomWaveTime or 60)
            if currentLive then limit=math.max(live.age+live.delay,firstStep*dt+dt) end
            if wi==maxWave then limit=math.max(180,w.last+r.length/0.8+30,limit) end
            local steps=math.ceil(limit/dt)
            local clearedAt
            for k=firstStep,steps-1 do
                pause()
                if slice and k%32==0 and s.cancel and s.cancel() then return end
                local age=k*dt
                z.time=start+age
                c.physics.sludgePrune(sludge,z.time)
                for j=#pending,1,-1 do
                    local v=pending[j]
                    if v.at<=z.time+1e-6 then add(v.e,v.d) table.remove(pending,j) end
                end
                while event<=#w.events and w.events[event].at<=age+1e-6 do add(w.events[event].enemy,0) event+=1 end
                if z.time+1e-6>=nextBuy then
                    if not (currentLive and live.freezePurchases) then purchase(wi,age) end
                    nextBuy=z.time+0.45
                end
                for j=#fires,1,-1 do
                    local f=fires[j]
                    if f.grenade then
                        if z.time>=f.at then
                            for ei=1,#z.enemies do
                                local e=z.enemies[ei]
                                if not e.dead and not e.air and not e.invulnerable and not e.noDamage and not e.stasis then
                                    local pos=c.physics.at(r,e.dist)
                                    if (pos-f.pos).Magnitude<=f.radius and (pos-f.lead).Magnitude<=f.radius then hit(e,f.damage,f.kind or "Explosive",false,wi) end
                                end
                            end
                            table.remove(fires,j)
                        end
                    elseif z.time>=f.finish then table.remove(fires,j)
                    elseif z.time>=f.at then
                        for _,e in ipairs(z.enemies) do
                            if not e.dead and not e.air and (c.physics.at(r,e.dist)-f.pos).Magnitude<=4.5 then
                                e.burnUntil=z.time+5
                                e.burnTick=e.burnTick or z.time
                            end
                        end
                    end
                end
                local active=0
                for _,e in ipairs(z.enemies) do
                    if not e.dead then
                        if (e.burnUntil or 0)>z.time and z.time+1e-6>=(e.burnTick or 0) then
                            e.burnTick=z.time+0.25
                            hit(e,2,"Fire",false,wi)
                        end
                        if not e.dead and e.type=="Plague Doctor" then
                            if e.abilityMotion then
                                if z.time+1e-6>=e.sprayAt then
                                    e.sprayAt+=25
                                    e.motionLockUntil=math.max(e.motionLockUntil or 0,z.time+2.5)
                                end
                                if z.time+1e-6>=e.stunCastAt then
                                    e.stunCastAt+=30
                                    e.motionLockUntil=math.max(e.motionLockUntil or 0,z.time+1.2)
                                end
                                if z.time+1e-6>=e.birdAt then
                                    e.birdAt+=12
                                    e.motionLockUntil=math.max(e.motionLockUntil or 0,z.time+0.4)
                                end
                            end
                            if z.time+1e-6>=e.healAt then
                                e.hp=math.min(e.maxHp,e.hp+8750)
                                e.healAt+=30
                                local pos=c.physics.at(r,e.dist)
                                for _,t in ipairs(z.towers) do
                                    if (t.pos-pos).Magnitude<=10 then
                                        local untilTime=z.time+5
                                        t.nextShot+=math.max(0,untilTime-math.max(z.time,t.stunUntil or 0))
                                        t.stunUntil=math.max(t.stunUntil or 0,untilTime)
                                    end
                                end
                            end
                            if not e.smoke and e.hp<=7500 then e.smoke=true e.hp=math.min(e.maxHp,e.hp+1000) e.smokeAt=z.time end
                            if z.time+1e-6>=e.smokeAt then
                                e.smokeAt+=1
                                local pos=c.physics.at(r,e.dist)
                                for _,t in ipairs(z.towers) do
                                    if (t.pos-pos).Magnitude<=30 then t.smokeUntil=z.time+2 end
                                end
                            end
                            if z.time>=e.summonAt then
                                if e.abilityMotion then e.motionLockUntil=math.max(e.motionLockUntil or 0,z.time+1.0) end
                                for _,kid in ipairs(e.summons==0 and summon1 or summon2) do add(kid,e.dist-(kid.offset or 0)) end
                                e.summons+=1
                                e.summonAt+=e.summons==1 and 15 or 35
                            end
                        end
                        active+=1
                    end
                end
                for _,t in ipairs(z.towers) do
                    pause()
                    if t.pendingQuery~=nil and z.time>=t.queryAt then t.query=t.pendingQuery t.pendingQuery=nil end
                    local st=t.st
                    local g=t.grenadeSpec
                    if not g and not t.liveAbility and st.path2>=4 then g=grenadeSpec(st) t.grenadeSpec=g end
                    -- Live execution serializes ability requests, with a
                    -- minimum real-time interval and snapshot quantization.
                    if g and not g.manual and not g.passive and not g.custom and z.time>=t.active and z.time>=(t.stunUntil or 0) and z.time+1e-6>=math.max(t.grenadeAt or 0,z.nextGrenade or 0) then
                        t.grenadeAt=z.time+0.25
                        local target
                        local p=profile(t.pos,g.range,idx,slice,g.independent==true)
                        local function eligible(e)
                            return not e.dead and not e.air and not e.invulnerable and not e.noDamage and not e.untargetable and not e.stasis
                        end
                        local function order(e)
                            if t.query==1 then return -e.dist elseif t.query==2 then return e.hp+e.shield elseif t.query==3 then return -e.hp-e.shield end
                            return e.dist
                        end
                        for _,e in ipairs(z.enemies) do
                            if eligible(e) and (not e.stealth or st.stealthDetection) then
                                local pos=c.physics.at(r,e.dist)
                                if (g.independent and (pos-t.pos).Magnitude<=g.range or not g.independent and p.hit[math.floor(e.dist+0.5)]) and (not target or order(e)>order(target)) then target=e end
                            end
                        end
                        if target then
                            local pos=c.physics.at(r,target.dist)
                            local flight=c.ability.flight(t.pos,pos)
                            local function predicted(e)
                                local speed=(e.stopped or e.stunned or e.stasis or (e.motionLockUntil or 0)>z.time) and 0 or e.speed or 0
                                if (e.sludgeUntil or 0)>z.time then speed*=1.8 end
                                local d=e.dist+speed*flight*(e.reverse and -1 or 1)
                                if d>=r.length then return nil end
                                return c.physics.at(r,d)
                            end
                            local lead=predicted(target)
                            local radius=g.radius*0.9
                            local damage=g.damage*(g.estimated and 0.65 or 1)
                            local useful=0
                            if lead then
                                for _,e in ipairs(z.enemies) do
                                    if eligible(e) then
                                        local future=predicted(e)
                                        if future and (future-pos).Magnitude<=radius and (future-lead).Magnitude<=radius then
                                            local hp=e.hp+e.shield
                                            local resist=math.clamp((e.resist or {})[g.kind] or 0,0,1)
                                            local d=damage*(1-resist)*(1-math.clamp(e.allReduction or 0,0,1))
                                            if e.maxDamage and e.maxDamage>=0 then d=math.min(d,e.maxDamage) end
                                            useful+=math.min(hp,d)
                                        end
                                    end
                                end
                                if useful>0 then
                                    fires[#fires+1]={grenade=true,pos=pos,lead=lead,at=z.time+flight,radius=radius,damage=damage,kind=g.kind}
                                    t.grenadeAt=z.time+g.cooldown
                                    z.nextGrenade=z.time+0.30
                                    z.grenadeCount=(z.grenadeCount or 0)+1
                                end
                            end
                        end
                    end
                    if z.time+1e-6>=t.nextShot and z.time+1e-6>=t.active and z.time>=(t.stunUntil or 0) then
                        local p=t.profile
                        local best
                        for ei,e in ipairs(z.enemies) do
                            if slice and ei%64==0 then pause() end
                            if not e.dead and not e.air and not e.invulnerable and not e.noDamage and not e.untargetable and not e.stasis and (not e.stealth or st.stealthDetection) and p.hit[math.floor(e.dist+0.5)] then
                                local function priority(q)
                                    if t.query==1 then return -q.dist elseif t.query==2 then return q.hp+q.shield elseif t.query==3 then return -q.hp-q.shield end
                                    return q.dist
                                end
                                if not best or priority(e)>priority(best) then best=e end
                            end
                        end
                        if best then
                            if st.path2==5 and z.time+1e-6>=(t.fireAt or 0) then
                                local pos=c.physics.at(r,best.dist)
                                local travel=math.max(0.4,(pos-t.pos).Magnitude/45)
                                local at=z.time+travel
                                fires[#fires+1]={pos=c.physics.at(r,best.dist+best.speed*travel),at=at,finish=at+5}
                                t.fireAt=z.time+10
                            end
                            hit(best,st.damage,st.damageType,st.ignoreResistance,wi)
                            t.lastShot=z.time
                            t.left-=1
                            if t.left<=0 then
                                t.left=st.burstSize
                                t.nextShot=z.time+math.max(dt,st.reload/((t.smokeUntil or 0)>z.time and 0.8 or 1))
                            else
                                t.nextShot=z.time+math.max(dt,st.burstInterval or dt)
                            end
                        elseif t.left<st.burstSize and t.lastShot and z.time+1e-6>=t.lastShot+2*math.max(dt,st.burstInterval or dt) then
                            t.left=st.burstSize
                            t.nextShot=z.time+math.max(dt,st.reload/((t.smokeUntil or 0)>z.time and 0.8 or 1))
                        end
                    end
                end
                local n=0
                for _,e in ipairs(z.enemies) do
                    if not e.dead then
                        local speed,buffed=c.physics.sludgeSpeed(sludge,e,r,z.time,dt)
                        if buffed then sludgeHits+=1 end
                        if not e.stopped and not e.stunned and not e.stasis and (e.motionLockUntil or 0)<=z.time then e.dist=math.clamp(e.dist+speed*dt*(e.reverse and -1 or 1),0,r.length) end
                        if e.dist>=r.length then
                            e.dead=true
                            z.lastLeak={type=e.type,hp=e.hp,wave=wi,age=age}
                            leakByType[e.type]=(leakByType[e.type] or 0)+e.hp
                            if e.type=="Plague Doctor" then z.bossLeakHP=e.hp end
                            z.loss+=e.hp
                            z.lives-=e.hp
                        else
                            n+=1
                            z.enemies[n]=e
                        end
                    end
                end
                for j=#z.enemies,n+1,-1 do z.enemies[j]=nil end
                if z.lives<=0 then break end
                if event>#w.events and n==0 and #pending==0 and age>=w.last then
                    if wi==maxWave then break end
                    -- The observed server shortens a cleared wave to about five game seconds.
                    clearedAt=clearedAt or age
                    if age>=clearedAt+5-dt*0.5 then break end
                else
                    clearedAt=nil
                end
                local opt=settings(policy,wi)
                local target
                if replay then target=replaySkips and replaySkips[wi]
                elseif currentLive then target=live.skipAt
                elseif wi<maxWave and not cfg.Waves[wi].SkipWaveDisabled then
                    local override=policy.skipAges and policy.skipAges[wi]
                    if override~=nil then target=override>=0 and override or nil
                    elseif opt.fast then target=math.max(20.25,(opt.earlySkip and 20.25 or (w.last or 0)+0.5))+(opt.skipDelay or 0) end
                end
                if target and age+1e-6>=target and opt.vectorMode and not opt.speedPlacement and not replay and not currentLive and not (policy.skipAges and policy.skipAges[wi]~=nil) then
                    local remaining=0
                    for _,e in ipairs(z.enemies) do remaining+=e.hp+(e.shield or 0) end
                    if remaining>math.max(100,(w.hp+w.shield)*(opt.skipResidual or 0.18)) then target=nil end
                end
                if wi<maxWave and target and age+1e-6>=target and age<limit-dt then
                    skipped=true
                    z.skips[wi]=age
                    if not (currentLive and live.cancelUnspawned or policy.cancelEarly) then
                        while event<=#w.events do
                            local v=w.events[event]
                            pending[#pending+1]={e=v.enemy,d=0,at=start+v.at}
                            event+=1
                        end
                    end
                    break
                end
                if k%480==0 then
                    if s.cancel and s.cancel() then return end
                    if not slice and (not live or k%960==0) then task.wait() end
                end
            end
            z.time+=dt
            local delta=z.loss-lossBefore
            if wi<=5 then z.earlyLoss+=delta end
            local remainingHP=0
            for _,e in ipairs(z.enemies) do remainingHP+=e.hp+(e.shield or 0) end
            local maxed,detectors=0,0
            local levels={}
            for _,t in ipairs(z.towers) do
                if math.max(t.st.path1,t.st.path2)==5 then maxed+=1 end
                if t.st.stealthDetection then detectors+=1 end
                local k=tostring(t.st.path1).."-"..tostring(t.st.path2)
                levels[k]=(levels[k] or 0)+1
            end
            z.history[#z.history+1]={wave=wi,coverageBudget=z.coverageWave==wi and z.coverageBudget or nil,grenadeCasts=(z.grenadeCount or 0)-grenadeBefore,skipped=skipped,maxed=maxed,detectors=detectors,levels=levels,loss=delta,leakByType=leakByType,lives=z.lives,cash=z.cash,towers=#z.towers,time=z.time-start,remaining=#z.enemies,remainingHP=remainingHP,income=z.income,spent=z.spent,bonuses=z.bonuses,hpDamage=hpDamage,shieldDamage=shieldDamage,paidDamage=paidDamage,sludgeHits=sludgeHits}
            if z.lives>0 and unknown==0 then checkpoint(wi) end
            if notify then notify(wi,z) end
            if z.lives<=0 or unknown>0 then break end
            if live and live.acceptBoundary and live.acceptBoundary(wi,checkpoints[wi],cursor-1) then break end
        end
        local complete=#z.history==maxWave and #z.enemies==0 and #pending==0 and z.lives>0 and unknown==0
        local ledgerError=z.cash-(initialCash+z.income+z.bonuses+(z.refunds or 0)-z.spent)
        local bossHP=z.bossLeakHP or 0
        for _,e in ipairs(z.enemies) do if e.type=="Plague Doctor" then bossHP+=e.hp end end
        return {refunds=z.refunds or 0,grenadeCasts=z.grenadeCount or 0,blockedMove=blockedMove,ledgerError=ledgerError,income=z.income,spent=z.spent,bonuses=z.bonuses,remainingHP=z.history[#z.history] and z.history[#z.history].remainingHP or 0,from=1,to=#z.history,targetWave=maxWave,loss=z.loss,lives=z.lives,earlyLoss=z.earlyLoss,cash=z.cash,time=z.time-(live and live.age or 0),history=z.history,moves=z.moves,skips=z.skips,complete=complete,remaining=#z.enemies,unknown=unknown,policy=policy,stress=stress,replayed=cursor-1,reusedWaves=firstWave-1,lastLeak=z.lastLeak,bossHP=bossHP},checkpoints
    end
    local function objective(v,startHP)
        local lost=math.max(0,startHP-v.lives)
        return v.time+lost*0.4+80*(lost/math.max(1,startHP))^2
    end
    local function compareBoundary(got,ref,wi)
        if not got or not ref then return false,"missing_checkpoint" end
        local a,b=got.z,ref.z
        if a.lives+0.01<b.lives then return false,"hp" end
        if a.cash+0.01<b.cash then return false,"cash" end
        if #got.pending>0 or #got.sludge>0 or #got.fires>0 or #ref.pending>0 or #ref.sludge>0 or #ref.fires>0 then return false,"pending_effects" end
        for _,t in ipairs(b.towers) do
            local found
            for _,v in ipairs(a.towers) do
                if (v.pos-t.pos).Magnitude<0.1 and v.st.path1==t.st.path1 and v.st.path2==t.st.path2 and (v.query or 0)==(t.query or 0) then found=v break end
            end
            if not found then return false,"tower" end
            if found.pendingQuery~=nil or t.pendingQuery~=nil then return false,"pending_query" end
            if (found.stunUntil or 0)>a.time or (found.smokeUntil or 0)>a.time then return false,"debuff" end
            if math.max(0,found.nextShot-a.time)>math.max(0,t.nextShot-b.time)+0.25 then return false,"cooldown" end
            if math.max(0,(found.grenadeAt or 0)-a.time)>math.max(0,(t.grenadeAt or 0)-b.time)+0.25 then return false,"grenade_cooldown" end
        end
        local rate=0
        for w=wi+1,maxWave do rate=math.max(rate,c.economy.income(w,1)) end
        local function outstanding(z)
            local sum=0
            for _,e in ipairs(z.enemies) do if not e.noCash then sum+=math.min(e.hp,e.cashLeft or e.hp) end end
            return sum
        end
        if a.cash+0.01<b.cash+math.max(0,outstanding(b)-outstanding(a))*rate then return false,"future_cash" end
        local used={}
        local enemies=table.clone(a.enemies)
        table.sort(enemies,function(x,y) return x.dist>y.dist end)
        for _,e in ipairs(enemies) do
            local match
            for i,v in ipairs(b.enemies) do
                if not used[i] and e.type==v.type and e.hp<=v.hp+0.01 and (e.shield or 0)<=(v.shield or 0)+0.01 and e.dist<=v.dist+0.01 and e.speed<=v.speed+0.01 and e.stealth==v.stealth and e.air==v.air and (e.sludgeUntil or 0)<=a.time and not e.boss then
                    if not match or v.dist<b.enemies[match].dist then match=i end
                end
            end
            if not match then return false,"enemy" end
            used[match]=true
        end
        return true,"matched"
    end
    function x.preparedSkip(s,rollout,cursor)
        if not prepared or prepared.moves~=rollout.moves or not s.waveAge or not s.timerRemaining then return nil,"no_prepared" end
        local wi=s.wave
        local at=s.waveAge+3.5*(s.speed or 1)
        local target=rollout.skips[wi]
        if wi>=maxWave-1 or at>=s.waveAge+s.timerRemaining-0.5 then return nil,"outside_window" end
        if at<c.forecast.wave(wi).last or (rollout.skips[wi+1] and rollout.skips[wi+1]<c.forecast.wave(wi+1).last) then return nil,"early_spawn_uncertainty" end
        if wi>1 and rollout.skips[wi-1] and rollout.skips[wi-1]<c.forecast.wave(wi-1).last then return nil,"prior_spawns" end
        local endWave=math.min(maxWave-1,wi+3)
        for w=wi+2,endWave do
            if rollout.skips[w] and rollout.skips[w]<c.forecast.wave(w).last then endWave=w-1 break end
        end
        local moves,required={},{}
        for i=cursor or 1,#rollout.moves do
            local v=rollout.moves[i]
            if v.wave<=wi then return nil,"pending_purchase" end
            if v.wave>endWave then break end
            moves[#moves+1]=v
        end
        local n=0
        for w=wi+1,endWave do
            while moves[n+1] and moves[n+1].wave<=w do n+=1 end
            required[w]=n
        end
        local skips=table.clone(rollout.skips)
        skips[wi]=at
        local simState=table.clone(s)
        local started=os.clock()
        simState.cancel=function() return os.clock()-started>math.min(2.5,math.max(0.1,s.timerRemaining/math.max(0.01,s.speed or 1)-3.5-0.5)) end
        local worst=math.huge
        local saved=math.huge
        local checkpointWave=wi+1
        for idx in pairs(routes) do
            local natural=simulate(simState,idx,rollout.policy,false,{},nil,nil,false,{}, {wave=wi,age=s.waveAge,delay=s.timerRemaining,freezePurchases=true,endWave=wi,history=rollout.history})
            if not natural then return nil,"short_budget" end
            if natural.unknown>0 or natural.loss>0.01 then return nil,"natural_branch_risk" end
            local gain=natural.time-(at-s.waveAge)
            if gain<=0.8 then return nil,"natural_clear_first" end
            saved=math.min(saved,gain)
            local matched,why
            local function accept(w,cp,replayed)
                if w<=wi or replayed~=required[w] then why="purchase" return false end
                local ref=prepared.routes[idx] and prepared.routes[idx][w]
                local ok,reason=compareBoundary(cp,ref,w)
                why=reason
                if ok then matched=w return true end
                return false
            end
            local v=simulate(simState,idx,rollout.policy,false,moves,nil,nil,true,skips,{wave=wi,age=s.waveAge,delay=s.timerRemaining,freezePurchases=true,endWave=endWave,history=rollout.history,acceptBoundary=accept})
            if not v then return nil,"short_budget" end
            if not v.skips[wi] then return nil,"natural_clear_first" end
            if v.unknown>0 or v.loss>0.01 or math.abs(v.ledgerError)>0.01 then return nil,"short_replay" end
            if not matched then return nil,"boundary_"..tostring(why or "missing") end
            checkpointWave=math.max(checkpointWave,matched)
            worst=math.min(worst,v.lives)
        end
        local threat=0
        for _,e in pairs(s.enemies or {}) do threat+=e.hp+(e.shield or 0) end
        return {allowed=true,prepared=true,reason="prepared_checkpoint_skip",tested=1,predictedLoss=0,checkpointWave=checkpointWave,checkpointHP=worst,threat=threat,lives=s.lives,delay=s.timerRemaining,saved=saved,savedReal=saved/math.max(0.01,s.speed or 1)}
    end
    function x.compareSkips(s,rollout,cursor)
        local started=os.clock()
        local quick,why=x.preparedSkip(s,rollout,cursor)
        if quick then return quick end
        if why=="natural_clear_first" then return {allowed=false,reason=why,preparedReason=why,tested=1} end
        if not s.waveAge or not s.timerRemaining or s.timerRemaining<=3.5*(s.speed or 1)+0.5 or s.wave>=maxWave then return {allowed=false,reason="no_window"} end
        local wi=s.wave
        local age=s.waveAge
        local delay=s.timerRemaining
        local policy=rollout.policy
        local voteBudget=math.max(0.1,delay/math.max(0.01,s.speed or 1)-3.5-0.5)
        local limit=math.min(s.runtimeSlice and 7 or 3,voteBudget)
        local simState=table.clone(s)
        simState.cancel=function() return os.clock()-started>limit end
        local candidates={}
        local function evaluate(skipAt,cancelUnspawned,freezePurchases,replay,replaySkips)
            local worst,finish,minimumCash,loss=math.huge,0,math.huge,0
            local chosen
            for idx in pairs(routes) do
                local v=simulate(simState,idx,policy,false,replay,nil,nil,false,replaySkips,{wave=wi,age=age,delay=delay,skipAt=skipAt,cancelUnspawned=cancelUnspawned,freezePurchases=freezePurchases,history=rollout.history})
                if not v then return nil end
                if not chosen then chosen=v end
                if not v.complete or replay and v.replayed~=#replay or math.abs(v.ledgerError)>0.01 or skipAt and not v.skips[wi] then
                    return {complete=false,lives=v.lives,time=v.time,loss=v.loss,at=skipAt,remaining=v.remaining}
                end
                worst=math.min(worst,v.lives)
                finish=math.max(finish,v.time)
                minimumCash=math.min(minimumCash,v.cash)
                loss=math.max(loss,v.loss)
            end
            return {complete=true,lives=worst,time=finish,loss=loss,cash=minimumCash,at=skipAt,score=objective({time=finish,lives=worst},s.lives),plan=chosen}
        end
        local first=age+3.5*(s.speed or 1)
        if first>=age+delay-0.1 then return {allowed=false,reason="no_window",preparedReason=why} end
        local planned=rollout.skips and rollout.skips[wi]
        local canReplay=first>=c.forecast.wave(wi).last+0.25
        if canReplay then
            for w=wi+1,maxWave-1 do
                if rollout.skips[w] and rollout.skips[w]<c.forecast.wave(w).last then canReplay=false break end
            end
        end
        if canReplay then
            local moves={}
            for i=cursor or 1,#rollout.moves do moves[#moves+1]=rollout.moves[i] end
            local skips=table.clone(rollout.skips)
            skips[wi]=first
            local fast=evaluate(first,false,true,moves,skips)
            if fast and fast.complete then
                skips[wi]=nil
                local natural=evaluate(nil,false,false,moves,skips)
                if natural and natural.complete then
                    local saved=natural.time-fast.time
                    if saved>0.8 and fast.lives>=natural.lives-0.01 and fast.score+0.8<natural.score then
                        local threat=0
                        for _,e in pairs(s.enemies or {}) do threat+=e.hp+(e.shield or 0) end
                        return {allowed=true,prepared=true,reason="verified_replay_skip",tested=2,predictedLoss=fast.loss,waitLoss=natural.loss,saved=saved,savedReal=saved/math.max(0.01,s.speed or 1),threat=threat,lives=s.lives,delay=delay,preparedReason=why}
                    end
                    return {allowed=false,reason="replay_wait_better",tested=2,preparedReason=why,predictedLoss=fast.loss,waitLoss=natural.loss,saved=saved}
                end
            end
            if os.clock()-started>=limit then return {allowed=false,reason="replay_budget",preparedReason=why,tested=fast and 1 or 0} end
        end
        local wait=evaluate(nil,false)
        if not wait then return {allowed=false,reason="branch_budget",preparedReason=why,tested=0} end
        local now=evaluate(first,false,true)
        if not now then return {allowed=false,reason="branch_budget",preparedReason=why,tested=1} end
        local w=c.forecast.wave(wi)
        if now.complete and first<w.last then
            local cancel=evaluate(first,true,true)
            if not cancel then return {allowed=false,reason="branch_budget",preparedReason=why,tested=2} end
            if not cancel.complete then now.complete=false now.cancelRisk=true
            else
                now.lives=math.min(now.lives,cancel.lives)
                now.loss=math.max(now.loss,cancel.loss)
                now.time=math.max(now.time,cancel.time)
                now.score=objective(now,s.lives)
            end
        end
        -- When an immediate zero-loss continuation is already proven faster,
        -- do not spend the remaining vote window on three optional full replays.
        if wait.complete and now.complete and now.loss<=0.01 and now.lives>=s.lives-0.01 and now.score+0.8<wait.score and now.lives>=wait.lives-0.01 then
            local saved=wait.time-now.time
            local savedReal=saved/math.max(0.01,s.speed or 1)
            if savedReal>os.clock()-started+0.15 then
                local threat=0
                for _,e in pairs(s.enemies or {}) do threat+=e.hp+(e.shield or 0) end
                local plan=now.plan
                now.plan=nil wait.plan=nil
                return {allowed=true,reason="verified_immediate_skip",predictedLoss=now.loss,waitLoss=wait.loss,saved=saved,savedReal=savedReal,delay=delay,threat=threat,lives=s.lives,preparedReason=why,tested=2,now=now,wait=wait,alternatives={},bestAt=first,plan=plan}
            end
        end
        -- Unsafe immediate skip: recheck the fresh state instead of spending
        -- the rest of the window simulating speculative later transitions.
        if not now.complete or now.loss>0.01 then
            local threat=0
            for _,e in pairs(s.enemies or {}) do threat+=e.hp+(e.shield or 0) end
            now.plan=nil wait.plan=nil
            return {allowed=false,reason="unsafe_now_recheck",predictedLoss=now.loss,waitLoss=wait.loss,delay=delay,threat=threat,lives=s.lives,preparedReason=why,tested=2,now=now,wait=wait}
        end
        local best=wait.complete and wait or nil
        local function consider(v)
            if v and v.complete and (not best or v.score<best.score) then best=v end
        end
        consider(now)
        local tested=2
        for _,d in ipairs({2,5,10}) do
            local at=first+d
            if at<age+delay-1 then
                local v=evaluate(at,false)
                if not v then break end
                tested+=1
                if v.complete and at<w.last then
                    local cancel=evaluate(at,true)
                    if not cancel then break end
                    if not cancel.complete then v.complete=false
                    else v.lives=math.min(v.lives,cancel.lives) v.loss=math.max(v.loss,cancel.loss) v.time=math.max(v.time,cancel.time) v.score=objective(v,s.lives) end
                end
                consider(v)
                candidates[#candidates+1]={at=at,complete=v.complete,lives=v.lives,time=v.time,loss=v.loss}
            end
        end
        local saved=wait.complete and now.complete and wait.time-now.time or nil
        local allowed=now.complete and best==now and (not wait.complete or now.score+0.8<wait.score) and (not wait.complete or now.lives>=wait.lives-0.01)
        local plan=allowed and now.plan or nil
        local threat=0
        for _,e in pairs(s.enemies or {}) do threat+=e.hp+(e.shield or 0) end
        now.plan=nil wait.plan=nil
        return {allowed=allowed,reason=allowed and "full_match_skip" or best and best~=now and "better_wait_or_later" or "unsafe_skip",predictedLoss=now.loss,waitLoss=wait.loss,saved=saved,savedReal=saved and saved/math.max(0.01,s.speed or 1),delay=delay,threat=threat,lives=s.lives,preparedReason=why,tested=tested,now=now,wait=wait,alternatives=candidates,bestAt=best and best.at,plan=plan}
    end
    -- Persist only the proposed move schedule, never simulator state or checkpoints.
    -- A cached schedule must pass the same full replay on every current route.
    function x.verifyCached(s,entry,rebaseline)
        if type(entry)~="table" or type(entry.moves)~="table" or #entry.moves==0 or #entry.moves>5000 or type(entry.policy)~="table" or type(entry.skips)~="table" then return nil end
        local began=os.clock()
        local policy=table.clone(entry.policy)
        policy.grenades=true
        local skips={}
        for _,v in ipairs(entry.skips) do
            if type(v)~="table" or type(v.wave)~="number" or v.wave%1~=0 or v.wave<1 or v.wave>=maxWave or type(v.age)~="number" or v.age<0 or v.age>10000 then return nil end
            skips[v.wave]=v.age
        end
        local seenPositions={}
        local team=c.team.GetLocalPlayerTeamIndex()
        local previousWave,previousAge=0,0
        for _,a in ipairs(entry.moves) do
            if s.runtimeSlice then s.runtimeSlice() end
            if type(a)~="table" or type(a.pos)~="table" or type(a.wave)~="number" or a.wave%1~=0 or a.wave<previousWave or a.wave>maxWave or type(a.age)~="number" or a.age<0 or a.age>10000 or a.wave==previousWave and a.age<previousAge-1e-6 then return nil end
            if type(a.path1)~="number" or type(a.path2)~="number" or not c.ranger.valid(a.path1,a.path2) then return nil end
            if a.kind~=nil and a.kind~="purchase" and a.kind~="target" and a.kind~="sell" then return nil end
            if a.query~=nil and (type(a.query)~="number" or a.query%1~=0 or a.query<0 or a.query>3) then return nil end
            for _,axis in ipairs({"x","y","z"}) do
                local n=a.pos[axis]
                if type(n)~="number" or n~=n or math.abs(n)>1e6 then return nil end
            end
            local key=string.format("%.17g:%.17g:%.17g",a.pos.x,a.pos.y,a.pos.z)
            if not seenPositions[key] then
                if not c.placementHandler.Check(c.physics.vec(a.pos),c.ranger.config,team) then return nil end
                seenPositions[key]=true
            end
            previousWave,previousAge=a.wave,a.age
        end
        local verifiedRoutes,checks={},{}
        local worst,robustTime=math.huge,0
        local chosen
        local early=false
        for wi,at in pairs(skips) do if at+1e-6<c.forecast.wave(wi).last then early=true break end end
        local function passed(v)
            return v and v.complete and v.to==maxWave and v.replayed==#entry.moves and v.unknown==0 and math.abs(v.ledgerError)<=0.01 and v.lives>=speedFloor-0.01
        end
        local simState=table.clone(s)
        simState.cancel=function() return (s.cancel and s.cancel()) or os.clock()-began>12 end
        for idx in pairs(routes) do
            local v,cps=simulate(simState,idx,policy,false,entry.moves,function(w,z)
                if s.progress then s.progress(1,1,w,z.lives,"cached route check") end
            end,nil,true,skips)
            if not passed(v) or not cps then return nil end
            if not chosen then chosen=v end
            worst=math.min(worst,v.lives)
            robustTime=math.max(robustTime,v.time)
            if early then
                local alt=table.clone(policy)
                alt.cancelEarly=true
                local test=simulate(simState,idx,alt,false,entry.moves,nil,nil,false,skips)
                if not passed(test) then return nil end
                worst=math.min(worst,test.lives)
                robustTime=math.max(robustTime,test.time)
            end
            verifiedRoutes[idx]=cps
            checks[#checks+1]={route=idx,complete=true,lives=v.lives,earlyLoss=v.earlyLoss,remaining=v.remaining,replayed=v.replayed}
        end
        if not chosen or type(entry.time)~="number" or (not rebaseline and robustTime>entry.time+1) then return nil end
        -- A model revision can change the predicted duration. This flag
        -- never waives complete replay, full HP, or ledger verification.
        chosen.moves=entry.moves chosen.skips=skips chosen.policy=policy
        chosen.ready=true chosen.routeLives=worst chosen.checks=checks chosen.abilityReplay=true
        chosen.time=robustTime chosen.realTime=robustTime/1.5
        chosen.searchMode="cached_verified" chosen.reusedVerifiedCheckpoints=true
        chosen.attempts=1 chosen.computeTime=os.clock()-began
        chosen.model="adaptive_v41_deadline_rescue"
        chosen.cacheVerified=true
        prepared={moves=chosen.moves,routes=verifiedRoutes}
        return chosen
    end

    -- Keep exact verification checkpoints paired with the selected plan.
    function x.capturePrepared(plan)
        if prepared and plan and prepared.moves==plan.moves then return prepared end
    end
    function x.restorePrepared(plan,checkpoint)
        if checkpoint and checkpoint.moves==plan.moves then prepared=checkpoint return true end
        return false
    end
    function x.evolve(s,entry,focus,iteration)
        local idx,short
        for k,r in pairs(routes) do if not short or r.length<short then idx,short=k,r.length end end
        if not idx then return nil end
        local began=os.clock()
        local state=table.clone(s)
        state.cancel=function() return (s.cancel and s.cancel()) or os.clock()-began>=10 end
        local p=table.clone(entry.policy)
        p.repairs=table.clone(p.repairs or {})
        p.skipAges={}
        for _,v in ipairs(entry.skips or {}) do p.skipAges[v.wave]=v.age end
        focus=math.clamp(focus or maxWave,1,maxWave)
        local variant=(iteration or 0)%4
        local rng=Random.new(17231+(iteration or 0)*7919+focus*31)
        -- Compact overlapping repairs so continuous search does not grow
        -- the policy indefinitely.
        local oldRepairs=p.repairs
        p.repairs={}
        for w=0,maxWave do
            local patch=table.clone(settings(entry.policy,w))
            patch.from=w patch.to=w patch.repairs=nil patch.skipAges=nil
            p.repairs[#p.repairs+1]=patch
        end
        for wi=math.max(0,focus-2),math.min(maxWave,focus+1) do
            local patch=table.clone(settings(entry.policy,wi))
            patch.from=wi patch.to=wi patch.repairs=nil patch.skipAges=nil
            patch.speedPlacement=true patch.groupPlacement=variant~=1
            patch.speedWeight=math.clamp((patch.speedWeight or 2.8)*rng:NextNumber(0.65,1.55),1.5,8)
            patch.priceExponent=({0.15,0.35,0,0.25})[variant+1]
            patch.reserve=({0,2,4,0})[variant+1]
            patch.capitalHorizon=math.floor(math.clamp((patch.capitalHorizon or 45)*rng:NextNumber(0.65,1.4),15,85))
            patch.timeWeight=math.clamp((patch.timeWeight or 1)*rng:NextNumber(0.5,1.6),0.1,4)
            patch.crowdFactor=math.clamp((patch.crowdFactor or 0.6)+rng:NextNumber(-0.2,0.2),0.1,1.5)
            patch.deadlineMode=true patch.emergencySpend=true
            patch.batchUpgrades=true patch.commitChain=variant~=3
            patch.fast=true patch.earlySkip=false patch.skipDelay=0 patch.skipResidual=1
            patch.branchPick=nil patch.branchStart=nil
            p.repairs[wi+1]=patch
            p.skipAges[wi]=nil
        end
        local v=simulate(state,idx,p,false,nil,nil,nil,false)
        if not v or not v.complete or v.lives<speedFloor-0.01 or math.abs(v.ledgerError)>0.01 then return nil end
        if state.cancel() then return nil end
        local skips={}
        for w,age in pairs(v.skips) do skips[#skips+1]={wave=w,age=age} end
        p.skipAges=nil
        local trial={schema=3,mapKey=entry.mapKey,time=v.time+1,moves=v.moves,policy=p,skips=skips}
        local verified=x.verifyCached(state,trial)
        if verified then verified.model="v9_evolution" verified.evolutionFocus=focus verified.evolutionVariant=variant end
        return verified
    end

    function x.search(s)
        local began=os.clock()
        local idx,short
        for k,r in pairs(routes) do if not short or r.length<short then idx,short=k,r.length end end
        if not idx then return end
        local best,failed,bestPrepared
        local bestSearchNode
        local refining=false
        local refinementTimeLimit
        local pool={}
        local signatures={}
        local policySeen={}
        local stageBest={}
        local attempts=0
        local duplicatePolicies=0
        local duplicateResults=0
        local improvedAt=0
        local bestRank=-math.huge
        local function policyKey(p)
            local fields={"allocator","vectorMode","throughputMode","crowdFactor","branchPick","branchStart","urgentRisk","batchUpgrades","deadlineMode","contention","siteBias","speedPlacement","speedWeight","groupPlacement","emergencySpend","reserve","liveWeight","investInterval","skipResidual","hpExponent","saturation","saturationPower","vectorQuery","capitalMode","capitalHorizon","lookAhead","priceExponent","timeWeight","portfolioWait","risk","siteBreadth","fast","earlySkip","skipDelay","querySearch","commitChain","focusType","focusWeight"}
            local key={tostring(p.cancelEarly),tostring(p.grenades),tostring(p.grenadeScale)}
            for w=0,maxWave do
                local v=settings(p,w)
                for _,k in ipairs(fields) do key[#key+1]=tostring(v[k]) end
                key[#key+1]=tostring(p.skipAges and p.skipAges[w])
            end
            return table.concat(key,";")
        end
        local round=0
        local firstWinAt,firstWinAttempt
        local rootCursor=0
        local repairAttempts=0
        local function stopSearch()
            if not best then return false end
            local elapsed=os.clock()-began
            if best.routeLives>=speedFloor-0.01 then
                return attempts-firstWinAttempt>=4 or os.clock()-firstWinAt>=6 or elapsed>=45
            end
            return attempts-firstWinAttempt>=16 or elapsed>=80
        end
        local function weakestLate(v)
            local worst,loss=math.max(1,v.to),0
            for _,w in ipairs(v.history) do
                if w.loss>loss then worst,loss=w.wave,w.loss end
            end
            return worst
        end
        local function weak(v)
            for _,w in ipairs(v.history) do
                if v.earlyLoss>earlyLimit and w.wave<=5 and w.loss>1 then return w.wave end
            end
            for _,w in ipairs(v.history) do
                if w.loss>25 then return w.wave end
            end
            return math.max(1,v.to)
        end
        local function score(v)
            local eligible=v.complete and v.lives>0
            return v.to*1000000+(eligible and 100000000 or 0)-(eligible and speedRank(v.time,v.lives,v.earlyLoss,#v.moves) or math.min(v.loss, cfg.StartingLives+math.max(0,v.loss-cfg.StartingLives)*0.12)*120+(v.remainingHP or 0)*2+(v.earlyLoss or 0)*180)
        end
        local function retain(v,p,w,stressTest,checkpoints)
            local key={}
            for _,a in ipairs(v.moves) do key[#key+1]=string.format("%s:%d:%.2f:%.2f:%.2f:%.2f:%d:%d:%d",a.kind or "purchase",a.wave,a.age or 0,a.pos.x,a.pos.y,a.pos.z,a.path1,a.path2,a.query or 0) end
            for wi=1,maxWave-1 do key[#key+1]=string.format("s%d:%.2f",wi,v.skips[wi] or -1) end
            key=table.concat(key,";")
            local rank=score(v)
            if stressTest then rank+=stressTest.to*5000+stressTest.lives*40-math.max(0,stressTest.earlyLoss-stressEarlyLimit)*100 end
            if signatures[key] and signatures[key]>=rank then duplicateResults+=1 return end
            signatures[key]=rank
            local item={v=v,p=p,w=w or weak(v),rank=rank,stress=stressTest,key=key,checkpoints=checkpoints}
            for i=#pool,1,-1 do if pool[i].key==key then table.remove(pool,i) end end
            if not stageBest[v.to] or item.rank>stageBest[v.to].rank then stageBest[v.to]=item end
            if rank>bestRank then bestRank=rank improvedAt=attempts end
            pool[#pool+1]=item
            table.sort(pool,function(a,b) return a.rank>b.rank end)
            while #pool>24 do table.remove(pool) end
        end
        local function report(i,n,w,z,phase)
            if s.progress then s.progress(i,n,w,z.lives,phase) end
        end
        local function evaluate(policy,i,n,phase,parent,precomputed,precomputedCheckpoints)
            local key=policyKey(policy)
            if policySeen[key] then duplicatePolicies+=1 return true end
            policySeen[key]=true
            attempts+=1
            if round>0 then repairAttempts+=1 end
            local v,checkpoints=precomputed,precomputedCheckpoints
            if not v then v,checkpoints=simulate(s,idx,policy,false,nil,function(w,z) report(i,n,w,z,phase) end,parent,true) end
            if not v then return false end
            if not failed or score(v)>score(failed) then failed=v end
            local problem=weak(v)
            local failedStress
            local reason=not v.complete and (v.unknown>0 and "unknown_data" or v.lives<=0 and "defeat" or "enemies_remaining") or math.abs(v.ledgerError)>0.01 and "cash_mismatch" or "victory"
            if s.progress then s.progress(i,n,v.to,v.lives,"result "..phase,{reason=reason,cash=v.cash,earlyLoss=v.earlyLoss,remaining=v.remaining,remainingHP=v.remainingHP,unknown=v.unknown,spent=v.spent,income=v.income,bonuses=v.bonuses,ledgerError=v.ledgerError,attempt=attempts,wave=v.to,reusedWaves=v.reusedWaves,bossHP=v.bossHP,lastLeak=v.lastLeak,towers=v.history[#v.history] and v.history[#v.history].towers or 0,maxed=v.history[#v.history] and v.history[#v.history].maxed or 0,time=v.time,refunds=v.refunds,allocator=policy.vectorMode and "factorized" or "legacy",detectors=v.history[#v.history] and v.history[#v.history].detectors,levels=v.history[#v.history] and v.history[#v.history].levels}) end
            if reason=="victory" then
                local ok=true
                local worst=v.lives
                local robustEarly=v.earlyLoss or 0
                local robustTime=v.time
                local robust
                local checkPolicy=table.clone(policy)
                -- Replay the same full ability model as the search; uncertainty
                -- is handled by explicit estimates, not by deleting abilities.
                checkPolicy.grenades=true
                local checks={}
                local verifiedRoutes={}
                for k in pairs(routes) do
                    local test,cps=simulate(s,k,checkPolicy,false,v.moves,function(w,z) report(i,n,w,z,"route check "..phase) end,nil,true,v.skips)
                    if not test then return false end
                    checks[#checks+1]={route=k,complete=test.complete,lives=test.lives,earlyLoss=test.earlyLoss,remaining=test.remaining,replayed=test.replayed}
                    worst=math.min(worst,test.lives)
                    robustEarly=math.max(robustEarly,test.earlyLoss or 0)
                    robustTime=math.max(robustTime,test.time)
                    if k==idx then robust=test end
                    local why=not test.complete and (test.unknown>0 and "unknown_data" or test.lives<=0 and "defeat" or "enemies_remaining") or math.abs(test.ledgerError)>0.01 and "cash_mismatch" or test.replayed~=#v.moves and "incomplete_replay" or "passed"
                    if s.progress then s.progress(i,n,test.to,test.lives,"route result "..phase,{reason=why,cash=test.cash,earlyLoss=test.earlyLoss,remaining=test.remaining,remainingHP=test.remainingHP,unknown=test.unknown,spent=test.spent,income=test.income,bonuses=test.bonuses,ledgerError=test.ledgerError,blockedMove=test.blockedMove,replayed=test.replayed}) end
                    if why=="passed" then
                        local early=false
                        for wi,at in pairs(v.skips) do if at+1e-6<c.forecast.wave(wi).last then early=true break end end
                        if early then
                            local alternative=table.clone(checkPolicy)
                            alternative.cancelEarly=true
                            local alt=simulate(s,k,alternative,false,v.moves,nil,nil,false,v.skips)
                            if not alt then return false end
                            worst=math.min(worst,alt.lives)
                            robustEarly=math.max(robustEarly,alt.earlyLoss or 0)
                            robustTime=math.max(robustTime,alt.time)
                            if not alt.complete or alt.replayed~=#v.moves or math.abs(alt.ledgerError)>0.01 then why="early_skip_uncertain" test=alt end
                        end
                    end
                    if why=="passed" then verifiedRoutes[k]=cps end
                    if why~="passed" then
                        ok=false
                        failedStress=test
                        problem=test.blockedMove and math.min(weak(test),test.blockedMove.wave) or weak(test)
                        if why=="early_loss" then
                            for _,h in ipairs(test.history) do if h.wave<=5 and h.loss>0 then problem=h.wave break end end
                        end
                        break
                    end
                end
                if ok then
                    local candidate=table.clone(robust or v)
                    candidate.coverageDiagnostics={}
                    for _,w in ipairs(v.history) do
                        if w.coverageBudget then candidate.coverageDiagnostics[#candidate.coverageDiagnostics+1]={wave=w.wave,budget=w.coverageBudget} end
                    end
                    candidate.moves=v.moves
                    candidate.skips=v.skips
                    candidate.policy=checkPolicy
                    candidate.ready=true
                    candidate.routeLives=worst
                    candidate.checks=checks
                    candidate.abilityReplay=true
                    candidate.time=robustTime
                    if not firstWinAt then firstWinAt=os.clock() firstWinAttempt=attempts end
                    local rank=speedRank(robustTime,worst,robustEarly,#v.moves)
                    candidate.selectionScore=rank
                    local improves=not best or rank<best.selectionScore or rank==best.selectionScore and worst>best.routeLives
                    -- A healthy winner may only be replaced by another healthy
                    -- winner. Inside that feasible set, minimize time, not HP.
                    if best and best.routeLives>=speedFloor-0.01 and worst<speedFloor-0.01 then
                        improves=false
                    elseif best and best.routeLives<speedFloor-0.01 and worst>=speedFloor-0.01 then
                        improves=true
                    elseif refining and best then
                        improves=rank<best.selectionScore-0.05
                    end
                    if improves then
                        best=candidate
                        bestPrepared={moves=candidate.moves,routes=verifiedRoutes}
                        bestSearchNode={p=policy,v=v,checkpoints=checkpoints}
                    end
                end
            end
            retain(v,policy,problem,failedStress,checkpoints)
            return true
        end
        -- Beam search on *simulated wave boundaries*. A node owns a concrete
        -- checkpoint, including enemies, cooldowns, projectiles, cash and actions.
        -- Branch policies generate different investments; combat, not heuristic
        -- rank, decides whether each node survives. All winners still get replayed.
        local beamRuns,beamReused,beamReached=0,0,0
        local beam={{p=vectorRoots[1],checkpoints=nil}}
        local function branchPolicy(parent,from,to,k)
            local root=vectorRoots[(k*7+from*3)%#vectorRoots+1]
            local p=table.clone(parent.p)
            p.repairs=table.clone(parent.p.repairs or {})
            local patch=table.clone(root)
            patch.from=from patch.to=to
            patch.batchUpgrades=true
            patch.vectorMode=true
            patch.throughputMode=k~=4
            patch.speedPlacement=k~=4
            -- Keep non-group branches as an independent control.
            patch.groupPlacement=k==1 or k==3 or k==5
            patch.speedWeight=({2.8,1.8,4.0,0,3.5,2.2})[(k-1)%6+1]
            patch.crowdFactor=({0.4,0.8,1,0.6,0.65,0.9})[(k-1)%6+1]
            patch.hpExponent=({0.0,0.25,0.5,0.35,0.2,0.6})[(k-1)%6+1]
            patch.priceExponent=({-0.18,0.05,0.25,0.12,0.4,0.0})[(k-1)%6+1]
            patch.reserve=({12,8,4,8,0,12})[(k-1)%6+1]
            patch.portfolioWait=({1.0,1.12,1.25,1.08,1.5,0.95})[(k-1)%6+1]
            patch.capitalHorizon=({60,45,30,45,25,70})[(k-1)%6+1]
            patch.lookAhead=({5,4,3,6,2,7})[(k-1)%6+1]
            patch.commitChain=true
            patch.deadlineMode=k==3 or k==5
            patch.urgentRisk=0.8
            patch.emergencySpend=patch.deadlineMode
            patch.vectorQuery=(k==2 or k==6) and 2 or 0
            patch.branchPick=(k==2 or k==6) and (k==2 and 2 or 3) or nil
            patch.branchStart=patch.branchPick and from or nil
            -- Add one aggressive (but post-spawn) skip candidate to the beam.
            -- The original conservative branch remains available.
            patch.fast=k~=4
            patch.skipResidual=k==4 and 0.08 or 1
            patch.skipDelay=({0,2,0,5,0,3})[(k-1)%6+1]
            patch.earlySkip=false
            patch.investInterval=1.25
            p.repairs[#p.repairs+1]=patch
            return p
        end
        local function boundaryKey(node,wi)
            local z=node.checkpoints[wi].z
            local parts={}
            -- Only deduplicate identical action/skip prefixes, not rounded
            -- snapshots of positions, cooldowns or enemies.
            for _,a in ipairs(z.moves) do
                parts[#parts+1]=table.concat({a.kind or "purchase",tostring(a.wave),tostring(a.age),tostring(a.pos.x),tostring(a.pos.y),tostring(a.pos.z),tostring(a.path1),tostring(a.path2),tostring(a.query),tostring(a.upper)},":")
            end
            for j=1,wi do parts[#parts+1]="skip:"..j..":"..tostring(z.skips[j]) end
            return table.concat(parts,";").."|"..tostring(z.lives)..":"..tostring(z.cash)..":"..tostring(z.time)..":"..tostring(z.branchStage)
        end
        for from=1,maxWave,2 do
            if stopSearch() or #beam==0 or os.clock()-began>=35 then break end
            local to=math.min(maxWave,from+1)
            local candidates,seen={},{}
            for pi,parent in ipairs(beam) do
                for k=1,(from==1 and 6 or 5) do
                    if s.cancel and s.cancel() then return end
                    if os.clock()-began>=35 or stopSearch() then break end
                    local p=branchPolicy(parent,from==1 and 0 or from,to,k)
                    local res,cps=simulate(s,idx,p,false,nil,nil,parent,true,nil,nil,to)
                    if not res then return end
                    beamRuns+=1 beamReused+=res.reusedWaves or 0
                    if res.to==to and res.lives>0 and res.unknown==0 and math.abs(res.ledgerError)<0.01 and cps[to] then
                        beamReached=math.max(beamReached,to)
                        local node={p=p,v=res,checkpoints=cps}
                        if to==maxWave then
                            if res.complete then
                                if not evaluate(p,k,5,"beam final",nil,res,cps) then return end
                            end
                        else
                            local key=boundaryKey(node,to)
                            if not seen[key] then
                                seen[key]=true
                                local z=cps[to].z
                                local allocator=capitalByRoute[idx]
                                node.ready=allocator and allocator.readiness(z,to+1,s.runtimeSlice) or 0
                                node.remaining=res.remainingHP or 0
                                candidates[#candidates+1]=node
                            end
                        end
                    elseif not failed or score(res)>score(failed) then failed=res end
                end
                if stopSearch() then break end
            end
            if to==maxWave then break end
            if #candidates==0 then break end
            -- Multi-objective beam: best health, future readiness, cash and
            -- speed each get a slot. Never confuse different portfolio states.
            local nextBeam,used={},{}
            local function pick(rank)
                local chosen,bestValue
                for _,node in ipairs(candidates) do
                    if not used[node] then
                        local value=rank(node)
                        if not chosen or value>bestValue then chosen,bestValue=node,value end
                    end
                end
                if chosen then used[chosen]=true nextBeam[#nextBeam+1]=chosen end
            end
            local function balance(n)
                return n.v.lives*2+n.ready*450+n.v.cash/120-n.v.time*0.35-n.remaining*0.035
            end
            pick(balance)
            pick(function(n) return n.v.lives*5+n.ready*220-n.remaining*0.08-n.v.time*0.15 end)
            pick(function(n) return n.ready*900+n.v.lives*1.5+n.v.cash/160-n.remaining*0.03 end)
            -- Reserve one beam slot explicitly for fast, healthy prefixes.
            pick(function(n) return -n.v.time*2+n.ready*300+n.v.cash/120
                -math.max(0,speedFloor-n.v.lives)*10-n.remaining*0.05 end)
            beam=nextBeam
            if s.progress then s.progress(to,maxWave,to,beam[1].v.lives,"beam boundary "..to.." | "..#candidates.." survivors | "..beamRuns.." branches") end
        end
        -- Extend retained concrete states before spending time on full restarts.
        if not stopSearch() then
            for i,node in ipairs(beam) do
                if node.v and os.clock()-began<45 then
                    local p=branchPolicy(node,node.v.to+1,maxWave,i)
                    if not evaluate(p,i,#beam,"beam extend",node) then return end
                    if stopSearch() then break end
                end
            end
        end
        -- Keep a portion of cheap baseline roots. Deadline-aware variants
        -- run as independent policies and preserve full combat verification.
        for i=1,math.min(8,#vectorRoots) do
            if stopSearch() then break end
            local p=table.clone(vectorRoots[i])
            p.deadlineMode=true p.emergencySpend=true p.batchUpgrades=true
            p.contention=({0.025,0.07,0.15})[i%3+1]
            p.commitChain=true
            p.priceExponent=({-0.1,0.05,0.22,0.45})[i%4+1]
            p.reserve=({0,2,4,8})[i%4+1]
            p.speedPlacement=i%2==1
            p.speedWeight=i%3==0 and 4 or 2.8
            p.fast=p.speedPlacement
            p.earlySkip=false p.skipDelay=0 p.skipResidual=1
            if s.cancel and s.cancel() then return end
            if os.clock()-began>=35 then break end
            if not evaluate(p,i,math.min(8,#vectorRoots),"deadline seed") then return end
            if stopSearch() then break end
        end
        -- Try inexpensive vector roots before expensive legacy repair.
        for i=1,#vectorRoots do
            if stopSearch() then break end
            if s.cancel and s.cancel() then return end
            if i>1 and (os.clock()-began>=65 or i>18) then break end
            rootCursor=i
            local p=table.clone(policies[i])
            p.batchUpgrades=true
            if not evaluate(p,i,#policies,"seed") then return end
            if stopSearch() then break end
        end
        while not stopSearch() do
            if s.cancel and s.cancel() then return end
            if not best and (attempts>=120 or os.clock()-began>=90) then
                local diagnostic=table.clone(failed or {})
                diagnostic.ready=false
                diagnostic.reason="search_budget_exhausted"
                diagnostic.attempts=attempts
                diagnostic.computeTime=os.clock()-began
                diagnostic.beamRuns=beamRuns diagnostic.beamReached=beamReached diagnostic.beamReused=beamReused
                return nil,diagnostic
            end
            round+=1
            -- Interleave fresh starts with repairs; do not wait for all roots.
            if not best and rootCursor<#policies and (rootCursor<#vectorRoots or round%4==0) then
                rootCursor+=1
                if not evaluate(policies[rootCursor],rootCursor,#policies,"seed") then return end
                if stopSearch() then break end
            end
            local parents=table.clone(pool)
            local diverse={}
            for w=1,maxWave do if stageBest[w] then diverse[#diverse+1]=stageBest[w] end end
            local stagnating=not best and attempts-improvedAt>=16
            assert(#parents>0,"no evaluated candidates")
            local count=6
            local tested=0
            for i=1,count do
                if s.cancel and s.cancel() then return end
                if not best and (attempts>=120 or os.clock()-began>=90) then break end
                local parent=parents[1+((round+i-2)%math.min(#parents,i%4==0 and 24 or 6))]
                if i%4==0 and #diverse>0 then parent=diverse[1+((round+i)%#diverse)] end
                local source=parent.stress or parent.v
                local w=(best or i%3==0) and weakestLate(source) or i%3==1 and math.max(1,source.to) or parent.w
                if parent.stress and i%3~=0 then w=parent.w end
                local back=i==1 and 1 or i==2 and 2 or i==3 and 3 or i==4 and math.min(w,4+round%4) or i==5 and 1 or math.min(w,2+round%6)
                if parent.stress then back=math.max(back,i%6) end
                local from=math.max(0,w-back)
                local to=w>=12 and maxWave or math.min(maxWave,w+1+(i%3))
                local p=table.clone(parent.p)
                p.repairs=table.clone(parent.p.repairs or {})
                local patch=table.clone(settings(parent.p,from))
                patch.from=from patch.to=to
                patch.capitalHorizon=({15,22,35,55,80,110})[(i+round)%6+1]
                if patch.vectorMode then
                    patch.deadlineMode=i%3~=0
                    patch.batchUpgrades=true
                    patch.contention=({0.025,0.07,0.15})[(round+i)%3+1]
                    patch.siteBias=({0.7,0.9,1,1.1,1.3,1.6})[(round+i)%6+1]
                    patch.emergencySpend=(round+i)%2==0
                    patch.reserve=({0,2,4,6,9,12})[(i+round)%6+1]
                    patch.liveWeight=0.15+((round*3+i)%10)*0.16
                    patch.hpExponent=0.15+((round+i*5)%12)*0.06
                    patch.saturation=0.08+((round*7+i)%15)*0.13
                    patch.saturationPower=0.8+((round+i*2)%12)*0.14
                    patch.investInterval=({0.75,1.25,2,3})[(round+i)%4+1]
                    patch.skipResidual=({0.08,0.18,0.35})[(round+i)%3+1]
                end
                patch.lookAhead=({2,3,4,5})[(i+round)%4+1]
                patch.priceExponent=patch.deadlineMode and (-0.12+((round+i)%6)*0.10) or (0.25+((round+i)%7)*0.10)
                patch.timeWeight=0.10+((round*3+i)%8)*0.13
                patch.portfolioWait=0.85+((round+i)%6)*0.20
                patch.risk=0.65+((round+i)%5)*0.16
                patch.siteBreadth=({3,6,9})[(i+round)%3+1]
                patch.querySearch=(i+round)%4~=0
                patch.commitChain=patch.deadlineMode or (i+round)%3~=0
                if not best and source.lastLeak and (patch.deadlineMode or i%2==1) then
                    patch.focusType=source.lastLeak.type
                    patch.focusWeight=1.5+(round%3)*0.5
                else patch.focusType=nil patch.focusWeight=nil end
                patch.fast=best~=nil and i%4~=0 patch.earlySkip=false
                patch.skipDelay=({0,2,5,10,20,35})[(i+round)%6+1]
                if i%3==0 then
                    p=table.clone(parent.p)
                    p.skipAges=table.clone(parent.p.skipAges or {})
                    local wi=best and 1+((round*5+i*3)%math.max(1,maxWave-1)) or math.max(1,math.min(maxWave-1,w-1-(round+i)%math.max(1,math.min(w,5))))
                    local wv=c.forecast.wave(wi)
                    local old=source.skips[wi] or math.max(15,wv.last+0.5)
                    local delta=best and ({-8,-4,-2,2,4,8})[(round+i)%6+1] or ({4,8,15,25})[(round+i)%4+1]
                    if best and not source.skips[wi] then
                        p.skipAges[wi]=math.max(20.25,wv.last+({0.5,3,7,12})[(round+i)%4+1])
                    else p.skipAges[wi]=i%6==0 and -1 or math.max(20.25,old+delta) end
                else
                    p.repairs[#p.repairs+1]=patch
                end
                if p.repairs and #p.repairs>18 then table.remove(p.repairs,1) end
                -- Periodic independent restarts break the repeated elite/checkpoint basin.
                if stagnating and i%3==1 and not patch.deadlineMode then
                    local q=table.clone(vectorRoots[1+((round*17+i*7)%#vectorRoots)])
                    q.batchUpgrades=true
                    q.repairs=nil q.skipAges={}
                    q.capitalHorizon=15+(round*13+i*11)%90
                    q.lookAhead=2+(round+i)%4
                    q.priceExponent=0.25+((round*7+i)%9)*0.08
                    q.timeWeight=0.10+((round*3+i)%12)*0.10
                    q.portfolioWait=0.8+((round+i)%9)*0.15
                    q.risk=0.65+((round+i)%7)*0.14
                    q.siteBreadth=({3,6,9,12})[(round+i)%4+1]
                    q.querySearch=(round+i)%4~=0
                    q.commitChain=(round+i)%3~=0
                    q.fast=false q.earlySkip=false
                    p=q parent=nil from=0 to=maxWave
                elseif stagnating and i%3==2 and not patch.deadlineMode then
                    -- Change actual combat/economic settings before the first damaging wave.
                    local first=weak(source)
                    from=math.max(0,first-3-(round%4))
                    to=maxWave
                    patch.from=from patch.to=to patch.fast=false patch.earlySkip=false
                    patch.siteBreadth=9
                    patch.risk=0.65
                    p=table.clone(parent.p)
                    p.repairs=table.clone(parent.p.repairs or {})
                    p.repairs[#p.repairs+1]=patch
                    p.skipAges=table.clone(parent.p.skipAges or {})
                    for w=math.max(1,from),maxWave-1 do p.skipAges[w]=-1 end
                end
                tested+=1
                local phase=string.format("repair %d | weak wave %d | revise %d-%d%s",round,w,from,to,stagnating and " | diversify" or "")
                if not evaluate(p,i,count,phase,parent) then return end
                if stopSearch() then break end
                if s.runtimeSlice then s.runtimeSlice() else task.wait() end
            end
            if tested==0 and not best then continue end
            if s.runtimeSlice then s.runtimeSlice() else task.wait(0.1) end
        end
        -- Preserve the first fully replayed winner. Spend only a short,
        -- separate budget on its weakest wave, not on unrelated restarts.
        local initialWinner=assert(best,"search ended without a validated plan")
        local firstWinnerLives,firstWinnerTime=initialWinner.routeLives,initialWinner.time
        local refinementRuns=0
        local refinementBegan=os.clock()
        local refinementAccepted=0
        -- Cold-start latency is part of the end-to-end objective.
        local refinementLimit=math.min(8,math.max(0,90-(refinementBegan-began)))
        refinementTimeLimit=firstWinnerTime+math.min(30,firstWinnerTime*0.035)
        refining=true
        for k=1,8 do
            if not bestSearchNode or os.clock()-refinementBegan>=refinementLimit then break end
            if s.cancel and s.cancel() then return end
            -- No arbitrary time target: refine the measured slow waves.
            local parent=bestSearchNode
            local worstWave,worstLoss=1,0
            local focusType,focusLoss=nil,0
            for _,w in ipairs(parent.v.history) do
                if w.loss>worstLoss then worstWave,worstLoss=w.wave,w.loss end
            end
            local h=parent.v.history[worstWave]
            if h then
                for name,amount in pairs(h.leakByType or {}) do
                    if amount>focusLoss then focusType,focusLoss=name,amount end
                end
            end
            local p=table.clone(parent.p)
            p.repairs=table.clone(parent.p.repairs or {})
            p.skipAges=table.clone(parent.p.skipAges or {})
            local from,to
            if parent.v.lives>=speedFloor-0.01 and k%2==1 then
                -- Try earlier terminal capital deployment, not just leak repair.
                -- The existing full-route replay must accept the result.
                from=math.max(0,maxWave-2) to=maxWave worstWave=maxWave
                for wi=from,to do
                    local patch=table.clone(settings(parent.p,wi))
                    patch.repairs=nil patch.skipAges=nil
                    patch.from=wi patch.to=wi
                    patch.vectorMode=true patch.batchUpgrades=true
                    patch.throughputMode=true patch.commitChain=true
                    patch.reserve=0 patch.capitalHorizon=({20,25,30,40})[math.floor((k+1)/2)]
                    patch.speedPlacement=true patch.groupPlacement=true patch.speedWeight=({4,6,2.5,3.5})[math.floor((k+1)/2)]
                    patch.fast=true patch.earlySkip=false patch.skipDelay=0 patch.skipResidual=1
                    patch.lookAhead=2 patch.deadlineMode=true patch.emergencySpend=true
                    patch.timeWeight=math.max(1.0,patch.timeWeight or 0)
                    patch.liveWeight=math.max(1.0,patch.liveWeight or 0)
                    patch.branchPick=nil patch.branchStart=nil
                    p.repairs[#p.repairs+1]=patch
                end
            elseif worstLoss>0 then
                from=math.max(0,worstWave-({1,2,3,2,4,1,3,2})[k])
                to=worstWave
                for wi=from,to do
                    local patch=table.clone(settings(parent.p,wi))
                    patch.repairs=nil patch.skipAges=nil
                    patch.from=wi patch.to=wi
                    patch.vectorMode=true patch.batchUpgrades=true
                    patch.throughputMode=true
                    patch.focusType=focusType
                    patch.focusWeight=({2,3.5,2.5,4,2,3,5,2.5})[k]
                    patch.liveWeight=math.max(patch.liveWeight or 0,({0.7,1.15,0.5,1.4,0.9,1.2,0.8,1.5})[k])
                    patch.timeWeight=math.max(patch.timeWeight or 0,({0.4,0.7,1.1,0.6,1.6,0.8,0.5,1.2})[k])
                    patch.priceExponent=({0.05,0.25,0.4,0.0,0.15,0.35,-0.05,0.2})[k]
                    patch.reserve=({4,0,8,2,12,0,6,2})[k]
                    patch.portfolioWait=({1.1,1.5,1.0,1.2,0.95,1.3,1.05,1.4})[k]
                    patch.deadlineMode=k==2 or k==4 or k==6
                    patch.emergencySpend=patch.deadlineMode
                    patch.urgentRisk=0.55
                    patch.commitChain=true
                    patch.fast=false
                    patch.branchPick=nil patch.branchStart=nil
                    p.repairs[#p.repairs+1]=patch
                    if wi>=1 and wi<maxWave then p.skipAges[wi]=-1 end
                end
            else
                -- Once HP is full, try a conservative earlier skip on a
                -- measured slow wave. Replay still checks the entire match.
                local slow=-math.huge
                for _,w in ipairs(parent.v.history) do
                    if w.wave<maxWave and not cfg.Waves[w.wave].SkipWaveDisabled then
                        local forecast=c.forecast.wave(w.wave)
                        local slack=w.time-math.max(20.25,forecast.last+1)
                        if slack>slow then worstWave,slow=w.wave,slack end
                    end
                end
                if slow<=1 then break end
                from=worstWave to=worstWave
                local w=c.forecast.wave(worstWave)
                p.skipAges[worstWave]=math.max(20.25,w.last+1,parent.v.history[worstWave].time-({4,8,12,16,6,10,14,18})[k])
            end
            local previous=best
            refinementRuns+=1
            local candidateStart=os.clock()
            local oldCancel=s.cancel
            s.cancel=function()
                return (oldCancel and oldCancel()) or os.clock()-refinementBegan>=refinementLimit
            end
            local ok=evaluate(p,k,8,string.format("winner refine | wave %d | revise %d-%d",worstWave,from,to),parent)
            s.cancel=oldCancel
            if oldCancel and oldCancel() then return end
            -- Timeout is not a reason to discard an already verified winner.
            if not ok then break end
            if best~=previous then refinementAccepted+=1 end
            -- Keep exploring while the bounded refinement budget remains.
        end
        refining=false
        local plan=assert(best,"search ended without a validated plan")
        plan.firstWinnerLives=firstWinnerLives plan.firstWinnerTime=firstWinnerTime
        plan.refinementRuns=refinementRuns plan.refinementAccepted=refinementAccepted
        plan.refinementSeconds=os.clock()-refinementBegan
        plan.ready=true
        -- Reuse the checkpoints from the exact successful route replays.
        -- Do not simulate the same winning moves a third time.
        prepared=bestPrepared
        plan.model="v8_joint_investment_screen"
        plan.beamRuns=beamRuns plan.beamReached=beamReached plan.beamReused=beamReused
        plan.searchMode=s.firstVerified and "first_verified" or "optimize"
        plan.reusedVerifiedCheckpoints=prepared~=nil
        plan.repairAttempts=repairAttempts
        plan.rootAttempts=rootCursor
        plan.grenadeModel="shared_catalog_and_live"
        plan.bossMotionModel="observed_lower_bound_cast_pauses"
        plan.abilityModels={GrenadeLevel1=c.ability.spec("GrenadeLevel1",abilityCatalog.GrenadeLevel1,base.range),GrenadeLevel2=c.ability.spec("GrenadeLevel2",abilityCatalog.GrenadeLevel2,base.range)}
        plan.duplicatePolicies=duplicatePolicies
        plan.duplicateResults=duplicateResults
        plan.computeTime=os.clock()-began
        plan.realTime=plan.time/1.5
        plan.attempts=attempts
        plan.repairRounds=round
        return nil,plan
    end
    return x
end
return m
