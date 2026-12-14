# oci-free-tier-snatcher

Oracle Cloud Always Free 免费机抢机脚本：容量一放出来就自动创建实例，抢不到就按间隔重试，直到抢到为止。

热门区域（圣何塞、东京、新加坡等）的 A1 免费容量长期紧张，控制台手动点基本抢不到；这个脚本用 OCI CLI 循环尝试创建，把「拼手速」变成「拼耐心」。

## 它做了什么

- **三套并行**：A1 1核6G、A1 2核12G（同名，谁先抢到另一套自动停）、E2.1.Micro 第二台，同时抢，互不干扰。
- **防重复**：每轮先查同名实例，已存在就退出，绝不重复创建。
- **错误分类重试**：
  - `Out of Host Capacity`（无容量）→ 120 秒后重试，这是常态，可能持续数天到数周；
  - `429 TooManyRequests`（API 限流）→ 退避 300 秒；
  - `LimitExceeded` → **等待 300 秒后重试，不退出**（见下方「常见坑」，这是本项目最关键的修复）；
  - 参数/权限类致命错误 → 立即停止，避免无意义重试触发限流。
- **启动错峰**：三套分别延迟 0 / 40 / 80 秒启动，避免同秒打 API 触发租户级限流。
- **自动发现**：可用域、子网、Ubuntu 镜像都可自动查询，不用手抄一堆 OCID；也可以全部用环境变量写死。

## 准备工作

1. **一个 Oracle Cloud 账号**，且已开通 Always Free。注意：免费资源只能建在你的 **home region（注册时选定的区域）**，脚本里的 `REGION` 必须改成你的 home region，示例值 `us-sanjose-1` 只是示例。
2. **安装 OCI CLI**：

   ```bash
   bash -c "$(curl -L https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh)"
   ```

3. **配置 API 密钥**：在 OCI 控制台 → 右上角头像 → My profile → API keys → Add API key，下载私钥并记录指纹；然后运行 `oci setup config` 按提示填入 tenancy OCID、user OCID、区域、私钥路径。配置会写到 `~/.oci/config`，私钥权限设为 `600`。

   > 建议为抢机单独建一把 API 密钥，抢到并稳定后删掉它（见「抢到之后」）。

4. **一个带公网子网的 VCN**：控制台 → Networking → Virtual cloud networks → Start VCN Wizard，选「Create VCN with Internet Connectivity」一键建好。脚本会自动挑第一个公网子网。
5. **SSH 公钥**：默认读 `~/.ssh/id_ed25519.pub`，没有就 `ssh-keygen -t ed25519` 生成，或用 `SSH_PUBKEY_FILE` 指定路径。

验证配置：

```bash
oci iam availability-domain list --compartment-id <你的tenancy-ocid>
```

能列出可用域就说明 CLI 和密钥没问题。

## 用法

单套运行（前台，看日志）：

```bash
REGION=us-sanjose-1 bash scripts/snatch-a1-2c12g.sh
```

三套并行（后台，推荐）：

```bash
REGION=us-sanjose-1 START_DELAY_SEC=0  nohup bash scripts/snatch-a1-1c6g.sh  > snatch-a1-1c6g.out  2>&1 &
REGION=us-sanjose-1 START_DELAY_SEC=40 nohup bash scripts/snatch-a1-2c12g.sh > snatch-a1-2c12g.out 2>&1 &
REGION=us-sanjose-1 START_DELAY_SEC=80 nohup bash scripts/snatch-e2-micro.sh > snatch-e2.out       2>&1 &
```

为什么两套 A1 并行？Always Free 的 A1 配额是 2 OCPU / 12 GB 总量。1核6G 更容易等到容量碎片，2核12G 一步到位；两套同名竞速，谁先落地谁赢，另一套查到同名实例自动退出。若 1核6G 先抢到，之后可以在控制台试着扩到 2核12G（需要容量、会重启，扩失败不影响已抢到的机器）。

### 配置项

全部通过环境变量覆盖，核心脚本 `scripts/snatch.sh` 顶部有完整注释。常用项：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `REGION` | `us-sanjose-1` | **必须改成你的 home region** |
| `INSTANCE_NAME` | 预设决定 | 实例名，也是防重复的判断依据 |
| `SHAPE` | 预设决定 | `VM.Standard.A1.Flex` 或 `VM.Standard.E2.1.Micro` |
| `OCPUS` / `MEMORY_GB` | 预设决定 | 仅 A1.Flex |
| `BOOT_VOLUME_GB` | A1 60 / E2 50 | 启动盘大小，OCI 最小 50 |
| `BOOT_VOLUME_VPUS` | `10` | 启动盘性能档，见「常见坑」 |
| `SSH_PUBKEY_FILE` | `~/.ssh/id_ed25519.pub` | SSH 公钥路径 |
| `AVAILABILITY_DOMAIN` | 自动 | 留空自动选第一个可用域 |
| `COMPARTMENT_ID` | tenancy 根 | 留空从 `~/.oci/config` 读 tenancy |
| `SUBNET_ID` | 自动 | 留空自动选第一个公网子网 |
| `IMAGE_ID` | 自动 | 留空自动选最新 Ubuntu 24.04 镜像 |
| `START_DELAY_SEC` | `0` | 启动延迟，并行时错峰用 |
| `INTERVAL_SEC` | `120` | 无容量重试间隔 |
| `RATE_LIMIT_WAIT_SEC` | `300` | 429 退避 |
| `LOG_FILE` | `./snatch-<实例名>.log` | 日志路径 |

手动查镜像 OCID（自动发现不合意时）：

```bash
oci compute image list --compartment-id <tenancy-ocid> \
  --operating-system "Canonical Ubuntu" --operating-system-version 24.04 \
  --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC
```

注意 A1 是 ARM 架构、E2 是 x86，镜像不能混用；自动发现已按 shape 过滤。

## 看门狗自恢复

抢机可能持续很多天，期间机器重启、会话被清理都会让脚本悄悄死掉。用 cron 每 5 分钟检查一次，死了就按错峰延迟拉起：

```cron
*/5 * * * * /path/to/oci-free-tier-snatcher/examples/watchdog.sh
```

`examples/watchdog.sh` 里三套的启动延迟是 0 / 40 / 80 秒，和手动并行一致。全部抢到后记得删掉这条 cron，否则看门狗会把已退出的脚本反复拉起（它们查到同名实例会立刻再退出，无害但刷日志）。

## 常见坑

- **`LimitExceeded` 多半是误报，不要退出。** 两套 A1 同秒发起创建时，在途请求会叠加计算配额（1 + 2 OCPU > 2 OCPU 上限），OCI 直接报 `LimitExceeded`，但其实一台都没建出来。很多抢机脚本把这个错误当「配额用满」直接退出，于是并行抢机越抢越少，最后只剩一套在跑。本脚本的处理是等 300 秒重试；真抢到了的话，下一轮的同名检查会让多余的副本自己停。
- **429 是租户级限流。** 三套同秒打 API 很容易触发，所以要错峰启动；触发后老老实实等 300 秒，加快重试只会延长限流。
- **启动盘最小 50 GB。** 填 30 GB 会被 OCI 以 `InvalidParameter` 拒绝。Always Free 块存储池共 200 GB，A1 60 + E2 50 + E2 50 = 160 GB，在池内。
- **120 VPU 计费提醒。** 启动盘性能档（VPUs/GB）默认 10（Balanced）。调到 120（Ultra High Performance）磁盘更快；社区实测在 200 GB 免费池内不收费，官方价目表上的按量价是超出免费额度后的价格，但这不是官方承诺。保险做法：保持默认 10；若你调高了，抢到后 3–7 天查一次账单，出现费用立刻改回 10。
- **home region 之外建不了免费机。** `REGION` 写错区域会一直报配额/权限类错误，先确认它和注册区域一致。
- **抢到不等于高枕无忧。** Always Free 实例有闲置回收政策：长期低 CPU、低网络的实例可能被回收。保持正常使用负载，重要数据另行备份，不要只存这一台。

## 抢到之后

1. 确认实例 RUNNING、公网 IP、规格；1核6G 的可试扩 2核12G。
2. SSH 登录验证，更新系统，确认磁盘与内存。
3. 在 VCN 安全列表放行你要用的端口，设置服务开机自启并重启验证。
4. 3–7 天后查一次账单，确认启动盘 VPU 等没有产生费用。
5. 实例稳定后，**删除抢机专用的 API 密钥**，减少凭证暴露面。
6. 删掉看门狗 cron。

## 说明

- 本项目只是把控制台的创建动作自动化重试，不绕过任何配额或限制；请遵守 Oracle Cloud 服务条款。
- 抢机时长没有保证，热门区域等一到数周都正常。

## License

MIT，见 [LICENSE](LICENSE)。
