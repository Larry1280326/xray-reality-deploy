# VLESS + REALITY + Cloudflare DDNS 一鍵部署指南

本套件可在 **Ubuntu / Debian 伺服器** 或 **樹莓派（Raspberry Pi OS 64-bit / Ubuntu for Pi）** 上快速部署一套獨立的 `Xray (VLESS + XTLS-Vision + REALITY)` 服務，並內建：

- **TCP BBR + MTU Probing + 16MB Socket 緩衝區調優**（`99-xray-bbr.conf`）
- **多使用者管理與匯出工具**（`xray-users`：可輸出 `vless://` 連結、QR Code 二維碼、完整 Clash/Mihomo YAML）
- **Cloudflare DDNS 自動更新**（每 5 分鐘同步一次 DNS-only A 紀錄，支援選擇性關閉）

---

## 架構與連線流程

```mermaid
flowchart LR
    subgraph Client["客戶端裝置"]
        C["v2rayN / Clash (Mihomo) / Shadowrocket"]
    end

    subgraph DNS["Cloudflare DNS (灰雲 DNS-Only)"]
        CF["A 紀錄: DDNS_DOMAIN -> 公網 IP"]
    end

    subgraph Network["辦公室 / 目標網路"]
        R["路由器 Port Forwarding (TCP REALITY_PORT)"]
        subgraph Host["Ubuntu / Debian / Raspberry Pi"]
            X["Xray-core (VLESS + XTLS-Vision + REALITY + BBR)"]
            CLI["xray-users CLI (管理 UUID / 匯出設定)"]
            DDNS["cf-ddns.timer (每 5 分鐘執行 cf-ddns-update.sh)"]
        end
    end

    subgraph Targets["外部網路"]
        SNI["偽裝目標 SNI (如 aws.amazon.com:443)"]
        INET["目標網站 / 網際網路 (direct)"]
        BLK["封鎖 (geoip:private / bittorrent)"]
    end

    C -- "1. 查詢網域 IP" --> CF
    C -- "2. VLESS + REALITY 連線" --> R
    R -- "3. 埠轉發至內網主機" --> X
    X -- "合法使用者流量" --> INET
    X -- "內網 IP / BT 流量" --> BLK
    X -- "未授權 / 主動探測流量 (偽裝轉發)" --> SNI
    CLI -. "讀寫 config.json 與 reality.meta" .-> X
    DDNS -. "定期檢查公網 IP 並透過 API 更新" .-> CF
```

---

## 檔案清單

| 檔案 | 說明 |
| :--- | :--- |
| `config.env` | 部署設定檔（網域、埠號、SNI、初始使用者、節點前綴、是否啟用 DDNS） |
| `install.sh` | 一鍵安裝與初始化腳本（自動產生獨立金鑰與 UUID） |
| `xray-users` | 使用者管理 CLI，安裝後位於 `/usr/local/bin/xray-users` |
| `99-xray-bbr.conf` | Linux 核心 BBR 與網路緩衝調優設定 |
| `cf-ddns-update.sh` | Cloudflare DNS-only DDNS 更新腳本 |
| `cf-ddns.service` | DDNS 的 systemd 服務定義 |
| `cf-ddns.timer` | DDNS 的每 5 分鐘定時觸發器 |

---

## 前置條件

1. **作業系統**：Debian / Ubuntu / Raspberry Pi OS（建議 **64-bit**，且具備 `root` / `sudo` 權限）。
2. **網路與埠轉發**：
   - 目標環境（如辦公室）需要有**公網 IPv4**。
   - 若機器位於路由器後方，請在路由器設定 **Port Forwarding（埠轉發）**，將外部 TCP `443`（或你在 `config.env` 設定的 `REALITY_PORT`）轉發至這台機器的區域網 IP（建議同時為此機器設定 DHCP 固定內網 IP）。
3. **網域（若啟用 DDNS）**：準備一個託管在 Cloudflare 的獨立子網域（例如 `office.yourdomain.com`，**不要與家裡節點重複**），以及該 Zone 的 **API Token**（權限：`Zone:DNS:Edit`）與 **Zone ID**。

---

## 快速安裝步驟

### 步驟 1：取得部署腳本
在目標機器（辦公室主機或樹莓派）直接複製本倉庫：

```bash
git clone https://github.com/Larry1280326/xray-reality-deploy.git
cd xray-reality-deploy
```

*(若使用 ZIP 壓縮檔，則先執行 `sudo apt-get update && sudo apt-get install -y unzip && unzip vless-reality-deploy.zip && cd vless-reality-deploy`。)*

### 步驟 2：修改 `config.env`
編輯設定檔，填入辦公室（或目標節點）的專屬參數：

```bash
nano config.env
```

需要修改的欄位範例：
```bash
DDNS_DOMAIN="office.yourdomain.com"   # 辦公室專用子網域，或直接填固定公網 IP
REALITY_SNI="aws.amazon.com"          # 偽裝目標 SNI（預設即可）
REALITY_MIN_CLIENT_VER="1.0.0"        # 最低客戶端版本（保持非零值以相容 Mihomo/Clash）
REALITY_PORT="443"                    # 監聽埠號（若 443 被佔用可改 8443 等）
INITIAL_USER="larry"                  # 初始使用者名稱
NODE_PREFIX="OFFICE-REALITY"          # 節點名稱前綴（方便與家裡節點區分）
ENABLE_CF_DDNS="true"                 # 若使用固定 IP 不需 DDNS，改為 false
```

### 步驟 3：執行一鍵安裝
```bash
chmod +x install.sh xray-users cf-ddns-update.sh
sudo bash install.sh
```

腳本會自動完成：
1. 安裝必要套件（`curl`、`jq`、`openssl`、`unzip`、`qrencode`）。
2. 套用 BBR 與網路緩衝優化。
3. 安裝官方最新版 Xray-core（自動識別 x86_64 / ARM64 / ARMv7）。
4. 產生全新的 `x25519` 金鑰組、`shortId` 與初始使用者的 `UUID`，並寫入 `/usr/local/etc/xray/config.json` 與 `/usr/local/etc/xray/reality.meta`。
5. 啟動並設為開機自啟 `xray` 服務。
6. 安裝 `xray-users` CLI（以及 Cloudflare DDNS 服務，若 `ENABLE_CF_DDNS="true"`）。
7. 安裝完成後直接印出初始使用者的 **`vless://` 連結、QR Code 與 Clash YAML 片段**。

### 步驟 4：設定並啟動 Cloudflare DDNS（若 `ENABLE_CF_DDNS="true"`）
編輯 DDNS 憑證檔（權限為 `600`，僅 root 可讀）：

```bash
sudo nano /etc/cf-ddns/env
```

填入你的 Cloudflare API Token 與 Zone ID：
```bash
CF_API_TOKEN="你的_Cloudflare_API_Token"
CF_ZONE_ID="你的_Zone_ID"
CF_RECORD_NAME="office.yourdomain.com"
```

立即測試同步一次並啟動每 5 分鐘定時更新：
```bash
sudo systemctl start cf-ddns.service cf-ddns.timer
journalctl -u cf-ddns.service -n 20 --no-pager
```

確認 DNS 已解析到正確公網 IP（且在 Cloudflare 後台為 **DNS Only / 灰雲**，不可開啟橘雲代理）：
```bash
dig +short office.yourdomain.com A
```

---

## 日常管理與匯出客戶端設定（`xray-users`）

部署完成後，隨時可用以下指令管理使用者與匯出連線資訊：

```bash
# 查看所有使用者
sudo xray-users list

# 匯出指定使用者的 vless:// 連結、QR Code 二維碼與 Clash 節點片段
sudo xray-users export larry

# 匯出完整的 Clash (Mihomo / Clash Verge Rev) YAML 設定檔
sudo xray-users clash-profile larry > ~/office-reality-larry.yaml

# 一次匯出所有使用者
sudo xray-users export-all

# 新增使用者（自動生成新 UUID 並重啟 Xray）
sudo xray-users add alice

# 移除使用者
sudo xray-users remove alice
```

---

## 客戶端連線方式

### 1. v2rayN（Windows / macOS / Linux）
1. 在伺服器執行 `sudo xray-users export larry`。
2. 複製 `[1]` 的整行 `vless://...` 連結。
3. 打開 **v2rayN**，在主畫面直接按 **`Ctrl + V`** 匯入。
4. 選中節點按 `Enter` 設為活動伺服器、按 `Ctrl + R` 測試真連接延遲，並在底部開啟「自動配置系統代理」或「啟用 Tun」。

### 2. Clash（Clash Verge Rev / Clash Nyanpasu / Clash Mi / Clash Plus / CMFA）
> **注意**：原版 Clash 不支援 VLESS + REALITY，必須使用 **Mihomo（Clash.Meta）核心** 的客戶端。
> 本套件已在伺服器端預設設定 `minClientVer: "1.0.0"`，並在 `xray-users` 匯出的 YAML 中自動啟用 `support-x25519mlkem768: true`，完整相容 **Xray v26.7.11+ / v26.9.8+** 的版本檢查與後量子 REALITY 握手。

1. 在伺服器產生完整設定檔：
   ```bash
   sudo xray-users clash-profile larry > ~/office-reality-larry.yaml
   ```
2. 將 `office-reality-larry.yaml` 傳到客戶端，在 Clash 裡建立/匯入 Local Profile。
3. 啟用該配置檔並開啟 System Proxy 或 TUN 模式即可。

### 3. 手機端（Shadowrocket / CMFA / v2rayNG）
- 執行 `sudo xray-users export larry`，直接用 App 掃描終端機顯示的 QR Code 即可匯入。

---

## 樹莓派（Raspberry Pi）特別注意事項

1. **接有線網路（Ethernet）**：建議插網線直連路由器，避免 Wi-Fi 造成延遲抖動或丟包。
2. **確認系統時間同步（NTP）**：Pi 4 及更舊型號沒有內建電池 RTC，而 REALITY 握手要求伺服器與客戶端時間誤差在約 1～2 分鐘內。部署後請確認：
   ```bash
   timedatectl status
   ```
   確認顯示 `System clock synchronized: yes`。
3. **若有安裝 Tailscale**：若發現機器本機 DNS 解析異常，可建立 `/etc/systemd/resolved.conf.d/fallback-dns.conf` 並重啟 `systemd-resolved`：
   ```bash
   sudo mkdir -p /etc/systemd/resolved.conf.d
   printf '[Resolve]\nFallbackDNS=1.1.1.1 8.8.8.8\n' | sudo tee /etc/systemd/resolved.conf.d/fallback-dns.conf
   sudo systemctl restart systemd-resolved
   ```
4. **保護 SD 卡（減少日誌寫入磨損）**：`cf-ddns.timer` 每 5 分鐘會寫入一次 `systemd-journald` 日誌。建議將日誌改存於記憶體（RAM）並限制大小，避免長期頻繁寫入損耗 SD 卡（重開機後舊日誌會清空）：
   ```bash
   sudo mkdir -p /etc/systemd/journald.conf.d
   printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=50M\n' | sudo tee /etc/systemd/journald.conf.d/50-volatile.conf
   sudo systemctl restart systemd-journald
   ```
   > 若希望重開機後仍保留日誌，可改用 `Storage=persistent` 搭配 `SystemMaxUse=100M`。

---

## 常見故障排查

| 現象 | 排查指令 / 原因 |
| :--- | :--- |
| 無法連上（超時） | 確認路由器已設定 TCP `REALITY_PORT` 埠轉發、本機防火牆已放行、且辦公室線路有公網 IPv4（非 CGNAT）。 |
| Cloudflare 連不上 | 確認 Cloudflare DNS 紀錄為 **DNS Only（灰雲）**，REALITY 不可經過 Cloudflare Proxy（橘雲）。 |
| 握手失敗 / 斷線 | 檢查兩端系統時間是否同步（`timedatectl status`），並查看 Xray 日誌：`sudo journalctl -u xray -n 30 --no-pager`。 |
| Clash / Mihomo 報 `REALITY authentication failed` 或連上後全部 `timeout` | Xray `v26.7.11+` 預設要求客戶端版本 `>= 26.3.27`，且 `v26.9.8+` 要求後量子握手 `X25519MLKEM768`。<br>1. 確認伺服器 `/usr/local/etc/xray/config.json` 的 `realitySettings` 有設非零的 `"minClientVer": "1.0.0"`（設為 `""` / `"0"` / `"0.0.0"` 無效）。<br>2. 確認客戶端 YAML 的 `reality-opts` 包含 `support-x25519mlkem768: true` 並使用新版 Mihomo 核心。<br>3. 若使用較舊 App（內建 Mihomo 不支援 `support-x25519mlkem768`），可改用 Xray 核心客戶端（v2rayN / Shadowrocket / V2Box），或將伺服器 Xray 降版至 `v26.6.27`。 |
| 服務是否運行中 | `systemctl status xray cf-ddns.timer` |
| 強制重新同步 DDNS | `sudo rm -f /var/lib/cf-ddns/last_ip && sudo systemctl start cf-ddns.service` |
| 無法存取伺服器內網 IP | 預設路由封鎖 `geoip:private` 以保護內網安全；如需存取內網請手動調整 `/usr/local/etc/xray/config.json`。 |
| 想重新產生所有金鑰 | 備份後刪除 `/usr/local/etc/xray/reality.meta` 與 `/usr/local/etc/xray/config.json`，再重新執行 `sudo bash install.sh`。 |
