# 胶片相机工作日志——阶段 4 收尾

日期：2026-12-22（Asia/Shanghai）

## 当前状态

- 分支：`feature/ios-film-camera`
- 代码验证 HEAD：`832c34e9afced81fc8cdfaff2597e23189e1cff3`；本日志与构建说明由后续文档提交追加。
- 工作树：`D:\思想集\胶片模拟\.worktrees\ios-film-camera`
- 上述代码复验时工作树干净；所有相关提交仅保存在本地，未 push、未合并 main。
- 原检出及用户已有状态未清理、未覆盖。
- 最终独立全分支复审：源码可交付性 Approved，Critical／Important／Minor 均为零。
- Apple 运行验收：Pending。不能据本日志宣称 App 已在模拟器或 iPhone 跑通。

## 已完成的软件能力

1. **完整引擎与拍照直出**：沿用阶段 1–3 已审查的 C++20／Metal engine，12 MP HEIC／JPEG 输入经 scene-linear 解码，完整 `spk_render(..., "full", ...)` 输出，Display P3 保存。
2. **同源实时预览**：open-only `lut_mode`、33³ Display P3 LUT、safe-math Metal preview、CVMetalTextureCache、固定种子轻颗粒／光晕、热降级、前后台与异步竞态防护。
3. **三款首轮原创胶卷**：日光 250D、人像 400、灯光 500T；显示名保留用户要求的直观命名与空格。
4. **材料与许可**：固定 catalog、schema v2 recipe、12 文件材料 SHA 锁、两份 65³ minilab 标定表、Profile 来源和 CC BY-SA 4.0 NOTICE。材料 staging 使用 Git blob 字节，避免 Windows CRLF 导致 Mac 哈希失效。
5. **可靠拍摄链路**：快门在首个 await 前快照 recipe／settings／seed；切换胶卷不改已拍任务；队列容量 3、取消、显式 retry、冷恢复保留原配方。
6. **CapturedSource v2**：历史 v1 缺字段才迁移日光；显式 null、空 ID、未来版本拒绝并保留 unreadable；未知非空 ID 不静默回退。
7. **用户选择与界面**：独立 `FilmCamera.selectedRecipe.v1` 持久化、三个至少 44 pt 的原生按钮、无障碍选中态、大字体纵排、预览旧配方与新拍摄配方的明确文案。
8. **创作与验证工具**：严格 Profile／minilab／LUT／manifest 校验、full benchmark、十类数值诊断场景、材料锁绑定、product-full 七项 resolved metadata 校验。
9. **云构建准备**：手动 `macos-26`／Xcode 26.6 workflow，真实 Mac／iOS engine、三款 Generated／Rebake、资产注入、Metal 编译和 generic iOS Debug／Release unsigned App 构建。

## 本机最终复验

在最终 HEAD 重新执行并观察通过：

| 范围 | 结果 |
| --- | ---: |
| FilmCamera `test_*.py` | 90 项 OK |
| FilmCamera `source_contract.py` | 36 项 OK |
| 上述现行 FilmCamera 合计 | **126 项 OK** |
| engine iOS `ios*_contract.py` | 10 项 OK |
| engine `test_spk_test_paths.py` | 9 项 OK |
| 既有 Phase 2 whole-review contract | 14 项 OK |
| iOS／CI shell `bash -n` | 4 个脚本通过 |
| YAML BaseLoader 结构解析 | 5 个文件通过 |
| 材料锁 | 12 文件 OK |
| minilab catalog | 2 entries／2 tables／6591056 bytes OK |
| `git diff --check` | 通过；工作树干净 |

这些结果是 Windows 纯数据、源码契约和 shell 控制流证据，不是 Swift 编译、XCTest、云构建或设备结果。

两份 ignored 的 Phase 2 focused 历史快照仍含旧 API／文案断言，不属于现行门禁；没有为迎合过期快照回退生产接口。

## 审查与修复记录

- 阶段 4 七个任务均经过独立实现后审查；发现的问题均修复并复审。
- 修复了材料 staging 源目录覆盖风险、非法 minilab 结构诊断、CapturedSource 显式 null 误迁移、benchmark 缺材料锁身份、product-full resolved metadata 假绿风险。
- 修复了 GitHub Actions 顶层 `runner` context 启动阻断，并用真实 shell＋受控 stub 验证三配方 18 个 bake／cmp 失败点和 end-to-end 0／3／其他退出码。
- 最终整体审查的三项测试可靠性问题已关闭：异步等待 deadline、非默认配方负例、load 入口持久化顺序；进一步封闭了 12 个 continuation 注册点的预取消竞态。

## 尚未完成／不能在本机伪造的资产与证据

1. 三款正式 33³ Preview LUT／manifest 及真实 LUT SHA。
2. `preview.metallib`、Mac／iOS engine 的真实 Apple 编译结果。
3. 真实 benchmark、LUT-only ΔE00 median／P95／max、复烤一致性及云构建日志。
4. 最终产品 OutputTransformer 后 Display P3 对照；当前 end-to-end 仍是 3／partial。
5. Swift 编译、XCTest、真实 continuation 故障注入。
6. Apple 签名、可安装 IPA、iPhone 15＋启动、相机／相册、性能、Display P3 和真实样片目视评审。
7. Python reference parity；外部 REF 未提供。

## 剩余外部解锁条件

1. **云执行授权**：owner 明确授权把 `feature/ios-film-camera` push 到 `JamesQiu2005/SpektraLab` 并手动运行 `iOS film recipes` Actions。
2. **签名与设备**：有效 Apple Development Team／描述文件和 iPhone 15 或更新设备。
3. **真实样片**：合法场景与人工评审；在此之前三款仍为首轮配方。

云端 unsigned App 只证明编译，不等于签名 IPA 或真机跑通。后续时间主要取决于首轮 Apple 编译排错、签名配置和真机验收；没有实际日志前不提供虚假完成时间。

## 交付入口

- 构建说明：`ios/FilmCamera/README.md`
- 云工作流：`.github/workflows/ios-film-recipes.yml`
- 验证记录：`docs/validation/2026-12-21-ios-film-recipes.md`
- 配方说明：`ios/FilmCamera/Resources/Recipes/CHANGELOG.md`
- 许可与署名：`ios/FilmCamera/Resources/Recipes/NOTICE.md`
