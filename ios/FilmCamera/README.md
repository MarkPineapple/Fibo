# 胶片相机（FilmCamera）

iPhone 15 及更新机型、iOS 17 及更新系统的原生胶片相机源码。完整成片使用同一 C++20／Metal 引擎的 `full` render；实时预览使用由该引擎烘焙的 33³ Display P3 LUT 与同源轻量颗粒／光晕。

当前三款首轮配方：

- 日光 250D：`kodak_vision3_250d`＋`kodak_2383`
- 人像 400：`kodak_portra_400`＋`kodak_portra_endura`
- 灯光 500T：`kodak_vision3_500t`＋`kodak_2383`

它们仍是“首轮配方／待真实样片目视评审”，不代表肤色、夜景或其他审美目标已验收。

## 当前交付边界

- 源码及独立整体审查已完成；本机 Windows 纯数据／静态检查通过。
- 正式 Preview LUT／manifest 尚未在本机生成。它们只能由真实 macOS shipping engine 烘焙，仓库不提供 identity／合成替代资产。
- 尚未进行 Apple 编译、XCTest、签名安装、真机相机、Display P3、性能或样片验收。
- GitHub Actions 产物是 unsigned `.app.zip`，不是签名 IPA，不能直接安装到 iPhone。

## 一键 Mac 验证与 unsigned 构建

准备 macOS、Xcode 26.6、XcodeGen、Python 3.12 和 NumPy 1.26.0。云端工作流固定使用这套已核实组合；其他本地版本需另行验证。

```bash
python3 -m pip install --requirement ios/FilmCamera/tools/requirements-recipes.txt
command -v xcodegen || brew install xcodegen

export CI_ARTIFACT_ROOT="$PWD/../ios-film-recipes-ci"
mkdir -p "$CI_ARTIFACT_ROOT/Logs"
set -o pipefail
bash ios/FilmCamera/tools/ci_ios_recipes.sh 2>&1 \
  | tee "$CI_ARTIFACT_ROOT/Logs/ci_ios_recipes.log"
```

管线会真实执行：

1. macOS engine 全量构建与 iOS arm64 engine／metallib 构建。
2. Git 原始字节材料 staging 和 SHA-256 锁校验，避免 Windows CRLF 污染。
3. 三款 LUT 的 Generated 烘焙／校验、独立 Rebake 烘焙／校验及逐字节比较。
4. full-render benchmark、LUT-only 报告、end-to-end partial 边界、GPU／math／minilab 检查。
5. 将本次真实 LUT／manifest 注入 `ios/FilmCamera/Resources/Preview`，再运行 XcodeGen。
6. generic iOS Debug／Release unsigned 构建，并打包实际 Release App。

主要产物位于 `$CI_ARTIFACT_ROOT`：

- `Generated/Resources/Preview/`：三款正式 LUT／manifest。
- `Validation/`：benchmark、色彩及 minilab 报告。
- `Logs/`：管线日志。
- `FilmCamera-unsigned.app.zip` 与 `.sha256`：未签名 App 包，不是 IPA。

end-to-end 最终产品 Display P3 比较尚未完成时返回 3／partial；这不是完整色彩等价验收通过。

## GitHub Actions 云构建

工作流：`.github/workflows/ios-film-recipes.yml`，名称 `iOS film recipes`。

它只在 Actions 页面手动触发，使用标准 `macos-26` runner 与 `/Applications/Xcode_26.6.app`。必须先把本分支推送到有 Actions 权限的仓库；推送与触发需要 owner 明确授权，目前均未执行。

成功产物：

- `ios-film-recipes-<run_id>`：Generated／Rebake 资产、验证报告、metallib、EngineResources、unsigned App zip 与 SHA。
- `ios-film-recipes-logs-<run_id>`：日志与验证边界说明；失败时也上传。

工作流不签名、不导出 IPA、不运行设备 XCTest、不自动提交资产或推送 commit。

## 在 Xcode 中继续真机调试

先成功执行上述 Mac 管线，确保下列生成物真实存在：

- `ios/build/engine-iphoneos/libspektralab_engine.a`
- `ios/build/engine-iphoneos/EngineResources/`
- `ios/build/preview-iphoneos/preview.metallib`
- `ios/FilmCamera/Resources/Preview/` 下三款 LUT／manifest

然后：

```bash
cd ios/FilmCamera
xcodegen generate
open FilmCamera.xcodeproj
```

在 Xcode 选择有效 Development Team 和 iPhone 15 或更新设备，允许相机／相册权限后运行。Bundle ID 为 `org.spektralab.ios.FilmCamera`。真机签名和设备验收不能由 generic 云构建替代。

命令行相关测试可使用：

```bash
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath ios/FilmCamera/build/DerivedData \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  -only-testing:FilmCameraTests test
```

## Windows 可重复检查

这些只是纯数据／源码契约，不是 Swift 编译或 XCTest：

```bash
python -m unittest discover -s ios/FilmCamera/tools -p "test_*.py"
python ios/FilmCamera/tools/source_contract.py
python -m unittest discover -s engine/tests -p "ios*_contract.py"
cd engine/tests && python -m unittest test_spk_test_paths.py -v
```

实际验证记录：`docs/validation/2026-12-21-ios-film-recipes.md`。

## 许可

代码遵循 GPL-3.0-or-later；Profile 与衍生 LookRecipe／LUT 资产遵循 CC BY-SA 4.0。署名和来源见 `ios/FilmCamera/Resources/Recipes/NOTICE.md` 与 `EngineResources/Licenses/`。不得为修画面修改测量 Profile；首轮原创调整只存在 LookRecipe 与输出层。
