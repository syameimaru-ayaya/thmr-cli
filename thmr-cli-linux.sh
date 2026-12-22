#!/usr/bin/env bash
#
# Copyright (c) 2026, syameimaru-ayaya. All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
#
# 1. Redistributions of source code must retain the above copyright notice, this
#    list of conditions and the following disclaimer.
#
# 2. Redistributions in binary form must reproduce the above copyright notice,
#    this list of conditions and the following disclaimer in the documentation
#    and/or other materials provided with the distribution.
#
# 3. Neither the name of the copyright holder nor the names of its
#    contributors may be used to endorse or promote products derived from
#    this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
# AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
# IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
# DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
# FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
# DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
# SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
# CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
# OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
# OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#

# ----------------- 0. 安全防呆拦截与帮助信息 -----------------
# 原因：
# 1. 最小权限原则：多媒体拉流与播放是高风险操作，绝不能以超级用户执行；
# 2. VLC 官方二进制程序内置安全校验，硬编码拒绝以 root 身份启动 (报 "VLC is not supposed to be run as root. Sorry.")。
if [[ $EUID -eq 0 ]]; then
    echo -e "\n\033[1;31m[安全拦截] 严禁以 root 身份直接执行本脚本！\033[0m"
    echo -e "\033[1;33m说明：VLC 播放器原生拒绝 root 权限运行。安装依赖时脚本会自动按需提权，无需手动加 sudo。\033[0m"
    echo -e "\033[1;32m请切换为普通用户后重新执行: ./thmr-cli-linux.sh\033[0m\n"
    exit 1
fi

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    echo "用法: $0 [频道序号或ID] [音频源 1/2/3] [码率序号或ID] [网络协议 1/2/3] [自定义CDN地址]"
    echo "  频道:   启动时自动从服务端拉取最新启用频道 (支持传序号 1..N 或频道 ID 如 touhou)"
    echo "  音频源: 1 = 国内音频源 (默认), 2 = 国际音频源, 3 = 阿里 ESA 节点"
    echo "  码率:   按所选频道可用码率动态列表 (默认 1 = 最高音质，通常 1=320k, 2=128k, 3=96k)"
    echo "  协议:   1 = 强制 IPv4, 2 = 强制 IPv6, 3 = 自动双栈 (默认)"
    echo "  CDN地址: 可选，为所选音频源手动指定 CDN 节点 IP/域名 (支持 :端口，不传则系统 DNS)"
    echo "示例:"
    echo "  $0                # 全交互式引导启动"
    echo "  $0 1 1 1 3        # 第1个频道 + 国内源 + 最高音质 + 自动双栈 (快速启动)"
    echo "  $0 touhou-curated 1 128k 3  # 按频道 ID 与码率 ID 直接启动"
    echo "  $0 1 1 1 3 2408:874c:0:74:70::21  # 国内源手动指定某颗 IPv6 节点"
    echo "环境变量:"
    echo "  THMR_ENGINE=auto|vlc|mpv    指定播放引擎 (默认 auto: 优先已安装的 vlc，否则自动使用 mpv)"
    echo "  THMR_STREAM_TOKEN=<token>   流鉴权令牌 (仅当所选频道开启 streamAuth 时需要)"
    echo "  THMR_VOLUME=<0-100>         初始播放音量百分比 (默认 30)"
    echo "  THMR_CDN_ADDR=<IP或域名>    为所选音频源指定自定义 CDN 地址 (兼容旧变量 THMR_ESA_CDN)"
    exit 0
fi

API_BASE="https://radio.yunmoan.cn"
ACCOUNT_API_BASE="https://thmr.yunmoan.cn"
API_CHANNELS_URL="${ACCOUNT_API_BASE}/api/channels"
API_STATIONS_URL="${API_BASE}/api/stations"
API_ANNOUNCEMENTS_URL="${ACCOUNT_API_BASE}/api/announcements"
TOUHOUDB_API_BASE="https://touhoudb.com"
TOUHOUDB_UA="thmr-cli-linux/1.0 (https://github.com/syameimaru-ayaya/thmr-cli)"
CACHE_DIR="$HOME/.cache/thmr-cli"
CONTACT_CACHE_FILE="$CACHE_DIR/contact"
FIFO_PATH="/tmp/radio_stream_${UID}_$$.fifo"
VLC_SOCK="/tmp/vlc_ctrl_${UID}_$$.sock"
MPV_SOCK="/tmp/mpv_ctrl_${UID}_$$.sock"
PLAYER_SOCK=""
LOG_FILE=$(mktemp /tmp/curl_radio_log.XXXXXX)
PLAYER_LOG=$(mktemp /tmp/thmr_player_log.XXXXXX)
STATUS_FILE=$(mktemp /tmp/thmr_status.XXXXXX)
STATUS_RAW=$(mktemp /tmp/thmr_raw.XXXXXX)
CHANNELS_RAW=$(mktemp /tmp/thmr_channels.XXXXXX)
STATIONS_RAW=$(mktemp /tmp/thmr_stations.XXXXXX)
ANNOUNCEMENTS_RAW=$(mktemp /tmp/thmr_announcements.XXXXXX)
TOUHOUDB_RAW=$(mktemp /tmp/thmr_touhoudb.XXXXXX)

MAIN_PID=$$
THMR_ENGINE="${THMR_ENGINE:-auto}"
THMR_STREAM_TOKEN="${THMR_STREAM_TOKEN:-}"
THMR_VOLUME="${THMR_VOLUME:-30}"
THMR_CDN_ADDR="${THMR_CDN_ADDR:-}"
THMR_ESA_CDN="${THMR_ESA_CDN:-}"
INIT_VOL=30
CURL_CDN_ARGS=()
ESA_CDN_DISPLAY=""
CUSTOM_CDN_DISPLAY=""
SOURCE_HOSTNAME=""
PLAYER_BACKEND=""
VLC_BIN=""
CURL_PID=""
PLAYER_PID=""
STATUS_FETCHER_PID=""
JSON_TOOL=""
MPV_MPRIS_SO=""
MPRIS_PLAYER=""

# ----------------- 1. 依赖检测与「按需局部提权」自动安装 -----------------
resolve_player_backend() {
    local engine="${THMR_ENGINE:-auto}"
    engine="${engine,,}"
    case "$engine" in
        ""|auto)
            if command -v cvlc >/dev/null 2>&1 || command -v vlc >/dev/null 2>&1; then
                PLAYER_BACKEND="vlc"
            elif command -v mpv >/dev/null 2>&1; then
                PLAYER_BACKEND="mpv"
            else
                PLAYER_BACKEND="vlc"
            fi
            ;;
        vlc|mpv)
            PLAYER_BACKEND="$engine"
            ;;
        *)
            echo -e "\n\033[1;31m[错误] 不支持的播放引擎: ${THMR_ENGINE} (可选: auto, vlc, mpv)\033[0m" >&2
            exit 1
            ;;
    esac
}

find_mpv_mpris_plugin() {
    local xdg_cfg="${XDG_CONFIG_HOME:-$HOME/.config}"
    local candidates=(
        "${xdg_cfg}/mpv/scripts/mpris.so"
        "$HOME/.config/mpv/scripts/mpris.so"
        "/etc/mpv/scripts/mpris.so"
        "/usr/lib/mpv-mpris/mpris.so"
        "/usr/lib/mpv/mpris.so"
        "/usr/lib64/mpv-mpris/mpris.so"
        "/usr/lib64/mpv/mpris.so"
        "/usr/local/lib/mpv-mpris/mpris.so"
        "/usr/local/lib/mpv/mpris.so"
    )
    local p
    for p in /usr/lib/*/mpv-mpris/mpris.so; do
        [[ -e "$p" ]] && candidates+=("$p")
    done
    for p in "${candidates[@]}"; do
        if [[ -f "$p" && -r "$p" ]]; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

detect_json_tool() {
    if command -v jq >/dev/null 2>&1; then
        JSON_TOOL="jq"
    elif command -v python3 >/dev/null 2>&1; then
        JSON_TOOL="python3"
    else
        JSON_TOOL=""
    fi
}

check_dependencies() {
    resolve_player_backend

    local missing_deps=()
    local missing_pkgs_deb=()
    local missing_pkgs_rhel=()

    # 1. 探测 curl (流媒体网络拉流与 API 请求)
    if ! command -v curl >/dev/null 2>&1; then
        missing_deps+=("curl")
        missing_pkgs_deb+=("curl")
        missing_pkgs_rhel+=("curl")
    fi

    # 2. 探测播放引擎核心依赖 (vlc/cvlc 或 mpv)
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        if ! command -v cvlc >/dev/null 2>&1 && ! command -v vlc >/dev/null 2>&1; then
            missing_deps+=("vlc (cvlc)")
            missing_pkgs_deb+=("vlc")
            missing_pkgs_rhel+=("vlc")
        fi
    else
        if ! command -v mpv >/dev/null 2>&1; then
            missing_deps+=("mpv")
            missing_pkgs_deb+=("mpv")
            missing_pkgs_rhel+=("mpv")
        fi
    fi

    # 3. 探测套接字控制工具 (socat 或 nc，用于音量调节)
    if ! command -v socat >/dev/null 2>&1 && ! command -v nc >/dev/null 2>&1; then
        missing_deps+=("socat")
        missing_pkgs_deb+=("socat")
        missing_pkgs_rhel+=("socat")
    fi

    # 4. 探测 JSON 解析工具 (jq 或 python3，用于曲目状态与反馈交互)
    detect_json_tool
    if [[ -z "$JSON_TOOL" ]]; then
        missing_deps+=("jq")
        missing_pkgs_deb+=("jq")
        missing_pkgs_rhel+=("jq")
    fi

    # 如有全部依赖：完全不触碰 sudo/root 权限，直接进入后续播放流程
    if [[ ${#missing_deps[@]} -eq 0 ]]; then
        return 0
    fi

    # 如没有：探测系统发行版并准备按需提权安装
    echo -e "\033[1;33m[$(date '+%H:%M:%S')] 检测到系统缺少以下依赖: ${missing_deps[*]}\033[0m"
    echo -e "\033[1;34m[$(date '+%H:%M:%S')] 正在探测当前 Linux 发行版类型...\033[0m"

    local os_family=""
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        . /etc/os-release
        case "${ID:-}" in
            debian|ubuntu|linuxmint|kali|deepin|pop|raspbian)
                os_family="debian"
                ;;
            rhel|centos|fedora|rocky|almalinux|ol|amzn)
                os_family="rhel"
                ;;
            *)
                if [[ "${ID_LIKE:-}" =~ debian|ubuntu ]]; then
                    os_family="debian"
                elif [[ "${ID_LIKE:-}" =~ rhel|fedora|centos ]]; then
                    os_family="rhel"
                fi
                ;;
        esac
    fi

    # 备选：根据包管理器命令兜底检测
    if [[ -z "$os_family" ]]; then
        if command -v apt-get >/dev/null 2>&1 || command -v apt >/dev/null 2>&1; then
            os_family="debian"
        elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
            os_family="rhel"
        fi
    fi

    local pkg_mgr=""
    local pkgs_to_install=()
    if [[ "$os_family" == "debian" ]]; then
        echo -e "\033[1;32m[$(date '+%H:%M:%S')] 识别为 Debian 系列发行版 (Debian / Ubuntu 等)\033[0m"
        pkg_mgr="apt-get"
        pkgs_to_install=("${missing_pkgs_deb[@]}")
    elif [[ "$os_family" == "rhel" ]]; then
        echo -e "\033[1;32m[$(date '+%H:%M:%S')] 识别为 RHEL 系列发行版 (RHEL / CentOS / Fedora / Rocky 等)\033[0m"
        pkg_mgr="dnf"
        command -v dnf >/dev/null 2>&1 || pkg_mgr="yum"
        pkgs_to_install=("${missing_pkgs_rhel[@]}")
    else
        echo -e "\033[1;31m[错误] 未能识别为 Debian 或 RHEL 系列发行版，无法自动安装依赖。\033[0m"
        echo -e "\033[1;33m请手动安装以下必要工具后重新运行: ${missing_deps[*]}\033[0m"
        exit 1
    fi

    # 核心设计：仅对包管理器单独使用 sudo 提权（按需提权）
    local sudo_cmd=""
    if command -v sudo >/dev/null 2>&1; then
        sudo_cmd="sudo"
        echo -e "\033[1;36m[$(date '+%H:%M:%S')] 正在通过 sudo 申请临时权限安装系统依赖（若有提示请输入当前用户的登录密码）...\033[0m"
        if ! $sudo_cmd -v; then
            echo -e "\n\033[1;31m[错误] sudo 认证失败或当前用户不在 sudoers 白名单中。\033[0m"
            echo -e "\033[1;33m请联系系统管理员代为执行以下安装命令后重新运行：\033[0m"
            if [[ "$os_family" == "debian" ]]; then
                echo -e "  \033[1mapt-get update && apt-get install -y ${pkgs_to_install[*]}\033[0m\n"
            else
                echo -e "  \033[1m$pkg_mgr install -y ${pkgs_to_install[*]}\033[0m\n"
            fi
            exit 1
        fi
    else
        echo -e "\n\033[1;31m[错误] 系统中未安装 sudo 工具，当前普通用户无法自动安装系统软件包。\033[0m"
        echo -e "\033[1;33m请联系系统管理员安装以下依赖后再行运行：\033[0m"
        if [[ "$os_family" == "debian" ]]; then
            echo -e "  \033[1mapt-get update && apt-get install -y ${pkgs_to_install[*]}\033[0m\n"
        else
            echo -e "  \033[1m$pkg_mgr install -y ${pkgs_to_install[*]}\033[0m\n"
        fi
        exit 1
    fi

    # 执行特权安装
    if [[ "$os_family" == "debian" ]]; then
        echo -e "\033[1;34m[$(date '+%H:%M:%S')] 正在通过 apt-get 自动安装: ${pkgs_to_install[*]} ...\033[0m"
        $sudo_cmd apt-get update -y && $sudo_cmd apt-get install -y "${pkgs_to_install[@]}"
    elif [[ "$os_family" == "rhel" ]]; then
        echo -e "\033[1;34m[$(date '+%H:%M:%S')] 正在通过 $pkg_mgr 自动安装: ${pkgs_to_install[*]} ...\033[0m"
        $sudo_cmd "$pkg_mgr" install -y "${pkgs_to_install[@]}"
    fi

    # mpv 模式下尽力尝试安装可选的 mpv-mpris 插件（未收录或失败时不阻断主流程）
    if [[ "$PLAYER_BACKEND" == "mpv" ]] && ! find_mpv_mpris_plugin >/dev/null 2>&1; then
        echo -e "\033[1;34m[$(date '+%H:%M:%S')] 正在尝试安装可选桌面媒体控制插件: mpv-mpris ...\033[0m"
        if ! $sudo_cmd "$pkg_mgr" install -y mpv-mpris >/dev/null 2>&1; then
            echo -e "\033[1;33m[$(date '+%H:%M:%S')] 提示: 当前软件源未提供或未能安装 mpv-mpris，将禁用 MPRIS 媒体卡片（不影响正常播放）。\033[0m"
        fi
    fi

    # 安装完成校验
    local still_missing=()
    ! command -v curl >/dev/null 2>&1 && still_missing+=("curl")
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        ! command -v cvlc >/dev/null 2>&1 && ! command -v vlc >/dev/null 2>&1 && still_missing+=("vlc")
    else
        ! command -v mpv >/dev/null 2>&1 && still_missing+=("mpv")
    fi
    ! command -v socat >/dev/null 2>&1 && ! command -v nc >/dev/null 2>&1 && still_missing+=("socat")
    detect_json_tool
    [[ -z "$JSON_TOOL" ]] && still_missing+=("jq")

    if [[ ${#still_missing[@]} -gt 0 ]]; then
        echo -e "\n\033[1;31m[错误] 自动安装未能成功就绪以下工具: ${still_missing[*]}\033[0m"
        echo -e "\033[1;33m请检查网络连接、软件源或手动安装后再次尝试。\033[0m\n"
        exit 1
    fi

    echo -e "\033[1;32m[$(date '+%H:%M:%S')] 依赖安装完成，临时特权已释放，即将以普通用户进入播放流程...\033[0m"
    sleep 1
}

# ----------------- 2. 全局清理钩子 (彻底防残留) -----------------
CLEANED_UP=0
cleanup() {
    local rc="${1:-$?}"
    [[ "$CLEANED_UP" -eq 1 ]] && exit "$rc"
    CLEANED_UP=1
    trap - INT TERM HUP EXIT

    if [[ -z "$PLAYER_PID" && -z "$CURL_PID" && ! -S "$VLC_SOCK" && ! -S "$MPV_SOCK" ]]; then
        rm -f "$FIFO_PATH" "$VLC_SOCK" "$MPV_SOCK" "$LOG_FILE" "$PLAYER_LOG" "$STATUS_FILE" "${STATUS_FILE}.tmp" "$STATUS_RAW" "${STATUS_RAW}.tmp" "$CHANNELS_RAW" "$STATIONS_RAW" "$ANNOUNCEMENTS_RAW" "$TOUHOUDB_RAW" 2>/dev/null
        tput cnorm 2>/dev/null
        exit "$rc"
    fi

    echo -e "\n\n\033[1;33m[$(date '+%H:%M:%S')] 正在停止播放并彻底回收资源...\033[0m"

    # 1. 终止状态拉取轮询守护进程
    if [[ -n "$STATUS_FETCHER_PID" ]] && kill -0 "$STATUS_FETCHER_PID" 2>/dev/null; then
        kill -TERM "$STATUS_FETCHER_PID" 2>/dev/null
        wait "$STATUS_FETCHER_PID" 2>/dev/null
    fi

    # 2. 杀死后台 curl 守护进程及子进程
    if [[ -n "$CURL_PID" ]] && kill -0 "$CURL_PID" 2>/dev/null; then
        pkill -P "$CURL_PID" 2>/dev/null
        kill -9 "$CURL_PID" 2>/dev/null
    fi

    # 3. 杀死后台播放进程 (VLC / mpv)
    if [[ -n "$PLAYER_PID" ]] && kill -0 "$PLAYER_PID" 2>/dev/null; then
        if [[ -n "$PLAYER_SOCK" && -S "$PLAYER_SOCK" ]]; then
            player_quit
            sleep 0.1
        fi
        kill -9 "$PLAYER_PID" 2>/dev/null
    fi

    # 4. 关闭文件描述符 3 (释放写端)
    exec 3>&- 2>/dev/null

    # 5. 清理管道文件、套接字、状态缓存与临时日志
    rm -f "$FIFO_PATH" "$VLC_SOCK" "$MPV_SOCK" "$LOG_FILE" "$PLAYER_LOG" "$STATUS_FILE" "${STATUS_FILE}.tmp" "$STATUS_RAW" "${STATUS_RAW}.tmp" "$CHANNELS_RAW" "$STATIONS_RAW" "$ANNOUNCEMENTS_RAW" "$TOUHOUDB_RAW" 2>/dev/null

    # 6. 恢复终端光标
    tput cnorm 2>/dev/null

    echo -e "\033[1;32m[$(date '+%H:%M:%S')] 进程、套接字与管道已全部清理完毕，安全退出。\033[0m"
    exit "$rc"
}
trap 'cleanup 0' INT TERM HUP
trap 'cleanup $?' EXIT

# 执行依赖检测与安装
check_dependencies

# ----------------- 3. JSON 解析与交互辅助函数 -----------------
read_prompt() {
    local prompt_text="$1"
    local var_name="$2"
    local default_val="${3:-}"
    local input_val=""

    if [ -t 0 ]; then
        read -rp "$prompt_text" input_val
    elif [ -r /dev/tty ] && [ -t 1 ]; then
        read -rp "$prompt_text" input_val < /dev/tty
    else
        input_val="$default_val"
    fi

    printf -v "$var_name" '%s' "$input_val"
}

read_key() {
    local timeout_sec="$1"
    local var_name="$2"
    local pressed=""

    if [ -t 0 ]; then
        if IFS= read -r -s -n 1 -t "$timeout_sec" pressed; then
            printf -v "$var_name" '%s' "$pressed"
            return 0
        fi
    elif [ -r /dev/tty ]; then
        if IFS= read -r -s -n 1 -t "$timeout_sec" pressed < /dev/tty; then
            printf -v "$var_name" '%s' "$pressed"
            return 0
        fi
    else
        sleep "$timeout_sec"
    fi

    printf -v "$var_name" '%s' ""
    return 1
}

parse_status_json() {
    local raw_file="$1"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -r '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ");
            [
                ((.current.artist // "") | if . == "" then "未知艺术家" else . end | clean),
                ((.current.title // "") | if . == "" then "未知曲目" else . end | clean),
                (.current.startedAtMs // 0 | tostring),
                (.current.durationSec // 0 | tostring),
                (.totals.listeners // 0 | tostring),
                ((.previous.artist // "") | clean),
                ((.previous.title // "") | clean)
            ] | join("\u001f")
        ' "$raw_file" 2>/dev/null
    else
        python3 - "$raw_file" << 'EOF' 2>/dev/null
import json, sys

def clean(v):
    return " ".join(str(v).replace("\x1f", " ").replace("\t", " ").splitlines())

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    cur = d.get("current") or {}
    prev = d.get("previous") or {}
    totals = d.get("totals") or {}
    artist = clean(cur.get("artist") or "") or "未知艺术家"
    title = clean(cur.get("title") or "") or "未知曲目"
    started = cur.get("startedAtMs") or 0
    dur = cur.get("durationSec") or 0
    listeners = totals.get("listeners")
    if listeners is None:
        listeners = 0
    prev_artist = clean(prev.get("artist") or "")
    prev_title = clean(prev.get("title") or "")
    print("\x1f".join([artist, title, str(started), str(dur), str(listeners), prev_artist, prev_title]))
except Exception:
    pass
EOF
    fi
}

build_feedback_json() {
    local fb_type="$1"
    local fb_contact="$2"
    local fb_msg="$3"
    local track_json="${4:-}"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        if [[ -n "$track_json" ]] && printf '%s' "$track_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            jq -nc --arg t "$fb_type" --arg c "$fb_contact" --arg m "$fb_msg" --argjson tr "$track_json" \
                '{type: $t, contact: $c, message: $m, pageUrl: "thmr-cli-linux", track: $tr}' 2>/dev/null
        else
            jq -nc --arg t "$fb_type" --arg c "$fb_contact" --arg m "$fb_msg" \
                '{type: $t, contact: $c, message: $m, pageUrl: "thmr-cli-linux"}' 2>/dev/null
        fi
    else
        python3 - "$fb_type" "$fb_contact" "$fb_msg" "$track_json" << 'EOF' 2>/dev/null
import json, sys
payload = {
    "type": sys.argv[1],
    "contact": sys.argv[2],
    "message": sys.argv[3],
    "pageUrl": "thmr-cli-linux"
}
if len(sys.argv) > 4 and sys.argv[4]:
    try:
        tr = json.loads(sys.argv[4])
        if isinstance(tr, dict):
            payload["track"] = tr
    except Exception:
        pass
print(json.dumps(payload, ensure_ascii=False))
EOF
    fi
}

extract_track_snapshot() {
    local raw_file="$1"
    [[ -f "$raw_file" && -s "$raw_file" ]] || return 1
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -r '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ") | gsub("^ +| +$"; "");
            .current as $c |
            if ($c | type) == "object" and (($c.title // "") | clean) != "" then
                [
                    (($c.artist // "") | clean),
                    (($c.title // "") | clean),
                    ((($c.durationSec // 0) | tonumber? // 0 | floor) | tostring),
                    (($c.trackId // "") | clean),
                    ({
                        trackId: $c.trackId,
                        title: $c.title,
                        artist: $c.artist,
                        relativePath: $c.relativePath,
                        startedAtMs: $c.startedAtMs,
                        expectedEndMs: $c.expectedEndMs,
                        positionSec: $c.positionSec,
                        durationSec: $c.durationSec
                    } | with_entries(select(.value != null and .value != "")) | tojson)
                ] | join("\u001f")
            else
                empty
            end
        ' "$raw_file" 2>/dev/null
    else
        python3 - "$raw_file" << 'EOF' 2>/dev/null
import json, re, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    c = d.get("current") or {}
    if not isinstance(c, dict):
        sys.exit(0)
    clean = lambda s: re.sub(r"[\r\n\t\x1f]+", " ", str(s)).strip()
    title = clean(c.get("title") or "")
    if not title:
        sys.exit(0)
    artist = clean(c.get("artist") or "")
    try:
        dur = int(float(c.get("durationSec") or 0))
    except Exception:
        dur = 0
    track_id = clean(c.get("trackId") or "")
    snap = {}
    for k in ("trackId", "title", "artist", "relativePath", "startedAtMs", "expectedEndMs", "positionSec", "durationSec"):
        v = c.get(k)
        if v is not None and v != "":
            snap[k] = v
    print("\x1f".join([artist, title, str(dur), track_id, json.dumps(snap, ensure_ascii=False, separators=(",", ":"))]))
except Exception:
    pass
EOF
    fi
}

parse_touhoudb_songs_json() {
    local json_file="$1"
    [[ -f "$json_file" && -s "$json_file" ]] || return 1
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -r '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ") | gsub("^ +| +$"; "");
            (.items // []) as $items |
            ($items | length) as $shown |
            (((.totalCount // 0) | tonumber? // 0 | floor) as $tc | if $tc > $shown then $tc else $shown end) as $total |
            (["META", ($total | tostring), ($shown | tostring)] | join("\u001f")),
            ($items[] | [
                "ITEM",
                ((.id // "") | clean),
                ((.name // .defaultName // "未知曲目") | clean),
                ((.artistString // "未知作者") | clean),
                ((.songType // "Unspecified") | clean),
                (((.lengthSeconds // 0) | tonumber? // 0 | floor) | tostring)
            ] | join("\u001f"))
        ' "$json_file" 2>/dev/null
    else
        python3 - "$json_file" << 'EOF' 2>/dev/null
import json, re, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    clean = lambda s: re.sub(r"[\r\n\t\x1f]+", " ", str(s)).strip()
    items = d.get("items") or []
    if not isinstance(items, list):
        items = []
    shown = len(items)
    try:
        total = int(d.get("totalCount") or 0)
    except Exception:
        total = 0
    if total < shown:
        total = shown
    print("\x1f".join(["META", str(total), str(shown)]))
    for it in items:
        if not isinstance(it, dict):
            continue
        try:
            length_s = int(float(it.get("lengthSeconds") or 0))
        except Exception:
            length_s = 0
        print("\x1f".join([
            "ITEM",
            clean(it.get("id") or ""),
            clean(it.get("name") or it.get("defaultName") or "未知曲目"),
            clean(it.get("artistString") or "未知作者"),
            clean(it.get("songType") or "Unspecified"),
            str(length_s)
        ]))
except Exception:
    sys.exit(1)
EOF
    fi
}

parse_feedback_json() {
    local resp="$1"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        local parsed
        parsed=$(printf '%s' "$resp" | jq -r '
            if .ok then
                ["OK", (.feedbackId // ""), ((.feedbackCountForTrack // 1) | tostring), ((.autoSkipThreshold // 5) | tostring), (if .autoSkipRequested then "1" else "0" end)] | join("\u001f")
            else
                ["ERR", (.error // "未知错误")] | join("\u001f")
            end
        ' 2>/dev/null)
        if [[ -n "$parsed" ]]; then
            printf '%s\n' "$parsed"
        else
            printf 'ERR\x1f解析响应失败\n'
        fi
    else
        python3 - "$resp" << 'EOF' 2>/dev/null
import json, sys
try:
    d = json.loads(sys.argv[1])
    if d.get("ok"):
        print("\x1f".join([
            "OK",
            str(d.get("feedbackId") or ""),
            str(d.get("feedbackCountForTrack") or 1),
            str(d.get("autoSkipThreshold") or 5),
            "1" if d.get("autoSkipRequested") else "0"
        ]))
    else:
        print("\x1f".join(["ERR", str(d.get("error") or "未知错误")]))
except Exception:
    print("ERR\x1f解析响应失败")
EOF
    fi
}

parse_channels_and_stations() {
    local ch_file="$1"
    local st_file="$2"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -e 'type == "array"' "$ch_file" >/dev/null 2>&1 || printf '[]' > "$ch_file"
        jq -e 'type == "array"' "$st_file" >/dev/null 2>&1 || printf '[]' > "$st_file"
        jq -rn --slurpfile ch "$ch_file" --slurpfile st "$st_file" '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ");
            ($ch[0] | if type == "array" then . else [] end) as $channels |
            ($st[0] | if type == "array" then . else [] end) as $stations |
            (reduce $stations[] as $s ({}; if ($s.id // "") != "" then .[$s.id] = $s else . end)) as $stmap |
            ([ $channels[] | select(.enabled == true and (.categorize // "") != "") ]) as $enabled_ch |
            if ($enabled_ch | length) > 0 then
                $enabled_ch[] |
                (.categorize | tostring) as $id |
                ($stmap[$id] // {}) as $s |
                [
                    ($id | clean),
                    ((.name // $s.name // $id) | clean),
                    (if $s.trackCount != null then ($s.trackCount | tostring) else "" end),
                    (if $s.listeners != null then ($s.listeners | tostring) else "" end)
                ] | join("\u001f")
            else
                $stations[] |
                select(.enabled == true and .publicEnabled != false and (.id // "") != "") |
                [
                    (.id | clean),
                    ((.name // .id) | clean),
                    (if .trackCount != null then (.trackCount | tostring) else "" end),
                    (if .listeners != null then (.listeners | tostring) else "" end)
                ] | join("\u001f")
            end
        ' 2>/dev/null
    else
        python3 - "$ch_file" "$st_file" << 'EOF' 2>/dev/null
import json, sys

def clean(v):
    return " ".join(str(v).replace("\x1f", " ").replace("\t", " ").splitlines())

def load_list(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, list) else []
    except Exception:
        return []

channels = load_list(sys.argv[1])
stations = load_list(sys.argv[2])
stmap = {str(s["id"]): s for s in stations if isinstance(s, dict) and s.get("id")}

enabled_ch = [c for c in channels if isinstance(c, dict) and c.get("enabled") is True and c.get("categorize")]
if enabled_ch:
    for c in enabled_ch:
        cid = str(c["categorize"])
        s = stmap.get(cid) or {}
        name = clean(c.get("name") or s.get("name") or cid)
        tc = "" if s.get("trackCount") is None else str(s["trackCount"])
        ls = "" if s.get("listeners") is None else str(s["listeners"])
        print("\x1f".join([clean(cid), name, tc, ls]))
else:
    for s in stations:
        if isinstance(s, dict) and s.get("enabled") is True and s.get("publicEnabled") is not False and s.get("id"):
            sid = str(s["id"])
            name = clean(s.get("name") or sid)
            tc = "" if s.get("trackCount") is None else str(s["trackCount"])
            ls = "" if s.get("listeners") is None else str(s["listeners"])
            print("\x1f".join([clean(sid), name, tc, ls]))
EOF
    fi
}

parse_station_bitrates() {
    local st_file="$1"
    local target_id="$2"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -e 'type == "array"' "$st_file" >/dev/null 2>&1 || return 1
        jq -r --arg sid "$target_id" '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ");
            (first(.[] | select(.id == $sid)) // empty) |
            (.bitrates // []) |
            [ .[] | select(.enabled != false and (.id // "") != "") ] |
            sort_by(-(.bitrateKbps // 0)) |
            .[] |
            [(.id | clean), ((.bitrateKbps // 0) | tostring)] | join("\u001f")
        ' "$st_file" 2>/dev/null
    else
        python3 - "$st_file" "$target_id" << 'EOF' 2>/dev/null
import json, sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        stations = json.load(f)
    if not isinstance(stations, list):
        sys.exit(1)
    sid = sys.argv[2]
    target = next((s for s in stations if isinstance(s, dict) and s.get("id") == sid), None)
    if not target:
        sys.exit(0)
    bitrates = [b for b in (target.get("bitrates") or []) if isinstance(b, dict) and b.get("enabled", True) is not False and b.get("id")]
    bitrates.sort(key=lambda b: -(b.get("bitrateKbps") or 0))
    for b in bitrates:
        bid = str(b["id"]).replace("\x1f", " ").strip()
        kbps = str(b.get("bitrateKbps") or 0)
        print(f"{bid}\x1f{kbps}")
except Exception:
    pass
EOF
    fi
}

is_station_stream_auth_enabled() {
    local st_file="$1"
    local target_id="$2"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -rn --slurpfile st "$st_file" --arg sid "$target_id" '
            ($st[0] | if type == "array" then . else [] end) |
            (first(.[] | select(.id == $sid)) // {}) |
            if .streamAuthEnabled == true then "1" else "0" end
        ' 2>/dev/null || echo "0"
    else
        python3 - "$st_file" "$target_id" << 'EOF' 2>/dev/null || echo "0"
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        stations = json.load(f)
    if not isinstance(stations, list):
        print("0")
        sys.exit(0)
    target = next((s for s in stations if isinstance(s, dict) and s.get("id") == sys.argv[2]), {})
    print("1" if target.get("streamAuthEnabled") is True else "0")
except Exception:
    print("0")
EOF
    fi
}

parse_announcements_json() {
    local ann_file="$1"
    [[ ! -s "$ann_file" ]] && return 0
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -r '
            def clean: tostring | gsub("[\t\r\n\u001f]+"; " ") | gsub("\\*\\*|__|`"; "") | gsub("\\[(?<label>[^\\]]+)\\]\\((?<url>[^)]+)\\)"; "\(.label) (\(.url))") | sub("^ +"; "") | sub(" +$"; "");
            if type != "object" then empty else
                (["header", "popup", "marquee"][] as $slot |
                .[$slot] | select(type == "object") |
                ((.title // "") | clean) as $t |
                ((.message // "") | clean) as $m |
                select($m != "") |
                [$slot, $t, $m] | join("\u001f"))
            end
        ' "$ann_file" 2>/dev/null
    else
        python3 - "$ann_file" << 'EOF' 2>/dev/null
import json, re, sys

def clean(v):
    s = " ".join(str(v or "").replace("\x1f", " ").replace("\t", " ").splitlines()).strip()
    s = s.replace("**", "").replace("__", "").replace("`", "")
    s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r"\1 (\2)", s)
    return s.strip()

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    if not isinstance(d, dict):
        sys.exit(0)
    for slot in ("header", "popup", "marquee"):
        item = d.get(slot)
        if not isinstance(item, dict):
            continue
        title = clean(item.get("title") or "")
        msg = clean(item.get("message") or "")
        if msg:
            print("\x1f".join([slot, title, msg]))
except Exception:
    pass
EOF
    fi
}

build_url_with_token() {
    local base_url="$1"
    local token="$2"
    if [[ -z "$token" ]]; then
        echo "$base_url"
        return 0
    fi
    local encoded=""
    if [[ "$JSON_TOOL" == "jq" ]]; then
        encoded=$(jq -rn --arg t "$token" '$t | @uri' 2>/dev/null)
    else
        encoded=$(python3 -c 'import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$token" 2>/dev/null)
    fi
    if [[ -n "$encoded" ]]; then
        echo "${base_url}?token=${encoded}"
    else
        echo "${base_url}?token=${token}"
    fi
}

probe_stream_http_code() {
    local url="$1"
    local hdr_file
    hdr_file=$(mktemp /tmp/thmr_hdr.XXXXXX)
    curl -sS -L -D "$hdr_file" --connect-timeout 3 --max-time 2 $IP_FLAG "${CURL_CDN_ARGS[@]}" "$url" 2>/dev/null | head -c 1 >/dev/null || true
    local code
    code=$(awk '/^HTTP\//{c=$2} END{print c+0}' "$hdr_file" 2>/dev/null)
    rm -f "$hdr_file"
    echo "${code:-0}"
}

parse_custom_cdn_target() {
    local raw="$1"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    raw="${raw#https://}"
    raw="${raw#http://}"
    raw="${raw%%/*}"

    [[ -z "$raw" ]] && return 1
    [[ "$raw" =~ [[:space:]] ]] && return 1

    local host="" port="443"
    if [[ "$raw" =~ ^\[([0-9A-Fa-f:.]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$raw" =~ ^\[([0-9A-Fa-f:.]+)\]$ ]]; then
        host="[${BASH_REMATCH[1]}]"
    elif [[ "$raw" == *:*:* ]]; then
        [[ "$raw" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
        host="[$raw]"
    elif [[ "$raw" =~ ^([^:]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    elif [[ "$raw" != *:* ]]; then
        host="$raw"
    else
        return 1
    fi

    [[ -z "$host" ]] && return 1
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 || "$port" -gt 65535 ]]; then
        return 1
    fi

    printf '%s\x1f%s\n' "$host" "$port"
}

apply_custom_cdn_target() {
    local input="$1"
    local target_host="${2:-${SOURCE_HOSTNAME:-esa.radio.yunmoan.cn}}"
    local parsed="" cdn_host="" cdn_port=""
    parsed=$(parse_custom_cdn_target "$input") || return 1
    IFS=$'\x1f' read -r cdn_host cdn_port <<< "$parsed"
    CURL_CDN_ARGS=("--connect-to" "${target_host}:443:${cdn_host}:${cdn_port}")
    if [[ "$cdn_port" == "443" ]]; then
        CUSTOM_CDN_DISPLAY="$cdn_host"
    else
        CUSTOM_CDN_DISPLAY="${cdn_host}:${cdn_port}"
    fi
    ESA_CDN_DISPLAY="$CUSTOM_CDN_DISPLAY"
    return 0
}

resolve_stream_url() {
    local live_base="${SOURCE_HOST}/live/${STATION_ID}/${PROFILE_ID}"
    local radio_base="${SOURCE_HOST}/radio/${STATION_ID}/${PROFILE_ID}"
    local live_url radio_url code
    live_url=$(build_url_with_token "$live_base" "$THMR_STREAM_TOKEN")
    radio_url=$(build_url_with_token "$radio_base" "$THMR_STREAM_TOKEN")

    code=$(probe_stream_http_code "$live_url")
    if [[ "$code" == "401" || "$code" == "403" ]]; then
        echo -e "\n\033[1;31m[错误] 频道 ${STATION_ID} 播放鉴权失败 (HTTP ${code})！\033[0m" >&2
        echo -e "\033[1;33m请检查环境变量 THMR_STREAM_TOKEN 是否设置且有效。\033[0m" >&2
        exit 1
    elif [[ "$code" == "404" ]]; then
        code=$(probe_stream_http_code "$radio_url")
        if [[ "$code" == "401" || "$code" == "403" ]]; then
            echo -e "\n\033[1;31m[错误] 频道 ${STATION_ID} 播放鉴权失败 (HTTP ${code})！\033[0m" >&2
            echo -e "\033[1;33m请检查环境变量 THMR_STREAM_TOKEN 是否设置且有效。\033[0m" >&2
            exit 1
        fi
        STREAM_URL="$radio_url"
    else
        STREAM_URL="$live_url"
    fi
}

resolve_ip_flag() {
    case "$1" in
        1)
            IP_FLAG="-4"
            IP_NAME="IPv4 Only"
            ;;
        2)
            IP_FLAG="-6"
            IP_NAME="IPv6 Only"
            ;;
        *)
            IP_FLAG=""
            IP_NAME="Dual-Stack (Auto)"
            ;;
    esac
}

# ----------------- 4. 启动前交互式配置 (动态频道、音频源、动态码率 & IP协议) -----------------
CHANNEL_CHOICE=""
SOURCE_CHOICE=""
BITRATE_CHOICE=""
USER_CHOICE=""
IP_FLAG=""
IP_NAME="Dual-Stack (Auto)"

# 参数兼容：支持 5 参数、4 参数、3 参数、2 参数或无参数交互
if [[ $# -ge 5 ]]; then
    CHANNEL_CHOICE="$1"
    SOURCE_CHOICE="$2"
    BITRATE_CHOICE="$3"
    USER_CHOICE="$4"
    THMR_CDN_ADDR="$5"
    resolve_ip_flag "$USER_CHOICE"
elif [[ $# -ge 4 ]]; then
    CHANNEL_CHOICE="$1"
    SOURCE_CHOICE="$2"
    BITRATE_CHOICE="$3"
    USER_CHOICE="$4"
    resolve_ip_flag "$USER_CHOICE"
elif [[ $# -eq 3 ]]; then
    CHANNEL_CHOICE="$1"
    SOURCE_CHOICE="$2"
    BITRATE_CHOICE=1
    USER_CHOICE="$3"
    resolve_ip_flag "$USER_CHOICE"
elif [[ $# -eq 2 ]]; then
    CHANNEL_CHOICE=1
    SOURCE_CHOICE="$1"
    BITRATE_CHOICE=1
    USER_CHOICE="$2"
    resolve_ip_flag "$USER_CHOICE"
fi

# 并发拉取最新频道与站点摘要 (超时 4 秒，失败自动兜底)
CHANNEL_IDS=()
CHANNEL_NAMES=()
CHANNEL_TRACKS=()
CHANNEL_LISTENERS=()
CHANNELS_FROM_FALLBACK=0

fetch_channels() {
    curl -f -sS --connect-timeout 5 --max-time 10 $IP_FLAG "$API_CHANNELS_URL" </dev/null > "$CHANNELS_RAW" 2>/dev/null &
    local pid_ch=$!
    curl -f -sS --connect-timeout 5 --max-time 10 $IP_FLAG "$API_STATIONS_URL" </dev/null > "$STATIONS_RAW" 2>/dev/null &
    local pid_st=$!
    curl -f -sS --connect-timeout 5 --max-time 10 $IP_FLAG "$API_ANNOUNCEMENTS_URL" </dev/null > "$ANNOUNCEMENTS_RAW" 2>/dev/null &
    local pid_ann=$!
    wait "$pid_ch" 2>/dev/null
    wait "$pid_st" 2>/dev/null
    wait "$pid_ann" 2>/dev/null

    local lines
    lines=$(parse_channels_and_stations "$CHANNELS_RAW" "$STATIONS_RAW")
    if [[ -n "$lines" ]]; then
        while IFS=$'\x1f' read -r cid cname ctracks clisteners; do
            [[ -z "$cid" ]] && continue
            CHANNEL_IDS+=("$cid")
            CHANNEL_NAMES+=("$cname")
            CHANNEL_TRACKS+=("$ctracks")
            CHANNEL_LISTENERS+=("$clisteners")
        done <<< "$lines"
    fi

    if [[ ${#CHANNEL_IDS[@]} -eq 0 ]]; then
        CHANNELS_FROM_FALLBACK=1
        CHANNEL_IDS=("touhou" "touhou-curated")
        CHANNEL_NAMES=("东方综合频道" "东方综合精选频道")
        CHANNEL_TRACKS=("" "")
        CHANNEL_LISTENERS=("" "")
    fi
}

if [[ -z "$CHANNEL_CHOICE" ]]; then
    clear
    echo "=================================================="
    echo "       THMR东方网络电台流媒体播放端 (Linux版)     "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    echo -e "\033[1;34m正在从服务端获取最新频道列表...\033[0m"
fi

fetch_channels

if [[ -z "$CHANNEL_CHOICE" ]]; then
    clear
    echo "=================================================="
    echo "       THMR东方网络电台流媒体播放端 (Linux版)     "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    if [[ $CHANNELS_FROM_FALLBACK -eq 1 ]]; then
        echo -e "\033[1;33m[提示] 无法拉取在线频道列表，已使用本地默认频道。\033[0m"
    fi
    ann_lines=$(parse_announcements_json "$ANNOUNCEMENTS_RAW")
    if [[ -n "$ann_lines" ]]; then
        while IFS=$'\x1f' read -r _slot ann_title ann_msg; do
            [[ -z "$ann_msg" ]] && continue
            if [[ -n "$ann_title" ]]; then
                echo -e "\033[1;36m[公告] ${ann_title}: ${ann_msg}\033[0m"
            else
                echo -e "\033[1;36m[公告] ${ann_msg}\033[0m"
            fi
        done <<< "$ann_lines"
        echo "--------------------------------------------------"
    fi
    echo "步骤 1/4：请选择播放电台频道："
    for ((i = 0; i < ${#CHANNEL_IDS[@]}; i++)); do
        local_idx=$((i + 1))
        local_meta=""
        if [[ -n "${CHANNEL_TRACKS[i]}" && -n "${CHANNEL_LISTENERS[i]}" ]]; then
            local_meta=" [${CHANNEL_TRACKS[i]} 首 · 🎧 ${CHANNEL_LISTENERS[i]}人]"
        elif [[ -n "${CHANNEL_TRACKS[i]}" ]]; then
            local_meta=" [${CHANNEL_TRACKS[i]} 首]"
        elif [[ -n "${CHANNEL_LISTENERS[i]}" ]]; then
            local_meta=" [🎧 ${CHANNEL_LISTENERS[i]}人]"
        else
            local_meta=" (${CHANNEL_IDS[i]})"
        fi
        echo "  ${local_idx}) ${CHANNEL_NAMES[i]}${local_meta}"
    done
    echo "--------------------------------------------------"

    read_prompt "请输入选项 [1-${#CHANNEL_IDS[@]}，直接回车默认选 1]: " CHANNEL_CHOICE 1
fi

SELECTED_CH_IDX=0
if [[ -n "$CHANNEL_CHOICE" ]]; then
    if [[ "$CHANNEL_CHOICE" =~ ^[0-9]+$ ]] && [[ "$CHANNEL_CHOICE" -ge 1 && "$CHANNEL_CHOICE" -le ${#CHANNEL_IDS[@]} ]]; then
        SELECTED_CH_IDX=$((CHANNEL_CHOICE - 1))
    else
        matched_ch=0
        for ((i = 0; i < ${#CHANNEL_IDS[@]}; i++)); do
            if [[ "${CHANNEL_IDS[i]}" == "$CHANNEL_CHOICE" ]]; then
                SELECTED_CH_IDX=$i
                matched_ch=1
                break
            fi
        done
        if [[ $matched_ch -eq 0 ]]; then
            echo -e "\033[1;33m[提示] 未匹配到频道 \"$CHANNEL_CHOICE\"，默认使用第 1 个频道。\033[0m"
            SELECTED_CH_IDX=0
        fi
    fi
fi

STATION_ID="${CHANNEL_IDS[$SELECTED_CH_IDX]}"
STATION_NAME="${CHANNEL_NAMES[$SELECTED_CH_IDX]}"
API_STATUS_URL="${API_BASE}/api/stations/${STATION_ID}/status"

if [[ "$(is_station_stream_auth_enabled "$STATIONS_RAW" "$STATION_ID")" == "1" && -z "$THMR_STREAM_TOKEN" ]]; then
    if [[ -t 0 || -r /dev/tty ]]; then
        echo -e "\n\033[1;33m[提示] 频道 ${STATION_NAME} ($STATION_ID) 已开启流鉴权 (streamAuth)。\033[0m"
        read_prompt "请输入 Stream Token (留空将退出): " THMR_STREAM_TOKEN ""
    fi
    if [[ -z "$THMR_STREAM_TOKEN" ]]; then
        echo -e "\033[1;31m[错误] 频道 ${STATION_ID} 需要流鉴权令牌，请设置 THMR_STREAM_TOKEN 后重试。\033[0m" >&2
        exit 1
    fi
fi

INTERACTIVE_SOURCE_PROMPT=0
if [[ -z "$SOURCE_CHOICE" ]]; then
    INTERACTIVE_SOURCE_PROMPT=1
    echo -e "\n已选定频道: \033[1;35m$STATION_NAME ($STATION_ID)\033[0m"
    echo "--------------------------------------------------"
    echo "步骤 2/4：请选择音频源线路："
    echo "  1) 国内音频源 (radio.zyghit.cn) [低延迟，国内推荐]"
    echo "  2) 国际音频源 (radio.yunmoan.cn) [海外优质节点]"
    echo "  3) 阿里 ESA 节点 (esa.radio.yunmoan.cn) [阿里云 ESA 加速]"
    echo "--------------------------------------------------"

    read_prompt "请输入选项 [1/2/3，直接回车默认选 1]: " SOURCE_CHOICE 1
fi

case "$SOURCE_CHOICE" in
    2|yunmoan|radio.yunmoan.cn)
        SOURCE_HOST="https://radio.yunmoan.cn"
        SOURCE_BASE_NAME="国际音频源"
        ;;
    3|esa|ESA|esa.radio.yunmoan.cn)
        SOURCE_HOST="https://esa.radio.yunmoan.cn"
        SOURCE_BASE_NAME="阿里 ESA 节点"
        ;;
    *)
        SOURCE_HOST="https://radio.zyghit.cn"
        SOURCE_BASE_NAME="国内音频源"
        ;;
esac

SOURCE_HOSTNAME="${SOURCE_HOST#https://}"
SOURCE_NAME="${SOURCE_BASE_NAME} (${SOURCE_HOSTNAME})"
effective_cdn="$THMR_CDN_ADDR"
if [[ -z "$effective_cdn" && "$SOURCE_HOSTNAME" == "esa.radio.yunmoan.cn" ]]; then
    effective_cdn="$THMR_ESA_CDN"
fi

if [[ -n "$effective_cdn" ]]; then
    if apply_custom_cdn_target "$effective_cdn" "$SOURCE_HOSTNAME"; then
        SOURCE_NAME="${SOURCE_BASE_NAME} (${SOURCE_HOSTNAME} → ${CUSTOM_CDN_DISPLAY})"
    else
        echo -e "\n\033[1;31m[错误] 自定义 CDN 地址无效 (${SOURCE_HOSTNAME}): ${effective_cdn}\033[0m" >&2
        exit 1
    fi
elif [[ $INTERACTIVE_SOURCE_PROMPT -eq 1 ]]; then
    echo "--------------------------------------------------"
    echo "已选择 ${SOURCE_BASE_NAME} (${SOURCE_HOSTNAME})，请选择 CDN 解析方式："
    echo "  1) 默认不自定义 (使用系统 DNS 自动解析默认节点 IP)"
    echo "  2) 手动指定特定的 CDN IP (或优选域名，保留 ${SOURCE_HOSTNAME} 的 Host/SNI)"
    echo "--------------------------------------------------"
    cdn_mode=""
    read_prompt "请输入选项 [1/2，直接回车默认选 1]: " cdn_mode 1
    if [[ "$cdn_mode" == "2" ]]; then
        while true; do
            custom_cdn_input=""
            read_prompt "请输入 CDN 节点 IP 或域名 (如 1.2.3.4 / [2408::1]，留空回退系统 DNS): " custom_cdn_input ""
            if [[ -z "$custom_cdn_input" ]]; then
                echo -e "\033[1;33m[提示] 未输入地址，使用系统 DNS 自动解析。\033[0m"
                break
            fi
            if apply_custom_cdn_target "$custom_cdn_input" "$SOURCE_HOSTNAME"; then
                SOURCE_NAME="${SOURCE_BASE_NAME} (${SOURCE_HOSTNAME} → ${CUSTOM_CDN_DISPLAY})"
                break
            else
                echo -e "\033[1;31m[错误] 地址格式无效，请重新输入合法的 IPv4 / IPv6 或域名。\033[0m"
            fi
        done
    fi
fi

PROFILE_IDS=()
PROFILE_NAMES=()
bitrate_lines=$(parse_station_bitrates "$STATIONS_RAW" "$STATION_ID")
if [[ -n "$bitrate_lines" ]]; then
    while IFS=$'\x1f' read -r bid bkbps; do
        [[ -z "$bid" ]] && continue
        PROFILE_IDS+=("$bid")
        if [[ "$bkbps" -ge 256 ]]; then
            PROFILE_NAMES+=("${bkbps} kbps (极高音质)")
        elif [[ "$bkbps" -ge 128 ]]; then
            PROFILE_NAMES+=("${bkbps} kbps (标准音质)")
        elif [[ "$bkbps" -gt 0 ]]; then
            PROFILE_NAMES+=("${bkbps} kbps (轻量弱网)")
        else
            PROFILE_NAMES+=("$bid")
        fi
    done <<< "$bitrate_lines"
fi

if [[ ${#PROFILE_IDS[@]} -eq 0 ]]; then
    PROFILE_IDS=("320k" "128k" "96k")
    PROFILE_NAMES=("320 kbps (极高音质)" "128 kbps (标准音质)" "96 kbps (轻量弱网)")
fi

if [[ -z "$BITRATE_CHOICE" ]]; then
    echo -e "\n已选定音频源: \033[1;32m$SOURCE_NAME\033[0m"
    echo "--------------------------------------------------"
    echo "步骤 3/4：请选择音频码率档案："
    for ((i = 0; i < ${#PROFILE_IDS[@]}; i++)); do
        local_idx=$((i + 1))
        if [[ $i -eq 0 ]]; then
            echo "  ${local_idx}) ${PROFILE_NAMES[i]} [默认推荐]"
        else
            echo "  ${local_idx}) ${PROFILE_NAMES[i]}"
        fi
    done
    echo "--------------------------------------------------"

    read_prompt "请输入选项 [1-${#PROFILE_IDS[@]}，直接回车默认选 1]: " BITRATE_CHOICE 1
fi

SELECTED_BR_IDX=0
if [[ -n "$BITRATE_CHOICE" ]]; then
    if [[ "$BITRATE_CHOICE" =~ ^[0-9]+$ ]] && [[ "$BITRATE_CHOICE" -ge 1 && "$BITRATE_CHOICE" -le ${#PROFILE_IDS[@]} ]]; then
        SELECTED_BR_IDX=$((BITRATE_CHOICE - 1))
    else
        matched_br=0
        for ((i = 0; i < ${#PROFILE_IDS[@]}; i++)); do
            if [[ "${PROFILE_IDS[i]}" == "$BITRATE_CHOICE" ]]; then
                SELECTED_BR_IDX=$i
                matched_br=1
                break
            fi
        done
        if [[ $matched_br -eq 0 ]]; then
            echo -e "\033[1;33m[提示] 未匹配到码率 \"$BITRATE_CHOICE\"，默认使用第 1 个档位。\033[0m"
            SELECTED_BR_IDX=0
        fi
    fi
fi

PROFILE_ID="${PROFILE_IDS[$SELECTED_BR_IDX]}"
PROFILE_NAME="${PROFILE_NAMES[$SELECTED_BR_IDX]}"

if [[ -z "$USER_CHOICE" ]]; then
    echo -e "\n已选定音质: \033[1;33m$PROFILE_NAME\033[0m"
    echo "--------------------------------------------------"
    echo "步骤 4/4：请选择拉流的网络协议："
    echo "  1) 强制 IPv4 (-4)"
    echo "  2) 强制 IPv6 (-6)"
    echo "  3) 自动双栈 (由系统调度)"
    echo "--------------------------------------------------"

    read_prompt "请输入选项 [1/2/3，直接回车默认选 3]: " USER_CHOICE 3
fi

resolve_ip_flag "$USER_CHOICE"
resolve_stream_url

if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
    VLC_BIN=cvlc
    command -v cvlc >/dev/null 2>&1 || VLC_BIN=vlc
    PLAYER_SOCK="$VLC_SOCK"
else
    PLAYER_SOCK="$MPV_SOCK"
fi

render_main_header() {
    clear
    echo "=================================================="
    echo "       THMR东方网络电台流媒体播放端 (Linux版)     "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    echo -e "  频道: \033[1;35m$STATION_NAME ($STATION_ID)\033[0m"
    echo -e "  音质: \033[1;33m$PROFILE_NAME\033[0m"
    echo -e "  线路: \033[1;32m$SOURCE_NAME\033[0m | 模式: \033[1;32m$IP_NAME\033[0m"
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        echo -e "  引擎: \033[1;36mVLC 无头解码 ($VLC_BIN)\033[0m"
    else
        echo -e "  引擎: \033[1;36mmpv 无头解码 (mpv)\033[0m"
    fi
    if [[ -n "$MPRIS_PLAYER" ]]; then
        echo -e "  媒体: \033[1;32mMPRIS 已启用\033[0m (playerctl --player=${MPRIS_PLAYER} play-pause)"
    fi
    echo "=================================================="
    echo "操作提示："
    echo "  [+] / [=] 增加音量    [-] / [_] 降低音量"
    echo "  [Space] / [p] 暂停/播放  [m] 静音切换"
    echo "  [h] 上一曲/历史查询    [f] / [r] 曲目反馈"
    echo "  [t] TouhouDB 查验      [q] 退出播放  [Ctrl+C] 强制退出"
    echo "=================================================="
    echo ""
    tput civis 2>/dev/null
}

render_main_header

# ----------------- 5. 初始化管道与拉流守护进程 -----------------
rm -f "$FIFO_PATH" "$VLC_SOCK" "$MPV_SOCK"
mkfifo "$FIFO_PATH"
# 锁定描述符 3 读写端，屏蔽 EOF，防止断流或切歌导致 VLC 退出
exec 3<> "$FIFO_PATH"

echo -ne "\r\033[K\033[1;34m[$(date '+%H:%M:%S')] 正在通过 curl 连接音频流...\033[0m"

curl_fetcher() {
    local retry_delay=2
    local fail_count=0
    while true; do
        local start_time=$(date +%s)

        # 启动 curl 拉流（-f 避免将 5xx/4xx 错误页写入管道；--speed-limit/--speed-time 检测假死断流）
        curl -f -sS -L -N --connect-timeout 10 --speed-limit 1 --speed-time 15 $IP_FLAG "${CURL_CDN_ARGS[@]}" "$STREAM_URL" >&3 2>>"$LOG_FILE"
        local exit_code=$?

        # 若收到退出信号则退出守护循环
        [[ $exit_code -eq 130 || $exit_code -eq 143 || $exit_code -eq 137 ]] && break

        local end_time=$(date +%s)
        local duration=$((end_time - start_time))

        # 正常播放超过 10 秒后断流，重置连续失败计数
        if [[ $duration -ge 10 ]]; then
            fail_count=0
        else
            ((fail_count++))
        fi

        # 连续快速失败达到 5 次，判定为网络不可达或地址失效，停止重试
        if [[ $fail_count -ge 5 ]]; then
            echo -e "\n[$(date '+%H:%M:%S')] 连续拉流失败达到上限，停止重连。" >> "$LOG_FILE"
            break
        fi

        echo -e "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] 网络中断，${retry_delay}秒后尝试自动重连 (连续失败: ${fail_count}/5)...\033[0m" >&2
        sleep "$retry_delay"
        echo -e "\r\033[K\033[1;34m[$(date '+%H:%M:%S')] 正在重新连接音频流...\033[0m" >&2
    done
}

curl_fetcher </dev/null &
CURL_PID=$!

# ----------------- 6. 启动播放引擎并挂载 UNIX 控制套接字与可选 MPRIS -----------------
dbus_session_available() {
    command -v dbus-send >/dev/null 2>&1 &&
    dbus-send --session --print-reply --reply-timeout=1000 \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.ListNames >/dev/null 2>&1
}

detect_mpris_player() {
    local pid="$1"
    local backend="$2"
    local i name owner names_out line
    local candidates=()

    for ((i = 0; i < 30; i++)); do
        if [[ "$backend" == "vlc" ]]; then
            candidates=(org.mpris.MediaPlayer2.vlc "org.mpris.MediaPlayer2.vlc.instance${pid}")
        else
            candidates=(org.mpris.MediaPlayer2.mpv "org.mpris.MediaPlayer2.mpv.instance${pid}")
            names_out=$(dbus-send --session --print-reply --reply-timeout=1000 \
                --dest=org.freedesktop.DBus /org/freedesktop/DBus \
                org.freedesktop.DBus.ListNames 2>/dev/null)
            while IFS= read -r line; do
                if [[ "$line" =~ \"(org\.mpris\.MediaPlayer2\.mpv[^\"]*)\" ]]; then
                    local matched="${BASH_REMATCH[1]}"
                    if [[ "$matched" != "org.mpris.MediaPlayer2.mpv" && "$matched" != "org.mpris.MediaPlayer2.mpv.instance${pid}" ]]; then
                        candidates+=("$matched")
                    fi
                fi
            done <<< "$names_out"
        fi

        for name in "${candidates[@]}"; do
            owner=$(dbus-send --session --print-reply --reply-timeout=1000 \
                --dest=org.freedesktop.DBus /org/freedesktop/DBus \
                org.freedesktop.DBus.GetConnectionUnixProcessID string:"$name" 2>/dev/null)
            if [[ "$owner" == *"uint32 $pid" ]]; then
                MPRIS_PLAYER="${name#org.mpris.MediaPlayer2.}"
                return 0
            fi
        done

        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    return 1
}

# MPRIS 使用当前用户的会话总线；缺少工具、插件/模块或总线时显式关闭
ENABLE_MPRIS=0
VLC_MPRIS_ARGS=("--no-dbus")
MPV_MPRIS_ARGS=()
if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
    if dbus_session_available &&
       "$VLC_BIN" --list 2>/dev/null | grep -q '^[[:space:]]*dbus[[:space:]]'; then
        ENABLE_MPRIS=1
        # VLC 在 Linux 下默认会自动加载一次 dbus 模块，切勿再传 --control dbus 或 oldrc:dbus，否则会导致注册两份 MPRIS 服务
        VLC_MPRIS_ARGS=()
    fi
else
    if dbus_session_available; then
        MPV_MPRIS_SO=$(find_mpv_mpris_plugin 2>/dev/null || true)
        if [[ -n "$MPV_MPRIS_SO" ]]; then
            ENABLE_MPRIS=1
            MPV_MPRIS_ARGS=("--script=${MPV_MPRIS_SO}")
        fi
    fi
fi

resolve_initial_volume() {
    local v="${THMR_VOLUME:-30}"
    if [[ ! "$v" =~ ^[0-9]+$ ]]; then
        v=30
    fi
    [[ "$v" -lt 0 ]] && v=0
    [[ "$v" -gt 100 ]] && v=100
    INIT_VOL="$v"
}
resolve_initial_volume

# VLC 控制套接字函数（兼容 openbsd-netcat 与 socat）
send_vlc() {
    local cmd="$1"
    if command -v socat >/dev/null 2>&1; then
        printf '%s\nlogout\n' "$cmd" | socat -T 0.5 -t 0.08 - UNIX-CONNECT:"$VLC_SOCK" >/dev/null 2>&1
    elif command -v nc >/dev/null 2>&1; then
        printf '%s\nlogout\n' "$cmd" | nc -w 1 -U "$VLC_SOCK" >/dev/null 2>&1
    fi
}

start_player() {
    rm -f "$PLAYER_SOCK"
    MPRIS_PLAYER=""
    PLAYER_PID=""

    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        # 注意：VLC 3.x 下旧版 RC 接口名为 oldrc，且需要 --rc-fake-tty 避免无输入时退出
        "$VLC_BIN" -q -I dummy \
             --no-one-instance \
             "${VLC_MPRIS_ARGS[@]}" \
             --extraintf oldrc \
             --rc-unix "$VLC_SOCK" \
             --rc-fake-tty \
             --no-video \
             --meta-title "THMR 东方音乐电台" \
             "$FIFO_PATH" </dev/null >/dev/null 2>>"$PLAYER_LOG" &
        PLAYER_PID=$!
    else
        # 使用 --no-config + --load-scripts=no 隔离用户配置；--demuxer-lavf-format=mp3 + --demuxer-max-back-bytes=0 禁用回退缓存（避免循环旧音频），不传 --loop-file/--idle 交由守护循环重启
        mpv --no-config \
            --no-terminal \
            --msg-level=all=error \
            --no-video \
            --load-scripts=no \
            --volume="$INIT_VOL" \
            --demuxer=lavf \
            --demuxer-lavf-format=mp3 \
            --demuxer-max-back-bytes=0 \
            --demuxer-max-bytes=2MiB \
            "${MPV_MPRIS_ARGS[@]}" \
            --input-ipc-server="$MPV_SOCK" \
            --force-media-title="THMR 东方音乐电台" \
            "$FIFO_PATH" </dev/null >/dev/null 2>>"$PLAYER_LOG" &
        PLAYER_PID=$!
    fi

    # 等待套接字文件生成
    local i
    for ((i = 0; i < 30; i++)); do
        [[ -S "$PLAYER_SOCK" ]] && break
        kill -0 "$PLAYER_PID" 2>/dev/null || break
        sleep 0.1
    done

    if [[ ! -S "$PLAYER_SOCK" ]]; then
        return 1
    fi

    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        send_vlc "volume $(( (INIT_VOL * 256 + 50) / 100 ))"
    fi

    # 播放器 D-Bus 名称可能已被其他实例占用，按进程 ID 确认本次启动的实例
    if [[ $ENABLE_MPRIS -eq 1 ]]; then
        detect_mpris_player "$PLAYER_PID" "$PLAYER_BACKEND" || true
    fi
    return 0
}

if ! start_player; then
    echo -e "\n\033[1;31m[错误] 播放引擎 (${PLAYER_BACKEND}) 控制套接字创建失败！\033[0m"
    [[ -s "$PLAYER_LOG" ]] && cat "$PLAYER_LOG" 2>/dev/null
    cleanup 1
fi

send_vlc_and_get_vol() {
    local cmd="$1"
    local out=""
    if command -v socat >/dev/null 2>&1; then
        out=$(printf '%s\nstatus\nlogout\n' "$cmd" | socat -T 0.5 -t 0.08 - UNIX-CONNECT:"$VLC_SOCK" 2>/dev/null)
    elif command -v nc >/dev/null 2>&1; then
        out=$(printf '%s\nstatus\nlogout\n' "$cmd" | nc -w 1 -U "$VLC_SOCK" 2>/dev/null)
    fi
    if [[ "$out" =~ audio\ volume:\ ([0-9]+) ]]; then
        local raw_vol="${BASH_REMATCH[1]}"
        echo $(( (raw_vol * 100 + 128) / 256 ))
        return 0
    fi
    return 1
}

# mpv JSON IPC 控制函数
send_mpv() {
    local json_cmd="$1"
    if command -v socat >/dev/null 2>&1; then
        printf '%s\n' "$json_cmd" | socat -T 0.5 -t 0.08 - UNIX-CONNECT:"$MPV_SOCK" >/dev/null 2>&1
    elif command -v nc >/dev/null 2>&1; then
        printf '%s\n' "$json_cmd" | nc -w 1 -U "$MPV_SOCK" >/dev/null 2>&1
    fi
}

parse_mpv_vol_response() {
    local raw_out="$1"
    local req_id="${2:-42}"
    local vol_int=""
    if [[ "$JSON_TOOL" == "jq" ]]; then
        vol_int=$(printf '%s\n' "$raw_out" | jq -r --argjson rid "$req_id" \
            'select(.request_id == $rid and .error == "success" and (.data | type) == "number") | (.data + 0.5 | floor)' 2>/dev/null | head -n 1)
    else
        vol_int=$(printf '%s\n' "$raw_out" | python3 -c '
import json, sys
rid = int(sys.argv[1])
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    if d.get("request_id") == rid and d.get("error") == "success" and isinstance(d.get("data"), (int, float)):
        print(int(round(d["data"])))
        break
' "$req_id" 2>/dev/null)
    fi
    if [[ "$vol_int" =~ ^-?[0-9]+$ ]]; then
        echo "$vol_int"
        return 0
    fi
    return 1
}

send_mpv_and_get_vol() {
    local delta="$1"
    local add_cmd
    add_cmd=$(printf '{"command":["add","volume",%s]}' "$delta")
    if command -v socat >/dev/null 2>&1; then
        local out
        out=$(printf '%s\n{"command":["get_property","volume"],"request_id":42}\n' "$add_cmd" | socat -T 0.5 -t 0.1 - UNIX-CONNECT:"$MPV_SOCK" 2>/dev/null)
        if parse_mpv_vol_response "$out" 42; then
            return 0
        fi
    else
        send_mpv "$add_cmd"
    fi
    return 1
}

mpv_set_media_title() {
    local title="$1"
    [[ -z "$title" ]] && return 0
    local json_cmd=""
    if [[ "$JSON_TOOL" == "jq" ]]; then
        json_cmd=$(jq -cn --arg t "$title" '{command: ["set_property", "force-media-title", $t]}' 2>/dev/null)
    else
        json_cmd=$(python3 -c 'import json, sys; print(json.dumps({"command": ["set_property", "force-media-title", sys.argv[1]]}))' "$title" 2>/dev/null)
    fi
    [[ -n "$json_cmd" ]] && send_mpv "$json_cmd"
}

# 统一播放控制抽象层
player_adjust_vol() {
    local dir="$1"
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        if [[ "$dir" == "up" ]]; then
            send_vlc_and_get_vol "volup 2"
        else
            send_vlc_and_get_vol "voldown 2"
        fi
    else
        if [[ "$dir" == "up" ]]; then
            send_mpv_and_get_vol 5
        else
            send_mpv_and_get_vol -5
        fi
    fi
}

player_toggle_pause() {
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        send_vlc "pause"
    else
        send_mpv '{"command":["cycle","pause"]}'
    fi
}

player_toggle_mute() {
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        send_vlc "key vol-mute"
    else
        send_mpv '{"command":["cycle","mute"]}'
    fi
}

player_quit() {
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        send_vlc "quit"
    else
        send_mpv '{"command":["quit"]}'
    fi
}

render_main_header
echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] 播放已就绪，正在获取当前曲目信息...\033[0m"

# ----------------- 7. 后台曲目状态轮询与 UI 组件 -----------------
format_time() {
    local s=$1
    printf "%02d:%02d" $((s / 60)) $((s % 60))
}

render_vol_bar() {
    local vol=$1
    local width=15
    local bar_pct=$vol
    [[ $bar_pct -gt 100 ]] && bar_pct=100
    [[ $bar_pct -lt 0 ]] && bar_pct=0
    local filled=$((bar_pct * width / 100))
    local empty=$((width - filled))
    local bar=""
    for ((j = 0; j < filled; j++)); do bar+="█"; done
    for ((j = 0; j < empty; j++)); do bar+="░"; done
    echo -ne "\r\033[K\033[1;36m[$(date '+%H:%M:%S')] 音量: [${bar}] ${vol}%\033[0m"
}

render_track_bar() {
    local artist="$1"
    local title="$2"
    local pos=$3
    local dur=$4
    local listeners=$5

    local pos_str=$(format_time "$pos")
    local dur_str=$(format_time "$dur")

    local width=12
    local pct=0
    if [[ $dur -gt 0 ]]; then
        pct=$((pos * 100 / dur))
    fi
    [[ $pct -gt 100 ]] && pct=100
    [[ $pct -lt 0 ]] && pct=0

    local filled=$((pct * width / 100))
    local empty=$((width - filled))
    local bar=""
    for ((j = 0; j < filled; j++)); do bar+="█"; done
    for ((j = 0; j < empty; j++)); do bar+="░"; done

    local track="${artist} - ${title}"
    if [[ ${#track} -gt 32 ]]; then
        track="${track:0:29}..."
    fi

    echo -ne "\r\033[K\033[1;35m🎵 ${track}\033[0m \033[36m[${pos_str}/${dur_str}]\033[0m \033[32m[${bar}]\033[0m \033[33m🎧 ${listeners}人\033[0m"
}

PREV_TRACK=""
CUR_ARTIST=""
CUR_TITLE=""
LAST_SEEN_TITLE=""
SESSION_HISTORY=()

handle_feedback() {
    tput cnorm 2>/dev/null
    clear
    echo "=================================================="
    echo "       THMR 东方音乐电台 - 曲目问题反馈              "
    echo "=================================================="
    local track_info="当前播放曲目"
    if [[ -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\x1f' read -r cur_artist cur_title _ _ _ _ _ < "$STATUS_FILE"
        [[ -n "$cur_title" && "$cur_title" != "未知曲目" ]] && track_info="${cur_artist} - ${cur_title}"
    fi
    echo -e "当前曲目: \033[1;35m${track_info}\033[0m"
    echo "--------------------------------------------------"
    echo "请选择反馈问题类型："
    echo "  1) 非东方歌曲 (non-touhou)"
    echo "  2) 音频损坏 / 播放异常 (playback)"
    echo "  3) 标签错误 / 歌名有误 (metadata)"
    echo "  4) 非音乐 / 空白音频 (non-music)"
    echo "  5) 内容违规 (violation)"
    echo "  6) 其他问题 (other)"
    echo "  7) 版权投诉 (copyright)"
    echo "  8) 版权下架请求 (copyright-takedown)"
    echo "  9) 版权署名补全 (copyright-attribution)"
    echo " 10) 版权授权声明 (copyright-permission)"
    echo "  0) 取消返回"
    echo "--------------------------------------------------"

    local type_choice=""
    read_prompt "请输入类型编号 [1-10, 0 取消, 默认 1]: " type_choice 0
    [[ -z "$type_choice" ]] && type_choice=1

    local fb_type=""
    case "$type_choice" in
        1) fb_type="non-touhou" ;;
        2) fb_type="playback" ;;
        3) fb_type="metadata" ;;
        4) fb_type="non-music" ;;
        5) fb_type="violation" ;;
        6) fb_type="other" ;;
        7) fb_type="copyright" ;;
        8) fb_type="copyright-takedown" ;;
        9) fb_type="copyright-attribution" ;;
        10) fb_type="copyright-permission" ;;
        0|q|Q)
            echo -e "\033[1;33m已取消反馈，正在返回主界面...\033[0m"
            sleep 1
            render_main_header
            return 0
            ;;
        *)
            echo -e "\033[1;31m输入无效，已取消反馈，正在返回主界面...\033[0m"
            sleep 1
            render_main_header
            return 0
            ;;
    esac

    # 联系方式 (优先读取本地缓存，留空使用默认)
    local default_contact="User"
    if [[ -f "$CONTACT_CACHE_FILE" ]]; then
        default_contact=$(cat "$CONTACT_CACHE_FILE" 2>/dev/null)
        [[ -z "$default_contact" ]] && default_contact="User"
    fi

    local fb_contact=""
    read_prompt "请输入联系方式 (留空默认 [$default_contact]): " fb_contact "$default_contact"
    [[ -z "$fb_contact" ]] && fb_contact="$default_contact"

    # 写入缓存文件
    mkdir -p "$CACHE_DIR"
    echo "$fb_contact" > "$CONTACT_CACHE_FILE"

    # 补充说明 (可选)
    local fb_msg=""
    read_prompt "请输入补充说明 (可选，直接回车跳过): " fb_msg ""

    echo -e "\033[1;34m正在提交反馈到服务端...\033[0m"

    local payload
    payload=$(build_feedback_json "$fb_type" "$fb_contact" "$fb_msg")

    FB_RESP_BODY="" FB_RESP_HTTP="000" FB_RESP_CURL_RC=0 FB_RESP_HOST="" FB_RESP_ERR=""
    if post_feedback_with_fallback "$payload"; then
        local fb_result
        fb_result=$(parse_feedback_json "$FB_RESP_BODY")

        local res_status="" res_id="" res_count="" res_thresh="" res_skip=""
        IFS=$'\x1f' read -r res_status res_id res_count res_thresh res_skip <<< "$fb_result"

        if [[ "$res_status" == "OK" ]]; then
            echo -e "\033[1;32m[反馈提交成功]\033[0m (节点: \033[1;36m${FB_RESP_HOST}\033[0m) 反馈编号: \033[1;32m${res_id}\033[0m"
            echo -e "当前曲目累计反馈数: \033[1;33m${res_count}/${res_thresh}\033[0m (达到 ${res_thresh} 条时服务端将自动切歌)"
            if [[ "$res_skip" == "1" ]]; then
                echo -e "\033[1;36m[提示] 该曲目累计反馈已触发阈值，服务端将自动跳过此曲！\033[0m"
            fi
        else
            echo -e "\033[1;31m[反馈提交失败] (HTTP=${FB_RESP_HTTP}, 节点: ${FB_RESP_HOST}) ${res_id:-$FB_RESP_BODY}\033[0m"
        fi
    else
        echo -e "\033[1;31m[反馈提交失败] ${FB_RESP_ERR}\033[0m"
    fi

    echo "--------------------------------------------------"
    echo -e "正在返回主播放界面..."
    sleep 2
    render_main_header
}

post_feedback_with_fallback() {
    local payload="$1"
    local token_hdr=()
    [[ -n "$THMR_STREAM_TOKEN" ]] && token_hdr=(-H "X-Stream-Token: ${THMR_STREAM_TOKEN}")

    # 优先走 thmr.yunmoan.cn；遇到网络错误/超时或 5xx（如 EdgeOne 522）时自动回退至 Radio 后端节点，均使用系统 DNS
    local endpoints=(
        "$ACCOUNT_API_BASE"
        "https://radio.zyghit.cn"
        "$API_BASE"
    )

    local resp_body_file
    resp_body_file=$(mktemp /tmp/thmr_fb_resp.XXXXXX)
    local last_err=""
    local total_ep=${#endpoints[@]}
    local i=0
    local http_code="000"
    local curl_rc=0

    for ep in "${endpoints[@]}"; do
        i=$((i + 1))
        local host="${ep#https://}"
        host="${host#http://}"
        http_code="000"
        curl_rc=0
        : > "$resp_body_file"

        http_code=$(curl -sS --connect-timeout 5 --max-time 10 \
            -o "$resp_body_file" -w "%{http_code}" \
            -X POST "${ep}/api/stations/${STATION_ID}/feedback" \
            -H "Content-Type: application/json" \
            "${token_hdr[@]}" \
            -d "$payload" 2>/dev/null) || curl_rc=$?
        [[ -z "$http_code" ]] && http_code="000"

        # 2xx 成功或 4xx 业务层明确响应：不重试回退，避免重复提交
        if [[ "$curl_rc" -eq 0 && "$http_code" =~ ^[24][0-9][0-9]$ ]]; then
            FB_RESP_BODY=$(cat "$resp_body_file" 2>/dev/null)
            rm -f "$resp_body_file" 2>/dev/null
            FB_RESP_HTTP="$http_code"
            FB_RESP_CURL_RC="$curl_rc"
            FB_RESP_HOST="$host"
            FB_RESP_ERR=""
            return 0
        fi

        if [[ "$curl_rc" -ne 0 ]]; then
            last_err="节点 ${host} 连接失败/超时 (curl=${curl_rc}, HTTP=${http_code})"
        else
            last_err="节点 ${host} 服务异常 (HTTP=${http_code})"
        fi

        if [[ $i -lt $total_ep ]]; then
            echo -e "\033[1;33m[提示] ${last_err}，正在尝试备用节点...\033[0m"
        fi
    done

    FB_RESP_BODY=$(cat "$resp_body_file" 2>/dev/null)
    rm -f "$resp_body_file" 2>/dev/null
    FB_RESP_HTTP="$http_code"
    FB_RESP_CURL_RC="$curl_rc"
    FB_RESP_HOST=""
    FB_RESP_ERR="$last_err"
    return 1
}

query_touhoudb_songs() {
    local q="$1"
    local out_file="$2"
    # TouhouDB 查询固定走系统 DNS 与自定义 User-Agent，不套用音频 CDN 或 IP 协议覆盖
    curl -f -sS --connect-timeout 5 --max-time 12 -A "$TOUHOUDB_UA" -G \
        --data-urlencode "query=${q}" \
        --data-urlencode "nameMatchMode=Auto" \
        --data-urlencode "maxResults=8" \
        --data-urlencode "getTotalCount=true" \
        --data-urlencode "sort=FavoritedTimes" \
        --data-urlencode "fields=Artists" \
        "${TOUHOUDB_API_BASE}/api/songs" -o "$out_file" 2>/dev/null
}

handle_touhoudb_check() {
    tput cnorm 2>/dev/null

    local snap_artist="" snap_title="" snap_dur=0 snap_id="" snap_json=""
    local snap_line=""
    snap_line=$(extract_track_snapshot "$STATUS_RAW" 2>/dev/null || true)
    if [[ -n "$snap_line" ]]; then
        IFS=$'\x1f' read -r snap_artist snap_title snap_dur snap_id snap_json <<< "$snap_line"
    fi
    if [[ -z "$snap_title" && -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\x1f' read -r snap_artist snap_title _ snap_dur _ _ _ < "$STATUS_FILE"
    fi
    if [[ -z "$snap_title" || "$snap_title" == "未知曲目" ]]; then
        clear
        echo "=================================================="
        echo "       THMR 东方音乐电台 - TouhouDB 曲目查验        "
        echo "=================================================="
        echo -e "\033[1;33m[提示] 当前暂无可查验的曲目信息，请稍后再试。\033[0m"
        sleep 2
        render_main_header
        return 0
    fi
    [[ ! "$snap_dur" =~ ^[0-9]+$ ]] && snap_dur=0

    local snap_dur_str="未知"
    [[ "$snap_dur" -gt 0 ]] && snap_dur_str=$(format_time "$snap_dur")
    local search_query="$snap_title"

    while true; do
        clear
        echo "=================================================="
        echo "       THMR 东方音乐电台 - TouhouDB 曲目查验        "
        echo "=================================================="
        echo -e "锁定曲目: \033[1;35m${snap_artist:-未知艺术家} - ${snap_title}\033[0m \033[36m[时长: ${snap_dur_str}]\033[0m"
        [[ -n "$snap_id" ]] && echo -e "曲目编号: \033[0;37m${snap_id} (查验期间即使切歌，反馈仍指向此曲)\033[0m"
        echo "--------------------------------------------------"
        echo -e "\033[1;34m正在查询 TouhouDB: ${search_query} ...\033[0m"

        local query_ok=0 total_count=0 shown_count=0
        if query_touhoudb_songs "$search_query" "$TOUHOUDB_RAW"; then
            local parsed_tdb=""
            parsed_tdb=$(parse_touhoudb_songs_json "$TOUHOUDB_RAW" 2>/dev/null || true)
            if [[ -n "$parsed_tdb" ]]; then
                query_ok=1
                local idx=0
                while IFS=$'\x1f' read -r row_type f1 f2 f3 f4 f5; do
                    if [[ "$row_type" == "META" ]]; then
                        total_count="${f1:-0}"
                        shown_count="${f2:-0}"
                        [[ ! "$total_count" =~ ^[0-9]+$ ]] && total_count=0
                        [[ ! "$shown_count" =~ ^[0-9]+$ ]] && shown_count=0
                        if [[ "$total_count" -eq 0 ]]; then
                            echo -e "\033[1;33m未在 TouhouDB 检索到匹配条目 (total=0)。\033[0m"
                            echo -e "\033[0;37m提示: 极冷门或新发售同人曲可能尚未收录，请结合听感人工判断。\033[0m"
                        else
                            echo -e "\033[1;32m共匹配 ${total_count} 条\033[0m (按收藏数展示前 ${shown_count} 条):"
                        fi
                    elif [[ "$row_type" == "ITEM" ]]; then
                        idx=$((idx + 1))
                        local item_id="$f1" item_name="$f2" item_artist="$f3" item_type="$f4" item_dur="${f5:-0}"
                        [[ ! "$item_dur" =~ ^[0-9]+$ ]] && item_dur=0
                        local item_dur_str="未知"
                        [[ "$item_dur" -gt 0 ]] && item_dur_str=$(format_time "$item_dur")
                        local dur_note=""
                        if [[ "$snap_dur" -gt 0 && "$item_dur" -gt 0 ]]; then
                            local diff=$((item_dur - snap_dur))
                            local abs_diff=$diff
                            [[ $abs_diff -lt 0 ]] && abs_diff=$((-abs_diff))
                            if [[ $abs_diff -le 3 ]]; then
                                dur_note=" \033[1;32m(时长一致)\033[0m"
                            elif [[ $diff -gt 0 ]]; then
                                dur_note=" \033[0;33m(差 +${diff}s)\033[0m"
                            else
                                dur_note=" \033[0;33m(差 ${diff}s)\033[0m"
                            fi
                        fi
                        echo -e "  \033[1;36m${idx})\033[0m ${item_name} \033[0;37m[${item_type}]\033[0m \033[36m${item_dur_str}\033[0m${dur_note}"
                        echo -e "     作者: ${item_artist} | https://touhoudb.com/S/${item_id}"
                    fi
                done <<< "$parsed_tdb"
            else
                echo -e "\033[1;31m[解析失败] TouhouDB 返回内容异常，请重试。\033[0m"
            fi
        else
            echo -e "\033[1;31m[查询失败] 无法连接 TouhouDB 或请求超时 (Cloudflare 网络波动)。\033[0m"
        fi

        echo "--------------------------------------------------"
        echo "  1) 判定为非东方歌曲，一键提交反馈 (non-touhou)"
        echo "  2) 自定义关键词重新查询 (如去掉括号/副标题/改搜译名)"
        if [[ -n "$snap_artist" && "$snap_artist" != "未知艺术家" ]]; then
            echo "  3) 用「作者 + 歌名」重新查询"
        fi
        echo "  0) 返回播放界面 (认为是东方曲目或暂不提交)"
        echo "--------------------------------------------------"

        local action_choice=""
        read_prompt "请选择操作 [0-3, 默认 0]: " action_choice 0
        [[ -z "$action_choice" ]] && action_choice=0

        case "$action_choice" in
            1)
                local default_contact="User"
                if [[ -f "$CONTACT_CACHE_FILE" ]]; then
                    default_contact=$(cat "$CONTACT_CACHE_FILE" 2>/dev/null)
                    [[ -z "$default_contact" ]] && default_contact="User"
                fi
                local auto_msg=""
                if [[ "$query_ok" -eq 1 && "$total_count" -eq 0 ]]; then
                    auto_msg="TouhouDB 未检索到匹配条目 (查询词: ${search_query})"
                elif [[ "$query_ok" -eq 1 ]]; then
                    auto_msg="TouhouDB 查验未发现相关东方曲目 (查询词: ${search_query}, 匹配 ${total_count} 条)"
                else
                    auto_msg="人工反馈非东方歌曲 (TouhouDB 查验时网络失败, 查询词: ${search_query})"
                fi
                auto_msg="${auto_msg:0:1000}"

                local fb_contact="$default_contact"
                local fb_msg="$auto_msg"
                echo "--------------------------------------------------"
                echo -e "准备提交: \033[1;33mnon-touhou\033[0m | 联系人: \033[1;32m${fb_contact}\033[0m"
                echo -e "自动说明: \033[0;37m${fb_msg}\033[0m"
                local confirm_choice=""
                read_prompt "直接回车立即提交 | 输入 e 修改 | 输入 c 取消: " confirm_choice ""
                if [[ "$confirm_choice" == "c" || "$confirm_choice" == "C" || "$confirm_choice" == "0" || "$confirm_choice" == "q" || "$confirm_choice" == "Q" ]]; then
                    echo -e "\033[1;33m已取消提交。\033[0m"
                    sleep 1
                    continue
                elif [[ "$confirm_choice" == "e" || "$confirm_choice" == "E" ]]; then
                    local new_contact="" new_msg=""
                    read_prompt "请输入联系方式 (留空默认 [$default_contact]): " new_contact "$default_contact"
                    [[ -n "$new_contact" ]] && fb_contact="$new_contact"
                    read_prompt "请输入补充说明 (留空使用自动说明): " new_msg ""
                    [[ -n "$new_msg" ]] && fb_msg="$new_msg"
                fi
                fb_contact="${fb_contact:0:200}"
                fb_msg="${fb_msg:0:1000}"

                mkdir -p "$CACHE_DIR"
                echo "$fb_contact" > "$CONTACT_CACHE_FILE"

                echo -e "\033[1;34m正在提交反馈到服务端...\033[0m"
                local payload
                payload=$(build_feedback_json "non-touhou" "$fb_contact" "$fb_msg" "$snap_json")

                FB_RESP_BODY="" FB_RESP_HTTP="000" FB_RESP_CURL_RC=0 FB_RESP_HOST="" FB_RESP_ERR=""
                if post_feedback_with_fallback "$payload"; then
                    local fb_result
                    fb_result=$(parse_feedback_json "$FB_RESP_BODY")
                    local res_status="" res_id="" res_count="" res_thresh="" res_skip=""
                    IFS=$'\x1f' read -r res_status res_id res_count res_thresh res_skip <<< "$fb_result"

                    if [[ "$res_status" == "OK" ]]; then
                        echo -e "\033[1;32m[反馈提交成功]\033[0m (节点: \033[1;36m${FB_RESP_HOST}\033[0m) 反馈编号: \033[1;32m${res_id}\033[0m"
                        echo -e "当前曲目累计反馈数: \033[1;33m${res_count}/${res_thresh}\033[0m (达到 ${res_thresh} 条时服务端将自动切歌)"
                        if [[ "$res_skip" == "1" ]]; then
                            echo -e "\033[1;36m[提示] 该曲目累计反馈已触发阈值，服务端将自动跳过此曲！\033[0m"
                        fi
                    else
                        echo -e "\033[1;31m[反馈提交失败] (HTTP=${FB_RESP_HTTP}, 节点: ${FB_RESP_HOST}) ${res_id:-$FB_RESP_BODY}\033[0m"
                    fi
                else
                    echo -e "\033[1;31m[反馈提交失败] ${FB_RESP_ERR}\033[0m"
                fi
                echo "--------------------------------------------------"
                echo -e "正在返回主播放界面..."
                sleep 2
                render_main_header
                return 0
                ;;
            2)
                local custom_q=""
                read_prompt "请输入新查询关键词 (留空保持不变): " custom_q ""
                [[ -n "$custom_q" ]] && search_query="$custom_q"
                ;;
            3)
                if [[ -n "$snap_artist" && "$snap_artist" != "未知艺术家" ]]; then
                    search_query="${snap_artist} ${snap_title}"
                fi
                ;;
            0|q|Q)
                render_main_header
                return 0
                ;;
            *)
                echo -e "\033[1;31m输入无效，请重试。\033[0m"
                sleep 1
                ;;
        esac
    done
}

show_history() {
    tput cnorm 2>/dev/null
    if [[ -z "$CUR_TITLE" && -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\x1f' read -r s_artist s_title _ _ _ s_prev_artist s_prev_title < "$STATUS_FILE"
        if [[ -n "$s_title" ]]; then
            CUR_ARTIST="$s_artist"
            CUR_TITLE="$s_title"
            if [[ -n "$s_prev_title" ]]; then
                if [[ -n "$s_prev_artist" ]]; then
                    PREV_TRACK="${s_prev_artist} - ${s_prev_title}"
                else
                    PREV_TRACK="${s_prev_title}"
                fi
            fi
        fi
    fi

    clear
    echo "=================================================="
    echo "       THMR 东方音乐电台 - 曲目回溯与历史播放记录     "
    echo "=================================================="
    if [[ -n "$PREV_TRACK" && "$PREV_TRACK" != " -" && "$PREV_TRACK" != "-" ]]; then
        echo -e "  \033[1;33m⏮️ 上一首播放:\033[0m $PREV_TRACK"
    else
        echo -e "  \033[1;33m⏮️ 上一首播放:\033[0m 暂无上一曲数据 (电台刚启动或无历史)"
    fi
    echo -e "  \033[1;32m▶️ 当前正在播:\033[0m ${CUR_ARTIST:-未知} - ${CUR_TITLE:-未知}"

    if [[ ${#SESSION_HISTORY[@]} -gt 0 ]]; then
        echo "--------------------------------------------------"
        echo -e "\033[1;34m📜 本次收听历史 (按时间倒序):\033[0m"
        local idx=1
        for ((i = ${#SESSION_HISTORY[@]} - 1; i >= 0; i--)); do
            echo -e "  ${idx}. ${SESSION_HISTORY[i]}"
            ((idx++))
            [[ $idx -gt 10 ]] && break
        done
    fi
    echo "=================================================="
    echo -e "\033[0;37m按任意键返回主界面 (或等待 5 秒自动返回)...\033[0m"

    local dummy=""
    read_key 5 dummy
    render_main_header
}

fetch_status_once() {
    local tmp_raw="${STATUS_RAW}.tmp"
    if curl -f -sS --connect-timeout 5 --max-time 10 $IP_FLAG "${CURL_CDN_ARGS[@]}" "$API_STATUS_URL" > "$tmp_raw" 2>/dev/null; then
        mv -f "$tmp_raw" "$STATUS_RAW" 2>/dev/null
        return 0
    fi
    if [[ -n "$IP_FLAG" ]] && curl -f -sS --connect-timeout 5 --max-time 8 "${CURL_CDN_ARGS[@]}" "$API_STATUS_URL" > "$tmp_raw" 2>/dev/null; then
        mv -f "$tmp_raw" "$STATUS_RAW" 2>/dev/null
        return 0
    fi
    if [[ "$SOURCE_HOST" != "$API_BASE" ]]; then
        local alt_url="${SOURCE_HOST}/api/stations/${STATION_ID}/status"
        if curl -f -sS --connect-timeout 5 --max-time 8 $IP_FLAG "${CURL_CDN_ARGS[@]}" "$alt_url" > "$tmp_raw" 2>/dev/null; then
            mv -f "$tmp_raw" "$STATUS_RAW" 2>/dev/null
            return 0
        fi
    fi
    rm -f "$tmp_raw" 2>/dev/null
    return 1
}

status_fetcher() {
    while true; do
        if fetch_status_once; then
            local parsed
            parsed=$(parse_status_json "$STATUS_RAW")
            if [[ -n "$parsed" ]]; then
                printf '%s\n' "$parsed" > "${STATUS_FILE}.tmp" && mv -f "${STATUS_FILE}.tmp" "$STATUS_FILE" 2>/dev/null
            fi
        fi
        sleep 5
    done
}
status_fetcher </dev/null &
STATUS_FETCHER_PID=$!

# ----------------- 8. 前台热键监听与实时进度刷新循环 -----------------
SHOW_VOL_UNTIL=0
IS_PAUSED=0
IS_MUTED=0
PLAYER_FAIL_COUNT=0
PLAYER_LAST_START=$(date +%s)

while true; do
    # 检查 curl 守护进程状态
    if ! kill -0 "$CURL_PID" 2>/dev/null; then
        echo -e "\n\033[1;31m[错误] curl 拉流守护进程意外退出！日志如下：\033[0m"
        cat "$LOG_FILE" 2>/dev/null
        break
    fi

    # 检查播放进程状态（若 curl 守护进程仍在运行则自动重启播放器，避免弱网/断流直接退出）
    if [[ -z "$PLAYER_PID" ]] || ! kill -0 "$PLAYER_PID" 2>/dev/null; then
        now_s=$(date +%s)
        if [[ $((now_s - PLAYER_LAST_START)) -ge 10 ]]; then
            PLAYER_FAIL_COUNT=1
        else
            ((PLAYER_FAIL_COUNT++))
        fi

        if [[ $PLAYER_FAIL_COUNT -gt 5 ]]; then
            echo -e "\n\033[1;31m[$(date '+%H:%M:%S')] 播放进程 (${PLAYER_BACKEND}) 连续异常退出达上限 (5/5)，停止重试。\033[0m"
            [[ -s "$PLAYER_LOG" ]] && tail -n 10 "$PLAYER_LOG" 2>/dev/null
            break
        fi

        echo -ne "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] 播放进程 (${PLAYER_BACKEND}) 意外断开，2秒后尝试自动重启 (${PLAYER_FAIL_COUNT}/5)...\033[0m"
        sleep 2
        kill -0 "$CURL_PID" 2>/dev/null || continue
        PLAYER_LAST_START=$(date +%s)
        if start_player; then
            IS_PAUSED=0
            IS_MUTED=0
            if [[ "$PLAYER_BACKEND" == "mpv" && -n "$MPRIS_PLAYER" && -n "$CUR_TITLE" ]]; then
                if [[ -n "$CUR_ARTIST" && "$CUR_ARTIST" != "未知艺术家" ]]; then
                    mpv_set_media_title "${CUR_ARTIST} - ${CUR_TITLE}"
                else
                    mpv_set_media_title "${CUR_TITLE}"
                fi
            fi
        else
            [[ -n "$PLAYER_PID" ]] && kill -9 "$PLAYER_PID" 2>/dev/null || true
            PLAYER_PID=""
        fi
        continue
    fi

    # 监听用户按键（免回车，1秒超时以便轮询子进程存活与刷新进度）
    got_key=0
    key=""
    if read_key 1 key; then
        got_key=1
    fi

    if [[ $got_key -eq 1 ]]; then
        case "$key" in
            +|"=")
                if vol_pct=$(player_adjust_vol "up"); then
                    render_vol_bar "$vol_pct"
                else
                    echo -ne "\r\033[K\033[1;36m[$(date '+%H:%M:%S')] 音量提升\033[0m"
                fi
                SHOW_VOL_UNTIL=$(( $(date +%s) + 2 ))
                ;;
            -|_)
                if vol_pct=$(player_adjust_vol "down"); then
                    render_vol_bar "$vol_pct"
                else
                    echo -ne "\r\033[K\033[1;36m[$(date '+%H:%M:%S')] 音量降低\033[0m"
                fi
                SHOW_VOL_UNTIL=$(( $(date +%s) + 2 ))
                ;;
            " "|p|P)
                player_toggle_pause
                if [[ $IS_PAUSED -eq 0 ]]; then
                    IS_PAUSED=1
                    echo -ne "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] ⏸ 播放已暂停 (按 Space 或 P 恢复)\033[0m"
                else
                    IS_PAUSED=0
                fi
                ;;
            m|M)
                player_toggle_mute
                if [[ $IS_MUTED -eq 0 ]]; then
                    IS_MUTED=1
                    echo -ne "\r\033[K\033[1;31m[$(date '+%H:%M:%S')] 🔇 已静音 (按 M 恢复)\033[0m"
                else
                    IS_MUTED=0
                fi
                ;;
            h|H)
                show_history
                ;;
            f|F|r|R)
                handle_feedback
                ;;
            t|T)
                handle_touhoudb_check
                ;;
            q|Q)
                echo -e "\n\033[1;33m用户请求退出...\033[0m"
                break
                ;;
        esac
    fi

    # 后台同步当前曲目元数据与本次收听历史（即使处于暂停/静音/调音量状态也持续更新）
    now_epoch=$(date +%s)
    cur_artist="" cur_title="" cur_started_ms=0 cur_dur=0 cur_listeners=0 prev_artist="" prev_title=""
    if [[ -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\x1f' read -r cur_artist cur_title cur_started_ms cur_dur cur_listeners prev_artist prev_title < "$STATUS_FILE"
        if [[ -n "$cur_title" && "$cur_title" != "未知曲目" ]]; then
            CUR_ARTIST="$cur_artist"
            CUR_TITLE="$cur_title"
            if [[ -n "$prev_title" ]]; then
                if [[ -n "$prev_artist" ]]; then
                    PREV_TRACK="${prev_artist} - ${prev_title}"
                else
                    PREV_TRACK="${prev_title}"
                fi
            fi
            if [[ "$cur_title" != "$LAST_SEEN_TITLE" ]]; then
                LAST_SEEN_TITLE="$cur_title"
                SESSION_HISTORY+=("[$(date '+%H:%M')] ${cur_artist} - ${cur_title}")
                if [[ ${#SESSION_HISTORY[@]} -gt 10 ]]; then
                    SESSION_HISTORY=("${SESSION_HISTORY[@]:1}")
                fi
                if [[ "$PLAYER_BACKEND" == "mpv" && -n "$MPRIS_PLAYER" ]]; then
                    if [[ -n "$cur_artist" && "$cur_artist" != "未知艺术家" ]]; then
                        mpv_set_media_title "${cur_artist} - ${cur_title}"
                    else
                        mpv_set_media_title "${cur_title}"
                    fi
                fi
            fi
        fi
    fi

    # 实时刷新底部状态行（调音量提示期间不覆盖）
    if [[ $now_epoch -ge $SHOW_VOL_UNTIL ]]; then
        if [[ $IS_PAUSED -eq 1 ]]; then
            echo -ne "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] ⏸ 播放已暂停 (按 Space 或 P 恢复)\033[0m"
        elif [[ $IS_MUTED -eq 1 ]]; then
            echo -ne "\r\033[K\033[1;31m[$(date '+%H:%M:%S')] 🔇 已静音 (按 M 恢复)\033[0m"
        elif [[ -n "$cur_title" && "$cur_title" != "未知曲目" ]]; then
            started_sec=$((cur_started_ms / 1000))
            pos=$((now_epoch - started_sec))
            [[ $pos -lt 0 ]] && pos=0
            [[ $cur_dur -gt 0 && $pos -gt $cur_dur ]] && pos=$cur_dur
            render_track_bar "$cur_artist" "$cur_title" "$pos" "$cur_dur" "$cur_listeners"
        fi
    fi
done

cleanup 0
