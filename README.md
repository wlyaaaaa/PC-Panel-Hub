# PC Panel Hub

- 两块屏使用最高亮度。机箱屏的 FPS 到四位及以上时，来源和 FPS 移到数字上方，给长数字留出整栏。数值按可用宽度等比缩小，保留末位和单位。
- 机箱屏并排显示 CPU 和 GPU，画出最近一分钟的走势，底部列出综合占用最高的三个应用。要把重点数字从正绿换成深色，告诉 AI「机箱换回 A」即可，[两套配色可以直接切换](docs/startup.md#local-configuration)。
- 水冷屏显示时钟、手机电量、手机通知、系统事件、音乐、游戏和 AI 待答提醒。退出 Wallpaper Engine 后，这些内容继续显示在 Windows 背景上，水冷屏不会自动重开壁纸软件。用 Win+F1 清临时信息，Win+F2 开关时钟和电量，Win+F3 看待答问题，Win+F4 回看普通通知。[快捷键详情](docs/hs2-crystal-overlay.md#快捷键)
- **我怎么用：**开机后自动运行。机箱屏拔下再插回，哪怕 Windows 换了串口号，也会自动恢复指标画面。屏幕没显示时，可以双击 `start-side-screen.cmd` 手动启动。
- **怎么知道正常：**看机箱屏的时钟是否每秒跳动、内容是否更新；曲面屏应显示当前有用的信息。
- **坏了怎么提醒我：**已配置只读[每晚自检](E:/PCConfig/docs/runtime/nightly-project-checks.md)，仅覆盖登记的检查命令；其他问题仍直接跟 AI 说。
- **让 AI 做什么：**请 AI 检查两块屏的状态和日志，按故障范围修复，并在实体屏上确认结果。

安装、修复和配置见 [启动与恢复](docs/startup.md)；曲面屏功能见 [曲面屏说明](docs/hs2-crystal-overlay.md)；实况接线与按需取数见 [实况数据](docs/live-data.md)。
