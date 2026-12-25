-- Copyright (C) 2026  Nordtal
--
-- On start, Nordtal Designer signs the designer in to GitHub, clones
-- the newest season repository the account can write to and loads
-- the plugin in its designer/ folder.
-- The plugin knows the resource pack; this script doesn't.
--
-- The app trusts this file like season.lua, and it follows the same
-- rules: every global it uses is kept when it loads, no string
-- methods, no tail calls.

local app, Dialog, Process, Timer = app, Dialog, Process, Timer
local byte, find, format, sub = string.byte, string.find, string.format, string.sub
local concat = table.concat
local max = math.max
local pcall, tostring = pcall, tostring
local getenv = os.getenv
local fs = app.fs
local joinPath, isDirectory, listFiles, makeAllDirectories, chooseFolder =
      fs.joinPath, fs.isDirectory, fs.listFiles, fs.makeAllDirectories, fs.chooseFolder
local clipboard = app.clipboard
local command = app.command
local windows = app.os.windows
local preferences = app.preferences

local strings = {
  en = {
    signInText = "Sign in with a GitHub account that can write to a season repository of nordtal.",
    signIn = "Sign In with GitHub",
    codeText = "Enter this code on GitHub:",
    copyCode = "Copy Code",
    openGitHub = "Open GitHub",
    waiting = "Waiting for GitHub...",
    signInFailed = "Signing in failed:",
    tryAgain = "Try Again",
    noAccess = "The GitHub account %s can't write to a season repository of nordtal. Ask for write access, or sign in with another account.",
    signOut = "Sign Out",
    cancel = "Cancel",
    quit = "Quit",
    findFailed = "The season repositories could not be listed:",
    cloneText = "Clone nordtal/%s into this folder:",
    change = "Change...",
    chooseFolder = "Folder for the season repository",
    clone = "Clone",
    cloning = "Cloning nordtal/%s...",
    updating = "Updating nordtal/%s...",
    skipUpdate = "Skip Update",
    updateTimedOut = "The update stopped after %d minutes.",
    cloneFailed = "Cloning failed:",
    notAClone = "%s exists and isn't a clone. Choose another folder.",
    commandLineTools = "Git needs the Command Line Tools. Install them in the window macOS shows, then click Clone again.",
    pluginFailed = "The plugin of the season repository failed to load:",
    java = "Downloading Java for Gradle...",
    javaFailed = "Java for Gradle could not be set up:",
    changeFolder = "Nordtal Folder...",
  },
  de = {
    signInText = "Melde dich mit einem GitHub-Konto an, das in ein Saison-Repository von nordtal schreiben darf.",
    signIn = "Mit GitHub anmelden",
    codeText = "Gib diesen Code bei GitHub ein:",
    copyCode = "Code kopieren",
    openGitHub = "GitHub öffnen",
    waiting = "Warte auf GitHub...",
    signInFailed = "Die Anmeldung ist fehlgeschlagen:",
    tryAgain = "Erneut versuchen",
    noAccess = "Das GitHub-Konto %s darf in kein Saison-Repository von nordtal schreiben. Bitte um Schreibzugriff oder melde dich mit einem anderen Konto an.",
    signOut = "Abmelden",
    cancel = "Abbrechen",
    quit = "Beenden",
    findFailed = "Die Saison-Repositorys konnten nicht gelistet werden:",
    cloneText = "nordtal/%s in diesen Ordner klonen:",
    change = "Ändern...",
    chooseFolder = "Ordner für das Saison-Repository",
    clone = "Klonen",
    cloning = "nordtal/%s wird geklont...",
    updating = "nordtal/%s wird aktualisiert...",
    skipUpdate = "Update überspringen",
    updateTimedOut = "Das Update wurde nach %d Minuten abgebrochen.",
    cloneFailed = "Das Klonen ist fehlgeschlagen:",
    notAClone = "%s gibt es schon, und es ist kein Klon. Wähle einen anderen Ordner.",
    commandLineTools = "Git braucht die Command Line Tools. Installiere sie in dem Fenster, das macOS zeigt, und klicke dann erneut auf Klonen.",
    pluginFailed = "Das Plugin des Saison-Repositorys konnte nicht geladen werden:",
    java = "Java für Gradle wird heruntergeladen...",
    javaFailed = "Java für Gradle konnte nicht eingerichtet werden:",
    changeFolder = "Nordtal-Ordner...",
  },
}

local function tr(key, ...)
  local lang = strings[preferences.general.language] or strings.en
  return (format(lang[key] or strings.en[key], ...))
end

local season, plugin, exitPlugin
local dlg

local function home()
  return (getenv("HOME") or getenv("USERPROFILE") or fs.userDocsPath)
end

local function cloneRoot()
  return plugin.preferences.cloneRoot or joinPath(home(), "Nordtal")
end

-- One status at a time, replaced by each step. Without a title bar it
-- has no close button and Esc doesn't close it, since the window has
-- nothing else to show until the Nordtal tab opens.
local function show(build, onclose)
  if dlg then
    dlg:close()
  end
  dlg = Dialog{ notitlebar=true, onclose=onclose }
  build(dlg)
  dlg:show{ wait=false }
end

local function addQuit(d)
  d:button{ text=tr("quit"), onclick=function() command.Exit() end }
end

-- A line longer than this keeps only its end, where the reason
-- usually is, so the status stays narrower than the window
local maxLine = 80

local function clip(line)
  line = tostring(line)
  if #line <= maxLine then
    return line
  end
  local i = #line - maxLine + 1
  -- Not inside a UTF-8 character
  while i <= #line and byte(line, i) >= 0x80 and byte(line, i) < 0xC0 do
    i = i + 1
  end
  return "..." .. sub(line, i)
end

-- A label for each of the last lines of what a tool printed
local function addLines(d, lines)
  for i = max(1, #lines - 4), #lines do
    d:newrow()
    d:label{ text=clip(lines[i]) }
  end
end

-- A step that runs on its own
local function status(text)
  show(function(d) d:label{ text=text } end)
end

-- A failed step: what failed, the last lines of why, Try again and Quit
local function failed(text, lines, retry)
  show(function(d)
    d:label{ text=text }
    addLines(d, lines)
    -- Off while the step runs again, which replaces this status
    d:button{ id="retry", text=tr("tryAgain"), focus=true, onclick=function()
      d:modify{ id="retry", enabled=false }
      retry()
    end }
    addQuit(d)
  end)
end

local function openUrl(url)
  local cmd = windows and { "explorer.exe", url } or { "/usr/bin/open", url }
  Process{ cmd=cmd }:start()
end

local start, signIn, findSeason, offerClone

local loadPlugin, updateClone

-- The JDK the season's Gradle runs on, then updates an existing clone
-- and loads the plugin
local function setUp(dir, repo, fresh)
  local steps = season.java(dir, function(home, err)
    if not home then
      failed(tr("javaFailed"), err or {}, function() setUp(dir, repo, fresh) end)
      return
    end
    if fresh then
      if dlg then dlg:close() end
      loadPlugin(dir, repo, { updated=true })
      return
    end
    updateClone(dir, repo)
  end)
  if steps then
    status(tr("java"))
  end
end

-- The JDK again after an update, which may have raised the clone's
-- version; hasJava makes the common case immediate
local function javaAfterUpdate(dir, repo)
  local retry = function() setUp(dir, repo, true) end
  local started, steps = pcall(season.java, dir, function(home, err)
    if home then
      if dlg then dlg:close() end
      loadPlugin(dir, repo, { updated=true })
      return
    end
    failed(tr("javaFailed"), err or {}, retry)
  end)
  if not started then
    failed(tr("javaFailed"), { tostring(steps) }, retry)
    return
  end
  if steps then
    status(tr("java"))
  end
end

-- A stalled fetch or Gradle never holds the app longer than this. A
-- pull stopped halfway is put back by the tab's next sync.
local updateMinutes = 5

updateClone = function(dir, repo)
  local steps, timer
  local settled = false
  -- The first of the update's end, the deadline and Skip Update wins
  local function settle()
    if settled then
      return false
    end
    settled = true
    timer:stop()
    return true
  end
  local function loadExisting(updateError)
    if steps then
      steps.stop()
    end
    if dlg then dlg:close() end
    loadPlugin(dir, repo, { updated=false, updateError=updateError })
  end
  show(function(d)
    d:label{ text=tr("updating", repo.name) }
    d:button{ text=tr("skipUpdate"), onclick=function()
      if settle() then
        loadExisting(nil)
      end
    end }
    addQuit(d)
  end)
  timer = Timer{ interval=updateMinutes * 60, ontick=function()
    if settle() then
      loadExisting({ tr("updateTimedOut", updateMinutes) })
    end
  end }
  timer:start()
  local started, result = pcall(season.update, dir, function(ok, lines)
    if not settle() then
      return
    end
    -- Ended by itself: nothing is left to stop
    steps = nil
    if ok then
      javaAfterUpdate(dir, repo)
      return
    end
    loadExisting(lines)
  end)
  if not started then
    if settle() then
      loadExisting({ tostring(result) })
    end
    return
  end
  steps = result
end

loadPlugin = function(dir, repo, update)
  local msg
  exitPlugin, msg = season.loadPlugin(dir, plugin, {
    repository=season.org .. "/" .. repo.name,
    clone=dir,
    gh=season.gh,
    git=season.git,
    env=season.env(),
    updated=update and update.updated,
    updateError=update and update.updateError })
  if exitPlugin then
    -- After Try again the failure is still open
    if dlg then dlg:close() end
    return
  end
  failed(tr("pluginFailed"), { msg }, function() loadPlugin(dir, repo, update) end)
end

-- problem tells why the last try failed, and lines are what git
-- printed, if anything
offerClone = function(repo, problem, lines)
  local root = cloneRoot()
  local dir = joinPath(root, repo.name)
  if season.isClone(dir) then
    if dlg then dlg:close() end
    setUp(dir, repo)
    return
  end
  show(function(d)
    d:label{ text=tr("cloneText", repo.name) }
    d:newrow()
    d:label{ id="path", text=clip(dir) }
    d:button{ text=tr("change"), onclick=function()
      local chosen = chooseFolder{ title=tr("chooseFolder"), path=root }
      if chosen then
        plugin.preferences.cloneRoot = chosen
        offerClone(repo)
      end
    end }
    if problem then
      d:newrow()
      d:label{ text=problem }
      addLines(d, lines or {})
    end
    d:button{ id="clone", text=tr("clone"), focus=true, onclick=function()
      if isDirectory(dir) and #listFiles(dir) > 0 then
        offerClone(repo, clip(tr("notAClone", dir)))
        return
      end
      makeAllDirectories(root)
      status(tr("cloning", repo.name))
      local started, why = pcall(season.clone, season.url(repo), dir, function(ok, err)
        if ok then
          setUp(dir, repo, true)
          return
        end
        local text = concat(err, "\n")
        if find(text, "xcrun", 1, true) or find(text, "developer path", 1, true) then
          offerClone(repo, tr("commandLineTools"))
          return
        end
        offerClone(repo, tr("cloneFailed"), err)
      end)
      -- A git that doesn't start leaves no status that waits for it
      if not started then
        offerClone(repo, tr("cloneFailed"), { tostring(why) })
      end
    end }
    -- After a failed try, Clone tries again
    if problem then
      addQuit(d)
    end
  end)
end

local function refuse(login)
  show(function(d)
    d:label{ text=tr("noAccess", login or "?") }
    d:button{ text=tr("tryAgain"), focus=true, onclick=function()
      status(tr("waiting"))
      findSeason()
    end }
    d:button{ text=tr("signOut"), onclick=function()
      season.signOut(function() signIn() end)
    end }
    addQuit(d)
  end)
end

findSeason = function()
  season.find(function(repo, err)
    if repo then
      offerClone(repo)
      return
    end
    if err then
      failed(tr("findFailed"), err, function() findSeason() end)
      return
    end
    season.login(refuse)
  end)
end

signIn = function()
  show(function(d)
    d:label{ text=tr("signInText") }
    d:button{ text=tr("signIn"), focus=true, onclick=function()
      local login, cancelled
      status(tr("waiting"))
      login = season.signIn(
        function(code)
          show(function(d2)
            d2:label{ text=tr("codeText") }
            d2:newrow()
            d2:label{ id="code", text=code }
            d2:button{ text=tr("copyCode"), onclick=function() clipboard.text = code end }
            d2:button{ text=tr("openGitHub"), focus=true,
                       onclick=function() openUrl(season.deviceUrl) end }
            d2:newrow()
            d2:label{ text=tr("waiting") }
            -- Cancel goes back to the first step of the sign-in
            d2:button{ text=tr("cancel") }
          end,
          -- Cancel, or anything else that closes it, ends the sign-in
          function()
            if login.isRunning then
              cancelled = true
              login:stop()
            end
          end)
        end,
        function(ok, err)
          if ok then
            status(tr("waiting"))
            findSeason()
          elseif cancelled then
            signIn()
          else
            failed(tr("signInFailed"), err, function() signIn() end)
          end
        end)
    end }
  end)
end

start = function()
  season.signedIn(function(ok)
    if ok then
      findSeason()
    else
      signIn()
    end
  end)
end

function init(p)
  plugin = p
  if not app.isUIAvailable then
    return
  end
  -- A numbered file opens alone, without the question whether to open
  -- its series as an animation
  preferences.open_file.open_sequence = 2
  season = plugin:loadTrusted(joinPath(plugin.path, "season.lua"))()
  -- A build without the bundled tools runs without the bootstrap
  if not season.available then
    return
  end
  -- The window shows only what the bootstrap and the season's plugin
  -- put into it, and keeps no backups of sprites a draft already holds
  app.kiosk = true
  preferences.general.data_recovery = false
  plugin:newCommand{
    id="NordtalFolder",
    title=tr("changeFolder"),
    group="file_app",
    onclick=function()
      local chosen = chooseFolder{ title=tr("chooseFolder"), path=cloneRoot() }
      if chosen then
        plugin.preferences.cloneRoot = chosen
      end
    end }
  start()
end

-- The app calls exit() as it quits, and also when the extension is
-- disabled; scripts learn of no other quit.
function exit(p)
  if exitPlugin then
    pcall(exitPlugin)
  end
end
