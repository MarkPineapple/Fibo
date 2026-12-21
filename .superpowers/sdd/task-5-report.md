# Task 5 报告：当前胶卷持久化、三按钮 UI 与状态文案

## 范围与基线

- 工作树：`D:\思想集\胶片模拟\.worktrees\ios-film-camera`
- 分支：`feature/ios-film-camera`
- 基线：`ef464a01f605f97704e22e6a20ccf6b67a648963`
- 指定提交信息：`feat: add persistent three-film camera selection`
- 未修改 engine、材料 Profile、`CaptureSettings` v1 数据结构或 key、任务持久化／恢复状态机、`AGENTS.md`、`API-SPEC-*`、`CONTRACT-*`。
- 未生成、改写或烘焙正式 Preview LUT；未添加外部图片或装饰；未 push。
- 基线工作树干净，实施及提交准备过程中未遇到冲突。

## 实现结果

### 独立选择与持久化

- `SettingsStore` 新增加入同一个 `RecipeStore` 的必需初始化参数，并公开 `selectedRecipeID` 与 `recipeStore`。
- 新选择只使用独立 key `FilmCamera.selectedRecipe.v1`；既有 `FilmCamera.captureSettings.v1` 和 `CaptureSettings` Codable 字段保持不变。
- 首次启动选择 catalog 默认项 `original.daylight_250d`，并写入默认 key。
- 选择人像后，使用同一注入 suite 重建 `SettingsStore` 仍恢复人像。
- 持久化 ID 不在固定 catalog 时，回退日光并立即把 key 修复为日光；既有曝光、颗粒、光晕设置原样保留。
- `selectRecipe` 先通过共享 `RecipeStore.recipe(id:)` 验证，再更新内存和 UserDefaults。未知 ID 抛出真实 `RecipeError.unknownRecipe`，不会改变选择或 CaptureSettings。

### 统一选择动作与快门快照

- `CameraViewModel.recipeStore` 直接来自 `settings.recipeStore`，UI 不另行加载 catalog。
- `CameraViewModel.selectRecipe` 非抛出：先 `settings.selectRecipe`，成功后只调用一次 `previewModel.select`；验证失败只写真实错误 banner，不调用 preview。
- 快门继续在首个 `await` 前依次快照 `settings.settings`、`settings.selectedRecipeID`、随机正 seed，再调用 `camera.capture`。选择持久化后不再从 `previewModel.requestedRecipeID` 推导新拍摄 recipe，也没有在 await 后回读当前选择。
- 已排队／失败任务仍持有自己的 CapturedSource v2 recipe、settings、seed；选择操作不重写任务。

### 共享 App 装配

- 启动顺序调整为：共享 RecipeStore → 主 actor SettingsStore → 使用同一 RecipeStore 的 EngineClient → 以 `settings.selectedRecipeID` 创建 preview → 使用同一 settings 和 preview 的 CameraViewModel。
- `assembleCameraPreview` 接收共享 RecipeStore 和已持久化选择；生产 App 传入非空 store，因此 preview 不会再次加载 catalog。
- 首次 preview 资源准备也使用 `settings.selectedRecipeID`，不再强制回默认日光。
- renderer 创建失败仍走原生取景和真实错误，拍摄链保持可用。

### 三个原生按钮与无障碍

- `CameraScreen` 使用 `ForEach(model.recipeStore.orderedRecipes, id: \.id)` 生成固定三款按钮，显示名严格来自已验证 catalog：`日光 250D`、`人像 400`、`灯光 500T`。
- 普通 Dynamic Type 下使用等宽 HStack；accessibility 大字体下切换为纵向 VStack，避免压缩触控区域。
- 每个按钮使用系统 `.bordered` 样式，label 为 `Text(recipe.displayName).frame(maxWidth: .infinity, minHeight: 44)`；文字可换行且最小触控高度为 44 pt。
- 每个按钮有具体 `accessibilityLabel(recipe.displayName)`、`选择后，新拍摄使用…` hint，以及按当前持久化选择计算的 `.isSelected` trait。
- 没有 `Picker(`，没有主题重设计、外部图片或新增装饰。

### 具体预览状态

- `CameraPreviewModel` 接收同一个 RecipeStore（值语义注入，不重新读 catalog），`recipeDisplayName` 跟随当前请求的新拍摄配方。
- 有旧 activeAsset 的 preparing 文案同时包含：正在准备的新名称、仍显示的旧名称、新拍摄使用的新名称。
- prepareFailed 同样包含新旧具体名称，并保留真实错误原因和“胶片近似预览，成片以完整精算为准”说明。
- 无旧资产时仍使用原生取景；首次 LUT 准备失败保留实际错误，不虚构“上一配方”或“当前仍显示”资产。
- 既有 generation 守卫、旧 activeAsset 保留、GPU rejection、reload、inactive／foreground／background 逻辑未改。

## RED：先写测试并实际运行

先修改 XCTest 源码和 `ios/FilmCamera/tools/source_contract.py`，此时尚未修改生产代码。

基线实际结果：

```text
python -m unittest ios/FilmCamera/tools/source_contract.py
Ran 28 tests in 0.060s
OK

python -m unittest discover -s ios/FilmCamera/tools -p "test*.py"
Ran 73 tests in 26.600s
OK
```

新增测试后、生产实现前实际运行：

```text
python -m unittest ios/FilmCamera/tools/source_contract.py
Ran 31 tests in 0.055s
FAILED (failures=6)
```

六个预期失败：

1. `test_phase4_task5_selection_persistence_single_action_and_snapshot_contract`：缺少 `selectedRecipeID` 和独立持久化实现。
2. `test_phase4_task5_three_native_buttons_accessibility_and_dynamic_type_contract`：缺少三按钮 UI。
3. `test_phase4_task5_named_preview_states_and_shared_assembly_contract`：缺少共享名称解析和持久化 preview 装配。
4. `test_task3_typed_recipe_store_dispatches_source_recipe_full_render`：旧 App 仍从默认 recipe 首次选择，而新契约要求从 settings 当前选择启动。
5. `test_task4_shutter_snapshots_all_capture_inputs_before_first_await`：旧快门仍从 preview 读取 recipe，而新契约要求从 SettingsStore 快照。
6. `test_task7_race_safe_preview_lifecycle_and_screen_integration`：旧 App 首次 preview 仍使用默认 recipe。

这些失败均直接对应缺失功能或本任务明确替换的旧选择来源。XCTest 只写源码，Windows 上没有动态 XCTest RED，未作此类宣称。

## GREEN 与本机实际回归

生产实现后，三个新增契约先通过；随后把两个旧的过度精确装配字符串断言更新为新的共享异步装配结构，保留其原有 engine、RecipeStore、preview 和 lifecycle 语义检查。

最终实际运行：

```text
python -m unittest ios/FilmCamera/tools/source_contract.py
Ran 31 tests in 0.055s
OK
```

```text
python -m unittest discover -s ios/FilmCamera/tools -p "test*.py"
Ran 73 tests in 25.191s
OK
```

```text
python -m py_compile ios/FilmCamera/tools/source_contract.py
# exit 0

git diff --check
# exit 0；只有 Git 的 LF→CRLF 工作树提示，无空白错误
```

以上均为本机真实执行结果。源码契约证明指定 Swift 结构、调用顺序和 XCTest 覆盖存在，不能替代 Swift 编译、XCTest 或视觉验收。

## XCTest 源码覆盖（已编写，未执行）

- `RecipeAndSettingsTests`
  - 首次默认日光、选择人像后重建仍为人像、非法持久化 ID 回默认并修复 key。
  - 选择重建前后 CaptureSettings 保持不变。
  - 未知选择抛出真实错误，不改变选择、CaptureSettings 或其持久化 data。
  - 既有 Clamp、非有限曝光和持久化测试改为显式注入共享 RecipeStore。
- `CameraViewModelTests`
  - `testInvalidSelectionKeepsPreviewShutterAndCaptureSettings`：未知选择不触发 preview load，快门和失败任务仍使用日光与旧 settings。
  - `testEveryValidSelectionPersistsBeforeOnePreviewLoadWithoutRewritingQueuedJob`：人像、灯光、重复灯光三次有效选择各只产生一次 load；每次先同步持久化，已排队 source 和 CaptureSettings 不变，重建后恢复灯光。
  - 既有慢快门测试继续证明首个 await 前快照不被后续选择改写；三款 retry 测试继续保留 recipe／settings／seed。
  - renderer 创建失败集成测试改为共享 RecipeStore、SettingsStore 和 preview，仍验证真实拍摄处理可用。
- `CameraPreviewModelTests`
  - preparing／prepareFailed 明确断言 `日光 250D` 旧预览和 `人像 400` 新拍摄名称，以及真实失败原因。
  - 首次失败继续断言原生取景和实际 LUT 错误，并新增不得出现虚构旧资产文案的断言。
  - 全部 race、GPU rejection、deinit、quality、inactive／foreground／background 测试保留。
- `MetalPreviewRendererTests`
  - 新增持久化灯光选择与共享 RecipeStore 的 preview 装配覆盖；renderer 失败时仍断言原生取景、禁用 Metal 和真实原因。

**执行边界：**上述 XCTest 均未运行。本机 `xcodebuild`、`swift`、`xcrun` 均不可用，因此未执行 Apple SDK／Swift 编译、XCTest、iOS 模拟器、真机拍摄、Metal、HEIC 或相册验证。

## 视觉与交互边界（仅源码，未执行）

- 三个等宽原生 Button、44 pt 最小高度、选中 trait、具体 label／hint、大字体纵排均由源码和本机静态契约检查。
- 未运行 iOS 模拟器或真机，未目视确认布局、Dynamic Type 实际换行、VoiceOver 顺序／选中播报、点击区域或深色外观。
- Mac／真机后续应补跑相关 XCTest，并实际检查三款选择、冷启动恢复、非法选择、无 LUT 原生 fallback、VoiceOver 和 accessibility 大字体。

## 文件清单

生产代码：

- `ios/FilmCamera/Sources/Model/CaptureSettings.swift`
- `ios/FilmCamera/Sources/UI/CameraViewModel.swift`
- `ios/FilmCamera/Sources/UI/CameraScreen.swift`
- `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift`
- `ios/FilmCamera/Sources/App/FilmCameraApp.swift`

测试与静态契约：

- `ios/FilmCamera/Tests/RecipeAndSettingsTests.swift`
- `ios/FilmCamera/Tests/CameraViewModelTests.swift`
- `ios/FilmCamera/Tests/CameraPreviewModelTests.swift`
- `ios/FilmCamera/Tests/MetalPreviewRendererTests.swift`
- `ios/FilmCamera/tools/source_contract.py`

报告：

- `.superpowers/sdd/task-5-report.md`

## 自审清单

- [x] 先添加测试并实际观察本机 RED，再修改生产代码；最终静态 GREEN 有真实命令输出。
- [x] 新 key 仅为 `FilmCamera.selectedRecipe.v1`，CaptureSettings v1 数据和 key 未改。
- [x] 非法持久化 ID 回默认并修复；无效主动选择不改 preview 或 shutter。
- [x] 每次有效选择先持久化，再且仅再一次 `preview.select`；重复有效选择也由 XCTest 源码覆盖。
- [x] 快门 recipe 来自 SettingsStore，settings／recipe／seed 全部在首个 await 前快照，无 await 后回读。
- [x] 选择不改已排队任务，既有慢快门、retry、恢复与 CapturedSource v2 逻辑保持。
- [x] App 只装配一个 RecipeStore 并共享给 SettingsStore、EngineClient 和 preview；测试中的 renderer 装配也已对齐。
- [x] 三款名称准确，无 Picker，按钮等宽、44 pt、具体无障碍 label／hint、`.isSelected` 和大字体纵排均有源码契约。
- [x] preparing／prepareFailed 区分旧预览名与新拍摄名；无 LUT 时保留原生取景和真实原因。
- [x] generation、旧 activeAsset、GPU rejection、foreground／background 与渲染开关逻辑未改，既有源码回归全部保留并通过。
- [x] 未生成正式 Preview LUT，未加入外部图片或主题重设计，未修改任务范围外生产文件。
- [x] 所有 SettingsStore 构造点已搜索并迁移到显式 RecipeStore 注入；本机无旧单参数生产构造。
- [x] 最终差异已运行 `git diff --check`；无冲突、无 push。

## 遗留事项／风险

- Apple 工具链和真实设备验证仍是必要后续：当前证据不包括 Swift 编译或 XCTest 动态结果，也不包括视觉、VoiceOver、Dynamic Type 或触控实测。
- 新增选择次数测试使用与现有测试一致的受控 actor continuation，无 sleep；其实际无死锁／无竞态表现仍需在 Apple 测试环境确认。
- 本任务未生成正式 Preview LUT，因此没有声称胶片预览资产已可显示；缺失资产时应继续呈现原生取景和真实错误。
