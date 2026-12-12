# 进度同步第五轮审核 U2 修复报告

基线：`main` / `24688d0`。本轮只处理 busy widget 的新旧接口混用和现存活
异步入口隔离，保留前四轮的全部未提交修改。未执行 commit、push、PR、发布，
也没有访问真实账号、云端进度或运行时凭据。

## U2

状态：已修复。

`main.lua:4356-4422` 将 busy registry 分为显式 task token 和独立 legacy 槽：

- `showBusy(text, owner)` 始终为具体 widget 记录 owner；未传 owner 时只占用
  legacy 槽。
- `closeBusy()` 只关闭 legacy 槽，不能再关闭或删除其他任务的 owned widget。
- `closeBusy(owner)` 只处理该 token 对应的 widget，并在关闭当前 widget 后恢复
  仍存活的最新 busy。
- `closeAllBusy()` 是显式全实例 teardown helper；`onClose`、`onExit` 和
  `onCloseWidget` 在各自取消流程后调用它。

实际活跃入口已改用独立 token 和 `on_cancel`：

- `main.showChapterListing`：`main.lua:2339-2394`。callback 先关闭自己的
  widget，再检查 exited/generation；取消时通过 `on_cancel` 关闭。
- `main._startBookDownload`：`main.lua:2114-2141`。成功、失败、同步降级和
  Async cancel 都只清自己的 token。
- 阅读器内下载目录、两类大灰狼登录和服务器检测：
  `main.lua:374-400`、`main.lua:1102-1131`、`main.lua:1363-1392`、
  `main.lua:1482-1608`。
- `Bookshelf.showBookshelf` 的缓存后台刷新和强制/无缓存刷新：
  `bookshelf.lua:212-236`、`bookshelf.lua:254-308`。
- 书籍详情“下载”和“刷新进度”：目录查询与内层 `get_shelf` 共用明确 token，
  成功、失败和取消都释放对应 widget（`bookshelf.lua:455-560`）。

盘点后的 legacy 处理：

- `reader_navigation.lua` 的 `navigateToChapter/openChapter/showReaderUI` 在
  `main.lua` 加载后会被同名主实现覆盖，其中 `navigateToChapter` 的旧 busy
  代码不是实际生效入口。
- `Bookshelf.showChapterListing` 同样由后续 `FanQiePlugin:showChapterListing`
  覆盖；其无 token 代码不是实际生效入口。
- `qrlogin.lua` 的两个 busy 入口继续使用兼容分支：它们只操作 legacy 槽，
  不会关闭目录、书架、openBook 或章节下载的 owned widget。普通关闭和退出另由
  `closeAllBusy()` 清掉仍显示的 legacy widget；没有改登录/API/凭据逻辑。
- `safeCallback` 的异常兜底仍调用 `closeBusy()`，现在也只会清理 legacy 槽。

## 回归

- `legacy close cannot consume a newer owned busy widget`
  （`tests/spec/main_progress_spec.lua:1147`）
- `stale catalog lookup releases only its own busy widget`
  （`tests/spec/main_progress_spec.lua:1175`）
- `stale bookshelf refresh releases only its own busy widget`
  （`tests/spec/main_progress_spec.lua:1257`）
- `cancelled catalog, shelf, and book download tasks release token widgets`
  （`tests/spec/main_progress_spec.lua:1340`）

四个用例使用实际 `main.lua` 函数体、真实 `Async.run`/IPC poll/cancel 路径，
并以具体 widget identity 记录 `UIManager:show/close` 的 visible 状态。覆盖：

- 目录查询旧完成后不导航、不关闭新 `openBook`，旧 widget 最终释放。
- 书架刷新旧完成后不关闭新 `openBook`，新请求和章节下载正常完成。
- legacy `closeBusy()` 重复调用也不能关闭 owned widget。
- 普通 `onClose` 取消真实目录、书架和书籍下载目录异步任务后，Async 进程被
  终止，widget registry、`_busy_msg` 和 visible map 均无残留。

`main_progress_spec` 同时在加载 Main 前隔离并恢复
`fanqie.bookshelf`、`fanqie.reader_navigation` 模块缓存，确保测试在不同 spec
执行顺序下都绑定同一个真实 `fanqie.async`，不依赖单跑顺序。

## 验证

运行时：`lupa.lua51` 3.9.6（embedded Lua 5.1）。

```text
python3 -I tests/run_tests.py progress_spec progress_sync_spec settings_spec app_progress_spec async_spec main_progress_spec
=> 76 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py harness_spec cookie_spec logging_spec main_progress_spec progress_sync_spec settings_spec app_progress_spec progress_spec async_spec
=> 109 passed, 0 failed, 0 errored, 0 skipped

python3 -I tests/run_tests.py --strict progress_sync_spec settings_spec app_progress_spec async_spec
=> 41 passed, 0 failed, 0 errored, 0 skipped
```

`git diff --check`：通过。

Lua 5.1 仍无法解析 `content.lua` 的 LuaJIT `continue` 语法
（`content.lua:462: '=' expected near 'continue'`），因此没有宣称完整
discovery 全绿；main/UI 生命周期由可控 KOReader/content/UI 替身覆盖。没有
可用的 bit UI 原生运行时，也没有使用真实网络或账号。

## 仍需真机验收

- KOReader 真机执行“目录查询 -> 打开另一本书”和“书架刷新 -> 打开书”，确认
  两个请求各自的 busy 最终消失，旧完成不关闭当前提示。
- 在书架详情快速切换“下载”和“刷新进度”，确认两层异步链的 busy 持续可见并在
  成功、失败或返回书架后清理。
- 普通 ReaderUI/FM 关闭时确认目录、书架和下载任务被取消且无残留 UI，同时已
  授权的进度上传仍按既有语义安全排空。
- 真机扫码登录期间关闭插件或退出应用，确认 legacy 登录 busy 由显式 teardown
  清理，而全局 shutdown 仍取消剩余查询与上传。
