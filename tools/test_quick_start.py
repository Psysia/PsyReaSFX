"""Time automatic cold browsing and indexed search through first PCM in the packaged runtime."""
import argparse
import ctypes as C
import json
from pathlib import Path
import tempfile
import time

from test_audition_native import host_api, header, method, P, I, S, D


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("package", type=Path)
    parser.add_argument("--lua-dll", required=True, type=Path)
    args = parser.parse_args()
    for automatic in (True, False):
        run_case(args, automatic)


def run_case(args, automatic):
    package = args.package.resolve()
    rows = 50000
    with tempfile.TemporaryDirectory(prefix="prs-quick-start-") as tmp:
        resource = Path(tmp).resolve()
        (resource / "Data").mkdir()
        database = resource / "Scripts/PsyReaSFX/index_v3.tsv"
        database.parent.mkdir(parents=True)
        _, api, source, keep = host_api(package / "runtime/audition/reaper_prs_audition.dll", resource)
        wav = resource / "fixture.wav"
        wav.write_bytes(header(96000) + b"\x00\x20"*48000)
        audio_open = api("API_PRS_Audio_Open", I, S, D, D, D, C.c_bool)
        audio_close = api("API_PRS_Audio_Close", None, I)
        qopen = api("API_PRS_Quick_Open", I, S, S, C.c_bool)
        qadd = api("API_PRS_Quick_Add", C.c_bool, I, S, S)
        qfind = api("API_PRS_Quick_Find", S, I, S)
        qclose = api("API_PRS_Quick_Close", C.c_bool, I, C.c_bool)
        offsets = []
        with database.open("wb") as f:
            f.write(b"path\tname\tduration\tchannels\tdescription\tlibrary\tready\n")
            for i in range(rows):
                name = f"field {i}" if i < rows-1 else "needle"
                path = str(wav) if not automatic and i==rows-1 else f"C:/synthetic/{i}.wav"
                if automatic and i < 4:
                    name = ["000 field deleted needle", "000 field pending Needle", "unrelated sound", "001 field audition"][i]
                    if i == 3:
                        path = str(wav)
                ready = int(automatic and i != 1)
                description = "needle in description" if automatic and i == 2 else "fixture description"
                row = f"{path}\t{name}\t1\t2\t{description}\tFixture library\t{ready}"
                offsets.append((str(f.tell()).encode(), row.lower().encode()))
                f.write(row.encode()+b"\n")
        identity = 1  # same synthetic stat as lua_shared_readonly_fixture.lua
        for byte in str(database).encode():
            identity = (identity * 31 + byte) & 0x7fffffff
        sig = f"{identity}|0|{database.stat().st_size}".encode()
        if automatic:
            tab = {"schema": 1, "sequence": 1, "active": 1, "tabs": [
                {"id": 1, "number": 1, "context": {"view": "all", "search": "field", "sort_mode": "name"}}
            ]}
            (database.parent / "config.tsv").write_text(
                "setting\tworkspace_tabs_json\t" + json.dumps(tab) + "\n", encoding="utf-8")
        else:
            index = qopen(b"prs", sig, True)
            assert index
            for offset, body in offsets:
                assert qadd(index, offset, body)
            assert qclose(index, True)

        lua = C.CDLL(str(args.lua_dll.resolve()))
        def fn(name, result, *params):
            f = getattr(lua, name)
            f.argtypes, f.restype = params, result
            return f
        new = fn("luaL_newstate", P)
        open_libs = fn("luaL_openlibs", None, P)
        close = fn("lua_close", None, P)
        load = fn("luaL_loadstring", I, P, S)
        call = fn("lua_pcallk", I, P, I, I, I, P, P)
        read = fn("lua_tolstring", S, P, I, P)
        integer = fn("lua_tointegerx", C.c_longlong, P, I, P)
        number = fn("lua_tonumberx", D, P, I, P)
        boolean = fn("lua_toboolean", I, P, I)
        push_int = fn("lua_pushinteger", None, P, C.c_longlong)
        push_text = fn("lua_pushstring", P, P, S)
        push_bool = fn("lua_pushboolean", None, P, I)
        push_num = fn("lua_pushnumber", None, P, C.c_double)
        push_fn = fn("lua_pushcclosure", None, P, P, I)
        set_global = fn("lua_setglobal", None, P, S)
        state = new()
        open_libs(state)
        callbacks, errors = [], []
        def bind(name, implementation):
            callback = C.CFUNCTYPE(I, P)(implementation)
            callbacks.append(callback)
            push_fn(state, callback, 0)
            set_global(state, name.encode())
        def mkdir(l):
            folder = Path(read(l,1,None).decode()).resolve()
            if not folder.is_relative_to(resource):
                errors.append(f"Unexpected fixture directory {folder}")
                return 0
            folder.mkdir(parents=True, exist_ok=True)
            return 0
        def add_value(l, push, value):
            push(l, value)
            return 1
        bind("fixture_mkdir", mkdir)
        bind("fixture_clock", lambda l: add_value(l,push_num,time.perf_counter()))
        bind("fixture_defer", lambda l: time.sleep(0.03) or 0)
        bind("fixture_open", lambda l: add_value(l,push_int,qopen(read(l,1,None),read(l,2,None),boolean(l,3))))
        bind("fixture_find", lambda l: add_value(l,push_text,qfind(integer(l,1,None),read(l,2,None))))
        bind("fixture_close", lambda l: add_value(l,push_bool,qclose(integer(l,1,None),boolean(l,2))))
        objects=set()
        def make_source(l):
            name = read(l,1,None).decode()
            token = name.removeprefix("PRS_AUDITION_")
            obj = source(int(token)) if token.isdecimal() else None
            if not obj:
                errors.append("native source factory failed")
                return 0
            objects.add(obj)
            return add_value(l,push_int,obj)
        def first_pcm(l):
            obj = integer(l,1,None)
            if obj not in objects:
                errors.append("preview did not use the protected decoder")
                return add_value(l,push_bool,False)
            buffer=(D*64)()
            frames=method(obj,14,I,C.POINTER(D),I)(obj,buffer,len(buffer))
            return add_value(l,push_bool,frames==64 and buffer[0]==0.25)
        bind("fixture_audio_open",lambda l: add_value(l,push_int,audio_open(
            read(l,1,None),number(l,2,None),number(l,3,None),number(l,4,None),boolean(l,5))))
        bind("fixture_audio_close",lambda l: audio_close(integer(l,1,None)) or 0)
        bind("fixture_source",make_source)
        bind("fixture_pcm",first_pcm)
        # Use the same simulated REAPER API as the headless backend regression.
        setup = Path("tools/lua_webview_selftest.lua").read_text(encoding="utf-8").split("assert(loadfile(entry))()",1)[0]
        script = "local automatic=" + ("true" if automatic else "false") + "\narg={" + ",".join(json.dumps(str(p),ensure_ascii=False) for p in
                (package/"PsyReaSFX_Runtime.lua",resource)) + "}\n" + setup + """
reaper.RecursiveCreateDirectory, reaper.time_precise = fixture_mkdir, fixture_clock
reaper.PRS_Quick_Open, reaper.PRS_Quick_Find, reaper.PRS_Quick_Close = fixture_open,fixture_find,fixture_close
reaper.PRS_Audio_Open, reaper.PRS_Audio_Close = fixture_audio_open, fixture_audio_close
reaper.PCM_Source_CreateFromType = fixture_source
reaper.PCM_Source_CreateFromFile = function() error("private-copy fallback on compatible PCM") end
reaper.GetMediaSourceLength = function() return 1,false end
reaper.CF_CreatePreview = function(source) return source end
reaper.CF_Preview_SetValue = function() return true end
reaper.CF_Preview_GetValue = function(_,key) return true,key=="D_LENGTH" and 1 or 0 end
local clicked,first_pcm,query_ms,hydrated
reaper.CF_Preview_Play = function(source)
  local audible=fixture_pcm(source)
  assert(audible,"missing first PCM")
  first_pcm=first_pcm or fixture_clock()
  return true
end
local function verify_first_page(path)
  local raw = AppState.raw
  local original_session = raw.startup_session
  local first = assert(QuickCatalog.asset(path))
  local second = QuickCatalog.find("field 100")[1]
  assert(first and second and not QuickCatalog.first_page().items, "unrestored scope leaked a page")
  raw.startup_session = nil
  raw.results, raw.results_job, raw.results_dirty = {first, second}, nil, false
  raw.db_dirty, raw.libraries_dirty = false, false
  raw.view, raw.search, raw.sort_mode, raw.sort_desc = "all", "", "name", true
  raw.library_filter_id = "fixture-library"
  first._wave_keys = {path=first.path, size=first.size, [raw.mini_wave_points * 4] = "fixture-peaks"}
  raw.wave_cache["fixture-peaks"] = {waveform = {peaks = {0, 0.25, 1, 0.1234}}}
  QuickCatalog.remember_page()
  raw.startup_session = original_session
  original_session.phases = {["读取设置"] = 0}
  local restored = QuickCatalog.first_page()
  assert(restored.total == 2 and #restored.items == 2, "first page was not restored")
  assert(restored.items[1].path == path and restored.items[2].path == second.path, "changed sort order")
  assert(restored.items[1].waveform.peaks[3] == 1 and QuickCatalog.asset(path), "lost peaks or preview")
  raw.workspace_tabs_loaded, raw.workspace_tab_active = true, 57
  raw.workspace_tabs = {{id=57, context={view="all", search="", sort_mode="name",
    sort_desc=true, library_filter_id="fixture-library"}}}
  raw.search = "not yet restored"
  assert(QuickCatalog.first_page().total == 2, "failed to use persisted active tab context")
  raw.workspace_tabs_loaded, raw.search = nil, ""
  raw.library_filter_id = "another-library"
  assert(not QuickCatalog.first_page().items, "wrong library leaked the old page")
  raw.library_filter_id = "fixture-library"
  raw.search = "other"
  assert(not QuickCatalog.first_page().items, "wrong search leaked the old page")
  raw.search, raw.view = "", "favorites"
  assert(not QuickCatalog.first_page().items, "favorite view leaked an ordinary page")
  raw.view = "all"
  local journal_path = arg[2] .. "/Scripts/PsyReaSFX/index_v3.journal"
  local journal = assert(io.open(journal_path, "wb"))
  local large = assert(encode_asset_journal(0, {"path","description"}, {
    {op="upsert", values={"C:/synthetic/outside.wav", string.rep("a", 1024 * 1024)}}}))
  assert(journal:write(large)); assert(journal:close())
  assert(not QuickCatalog.first_page().items, "changed catalog journal leaked the old page")
  QuickCatalog.finish()
  QuickCatalog.begin()
  assert(QuickCatalog.page_reader and not QuickCatalog.reader, "large journal entered bounded text search")
  assert(not QuickCatalog.start_browse() and not QuickCatalog.first_page().items, "unverified rows exposed")
  raw.startup_session, raw.results = nil, {first, second}
  local clock = reaper.time_precise
  reaper.time_precise = function() return clock() + 2 end
  QuickCatalog.remember_page()
  reaper.time_precise, raw.startup_session = clock, original_session
  QuickCatalog.finish()
  QuickCatalog.begin()
  assert(not QuickCatalog.start_browse() and QuickCatalog.first_page().total == 2 and QuickCatalog.asset(path),
    "an unchanged large journal could not restore its exact first page")
  journal = assert(io.open(journal_path, "ab"))
  assert(journal:write("changed")); assert(journal:close())
  assert(not QuickCatalog.asset(path) and not QuickCatalog.first_page().items, "large journal change leaked rows")
end
local incoming, cursor = "", 1
local function request(id, name, params)
  return neural_json_encode({protocol=1, id=id, method=name, params=params,
    catalogId=CatalogWindow and CatalogWindow.active_id, catalogEpoch=CatalogWindow and CatalogWindow.epoch})
end
reaper.ReaWeb_Receive = function() local message=incoming; incoming=""; return message end
if automatic then
  dofile("src/lua/36_asset_journal.lua")
  local fields = {"path","name","duration","channels","description","library","ready"}
  local changes = {{op="delete",values={"C:/synthetic/0.wav","","","","","",""}}}
  local file = assert(io.open(arg[2].."/Scripts/PsyReaSFX/index_v3.journal", "wb"))
  assert(file:write(assert(encode_asset_journal(0, fields, changes)))); assert(file:close())
end
local start = fixture_clock()
assert(loadfile(entry))()
for i=1,150 do
  while cursor<=#messages do
    local m=neural_json_decode(messages[cursor]); cursor=cursor+1
    if m.id=="bench" then
      assert(m.ok, m.error)
      if automatic then
        assert(m.result.partial and m.result.total == nil and #m.result.items == 32, "no automatic cold page")
        assert(m.result.items[1].name == "001 field audition", "deleted, hidden or out-of-scope row leaked")
        for i=2,#m.result.items do assert(m.result.items[i-1].name <= m.result.items[i].name, "unsorted cold page") end
      else
        assert(#m.result.items==1 and m.result.items[1].name=="needle", "native text index returned the wrong row")
        assert(m.result.items[1].library == "Fixture library")
      end
      assert(m.result.items[1].channels == 2 and m.result.items[1].description == "fixture description", "ordinary columns missing")
      assert(AppState.raw.startup_session,"query waited for full startup")
      clicked=fixture_clock();query_ms=(clicked-start)*1000;hydrated=#AppState.raw.assets
      incoming=request("play", "startup.preview", {path=m.result.items[1].path})
    elseif m.id=="play" then
      assert(m.ok and m.result and first_pcm,m.error or "preview did not play")
      if automatic then
        assert(not QuickCatalog.reader.id and hydrated < 50000)
        local s, context = QuickCatalog.reader, QuickCatalog.startup_context()
        local original_browse, original_visible, original_search = s.browse, s.visible, context.search
        context.search = "name:NeEdLe -excluded"
        local headers = {"path","name","duration","channels","description","library","ready"}
        assert(QuickCatalog.start_browse(headers) and s.lookahead)
        for i = 1, 1000 do
          QuickCatalog.seek_first_match(fixture_clock() + 0.002)
          if not s.lookahead then break end
        end
        assert(not s.lookahead and not s.lookahead_file)
        local page = QuickCatalog.first_page()
        assert(page.partial and not page.total and #page.items == 1)
        assert(page.items[1].name == "needle" and QuickCatalog.asset(page.items[1].path),
          "a deleted, hidden or wrong-field match escaped the lookahead predicate")
        assert(#AppState.raw.assets < 50000, "lookahead waited for full hydration")
        context.search, s.browse, s.visible = original_search, original_browse, original_visible
        assert(QuickCatalog.asset(AppState.raw.preview_path))
        local journal=assert(io.open(arg[2].."/Scripts/PsyReaSFX/index_v3.journal", "ab"))
        journal:write("changed"); journal:close()
        assert(not QuickCatalog.asset(AppState.raw.preview_path) and not QuickCatalog.first_page().items)
      else verify_first_page(AppState.raw.preview_path) end
      return neural_json_encode({mode=automatic and "automatic cold browse" or "indexed explicit search",
        first_reply_ms=query_ms, rows_hydrated=hydrated, total_rows=50000,
        click_to_pcm_with_simulated_host_ms=(first_pcm-clicked)*1000})
    end
    if not clicked and m.event=="state" and m.data.startup then
      if automatic and m.data.startup.browseReady and (m.data.startup.browseRevision or 0)>1 then
        local percent = m.data.startup.indexPercent
        assert(m.data.startup.phase == "读取素材索引" and type(percent) == "number" and percent >= 0 and percent <= 100,
          "the active private index did not report measured progress")
        assert(math.abs(percent - m.data.loaded * 100 / 50000) < 3, "progress differs from this uniform fixture")
        incoming=request("bench", "startup.search", {query="", explicit=false})
      elseif not automatic and m.data.startup.indexed then
        incoming=request("bench", "startup.search", {query="needle", explicit=true})
      end
    end
  end
  fixture_defer(); deferred()
end
error("quick search did not reply")
"""
        try:
            if load(state,script.encode()) or call(state,0,1,0,None,None):
                raise RuntimeError(read(state,-1,None).decode())
            assert not errors, errors
            print(read(state,-1,None).decode())
        finally:
            close(state)
            for obj in objects:
                method(obj,0,None,C.c_uint)(obj,1)
            keep[1](None,None)  # end the fixture host and release its open reader


if __name__=="__main__":
    main()
