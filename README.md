# Linux 服务器月度流量限制（vnstat + iptables）

> **部署记录**
> - 目标服务器：`<已脱敏>`（Ubuntu 22.04.5 LTS，root）
> - 公网网卡：`ens3`（公网 IP `<已脱敏>`，NAT 环境）
> - 阈值：`190 GB/月`（按主流量计，免费额度 200GB，留 10GB 余量）
> - 脚本：`/usr/local/bin/traffic_limit.sh`
> - cron：每 5 分钟检查（不使用 vnstat reset，改用跨月自愈）
> - 断流/恢复已实测：断流时入向 ping 100% 丢包、出向 curl 失败，SSH 全程可用；恢复后均 0% 丢包
> - **跨月自愈**：脚本用 `/var/run/traffic_limit_month` 记录上次运行月份，跨月自动清理断流规则，不依赖每月 1 号 00:01 是否在线。
> - **SSH 后门**：断流链先 `RETURN` 放行 SSH 22 端口再 DROP，避免断流后锁死无法远程管理。
> - **口径修正（2026-11-27）**：以官方账单核对后确认，共享带宽属于**按主流量计费**（每计费周期取 rx/tx 较大者），而非按出向单向计费。原脚本只判 tx，导致当月已用 162.82GB（81%）仍不触发。已改为按 `max(rx, tx)` 判定。
> - **字段修正**：原脚本误取 `--oneline` 的 field 14（**预估**月末 tx），已改为 field 9/10 的**实际**当月 rx/tx。
> - **单位修正**：vnstat 输出为二进制 GiB，阿里云计费为十进制 GB，已加入 `×1.073741824` 换算，避免阈值实际被放大 7.4%。

## 一、背景与计费口径（重要）

阿里云 CDT 公网流量免费额度：中国内地 20GB + 非中国内地 200GB，合计 220GB/月。

**但计费方向取决于实例类型**，两者完全不同：

| 计费方式 | 判定口径 | 适用产品 |
|---|---|---|
| 按出向流量计费 | 只计**出方向(tx)** | 云服务器 ECS、弹性公网 IP、CLB、IPv6 网关、函数计算 FC |
| **按主流量计费** | 每计费周期取 **max(rx, tx)** | **共享带宽**、Anycast EIP、全球加速 GA |
| 按出向流量计费（跨地域） | 只计出方向 | CEN、VPC 对等连接、高速通道 |

**务必先确认自己的实例类型**，否则会像本项目一样：脚本监控 tx，而实际计费按 rx，导致限流形同虚设。

脚本通过 `BILL_MODE` 适配两种口径：

```bash
BILL_MODE="max"   # 共享带宽 / GA / Anycast（主流量）
BILL_MODE="tx"    # ECS / EIP（仅出向）
```

**单位换算**：vnstat 输出 GiB（1024 进制），阿里云计费 GB（10^9 字节）。
`1 GiB = 1.073741824 GB`，脚本已内置换算；且 vnstat 统计含以太网帧开销，实测比官方账单高约 1.5%，方向偏保守。

> 补充：CDT 2.0 升级仅做商品/计费项合并，目录价、免费额度、阶梯规则均不变，对本方案无影响。

## 二、安装依赖

```bash
# CentOS / RHEL / Rocky
yum install -y vnstat iptables-services

# Ubuntu / Debian
apt-get update && apt-get install -y vnstat iptables
```

## 三、初始化 vnstat（务必先确认网卡名）

```bash
# 1. 查看网卡名
ip -o link show | awk -F': ' '{print $2}'

# 2. 假设网卡为 ens3，添加监控并启用
systemctl enable --now vnstat
vnstat -i ens3 --add
systemctl restart vnstat
```

> 若网卡名不是 ens3，务必修改 `traffic_limit.sh` 顶部的 `IFACE` 变量。

## 四、部署脚本

```bash
# 1. 上传并赋予执行权限
cp traffic_limit.sh /usr/local/bin/traffic_limit.sh
chmod +x /usr/local/bin/traffic_limit.sh

# 2. 先手动跑一次验证（观察 /var/log/traffic_limit.log）
/usr/local/bin/traffic_limit.sh
cat /var/log/traffic_limit.log
```

## 五、配置定时任务

```bash
crontab -e
```

添加以下内容：

```
# 每 5 分钟检查一次出向流量
*/5 * * * * /usr/local/bin/traffic_limit.sh >/dev/null 2>&1
```

> 注意：**无需**添加每月 1 号的重置任务。vnstat 会按自然月自动切分流量，
> 脚本内置「跨月自愈」逻辑（比对 `/var/run/traffic_limit_month`），跨月后自动归零并解除断流。

## 六、验证命令

```bash
# 查看当月 rx / tx / total
vnstat -m -i ens3

# 单行输出（脚本解析用；field 9=月rx 10=月tx 11=月total，13~15 为预估）
vnstat -m -i ens3 --oneline

# 查看 iptables 规则（断流后出现 TRAFFIC_OUT_LIMIT 与 TRAFFIC_IN_LIMIT 链）
iptables -L OUTPUT -n --line-numbers
iptables -L INPUT  -n --line-numbers

# 查看脚本日志
tail -f /var/log/traffic_limit.log

# 断流测试：临时把 MONTHLY_LIMIT_GB 改小，运行脚本；恢复时改回并再运行一次
```

## 七、注意事项 / 易踩坑点

1. **先确认计费口径**：共享带宽/GA/Anycast 是**主流量（max(rx,tx)）**，ECS/EIP 是**出向单向**。口径搞错，限流等于没做——本项目就踩过这个坑。
2. **口径误差**：vnstat 统计含以太网帧开销，比官方账单高约 1.5%（偏保守）。仍建议留 10~15GB 余量，避免"本地没到、云端已超额"。
3. **断流会中断业务**：`BLOCK_INBOUND=1` 时入向也被丢弃，服务完全不可用（仅保留 SSH）。只想"减速"不想"停机"的话，应改用限速（`tc`）而非断流。
4. **断流前必须留管理通道**：脚本已放行 `SSH_PORT`，但如果你改了 SSH 端口，**务必同步修改 `SSH_PORT`**，否则断流后无法远程登录。
5. **重启会清空 iptables 规则**（断流自动解除），但 vnstat 流量统计持久化在磁盘，不受影响；脚本 5 分钟内会重新判定。
6. **生产变更**：上线前先在测试机验证；如需规则持久化，用 `netfilter-persistent`（Ubuntu）或 `iptables-services`（CentOS）。
7. **仅限 Linux**：Windows Server 需改用 `Get-NetAdapterStatistics` + 任务计划实现。
