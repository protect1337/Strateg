local m={}
function m.assess(s,c,routes,los,elapsed,spots,funded,search,rollout,cursor)
    if not search or not rollout then return {allowed=false,reason="no_continuation"} end
    local result=search.compareSkips(s,rollout,cursor)
    if result.allowed and (result.predictedLoss or 0)>0.01 then
        result.allowed=false
        result.reason="skip_loss_guard"
        result.plan=nil
    end
    return result
end
return m
