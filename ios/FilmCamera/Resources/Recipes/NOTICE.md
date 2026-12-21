# LookRecipe 与材料许可说明

## 首轮原创配方

`original.daylight_250d`（日光 250D，revision 2）、`original.portrait_400`（人像 400，revision 1）和 `original.tungsten_500t`（灯光 500T，revision 1）是 SpektraLab Phase 4 original LookRecipe。三款 JSON 配方采用 **CC BY-SA 4.0**；许可全文与署名要求见 https://creativecommons.org/licenses/by-sa/4.0/ 。

这些文件只组合既有材料与既有引擎参数，不是厂商官方配方，也不表示厂商背书。首轮配方仍待真实样片目视评审。

## 五个未修改 Profile 的署名与引用要求

本目录配方引用以下五个 `engine/resources/profiles/` 文件。它们保持上游原始字节，未修改 Profile、光谱、密度或 log-exposure 数据。

| stock | Profile 自带名称 | 作者与上游 |
|---|---|---|
| `kodak_vision3_250d` | Kodak Vision3 250D | Andrea Volpato／spektrafilm |
| `kodak_portra_400` | Kodak Portra 400 | Andrea Volpato／spektrafilm |
| `kodak_portra_endura` | Kodak Professional Portra Endura | Andrea Volpato／spektrafilm |
| `kodak_vision3_500t` | Kodak Vision3 500T | Andrea Volpato／spektrafilm |
| `kodak_2383` | Kodak Vision 2383 | Andrea Volpato／spektrafilm |

上游项目：https://github.com/andreavolpato/spektrafilm 。再分发和衍生使用必须保留作者署名、项目链接、相同许可与修改说明，并遵守引用要求。以下三段逐字保留五个 Profile 各自 `metadata` 中共同的版权、许可和引用文本：

```text
Copyright (c) 2026 Andrea Volpato. Licensed under CC BY-SA 4.0.
spektrafilm profile by Andrea Volpato, licensed under CC BY-SA 4.0. Redistribution and derivatives must credit the author, link the project (https://github.com/andreavolpato/spektrafilm),preserve this license, and remain CC BY-SA 4.0.Modifications must be noted. Full text of the license and attribution requirements: https://github.com/andreavolpato/spektrafilm/blob/main/SPEKTRAFILM_LICENSE.txt.
If you use this profile in your work, please cite the spektrafilm project: https://github.com/andreavolpato/spektrafilm, see CITATION.cff for details.
```

Profile 修改：无。完整 CC BY-SA 4.0 许可与 Andrea Volpato 的前言随引擎资源中的 `Licenses/SPEKTRAFILM_LICENSE.txt` 分发。

## 关联材料

`print_luts.json`、`spektralab_constants.bin` 中的 print LUT 和 `minilab/` 表是上述材料的衍生数据，继续按 CC BY-SA 4.0 及相同署名、引用和修改说明要求使用。minilab 校准不修改 Profile。`neutral_print_filters.json` 保留其上游材料归属；product overlay 的 `neutral_print_filters_colour.json` 与 `PRODUCT_PROFILES_NOTICE.md` 保留 SpektraLab 自带数据来源说明。Kodak、Portra、Vision 等名称属于各自权利人，仅用于标识材料。
