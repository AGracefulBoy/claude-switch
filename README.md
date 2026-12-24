# claude-switch

在自己的多个 Claude 账号之间切换 **macOS 桌面端**登录，不用重新输验证码，Code 会话列表也跟着走。

可以用菜单栏应用，也可以用命令行。不联网，不读钥匙串，不解密任何登录数据。

> 非官方工具，与 Anthropic 无关。只用于你自己的账号，并请遵守 Anthropic 的服务条款。

## 菜单栏应用

需要 macOS 13 以上和 Xcode 命令行工具（`xcode-select --install`）。编译、安装到 `~/Applications` 并启动：

```bash
app/build.sh install
```

菜单栏图标显示当前账号的首字和颜色，点它打开面板；图标被刘海或 Hidden Bar 之类的工具挡住时，双击应用也会打开同样的窗口。

点账号会原地展开确认，说明会同步多少会话，确认后逐步显示进度。点“…”改名、设置是否共享会话或删除保存的登录。每个账号有固定的颜色。

第一次使用：给当前账号起名 → “添加账号” → 在 Claude 里登录另一个账号 → 回到面板给它起名。之后点一下就能切换。登录到一半不想加了，在面板里点“不加了”切回原来的账号。

第一次切换时，macOS 会询问是否允许 Claude Switch 控制 Claude，需要允许。应用只在本机签名，重新编译后可能会再问一次。

应用只是界面，所有操作都由打包进去的 `claude-switch` 脚本完成，两种方式可以混用。

## 命令行

只用 Python 标准库，系统自带的 3.9 即可。双击 `切换 Claude 账号.command` 打开菜单，或在系统自带的“终端”里运行（不能在 Claude 里运行，因为切换要先退出 Claude）：

```bash
./claude-switch                # 菜单
./claude-switch name 工作号     # 给当前账号起名
./claude-switch add            # 保存当前账号，打开登录页添加另一个
./claude-switch use 工作号      # 切换
./claude-switch list           # 列出账号
```

第一次使用：

1. `name 工作号`，给当前账号起名。
2. `add`，Claude 会重启到登录页，登录另一个账号。
3. `name 个人号`，给新账号起名。
4. 之后用 `use` 或菜单切换。

第一次运行时，macOS 会询问是否允许终端控制 Claude，需要允许。

**不要在 Claude 里点“退出登录”**，那会让保存的登录失效。添加账号请用 `add`。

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

依赖 Claude 桌面端未公开的文件结构，桌面端升级后可能失效。登录过期后需要重新登录。

## 测试

```bash
python3 -m unittest discover tests
```

测试只在临时目录里用假数据，不碰真实的 Claude。设置环境变量 `CLAUDE_SWITCH_DEMO=<目录>` 后，脚本只读写该目录，并且不会退出或打开 Claude，可以用来试界面。

## 参考

桌面端文件结构的部分结论参考了 [SnlperStripes/claude-account-switcher](https://github.com/SnlperStripes/claude-account-switcher)，代码为独立编写。
