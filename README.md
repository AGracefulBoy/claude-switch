# Claude Switch

[![测试](https://github.com/AGracefulBoy/claude-switch/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/AGracefulBoy/claude-switch/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

在自己的多个 Claude 账号之间切换 **macOS 桌面端**登录，不用重新输验证码，Code 会话列表也跟着走。

可以用菜单栏应用，也可以用命令行。不联网，不读钥匙串，不解密任何登录数据。

![首页、切换前确认、切换进度和添加账号的界面，图中是示例数据](app/preview.png)

> 非官方工具，与 Anthropic 无关。只用于你自己的账号，并请遵守 Anthropic 的服务条款。

## 为什么做这个项目

我有不止一个 Claude 账号，在桌面端来回换时总遇到两个麻烦：

1. **每次都要重新登录。** 桌面端同一时间只保留一个登录，换账号就要退出，再走一遍登录和验证码。
2. **换了账号，Code 会话列表就空了。** 对话正文其实还在电脑上（`~/.claude/projects`，所有账号共用），但桌面端按“账号 + 组织”分开存会话列表，新账号看不到旧会话。手动复制列表能解决，可是每换一次就要做一次。

有的工具只切换 Claude Code 命令行的登录或接口配置，管不到桌面端；把几个账号的会话目录用软链接合并，新版桌面端又不认。所以做了这个小工具：点一下，登录和会话列表一起换过去。

因为动的是登录数据，设计上优先保证安全：切换前先备份，失败就还原，遇到不认识的格式宁可停下；不联网，代码也尽量少，方便你自己读一遍再用。

## 安装

需要：

- macOS 13 以上，已安装并登录 Claude 桌面端
- Xcode 命令行工具，没有的话先运行 `xcode-select --install`

目前没有现成的安装包，需要在自己电脑上编译：

```bash
git clone https://github.com/AGracefulBoy/claude-switch.git
cd claude-switch
app/build.sh install
```

应用会装到 `~/Applications/Claude Switch.app` 并启动。更新时运行 `git pull`，再运行一次 `app/build.sh install`。

## 使用方法

菜单栏图标显示当前账号的首字和颜色，点它打开面板。图标被刘海或 Hidden Bar 之类的工具挡住时，双击应用也会打开同样的窗口。

### 第一次使用：添加账号

1. 打开面板，点当前账号上的“起名”，比如“工作号”。
2. 点“添加账号” →“重启 Claude 并登录”。当前登录会先保存，然后 Claude 重启到登录页。
3. 在 Claude 里登录另一个账号。
4. 回到面板，给新账号起名，比如“个人号”。

第一次操作时，macOS 会询问是否允许 Claude Switch 控制 Claude，需要允许。应用只在本机签名，重新编译后可能会再问一次。

登录到一半不想加了，在面板里点“不加了”切回原来的账号。

> **不要在 Claude 里点“退出登录”**，那会让保存的登录失效。换账号和添加账号都请在这里操作。

### 切换账号

点要用的账号，那一行会展开，说明会同步多少个会话。点“重启并切换”，面板会逐步显示进度，完成后 Claude 自动重新打开。

切换要重启 Claude，**正在运行的会话会中断**，请先等它们跑完。新账号第一次被保存时会多等约 35 秒，让 Claude 把登录写完。

### 其他操作

| 想做什么 | 在哪里 |
|---|---|
| 把其他账号的会话带到当前账号 | 面板底部“同步会话”。切换时会自动同步，一般不用点 |
| 改名 | 账号右边的“…” |
| 不把某个账号的会话给其他账号 | 账号右边的“…”，关掉“把会话同步给其他账号” |
| 删除保存的登录 | 账号右边的“…” →“删除登录”。会话不会删除 |
| 开机启动、退出应用 | 面板右下角的设置 |

### 命令行

应用只是界面，所有操作都由打包进去的 `claude-switch` 脚本完成，两种方式可以混用。脚本只用 Python 标准库，系统自带的 3.9 即可。

双击 `切换 Claude 账号.command` 打开菜单，或在系统自带的“终端”里运行（不能在 Claude 里运行，因为切换要先退出 Claude）：

```bash
./claude-switch                    # 菜单
./claude-switch list               # 列出账号
./claude-switch name 工作号         # 给当前账号起名
./claude-switch add                # 保存当前账号，打开登录页添加另一个
./claude-switch use 个人号          # 切换
./claude-switch rename 个人号 备用号 # 改名
./claude-switch remove 备用号       # 删除保存的登录
```

第一次运行时，macOS 会询问是否允许终端控制 Claude，需要允许。

## 会话同步

切换时，把已添加账号的会话列表补到目标账号。对话正文本来就由所有账号共用（`~/.claude/projects`），这里只复制列表条目。

- 同一个会话以最近使用的为准；正文已丢失的、在任一账号删除过的会不带过来。
- 只新增和更新，从不删除会话。
- 切换时被打断的会话不会自动续跑。
- 在新账号里继续旧会话，内容会发到新账号下。不想共享某个账号的会话：`share 个人号 off`。

```bash
./claude-switch sync --dry-run             # 只看会同步什么
./claude-switch sync                       # 同步到当前账号（会重启 Claude）
./claude-switch sync --from 1a2b3c4d       # 从没添加过的旧账号同步，参数是账号目录名的前几位
```

账号目录在 `~/Library/Application Support/Claude/claude-code-sessions/`。

## 第三方网关

如果在 Claude 里配置过第三方网关（Gateway、Bedrock 等），它会作为“第三方网关”出现在列表里，可以和订阅账号互相切换：

```bash
./claude-switch use 网关
```

- 切换只改 Claude 的 `deploymentMode` 开关，网关地址和密钥仍在 Claude 里管理，这里不读取密钥。
- 网关和订阅账号的会话默认互不同步，需要时运行 `share 网关 on`。
- 网关在本机时会检查它是否在运行，没运行会提示。
- 添加账号时，如果登录页让你选择，请选 Claude 账号登录，不要选网关。

## 数据与安全

- 登录数据保存在 `~/.claude-switch`，保持 Claude 加密后的原样，权限仅本人可读。**这个目录等同于账号凭证，不要分享或上传。**
- 每次切换前自动备份，保留最近 10 份；登录切换失败会还原，中途被强行终止则在下次运行时还原。
- 只请求 Claude 正常退出，不强制结束；60 秒没退出就取消。
- 遇到不认识的登录数据格式会停下，不强行修改。
- 不再使用时删除 `~/.claude-switch` 即可。

## 限制

- 只支持 macOS，目前只在 Apple 芯片、macOS 15 上试过。
- 依赖 Claude 桌面端未公开的文件结构，桌面端升级后可能失效。
- 登录过期后需要重新登录。

## 测试

```bash
python3 -m unittest discover tests
```

测试只在临时目录里用假数据，不碰真实的 Claude。设置环境变量 `CLAUDE_SWITCH_DEMO=<目录>` 后，脚本只读写该目录，并且不会退出或打开 Claude，可以用来试界面。

欢迎提 PR。每个 PR 都会在 GitHub 上自动运行测试并编译应用。

## 参考

桌面端文件结构的部分结论参考了 [SnlperStripes/claude-account-switcher](https://github.com/SnlperStripes/claude-account-switcher)，代码为独立编写。

## 开源协议

[MIT](LICENSE)。可以自由使用、修改和分发，保留版权声明即可；软件按原样提供，不作任何担保。

Claude 是 Anthropic 的商标，本项目只是用它说明适用的软件。
