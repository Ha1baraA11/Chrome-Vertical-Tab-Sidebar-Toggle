-- Chrome-Vertical-Tab-Sidebar-Toggle
-- Hammerspoon script to toggle Chrome's native vertical tab sidebar
-- via keyboard shortcut (Cmd+S) and/or mouse left-edge hover.
-- Uses macOS Accessibility API to find and press the sidebar button.
--
-- Requirements:
--   - Hammerspoon (https://www.hammerspoon.org)
--   - macOS Accessibility permission granted to Hammerspoon
--   - Chrome with vertical tab sidebar enabled
--
-- Usage:
--   Copy this file to ~/.hammerspoon/init.lua
--   (or append to your existing init.lua)
--
-- Schemes (edit SCHEME below to choose):
--   1 = Keyboard only      — Cmd+S toggles sidebar
--   2 = Mouse edge only    — hover left edge to expand, move away to collapse
--   3 = Keyboard + Mouse   — both triggers active (default)
--
-- Debug:
--   Cmd+Alt+D -> show service status
--   Cmd+Alt+B -> dump all Chrome AX buttons to Console
--   Cmd+Alt+R -> force restart all services

-- ----------------------------------------------------------
-- Scheme selector (1 / 2 / 3)
-- ----------------------------------------------------------
local SCHEME = 3

-- ----------------------------------------------------------
-- Modules
-- ----------------------------------------------------------
local eventtap   = hs.eventtap
local keycodes   = hs.keycodes
local appWatcher = hs.application.watcher
local caffeinate = hs.caffeinate
local timer      = hs.timer
local mouse      = hs.mouse
local app        = hs.application
local alert      = hs.alert

-- ----------------------------------------------------------
-- Configuration
-- ----------------------------------------------------------
local APP_NAME            = "Google Chrome"
local EDGE_THRESHOLD      = 3       -- px from left edge to trigger hover
local EXIT_THRESHOLD      = 280     -- px from left edge to trigger collapse
local WAIT_TIME           = 0.10    -- seconds to hover before triggering
local MOUSE_POLL_INTERVAL = 0.05    -- seconds between mouse position checks
local DEBUG               = true

-- Sidebar toggle button labels (lower-case), matched against AXTitle/AXDescription.
-- Chrome localizes these, so include every locale you use. Chrome may append a
-- keyboard shortcut, e.g. "Expand Tabs (⇧⌘L)"; matchesSidebarLabel accepts it.
local SIDEBAR_LABELS = {
    collapsed = {
        "expand tabs",                         -- English
        "展開分頁",                              -- Traditional Chinese
        "展开标签页",                            -- Simplified Chinese
        "タブを開く",                            -- Japanese
        "탭 펼치기",                             -- Korean
        "tabs maximieren",                     -- German
        "mostrar pestañas",                    -- Spanish
        "développer les onglets",              -- French
        "mostrar guias",                      -- Portuguese (Brazil)
        "развернуть вкладки",                  -- Russian
    },
    expanded = {
        "collapse tabs",                       -- English
        "收合分頁",                              -- Traditional Chinese
        "收起标签页",                            -- Simplified Chinese
        "タブを閉じる",                          -- Japanese
        "탭 접기",                               -- Korean
        "tabs minimieren",                     -- German
        "ocultar pestañas",                    -- Spanish
        "réduire les onglets",                 -- French
        "ocultar guias",                      -- Portuguese (Brazil)
        "свернуть вкладки",                    -- Russian
    },
}

local function matchesSidebarLabel(value, label)
    value = string.lower(tostring(value or ""))
    if value == label then return true end

    return value:sub(1, #label) == label
        and value:sub(#label + 1):match("^%s+%(") ~= nil
end

local USE_KEYBOARD = (SCHEME == 1 or SCHEME == 3)
local USE_MOUSE    = (SCHEME == 2 or SCHEME == 3)

-- ----------------------------------------------------------
-- State
-- ----------------------------------------------------------
local keyTap          = nil
local mousePoller     = nil
local edgeTimer       = nil
local isEdgeActive    = false
local isEdgeArmed     = false
local cmdSKeyHeld = false
local pendingCmdSTimer = nil
local CMD_S_CONFIRM_DELAY = 0.110
local CMD_S_REPOST_MARKER = 0x485353
local graceTimer      = nil
local totalEventCount = 0
_G.inSwitchingGracePeriod = false
_G.mouseLastHeartbeat     = timer.secondsSinceEpoch()

-- ----------------------------------------------------------
-- Forward declarations
-- ----------------------------------------------------------
local log, areServicesRunning, startServices, stopServices, restartServices
local createKeyTap, createMousePoller, resetEdgeState, toggleSidebar
local mousePollCallback, setGracePeriod, findSidebarButton

local function cancelPendingCmdS()
    if pendingCmdSTimer then
        pendingCmdSTimer:stop()
        pendingCmdSTimer = nil
    end
end

local function hasExtraModifiers(flags)
    return flags.ctrl or flags.alt or flags.shift or flags.fn
end

local function comboFlags(flags)
    local live = eventtap.checkKeyboardModifiers()
    local mods = { cmd = true }
    for _, name in ipairs({"shift", "ctrl", "alt", "fn"}) do
        if flags[name] or live[name] then mods[name] = true end
    end
    if hasExtraModifiers(mods) then return mods end
end

local function repostComboS(mods)
    local frontApp = app.frontmostApplication()
    if not frontApp or frontApp:name() ~= APP_NAME or not hasExtraModifiers(mods) then return end
    for _, down in ipairs({true, false}) do
        local e = eventtap.event.newKeyEvent({}, "s", down):setFlags(mods)
        e:setProperty(eventtap.event.properties.eventSourceUserData, CMD_S_REPOST_MARKER)
        e:post()
    end
end

local function dispatchCmdSSidebar()
    resetEdgeState()
    log("Cmd+S intercepted in Chrome, toggling sidebar")
    timer.doAfter(0, function()
        local ok, err = pcall(toggleSidebar, "toggle")
        if not ok then log("Cmd+S shortcut error: " .. tostring(err)) end
    end)
end

local function resolveCmdS(mods)
    cancelPendingCmdS()
    if mods then
        repostComboS(mods)
    else
        dispatchCmdSSidebar()
    end
end

-- ----------------------------------------------------------
-- AX: Find sidebar button in Chrome's accessibility tree
-- ----------------------------------------------------------
findSidebarButton = function(axElement, depth)
    depth = depth or 0
    if not axElement or depth > 15 then return nil, nil end

    local role = axElement:attributeValue("AXRole")
    -- Skip webpage and scrolling subtrees to avoid slow scans and page buttons.
    if role == "AXWebArea" or role == "AXScrollArea" then
        return nil, nil
    end

    if role == "AXButton" then
        local title = string.lower(tostring(axElement:attributeValue("AXTitle") or ""))
        local desc  = string.lower(tostring(axElement:attributeValue("AXDescription") or ""))
        for state, labels in pairs(SIDEBAR_LABELS) do
            for _, label in ipairs(labels) do
                if matchesSidebarLabel(title, label) or matchesSidebarLabel(desc, label) then
                    return axElement, state
                end
            end
        end
    end

    local children = axElement:attributeValue("AXChildren")
    if children then
        for _, child in ipairs(children) do
            local result, state = findSidebarButton(child, depth + 1)
            if result then return result, state end
        end
    end
    return nil, nil
end

-- ----------------------------------------------------------
-- Core: Toggle sidebar via AX API
-- ----------------------------------------------------------
toggleSidebar = function(mode)
    totalEventCount = totalEventCount + 1
    mode = mode or "toggle"

    local frontApp = app.frontmostApplication()
    if not frontApp or frontApp:name() ~= APP_NAME or _G.inSwitchingGracePeriod then
        return false
    end

    local button, state = nil, nil
    local focusedWin = frontApp:focusedWindow()
    if focusedWin then
        button, state = findSidebarButton(hs.axuielement.windowElement(focusedWin))
    end
    if not button then
        local axApp = hs.axuielement.applicationElement(frontApp)
        local windows = axApp:attributeValue("AXWindows")
        if not windows or #windows == 0 then
            log("No Chrome windows found")
            return false
        end
        for _, win in ipairs(windows) do
            button, state = findSidebarButton(win)
            if button then break end
        end
    end

    if not button then
        log("Sidebar button not found in AX tree")
        return false
    end

    if mode == "expand" and state ~= "collapsed" then
        log("Sidebar already expanded; skipping hover expand (keeps manual Cmd+S pin)")
        return false
    elseif mode == "collapse" and state ~= "expanded" then
        log("Sidebar already collapsed; skipping hover collapse")
        return false
    end

    button:performAction("AXPress")
    log("Sidebar " .. mode .. " via AX API (was " .. tostring(state) .. ")")
    return true
end

-- ----------------------------------------------------------
-- Logging
-- ----------------------------------------------------------
log = function(message)
    if DEBUG then
        print("[TabFlip] " .. message)
    end
end

-- ----------------------------------------------------------
-- Service management
-- ----------------------------------------------------------
areServicesRunning = function()
    local keyTapRunning      = not USE_KEYBOARD or (keyTap and keyTap:isEnabled())
    local mousePollerRunning = not USE_MOUSE or (mousePoller and mousePoller:running())
    return keyTapRunning, mousePollerRunning
end

startServices = function()
    if USE_KEYBOARD then
        local keyTapRunning = keyTap and keyTap:isEnabled()
        if not keyTapRunning then
            createKeyTap()
            if keyTap then
                keyTap:start()
                log("KeyTap started")
            end
        end
    end

    if USE_MOUSE then
        local mousePollerRunning = mousePoller and mousePoller:running()
        if not mousePollerRunning then
            createMousePoller()
            if mousePoller then
                mousePoller:start()
                log("MousePoller started")
            end
        end
    end
end

stopServices = function()
    cancelPendingCmdS()
    if USE_KEYBOARD and keyTap and keyTap:isEnabled() then
        keyTap:stop()
        log("KeyTap stopped")
    end
    if USE_MOUSE and mousePoller and mousePoller:running() then
        mousePoller:stop()
        log("MousePoller stopped")
    end
    resetEdgeState()
end

restartServices = function()
    log("Restarting services...")
    stopServices()
    timer.doAfter(0.5, function()
        startServices()
        log("Services restarted")
        _G.mouseLastHeartbeat = timer.secondsSinceEpoch()
    end)
end

-- ----------------------------------------------------------
-- Grace period (avoids triggers during app switching)
-- ----------------------------------------------------------
setGracePeriod = function(seconds)
    _G.inSwitchingGracePeriod = true
    if graceTimer then graceTimer:stop() end
    graceTimer = timer.doAfter(seconds, function()
        _G.inSwitchingGracePeriod = false
        log("Grace period ended")
    end)
    log("Grace period: " .. seconds .. "s")
end

-- ----------------------------------------------------------
-- Keyboard: Cmd+S intercept + watchdog
-- ----------------------------------------------------------
createKeyTap = function()
    cancelPendingCmdS()
    if keyTap then
        keyTap:stop()
        keyTap = nil
    end

    keyTap = eventtap.new({
        eventtap.event.types.keyDown,
        eventtap.event.types.keyUp,
        eventtap.event.types.flagsChanged,
    }, function(event)
        local eventType = event:getType()
        local keyCode = event:getKeyCode()
        local sKeyCode = keycodes.map["s"]

        if event:getProperty(eventtap.event.properties.eventSourceUserData) == CMD_S_REPOST_MARKER then
            return false
        end

        local flags = event:getFlags()
        if eventType == eventtap.event.types.flagsChanged then
            if pendingCmdSTimer then
                local mods = comboFlags(flags)
                if mods then resolveCmdS(mods) end
            end
            return false
        end

        if eventType == eventtap.event.types.keyUp then
            if keyCode ~= sKeyCode or not cmdSKeyHeld then return false end
            cmdSKeyHeld = false
            if pendingCmdSTimer then
                local mods = comboFlags(flags)
                if mods then resolveCmdS(mods) end
            end
            return true
        end

        totalEventCount = totalEventCount + 1
        local frontApp = app.frontmostApplication()
        if frontApp and frontApp:name() == APP_NAME and not _G.inSwitchingGracePeriod then
            local now = timer.secondsSinceEpoch()
            if USE_MOUSE and (now - _G.mouseLastHeartbeat) > 5 then
                log("[Watchdog] MousePoller dead, rebuilding...")
                restartServices()
            end
        end

        if not frontApp or frontApp:name() ~= APP_NAME or _G.inSwitchingGracePeriod then
            return false
        end

        local isAutoRepeat = event:getProperty(eventtap.event.properties.keyboardEventAutorepeat) == 1
        if keyCode == sKeyCode and isAutoRepeat and cmdSKeyHeld then return true end

        local isPlainCmd = flags.cmd and not hasExtraModifiers(flags)
        if isPlainCmd and keyCode == sKeyCode then
            if isAutoRepeat then return true end
            if pendingCmdSTimer then resolveCmdS(nil) end
            cmdSKeyHeld = true
            local mods = comboFlags(flags)
            if mods then
                repostComboS(mods)
            else
                pendingCmdSTimer = timer.doAfter(CMD_S_CONFIRM_DELAY, function()
                    pendingCmdSTimer = nil
                    local currentApp = app.frontmostApplication()
                    if not currentApp or currentApp:name() ~= APP_NAME then return end
                    resolveCmdS(comboFlags({}))
                end)
            end
            return true
        end

        return false
    end)

    return keyTap
end

-- ----------------------------------------------------------
-- Mouse: Left-edge hover trigger
-- ----------------------------------------------------------
resetEdgeState = function()
    if edgeTimer then
        edgeTimer:stop()
        edgeTimer = nil
    end
    isEdgeActive = false
    isEdgeArmed = false
end

mousePollCallback = function()
    _G.mouseLastHeartbeat = timer.secondsSinceEpoch()

    local frontApp = app.frontmostApplication()
    if not frontApp or frontApp:name() ~= APP_NAME or _G.inSwitchingGracePeriod then
        resetEdgeState()
        return
    end

    local pos = mouse.absolutePosition()
    local currentScreen = mouse.getCurrentScreen()
    if not currentScreen then return end

    local screenFrame = currentScreen:frame()
    local relativeX = pos.x - screenFrame.x
    local inVerticalZone = pos.y >= (screenFrame.y + 40)

    if relativeX <= EDGE_THRESHOLD and inVerticalZone and not isEdgeActive then
        local buttons = mouse.getButtons()
        if buttons and next(buttons) ~= nil then
            return
        end
        isEdgeActive = true
        log("Mouse entered left edge, waiting for trigger")

        edgeTimer = timer.doAfter(WAIT_TIME, function()
            edgeTimer = nil
            local currentButtons = mouse.getButtons()
            if currentButtons and next(currentButtons) ~= nil then
                resetEdgeState()
                return
            end

            local currentPos = mouse.absolutePosition()
            local currentScreenNow = mouse.getCurrentScreen()
            if not currentScreenNow then
                resetEdgeState()
                return
            end

            local currentFrame = currentScreenNow:frame()
            local currentRelativeX = currentPos.x - currentFrame.x
            local currentApp = app.frontmostApplication()

            if currentRelativeX <= EDGE_THRESHOLD
                and currentPos.y >= (currentFrame.y + 40)
                and currentApp and currentApp:name() == APP_NAME
                and toggleSidebar("expand") then
                isEdgeArmed = true
                log("Left edge dwell confirmed; exit trigger armed")
            else
                resetEdgeState()
            end
        end)
    elseif isEdgeActive and not isEdgeArmed and (relativeX > EDGE_THRESHOLD or not inVerticalZone) then
        log("Left edge candidate canceled before dwell completed")
        resetEdgeState()
    elseif isEdgeArmed and relativeX >= EXIT_THRESHOLD then
        local buttons = mouse.getButtons()
        if buttons and next(buttons) ~= nil then
            return
        end
        log("Mouse exited left edge zone ( >= " .. EXIT_THRESHOLD .. "px)")
        resetEdgeState()
        toggleSidebar("collapse")
    end
end

createMousePoller = function()
    if mousePoller then
        mousePoller:stop()
        mousePoller = nil
    end
    mousePoller = timer.doEvery(MOUSE_POLL_INTERVAL, mousePollCallback)
    return mousePoller
end

-- ----------------------------------------------------------
-- App lifecycle: Chrome focus / defocus / sleep
-- ----------------------------------------------------------
startServices()

appWatcher.new(function(appName, eventType, _)
    if appName ~= APP_NAME then return end

    if eventType == appWatcher.activated then
        log("Chrome activated")
        setGracePeriod(1.5)
        timer.doAfter(0.5, startServices)
    elseif eventType == appWatcher.deactivated then
        log("Chrome deactivated")
        setGracePeriod(1)
        timer.doAfter(0.3, stopServices)
    elseif eventType == appWatcher.launched then
        log("Chrome launched")
        setGracePeriod(2)
    elseif eventType == appWatcher.terminated then
        log("Chrome terminated")
        stopServices()
    end
end):start()

caffeinate.watcher.new(function(event)
    if event == caffeinate.watcher.systemDidWake then
        log("System woke up")
        setGracePeriod(3)
        timer.doAfter(2, function()
            restartServices()
            if app.frontmostApplication():name() == APP_NAME then
                log("Woke into Chrome, services restored")
            end
        end)
    elseif event == caffeinate.watcher.systemWillSleep then
        log("System sleeping")
        stopServices()
    end
end):start()

-- ----------------------------------------------------------
-- Init
-- ----------------------------------------------------------
timer.doAfter(2, function()
    local frontApp = app.frontmostApplication()
    if frontApp and frontApp:name() == APP_NAME then
        log("Initialized in Chrome")
        startServices()
    else
        log("Initialized (not in Chrome)")
    end
    setGracePeriod(2)
end)

-- ----------------------------------------------------------
-- Debug hotkeys
-- ----------------------------------------------------------
hs.hotkey.bind({"cmd", "alt"}, "D", function()
    local keyTapRunning, mousePollerRunning = areServicesRunning()
    local frontApp = app.frontmostApplication()

    local schemeName = ({ "Keyboard Only", "Mouse Edge Only", "Keyboard + Mouse" })[SCHEME]

    local status = string.format(
        "Chrome-Vertical-Tab-Sidebar-Toggle:\n" ..
        "Scheme: %s (%d)\n" ..
        "App: %s\n" ..
        "KeyTap: %s\n" ..
        "MousePoller: %s\n" ..
        "Events: %d\n" ..
        "Grace: %s\n" ..
        "Heartbeat: %.1fs ago",
        schemeName, SCHEME,
        frontApp and frontApp:name() or "None",
        keyTapRunning and "running" or "stopped",
        mousePollerRunning and "running" or "stopped",
        totalEventCount,
        _G.inSwitchingGracePeriod and "yes" or "no",
        timer.secondsSinceEpoch() - _G.mouseLastHeartbeat
    )

    alert.show(status, 5)
    log("Status: " .. status:gsub("\n", ", "))
end)

hs.hotkey.bind({"cmd", "alt"}, "B", function()
    local frontApp = app.frontmostApplication()
    if not frontApp or frontApp:name() ~= APP_NAME then
        alert.show("Chrome is not frontmost", 3)
        return
    end

    local axApp = hs.axuielement.applicationElement(frontApp)
    local windows = axApp:attributeValue("AXWindows")
    if not windows or #windows == 0 then
        alert.show("No windows", 3)
        return
    end

    local results = {}
    local function dumpButtons(el, depth)
        if not el or depth > 25 then return end
        local role = tostring(el:attributeValue("AXRole") or "")
        local title = el:attributeValue("AXTitle")
        local desc = el:attributeValue("AXDescription")
        local help = el:attributeValue("AXHelp")

        -- Report any element that is a button OR mentions "tab"/"sidebar"
        -- anywhere in its title/desc/help (case-insensitive).
        local hay = string.lower(
            tostring(title or "") .. "|" ..
            tostring(desc or "")  .. "|" ..
            tostring(help or "")
        )
        local mentionsTab = hay:find("tab", 1, true) or hay:find("sidebar", 1, true)

        if role == "AXButton" or mentionsTab then
            table.insert(results, string.format(
                "depth=%d Role: [%s] | Title: [%s] | Desc: [%s] | Help: [%s]",
                depth, role, tostring(title), tostring(desc), tostring(help)
            ))
        end

        local children = el:attributeValue("AXChildren")
        if children then
            for _, child in ipairs(children) do
                dumpButtons(child, depth + 1)
            end
        end
    end

    for _, win in ipairs(windows) do
        dumpButtons(win, 0)
    end

    print("=== Chrome AX Buttons / tab-related elements ===")
    for i, r in ipairs(results) do
        print(i .. ". " .. r)
    end
    print("=== Total: " .. #results .. " elements ===")
    alert.show("Found " .. #results .. " elements, check Console", 3)
end)

hs.hotkey.bind({"cmd", "alt"}, "R", function()
    alert.show("Restarting services...", 2)
    restartServices()
end)

log("Chrome-Vertical-Tab-Sidebar-Toggle loaded (scheme " .. SCHEME .. ")")
