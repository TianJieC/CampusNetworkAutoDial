# CampusNetworkAutoDial

一个面向 Windows 10/11 的校园网 PPPoE 自动拨号工具。它通过 Windows 任务计划程序在用户登录后自动检查网络，在未联网时调用系统自带的 `rasdial` 拨号，并在失败后自动重试。

> 仅适用于已经创建好的 Windows 原生 PPPoE 连接，例如“校园网”或“宽带连接”。网页认证、802.1X 企业 Wi-Fi 和校园网客户端登录不在支持范围内。

## 功能

- 登录 Windows 后自动启动
- 已联网时跳过拨号
- 等待物理网卡就绪
- 使用系统原生 `rasdial` 拨号
- 拨号失败后自动重试
- 使用 Windows DPAPI 加密保存密码
- 自动写入本地运行日志

## 环境要求

- Windows 10 或 Windows 11
- Windows PowerShell 5.1
- 已存在一个可正常使用的原生 PPPoE 连接
- 用户已经登录 Windows

脚本使用“登录时”触发，而不是系统启动阶段运行。原因是当前用户的 DPAPI 凭据需要用户登录后才能解密，同时刚开机时物理网络通常还没有就绪。

## 安装

下载或克隆仓库后，在项目目录中运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\CampusAutoDial.ps1
```

脚本会依次询问：

1. PPPoE 连接名称
2. 校园网账号
3. 校园网密码

连接名称必须与 Windows 设置中的名称完全一致。

查看方式：

```text
设置 → 网络和 Internet → 拨号
```

也可以按 `Win + R` 后输入：

```text
ncpa.cpl
```

如果提示拒绝访问，请在管理员 PowerShell 中重新运行安装命令。

也可以在安装时直接指定连接名：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\CampusAutoDial.ps1 -ConnectionName "校园网"
```

## 安装程序会做什么

安装脚本会完成以下操作：

1. 将自身复制到：

   ```text
   %LOCALAPPDATA%\CampusNetworkAutoDial\CampusAutoDial.ps1
   ```

2. 将账号和 DPAPI 加密后的密码保存到：

   ```text
   %LOCALAPPDATA%\CampusNetworkAutoDial\credential.xml
   ```

3. 创建任务计划程序任务：

   ```text
   CampusNetworkAutoDial
   ```

4. 将触发条件设置为当前用户登录时，并延迟约 10 秒。

5. 以隐藏窗口方式启动 PowerShell，并传入 `-Run` 参数执行自动拨号。

## 运行流程

任务启动后，脚本会大致执行以下流程：

1. 等待 5 秒。
2. Ping 公共地址，检查是否已经联网。
3. 如果已经联网，直接退出。
4. 如果尚未联网，等待物理网卡就绪，最长等待 90 秒。
5. 调用 `rasdial` 拨号。
6. 失败后最多尝试 8 次，每次间隔约 10 秒。
7. 将执行结果写入日志。

已经通过其他网络联网时，脚本不会重复拨号。

## 测试

立即运行任务：

```powershell
Start-ScheduledTask -TaskName 'CampusNetworkAutoDial'
```

查看状态：

```powershell
Get-ScheduledTask -TaskName 'CampusNetworkAutoDial' |
    Select-Object TaskName, State
```

查看最近一次执行结果：

```powershell
Get-ScheduledTaskInfo -TaskName 'CampusNetworkAutoDial' |
    Format-List LastRunTime, LastTaskResult, NextRunTime
```

查看日志：

```powershell
Get-Content "$env:LOCALAPPDATA\CampusNetworkAutoDial\campus-dial.log" -Tail 50
```

如果电脑当前已经联网，日志可能会显示：

```text
Internet is already available; dialing is not needed.
```

这表示任务能够启动，但本次不需要拨号。要测试真实拨号，可以先断开 PPPoE 连接，再启动任务：

```powershell
rasdial "校园网" /disconnect
Start-ScheduledTask -TaskName 'CampusNetworkAutoDial'
Start-Sleep -Seconds 30
Get-Content "$env:LOCALAPPDATA\CampusNetworkAutoDial\campus-dial.log" -Tail 50
```

拨号成功后，日志中应出现：

```text
Dialing '校园网' (attempt 1 of 8).
Dial succeeded.
```

## 查看任务计划程序

按 `Win + R`，输入：

```text
taskschd.msc
```

打开“任务计划程序”，在“任务计划程序库”中找到：

```text
CampusNetworkAutoDial
```

不要禁用或删除该任务，否则自动拨号会失效。

## 卸载

删除任务：

```powershell
Unregister-ScheduledTask -TaskName 'CampusNetworkAutoDial' -Confirm:$false
```

删除脚本、日志和加密凭据：

```powershell
Remove-Item "$env:LOCALAPPDATA\CampusNetworkAutoDial" -Recurse -Force
```

## 常见错误

| 退出码 | 含义 | 处理方法 |
| --- | --- | --- |
| `623` | 找不到 PPPoE 连接 | 检查保存的连接名称是否与 Windows 设置完全一致 |
| `691` | 账号或密码错误 | 重新运行安装脚本并输入正确凭据 |
| `720` | PPPoE 服务端无响应 | 检查网线、Wi-Fi 或校园网服务状态 |
| `756` | 已经存在拨号操作 | 等待现有拨号结束或重启电脑 |

任务计划程序显示 `LastTaskResult: 0` 只表示 PowerShell 已成功启动。真正的拨号结果应以 `campus-dial.log` 为准。

## 安全说明

- 密码使用当前 Windows 用户的 DPAPI 加密，不会以明文写入脚本、任务参数或 XML 文件。
- 加密凭据只能由同一 Windows 用户解密。
- 受 Windows `rasdial` 接口限制，拨号瞬间密码会作为进程参数传给 `rasdial`，可能被本机其他高权限进程短暂观察到。
- 不要在仓库中上传 `credential.xml`、日志文件或包含个人信息的截图。

## 兼容范围

支持：

- Windows 原生的 PPPoE 宽带连接
- 通过 `rasdial` 可以正常拨号的校园网

不支持：

- 浏览器网页认证
- 802.1X 企业 Wi-Fi
- 必须通过第三方校园网客户端完成的认证
