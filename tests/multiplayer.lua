-- Run in a standalone Lua process. Use the production slot functions with memory-only files.
local f=assert(io.open(arg and arg[1] or "LUTTSaveManager/Scripts/main.lua","rb"))
local src=f:read("*a"); f:close()
local code=src:match("(local function chooseWorld.-)\nlocal function roomPoll")
local env=setmetatable({ROOT="slots",SAVE_DIR="live",STATE_FILE="state",State={active=1,slots={},userFile="user_0"},
    Ui={closeAll=function() end},os={}}, {__index=_G})
local clock=100
local files={["live\\user_0.sav"]="solo"}
local state=env.State
for i=1,7 do state.slots[i]={seconds=0} end
env.os.time=function() clock=clock+1;return clock end
env.os.remove=function(p) files[p]=nil;return true end
env.readFile=function(p) return files[p] end
env.writeFile=function(p,v) files[p]=v;return true end
env.livePath=function(n) return "live\\"..n end
env.fileExists=function(p) return files[p]~=nil end
env.mkdirs=function() end
env.listSav=function(d)
    local r={}
    for path in pairs(files) do
        if path:sub(1,#d+1)==d.."\\" and path:match("%.sav$") then r[#r+1]=path:sub(#d+2) end
    end
    return r
end
-- Host resume exports a checkpoint before replacing the live save.
local function profile(place)
    local function str(s) return string.pack("<s4",s.."\0") end
    local function field(key,kind,value)
        return str(key)..str(kind)..string.pack("<I4I4B",0,#value,0)..value
    end
    return "GVAS"..str("Save_User_C")
        ..field("CurrentLocation","StrProperty",str(place))
        ..field("PlayerLocation","StructProperty",string.rep("\0",24))
        ..field("CompletedFlags","ArrayProperty",string.pack("<I4",0))
        ..field("UnlockedLocations","ArrayProperty",string.pack("<I4",0))
end
env.callNewGame=function() files["live\\user_0.sav"]=profile("fresh");return true end
env.reloadMemory=function() return true end
env.callContinue=function() return true end
local dir=src:match("(local function slotDir.-)\nlocal function readFile")
local save=src:match("(local function saveState.-)\nlocal function loadState")
local open,remove=assert(load(dir..save..code.."\nreturn openWorld,removeWorld","slots","t",env))()
local function key(n) return string.rep(n,32) end
for i=1,3 do
    open(key(i),0)
    assert(state.active==i+3)
    files["live\\user_0.sav"]=profile("progress"..i)
end
open(key(1),0)
assert(files["live\\user_0.sav"]==profile("progress1"))
assert(files["slots\\room.initial"]:find("progress1|"..string.rep("0",48).."|-|-",1,true))
open(key(4),0)
assert(state.active==5 and files["slots\\world-"..key(2).."\\user_0.sav"]==profile("progress2"))
env.callContinue=function() return false end
assert(not pcall(open,key(1),0))
assert(state.active==5 and files["live\\user_0.sav"]==profile("fresh"))
assert(files["slots\\slot1\\user_0.sav"]=="solo")

env.os.rename=function(a,b)
    local moved={}
    for k,v in pairs(files) do
        if k:sub(1,#a+1)==a.."\\" then moved[b..k:sub(#a+1)]=v; files[k]=nil end
    end
    for k,v in pairs(moved) do files[k]=v end
    return next(moved)~=nil
end
state.playing=false
assert(not pcall(remove,key(1),2))
assert(not pcall(remove,key(4),0))
remove(key(4),2)
assert(state.active==7 and not state.slots[5].world)
open(key(5),2)
assert(state.active==5 and files["slots\\slot1\\user_0.sav"]=="solo")
assert(not files["slots\\world-"..key(4).."\\slot.id"])
