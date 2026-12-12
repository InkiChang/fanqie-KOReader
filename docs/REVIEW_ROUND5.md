# 进度同步第四轮审核 U1 修复报告

基线：`main` / `24688d0`。本轮只处理 U1 的 busy UI 任务归属缺口，保留此前
S1-S5、T1-T2 的全部未提交修改。未执行 commit、push、PR、发布或真实账号
云端进度操作。

## U1

状态：已修复。

`main.lua:4280-4354` 为 busy widget 增加按 task table 身份管理的注册表。
`showBusy(text, owner)` 返回具体 widget，并在 widget 上记录 owner；
`closeBusy(owner)` 只关闭该 task 自己的 widget，随后恢复仍存活的最新 owned
widget。无 owner 的旧调用仍兼容。旧任务的完成、失败或过期回调不会再通过
全局 `_busy_msg` 关闭后来任务创建的 widget。

章节下载在 `main.lua:2502-2570` 用 reader-navigation task 作为 busy owner，
并让 `on_cancel` 与 stale/failure 回调执行同一个幂等清理。上一章下载
`main.lua:3238-3325`、末页跳章和预下载等待 `main.lua:3382-3522` 也使用同一
task 身份；`hasBusy(reader_task)` 让等待状态重复显示 busy 时保持幂等。

`openBook` 在 `main.lua:4130-4273` 为每次请求创建独立 open-book task 和
widget。成功、失败、stale callback 与 `on_cancel` 都关闭该请求自己的 widget；
章节下载随后创建自己的 widget。它不会关闭仍在运行的旧 widget，也不会让旧
请求关闭当前请求的 UI。

## 回归

新增两个正式用例，并用真实 `Async.run`、`Async.active_handles` 轮询/完成
路径和可控 `ffi/util` 传输驱动；未替换主模块的 navigation 或 busy 实现：

- `stale chapter download closes only its own busy widget`
  （`tests/spec/main_progress_spec.lua:967`）
- `interleaved openBook requests release their own busy widgets`
  （`tests/spec/main_progress_spec.lua:1059`）

测试的 `UIManager:show/close` 按具体 widget identity 记录可见状态
（`tests/spec/main_progress_spec.lua:10-23`）。受控 transport 只有在对应 PID
完成后才暴露 payload（`tests/spec/main_progress_spec.lua:96-141`），因此 A/B
完成顺序由测试精确驱动。第一个用例覆盖“章节 A 下载中 -> 同实例 openBook B
-> A 完成”：A 只关闭自己的 widget，B 的 widget 保持可见，B 的章节完成后
只导航 B，最终 `_busy_msg`、widget registry 和 visible map 都为空。第二个用例
覆盖两个 `openBook` 交错完成：旧请求仅释放自己的 widget，只有最新请求启动
并完成章节导航，没有旧 widget 残留。两个用例也保留重复点章锁释放和真实
late close 保持新 lookup/upload 的既有回归。

## 验证

运行时：`lupa.lua51` 3.9.6（embedded Lua 5.1）。

```text
python3 -I tests/run_tests.py progress_spec progress_sync_spec settings_spec app_progress_spec async_spec main_progress_spec
=> 72 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py harness_spec cookie_spec logging_spec main_progress_spec progress_sync_spec settings_spec app_progress_spec progress_spec async_spec
=> 105 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py --strict progress_sync_spec settings_spec app_progress_spec async_spec
=> 41 passed, 0 failed, 0 errored, 0 skipped
```

`git diff --check`：通过。

Lua 5.1 仍无法解析 `content.lua` 的 LuaJIT `continue` 语法
（`content.lua:462: '=' expected near 'continue'`），因此没有宣称完整
discovery 全绿。main/UI 生命周期由受控 KOReader/content/UI 替身覆盖；没有
可用的 bit UI 原生运行时，也没有使用真实网络或账号。

## 仍需真机验收

- 在 KOReader 真机快速执行“章节下载 -> 打开另一本书”，确认旧下载和当前
  `openBook` 各自显示/关闭 busy，退出提示层后无残留 widget。
- 连续触发两个 `openBook`，确认旧请求晚返回时不关闭当前请求的提示，且只有
  最新选择进入阅读。
- 在上一章、末页自动跳章与普通 ReaderUI/FM 交接期间确认 busy 消失、导航锁
  释放，以及真实应用退出仍会全局取消剩余查询和上传。
