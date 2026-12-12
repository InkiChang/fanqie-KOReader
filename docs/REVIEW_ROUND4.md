# 进度同步第三轮审核修复报告

基线：`main` / `24688d0`。本轮只处理 T1、T2 两个异步生命周期阻塞，
保留全部既有未提交 diff，未执行 commit、push、PR、发布或真实账号云端操作。

## T1

状态：已修复。

`main.lua:154-213` 增加 reader-navigation task 与共享 download task token。
`main.lua:2391-2412` 在确认章节存在且当前没有下载后才推进导航 generation；
被拒绝的重复点章不会作废仍在执行的旧下载。`main.lua:2502-2570` 的下载
回调只有持有当前 task token 时才能释放 `is_downloading`、关闭 busy 和打开
章节。真正的 supersede 或旧实例关闭会清理自己的 token，不覆盖新任务。

`onFanQiePrevChapter()`、`onEndOfBook()` 和预下载路径也使用同一归属检查：
`onStartOfBook()` 继续通过受保护的 `navigateToChapter()` 入口，不另行维护
一套可被旧回调清除的 busy/跳章状态。

- 旧 `onEndOfBook` 回调不会清除新导航的下载锁或 busy。
- 旧上一章回调不会清掉新任务的 `start_of_chapter_triggered`。
- 预下载旧回调不会误清新用户下载的共享锁。

回归：

- `repeated chapter click preserves the running download and releases its lock`
  （`tests/spec/main_progress_spec.lua:782`）
- `a stale chapter completion cannot clear a newer instance's download`
  （`tests/spec/main_progress_spec.lua:838`）
- `stale end-of-book completion cannot clear a newer navigation task`
  （`tests/spec/main_progress_spec.lua:898`）

用例执行实际 `navigateToChapter` / `onClose` / `onEndOfBook` 函数体，并
模拟旧 job 在物理 supersede 后才返回的场景。

## T2

状态：已修复。

`fanqie/async.lua:49-90` 新增 `Async.cancel_owned(owner, except, force)`：
普通实例清理只处理 owner 匹配的句柄，并继续保留授权上传；全局 shutdown
使用 `cancel_all(nil, true)`。`fanqie/async.lua:240-274` 为句柄记录 owner、
kind 和可幂等执行的 `on_cancel`。

`main.lua:2616-2652` 的 lookup 句柄带 owner，并在取消时同步清理 request、
handle 和共享 lookup registry。`main.lua:3606-3619` 的普通 `onClose` 改用
owner-scoped cancel；`main.lua:3621-3637` 的 `onExit` 仍调用全局
`begin_shutdown()`，强制取消上传在内的所有任务。

回归：

- `owned cleanup cancels only that instance's non-upload work`
  （`tests/spec/async_spec.lua:89`）
- `old ReaderUI close leaves a newer instance lookup running through real Async`
  （`tests/spec/main_progress_spec.lua:959`）

main 用例使用真实 `Async.run`、真实 `active_handles` 清册和真实
`cancel`/`on_cancel` 路径；只以可控 `ffi/util`、`UIManager` 和 client
驱动子进程完成状态。用例覆盖两个插件实例、旧 ReaderUI late close、
新 lookup 最终导航，以及已授权 progress upload 在普通 close 中保留。

## 验证

运行时：`lupa.lua51` 3.9.6（embedded Lua 5.1）。

```text
python3 -I tests/run_tests.py progress_spec progress_sync_spec settings_spec app_progress_spec async_spec main_progress_spec
=> 70 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py harness_spec cookie_spec logging_spec main_progress_spec progress_sync_spec settings_spec app_progress_spec progress_spec async_spec
=> 103 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py --strict progress_sync_spec settings_spec app_progress_spec async_spec
=> 41 passed, 0 failed, 0 errored, 0 skipped
```

`git diff --check`：通过。

Lua 5.1 仍无法解析 `content.lua` 的 LuaJIT 语法
（`content.lua:462: '=' expected near 'continue'`），因此没有宣称完整
discovery 全绿；main/UI 生命周期由可控 KOReader 替身覆盖。没有 bit/UI
运行时，也没有使用真实网络或账号。

## 仍需真机验收

- KOReader 真机上快速连续点章，确认拒绝提示出现后旧 job 完成可正常打开，
  busy 消失且下一次点章能开始。
- ReaderUI/FileManager 交接时执行旧实例 late close，确认新实例的
  App lookup、目录查询和章节下载继续完成。
- 应用退出、重启和关机时确认上传及查询子进程全部终止，且退出不等待网络。
