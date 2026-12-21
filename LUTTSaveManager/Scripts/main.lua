-- SaveManager for Light Up The Town (UE4SS Lua mod)
--
-- Three save slots. The game only knows one set of files (user_0.sav, MasterSaveData.sav and one
-- file per level) in %LOCALAPPDATA%\LightUpTheTown\Saved\SaveGames. Each slot keeps its own copy of
-- that set in SaveGames\LUTTSlots\slotN; picking a slot swaps its files in. Every time the game
-- saves, the saved file is copied into the slot you are playing, so "save and quit" always lands in
-- the right slot.
local Ui = require("sm_ui")

local SRC = debug.getinfo(1, "S").source
local srcPath = SRC:gsub("^@", ""):gsub("\\", "/")
local MOD_DIR = srcPath:match("^(.*)/[^/]+/[^/]+$")

local logStarted = false
local function Log(msg)
  print("[SaveManager] " .. tostring(msg) .. "\n")
  if MOD_DIR then
    local f = io.open(MOD_DIR .. "/savemanager_log.txt", logStarted and "a" or "w")
    if f then logStarted = true; f:write(os.date("%H:%M:%S ") .. tostring(msg) .. "\n"); f:close() end
  end
end

Ui.init(Log)

-- Settings -------------------------------------------------------------------------------
local SLOT_COUNT = 3
local MENU_CLASS = "W_MainMenu_C"
local MENU_PATH = "/Game/UserInterface/W_MainMenu.W_MainMenu_C:"
local GI_PATH = "/Game/Blueprints/DecorationList/GameInstance_LUTT.GameInstance_LUTT_C:"
local NEW_HANDLER = "BndEvt__W_MainMenu_button_new_K2Node_ComponentBoundEvent_4_CommonButtonBaseClicked__DelegateSignature"
local CONT_HANDLER = "BndEvt__W_MainMenu_UI_LUTT_Button_Generic_3_K2Node_ComponentBoundEvent_2_CommonButtonBaseClicked__DelegateSignature"
local MASTER_SLOT = "MasterSaveData"

local localAppData = os.getenv("LOCALAPPDATA")
if not localAppData or localAppData == "" then
  localAppData = (os.getenv("USERPROFILE") or "C:\\Users\\Public") .. "\\AppData\\Local"
end
local SAVE_DIR = localAppData .. "\\LightUpTheTown\\Saved\\SaveGames"
local ROOT = SAVE_DIR .. "\\LUTTSlots"
local STATE_FILE = ROOT .. "\\slots.txt"
local BACKUP_DIR = ROOT .. "\\original_backup"

local State = {
  active = nil,            -- slot number whose files are currently in SaveGames
  slots = {},              -- [n] = { seconds = 0, location = nil }
  playing = false,         -- true between picking a slot and returning to the main menu
  passing = false,         -- true while we call the game's own click handler
  dirty = false,
  hostName = nil,
  ticks = 0,
  userFile = "user_0",
}
for i = 1, 7 do State.slots[i] = { seconds = 0, location = nil } end

-- small helpers -------------------------------------------------------------------------
local function valid(o)
  if o == nil then return false end
  local ok, v = pcall(function() return o:IsValid() end)
  return ok and v == true
end

local function toStr(v)
  if type(v) == "string" then return v end
  if v == nil then return nil end
  local ok, s = pcall(function() return v:ToString() end)
  if ok and s then return s end
  return tostring(v)
end

local function paramStr(p)
  local ok, v = pcall(function() return p:get() end)
  if not ok then v = p end
  return toStr(v)
end

-- Post-hooks pass the parameters in a different position than pre-hooks, so look through all of
-- them for the one that is text (the slot name) instead of trusting a fixed position.
local function firstString(...)
  for _, p in ipairs({ ... }) do
    local ok, v = pcall(function() return p:get() end)
    if not ok then v = p end
    if type(v) == "string" then return v end
    if type(v) == "userdata" then
      local ok2, str = pcall(function() return v:ToString() end)
      if ok2 and type(str) == "string" and str ~= "" and not str:find("^UObject") then return str end
    end
  end
end

local function slotDir(i)
  -- Slot 7 is an unlisted destination for late writes from a removed live world.
  if i==7 then return ROOT.."\\removed-"..State.slots[i].world.."-"..State.slots[i].used end
  if i>=4 then return ROOT.."\\world-"..assert(State.slots[i].world) end
  return ROOT .. "\\slot" .. i end

local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function writeFile(path, data)
  local f = io.open(path, "wb")
  if not f then return false end
  local ok=f:write(data)
  return f:close() and ok~=nil
end

local function fileExists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end

local function copyFile(src, dst)
  local d = readFile(src)
  if not d then return false end
  return writeFile(dst, d)
end

local function run(cmd)
  local p = io.popen(cmd)
  if not p then return "" end
  local out = p:read("a") or ""
  p:close()
  return out
end

local function listSav(dir)
  local out = {}
  local text = run('cmd /c dir /b "' .. dir .. '\\*.sav" 2>nul')
  for line in text:gmatch("[^\r\n]+") do
    if line:lower():match("%.sav$") then out[#out + 1] = line end
  end
  return out
end

local function listSavNewest(dir)
  local out = {}
  local text = run('cmd /c dir /b /o-d "' .. dir .. '\\*.sav" 2>nul')
  for line in text:gmatch("[^\r\n]+") do
    if line:lower():match("%.sav$") then out[#out + 1] = line end
  end
  return out
end

local function mkdirs(list)
  local parts = {}
  for _, d in ipairs(list) do parts[#parts + 1] = 'if not exist "' .. d .. '" mkdir "' .. d .. '"' end
  run('cmd /c ' .. table.concat(parts, " & ") .. ' 2>nul')
end

-- Reads CurrentLocation out of a Save_User .sav (GVAS: name, "StrProperty", size, flag, value).
local function parseLocation(data)
  if not data then return nil end
  local ok, res = pcall(function()
    local p = data:find("CurrentLocation\0", 1, true)
    if not p then return nil end
    local t = "StrProperty\0"
    local q = data:find(t, p, true)
    if not q then return nil end
    q = q + #t + 9                              -- 8 byte size + 1 byte guid flag
    local len = string.unpack("<i4", data, q)
    q = q + 4
    if len > 1 and len < 200 then
      return data:sub(q, q + len - 2)
    elseif len < -1 and len > -200 then
      local n = -len
      local chars = {}
      for i = 0, n - 2 do chars[#chars + 1] = string.char(data:byte(q + i * 2)) end
      return table.concat(chars)
    end
  end)
  if ok and type(res) == "string" and res ~= "" then return res end
end

local function fmtTime(sec)
  sec = math.floor(sec or 0)
  if sec <= 0 then return "time played: not tracked yet" end
  local h = sec // 3600
  local m = (sec % 3600) // 60
  if h > 0 then return string.format("%dh %dm played", h, m) end
  if m > 0 then return string.format("%dm played", m) end
  return "under a minute played"
end

local function prettyLocation(loc)
  if not loc or loc == "" then return "unknown level" end
  return (loc:gsub("_", " "))
end

-- "Midtown01_0.sav" -> "Midtown", "Suburb01Edit_0.sav" -> "Suburb", "Tutorial_Home_1.sav" -> "Tutorial Home"
local function levelFromFile(file)
  local n = file:gsub("%.[Ss][Aa][Vv]$", "")
  n = n:gsub("_%d+$", ""):gsub("Edit$", ""):gsub("%d+$", ""):gsub("_+$", "")
  if n == "" then return nil end
  return (n:gsub("_", " "))
end

local function isLevelFile(file)
  local n = file:gsub("%.[Ss][Aa][Vv]$", "")
  return n ~= MASTER_SLOT and not n:lower():match("^user_")
end

-- the level you last saved in = the newest level file in the live save folder
local function levelFromLive()
  for _, name in ipairs(listSavNewest(SAVE_DIR)) do
    if isLevelFile(name) then return levelFromFile(name) end
  end
end

-- state file -----------------------------------------------------------------------------
local function saveState()
  local lines = { "active=" .. tostring(State.active or "") }
  for i = 1, 7 do
    if State.slots[i].world then
      lines[#lines+1]="slot"..i..".world="..State.slots[i].world
      lines[#lines+1]="slot"..i..".used="..State.slots[i].used
    end
    lines[#lines + 1] = string.format("slot%d.seconds=%d", i, math.floor(State.slots[i].seconds))
    lines[#lines + 1] = string.format("slot%d.location=%s", i, State.slots[i].location or "")
    lines[#lines + 1] = string.format("slot%d.level=%s", i, State.slots[i].level or "")
  end
  local data=table.concat(lines,"\n").."\n"
  local prior=readFile(STATE_FILE)
  if prior then assert(writeFile(STATE_FILE..".bak",prior)) end
  assert(writeFile(STATE_FILE,data) and readFile(STATE_FILE)==data)
  State.dirty = false
end

local function loadState()
  local text = readFile(STATE_FILE)
  if not text or not text:match("^active=[1-7]\n") then text=readFile(STATE_FILE..".bak") or text end
  if not text then return false end
  for line in text:gmatch("[^\r\n]+") do
    local k, v = line:match("^([%w%.]+)=(.*)$")
    if k == "active" then
      State.active = tonumber(v)
    elseif k then
      local n, field = k:match("^slot(%d+)%.(%w+)$")
      n = tonumber(n)
      if n and State.slots[n] then
        if field=="world" and n>=4 and #v==32 and v:match("^[a-f0-9]+$") then State.slots[n].world=v
        elseif field=="used" then State.slots[n].used=tonumber(v) or 0
        elseif field == "seconds" then State.slots[n].seconds = tonumber(v) or 0
        elseif field == "location" then State.slots[n].location = (v ~= "" and v or nil)
        elseif field == "level" then State.slots[n].level = (v ~= "" and v or nil) end
      end
    end
  end
  if State.active and State.active>3 then assert(State.slots[State.active].world,"Missing multiplayer world key") end
  return State.active ~= nil
end

-- slot file operations --------------------------------------------------------------------
local function livePath(name) return SAVE_DIR .. "\\" .. name end

local function refreshLocation(i)
  local data = readFile(slotDir(i) .. "\\" .. State.userFile .. ".sav")
  local loc = parseLocation(data)
  if loc then State.slots[i].location = loc end
end

local function slotHasSave(i)
  return fileExists(slotDir(i) .. "\\" .. State.userFile .. ".sav")
end

-- copy every live save into the slot being played
local function syncAll()
  if not State.active then return end
  local n = 0
  for _, name in ipairs(listSav(SAVE_DIR)) do
    assert(copyFile(livePath(name),slotDir(State.active).."\\"..name),"Could not copy save")
    n=n+1
  end
  refreshLocation(State.active)
  State.dirty = true
  Log("Copied " .. n .. " live save file(s) into slot " .. State.active)
end

local function clearLive()
  for _, name in ipairs(listSav(SAVE_DIR)) do os.remove(livePath(name)) end
end

local function clearSlot(i)
  for _, name in ipairs(listSav(slotDir(i))) do os.remove(slotDir(i) .. "\\" .. name) end
end

local function loadSlotIntoLive(i)
  local n = 0
  for _, name in ipairs(listSav(slotDir(i))) do
    if copyFile(slotDir(i) .. "\\" .. name, livePath(name)) then n = n + 1 end
  end
  Log("Loaded " .. n .. " file(s) from slot " .. i .. " into the live save folder")
end

-- the game keeps its saves in memory; after swapping files, reload them
local function reloadMemory(strict)
  local gi = FindFirstOf("GameInstance_LUTT_C")
  if not valid(gi) then Log("reloadMemory: no GameInstance_LUTT_C found"); return end
  local statics = StaticFindObject("/Script/Engine.Default__GameplayStatics")
  local uid = toStr(gi.CurrentUserID) or State.userFile
  local ok, err = pcall(function()
    local u = statics:LoadGameFromSlot(uid, 0)
    if strict then assert(valid(u),"Multiplayer user save failed to load") end
    if valid(u) then gi.CurrentUserSave = u; Log("Reloaded user save '" .. uid .. "' into memory")
    else Log("reloadMemory: LoadGameFromSlot(" .. uid .. ") gave nothing") end
    local m = statics:LoadGameFromSlot(MASTER_SLOT, 0)
    if valid(m) then gi.MasterSaveGameData = m; Log("Reloaded master save into memory")
    else Log("reloadMemory: no master save found") end
  end)
  if not ok then Log("reloadMemory failed: " .. tostring(err)) end
  return ok
end

-- first run: copy whatever is in the game's folder into slot 1 (plus a one-time untouched backup)
local function init()
  mkdirs({ ROOT, BACKUP_DIR, slotDir(1), slotDir(2), slotDir(3) })
  if loadState() then
    Log("Loaded slot info. Active slot: " .. tostring(State.active))
    if State.active == 1 and not State.slots[1].level then
      State.slots[1].level = levelFromLive()
      saveState()
    end
    return
  end
  local files = listSav(SAVE_DIR)
  for _, name in ipairs(files) do
    copyFile(livePath(name), BACKUP_DIR .. "\\" .. name)
    copyFile(livePath(name), slotDir(1) .. "\\" .. name)
  end
  State.active = 1
  refreshLocation(1)
  State.slots[1].level = levelFromLive()
  saveState()
  Log("First run: copied " .. #files .. " save file(s) into slot 1 and into original_backup")
end

-- game hooks ----------------------------------------------------------------------------
local hooked, hookWarned = {}, {}
local function hook(id, path, pre, post)
  if hooked[id] then return end
  local ok, err
  if post then ok, err = pcall(RegisterHook, path, pre or function() end, post)
  else ok, err = pcall(RegisterHook, path, pre) end
  if ok then
    hooked[id] = true
    Log("Hooked " .. id)
  elseif not hookWarned[id] then
    hookWarned[id] = true
    Log("Couldn't hook " .. id .. " yet: " .. tostring(err))
  end
end

local function onGameSaved(name)
  Log("game saved '" .. tostring(name) .. "' (active slot " .. tostring(State.active) .. ")")
  if not State.active or not name or name == "" then return end
  local file = name .. ".sav"
  if copyFile(livePath(file), slotDir(State.active) .. "\\" .. file) then
    if name == State.userFile then
      refreshLocation(State.active)
    elseif isLevelFile(file) then
      State.slots[State.active].level = levelFromFile(file)
    end
    State.dirty = true
  end
end

local function ensureHooks()
  hook("SaveGameToSlot", "/Script/Engine.GameplayStatics:SaveGameToSlot", nil, function(self, ...)
    local ok, err = pcall(onGameSaved, firstString(...))
    if not ok then Log("onGameSaved: " .. tostring(err)) end
  end)
  hook("DeleteGameInSlot", "/Script/Engine.GameplayStatics:DeleteGameInSlot", nil, function(self, ...)
    local name = firstString(...)
    if State.active and name and name ~= "" then os.remove(slotDir(State.active) .. "\\" .. name .. ".sav") end
  end)
  hook("QuitGameMaster", GI_PATH .. "QuitGameMaster", function()
    pcall(syncAll)
    pcall(saveState)
  end)
  hook("ClearCampaignData", GI_PATH .. "ClearCampaignData", function() Log("game: ClearCampaignData") end)
  hook("ResetCurrentUserData", GI_PATH .. "ResetCurrentUserData", function() Log("game: ResetCurrentUserData") end)
  hook("NewGameHandler", MENU_PATH .. NEW_HANDLER, function()
    if not State.passing then Log("the game's own New Game handler fired") end
  end)
  hook("ContinueHandler", MENU_PATH .. CONT_HANDLER, function()
    if not State.passing then Log("the game's own Continue handler fired") end
  end)
end

-- calling the game's own handlers -----------------------------------------------------------
local function callNewGame()
  local menu = FindFirstOf(MENU_CLASS)
  if not valid(menu) then Log("callNewGame: main menu not found"); return end
  State.passing = true
  local ok, err = pcall(function() menu:NewGamePromptAnswered(true) end)
  State.passing = false
  if ok then Log("Called the game's NewGamePromptAnswered(true)")
  else Log("NewGamePromptAnswered failed: " .. tostring(err)) end
  return ok
end

local function callContinue()
  local menu = FindFirstOf(MENU_CLASS)
  if not valid(menu) then Log("callContinue: main menu not found"); return end
  State.passing = true
  local ok, err = pcall(function() menu[CONT_HANDLER](menu, menu.button_continue) end)
  State.passing = false
  if ok then Log("Called the game's Continue handler")
  else Log("Continue handler failed: " .. tostring(err)) end
  return ok
end

-- flows ---------------------------------------------------------------------------------
-- Entries 4..6 are recent multiplayer worlds. The UUID is a directory key,
-- never a path supplied by a peer. Rotating an entry preserves its old files.
local function catalog()
  local lines={tostring(os.time())}
  for i=4,6 do
    local s=State.slots[i]
    lines[#lines+1]=(s.world or "-").."\t"..(s.used or 0).."\t"..math.floor(s.seconds/60)
  end
  writeFile(ROOT.."\\room.catalog",table.concat(lines,"\n"))
end

local function chooseWorld(world,choice)
  local oldest=4
  for i=4,6 do
    local s=State.slots[i]
    if s.world==world then return i end
    if (s.used or 0)<(State.slots[oldest].used or 0) then oldest=i end
  end
  return choice==0 and oldest or choice+3
end

-- Only exchange progress. Never load another machine's serialized save.
local function checkpoint(data,wire)
  assert(data:sub(1,4)=="GVAS" and data:find("Save_User_C",1,true))
  local function str(s) return string.pack("<I4",#s+1)..s.."\0" end
  local function strings(s)
    local a={}
    if s~="-" then
      for name in s:gmatch("[^,]+") do
        assert(#name<=128 and name:match("^[%w_%.%- ]+$"))
        a[#a+1]=str(name)
      end
      assert(#a>0 and #a<=512)
    end
    return string.pack("<I4",#a)..table.concat(a)
  end
  local loc,xyz,flags,unlocks
  if wire then
    assert(#wire<=16000)
    loc,xyz,flags,unlocks=wire:match("^([%w_]+)|(%x+)|([^|]+)|([^|]+)$")
    assert(loc and #loc<=64 and #xyz==48)
    xyz=xyz:gsub("..",function(h) return string.char(tonumber(h,16)) end)
    for i=1,24,8 do assert(math.abs(string.unpack("<d",xyz,i))<1e7) end
  end
  local function field(key,kind,replacement)
    local tag=str(key)..str(kind)
    local start,at=data:find(tag,1,true)
    assert(start and not data:find(tag,at+1,true),key)
    local function skip(pos,depth)
      assert(depth<5)
      local count,nextPos=string.unpack("<I4",data,pos)
      assert(count<=4)
      for i=1,count do
        local n,p=string.unpack("<I4",data,nextPos)
        assert(n>0 and n<256)
        nextPos=skip(p+n,depth+1)
      end
      return nextPos
    end
    local size=skip(at+1,0)
    local n,b=string.unpack("<I4",data,size)
    assert(n<=65536 and b+n<=#data and (data:byte(b)==0 or data:byte(b)==8))
    local raw=data:sub(b+1,b+n)
    if replacement then
      data=data:sub(1,size-1)..string.pack("<I4",#replacement)..data:sub(b,b)..replacement..data:sub(b+n+1)
    end
    return raw
  end
  local function array(key,value)
    local raw=field(key,"ArrayProperty",value and strings(value))
    local n,pos=string.unpack("<I4",raw)
    assert(n<=512)
    local list={}
    for i=1,n do
      local s
      s,pos=string.unpack("<s4",raw,pos)
      assert(s:sub(-1)=="\0")
      list[i]=s:sub(1,-2)
    end
    local out=n==0 and "-" or table.concat(list,",")
    assert(strings(out)==raw)
    return out
  end
  local place=field("CurrentLocation","StrProperty",loc and str(loc))
  local vector=field("PlayerLocation","StructProperty",xyz)
  local done=array("CompletedFlags",flags)
  local maps=array("UnlockedLocations",unlocks)
  if wire then return data end
  place=string.unpack("<s4",place):sub(1,-2)
  assert(place:match("^[%w_]+$") and #vector==24)
  return table.concat({place,(vector:gsub(".",function(c) return ("%02x"):format(c:byte()) end)),done,maps},"|")
end

local function exportProgress(world,data,initial)
  local value=data and checkpoint(data) or "new"
  assert(writeFile(ROOT..(initial and "\\room.initial" or "\\room.export"),os.time().."\t"..world.."\t"..value))
end

local function openWorld(world,choice,progress)
  local i=chooseWorld(world,choice)
  local previous=State.active
  local old=State.slots[i]
  local dir=ROOT.."\\world-"..world
  mkdirs({dir})
  assert(writeFile(dir.."\\slot.id",world))
  -- Read and verify a complete rollback copy before replacing the live set.
  local before,after={},{}
  for _,name in ipairs(listSav(SAVE_DIR)) do
    local data=assert(readFile(livePath(name)))
    assert(#data>0)
    before[name]=data
    local dest=slotDir(previous).."\\"..name
    assert(writeFile(dest,data) and readFile(dest)==data)
  end
  assert(not fileExists(livePath("MasterSaveData.sav")) or before["MasterSaveData.sav"])
  assert(not fileExists(livePath(State.userFile..".sav")) or before[State.userFile..".sav"])
  for _,name in ipairs(listSav(dir)) do
    local data=assert(readFile(dir.."\\"..name))
    assert(#data>0)
    after[name]=data
  end
  assert(not fileExists(dir.."\\"..State.userFile..".sav") or after[State.userFile..".sav"])
  if progress and progress~="new" then
    local user=State.userFile..".sav"
    -- Use the guest's matching local save, including the last live copy
    -- recovered on restart. Keep the unmodified copy for rollback.
    assert(after[user],"Missing local multiplayer profile")
    local updated=checkpoint(after[user],progress)
    assert(checkpoint(updated)==progress,"Checkpoint verification failed")
    if updated~=after[user] then
      local backup=dir.."\\user-before-rejoin-"..os.time()..".bak"
      assert(writeFile(backup,after[user]) and readFile(backup)==after[user])
      after[user]=updated
    end
  end
  if not progress then exportProgress(world,after[State.userFile..".sav"],true) end
  local resume=next(after)~=nil
  if resume then assert(after[State.userFile..".sav"],"incomplete multiplayer save") end
  local ok,err=pcall(function()
    for name,data in pairs(before) do assert(readFile(livePath(name))==data) end
    for name in pairs(before) do assert(os.remove(livePath(name))) end
    for name,data in pairs(after) do
      assert(writeFile(livePath(name),data) and readFile(livePath(name))==data)
    end
    State.slots[i]={world=world,used=os.time(),seconds=old.world==world and old.seconds or 0}
    State.active=i
    saveState()
    assert(readFile(STATE_FILE):find("active="..i.."\n",1,true)==1)
    Ui.closeAll()
    State.playing=true
    State.graceUntil=os.time()+25
    State.openingMenu=State.hostName or true
    if resume then assert(reloadMemory(true));assert(callContinue()) else assert(callNewGame()) end
  end)
  if not ok then
    State.openingMenu=nil
    State.active,State.slots[i],State.playing=previous,old,false
    for name in pairs(after) do if not before[name] then os.remove(livePath(name)) end end
    for name,data in pairs(before) do assert(writeFile(livePath(name),data)) end
    saveState()
    reloadMemory()
    error(err)
  end
end

local function removeWorld(world,choice)
  assert(choice>=1 and choice<=3 and not State.playing)
  local i=choice+3
  local old,prior,active=State.slots[i],State.slots[7],State.active
  assert(old.world==world,"slot changed")
  local src=slotDir(i)
  assert(readFile(src.."\\slot.id")==world,"world marker missing")
  local stamp=os.time()
  local dest=ROOT.."\\removed-"..world.."-"..stamp
  assert(os.rename(src,dest))
  if active==i then
    State.slots[7]={seconds=0,world=world,used=stamp}
    State.active=7
  end
  State.slots[i]={seconds=0}
  local ok,why=pcall(saveState)
  if not ok then
    State.slots[i],State.slots[7],State.active=old,prior,active
    assert(os.rename(dest,src))
    error(why)
  end
end

local function roomPoll(onMenu)
  if onMenu then catalog() end
  if State.playing and State.active and State.active>=4 and State.active<=6 then
    local data=readFile(livePath(State.userFile..".sav"))
    if data then pcall(exportProgress,State.slots[State.active].world,data) end
  end
  local file=ROOT.."\\room.request"
  local req=readFile(file)
  if not req then return end
  local stamp,nonce,action,world,choice=req:match("^(%d+) (%d+) (%a+) ([a-f0-9]+) ([0-3])")
  if not stamp or #world~=32 or math.abs(os.time()-tonumber(stamp))>8 then return end
  if not os.remove(file) then return end
  local ok,why=pcall(function()
    if action=="delete" then
      assert(onMenu and not Ui.isOpen())
      removeWorld(world,tonumber(choice))
      catalog()
    elseif action=="open" or action=="restore" then
      assert(onMenu and not State.playing and not Ui.isOpen())
      local progress
      if action=="restore" then progress=assert(req:match("\t([^\r\n\t]+)$")) end
      openWorld(world,tonumber(choice),progress)
    elseif action=="flush" then
      assert(State.active>=4 and State.active<=6 and State.slots[State.active].world==world)
      syncAll()
      State.slots[State.active].used=os.time()
      saveState()
    else error("unknown room action") end
  end)
  if not ok then Log("Multiplayer save: "..tostring(why)) end
  writeFile(ROOT.."\\room.reply",nonce.." "..(ok and "ok" or "failed"))
end

local function startContinue(n)
  Ui.closeAll()
  local ok, err = pcall(function()
    if State.active ~= n then
      syncAll()
      clearLive()
      loadSlotIntoLive(n)
      State.active = n
      saveState()
      reloadMemory()
    end
    State.playing = true
    State.graceUntil = os.time() + 25
    callContinue()
  end)
  if not ok then Log("Continue on slot " .. n .. " failed: " .. tostring(err)) end
end

local function startNewGame(n)
  Ui.closeAll()
  local ok, err = pcall(function()
    syncAll()
    clearLive()
    clearSlot(n)
    State.active = n
    State.slots[n].seconds = 0
    State.slots[n].location = nil
    State.slots[n].level = nil
    saveState()
    State.playing = true
    State.graceUntil = os.time() + 25
    callNewGame()
  end)
  if not ok then Log("New game on slot " .. n .. " failed: " .. tostring(err)) end
end

local function slotInfo(i, mode)
  refreshLocation(i)
  local exists = slotHasSave(i)
  local info = {
    label = "slot " .. i,
    sub = (i == 1) and "main save" or " ",
    exists = exists,
    location = prettyLocation(State.slots[i].level or State.slots[i].location),
    timeText = fmtTime(State.slots[i].seconds),
    active = (State.active == i),
    enabled = (mode == "new") or exists,
  }
  if mode == "new" then
    info.hint = exists and "starting here overwrites this save" or "start a fresh game here"
  elseif not exists then
    info.hint = "nothing saved here yet"
  end
  return info
end

local openPicker
function openPicker(mode)
  local slots = {}
  for i = 1, SLOT_COUNT do
    local s = slotInfo(i, mode)
    s.onPick = function()
      Log("Picked slot " .. i .. " (" .. mode .. ", " .. (s.exists and "has a save" or "empty") .. ")")
      if mode == "continue" then
        startContinue(i)
      elseif s.exists then
        Ui.openConfirm({
          message = "Slot " .. i .. " already has a save (" .. s.location .. ", " .. s.timeText .. ").\nOverwrite it with a new game?",
          yes = "yes", no = "no",
          onYes = function() Log("Overwrite slot " .. i .. ": yes"); startNewGame(i) end,
          onNo = function() Log("Overwrite slot " .. i .. ": no") end,
        })
      else
        startNewGame(i)
      end
    end
    slots[#slots + 1] = s
  end
  local opened = Ui.openSlots({
    title = (mode == "new") and "new game" or "continue",
    subtitle = (mode == "new") and "choose a save slot to start in" or "choose a save slot to continue",
    slots = slots,
  })
  Log("Slot picker (" .. mode .. ") " .. (opened and "opened" or "FAILED to open"))
end

-- main menu hookup -----------------------------------------------------------------------
-- Arm on hover before the queued mouse callback. Keep both native buttons
-- guarded while a slot or confirmation dialog owns input.
local buttons = {}
local function guard(item, enabled)
  if item.guarded == enabled or not valid(item.w) then return end
  local ok = pcall(function() item.w:SetIsInteractionEnabled(not enabled) end)
  if ok then item.guarded = enabled end
end

local function updateGuards()
  local modal = Ui.isOpen()
  for _, item in ipairs(buttons) do
    if valid(item.w) then
      local ok, hovered = pcall(function() return item.w:IsHovered() end)
      guard(item, modal or (ok and hovered == true))
    end
  end
end

local function detachButtons()
  for _, item in ipairs(buttons) do guard(item, false) end
  buttons = {}
  Ui.setMenuButtons(buttons)
  State.hostName = nil
end

local function menuButton(widget, mode)
  local item = { w = widget, guarded = false }
  item.fn = function()
    guard(item, true)
    openPicker(mode)
    updateGuards()
  end
  return item
end

-- The menu lives in the game's menu stack (not directly in the viewport), so judge it by its visibility.
local function menuShown(menu)
  local ok, vis = pcall(function() return menu:GetVisibility() end)
  if not ok then return true end
  return vis == 0 or vis == 3 or vis == 4
end

local bindWarned = false

-- returns true while the main menu is on screen
local function ensureMenu()
  local menu = FindFirstOf(MENU_CLASS)
  if not valid(menu) or not menuShown(menu) then
    if State.hostName then detachButtons() end
    if State.onMenu ~= false then
      State.onMenu = false
      Log("Main menu is not on screen (" .. (valid(menu) and "hidden" or "not found") .. ")")
    end
    return false
  end
  if State.onMenu ~= true then
    State.onMenu = true
    Log("Main menu is on screen")
  end

  local name = menu:GetFullName()
  if State.hostName ~= name then
    if not valid(menu.button_new) or not valid(menu.button_continue) then return true end
    detachButtons()
    if Ui.bindHost(menu) then
      State.hostName = name
      Ui.closeAll()
      buttons = { menuButton(menu.button_new, "new"), menuButton(menu.button_continue, "continue") }
      Ui.setMenuButtons(buttons)
      updateGuards()
      Log("Attached to the main menu (" .. name .. ")")
    elseif not bindWarned then
      bindWarned = true
      Log("Couldn't attach to the main menu widget yet (" .. name .. ")")
    end
  end
  return true
end

-- poll: hooks, menu hookup, play time, state saving
-- Prefer one persistent game-thread callback per timer. Older UE4SS
-- needs a bounded dispatch, so check the menu again when it runs.
local function pollEvery(ms, work)
  local pending = false
  local function suspended()
    return ms==60 and (State.openingMenu or State.onMenu==false)
  end
  local function poll()
    if suspended() then pending = false; return false end
    local ok, err = pcall(work)
    pending = false
    if not ok then Log("timer " .. ms .. "ms: " .. tostring(err)) end
    return false
  end
  if type(LoopInGameThreadWithDelay) == "function" and pcall(LoopInGameThreadWithDelay, ms, poll) then return end
  LoopAsync(ms, function()
    if pending or suspended() then return false end
    pending = true
    local queued, reason = pcall(ExecuteInGameThread, poll)
    if not queued then
      pending = false
      Log("queue " .. ms .. "ms: " .. tostring(reason))
    end
    return false
  end)
end

pollEvery(1000, function()
    local ok, err = pcall(function()
      ensureHooks()
      local onMenu = ensureMenu()
      -- A slow multiplayer intro can keep the original title widget
      -- visible beyond the grace period. It isn't a return to the menu.
      if State.openingMenu and (not onMenu or (State.hostName and State.openingMenu~=true and State.hostName~=State.openingMenu)) then
        State.openingMenu=nil
      end
      if State.initialized then roomPoll(onMenu) end
      local grace = os.time() < (State.graceUntil or 0)   -- the menu fades out for a few seconds after you pick a slot
      if onMenu and not State.openingMenu and not grace and State.playing then
        State.playing = false
        Log("Back at the main menu - copying the live save into slot " .. tostring(State.active))
        syncAll()
      end
      if State.playing and State.active and (grace or not onMenu) then
        State.slots[State.active].seconds = State.slots[State.active].seconds + 1
        State.dirty = true
      end
      State.ticks = State.ticks + 1
      if State.dirty and State.ticks % 20 == 0 then saveState() end
    end)
    if not ok then Log("poll: " .. tostring(err)) end
end)

pollEvery(60, function()
  pcall(Ui.hoverTick)
  updateGuards()
end)

local function key(name, fallback) return (Key and Key[name]) or fallback end

RegisterKeyBind(key("LEFT_MOUSE_BUTTON", 0x01), function()
  if State.openingMenu or State.onMenu==false then return end
  ExecuteInGameThread(function() pcall(Ui.click) end)
end)
RegisterKeyBind(key("ESCAPE", 0x1B), function()
  if State.openingMenu or State.onMenu==false then return end
  ExecuteInGameThread(function() if Ui.isOpen() then Ui.back() end end)
end)

-- startup ---------------------------------------------------------------------------------
local okInit, errInit = pcall(init)
State.initialized=okInit
if not okInit then Log("init failed: " .. tostring(errInit)) end
Log("Loaded. Save folder: " .. SAVE_DIR)
