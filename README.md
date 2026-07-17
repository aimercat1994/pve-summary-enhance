# PVE Summary Enhancement

PVE 概要页面增强脚本，在节点概要中添加：

- **CPU 频率** — 各核心频率、平均值、调速器、功耗
- **CPU 温度** — 封装/核心温度，颜色分级（绿/黄/红）
- **GPU 信息** — 型号、频率、SR-IOV VF 状态、直通 VM 信息
- **NVME 硬盘** — 温度、健康度、容量、读写量、异常断电、SMART 状态
- **SATA 硬盘** — 温度、容量、通电时间、异常断电、SMART 状态

## 安装

```bash
# 在 PVE 宿主机上执行
wget https://raw.githubusercontent.com/aimercat1994/pve-summary-enhance/main/pve-summary-enhance.sh
bash pve-summary-enhance.sh install
```

## 卸载/还原

```bash
bash pve-summary-enhance.sh remove
```

## 适用环境

- Proxmox VE 8.x / 9.x
- 需要 root 权限

## 功能特性

### GPU 监控
- Intel 核显：型号、当前/最大频率、负载百分比
- NVIDIA 独显：型号、直通 VM 信息
- SR-IOV：VF 总数、直通/宿主机数量、各 VM 使用的 VF PCI ID

### 硬盘监控
- 自动检测 NVME 和 SATA 硬盘
- 显示硬盘容量（TB/GB）
- SMART 健康状态、温度颜色分级
- 异常断电次数统计

### 其他
- 自动备份原文件（带时间戳）
- 防重复执行
- PVE 更新后重新运行即可恢复
