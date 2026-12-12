# 进度同步第六轮审核 V1 修复报告

基线：`main` / `24688d0`。本轮只协调已受理的新开书选择与仍在执行的章节下载锁，
保留前五轮的全部未提交修改。未执行 commit、push、PR 或发布，也没有访问真实
账号、云端进度或运行时凭据。

## V1

状态：已修复。

`main.lua:4189` 的 `openBook` 现在先检查目录缓存和网络，再决定是否受理选择：

- 无缓存且离线时直接返回，不推进共享 navigation generation，不改变
  `current_book`，因此仍可完成的旧导航不会被这次无效选择废弃。
- 选择受理后才推进 generation 并安装新书身份，之后所有异步阶段继续用该
  generation 拒绝过期回调。

`main.lua:215-239` 的 `retireObsoleteReaderNavigation()` 只退役当前
`_state.chapter_download_task` 明确关联到 reader navigation 的那一个 task：

- Async handle 可取消时，只取消该 handle；其 `on_cancel` 以 task token 幂等
  释放锁和该任务自己的 busy。
- 同步降级 handle 也只释放这个 task 的共享锁和 busy。
- 不以路径、实例或全局布尔值猜测归属，不取消 progress upload，也不碰无关的
  有效下载。

`main.lua:4213` 的 `navigateWhenDownloadLockIsFree()` 先退休已过期的章节导航；
若锁仍被其他有效 task 持有，则按 0.2 秒做有界等待，并在每次重试前重新检查实例
退出状态和最新 generation。等锁释放后只执行仍为最新选择的开书动作。该协调已
接入在线目录回调、缓存失败回退和纯离线缓存入口
（`main.lua:4243`、`main.lua:4298`、`main.lua:4313`、`main.lua:4381`）。

这保持了 V1 要求的三个边界：

- 新开书查询先完成时，会精确退役已失效的旧章节下载，随后 B 自己的章节下载
  正常启动并完成。
- 旧下载先完成时，只清理自己的 task，不会关闭或释放 B 的锁和 busy。
- 同一共享锁被另一有效下载占用时，不会为了 B 无条件清锁；B 保留为 pending，
  A 或无关任务完成后继续。更晚的 C 会使 pending B 过期，不能复活 B。

## 回归

新增用例均使用实际 `openBook`、`openChapter`、`navigateToChapter` 入口、
真实 `Async.run`/pipe/poll/cancel 路径，以及可控 `Content`/UIManager 替身：

- `new openBook completion retires an older chapter download`
  （`tests/spec/main_progress_spec.lua:1063`）：A 下载未完成时受理 B；B 的目录
  查询先完成，断言 A 被物理取消、B 建立新锁并完成导航，A 的迟到完成不能清 B。
- `new instance openBook retires an old instance chapter lock`
  （`tests/spec/main_progress_spec.lua:1148`）：FileManager 与 ReaderUI 两个
  插件实例交接旧章节锁，最终只打开新实例请求的 B。
- `a delayed openBook cannot revive after a newer openBook`
  （`tests/spec/main_progress_spec.lua:1221`）：A 锁在途时先受理 B 再受理 C；
  B 和 A 的延迟完成都不能覆盖 C，只有 C 进入 reader。
- `an offline openBook without cache preserves the running navigation`
  （`tests/spec/main_progress_spec.lua:1303`）：无缓存且离线的 B 不产生 generation
  变化或新任务，A 可完成的旧导航继续成功。
- `accepted openBook waits for an unrelated valid download lock`
  （`tests/spec/main_progress_spec.lua:1369`）：B 不取消无关有效下载；锁释放后
  才启动 B 的章节任务并完成导航。

前五轮的重复点章归属、busy widget 所有权、普通 close 上传排空、真实 shutdown
全局取消、文档身份、进度授权和 shelf 预算用例继续运行，没有用清空
`is_downloading` 或全局取消所有任务来规避 V1。

## 验证

运行时：`lupa.lua51` 3.9.6（embedded Lua 5.1）。

```text
python3 -I tests/run_tests.py progress_spec progress_sync_spec settings_spec app_progress_spec async_spec main_progress_spec
=> 81 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py harness_spec cookie_spec logging_spec main_progress_spec progress_sync_spec settings_spec app_progress_spec progress_spec async_spec
=> 114 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py --strict progress_sync_spec settings_spec app_progress_spec async_spec
=> 41 passed, 0 failed, 0 errored, 0 skipped
```

Lua 5.1 仍无法解析 `fanqie/content.lua:462` 的 LuaJIT `continue` 语法
（`'=' expected near 'continue'`），因此没有宣称完整 discovery 全绿。main/UI
生命周期由可控 KOReader/content/UI 替身覆盖，没有使用真实网络或账号。

## 仍需真机验收

- 在 KOReader 真机复跑 A 慢下载、B 快目录查询和相反完成顺序，确认两者的 busy
  均释放且最终只进入 B。
- 在 FileManager 与 ReaderUI 两个插件实例之间快速开书，确认旧实例锁被安全退役，
  新实例章节正常进入且没有跨实例锁残留。
- 在 B 等待锁时再选择 C，确认 B 的 pending 不会复活，最终只进入 C。
- 在无缓存离线状态选择另一本书，确认不中断仍可完成的旧章节导航，也不产生新上传。
