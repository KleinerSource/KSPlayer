# iOS FFmpeg 9.0.2 组件升级说明

本次基于 `main`（保留全部 54 个稳定性提交）升级至 **FFmpeg `n9.0.2`（LGPL-3.0-or-later）**，同时保持最低系统版本 **iOS 16.0**、静态 XCFramework 与 `-Wl,-force_load` 共存机制（兼容 `media_kit`）。

## 主要升级项

### 1. 底层与构建（`FFmpeg` / `FFmpegKit`）
- **FFmpeg `n9.0.2`**（`libavcodec/avformat/avdevice 63.1.102`，`libavfilter 12.1.102`，`libavutil 61.1.102`，`libswresample 7.1.102`，`libswscale 10.1.102`），重新应用 `kCVPixelBufferMetalCompatibilityKey` 补丁。
- **许可切换**：移除 `--enable-gpl`，仅保留 `--enable-version3`（**LGPL-3.0-or-later**），强制检查 `CONFIG_LIBASS`。
- **依赖升级**：`libdav1d 1.5.4`、`libsrt 1.5.7`、`libass 0.17.5`（启用 `--enable-coretext`、保留 `--disable-fontconfig`）、`harfbuzz 14.5.0`、`fribidi 1.0.17`（`-Dbin=false`）、`freetype 2.14.3`、`gmp 6.3.0`、`nettle 3.10.2`、`gnutls 3.8.9`。
- **清理 shim**：移除 `avformat_shim.h` 中未使用的 `struct URLContext`、`ffurl_context_class` 与 `ff_isom_write_vpcc`。

### 2. KSPlayer P0 适配与 `libass` 增量渲染
- **FFmpeg 9 适配**：新增纯 Swift `VP9Configuration.swift` 替代私有 `ff_isom_write_vpcc`；Closed Captions 改为通过 `AV_FRAME_DATA_A53_CC` 公开 frame side data 按需创建轨道。
- **`libass` 接入**：`Package.swift` 启用 `libass`，`KSPlayer.podspec` 依赖 `Libass 0.17.5` 与 `FFmpegKit 9.0.2`。新增线程安全增量渲染器 `AssRenderer`，支持 CoreText 字体回退与 `detectChange == 0` 跳过；`KSOptions.enableLibassRendering` 默认开启。

### 3. KSPlayer P1 画质、性能、字幕与音频增强
- **纯 Metal SDR→HDR 203-nit 样条映射**（无 `libplacebo`）：`Shaders.metal` 新增 `colorSDRToHDRSpline` / `colorSDRToHDR`（C1 连续单调 Hermite 样条，BT.709→BT.2020 + PQ），由 `KSOptions.enableSDRToHDR` 控制。
- **动态 HDR 温控降级**：新增 `DynamicHDRPolicy`（`KSOptions.dynamicHDRPolicyMode`: `.automatic` / `.always` / `.off`），按 `thermalState`、`isLowPowerModeEnabled` 与倍速状态自动降级重着色器，并在 `runtimeInfo["thermalRelief"]` 暴露。
- **异步 Metal 提交**：`MetalRender` 使用 `DispatchSemaphore(value: 3)` 与 `addCompletedHandler` 持有 `pixelBuffer` 生命周期，移除主线程同步 `waitUntilCompleted()`。
- **双字幕与 HDR PQ 字幕**：`SubtitleModel` 新增 `secondarySubtitleInfo` / `secondaryParts`；`KSMEPlayer` 新增 `setSecondarySubtitleTrack(_:replacing:)`；`KSOptions.enableHDRSubtitles` 与 `hdrSubtitleBrightnessNits` 支持可控 PQ 亮度渲染。
- **空间音频与后端选择**：`KSOptions` 新增 `audioEnginePreference`（`.automatic` / `.audioEngine` / `.audioRenderer`）与 `spatialAudioEnabled`，保留手机外放立体声下混防削波逻辑。
- **GPU 去隔行与精选 Anime4K（纯 Metal）**：`KSOptions.deinterlaceMode` 支持 `metalYadif` 与 VideoToolbox Temporal（不再强行切软解）；`KSOptions.anime4KPreset`（`.off` / `.restoreFast` / `.upscaleSharpen` / `.modeA`）通过 `Anime4KPipeline` 在同一次 Metal 命令缓冲中完成。

## 验证边界
- Windows 侧已通过 `FFmpegKit` 构建器/分发/发布单测、`build.py prepare`、与涵盖 DoVi / BT.2390 / SDR→HDR / YADIF / Anime4K 的同源 Metal 数学 CPU 参考测试。
- Apple SDK 编译、XCTest、Metal 实际渲染与 iOS 真机 HDR/热降级验收需在 macOS / GitHub Actions 上执行。
