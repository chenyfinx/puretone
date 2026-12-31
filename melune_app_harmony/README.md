# melune_app_harmony · 弥音 v3 鸿蒙版（Flutter-OH + ArkTS 壳）

`v3` 线的 HarmonyOS（鸿蒙 / OpenHarmony NEXT）移植工程，包名 `com.melune.player.v3`，应用名「弥音 3.0」。
当前版本 `3.0.0-beta.7+311`（鸿蒙侧 `versionName 3.0.0-beta7` / `versionCode 3000119`）。

它与仓库里的其他目录并列、互不影响：

| 目录 | 说明 |
| --- | --- |
| `demo_app/` | 上游 prism_ui 三页原型 |
| `melune_app/` | v3 的 Android / Windows / TV / 车机 Flutter 线 |
| **`melune_app_harmony/`** | 本目录，HarmonyOS 移植（Flutter 页面 + ArkTS 原生壳） |

## 架构

- **`lib/`**：Flutter 页面（Apple Music 液态玻璃风格）。与 `melune_app/` 同源，但这一支额外接了鸿蒙通道：桌面服务卡片冷启点播、实况窗歌词、锁屏控件、空间音效自建卷积、原生 EQ 渲染换源。
- **`ohos/`**：ArkTS 壳工程。`entry/src/main/ets/` 里是 `MelunePlayerChannel`（播放器通道 + 卡片快速起播）、`MeluneAudioFx`（EQ / 卷积渲染）、`MeluneCard`（1×2 / 2×2 / 2×4 / 4×4 桌面卡片）、`MelunePlaybackSession`（媒体会话 / 实况窗）、`MeluneSystemChannel`（系统能力桥）。
- **`ohos/entry/src/main/cpp/melune_audio.cpp`**：本地音频后处理（10 段 EQ、卷积混响），离线渲到 WAV 后换源。

## 功能

- 播放源：酷狗 / 酷我 / 咪咕 / 网易云 / QQ 音乐 / 汽水音乐六平台注册表，开关、排序持久化；洛雪（LX）兼容 `.js` 音源可导入运行。
- 榜单：五个平台真实榜单接口（酷狗 / 网易云 / QQ / 酷我 / 咪咕），咪咕走 `rank-index/v2.0` 目录 + `rank-info/v1.0` 曲目。
- 播放：桌面卡片冷启「原生先出声、Dart 只接管」，首帧约 0.1–1 s；切歌不换源、音效不丢。
- 音效：10 段均衡器 + 自建卷积空间音效，选择落盘、冷启自动恢复。
- 本地音乐：整目录扫描、内嵌 / 外挂封面与歌词、目录索引复用。

## 构建

需要 Flutter-OH（3.47，带 `ohos` 平台）与 DevEco Studio（HarmonyOS SDK 5.0.5 / API 17）。

```powershell
# 1) 签名：用 DevEco 打开 ohos/，Project Structure → Signing Configs 勾选自动签名
#    （仓库里的 build-profile.json5 故意留空，不保存任何证书）

# 2) 取依赖
cd melune_app_harmony
flutter pub get

# 3) 出包
cd ohos
hvigorw --mode module -p module=entry@default -p product=default -p buildMode=release assembleHap --no-daemon
# 产物：ohos/entry/build/default/outputs/default/entry-default-signed.hap
```

`pubspec.yaml` 里 `prism_ui` 走 `path: ../packages/prism_ui`，所以本目录必须放在仓库根、与 `packages/` 平级。

## 已验证

在 HarmonyOS 5.0 真机（签名 HAP）上验证：在线音源播放、六平台切换、五平台榜单、桌面四种尺寸卡片（含冷启点播）、锁屏控件、实况窗歌词、横屏歌词舞台、EQ / 空间音效换源与冷启恢复、洛雪音源导入、本地扫描。

## 未包含

签名材料（`.sign/`、`.p12` / `.cer` / `.p7b`、AGC Profile）、构建产物与缓存（`entry/build/`、`.cxx/`、`oh_modules/`、`rawfile/flutter_assets/`）、本机绝对路径（`local.properties`、`ohos/package.json`）。
