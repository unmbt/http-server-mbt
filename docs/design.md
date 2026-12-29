# http-server-mbt 重构设计

## 2026-12-29 增量修订（D-23：MoonBit 1.0.0-rc3 工具链升级、零外部依赖迁移与原生 I/O 并发优化）

关联 R-N04/R-N05/R-N06/R-N10/R-SDD、D-05/D-06/D-08/D-11/D-17/D-20。本修订记录工具链升级与 Phase 3B 架构和原生 I/O 优化：

- **工具链与依赖边界**：升级至 MoonBit `1.0.0-rc3+59b6157b9`，将异步运行时从第三方 `moonbitlang/async` 全面迁移至标准库内置 `moonbitlang/core/async`（含 `socket`/`io`/`fs`/`http`/`websocket`/`process`/`raw_fd`/`types`/`cond_var`），清零 `moonbitlang/async@0.22.7`、`unmbt/moon-manifest` 与 `unmbt/native-toolchain` 依赖；同时在 `cmd/common` 采用已发布的 `unmbt/cac@0.1.3`（MIT、零第三方依赖）替换 `moonbitlang/core/argparse` 承载 CLI 参数解析（仅限 `cmd/common`，不影响 `core`、`server`、Wasm 或 `c_abi`）。
- **标准库替换**：`core`、`internal/static_plan` 与 `server` 改用 `moonbitlang/core/encoding/base64`、`moonbitlang/core/encoding/percent`、`moonbitlang/core/crypto/sha1` 与 `moonbitlang/core/net/url`，替换手写 Base64、百分号编码、WebSocket SHA-1 摘要和目标 URL 解析实现。
- **共享 HTTP 主循环（`internal/http_loop`）**：新增不含 TLS、代理与 WebSocket 依赖的内部包 `internal/http_loop`，统一承载 `server/server.mbt` 与 `server/plain/plain.mbt` 的监听接入循环、状态原因表（含 `204`/`502`/`503`）、`send_response`、`send_fallback_status` 及加固版 `stop_and_drain`（幂等排空、回环 connect 唤醒阻塞 `accept`、`idle_timeout_ms == 0` 下的 1000 ms 心跳轮询与 `client_tasks` 确定性取消）。`server` 与 `server/plain` 公开 `.mbti` 契约保持不变，Thin 产物继续严格隔离 MbedTLS/PSA、代理与 WebSocket 符号。
- **Native I/O 与并发优化（`internal/native`、`engine.mbt`、`engine_resources.mbt`）**：
  - **Leader-Follower 管道唤醒**：以 `reading_pipe : Bool` 搭配 `notify : @async.Cond` 替换 `Runtime.gate : @async.Mutex`，消除多任务等待 worker 通知时的锁串行化；取消中断同步管道读时通过 `hs_io_wake` 补发唤醒字节，避免遗失完成信号。
  - **读前句柄校验合并**：`hs_read`（op 1）在读取前后及零长度 EOF 时执行与 `hs_stat` 一致的已打开句柄变更/截断校验并返回 `-3`（`FileChanged`），移除 `Response::read` 中逐块独立的 `file.check()` C worker 往返，同时保留 `File::check()` 用于 `Response::check()` 与传输后复验。
  - **单次批处理目录元数据**：新增 `hs_list_entries`（op 5 / `File::list_entries`），Windows 直接消费 `FileIdBothDirectoryInfo` 中的属性、大小与修改时间，POSIX 在 worker 中调用 `fstatat(..., AT_SYMLINK_NOFOLLOW)`；重解析点与符号链接仍走 `hs_open_at` + `hs_beneath` 根边界验证（越界失败为 `Forbidden`，悬空目标跳过），严格保持 `show_dotfiles` 与 `directory_metadata_bytes` 预算记账。
  - **内核零拷贝块上限提升**：`Response::send_to` 在内核 `file.send` 路径将单块上限提升至 `Int32::max(self.block_size, 1048576)`（1 MiB，按剩余字节截断），有界回退读取保持 `self.block_size`；Windows 侧通过 2 槽位原子计数守卫并发 `TransmitFile`，超出工作站系统并发上限时平滑回退至有界 `File::read`，避免慢客户端饿死并发连接。
- **Windows x86_64 本机验证证据**（不替代远程 Linux/macOS 三平台 CI）：`moon check --target native --deny-warn` 通过；`wasm-gc` 检查通过且核心单测 36/36 通过；Native 全量单测（`--no-parallelize --deny-warn`）284/284 通过；Full/Thin Release CLI 构建成功；`scripts/build/build_cabi.mbtx` 通过（`hs_thin.dll`/`hs_full.dll` 严格 19 个 `hs_*` 导出、`hs_thin_static.lib` 零 `mbedtls_`/`psa_` 符号、6/6 C 消费者测试通过）；`scripts/check/check_moonbit_consumer.mbtx`（外部 engine/Thin/Full 消费与许可校验）及 `scripts/check/check_automation.mbtx`（`build.mbtx` 与 30 个维护脚本）全部通过。

## 2026-10-24 增量设计（D-22：wasm-gc / io_uring 依赖与许可边界）

关联 R-N04/R-N10/R-SDD、T-029/T-037。对 `8fb666c`、`1621f4d` 和 `fc36f85`
的源码、包清单、Native 链接选项和 Wasm 分发脚本完成审计：没有新增第三方
MoonBit 包、vendor 源码、静态库或动态库。`moonbitlang/async@0.21.3` 是既有
根模块依赖，Wasm 包不导入它；Node WasmGC 只使用 Node 内置模块，Node 运行时
由部署者提供，不随 Wasm 产物分发。io_uring 直接使用 Linux syscall ABI 和
`<linux/io_uring.h>` 编译期 UAPI，不链接 `liburing`，默认三平台构建不产生
新的传递链接依赖。benchmark 的时钟桥只调用系统 API。

Wasm 搬移目录必须保留项目 MIT、项目级 `THIRD_PARTY_NOTICES.md`、
`WasmGC-DEPENDENCIES.md` 以及当前工具链 core 的 LICENSE/NOTICE；不把 Full
Native 的 Mbed TLS、Mozilla CA、Node-API 或 Native async 材料误列为 Wasm
链接依赖。依赖和许可边界的逐项证据见
[dependency-audit-20261024](dependency-audit-20261024.md)。若未来改用
liburing、打包 Node 或新增 Wasm 第三方库，必须先更新本设计、许可证清单、
构建脚本和三平台验证证据。

## 2026-10-22 增量设计（D-21：可选 io_uring 与观测型 benchmark）

本增量实现 R-N04/R-N18。Config.io_backend 和 CLI --io-backend 的默认值为
platform；auto 仅在 Linux 启动探测成功时选择实验后端，其他情况回到稳定平台
后端。显式 io_uring、epoll、kqueue 或 iocp 在当前平台/内核不具备能力时，
在 StaticEngine::open、监听器创建前失败，不创建监听 socket。进行中的操作不会因为
错误无声切换后端或重发数据。

C ABI JSON 与 Node 配置使用同名 `io_backend` 字段，并复用这组后端取值和
启动前能力检查；`auto` 的降级只发生在创建引擎或监听器之前。

实验实现通过 Linux io_uring_setup/io_uring_enter/io_uring_register 直接调用
内核 ABI，当前把 IORING_OP_READ 用于文件读取；文件发送在实验路径回退到有界
File::read，不把普通 send 宣称为零拷贝。探测能力位为 setup、READ、SEND、
ASYNC_CANCEL；能力不足、ENOSYS、EPERM、opcode 缺失都视为不可用。默认
platform 不加载这段路径。因为没有使用 liburing API 或链接符号，liburing 2.15
不是必需依赖；若以后采用 liburing 的 ring 管理或新 opcode，必须另建可选 Linux
依赖清单和静态/动态链接验证，不能把它隐式加入三平台基础构建。

benchmarks/ 是 Native-only 的进程内测量工具，重复 StaticEngine 的规划和有界
文件读取，输出 backend、iterations、bytes、elapsed_ns、requests_per_second 和
mib_per_second。输出是本机诊断证据，不是性能承诺、跨机器比较或发布门槛；默认稳定
后端和生产 CLI 行为不因 benchmark 存在而改变。

## 2026-09-29 第三方许可分发修订（D-08、D-14～D-16）

关联 R-SDD/R-COMPAT/R-N02/R-N11/R-N13、T-001/T-025/T-026/T-030、N-18。项目原创代码保持 MIT；第三方代码与资源保留原许可，MbedTLS/TF-PSA 选择 Apache-2.0。源码候选包含第三方声明及原版迁移资产的 MIT 版权；二进制候选、npm、CLI/SDK 归档及四种容器包含许可目录。Mozilla MPL 资源同时提供固定 PEM、生成的 MoonBit 源码及再生脚本，不以根 MIT 覆盖它们。

构建时从实际 MoonBit 工具链收集 core LICENSE/NOTICE、runtime 声明和版本；Linux 另收集实际 musl Debian copyright。记录预编译 runtime/simdutf 对象哈希，不把许可证文本来源版本冒充对象版本。构建产生的工具链材料不写成跨平台共用的固定版权快照。N-18 检查包内许可、MPL 源码与缺失材料失败，镜像检查实际复制的文件；三平台远程结果与 Windows 本机证据分开记录，见 [许可补齐记录](license-distribution-20260929.md)。

## 2026-09-28 自动发包修订（D-08、D-14、D-16）

发布后可见性修复（T-025/T-028、N-18）：npm publish 返回成功后，registry 仍可能暂时返回 E404。对已成功提交的包只轮询查询，不重复 publish；最多查询 31 次，间隔 10 秒，每次查询禁用 npm 内部重试并限定 fetch 10 秒/进程 20 秒。哈希不符、认证/其他查询错误立即失败；耗尽时明确提示等待后重跑失败 job。发布身份和 provenance 分开：个人 token 可生成 Actions 来源证明，但不会因此改为 OIDC Trusted Publisher；切换须先配置四个包的可信 workflow，再停止传入 NPM_TOKEN。

按用户确认恢复 tag 自动发布，关联 R-N09/R-N11/R-N13、T-025/T-028/T-030、N-18。本修订优先于历史“全部任务完成才可发行”的描述：日常版本发布以同一 tag 提交的三平台候选工作流全部通过为门槛，继续要求 Native/资源/sanitizer、Node 22/24、外部消费、Linux 四容器、版本与 SHA-256 校验。T-001～T-035 的总任务勾选和 `full_release_ready` 不再阻塞日常发包；原需求、未实现能力和最终 T-026 审计保持追踪，不宣称整个重构已完成。

`release.yml` 接收 `v*` push，调用现有候选工作流，通过 `needs` 等待完整成功，再校验 tag、HEAD、版本、候选 run 及产物。发行直接消费已验证的 MoonBit 源码归档和 npm tarball，不重新构建；npm 三个平台包先于主包。Mooncakes/npm/GitHub Release 分 job 执行，失败可重跑失败 job；npm 已存在版本仅在远程 tarball 哈希一致时跳过。手动入口只允许选择 tag，无需填写 commit/run ID。发布权限及凭据仅进入发布 job；npm 支持 OIDC Trusted Publishing 或 NPM_TOKEN，Mooncakes 使用 MOONCAKES_CREDENTIALS。预发行 npm 使用 next，GitHub Release 标为 prerelease。

## 2026-09-25 仓库组织修订（D-02、D-08、D-10、D-14、D-16、D-18）

关联 R-SDD/R-COMPAT/R-N11/R-N13、T-025/T-026/T-030/T-034。公开 MoonBit 包路径、运行时行为和发行门槛不变。自动化入口按 build/check/release/maintenance/diagnostics 分类，安装脚本 URL 保持稳定；完成的一次性源码迁移器由 Git 保存，不作为可重复执行的维护入口。文档区分当前规范与历史快照。包内单元/黑盒/白盒测试保持 MoonBit 包边界，独立资源探针和外部消费者统一置于 tests，静态 fixtures 保留在 testdata。重命名以行为为依据，保留测试用例及 R/D/T/C/N 编号；共享辅助代码只合并已核对等价的实现。候选源码打包随路径迁移调整，生成接口由当前工具链重建。执行与验证记录见 [仓库整理](repository-layout-20260925.md)。

## 2026-09-24 实施修订（D-03、D-05～D-08、D-14～D-18、D-20）

本修订优先于下文历史实现描述。当前已有 Native 源码；历史“待创建/没有源码”不再描述当前状态。

- D-03/D-17：根目录及响应绑定已打开句柄；元数据和正文使用同一 lease。根内链接允许，越界或无法证明安全的解析拒绝。检测文件改变返回 FILE_CHANGED，不映射为空正文/EOF；路径替换不切换在途句柄。If-Range 无可靠强验证器时忽略 Range 并返回完整表示，大小/mtime 标签不作为可靠续传验证器，不新增全文哈希扫描。
- D-07/D-14：MoonBit 引擎与响应拥有资源，作用域退出或异步 close 自动取消排空。正文顺序、有界读取，一响应最多一个在途读取；关闭与文件错误明确传播。旧同步构造、按路径随机读取及无上限全文读取接口按下一次次版本迁移，默认 API 不暴露裸句柄。
- D-05/D-06：默认 4 个文件工作线程、256 个排队操作、1024 个连接、64 KiB 正文块、64 MiB 正文缓冲及 64 MiB 目录元数据预算；配置可调整，共享 owner 的实例计入共同预算。C worker 仅操作 C 数据；取消等待最终完成再释放。目录先有界枚举/排序，再增量 UTF-8 渲染；提交前预算不足为 503，提交后错误中止流。未知长度 HTTP/1.1 使用 chunked，HTTP/1.0 关闭定界，HEAD 不产生正文。
- D-08/D-20：Full 内嵌固定版本、哈希和许可的 Mozilla 信任根；显式 ca_file 替换内嵌根，secure=false 是唯一关闭校验方式。替代此前 D-20 的“缺少 ca_file 必须失败”。入站、HTTPS upstream、wss 共用 MbedTLS；Thin 不带入 TLS。WebSocket 升级后有界字节透传，禁止完整消息缓冲。
- D-03/D-20：HTTP 和 WebSocket 的所有代理入口先执行 Host/Auth/路径安全策略；显式代理路由不受本地 BaseURL 挂载前缀限制。`ws://`/`wss://` 目标分别使用 HTTP/HTTPS 握手传输。CLI 的参数解析、横幅、颜色、IP 枚举和作用域编排归属 `cmd/common`，两个 main 仅选择启动函数。
- D-08/D-14：`build.mbtx` 在消费模块环境计算 Native 编译选项和 TLS 绝对 include 路径；Windows MSVC 使用 UTF-8，Unix 使用 PIC。候选源码必须包含此脚本、Native stub、资源和许可证。独立 workspace 消费验证不等于 registry 发布或发布后拉取。
- D-15/D-16：固定工具链、Distroless digest；musl CLI 与 scratch/Distroless × thin/full 四组合共同验证。候选产物汇总门槛与最终完整发行门槛分离，发行消费相同提交/哈希的已验证产物，自动化驱动只用 .mbtx。
- D-10/D-18：保存故障输入、种子和事件序列；三平台回放、sanitizer、消费与依赖审计是证据要求。Windows 本机不能代替远程 Actions。

本轮只实施用户选定七项；C/Node 异步嵌入、io_uring、wasm-gc 引擎保留原任务与最终门槛，不因候选验证通过而视为完成。C/Python/Rust/Node 本轮消费仅验证已有完整服务器模式。T-024 仍为撤出范围，不新增性能指标。实际发布不属于本轮自动操作。

2026-09-22 增补：六项架构优化见 D-20 和 [架构审计](architecture-review.md)。此前“零加密 C 依赖”修正为无 TLS 后端 / 代理功能依赖，允许平台 runtime 的通用随机数系统库。

版本：5。日期：2026-09-18。修订 D-08/D-11：经用户确认，TLS 后端由静态链接 OpenSSL 3 改为源码 vendor 的 MbedTLS 4.2.0（含 TF-PSA-Crypto 1.2.0），理由与固定清单见 D-08；增补 CLI 与 C ABI（动态库与静态库）的 thin（纯静态 HTTP、不含 TLS/代理功能与 MbedTLS C 源）与 full（集成 MbedTLS TLS 与代理能力）双版本打包规范；D-11 增补 MoonBit 对象 .drectve 剥离与 .def 白名单符号隔离机制。版本 4 内容保持不变。本文是待实现契约，需求见 [proposal](proposal.md)，任务与案例见 [tasks](tasks.md)。

**实施前**：阅读 `moonbit-agent-guide`；Native FFI/C ABI 工作另须阅读 `moonbit-c-binding`，按本地工具链核实导出、所有权和链接能力。不要直接修改 `.mooncakes/` 中的依赖缓存。

## D-01 基线、迁移决策与默认值

基线为 `http-party/http-server` 提交 `0d3b7bb5b6e8a59fd450ae2dca65870009cfcd8b`。两个本地参考分析是阅读指南，固定源码与断言才是行为依据。T-001 固定资产哈希、取得方法、许可证和测试环境；当前未安装或运行原版测试，不能报告基线已通过。

### 来源差异记录

| 编号 | 实际来源与差异 | 本设计决策/迁移方式 |
|---|---|---|
| AD-01 | 分析文档列 23 项公共案例，`test/fixtures/common-cases.js` 实际有 28 项 | 全部保留，使用 CC-01～CC-28；core 与 middleware 分别执行，不只移植前 23 项 |
| AD-02 | `lib/core/opts.js` 的 gzip 默认 true，服务入口仅在 `options.gzip === true` 时开启，CLI 默认关闭 | 核心中间件兼容构造保留 gzip=true；Server/CLI 构造默认 false，统一配置对象记录构造来源；Brotli 均默认关闭 |
| AD-03 | `timeout.test.js` 注释有秒/毫秒混用；`lib/http-server.js` 直接把数值交给毫秒接口，默认也传入 120 | 新 API 字段明确为 `idle_timeout_ms`，Server/CLI 默认 120000 ms；CLI `-t` 为秒；迁移显式库数值时按原来的毫秒行为，1000 ms 真实断连必须验证。创建对象的测试不扩写为原来没有的“默认 120 秒已验证” |
| AD-04 | `process-env-port.test.js` 随机上界含 65536，退出回调把数字误当作带 `.code` 的对象 | 固定有效端口范围 0～65535，0 由系统分配；浮点 PORT 9090.86 仍截断为 9090；-1/65536/65537 真实退出码非零且无监听，修正测试夹具而不复制断言缺陷 |
| AD-05 | `pathname-encoding.test.js` 在 Windows 整个文件提前返回，包含 NUL 测试也被跳过 | `<dir>` 实体化文件夹案例仅 POSIX；NUL 防崩及纯 HTML 转义测试在三平台新增，不把 Windows 跳过计作通过 |
| AD-06 | 原版用 Node 的 server 对象、upgrade listener 数量、timeout 事件和 Express next 观察状态 | 映射为本设计的生命周期、upgrade 能力、超时事件/断连和 `Next`/错误委托，保留其 HTTP 和资源断言，不要求 Node 对象布局 |
| AD-07 | WebSocket 错误案例配置端口 99999 后才在连接时出错；已确认的新契约要求配置错误在监听前失败 | C040.04 记录失败时机改变：非法端口返回配置错误且无监听；另用合法但未监听端口验证已开启 upgrade 后的 error/close、不中止主服务。两项均必测，明确这是行为调整，不声称原断言原样通过 |
| AD-08 | 原版根路径前缀检查有源码 TODO，部分递归静态查找会丢失 method；文本字符集嗅探会整文件同步读取 | 路径隔离使用句柄/组件边界；全过程保留 HEAD；嗅探采用有界前缀读取。现有安全和正文断言保留，新增越界、HEAD+Range、大文本内存测试 |
| AD-09 | 分析将 proxy-options 描述为 HTTPS 上游验证，但源码是 HTTPS 代理入口转发到 HTTP 上游；客户端设置 rejectUnauthorized=false | C039 保留真实 HTTPS 入口与本地/代理两条路径；HTTPS 上游验证、SNI 和 secure=false 的实际作用另由 N-12 验证，不冒称原案例已覆盖 |
| AD-10 | 用户确认新增下载期间的文件变更行为，固定原版案例未覆盖并发原地改写的一致性 | D-17 规定检测到修改/截断即终止，重试不跨版本拼接；原有裸 Range 兼容保留，带 If-Range 的续传按可靠验证器匹配，新增 N-20 独立验证 |

除上表及 R-N07 已确认的新行为外，不擅自改变原版断言语义。后续发现差异时补充 AD 记录、对应 C 案例及理由；涉及新的产品取舍再确认，不能删掉失败案例。完整兼容报告必须列出 AD 调整，不能表述为所有原 JS 测试无需修改即可运行。

### 配置归一化

CLI、MoonBit 库和 C ABI 在同一配置层完成解析、默认值、类型转换、别名及交叉校验。CLI 参数覆盖环境变量，环境变量覆盖默认值；不会把一个布尔开关后面的服务根目录吞成开关值。

| 项 | 默认/兼容规则 |
|---|---|
| root | Server/CLI 优先当前目录下存在的 `public`，否则当前目录；位置参数指定 root，核心中间件支持显式 root |
| port / address | 8080；绑定可用双栈地址，系统不支持 IPv6 时使用 IPv4；端口 0 返回实际绑定端口 |
| 目录选项 | autoIndex/showDir/showDotfiles=true，dirOverrides404=false；CLI 的 `-d` 表示目录列表，不能沿用旧 README 将它解释为 root |
| cache / extension | Server cache=3600 秒，-1 归一化为 `no-cache, no-store, must-revalidate`；核心支持字符串及每请求函数；defaultExt=html |
| MIME / ETag | 未知类型 application/octet-stream；weakEtags/weakCompare 默认 true；允许注册 MIME 映射及读取 .types |
| 策略 | Basic Auth、CORS、COOP、PNA、robots、代理、TLS 默认关闭；Host 默认允许所有 |
| idle timeout | `idle_timeout_ms=120000`；CLI `-t 0` 禁用空闲超时，库毫秒值不得乘 1000 两次；其他解析/资源限额不随之关闭 |
| 新功能 | base_url=/；fallback=None；I/O 默认 platform；零拷贝优先自动选择，不支持时有界降级 |

配置错误包含未知选项、缺失参数、非法数值/URI、CRLF、MIME 文件不存在、证书/密钥不可用和 D-04 的冲突。配置/资源预检完成前不监听；CLI 向 stderr 输出可操作错误并退出 1，库返回 `ConfigError`。网卡展示、打开浏览器及日志属于 CLI 适配，不进入静态引擎。

## D-02 包职责与依赖方向

以下为计划包职责，尚未创建源码目录。公开具体类型由 facade 或非 internal 公共包拥有，internal 类型不得泄露到 `.mbti` 或 ABI。

```mermaid
flowchart TD
  CLI[CLI] --> Server[公共 server 包 / Server]
  MB[MoonBit 库与中间件] --> Engine[根公共包 / StaticEngine]
  C[C ABI / C 与 Python / Rust 宿主] --> Engine
  C --> Server
  Node[Node-API 插件] --> C
  Server --> Engine
  Engine --> Core[公共 core / 配置与路径规则 / 缓存与 Range / 渲染]
  Wasm[wasm-gc 与宿主 I/O 适配] --> Core
  Server --> Protocol[HTTP 解析与响应编码]
  Server --> Policy[代理 / WebSocket / TLS 适配]
  Engine --> Static[Native 文件解析 / 安全打开 / 目录扫描]
  Engine --> Runtime[基础调度 / 工作队列 / 计时器]
  Server --> Loop[连接状态机 / 网络 I/O]
  Loop --> Runtime
  Static --> IO[平台文件与事件接口 / C 桥接]
  Runtime --> IO
  Policy --> Loop
  Loop --> IO
  IO --> Linux[epoll + sendfile / 实验 io_uring]
  IO --> Mac[kqueue + sendfile]
  IO --> Win[IOCP + TransmitFile]
```

| 包/子系统 | 职责与边界 |
|---|---|
| 根公共包 | Native StaticEngine、静态响应/配置/错误及文档，重导出 core 的共享类型；不引入 CLI、Node-API 或完整 TLS/代理依赖 |
| 公共 core 包 | Native/wasm-gc 共用的请求、元数据、纯配置/路由/缓存/Range/渲染决策；不依赖 Native I/O，类型由此包拥有 |
| 公共 server 包 | 完整 Server、监听/TLS/代理/WebSocket 编排，依赖根静态引擎；调用者显式选择引入 |
| CLI 包 | 参数/环境、帮助/版本、地址日志、信号、浏览器启动、进程退出 |
| internal/http、config、policy | HTTP/1.0、HTTP/1.1 解析/编码，选项别名，认证/头/代理决策；不直接调用平台系统接口 |
| internal/static、listing | Native 根目录边界、文件和目录扫描；调用公共 core 的 MIME/缓存/Range/渲染规则，输出带文件 lease 的响应计划 |
| internal/runtime、platform | slab、缓冲池、队列、计时器、I/O 操作及 C native-stub；基础文件/调度与网络/TLS 分包，根静态 API 不强制链接 TLS；C 不实现整套业务路由 |
| ffi 导出包 | 稳定 C 接口与内部 MoonBit 对象桥接，产物隔离于 CLI 入口 |

依赖单向向下；图中的平台 I/O 由 Native 编排层调用，core 只接收/返回数据和操作意图，不反向导入它。测试可以注入时钟、文件元数据及 I/O 完成事件。早期功能验证允许内部测试驱动使用现有 async；生产数据面遵守 D-05，所有公开使用方式共用业务逻辑。Mooncakes 的三个公共入口见 D-14；wasm-gc 不经根 Native 包进入 core。

## D-03 请求处理与兼容静态语义

请求上下文区分原始 URL、原始 query、归一化路径、去除挂载前缀后的相对路径。内部索引/扩展名/回退查找只改变候选文件，保留原 method、请求头与 URL。

处理顺序：HTTP 报文边界验证 → 日志钩子 → Basic Auth → Host → CORS/PNA/COOP/自定义头 → robots → 显式规则代理/全量代理 → 静态引擎 → 兜底代理或页面回退/错误委托。代理和页面回退的配置互斥，不能运行时猜测优先级。显式代理匹配原始 URL，保留原版按配置顺序首个匹配规则及 pathRewrite 行为；BaseURL 限制本地静态挂载，不对显式代理做隐式前缀剥离。

### 协议与静态表示

- HTTP 增量解析支持分段到达、keep-alive 和有序流水线响应。重复/冲突 Content-Length、TE/CL 歧义、头名/值中的非法控制字符、超长请求拒绝并关闭，不能将下一请求误当正文。初始限额：请求行 8 KiB、头总量 16 KiB、头数量 100；请求缓冲按需申请。请求正文转发采用有界流，静态拒绝方法后须安全处理未读正文或关闭连接。
- URL 百分号编码只解码一次；校验整 URL 编码合法性以覆盖 `/?%`，合法编码的 query 控制字符不当作文件名。路径 NUL、越界分隔符和 Windows 特殊路径形态拒绝；query 保留原表示用于安全的重定向和目录导航。
- 根目录采用已验证目录句柄锚定。规范化后按组件比较，禁止 `/root-other` 字符串前缀绕过；符号链接/reparse point 可在根内解析，越界必须拒绝。Linux 可用 openat2 的约束，其他平台逐组件打开/最终句柄校验；不能仅靠 `realpath` 后再按旧路径打开而留下竞态。
- 先选择实际文件表示，再以同一打开文件句柄的元数据生成长度、修改时间和 ETag，传输也使用该句柄。文件变更检测、中断和重试契约见 D-17；不因有人下载而要求文件写入者等待。Brotli 优先 gzip；gzip 校验魔数；未协商/未启用压缩时发送原文件。显式 .gz/.br 与 forceContentEncoding 按 C007/CC 案例保留区别，不进行动态压缩。
- 文本 BOM/meta 字符集嗅探最多读取前 1024 字节，覆盖 UTF-8、ISO-8859-6、Shift_JIS fixtures；不整文件复制或转换内容。预压缩字节不按文本嗅探。MIME/charset 及转义精确值由迁移案例固定。
- 保留强/弱 ETag、weakCompare 和 If-Modified-Since 组合行为；非法/溢出日期作为缓存未命中。Range 支持原版裸 `3-5` 及标准 `bytes=3-5`，终点截断、越界/NaN/倒置 416 与错误正文按 C004。兼容模式保留 GET 的 Range 优先于条件缓存的顺序；额外形式不无声改变原有行为。
- HEAD 使用 GET 对应状态和头，任何表示与 Range/回退均不写正文；304 同样无正文。自定义 404 保持错误状态，即使正文来自文件；直接请求真实 `404.html` 或扩展名补全命中则是普通 200。

### 目录与错误委托

无页面回退时保留原版的目录/404 优先级，包括默认情况下自定义 404 可能优先于无 index 的目录列表；dirOverrides404 开启后使用相应列表；showDir 与 autoIndex 均关闭时不做无效补斜杠重定向。CC 与 C016 是这组行为的验收依据，不能用“目录总先于 404”简化旧模式。

新页面回退模式采用 D-04 的显式查找顺序。ENOTDIR/ENOENT 是未命中；权限失败、认证失败、路径越界及内部错误是不同错误类型，不能降级为 SPA 成功页。`handleError=false` 将普通未命中作为 `Next`，错误作为结构化错误交给宿主；不提前提交状态、响应头或正文。独立 Server 的最终处理器才把它们转换为 HTTP 响应。

## D-04 BaseURL、SPA 与单文件回退

### 参数与配置冲突

base_url 是 URL 路径前缀；输入 `app`、`/app`、`/app/` 归一化为 `/app`，根保留 `/`。不接受完整 URL、query、fragment、NUL、点段或反斜杠；不将它当作磁盘 root。配置中的非 ASCII 字符允许，URL 输出时按路径组件编码。

| 输入/组合 | 归一化结果或启动行为 |
|---|---|
| 无新参数 | base_url=/，fallback=None，保留原版静态模式 |
| `--base-url /app` 或 `--base-dir app` | 同一个挂载字段；请求 `/app/file` 映射 root/file |
| 同时设置 base-url/base-dir | 归一化值相同允许，不同返回 ConfigError |
| `--spa` | fallback=File(index.html)；布尔参数，不消费后续 root |
| `--try-files site/shell.html` | fallback=File(site/shell.html)；单个 root 相对文件路径 |
| spa 与 try-files 同时设置 | ConfigError，即使指向同一文件也不允许 |
| 页面回退与 proxy / proxy-all / proxy-config | 任一代理模式启用即 ConfigError，包含非空规则代理；指定空 proxy-config 也作为显式代理配置拒绝 |
| proxy-all 无 proxy | ConfigError；proxy 缺 http/https scheme、非法端口同样拒绝 |
| try-files 无值/空值/目录/绝对路径/越界路径 | ConfigError；不支持 `$uri`、`$uri/`、`=404` 或多候选语法 |
| 后端配置 | `--io-backend platform` 默认；`auto`、`epoll`、`kqueue`、`iocp`、`io_uring` 见 D-05 |

配置对象中的 `spa=true` 与任何 `try_files` 值互斥；spa=false 不启用回退。proxyOptions/websocket 只是选项而非独立路由，没有有效 target 时不注册 upgrade；独立指定无意义 proxyOptions 返回配置错误。校验在 CLI、Server、StaticEngine 和 C ABI 共享路径执行；核心中间件构造不接受代理配置，应显式报错而非忽略。

### 请求契约

1. 已通过鉴权和路径安全验证的本地请求，按完整路径组件匹配 BaseURL。`/app` 与 `/app/...` 匹配，`/application` 不匹配；挂载外独立静态响应为 403 空正文，宿主委托模式返回 Forbidden。前缀不约束显式代理路由，见 D-03。
2. 去除挂载前缀后依次尝试实际文件/预压缩表示、无扩展名补全、目录补斜杠、启用的 index 和目录列表。页面回退模式将自定义 404 的渲染延后，因此已有可展示目录优先；合法目录重定向保留 BaseURL 和 query。
3. 只有最终未命中的 GET/HEAD 使用回退文件；不检查 Accept、扩展名或 `/api` 名称。POST/PUT 等不进入回退；CORS 预检仍由前置策略处理。
4. 回退文件相对于 root，与请求子目录无关；内部查找一次，不改浏览器 URL，不重定向、不再次剥离 BaseURL，也不递归触发回退。仍使用文件的 MIME、缓存/Range 和协商表示；正常 GET 为 200，HEAD 无正文。
5. 启动时验证回退文件为根内可读普通文件；运行中每次打开重新验证边界。文件删除为最终 404，不再尝试回退或自定义 404；权限变更为 403，其他 I/O 故障按错误处理。已经安全打开的文件允许按句柄完成响应，后续请求再发现删除。

示例：`root=dist, base_url=/app, --spa` 时，`/app/users/42?tab=a` 内部读取 dist/index.html；`/app/missing.js` 也读取该文件；`/users/42` 为 403；已有 `/app/assets/main.js` 仍发送真实 JS。BaseURL 不重写首页中 `/assets/main.js`，前端构建需设置自己的资源基址。

## D-05 无栈运行时、平台 I/O 与资源生命周期

### 后端契约

以显式操作记录表示 Accept、Read、Write、FileTransfer、FileRead、Stat/Open、Timer、Cancel，完成结果区分完成字节数、WouldBlock、EOF、取消和系统错误。连接 ID 与操作 ID 均带 generation，防止 fd/slab 槽复用后迟到事件写入新连接。上层不依赖 readiness 或 completion 模型差异。

| 平台 | 默认后端 | 文件内核传输 | 异步与降级要求 |
|---|---|---|---|
| Linux | epoll | sendfile，偏移/长度独立于共享文件位置 | 非阻塞 socket；EAGAIN 等待写就绪；文件系统不支持时切换有界 read/write |
| macOS | kqueue | Darwin sendfile | 错误和实际已发送字节同时检查，短写推进偏移；不套用 Linux 调用签名 |
| Windows | IOCP | Overlapped TransmitFile | AcceptEx/异步收发，取消后等待完成包；大于单次 API 长度的文件分段传输 |
| Linux 实验 | io_uring | 按能力使用文件操作/传输组合 | 可运行实现、取消与失败注入；不能把普通异步 send 称为文件零拷贝 |

`platform` 选择当前平台稳定默认。Linux `auto` 在已编入实验功能且探测成功时可选 io_uring，否则 epoll；其他平台 auto 等价 platform。显式指定不属于本平台的后端、未编入的 io_uring 或被内核/沙箱禁止的 io_uring，监听前失败。auto 降级只发生在启动探测阶段；在途操作失败不能无声切换后端而重发数据。

实验后端至少完成监听/接收、收发、文件读取、计时/取消，执行共同协议测试；能力表记录内核版本、探测到的 opcode 和实际传输路径。multishot、registered buffers、SEND_ZC 等分别探测，只在缓冲生命周期和取消测试通过后开启，不作为所有内核的共同能力。默认稳定后端不因实验功能加入而改变。

### 连接状态与调度

```mermaid
stateDiagram-v2
  [*] --> Accepted
  Accepted --> ReadingHeaders
  ReadingHeaders --> Resolving: 请求完整
  Resolving --> WritingHeaders: 文件或错误响应就绪
  Resolving --> Proxying: 代理命中
  WritingHeaders --> SendingFile: 内核文件传输
  WritingHeaders --> Streaming: TLS或动态内容
  WritingHeaders --> Idle: HEAD或无正文
  SendingFile --> Idle: 发送完成
  Streaming --> Idle: 发送完成
  Proxying --> Tunnel: WebSocket升级成功
  Proxying --> Idle: HTTP响应完成
  Idle --> ReadingHeaders: keep-alive
  Idle --> Closing: Connection close或超时
  ReadingHeaders --> Closing: 协议错误或超时
  Resolving --> Closing: 取消或断连
  SendingFile --> Closing: 取消或故障
  Streaming --> Closing: 取消或故障
  Proxying --> Closing: 取消或故障
  Tunnel --> Closing: 断连或超时
  Closing --> Draining: 撤销兴趣并取消在途操作
  Draining --> Closed: 完成事件与引用已清空
  Closed --> [*]
```

先保证单进程高效利用 I/O，状态机不为每个连接创建线程或独立栈。控制块保持紧凑，缓冲、TLS 状态、目录条目和原生操作记录按需申请并计入资源管理。库在内部管理 owner 调度上下文与有界工作队列；宿主无需手动驱动。

多核作为可选实验：可先让有界 C 工作队列处理独立阻塞操作，进一步尝试单进程内隔离的调度分片。必须先验证 runtime 初始化、线程安全、对象隔离与关闭行为；不跨线程共享未经验证的 MoonBit 托管对象，不把多核或多进程 worker 设为首轮前置条件，也不改变默认公共 API。

使用按需 slab 与缓冲池；空闲连接不常驻完整请求/响应缓冲。流输出设高低水位，达到高水位暂停生产/上游读取，降至低水位再恢复。全局缓冲预算和连接上限可配置，预算不足时暂停 accept/分配或返回明确过载结果，禁止无界排队；具体内部块大小由实现验证固化，不作为性能承诺。

调度以有限事件批次和单连接字节预算轮转，防止大文件或巨目录独占循环。以单调时钟维护时间轮/计时器索引，不对所有连接逐轮扫描；通过慢客户端和混合请求验证公平性，不要求宿主反复调用非阻塞 poll。

文件 open/stat/readdir、DNS、可能阻塞的文件读取进入有界原生工作队列；工作线程只操作 C 拥有的数据，不并发进入 MoonBit runtime。非阻塞 socket 不保证冷文件 sendfile 不阻塞：需要文件预取/工作队列隔离可能阻塞的文件操作，测试冷缓存时循环延迟；不能仅测热页缓存就承诺磁盘全异步。每个文件传输同一时刻最多一个在途操作，完成后才续传或取消。

### 传输与清理不变量

- 发送头完成后才能发送正文；短写按实际字节数推进，EINTR 重试，EAGAIN 不重发已完成部分。文件区间使用检查溢出的 64 位 offset/length，覆盖大文件、空文件和 Range。
- TLS 和动态内容使用有界缓冲。TLS WANT_READ/WANT_WRITE 纳入相同调度；一般 TLS 路径不承诺内核零拷贝。代理正文双向背压，WebSocket 升级后透传字节及半关闭，不做无需求的消息解码。
- 客户端断连后撤销 socket 事件、取消文件/上游操作、停止目录生产。取消请求不等于完成；IOCP/io_uring 的缓冲与操作记录必须活到最终完成通知。一个操作只能终结一次。
- 句柄按创建者释放；同一响应持有文件 lease，C 或 MoonBit finalizer 只作兜底，关闭由库自动取消并排空。按 D-17 检测到文件原地修改或截断时立即终止响应，不补零、不切换新句柄续传、不再发送第二个状态行。
- 优雅停止先停止接受连接，在 5 秒默认宽限期内完成已有响应，随后取消并排空；SIGINT/SIGTERM/Windows 控制事件只发停止信号，不在异步信号处理器中进入 MoonBit或进行复杂清理。

## D-06 目录渲染

目录扫描分三步：有界获取条目及元数据 → 目录/文件分类和稳定排序 → 生成转义后的 HTML。压缩伴生文件通过名称集合 O(N) 匹配，排序为 O(N log N)，不能宣传整个排序目录是 O(N)。保留原版目录优先、文件名排序、权限/大小/时间列、图标、点文件选项、query 继承和压缩文件展示语义。

复用带容量提示的 StringBuilder，以写入/流式插值取代逐行拼接临时字符串。字符串输出与 UTF-8 编码采用有界分块，允许一个条目跨块而不截断编码；块消费完即归还缓冲，避免整页的 String → Bytes 双份常驻。排序需要的条目元数据计入资源预算。

元数据任务并发有界，不能随条目数量增长无界启动任务。条目排序存储受全局预算约束：响应尚未提交时预算不足返回 503；提交后不可恢复失败则终止流并清理，不能继续返回损坏 HTML。文件在扫描间消失按原版容错分类处理，目录页的名称和 href 分别做 HTML 与 URL 编码，query 中 `&` 的实体和 `+` 的 URL 转义按 C022/C023 固定。

CSS/图标作为编译期资源随产物嵌入并记录来源许可。静态引擎可返回流式目录响应，CLI 与 C ABI 使用同一渲染器；保持高效实现，不缓存永不过期的整页来代替正确渲染。

## D-07 MoonBit API 与 C ABI

### MoonBit 公共契约

以下为待实现公共语义，具体签名由 T-002/T-015 固化到公共包与生成 `.mbti`，不宣称是当前标准库 API。默认由库托管生命周期，只有两种使用方式：完整服务由宿主传配置并启动/停止；嵌入静态引擎由宿主提交请求、消费异步响应并接入已有 HTTP 框架。pump/run/poll 是内部机制，不进入默认公开接口，也不要求宿主自行等待/唤醒调度器。

| 类型/能力 | 输入与输出 |
|---|---|
| Server | 公共 server 子包拥有；异步 start(config) 在验证且监听就绪后完成并返回实际地址；异步 stop/close 自动停止接受连接、排空及回收，宿主不驱动循环 |
| StaticEngine | 根目录/静态策略与请求；创建后自动管理解析/读取/计时/取消，异步 handle 返回结果，不创建监听 socket |
| Request | method、原始 target、重复头列表及取消信号；静态 GET/HEAD 不要求缓冲完整正文 |
| HandleResult | 异步完成后为 `Handled(Response)`、`Next` 或 `Error(ServerError)`；内部等待不会冒充 Next |
| Response | 状态、头列表和 Empty/Bytes/FileRegion/Stream；默认使用异步有界正文读取，FileRegion 是引擎内部拥有的安全 lease，不把路径或裸句柄交给宿主重新打开/自行驱动传输 |
| CachePolicy | 秒数、完整指令字符串或每请求函数；MoonBit 函数在其所属合法运行上下文执行，错误不得跨 ABI 逃逸 |
| ServerError | 配置、非法请求、禁止、未命中、I/O、上游、超时、取消、预算不足等分类，附可公开上下文 |

Response 在交给传输层前保持未提交，宿主才能实现 middleware fallthrough。库负责文件读取与内部异步，宿主框架负责自己的 socket/TLS 写出，并通过按需读取表达背压；正文异常必须让宿主中止响应，不能伪装 EOF。完整 Server 可在库内使用文件内核传输。默认 API 不暴露裸文件句柄，未来若增加高级传输接口须另写生命周期契约。

纯 MoonBit 消费在应用的合法 MoonBit 异步上下文中由库管理任务；正常 async 调用/等待结果不等于手动驱动事件循环。不能把宿主托管对象直接迁入另一 native runtime 线程。T-002/T-015 必须验证该接入方式，不能把适用于 C 宿主的线程方案直接套用到 MoonBit 宿主。动态 cache 和错误委托保留；C 最小版本只接收声明式配置。

close 一经调用即拒绝新操作，库自动完成停止、取消和排空；调用方可以异步等待 close 结果，但无需循环检查状态。close 完成后无该实例的在途 I/O 或业务回调；未消费正文变为已关闭，已交给宿主的不可变数据有效至其释放。一个实例关闭不终止其他实例。适配器提供显式 close/作用域释放，不能仅依赖 finalizer 时机。

### C ABI v1

2026-09-28 实施修订（R-N06/R-N09/R-N14，T-020/T-021/T-028）：采用增量 ABI 1.1，保留 v1.0 的五个导出、错误码和 Node 同步服务入口。新增 engine/operation/response/chunk 托管异步接口；Thin/Full 共享桥接及单 owner，独立通知线程执行回调。请求和配置在接纳前复制，配置在 owner 用 MoonBit JSON/UTF-8 解码；拒绝无通知，接纳恰好一次通知。关闭控制不受业务队列满影响，关闭通知排在此前业务回调之后；已交付 C chunk 在释放前仍有效。C ABI 构建单独隔离 async 信号桥，CLI 保持原行为。D-11 构建/符号清单相应扩展。

实施细则见 [ABI 1.1](async-abi-1.1.md)：D-07 的宿主线程 release 在 closing 状态等待关闭及通知返回，最后实例还 join 通知线程，作为动态卸载屏障；回调中的 release 不等待。D-11 仅在独立 ABI build tree 编译 async 0.21.3 的受控 integration 源码，保留原接口并核查生成 C 无 exit，不修改依赖缓存。D-12 的 Node 正常完成使用非阻塞 TSFN；worker 销毁可能提前终结 TSFN，finalizer 必须等待 native 最终通知，晚通知不得调用已终结的 TSFN。环境清理在宿主侧完成 native 释放屏障后解除 async cleanup hook，不依赖 JS 或额外通知通道，退出排空可等待系统任务自然结束。npm 支持范围限定本轮验收的 Node 22/24，其他版本及 Bun/Deno 另验。N-13/N-14/N-19/N-21 增加关闭/卸载、通知竞态与失败重启验证。请求头归一化由 ABI 与 HTTP framing 共用，拒绝重复 Authorization 和非法控制字符，Cookie 重复值使用分号；对应兼容域之外的歧义输入不静默覆盖。

D-12 同步修订：Node 新增异步 createEngine、handle、close 及 createMiddleware(engine)，正文为有界 Readable，支持 AbortSignal、逐 napi_env 清理；首版复制 chunk 为 Buffer 后释放 C 数据。原 createServer/stop 保留。C/Python 框架示例分别采用固定 libevent 2.1.12-stable 与 asyncio/ctypes、ASGI/FastAPI/Uvicorn；示例显式启用 handle_error=false 和 cache_control=no-cache。验收 Node 22/24 和三平台，不在本次发布 registry。

导出名统一 `hs_*`，使用 C calling convention，Windows 显式导出、POSIX 限制可见符号；不暴露生成 C 的内部符号。`hs_abi_version()` 返回 major/minor；不透明句柄包含 engine、server、operation、response、chunk。配置使用 UTF-8 JSON 指针加长度，入口复制后由库验证；JSON 中无宿主回调/代码。此次修订替换尚未发布的轮询式草案，T-020 冻结前统一采用托管异步 ABI。

请求与元数据边界使用固定宽度整数及长度明确的 UTF-8 span，重复头为数组。对外结构带 `struct_size` 与 ABI major；不传 MoonBit String/Bytes/闭包/GC 指针，不能假定 C `long` 或 `bool` 的跨平台大小。64 位文件偏移与长度固定为 uint64_t；不可表示到平台 API 的值返回错误。

| 接口族 | 契约 |
|---|---|
| engine_create_async / engine_close_async / engine_release | 自动创建及驱动引擎，close 自动取消排空并通知结果；release 释放外部句柄引用，不替代 close |
| submit_async | 复制请求，返回操作引用；完成通知携带 Handled/Next/错误，宿主不轮询 |
| operation_cancel / operation_release | cancel 提交取消，最终完成通知仍恰好一次；release 仅释放调用方引用，在途内部引用由库保持至终结 |
| response_meta / response_read_async / response_release | 元数据借用至 response_release；按需异步读取返回 chunk、EOF 或错误，每响应最多一个未完成读取，释放响应会停止未完成正文生产 |
| chunk_data / chunk_release | chunk 指针/长度在 release 前有效；由库分配及释放，宿主不得 free，不借用调用方缓冲跨异步调用 |
| server_start_async / server_stop_async / server_release | 启动完成通知保证已验证且监听就绪，停止自动排空；宿主仅配置、启动、停止，不接管监听或循环 |
| error_copy | 将错误码与诊断文本复制到调用方缓冲；长度可查询，不要求宿主调用 free 释放库内存 |

错误分类包括 CONFIG、INVALID_ARGUMENT、IO、UPSTREAM、TIMEOUT、CANCELLED、FILE_CHANGED、CLOSED、LIMIT、BUSY、ABI_MISMATCH；ACCEPTED/NEXT/EOF 是正常结果。BUSY 可表示对同一响应重复提交并行读取，不能要求宿主靠重试 BUSY 来完成关闭。数值及确切头文件由 T-020 冻结；之后兼容项只追加，破坏变更提升 major。库内捕获可恢复错误，避免外部输入走入 panic。

Native C ABI 由库创建并管理内部 owner 线程，同一 runtime 的托管对象只在其合法上下文访问。公共入口通过 C 拥有的线程安全队列、句柄引用和唤醒机制接收不同宿主线程的命令；宿主无需了解 owner 身份，C 工作线程不直接进入 MoonBit。队列接纳后即由库推进；close 与提交竞态以接纳顺序确定，关闭后新提交返回 CLOSED。

异步入口明确区分“拒绝接纳、不会回调”与“已接纳、恰好一次最终回调”。回调及 user_data 保持至最终通知；库在独立于 I/O owner 的内部通知上下文调用 C 回调，不在公共入口内内联调用。回调应只完成轻量通知/排队，可提交新的异步命令，不得同步等待其自身关闭或阻塞通知线程。语言适配器将结果安全转交 Node/Python/MoonBit 的合法上下文，回调不暴露托管对象。

销毁顺序为发起 close/stop → 库自动停止、取消并排空 I/O/已接纳业务通知 → 发出最终关闭通知 → 宿主释放仍持有的 operation/response/chunk/实例句柄 → 最后一个实例关闭时库自动回收内部运行任务/线程。关闭通知后不再回调该实例，其他实例继续工作。缓冲和句柄外部引用未释放前不得卸载动态库；在关闭回调尚未返回时也不得卸载。C/Python 示例覆盖上述顺序，无手动调度循环；Python ctypes 回调只转交结果，资源释放不依赖 Python GC。

宿主通过异步正文接口接入自己的 HTTP 框架，嵌入 Node/Python 等不自动保证端到端零拷贝。最小 ABI 不包含任意宿主 socket 所有权接管；内部 poll/pump、文件句柄和内核操作保持私有。D-12 的 Node 适配将库完成通知映射为 Promise/流，D-14 的 MoonBit 消费直接调用公共包。

## D-08 构建、TLS 与分发

生产服务器编译后端为 Native；wasm-gc 只在 D-13 的实验范围内支持。初始共同发布矩阵为 Linux x86_64、macOS arm64、Windows x86_64；三平台最终能力和验收同等，允许按 D-16 先完成 Windows 本机阶段，再迁入 GitHub Actions。现有 CI 标签/产物名不能证明实际 runner 架构，实施时须固定并记录 OS/CPU。新增架构须补充相同验证，不能仅交叉编译成功就标为可用。

| 产物 | 功能和依赖合同 |
|---|---|
| 精简 CLI | 静态 HTTP、缓存/Range/预压缩、目录、安全策略、BaseURL/回退；裁去 TLS、代理和 WebSocket，相关参数报“此构建不支持”，不能静默忽略 |
| 完整 CLI | 包含全部兼容能力、TLS/HTTP(S) 代理/WebSocket；完整兼容验收只对该形态声明 |
| C 动态库 | 相同静态引擎及声明式 Server 配置；区分 thin（不含 TLS/代理功能及 MbedTLS C 源，产物 hs_thin.dll / libhs_thin.so）与 full（集成 MbedTLS TLS 与代理，产物 hs_full.dll / libhs_full.so）；生成独立动态库产物，不把 CLI main 链入库；运行时对象和分配释放留在库内 |
| C 静态库 | `.a`/MSVC `.lib` 与同版 C 头文件、runtime/传递依赖清单；区分 thin（不含 TLS/代理功能及 MbedTLS C 源，产物 hs_thin_static.lib / libhs_thin.a）与 full（集成 TLS 与代理，产物 hs_full_static.lib / libhs_full.a）；与动态库相同 hs_* ABI，见 D-11 |
| Node 包 | `.node` 静态链接引擎，附 JS/TypeScript 适配；按 OS/架构/libc 分发，不要求额外引擎动态库，见 D-12 |
| wasm-gc | 实验 `.wasm`、宿主接口/适配与运行示例；需要 WasmGC 宿主，不属于无运行时单机 Native 产物 |
| Mooncakes 模块 | `unmbt/http-server-mbt` 可发布源码与必要资源；静态 API、完整 server、可移植 core 分包，独立模块可引入，见 D-14 |
| Linux 静态包 | musl、MoonBit Native runtime 与第三方依赖一同链接，无 PT_INTERP/DT_NEEDED；不得在首次 TLS/DNS 时动态加载额外库 |
| macOS 独立包 | 允许系统 libSystem 等框架；第三方 TLS/runtime 随构建链接，不依赖 Homebrew 或用户安装动态库 |
| Windows 独立包 | CRT 策略避免要求用户安装额外 redistributable；仅依赖目标系统自带 DLL；DLL 与宿主不能跨 CRT 交叉 free |
| Docker thin/full | 分别封装精简/完整 Linux 静态 CLI；默认 Distroless static nonroot 基础层，保留 scratch 变体；功能、标签与验收见 D-15 |

TLS 选用源码 vendor 的 MbedTLS 4.2.0（含 TF-PSA-Crypto 1.2.0 子模块，Apache-2.0/GPL-2.0 双许可、采用 Apache-2.0），T-002/T-012 固定补丁版本、tarball SHA-256、最小化构建配置和许可证，并验证三平台可链接性；不继承当前 async Unix 动态加载 OpenSSL 的实现，也不要求用户安装任何 TLS 运行库。版本 5 变更理由（替代原 OpenSSL 3 决策，经用户 2026-09-13 确认）：源码随包经 moon native-stub 直接编译，无预编译产物与外部 `-l` 链接依赖（实测依赖包声明的 cc-link-flags 不传播到最终链接，moonbitlang/moon#1595）；PSA Crypto 为唯一加密 API 且 RNG 由 PSA 托管，无需 entropy/ctr_drbg 接线；组件更小、嵌入与三平台静态分发更可控。引入方式为 `scripts/maintenance/vendor_tls.mbtx` 可复现引入：固定下载 URL 与 SHA-256（`2bed9d713b4668f76553b097e72b8aa30bc8f112a940d7ae228d524bbde6ffea`），提取 TLS/X.509/PSA 源码树（排除 net_sockets 等），对 `mbedtls_config.h` 追加托管 `#undef` 覆盖（禁用 NET/TIMING/FS_IO/ITS 文件/密钥存储/NV seed 等），证书过期检查所需 `MBEDTLS_HAVE_TIME_DATE` 保留；PSA `crypto_config.h` 的最小化裁剪由测试守护逐步收紧。socket 系统调用不进 C 层：TLS 经 `mbedtls_ssl_set_bio` 自定义回调桥接到 async 事件循环，WANT_READ/WANT_WRITE 映射为异步等待，PSA 初始化在进程内幂等执行一次。TLS 握手、证书/私钥/passphrase、上游 SNI、主机名与证书校验纳入测试；`secure=false` 仅在显式配置时关闭上游验证。

完整包内嵌有来源/版本记录的信任根 bundle，支持显式 CA 配置覆盖；证书、私钥和站点文件属于部署数据，不是语言运行时依赖。精简包不携带 TLS 信任根。静态 Linux 的 DNS/localhost 与 IPv6 行为在最小环境实测，不能用“链接成功”证明无运行依赖。

MoonBit 版本、C 编译器、目标 triple、TLS 与资源哈希、链接选项、strip/LTO 状态均记录到构建清单。现有 CI 先由 T-032 扩展基础矩阵，再由 T-025 完成全部门槛；README/发布声明由 T-022/T-025 更新，本次不改工作流。Linux 使用 readelf/ldd 等检查依赖，macOS 使用 otool，Windows 使用 PE import 检查；动态库允许操作系统加载器，但不以可执行文件的全静态规则错误验收 `.so`。

## D-09 高性能原则与历史编号

保证高性能，以单进程高效 I/O、按需分配、有界队列、背压和高效集合/渲染算法落实。多核仅作可选实验，默认公共 API 保持托管生命周期。本轮不设量化性能目标，不要求专项基准、性能报告工作流或新增指标端点。

下列编号及 T-024 自版本 4 起撤出当前范围，仅保留追踪，不再构成功能完成或发布门槛。原有依赖清单、资源正确释放、实际内核传输和公平性验证仍分别由 D-08、N-05/N-06/N-08/N-19 承担。

| 历史 ID | 状态 |
|---|---|
| P-01 产物基准 | 已撤出当前范围，保留编号 |
| P-02 启动基准 | 已撤出当前范围，保留编号 |
| P-03 内存基准 | 已撤出当前范围，保留编号 |
| P-04 连接规模基准 | 已撤出当前范围，保留编号 |
| P-05 目录基准 | 已撤出当前范围，保留编号 |
| P-06 传输基准 | 已撤出当前范围，保留编号 |

## D-10 测试分层、追踪与交付证据

所有 C001～C042 源文件及其子案例映射位于 [tasks 的迁移矩阵](tasks.md#compatibility)。共享 fixtures 使用 CC/CE 编号；计数按“源文件、逻辑案例、目标平台实例”分别报告，42 是文件数而非测试数量。每个目标测试名或注释包含源案例 ID；原版正文与头字段断言使用等价字节/文本断言，eol 归一化只用在原测试已有的地方，压缩文件不转码。

层次标记：U=纯函数/配置测试，H=真实 Native HTTP，M=无监听宿主中间件，L=CLI 子进程，F=C ABI 外部进程，S=系统/生命周期；P 只保留为历史基准层。三平台为 A；仅 POSIX 特殊文件名为 X；IPv6、symlink、权限等能力缺失需逐项记录，不能跳过整个功能域。CI 应具备验证各平台必需能力的执行器。

### 新增契约测试组

| 组 ID | 场景及必须验证的结果 | 需求 / 任务 |
|---|---|---|
| N-01 | BaseURL 独立、根/子路径、中文/空格、组件边界、别名等值/冲突、query/重定向、挂载外 403、代理不隐式剥前缀 | R-N07 / T-019 |
| N-02 | spa/try-files 各自及与 BaseURL 组合；GET/HEAD、Accept 缺省/非 HTML、缺失 JS/API、真实文件/扩展名/目录优先、内部一次回退、自定义 404 优先级变化 | R-N07 / T-019 |
| N-03 | spa+try-files、各代理组合、空/越界/不可读回退文件；CLI 退出 1 且端口无监听，库/ABI ConfigError；运行中删除为最终 404、权限变更为 403 | R-N07、R-SAFE / T-003、T-019、T-020 |
| N-04 | 单/双编码 traversal、根目录前缀碰撞、symlink/reparse 竞态、Windows 盘符/UNC/ADS、NUL、CRLF/XSS；不暴露 root 外数据，错误不进入回退 | R-SAFE / T-004、T-005、T-010 |
| N-05 | partial read/write、EINTR/EAGAIN、64 位偏移、大文件/截断、Range、HEAD+Range、TLS降级、慢接收；字节无重复/缺失，缓冲有界；T-031 先验证 Windows 明文子集，T-017 完成三平台全部适用场景 | R-N01 / T-031、T-017 |
| N-06 | 资源限额、背压、公平性、超时、半关闭、取消晚完成、generation 复用、内部停止排空、FD/handle/内存回收 | R-N03、R-N04、R-SAFE / T-016 |
| N-07 | io_uring 真实可用、未编入、ENOSYS/EPERM/opcode 缺失、auto 降级、显式强制失败、在途取消；跑共同 H/S 测试 | R-N04 / T-023 |
| N-08 | 巨目录排序/压缩匹配/转义、条目消失、输出跨块、多字节字符、慢客户端/中途断连、预算耗尽，无整页双份缓冲 | R-N05 / T-018 |
| N-09 | ABI major/struct_size、UTF-8 与嵌入 NUL、输入复制、元数据/chunk 有效期、并发入口、接纳与回调次数、取消自动排空、重复创建/销毁、卸载边界、C/Python 一致 | R-N06、R-N14 / T-020、T-021 |
| N-10 | 三平台干净环境 CLI、TLS/DNS 无第三方运行库、Linux 静态检查、scratch 非 root/只读数据/SIGTERM、DLL 无 CLI main | R-N02 / T-012、T-022 |
| N-11 | HTTP 分片报文、TE/CL 歧义、限额、keep-alive、流水线顺序、HEAD/304 无正文、拒绝方法时未读正文隔离 | R-SAFE / T-004、T-016 |
| N-12 | HTTPS 握手与 passphrase、证书错误、secure=false 显式例外、代理双向背压、有效端口上游断连及 WebSocket 半关闭不杀主进程 | R-COMPAT、R-SAFE / T-012、T-013、T-014 |
| N-13 | 静态库被独立 C/Rust 程序链接、执行及关闭；同 ABI 与动态库结果一致，传递依赖齐全、无 CLI main/重复 runtime、PIC 可供 .node 使用，MSVC 静态 .lib 与 import library 区分 | R-N08 / T-027 |
| N-14 | Node 导入、Promise/流式正文/Next、背压/AbortSignal、空闲主循环响应、多 napi_env/Worker 清理、重复实例/关闭、支持 Node 版本及各平台预构建命中/不支持目标报错 | R-N09 / T-028 |
| N-15 | wasm-gc 真实构建/装载、宿主能力缺失、异步完成/取消竞态、目录多块与文件 token 回收；共享配置/路由/缓存/Range/渲染案例对照 Native，未支持能力明确报错 | R-N10 / T-029 |
| N-16 | 独立 MoonBit 消费模块从候选包/已发布 registry 引入；公共类型/方法可用、StaticEngine 无监听和 CLI 副作用、GET/HEAD/Range/目录/Next/BaseURL/SPA，native-stub/资源齐全，core 的 wasm-gc 导入不拉入 Native I/O | R-N11 / T-030 |
| N-17 | Distroless/scratch × thin/full 的功能矩阵、镜像内 CLI 哈希、非 root/只读挂载、无 shell 启动、外部 HTTP 就绪探测、SIGTERM 排空、错误配置、full TLS/代理/WebSocket、thin 拒绝裁去功能；分别报告基础层/镜像体积 | R-N12、R-N02 / T-022、T-025 |
| N-18 | GitHub Actions 三平台真实构建/运行/打包和消费验证、原版及迁移分母、失败 job 阻止发布、缺失 artifact/必需测试阻止完成、正确 runner 架构、干净缓存可复现；本机阶段与最终三平台结果分开 | R-N13 / T-031、T-032、T-025、T-026 |
| N-19 | 两种托管模式均不手动推进循环；启动就绪/预检失败、请求异步完成/背压、跨线程命令、停止与提交竞态、关闭自动排空、多实例隔离、无关闭后回调；MoonBit/C/Node/Python 与 wasm-gc 适配的各自上下文合法 | R-N14 / T-002、T-015、T-016、T-020、T-021、T-028～T-030 |
| N-20 | 下载期间原地同长度改写/增长/截断、路径替换/删除、Range/预压缩/TLS、检测迟到与在途取消；FILE_CHANGED 不作 EOF、写入不等待下载、自动重试丢弃旧内容并从头请求、If-Range 不跨版本拼接、元数据缓存失效 | R-N15 / T-033 |
| N-21 | HTTP 随机分片/非法报文、模型事件调度、短写/故障/取消与完成乱序、generation 复用、文件变更及关闭回调竞态；固定种子可复现、语料最小化、ASan/平台检查及三平台回归 | R-N16、R-SAFE / T-034、T-025 |

实现任务完成证据包含：R/D/T/C/N/P 编号、提交、目标平台/构建形态、完整命令、成功/失败/跳过数及原因、相关日志/报告位置。MoonBit 修改运行 `moon check --target native`、相关 `moon test --target native`，最后 `moon info --target native` 与 `moon fmt` 并审查接口变化；FFI/传输增加 ASan/UBSan 或对应平台可用的内存/句柄检查，缺少工具须记录覆盖缺口。

纯文档阶段只验证链接、需求和任务引用、矩阵覆盖、未完成状态及契约一致性，不运行会修改源码/接口的命令。后续正式发布按形态验证适用 C/N 测试、三平台 Native 资源/分发和各宿主消费；完整 Native 包继续承担全量兼容，io_uring/wasm-gc 明确标实验。撤出的历史 P/T 计划不影响当前验收分母。

## D-11 静态库与 Native 导出前置条件

此次查阅的 [MoonBit 官方导出说明](https://docs.moonbitlang.com/en/latest/language/ffi.html#export-functions)指出 Native 尚不能直接将 `foreign_library` 输出为可链接库，包含共享库。此为在线文档能力说明；本地工具链版本须在 T-002 实测。`extern "c"` 的调用能力、C 源码存在和 hs_* 符号设计均不能单独证明库产物可用。

T-002 验证路径为：固定支持 C 生成的工具链/编译模式 → 导出桥接入口与 runtime 初始化 → 将生成 C/native-stub/runtime 编译为对象 → 外部归档为静态库或链接为动态库。自动化使用 `.mbtx` 驱动编译器/archiver；不手改生成 C，不以易变内部符号作为用户 ABI。若固定工具链无法可靠保留入口或初始化 runtime，记录证据并将库/Node 相关任务置为阻塞，其他独立工作继续；不能用未验证 shell 链接配方宣告完成。

同一探针还须验证 D-07 的托管启动/关闭：库内部 owner 的创建与初始化、跨线程 C 命令队列、完成通知、自动排空及多实例引用。C ABI 静态/动态库与 MoonBit 直接消费分别验证；不把宿主已有 runtime 的托管值迁到库新建线程。无法实现托管时记录阻塞并修正内部方案，不能改成要求用户手动轮询来通过验收。

正式静态产物与动态库共用 C 头文件（`c_abi/include/http_server.h`）、hs_* 版本、错误码及 D-07 所有权。动态库与静态库均提供 thin 与 full 双版本：
- **thin 版本**：基于 `c_abi/thin`，仅包含纯静态 HTTP 服务，不含 TLS/代理功能及 MbedTLS C 依赖；Windows 产物为动态库 `hs_thin.dll`（配套 import library `hs_thin.lib`）与静态归档 `hs_thin_static.lib`；dumpbin 审计验证静态归档中 0 `mbedtls_*` / `psa_*` 符号。平台 runtime 的通用系统库不计入该功能边界。
- **full 版本**：基于 `c_abi/full`，集成 MbedTLS TLS 传输层与反向代理能力；Windows 产物为动态库 `hs_full.dll`（配套 import library `hs_full.lib`）与静态归档 `hs_full_static.lib`。

构建流水线通过纯 MoonBit 脚本 `scripts/build/build_cabi.mbtx` 驱动：
1. 编译 `c_abi/thin` 与 `c_abi/full` 产出目标 `.obj` 对象文件并按排除规则暂存（过滤测试对象与无关包）。
2. **符号隔离与导出控制**：MoonBit 编译器会在对象文件的 `.drectve` 段注入 `#pragma comment(linker, "/EXPORT:...")` 指令，导致 `link.exe /DLL` 默认泄露内部运行时函数与 CLI `main`；构建脚本通过 `llvm-objcopy --remove-section=.drectve --remove-section=.voltbl --remove-section=.gfids` 预先清洗对象文件，并配合 MSVC 模块定义文件（`hs_thin.def`、`hs_full.def`）白名单强制约束，确保动态库严格仅导出 5 项公共 `hs_*` 符号（`hs_abi_version`, `hs_server_start`, `hs_server_stop`, `hs_server_destroy`, `hs_error_copy`），严禁暴露任何内部符号或 `main`。
3. **静态库与导入库隔离**：Windows MSVC 的静态归档命名为 `hs_*_static.lib`，与动态库生成的 import library `hs_*.lib` 明确区分，避免调用方误将导入库当作静态库链接。
4. **独立消费者验收**：在 `tests/consumers/c/` 下建立独立的 C 消费者测试程序（`test_dynamic_thin.c`, `test_static_thin.c`, `test_dynamic_full.c`, `test_static_full.c`），经由 MSVC `cl.exe` 分别独立编译链接并运行，验证 ABI 版本读取、服务启动/停止/销毁与 TLS 预检拦截。Rust 消费通过 C ABI 与 Cargo 链接配置，不输出依赖 Rust 编译器私有 ABI 的 `.rlib`；Rust 官方的[原生库链接规则](https://doc.rust-lang.org/reference/items/external-blocks.html#linking-modifiers-bundle)是消费侧参考。

静态分发包包含引擎 archive、必要 runtime 对象及随包依赖 archives、同版头文件、target triple/CRT/PIC/构建特性/许可证与传递链接清单。可以是明确清单中的多个 archive，不承诺将一切塞入一个 .a；支持静态链接进 `.node`/其他共享对象的构建须包含适用的 PIC，不能仅把非 PIC 的 CLI 对象归档。D-08 的 MbedTLS/TF-PSA-Crypto 以源码随包编译，其对象随 full 引擎 archive 一并归档，不引入独立的预编译 TLS archive 条目；许可证与源码哈希进传递依赖清单。

运行时初始化只能由桥接的受控入口执行，多个 engine 共享同一份已链接 runtime；静态与动态两种加载路径不能把对象相互传递。隐藏/隔离内部符号，避免宿主已有 MoonBit runtime 或其他 addon 引入第二份同名实现。库不携带 CLI main，不安装进程信号处理器或调用 exit；最终应用是否完全静态由其全部依赖及链接参数决定。N-13 必须在干净 C/Rust 消费项目验证，而非只检查 archive 中有符号。

## D-12 Node-API 插件与 npm 适配

关系为 `JS/TypeScript API → Node-API .node → 静态链接 hs_* 引擎`。适配层使用 C Node-API，不增加一套 Rust 引擎实现或直接依赖 V8 私有接口。Node-API 的[ABI 稳定性](https://nodejs.org/api/n-api.html)覆盖支持该 API 版本的 Node，不覆盖 OS/CPU/libc 差异；初始验收 Node 22/24 LTS，目标 Node-API v8，T-028 验证用到的每项 API 均在该版本内。

包提供 `createEngine(config)`、异步 `engine.handle(request)`、`engine.close()` 和可选的 Connect/Express 风格 middleware 适配；这是待实现 API 合同。handle 返回 Promise：成功为状态/头/可拉取正文，未命中为显式 Next，错误拒绝 Promise。正文用 Node Readable/AsyncIterable 按需读取；HEAD 无正文，取消接受 AbortSignal，middleware 在 Next 前不得提交响应。基础 Node 支持范围是嵌入静态引擎，不默认接管宿主 TLS/socket 或承诺发送零拷贝。

addon 调用 D-07 的托管异步 hs_* 接口，不另建一条线程自行调用引擎 poll/run；内部 owner、工作队列和唤醒由引擎库管理。JS 线程提交请求后立即交还 Node，库完成回调通过 Node-API thread-safe 通知映射到 Promise/Readable；释放 chunk 后库才继续有界生产，取消和正文异常映射为流失败。不能将 MoonBit runtime 随机迁移到 libuv worker，也不能直接从库通知线程调用普通 JS API。

按 napi_env 隔离请求/句柄，包括 worker_threads；一个 environment 关闭不能销毁其他 environment 仍使用的共享 runtime。适配器的异步清理钩子调用库 close 并等待关闭通知，自动排空本 environment 的工作；销毁前撤销通知目标并释放引用，禁止回调已销毁 environment。未完成请求维持必要事件循环引用，空闲无监听引擎不应永久阻止退出；engine.close() 返回关闭完成的 Promise。N-14/N-19 覆盖这些语义，不以一次 require 成功代表支持。

npm 包包含 JS/类型声明、平台预构建选择和缺失目标诊断；Linux glibc/musl 区分，Node 通常使用 glibc 的产物不能以 musl CLI 直接替代。预构建 `.node` 静态包含引擎和需要的依赖，用户不必另装引擎 `.so`/`.dll`；无匹配产物时明确报错并给出源码构建路径，不静默下载执行未知构建脚本。包名/版本在实际发布时核实 registry 归属；本次不执行 npm 发布。Bun/Deno 不因声明兼容 Node-API 就自动获得支持承诺。

## D-13 实验性 wasm-gc 共享引擎

2026-10-13 验收补记：提交 `8fb666c19165f28f5a1dfc6b4138dd234c7ed49a` 的三平台 Node 22/24 候选与汇总检查已通过，T-029 按下述已确认实验范围完成；[证据](wasm-node-20261013.md)和[使用指南](wasm-node-guide.zh.md)分别记录可验证结果与运行方法。实验边界及其他任务门槛保持不变。

2026-10-13 T-029 实施修订（用户确认）：Node 22.21.1/24.10.0 示例使用受信部署目录，拒绝 symlink/junction（含根路径组件），目录结构由部署者控制，不承诺抵御恶意并发目录替换；不冒充 D-03 Native 目录句柄锚定。文件内容可以更新，仍执行 D-17 检测、中断与排空。共享同步决策机提出带继续步骤的文件操作，Native/Wasm 适配器自动完成，不导入 wasm-gc 未实现的 async event loop。Node 暴露 createEngine/handle/close、Readable 和 AbortSignal；操作与文件 token 独立于 GC 管理，64 位元数据无损传递。默认块大小及预算复用 core，默认监听 127.0.0.1:8080，不加载 .node。TLS/代理/云部署/registry 发布不属于此分项；N-15/N-19/N-20 与三平台 Node 22/24 验收，缺远程证据时总任务不勾选。

公开 core 包只包含可移植请求/元数据/选项、路径与表示决策、缓存/Range 和目录渲染。Native 编排与 wasm-gc 适配均调用它；不能维护第二套有不同 BaseURL/SPA/安全语义的引擎。Native 根包和 server 包保持 Native-only，单独检查/构建 core 的 wasm-gc，不要求所有包执行 `--target all`。

宿主通过能力接口提供受限根目录的 open/stat/read/list/close、单调时钟与取消；以 operation ID 提交操作，以完成记录推进状态机，读取必须有界，迟到完成不可复用旧 ID。文件表示为不透明 host token＋64 位 offset/length，由宿主管理，不能跨边界泄漏 Native fd、MoonBit GC 对象布局或把内存地址当稳定 token。输入字符串/字节的编码、复制和借用在适配层声明，未清理 operation/文件 token 时不能释放对应实例。

这些 operation/完成入口属于随引擎交付的宿主适配器内部机制。应用只创建引擎、提交请求、消费异步正文和关闭；适配器通过宿主已有异步机制自动提交完成、计时和取消，不要求应用手动 pump/poll。WasmGC 的宿主事件调度与 Native 内部线程不同，但使用体验同样托管；文件 token 附带 D-17 的身份/变更检测能力，所需能力缺失须明确拒绝相应文件服务，不能静默忽略一致性。

宿主负责真正的文件根边界、symlink/权限及授权验证，core 负责 URL/候选路径规则；核心纯字符串检查不能取代文件系统安全。当前 async 在 wasm-gc 上选用了未实现的 event-loop 路径，见本地依赖的 `src/internal/event_loop/moon.pkg` 与 `unimplemented.mbt`，因此不将其直接作为宿主实现，也不将 WASI 或普通 wasm 支持等同于 wasm-gc 支持。

| 能力 | wasm-gc 实验范围 |
|---|---|
| 配置/路由/BaseURL/SPA、MIME/缓存/Range、目录渲染 | 与 Native 共用语义，按提供元数据/字节运行适用 U 测试 |
| 文件读取与请求响应 | 由宿主受限文件接口和有界正文流完成；Node 宿主示例使用真实文件，内存 fixture 宿主用于确定性测试 |
| TCP 监听、TLS、HTTP/WebSocket 代理、进程信号 | 不属于实验核心；如由宿主实现必须明确归属，不计算为 wasm-gc 已实现完整原版服务器 |
| sendfile/IOCP/io_uring、无运行时独立二进制 | 不适用；不通过命名宿主调用来宣称 Wasm 内部零拷贝 |

交付必须有可运行 `.wasm` 和宿主适配示例，不只是编译空函数。初始宿主为同一 Node 22/24 测试矩阵中的 WasmGC runtime，启动验证 GC 能力与必需 imports；缺失时清晰报错，不落入 abort 或静默换后端。该示例不加载 Native `.node`，以证明实验路径本身可用；浏览器宿主不在初始验收范围。GC 由宿主管理不表示零分配，异步关闭仍须释放文件 token 和未完成操作。

## D-14 Mooncakes 包与外部 MoonBit 消费

沿用本地 `moon.mod` 的模块名 `unmbt/http-server-mbt`；当前未验证该版本已在 Mooncakes 发布，也没有可消费源码，下面均为待实现入口。模块使用当前 `moon.mod`/`moon.pkg` 格式，公开包边界固定为：

| 导入路径 | 后端与用途 |
|---|---|
| `unmbt/http-server-mbt` | Native 静态文件库：StaticEngine、文件/流式 Response、配置与错误；作为其他 MoonBit HTTP 框架的静态处理器，不强制监听 |
| `unmbt/http-server-mbt/server` | Native 完整 Server：按需引入监听、TLS、代理和 WebSocket，与静态库分离 |
| `unmbt/http-server-mbt/core` | Native/wasm-gc 可移植规则与共享公共类型，供宿主适配与纯函数使用 |

普通消费流程为发行后通过 `moon add unmbt/http-server-mbt` 添加依赖，在调用者 `moon.pkg` 导入公共包；静态模式创建引擎、异步 handle/read 并接入框架，服务模式导入 server 后只传配置 start/stop。两者均由库管理事件循环任务和关闭排空，应用不手动调度；纯 core 仍可作普通纯函数使用。示例必须由独立模块编译运行，不能只在仓库内部通过相对路径自测。该命令非当前发布状态；先前通过本地 `moon add --help`/`moon publish --help` 核实命令能力。

共享 Request、元数据与纯决策类型由公共 core 拥有；根包可重导出这些类型，Native 文件 lease/流式 Response 由根包拥有，Server 由 server 包拥有。不能从 internal 包重导出具体类型后假定外部方法解析可用。提供经过编译的 README.mbt.md/文档示例和 `.mbti`，包含无监听静态处理、Next 中间件衔接、GET/HEAD/Range、目录、BaseURL/SPA 及显式关闭。

引入根静态库不得启动监听、打印 CLI 横幅、读取 CLI 参数、安装全局信号或依赖 npm/.node/预编译 C ABI 库；直接使用 MoonBit 包及所需 native-stub。完整 Server 的 TLS/代理依赖不得被根静态包强制拉入构建。导入 core 的 wasm-gc 不得拉入 Native-only I/O 或未实现 abort。

发布包需包含公开源码、moon.pkg、native-stub/头文件、必需嵌入资源、许可证及离线可取得的固定构建依赖；排除旧 `_build/`、`target/`、本地参考仓库和 Node 产物。公共 `.mbti`、模块版本、依赖约束、readme/repository/license 与包后端矩阵一致，修复当前空 repository 字段时使用实际仓库地址，不编造 URL。

T-030 用干净临时消费模块验证候选包内容，避免工作区缓存或未打包文件掩盖缺失资源；实际发行后再从 registry 按固定版本拉取重复验证。候选包可构建、已发布、发布后可拉取是三个不同结果。本次只建立规范，不执行 `moon publish`；后续公共 API/包路径破坏变更必须有版本与迁移说明，不能覆盖已发布版本。Native 支持与 wasm-gc 实验范围分别写入包文档。

## D-15 Docker thin/full 与 Distroless

镜像功能档位与 CLI 构建档位一一对应，初始容器目标为 `linux/amd64`。默认基础层使用官方 [Distroless](https://github.com/GoogleContainerTools/distroless) static nonroot 系列，实施时核实可用发行版并固定 tag、digest 和许可证；不在规范中假定一个未验证的镜像版本。两个档位均保留 scratch 变体，以继续满足最小镜像交付。Distroless 不自带业务功能，也不替代静态链接检查。

| 功能档位 | 默认镜像标签约定 | scratch 变体 | 内容与验收 |
|---|---|---|---|
| thin | `thin`、`<version>-thin` | `thin-scratch`、`<version>-thin-scratch` | 精简 CLI：静态 HTTP、缓存/Range/预压缩、目录、安全、BaseURL/回退；TLS、代理、WebSocket 参数明确报不支持 |
| full | `full`、`<version>-full` | `full-scratch`、`<version>-full-scratch` | 完整 CLI：全部原版兼容能力及新增路由，包含静态 TLS 依赖与 D-08 信任根策略 |

标签前的镜像仓库地址在实施时按真实项目归属配置，不编造 registry；版本标签对应固定提交与内容 digest，移动标签只指向已验证版本。同档位在两种基础层使用同一已验收 Linux 静态 CLI，核对文件哈希，不为缩小镜像私自裁剪 full。基础镜像自带证书不改变 full 内嵌信任根和显式 CA 覆盖规则；thin 不链接 TLS，即使基础层包含 CA 数据也不会启用 TLS。

采用多阶段构建或等价的已校验 artifact 装配，最终层只含所需 CLI、资源和基础层文件，不携带编译器、包管理器、Node/Python 或构建缓存。两种基础层均使用数值 UID/GID 65532、默认端口 8080、exec 形式 ENTRYPOINT，站点 root 与证书/密钥只读挂载，日志写 stdout/stderr；无挂载且无有效 root 时按配置契约清楚失败。容器可在只读根文件系统运行，需要临时写入的功能必须声明有界 tmpfs 用途，不能隐式写站点目录。

就绪和健康检查由外部 HTTP 驱动或编排器完成，不能依赖镜像内存在 shell/curl；SIGTERM 发给作为 PID 1 的 CLI 并按超时排空退出。N-17 在 Linux Actions runner 实际启动四种组合，验证 GET/HEAD/Range、目录/BaseURL/回退、非 root 文件权限、配置错误及关闭；full 另跑适用的 TLS、代理、WebSocket 行为，thin 跑裁剪拒绝测试。容器网络/文件系统不支持某条内核传输路径时须记录实际降级；Docker 镜像测试不代替 macOS/Windows Native 测试。

构建清单包含源码提交、CLI 哈希、基础层 digest、架构、功能档位和实际 artifact 信息，不设镜像或 CLI 体积目标。推送和发布门槛由 D-16 工作流实现，候选镜像可运行与已推送到 registry 分开记录。

## D-16 Windows 本机起步与 GitHub Actions

2026-10-13 CI 工具链漂移修复（T-025/T-029）：所有 Actions 安装入口同时固定 toolchain 和 core 为 `0.10.14+7d59c7ec9`（对应 Moon `0.1.20260920`）。安装器的发行版本与 `moon version` 的日期版本不同，不能直接将日期版本用作下载目录；候选脚本的版本门槛保持。工具链升级仍需单独验证，不随安装器的 `latest` 漂移。

2026-10-23 工具链升级与 CI 修复（T-020/T-025/T-032）：按用户要求活动工具链升级至 Moon `0.1.20261021` / moonc `0.10.17+093cb8f9c`。修复 Linux/macOS C ABI 构建中 embedded_thread_pool 与 embedded_signal 缺失新运行时符号（`moonbit_rt_make_job`、`moonbit_rt_leave_cancellable_region` 等 5 项符号及配套信号桩）导致的链接错误；为 `hustcer/setup-moonbit` 配置 `GITHUB_TOKEN` 防止 Nushell 下载遇到 GitHub API 未鉴权频率限制；`validate_candidate.mbtx` 与维护文档同步更新。

2026-10-22 工具链升级记录（T-023/T-036/T-037）：当前本机与活动 Actions 配置统一使用 toolchain/core `0.10.16+b1a0e846e`，对应 Moon `0.1.20261020`、moonrun `0.1.20261020`。`validate_candidate.mbtx` 的门槛、Wasm 示例和维护文档同步更新；此前验证记录保留原工具链版本，不改写历史证据。

同日回归修复：`Json(value)` 替代新工具链弃用的 `.to_json()`；`resolve_path` 继续返回可匹配的 `Result`，以局部 `#warnings("-result_error_return")` 记录其有意的普通数据错误契约；候选 Native 测试顺序执行以隔离共享 owner 预算，编译仍可并行；Native sanitizer 探针补齐后端选择参数；C ABI 链接清单补充 `pathcch.lib`，并在 Linux/macOS staging 中只嵌入一次 thread pool。首个失败候选 run 39778473013 的三平台错误均指向 `build_docker.mbtx` 的弃用调用，修复后的 Actions 结果另行记录。

2026-09-28 版本一致性修订（R-N02/R-N11/R-N13，T-025/T-030，N-18）：`moon.mod` 是项目发行版本的唯一输入。`gen_version.mbtx --sync` 同步 CLI 生成源码、npm 主包/三平台包及其精确可选依赖、MoonBit 消费示例；`--check` 只读校验并在漂移时失败。CLI 构建和干净消费从同一解析器取得当前版本，不能固定旧版本断言。三平台候选检查在构建前执行此校验及版本升级回归；候选清单携带版本，汇总和发行同时核对版本、提交，发行 tag 必须为 `v<moon.mod version>`。既有完整发行任务和能力门槛保持有效。

同日按用户确认沿用 `moon-bump` 发版入口：`bump.config.json` 指定根 `moon.mod`、CLI 生成版本及四个 npm 清单；工具先替换这些静态版本，再调用 `prepare_release.mbtx` 同步派生文件、只读校验及 Native 类型检查，成功后才由工具提交和打 tag。独立消费模块的 `moon.mod` 不加入 bump 文件列表，避免把它自己的 `0.0.0` 误改为项目发行版本；它的依赖由生成器同步。能动态读取的构建/消费/候选检查继续读取根模块；无需在每次发版时手工维护脚本常量。这里的提交/tag/push 准备不替代正式发行 job 和 registry 发布门槛。

开发先后与最终支持矩阵分开管理。Windows 本机使用与 CI 相同的 `.mbtx` 驱动，后续复用代码与 fixtures；不能维护只用于性能演示的独立服务器。阶段里程碑为：

1. **Windows 原版基线**：T-001 固定源码/依赖/fixtures 并真实运行原版；42 文件均登记，平台不适用及 AD 已知上游断言缺陷保留原结果和解释，不通过改参考仓库获得绿色结果。
2. **Windows Native 静态传输**：完成 T-002 的 Windows Native 必需探针及 T-003～T-008 的相应静态核心，T-031 先接入最小 IOCP 状态机与 TransmitFile；普通文件、Range、预压缩、GET/HEAD、慢客户端、断连取消必须有字节及系统调用证据。此阶段无需等待 TLS、代理、其他平台或 C ABI 库导出可行性全部完成。
3. **Actions 基础矩阵**：T-032 在 Windows 阶段后扩展现有 `.github/workflows/ci.yml`，将基线、共享核心、最小 Native 探针迁入 Linux x86_64、macOS arm64、Windows x86_64 的真实 runner；补齐 T-002 剩余平台验证并逐项接入新功能。T-032 不等待 T-016/T-017 全平台完成，避免把 CI 留到最后。
4. **Actions 完整交付**：T-016/T-017 承接 Windows 实现并完成三平台生产运行时/传输，T-025 汇总完整兼容、分发和消费验证；所有适用必需检查通过后 T-026 才能作最终交付结论。

含多平台/多能力的前置任务允许分项交付：记录 `任务 ID + 平台 + 能力 + 验证证据`，依赖者仅使用已验证分项；总任务在全部验收前保持未勾选。Windows 本机验证不要求等到三平台完成才开发下一个独立功能，Linux/macOS 未运行也不能标记通过。Windows 中的 IOCP 基础调度及 TransmitFile 实现直接成为 T-016/T-017 的交付输入，后续补齐完整生命周期和 TLS 降级验收。

下列均须落实为 GitHub Actions job/workflow，不只是 README 中的手工命令；具体拆分可复用现有 ci.yml，按职责新增打包、发布和模糊测试工作流：

| 工作流职责 | 执行范围与产物 | 必需验证 |
|---|---|---|
| 原版基线与迁移兼容 | 三平台；固定原版结果、42 文件的 C/CC/CE 迁移明细和 AD/跳过原因 | 原版已知缺陷单列；完整 Native 适用迁移案例全部通过，不静默减少分母 |
| Native 检查和资源安全 | 三平台；共享单元/HTTP/CLI/中间件、TLS/代理/WebSocket、安全/取消/背压、平台 I/O | `moon check`、`moon test --target native`，接口生成/格式差异检查；ASan/UBSan 或平台适用内存/句柄检查、sendfile/TransmitFile 实际路径 |
| Native 构建与消费 | 三平台；thin/full CLI、静态/动态库、C/Python/Rust 示例、Node 22/24 预构建与 Mooncakes 候选包 | release 产物在对应 OS/CPU 实际运行；ELF/Mach-O/PE 依赖检查、静态链接、ABI/生命周期和干净外部消费 |
| Linux Docker | Linux runner；Distroless/scratch × thin/full 镜像、digest/体积/资源报告 | N-17；对实际待发布镜像运行测试，不把只构建 Dockerfile 当作通过 |
| 实验后端 | Linux io_uring 可用/受限场景；三平台 Node 宿主的 wasm-gc 适用测试 | N-07/N-15；可用路径真实执行，受限路径验证降级/错误，不以未实现或空测试通过 |
| 状态机故障注入/模糊测试 | 三平台 PR 回放固定语料与有界随机用例，手动触发更长探索，保留种子/最小复现/错误日志 | N-21；协议及生命周期不变量、关闭/文件变更/取消竞态通过；测试超时、崩溃及 sanitizer 错误按失败记录 |
| 发行汇总 | 三平台候选产物、Linux 镜像及 npm/Mooncakes 包清单、哈希和运行链接 | 同一源码提交、依赖与功能清单一致；必需 job、测试或 artifact 缺失/失败则阻止发布 |

PR、目标分支 push 和 workflow_dispatch 运行适用检查并上传报告/候选产物；版本 tag 的发行工作流依赖同一提交全部必需验证。验证 job 不承担 registry 推送；发行 job 才拥有所需发布权限。发布后以固定版本或 digest 拉取消费并保留结果，候选包测试与公开发布是不同证据。早期 CI 可以标注尚未实现任务，但不能使用 continue-on-error、无条件 skip 或汇总成功将其伪装成完整兼容。

runner 的实际 OS/CPU、MoonBit/C/Node/Rust/Python 版本、依赖锁定、构建 profile 与源码提交均入报告；macOS arm64 需要相符的 runner，不能仅靠产物命名。缓存按工具链/目标/依赖/profile 隔离，并有无缓存消费验证；从固定来源取得参考资产，不依赖本机被忽略目录。io_uring 超出托管 runner 能力时，workflow 支持满足条件的专用 runner；保留能力缺口，不将降级路径结果冒充可用路径。

GitHub Actions YAML 与 Dockerfile 是工作流/构建声明格式，允许编写；循环、结果解析、测试和打包驱动逻辑仍使用 `.mbtx`，本机与 Actions 调用同一入口。已有工作流和安装步骤按需调整，不能因新增规范自动重写无关内容。本次仅编写这些契约，不创建 Dockerfile、不修改 `.github/`，也不触发远程构建或发布。

## D-17 下载期间文件变更与重新下载

每次下载绑定安全打开的文件 lease、文件身份、选定表示、初始长度及版本观察信息；整个响应不重新按路径打开文件续传。检测到该打开文件被原地修改、增长或截断，立即标记 FILE_CHANGED、停止提交新的传输/读取并取消在途操作，按平台完成协议自动排空后释放。未提交响应时返回结构化错误，独立 Server 映射为 409；已提交 HTTP/1.x 响应时关闭连接，不发送第二个状态或正常结束标记。框架适配器销毁/中止正文流，不能把错误当成 EOF。

该契约不要求文件写入者查询下载状态、等待读者结束、保留历史副本或使用发布版本协调机制。下载端不主动持有拒绝写入的锁；Windows 打开共享标志应允许写入/替换所需的合法共享方式，并实测并发写入，外部工具自身的权限/锁限制不由服务器改变。路径被原子替换或删除但旧句柄内容保持完整时，旧响应仍绑定该句柄，新请求重新解析当前路径；不引入整站快照或热发布管理功能。

变更检测结合句柄身份、长度、平台变更信息与必要的监听，在提交头、每次有界传输推进及最终正常结束前检查；预压缩响应检查选定压缩文件本身。检测需与 I/O 事件一起受控调度，缓存的元数据/验证器在已知变更后失效。单次 stat、mtime 或文件监听不是不可变快照，通知可能延迟或合并，内核已发送字节无法撤回；承诺是发现变化后立即停止，而非保证发现之前绝不发送变更字节。测试分别覆盖真实文件行为和确定性注入，不能仅靠时间戳相同断言文件未变。

重新请求重新打开、校验并选择完整表示。支持自动重试的客户端适配器收到 FILE_CHANGED 后必须先中断并丢弃旧响应，再从偏移 0 重新请求；禁止把新响应拼到已接收的旧内容。服务器不能强迫通用浏览器自动重试，未启用自动重试的客户端只应向上层报告失败。普通 Range 请求仍保留 C004 等兼容行为，单独的 Range 不携带旧版本信息；客户端续传应携带 If-Range，只有可靠强验证器匹配当前表示才返回相应区间，否则返回完整 200，弱或无法可靠确认的验证器视为不匹配。不能把仅由时间/长度推得的标签当作可证明内容相同的强验证器，也不能声称可以控制任意客户端自行拼接数据。

检测变更后，即使当前块恰好达到原 Content-Length，也不能主动发送成功完成通知；适配器报告失败。HEAD、缓存条件响应和未启动正文的路径不创建下载进度；仍需在响应决策时使用有效元数据。N-20 覆盖明文内核传输、TLS 缓冲、静态库流、C/Node/Python 及 wasm-gc 文件宿主，取消/关闭竞态遵循 D-07，不要求写入方配合。

## D-18 状态机故障注入与模糊测试

协议与业务状态机提供可注入的 I/O、时钟、文件变化和完成事件接口；生产仍调用真实平台后端，测试用可复现调度器重放事件。模型依据公开状态和所有权不变量编写，不从实现自动复制预期。故障点包括短读/短写、EINTR/EAGAIN、磁盘/网络错误、队列满、文件变化、取消晚完成、句柄槽复用、宿主响应释放、启动失败及关闭和提交并发。

共同不变量：一次已接纳操作恰好一个最终完成、拒绝接纳无回调；关闭完成后无业务回调；取消后的资源只在最终完成后回收；旧 generation 不污染新连接；同一响应不重复或跳过字节；FILE_CHANGED 不成为成功 EOF；Next 前不提交输出；失败路径也回收句柄、缓冲及回调引用。针对不遵守前置条件的外部输入，返回定义错误，不依靠 panic 处理。

模糊测试包含 HTTP 字节流与随机分片、头部/URL/Range 边界、配置组合、状态机事件序列及 C ABI 合法生命周期内的边界输入。只在原版有定义的行为域作差分对照，AD 差异和新增契约由独立断言验证，不能把原版缺陷当作目标。真实平台测试补充 IOCP/epoll/kqueue、io_uring 可用环境及异步宿主关闭，模拟事件测试不能替代全部系统调用验证。

保存输入语料、种子、调度事件、工具链/平台和最小复现；对失败案例最小化后加入固定回归集。PR 在三平台回放固定语料并运行有界探索，workflow_dispatch 可运行更长探索；运行预算只控制测试资源，不是产品性能指标。ASan/UBSan 或平台适用检查与模糊测试结合，超时/死锁、崩溃、泄漏及断言失败必须报失败，不把无法运行记录为通过。驱动和语料管理使用 `.mbtx`；底层可调用适用的编译器模糊测试工具。

预检资源回归使用 `tests/resources/preflight` 独立 Native 测试进程，包内资源探针互斥串行，避免同进程其他服务测试的句柄干扰。预热后逐次确认 `InvalidTls` 且启动回调未执行，要求操作后进程句柄数不高于操作前（零增长容差）；句柄减少不判作泄漏。保留 CI 的 `244 → 243` 回归样本，并以真实文件句柄的保留/释放验证探针能够拒绝增长、接受回落。该检查验证隔离操作的净增长，不能将进程总数解释为逐对象所有权证明；N-21 的其他生命周期及 sanitizer 检查仍保留。

## D-19 CLI 启动横幅与停止提示

CLI 在监听成功后按基线 `0d3b7bb` 的 `bin/http-server` listen 回调还原启动横幅：Starting up 行（黄色标签 + 青色根目录，显示层把默认根 `.` 写作原版的 `./`，D-01 规范化不变；启用 TLS 时首行追加黄色 ` through` + 青色 ` https`）、版本行、settings 块（COOP、CORS、Private Network Access、Cache、Connection Timeout、Directory Listings、AutoIndex、Serve GZIP Files、Serve Brotli Files、Default File Extension、Base directory，黄色标签；启用值青色、禁用/关闭值红色）、可选 Additional Headers 块（制表符缩进，黄色键 + 青色值）、Available on 地址列表（启用 TLS 时展示 `https://`，未启用展示 `http://`；无色协议与 IP + 绿色端口 + BaseURL 后缀；非回环 IPv4 按枚举顺序在前，127.0.0.1 最后对齐原版 Windows 枚举顺序）、无色的 `Hit CTRL-C to stop the server` 及尾部空行（请求日志间距）。settings 数值全部读取生效配置：Cache `-1` 显示 disabled，`idle_timeout_ms` 按整秒换算、0 显示 disabled，Default File Extension 按 D-01 默认显示 html（原版 CLI 默认 none，此差异随 D-01 记录）；原版 `argv.d`/`argv.i` 的原始真值判断在显式传参时显示反转（原版缺陷），本项目按 `show_dir`/`auto_index` 生效值显示 visible/not visible。IPv6 地址不展示：服务器绑定 IPv4 通配地址，展示 IPv6 会给出不可达链接。COOP/CORS/PNA 启用时显示 true 或自定义头值。网卡展示、横幅与停止提示属于 CLI 适配（D-01），静态引擎不打印。

颜色开关近似原版 chalk/supports-color 语义：`FORCE_COLOR`（非 `0`/`false`）优先强制开启，其次非空 `NO_COLOR` 或 `TERM=dumb` 关闭，否则要求 stdout 为 TTY；TTY 检测由 native stub `http_server_cli_is_stdout_tty` 提供（POSIX `isatty(1)`，Windows `_isatty` 并对控制台启用 `ENABLE_VIRTUAL_TERMINAL_PROCESSING` 使 ANSI 转义在传统 conhost 可渲染）。ANSI 序列按 chalk 的 `\x1b[3xm ... \x1b[39m` 包裹各片段；非 TTY（重定向、管道、CI 捕获）输出纯文本，字节与原版禁色输出一致。silent 模式抑制横幅与停止提示，对齐原版空 logger；此前 silent 下动作回调立即返回导致服务器随即退出，属缺陷，现横幅可静默而服务持续运行。

终止信号对齐原版 SIGINT/SIGTERM handler：`moonbitlang/async` 的全局取消信号（默认含 SIGINT/SIGTERM/SIGHUP/SIGBREAK）把终止转为主任务取消，取消路径打印红色 `http-server stopped.`（silent 时静默）后以退出码 0 结束，`with_server_at` 仍走停止排空；普通错误路径维持 stderr + 退出码 1。请求级访问日志（原版 `[GET] /path` 行）不属于本设计，仍由日志钩子任务承载。

## D-20 Thin / Full 依赖边界与持续审计

关联 R-N17 / T-035；六项问题见 [architecture-review](architecture-review.md)。Thin CLI / C ABI 依赖 `server/plain`；Full 依赖 `full` → `server` 与 `tls`。两条路径共用 core、根静态引擎、内核传输和 HTTP framing。共享包不得反向导入 `async/http`、`async/websocket`、`async/tls` 或 Full。CLI 已将 `first_value`、整数、端口、缓存和 Basic Auth 解析原语抽到无 Full/TLS 依赖的 `cmd/common`；两个入口保留本地包装以兼容现有白盒测试。banner、颜色、IP 枚举、完整命令规格和 main 仍待后续迁移与依赖审计，最终各入口只选择档位和启动函数。

Full 的入站 TLS 与 HTTP/HTTPS upstream 使用 MbedTLS。`UpstreamConnector` 拥有共享客户端 TLS 配置，每次连接独立拥有 TCP/TLS 对象，失败、取消及服务关闭均释放；明文连接器不得将 `https` URL 降级为 TCP。当前 `async/websocket` 的 `wss` 仍是独立依赖路径，T-014/T-035 必须在统一 WebSocket TLS transport 前保留该限制，不能把它写成已共享 MbedTLS。N-12 覆盖显式 CA、主机名、`secure=false`、失败清理；`secure=true` 缺少 `ca_file` 时监听前明确失败，不能静默禁用校验。

HTTP framing 拒绝负数/溢出长度、重复 `Content-Length`、重复 `Transfer-Encoding` 及二者同时出现。固定长度和 chunked 正文以有界缓冲消费，chunk 扩展与 trailer 不污染下一请求；解析失败关闭连接。HTTP/1.0 默认关闭、HTTP/1.1 默认保持，`Connection: close` 优先，HEAD 不输出正文。保留 idle timeout、认证、Range/预压缩及 FILE_CHANGED 终止语义。

裁剪 TLS 只移除未使用的证书/CSR 创建及写入模块；保留证书/CRL 解析校验、加密私钥、TLS 1.2/1.3 和已有密码套件兼容性。配置与源码清单由 `vendor_tls.mbtx` 再生。审计 `.mbtx` 输出平台、工具链、提交、release bytes、SHA-256、动态依赖及 TLS 符号检查；D-15 的无硬性大小目标保持。通用 runtime `bcrypt.dll` 允许，但不能因此宣称零加密系统库。
