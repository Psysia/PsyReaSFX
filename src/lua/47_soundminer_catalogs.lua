-- Catalogs share the program and WebView, with a separate Lua environment and
-- persistence root for each library. Older ImGui actions keep their own windows.
SoundminerCatalog = {}

-- Read matching source records before the sequential import reaches them.
-- PRS still applies the active view, filters and sorting to these same assets.
function SoundminerCatalog.process_search(session)
  local db = session.database
  if session.phase ~= "soundminer_import" or not db or not db.native or not db.search_rowids then return end
  local query = state.view == "all" and state.search or ""
  if type(query) ~= "string" or #query < 2 or #query > 256 then query = "" end
  if query ~= session.catalog_search then
    session.catalog_search = query
    session.catalog_search_at = 1
    session.catalog_search_ids = query ~= "" and db:search_rowids(query, 32) or nil
  end
  local ids = session.catalog_search_ids
  if not ids then return end
  local deadline, changed = HostApi.time_precise() + 0.002, false
  for _ = 1, 4 do
    local id = ids[session.catalog_search_at]
    if not id then session.catalog_search_ids = nil; break end
    session.catalog_search_at = session.catalog_search_at + 1
    if id > (session.last_read_rowid or -math.huge) then
      local row = db:get("justinmetadata", id)
      if row and SoundminerImport.prioritize_row(session, row) then changed = true end
    end
    if HostApi.time_precise() >= deadline then break end
  end
  if changed then AppState.set("results_dirty", true) end
end

local function smc_path(value, optional)
  if value == nil and optional then value = "" end
  assert(type(value) == "string" and #value <= 32768 and not value:find("[%z\1-\31]"), "Soundminer 路径无效")
  value = value:gsub("\\", "/")
  if value == "" then assert(optional, "请选择 Soundminer 数据库"); return value end
  assert(value:match("^%a:/") or value:sub(1, 1) == "/", "路径必须是绝对路径")
  for part in value:gmatch("[^/]+") do assert(part ~= "." and part ~= "..", "路径不能包含 . 或 .. 路径段") end
  if value ~= "/" and not value:match("^%a:/+$") then value = value:gsub("/+$", "") end
  if value:match("^%a:/+$") then value = value:sub(1, 3) end
  return value
end

local function smc_parameters(params)
  assert(type(params) == "table", "Soundminer 导入参数无效")
  local normalized = { path = smc_path(params.path), oldPrefix = smc_path(params.oldPrefix, true),
    newPrefix = smc_path(params.newPrefix, true), cachePath = smc_path(params.cachePath, true),
    waveforms = params.waveforms ~= false }
  assert((normalized.oldPrefix == "") == (normalized.newPrefix == ""), "路径映射需要同时填写原路径和新路径")
  return normalized
end

local function smc_identity(params)
  local parts = {}
  for _, name in ipairs({ "path", "oldPrefix", "newPrefix" }) do
    local value = params[name]
    if value:match("^%a:/") or value:sub(1, 2) == "//" then value = value:lower() end
    parts[#parts + 1] = tostring(#value) .. ":" .. value
  end
  return table.concat(parts, "|")
end

local function smc_id(identity)
  return "sm_" .. fnv1a("catalog|" .. identity) .. fnv1a("identity|" .. identity)
end

local function smc_valid_id(id)
  return type(id) == "string" and id:match("^sm_%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function smc_name(value)
  -- The byte cap also applies to wrapper/bootstrap context; stop before a
  -- complete codepoint that would cross it instead of splitting UTF-8 text.
  local finish = 0
  for position in utf8.codes(value) do
    local next_position = utf8.offset(value, 2, position) or (#value + 1)
    if next_position - 1 > 256 then break end
    finish = next_position - 1
  end
  return value:sub(1, finish)
end

local function smc_root(id)
  assert(smc_valid_id(id), "无效的独立素材库标识")
  return join_path(join_path(PsyReaSFXScope.baseDirectory, "isolated_soundminer"), id)
end

local function smc_manifest_path(id) return join_path(smc_root(id), "catalog.json") end

local function smc_read_manifest(id)
  local path = smc_manifest_path(id)
  local file, open_error, open_code = io.open(path, "rb")
  -- A crash between the two Windows renames can leave the previous manifest
  -- at .bak. The same identity validation applies to both generations.
  if not file and open_code == 2 then file, open_error, open_code = io.open(path .. ".bak", "rb") end
  if not file then
    if open_code == 2 then return nil end
    error(catalog_read_error(path, open_error), 0)
  end
  local bytes, read_error = file:read(262145)
  local closed, close_error = file:close()
  if not bytes or not closed then error(catalog_read_error(path, read_error or close_error), 0) end
  local ok, decoded
  if #bytes <= 262144 then ok, decoded = pcall(neural_json_decode, bytes) end
  if not ok or type(decoded) ~= "table" or decoded.schema ~= "PsyReaSFX-Soundminer-Catalog-v1"
    or decoded.id ~= id or type(decoded.name) ~= "string" or #decoded.name == 0 or #decoded.name > 256
    or decoded.name:find("[%z\1-\31]") then
    error(catalog_read_error(path, translate_ui_text("独立素材库清单无效")), 0)
  end
  decoded.params = smc_parameters(decoded.params)
  local identity = smc_identity(decoded.params)
  assert(decoded.identity == identity and id == smc_id(identity), "独立素材库身份不匹配")
  assert(type(decoded.consumed) == "boolean", "独立素材库导入标记无效")
  return decoded
end
SoundminerCatalog.read_manifest = smc_read_manifest

local function smc_write(path, bytes)
  local writer, reason = atomic_file_writer(path)
  assert(writer, reason)
  local ok, err = writer:write(bytes)
  if not ok then writer:abort(); error(err or "无法写入独立素材库", 0) end
  local closed, close_error = writer:close()
  assert(closed, close_error)
end

local function smc_save_manifest(manifest)
  smc_write(smc_manifest_path(manifest.id), neural_json_encode(manifest))
end

local function smc_window_key(id)
  local key = SCRIPT_FILE:gsub("\\", "/")
  if HostApi.GetOS():match("^Win") then key = key:lower() end
  return id == "prs" and key or key .. "|catalog:" .. id
end

local function smc_focus(id)
  local window = tonumber(HostApi.GetExtState("PsyReaSFX.Web", smc_window_key(id)))
  if window and type(HostApi.ReaWeb_IsOpen) == "function" and HostApi.ReaWeb_IsOpen(window) then
    if type(HostApi.ReaWeb_Show) == "function" then HostApi.ReaWeb_Show(window) end
    if type(HostApi.ReaWeb_Focus) == "function" then HostApi.ReaWeb_Focus(window) end
    return true
  end
  return false
end

local function smc_wrapper(manifest)
  local params = manifest.params
  local script = table.concat({
    "-- @description PsyReaSFX Soundminer catalog (background runtime)\n",
    "-- Generated descriptor only; the installed shared runtime stays authoritative.\n",
    "PRS_SOUNDMINER_CONTEXT = { id = ", string.format("%q", manifest.id),
    ", name = ", string.format("%q", manifest.name), ", identity = ", string.format("%q", manifest.identity),
    ", params = { path = ", string.format("%q", params.path), ", oldPrefix = ", string.format("%q", params.oldPrefix),
    ", newPrefix = ", string.format("%q", params.newPrefix), ", cachePath = ", string.format("%q", params.cachePath),
    ", waveforms = ", tostring(params.waveforms), " } }\n",
    "assert(loadfile(", string.format("%q", SCRIPT_FILE), "))()\n",
  })
  local path = join_path(smc_root(manifest.id), "Open-Catalog.lua")
  smc_write(path, script)
  return path
end

local function smc_launch(path)
  assert(type(HostApi.AddRemoveReaScript) == "function" and type(HostApi.Main_OnCommand) == "function",
    "当前宿主无法打开独立素材库")
  local action = HostApi.AddRemoveReaScript(true, 0, path, true)
  assert(action and action ~= 0, "无法注册独立素材库入口")
  HostApi.Main_OnCommand(action, 0)
end

function SoundminerCatalog.current()
  return { id = PsyReaSFXScope.id, kind = PsyReaSFXScope.kind, name = PsyReaSFXScope.name,
    sourcePath = PsyReaSFXScope.sourcePath, dataDirectory = PsyReaSFXScope.dataDirectory }
end

function SoundminerCatalog.matches(params)
  if PsyReaSFXScope.kind ~= "soundminer" then return false end
  local ok, normalized = pcall(smc_parameters, params)
  return ok and smc_identity(normalized) == PsyReaSFXScope.identity
end

function SoundminerCatalog.list()
  local items = { { id = "prs", kind = "prs", name = "PRS", sourcePath = "",
    dataDirectory = PsyReaSFXScope.baseDirectory, active = PsyReaSFXScope.id == "prs" } }
  local parent = join_path(PsyReaSFXScope.baseDirectory, "isolated_soundminer")
  for index = 0, 4095 do
    local id = HostApi.EnumerateSubdirectories(parent, index)
    if not id then break end
    if smc_valid_id(id) then
      local ok, manifest = pcall(smc_read_manifest, id)
      if ok and manifest then
        items[#items + 1] = { id = id, kind = "soundminer", name = manifest.name,
          sourcePath = manifest.params.path, path = manifest.params.path, dataDirectory = join_path(smc_root(id), "data"),
          active = PsyReaSFXScope.id == id }
      end
    end
  end
  table.sort(items, function(a, b)
    if a.id == "prs" then return b.id ~= "prs" end
    if b.id == "prs" then return false end
    if a.name == b.name then return a.id < b.id end
    return a.name < b.name
  end)
  return { current = PsyReaSFXScope.id, catalogs = items }
end

function SoundminerCatalog.activate(id)
  assert(id == "prs" or smc_valid_id(id), "无效的独立素材库标识")
  if CatalogWindow then return CatalogWindow.activate(id) end
  if smc_focus(id) then return { opened = true, reused = true, id = id } end
  if id == "prs" then smc_launch(SCRIPT_FILE)
  else
    local manifest = assert(smc_read_manifest(id), "独立素材库不存在")
    smc_launch(smc_wrapper(manifest))
  end
  return { opened = true, reused = false, id = id }
end

function SoundminerCatalog.open(params)
  local normalized = smc_parameters(params)
  local identity = smc_identity(normalized)
  local id = smc_id(identity)
  local manifest = smc_read_manifest(id)
  if manifest then
    -- Never replace a colliding namespace, even if its existing index is empty.
    assert(manifest.identity == identity, "独立素材库标识冲突；未修改已有素材库")
    if manifest.params.cachePath ~= normalized.cachePath or manifest.params.waveforms ~= normalized.waveforms then
      manifest.params.cachePath, manifest.params.waveforms = normalized.cachePath, normalized.waveforms
      smc_save_manifest(manifest)
    end
  else
    local inspected = SoundminerImport.inspect(normalized.path)
    manifest = { schema = "PsyReaSFX-Soundminer-Catalog-v1", id = id, identity = identity,
      name = smc_name(inspected.name), params = normalized, importState = "pending", consumed = false }
    assert(manifest.name ~= "" and not manifest.name:find("[%z\1-\31]"), "Soundminer 数据库名称无效")
    HostApi.RecursiveCreateDirectory(smc_root(id), 0)
    local path = smc_wrapper(manifest)
    smc_save_manifest(manifest)
    if CatalogWindow and type(HostApi.AddRemoveReaScript) == "function" then
      HostApi.AddRemoveReaScript(true, 0, path, true)
    end
  end
  local opened = CatalogWindow and CatalogWindow.activate(id, manifest) or SoundminerCatalog.activate(id)
  opened.started, opened.isolated, opened.name = true, true, manifest.name
  return opened
end

function start_catalog_window()
  local shell = { active_id = "prs", epoch = 1, sessions = {}, order = {"prs"},
    window = WebUI.window, key = WebUI.key, runtime_policy = WebUI.runtime_policy, outbox = WebUI.outbox }
  shell.sessions.prs = { id = "prs", kind = "prs", name = "PRS", env = _ENV }
  local section, layout_key = "PsyReaSFX.Web", shell.key .. "|tabs"

  function shell.tabs()
    local tabs = {}
    for _, id in ipairs(shell.order) do
      local tab = shell.sessions[id]
      tabs[#tabs + 1] = { id = id, kind = tab.kind, name = tab.name }
    end
    return tabs
  end

  local function save_layout()
    reaper.SetExtState(section, layout_key, neural_json_encode({ active = shell.active_id, tabs = shell.tabs() }), true)
  end

  local function attach(manifest)
    local env = { CatalogWindow = shell, PRS_SOUNDMINER_CONTEXT = manifest }
    -- Never fall through to the PRS environment: mutable module globals such as
    -- Jobs, AppState, SoundminerMedia and the JSON decoder must bind per catalog.
    for _, name in ipairs({ "_VERSION", "assert", "collectgarbage", "coroutine", "debug", "dofile",
      "error", "getmetatable", "gfx", "io", "ipairs", "load", "loadfile", "math", "next", "os",
      "package", "pairs", "pcall", "print", "rawequal", "rawget", "rawlen", "rawset", "reaper",
      "require", "select", "setmetatable", "string", "table", "tonumber", "tostring", "type",
      "utf8", "warn", "xpcall" }) do env[name] = _ENV[name] end
    env._G = env
    local run, reason = loadfile(SCRIPT_FILE, "t", env)
    assert(run, reason)
    run()
    return env
  end

  local function switch(id)
    local previous, next_env = shell.sessions[shell.active_id].env, shell.sessions[id].env
    if id ~= shell.active_id then
      previous.WebUI.suspend()
      next_env.WebUI.taskbar_hwnd = previous.WebUI.taskbar_hwnd
      shell.active_id, shell.epoch = id, shell.epoch + 1
    end
    next_env.WebUI.last_snapshot, next_env.WebUI.next_publish, next_env.WebUI.next_taskbar = nil, 0, nil
  end

  function shell.activate(id, manifest)
    local tab = shell.sessions[id]
    local reused = tab and tab.env ~= nil or false
    if not reused then
      if not manifest then
        local active = shell.sessions[shell.active_id].env
        manifest = active.SoundminerCatalog.read_manifest(id)
        if not manifest then error(active.translate_ui_text("独立素材库不存在"), 0) end
      end
      local env = attach(manifest)
      if not tab then
        tab = { id = id, kind = "soundminer" }
        shell.sessions[id], shell.order[#shell.order + 1] = tab, id
      end
      tab.name, tab.env = manifest.name, env
    elseif manifest then
      local env, options = tab.env, tab.env.PsyReaSFXScope.params
      if options.cachePath ~= manifest.params.cachePath or options.waveforms ~= manifest.params.waveforms then
        env.SoundminerImport.close_wave_sources()
        env.PsyReaSFXScope.params, env.SoundminerImport.wave_params = manifest.params, manifest.params
      end
    end
    local changed = shell.active_id ~= id
    switch(id)
    if changed then save_layout() end
    return { opened = true, reused = reused, id = id, catalogEpoch = shell.epoch }
  end

  function shell.close(id)
    assert(smc_valid_id(id), "无效的独立素材库标识")
    local tab = shell.sessions[id]
    if not tab then return { closed = true, id = id } end
    if tab.env then tab.env.catalog_prepare_close() end
    if shell.active_id == id then switch("prs") end
    if tab.env then tab.env.cleanup() end
    shell.sessions[id] = nil
    for index, item in ipairs(shell.order) do
      if item == id then table.remove(shell.order, index); break end
    end
    shell.sessions[shell.active_id].env.WebUI.next_publish = 0
    save_layout()
    return { closed = true, id = id, catalogEpoch = shell.epoch }
  end

  -- Restore lightweight tab descriptors. Only the active catalog loads its
  -- manifest/runtime, and other indexes are untouched until their tab is used.
  function shell.external_request()
    local id = reaper.GetExtState(section, shell.key .. "|activate")
    if not id or id == "" then return end
    reaper.DeleteExtState(section, shell.key .. "|activate", false)
    return smc_valid_id(id) and id or nil
  end

  function shell.restore()
    local encoded = reaper.GetExtState(section, layout_key)
    local ok, layout
    if type(encoded) == "string" and #encoded > 0 and #encoded <= 262144 then
      ok, layout = pcall(neural_json_decode, encoded)
    end
    if ok and type(layout) == "table" and type(layout.tabs) == "table" then
      for _, tab in ipairs(layout.tabs) do
        if type(tab) == "table" and smc_valid_id(tab.id) and not shell.sessions[tab.id]
          and type(tab.name) == "string" and #tab.name > 0 and #tab.name <= 256
          and not tab.name:find("[%z\1-\31]") then
          shell.sessions[tab.id] = { id = tab.id, kind = "soundminer", name = tab.name }
          shell.order[#shell.order + 1] = tab.id
        end
      end
    end
    local id = shell.external_request() or (ok and type(layout) == "table"
      and shell.sessions[layout.active] and layout.active)
    if id and id ~= "prs" then
      local opened, reason = pcall(shell.activate, id)
      if not opened then set_status(tostring(reason), true) end
    end
  end

  function shell.frame()
    if not reaper.ReaWeb_IsOpen(shell.window) then
      for _, tab in pairs(shell.sessions) do
        if tab.env then tab.env.AppState.apply({ open = false, clean_shutdown_requested = true }) end
      end
      return false
    end
    local requested = shell.external_request()
    if requested then
      local ok, reason = pcall(shell.activate, requested)
      if not ok then shell.sessions[shell.active_id].env.set_status(tostring(reason), true) end
    end
    shell.sessions[shell.active_id].env.webview_receive()
    local active = shell.sessions[shell.active_id].env
    active.catalog_frame()
    -- Keep saves and retired audio handles moving without running the full
    -- import/scan/waveform scheduler for every tab on each REAPER defer.
    local now = reaper.time_precise()
    if #shell.order > 1 and now >= (shell.next_background or 0) then
      shell.next_background = now + 0.04
      shell.background_index = (shell.background_index or 0) % #shell.order + 1
      local env = shell.sessions[shell.order[shell.background_index]].env
      if env and env ~= active then env.catalog_background_frame() end
    end
    return active.AppState.get("open")
  end

  function shell.shutdown()
    -- A failure closing one library should not strand another library's
    -- writers or the actual native window. Close the owner last.
    local first_error
    for index = #shell.order, 1, -1 do
      local env = shell.sessions[shell.order[index]].env
      if env then
        local ok, reason = pcall(env.cleanup)
        if not ok and not first_error then first_error = reason end
      end
    end
    if first_error then error(first_error, 0) end
  end
  return shell
end

local function smc_current_manifest()
  assert(PsyReaSFXScope.kind == "soundminer", "请选择独立 Soundminer 素材库")
  local manifest = assert(smc_read_manifest(PsyReaSFXScope.id), "独立素材库清单缺失")
  assert(manifest.identity == PsyReaSFXScope.identity, "独立素材库来源已改变")
  return manifest
end

local function smc_import_state(manifest, phase)
  if manifest.importState == phase then return end
  manifest.importState, manifest.consumed = phase, phase ~= "pending"
  smc_save_manifest(manifest)
end

function SoundminerCatalog.set_outcome(phase)
  -- Re-read so changes to the user's cache options in another window survive.
  smc_import_state(smc_current_manifest(), phase)
end

function SoundminerCatalog.resume()
  local manifest = smc_current_manifest()
  assert(not state.import_session and not state.database_snapshot_session, "请等待当前扫描或导入完成")
  local started = SoundminerImport.start(manifest.params)
  local saved, reason = pcall(smc_import_state, manifest, "pending")
  if not saved then SoundminerImport.cancel(state.import_session, true); error(reason, 0) end
  AppState.set("soundminer_catalog_checked", true)
  return started
end

function SoundminerCatalog.process_pending()
  if PsyReaSFXScope.kind ~= "soundminer" or state.soundminer_catalog_checked or state.startup_session then return end
  if state.persistence_read_only or state.import_session or state.scan then return end
  for _, job in pairs(Jobs.active) do
    if job.resource == "catalog_exclusive" then return end
  end
  local ok, reason = pcall(function()
    local manifest = smc_current_manifest()
    -- Older versions marked the job consumed before reading its first row.
    -- A committed index (including one emptied by the user) is authoritative.
    if manifest.importState == "complete" or manifest.importState == "canceled"
      or (manifest.importState == nil and manifest.consumed and HostApi.file_exists(DATABASE_FILE)) then
      AppState.set("soundminer_catalog_checked", true); return
    end
    SoundminerCatalog.resume()
  end)
  if not ok then
    AppState.set("soundminer_catalog_checked", true)
    local message = translate_ui_text("独立 Soundminer 素材库") .. " · " .. translate_ui_text(reason)
    AppState.set("soundminer_report", { error = message })
    set_status(message, true)
  end
end
