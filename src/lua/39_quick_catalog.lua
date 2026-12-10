-- A disposable index into the committed PRS TSV, never Soundminer's database.
-- During hydration only search/preview are allowed; authoritative writes still
-- wait for the complete catalog. A verified cumulative journal shadows the
-- base snapshot, including deletions. No index is required on the first run.
QuickCatalog = {}
do
  local Q = QuickCatalog
  local function stamp(path, optional)
    if not SoundminerReadOnly then return nil end
    local s, _, code = SoundminerReadOnly.stat(path)
    if not s then return optional and code == 2 and "-" or nil end
    if s.directory then return nil end
    return table.concat({s.identity,s.mtime,s.size},"|"), s.size
  end
  local function snapshot()
    local signature = stamp(DATABASE_FILE)
    if not signature then return end
    local f = io.open(DATABASE_FILE, "rb")
    if not f then return end
    local line = f:read("*l")
    local fields = line and split_tsv(line) or {}
    local generation = 0
    if is_persistence_schema_fields(fields) then
      generation = persistence_schema_generation(fields)
      fields = split_tsv(f:read("*l") or "")
    end
    local pos = {}
    for i,k in ipairs(fields) do pos[k]=i end
    if not generation or not pos.path or not pos.name then f:close(); return end
    local start = f:seek()
    f:close()
    return {signature=signature, generation=generation, fields=pos, start=start, offset=start}
  end
  local function stop_lookahead(s)
    if s.lookahead_file then s.lookahead_file:close(); s.lookahead_file = nil end
    s.lookahead = nil
  end
  local function close(s, publish)
    if not s then return end
    stop_lookahead(s)
    if s.file then s.file:close(); s.file=nil end
    if s.id then reaper.PRS_Quick_Close(s.id,publish==true);s.id=nil end
  end
  local function body(row)
    return table.concat({row.name,row.path,row.library,row.description,row.keywords,row.category,row.subcategory,row.catid}," "):lower()
  end
  local function row(values,fields)
    local path=values[fields.path]
    if not path or path=="" or #path>32768 or path:find("[%z\1-\31]") or is_ignored_media_path(path) then return end
    local a={path=path}
    for _,k in ipairs({"name","library","description","keywords","category","subcategory","catid"}) do
      local value = values[fields[k]] or ""
      if #value > 2048 then
        local limit = 2048
        while limit > 0 and (value:byte(limit+1) & 0xc0) == 0x80 do limit=limit-1 end
        value=value:sub(1,limit)
      end
      a[k]=value
    end
    for _,k in ipairs({"duration","channels","sample_rate","size"}) do a[k]=tonumber(values[fields[k]]) or 0 end
    if a.name=="" then a.name=basename(path) end
    return a
  end
  function Q.begin()
    if state.persistence_read_only then return end
    local s=snapshot(); if not s then return end
    local js,bytes=stamp(DATABASE_JOURNAL_FILE,true)
    if not js then close(s);return end
    s.journal,s.shadow,s.updated,s.visible=js,{},{},{}
    -- A previously committed first page can still be verified by identity
    -- when the journal is too large to decode on the interactive startup path.
    if (bytes or 0)>1024*1024 then Q.page_reader=s; return end
    if js~="-" then
      local j=io.open(DATABASE_JOURNAL_FILE,"rb")
      local data=j and j:read(1024*1024+1);if j then j:close() end
      local checkpoint = state.startup_session and coroutine.isyieldable() and startup_checkpoint or nil
      local entries,_,fields=decode_asset_journal(data or "",s.generation,nil,checkpoint)
      if not entries or not fields or #entries>4096 then close(s);return end
      local keys={};for i,k in ipairs(fields) do keys[k]=i end
      if not keys.path then close(s);return end
      for _,entry in ipairs(entries) do
        local a=row(entry.values,keys)
        if not a then close(s);return end
        local key=path_key(a.path)
        if s.shadow[key] then close(s);return end
        s.shadow[key]=true
        if entry.op=="upsert" then s.updated[#s.updated+1]=a end
      end
    end
    if type(reaper.PRS_Quick_Open)=="function" then
      local id=reaper.PRS_Quick_Open(PsyReaSFXScope.id,s.signature,false)
      if id>0 then s.id=id end
    end
    Q.reader=s
  end
  local function valid(s)
    return s and s.signature==stamp(DATABASE_FILE) and s.journal==stamp(DATABASE_JOURNAL_FILE,true)
  end
  -- The exact saved page and the provisional batch use the same restored
  -- context. Only a completed page carries the authoritative total.
  local first_page_path = DATABASE_FILE .. ".first-page.json"
  local screen_limit = 160 * 1024
  local stable_views = {all=true, ucs_category=true, ucs_subcategory=true, ucs_catid=true}
  local stable_fields = {name=true, path=true, folder=true, library=true, lib=true, root=true, source=true,
    category=true, cat=true, subcategory=true, subcat=true, catid=true, desc=true, description=true,
    keywords=true, key=true, ch=true, channels=true}
  local function screen_context(context)
    if not context or not stable_views[context.view] or context.active_collection_id
      or (context.sort_mode ~= "name" and context.sort_mode ~= "duration" and context.sort_mode ~= "library") then return end
    -- Field searches may depend on a live project, favorites or usage history.
    for _, term in ipairs(compile_search_terms(context.search or "")) do
      if term.field and not stable_fields[term.field] then return end
    end
    return neural_json_encode({context.view, context.search or "", context.sort_mode, context.sort_desc == true,
      context.root_filter or "", context.library_filter_id or "", context.status_filter or "",
      context.ucs_filter_category or "", context.ucs_filter_subcategory or "", context.ucs_filter_catid or "",
      state.language or ""})
  end
  function Q.startup_context()
    local session = state.startup_session
    if not session then return end
    local tab = state.workspace_tabs_loaded and workspace_tab_by_id(state.workspace_tab_active)
    if tab then return tab.context end
    if session.phases and session.phases["读取设置"] ~= nil then return state end
  end
  local function read_saved_page(s, context, libraries)
    local f = io.open(first_page_path, "rb")
    if not f then return {} end
    local data = f:read(screen_limit + 1)
    f:close()
    if not data or #data > screen_limit then return {} end
    local ok, saved = pcall(neural_json_decode, data)
    if not ok or type(saved) ~= "table" or saved.version ~= 1 or saved.scope ~= PsyReaSFXScope.id
      or saved.context ~= context or saved.snapshot ~= s.signature or saved.journal ~= s.journal
      or type(saved.libraries) ~= "string" or saved.libraries ~= libraries
      or type(saved.items) ~= "table" or #saved.items == 0 or #saved.items > 32 or type(saved.total) ~= "number"
      or saved.total < #saved.items then return {} end
    for _, asset in ipairs(saved.items) do
      if type(asset) ~= "table" or type(asset.path) ~= "string" or asset.path == ""
        or #asset.path > 32768 or asset.path:find("[%z\1-\31]") or is_ignored_media_path(asset.path)
        or type(asset.name) ~= "string" or type(asset.duration) ~= "number" then return {} end
    end
    return {items = saved.items, total = saved.total}
  end
  local function list_item(asset, index)
    return {index=index, path=asset.path, name=asset.name, duration=asset.duration or 0,
      channels=asset.channels, sample_rate=asset.sample_rate, size=asset.size,
      library=asset.library, catid=asset.catid, marked=asset.marked,
      description=utf8_prefix(asset.description or "", 1024), keywords=utf8_prefix(asset.keywords or "", 512)}
  end

  -- A selective restored search may have its first match near EOF. Search
  -- private TSV blocks for a literal, then run the real view predicate on each
  -- candidate. The normal loader remains authoritative for escapes, derived
  -- fields, negative terms, ordering and totals.
  -- Most blocks in a selective search contain no candidate. Test a short
  -- prefix with native literal finds before allocating a lowercase block.
  local function literal_prefixes(needle)
    local prefixes = {""}
    for index = 1, math.min(3, #needle) do
      local byte = needle:sub(index, index)
      local upper = byte:upper()
      for i = #prefixes, 1, -1 do
        local prefix = prefixes[i]
        if upper ~= byte then prefixes[#prefixes + 1] = prefix .. upper end
        prefixes[i] = prefix .. byte
      end
    end
    return prefixes
  end
  local function block_contains_prefix(block, prefixes)
    for _, prefix in ipairs(prefixes) do
      if block:find(prefix, 1, true) then return true end
    end
    return false
  end
  local function look_ahead(s, headers, needle, offer)
    local file = io.open(DATABASE_FILE, "rb")
    if not file then return end
    s.lookahead_file = file
    if not file:seek("set", s.start) then return end
    local prefixes = literal_prefixes(needle)
    for block in catalog_snapshot_blocks(file) do
      local folded = block_contains_prefix(block, prefixes) and block:lower()
      local position = 1
      while folded do
        local hit = folded:find(needle, position, true)
        if not hit then break end
        local first = hit
        -- Extremely long rows can wait for the authoritative loader.
        local floor = math.max(position, hit - 65536)
        while first > floor and block:byte(first - 1) ~= 10 do first = first - 1 end
        local last = block:find("\n", hit, true)
        if (first == position or block:byte(first - 1) == 10) and last - first <= 65536 then
          local asset = database_asset_from_line(headers, block:sub(first, last - 1), true)
          if asset and offer(asset, asset_path_sort_key(asset)) then return end
          if #s.browse.assets > 0 then s.browse.found_ahead = true end
        end
        position = last + 1
        if reaper.time_precise() >= s.lookahead_deadline then coroutine.yield() end
      end
      if reaper.time_precise() >= s.lookahead_deadline then coroutine.yield() end
    end
  end
  function Q.seek_first_match(deadline)
    local s = Q.reader
    if not s or not s.lookahead then return end
    if (#s.browse.assets > 0 and not s.browse.found_ahead) or WebUI.early_search ~= nil or state.persistence_read_only then
      stop_lookahead(s)
      return
    end
    s.lookahead_deadline = deadline
    local ok = coroutine.resume(s.lookahead)
    if not ok or coroutine.status(s.lookahead) == "dead" then stop_lookahead(s) end
  end

  function Q.start_browse(headers)
    local s = Q.reader or Q.page_reader
    local context = Q.startup_context()
    local key = screen_context(context)
    if not key or not valid(s) or state.persistence_read_only then return end
    local libraries = stamp(LIBRARIES_FILE, true)
    if not libraries then return end
    local saved = read_saved_page(s, key, libraries)
    local browse = {key=key, saved=saved, revision=1, libraries=libraries}
    s.browse = browse
    if saved.items then WebUI.next_publish = 0; return end
    if s ~= Q.reader then return end
    local matches, less = results_filter_predicate(context), result_sort_comparator(context)
    local items, seen = {}, {}
    browse.assets, browse.less = items, less
    local function offer(asset, path)
      if not seen[path] and not s.shadow[path] and asset.ready then
        -- Library roots may have been renamed since the TSV was saved. Resolve
        -- bindings on a private view of the record, leaving the loader's dirty
        -- tracking and the original metadata intact.
        local candidate = setmetatable({}, {__index=asset})
        refresh_asset_library_binding(candidate)
        if matches(candidate) then
          items[#items + 1], seen[path] = candidate, true
          browse.revision = browse.revision + 1
          if #items == 1 then WebUI.next_publish = 0 end
        end
      end
      return #items >= 32
    end
    local needle
    for _, term in ipairs(compile_search_terms(context.search or "")) do
      if not term.exclude and #term.wanted >= 2 and not term.wanted:find("[%c%%]")
        and (not needle or #term.wanted > #needle) then needle = term.wanted end
    end
    if needle and headers then
      s.lookahead = coroutine.create(function() look_ahead(s, headers, needle, offer) end)
    end
    return function(asset, path)
      return browse.found_ahead or offer(asset, path)
    end
  end

  function Q.first_page()
    local s = Q.reader or Q.page_reader
    if state.persistence_read_only or not valid(s) then return {} end
    s.visible = {}
    local key = screen_context(Q.startup_context())
    if not key then return {} end
    local b = s.browse
    local libraries = stamp(LIBRARIES_FILE, true)
    if not libraries then return {} end
    local page
    if b and b.key == key then
      if b.libraries ~= libraries then return {} end
      page = b.saved
      if not page.items and b.assets and #b.assets > 0 then
        table.sort(b.assets, b.less)
        local items, bytes = {}, 0
        for index, asset in ipairs(b.assets) do
          local item = list_item(asset, index)
          bytes = bytes + #neural_json_encode(item) + 1
          if bytes > 650000 then break end
          items[#items + 1] = item
        end
        page = {items=items, partial=true}
      end
    else
      page = read_saved_page(s, key, libraries)
    end
    if not valid(s) or libraries ~= stamp(LIBRARIES_FILE, true) then return {} end
    s.visible_libraries = libraries
    for _, item in ipairs(page.items or {}) do s.visible[path_key(item.path)] = item end
    return page
  end
  local last_screen = setmetatable({}, {__mode = "v"})
  local next_screen_check, last_wave_revision, last_wave_count = 0, 0, 0
  function Q.remember_page()
    if not WEBVIEW_MODE or state.startup_session or state.persistence_read_only or results_pending()
      or state.db_dirty or state.libraries_dirty or state.database_snapshot_session or state.import_session
      or state.scan then return end
    local same_page = last_screen[1] == state.results
    if same_page and (last_wave_revision == state.wave_ready_revision or last_wave_count >= math.min(32, #state.results)) then return end
    local now = reaper.time_precise()
    if now < next_screen_check then return end
    next_screen_check = now + 1
    local context = screen_context(state)
    if not context or #state.results == 0 then return end
    local signature, journal, libraries = stamp(DATABASE_FILE), stamp(DATABASE_JOURNAL_FILE, true), stamp(LIBRARIES_FILE, true)
    if not signature or not journal or not libraries then return end
    local items, bytes, wave_count = {}, 0, 0
    for index = 1, math.min(32, #state.results) do
      local asset = state.results[index]
      local item = list_item(asset, index)
      -- Reuse peaks already requested by the normal results table. Capturing a
      -- screen must never enqueue a decode, stat source audio or open a wave file.
      local wave_keys = asset._wave_keys
      local key = wave_keys and wave_keys.path == asset.path and wave_keys.size == asset.size and wave_keys[state.mini_wave_points * 4]
      local cached = key and state.wave_cache[key]
      local peaks = cached and cached.waveform and cached.waveform.peaks
      if peaks and #peaks > 0 then
        local overview, count = {}, math.min(128, #peaks)
        for i, value in ipairs(peaks) do
          local bucket = math.floor((i - 1) * count / #peaks) + 1
          overview[bucket] = math.max(overview[bucket] or 0, math.floor(math.abs(value) * 1000 + 0.5) / 1000)
        end
        item.waveform = {peaks=overview}
      end
      bytes = bytes + #neural_json_encode(item) + 1
      if bytes + #context + 2048 > screen_limit then break end
      items[#items + 1] = item
      if item.waveform then wave_count = wave_count + 1 end
    end
    if #items == 0 then return end
    if same_page and wave_count <= last_wave_count then
      last_wave_revision = state.wave_ready_revision
      return
    end
    local data = neural_json_encode({version=1, scope=PsyReaSFXScope.id, snapshot=signature, journal=journal,
      libraries=libraries, context=context, total=#state.results, items=items})
    if #data > screen_limit then return end
    local writer = atomic_file_writer(first_page_path)
    if writer then
      writer:write(data)
      if writer:close() then
        last_screen[1], last_wave_revision, last_wave_count = state.results, state.wave_ready_revision, wave_count
      end
    end
  end
  function Q.find(query)
    local s=Q.reader
    if not valid(s) then close(s);Q.reader=nil;return {} end
    s.file=io.open(DATABASE_FILE,"rb")
    if not s.file then close(s);Q.reader=nil;return {} end
    local terms={}
    for t in query:lower():gmatch("%S+") do terms[#terms+1]=t end
    local results, shown, bytes={},{},0
    local function take(a)
      if not a or #results>=32 then return end
      local key=path_key(a.path);if shown[key] then return end
      local b=body(a);for _,t in ipairs(terms) do if not b:find(t,1,true) then return end end
      local item={name=a.name,path=a.path,duration=a.duration,channels=a.channels,
        library=a.library,description=utf8_prefix(a.description,512),keywords=utf8_prefix(a.keywords,256),catid=a.catid}
      local size = #neural_json_encode(item)
      if bytes + size > 650000 then return end
      bytes = bytes + size
      shown[key], results[#results+1] = a, item
    end
    for _,a in ipairs(s.updated) do take(a);if #results>=32 then break end end
    local function at_line(line)
      if line and #line<=1024*1024 then
        local a=row(split_tsv(line),s.fields)
        if a and not s.shadow[path_key(a.path)] then take(a) end
      end
    end
    if s.id then
      local offsets=reaper.PRS_Quick_Find(s.id,table.concat(terms," "))
      for offset in tostring(offsets):gmatch("(%d+),") do
        if #results>=32 then break end
        if s.file:seek("set",tonumber(offset)) then at_line(s.file:read("*l")) end
      end
    else
      -- New/changed snapshot: first rows are usable immediately without
      -- claiming an exhaustive search or scanning the whole file in the RPC.
      s.file:seek("set",s.start)
      local deadline=reaper.time_precise()+0.003
      for _=1,96 do
        local line=s.file:read("*l");if not line then break end;at_line(line)
        if #results>=32 or reaper.time_precise()>=deadline then break end
      end
    end
    s.file:close();s.file=nil
    if not valid(s) then close(s);Q.reader=nil;return {} end
    s.visible_libraries=nil
    s.visible=shown;return results
  end
  function Q.asset(path)
    local s=Q.reader or Q.page_reader
    if state.persistence_read_only or not valid(s) or
      (s.visible_libraries and s.visible_libraries ~= stamp(LIBRARIES_FILE, true)) then return end
    return s.visible[path_key(path)]
  end
  function Q.finish()
    close(Q.reader);Q.reader=nil
    close(Q.page_reader);Q.page_reader=nil
  end
  function Q.shutdown()
    Q.finish();close(Q.builder);Q.builder=nil
  end
  function Q.step()
    Q.remember_page()
    if type(reaper.PRS_Quick_Open)~="function" or state.persistence_read_only or state.startup_session then return end
    local now=reaper.time_precise()
    if not Q.builder then
      if now<(Q.next_check or 0) then return end
      Q.next_check=now+10
      local s=snapshot();if not s then return end
      if s.signature==Q.checked then close(s);return end
      local id=reaper.PRS_Quick_Open(PsyReaSFXScope.id,s.signature,false)
      if id>0 then reaper.PRS_Quick_Close(id,false);Q.checked=s.signature;close(s);return end
      id=reaper.PRS_Quick_Open(PsyReaSFXScope.id,s.signature,true)
      if id<=0 then close(s);return end
      s.id=id;Q.builder=s
    end
    local s=Q.builder
    -- Release the PRS TSV between slices so snapshot replacement can proceed.
    if s.signature~=stamp(DATABASE_FILE) then close(s);Q.builder=nil;return end
    s.file=io.open(DATABASE_FILE,"rb")
    if not s.file or not s.file:seek("set",s.offset) then close(s);Q.builder=nil;return end
    for _=1,128 do
      local offset=s.file:seek()
      local line,err=s.file:read("*l")
      if not line then
        local complete=not err and s.signature==stamp(DATABASE_FILE)
        s.file:close();s.file=nil
        if reaper.PRS_Quick_Close(s.id,complete) then Q.checked=s.signature end
        Q.builder=nil;return
      end
      if #line<=1024*1024 then
        local a=row(split_tsv(line),s.fields)
        if a and not reaper.PRS_Quick_Add(s.id,tostring(offset),body(a)) then
          close(s);Q.builder=nil;return
        end
      end
      if reaper.time_precise()-now>=0.002 then break end
    end
    s.offset=s.file:seek();s.file:close();s.file=nil
  end
end
