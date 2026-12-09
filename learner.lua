local m={}
local hs=game:GetService("HttpService")
function m.new(log)
    local x={}
    local archive,file,active,started,wave,waveAt,actual,pending,grenades
    local function loadFile(name)
        if type(readfile)~="function" then return nil end
        local ok,v=pcall(function()
            local raw=readfile(name)
            if #raw>2500000 then return nil end
            return hs:JSONDecode(raw)
        end)
        return ok and type(v)=="table" and v or nil
    end
    function x.open(key)
        file="Strateg_ai_v9_"..string.gsub(key,"[^%w_-]","_")..".json"
        archive=loadFile(file)
        if not archive or archive.schema~=1 or archive.mapKey~=key then
            archive={schema=1,mapKey=key,runs=0,history={}}
        end
        archive.runs=math.max(0,math.floor(tonumber(archive.runs) or 0))
        if type(archive.history)~="table" then archive.history={} end
        return archive
    end
    function x.entry(plan,key)
        local skips={}
        for w,age in pairs(plan.skips or {}) do skips[#skips+1]={wave=w,age=age} end
        table.sort(skips,function(a,b) return a.wave<b.wave end)
        local policy=table.clone(plan.policy)
        policy.skipAges=nil
        return {schema=3,mapKey=key,time=plan.time,moves=plan.moves,policy=policy,skips=skips}
    end
    function x.seed(key)
        if archive.champion and type(archive.champion.entry)=="table" then
            return archive.champion.entry,"champion"
        end
        local best
        local map=string.match(key,"^(.*):") or key
        for _,v in ipairs({"v7","v8"}) do
            local e=loadFile("Strateg_plan_"..v.."_"..string.gsub(map,"[^%w_-]","_")..".json")
            if e and e.schema==3 and e.mapKey==key and type(e.time)=="number" and
                (not best or e.time<best.time) then best=e end
        end
        return best,best and "legacy_seed" or nil
    end
    function x.begin(plan,key,mode)
        active={entry=x.entry(plan,key),mode=mode,predicted=plan.time/1.5,expected={}}
        for _,h in ipairs(plan.history or {}) do active.expected[tostring(h.wave)]=h.time/1.5 end
        started=nil wave=nil waveAt=nil actual={} pending={}
        grenades={casts=0,earlyMissing=0,unknown=0,observed=0}
        log.record("debug",{event="ai_trial",mode=mode,runs=archive.runs,expected=active.predicted,
            champion=archive.champion and archive.champion.seconds})
    end
    function x.cast(a,s)
        if not active or not a.target then return end
        local e=s.enemies[a.target]
        if not e then return end
        grenades.casts+=1
        if not a.serverTargetKnown then grenades.unknown+=1 end
        pending[#pending+1]={id=a.target,impact=s.time+(a.flight or 0)/math.max(1,s.speed or 1),
            hp=e.hp+(e.shield or 0),known=a.serverTargetKnown==true,predicted=a.predictedImpactHP,
            tower=a.id,wave=s.wave,name=a.name}
    end
    function x.observe(s)
        if not active or not s.running and not s.outcome then return end
        if s.running and not started then started=s.time wave=s.wave waveAt=s.time end
        if not started then return end
        if wave~=s.wave or s.outcome then
            actual[tostring(wave)]=(actual[tostring(wave)] or 0)+s.time-waveAt
            wave=s.wave waveAt=s.time
        end
        for i=#pending,1,-1 do
            local q=pending[i]
            local e=s.enemies[q.id]
            if not e and s.time<q.impact-0.12 then
                grenades.earlyMissing+=1
                log.record("debug",{event="ai_grenade_observation",status="target_missing_before_estimated_impact",
                    wave=q.wave,id=q.id,tower=q.tower,known=q.known,secondsEarly=q.impact-s.time,
                    hpBefore=q.hp,predictedImpactHP=q.predicted})
                table.remove(pending,i)
            elseif s.time>=q.impact+0.12 or s.outcome then
                grenades.observed+=1
                log.record("debug",{event="ai_grenade_observation",status="impact_window_sample",wave=q.wave,
                    id=q.id,tower=q.tower,known=q.known,hpBefore=q.hp,
                    hpAfter=e and e.hp+(e.shield or 0),present=e~=nil,predictedImpactHP=q.predicted})
                table.remove(pending,i)
            end
        end
        if not s.outcome then return end
        local seconds=s.time-started
        local record={seconds=seconds,mode=active.mode,predicted=active.predicted,lives=s.lives,
            outcome=s.outcome,kills=s.kills,waves=actual,expected=active.expected,grenades=grenades}
        archive.runs+=1
        archive.history[#archive.history+1]=record
        while #archive.history>12 do table.remove(archive.history,1) end
        local full=s.maxLives or 500
        local improved=s.outcome=="win" and s.lives>=full-0.01 and
            (not archive.champion or type(archive.champion.seconds)~="number" or seconds<archive.champion.seconds)
        if improved then archive.champion={seconds=seconds,entry=active.entry,waves=actual,expected=active.expected,kills=s.kills} end
        local saved=false
        if type(writefile)=="function" then
            saved=pcall(function() writefile(file,hs:JSONEncode(archive)) end)
        end
        log.record("debug",{event="ai_learning_result",record=record,improved=improved,
            champion=archive.champion and archive.champion.seconds,saved=saved,file=file})
        active=nil
    end
    function x.focus(count)
        local champion=archive.champion
        local list={}
        for w=1,count do
            local real=champion and champion.waves and champion.waves[tostring(w)] or 0
            local sim=champion and champion.expected and champion.expected[tostring(w)] or real
            list[#list+1]={wave=w,rank=real+math.abs(real-sim)*0.4}
        end
        table.sort(list,function(a,b) if a.rank==b.rank then return a.wave>b.wave end return a.rank>b.rank end)
        return list[(math.floor(archive.runs/2)%math.min(4,#list))+1].wave
    end
    return x
end
return m
