# PsyReaSFX 0.9.4 Beta 10 · Windows x64

## 中文

- 首次打开已导入的 Soundminer 库或 PRS 原有库时，即使没有可用的首屏缓存，普通浏览也会先显示后台已经读到、符合当前筛选的最多 32 条素材。点击即可请求试听，列表上方会显示已出现的条数。
- 再次打开同一视图时，PRS 优先恢复上次的首屏顺序和已缓存的小波形。冷启动时先对当前批次排序，完成整库读取后再显示完整排序和总数。收藏、工程用量等依赖其他数据的视图，会等各自的数据就绪。
- 启动列表使用当前库的 PRS 私有索引。已删除、已被更新覆盖和未就绪的旧记录会被过滤。切换库后，显示和试听都跟随当前标签。

从 Beta 8 或 Beta 9 更新时，在 ReaPack 启用预发布，更新 **PsyReaSFX.lua**，关闭所有 PRS 窗口后重新运行动作。更早的版本请完整重启 REAPER 以载入随包组件。离线安装请先退出 REAPER，解压 ZIP，运行 **Install-PsyReaSFX.cmd**。

## English

- When opening an imported Soundminer catalog or the original PRS library, ordinary browsing can show up to 32 matching records as they are read, even when a saved first page is unavailable. Click a row to audition it. The counter shows how many rows are available so far.
- Reopening the same view restores its previous first page and cached waveform thumbnails when available. On a cold start, the initial batch follows the current sort. The full order and total appear once the catalog finishes loading. Views such as favorites and project usage wait for the data they depend on.
- The startup list reads the active catalog’s private PRS index. Deleted, superseded and unready snapshot records are excluded. Browsing and audition follow the active catalog tab.

From Beta 8 or Beta 9, enable pre-releases in ReaPack, update **PsyReaSFX.lua**, close all PRS windows and run the action again. From an earlier version, restart REAPER to load the bundled components. For offline installation, quit REAPER, extract the ZIP and run **Install-PsyReaSFX.cmd**.
