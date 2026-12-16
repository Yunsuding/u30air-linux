---
name: 问题反馈 (Bug Report)
about: 反馈 Go 面板、u30ctl、Wi-Fi Calling、刷机、网络、电源或双卡/eSIM 故障 (U30Air Linux)
title: "[Bug] "
labels: bug
---

## 环境信息
- **设备型号**：ZTE U30 Air / 其他：
- **SIM 硬件改装情况**：双卡位已改（自备贴片/卡槽 + eSIM 小白卡）/ 仅改单卡槽 / 国际版外置卡槽 / 未改原厂贴片卡：
- **内核版本 (`uname -r`)**：
- **面板与工具版本**：请附 `u30air-panel version` 或 `u30ctl version` 输出（如 `v1.0.0`）
- **安装方式**　`u30ctl provision` / `u30ctl deploy` / `u30ctl nv` / 旧版安装器
- **仓库提交与电脑系统**　请附运行 `git rev-parse --short HEAD` 的结果和电脑系统版本

## 问题描述
清晰描述你遇到的现象，以及你期望看到的正常结果。

## 复现步骤
1. ...
2. ...
3. ...

## 相关日志与排查输出（⚠️ 请务必抹除密码、订阅链接令牌、IMEI/ICCID 等敏感信息！）
```text
# 先去掉号码、短信正文、设备序列号和网络地址
# u30ctl status
# journalctl -u u30air-webui -n 80 --no-pager
```
