# LookRecipe 变更记录

## 首轮配方／待真实样片目视评审

- 建立固定 catalog，默认配方为 `original.daylight_250d`，顺序固定为日光、人像、灯光。
- `original.daylight_250d` revision 2：保留原 26 个 wire 字段和 10 个 preview 字段的全部数值，仅迁移到 schema v2、提升 revision 并补充 provenance。
- `original.portrait_400` revision 1：首轮人像 400，使用 `kodak_portra_400`＋`kodak_portra_endura`，preview seed 为 400003。
- `original.tungsten_500t` revision 1：首轮灯光 500T，使用 `kodak_vision3_500t`＋`kodak_2383`，preview seed 为 500003。
- 新增两款沿用日光的其余首轮参数；这些数值选择尚未经过真实样片目视评审，不代表肤色、夜景、红衣或混合光审美已经达标。
- Profile 修改：无。五个被引用 Profile、81×5 nm 光谱、log-exposure 轴、minilab LUT 和引擎算法均未修改。
- 三款配方及材料锁的变更应同步记录于此；正式 Preview LUT 必须由真实 shipping 引擎另行生成，本记录不代表已生成或验收预览资产。
- 三配方报告须绑定 recipe ID、revision 与材料锁 SHA-256；10 类合成场景带只作数值诊断，不是审美样片。Apple 实测与真实样片目视评审仍未完成。
