# iOS Film Preview Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 为现有 FilmCamera 增加日光 250D 实时胶片近似预览：AVFoundation 帧经 `CVMetalTextureCache` 进入 Metal，使用由同一 LookRecipe 和真实引擎离线生成的 33³ LUT，叠加固定种子的轻颗粒与低成本光晕，正确显示 Display P3；资源切换具备竞态防护，热与内存降级只影响预览，既有 12 MP full render 拍摄链路保持不变。

**Architecture:** Mac 创作端读取唯一规范 LookRecipe，通过 shipping engine 的 C ABI 渲染点wise RGB atlas，生成带哈希、轴序和色彩域声明的 3D LUT。iPhone 不生成 LUT、不逐帧调用引擎；独立视频输出只保留最新帧，两个 `CVMetalTexture` 直接进入离线编译的 safe-math Metal pass。预览模型以 generation 丢弃过期资源，保留上一可用 LUT；只有没有可用资产或输入色彩不受支持时才明确回退原生取景。快门仍快照当前设置和随机成片种子，经既有串行队列调用 `spk_render(session, "full", ...)`。

**Tech Stack:** Swift 5、SwiftUI、AVFoundation、Core Video、Metal、MetalKit、CryptoKit、XCTest、XcodeGen；既有 C++20／Metal C ABI；Mac 端 Python、NumPy 与既有 `engine/tests/spk_ctypes.py` 仅用于测试和离线资产生成。

## Global Constraints

- 设计依据为 `docs/specs/2026-11-24-iphone-film-camera-design.md` §3、§5、§10、§11；本计划只覆盖阶段 3，不增加胶卷选择 UI、原创配方、后期编辑、视频拍摄、48 MP 或 ProRAW。
- 执行基线采用用户给定的工作树 HEAD `270d0a1`；编写计划时未用 Git 复核。阶段 1／2 源码已经存在，不据此宣称其 Apple 构建或真机门槛已通过。
- 所有命令从隔离工作树根执行。每个任务先证明新增测试 RED，再实现到 GREEN；只提交本任务文件，不 push、不合并 main。
- **本计划有意修改 `API-SPEC-callable-render-service.md`**：在既有 `spk_open`／`spk_open_device` 的开放 JSON 中增加 open-only 布尔键 `lut_mode`。它与 `product_defaults` 一样不是 `params_schema` 字段，不新增 C 函数。契约文档、实现和测试必须进入任务 1 的同一提交。
- 不修改 `AGENTS.md`、`ARCHITECTURE.md`、`CONTRACT-*`；不修改材料 Profile、81×5 nm 光谱、log exposure 轴或既有 `3e-5` parity 标准。
- `lut_mode` 必须在 `digest()` 前设置 `Params.debug.lut_mode`，由既有逻辑关闭自动曝光、空间效果和随机效果。仅手关 grain／halation／glare 不足以证明 LUT 是点wise 映射，尤其不能留下 DIR 扩散造成 atlas 色块串色。
- 既有完整成片 wire 的字段和值不得变化。规范 recipe 只改变参数来源，不改变 `Daylight250D.wire(settings:grainSeed:)` 的结果；完整成片继续使用 ProPhoto 输入／输出、balanced auto exposure、完整空间／随机模型及既有 `OutputTransformer`。
- 完整成片固定走 `spk_render(session, "full", ...)`；不得改成 `live`／`preview`，不得降低成片分辨率、关闭节点或把预览帧送入成片队列。
- 预览 LUT 是 Display P3 encoded → Display P3 encoded 的近似资产，不宣称与“ProPhoto 输出后再经 withoutLightness OutputTransformer”逐像素等价。必须分别测量 LUT 插值误差和端到端预览／成片差异。
- 预览曝光是在线性 Display P3 中乘以 `2^EV` 后重新编码并采 LUT；它不是完整引擎内部曝光节点的逐像素复现。该近似必须写入资产契约并纳入色差验收。
- 只接受经实际 `CVBuffer` 附件验证的 P3 D65 色原、BT.709 YCbCr 矩阵及已支持的 transfer function。请求过 `AVCaptureColorSpace.P3_D65` 不等于帧一定是 P3；附件缺失或不符时不得猜矩阵、不得贴错误色彩标签。
- 预览不支持输入时保留拍照能力并显示原生取景及原因；不得使用单位 LUT、手调替代 LUT 或静默原图冒充胶片预览。缺失版本化资产时，阶段 3 Exit Gate 不通过。
- 颗粒哈希只由源像素坐标和 recipe 固定种子决定，不得包含 frame index、时间或随机数。热／内存策略只能修改预览 uniforms 和 drawable 分辨率，不得改写 `CaptureSettings`、成片 `grainSeed` 或 full wire。
- `preview.metal` 放在 App `Sources` 之外，由脚本显式以 iphoneos、iOS 17、`-fmetal-math-mode=safe` 和 `-fmetal-math-fp32-functions=precise` 离线编译为独立 `preview.metallib`；不得让 Xcode 编译 `.metal`。
- 预览生产路径禁止 CPU 逐像素拷贝、`getBytes`、`spk_open`、`spk_render` 和 `waitUntilCompleted()`。命令完成前必须持有 pixel buffer、输入纹理和 LUT；测试中的同步 readback 不得复制进生产路径。
- 生成并跟踪 LUT、manifest 和规范 recipe；`preview.metallib`、`.xcodeproj`、DerivedData、静态库、EngineResources、签名、验证报告和测试照片不入库。
- 当前 Windows 只能做源码和纯数据测试。Xcode、XCTest、Metal、相机、Display P3、热、内存和性能结论必须在 Apple 环境验收；Mac generic build 只证明编译。
- 引擎或契约变更须运行既有 parity 和 Mac gate；提交信息记录实际 gate summary。不得把跳过、缺资源或 incomplete 当作通过。

## Assumptions

- 阶段 3 生产配方只有 `original.daylight_250d`，但资源准备接口使用 recipe ID 和 generation，以便后续配方切换不会发生慢 A 覆盖快 B。
- LUT 尺寸固定为 33³。atlas 宽 `33×33=1089`、高 33；`x=b×33+r`、`y=g`。二进制表格轴为 `z=B、y=G、x=R`，R 最快，连续布局等价于 NumPy `(B,G,R,3)`，每通道 little-endian float32。
- 规范 recipe 文件本身必须等于规范序列化结果：UTF-8、`sort_keys=True`、`separators=(",", ":")`、`ensure_ascii=False`，末尾恰好一个换行。SHA-256 直接针对这些原始规范字节，Swift 不再序列化，以避免数字和转义差异。
- 预览颗粒与光晕的强度、阈值、半径和固定种子属于同一 LookRecipe 的 `preview` 部分，并参与 recipe SHA；不允许在 shader 中另藏一套与配方无关的调色参数。
- 33³ `rgba32Float` 3D 纹理的线性采样能力必须由实际 iPhone 测试确认；若基线设备不支持，不得静默换成最近邻或降低精度，阶段 3 保持未完成并重新评审资产格式。
- iPhone 15 基线设备应进入真实 P3 预览验收；不支持 P3 视频输入的其他设备可以明确回退原生取景，但不能因此判定基线设备验收通过。
- 离线 LUT 插值验收预算预先固定为：标准色卡与中性灰阶的 ΔE00 中位数不大于 2.0、P95 不大于 5.0，且不得有 NaN／Inf。这是待验证的工程预算，不是已有实测结果，也不得在失败后为通过而后台上调。
- 环境变量 `DEVICE_UDID`、`DEVELOPMENT_TEAM` 和 `REF` 分别指向实际测试机、签名团队和既有 Python reference checkout。所有性能数字只记录实测结果，不预设帧率或帧耗时承诺。

---

## File Map

| 文件 | 责任 |
|---|---|
| `ios/FilmCamera/Resources/Recipes/original.daylight_250d.json` | 唯一规范 LookRecipe；完整 wire 默认值与预览参数 |
| `ios/FilmCamera/Sources/Recipe/Daylight250D.swift` | 从规范 recipe 生成与阶段 2 完全一致的 full wire |
| `engine/src/pipeline/engine.cpp` | 解析 open-only `lut_mode`，在 digest 前启用既有点wise 模式 |
| `API-SPEC-callable-render-service.md` | 记录 `lut_mode` 的类型、默认值、优先级和限制 |
| `engine/tests/preview_lut_mode_checks.py` | shipping dylib 的默认不变、类型拒绝、resolved params 和点wise 验证 |
| `ios/FilmCamera/tools/bake_preview_lut.py` | Mac 端 atlas 渲染、轴转换、哈希、manifest 和资产校验 |
| `ios/FilmCamera/tools/test_bake_preview_lut.py` | 不依赖 Xcode 的网格、轴序、规范化和损坏资产测试 |
| `ios/FilmCamera/Resources/Preview/` | 版本化 LUT 与 manifest |
| `ios/FilmCamera/PreviewShaders/preview.metal` | YCbCr 解码、CCTF、3D LUT、固定种子颗粒和轻光晕 |
| `ios/FilmCamera/tools/build_preview_metallib.sh` | iphoneos safe-math 离线编译与目标校验 |
| `ios/FilmCamera/Sources/Camera/PreviewInputFormat.swift` | 实际像素格式和 CVBuffer 色彩附件的严格解析 |
| `ios/FilmCamera/Sources/Camera/CameraController.swift` | 增加最新帧视频输出，保留既有 12 MP photo output |
| `ios/FilmCamera/Sources/Preview/PreviewAsset.swift` | manifest、recipe 和 LUT 哈希验证及 3D 纹理上传 |
| `ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift` | `CVMetalTextureCache`、最新帧、GPU 生命周期和 Metal pass |
| `ios/FilmCamera/Sources/Preview/MetalCameraPreview.swift` | P3 `MTKView`、方向、aspect-fill 与 SwiftUI 承载 |
| `ios/FilmCamera/Sources/Preview/PreviewQualityPolicy.swift` | 只作用于预览的热／内存降级 |
| `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift` | 异步资源准备、generation 防竞态和原生 fallback 状态 |
| `ios/FilmCamera/Sources/Camera/NativeCameraPreview.swift` | 保留原生 fallback；orientation source 改为弱持有通用 `UIView` |
| `ios/FilmCamera/Sources/UI/CameraScreen.swift` | 胶片近似预览／原生 fallback 与状态文案 |
| `ios/FilmCamera/Sources/App/FilmCameraApp.swift` | 组装共享 Metal device、预览 renderer、model 和相机 sink |
| `ios/FilmCamera/tools/preview_color_report.py` | 离线 LUT 插值与端到端色差报告 |
| `ios/FilmCamera/tools/source_contract.py` | wire、资源、safe-math、预览边界和 full path 静态契约 |
| `ios/FilmCamera/Tests/` | recipe、输入附件、LUT、渲染、竞态、热策略和既有拍摄回归 |

## Task 1: 固化唯一 LookRecipe 并开放真实点wise LUT bake 模式

**Files:**
- Create: `ios/FilmCamera/Resources/Recipes/original.daylight_250d.json`
- Create: `engine/tests/preview_lut_mode_checks.py`
- Modify: `ios/FilmCamera/Sources/Recipe/Daylight250D.swift`
- Modify: `ios/FilmCamera/Tests/RecipeAndSettingsTests.swift`
- Modify: `engine/src/pipeline/engine.cpp`
- Modify: `API-SPEC-callable-render-service.md`
- Modify: `ios/FilmCamera/tools/source_contract.py`
- Modify: `ios/FilmCamera/project.yml`

**Interfaces:**
- Consumes: 既有 `Params.debug.lut_mode`、`digest()`、`spk_open`、`spk_open_device`。
- Produces: open-only `lut_mode: bool=false`；规范 recipe；保持原签名的 `Daylight250D.wire(settings:grainSeed:)`。
- Invariants: `lut_mode` 不进入 `params_schema`；full wire 不含 `lut_mode`；缺省和显式 false 不改变任何现有渲染。

- [ ] **Step 1: 添加精确 full-wire、资源规范和引擎 RED 测试**

将 `RecipeAndSettingsTests.testWireUsesDaylight250DAndSnapshotsControls()` 扩展为比较完整字典，而不是只抽查少数字段：

```swift
func testCanonicalRecipePreservesEveryFullWireField() throws {
    let settings = CaptureSettings(
        exposureCompensationEV: 1.5,
        grainEnabled: false,
        halationEnabled: true
    )
    let data = try XCTUnwrap(
        Daylight250D.wire(settings: settings, grainSeed: 42).data(using: .utf8)
    )
    let actual = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    let expected: [String: Any] = [
        "product_defaults": true,
        "film_stock": "kodak_vision3_250d",
        "print_stock": "kodak_2383",
        "film_format_mm": 36.0,
        "input_color_space": "ProPhoto RGB",
        "input_cctf_decoding": false,
        "output_color_space": "ProPhoto RGB",
        "output_cctf_encoding": true,
        "auto_exposure": true,
        "auto_exposure_method": "balanced",
        "exposure_compensation_ev": 1.5,
        "grain_active": false,
        "grain_sublayers_active": false,
        "grain_amount": 1.0,
        "grain_seed": 42,
        "halation_active": true,
        "halation_amount": 1.0,
        "halation_scatter_amount": 1.0,
        "antihalation_removed": false,
        "glare_active": true,
        "glare_amount": 1.0,
        "print_exposure": 1.0,
        "filter_shift_scale": 40.0,
        "preflash_exposure": 0.0,
        "scan_film": false,
        "extended_dynamic_range": false
    ]
    XCTAssertEqual(actual.count, expected.count)
    XCTAssertEqual(Set(actual.keys), Set(expected.keys))
    for (key, expectedValue) in expected {
        let actualValue = try XCTUnwrap(actual[key], key)
        switch expectedValue {
        case let expectedBool as Bool:
            let actualBool = try XCTUnwrap(actualValue as? Bool, key)
            XCTAssertEqual(actualBool, expectedBool, key)
        case let expectedDouble as Double:
            let actualDouble = try XCTUnwrap(actualValue as? Double, key)
            XCTAssertEqual(actualDouble, expectedDouble, key)
        case let expectedInt as Int:
            let actualInt = try XCTUnwrap(actualValue as? Int, key)
            XCTAssertEqual(actualInt, expectedInt, key)
        case let expectedString as String:
            let actualString = try XCTUnwrap(actualValue as? String, key)
            XCTAssertEqual(actualString, expectedString, key)
        default:
            XCTFail("Unsupported expected value type for \(key)")
        }
    }
    XCTAssertNil(actual["lut_mode"])
}
```

新增 `preview_lut_mode_checks.py`，先使用未修改的 shipping dylib 运行：

```python
def test_lut_mode_resolves_pointwise_params(engine, atlas, recipe):
    delta = bake_delta(recipe)
    with engine.open(atlas, delta) as session:
        params = session.reply["params"]
        assert params["auto_exposure"] is False
        assert params["exposure_compensation_ev"] == 0
        assert params["grain_active"] is False
        assert params["halation_active"] is False
        assert params["glare_active"] is False
        assert params["scanner_white_correction"] is False
        assert params["scanner_black_correction"] is False
        assert params["print_exposure"] == 1
```

同时覆盖：

- `lut_mode=False` 与不传该键的同一小图 full render RGBA16 完全相同。
- `lut_mode="true"`、`1`、`null` 被拒绝并指明键名。
- `lut_mode=True` 后调用会重建 stock 的 `spk_set_params`，点wise 模式仍然保留。
- 从 atlas 选取黑、白、R、G、B、中性灰和两个非轴中间色，分别渲染均匀 8×8 图；每个直接渲染的中心像素必须与 atlas 对应单元一致，以实际像素证明没有 DIR／blur 串色。

Run on Windows:

```bat
py -3 ios/FilmCamera/tools/source_contract.py
```

Expected: FAIL，规范 recipe 尚不存在，且 wire 契约仍只读取 Swift 字典。

Run on Mac against the pre-change dylib:

```bash
PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  engine/tests/preview_lut_mode_checks.py
```

Expected: FAIL，旧引擎把 `lut_mode` 当作未知 wire 字段拒绝。

- [ ] **Step 2: 创建规范 recipe，并保持 Swift full wire 完全不变**

`original.daylight_250d.json` 使用以下结构；`wire` 包含上述全部固定字段和默认动态值，`preview` 是资产契约的一部分：

```json
{
  "schema_version": 1,
  "id": "original.daylight_250d",
  "revision": 1,
  "display_name": "日光 250D",
  "wire": {
    "product_defaults": true,
    "film_stock": "kodak_vision3_250d",
    "print_stock": "kodak_2383",
    "film_format_mm": 36.0,
    "input_color_space": "ProPhoto RGB",
    "input_cctf_decoding": false,
    "output_color_space": "ProPhoto RGB",
    "output_cctf_encoding": true,
    "auto_exposure": true,
    "auto_exposure_method": "balanced",
    "exposure_compensation_ev": 0.0,
    "grain_active": true,
    "grain_sublayers_active": true,
    "grain_amount": 1.0,
    "grain_seed": 1,
    "halation_active": true,
    "halation_amount": 1.0,
    "halation_scatter_amount": 1.0,
    "antihalation_removed": false,
    "glare_active": true,
    "glare_amount": 1.0,
    "print_exposure": 1.0,
    "filter_shift_scale": 40.0,
    "preflash_exposure": 0.0,
    "scan_film": false,
    "extended_dynamic_range": false
  },
  "preview": {
    "lut_size": 33,
    "seed": 250003,
    "input_color_space": "Display P3",
    "input_cctf_decoding": true,
    "output_color_space": "Display P3",
    "output_cctf_encoding": true,
    "grain_strength": 0.025,
    "halation_threshold": 0.72,
    "halation_strength": 0.08,
    "halation_radius_px": 2
  }
}
```

落盘时将文件写成约定的紧凑规范形式，而不是保留上述展示缩进。

`Daylight250D.wire` 从 bundle 读取 recipe 的 `wire`，只覆盖四个动态组：

```swift
wire["exposure_compensation_ev"] = settings.exposureCompensationEV
wire["grain_active"] = settings.grainEnabled
wire["grain_sublayers_active"] = settings.grainEnabled
wire["grain_seed"] = grainSeed
wire["halation_active"] = settings.halationEnabled
wire["glare_active"] = settings.halationEnabled
```

保留既有 seed 范围校验和 `.sortedKeys` 输出。缺资源、根对象错误、recipe ID 不符或缺 wire 字段时抛出 `RecipeError.invalidResource`，不得回退到手写字典。

在 `project.yml` 的 App 和 test target 中加入：

```yaml
      - path: Resources
        type: folder
        buildPhase: resources
```

更新 `source_contract.py`，从规范 JSON 的 `wire` 校验字段；只允许 `product_defaults` 作为额外开放键。另加测试确保完整 Swift 路径没有向 wire 写入 `lut_mode`。

- [ ] **Step 3: 在两个 open 入口的共同实现中解析 `lut_mode`**

在 `open_frame` 中与 `product_defaults` 一起、于 `validate_delta` 之前取出开放键：

```cpp
constexpr const char* kLutModeKey = "lut_mode";

auto take_open_bool = [](Json& object, const char* key, bool& value) -> bool {
    if (!object.has(key)) return true;
    const Json& item = object.at(key);
    if (!item.is_bool()) {
        g_error = std::string(key) + " must be a boolean";
        return false;
    }
    value = item.as_bool();
    return true;
};

bool product_defaults = false;
bool lut_mode = false;
if (!take_open_bool(delta, kProductDefaultsKey, product_defaults) ||
    !take_open_bool(delta, kLutModeKey, lut_mode)) {
    return nullptr;
}
Json rest = Json::object();
for (const auto& kv : delta.fields()) {
    if (kv.first != kProductDefaultsKey && kv.first != kLutModeKey) {
        rest.set(kv.first, kv.second);
    }
}
delta = std::move(rest);
```

在 `spk_session` 保存 `bool lut_mode = false`。开放时按以下顺序执行：

```cpp
session->product_defaults = product_defaults;
session->lut_mode = lut_mode;
apply_delta(session->params, delta);
apply_product_defaults(session->params, session->product_defaults);
session->params.debug.lut_mode = session->lut_mode;
session->params.settings.working_precision = "float32";
if (!digest(session->params, engine->neutral_filters, error)) {
    g_error = error;
    return nullptr;
}
```

stock rebuild 中，在 `digest(fresh, ...)` 前重新设置：

```cpp
apply_product_defaults(fresh, session->product_defaults);
fresh.debug.lut_mode = session->lut_mode;
```

不得把 `lut_mode` 添加进 `kFields`、`read_params` 或 live-mutable 集合。

在 API spec 新增小节，明确：

- 键位于 `spk_open`／`spk_open_device` 的 params delta 顶层。
- 默认 false，只接受 JSON boolean。
- 它是开放时模式，不是材料参数、tier 或新渲染入口。
- true 调用既有 `Params.debug.lut_mode` 后再 digest。
- 自动曝光、EV、空间效果和随机效果的覆盖以 digest 结果为准。
- stock rebuild 必须保留此模式。
- 该键供受控 LUT 创作端使用，不允许手机逐帧调用。

- [ ] **Step 4: 运行引擎、recipe 和 Mac 契约 gate**

Run on Mac:

```bash
engine/build.sh dylib
PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  engine/tests/preview_lut_mode_checks.py

export PYTHONPATH="$REF/src:$PWD/engine/tests"
"$REF/.venv/bin/python" engine/tests/parity_setup.py
"$REF/.venv/bin/python" engine/tests/parity_schema.py
"$REF/.venv/bin/python" engine/tests/parity_render.py
"$REF/.venv/bin/python" engine/tests/parity_session.py
"$REF/.venv/bin/python" engine/tests/parity_grain.py
"$REF/.venv/bin/python" engine/tests/parity_lut.py
engine/build.sh all
engine/build/gpu_smoke engine/resources/spektralab.metallib
engine/tests/check_math_guard.sh

bash engine/tools/build_engine_ios.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/RecipeAndSettingsTests test
```

Mac App 和共享契约 gate：

```bash
app/SpektraLab/tools/build_engine_mac.sh
(cd app/SpektraLab && python3 gen_project.py)
xcodebuild -project app/SpektraLab/SpektraLab.xcodeproj \
  -scheme SpektraLab -configuration Debug \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath app/SpektraLab/build/DerivedData build
xcodebuild -project app/SpektraLab/SpektraLab.xcodeproj \
  -scheme SpektraLab -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath app/SpektraLab/build/DerivedData build
(cd app/SpektraLab && SPEKTRALAB_REFERENCE_ROOT="$REF" \
  python3 tools/gate.py change)
```

Expected: 新增引擎和 recipe 测试 GREEN；`parity_schema` 不出现新参数行；既有 parity 保持原标准；gate 不得以 incomplete 或 skip 作为通过。

- [ ] **Step 5: 提交同一组 recipe、ABI、文档和测试**

```bash
git add engine/src/pipeline/engine.cpp engine/tests/preview_lut_mode_checks.py \
  API-SPEC-callable-render-service.md \
  ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  ios/FilmCamera/Sources/Recipe/Daylight250D.swift \
  ios/FilmCamera/Tests/RecipeAndSettingsTests.swift \
  ios/FilmCamera/tools/source_contract.py ios/FilmCamera/project.yml
git diff --check
git commit -m "feat: add auditable pointwise preview LUT mode"
```

提交信息另附实际 `gate.py change` summary。

## Task 2: 用 shipping engine 生成可重建的 33³ LUT 与 manifest

**Files:**
- Create: `ios/FilmCamera/tools/bake_preview_lut.py`
- Create: `ios/FilmCamera/tools/test_bake_preview_lut.py`
- Create: `ios/FilmCamera/Resources/Preview/original.daylight_250d.rgba32f`
- Create: `ios/FilmCamera/Resources/Preview/original.daylight_250d.json`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**
- Consumes: 规范 recipe、`spk_ctypes.Engine.open`、`Session.render("full")`、Mac dylib 和 EngineResources。
- Produces: `33×33×33×3` little-endian float32 LUT、SHA-256 manifest。
- CLI: `--library`、`--resources`、`--recipe`、`--output`、`--write`、`--check`；`--check` 不重渲染，`--write` 必须验证点wise 后原子写入。

- [ ] **Step 1: 先写轴序、规范化、哈希和损坏输入测试**

```python
class PreviewBakeTests(unittest.TestCase):
    def test_atlas_maps_rgb_to_expected_cells(self):
        atlas = make_atlas(33)
        self.assertEqual(atlas.shape, (33, 1089, 3))
        np.testing.assert_array_equal(atlas[0, 0], [0, 0, 0])
        np.testing.assert_array_equal(atlas[0, 32], [1, 0, 0])
        np.testing.assert_array_equal(atlas[0, 33], [0, 0, 1 / 32])
        np.testing.assert_array_equal(atlas[32, 1088], [1, 1, 1])

    def test_rgba16_atlas_becomes_b_g_r_fastest_table(self):
        rgba = np.zeros((33, 1089, 4), dtype=np.uint16)
        rgba[7, 2 * 33 + 5, :3] = [50000, 30000, 10000]
        rgba[..., 3] = 65535
        table = atlas_to_lut(rgba, 33)
        self.assertEqual(table.shape, (33, 33, 33, 3))
        np.testing.assert_allclose(
            table[2, 7, 5],
            np.array([50000, 30000, 10000], dtype=np.float32) / 65535
        )

    def test_recipe_hash_uses_canonical_raw_bytes(self):
        raw = canonical_recipe_bytes(load_recipe(RECIPE))
        self.assertEqual(raw, RECIPE.read_bytes())
        self.assertEqual(len(recipe_sha256(raw)), 64)

    def test_wrong_length_non_finite_and_hash_are_rejected(self):
        manifest = valid_test_manifest()
        with self.assertRaises(ValueError):
            validate_lut_bytes(b"short", manifest)
        bad = np.full(33 ** 3 * 3, np.nan, dtype="<f4").tobytes()
        with self.assertRaises(ValueError):
            validate_lut_bytes(bad, manifest)
```

Run:

```bat
py -3 ios/FilmCamera/tools/test_bake_preview_lut.py
```

Expected: FAIL，生成模块尚不存在。

- [ ] **Step 2: 实现真实 atlas 渲染和明确的数据布局**

核心转换固定为：

```python
def make_atlas(size: int) -> np.ndarray:
    y, x = np.indices((size, size * size), dtype=np.float32)
    red = np.mod(x, size) / (size - 1)
    green = y / (size - 1)
    blue = np.floor(x / size) / (size - 1)
    return np.ascontiguousarray(
        np.stack((red, green, blue), axis=-1),
        dtype=np.float32,
    )


def bake_delta(recipe: dict) -> dict:
    delta = dict(recipe["wire"])
    preview = recipe["preview"]
    delta.update({
        "input_color_space": preview["input_color_space"],
        "input_cctf_decoding": preview["input_cctf_decoding"],
        "output_color_space": preview["output_color_space"],
        "output_cctf_encoding": preview["output_cctf_encoding"],
        "lut_mode": True,
    })
    return delta


def atlas_to_lut(rgba: np.ndarray, size: int) -> np.ndarray:
    if rgba.shape != (size, size * size, 4):
        raise ValueError(f"unexpected atlas result: {rgba.shape}")
    if not np.all(rgba[..., 3] == 65535):
        raise ValueError("atlas contains a non-opaque pixel")
    table = np.empty((size, size, size, 3), dtype="<f4")
    for blue in range(size):
        for green in range(size):
            for red in range(size):
                table[blue, green, red] = (
                    rgba[green, blue * size + red, :3].astype(np.float32) / 65535.0
                )
    if not np.isfinite(table).all():
        raise ValueError("LUT contains NaN or Inf")
    return table
```

通过 `Engine.open(atlas, bake_delta(recipe))` 和 `session.render("full")` 获取数据，让 `spk_ctypes` 处理 `row_stride_px` 和 `spk_result_free`。不得调用 `spk_preview_stock_lut`、`spk_print_lut_table` 或 `live`／`preview` tier。

manifest 至少包含：

```json
{
  "format": "spektralab.preview.rgb3d.v1",
  "recipe_id": "original.daylight_250d",
  "recipe_revision": 1,
  "recipe_sha256": "<由实际规范字节计算>",
  "lut_file": "original.daylight_250d.rgba32f",
  "lut_sha256": "<由实际 LUT 字节计算>",
  "lut_size": 33,
  "data_type": "float32",
  "endianness": "little",
  "channel_order": "RGB",
  "axis_order": "z=B,y=G,x=R; R fastest",
  "atlas_layout": "x=B*33+R,y=G",
  "bake_tier": "full",
  "bake_overrides": {
    "lut_mode": true,
    "input_color_space": "Display P3",
    "input_cctf_decoding": true,
    "output_color_space": "Display P3",
    "output_cctf_encoding": true
  },
  "preview_seed": 250003,
  "grain_strength": 0.025,
  "halation_threshold": 0.72,
  "halation_strength": 0.08,
  "halation_radius_px": 2,
  "engine_build_info": "<从实际 shipping dylib 读取>",
  "asset_license": "CC BY-SA 4.0"
}
```

生成命令写入正式文件时，manifest 中不得保留尖括号说明文本；它们只表示此处不预造实测哈希。

- [ ] **Step 3: 在 Mac 上生成两次并验证确定性、点wise 和资产完整性**

Run:

```bash
engine/build.sh dylib
PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  ios/FilmCamera/tools/bake_preview_lut.py \
  --library engine/build/libspektralab_engine.dylib \
  --resources engine/resources \
  --recipe ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  --output ios/FilmCamera/Resources/Preview --check
```

Expected: FAIL，正式 LUT 尚不存在。

```bash
PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  ios/FilmCamera/tools/bake_preview_lut.py \
  --library engine/build/libspektralab_engine.dylib \
  --resources engine/resources \
  --recipe ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  --output ios/FilmCamera/Resources/Preview --write

PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  ios/FilmCamera/tools/bake_preview_lut.py \
  --library engine/build/libspektralab_engine.dylib \
  --resources engine/resources \
  --recipe ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  --output ios/FilmCamera/Resources/Preview --check

python3 ios/FilmCamera/tools/test_bake_preview_lut.py
python3 ios/FilmCamera/tools/source_contract.py
```

第二次独立 bake 到 ignored 临时目录，比较正式 LUT 与临时 LUT 的 SHA-256；必须一致。`--check` 还必须重算 recipe SHA、LUT SHA、字节数、有限数值、尺寸、轴序和 bake 参数。任何缺失或腐败均失败，不生成单位 LUT。

- [ ] **Step 4: 提交版本化创作资产**

```bash
git add ios/FilmCamera/tools/bake_preview_lut.py \
  ios/FilmCamera/tools/test_bake_preview_lut.py \
  ios/FilmCamera/Resources/Preview/original.daylight_250d.rgba32f \
  ios/FilmCamera/Resources/Preview/original.daylight_250d.json \
  ios/FilmCamera/tools/source_contract.py
git diff --check
git commit -m "feat: bake Daylight 250D preview LUT from recipe"
```

## Task 3: 建立独立 safe-math preview.metallib 和基础 LUT shader

**Files:**
- Create: `ios/FilmCamera/PreviewShaders/preview.metal`
- Create: `ios/FilmCamera/tools/build_preview_metallib.sh`
- Create: `ios/FilmCamera/Tests/PreviewShaderTests.swift`
- Modify: `ios/FilmCamera/project.yml`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**
- Produces: `ios/build/preview-iphoneos/preview.metallib`。
- Metal functions: `previewVertex`、`previewFragment`。
- `PreviewUniforms` 固定 32 字节：四个 Float，后接四个 UInt32；Swift／Metal 布局测试必须一致。

- [ ] **Step 1: 添加构建和资源契约 RED 测试**

新增静态断言：

- 编译脚本包含 iphoneos、iOS 17、safe 和 precise 四个必要参数。
- `project.yml` 不包含 `PreviewShaders` source，且 App／test 都打包生成的 `preview.metallib`。
- `preview.metal` 中 `spow`、`cctf_decode_mode`、`cctf_encode_mode` 与 `engine/src/shaders/nodes.metal` 对应函数逐字一致。
- 预览生产源码不得出现 `waitUntilCompleted`、`getBytes`、`spk_render`、`spk_open`。
- `CIRAWFilter`、`isProRAWEnabled`、`captureVideo` 禁令保持不变；仅移除对 `CVMetalTextureCache` 的旧禁令，正向契约在任务 5 添加。

`PreviewShaderTests` 在真机加载 bundle 中的独立库：

```swift
func testOfflinePreviewLibraryHasEntryPointsAndSafeUniformLayout() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let url = try XCTUnwrap(Bundle.main.url(forResource: "preview", withExtension: "metallib"))
    let library = try device.makeLibrary(URL: url)
    XCTAssertNotNil(library.makeFunction(name: "previewVertex"))
    XCTAssertNotNil(library.makeFunction(name: "previewFragment"))
    XCTAssertEqual(MemoryLayout<PreviewUniforms>.size, 32)
    XCTAssertEqual(MemoryLayout<PreviewUniforms>.stride, 32)
}
```

Run:

```bat
py -3 ios/FilmCamera/tools/source_contract.py
```

Expected: FAIL，shader 和编译脚本尚不存在。

- [ ] **Step 2: 实现基础 Metal pass，复用既有 CCTF 函数文本**

`PreviewUniforms` 在两种语言中保持以下顺序：

```swift
struct PreviewUniforms: Equatable {
    var exposureEV: Float
    var grainStrength: Float
    var halationStrength: Float
    var halationThreshold: Float
    var seed: UInt32
    var transferMode: UInt32
    var flags: UInt32
    var halationRadius: UInt32
}
```

```metal
struct PreviewUniforms {
    float exposureEV;
    float grainStrength;
    float halationStrength;
    float halationThreshold;
    uint seed;
    uint transferMode;
    uint flags;
    uint halationRadius;
};
```

基础 fragment 的执行顺序固定为：

1. 从 full-range biplanar Y／CbCr 采样。
2. 使用 BT.709 full-range 矩阵解码到 encoded P3 RGB。
3. 按帧附件选择既有 CCTF mode：sRGB 为 0，BT.709 为 3。
4. 在线性 P3 中应用 `exp2(exposureEV)`。
5. 使用既有 sRGB CCTF mode 0 编码一次。
6. 以半 texel 修正坐标采样 3D LUT。
7. 返回 P3 encoded RGB 和 alpha 1，不再次 gamma。

核心采样代码：

```metal
constant float kFullRange709[9] = {
    1.0f,  0.0f,       1.5748f,
    1.0f, -0.187324f, -0.468124f,
    1.0f,  1.8556f,    0.0f
};

float3 ycc = float3(y, chroma.x - 0.5f, chroma.y - 0.5f);
float3 rgb;
rgb.r = ycc.x + kFullRange709[2] * ycc.z;
rgb.g = ycc.x + kFullRange709[4] * ycc.y + kFullRange709[5] * ycc.z;
rgb.b = ycc.x + kFullRange709[7] * ycc.y;

float3 linear = float3(
    cctf_decode_mode(rgb.r, uniforms.transferMode),
    cctf_decode_mode(rgb.g, uniforms.transferMode),
    cctf_decode_mode(rgb.b, uniforms.transferMode)
);
linear = max(linear, 0.0f) * exp2(uniforms.exposureEV);

float3 encoded = clamp(float3(
    cctf_encode_mode(linear.r, 0u),
    cctf_encode_mode(linear.g, 0u),
    cctf_encode_mode(linear.b, 0u)
), 0.0f, 1.0f);

float size = float(lut.get_width());
float3 coordinate = (encoded * (size - 1.0f) + 0.5f) / size;
float3 graded = lut.sample(lutSampler, coordinate).rgb;
```

`lutSampler` 使用 `.linear` 和 `.clampToEdge`。本任务将 grain／halation flags 保留为 0，效果在任务 6 添加。

- [ ] **Step 3: 编译、检查目标并打包独立 metallib**

`build_preview_metallib.sh` 使用 `set -euo pipefail`，输出到 `ios/build/preview-iphoneos`：

```bash
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun -sdk iphoneos metal \
  -fmetal-math-mode=safe \
  -fmetal-math-fp32-functions=precise \
  -mios-version-min=17.0 -Werror \
  -c ios/FilmCamera/PreviewShaders/preview.metal \
  -o ios/build/preview-iphoneos/preview.air

xcrun -sdk iphoneos metallib \
  ios/build/preview-iphoneos/preview.air \
  -o ios/build/preview-iphoneos/preview.metallib

major=$(xcrun -sdk iphoneos metal-readobj \
  --file-headers ios/build/preview-iphoneos/preview.metallib \
  | awk '/PlatformMajor:/ {print $2; exit}')
[[ "$major" == "17" ]]
```

App 和 test target 添加：

```yaml
      - path: ../build/preview-iphoneos/preview.metallib
        buildPhase: resources
```

Run on Mac with iPhone:

```bash
bash ios/FilmCamera/tools/build_preview_metallib.sh
bash engine/tools/build_engine_ios.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/PreviewShaderTests test
python3 ios/FilmCamera/tools/source_contract.py
```

Expected: safe-math 库编译成功，入口和 uniform 布局测试 GREEN；不生成或提交由 Xcode 编译的 `.metal` 中间产品。

- [ ] **Step 4: 提交 shader 和构建边界**

```bash
git add ios/FilmCamera/PreviewShaders/preview.metal \
  ios/FilmCamera/tools/build_preview_metallib.sh \
  ios/FilmCamera/Tests/PreviewShaderTests.swift \
  ios/FilmCamera/project.yml ios/FilmCamera/tools/source_contract.py
git diff --check
git commit -m "build: compile film preview Metal library offline"
```

## Task 4: 添加最新帧视频输出和严格的实际输入色彩协商

**Files:**
- Create: `ios/FilmCamera/Sources/Camera/PreviewInputFormat.swift`
- Create: `ios/FilmCamera/Sources/Preview/PreviewFrame.swift`
- Create: `ios/FilmCamera/Tests/PreviewInputFormatTests.swift`
- Create: `ios/FilmCamera/Tests/CameraPreviewCaptureTests.swift`
- Modify: `ios/FilmCamera/Sources/Camera/CameraController.swift`

**Interfaces:**
- Produces: `PreviewInputFormat`、`PreviewFrame`、`PreviewFrameConsuming`。
- `CameraController.previewSink` 在 `start()` 前注入；视频 delegate 使用独立串行队列。
- 既有 `CameraDriving` 和 `capture(settings:grainSeed:orientation:)` 不变。

- [ ] **Step 1: 添加附件解析和真实相机 RED 测试**

`PreviewInputFormat` 只接受以下组合：

```swift
enum PreviewTransfer: UInt32 {
    case sRGB = 0
    case bt709 = 3
}

struct PreviewInputFormat: Equatable {
    let pixelFormat: OSType
    let transfer: PreviewTransfer

    static let fullRange420: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
}
```

测试以字典注入实际键值，不依赖硬件：

- P3 D65 primaries＋BT.709 matrix＋sRGB transfer → mode 0。
- P3 D65 primaries＋BT.709 matrix＋BT.709 transfer → mode 3。
- 缺 primaries、matrix、transfer → 拒绝。
- BT.601 matrix、sRGB／BT.2020 primaries、HLG／PQ transfer → 拒绝。
- video-range 或非 biplanar 格式 → 拒绝。
- 测试同时确认 full-range 格式本身不再被误当作 video-range。

真机测试启动 `CameraController`，等待首帧并断言：

```swift
XCTAssertEqual(format.pixelFormat, PreviewInputFormat.fullRange420)
XCTAssertTrue(device.activeFormat.supportedColorSpaces.contains(.P3_D65))
XCTAssertEqual(device.activeColorSpace, .P3_D65)
```

若设备不支持 P3，测试必须明确标记基线验收不满足，不能以 mock 帧替代。

- [ ] **Step 2: 在不改变 12 MP 拍照的前提下增加 video output**

`CameraController` 增加：

```swift
protocol PreviewFrameConsuming: AnyObject {
    func consume(_ frame: PreviewFrame)
    func rejectPreviewFrame(reason: String)
}

private let videoOutput = AVCaptureVideoDataOutput()
private let previewQueue = DispatchQueue(
    label: "org.spektralab.ios.FilmCamera.preview-input",
    qos: .userInteractive
)
weak var previewSink: PreviewFrameConsuming?
```

在现有 `configure()` 中保留 `.photo`、4032×3024 检查和 photo output，再执行：

```swift
session.automaticallyConfiguresCaptureDeviceForWideColor = false

guard device.activeFormat.supportedColorSpaces.contains(.P3_D65),
      videoOutput.availableVideoPixelFormatTypes.contains(PreviewInputFormat.fullRange420),
      session.canAddOutput(videoOutput) else {
    previewSink?.rejectPreviewFrame(reason: "设备不支持所需的 P3 预览输入")
    configured = true
    return
}

try device.lockForConfiguration()
device.activeColorSpace = .P3_D65
device.unlockForConfiguration()

videoOutput.videoSettings = [
    kCVPixelBufferPixelFormatTypeKey as String: PreviewInputFormat.fullRange420
]
videoOutput.alwaysDiscardsLateVideoFrames = true
videoOutput.setSampleBufferDelegate(self, queue: previewQueue)
session.addOutput(videoOutput)
```

实际代码需在添加 output 后读取其 `availableVideoPixelFormatTypes`；若 SDK 要求调整顺序，测试必须仍验证同一能力契约。P3 锁定失败只禁用 Metal 预览并报告原因，不得让普通拍照启动失败，也不得改变 `output.maxPhotoDimensions`。

实现 delegate：

```swift
func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
) {
    guard output === videoOutput,
          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    do {
        let format = try PreviewInputFormat.inspect(pixelBuffer)
        previewSink?.consume(PreviewFrame(pixelBuffer: pixelBuffer, format: format))
    } catch {
        previewSink?.rejectPreviewFrame(reason: String(describing: error))
    }
}
```

`PreviewFrame` 是 retained class，持有 `CVPixelBuffer` 和格式。不得在这里读取基地址或做 CPU 转换。

- [ ] **Step 3: 运行解析、拍摄和实际附件测试**

```bash
bash engine/tools/build_engine_ios.sh
bash ios/FilmCamera/tools/build_preview_metallib.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/PreviewInputFormatTests \
  -only-testing:FilmCameraTests/CameraPreviewCaptureTests \
  -only-testing:FilmCameraTests/CameraViewModelTests test
```

Expected: 附件解析全部 GREEN；基线设备实际帧满足 P3／BT.709／full-range；既有快门设置快照和后台测试不回退。记录首帧实际附件文本，不能仅记录 activeColorSpace。

- [ ] **Step 4: 提交输入链路**

```bash
git add ios/FilmCamera/Sources/Camera/PreviewInputFormat.swift \
  ios/FilmCamera/Sources/Camera/CameraController.swift \
  ios/FilmCamera/Sources/Preview/PreviewFrame.swift \
  ios/FilmCamera/Tests/PreviewInputFormatTests.swift \
  ios/FilmCamera/Tests/CameraPreviewCaptureTests.swift
git diff --check
git commit -m "feat: capture colour-tagged frames for film preview"
```

## Task 5: 实现 CVMetalTextureCache、3D LUT 上传和低拷贝 MTKView 渲染

**Files:**
- Create: `ios/FilmCamera/Sources/Preview/PreviewTypes.swift`
- Create: `ios/FilmCamera/Sources/Preview/PreviewAsset.swift`
- Create: `ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift`
- Create: `ios/FilmCamera/Sources/Preview/MetalCameraPreview.swift`
- Create: `ios/FilmCamera/Tests/PreviewAssetTests.swift`
- Create: `ios/FilmCamera/Tests/MetalPreviewRendererTests.swift`
- Modify: `ios/FilmCamera/Sources/Camera/NativeCameraPreview.swift`
- Modify: `ios/FilmCamera/Sources/Engine/EngineClient.swift`
- Modify: `ios/FilmCamera/tools/source_contract.py`

**Interfaces:**
- `PreviewAsset.load(recipeID:bundle:device:) throws -> PreviewAsset`。
- `MetalPreviewRenderer` 实现 `PreviewFrameConsuming`，提供 `activate(_:)`、`update(uniforms:)` 和测试专用 offscreen render。
- `EngineClient.metalDevice` 为只读内部访问；`renderOnQueue` 的调用顺序保持不变。
- `CameraPreviewOrientationSource.attach(to:)` 接受通用 `UIView`。

- [ ] **Step 1: 添加资产校验、LUT 角点、方向和生命周期 RED 测试**

`PreviewAssetTests` 覆盖：

- recipe 原始字节 SHA 与 manifest 一致。
- LUT 文件 SHA、长度、尺寸、recipe ID、revision、bake override 全部一致。
- 改一个字节、改轴序、改色彩空间、改 recipe SHA、缺文件均拒绝。
- 不允许 identity fallback。
- 上传后 3D 纹理为 `rgba32Float`，宽／高／深均为 33。

`MetalPreviewRendererTests` 使用测试专用小 LUT 和已知 biplanar pixel buffer：

- 八个 LUT 角点返回对应测试颜色，验证没有把 R／B 轴反转。
- 中间网格点与 CPU trilinear 结果误差不超过 2/255。
- P3 encoded 中性 Y／CbCr 在 identity 测试 LUT 下保持中性。
- 同一帧、同一 uniforms 连续渲染两次，readback 字节一致。
- 横竖屏、左右 landscape 和 aspect-fill 使用非对称四色图验证，不允许翻转或双重旋转。
- 激活新 LUT 后，在旧命令尚未完成时释放模型引用，旧命令结果仍完整。
- `MetalCameraPreview` 的 `colorspace` 等于 `CGColorSpace.displayP3`；测试 readback 不额外应用 gamma。
- `source_contract.py` 新增正向要求：`CVMetalTextureCache` 必须出现在 `Sources/Preview`，不得出现在 `Sources/Engine` 或 `Sources/Output`。

Run on iPhone:

```bash
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/PreviewAssetTests \
  -only-testing:FilmCameraTests/MetalPreviewRendererTests test
```

Expected: RED，类型和 renderer 尚不存在。

- [ ] **Step 2: 实现严格资产加载和 3D 纹理上传**

`PreviewAsset` 是不可变 `@unchecked Sendable` class。加载时：

1. 读取规范 recipe 原始 bytes，并用 `SHA256.hash(data:)` 比较 manifest。
2. 验证 recipe ID、revision、preview 参数、LUT 尺寸、bake overrides 和色彩域。
3. 验证 LUT `Data.count == 33*33*33*3*4` 和文件 SHA。
4. 创建 `texture3DDescriptor(pixelFormat: .rgba32Float, ...)`。
5. 用 blit encoder 一次上传，source bytes 布局保持 R 最快：

```swift
let bytesPerRow = size * 4 * MemoryLayout<Float>.size
let bytesPerImage = size * bytesPerRow
blit.copy(
    from: buffer,
    sourceOffset: 0,
    sourceBytesPerRow: bytesPerRow,
    sourceBytesPerImage: bytesPerImage,
    sourceSize: MTLSize(width: size, height: size, depth: size),
    to: texture,
    destinationSlice: 0,
    destinationLevel: 0,
    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
)
```

上传命令完成前持有 `Data` 和 staging buffer。该上传只发生在资源准备时，不在帧回调中执行。

- [ ] **Step 3: 实现零／低拷贝输入和最新帧渲染**

创建 cache 和两张 plane texture：

```swift
var cache: CVMetalTextureCache?
CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)

func makeTexture(
    _ pixelBuffer: CVPixelBuffer,
    plane: Int,
    format: MTLPixelFormat
) -> MTLTexture? {
    var reference: CVMetalTexture?
    let status = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault,
        cache,
        pixelBuffer,
        nil,
        format,
        CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
        CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
        plane,
        &reference
    )
    guard status == kCVReturnSuccess, let reference else { return nil }
    return CVMetalTextureGetTexture(reference)
}
```

Y 使用 `.r8Unorm`，CbCr 使用 `.rg8Unorm`。renderer 在锁内只替换一个 `LatestFrame` 对象，不累积队列。每个 `LatestFrame` 同时持有：

- 原始 `CVPixelBuffer`；
- 两个 `CVMetalTexture`；
- 两个 `MTLTexture`；
- 输入格式。

`MTKView` 配置：

```swift
view.device = device
view.colorPixelFormat = .bgra8Unorm
view.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
view.framebufferOnly = true
view.isPaused = true
view.enableSetNeedsDisplay = true
view.isOpaque = true
```

新帧到达后仅请求一次 draw。draw 使用最新帧，若 `currentDrawable` 或 render pass 不可用则丢弃，不等待。生产提交：

```swift
let retainedFrame = frame
let retainedAsset = asset
commands.addCompletedHandler { _ in
    withExtendedLifetime(retainedFrame) {}
    withExtendedLifetime(retainedAsset) {}
}
commands.present(drawable)
commands.commit()
```

不得在 preview renderer 中调用 `waitUntilCompleted()`。测试专用 offscreen 方法可以同步等待，但其符号不得被生产 `draw` 调用。

方向由 `PreviewGeometry` 生成四个 triangle-strip 顶点，输出空间做 aspect-fill，输入 UV 做对应 quarter-turn；不要同时依赖 video connection 旋转和 shader 旋转。拍摄方向的既有 `AVCapturePhotoOutput.connection` 逻辑不改。

`EngineClient` 只增加：

```swift
var metalDevice: MTLDevice { device }
```

- [ ] **Step 4: 运行真实 LUT、shader 和既有 full-render 回归**

```bash
bash ios/FilmCamera/tools/build_preview_metallib.sh
bash engine/tools/build_engine_ios.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/PreviewAssetTests \
  -only-testing:FilmCameraTests/MetalPreviewRendererTests \
  -only-testing:FilmCameraTests/PreviewShaderTests \
  -only-testing:FilmCameraTests/EngineClientTests test
python3 ios/FilmCamera/tools/source_contract.py
```

Expected: LUT 角点、中间色、方向、P3 标签和生命周期测试 GREEN；正式 LUT 通过 bundle 校验；既有 full render 尺寸、P3、取消和主线程测试 GREEN。

- [ ] **Step 5: 提交 Metal 预览核心**

```bash
git add ios/FilmCamera/Sources/Preview/PreviewTypes.swift \
  ios/FilmCamera/Sources/Preview/PreviewAsset.swift \
  ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift \
  ios/FilmCamera/Sources/Preview/MetalCameraPreview.swift \
  ios/FilmCamera/Sources/Camera/NativeCameraPreview.swift \
  ios/FilmCamera/Sources/Engine/EngineClient.swift \
  ios/FilmCamera/Tests/PreviewAssetTests.swift \
  ios/FilmCamera/Tests/MetalPreviewRendererTests.swift \
  ios/FilmCamera/tools/source_contract.py
git diff --check
git commit -m "feat: render recipe LUT preview with Metal texture cache"
```

## Task 6: 添加固定种子轻效果及只作用于预览的热／内存降级

**Files:**
- Create: `ios/FilmCamera/Sources/Preview/PreviewQualityPolicy.swift`
- Create: `ios/FilmCamera/Tests/PreviewQualityPolicyTests.swift`
- Modify: `ios/FilmCamera/PreviewShaders/preview.metal`
- Modify: `ios/FilmCamera/Sources/Preview/PreviewTypes.swift`
- Modify: `ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift`
- Modify: `ios/FilmCamera/Tests/MetalPreviewRendererTests.swift`
- Modify: `ios/FilmCamera/Tests/RecipeAndSettingsTests.swift`

**Interfaces:**
- `PreviewQualityPolicy.resolve(thermalState:memoryWarning:) -> PreviewQuality`。
- `PreviewQuality` 只包含 `effectsAllowed` 和 `drawableScale`。
- `PreviewUniforms.flags`：bit 0 为用户颗粒开关，bit 1 为用户光晕开关；quality 可以清除两位，不能设置用户已关闭的位。

- [ ] **Step 1: 添加确定性和成片隔离 RED 测试**

```swift
func testQualityChangesOnlyPreviewUniforms() throws {
    let settings = CaptureSettings(
        exposureCompensationEV: 1.0,
        grainEnabled: true,
        halationEnabled: true
    )
    let before = try Daylight250D.wire(settings: settings, grainSeed: 42)
    let quality = PreviewQualityPolicy.resolve(
        thermalState: .critical,
        memoryWarning: true
    )
    let uniforms = PreviewUniforms.make(
        settings: settings,
        quality: quality,
        seed: 250003
    )
    let after = try Daylight250D.wire(settings: settings, grainSeed: 42)

    XCTAssertFalse(quality.effectsAllowed)
    XCTAssertLessThan(quality.drawableScale, 1)
    XCTAssertEqual(uniforms.flags & 0b11, 0)
    XCTAssertEqual(uniforms.exposureEV, 1.0)
    XCTAssertEqual(uniforms.seed, 250003)
    XCTAssertEqual(before, after)
    XCTAssertEqual(settings.grainSeedForTesting, nil)
}
```

如果 `CaptureSettings` 没有测试 seed 属性，不为此增加生产字段；改为由 `CameraDrivingSpy` 断言质量变化前后 capture seed 仍符合原随机正整数语义。

另覆盖：

- nominal／fair：分辨率 scale 1，效果跟随用户。
- serious：关闭颗粒和光晕，scale 1。
- critical：关闭效果并降低 drawable scale。
- memory warning：至少降低预览 scale；恢复后回到当前 thermal 对应值。
- 同一输入、同一固定 seed 和同一 quality，重复渲染字节一致。
- 改变 seed 会改变颗粒，但 LUT 基础色不变。
- 颗粒不读取 frame counter 或时间。
- 用户关闭颗粒／光晕时，无论 quality 如何都不启用。
- full wire 的 grain、halation、glare、曝光和 `grain_seed` 完全不变。

- [ ] **Step 2: 实现由 recipe 驱动的轻颗粒和四邻域光晕**

颗粒坐标来自源纹理，不来自时间：

```metal
uint2 sourceSize = uint2(yTexture.get_width(), yTexture.get_height());
uint2 cell = uint2(clamp(sourceUV, 0.0f, 1.0f) * float2(sourceSize));
uint value = cell.x * 0x9e3779b9u;
value ^= cell.y * 0x85ebca6bu;
value ^= uniforms.seed;
value ^= value >> 16;
value *= 0x7feb352du;
value ^= value >> 15;
value *= 0x846ca68bu;
value ^= value >> 16;
float noise = float(value) * (1.0f / 4294967295.0f) - 0.5f;
graded += noise * uniforms.grainStrength;
```

光晕在启用时使用固定四邻域，每个邻域执行同一 `decode → exposure → LUT`，而不是另采一张无关联滤镜图：

```metal
float radius = float(uniforms.halationRadius);
float2 dx = float2(radius / float(yTexture.get_width()), 0.0f);
float2 dy = float2(0.0f, radius / float(yTexture.get_height()));
float3 neighbours = (
    lookAt(sourceUV + dx) + lookAt(sourceUV - dx) +
    lookAt(sourceUV + dy) + lookAt(sourceUV - dy)
) * 0.25f;
float3 bright = max(neighbours - uniforms.halationThreshold, 0.0f);
graded += bright * uniforms.halationStrength;
```

所有强度和半径来自 manifest／recipe。不得因真机视觉结果单独修改 shader 常量而不更新 recipe、revision、SHA 和 LUT manifest。

将效果放在 LUT 后，并明确注释这是 display-referred 预览近似，不是物理颗粒／halation 节点。最终只做一次边界 clamp。

- [ ] **Step 3: 实现纯值质量策略和 renderer 分辨率更新**

```swift
struct PreviewQuality: Equatable, Sendable {
    let effectsAllowed: Bool
    let drawableScale: Double
}

enum PreviewQualityPolicy {
    static func resolve(
        thermalState: ProcessInfo.ThermalState,
        memoryWarning: Bool
    ) -> PreviewQuality {
        if thermalState == .critical || memoryWarning {
            return PreviewQuality(effectsAllowed: false, drawableScale: 0.60)
        }
        if thermalState == .serious {
            return PreviewQuality(effectsAllowed: false, drawableScale: 1.0)
        }
        return PreviewQuality(effectsAllowed: true, drawableScale: 1.0)
    }
}
```

这里的 0.60 是预览策略输入，不是性能实测或成片分辨率参数。`drawableSize` 仅按 view bounds、contentsScale 和该 scale 计算。内存警告时在 preview queue 调用 `CVMetalTextureCacheFlush(cache, 0)`；不得释放仍在飞命令持有的帧。

热通知和内存通知由任务 7 的 MainActor model 接收；renderer 不读取全局设置存储。

- [ ] **Step 4: 重编译并运行效果、策略和 full path 回归**

```bash
bash ios/FilmCamera/tools/build_preview_metallib.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/PreviewQualityPolicyTests \
  -only-testing:FilmCameraTests/MetalPreviewRendererTests \
  -only-testing:FilmCameraTests/RecipeAndSettingsTests \
  -only-testing:FilmCameraTests/CameraViewModelTests test
python3 ios/FilmCamera/tools/source_contract.py
```

Expected: 固定 seed 可重复、热策略只清预览 flags、成片 wire 和 capture spy 完全不变。

- [ ] **Step 5: 提交轻效果与预览质量策略**

```bash
git add ios/FilmCamera/PreviewShaders/preview.metal \
  ios/FilmCamera/Sources/Preview/PreviewTypes.swift \
  ios/FilmCamera/Sources/Preview/PreviewQualityPolicy.swift \
  ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift \
  ios/FilmCamera/Tests/PreviewQualityPolicyTests.swift \
  ios/FilmCamera/Tests/MetalPreviewRendererTests.swift \
  ios/FilmCamera/Tests/RecipeAndSettingsTests.swift
git diff --check
git commit -m "feat: add deterministic effects and preview-only quality policy"
```

## Task 7: 实现 race-safe 资源准备并接入 SwiftUI 和生命周期

**Files:**
- Create: `ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift`
- Create: `ios/FilmCamera/Tests/CameraPreviewModelTests.swift`
- Modify: `ios/FilmCamera/Sources/App/FilmCameraApp.swift`
- Modify: `ios/FilmCamera/Sources/UI/CameraScreen.swift`
- Modify: `ios/FilmCamera/Sources/Preview/MetalCameraPreview.swift`
- Modify: `ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift`

**Interfaces:**
- `PreviewAssetPreparing.load(recipeID:bundle:) async throws -> PreviewAsset`。
- `@MainActor @Observable CameraPreviewModel` 持有 `activeAsset`、`requestedRecipeID`、`status` 和 `quality`。
- 每次 select 增加 generation；完成或失败只有 generation 和 recipe ID 均匹配才可更新状态。
- 生产只选择 `Daylight250D.id`，不增加配方选择控件。

- [ ] **Step 1: 用可控异步 spy 写完整竞态测试**

至少覆盖：

1. A 开始加载，B 后开始加载；B 先完成，A 后完成；最终 active 必须为 B。
2. active A 存在时准备 B，期间仍显示 A。
3. B 失败时仍显示 A，并显示短暂“新预览准备失败”状态。
4. 没有 active 时首次加载失败，状态为明确原生 fallback。
5. active A 存在时输入附件失败，立即禁用 Metal 并显示原生 fallback；后续出现合法帧才允许恢复。
6. 后台时停止相机并禁止新 draw；前台恢复后重新请求当前 recipe，不让旧 generation 覆盖。
7. 快速修改 EV／颗粒／光晕只更新 uniforms，不重新加载 LUT。
8. thermal／memory 通知只更新 quality 和 drawable，不修改 capture 设置。
9. observer 在 model 销毁时移除，不在后台持续产生 draw。

竞态测试的关键断言：

```swift
await model.select("test.A")
await model.select("test.B")
await spy.finish("test.B", with: assetB)
await spy.finish("test.A", with: assetA)

XCTAssertEqual(model.activeAsset?.recipeID, "test.B")
XCTAssertEqual(model.requestedRecipeID, "test.B")
```

spy 必须由测试显式完成 continuation，不使用 `Task.sleep` 猜测顺序。

Run:

```bash
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests/CameraPreviewModelTests test
```

Expected: RED，model 尚不存在。

- [ ] **Step 2: 实现 generation 防护和明确的预览状态**

状态模型：

```swift
enum CameraPreviewStatus: Equatable {
    case idle
    case preparing(recipeID: String, showingRecipeID: String?)
    case ready(recipeID: String)
    case nativeFallback(reason: String)
}
```

核心完成逻辑：

```swift
func select(_ recipeID: String) {
    generation &+= 1
    let expected = generation
    requestedRecipeID = recipeID
    status = .preparing(
        recipeID: recipeID,
        showingRecipeID: activeAsset?.recipeID
    )

    Task { [weak self] in
        do {
            let asset = try await preparer.load(
                recipeID: recipeID,
                bundle: bundle
            )
            await MainActor.run {
                guard let self,
                      self.generation == expected,
                      self.requestedRecipeID == recipeID else { return }
                self.activeAsset = asset
                self.status = .ready(recipeID: recipeID)
            }
        } catch {
            await MainActor.run {
                guard let self,
                      self.generation == expected,
                      self.requestedRecipeID == recipeID else { return }
                self.status = .nativeFallback(reason: String(describing: error))
            }
        }
    }
}
```

实现时避免在 `@MainActor` 类中再使用不必要的 `MainActor.run`；可以直接在 `Task { @MainActor [weak self] in ... }` 内等待非 MainActor preparer 后检查 generation。无论采用哪种写法，上述状态检查和保留 active 的语义不可减少。

`activeAsset` 在准备新 recipe 或准备失败时不清空；只有没有 active asset 或输入不合法时才让 view 选择原生 fallback。fallback 时禁用 renderer 消费；原生 `AVCaptureVideoPreviewLayer` 继续使用同一 session。

- [ ] **Step 3: 组装真实 App，并保留 CameraViewModel 的拍摄快照语义**

在 `CameraRootView.assembleCamera()`：

1. 创建既有 `EngineClient`。
2. 用 `engine.metalDevice` 创建 `MetalPreviewRenderer`。
3. 创建 bundle asset preparer 和 `CameraPreviewModel`。
4. 在相机 `start()` 前设置 `camera.previewSink = renderer`。
5. 将 renderer 的失败回调切到 MainActor model，只在状态变化时发送，避免逐帧 MainActor 洪水。
6. 将 preview model、renderer 和既有 session 传入 `CameraScreen`。
7. 请求一次 `original.daylight_250d`。

`CameraScreen` 预览区域：

- 有可显示 active asset 且输入合法：`MetalCameraPreview`。
- 初次准备中、无可用资产、资产失败或输入不合法：`NativeCameraPreview`。
- 准备新 recipe 且有 active asset：继续显示旧 LUT，并显示“正在准备新预览，当前仍显示上一配方”。
- 正常状态文案：“胶片近似预览，成片以完整精算为准”。
- 原生 fallback 文案必须带实际原因，不再使用旧的常显“原生取景，不代表胶片成片”。

SwiftUI update 将当前设置转换为 uniforms：

```swift
PreviewUniforms.make(
    settings: model.settings.settings,
    quality: previewModel.quality,
    seed: previewModel.activeAsset?.previewSeed ?? 0
)
```

快门仍由既有 `CameraViewModel.shutter` 读取 `settings.settings` 快照并生成随机正 `grainSeed`；不要把 preview seed 传进拍摄。

`CameraPreviewOrientationSource` 同时附着到 Metal 或 Native 的 `UIView`，确保 `currentOrientation()` 在两种预览下均可读取方向。

- [ ] **Step 4: 运行全部 App 单测和既有拍摄回归**

```bash
bash engine/tools/build_engine_ios.sh
bash ios/FilmCamera/tools/build_preview_metallib.sh
(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" test
python3 ios/FilmCamera/tools/source_contract.py
```

Expected: 新旧 XCTest 全部 GREEN；无 skipped 被计入硬件结论。人工启动 App，确认正常时显示胶片近似预览，删除测试 bundle 中资产的故障注入只用于测试 target，不修改正式资源。

- [ ] **Step 5: 提交 SwiftUI 集成**

```bash
git add ios/FilmCamera/Sources/Preview/CameraPreviewModel.swift \
  ios/FilmCamera/Sources/Preview/MetalCameraPreview.swift \
  ios/FilmCamera/Sources/Preview/MetalPreviewRenderer.swift \
  ios/FilmCamera/Sources/App/FilmCameraApp.swift \
  ios/FilmCamera/Sources/UI/CameraScreen.swift \
  ios/FilmCamera/Tests/CameraPreviewModelTests.swift
git diff --check
git commit -m "feat: integrate race-safe film preview into camera screen"
```

## Task 8: 色差、真机压力、full-render 回归和阶段验收

**Files:**
- Create: `ios/FilmCamera/tools/preview_color_report.py`
- Create: `ios/FilmCamera/tools/test_preview_color_report.py`
- Modify as required by measured defects: 仅限前述预览文件；任何额外 wire、API 或材料变化必须重新进入独立契约任务，不得夹带。
- Output ignored: `ios/FilmCamera/build/validation/`

**Interfaces:**
- 离线报告包含 LUT-only 和端到端两组数据，不混为一个“ parity”数字。
- 真机记录包含设备、iOS、build、recipe SHA、LUT SHA、metallib SHA、热状态、实际附件和测量区间。
- 所有报告由实际运行生成，不提交伪造模板结果。

- [ ] **Step 1: 先验证色差报告的测试输入和指标实现**

`test_preview_color_report.py` 覆盖：

- 黑色、白色和中性灰的 Lab 转换。
- 已知相同颜色 ΔE00 为 0。
- 已知小差异为正值。
- NaN／Inf 输入使报告失败，不得被过滤后形成“通过”。
- P95 使用固定、文档化的排序／插值定义。
- LUT 三线性插值角点与资产轴序一致。
- 报告同时保存样本数，空样本集失败。

Run:

```bat
py -3 ios/FilmCamera/tools/test_preview_color_report.py
```

Expected: RED，报告工具尚不存在。

- [ ] **Step 2: 生成 LUT-only 和端到端色差报告**

LUT-only 组：

1. 使用与 bake 完全相同的 Display P3 输入、`lut_mode=true` 和 full tier。
2. 输入为 17 级以上中性灰阶、24 色标准色卡和 RGB／CMY／高饱和中间色。
3. 每个测试颜色直接通过 shipping engine 渲染。
4. 同一颜色经正式 33³ LUT 做 CPU trilinear。
5. 两者均为 Display P3 encoded，先按 sRGB CCTF 解码，再转换到 Lab 计算 ΔE00。
6. 报告中位数、P95、最大值、最差样本和样本数；验收预算为中位数 ≤2.0、P95 ≤5.0。

端到端组：

- 使用固定 Display P3 fixture，比较正式 LUT 路径和相同 P3 bake override 的直接引擎路径。
- 另保存一组与产品 full path 的对照：产品 full path 保持 ProPhoto、balanced auto exposure 和既有 OutputTransformer，不得为了测试改成 LUT bake 参数。
- 产品对照只用于量化“近似”程度；空间效果、随机效果和自动曝光差异必须单列，不能用 LUT-only 的数字冒称端到端 parity。
- 保存灰阶、色卡、肤色、天空、绿植、高光边缘及 100% 颗粒／光晕 crop。

Run on Mac:

```bash
PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  ios/FilmCamera/tools/preview_color_report.py \
  --library engine/build/libspektralab_engine.dylib \
  --resources engine/resources \
  --recipe ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  --preview ios/FilmCamera/Resources/Preview \
  --output ios/FilmCamera/build/validation/colour

python3 ios/FilmCamera/tools/test_preview_color_report.py
```

Expected: 报告完整且 LUT-only 达到预设色差预算；若失败，检查轴序、CCTF、输入附件假设和 LUT 域，不修改材料 Profile，不事后提高阈值。

- [ ] **Step 3: 在两台目标 iPhone 上执行真实表面和压力验收**

至少在 iPhone 15 和一台较新目标 iPhone 上执行：

- 正常启动后进入 Metal 胶片预览；GPU frame capture 确认输入为两个 cache texture、LUT 为 3D 纹理，drawable 带 Display P3 colorspace。
- 首帧日志中的 primaries、YCbCr matrix、transfer 和 pixel format 与 parser 契约一致。
- 灰阶、标准色卡、肤色、天空、绿植、灯光、高光边缘和夜景进行目视评审；检查色带、错误饱和、LUT 轴反转和色域夹断。
- 横竖屏、两个 landscape、分屏／安全区变化和前后台恢复，无双重旋转、拉伸、黑帧或旧 LUT 错配。
- 快速拖动 EV、切换颗粒／光晕；模拟 serious、critical 和 memory warning，只改变预览。
- 通过 XCTest spy 模拟慢 A／快 B 和失败 B，证明没有过期资源覆盖；生产 UI 不增加配方选择。
- 长时间连续取景并记录实际时长、帧间隔分布、Metal GPU 时间、热状态和 `phys_footprint`；不得由这些记录倒推出未测设备承诺。
- 预览运行中连续拍摄 12 MP 照片；每张成片仍为 4032×3024、P3 HEIC，full render 串行且最多一个作业。
- 拍摄瞬间修改设置，任务继续使用快门时的设置快照和随机成片 seed；预览固定 seed 不进入成片。
- 后台中断、渲染失败、内存不足、存储不足和相册权限变化沿用阶段 2 行为，不产生静默原图或重复 Photos 资产。
- 断网完成全部预览和拍摄，无 Python、网络服务或桌面辅助进程。

性能结果只写实测表格，包括设备、系统、build、场景、样本数、测量时段和热状态；不预设“必须 60 fps”或具体毫秒数作为既成事实。

- [ ] **Step 4: 运行完整静态、引擎、Mac 和 iOS 回归**

Run on Windows:

```bat
py -3 ios/FilmCamera/tools/source_contract.py
py -3 ios/FilmCamera/tools/test_bake_preview_lut.py
py -3 ios/FilmCamera/tools/test_preview_color_report.py
git diff --check
```

Run on Mac:

```bash
python3 ios/FilmCamera/tools/source_contract.py
python3 ios/FilmCamera/tools/test_bake_preview_lut.py
python3 ios/FilmCamera/tools/test_preview_color_report.py

PYTHONPATH="$PWD/engine/tests" "$REF/.venv/bin/python" \
  ios/FilmCamera/tools/bake_preview_lut.py \
  --library engine/build/libspektralab_engine.dylib \
  --resources engine/resources \
  --recipe ios/FilmCamera/Resources/Recipes/original.daylight_250d.json \
  --output ios/FilmCamera/Resources/Preview --check

export PYTHONPATH="$REF/src:$PWD/engine/tests"
"$REF/.venv/bin/python" engine/tests/parity_setup.py
"$REF/.venv/bin/python" engine/tests/parity_schema.py
"$REF/.venv/bin/python" engine/tests/parity_render.py
"$REF/.venv/bin/python" engine/tests/parity_session.py
"$REF/.venv/bin/python" engine/tests/parity_grain.py
"$REF/.venv/bin/python" engine/tests/parity_lut.py
engine/build/gpu_smoke engine/resources/spektralab.metallib
engine/tests/check_math_guard.sh

bash engine/tools/build_engine_ios.sh
bash ios/FilmCamera/tools/build_preview_metallib.sh
(cd ios/FilmCamera && xcodegen generate)

xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination generic/platform=iOS \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Release \
  -destination generic/platform=iOS \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" test

(cd ios/EngineHarness && xcodegen generate)
xcodebuild -project ios/EngineHarness/EngineHarness.xcodeproj \
  -scheme EngineHarness -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/EngineHarness/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" test

app/SpektraLab/tools/build_engine_mac.sh
(cd app/SpektraLab && python3 gen_project.py)
xcodebuild -project app/SpektraLab/SpektraLab.xcodeproj \
  -scheme SpektraLab -configuration Debug \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath app/SpektraLab/build/DerivedData build
xcodebuild -project app/SpektraLab/SpektraLab.xcodeproj \
  -scheme SpektraLab -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath app/SpektraLab/build/DerivedData build
(cd app/SpektraLab && SPEKTRALAB_REFERENCE_ROOT="$REF" \
  python3 tools/gate.py change)

git diff --check
```

阅读每次测试的实际执行和 skip 数。缺少 reference、fixture、签名、资产或设备导致的 incomplete 不是通过。

- [ ] **Step 5: 提交验证工具及已修复的预览缺陷**

```bash
git add ios/FilmCamera/tools/preview_color_report.py \
  ios/FilmCamera/tools/test_preview_color_report.py
git add ios/FilmCamera/Sources/Preview ios/FilmCamera/PreviewShaders \
  ios/FilmCamera/Tests
git diff --check
git commit -m "test: validate film preview colour and device behaviour"
```

第二条 `git add` 只能包含本任务实际审查过的预览修复；不得把生成工程、构建目录、验证照片、签名或未相关改动带入提交。

## Phase 3 Exit Gate

只有同时满足以下条件，才能声明“阶段 3：实时预览完成”：

- [ ] 规范 LookRecipe 是 full wire 和预览资产的共同来源；完整 full wire 的字段和值与阶段 2 一致。
- [ ] `lut_mode` 的 ABI 文档、实现、默认不变测试、stock rebuild 测试和真实点wise 像素测试全部通过。
- [ ] 正式 33³ LUT 由 shipping engine 的 full atlas 渲染生成，可重复 bake，recipe／LUT SHA、尺寸、轴序、有限数值和色彩域校验通过。
- [ ] LUT-only 色差报告达到预先固定的 ΔE00 中位数 ≤2.0、P95 ≤5.0，且无 NaN／Inf；端到端近似差异有独立报告和目视记录。
- [ ] `preview.metallib` 由 iphoneos safe-math 脚本生成；App target 不编译 `.metal`。
- [ ] iPhone 15 基线设备的实际帧附件证明输入色彩合法，Metal GPU capture 证明 `CVMetalTextureCache`、3D LUT 和 Display P3 drawable 路径真实生效。
- [ ] 方向、aspect-fill、前后台、快速设置变化、资源 A／B 竞态、失败保留旧 LUT和无资产原生 fallback 均通过。
- [ ] 固定种子效果可重复；热和内存降级只影响预览颗粒、光晕和分辨率。
- [ ] 预览每帧不调用完整引擎，不做 CPU 逐像素转换，不等待 GPU；没有单位 LUT 或静默原图冒充。
- [ ] 既有 12 MP full render、随机成片 seed、设置快照、串行单 GPU 作业、P3 HEIC、Photos、取消和恢复测试全部通过。
- [ ] iPhone 15 和较新设备的真实表面、长时间取景、热、内存、GPU 时间和连续拍摄数据已经记录；没有未实测的帧率或耗时承诺。
- [ ] 全部相关 XCTest、阶段 1 EngineHarness、六组 Mac parity、math guard、Mac Debug／Release build、iOS Debug／Release generic build 和 `gate.py change` 实际通过，且没有以 skip／incomplete 充当通过。
- [ ] 每个任务已独立本地提交；`git diff --check` 通过；未 push、未合并 main、未提交生成工程或验证产物。

## 计划自审

| 规格要求 | 对应任务与验证 |
|---|---|
| `CVMetalTextureCache` 零／低拷贝 | 任务 5；静态禁区、真实纹理单测、GPU frame capture |
| LUT 来自同一 LookRecipe | 任务 1–2；规范 recipe SHA、真实 atlas、禁止现成 stock LUT 替代 |
| 点wise LUT 不受 DIR／空间节点污染 | 任务 1；digest 前 `lut_mode`、均匀色块与 atlas 单元对照 |
| 固定种子颗粒与低成本光晕 | 任务 6；重复帧字节一致、recipe 参数和四邻域实现 |
| Display P3 正确 | 任务 3–5、8；实际附件、单次 CCTF、P3 drawable、色差和真机目视 |
| 异步准备与竞态安全 | 任务 7；可控 continuation、generation、保留上一 active asset |
| 热／内存只降级预览 | 任务 6–7；纯值策略、full wire 和 capture spy 不变 |
| 不逐帧跑完整管线 | 任务 3、5；源码契约、GPU capture、full path 独立回归 |
| 色差量化 | 任务 8；LUT-only 固定预算与端到端独立报告 |
| 真机热、内存、性能实测 | 任务 8；双设备记录，不预设未验证指标 |
| 成片路径不变 | 全程约束及任务 6–8；完整 XCTest、12 MP P3 HEIC 和 Photos 验收 |

## 本计划编写时明确未执行项

- 未修改或创建任何计划所列实现文件，未生成 LUT、manifest 或 `preview.metallib`，未提交任何实现 commit。
- 未用 Git 复核给定 HEAD，未运行构建、XCTest、Metal、相机、P3、热、内存或性能测试。
- 未获得 LUT 色差、帧耗时、帧率、GPU 时间、内存峰值或热状态实测数据；计划中的网格、质量 scale 和色差预算均是待验证设计输入，不是实测结论。
- Display P3 的 LUT 域、预览曝光位置及轻量空间效果都是明确近似，尚未证明与产品 full path 逐像素一致；阶段 3 不得作此宣称。
- Apple API 拼写、实际帧附件、3D `rgba32Float` 线性采样和 safe-math 库加载仍须由任务中的 Xcode 编译与真机测试最终确认。
