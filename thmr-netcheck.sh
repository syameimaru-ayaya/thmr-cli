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

# THMR 东方网络电台网络诊断脚本（基于 api-doc.md）
# 兼容 Linux 与 macOS（Bash 3.2+），仅依赖 curl 与 awk（可选 jq / python3 / osascript 增强 JSON 展示）

ACCOUNT_API_BASE="https://thmr.yunmoan.cn"
PRIMARY_RADIO_BASE="https://radio.yunmoan.cn"

STATION_ID="touhou"
PROFILE_ID="320k"
SAMPLES=3
STREAM_SEC=5
IP_MODE="auto"   # auto | ipv4 | ipv6
ZYGHIT_CDN_INPUT=""
YUNMOAN_CDN_INPUT=""
ESA_CDN_INPUT="${THMR_ESA_CDN:-}"
STREAM_TOKEN="${THMR_STREAM_TOKEN:-}"
PROBE_ALL_IPS=1
FORCE_ALL_IPS=0
USE_COLOR=1

print_help() {
    cat <<EOF
用法: $0 [选项]

基于 THMR API 文档检测账号后端与各音频节点的连通性、响应服务器、分段延迟、抖动、
首包延迟及可用带宽，并对多 IP 节点逐一测速，给出可稳定拉流的最高音质与最优节点建议。

选项:
  -s, --station <id>       测试频道 ID (默认: touhou)
  -b, --bitrate <id>       测试音质档位 (默认: 320k，常见: 320k / 128k / 96k)
  -n, --samples <N>        每节点延迟采样次数 (默认: 3)
  -t, --stream-sec <N>     音频流预计采样窗口秒数 (默认: 5)
  -4, --ipv4               强制 IPv4 测试
  -6, --ipv6               强制 IPv6 测试
      --dual               自动双栈测试 (默认)
  -a, --probe-all-ips      强制对每个节点解析出的全部 IP 逐一测速 (默认多 IP 时自动开启)
      --no-probe-ips       跳过多 IP 逐一测速，加快检测速度
      --zyghit-cdn <addr>  为 radio.zyghit.cn 指定自定义 CDN IP/域名 (支持 :端口)
      --yunmoan-cdn <addr> 为 radio.yunmoan.cn 指定自定义 CDN IP/域名 (支持 :端口)
      --esa-cdn <addr>     为 esa.radio.yunmoan.cn 指定自定义 CDN IP/域名 (支持 :端口)
      --token <token>      流鉴权令牌 (对应 streamAuthEnabled 频道，亦可设 THMR_STREAM_TOKEN)
      --no-color           禁用终端 ANSI 颜色输出
  -h, --help               显示此帮助信息

示例:
  $0
  $0 -s touhou-curated -b 320k -n 5
  $0 --zyghit-cdn 2408:874c:0:74:70::21
  $0 -4 --esa-cdn 1.2.3.4
  THMR_STREAM_TOKEN=xxx $0 -s vip-radio -b 128k
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--station)
            [[ -n "${2:-}" ]] || { echo "缺少 --station 参数值" >&2; exit 1; }
            STATION_ID="$2"
            shift 2
            ;;
        -b|--bitrate)
            [[ -n "${2:-}" ]] || { echo "缺少 --bitrate 参数值" >&2; exit 1; }
            PROFILE_ID="$2"
            shift 2
            ;;
        -n|--samples)
            [[ "${2:-}" =~ ^[0-9]+$ && "${2:-0}" -ge 1 ]] || { echo "--samples 须为正整数" >&2; exit 1; }
            SAMPLES="$2"
            shift 2
            ;;
        -t|--stream-sec)
            [[ "${2:-}" =~ ^[0-9]+$ && "${2:-0}" -ge 2 ]] || { echo "--stream-sec 须为 >= 2 的整数" >&2; exit 1; }
            STREAM_SEC="$2"
            shift 2
            ;;
        -4|--ipv4)
            IP_MODE="ipv4"
            shift
            ;;
        -6|--ipv6)
            IP_MODE="ipv6"
            shift
            ;;
        --dual)
            IP_MODE="auto"
            shift
            ;;
        -a|--probe-all-ips)
            PROBE_ALL_IPS=1
            FORCE_ALL_IPS=1
            shift
            ;;
        --no-probe-ips|--fast)
            PROBE_ALL_IPS=0
            shift
            ;;
        --zyghit-cdn)
            [[ -n "${2:-}" ]] || { echo "缺少 --zyghit-cdn 参数值" >&2; exit 1; }
            ZYGHIT_CDN_INPUT="$2"
            shift 2
            ;;
        --yunmoan-cdn)
            [[ -n "${2:-}" ]] || { echo "缺少 --yunmoan-cdn 参数值" >&2; exit 1; }
            YUNMOAN_CDN_INPUT="$2"
            shift 2
            ;;
        --esa-cdn)
            [[ -n "${2:-}" ]] || { echo "缺少 --esa-cdn 参数值" >&2; exit 1; }
            ESA_CDN_INPUT="$2"
            shift 2
            ;;
        --token)
            [[ -n "${2:-}" ]] || { echo "缺少 --token 参数值" >&2; exit 1; }
            STREAM_TOKEN="$2"
            shift 2
            ;;
        --no-color)
            USE_COLOR=0
            shift
            ;;
        -h|--help)
            print_help
            exit 0
            ;;
        *)
            echo "未知参数: $1 (使用 --help 查看帮助)" >&2
            exit 1
            ;;
    esac
done

if ! command -v curl >/dev/null 2>&1; then
    echo "[错误] 未检测到 curl，无法执行网络诊断。" >&2
    exit 1
fi

TMP_DIR=$(mktemp -d /tmp/thmr_netcheck.XXXXXX)
cleanup() {
    rm -rf "$TMP_DIR" 2>/dev/null || true
}
trap cleanup INT TERM EXIT

if [[ $USE_COLOR -eq 1 && -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[1;31m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[1;34m'
    C_MAGENTA=$'\033[1;35m'
    C_CYAN=$'\033[1;36m'
else
    C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_MAGENTA="" C_CYAN=""
fi

IP_FLAG=""
IP_LABEL="自动双栈 (Dual-Stack)"
IP_CLI_ARG="3"
case "$IP_MODE" in
    ipv4) IP_FLAG="-4"; IP_LABEL="强制 IPv4 (-4)"; IP_CLI_ARG="1" ;;
    ipv6) IP_FLAG="-6"; IP_LABEL="强制 IPv6 (-6)"; IP_CLI_ARG="2" ;;
esac

# ----------------- 工具函数 -----------------
JSON_TOOL=""
if command -v jq >/dev/null 2>&1; then
    JSON_TOOL="jq"
elif command -v python3 >/dev/null 2>&1; then
    JSON_TOOL="python3"
elif [[ "$(uname -s)" == "Darwin" ]] && command -v osascript >/dev/null 2>&1; then
    JSON_TOOL="jxa"
fi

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
    printf '%s\t%s\n' "$host" "$port"
}

ZYGHIT_CDN_ARGS=()
YUNMOAN_CDN_ARGS=()
ESA_CDN_ARGS=()
ZYGHIT_CDN_LABEL="系统 DNS"
YUNMOAN_CDN_LABEL="系统 DNS"
ESA_CDN_LABEL="系统 DNS"

init_cdn_override() {
    local target_host="$1"
    local raw_input="$2"
    local prefix="$3"
    [[ -z "$raw_input" ]] && return 0

    local parsed_cdn="" cdn_h="" cdn_p="" label=""
    parsed_cdn=$(parse_custom_cdn_target "$raw_input") || {
        echo "${C_RED}[错误] 无效的 ${target_host} 自定义 CDN 地址: ${raw_input}${C_RESET}" >&2
        exit 1
    }
    IFS=$'\t' read -r cdn_h cdn_p <<< "$parsed_cdn"
    if [[ "$cdn_p" == "443" ]]; then
        label="自定义 → ${cdn_h}"
    else
        label="自定义 → ${cdn_h}:${cdn_p}"
    fi
    case "$prefix" in
        ZYGHIT)
            ZYGHIT_CDN_ARGS=("--connect-to" "${target_host}:443:${cdn_h}:${cdn_p}")
            ZYGHIT_CDN_LABEL="$label"
            ;;
        YUNMOAN)
            YUNMOAN_CDN_ARGS=("--connect-to" "${target_host}:443:${cdn_h}:${cdn_p}")
            YUNMOAN_CDN_LABEL="$label"
            ;;
        ESA)
            ESA_CDN_ARGS=("--connect-to" "${target_host}:443:${cdn_h}:${cdn_p}")
            ESA_CDN_LABEL="$label"
            ;;
    esac
}

init_cdn_override "radio.zyghit.cn" "$ZYGHIT_CDN_INPUT" "ZYGHIT"
init_cdn_override "radio.yunmoan.cn" "$YUNMOAN_CDN_INPUT" "YUNMOAN"
init_cdn_override "esa.radio.yunmoan.cn" "$ESA_CDN_INPUT" "ESA"
CURRENT_CDN_ARGS=()

url_encode() {
    local val="$1"
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -rn --arg v "$val" '$v | @uri' 2>/dev/null
    elif [[ "$JSON_TOOL" == "python3" ]]; then
        python3 -c 'import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$val" 2>/dev/null
    elif [[ "$JSON_TOOL" == "jxa" ]]; then
        osascript -l JavaScript -e 'function run(a){return encodeURIComponent(a[0]);}' "$val" 2>/dev/null
    else
        printf '%s' "$val"
    fi
}

append_token() {
    local url="$1"
    if [[ -z "$STREAM_TOKEN" ]]; then
        printf '%s\n' "$url"
        return 0
    fi
    local enc
    enc=$(url_encode "$STREAM_TOKEN")
    printf '%s?token=%s\n' "$url" "$enc"
}

extract_header() {
    local hdr_file="$1"
    local name="$2"
    # 提取最后一跳响应的指定头字段（大小写不敏感）
    awk -v key="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" '
        BEGIN { block = 0 }
        /^HTTP\// { block++; cur = "" }
        /:/ {
            line = $0
            sub(/\r$/, "", line)
            idx = index(line, ":")
            k = tolower(substr(line, 1, idx - 1))
            gsub(/^[ \t]+|[ \t]+$/, "", k)
            if (k == key) {
                v = substr(line, idx + 1)
                gsub(/^[ \t]+|[ \t]+$/, "", v)
                vals[block] = v
            }
        }
        END {
            if (block > 0 && vals[block] != "") print vals[block]
        }
    ' "$hdr_file" 2>/dev/null
}

format_http_ver() {
    case "$1" in
        1.0|1.1) echo "HTTP/$1" ;;
        2) echo "HTTP/2" ;;
        3) echo "HTTP/3" ;;
        *) echo "HTTP/${1:-?}" ;;
    esac
}

format_kbps_human() {
    local kbps="$1"
    awk -v k="${kbps:-0}" 'BEGIN {
        if (k >= 1000) printf "%.2f Mbps (%.0f kbps)", k / 1000.0, k;
        else printf "%.0f kbps", k;
    }'
}

detect_edge_label() {
    local hdr_file="$1"
    local srv via eo_uuid eo_cache x_cache cf_ray x_site
    srv=$(extract_header "$hdr_file" "server")
    via=$(extract_header "$hdr_file" "via")
    eo_uuid=$(extract_header "$hdr_file" "eo-log-uuid")
    eo_cache=$(extract_header "$hdr_file" "eo-cache-status")
    x_site=$(extract_header "$hdr_file" "x-site-cache-status")
    x_cache=$(extract_header "$hdr_file" "x-cache")
    cf_ray=$(extract_header "$hdr_file" "cf-ray")

    local parts=()
    [[ -n "$srv" ]] && parts+=("Server: $srv")
    if [[ -n "$eo_uuid" || -n "$eo_cache" ]]; then
        parts+=("EdgeOne${eo_cache:+ ($eo_cache)}")
    fi
    if [[ -n "$via" ]]; then
        local pop="${via%%[*}"
        pop="${pop%%,*}"
        pop="${pop#"${pop%%[![:space:]]*}"}"
        pop="${pop%"${pop##*[![:space:]]}"}"
        parts+=("Via: ${pop}${x_site:+ ($x_site)}")
    elif [[ -n "$x_site" ]]; then
        parts+=("Cache: $x_site")
    fi
    [[ -n "$cf_ray" ]] && parts+=("CF-Ray: $cf_ray")
    [[ -n "$x_cache" && -z "$eo_cache" && -z "$x_site" ]] && parts+=("X-Cache: $x_cache")

    if [[ ${#parts[@]} -eq 0 ]]; then
        echo "直连 / 未返回边缘标识"
    else
        local IFS=" | "
        echo "${parts[*]}"
    fi
}

probe_once() {
    local url="$1"
    local extra_mode="$2"   # "normal" | "esa"
    local follow="$3"       # "1" | "0"
    local max_t="$4"
    local hdr_out="$5"
    local body_out="$6"

    local args=(-sS -D "$hdr_out" -o "$body_out" --connect-timeout 6 --max-time "$max_t")
    [[ "$follow" == "1" ]] && args+=(-L)
    [[ -n "$IP_FLAG" ]] && args+=("$IP_FLAG")
    if [[ "$extra_mode" == "custom" && ${#CURRENT_CDN_ARGS[@]} -gt 0 ]]; then
        args+=("${CURRENT_CDN_ARGS[@]}")
    fi

    local fmt='%{exitcode}|%{http_code}|%{http_version}|%{remote_ip}|%{remote_port}|%{ssl_verify_result}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{size_download}|%{speed_download}'
    local out rc=0
    out=$(curl "${args[@]}" -w "$fmt" "$url" 2>/dev/null) || rc=$?
    if [[ -z "$out" ]]; then
        printf '%s|000|0||0|1|0|0|0|0|0|0|0\n' "${rc:-1}"
    else
        printf '%s\n' "$out"
    fi
}

parse_json_field() {
    local file="$1"
    local expr="$2"
    [[ ! -s "$file" ]] && return 0
    if [[ "$JSON_TOOL" == "jq" ]]; then
        jq -r "$expr" "$file" 2>/dev/null || true
    elif [[ "$JSON_TOOL" == "python3" ]]; then
        python3 - "$file" "$expr" <<'EOF' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    sys.exit(0)
kind = sys.argv[2]
if kind == "health":
    if isinstance(d, dict):
        print(f"ok={d.get('ok')} version={d.get('version','?')} db={d.get('database','?')} uptime={d.get('uptimeSec','?')}s")
elif kind == "channels":
    if isinstance(d, list):
        en = [c.get("categorize") for c in d if isinstance(c, dict) and c.get("enabled") is True and c.get("categorize")]
        print(f"{len(en)}|{','.join(en)}")
elif kind == "version":
    if isinstance(d, dict):
        print(f"{d.get('name','?')} v{d.get('version','?')}")
elif kind == "stations_info":
    if isinstance(d, list):
        sid = sys.argv[3] if len(sys.argv) > 3 else "touhou"
        target = next((s for s in d if isinstance(s, dict) and s.get("id") == sid), None)
        if target:
            brs = [str(b.get("id")) for b in (target.get("bitrates") or []) if isinstance(b, dict) and b.get("enabled", True) is not False and b.get("id")]
            auth = "1" if target.get("streamAuthEnabled") else "0"
            cur = target.get("current") or {}
            print(f"{len(d)}|{target.get('listeners',0)}|{target.get('trackCount',0)}|{','.join(brs)}|{auth}|{cur.get('trackId','')}")
        else:
            print(f"{len(d)}|0|0||0|")
elif kind == "playlist_cover":
    if isinstance(d, list):
        for item in d:
            if isinstance(item, dict) and item.get("coverUrl"):
                print(str(item["coverUrl"]))
                break
EOF
    fi
}

json_summary() {
    local mode="$1"
    local file="$2"
    local arg3="${3:-}"
    [[ ! -s "$file" ]] && return 0
    if [[ "$JSON_TOOL" == "python3" ]]; then
        parse_json_field "$file" "$mode" "$arg3"
        return 0
    elif [[ "$JSON_TOOL" == "jq" ]]; then
        case "$mode" in
            health)
                jq -r '"ok=\(.ok) version=\(.version // "?") db=\(.database // "?") uptime=\(.uptimeSec // "?")s"' "$file" 2>/dev/null || true
                ;;
            channels)
                jq -r '[ .[] | select(.enabled == true and (.categorize // "") != "") | .categorize ] | "\(length)|\(join(","))"' "$file" 2>/dev/null || true
                ;;
            version)
                jq -r '"\(.name // "?") v\(.version // "?")"' "$file" 2>/dev/null || true
                ;;
            stations_info)
                jq -r --arg sid "$arg3" '
                    (length) as $n |
                    (first(.[] | select(.id == $sid)) // {}) as $s |
                    ([($s.bitrates // [])[] | select(.enabled != false and (.id // "") != "") | .id] | join(",")) as $brs |
                    "\($n)|\($s.listeners // 0)|\($s.trackCount // 0)|\($brs)|\(if $s.streamAuthEnabled == true then "1" else "0" end)|\($s.current.trackId // "")"
                ' "$file" 2>/dev/null || true
                ;;
            playlist_cover)
                jq -r '[ .[]? | select((.coverUrl // "") != "") | .coverUrl ][0] // ""' "$file" 2>/dev/null || true
                ;;
        esac
    elif [[ "$JSON_TOOL" == "jxa" ]]; then
        osascript -l JavaScript - "$file" "$mode" "$arg3" <<'EOF' 2>/dev/null || true
function run(argv) {
    try {
        var data = $.NSFileManager.defaultManager.contentsAtPath(argv[0]);
        if (!data) return "";
        var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
        var d = JSON.parse(str);
        var mode = argv[1];
        if (mode === "health" && d) {
            return "ok=" + d.ok + " version=" + (d.version || "?") + " db=" + (d.database || "?") + " uptime=" + (d.uptimeSec || "?") + "s";
        } else if (mode === "channels" && Array.isArray(d)) {
            var en = [];
            for (var i = 0; i < d.length; i++) if (d[i] && d[i].enabled === true && d[i].categorize) en.push(d[i].categorize);
            return en.length + "|" + en.join(",");
        } else if (mode === "version" && d) {
            return (d.name || "?") + " v" + (d.version || "?");
        } else if (mode === "stations_info" && Array.isArray(d)) {
            var sid = argv[2] || "touhou", target = null;
            for (var i = 0; i < d.length; i++) if (d[i] && d[i].id === sid) { target = d[i]; break; }
            if (!target) return d.length + "|0|0||0|";
            var brs = [];
            var bs = target.bitrates || [];
            for (var i = 0; i < bs.length; i++) if (bs[i] && bs[i].enabled !== false && bs[i].id) brs.push(bs[i].id);
            var tid = (target.current && target.current.trackId) ? target.current.trackId : "";
            return d.length + "|" + (target.listeners || 0) + "|" + (target.trackCount || 0) + "|" + brs.join(",") + "|" + (target.streamAuthEnabled === true ? "1" : "0") + "|" + tid;
        } else if (mode === "playlist_cover" && Array.isArray(d)) {
            for (var i = 0; i < d.length; i++) {
                if (d[i] && d[i].coverUrl) return String(d[i].coverUrl);
            }
        }
    } catch (e) {}
    return "";
}
EOF
    fi
}

calc_timing_ms() {
    # 输入: t_dns t_conn t_tls t_ttfb t_total -> 输出: dns_ms tcp_ms tls_ms proc_ms ttfb_ms total_ms
    awk -v d="$1" -v c="$2" -v a="$3" -v s="$4" -v t="$5" 'BEGIN {
        dns = d * 1000;
        tcp = (c > d ? c - d : 0) * 1000;
        tls = (a > c ? a - c : 0) * 1000;
        base = (a > 0 ? a : (c > 0 ? c : d));
        proc = (s > base ? s - base : 0) * 1000;
        ttfb = s * 1000;
        tot = t * 1000;
        printf "%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\n", dns, tcp, tls, proc, ttfb, tot;
    }'
}

get_dns_summary() {
    local servers=""
    if [[ -r /etc/resolv.conf ]]; then
        servers=$(awk '/^nameserver[ \t]+/ {print $2}' /etc/resolv.conf 2>/dev/null | head -n 3 | paste -sd ',' -)
    fi
    [[ -z "$servers" ]] && servers="系统默认解析器"
    echo "$servers"
}

resolve_candidate_ips() {
    local host="$1"
    local want_v4=1 want_v6=1
    [[ "$IP_MODE" == "ipv4" ]] && want_v6=0
    [[ "$IP_MODE" == "ipv6" ]] && want_v4=0

    local raw_list=""
    if command -v getent >/dev/null 2>&1; then
        {
            [[ $want_v4 -eq 1 ]] && getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | head -n 6
            [[ $want_v6 -eq 1 ]] && getent ahostsv6 "$host" 2>/dev/null | awk 'tolower($1) !~ /^::ffff:/ {print $1}' | head -n 6
        } | awk '!seen[$0]++'
        return 0
    elif command -v dig >/dev/null 2>&1; then
        {
            [[ $want_v4 -eq 1 ]] && dig +short A "$host" 2>/dev/null | grep -E '^[0-9.]+$' | head -n 6
            [[ $want_v6 -eq 1 ]] && dig +short AAAA "$host" 2>/dev/null | grep -E '^[0-9a-fA-F:]+$' | grep -vi '^::ffff:' | head -n 6
        } | awk '!seen[$0]++'
        return 0
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$host" "$want_v4" "$want_v6" <<'EOF' 2>/dev/null || true
import socket, sys
host, w4, w6 = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
seen = []
for fam, enabled in ((socket.AF_INET, w4), (socket.AF_INET6, w6)):
    if not enabled:
        continue
    try:
        for res in socket.getaddrinfo(host, 443, fam, socket.SOCK_STREAM):
            ip = res[4][0]
            if fam == socket.AF_INET6 and ip.lower().startswith("::ffff:"):
                continue
            if ip not in seen:
                seen.append(ip)
    except Exception:
        pass
for ip in seen[:12]:
    print(ip)
EOF
        return 0
    fi
}

lookup_domain_ips() {
    local host="$1"
    local ips
    ips=$(resolve_candidate_ips "$host" | paste -sd ',' -)
    echo "${ips:-未解析}"
}

probe_all_candidate_ips() {
    local idx="$1"
    local nid="$2"
    local host="$3"
    local base_url="$4"

    local ips=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && ips+=("$line")
    done < <(resolve_candidate_ips "$host")

    local total=${#ips[@]}
    if [[ $total -eq 0 ]]; then
        return 0
    fi
    if [[ $total -lt 2 && $FORCE_ALL_IPS -eq 0 ]]; then
        return 0
    fi

    echo "    ${C_BOLD}多 IP 节点并行测速 (共 ${total} 个候选 IP):${C_RESET}"
    local pids=()
    local k=0
    local fmt='%{exitcode}|%{http_code}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}'
    for ip in "${ips[@]}"; do
        local connect_ip="$ip"
        local fam="IPv4"
        if [[ "$ip" == *:* ]]; then
            connect_ip="[${ip}]"
            fam="IPv6"
        fi
        local res_file="$TMP_DIR/allip_${nid}_${k}"
        local hdr_file="$TMP_DIR/allip_${nid}_${k}.hdr"
        (
            local raw rc=0
            raw=$(curl -sS -D "$hdr_file" -o /dev/null --connect-timeout 4 --max-time 12 \
                --connect-to "${host}:443:${connect_ip}:443" \
                -w "$fmt" "${base_url}/healthz" 2>/dev/null) || rc=$?
            [[ -z "$raw" ]] && raw="${rc:-1}|000|0|0|0|0"
            local ec code td tc ta ts
            IFS='|' read -r ec code td tc ta ts <<< "$raw"
            local tcp_ms tls_ms ttfb_ms
            tcp_ms=$(awk -v d="$td" -v c="$tc" 'BEGIN{printf "%.1f", (c>d?c-d:0)*1000}')
            tls_ms=$(awk -v c="$tc" -v a="$ta" 'BEGIN{printf "%.1f", (a>c?a-c:0)*1000}')
            ttfb_ms=$(awk -v s="$ts" 'BEGIN{printf "%.1f", s*1000}')
            local edge
            edge=$(detect_edge_label "$hdr_file")
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$ttfb_ms" "$code" "$ec" "$fam" "$ip" "$tcp_ms" "$tls_ms" "$edge" > "$res_file"
        ) &
        pids+=("$!")
        ((k++))
    done

    local p
    for p in "${pids[@]}"; do
        wait "$p" 2>/dev/null || true
    done

    local ok_rows="$TMP_DIR/allip_${nid}_ok"
    local fail_rows="$TMP_DIR/allip_${nid}_fail"
    : > "$ok_rows"
    : > "$fail_rows"

    for ((k = 0; k < total; k++)); do
        local rf="$TMP_DIR/allip_${nid}_${k}"
        [[ -s "$rf" ]] || continue
        local rline
        rline=$(cat "$rf")
        local r_code
        r_code=$(printf '%s' "$rline" | cut -d'|' -f2)
        if [[ "$r_code" == "200" ]]; then
            printf '%s\n' "$rline" >> "$ok_rows"
        else
            printf '%s\n' "$rline" >> "$fail_rows"
        fi
    done

    local rank=0 best_ip=""
    if [[ -s "$ok_rows" ]]; then
        while IFS='|' read -r r_ttfb r_code r_ec r_fam r_ip r_tcp r_tls r_edge; do
            ((rank++))
            local tag=""
            if [[ $rank -eq 1 ]]; then
                tag="  ${C_GREEN}★ 最快${C_RESET}"
                best_ip="$r_ip"
            fi
            printf "      ${C_GREEN}✔${C_RESET} [%s] %-32s HTTP %s | TCP %6sms | TLS %6sms | TTFB %7sms%s\n" \
                "$r_fam" "$r_ip" "$r_code" "$r_tcp" "$r_tls" "$r_ttfb" "$tag"
        done < <(sort -t'|' -k1,1n "$ok_rows")
    fi

    if [[ -s "$fail_rows" ]]; then
        while IFS='|' read -r r_ttfb r_code r_ec r_fam r_ip r_tcp r_tls r_edge; do
            printf "      ${C_RED}✘${C_RESET} [%s] %-32s 失败 (curl=%s, HTTP=%s)\n" \
                "$r_fam" "$r_ip" "$r_ec" "$r_code"
        done < "$fail_rows"
    fi

    if [[ -n "$best_ip" ]]; then
        REC_BEST_IP[$idx]="$best_ip"
        echo "      ${C_CYAN}↳ 最快节点直连命令: ./thmr-cli-linux.sh ${STATION_ID} $((idx + 1)) ${PROFILE_ID} ${IP_CLI_ARG} ${best_ip}${C_RESET}"
    fi
}

# ----------------- 标题与环境概览 -----------------
clear_header() {
    echo "${C_BOLD}==================================================================${C_RESET}"
    echo "${C_CYAN}             THMR 东方音乐电台 · 全链路网络诊断报告             ${C_RESET}"
    echo "${C_BOLD}==================================================================${C_RESET}"
    echo "  检测时间: $(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "  运行系统: $(uname -s) $(uname -m) | curl $(curl --version | awk 'NR==1{print $2}')"
    echo "  本机 DNS: $(get_dns_summary)"
    echo "  协议模式: ${C_GREEN}${IP_LABEL}${C_RESET} | 目标频道: ${C_MAGENTA}${STATION_ID}${C_RESET} | 目标音质: ${C_YELLOW}${PROFILE_ID}${C_RESET}"
    echo "  采样设置: ${SAMPLES} 次/节点 | 流采样窗口: ${STREAM_SEC}s | 多 IP 测速: $( [[ $PROBE_ALL_IPS -eq 1 ]] && echo "开启" || echo "跳过" )"
    echo "  节点绑定: zyghit(${ZYGHIT_CDN_LABEL}) | yunmoan(${YUNMOAN_CDN_LABEL}) | ESA(${ESA_CDN_LABEL})"
    echo "${C_BOLD}==================================================================${C_RESET}"
}

clear_header

# ----------------- 1. 系统 DNS 解析对比 -----------------
echo ""
echo "${C_BOLD}[1/4] 域名 DNS 解析状态${C_RESET}"
for dom in "thmr.yunmoan.cn" "radio.zyghit.cn" "radio.yunmoan.cn" "esa.radio.yunmoan.cn"; do
    resolved=$(lookup_domain_ips "$dom")
    printf "  %-24s -> %s\n" "$dom" "$resolved"
done

# ----------------- 2. 账号与控制后端检测 (thmr.yunmoan.cn) -----------------
echo ""
echo "${C_BOLD}[2/4] 控制与账号后端检测 (${ACCOUNT_API_BASE})${C_RESET}"

check_account_endpoint() {
    local path="$1"
    local label="$2"
    local method="${3:-GET}"
    local hdr="$TMP_DIR/acc_hdr" body="$TMP_DIR/acc_body"
    local extra=()
    [[ "$method" == "OPTIONS" ]] && extra=(-X OPTIONS)

    local fmt='%{exitcode}|%{http_code}|%{http_version}|%{remote_ip}|%{remote_port}|%{ssl_verify_result}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{size_download}|%{speed_download}'
    local res=""
    res=$(curl -sS -D "$hdr" -o "$body" --connect-timeout 6 --max-time 15 $IP_FLAG "${extra[@]}" -w "$fmt" "${ACCOUNT_API_BASE}${path}" 2>/dev/null) || true

    local ec code ver rip rport sslv t_d t_c t_a t_s t_t sz spd
    IFS='|' read -r ec code ver rip rport sslv t_d t_c t_a t_s t_t sz spd <<< "$res"
    local tms
    tms=$(calc_timing_ms "$t_d" "$t_c" "$t_a" "$t_s" "$t_t")
    local dns_ms tcp_ms tls_ms proc_ms ttfb_ms tot_ms
    IFS=$'\t' read -r dns_ms tcp_ms tls_ms proc_ms ttfb_ms tot_ms <<< "$tms"

    local edge_info
    edge_info=$(detect_edge_label "$hdr")
    local v_str
    v_str=$(format_http_ver "$ver")

    if [[ "$code" =~ ^(200|204)$ ]]; then
        printf "  ${C_GREEN}✔${C_RESET} %-28s HTTP %s (%s) | 服务器: %s | 延迟: DNS %sms / TCP %sms / TLS %sms / TTFB %sms\n" \
            "$label" "$code" "$v_str" "${rip:-?}" "$dns_ms" "$tcp_ms" "$tls_ms" "$ttfb_ms"
        echo "    ${C_DIM}边缘信息: ${edge_info} | TLS校验: $( [[ "$sslv" == "0" ]] && echo "正常" || echo "异常($sslv)" )${C_RESET}"
        if [[ "$path" == "/api/health" ]]; then
            local hsum
            hsum=$(json_summary health "$body")
            [[ -n "$hsum" ]] && echo "    ${C_CYAN}服务状态: ${hsum}${C_RESET}"
        elif [[ "$path" == "/api/channels" ]]; then
            local csum
            csum=$(json_summary channels "$body")
            if [[ -n "$csum" ]]; then
                local c_cnt="${csum%%|*}" c_ids="${csum#*|}"
                echo "    ${C_CYAN}启用频道 (${c_cnt} 个): ${c_ids}${C_RESET}"
            fi
        fi
    else
        if [[ "$path" == "/api/announcements" ]]; then
            printf "  ${C_YELLOW}⚠${C_RESET} %-28s 可选接口暂不可用 (curl=%s, HTTP=%s) | IP: %s | 耗时: %sms\n" \
                "$label" "${ec:-?}" "${code:-000}" "${rip:-?}" "$tot_ms"
        else
            printf "  ${C_RED}✘${C_RESET} %-28s 失败 (curl=%s, HTTP=%s) | IP: %s | 耗时: %sms\n" \
                "$label" "${ec:-?}" "${code:-000}" "${rip:-?}" "$tot_ms"
            if [[ "$IP_MODE" == "auto" && "$ec" == "28" && "$rip" == *:* ]]; then
                local v4_res v4_ec v4_code v4_rip v4_ttfb
                v4_res=$(curl -sS -D "$hdr" -o "$body" --connect-timeout 5 --max-time 10 -4 "${extra[@]}" -w "$fmt" "${ACCOUNT_API_BASE}${path}" 2>/dev/null) || true
                IFS='|' read -r v4_ec v4_code _ v4_rip _ _ _ _ _ v4_ttfb _ _ _ <<< "$v4_res"
                if [[ "$v4_code" =~ ^(200|204)$ ]]; then
                    local v4_ms
                    v4_ms=$(awk -v x="${v4_ttfb:-0}" 'BEGIN{printf "%.1f", x*1000}')
                    echo "    ${C_YELLOW}↳ IPv6 回源超时，试探 IPv4 (${v4_rip}) ✔ HTTP ${v4_code} (TTFB ${v4_ms}ms) — 建议加 -4 运行${C_RESET}"
                fi
            fi
        fi
    fi
}

check_account_endpoint "/api/health" "GET /api/health"
check_account_endpoint "/api/channels" "GET /api/channels"
check_account_endpoint "/api/announcements" "GET /api/announcements"
check_account_endpoint "/api/stations/${STATION_ID}/feedback" "OPTIONS .../feedback" "OPTIONS"

# ----------------- 3. 音频流节点详细检测 -----------------
echo ""
echo "${C_BOLD}[3/4] 音频节点延迟、服务端与带宽实测${C_RESET}"

NODE_IDS=("zyghit" "yunmoan" "esa")
NODE_HOSTS=("radio.zyghit.cn" "radio.yunmoan.cn" "esa.radio.yunmoan.cn")
NODE_NAMES=("国内音频源 (radio.zyghit.cn | ${ZYGHIT_CDN_LABEL})" "国际音频源 (radio.yunmoan.cn | ${YUNMOAN_CDN_LABEL})" "阿里 ESA 节点 (esa.radio.yunmoan.cn | ${ESA_CDN_LABEL})")
NODE_URLS=("https://radio.zyghit.cn" "https://radio.yunmoan.cn" "https://esa.radio.yunmoan.cn")
NODE_INPUTS=("$ZYGHIT_CDN_INPUT" "$YUNMOAN_CDN_INPUT" "$ESA_CDN_INPUT")

# 汇总结果数组（用于末尾对比推荐）
REC_NODE_STATUS=()
REC_AVG_TCP=()
REC_AVG_TTFB=()
REC_JITTER=()
REC_ASSET_KBPS=()
REC_STREAM_TTFB=()
REC_STREAM_KBPS=()
REC_STREAM_CODE=()
REC_SCORE=()
REC_MAX_PROFILE=()
REC_REMOTE_IP=()
REC_BEST_IP=("" "" "")

TARGET_KBPS=320
if [[ "$PROFILE_ID" =~ ^([0-9]+)k$ ]]; then
    TARGET_KBPS="${BASH_REMATCH[1]}"
fi

for idx in 0 1 2; do
    nid="${NODE_IDS[$idx]}"
    nhost="${NODE_HOSTS[$idx]}"
    nname="${NODE_NAMES[$idx]}"
    nbase="${NODE_URLS[$idx]}"
    nmode="custom"
    case "$idx" in
        0) CURRENT_CDN_ARGS=("${ZYGHIT_CDN_ARGS[@]}") ;;
        1) CURRENT_CDN_ARGS=("${YUNMOAN_CDN_ARGS[@]}") ;;
        2) CURRENT_CDN_ARGS=("${ESA_CDN_ARGS[@]}") ;;
    esac

    echo ""
    echo "${C_MAGENTA}▶ 节点 $((idx + 1))/3: ${nname}${C_RESET}"
    echo "  ----------------------------------------------------------------"

    if [[ $PROBE_ALL_IPS -eq 1 ]]; then
        probe_all_candidate_ips "$idx" "$nid" "$nhost" "$nbase"
    fi

    # 3.1 多轮 /healthz 探活与 RTT/TTFB 抖动采样
    ok_cnt=0
    last_rip="" last_rport="" last_ver="" last_ssl="" last_edge=""
    last_dns="" last_tcp="" last_tls="" last_proc=""
    last_err_ec="" last_err_code="" last_err_ip=""
    sum_tcp="0" sum_ttfb="0" min_ttfb="" max_ttfb=""
    prev_ttfb="" sum_jitter="0" jitter_cnt=0

    for ((s = 1; s <= SAMPLES; s++)); do
        h_hdr="$TMP_DIR/hz_${nid}_${s}.hdr"
        h_body="$TMP_DIR/hz_${nid}_${s}.body"
        res=$(probe_once "${nbase}/healthz" "$nmode" "0" 12 "$h_hdr" "$h_body")
        IFS='|' read -r ec code ver rip rport sslv t_d t_c t_a t_s t_t sz spd <<< "$res"
        tms=$(calc_timing_ms "$t_d" "$t_c" "$t_a" "$t_s" "$t_t")
        IFS=$'\t' read -r dns_ms tcp_ms tls_ms proc_ms ttfb_ms tot_ms <<< "$tms"

        if [[ "$code" == "200" ]]; then
            ((ok_cnt++))
            last_rip="$rip"
            last_rport="$rport"
            last_ver=$(format_http_ver "$ver")
            last_ssl="$sslv"
            last_edge=$(detect_edge_label "$h_hdr")
            last_dns="$dns_ms"
            last_tcp="$tcp_ms"
            last_tls="$tls_ms"
            last_proc="$proc_ms"

            sum_tcp=$(awk -v a="$sum_tcp" -v b="$tcp_ms" 'BEGIN{printf "%.3f", a+b}')
            sum_ttfb=$(awk -v a="$sum_ttfb" -v b="$ttfb_ms" 'BEGIN{printf "%.3f", a+b}')
            if [[ -z "$min_ttfb" ]] || awk -v x="$ttfb_ms" -v y="$min_ttfb" 'BEGIN{exit !(x<y)}'; then min_ttfb="$ttfb_ms"; fi
            if [[ -z "$max_ttfb" ]] || awk -v x="$ttfb_ms" -v y="$max_ttfb" 'BEGIN{exit !(x>y)}'; then max_ttfb="$ttfb_ms"; fi
            if [[ -n "$prev_ttfb" ]]; then
                diff_j=$(awk -v x="$ttfb_ms" -v y="$prev_ttfb" 'BEGIN{d=x-y; if(d<0)d=-d; printf "%.3f", d}')
                sum_jitter=$(awk -v a="$sum_jitter" -v b="$diff_j" 'BEGIN{printf "%.3f", a+b}')
                ((jitter_cnt++))
            fi
            prev_ttfb="$ttfb_ms"
        else
            last_err_ec="$ec"
            last_err_code="$code"
            last_err_ip="${rip:-?}"
        fi
    done

    if [[ $ok_cnt -eq 0 ]]; then
        echo "  ${C_RED}✘ 节点不可达 (/healthz ${SAMPLES} 次采样全部失败: curl=${last_err_ec:-?}, HTTP=${last_err_code:-000}, IP=${last_err_ip:-?})${C_RESET}"
        REC_NODE_STATUS[$idx]="不可达"
        REC_AVG_TCP[$idx]="-"
        REC_AVG_TTFB[$idx]="-"
        REC_JITTER[$idx]="-"
        REC_ASSET_KBPS[$idx]="0"
        REC_STREAM_TTFB[$idx]="-"
        REC_STREAM_KBPS[$idx]="0"
        REC_STREAM_CODE[$idx]="${last_err_code:-000}"
        REC_SCORE[$idx]="-1"
        REC_MAX_PROFILE[$idx]="不可用"
        REC_REMOTE_IP[$idx]="${last_err_ip:-?}"
        continue
    fi

    avg_tcp=$(awk -v s="$sum_tcp" -v n="$ok_cnt" 'BEGIN{printf "%.1f", s/n}')
    avg_ttfb=$(awk -v s="$sum_ttfb" -v n="$ok_cnt" 'BEGIN{printf "%.1f", s/n}')
    avg_jitter="0.0"
    [[ $jitter_cnt -gt 0 ]] && avg_jitter=$(awk -v s="$sum_jitter" -v n="$jitter_cnt" 'BEGIN{printf "%.1f", s/n}')

    echo "  ${C_GREEN}✔${C_RESET} 连通可用: ${ok_cnt}/${SAMPLES} 成功 | 响应 IP: ${C_BOLD}${last_rip}:${last_rport}${C_RESET} (${last_ver}, TLS=$( [[ "$last_ssl" == "0" ]] && echo "正常" || echo "异常" ))"
    echo "    边缘服务: ${last_edge}"
    echo "    延迟拆解: DNS ${last_dns}ms | TCP握手 ${last_tcp}ms (均值 ${avg_tcp}ms) | TLS ${last_tls}ms | 首包 TTFB 均值 ${avg_ttfb}ms (最小 ${min_ttfb} / 最大 ${max_ttfb} / 抖动 ${avg_jitter}ms)"

    # 3.2 版本与频道摘要 (/api/version + /api/stations)
    v_hdr="$TMP_DIR/ver_${nid}.hdr" v_body="$TMP_DIR/ver_${nid}.body"
    probe_once "${nbase}/api/version" "$nmode" "0" 6 "$v_hdr" "$v_body" >/dev/null
    ver_str=$(json_summary version "$v_body")

    st_hdr="$TMP_DIR/st_${nid}.hdr" st_body="$TMP_DIR/st_${nid}.body"
    probe_once "${nbase}/api/stations" "$nmode" "0" 10 "$st_hdr" "$st_body" >/dev/null
    st_info=$(json_summary stations_info "$st_body" "$STATION_ID")

    track_id_for_cover=""
    stream_auth_flag="0"
    if [[ -n "$st_info" ]]; then
        IFS='|' read -r st_cnt st_lis st_trk st_brs stream_auth_flag track_id_for_cover <<< "$st_info"
        echo "    后端信息: ${ver_str:-radio} | 频道总数: ${st_cnt} | ${STATION_ID}: 曲目 ${st_trk} 首, 在线 ${st_lis} 人, 码率 [${st_brs}]$( [[ "$stream_auth_flag" == "1" ]] && echo " [需鉴权]" )"
    else
        [[ -n "$ver_str" ]] && echo "    后端信息: ${ver_str}"
    fi

    # 3.3 非限速突发带宽估算（优先原图封面；若当前曲目无封面则从 /playlist 取首张原图封面；仍无则用 /playlist）
    asset_kbps="0"
    asset_note="无有效样本"
    a_hdr="$TMP_DIR/asset_${nid}.hdr"
    pl_body="$TMP_DIR/pl_${nid}.body"
    a_url=""
    asset_src="原图封面"
    if [[ -n "$track_id_for_cover" ]]; then
        a_url="${nbase}/api/stations/${STATION_ID}/tracks/${track_id_for_cover}/cover"
    else
        a_url="${nbase}/api/stations/${STATION_ID}/cover"
    fi
    a_res=$(probe_once "$a_url" "$nmode" "1" 10 "$a_hdr" "/dev/null")
    IFS='|' read -r a_ec a_code _ _ _ _ _ _ _ a_ttfb a_tot a_sz _ <<< "$a_res"

    if [[ "$a_code" != "200" || "${a_sz:-0}" -lt 32768 ]]; then
        pl_res=$(probe_once "${nbase}/api/stations/${STATION_ID}/playlist" "$nmode" "1" 10 "$a_hdr" "$pl_body")
        IFS='|' read -r pl_ec pl_code _ _ _ _ _ _ _ pl_ttfb pl_tot pl_sz _ <<< "$pl_res"
        pl_cov=""
        [[ "$pl_code" == "200" ]] && pl_cov=$(json_summary playlist_cover "$pl_body")
        if [[ -n "$pl_cov" ]]; then
            [[ "$pl_cov" == http* ]] || pl_cov="${nbase}${pl_cov}"
            c_res=$(probe_once "$pl_cov" "$nmode" "1" 12 "$a_hdr" "/dev/null")
            IFS='|' read -r c_ec c_code _ _ _ _ _ _ _ c_ttfb c_tot c_sz _ <<< "$c_res"
            if [[ "$c_code" == "200" && "${c_sz:-0}" -ge 32768 ]]; then
                a_ec="$c_ec" a_code="$c_code" a_ttfb="$c_ttfb" a_tot="$c_tot" a_sz="$c_sz"
                asset_src="原图封面"
            else
                a_ec="$pl_ec" a_code="$pl_code" a_ttfb="$pl_ttfb" a_tot="$pl_tot" a_sz="$pl_sz"
                asset_src="/playlist(小样本)"
            fi
        else
            a_ec="$pl_ec" a_code="$pl_code" a_ttfb="$pl_ttfb" a_tot="$pl_tot" a_sz="$pl_sz"
            asset_src="/playlist(小样本)"
        fi
    fi

    asset_dt="0"
    if [[ "$a_code" == "200" && "${a_sz:-0}" -gt 0 ]]; then
        asset_calc=$(awk -v sz="$a_sz" -v s="$a_ttfb" -v t="$a_tot" 'BEGIN{
            dt = t - s;
            if (dt < 0.01) dt = 0.01;
            kbps = (sz * 8.0) / dt / 1000.0;
            kbs = sz / dt / 1024.0;
            printf "%.1f\t%.1f\t%.1f\t%.2f", kbps, kbs, sz / 1024.0, dt;
        }')
        IFS=$'\t' read -r asset_kbps asset_kbs asset_kb asset_dt <<< "$asset_calc"
        burst_tag=""
        if awk -v dt="$asset_dt" -v sz="$a_sz" 'BEGIN{exit !(dt < 0.10 && sz < 204800)}'; then
            burst_tag=" [边缘缓存短时突发]"
        fi
        asset_note="${asset_src} ${asset_kb} KiB / ${asset_dt}s → $(format_kbps_human "$asset_kbps") (${asset_kbs} KiB/s)${burst_tag}"
        echo "    参考带宽: ${C_CYAN}${asset_note}${C_RESET}"
    else
        echo "    参考带宽: ${C_YELLOW}未能取得足够静态资产样本 (HTTP ${a_code}, ${a_sz:-0} B)${C_RESET}"
    fi

    # 3.4 真实音频流探测与持续拉流实测 (/live 优先，404 自动回退 /radio)
    live_url=$(append_token "${nbase}/live/${STATION_ID}/${PROFILE_ID}")
    radio_url=$(append_token "${nbase}/radio/${STATION_ID}/${PROFILE_ID}")
    used_route="/live"
    s_hdr="$TMP_DIR/stream_${nid}.hdr"
    max_stream_wait=$((STREAM_SEC + 7))

    s_res=$(probe_once "$live_url" "$nmode" "1" "$max_stream_wait" "$s_hdr" "/dev/null")
    IFS='|' read -r s_ec s_code s_ver s_rip _ _ s_d s_c s_a s_ttfb s_tot s_sz _ <<< "$s_res"
    if [[ "$s_code" == "404" ]]; then
        used_route="/radio"
        s_res=$(probe_once "$radio_url" "$nmode" "1" "$max_stream_wait" "$s_hdr" "/dev/null")
        IFS='|' read -r s_ec s_code s_ver s_rip _ _ s_d s_c s_a s_ttfb s_tot s_sz _ <<< "$s_res"
    fi

    s_ctype=$(extract_header "$s_hdr" "content-type")
    s_icybr=$(extract_header "$s_hdr" "icy-br")
    s_ttfb_ms=$(awk -v x="${s_ttfb:-0}" 'BEGIN{printf "%.0f", x*1000}')

    stream_kbps="0"
    rec_profile="不可用"
    node_status="异常"

    if [[ "$s_code" == "401" || "$s_code" == "403" ]]; then
        echo "    音频流测: ${C_YELLOW}⚠ HTTP ${s_code} (${used_route}) — 该频道已开启 streamAuth 鉴权，请用 --token 传入有效令牌${C_RESET}"
        node_status="需鉴权(${s_code})"
    elif [[ "$s_code" == "200" && "${s_sz:-0}" -gt 0 ]]; then
        s_calc=$(awk -v sz="$s_sz" -v s="$s_ttfb" -v t="$s_tot" -v tgt="$TARGET_KBPS" 'BEGIN{
            dt = t - s;
            if (dt < 0.05) dt = 0.05;
            kbps = (sz * 8.0) / dt / 1000.0;
            kbs = sz / dt / 1024.0;
            ratio = kbps / tgt;
            printf "%.1f\t%.1f\t%.2f\t%.2f", kbps, kbs, dt, ratio;
        }')
        IFS=$'\t' read -r stream_kbps stream_kbs stream_dt stream_ratio <<< "$s_calc"
        stream_kb=$(awk -v sz="$s_sz" 'BEGIN{printf "%.1f", sz/1024.0}')

        echo "    音频流测: ${C_GREEN}✔ HTTP 200${C_RESET} (${used_route} | ${s_ctype:-audio/mpeg}${s_icybr:+, icy-br=${s_icybr}k})"
        echo "              首包音频延迟: ${C_BOLD}${s_ttfb_ms}ms${C_RESET} | 持续接收 ${stream_kb} KiB / ${stream_dt}s → 实测流速率 ${C_CYAN}${stream_kbps} kbps${C_RESET} (${stream_kbs} KiB/s, ${stream_ratio}x 目标 ${TARGET_KBPS}k)"

        # 直播流若已明显慢于目标码率 (sr < 0.85)，说明真实连续拉流上限只有 stream_kbps，不能用缓存静态资源突发速度虚高推荐
        rec_profile=$(awk -v ab="$asset_kbps" -v adt="$asset_dt" -v sb="$stream_kbps" -v sr="$stream_ratio" -v tgt="$TARGET_KBPS" 'BEGIN{
            if (sr < 0.85) {
                if (sb >= 134) print "128k (标准音质)";
                else if (sb >= 100) print "96k (轻量弱网)";
                else print "弱网(<96k易卡顿)";
            } else {
                if (tgt >= 320 || (ab >= 480 && adt >= 0.15)) print "320k (极高音质)";
                else if (tgt >= 128 || (ab >= 200 && adt >= 0.15)) print "128k (标准音质)";
                else print "96k (轻量弱网)";
            }
        }')

        if awk -v sr="$stream_ratio" 'BEGIN{exit !(sr >= 0.85)}'; then
            node_status="稳定可用"
        else
            node_status="流偏慢(${stream_ratio}x)"
        fi
    else
        echo "    音频流测: ${C_RED}✘ 失败 (curl=${s_ec:-?}, HTTP=${s_code:-000}, 已收 ${s_sz:-0} B, TTFB=${s_ttfb_ms}ms)${C_RESET}"
        node_status="流失败(${s_code:-000})"
    fi

    # 评分计算（高分优先：可用性 + 流延迟表现 + 带宽 + 抖动惩罚）
    score=$(awk -v st="$node_status" -v sttfb="$s_ttfb_ms" -v h_ttfb="$avg_ttfb" -v jit="$avg_jitter" -v bw="$asset_kbps" 'BEGIN{
        if (st == "稳定可用") base = 1000;
        else if (index(st, "流偏慢") == 1) base = 400;
        else base = 0;
        bw_bonus = (bw > 5000 ? 5000 : bw) / 50.0;
        lat_pen = (sttfb > 0 ? sttfb : h_ttfb) / 25.0 + jit / 15.0;
        printf "%.1f", base + bw_bonus - lat_pen;
    }')

    REC_NODE_STATUS[$idx]="$node_status"
    REC_AVG_TCP[$idx]="${avg_tcp}ms"
    REC_AVG_TTFB[$idx]="${avg_ttfb}ms"
    REC_JITTER[$idx]="${avg_jitter}ms"
    REC_ASSET_KBPS[$idx]="$asset_kbps"
    REC_STREAM_TTFB[$idx]="${s_ttfb_ms}ms"
    REC_STREAM_KBPS[$idx]="$stream_kbps"
    REC_STREAM_CODE[$idx]="$s_code"
    REC_SCORE[$idx]="$score"
    REC_MAX_PROFILE[$idx]="$rec_profile"
    REC_REMOTE_IP[$idx]="${last_rip:-?}"
done

# ----------------- 4. 综合对比表与推荐 -----------------
pad_col() {
    local text="$1"
    local width="$2"
    local chars="${#text}"
    local bytes
    bytes=$(LC_ALL=C printf '%s' "$text" | wc -c | tr -d ' ')
    local cjk=$(( (bytes - chars) / 2 ))
    local dwidth=$((chars + cjk))
    local pad=$((width - dwidth))
    [[ $pad -lt 1 ]] && pad=1
    printf '%s%*s' "$text" "$pad" ""
}

echo ""
echo "${C_BOLD}[4/4] 各节点综合对比与播放建议${C_RESET}"
printf "  %s%s%s%s%s%s%s%s%s\n" \
    "$(pad_col '节点' 14)" "$(pad_col '状态' 15)" "$(pad_col '响应IP' 26)" \
    "$(pad_col 'TCP延迟' 10)" "$(pad_col '抖动' 10)" "$(pad_col '流首包' 9)" \
    "$(pad_col '流实测' 11)" "$(pad_col '参考带宽' 12)" "$(pad_col '最高稳定音质' 16)"
echo "  -----------------------------------------------------------------------------------------------------------------------------"

best_idx=-1
best_score="-9999"
short_labels=("国内 zyghit" "国际 yunmoan" "阿里 ESA")
for idx in 0 1 2; do
    bw_disp="-"
    if awk -v x="${REC_ASSET_KBPS[$idx]}" 'BEGIN{exit !(x > 0)}'; then
        bw_disp=$(awk -v x="${REC_ASSET_KBPS[$idx]}" 'BEGIN{
            if (x >= 1000) printf "%.1f Mbps", x/1000.0; else printf "%.0f kbps", x;
        }')
    fi
    sbw_disp="-"
    if awk -v x="${REC_STREAM_KBPS[$idx]}" 'BEGIN{exit !(x > 0)}'; then
        sbw_disp=$(awk -v x="${REC_STREAM_KBPS[$idx]}" 'BEGIN{printf "%.0f kbps", x}')
    fi
    printf "  %s%s%s%s%s%s%s%s%s\n" \
        "$(pad_col "${short_labels[$idx]}" 14)" \
        "$(pad_col "${REC_NODE_STATUS[$idx]}" 15)" \
        "$(pad_col "${REC_REMOTE_IP[$idx]}" 26)" \
        "$(pad_col "${REC_AVG_TCP[$idx]}" 10)" \
        "$(pad_col "${REC_JITTER[$idx]}" 10)" \
        "$(pad_col "${REC_STREAM_TTFB[$idx]}" 9)" \
        "$(pad_col "$sbw_disp" 11)" \
        "$(pad_col "$bw_disp" 12)" \
        "$(pad_col "${REC_MAX_PROFILE[$idx]}" 16)"

    if awk -v a="${REC_SCORE[$idx]}" -v b="$best_score" 'BEGIN{exit !(a > b)}'; then
        best_score="${REC_SCORE[$idx]}"
        best_idx="$idx"
    fi
done

echo ""
if [[ $best_idx -ge 0 ]] && awk -v s="$best_score" 'BEGIN{exit !(s > 0)}'; then
    rec_src=$((best_idx + 1))
    rec_prof_name="${REC_MAX_PROFILE[$best_idx]}"
    rec_prof_id="${rec_prof_name%% *}"
    [[ "$rec_prof_id" != "320k" && "$rec_prof_id" != "128k" && "$rec_prof_id" != "96k" ]] && rec_prof_id="96k"

    echo "  ${C_GREEN}★ 推荐线路:${C_RESET} ${C_BOLD}${NODE_NAMES[$best_idx]}${C_RESET} (响应 IP: ${REC_REMOTE_IP[$best_idx]}, 流首包: ${REC_STREAM_TTFB[$best_idx]})"
    echo "  ${C_GREEN}★ 推荐音质:${C_RESET} ${C_BOLD}${rec_prof_name}${C_RESET}（注：直播流本身受服务端按目标码率限速，参考带宽基于静态资源突发实测）"
    extra_cmd=""
    if [[ -n "${NODE_INPUTS[$best_idx]}" ]]; then
        extra_cmd=" ${NODE_INPUTS[$best_idx]}"
    elif [[ -n "${REC_BEST_IP[$best_idx]}" ]]; then
        extra_cmd=" ${REC_BEST_IP[$best_idx]}"
    fi
    echo "  ${C_CYAN}▶ 推荐启动:${C_RESET} ./thmr-cli-linux.sh ${STATION_ID} ${rec_src} ${rec_prof_id} ${IP_CLI_ARG}${extra_cmd}"
else
    echo "  ${C_RED}⚠ 所有节点音频流均不可用或需鉴权，请检查本机网络、防火墙或 --token / --ipv4 参数。${C_RESET}"
fi
echo "${C_BOLD}==================================================================${C_RESET}"
