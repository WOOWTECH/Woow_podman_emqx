# EMQX MQTT Broker：rootless Podman（Quadlet + systemd）部署

[English](README.md)

本倉庫以 rootless Podman [Quadlet](https://docs.podman.io/en/v4.9.3/markdown/podman-systemd.unit.5.html)
單元在 `systemd --user` 下執行 **EMQX 5.8.9** MQTT broker。透過 linger 開機自動啟動、當機自動重啟，
每台主機的設定集中在一個 env 檔。

其他平台：
[Woow_k3s_emqx](https://github.com/WOOWTECH/Woow_k3s_emqx)（Kubernetes / Helm）·
[Woow_ha_emqx](https://github.com/WOOWTECH/Woow_ha_emqx)（Home Assistant add-on）

> **Docker 或 podman-compose 使用者：** 6.0.0 版已移除 compose 檔。最後一版 compose 保留在 tag
> [`compose-final`](https://github.com/WOOWTECH/Woow_podman_emqx/tree/compose-final)
> （`git clone -b compose-final https://github.com/WOOWTECH/Woow_podman_emqx.git`）。該 tag 不再維護，
> 且保留舊預設值：接受匿名 MQTT、Dashboard 登入為 `admin` / `public`。使用前請務必兩者都改掉。

## 安裝內容

| 項目 | 名稱 | 說明 |
|---|---|---|
| Broker 容器 | `woow-emqx`（單元 `emqx.service`） | `docker.io/emqx/emqx:5.8.9`，以 digest 釘版 |
| Dashboard 入口 | `woow-emqx-entrance`（單元 `emqx-entrance.service`） | 釘版 nginx；Dashboard 與 `/mqtt` WebSocket 共用 18083 埠 |
| 網路 | `woow_emqx_network`（單元 `emqx-network.service`） | 私有 bridge |
| Volume | `woow_emqx_data`、`woow_emqx_log` | 與 compose 相同名稱，既有資料可直接沿用 |
| 選用通道 | `woow-emqx-ngrok`（單元 `emqx-ngrok.service`） | 僅在 `--with-ngrok` 時安裝 |
| 設定 | `~/.config/emqx/emqx.env`（0600）、`~/.config/emqx/base.hocon` | 由 `scripts/install.sh` 建立 |
| 憑證 | podman secrets `woow-emqx-*` | 安裝時產生，備份時存放私人副本 |

安全預設：

- **匿名 MQTT 關閉。** `config/base.hocon` 宣告了內建資料庫認證器，第一個 MQTT 使用者由 podman
  secret 匯入。
- **Dashboard 密碼自動產生。** 不再有 `admin` / `public` 登入。
- **每個 MQTT 使用者預設只能存取自己的 `<username>/#` 主題。** 其餘主題拒絕。
- **對外入口隱藏狀態、API 文件與 Prometheus 擷取路徑。** Dashboard 登入有速率限制。
- **保留訊息寫入磁碟。** Broker 重啟後仍在。
- **所有埠預設綁定 127.0.0.1。** 要做區網 broker 請設定 `WOOW_EMQX_BIND`。

> **為什麼匿名存取是關閉的。** EMQX 5 的 MQTT 沒有「允許匿名」開關：只要認證鏈是空的，客戶端就被視為
> 匿名；EMQX 4 時代的 `EMQX_ALLOW_ANONYMOUS` 變數會被默默忽略。因此本倉庫先前的每一個安裝都接受匿名
> 客戶端，即使把那個變數設成 `false` 也一樣。真正關閉匿名存取的方法是宣告一個認證器。

## 需求

- 有 systemd 與 cgroup v2 的 Linux。已在 Ubuntu 24.04 測試。
- Podman 4.9 以上、rootless。已用 Ubuntu 24.04 內建的 4.9.3 測試。
- 擁有容器的使用者需以一般登入工作階段操作（ssh 或主控台，不要用 `su` 或 `sudo -u`）。
- 該使用者需啟用 linger。`install.sh` 會自動啟用；若 polkit 拒絕，會印出需要執行的那一行 `sudo` 指令。
- 空閒的埠：1883、8883、8083、8084、18083，每一個都可以改。
- 映像約 250 MB 磁碟，閒置約 50 MB 記憶體。

## 安裝

```bash
git clone https://github.com/WOOWTECH/Woow_podman_emqx.git
cd Woow_podman_emqx
scripts/install.sh               # 第一次：建立 ~/.config/emqx/emqx.env 後停下，讓你先檢查
nano ~/.config/emqx/emqx.env     # 選擇性：綁定位址、埠號、MQTT 使用者名稱
scripts/install.sh               # 產生單元、驗證、拉映像、建立 secrets、啟動、執行 tests/smoke.sh
```

`install.sh` 依序執行以下步驟。在產生單元與 Quadlet dry-run 通過之前，不會安裝任何東西。

1. 前置檢查，然後啟用 linger。
2. 準備 env 檔。
3. 舊容器衝突檢查。
4. 產生單元，接著執行 Quadlet dry-run 與 `systemd-analyze verify`。
5. 拉取映像。
6. 建立 podman secrets。
7. 安裝單元，只重啟有變更的單元。
8. 等待健康檢查通過，然後執行 `tests/smoke.sh`。

常用選項：

| 選項 | 作用 |
|---|---|
| `--accept-defaults` | 第一次執行時直接採用範例設定繼續，不停下來。 |
| `--set KEY=VALUE` | 先把設定寫入 env 檔，可重複使用。只接受 `config/emqx.env.example` 裡的鍵，且一律不接受憑證。 |
| `--with-ngrok` / `--without-ngrok` | 加入或移除 ngrok 通道，見 [ngrok](#ngrok-tcp-通道選用)。 |
| `--dry-run` | 只產生與驗證，列出會變更的內容，不動任何東西。 |
| `--no-start`、`--no-smoke` | 安裝但不啟動；略過 smoke 測試。 |

非互動式、改用其他埠安裝（例如標準埠已被占用的主機）：

```bash
scripts/install.sh --set WOOW_EMQX_PORT_MQTT=21883 --set WOOW_EMQX_PORT_DASHBOARD=28083
```

重複執行 `install.sh` 是安全的；沒有變更時不會重啟任何東西。

## 設定

編輯 `~/.config/emqx/emqx.env`，再執行一次 `scripts/install.sh`。它會重新產生單元，只有在 broker
讀取的內容有變時才重啟。

| 鍵 | 預設 | 說明 |
|---|---|---|
| `WOOW_EMQX_BIND` | `127.0.0.1` | 埠發布的位址：`127.0.0.1`、本機的某個 IPv4 位址，或 `all`（IPv4 與 IPv6）。 |
| `WOOW_EMQX_PORT_MQTT` | `1883` | MQTT over TCP |
| `WOOW_EMQX_PORT_MQTTS` | `8883` | MQTT over TLS（EMQX 內附的自簽憑證） |
| `WOOW_EMQX_PORT_WS` / `_WSS` | `8083` / `8084` | MQTT over WebSocket / 加密 WebSocket |
| `WOOW_EMQX_PORT_DASHBOARD` | `18083` | Dashboard 與 REST API |
| `WOOW_EMQX_MQTT_USER` | `woow` | 首次啟動時匯入的 MQTT 使用者 |
| `WOOW_EMQX_NGROK` | `0` | `1` 表示執行 ngrok 通道（由 `--with-ngrok` 或設定頁設定） |
| `WOOW_EMQX_NGROK_REMOTE_ADDR` | 空 | 保留的 ngrok TCP 位址，例如 `1.tcp.ngrok.io:12345` |
| `EMQX_*` | | 任何 EMQX 設定，原樣傳給 broker（`EMQX_LOG__CONSOLE__LEVEL=info` 等） |

env 檔不可存放憑證。`install.sh` 會拒絕結尾為 `PASSWORD`、`SECRET`、`TOKEN` 或 `_KEY` 且有值的鍵。

### Cockpit 設定頁

Cockpit 的「工具 → 應用軟體 → EMQX → 設定」改的是同一份 env 檔與 podman secret：頁面執行本套件的
`scripts/settings.py`（欄位清單在 `config/settings.json`，引擎 `scripts/lib/woow_app_settings.py` 與 Woow_cockpit 的
正本逐位元相同）。`install.sh` 每次執行都把這個目錄寫進 `~/.config/emqx/package-dir`，Cockpit 靠它找到套件。
項目與 Home Assistant 外掛、PaaS 的 EMQX 設定對齊：

| 設定 | env 鍵／secret | 生效方式 |
|---|---|---|
| 對外開放 MQTT（ngrok） | `WOOW_EMQX_NGROK` | 重新執行 `install.sh`，安裝或移除通道 |
| ngrok Authtoken | secret `woow-emqx-ngrok-authtoken` | 重新執行 `install.sh`，並重新啟動通道 |
| ngrok 保留位址（選填） | `WOOW_EMQX_NGROK_REMOTE_ADDR` | 重新執行 `install.sh` |
| 記錄等級 | `EMQX_LOG__CONSOLE__LEVEL` | 重新啟動 `emqx.service` |
| 進階：自訂環境變數 | env 檔最後的受管理區塊（`EMQX_*`） | 重新啟動 `emqx.service` |
| 進階：發布位址、五個連接埠 | `WOOW_EMQX_BIND`、`WOOW_EMQX_PORT_*` | 重新執行 `install.sh` |

設定在背景套用（`systemd-run --user`），只重新啟動正在執行的服務；停止中的 EMQX 不會被啟動，下次啟動時才讀到新值。
頁面直接改了 broker 讀的 `EMQX_*` 值，所以下一次執行 `install.sh` 時它會再重新啟動 broker 一次（它比對 env 檔的雜湊）。
自訂環境變數不能設定套件管理的變數（`WOOW_*`、本單元自己設定的 `EMQX_NODE__*`、`EMQX_DASHBOARD__*`、入口與 ngrok
專用監聽埠 `EMQX_LISTENERS__TCP__NGROK__*`）、帳號驗證與授權（`EMQX_AUTHENTICATION*`、`EMQX_AUTHORIZATION*`，請在
Dashboard 設定），也不能設定結尾為 `PASSWORD`、`PASSWD`、`SECRET`、`TOKEN`、`_KEY` 的名稱；值不能以引號開頭。
會把上述設定整組蓋掉的上層名稱（`EMQX_NODE`、`EMQX_DASHBOARD`、`EMQX_LISTENERS`、`EMQX_LISTENERS__TCP`、
`EMQX_LISTENERS__TCP__NGROK`、`EMQX_LISTENERS__WS`，以及其下入口與預設 WebSocket 監聽埠的名稱）也不能設定。
名稱以 EMQX 讀取的方式比對（設定引擎 2.0.5，`config/settings.json` 的 `"hocon_prefix": "EMQX_"`）：被拒絕的名稱
換成其他大小寫或不同數量的 `__`，仍是同一個設定，一樣不能設定；套件管理的設定，它的每一層上層路徑也不能設定（例如
記錄等級上層的 `EMQX_LOG`、`EMQX_LOG__CONSOLE`）。映像的啟動腳本用來讀節點名稱、Erlang cookie 與開機設定的名稱
（`EMQX_NODE_NAME`、`EMQX_NODE_COOKIE`、`EMQX_NAME`、`EMQX_HOST`、`EMQX_BOOT_CONFIGS`）也不能設定。映像的啟動腳本、
`erlexec` 與 `escript` 讀取的 Erlang 執行環境變數（`ERL_*`、`EPMD_ARGS`、`ESCRIPT_*`、`ROOTDIR`、`RELDIR`、`BINDIR`、
`EMU`、`PROGNAME`、`CODE_LOADING_MODE`、`DEBUG`、`IS_ELIXIR`、`EMQX_CONSOLE_FLAVOR`、`BASE_RUNNER_ROOT_DIR`、
`EMQX_SSL_DIST_OPTFILE`）都不是 EMQX 的設定，同樣不能設定。套件不管理的監聽埠底下的名稱（例如
`EMQX_LISTENERS__TCP__DEFAULT__MAX_CONNECTIONS`）照常可以設定。

### Secrets

| Podman secret | 用途 | 如何傳給 EMQX |
|---|---|---|
| `woow-emqx-dashboard-password` | Dashboard 使用者 `admin` | 環境變數 `EMQX_DASHBOARD__DEFAULT_PASSWORD`。EMQX 只在空的資料 volume 首次開機時讀取。 |
| `woow-emqx-node-cookie` | Erlang 節點身分 | 環境變數 `EMQX_NODE__COOKIE`；還原時應與資料卷一起保留。 |
| `woow-emqx-mqtt-password` | MQTT 使用者 `WOOW_EMQX_MQTT_USER` | 不掛載，是下方匯入檔的來源。 |
| `woow-emqx-mqtt-bootstrap` | 匯入 MQTT 使用者 | `emqx` 使用者可讀的 0400 檔。認證器啟動時匯入，絕不覆蓋已存在的使用者。 |
| `woow-emqx-ngrok-authtoken` | ngrok | 通道容器的環境變數 `NGROK_AUTHTOKEN`，只在設定了真正的 authtoken 時才交給它。沒有設定時是隨機的佔位值（標籤 `io.woowtech.placeholder=true`）：設定頁顯示「未設定」，備份不會帶它，通道停著等待。 |

在私人終端機讀取其值：

```bash
podman secret inspect --showsecret --format '{{.SecretData}}' woow-emqx-dashboard-password
```

輪替 Dashboard 密碼：先在 Dashboard 修改（使用者選單 > 修改密碼），再更新記錄的副本。`read -s` 與
`printf` 讓密碼不進入 shell 歷史，也不出現在任何程序的參數裡：

```bash
read -rs -p 'new dashboard password: ' p; printf '%s' "$p" | podman secret create --replace woow-emqx-dashboard-password -; unset p
```

輪替 MQTT 密碼：在 Dashboard（Authentication > Built-in Database > Users）修改後，用同樣方法取代
`woow-emqx-mqtt-password`，再執行 `scripts/install.sh`，匯入檔也會一併更新。匯入永遠不覆蓋已存在的使用者，
所以以 Dashboard 上的修改為準。

## 連線

- **Dashboard：** `http://127.0.0.1:18083/`，使用者 `admin`，密碼取自上方的 secret。從其他機器連線請用
  `ssh -L 18083:127.0.0.1:18083 <host>`、Cloudflare tunnel 或 NPM。
- **MQTT 測試**（使用匯入的使用者；密碼經由 0600 的選項檔傳遞，不出現在指令列）：

  ```bash
  mkdir -p -m 700 ~/.config/woow-mqtt
  (umask 077; printf -- '-u woow\n-P %s\n' \
    "$(podman secret inspect --showsecret --format '{{.SecretData}}' woow-emqx-mqtt-password)" >~/.config/woow-mqtt/mosquitto_pub)
  XDG_CONFIG_HOME=~/.config/woow-mqtt mosquitto_pub -h 127.0.0.1 -p 1883 -t woow/test/topic -m hello
  ```

- **入口 WebSocket：** `ws://127.0.0.1:18083/mqtt`，子協定 `mqtt`。原有 `:8083` 直接連線仍可使用。
- **主題權限：** 預設的 `woow` 使用者可用 `woow/#`。需要跨使用者主題的 HA／n8n 等 Hub，請在
  Dashboard 建立 superuser 或增加 ACL；Dashboard 修改會保留於資料卷。
- **匿名客戶端會被拒絕**，訊息為 `Connection Refused: not authorised`，這是預期行為。若要在封閉網路刻意
  允許匿名，請在 Dashboard 停用認證器；該變更存在 `cluster.hocon`，優先於 `base.hocon`。此時 ngrok 通道不會開通。
- **全面檢查：** `tests/smoke.sh`（加 `--quick` 可略過 MQTT 客戶端檢查）。

## ngrok TCP 通道（選用）

此通道會把 raw MQTT 公開到網際網路。它透過私有的 PROXY protocol v2 listener 轉送，讓 EMQX
看得到客戶端真實 IP。經通道連入一定要驗證：

- 專用監聽埠（`tcp:ngrok`）拒絕沒有帳號的用戶端（`enable_authn = quick_deny_anonymous`，寫在單元裡，env 檔無法放寬）。
- 開通前與開通後每 30 秒，通道容器（`config/ngrok-guard.sh`）用「沒有帳號」與「隨機帳密」各試連一次專用監聽埠，
  兩次都被 EMQX 以帳密檢查的結果拒絕（MQTT 回應代碼 4 或 5）才開通道；其他回應、沒有回應或回應太慢都算沒有確認。
  此時在那次檢查就停止通道（所以例如在 Dashboard 停用了驗證器，或匯入的 Home Assistant 設定沒有驗證時，最多約
  30 秒）、撤回公開位址，並在日誌說明原因。在 Dashboard 設好驗證後，約一分鐘內自動開通，不必重新啟動。
- 區網的監聽埠與主題權限規則不受影響；只要 smoke 測試失敗，`install.sh` 也會停止通道。

```bash
NGROK_AUTHTOKEN=<your-token> scripts/install.sh --with-ngrok   # 或不設變數，在隱藏提示中輸入
scripts/ngrok-url.sh                                           # tcp://N.tcp.ngrok.io:PORT
scripts/install.sh --without-ngrok                             # 再次移除通道
```

需要固定位址時，先在 ngrok dashboard 保留一個，再設定 `WOOW_EMQX_NGROK_REMOTE_ADDR`。WebSocket（8083）
不經通道，請改用 Cloudflare tunnel。

也可以在 Cockpit 設定頁開啟「對外開放 MQTT（ngrok）」並填入 ngrok Authtoken。設定頁只會安裝、移除或重新啟動通道容器，
通道何時開通仍由上面的帳密檢查決定。通道開啟但還沒有 authtoken 時（例如在非互動環境執行 `--with-ngrok` 又沒有
`NGROK_AUTHTOKEN`），通道容器會停著，日誌顯示 `ngrok authtoken is not set`；在設定頁填入 authtoken（或帶
`NGROK_AUTHTOKEN` 再執行一次 `install.sh`）後通道容器會重新啟動，通過帳密檢查才開通。

## 升級

映像版本釘在本倉庫中。升級方法是更新倉庫後執行升級腳本：

```bash
git pull
scripts/upgrade.sh            # 跨 EMQX 大版本升級前請加 --cold
```

`upgrade.sh` 會：

1. 先備份。加上 `--cold` 時會先拉新映像，broker 從冷備份停下後一直保持停止，直到第 3 步以新單元啟動它
   （中間不會以舊單元啟動）。
2. 保存目前已安裝的單元。
3. 執行 `install.sh`（在動任何單元前先拉新映像）。
4. 執行 smoke 測試。

若第 3 或第 4 步失敗，會放回原本的單元，並以原本的映像重啟 broker。新版 EMQX 已經遷移過的資料不會自動
回復；若要跨大版本退回，請用 `restore.sh` 還原升級前的備份。

broker 每次停止前都會先停掉它的 MQTT 監聽器，讓 EMQX 關閉期間沒有客戶端能登入；否則 EMQX 5.8.9
會把關閉期間登入的客戶端密碼寫進日誌。單元在它的停止流程裡做這件事（`quadlet/emqx.container` 的
`ExecStop=`）：`install.sh` 或 `upgrade.sh` 的重啟、`systemctl --user stop` 或 `restart`、關機。可能在
舊單元還裝著時停止 broker 的腳本，會自己先停監聽器（`app_stop_listeners`）：`upgrade.sh --cold` 在裝上
新單元之前做的冷備份、還原資料 volume 的 `restore.sh`、`uninstall.sh`、上面的回退，以及
`migrate-legacy.sh` 的切換（它用 `podman stop` 停止舊的容器）。若這樣的停止或重啟失敗而 broker 仍在
執行，腳本會重新打開它的監聽器，讓它繼續服務。請只用 `systemctl --user` 或這些腳本停止或重啟 broker：
`podman stop` 或 `podman restart woow-emqx`（例如從容器管理介面）會跳過監聽器停止。smoke 測試的 A8
從目前這次 broker 執行開始計算日誌；若
`install.sh` 或 `upgrade.sh` 開始得更早，就從它們開始的時間算起：它們重啟時記下的密碼仍會讓升級失敗，
先前執行留下的則列為 WARN，直到日誌輪替為止。

broker 每次啟動，都要等帳號驗證與授權準備好之後才打開 MQTT 監聽器。EMQX 5.8.9 在開機過程中就打開監聽器，
比帳號驗證就緒早不到一秒，這段時間內任何登入都會被接受，包括密碼錯誤與完全沒有帳密的登入。單元讓 broker
開機時不打開監聽器（`quadlet/emqx.container` 的 `ERL_AFLAGS=-emqx boot_modules [broker]`，env 檔與設定頁
都改不了），再由 `ExecStartPost=` 執行 `config/listener-gate.sh`（安裝為 `~/.config/emqx/listener-gate.sh`）：
它等到 EMQX 的應用程式全部啟動、帳號驗證與授權都已就位，並從執行中的 broker 確認它開機時沒有打開監聽器，
才打開所有啟用的監聽器，並確認它們都在執行。若完全沒有設定 MQTT 帳號驗證器（EMQX 會讓任何客戶端登入），
它會讓監聽器保持關閉，在日誌說明一次原因，等加上驗證器（例如在 Dashboard 上）後立刻打開。
經由 `systemctl --user`、`install.sh`、`upgrade.sh` 或設定頁的啟動與重啟，會在監聽器打開後才返回；Dashboard
與健康檢查不必等它。因此重啟會變慢：在 e2e 執行
[52188654934](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52188654934) 中，`systemctl --user restart`
要 5.5 到 7.9 秒才返回（原本 1.7 到 3.0 秒），每次重啟時測試客戶端兩次登入之間最長的空檔，中位數從 4.77 秒變成
6.76 秒（從 main 25a2352 開始的工作；另外兩個工作是 4.76 到 5.43 秒、3.58 到 4.85 秒）。若監聽器打不開（300 秒內沒有就緒，或有監聽器啟動失敗），它會關掉已在執行的監聽器、停止
broker 容器（若 30 秒內停不下來而被 podman 強制結束，也會如實說明），並讓這次啟動失敗：`systemctl --user status emqx.service` 會顯示啟動失敗，日誌有 `listener-gate: ERROR: ...`，
systemd 會再啟動 broker（`Restart=always`）。若在單元仍是 "activating" 時停止或重啟 broker（關卡還在等待，
或它已打開監聽器、但 systemd 還沒把單元標為 active），systemd 會跳過 `ExecStop=`（它只對已啟動完成的服務執行
`ExecStop=`）：systemd 把 SIGTERM 送給 conmon，conmon 轉給 EMQX；EMQX 自行關閉，Quadlet 的 `ExecStopPost=` 移除
容器，單元在下次啟動前會顯示為失敗（result `signal`）。在 e2e 執行 52188654934 中，這樣停止一個已開機的 broker
花了 1.5、1.8 與 1.9 秒。關卡還在等待時監聽器仍是關閉的，所以關閉期間沒有客戶端能登入。關卡在打開監聽器之前，
會先在 broker 裡裝一個 SIGTERM 掛鉤：收到 SIGTERM 時，它先在 broker 內停掉監聽器，再讓 EMQX 關閉（日誌出現
`listener-gate: SIGTERM ...`），因此在打開監聽器到單元變成 active 之間的停止，不會再讓 EMQX 在監聽器開著時關閉。
沒有外力時這段時間很短：在 e2e 執行 [52208535519](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52208535519)
與 [52211774325](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52211774325) 的三個工作中，各 10 次經由關卡的
啟動，從打開時的第一行監聽器訊息到 systemd 的 `Started`，每個工作的中位數是 0.033 到 0.084 秒，最長 0.164 秒。這兩次
執行的 `stop-after-open` 階段用 drop-in（在關卡之後加 `ExecStartPost=/usr/bin/sleep 10`）把這段時間撐開，每個工作在
其中停止單元 10 次（打開後 0.07 到 4.3 秒）：用加掛鉤之前的關卡（c00b752）時，每次停止都在日誌與容器本身的記錄中
留下 MQTT 密碼（第一次執行的三個工作分別 161、435 與 182 份，第二次 362、315 與 161 份，兩處數量相同）；用目前的關卡
時一份都沒有（也沒有 crash 記錄、沒有接受任何應被拒絕的登入），而且每次停止都由掛鉤先停掉監聽器。等映像本身在節點
就緒前拒絕連線
（[emqx/emqx#18356](https://github.com/emqx/emqx/pull/18356)、
[emqx/emqx#18357](https://github.com/emqx/emqx/pull/18357)），就可以拿掉這道關卡。

## 備份與還原

```bash
scripts/backup.sh             # 熱備份：emqx ctl data export（設定、使用者、規則、保留訊息）
scripts/backup.sh --cold      # 另外完整匯出 woow_emqx_data volume（短暫停機）
scripts/restore.sh --archive ~/.local/share/woow-backups/emqx/backup-<ts>/emqx-export-<...>.tar.gz --confirm-restore emqx
scripts/restore.sh --archive ~/.local/share/woow-backups/emqx/backup-<ts>/woow_emqx_data-<ts>.tar --confirm-restore emqx
```

備份存放於 `~/.local/share/woow-backups/emqx/`：檔案 0600、目錄 0700，並附 `SHA256SUMS`。
`secrets/` 內含 node cookie 與登入憑證，須視為與資料卷同等機密。邏輯匯出會匯入執行中的 broker；
冷備份還原會先保留當前資料及 secrets，再還原備份的資料與配對 secrets。舊備份若沒有 `secrets/`，
就無法用它找回遺失的 node cookie 或首次開機憑證。

[HA 與 PaaS 功能對齊紀錄](docs/ha-paas-parity-2026-11-11.md)列出來源版本、功能對照、實測及差異。

## 解除安裝

```bash
scripts/uninstall.sh                 # 移除單元；保留 volume、網路、secrets、設定與備份
scripts/uninstall.sh --purge         # 另外刪除 volume、網路、secrets 與 ~/.config/emqx（需輸入 "emqx" 確認）
```

`--purge` 是唯一會刪除資料的指令，而且會先對資料 volume 與 env 檔做最後一次備份。映像與備份一律不刪除。

`uninstall.sh` 只有在它的單元停止會停掉本套件的 broker 時（單元由本套件安裝、`emqx.service` 正在執行，而且跑的是
`woow-emqx` 容器），才會先停掉 MQTT 監聽器。其他同樣叫 `woow-emqx` 的容器，例如沒有安裝這些單元的主機上的
compose 時期 broker，監聽器不受影響。若單元停止後本套件的 broker 仍在執行，它的監聽器會重新打開，而 `--purge`
會在刪除任何東西之前就停止。

## 從既有 compose 部署遷移

`scripts/migrate-legacy.sh` 會完整執行整個流程，並提供回復。Quadlet 單元已沿用 compose 時期的名稱（容器
`woow-emqx`、volume `woow_emqx_data` 與 `woow_emqx_log`、網路 `woow_emqx_network`、節點名稱
`emqx@127.0.0.1`），因此**兩個 volume 都是原地沿用 — 不複製任何資料**，切換時間約一分鐘。

```bash
scripts/migrate-legacy.sh --dry-run        # 全部檢查，並說明本主機需要哪一種回復形式
scripts/migrate-legacy.sh --prepare-only   # 熱備份與回復副本；無停機
scripts/migrate-legacy.sh --yes            # 正式切換
scripts/migrate-legacy.sh --status         # 查看記錄
```

它會拒絕而不是猜測的情況：容器不存在或已由 Quadlet 管理、容器未執行、資料 volume 掛在
`/opt/emqx/data` 以外的位置、另有執行中的容器在寫同一個 volume、**節點名稱**不是 `emqx@127.0.0.1`
（mnesia 存放在資料 volume 裡以節點名稱命名的目錄下，名稱不符會讓 broker 從空資料庫啟動）、映像不是本
checkout 釘選的 digest、網路不存在、埠發佈在多個位址、目標埠被非舊 broker 的程式占用，以及單元已安裝。

接著它會對兩個 volume 做熱匯出，並保存 `podman inspect`、舊的 `.env` 與 compose 檔（權限 0600 —
inspect 內含 dashboard 密碼），停止 broker、做冷匯出、退役舊容器、安裝，然後**驗證沿用**：比對每個
volume 的 mountpoint、`CreatedAt` 與 inode 是否與切換前讀到的一致。若 `.volume` 少了 `VolumeName=`，
這裡會出現全新的 `systemd-emqx-data`，而這個比對正是用來抓出它。實測停機時間會列出並寫入狀態檔。

有兩件事會刻意改變，腳本會明確說明：

* **dashboard 密碼不會變。** EMQX 只在資料 volume 為**空**時才寫入 `EMQX_DASHBOARD__DEFAULT_PASSWORD`，
  所以在沿用的 volume 上，產生的 `woow-emqx-dashboard-password` secret 不生效，舊密碼仍然有效。加上
  `--reset-dashboard-password` 可讓兩者一致，或之後執行
  `podman exec woow-emqx emqx ctl admins passwd admin <new>`。
* **`config/base.hocon` 宣告了 built-in-database 認證器。** 認證鏈為空的 compose broker 會接受匿名連線
  （`EMQX_ALLOW_ANONYMOUS` 在 EMQX 5 中無作用）；遷移後這些連線會被拒絕。腳本會回報切換前的連線數，
  不為零時發出警告。volume 的 `cluster.hocon` 中由 Dashboard 建立的認證器優先於 `base.hocon`，會被保留。

### 回復形式：為什麼這個 stack 必須用 capture

把舊容器改名並保持停止，只在沒有東西再啟動它時才安全。使用者單元 `podman-restart.service` 會在開機時執行
`podman start --all --filter restart-policy=always`，而 **`woow-emqx` 是整個 WOOWTECH 機隊中唯一重啟策略
正好是 `always` 的容器**（compose overlay `docker-compose.autostart.yml` 設定的，因為沒有別的機制能在重開機
後把 broker 帶回來）。在啟用該單元的主機上，改名後停止的 `woow-emqx` 會在下次開機復活，與 Quadlet 容器爭奪
名稱、五個埠與兩個 volume — 而 podman 4.9.3 事後無法清除重啟策略（`podman update` 只能改 cgroup 參數）。

因此 `ql_rollback_strategy` 會問主機兩個問題 — 這個使用者的 `podman-restart.service` 是否啟用、是否有舊容器
的策略正好是 `always` — 然後回答：

| 回答 | 切換時的動作 | `--rollback` 的動作 |
|---|---|---|
| `rename` | `podman rename woow-emqx woow-emqx-legacy-<suffix>`，保持停止 | 改名回去並啟動 |
| `capture` | `ql_capture_container` 寫入備份目錄，然後執行單純的 `podman rm`（絕不用 `rm -v`，那會刪掉 capture 預期要找回的匿名 volume） | `ql_recreate_container` 重建它並**重新加回 `always` 重啟策略**，然後啟動 |

capture 在準備階段（尚未停機時）進行，因此若某個容器無法被函式庫重放，會在 broker 仍在服務時就被發現。
EMQX 只寫入它的兩個 volume，不寫自己的容器 — 線上容器的可寫層約 11 KB — 所以 capture 不需要 `--commit`；
腳本會實際量測並說明。

### 回復

```bash
scripts/migrate-legacy.sh --rollback
```

它會停止並移除 Quadlet 單元（**兩個 volume、網路與 secrets 都保留**），依切換當時採用的形式把舊容器帶回來、
啟動它並等待 dashboard。過程中不涉及資料還原：volume 是原地沿用、從未被覆寫。備份目錄中的冷匯出只在資料本身
損壞時才需要 — 在 stack 停止的狀態下用 `podman volume import woow_emqx_data <file>.tar` 還原。

### 觀察期結束後

Quadlet stack 穩定運行一段時間後：移除 `woow-emqx-legacy-<suffix>`（rename 路徑），或備份中的
`legacy-container/` 目錄與（若有 commit）`localhost/woow-emqx-legacy-*` 映像（capture 路徑），並封存備份目錄。
在那之前請保留 compose checkout。

## 檔案

```
quadlet/                 帶 @@VAR@@ 標記的 Quadlet 單元；quadlet/render-vars 列出可替換的變數
quadlet/optional/        ngrok 通道單元
config/emqx.env.example  ~/.config/emqx/emqx.env 的範本
config/base.hocon        認證器預設值，安裝到 ~/.config/emqx/base.hocon
config/listener-gate.sh  emqx.service 的 ExecStartPost=：帳號驗證就緒後才打開 MQTT 監聽器
scripts/                 install、upgrade、uninstall、backup、restore、ngrok-url、migrate-legacy
scripts/legacy-common.sh rename 與 capture 回復輔助函式，以及 volume 沿用驗證
scripts/render-args.sh   由 env 檔計算的值（install.sh 與 tests/dryrun.sh 共用）
scripts/lib/             內嵌的 quadlet-lib（請勿修改；CI 會檢查其雜湊）與設定頁引擎 woow_app_settings.py
scripts/settings.py      Cockpit 設定頁的入口（執行 scripts/lib/woow_app_settings.py）；欄位清單在 config/settings.json
tests/dryrun.sh          產生單元 + Quadlet 4.9.3 dry-run + systemd-analyze verify（CI 與本機）
tests/smoke.sh           在主機上的安裝後檢查
tests/smoke-a8.sh        A8 的日誌範圍（目前這次 broker 執行、--since），以替身驗證（CI）
tests/stop-listeners.sh  broker 停止前先停監聽器：單元中的那一行與 app_stop_listeners（CI）
tests/listener-gate.sh   以 podman 替身驗證啟動關卡：重試、時間上限、失敗處理（CI）
tests/listener-gate-erlang.sh  在 Erlang VM 上以替代的 EMQX 模組驗證啟動關卡的 Erlang 呼叫（CI）
tests/stop-path-e2e.sh   在 MQTT 負載下實際執行停止流程，跑在用完即丟的 GitHub runner 上（stop-path-e2e.yml）
tests/lint-repo.sh       憑證掃描、compose 移除、README 與 EMQX 不變條件（CI）
tests/rollback-model.sh  以 tests/shims 驗證回復模型與沿用驗證（CI）
tests/shims/             podman 與 systemctl 測試替身；不會建立任何容器
tests/test_app_settings.py  設定頁合約：清單、引擎版本、get／apply 與 install.sh 用到的函式（替身，CI）
docs/migration-rehearsal.md   遷移端對端預演的實際輸出
```

開發檢查（全為靜態，不啟動容器）：`bash tests/dryrun.sh`、`shellcheck -x scripts/*.sh tests/*.sh`、
`tests/lint-repo.sh`、`tests/rollback-model.sh`、`python3 -m unittest discover -s tests -p 'test_*.py'`。

## 疑難排解

| 症狀 | 檢查 |
|---|---|
| `install.sh` 說有個容器存在且不受管理 | 先停止執行它的東西（compose、手寫的單元），再用印出的 `podman rename`，或把它移除（見遷移）。 |
| 安裝後 `emqx.service` 立即失敗 | `journalctl --user -u emqx.service -n 100` 與 `podman logs woow-emqx`；埠被占用會顯示在這裡，可用 `ss -tlnp` 查。 |
| 重開機後 `emqx.service` 一直失敗，日誌出現 `has dependent containers which must be removed before it`（exit 125） | 上次停止沒有做完，留下了 `woow-emqx-entrance` 或 `woow-emqx-ngrok`。目前的單元會在 broker 啟動前先移除它們；較舊的安裝請執行一次 `scripts/upgrade.sh`。Ubuntu 關機時只給使用者的 systemd 5 秒（`/usr/lib/systemd/system/user@.service.d/timeout.conf`），EMQX 最多要 30 秒才能把資料寫完：在 `/etc/systemd/system/user@<uid>.service.d/` 放一個 `TimeoutStopSec=180` 的 drop-in，就有足夠時間。最先執行的監聽器停止只要幾秒（最多 25 秒），也在同一段時間內。 |
| `upgrade.sh` 回退，並出現 `FAIL A8 the MQTT password appears in ...` | EMQX 5.8.9 把某個客戶端的密碼寫進了日誌，因為該客戶端在 broker 停止時登入。沒有監聽器停止的單元，每次重啟都可能發生。用 `scripts/upgrade.sh` 升到這一版就會裝上監聽器停止；之後先前執行留下的密碼列只會是 WARN（它們會留在日誌裡直到輪替：若其他人讀得到日誌，請更換 MQTT 密碼）。若 FAIL 指的是目前這次執行，表示 broker 停止前沒有先停監聽器：`systemctl --user cat emqx.service` 應該看得到含 `emqx_listeners:stop_listener` 的那行 `ExecStop=`，而且 broker 必須用 `systemctl --user` 停止或重啟，不要用 `podman stop` 或 `podman restart`。 |
| 沿用的 volume 無法登入 Dashboard | admin 密碼存在資料 volume 裡；secret 只在空的 volume 上有作用。 |
| MQTT 客戶端出現 "not authorised" | 匿名存取已關閉。請使用內建資料庫中的使用者（Dashboard > Authentication）。 |
| 登出或重開機後單元消失 | `loginctl show-user $USER -p Linger` 必須是 `yes`。 |
| 透過 `su` 或 `sudo` 時 `systemctl --user` 失敗 | 以該使用者用 ssh 或主控台登入，或 `export XDG_RUNTIME_DIR=/run/user/$(id -u)`。 |
