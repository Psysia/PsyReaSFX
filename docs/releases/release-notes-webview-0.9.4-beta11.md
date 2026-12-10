# PsyReaSFX 0.9.4 Beta 11 · Windows x64

## 中文

- PRS 自建库和导入的 Soundminer 库使用同一套读取、搜索和排序逻辑，每个库各自保存 PRS 私有索引。恢复上次搜索时，可通过分块读取提前找到排在索引后面的匹配素材，按当前标签页和筛选条件核实后显示。首条结果出现即可试听，完整数量和排序随后更新。
- 已按当前顺序排列的结果会跳过重复排序。REAPER 播放、录音或 PRS 试听时，会缩短索引任务的时间片。旧格式索引迁移也会定期让出界面线程。
- 打开 PRS 或切换到尚在加载的素材库时，结果列表中央会显示一个小型进度面板。读取私有索引时会显示读取百分比和已读素材数。连接宿主、校验日志和整理结果时，进度条会显示当前阶段。
- 第一批素材出现时面板自动收起，可以立即点击试听。如果当前视图确实为空，则显示对应的空库或无匹配提示。面板沿用 PRS 的界面语言，并支持系统的减少动画设置。
- 修复了升级旧格式配置时，已保存的标签页筛选可能在列表加载结束前被重置的问题。

从 Beta 8 至 Beta 10 更新时，在 ReaPack 启用预发布，更新 **PsyReaSFX.lua**，关闭所有 PRS 窗口后重新运行动作。更早的版本请重启 REAPER 以加载随包组件。离线安装请退出 REAPER，解压 ZIP，运行 **Install-PsyReaSFX.cmd**。

## English

- PRS libraries and imported Soundminer catalogs now share one reader, search implementation and sort order. Each library keeps its own private PRS index. Block reads can find matches near the end of the index early and verify them against the restored tab and filters. The first result is available to audition while the full count and order are prepared.
- Results that already follow the selected order skip sorting. Index work uses shorter time slices during REAPER playback, recording and PRS audition. Legacy index migration also yields to the interface.
- A compact progress panel appears in the results list when PRS opens or switches to a catalog that is still loading. It shows the percentage of the private index read and the number of assets loaded. While connecting to the host, validating saved changes or preparing results, it shows the current stage.
- The panel clears as soon as the first rows are available to audition. An empty catalog or a search with no matches shows its usual message. The panel follows the PRS interface language and respects the system’s reduced-motion setting.
- Fixed saved tab filters being reset before the first results appeared when upgrading older settings.

From Beta 8 through Beta 10, enable pre-releases in ReaPack, update **PsyReaSFX.lua**, close all PRS windows and run the action again. From an earlier version, restart REAPER to load the bundled components. For offline installation, quit REAPER, extract the ZIP and run **Install-PsyReaSFX.cmd**.
