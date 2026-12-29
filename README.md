# GIS 资产检索（Win顺 插件）

在 Win顺 的搜索框里直接找本地 GIS 数据：FileGDB / Personal GDB / Shapefile 里的**图层**，
以及工程、影像文件。仿 [GeoSearch-Pro](https://github.com/undowhat/GeoSearch-Pro) 的资产透镜思路，
但做成 Win顺 常驻插件，全程键盘操作，只读扫描，不改任何源数据。

## 关键字与用法

命令关键字：`gis`、`gdb`、`shp`（三者等价）。

| 输入 | 结果 |
| --- | --- |
| `gis` | 仪表盘：索引统计 + 按几何/种类收窄的透镜行 + 重建索引 |
| `gis 城镇开发边界` | 按图层名、数据集名、路径搜索 |
| `gis 面 开发边界` | 先按几何收窄（面），再按关键字 |
| `gis 线` `gis 点` `gis 表` | 只看线 / 点 / 属性表 |
| `gis 容器` | 只看 gdb / mdb 目录本身 |
| `gis 工程` | 只看 mxd / aprx / qgz / lyr / tif 等工程与影像 |
| `gis czkfbj` | 英文图层名同样可搜；`开发边界` 会自动带上 `czkfbj` 别名 |

结果行上：

- **Enter**：图层行定位到所属 gdb 文件夹（`.gdb` / `.mdb` / `.shp` / 工程行直接打开）
- **Ctrl+Enter**：复制逻辑路径（如 `D:\数据\x.gdb\数据集\图层名`）
- **Shift+Enter**：打开所在文件夹
- 图层行右侧内容面板（`details`）显示类型、数据集、路径、大小、修改时间

内置同义词：图斑↔dltb、开发边界↔czkfbj、永农↔yjjbht、生态红线↔stbhhx、用地用海↔ydgh、行政区↔xzq。
可在插件设置里用 `词=别名1,别名2` 逐行追加，例如 `路名=mc,roadname`。

## 依赖

- Windows PowerShell 5.1（插件用系统自带的 `powershell` 启动，不需要额外安装运行时）
- **GDAL 的 `ogrinfo.exe`**：只用来以只读方式列出 gdb / mdb 里的图层名。
  装过 QGIS / OSGeo4W / GDAL 任一即可，插件会自动在 `Program Files`、`Program Files (x86)`、
  `%LOCALAPPDATA%` 下找 `QGIS*` / `OSGeo4W*` / `GDAL*` 的 `bin\ogrinfo.exe`（取最新版本）。
  找不到时可在设置 `ogrinfo 路径` 里直接填，例如
  `C:\Program Files\QGIS 4.4.1\bin\ogrinfo.exe`。
- 不需要 ArcGIS、arcpy 或任何 Python 环境；没有 ogrinfo 时 `.shp`、工程、影像仍能正常索引，
  只有 gdb / mdb 里的图层名会缺失（仪表盘与结果行会如实反映）。

## 实现说明（为什么这样读数据）

- `.gdb` / `.mdb`：用 `ogrinfo -ro -q -so`（GDAL 的 OpenFileGDB / PGeo 驱动）列出
  `Group`（数据集别名）与 `Layer: 名称 (几何类型)`，不解析几何与属性、不打开要素。
- `.shp`：只读文件头 100 字节判断几何类型（Shapefile 的形状类型在偏移 32，little-endian；
  文件码是 big-endian），不起子进程。
- 索引落盘为 `index.tsv`，另有 `containers.tsv` 按容器 mtime 缓存，重建时没变过的 gdb 不再解析。
- 扫描用 `[IO.Directory]` / `[IO.FileInfo]` 直接枚举，跳过符号链接与 `.git` / `node_modules` 等目录；
  桌面级规模（约 8000 目录 / 5 万文件 / 550 个容器）首次建索引约 1.5 分钟，之后复用缓存约 30 秒。

## 权限与数据

- `files:read`（读文件）：只读扫描设置里「索引目录」下的 GIS 资产。默认索引目录是 `%USERPROFILE%\Desktop`，
  可在设置里改成一个或多个目录；读取范围仅限这些目录内的 gdb / mdb / shp、工程与影像文件。
  扫描时跳过目录联接（junction）、文件符号链接和「排除的目录」，不跟随到联接或链接指向的其他位置。
- `processes`（启动进程）：唯一用途是启动 `ogrinfo.exe` 子进程，以只读方式列出 gdb / mdb 里的图层名。
  插件本身不做任何写源数据的操作；Win顺 的普通沙箱下这些声明属于告知性质。
- 插件的全部运行数据在
  `%LOCALAPPDATA%\WinShun\plugins\sjzplaning.geosearch.data`：
  `index.tsv`（索引）、`meta.json`（构建信息与错误样本）、`containers.tsv`（容器缓存）、
  `build-progress.json`（进度）、`build.log`（构建日志）、`build-config.json`（本次构建配置）。
  删除该目录即可彻底清空索引（插件下次启用会重建）。
- 不写注册表、不写源数据目录、不联网。

## 失败与边界

- **没有 ogrinfo**：gdb / mdb 图层名为空，结果行只到容器级别；仪表盘摘要与 `build.log` 会写明原因。
- **容器解析失败**（例如 `.building.gdb` 这种正在创建的库、或损坏库）：该容器记为失败并写入
  `meta.json` 的 `errorSample` 与 `build.log`，其它容器继续，不伪造结果。
- **文件已移走**：Enter 时若路径不存在，提示「文件已经不在这个位置了」，不会假装成功。
- **索引超大**：超过设置 `最多索引条目`（默认 2 万）时停止收录，`meta.json` 里 `truncated: true`。
- **索引过期**：设置里开着「12 小时后自动更新索引」时，过期后先用旧索引应答、后台重建；
  改了索引目录会立即后台重建。
- **首次启用**：还没有索引时，结果里显示「正在建立索引…」并每 2 秒自动刷新，插件卡片上也能看到进度。

## 安装与调试

1. 把整个 `sjzplaning.geosearch` 目录放到 `%LOCALAPPDATA%\WinShun\plugins\`（从开发者页创建的模板已在此）。
2. 在 Win顺 **设置 › 插件** 里启用「GIS 资产检索」，首次启用时在 Win顺 窗口确认权限。
3. 搜索框输入 `gis` 看仪表盘；改设置后插件会自动重建索引。
4. 命令行调试（需在 设置 › AI 助手 打开命令行连接）：

   ```powershell
   ws plugin install <插件目录>
   ws plugin enable sjzplaning.geosearch
   ws plugin list --json
   ```

   `stderr` 与协议错误记录在 `%LOCALAPPDATA%\WinShun\plugins.log`。

## 许可

MIT。
