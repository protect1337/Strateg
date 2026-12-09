local m={}
local function fmt(n)
    if type(n)~="number" or n~=n then return "--:--.--" end
    n=math.max(0,n)
    local cs=math.floor(n*100+0.5)
    return string.format("%02d:%02d.%02d",math.floor(cs/6000),math.floor(cs/100)%60,cs%100)
end
function m.new()
    local x={started=false,play=false,deadline=nil,best=nil,trials=0,wins=0,improvements=0}
    local player=game:GetService("Players").LocalPlayer
    local parent=player:WaitForChild("PlayerGui")
    local old=parent:FindFirstChild("StrategAIControl")
    if old then old:Destroy() end
    local gui=Instance.new("ScreenGui")
    gui.Name="StrategAIControl" gui.ResetOnSpawn=false gui.DisplayOrder=100
    gui.Parent=parent
    local frame=Instance.new("Frame")
    frame.Size=UDim2.fromOffset(346,326)
    frame.Position=UDim2.new(1,-358,0.5,-163)
    frame.BackgroundColor3=Color3.fromRGB(24,28,36)
    frame.BorderSizePixel=0 frame.Active=true frame.Draggable=true frame.Parent=gui
    local corner=Instance.new("UICorner") corner.CornerRadius=UDim.new(0,9) corner.Parent=frame
    local function label(y,h,txt,size)
        local l=Instance.new("TextLabel")
        l.Position=UDim2.fromOffset(12,y) l.Size=UDim2.new(1,-24,0,h)
        l.BackgroundTransparency=1 l.TextColor3=Color3.fromRGB(230,235,243)
        l.Font=Enum.Font.Gotham l.TextSize=size or 14 l.TextXAlignment=Enum.TextXAlignment.Left
        l.Text=txt l.Parent=frame return l
    end
    label(7,25,"Strateg AI v10.1  |  Simulation",17)
    label(40,18,"Search seconds (0 = unlimited)",13)
    local input=Instance.new("TextBox")
    input.Position=UDim2.fromOffset(12,63) input.Size=UDim2.fromOffset(94,32)
    input.BackgroundColor3=Color3.fromRGB(45,52,65) input.TextColor3=Color3.new(1,1,1)
    input.Text="120" input.TextSize=16 input.Font=Enum.Font.Gotham
    input.ClearTextOnFocus=false input.Parent=frame
    local function button(txt,left,top,width)
        local b=Instance.new("TextButton")
        b.Position=UDim2.fromOffset(left,top) b.Size=UDim2.fromOffset(width,32)
        b.BackgroundColor3=Color3.fromRGB(45,79,115) b.TextColor3=Color3.new(1,1,1)
        b.Text=txt b.TextSize=13 b.Font=Enum.Font.GothamBold b.Parent=frame
        return b
    end
    local start=button("Start / extend",116,63,218)
    local play=button("Finish search & play best",12,104,322)
    local status=label(142,36,"Waiting for Start",13)
    status.TextWrapped=true
    local attempts=label(181,19,"Trials: 0",13)
    local elapsed=label(203,19,"Search: 00:00.00",13)
    local best=label(225,19,"Best simulated @1.5x: --",14)
    local gameTime=label(247,19,"Game time @1x: --",13)
    local real=label(269,19,"Actual: --",13)
    local delta=label(291,19,"Error: --",13)
    start.Activated:Connect(function()
        if x.locked or x.play then return end
        local n=tonumber(input.Text)
        if not n or n~=n or n<0 or n>86400 then status.Text="Enter 0-86400 seconds" return end
        x.started=true
        x.deadline=n>0 and os.clock()+n or math.huge
        status.Text="Searching..."
    end)
    play.Activated:Connect(function()
        if x.locked then return end
        if not x.started then x.started=true x.deadline=math.huge end
        x.play=true status.Text="Finishing current trial..."
    end)
    function x.canSearch()
        return x.started and not x.play and os.clock()<(x.deadline or 0)
    end
    function x.update(plan,trial,accepted,phase)
        if trial then x.trials+=1 if trial.ready then x.wins+=1 end end
        if accepted then x.improvements+=1 end
        if plan and plan.ready then
            x.best=plan.time
            x.expected={}
            local sum=0
            for _,h in ipairs(plan.history or {}) do
                sum+=(h.time or 0)/1.5
                x.expected[h.wave]=sum
            end
            best.Text="Best simulated @1.5x: "..fmt(plan.time/1.5).."  |  "..string.format("%.0f HP",plan.routeLives or 0)
            gameTime.Text="Game time @1x: "..fmt(plan.time)
        end
        attempts.Text=string.format("Trials: %d | verified: %d | improved: %d",x.trials,x.wins,x.improvements)
        if phase then status.Text=phase end
    end
    function x.begin()
        x.searchAt=os.clock()
    end
    function x.phase(w,phase,detail)
        if detail and detail.attempt then
            x.trials+=1
            attempts.Text=string.format("Trials: %d | verified: %d | improved: %d",x.trials,x.wins,x.improvements)
        end
        if not x.locked and not x.play then status.Text=tostring(phase).." | wave "..tostring(w).."/18" end
    end
    function x.tick(s)
        if x.searchAt and not x.locked then
            local remaining=x.deadline and x.deadline-os.clock() or 0
            elapsed.Text="Search: "..fmt(os.clock()-x.searchAt).." | left: "..(remaining==math.huge and "unlimited" or fmt(math.max(0,remaining)))
        end
        if s.running and not x.realAt then x.realAt=s.time x.realWave=s.wave end
        if x.realAt and (s.running or s.outcome) then
            local t=s.time-x.realAt
            real.Text="Actual: "..fmt(t)..(s.outcome and (" | "..s.outcome) or (" | wave "..tostring(s.wave)))
            if s.outcome and x.best then
                local d=t-x.best/1.5
                delta.Text="Final actual - sim: "..(d>=0 and "+" or "-")..fmt(math.abs(d))
            elseif not x.realWave then
                x.realWave=s.wave
            elseif s.wave~=x.realWave then
                local completed=x.realWave
                x.realWave=s.wave
                if x.expected and x.expected[completed] then
                    local d=t-x.expected[completed]
                    delta.Text="Through W"..tostring(completed)..": "..(d>=0 and "+" or "-")..fmt(math.abs(d))
                end
            end
        end
    end
    function x.lock()
        x.locked=true
        status.Text="Best verified plan selected"
        start.Active=false play.Active=false input.TextEditable=false
    end
    function x.failed(reason)
        x.started=false x.play=false x.deadline=nil
        x.searchAt=nil
        status.Text=reason or "No verified winner. Start to retry."
    end
    return x
end
return m
