# PsyReaSFX 0.9.4 Beta 9 · Windows x64

## 中文

- 打开或导入 Soundminer 库时，PRS 会在当前窗口增加一个素材库标签。再次选择同一库会切回原标签。关闭标签会保留库，之后可以从右上角的素材库选择器重新打开。之前导入的库可以直接使用。
- PRS 原有库和每个 Soundminer 库各自保存素材、收藏、设置和波形。切换时会停止上一库的试听，搜索、拖放和插入都跟随当前库。重新打开 PRS 时会恢复上次的库标签和当前库。
- 启动时直接显示平时使用的结果表格。库、索引、筛选和排序仍匹配时，先恢复上次的前 32 条及已缓存的小波形。首次打开、库已变更或使用动态视图时，列表会等当前结果就绪。已有概览会在后台细化期间继续显示，第一次需要从音频提取峰值时仍可看到进度。

从 Beta 8 升级时，在 ReaPack 启用预发布，更新 **PsyReaSFX.lua**，关闭所有已打开的 PRS 窗口后重新运行动作。更早版本请完整重启 REAPER 以加载随包组件。离线安装请退出 REAPER，解压 ZIP 并运行 **Install-PsyReaSFX.cmd**。

## English

- Opening or importing a Soundminer catalog adds a tab to the current PRS window. Opening the same catalog again selects its existing tab. Close a tab and reopen its catalog from the selector at the top right whenever you need it. Previously imported catalogs work immediately.
- The original PRS library and each Soundminer catalog keep their own records, favorites, settings and waveforms. Switching stops the previous audition. Search, drag and insert operate on the active catalog. Reopening PRS restores the previous catalog tabs and active catalog.
- Startup uses the regular results table. When the catalog, index, filters and sort still match, PRS restores up to 32 rows from the previous first page, including available thumbnails. First opens, changed catalogs and dynamic views wait for current results. An existing overview stays visible during background refinement. Progress is still available when the first waveform has to be extracted from audio.

When upgrading from Beta 8, enable pre-releases in ReaPack, update **PsyReaSFX.lua**, close all open PRS windows and run the action again. From an earlier version, fully restart REAPER to load the bundled components. For offline installation, quit REAPER, extract the ZIP and run **Install-PsyReaSFX.cmd**.
