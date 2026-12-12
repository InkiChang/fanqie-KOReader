# 进度同步第二轮审核修复报告

基线：`main` / `24688d0`。本轮保留未提交 diff，未执行 commit、push、PR、
发布或真实账号云端操作。

## S1

状态：已修复。

`fanqie/progress_sync.lua:276-297` 在同一 attempt 的写入被确认后，只把
baseline 仍等于本次 in-flight intent 的后续 pending 条件推进到确认结果。
新手机快照或不同授权版本不会被静默 rebase。

回归：`same-attempt pending advances only across its own confirmed write`
（`tests/spec/progress_sync_spec.lua:132`）。测试真实执行两次
`job.work()` / `job.done()`，模拟云端从 50% 演进到 80%，仅发生两次 POST，
attempt 不会误暂停。

## S2

状态：已修复。

`fanqie/progress_sync.lua:302-309` 只结束已处理的 in-flight intent；之后排队
的位置保留，并按正常 baseline/位置检查继续调度。

回归：`behind consumes only the in-flight intent and drains a newer position`
（`tests/spec/progress_sync_spec.lua:164`）。云端 80%、在途 50%、后续 pending
90% 时，真实 `work()` 返回 `behind`，`done()` 后第二个 job 真实写入 90%。

## S3

状态：已修复。

`fanqie/progress_sync.lua:386-452` 为每次文档显示建立独立 binding token，
令牌附着到具体 ReaderUI document；`binding_for_plugin` 不再按同路径猜最新
binding。`fanqie/progress_sync.lua:455-488` 关闭旧 binding 时只删除自身，
不会删除同路径的新 binding。`main.lua:2802-2867` 在新 ReaderUI 实例创建后
通过 UI tick 和 `after_open_callback` 附加令牌，并拒绝把 fresh binding 附到
旧实例。`main.lua:3394-3435` 只由持有当前文档令牌的 close 清理共享显示状态。

回归：

- `same-path bindings stay attached to their exact document instance`
  （`tests/spec/progress_sync_spec.lua:663`）
- `late close of an old ReaderUI cannot consume a same-path fresh binding`
  （`tests/spec/main_progress_spec.lua:195`）
- `showReaderUI attaches the binding to the ReaderUI document instance`
  （`tests/spec/main_progress_spec.lua:245`）
- `delayed same-path ReaderUI creation never attaches to the old instance`
  （`tests/spec/main_progress_spec.lua:295`）

上述 main 用例使用两个无本地 `_progress_sync` 的 ReaderUI 插件实例，并执行
实际 `showReaderUI` / `onCloseDocument` 函数体。

## S4

状态：已修复。

`fanqie/progress_sync.lua:581-630` 提供跨插件实例共享的导航 generation 和
lookup registry。`main.lua:2064`、`2330`、`2494`、`3940` 在入口最前作废旧
查询；章节下载、目录刷新和 `openBook` 异步回调均检查共享 generation。
`main.lua:2558-2574` 区分显式新导航与旧实例 cleanup；
`main.lua:3446-3493` 的旧 ReaderUI close/widget cleanup 不会取消新实例查询。

回归：

- `an active-session fast path supersedes an older cross-instance lookup`
  （`tests/spec/main_progress_spec.lua:454`）
- `old ReaderUI cleanup cannot cancel a newer instance's lookup`
  （`tests/spec/main_progress_spec.lua:486`）
- `disabled-upload and preverified fast paths supersede older lookups`
  （`tests/spec/main_progress_spec.lua:515`）
- `showing a cached catalog supersedes an older chapter lookup`
  （`tests/spec/main_progress_spec.lua:562`）
- `interleaved openBook callbacks cannot reopen the stale selection`
  （`tests/spec/main_progress_spec.lua:605`）

这些用例运行实际 `openChapter`、`showChapterListing`、`openBook` 和
`onClose` / `onCloseWidget` 入口，并覆盖 FileManager 与 ReaderUI 两个实例。

## S5

状态：已修复。

`fanqie/bookshelf.lua:304-315` 在整个 `get_shelf` 入口建立累计 deadline。
`fanqie/client.lua:1063-1199` 为 shelf、web、可选 App 补查和 multidetail
统一使用绝对 deadline；为 multidetail 预留 15 秒、为结果转换/发布预留
5 秒，并把剩余 timeout 传给每个请求。`fanqie/client.lua:1216-1286`
在预算不足时跳过后续可选 App 批次，已取得的 web records 仍返回。

回归：`whole shelf refresh reserves detail and publication time under the
watchdog`（`tests/spec/app_progress_spec.lua:152`）。确定性 fake clock 覆盖
350 本书架：shelf 10 秒、web 10 秒、App 批次每批 10 秒、multidetail 15 秒；
最终总时长 55 秒，返回并发布已有 web 进度。

## 验证

运行时：`lupa.lua51` 3.9.6（Lua 5.1 embedded）。本机未找到原生
`luajit` / `lua` / `lua5.1`。

```text
python3 -I tests/run_tests.py progress_spec progress_sync_spec settings_spec app_progress_spec async_spec main_progress_spec
=> 65 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py harness_spec cookie_spec logging_spec main_progress_spec progress_sync_spec settings_spec app_progress_spec progress_spec async_spec
=> 98 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py --strict progress_sync_spec settings_spec app_progress_spec async_spec
=> 40 passed, 0 failed, 0 errored, 0 skipped
```

`git diff --check`：通过。

当前工作区未提交文件：

```text
M docs/TESTING.md
M src/fanqie.koplugin/fanqie/app_progress.lua
M src/fanqie.koplugin/fanqie/async.lua
M src/fanqie.koplugin/fanqie/bookshelf.lua
M src/fanqie.koplugin/fanqie/client.lua
M src/fanqie.koplugin/fanqie/progress_sync.lua
M src/fanqie.koplugin/fanqie/reader_navigation.lua
M src/fanqie.koplugin/fanqie/settings.lua
M src/fanqie.koplugin/fanqie/state.lua
M src/fanqie.koplugin/main.lua
M tests/spec/app_progress_spec.lua
M tests/spec/progress_spec.lua
M tests/spec/progress_sync_spec.lua
?? src/fanqie.koplugin/fanqie/settings_state.lua
?? tests/spec/main_progress_spec.lua
?? tests/spec/settings_spec.lua
```

## 仍需真机验收

- 在真实 KOReader 中快速重开同一章节，确认旧 ReaderUI 的 deferred close
  不会覆盖新 document binding，且旧 binding 在 close 后释放。
- 在 FileManager 发起目录/开书查询后立刻由 ReaderUI 跳章，确认旧回调不会
  抢回导航。
- 使用真实网络验证书架刷新在大书架下保持 60 秒 watchdog 内，并发布已有
  web 进度。
- 自动测试未连接真实账号或云端；本轮没有真实设备/账号网络证据。

Lua 5.1 无法解析 `content.lua` 中的 LuaJIT 语法（当前错误为
`content.lua:462: '=' expected near 'continue'`），因此没有把完整非 strict
discovery 宣称为全绿；main/UI 生命周期由可控 KOReader 替身覆盖。
