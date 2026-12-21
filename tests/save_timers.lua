local f=assert(io.open("LUTTSaveManager/Scripts/main.lua","rb"))
local source=f:read("*a")
f:close()
assert(load(source))
local code=assert(source:match("(local function pollEvery.-)\npollEvery%(1000"))
local timers,queue={},{}
local state={onMenu=true}
local env={State=state,Log=error,
    LoopAsync=function(ms,fn) timers[ms]=fn end,
    ExecuteInGameThread=function(fn) queue[#queue+1]=fn end}
setmetatable(env,{__index=_G})
local pollEvery=assert(load(code.."\nreturn pollEvery","timers","t",env))()
local hover,save=0,0
local function checkHover() hover=hover+1 end
env.LoopInGameThreadWithDelay=function(ms,fn) timers[ms]=fn;return ms end
pollEvery(60,checkHover)
pollEvery(1000,function() save=save+1 end)
for i=1,1000 do assert(timers[60]()==false) end
state.openingMenu=true
timers[60]()
timers[1000]()
assert(hover==1000 and save==1 and #queue==0)
state.openingMenu=nil
env.LoopInGameThreadWithDelay=nil
pollEvery(60,checkHover)
for i=1,100 do timers[60]() end
assert(#queue==1)
state.onMenu=false
table.remove(queue,1)()
assert(hover==1000,"late hover touched a closed menu")
state.onMenu=true
timers[60]()
table.remove(queue,1)()
assert(hover==1001)
