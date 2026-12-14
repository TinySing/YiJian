# 项目交接

- 登录自启使用 `SMAppService.mainApp`，以系统状态为准，不能只写 `config.launchAtLogin`；待授权时引导到系统登录项设置，回到应用后刷新状态。需用安装后的应用实测登录自启。
- `requiresApproval` 不代表自启已生效，开关仅在 `enabled` 时开启；待授权时再次开启应跳转系统设置，避免重复注册。刷新系统状态时清除过期错误，操作失败则在刷新后写入本次错误。
- “应用启动”任务仅在 `applicationDidFinishLaunching` 调用一次 `runLaunchSchedules()`，复用现有执行及日志；不能在重排定时器、系统唤醒或编辑保存时触发，`nextFireDate` 对此规则返回 `nil`，不增加轮询。

- 仅构建到 `build/一见.app` 不会替换 `/Applications/一见.app`，不同目录的副本还可能同时出现在 Spotlight。`build.sh` 构建成功后会安装到应用程序目录并移走构建副本；安装前需退出正在运行的一见。
- 安装中断时若存在 `build/.previous-install`，先检查该备份和 `/Applications/一见.app`，再决定如何恢复，勿直接删除备份。
- 更新 README 界面预览时，先确认截图来自当前源码构建；应用版本号相同不能证明界面一致，`docs/screenshots/` 中的历史实拍和目标稿也不能直接当作最新截图。公开图片只保留应用窗口，检查并避开账号、凭证及私人待办。
- README 主预览保留深色渐变背景的横版展示构图，用最新截图更新面板，不直接换成孤立竖图；合成展示图不要标作未经处理的实拍。
- 推送源码不会更新 GitHub Release 的 DMG。发布时同步源码与包内版本号、README 下载文件名和 Git 标签；仅在确认源码及资源与已有构建一致时复用二进制。修改包内 Info.plist 后需重新签名，并挂载 DMG 核验版本和签名，再上传发布。
