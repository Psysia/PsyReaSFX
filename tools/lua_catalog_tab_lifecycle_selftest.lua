-- Run inside the synthetic Soundminer fixture. No native UI or user data.
return function(prs, fixture, launch, finish, key, read, write, close_tab)
  local shell = prs.CatalogWindow
  local previous = shell.active_id
  local opened = prs.SoundminerCatalog.open({path = fixture .. "/empty.sqlite", waveforms = false,
    oldPrefix = "/Window lifecycle fixture", newPrefix = fixture})
  local env = launch()
  assert(finish(env).added == 0)
  local state, media = env.AppState.raw, env.SoundminerMedia
  local manifest = env.PsyReaSFXScope.rootDirectory .. "/catalog.json"
  local index = env.PsyReaSFXScope.dataDirectory .. "/index_v3.tsv"
  assert(env.save_config() and env.save_database_now())

  local released, canceled, inserts = 0, 0, 0
  local function cancellation(ok)
    assert(not ok, "stale preview or drag unexpectedly completed")
    canceled = canceled + 1
  end
  local preview = assert(media.prepare({}, cancellation))
  media.preview_session, media.active = preview, table.remove(media.queue)
  preview.reader = {close = function() released = released + 1 end}
  local drag = assert(media.prepare({}, cancellation))
  env.WebUI.file_drag = {id = "pending-drop", media_session = drag}
  env.WebUI.arrange_drag, state.external_drag, state.external_drag_started = {}, {}, true
  local native_asset = {path = fixture .. "/audio/FX/impact.wav"}
  assert(env.defer_native_media_action({native_asset}, function() inserts = inserts + 1 end, "fixture"))
  local transfer = assert(media.prepare({}, function() end, "Transfer"))
  shell.activate("prs")
  assert(released == 1 and canceled == 2 and not media.active and not media.preview_session)
  assert(not env.WebUI.file_drag and not env.WebUI.arrange_drag and not state.external_drag and not state.external_drag_started)
  assert(#media.queue == 1 and media.queue[1] == transfer, "only the independent background task survives")
  shell.activate(opened.id)
  media.process()
  assert(inserts == 0, "a deferred insert/drop cannot fire after A-B-A")

  for _, language in ipairs({"zh", "en"}) do
    state.language = language
    state.ai_key_save_session = {}
    local ok, reason = pcall(shell.close, opened.id)
    assert(not ok and shell.sessions[opened.id].env == env and shell.active_id == opened.id)
    assert(tostring(reason):find(language == "en" and "Wait for the API key" or "密钥保存", 1, true))
    state.ai_key_save_session = nil
  end

  local original_open, original_index = io.open, read(index)
  io.open = function(path, mode)
    if key(path) == key(index) and mode == "rb" then return nil, "fixture: sharing violation", 13 end
    return original_open(path, mode)
  end
  assert(not env.preflight_persistence_schemas() and state.persistence_read_only)
  assert(state.persistence_read_only_reason:find("Could not read catalog data", 1, true))
  state.persistence_read_only = false
  env.load_database()
  assert(state.persistence_read_only and state.persistence_read_only_reason:find("sharing violation", 1, true))
  io.open = original_open

  -- A mid-stream failure leaves only partial rows in memory. Release its
  -- reader immediately and keep cleanup from replacing the committed index.
  local closed = 0
  state.startup_session = {started_at = 0, thread = coroutine.create(function() error("fixture: stream failed", 0) end),
    reader = {close = function() closed = closed + 1 end}}
  env.process_startup()
  assert(closed == 1 and not state.startup_session.reader and state.startup_session.failure:find("stream failed", 1, true))
  close_tab(env)
  assert(read(index) == original_index and closed == 1)

  local bytes, previous_language = read(manifest), prs.AppState.get("language")
  write(manifest, "{broken")
  for _, language in ipairs({"zh", "en"}) do
    prs.AppState.set("language", language)
    local epoch = shell.epoch
    local ok, reason = pcall(shell.activate, opened.id)
    assert(not ok and shell.active_id == "prs" and shell.epoch == epoch and not shell.sessions[opened.id])
    assert(tostring(reason):find(language == "en" and "The catalog manifest is invalid" or "独立素材库清单无效", 1, true))
  end
  prs.AppState.set("language", previous_language)
  write(manifest, bytes)
  shell.activate(previous)
end
