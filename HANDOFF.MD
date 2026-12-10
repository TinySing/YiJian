# 项目交接

- 仅构建到 `build/一见.app` 不会替换 `/Applications/一见.app`，不同目录的副本还可能同时出现在 Spotlight。`build.sh` 构建成功后会安装到应用程序目录并移走构建副本；安装前需退出正在运行的一见。
- 安装中断时若存在 `build/.previous-install`，先检查该备份和 `/Applications/一见.app`，再决定如何恢复，勿直接删除备份。
