# 三款胶片配方验证记录

文档标识：2026-12-21。以下仅记录本轮在 Windows 上实际执行的纯数据／静态验证；本轮执行日期为 2026-12-22（Asia/Shanghai）。这不是 Apple 平台验收报告，也不是审美样片评审。

## 1. 本轮结论与边界

- 审查修复后，指定的 6 组 Python／source contract 回归共 109 项，全部通过。
- 三款配方的 preview 与 per-recipe benchmark 报告现绑定 `recipe_id`、`recipe_revision`、recipe SHA-256 和 `materials.lock.json` SHA-256；该行为由临时目录中的合成测试资产验证，未生成正式报告。
- end-to-end fixture 已覆盖指定 10 类合成场景带。它们只用于数值诊断，不是实拍样片，也不证明肤色、红衣、夜景或混合光的审美达标。
- `ios/FilmCamera/Resources/Preview` 在本轮开始时不存在，本轮也未创建。正式 33³ Preview LUT、对应 manifest 和 LUT SHA-256 均缺失；没有用 identity LUT 或其他合成字节填充正式资产。
- Apple benchmark、真实 ΔE00、真实 engine／GPU／parity、XCTest、设备样片和目视评审均未执行。本轮没有产生任何实测 ΔE00 median、P95 或 max，也没有设备性能结论。

## 2. 实际执行环境

| 项目 | 实际值 |
| --- | --- |
| 工作区 | `D:\思想集\胶片模拟\.worktrees\ios-film-camera` |
| 起始 commit | `b174761f6bad91fbaf9bfe86fc3f4f59adb9311f` |
| OS | `Windows-11-10.0.26300-SP0` |
| Python | `3.12.16` |
| NumPy | `1.26.0` |
| 测试命令工作目录 | `ios/FilmCamera/tools` |
| Apple／Metal／Xcode | 未使用；本轮为 Windows 纯数据／静态测试 |

单元测试中的 engine、Preview LUT 和输出均为测试替身或临时合成数据。`recipe_materials` 测试从 Git 对象暂存真实材料字节；测试没有改写 recipe、Profile、minilab LUT 或材料锁。

## 3. 当前可计算的文件身份

以下 SHA-256 由本轮直接读取工作区文件并计算；三款 recipe 内容和材料锁未被本任务修改。

| 文件 | recipe revision | SHA-256 |
| --- | ---: | --- |
| `original.daylight_250d.json` | 2 | `0375cdd5b5a104f5d8835d13718577628ae600d8285bd383f530d5cdd192f6fe` |
| `original.portrait_400.json` | 1 | `511193dd101bc600636e9b3fcb975f6f5411eae79259734137bf076e4aeb7b1d` |
| `original.tungsten_500t.json` | 1 | `d7e21aa660b002c4cf00ae13637224a0242a16b4a3c601a27387fa2091444014` |
| `materials.lock.json` | 不适用 | `f8fe154ca43a34c8c388632bb0a02c1c89d08cb02e85b3b4c3bb964a958587f4` |

正式 Preview LUT／manifest 不存在，因此三款正式 LUT SHA-256、asset engine build info 和 report engine build info 均为“未生成／不可计算”，不是空哈希或零哈希。

## 4. 实际 RED／GREEN 与回归命令

### 4.1 测试先行记录

| 阶段 | 实际命令 | 实际结果 |
| --- | --- | --- |
| 首轮修改前基线 | `python -m unittest -v test_preview_color_report.py test_validate_recipes.py` | 33 项通过。 |
| 首轮新测试 RED | 同上，在只增加／修改测试后、生产实现前运行 | 36 项中 5 个失败点：缺少 3 类场景带导致 2 项失败，三款报告缺少身份字段导致 3 个 subTest 失败。 |
| 首轮实现后 GREEN | `python -m unittest -v test_preview_color_report.py test_validate_recipes.py` | 36 项通过，耗时 17.862 秒。 |
| 审查修复 RED | 同上，在两个 Important 只增加测试后运行 | 38 项中 14 个失败点：7 个 product-full mismatch 错误返回 3，product resolved 字段缺失 1 个，benchmark 锁字段缺失 4 个，锁缺失／篡改错误返回 0 共 2 个。 |
| 审查修复 GREEN | `python -m unittest -v test_preview_color_report.py test_validate_recipes.py` | 38 项通过，耗时 16.849 秒。 |

此前的进程内变异操作只是开发期非门槛探针，本文件不以其输出作为验证证据。可复核证据均为这里列出的可重复 `unittest` 命令。

film_hash 负例从原始 index 重新构造，恢复原始 LUT 字节，在断言前将修改后的 index 写回，并确认保存的 `side` 仍为 65；断言限定为 `film_hash Profile identity mismatch`，不会被 side 或 LUT FNV 错误替代。

resolved params 分别对 `film_stock`、`print_stock`、输入／输出 colour space、输入／输出 CCTF 和 `grain_seed` 注入不匹配。`kodak_vision3_250d`、`kodak_vision3_500t`、`kodak_2383` 分别在非白名单 `log_sensitivity` 增加 null 并要求拒绝。生产校验标准未放松。

### 4.2 指定完整本机回归

实际执行：

```bash
python -m unittest -v source_contract.py test_bake_preview_lut.py test_preview_color_report.py test_validate_recipes.py test_recipe_catalog.py test_recipe_materials.py
```

实际结果：首轮两次分别为 `Ran 107 tests in 27.794s` 和 `Ran 107 tests in 27.784s`，均为 `OK`；审查修复后为 `Ran 109 tests in 30.705s`，提交前 fresh 复跑为 `Ran 109 tests in 49.197s`，均为 `OK`。首轮及本轮 `git diff --check` 均以退出码 0 通过；Git 仅提示工作区 LF 将按其配置转换为 CRLF。该命令覆盖：

- `source_contract.py`
- `test_bake_preview_lut.py`
- `test_preview_color_report.py`
- `test_validate_recipes.py`
- `test_recipe_catalog.py`
- `test_recipe_materials.py`

控制台摘要已录入本文件；RED／GREEN、自审和 Apple 边界的任务记录见 `.superpowers/sdd/task-6-report.md`。

## 5. ΔE00、退出码与正式结果状态

定义和预算未改变：

- ΔE00 为 CIEDE2000；Display P3 编码值先按分段 sRGB CCTF 解码，再转换到 D65 CIELAB。
- median 与 P95 均对升序样本做线性插值；P95 的位置仍为零基 `(n - 1) * 0.95`。
- LUT-only 对每款 recipe 的 ColorChecker 和 neutral-gray 分别执行 median ≤ 2.0、P95 ≤ 5.0，dense grid 不稀释这两个预算。
- LUT-only 的代码契约仍为通过返回 0、超预算返回 2。
- end-to-end 在真实 OutputTransformer 和最终 Display P3 比较未完成时仍为 3／partial；其他非预期失败不能被当作 partial 通过。
- product-full 原始 ProPhoto 输出只检查 finite、opaque 和 resolved metadata，不与 Display P3 LUT 样本混算 ΔE00；实现已复用严格 `bake.render_full`，报告读取 session resolved params。7 个字段的 product-full mismatch 负例均返回 1 且不写 `report.json`，不再误作 3／partial。

本轮没有运行正式 LUT-only 或 end-to-end CLI，因此下表不填实测数值或实际退出码：

| recipe_id | 正式 LUT SHA | LUT-only median／P95／max | LUT-only 实际退出码 | end-to-end 最终 P3 ΔE00 | end-to-end 实际退出码 |
| --- | --- | --- | --- | --- | --- |
| `original.daylight_250d` | 未生成 | 未测量 | 未执行 | 未实现／未测量 | 未执行；代码契约保持 3／partial |
| `original.portrait_400` | 未生成 | 未测量 | 未执行 | 未实现／未测量 | 未执行；代码契约保持 3／partial |
| `original.tungsten_500t` | 未生成 | 未测量 | 未执行 | 未实现／未测量 | 未执行；代码契约保持 3／partial |

## 6. 合成数值诊断场景带

当前 fixture 固定包含以下 10 类，每类为 16 × 64 像素：

1. `neutral_grayscale`
2. `colorchecker`
3. `skin`
4. `sky`
5. `foliage`
6. `highlight_edge`
7. `red_clothing`
8. `mixed_illuminants`
9. `point_lights_night`
10. `grain_halation_100pct`

本轮仅验证场景名称、顺序、形状、分类、有限值、取值范围和 crop 文件结构。测试会在临时目录写入 NPZ crop，但未将这些合成带导出为审美样片，也未写入正式资源。

## 7. 缺失资产与 Apple 外部门槛

以下项目均未执行，须在具备正式资产和 Apple 环境后另行记录真实命令、日志与结果：

1. 用真实 shipping engine 为三款配方分别烘焙并校验正式 33³ Preview LUT；记录实际 LUT／manifest SHA 和 engine build info。
2. 三款分别运行 LUT-only 正式报告，记录实测 median、P95、max、样本数、worst sample 和实际 0／2 退出码。
3. 三款分别运行 end-to-end；只接受实际 0 或 3，其他退出码视为失败。最终 P3 比较未完成时保留 partial 原因，不得改称 complete。
4. 在 Apple 环境运行真实 full-render benchmark，记录 product-full 的 finite、opaque、resolved metadata 和实测耗时；本轮没有 benchmark 数字。
5. 运行 engine all、`gpu_smoke`、math guard、minilab checks；真实 parity 只有提供并实际使用 REF 才能记为已执行。
6. 运行 XCTest 和真实设备样片拍摄；完成首轮配方的目视评审前，CHANGELOG 继续保持“首轮配方／待真实样片目视评审”。

## 8. 阶段 4 最终本机复验与源码审查

最终复验 HEAD：`832c34e9afced81fc8cdfaff2597e23189e1cff3`。以下命令均在 Windows 工作区重新执行并观察退出码 0：

| 检查 | 最终结果 |
| --- | --- |
| `python -m unittest discover -s ios/FilmCamera/tools -p "test_*.py"` | 90 项，OK |
| `python ios/FilmCamera/tools/source_contract.py` | 36 项，OK；与上一行合计 126 项现行 FilmCamera 本机检查 |
| `python -m unittest discover -s engine/tests -p "ios*_contract.py"` | 10 项，OK |
| `cd engine/tests && python -m unittest test_spk_test_paths.py -v` | 9 项，OK |
| `python .superpowers/sdd/phase2-whole-review-contract.py` | 14 项，OK |
| 四个 iOS／CI shell 的 `bash -n` | 全部退出码 0；不是 macOS Bash 3.2 实机验证 |
| PyYAML BaseLoader 解析 `.github/workflows/*.yml` 与 `ios/FilmCamera/project.yml` | 5 个文件可解析；不等于 GitHub Actions 已调度 |
| `recipe_materials.py check-lock` | 12 个锁定文件，OK |
| `minilab_catalog_check.py ios/build/recipe-EngineResources` | 2 entries、2 tables、6591056 bytes payload，OK |
| `git diff --check`、`git status --short --branch` | 无格式错误；工作树干净，仅显示 `feature/ios-film-camera` |

最终独立全分支源码复审结论为“源码可交付性 Approved”，Critical／Important／Minor 均为零。异步测试的 deadline、预取消清理、非默认配方负例及 preview load 入口的持久化顺序断言均已补齐；这些仍不是 XCTest 执行结果。

两份 `.superpowers/sdd` 下被忽略的 Phase 2 focused 历史快照包含旧 API／文案断言，不属于现行门禁；本记录不以它们冒充当前回归，也不为迎合快照回退生产接口。

截至该 HEAD，仍未 push、未触发 Actions、未生成正式 Preview LUT／metallib、未进行 Apple 编译或 XCTest。云端、真机、最终 P3 与审美验收继续保留下述状态：**未执行／Pending**。
