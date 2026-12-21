# iOS Film Recipes and Cloud Build Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 为 FilmCamera 交付 `日光 250D`、`人像 400`、`灯光 500T` 三款首轮原创 LookRecipe、同源预览资产、可靠的拍摄／恢复链路，以及可在 GitHub 标准 macOS 主机执行的真实引擎与未签名 App 构建管线。

**Architecture:** 创作端从固定 catalog 和类型化 recipe 读取唯一真源，使用 shipping C++20／Metal 引擎生成 33³ Display P3 LUT。iPhone 只加载 bundle 内固定 ID 的资源，完整成片仍按快门快照的 recipe、settings、seed 调用 `spk_render(session, "full", ...)`。材料锁由 Git 对象中的原始字节生成，避免 Windows CRLF 改变哈希；云构建把当次真实烘焙资产注入 App 资源目录，不依赖预先提交的 LUT。

**Tech Stack:** Swift 5、SwiftUI、Observation、AVFoundation、Metal、CryptoKit、XCTest、XcodeGen、C++20、Python 3、NumPy、GitHub Actions `macos-26`／Xcode 26.6。

## Global Constraints

- 工作树为 `D:\思想集\胶片模拟\.worktrees\ios-film-camera`，基线 `8d8882ab0ab14b39d1d152b02512d9b193a14c9b`；每个任务先 RED 后 GREEN，本地提交，不 push、不合并 main。
- 不修改 `AGENTS.md`、`ARCHITECTURE.md`、`API-SPEC-*`、`CONTRACT-*`、材料 Profile、81×5 nm 光谱、log-exposure 轴、safe-math 或既有 3e-5 parity 标准。
- 显示名必须保留空格：`日光 250D`、`人像 400`、`灯光 500T`。catalog 顺序固定为 `original.daylight_250d`、`original.portrait_400`、`original.tungsten_500t`，默认日光。
- catalog schema v1；recipe schema v2；日光 revision 2，新增两款 revision 1。日光 26 个 wire 字段与 10 个 preview 字段的数值保持不变，仅迁移 schema、revision 与 provenance。
- 三款 stock／print 组合依次为 `kodak_vision3_250d`＋`kodak_2383`、`kodak_portra_400`＋`kodak_portra_endura`、`kodak_vision3_500t`＋`kodak_2383`；preview seed 依次为 250003、400003、500003。
- 新配方首轮沿用日光其余参数，只是待评审配方，不得宣称肤色、夜景、红衣或混合光审美达标。
- full wire 不得包含 `lut_mode`；完整成片保持 ProPhoto 输入／输出、balanced auto exposure、完整空间／随机模型和既有 OutputTransformer。
- 预览 LUT 为 33³、Display P3 encoded → Display P3 encoded、`z=B,y=G,x=R; R fastest`、little-endian RGB float32，长度严格为 `33^3 × 3 × 4 = 431244` bytes。
- Profile 资源中的 `null` 由 `engine/src/core/json.cpp` 转为 NaN。实际锁定的五份材料按股票保留既有测量缺失：Vision3 250D、Portra 400、Vision3 500T 允许 `channel_density`、`base_density`、`midscale_neutral_density`；Portra Endura 和 2383 允许 `channel_density`、`midscale_neutral_density`。`info.target_print: null` 是非数值元数据，不属于测量数组白名单。不得清洗或重写 Profile；其他 data null／NaN 和一切 Inf 必须拒绝，材料 SHA 锁固定准确字节。
- minilab 现有 pair key 为 `kodak_portra_400|kodak_portra_endura`，sRGB 文件 `kodak_portra_400__kodak_portra_endura.lut3d`，ProPhoto RGB 文件 `kodak_portra_400__kodak_portra_endura_pp.lut3d`。二者 side=65，文件长度为 `28 + 65^3 × 3 × 4 = 3295528` bytes；`hash` 是整个文件的 FNV-1a 64，不是预览 SHA-256。
- 材料 staging 默认从指定 Git revision 读取 blob，保留 LF 和二进制字节，再按 `build_engine_ios.sh` 覆盖 product profiles、PRODUCT_PROFILES_NOTICE 来源和 neutral colour filters。不得用 Windows 工作树 CRLF 字节生成锁。
- iPhone 无外部 JSON、路径或 URL 入口；未知、空白、篡改或 SHA 不匹配资源明确失败。预览加载保留 generation、requestedRecipeID、旧 activeAsset、foreground 与 GPU rejection 契约。
- CapturedSource v1 缺少版本和 recipe ID 时只迁移到历史日光；未知非空 ID 不静默改写，空 ID／未来版本进入 `.unreadable`。重试和冷恢复保留 recipe、settings、seed。
- 当前胶卷独立持久化到 `FilmCamera.selectedRecipe.v1`，不改变 CaptureSettings v1。三个 Button 点击区域至少 44 pt，有 `.isSelected` 与“新拍摄使用所选配方”提示。
- 当前 Windows 只能运行源码／纯数据测试；Apple 编译、XCTest、Metal、相机、Display P3、性能和样片结论必须在 Apple 环境获得。
- workflow 仅 `workflow_dispatch`，使用官方标准标签 `macos-26` 并选择已核实的 `/Applications/Xcode_26.6.app`。不自动 push／提交资产、不签名、不生成 IPA、不宣称设备 XCTest。
- 云端当次 LUT 写入独立 artifact 目录，复烤到另一目录并 cmp；构建前把当次资产复制进 `ios/FilmCamera/Resources/Preview`。不得与不存在的提交内 LUT 比较，不得使用 identity／合成 LUT 冒充正式资产。
- 日志使用 `set -o pipefail` 和 `tee`，`if: always()` 上传。unsigned App 不等于签名 IPA、TestFlight 或真机验收。

## File Map

| 文件 | 责任 |
|---|---|
| `ios/FilmCamera/Resources/Recipes/` | catalog、三款 recipe、材料锁、NOTICE、CHANGELOG |
| `ios/FilmCamera/Resources/Preview/` | 构建时注入的三款真实 LUT 与 manifest |
| `ios/FilmCamera/tools/recipe_catalog.py` | canonical catalog／recipe 读取与共享常量 |
| `ios/FilmCamera/tools/recipe_materials.py` | Git-byte staging、材料闭包、lock 写入／校验 |
| `ios/FilmCamera/tools/validate_recipes.py` | 严格静态检查与真实 full-render benchmark |
| `ios/FilmCamera/Sources/Recipe/RecipeStore.swift` | 类型化固定资源加载、SHA 校验、full wire 分发 |
| `ios/FilmCamera/Sources/Camera/CapturedSource.swift` | source schema v2、recipe 快照与历史迁移 |
| `ios/FilmCamera/Sources/Model/CaptureSettings.swift` | 独立当前胶卷持久化 |
| `ios/FilmCamera/Sources/UI/` | 选择动作与三胶卷控件 |
| `ios/FilmCamera/tools/ci_ios_recipes.sh` | Mac 本地／云端同一构建管线 |
| `.github/workflows/ios-film-recipes.yml` | 手动 macOS 云构建与 artifact 上传 |
| `docs/validation/2026-12-21-ios-film-recipes.md` | 只记录实际执行证据与未完成门槛 |

---

### Task 1: 固定 catalog、三款 recipe、材料锁和许可

**Files:**
- Create: `ios/FilmCamera/Resources/Recipes/catalog.json`
- Create: `ios/FilmCamera/Resources/Recipes/original.portrait_400.json`
- Create: `ios/FilmCamera/Resources/Recipes/original.tungsten_500t.json`
- Create: `ios/FilmCamera/Resources/Recipes/materials.lock.json`
- Create: `ios/FilmCamera/Resources/Recipes/NOTICE.md`
- Create: `ios/FilmCamera/Resources/Recipes/CHANGELOG.md`
- Create: `ios/FilmCamera/tools/recipe_catalog.py`
- Create: `ios/FilmCamera/tools/recipe_materials.py`
- Test: `ios/FilmCamera/tools/test_recipe_catalog.py`
- Test: `ios/FilmCamera/tools/test_recipe_materials.py`
- Modify: `ios/FilmCamera/Resources/Recipes/original.daylight_250d.json`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**
- `load_catalog(path: Path) -> dict`、`load_recipe(path: Path) -> dict`、`canonical_bytes(value: dict) -> bytes`。
- CLI `recipe_materials.py stage --repo ROOT --revision HEAD --output DIR`。
- CLI `recipe_materials.py write-lock --catalog CATALOG --resources DIR [--resources DIR ...] --output LOCK`。
- CLI `recipe_materials.py check-lock --catalog CATALOG --lock LOCK --resources DIR [--resources DIR ...]`。

- [ ] **Step 1: 写 RED 测试。** 断言准确 catalog、三款显示名、revision、stock pair、seed、日光 26 wire／10 preview 值不变、schema v2；用临时目录证明修改任一 Profile、minilab index／两个 LUT、neutral filters、print LUT 或 constants 都失败，多个 resources 根同路径字节不同也失败。
- [ ] **Step 2: 运行 RED。** `python ios/FilmCamera/tools/test_recipe_catalog.py` 与 `python ios/FilmCamera/tools/test_recipe_materials.py` 应因模块／文件不存在而失败。
- [ ] **Step 3: 写 canonical 数据。** catalog 精确为：

```json
{"default_recipe_id":"original.daylight_250d","recipe_ids":["original.daylight_250d","original.portrait_400","original.tungsten_500t"],"schema_version":1}
```

recipe 顶层包含原六键和 `change_log`、`notice`、`profile_license`、`profile_modification`、`recipe_license`、`recipe_origin`、`schema_version=2`。provenance 值分别为 `CHANGELOG.md`、`NOTICE.md`、`CC BY-SA 4.0`、`none`、`CC BY-SA 4.0`、`SpektraLab Phase 4 original LookRecipe`。canonical serializer 与既有 baker 相同，末尾一个换行。

- [ ] **Step 4: 实现 Git-byte staging。** 用 `git ls-tree -r -z --name-only <revision> -- engine/resources engine/resources_product` 枚举，用 `git show <revision>:<path>` 读原始字节；拒绝未提交材料改动。先复制 resources（排除 `.metallib`／`.metalar`），再覆盖 product `profiles/*.json`，把 product NOTICE 写成 `PRODUCT_PROFILES_NOTICE.md`，覆盖 `neutral_print_filters_colour.json`。不得修改源目录。
- [ ] **Step 5: 从 recipe 和 minilab index 求材料闭包并生成真实 SHA。** 至少覆盖五个 Profile、上述两个 minilab LUT 和 index、`neutral_print_filters.json`、`neutral_print_filters_colour.json`、`print_luts.json`、`spektralab_constants.bin`；lock 相对路径不得含绝对路径、`..` 或反斜杠。Windows 可基于 Git-byte staging 生成并校验 lock，这不是 Apple build。
- [ ] **Step 6: 保留五个 Profile 自带作者、上游地址、CC BY-SA 4.0 和引用要求。** CHANGELOG 标明“首轮配方／待真实样片目视评审”及无 Profile 修改。
- [ ] **Step 7: 运行 GREEN。** 两个新测试、`python ios/FilmCamera/tools/source_contract.py`、`python ios/FilmCamera/tools/recipe_materials.py check-lock ...` 和 `git diff --check` 全过后，仅提交本任务文件：`feat: define three locked original film recipes`。

### Task 2: 创作端严格校验与真实 benchmark 接口

**Files:**
- Create: `ios/FilmCamera/tools/validate_recipes.py`
- Test: `ios/FilmCamera/tools/test_validate_recipes.py`
- Modify: `ios/FilmCamera/tools/bake_preview_lut.py`
- Modify: `ios/FilmCamera/tools/test_bake_preview_lut.py`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**
- `validate_recipes.py check --catalog ... --resources ... --preview ...`
- `validate_recipes.py benchmark --catalog ... --resources ... --preview ... --library ... --output ...`
- `check` 不导入 `spk_ctypes`；`benchmark` 必须加载真实 dylib，正式 Preview 文件由 Mac／云端生成。

- [ ] **Step 1: 写 RED 测试。** 覆盖重复／未知 ID、非有限 recipe、wire 键不符、Profile 81／81×3／N×3／N×3×3 形状、准确 null 白名单、校验前后 Profile SHA 不变、Portra 两个 65³ LUT 长度和 FNV、check 不加载引擎、benchmark 拒绝非 full／非 opaque／非 finite。
- [ ] **Step 2: 运行 RED。** `python ios/FilmCamera/tools/test_validate_recipes.py` 应因新校验器缺失失败；现有 baker 18 项不得回归。
- [ ] **Step 3: 实现静态 check。** 验证 canonical bytes、catalog、schema、精确键集、provenance、材料锁、minilab 元数据、manifest 与 recipe 原始 SHA、LUT SHA、431244 bytes、33³、Display P3、轴序、bake overrides、seed／grain／halation、license 和全部 float finite。测试使用明确标注的临时合成小资产，正式资源目录缺 LUT 时 check 必须失败，不能自动造 identity LUT。
- [ ] **Step 4: 实现真实 benchmark。** 每款执行 `bake_delta(recipe)` full atlas 与 `recipe["wire"]` product-full render，固定基准 seed；检查 RGBA、alpha=65535、RGB finite、`session.reply["params"]` 的 stock／色彩域／CCTF，以及 `session.render("full")`。写 `<output>/<recipeID>/report.json`，`allow_nan=False`。
- [ ] **Step 5: 运行本机 GREEN 并保留 Apple 门槛。** 两个 Python 测试与 source contract 全过后提交 `feat: add strict film recipe validation`。真实 dylib benchmark 与三套正式资产只能在 Mac 任务执行，本任务不得宣称完成。

Mac／云端实际命令：

```bash
export PYTHONPATH="$PWD/engine/tests"
for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library engine/build/libspektralab_engine.dylib \
    --resources ios/build/recipe-EngineResources \
    --recipe "ios/FilmCamera/Resources/Recipes/$id.json" \
    --output "$CI_ARTIFACT_ROOT/Generated/Resources/Preview" --write
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library engine/build/libspektralab_engine.dylib \
    --resources ios/build/recipe-EngineResources \
    --recipe "ios/FilmCamera/Resources/Recipes/$id.json" \
    --output "$CI_ARTIFACT_ROOT/Generated/Resources/Preview" --check
done
```

### Task 3: 类型化 RecipeStore 与按 source recipe 的 full render

**Files:**
- Create: `ios/FilmCamera/Sources/Recipe/RecipeStore.swift`
- Test: `ios/FilmCamera/Tests/RecipeStoreTests.swift`
- Delete: `ios/FilmCamera/Sources/Recipe/Daylight250D.swift`
- Modify: `ios/FilmCamera/Sources/Preview/PreviewAsset.swift`
- Modify: `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift`
- Modify: `ios/FilmCamera/Sources/Engine/EngineClient.swift`
- Modify: `ios/FilmCamera/Sources/Camera/CapturedSource.swift`
- Modify: `ios/FilmCamera/Sources/App/FilmCameraApp.swift`
- Modify: `ios/FilmCamera/Tests/{RecipeAndSettingsTests,PreviewAssetTests,CameraPreviewModelTests,EngineClientTests}.swift`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**

```swift
struct RecipeStore: Sendable {
    let defaultRecipeID: String
    let orderedRecipes: [RecipeDefinition]
    init(bundle: Bundle = .main) throws
    func recipe(id: String) throws -> RecipeDefinition
    func validatedPreview(recipeID: String) throws -> ValidatedPreviewAsset
    func wire(recipeID: String, settings: CaptureSettings, grainSeed: Int) throws -> String
}

struct ValidatedPreviewAsset: Sendable, Equatable {
    let recipeID: String
    let recipeSHA256: String
    let lutSHA256: String
    let lutSize: Int
    let previewSeed: UInt32
    let grainStrength: Float
    let halationStrength: Float
    let halationThreshold: Float
    let halationRadius: UInt32
    let lutData: Data
}
```

- [ ] **Step 1: 写 RED XCTest 和 source contract。** 覆盖准确顺序及带空格显示名、未知 ID、材料／recipe／LUT SHA 篡改、26 wire 键、无 lut_mode、旧 source 缺 recipe ID 迁移日光。新增 Swift 文件位于 Sources 下，必须重新运行 `xcodegen generate` 才进入 target。
- [ ] **Step 2: 实现 typed 模型与固定查找。** 仅访问 `Resources/Recipes/catalog.json`、catalog 指定 recipe、materials.lock、lock 指定的 `EngineResources` 相对路径、`Resources/Preview/<id>.json` 和 `<id>.rgba32f`。`[String: Any]` 只允许在 `wire(...)` 的 C ABI JSON 局部边界。
- [ ] **Step 3: 保留 PreviewAsset GPU 上传职责。** RecipeStore 负责解码与验证；PreviewAsset 继续 staging buffer、blit、completed handler、资源生命周期和 GPU error 检查。慢 A 不得覆盖快 B，加载新 LUT 时旧可用 LUT 继续显示。
- [ ] **Step 4: 按 source.recipeID 生成 full wire。** 动态覆盖仅为 exposure、grain switches／seed、halation／glare switches；EngineClient 随后仍调用 `spk_open_device(...)` 和 `spk_render(session, "full", &result)`。共享同一个 RecipeStore 给 engine 与 preview preparer。
- [ ] **Step 5: 运行可执行检查。** Windows 运行 source contract 与 `git diff --check`；Mac 在真实 LUT 注入后运行 RecipeStore、PreviewAsset、CameraPreviewModel、EngineClient、CapturedSource XCTest。审查通过后提交 `feat: dispatch full renders through typed recipe store`。

### Task 4: CapturedSource v2、快门 recipe 快照与恢复

**Files:**
- Modify: `ios/FilmCamera/Sources/Camera/{CapturedSource,CameraController}.swift`
- Modify: `ios/FilmCamera/Sources/UI/CameraViewModel.swift`
- Modify: `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift`
- Modify: `ios/FilmCamera/Sources/App/FilmCameraApp.swift`
- Modify: `ios/FilmCamera/Tests/{CapturedSourceTests,CameraPreviewCaptureTests,CameraViewModelTests,JobStoreTests,EngineClientTests}.swift`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**

```swift
protocol CameraDriving: AnyObject {
    func capture(settings: CaptureSettings, recipeID: String, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource
}

struct CapturedSource: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2
    let id: UUID
    var url: URL
    let settings: CaptureSettings
    let recipeID: String
    let grainSeed: Int
    let codec: String
    let width: Int
    let height: Int
    let createdAt: Date
    let schemaVersion: Int
}
```

- [ ] **Step 1: 用可控 continuation 写 RED。** 慢快门初始日光，await 期间选择人像，释放后断言 camera 和 job 都是日光而当前选择是人像；不得使用 sleep 猜测时序。
- [ ] **Step 2: 添加迁移 RED。** v1 缺字段迁移 v2／日光并落盘；三款 retry／cold recovery 保留 ID、settings、seed；未知非空 ID 保留并在 wire 显式失败；空 ID／未来 schema 进入 unreadable；running／saving→needsRetry、saved 清理不变。
- [ ] **Step 3: 实现显式快照。** PendingCapture 与 SourceInbox.store 增加 recipeID，新生产构造不再提供默认 recipe。`shutter` 在首个 await 前依次读取 `settingsSnapshot`、`recipeSnapshot`、生成 `Int.random(in: 1...Int(Int32.max))`，再把三者传入 capture。
- [ ] **Step 4: 实现自定义解码。** 缺 schemaVersion 视为 1；v1 缺 recipeID 才使用私有历史常量 `original.daylight_250d`；v2 必须有 recipeID；拒绝空 ID 和未来版本；编码始终写 2。JobStore 不按当前 catalog 或 UI 重写未知 ID。
- [ ] **Step 5: 运行相关回归并提交。** Windows source contract；Mac 运行 CapturedSource、CameraPreviewCapture、CameraViewModel、JobStore、EngineClient 测试。提交 `feat: preserve film recipe across capture and recovery`。

### Task 5: 当前胶卷持久化、三按钮 UI 与状态文案

**Files:**
- Modify: `ios/FilmCamera/Sources/Model/CaptureSettings.swift`
- Modify: `ios/FilmCamera/Sources/UI/{CameraViewModel,CameraScreen}.swift`
- Modify: `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift`
- Modify: `ios/FilmCamera/Sources/App/FilmCameraApp.swift`
- Modify: `ios/FilmCamera/Tests/{RecipeAndSettingsTests,CameraViewModelTests,CameraPreviewModelTests,MetalPreviewRendererTests}.swift`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**

```swift
@MainActor
final class SettingsStore {
    private(set) var selectedRecipeID: String
    init(defaults: UserDefaults, recipeStore: RecipeStore)
    func selectRecipe(_ recipeID: String) throws
}
```

- [ ] **Step 1: 写 RED。** 首次默认日光；选择人像后重建 SettingsStore 仍为人像；非法持久化 ID 回默认并修复 key；无效选择不改变 preview／shutter；每次有效选择只触发一次 preview.select；不改变 CaptureSettings 或已排队任务。
- [ ] **Step 2: 添加 UI RED。** 三个准确名称 Button、无 `Picker(`、最小高度 44、选中 `.isSelected`、具体胶卷无障碍 label／hint；preparing／prepareFailed 文案同时含旧预览名与新拍摄配方名；保留全部 race／GPU／lifecycle 测试。
- [ ] **Step 3: 实现持久化与统一动作。** 新 key 仅为 `FilmCamera.selectedRecipe.v1`；`CameraViewModel.selectRecipe` 非抛出，成功时先 settings.select 再一次 preview.select，失败写 banner。App 顺序为共享 RecipeStore→SettingsStore→EngineClient→以 settings.selectedRecipeID 创建 preview→CameraViewModel。
- [ ] **Step 4: 实现三个等宽 Button。** 使用 `ForEach(model.recipeStore.orderedRecipes, id: \.id)`，label `Text(recipe.displayName).frame(maxWidth: .infinity, minHeight: 44)`，添加 `.accessibilityAddTraits(selected ? .isSelected : [])` 和 `选择后，新拍摄使用...` hint；Dynamic Type 下允许纵向排列，遵循现有暗色相机界面，不另做视觉重设计。
- [ ] **Step 5: 实现具体状态。** preparing 有旧资产时说明正在准备新名、仍显示旧名、新拍摄使用新名；prepareFailed 同样包含具体名称和真实原因；无可用 LUT 时保持原生取景及错误，不虚构上一配方。
- [ ] **Step 6: 运行检查并提交。** Windows source contract；Mac 相关 XCTest 和真实 UI／VoiceOver／大字体检查。提交 `feat: add persistent three-film camera selection`。

### Task 6: 三配方报告与实际验证记录

**Files:**
- Create: `docs/validation/2026-12-21-ios-film-recipes.md`
- Modify: `ios/FilmCamera/tools/preview_color_report.py`
- Modify: `ios/FilmCamera/tools/test_preview_color_report.py`
- Modify: `ios/FilmCamera/tools/validate_recipes.py`
- Modify: `ios/FilmCamera/tools/test_validate_recipes.py`
- Modify: `ios/FilmCamera/Resources/Recipes/CHANGELOG.md`

**Interfaces:** 报告增加 `recipe_id`、`recipe_revision`、material lock SHA；LUT-only 仍以 ΔE00 median≤2.0、P95≤5.0 决定 0／2；end-to-end 缺最终产品 P3 比较时继续返回 3／partial。

- [ ] **Step 1: 写 RED。** 每款报告绑定 recipe revision 与材料锁；fixture 包含 neutral_grayscale、colorchecker、skin、sky、foliage、highlight_edge、red_clothing、mixed_illuminants、point_lights_night、grain_halation_100pct；partial 不能变 complete；每款独立预算。
- [ ] **Step 2: 实现报告扩展并运行本机测试。** 不改变 ΔE00 定义或提高预算。合成场景带只是数值诊断，不是审美样片证据。
- [ ] **Step 3: Mac 运行真实报告。** 对三款分别运行 LUT-only 和 end-to-end；end-to-end 只接受 0 或 3，其他退出失败。product-full 原始 ProPhoto 只检查 finite、opaque、resolved metadata，不与 P3 LUT 样本混算 ΔE。
- [ ] **Step 4: 运行完整可执行回归。** 显式运行 `source_contract.py`、`test_bake_preview_lut.py`、`test_preview_color_report.py`、`test_validate_recipes.py`、`test_recipe_catalog.py`、`test_recipe_materials.py`；Apple 另跑 engine all、gpu_smoke、math guard、minilab checks、真实 parity（有 REF 才可称执行）和 XCTest。
- [ ] **Step 5: 记录证据而非预填通过。** 验证文档列环境、命令、日志、recipe／LUT／lock SHA、实测 median／P95／max、full 数值、partial 原因、实际 suite 范围和外部门槛。没有真机样片时保留“首轮配方／待目视评审”。提交 `test: validate three film recipes and capture evidence`。

### Task 7: 手动 macOS 云构建与真实资产注入

**Files:**
- Create: `.github/workflows/ios-film-recipes.yml`
- Create: `ios/FilmCamera/tools/ci_ios_recipes.sh`
- Create: `ios/FilmCamera/tools/requirements-recipes.txt`
- Test: `ios/FilmCamera/tools/test_ios_recipe_workflow.py`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:** workflow 只含 `workflow_dispatch`，`runs-on: macos-26`，`permissions: contents: read`；脚本产物根由 `CI_ARTIFACT_ROOT` 指定；NumPy 版本由现有 baker 兼容范围核实后固定，不盲目沿用草案版本。

- [ ] **Step 1: 写 RED 契约。** 检查 manual-only、macos-26、Xcode_26.6、真实 Mac／iOS engine、三配方 write／check／rebake／benchmark、pipefail+tee+always logs、Debug／Release unsigned、无 push／签名／IPA export／设备测试宣称。
- [ ] **Step 2: 实现管线。** 依次执行 engine all、Git-byte stage、build_engine_ios、check-lock、三配方烘焙到 `$CI_ARTIFACT_ROOT/Generated/Resources/Preview`、独立复烤到 `$CI_ARTIFACT_ROOT/Rebake/Resources/Preview` 并 cmp、validate check／benchmark、颜色报告、gpu_smoke／math／minilab、build_preview_metallib。
- [ ] **Step 3: 构建前注入当次真实资产。** `mkdir -p ios/FilmCamera/Resources/Preview` 后把 Generated 中三个 manifest 和三个 431244-byte LUT 复制进去，再运行 `(cd ios/FilmCamera && xcodegen generate)`。若任一缺失立即失败；禁止回退 identity LUT。
- [ ] **Step 4: 构建 unsigned App。** 分别执行：

```bash
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$CI_ARTIFACT_ROOT/DerivedData-Debug" \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$CI_ARTIFACT_ROOT/DerivedData-Release" \
  CODE_SIGNING_ALLOWED=NO build
```

仅对实际存在的 Release `FilmCamera.app` 用 ditto 打包 `FilmCamera-unsigned.app.zip` 并生成 SHA-256；这不是 IPA。
- [ ] **Step 5: 编写 workflow。** checkout、setup-python、固定依赖、`sudo xcode-select -s /Applications/Xcode_26.6.app`、打印 `xcodebuild -version`、检查 Metal／metallib、按需安装 XcodeGen；主管线 tee 日志。成功时上传 Generated Preview、validation、metallib、EngineResources、unsigned zip／SHA；always 上传 logs 和验证边界说明。
- [ ] **Step 6: 只运行本机验证。** `python ios/FilmCamera/tools/test_ios_recipe_workflow.py`、全部 Python 测试、source contract、`bash -n ios/FilmCamera/tools/ci_ios_recipes.sh`、`git diff --check`。不得宣称 Actions 已运行。提交 `ci: add manual iOS recipe validation build`，不 push。

## Phase 4 Exit Gate

- [ ] 三款 recipe、材料闭包、许可与准确显示名完成；日光 wire／preview 无回归。
- [ ] RecipeStore、full render 分发、快门快照、v1→v2、恢复、持久化和三按钮 UI 源码审查通过。
- [ ] Windows 可执行的纯数据／源码测试全部有真实日志；未执行 Apple 项明确标记。
- [ ] Mac 真实烘焙、复烤一致、benchmark、LUT-only、Metal 编译和 unsigned App 构建完成；partial 不算通过。
- [ ] 真机签名安装、物理相机、XCTest、性能、Display P3 与样片目视评审分别记录，未执行不得宣称“APP 已跑通”。
- [ ] 云工作流只有取得 owner 明确 push／trigger 授权后才可执行；所有提交先保留本地。

## External Unlocks

1. 云执行：owner 授权把分支 push 到 `JamesQiu2005/SpektraLab` 并手动触发 Actions；仓库启用 Actions 且有可用额度／网络。
2. 真机：有效 Apple 签名团队／描述文件、iPhone 15 或更新设备、相机与相册权限。
3. 审美：合法真实样片、拍摄条件和人工评审；此前只称首轮配方。
4. parity：正确的 Python reference checkout 与虚拟环境；缺失时标未执行。
5. 发布：unsigned App、签名 IPA、TestFlight、App Store 是不同交付物，GPL 与分发兼容性另行审查。
