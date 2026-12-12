-- Chrome-Vertical-Tab-Sidebar-Toggle (Keyboard Only)
-- Hammerspoon script to toggle Chrome's native vertical tab sidebar
-- via keyboard shortcut only (Cmd+S).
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
-- Triggers:
--   Cmd+S in Chrome -> toggle sidebar (blocks Chrome's save-page)
--
-- Debug:
--   Cmd+Alt+D -> show service status
--   Cmd+Alt+B -> dump all Chrome AX buttons to Console
--   Cmd+Alt+R -> force restart key tap

-- ----------------------------------------------------------
-- Modules
-- ----------------------------------------------------------
local eventtap  = hs.eventtap
local keycodes  = hs.keycodes
local appWatcher = hs.application.watcher
local caffeinate = hs.caffeinate
local timer     = hs.timer
local app       = hs.application
local alert     = hs.alert

-- ----------------------------------------------------------
-- Configuration
-- ----------------------------------------------------------
local APP_NAME = "Google Chrome"
local DEBUG    = true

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

-- ----------------------------------------------------------
-- State
-- ----------------------------------------------------------
local keyTap          = nil
local graceTimer      = nil
local totalEventCount = 0
local cmdSKeyHeld = false
local pendingCmdSTimer = nil
local CMD_S_CONFIRM_DELAY = 0.110
local CMD_S_REPOST_MARKER = 0x485353
_G.inSwitchingGracePeriod = false

-- ----------------------------------------------------------
-- Forward declarations
-- ----------------------------------------------------------
local log, startKeyTap, stopKeyTap, restartKeyTap
local toggleSidebar, setGracePeriod, findSidebarButton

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
-- Keyboard: Cmd+S intercept
-- ----------------------------------------------------------
startKeyTap = function()
    if keyTap and keyTap:isEnabled() then return end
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

    if keyTap then
        keyTap:start()
        log("KeyTap started")
    end
end

stopKeyTap = function()
    cancelPendingCmdS()
    if keyTap and keyTap:isEnabled() then
        keyTap:stop()
        log("KeyTap stopped")
    end
end

restartKeyTap = function()
    log("Restarting KeyTap...")
    stopKeyTap()
    timer.doAfter(0.5, function()
        startKeyTap()
        log("KeyTap restarted")
    end)
end

-- ----------------------------------------------------------
-- App lifecycle: Chrome focus / defocus / sleep
-- ----------------------------------------------------------
startKeyTap()

appWatcher.new(function(appName, eventType, _)
    if appName ~= APP_NAME then return end

    if eventType == appWatcher.activated then
        log("Chrome activated")
        setGracePeriod(1.5)
        timer.doAfter(0.5, startKeyTap)
    elseif eventType == appWatcher.deactivated then
        log("Chrome deactivated")
        setGracePeriod(1)
        timer.doAfter(0.3, stopKeyTap)
    elseif eventType == appWatcher.launched then
        log("Chrome launched")
        setGracePeriod(2)
    elseif eventType == appWatcher.terminated then
        log("Chrome terminated")
        stopKeyTap()
    end
end):start()

caffeinate.watcher.new(function(event)
    if event == caffeinate.watcher.systemDidWake then
        log("System woke up")
        setGracePeriod(3)
        timer.doAfter(2, function()
            restartKeyTap()
            if app.frontmostApplication():name() == APP_NAME then
                log("Woke into Chrome, KeyTap restored")
            end
        end)
    elseif event == caffeinate.watcher.systemWillSleep then
        log("System sleeping")
        stopKeyTap()
    end
end):start()

-- ----------------------------------------------------------
-- Init
-- ----------------------------------------------------------
timer.doAfter(2, function()
    local frontApp = app.frontmostApplication()
    if frontApp and frontApp:name() == APP_NAME then
        log("Initialized in Chrome")
        startKeyTap()
    else
        log("Initialized (not in Chrome)")
    end
    setGracePeriod(2)
end)

-- ----------------------------------------------------------
-- Debug hotkeys
-- ----------------------------------------------------------
hs.hotkey.bind({"cmd", "alt"}, "D", function()
    local frontApp = app.frontmostApplication()
    local keyTapRunning = keyTap and keyTap:isEnabled()

    local status = string.format(
        "Chrome-Vertical-Tab-Sidebar-Toggle (Keyboard Only):\n" ..
        "App: %s\n" ..
        "KeyTap: %s\n" ..
        "Events: %d\n" ..
        "Grace: %s",
        frontApp and frontApp:name() or "None",
        keyTapRunning and "running" or "stopped",
        totalEventCount,
        _G.inSwitchingGracePeriod and "yes" or "no"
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
        if not el or depth > 15 then return end
        local role = el:attributeValue("AXRole")
        local title = el:attributeValue("AXTitle")
        local desc = el:attributeValue("AXDescription")
        local help = el:attributeValue("AXHelp")

        if role == "AXButton" then
            table.insert(results, string.format(
                "Title: [%s] | Desc: [%s] | Help: [%s]",
                tostring(title), tostring(desc), tostring(help)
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

    print("=== Chrome AX Buttons ===")
    for i, r in ipairs(results) do
        print(i .. ". " .. r)
    end
    print("=== Total: " .. #results .. " buttons ===")
    alert.show("Found " .. #results .. " buttons, check Console", 3)
end)

hs.hotkey.bind({"cmd", "alt"}, "R", function()
    alert.show("Restarting KeyTap...", 2)
    restartKeyTap()
end)

log("Chrome-Vertical-Tab-Sidebar-Toggle (Keyboard Only) loaded")
