# 数据源与接口说明

本文记录 `0.0.4` 当前实现使用的数据源、设备身份和正文 fallback 行为。接口是运行时实现细节，番茄可能随时调整；请以源码和真机测试为准。

## 阅读进度

- 先读取 `fanqienovel.com/api/reader/book/progress`，该列表不保证包含书架中所有书籍的进度。
- 对缺失的书籍，复用已有 Android 身份和账号 Cookie，调用官方 App `POST /reading/bookapi/read_progress/get/v1/`，每批最多 50 本。此 POST 是查询接口，body 为 `{"book_ids":{"0":[书籍ID]}}`，不提交阅读位置。
- 19 位 ID 必须保持原始十进制精度；请求不跟随重定向，不把账号 Cookie 发送给第三方备用源，不自动重新注册设备。
- App `progress_rate` 是整书 0..1 比例，网页 `read_progress` 是整书 0..10000；`item_progress_rate` 是另一字段，不能混用。章节序号按进度 `item_id` 匹配详情取得，不能用 `index` 或 `order` 猜测。
- 网页 `read_item_list` 只有章节 ID 列表，没有逐条时间戳。实测其第一项可能与 App 最后阅读位置不同，不能据此恢复准确进度。
- 补查失败保留已成功读取的数据；两边都没有有效记录时显示“未获取进度”。
- 上传使用官方 `POST /api/reader/book/update_progress`，整书比例按 `(章节序号 - 1 + 章内比例) / 目录章节数` 转为 0..10000。不再将章内比例直接当成整书比例，`index` 不写入章节序号。
- 打开书籍时读取 App 进度快照，上传前再次按 ID 核对章节、比例和时间戳。云端改变、设备时钟落后或回读旧章节时不覆盖；请求结果不明确或读回不一致时暂停本书上传并提示。一次会话串行上传，只保留最新待提交位置，不重放旧版队列。
- 同步核对与写入不是服务端原子比较交换，不能排除两台设备在两次请求之间同时更新的竞争。不要把客户端检查描述成绝对不会覆盖。
- 关闭文档允许上传子进程继续；真正退出、重启、关机仍终止全部任务，不阻塞退出。离线打开、初始核对失败的会话不上传。`upload_enabled`、`upload_on_close` 生效；没有按分钟轮询。

App 查询协议参考 [fqapp 历史公开实现 account_library.rs](https://github.com/ch6vip/novel-sound/blob/11f463a99b486b339192e5cdc8b9ff55d6ab5850/rust/src/endpoints/account_library.rs)，已通过本机只读实测验证。

## 当前正文源

插件正文请求按优先级尝试两个源：

1. `official_app`：官方移动端接口。请求使用插件自动注册或本机持久化的 Android 设备身份，并复用官方 App 的签名、registerkey、批量正文解密和 gzip 处理。
2. `official_proxy`：番茄 API 备用源。官方 App 源抛错、响应为空或正文过短时接管请求。

两个源默认启用，`fanqie/sources.lua` 中的 `order` 控制顺序。网页正文源已移除，因为实测只能返回截断正文或 HTML 转义片段。

## Android 设备身份

官方 App 源需要 `install_id` 与 `device_id`。插件不会从 Kindle 型号、序列号或其他硬件信息生成身份，而是：

- 优先读取 `<KOReader 数据目录>/fanqie_device.json`；
- 没有文件时尝试使用 Android 设备画像注册；
- 注册成功后持久化身份，后续启动复用；
- 也可以在官方 App 源设置中手动填写这两个字段。

真实设备身份属于运行时凭据，不得提交到 GitHub、日志或发布包。

## 官方 App 正文链路

正文链路由 `fanqie/client.lua` 和 `fanqie/app_legacy.lua` 负责：

1. 组装 Android 移动端公共参数和签名请求。
2. 获取或复用 `registerkey`。
3. 请求 `reading/reader/batch_full/v`，支持按章读取和批量读取。
4. 对响应正文做 AES-CBC 解密、PKCS#7 去填充和 gzip 解压。
5. 清洗 HTML 标记，返回 KOReader 使用的纯文本正文。

签名、加密和设备注册模块均为插件内纯 Lua 实现，不依赖额外后端。

## 备用 API 正文链路

备用源通过 `official_proxy_get_content` 访问配置的番茄 API 地址，并尝试多个兼容端点。解析器支持常见的 `content`、`text`、`chapter_content`、`chapterContent` 和嵌套 `data` 字段，随后清洗 HTML 转义和段落标签。

备用源只负责正文；官方账号的书架、目录、阅读进度和扫码登录仍走插件已有的官方账号流程。

## 段评与缓存

官方 App 源返回章节段评索引和评论 ID，`content.lua` 会随章节缓存 `paragraph_index`、数量和评论 ID。正文 fallback 到备用 API 时可能没有段评数据。预下载数量由设置页的 `3`、`5`、`10` 选项传入，不在接口层写死。

## 风险

移动端接口和第三方 API 都没有稳定的公开兼容承诺。接口变化时请先记录请求和响应样本，再修改解析代码；不要把 Cookie、Token、设备身份或完整响应写入公开 issue。
