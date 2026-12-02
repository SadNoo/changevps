# Lightsail API 自动换 IP（lsip）

和仓库根目录的 `install.sh` 是**两套独立的方案**，互不影响：

| | 根目录 `install.sh` | 本目录 `lsip.sh` |
|---|---|---|
| 换 IP 方式 | 请求你填写的 Change IP URL | 调用 lala.gg Lightsail 换 IP API（令牌 + 任务号） |
| 检测方式 | systemd 定时器，按分钟间隔检测 | 常驻服务，每 2 秒 ping 一次，连续超时即换 |
| 名称 | `changevps` | `lsip` / `lsip-monitor` |

> 同一台服务器上请只启用其中一套，否则断网时两边都会去换 IP。

## 一键安装

```bash
curl -fsSL https://raw.githubusercontent.com/SadNoo/changevps/main/lightsail-api/lsip.sh -o lsip.sh && sudo bash lsip.sh
```

安装时会提示输入令牌（`lsip_` 开头，在面板页面生成），装好后自动开机自启并开始检测。

## 管理菜单

```bash
sudo lsip
```

```
1) 安装 / 重新安装
2) 更换令牌
3) 修改检测参数（检测目标、连续超时次数、超时秒数、间隔、冷却时间）
4) 查看状态（含最近换 IP 记录）
5) 查看日志
6) 立即手动换 IP
7) 更新脚本
8) 卸载
```

也可以直接用子命令：`sudo lsip token`、`sudo lsip status`、`sudo lsip change` 等。

## 工作逻辑

- 每 2 秒 `ping baidu.com` 一次，2 秒无响应算超时；默认**连续 3 次**超时触发换 IP（菜单 3 可改成 1 = 一超时就换）。
- 提交请求时带 `Idempotency-Key`；请求超时会**保留原幂等键**重试，不会重复提交。
- 返回 `429` 时按 `Retry-After` 等待，等完如果网络已恢复就取消本次换 IP。
- 轮询任务结果，状态为 `completed` 时记录 `new_ipv4`；换 IP 期间短暂断网会自动继续等待。
- 换完后冷却 180 秒再恢复检测。

## 文件位置

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/lsip` | 脚本本体 |
| `/etc/lsip-monitor/config` | 令牌与参数（仅 root 可读） |
| `/var/lib/lsip-monitor/history` | 换 IP 记录 |
| `/var/log/lsip-monitor.log` | 日志，实时查看：`sudo tail -f /var/log/lsip-monitor.log` |
