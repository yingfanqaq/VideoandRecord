# macOS 录音/录屏到剪切板（Raycast Script Commands）

这个目录提供 2 个“同一命令开关”脚本：

- `toggle_audio_clipboard.sh`
  - 第一次执行: 开始录音
  - 第二次执行: 停止录音，并把音频文件放到剪切板
- `toggle_video_clipboard.sh`
  - 第一次执行: 默认打开自定义选区蒙层（基于当前鼠标所在屏幕），拖拽后可继续拉伸边框，点右下角 `✓` 后开始录制
  - 第二次执行: 停止录制，并把视频文件放到剪切板

## 依赖

- `ffmpeg`（录音 `ffmpeg` 后端 / 默认录音后处理）
- `screencapture`（macOS 自带，录屏 / 默认录音后端）
- `osascript`（macOS 自带，写入剪切板）
- `swift` / `swiftc`（编译选区工具）

## 首次权限

首次运行时，macOS 可能会请求以下权限：

- 麦克风权限（录音 / 录屏含音频时）
- 屏幕录制权限（录屏 / 默认录音后端）

若终端里录屏始终失败（`screencapture_exit_code=1` / ffmpeg 无输出），优先检查：
- `Terminal` 与 `Raycast` 是否都已在“屏幕录制”里开启
- 修改权限后请完全退出并重新打开对应 App 再重试

## 使用方式

1. 给脚本执行权限：

```bash
chmod +x toggle_audio_clipboard.sh toggle_video_clipboard.sh
```

2. 在 Raycast 的 Script Commands 里分别绑定这两个脚本。
3. 为每个脚本配置一个快捷键。
4. 录屏命令必须从当前登录用户的图形会话内触发（Terminal/Raycast），不要在 ssh 会话里运行。

## 输出文件

- 保存目录：`~/Movies/RaycastRecordings`
- 状态目录：`~/Library/Caches/raycast-recorder`
- 若权限受限，脚本会自动回退到 `/tmp/raycast-recordings-$USER` 和 `/tmp/raycast-recorder-$USER`

## 可选环境变量

- `AUDIO_BACKEND`: `screencapture`(默认，音质更接近录屏音轨) / `ffmpeg` / `auto`
- `AUDIO_DEVICE_INDEX`: 指定录音设备索引（优先级最高；设置后会自动走 `ffmpeg` 后端）
- `AUDIO_SOURCE`: `mic` 或 `system`（默认 `mic`）
  - `mic`: 优先选麦克风设备
  - `system`: 优先选 BlackHole / Loopback / Soundflower / iShowU 等回环设备
- `AUDIO_CODEC`: `aac`(默认于 `screencapture`) / `alac`(默认于 `ffmpeg`) / `pcm`(wav)
- `AUDIO_GAIN`: 输入增益，默认 `1.0`，若有爆音/沙哑可设 `0.7~0.9`
- `AUDIO_DENOISE`: 设为 `1` 开启轻度降噪（高通+FFmpeg afftdn），默认 `0`
- `AUDIO_NOISE_PROFILE`: `none` / `mild` / `strong` / `hum`（未设置时，兼容 `AUDIO_DENOISE`）
- `AUDIO_EXTRA_FILTER`: 追加自定义 FFmpeg 音频滤镜（会拼接到预设后）
- `AUDIO_CHANNELS`: 可选，强制声道数（默认不强制，使用设备原生声道）
- `AUDIO_SAMPLE_RATE`: 可选，强制采样率（默认不强制，使用设备原生采样率）
- `DELETE_AFTER_COPY_SECONDS`: 复制到剪切板后延时删除文件秒数，默认 `30`
- `VIDEO_MODE`: `region`(默认，自定义蒙层选区，按当前鼠标所在屏幕) / `system_ui`(系统录屏工具条选区)
- `VIDEO_WITH_AUDIO`: 默认 `1`，录屏同时录入默认麦克风（设为 `0` 可关闭）
- `VIDEO_MAX_SECONDS`: 限制录屏时长（秒，默认 `0` 表示不限制，由再次触发命令停止）
- `VIDEO_DISPLAY_INDEX`: 指定录制显示器（例如 `1`，会强制加 `-D`）
- `VIDEO_USE_SELECTOR_DISPLAY`: 默认 `0`，优先使用全局坐标区域录制；设为 `1` 时会使用选区返回的显示器索引强制加 `-D`
- `VIDEO_RESOLVE_DISPLAY_BY_SIZE`: 默认 `1`，按选区屏幕分辨率自动校准 `screencapture -D` 索引
- `VIDEO_DISPLAY_PROBE_MAX_INDEX`: 校准时最多探测的显示器索引（默认 `6`）
- `VIDEO_AUDIO_DEVICE_ID`: 录屏时指定音频输入设备 ID（对应 `screencapture -G`）
- `VIDEO_FFMPEG_DEVICE_INDEX`: 当回退到 ffmpeg 录屏时，指定 avfoundation 视频设备索引
- `VIDEO_ALLOW_NON_SCREEN_DEVICES`: 设为 `1` 时，ffmpeg 回退允许尝试非屏幕设备（如摄像头）；默认 `0`
- `VIDEO_FFMPEG_INPUT_PIXEL_FORMATS`: ffmpeg 回退尝试的输入像素格式列表（默认 `nv12,bgr0,uyvy422,yuyv422,0rgb`）
- `VIDEO_FFMPEG_STARTUP_TICKS`: ffmpeg 启动阶段等待 raw 文件写出的轮询次数（每次 0.1s，默认 `80`）
- `VIDEO_FFMPEG_FINALIZE_WAIT_TICKS`: 停止后等待 raw 文件落盘的轮询次数（每次 0.1s，默认 `50`）
- `VIDEO_FPS`: ffmpeg 回退录屏帧率（默认 `30`）
- `VIDEO_FFMPEG_PRESET`: ffmpeg 回退编码 preset（默认 `veryfast`）
- `VIDEO_FFMPEG_CRF`: ffmpeg 回退编码质量（默认 `18`，越小越清晰）
- `VIDEO_FINAL_PRESET`: ffmpeg 回退停止后生成最终 mov 的编码 preset（默认 `veryfast`）
- `VIDEO_FINAL_CRF`: ffmpeg 回退停止后生成最终 mov 的质量（默认 `18`）

## 音频说明（重要）

- 仅用系统原生能力，通常只能直接录麦克风输入。
- 电脑内部播放声音（system audio）需要安装回环虚拟声卡（如 BlackHole 2ch）并正确路由。
- 默认走 `AUDIO_BACKEND=screencapture`（更接近录屏音轨听感）；如需指定设备索引会自动切到 `ffmpeg` 后端。
- 可先运行 `./toggle_audio_clipboard.sh --list-devices` 查看音频设备索引，再在 Raycast 里固定 `AUDIO_DEVICE_INDEX`。

## 视频排错

- 可运行 `./toggle_video_clipboard.sh --self-test`，会实际弹出自定义选区蒙层并输出返回码与日志路径。
- 若你的环境里自定义蒙层异常，可切换系统工具条模式：

```bash
VIDEO_MODE=system_ui ./toggle_video_clipboard.sh
VIDEO_MODE=system_ui ./toggle_video_clipboard.sh
```

- `region` 模式会在所有显示器显示蒙层；你在哪个显示器框选就录哪个显示器区域（更适配外接屏）。
- 若系统直录区域失败，脚本会自动回退到“录整屏 + 停止后按选区裁剪”。
- 若 `screencapture -v` 在你的机器上持续失败，脚本会自动回退到 `ffmpeg(avfoundation)` 录屏并裁剪。

## 音频调参建议

- 先固定设备为内建麦克风并显式走 `ffmpeg` 后端，例如 `AUDIO_BACKEND=ffmpeg AUDIO_DEVICE_INDEX=1`。
- 仍有电流底噪时，优先尝试：

```bash
AUDIO_DEVICE_INDEX=1 AUDIO_CODEC=pcm AUDIO_NOISE_PROFILE=mild ./toggle_audio_clipboard.sh
AUDIO_DEVICE_INDEX=1 AUDIO_CODEC=pcm AUDIO_NOISE_PROFILE=mild ./toggle_audio_clipboard.sh
```

- 底噪仍明显可试 `AUDIO_NOISE_PROFILE=strong`（会更强降噪，也可能损失部分细节）。
