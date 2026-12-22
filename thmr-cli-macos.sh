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

# ----------------- 0. 环境与安全防呆拦截 -----------------
# 1. 拦截非 macOS 系统
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo -e "\n\033[1;31m[错误] 本脚本为 macOS 专用定制版本！\033[0m"
    echo -e "\033[1;33mLinux 环境请直接运行: ./thmr-cli-linux.sh\033[0m\n"
    exit 1
fi

# 2. 严禁以 root 身份直接执行
if [[ $EUID -eq 0 ]]; then
    echo -e "\n\033[1;31m[安全拦截] 严禁以 root 身份直接执行本脚本！\033[0m"
    echo -e "\033[1;33m说明：音视频播放属于用户层操作，遵循最小权限原则，无需 sudo。\033[0m"
    echo -e "\033[1;32m请切换为普通用户后重新执行: ./thmr-cli-macos.sh\033[0m\n"
    exit 1
fi

API_BASE="https://radio.yunmoan.cn"
ACCOUNT_API_BASE="https://thmr.yunmoan.cn"
API_CHANNELS_URL="${ACCOUNT_API_BASE}/api/channels"
API_STATIONS_URL="${API_BASE}/api/stations"
API_ANNOUNCEMENTS_URL="${ACCOUNT_API_BASE}/api/announcements"
TOUHOUDB_API_BASE="https://touhoudb.com"
TOUHOUDB_UA="thmr-cli-macos/1.0 (https://github.com/syameimaru-ayaya/thmr-cli)"
PLAYER_VERSION="1.2.2"
CACHE_DIR="$HOME/.cache/thmr-cli"
SWIFT_BIN="$CACHE_DIR/thmr-player-macos-v${PLAYER_VERSION}"
CTRL_SOCK="/tmp/thmr_ctrl_${UID}_$$.sock"
FIFO_PATH="/tmp/thmr_stream_${UID}_$$.fifo"
LOG_FILE=$(mktemp /tmp/thmr_radio_log.XXXXXX)
STATUS_FILE=$(mktemp /tmp/thmr_status.XXXXXX)
STATUS_RAW=$(mktemp /tmp/thmr_raw.XXXXXX)
STATUS_SCRIPT=$(mktemp /tmp/thmr_parser.XXXXXX)
CHANNELS_RAW=$(mktemp /tmp/thmr_channels.XXXXXX)
STATIONS_RAW=$(mktemp /tmp/thmr_stations.XXXXXX)
ANNOUNCEMENTS_RAW=$(mktemp /tmp/thmr_announcements.XXXXXX)
TOUHOUDB_RAW=$(mktemp /tmp/thmr_touhoudb.XXXXXX)
THMR_STREAM_TOKEN="${THMR_STREAM_TOKEN:-}"
THMR_VOLUME="${THMR_VOLUME:-30}"
INIT_VOL=30
if [[ "$THMR_VOLUME" =~ ^[0-9]+$ ]]; then
    INIT_VOL="$THMR_VOLUME"
    [[ "$INIT_VOL" -lt 0 ]] && INIT_VOL=0
    [[ "$INIT_VOL" -gt 100 ]] && INIT_VOL=100
fi

PLAYER_BACKEND=""   # "native" 或 "vlc"
VLC_BIN=""
PLAYER_PID=""
CURL_PID=""
STATUS_FETCHER_PID=""

# 预先生成轻量 JXA JSON 解析器脚本（零外部依赖，毫秒级解析）
cat << 'EOF' > "$STATUS_SCRIPT"
function run(argv) {
    var path = argv[0];
    var fs = $.NSFileManager.defaultManager;
    var data = fs.contentsAtPath(path);
    if (!data) return "";
    var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
    try {
        var d = JSON.parse(str);
        var cur = d.current || {};
        var prev = d.previous || {};
        var artist = cur.artist || "未知艺术家";
        var title = cur.title || "未知曲目";
        var startedAt = cur.startedAtMs || 0;
        var duration = cur.durationSec || 0;
        var listeners = (d.totals && d.totals.listeners) != null ? d.totals.listeners : 0;
        var prevArtist = prev.artist || "";
        var prevTitle = prev.title || "";
        return [artist, title, startedAt, duration, listeners, prevArtist, prevTitle].join("\t");
    } catch(e) {
        return "";
    }
}
EOF

# ----------------- 1. 播放引擎探测 (方案1: 原生 AVPlayer / 备选: VLC) -----------------
find_vlc() {
    if [[ -x "/Applications/VLC.app/Contents/MacOS/VLC" ]]; then
        VLC_BIN="/Applications/VLC.app/Contents/MacOS/VLC"
        return 0
    elif [[ -x "$HOME/Applications/VLC.app/Contents/MacOS/VLC" ]]; then
        VLC_BIN="$HOME/Applications/VLC.app/Contents/MacOS/VLC"
        return 0
    elif command -v vlc >/dev/null 2>&1; then
        VLC_BIN="vlc"
        return 0
    elif command -v cvlc >/dev/null 2>&1; then
        VLC_BIN="cvlc"
        return 0
    fi
    return 1
}

find_native() {
    if [[ -x "$SWIFT_BIN" ]] || command -v swiftc >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

detect_engine() {
    # 允许用户通过环境变量强制指定引擎：THMR_ENGINE=native 或 THMR_ENGINE=vlc
    if [[ "$THMR_ENGINE" == "vlc" ]]; then
        if find_vlc; then
            PLAYER_BACKEND="vlc"
            return 0
        else
            echo -e "\033[1;31m[错误] 指定了 VLC 引擎，但未在系统或 /Applications 中找到 VLC！\033[0m"
            exit 1
        fi
    elif [[ "$THMR_ENGINE" == "native" ]]; then
        if find_native; then
            PLAYER_BACKEND="native"
            return 0
        else
            echo -e "\033[1;31m[错误] 指定了原生引擎，但未找到 swiftc 编译器！\033[0m"
            exit 1
        fi
    fi

    # 优先检测 1：macOS 原生 AVPlayer 引擎 (方案1 - 零第三方软件依赖)
    if find_native; then
        PLAYER_BACKEND="native"
        return 0
    fi

    # 备选检测 2：检测是否已安装桌面版 VLC.app 或命令行 VLC
    if find_vlc; then
        PLAYER_BACKEND="vlc"
        return 0
    fi

    # 备选检测 3：Conda 虚拟环境支持
    if command -v conda >/dev/null 2>&1; then
        echo -e "\033[1;33m[提示] 未发现原生 Swift 编译器和 VLC，检测到系统安装有 Conda。\033[0m"
        echo -e "\033[1;33m根据规范，若需使用 Conda/Python 安装依赖，请部署在名为 thmr 的专属虚拟环境中。\033[0m"
    fi

    echo -e "\n\033[1;31m[错误] 未能检测到可用的 macOS 播放后端！\033[0m"
    echo -e "\033[1;33m请选择以下任一方式就绪播放引擎（无需安装 Homebrew）：\033[0m"
    echo -e "  \033[1;32m方式 1 (推荐·原生引擎)\033[0m: 安装 macOS 开发者命令行工具（自动获得 swiftc）："
    echo -e "         xcode-select --install"
    echo -e "  \033[1;32m方式 2 (传统引擎)\033[0m: 下载官方 VLC 播放器并拖入「应用程序」目录即可："
    echo -e "         https://www.videolan.org/vlc/download-macosx.html\n"
    exit 1
}

# ----------------- 2. 编译并缓存 macOS 原生播放器 (方案1) -----------------
# 清理同一缓存目录下残留的旧版本原生播放器二进制文件（仅在当前版本已就绪时执行）
cleanup_old_native_players() {
    [[ -x "$SWIFT_BIN" && -d "$CACHE_DIR" ]] || return 0
    local old_bin
    for old_bin in "${CACHE_DIR}/thmr-player-macos" "${CACHE_DIR}"/thmr-player-macos-v*; do
        [[ ( -f "$old_bin" || -L "$old_bin" ) && "$old_bin" != "$SWIFT_BIN" ]] || continue
        rm -f "$old_bin" 2>/dev/null
    done
}

ensure_native_player() {
    if [[ -x "$SWIFT_BIN" ]]; then
        cleanup_old_native_players
        return 0
    fi

    mkdir -p "$CACHE_DIR"
    local swift_src="$CACHE_DIR/player.swift"

    echo -e "\033[1;34m[$(date '+%H:%M:%S')] 首次运行：正在就绪 macOS 原生 AVPlayer 播放引擎...\033[0m"

    cat << 'EOF' > "$swift_src"
import Foundation
import AVFoundation

extension Date {
    func formattedTime() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: self)
    }
}

final class RadioPlayer {
    let player: AVPlayer
    let socketPath: String
    let streamUrl: URL
    var serverFd: Int32 = -1
    var isRunning = true
    
    private var failCount = 0
    private var lastPlayTimestamp: Date = Date()
    private var isReconnecting = false
    private var isUserPaused = false
    
    init(url: URL, socketPath: String, initialVolume: Float = 0.3) {
        self.streamUrl = url
        self.socketPath = socketPath
        self.player = AVPlayer(url: url)
        self.player.volume = min(1.0, max(0.0, initialVolume))
        
        setupNotifications()
    }
    
    private func logTerminal(_ text: String) {
        let msg = "\r\u{001B}[K\(text)"
        if let tty = fopen("/dev/tty", "w") {
            fputs(msg, tty)
            fclose(tty)
        } else {
            fputs(msg, stderr)
        }
    }
    
    private func triggerReconnect() {
        guard isRunning && !isReconnecting && !isUserPaused else { return }
        isReconnecting = true
        
        let now = Date().timeIntervalSince(lastPlayTimestamp)
        if now >= 10.0 {
            failCount = 0
        }
        failCount += 1
        
        if failCount >= 5 {
            logTerminal("\u{001B}[1;31m[\(Date().formattedTime())] 连续重连失败达上限 (5/5)，停止重试。\u{001B}[0m\n")
            exit(1)
        }
        
        let delay: TimeInterval = 2.0
        logTerminal("\u{001B}[1;33m[\(Date().formattedTime())] 网络中断，\(Int(delay))秒后尝试自动重连 (连续失败: \(failCount)/5)...\u{001B}[0m")
        
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.isRunning else { return }
            self.isReconnecting = false
            guard !self.isUserPaused else { return }
            self.logTerminal("\u{001B}[1;34m[\(Date().formattedTime())] 正在重新连接音频流...\u{001B}[0m")
            let newItem = AVPlayerItem(url: self.streamUrl)
            self.player.replaceCurrentItem(with: newItem)
            self.player.play()
        }
    }
    
    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isRunning, !self.isUserPaused else { return }
            self.player.play()
        }
        
        NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.triggerReconnect()
        }
    }
    
    func start() {
        setupSocket()
        player.play()
        
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isRunning else { return }
            if self.isUserPaused || self.player.timeControlStatus == .playing {
                self.lastPlayTimestamp = Date()
            } else if let item = self.player.currentItem, item.status == .failed {
                self.triggerReconnect()
            }
        }
        
        let sockQueue = DispatchQueue(label: "com.thmr.socket", qos: .userInitiated)
        sockQueue.async { [weak self] in
            self?.socketLoop()
        }
    }
    
    private func setupSocket() {
        unlink(socketPath)
        serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFd >= 0 else {
            fputs("[Error] Socket creation failed\n", stderr)
            exit(1)
        }
        
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        let pathBytes = socketPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let rawPtr = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            for i in 0..<min(pathBytes.count, maxLen) {
                rawPtr[i] = pathBytes[i]
            }
        }
        
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(serverFd, sa, len)
            }
        }
        if bindRes != 0 || listen(serverFd, 10) != 0 {
            fputs("[Error] Socket bind/listen failed\n", stderr)
            exit(1)
        }
    }
    
    private func socketLoop() {
        var buf = [CChar](repeating: 0, count: 512)
        while isRunning {
            let clientFd = accept(serverFd, nil, nil)
            guard clientFd >= 0 else { continue }
            
            let bytesRead = read(clientFd, &buf, buf.count - 1)
            if bytesRead > 0 {
                buf[bytesRead] = 0
                let rawCmd = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
                let resp = processCommand(rawCmd)
                if !resp.isEmpty {
                    _ = resp.withCString { write(clientFd, $0, strlen($0)) }
                }
            }
            close(clientFd)
        }
    }
    
    private func processCommand(_ cmd: String) -> String {
        let tokens = cmd.split(separator: " ").map { String($0) }
        guard let action = tokens.first else { return "ERR\n" }
        
        var response = "OK\n"
        let group = DispatchGroup()
        group.enter()
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { group.leave(); return }
            switch action {
            case "volup":
                let delta: Float = (tokens.count > 1 ? Float(tokens[1]) : nil) ?? 5.0
                self.player.volume = min(1.0, max(0.0, self.player.volume + (delta / 100.0)))
                response = "VOL \(Int(round(self.player.volume * 100)))\n"
            case "voldown":
                let delta: Float = (tokens.count > 1 ? Float(tokens[1]) : nil) ?? 5.0
                self.player.volume = min(1.0, max(0.0, self.player.volume - (delta / 100.0)))
                response = "VOL \(Int(round(self.player.volume * 100)))\n"
            case "setvol":
                if tokens.count > 1, let v = Float(tokens[1]) {
                    self.player.volume = min(1.0, max(0.0, v / 100.0))
                }
                response = "VOL \(Int(round(self.player.volume * 100)))\n"
            case "getvol":
                response = "VOL \(Int(round(self.player.volume * 100)))\n"
            case "mute":
                self.player.isMuted.toggle()
                response = self.player.isMuted ? "MUTED\n" : "UNMUTED\n"
            case "pause":
                self.isUserPaused = true
                self.player.pause()
                response = "PAUSED\n"
            case "resume":
                self.isUserPaused = false
                self.player.play()
                response = "PLAYING\n"
            case "toggle":
                if !self.isUserPaused && self.player.timeControlStatus != .paused {
                    self.isUserPaused = true
                    self.player.pause()
                    response = "PAUSED\n"
                } else {
                    self.isUserPaused = false
                    self.player.play()
                    response = "PLAYING\n"
                }
            case "status":
                let st = (self.isUserPaused || self.player.timeControlStatus == .paused) ? "PAUSED" : "PLAYING"
                response = "\(st) \(Int(round(self.player.volume * 100)))\n"
            case "quit":
                self.isRunning = false
                response = "BYE\n"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    exit(0)
                }
            default:
                response = "UNKNOWN\n"
            }
            group.leave()
        }
        
        _ = group.wait(timeout: .now() + 0.5)
        return response
    }
}

guard CommandLine.arguments.count > 2,
      let url = URL(string: CommandLine.arguments[1]) else {
    fputs("Usage: player <stream_url> <socket_path> [initial_volume]\n", stderr)
    exit(1)
}

signal(SIGPIPE, SIG_IGN)
let initVol: Float = (CommandLine.arguments.count > 3 ? Float(CommandLine.arguments[3]) : nil) ?? 0.3
let player = RadioPlayer(url: url, socketPath: CommandLine.arguments[2], initialVolume: initVol)
player.start()
RunLoop.main.run()
EOF

    if swiftc -O "$swift_src" -o "$SWIFT_BIN" >/dev/null 2>&1; then
        echo -e "\033[1;32m[$(date '+%H:%M:%S')] 原生引擎就绪完成 (缓存于 $SWIFT_BIN)\033[0m"
        rm -f "$swift_src"
        cleanup_old_native_players
    else
        rm -f "$swift_src"
        echo -e "\033[1;31m[错误] 原生引擎编译失败，请检查 swiftc 环境。\033[0m"
        exit 1
    fi
}

CLEANED_UP=0
# ----------------- 3. 全局清理钩子 (彻底防残留) -----------------
cleanup() {
    local rc="${1:-$?}"
    [[ "$CLEANED_UP" -eq 1 ]] && exit "$rc"
    CLEANED_UP=1
    trap - INT TERM HUP EXIT

    # 若未进入播放流程（如 --help 或参数验证退出），静默清理后退出
    if [[ -z "$PLAYER_PID" && -z "$CURL_PID" && ! -S "$CTRL_SOCK" ]]; then
        rm -f "$CTRL_SOCK" "$FIFO_PATH" "$LOG_FILE" "$STATUS_FILE" "${STATUS_FILE}.tmp" "$STATUS_RAW" "${STATUS_RAW}.tmp" "$STATUS_SCRIPT" "$CHANNELS_RAW" "$STATIONS_RAW" "$ANNOUNCEMENTS_RAW" "$TOUHOUDB_RAW" 2>/dev/null
        tput cnorm 2>/dev/null
        exit "$rc"
    fi

    echo -e "\n\n\033[1;33m[$(date '+%H:%M:%S')] 正在停止播放并彻底回收资源...\033[0m"

    # 1. 终止状态拉取轮询守护进程
    if [[ -n "$STATUS_FETCHER_PID" ]] && kill -0 "$STATUS_FETCHER_PID" 2>/dev/null; then
        kill -TERM "$STATUS_FETCHER_PID" 2>/dev/null
        wait "$STATUS_FETCHER_PID" 2>/dev/null
    fi

    # 2. 终止后台拉流守护进程
    if [[ -n "$CURL_PID" ]] && kill -0 "$CURL_PID" 2>/dev/null; then
        kill -9 "$CURL_PID" 2>/dev/null
    fi

    # 3. 终止播放核心进程
    if [[ -n "$PLAYER_PID" ]] && kill -0 "$PLAYER_PID" 2>/dev/null; then
        # 尝试温和退出
        if [[ -S "$CTRL_SOCK" ]]; then
            printf 'quit\n' | nc -w 1 -U "$CTRL_SOCK" >/dev/null 2>&1
            sleep 0.1
        fi
        kill -9 "$PLAYER_PID" 2>/dev/null
    fi

    # 4. 关闭写端文件描述符
    exec 3>&- 2>/dev/null

    # 5. 彻底清理临时文件与套接字
    rm -f "$CTRL_SOCK" "$FIFO_PATH" "$LOG_FILE" "$STATUS_FILE" "${STATUS_FILE}.tmp" "$STATUS_RAW" "${STATUS_RAW}.tmp" "$STATUS_SCRIPT" "$CHANNELS_RAW" "$STATIONS_RAW" "$ANNOUNCEMENTS_RAW" "$TOUHOUDB_RAW" 2>/dev/null

    # 6. 恢复终端光标
    tput cnorm 2>/dev/null

    echo -e "\033[1;32m[$(date '+%H:%M:%S')] 进程与套接字已全部清理完毕，安全退出。\033[0m"
    exit "$rc"
}
trap 'cleanup 0' INT TERM HUP
trap 'cleanup $?' EXIT

# 执行引擎探测
detect_engine

# ----------------- 4. 启动前交互式配置 (动态频道、音频源、动态码率 & IP协议) -----------------
if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    echo "用法: $0 [频道序号或ID] [音频源 1/2/3] [码率序号或ID] [网络协议 1/2/3]"
    echo "  频道:   启动时自动从服务端拉取最新启用频道 (支持传序号 1..N 或频道 ID 如 touhou)"
    echo "  音频源: 1 = 国内音频源 (默认), 2 = 国际音频源, 3 = 阿里 ESA 节点"
    echo "  码率:   按所选频道可用码率动态列表 (默认 1 = 最高音质，通常 1=320k, 2=128k, 3=96k)"
    echo "  协议:   1 = 强制 IPv4, 2 = 强制 IPv6, 3 = 自动双栈 (默认)"
    echo "示例:"
    echo "  $0                # 全交互式引导启动"
    echo "  $0 1 1 1 3        # 第1个频道 + 国内源 + 最高音质 + 自动双栈 (快速启动)"
    echo "  $0 touhou-curated 1 128k 3  # 按频道 ID 与码率 ID 直接启动"
    echo "环境变量:"
    echo "  THMR_ENGINE=native|vlc    指定播放引擎 (默认优先原生 AVPlayer，其次 VLC)"
    echo "  THMR_STREAM_TOKEN=<token> 流鉴权令牌 (仅当所选频道开启 streamAuth 时需要)"
    echo "  THMR_VOLUME=<0-100>       初始播放音量百分比 (默认 30)"
    exit 0
fi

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

parse_channels_and_stations() {
    local ch_file="$1"
    local st_file="$2"
    osascript -l JavaScript - "$ch_file" "$st_file" << 'EOF' 2>/dev/null
function readJsonArray(path) {
    try {
        var data = $.NSFileManager.defaultManager.contentsAtPath(path);
        if (!data) return [];
        var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
        var parsed = JSON.parse(str);
        return Array.isArray(parsed) ? parsed : [];
    } catch (e) {
        return [];
    }
}
function clean(v) {
    return String(v == null ? "" : v).replace(/[\t\r\n]+/g, " ").trim();
}
function run(argv) {
    var channels = readJsonArray(argv[0]);
    var stations = readJsonArray(argv[1]);
    var stmap = {};
    for (var i = 0; i < stations.length; i++) {
        var s = stations[i];
        if (s && typeof s === "object" && s.id) {
            stmap[String(s.id)] = s;
        }
    }
    var enabledCh = [];
    for (var i = 0; i < channels.length; i++) {
        var c = channels[i];
        if (c && typeof c === "object" && c.enabled === true && c.categorize) {
            enabledCh.push(c);
        }
    }
    var lines = [];
    if (enabledCh.length > 0) {
        for (var i = 0; i < enabledCh.length; i++) {
            var c = enabledCh[i];
            var cid = String(c.categorize);
            var s = stmap[cid] || {};
            var name = clean(c.name || s.name || cid);
            var tc = (s.trackCount != null) ? String(s.trackCount) : "";
            var ls = (s.listeners != null) ? String(s.listeners) : "";
            lines.push([clean(cid), name, tc, ls].join("\t"));
        }
    } else {
        for (var i = 0; i < stations.length; i++) {
            var s = stations[i];
            if (s && typeof s === "object" && s.enabled === true && s.publicEnabled !== false && s.id) {
                var sid = String(s.id);
                var name = clean(s.name || sid);
                var tc = (s.trackCount != null) ? String(s.trackCount) : "";
                var ls = (s.listeners != null) ? String(s.listeners) : "";
                lines.push([clean(sid), name, tc, ls].join("\t"));
            }
        }
    }
    return lines.join("\n");
}
EOF
}

parse_station_bitrates() {
    local st_file="$1"
    local target_id="$2"
    osascript -l JavaScript - "$st_file" "$target_id" << 'EOF' 2>/dev/null
function run(argv) {
    try {
        var data = $.NSFileManager.defaultManager.contentsAtPath(argv[0]);
        if (!data) return "";
        var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
        var stations = JSON.parse(str);
        if (!Array.isArray(stations)) return "";
        var target = null;
        for (var i = 0; i < stations.length; i++) {
            if (stations[i] && stations[i].id === argv[1]) {
                target = stations[i];
                break;
            }
        }
        if (!target || !Array.isArray(target.bitrates)) return "";
        var list = [];
        for (var i = 0; i < target.bitrates.length; i++) {
            var b = target.bitrates[i];
            if (b && typeof b === "object" && b.enabled !== false && b.id) {
                list.push({ id: String(b.id).replace(/[\t\r\n]+/g, " ").trim(), kbps: Number(b.bitrateKbps || 0) });
            }
        }
        list.sort(function(a, b) { return b.kbps - a.kbps; });
        var out = [];
        for (var i = 0; i < list.length; i++) {
            out.push(list[i].id + "\t" + String(list[i].kbps));
        }
        return out.join("\n");
    } catch (e) {
        return "";
    }
}
EOF
}

is_station_stream_auth_enabled() {
    local st_file="$1"
    local target_id="$2"
    osascript -l JavaScript - "$st_file" "$target_id" << 'EOF' 2>/dev/null || echo "0"
function run(argv) {
    try {
        var data = $.NSFileManager.defaultManager.contentsAtPath(argv[0]);
        if (!data) return "0";
        var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
        var stations = JSON.parse(str);
        if (!Array.isArray(stations)) return "0";
        for (var i = 0; i < stations.length; i++) {
            var s = stations[i];
            if (s && s.id === argv[1]) {
                return s.streamAuthEnabled === true ? "1" : "0";
            }
        }
        return "0";
    } catch (e) {
        return "0";
    }
}
EOF
}

parse_announcements_json() {
    local ann_file="$1"
    [[ ! -s "$ann_file" ]] && return 0
    osascript -l JavaScript - "$ann_file" << 'EOF' 2>/dev/null
function clean(v) {
    var s = String(v == null ? "" : v).replace(/[\t\r\n]+/g, " ").trim();
    s = s.replace(/\*\*|__|`/g, "");
    s = s.replace(/\[([^\]]+)\]\(([^)]+)\)/g, "$1 ($2)");
    return s.trim();
}
function run(argv) {
    try {
        var data = $.NSFileManager.defaultManager.contentsAtPath(argv[0]);
        if (!data) return "";
        var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
        var d = JSON.parse(str);
        if (!d || typeof d !== "object" || Array.isArray(d)) return "";
        var slots = ["header", "popup", "marquee"];
        var lines = [];
        for (var i = 0; i < slots.length; i++) {
            var slot = slots[i];
            var item = d[slot];
            if (item && typeof item === "object") {
                var title = clean(item.title || "");
                var msg = clean(item.message || "");
                if (msg) {
                    lines.push([slot, title, msg].join("\t"));
                }
            }
        }
        return lines.join("\n");
    } catch (e) {
        return "";
    }
}
EOF
}

build_url_with_token() {
    local base_url="$1"
    local token="$2"
    if [[ -z "$token" ]]; then
        echo "$base_url"
        return 0
    fi
    local encoded
    encoded=$(osascript -l JavaScript -e 'function run(argv) { return encodeURIComponent(argv[0]); }' "$token" 2>/dev/null)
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
    curl -sS -L -D "$hdr_file" --connect-timeout 3 --max-time 2 $IP_FLAG "$url" 2>/dev/null | head -c 1 >/dev/null || true
    local code
    code=$(awk '/^HTTP\//{c=$2} END{print c+0}' "$hdr_file" 2>/dev/null)
    rm -f "$hdr_file"
    echo "${code:-0}"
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

CHANNEL_CHOICE=""
SOURCE_CHOICE=""
BITRATE_CHOICE=""
USER_CHOICE=""
IP_FLAG=""
IP_NAME="Dual-Stack (Auto)"

# 参数兼容：支持 4 参数、3 参数、2 参数或无参数交互
if [[ $# -ge 4 ]]; then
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

# 并发拉取最新频道、站点摘要与公告 (超时 4 秒，失败自动兜底)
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
        while IFS=$'\t' read -r cid cname ctracks clisteners; do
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
    echo "       THMR东方网络电台流媒体播放端 (macOS 原生版)   "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    echo -e "\033[1;34m正在从服务端获取最新频道列表...\033[0m"
fi

fetch_channels

if [[ -z "$CHANNEL_CHOICE" ]]; then
    clear
    echo "=================================================="
    echo "       THMR东方网络电台流媒体播放端 (macOS 原生版)   "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    if [[ $CHANNELS_FROM_FALLBACK -eq 1 ]]; then
        echo -e "\033[1;33m[提示] 无法拉取在线频道列表，已使用本地默认频道。\033[0m"
    fi
    ann_lines=$(parse_announcements_json "$ANNOUNCEMENTS_RAW")
    if [[ -n "$ann_lines" ]]; then
        while IFS=$'\t' read -r _slot ann_title ann_msg; do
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

if [[ -z "$SOURCE_CHOICE" ]]; then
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
        SOURCE_NAME="国际音频源 (yunmoan.cn)"
        ;;
    3|esa|ESA|esa.radio.yunmoan.cn)
        SOURCE_HOST="https://esa.radio.yunmoan.cn"
        SOURCE_NAME="阿里 ESA 节点 (esa.radio.yunmoan.cn)"
        ;;
    *)
        SOURCE_HOST="https://radio.zyghit.cn"
        SOURCE_NAME="国内音频源 (zyghit.cn)"
        ;;
esac

PROFILE_IDS=()
PROFILE_NAMES=()
bitrate_lines=$(parse_station_bitrates "$STATIONS_RAW" "$STATION_ID")
if [[ -n "$bitrate_lines" ]]; then
    while IFS=$'\t' read -r bid bkbps; do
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

render_main_header() {
    clear
    echo "=================================================="
    echo "       THMR东方网络电台流媒体播放端 (macOS 原生版)   "
    echo "         Maintainer: syameimaru-ayaya         "
    echo "=================================================="
    echo -e "  频道: \033[1;35m$STATION_NAME ($STATION_ID)\033[0m"
    echo -e "  音质: \033[1;33m$PROFILE_NAME\033[0m"
    echo -e "  线路: \033[1;32m$SOURCE_NAME\033[0m | 模式: \033[1;32m$IP_NAME\033[0m"
    if [[ "$PLAYER_BACKEND" == "native" ]]; then
        echo -e "  引擎: \033[1;36mmacOS 原生 AVPlayer 引擎 (方案1 - 零外部依赖)\033[0m"
    else
        echo -e "  引擎: \033[1;36mVLC 引擎 ($VLC_BIN)\033[0m"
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

# ----------------- 5. 启动播放引擎与后台状态监控 -----------------
rm -f "$CTRL_SOCK" "$FIFO_PATH"

send_cmd() {
    local cmd="$1"
    if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
        printf '%s\nlogout\n' "$cmd" | nc -w 1 -U "$CTRL_SOCK" 2>/dev/null
    else
        printf '%s\n' "$cmd" | nc -w 1 -U "$CTRL_SOCK" 2>/dev/null
    fi
}

send_vlc_and_get_vol() {
    local cmd="$1"
    local out
    out=$(printf '%s\nstatus\nlogout\n' "$cmd" | nc -w 1 -U "$CTRL_SOCK" 2>/dev/null)
    if [[ "$out" =~ audio\ volume:\ ([0-9]+) ]]; then
        local raw_vol="${BASH_REMATCH[1]}"
        echo $(( (raw_vol * 100 + 128) / 256 ))
        return 0
    fi
    return 1
}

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

CONTACT_CACHE_FILE="$CACHE_DIR/contact"

handle_feedback() {
    tput cnorm 2>/dev/null
    clear
    echo "=================================================="
    echo "       THMR 东方音乐电台 - 曲目问题反馈              "
    echo "=================================================="
    local track_info="当前播放曲目"
    if [[ -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\t' read -r cur_artist cur_title _ _ _ < "$STATUS_FILE"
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
    if [ -t 0 ]; then
        read -rp "请输入联系方式 (留空默认 [$default_contact]): " fb_contact
    elif [ -r /dev/tty ]; then
        read -rp "请输入联系方式 (留空默认 [$default_contact]): " fb_contact < /dev/tty
    fi
    [[ -z "$fb_contact" ]] && fb_contact="$default_contact"

    # 写入缓存文件
    mkdir -p "$CACHE_DIR"
    echo "$fb_contact" > "$CONTACT_CACHE_FILE"

    # 补充说明 (可选)
    local fb_msg=""
    if [ -t 0 ]; then
        read -rp "请输入补充说明 (可选，直接回车跳过): " fb_msg
    elif [ -r /dev/tty ]; then
        read -rp "请输入补充说明 (可选，直接回车跳过): " fb_msg < /dev/tty
    fi

    echo -e "\033[1;34m正在提交反馈到服务端...\033[0m"

    local payload
    payload=$(osascript -l JavaScript -e '
        function run(argv) {
            return JSON.stringify({
                type: argv[0],
                contact: argv[1],
                message: argv[2],
                pageUrl: "thmr-cli-macos"
            });
        }
    ' "$fb_type" "$fb_contact" "$fb_msg" 2>/dev/null)

    FB_RESP_BODY="" FB_RESP_HTTP="000" FB_RESP_CURL_RC=0 FB_RESP_HOST="" FB_RESP_ERR=""
    if post_feedback_with_fallback "$payload"; then
        local fb_result
        fb_result=$(osascript -l JavaScript -e '
            function run(argv) {
                try {
                    var d = JSON.parse(argv[0]);
                    if (d.ok) {
                        var count = d.feedbackCountForTrack || 1;
                        var thresh = d.autoSkipThreshold || 5;
                        var autoSkip = d.autoSkipRequested ? "1" : "0";
                        return "OK\t" + (d.feedbackId || "") + "\t" + count + "\t" + thresh + "\t" + autoSkip;
                    } else {
                        return "ERR\t" + (d.error || "未知错误");
                    }
                } catch(e) {
                    return "ERR\t解析响应失败";
                }
            }
        ' "$FB_RESP_BODY" 2>/dev/null)

        local res_status="" res_id="" res_count="" res_thresh="" res_skip=""
        IFS=$'\t' read -r res_status res_id res_count res_thresh res_skip <<< "$fb_result"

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

extract_track_snapshot() {
    local raw_file="$1"
    [[ -f "$raw_file" && -s "$raw_file" ]] || return 1
    osascript -l JavaScript -e '
        ObjC.import("Foundation");
        function run(argv) {
            try {
                var data = $.NSData.dataWithContentsOfFile(argv[0]);
                if (!data) return "";
                var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
                var d = JSON.parse(ObjC.unwrap(str));
                var c = d && d.current;
                if (!c || typeof c !== "object") return "";
                var clean = function(v) {
                    return String(v === undefined || v === null ? "" : v).replace(/[\r\n\t\x1f]+/g, " ").trim();
                };
                var title = clean(c.title);
                if (!title) return "";
                var artist = clean(c.artist);
                var dur = Math.floor(Number(c.durationSec) || 0);
                var trackId = clean(c.trackId);
                var keys = ["trackId", "title", "artist", "relativePath", "startedAtMs", "expectedEndMs", "positionSec", "durationSec"];
                var snap = {};
                for (var i = 0; i < keys.length; i++) {
                    var k = keys[i];
                    if (c[k] !== undefined && c[k] !== null && c[k] !== "") {
                        snap[k] = c[k];
                    }
                }
                return [artist, title, String(dur), trackId, JSON.stringify(snap)].join("\x1f");
            } catch (e) {
                return "";
            }
        }
    ' "$raw_file" 2>/dev/null
}

parse_touhoudb_songs_json() {
    local json_file="$1"
    [[ -f "$json_file" && -s "$json_file" ]] || return 1
    osascript -l JavaScript -e '
        ObjC.import("Foundation");
        function run(argv) {
            try {
                var data = $.NSData.dataWithContentsOfFile(argv[0]);
                if (!data) return "";
                var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
                var d = JSON.parse(ObjC.unwrap(str));
                var clean = function(v) {
                    return String(v === undefined || v === null ? "" : v).replace(/[\r\n\t\x1f]+/g, " ").trim();
                };
                var items = Array.isArray(d && d.items) ? d.items : [];
                var shown = items.length;
                var total = Math.floor(Number(d && d.totalCount) || 0);
                if (total < shown) total = shown;
                var lines = [["META", String(total), String(shown)].join("\x1f")];
                for (var i = 0; i < items.length; i++) {
                    var it = items[i];
                    if (!it || typeof it !== "object") continue;
                    var len = Math.floor(Number(it.lengthSeconds) || 0);
                    lines.push([
                        "ITEM",
                        clean(it.id),
                        clean(it.name || it.defaultName || "未知曲目"),
                        clean(it.artistString || "未知作者"),
                        clean(it.songType || "Unspecified"),
                        String(len)
                    ].join("\x1f"));
                }
                return lines.join("\n");
            } catch (e) {
                return "";
            }
        }
    ' "$json_file" 2>/dev/null
}

query_touhoudb_songs() {
    local q="$1"
    local out_file="$2"
    # TouhouDB 查询固定走系统 DNS 与自定义 User-Agent，不套用 IP 协议覆盖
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
        IFS=$'\t' read -r snap_artist snap_title _ snap_dur _ _ _ < "$STATUS_FILE"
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
                payload=$(osascript -l JavaScript -e '
                    function run(argv) {
                        var body = {
                            type: argv[0],
                            contact: argv[1],
                            message: argv[2],
                            pageUrl: "thmr-cli-macos"
                        };
                        if (argv[3]) {
                            try {
                                var tr = JSON.parse(argv[3]);
                                if (tr && typeof tr === "object") body.track = tr;
                            } catch (e) {}
                        }
                        return JSON.stringify(body);
                    }
                ' "non-touhou" "$fb_contact" "$fb_msg" "$snap_json" 2>/dev/null)

                FB_RESP_BODY="" FB_RESP_HTTP="000" FB_RESP_CURL_RC=0 FB_RESP_HOST="" FB_RESP_ERR=""
                if post_feedback_with_fallback "$payload"; then
                    local fb_result
                    fb_result=$(osascript -l JavaScript -e '
                        function run(argv) {
                            try {
                                var d = JSON.parse(argv[0]);
                                if (d.ok) {
                                    var count = d.feedbackCountForTrack || 1;
                                    var thresh = d.autoSkipThreshold || 5;
                                    var autoSkip = d.autoSkipRequested ? "1" : "0";
                                    return "OK\t" + (d.feedbackId || "") + "\t" + count + "\t" + thresh + "\t" + autoSkip;
                                } else {
                                    return "ERR\t" + (d.error || "未知错误");
                                }
                            } catch (e) {
                                return "ERR\t解析响应失败";
                            }
                        }
                    ' "$FB_RESP_BODY" 2>/dev/null)

                    local res_status="" res_id="" res_count="" res_thresh="" res_skip=""
                    IFS=$'\t' read -r res_status res_id res_count res_thresh res_skip <<< "$fb_result"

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

PREV_TRACK=""
CUR_ARTIST=""
CUR_TITLE=""
LAST_SEEN_TITLE=""
SESSION_HISTORY=()

show_history() {
    tput cnorm 2>/dev/null
    if [[ -z "$CUR_TITLE" && -f "$STATUS_FILE" && -s "$STATUS_FILE" ]]; then
        IFS=$'\t' read -r s_artist s_title _ _ _ s_prev_artist s_prev_title < "$STATUS_FILE"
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

if [[ "$PLAYER_BACKEND" == "native" ]]; then
    # --- 启动 macOS 原生 AVPlayer 引擎 ---
    ensure_native_player
    echo -ne "\r\033[K\033[1;34m[$(date '+%H:%M:%S')] 正在通过原生 AVPlayer 连接音频流...\033[0m"

    init_vol_float=$(awk "BEGIN {printf \"%.2f\", $INIT_VOL / 100}")
    "$SWIFT_BIN" "$STREAM_URL" "$CTRL_SOCK" "$init_vol_float" </dev/null >"$LOG_FILE" 2>&1 &
    PLAYER_PID=$!

else
    # --- 启动 VLC 引擎 (完美兼容 /Applications/VLC.app) ---
    echo -ne "\r\033[K\033[1;34m[$(date '+%H:%M:%S')] 正在通过 VLC 连接音频流...\033[0m"
    mkfifo "$FIFO_PATH"
    exec 3<> "$FIFO_PATH"

    curl_fetcher() {
        local retry_delay=2
        local fail_count=0
        while true; do
            local start_time=$(date +%s)
            curl -f -sS -L -N --connect-timeout 10 --speed-limit 1 --speed-time 15 $IP_FLAG "$STREAM_URL" >&3 2>>"$LOG_FILE"
            local exit_code=$?
            [[ $exit_code -eq 130 || $exit_code -eq 143 || $exit_code -eq 137 ]] && break
            local end_time=$(date +%s)
            local duration=$((end_time - start_time))
            if [[ $duration -ge 10 ]]; then
                fail_count=0
            else
                ((fail_count++))
            fi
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

    # 注意：macOS 下必须去除 Linux 专属的 --no-one-instance 参数
    "$VLC_BIN" -q -I dummy \
         --extraintf oldrc \
         --rc-unix "$CTRL_SOCK" \
         --rc-fake-tty \
         --no-video \
         --meta-title "THMR 东方音乐电台" \
         "$FIFO_PATH" </dev/null >/dev/null 2>&1 &
    PLAYER_PID=$!
fi

# 等待套接字就绪
for ((i = 0; i < 30; i++)); do
    [[ -S "$CTRL_SOCK" ]] && break
    sleep 0.1
done

if [[ ! -S "$CTRL_SOCK" ]]; then
    echo -e "\033[1;31m[错误] 控制套接字初始化失败！日志如下：\033[0m"
    cat "$LOG_FILE" 2>/dev/null
    cleanup 1
fi

if [[ "$PLAYER_BACKEND" == "vlc" ]]; then
    send_cmd "volume $(( (INIT_VOL * 256 + 50) / 100 ))" >/dev/null
fi

echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] 播放已就绪，正在获取当前曲目信息...\033[0m"

# ----------------- 6. 启动后台曲目状态轮询进程 -----------------
fetch_status_once() {
    local tmp_raw="${STATUS_RAW}.tmp"
    if curl -f -sS --connect-timeout 5 --max-time 10 $IP_FLAG "$API_STATUS_URL" > "$tmp_raw" 2>/dev/null; then
        mv -f "$tmp_raw" "$STATUS_RAW" 2>/dev/null
        return 0
    fi
    if [[ -n "$IP_FLAG" ]] && curl -f -sS --connect-timeout 5 --max-time 8 "$API_STATUS_URL" > "$tmp_raw" 2>/dev/null; then
        mv -f "$tmp_raw" "$STATUS_RAW" 2>/dev/null
        return 0
    fi
    if [[ "$SOURCE_HOST" != "$API_BASE" ]]; then
        local alt_url="${SOURCE_HOST}/api/stations/${STATION_ID}/status"
        if curl -f -sS --connect-timeout 5 --max-time 8 $IP_FLAG "$alt_url" > "$tmp_raw" 2>/dev/null; then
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
            parsed=$(osascript -l JavaScript "$STATUS_SCRIPT" "$STATUS_RAW" 2>/dev/null)
            if [[ -n "$parsed" ]]; then
                printf '%s\n' "$parsed" > "${STATUS_FILE}.tmp" && mv -f "${STATUS_FILE}.tmp" "$STATUS_FILE" 2>/dev/null
            fi
        fi
        sleep 5
    done
}
status_fetcher </dev/null &
STATUS_FETCHER_PID=$!

# ----------------- 7. 前台热键监听与实时进度刷新循环 -----------------
SHOW_VOL_UNTIL=0
IS_PAUSED=0
IS_MUTED=0
VLC_SAVED_VOL=$(( (INIT_VOL * 256 + 50) / 100 ))

while true; do
    # 检查播放进程存活
    if ! kill -0 "$PLAYER_PID" 2>/dev/null; then
        echo -e "\n\033[1;33m[$(date '+%H:%M:%S')] 播放核心进程已退出。\033[0m"
        break
    fi

    # 检查 curl 状态 (若为 VLC 模式)
    if [[ "$PLAYER_BACKEND" == "vlc" ]] && ! kill -0 "$CURL_PID" 2>/dev/null; then
        echo -e "\n\033[1;31m[错误] curl 拉流守护进程意外退出！\033[0m"
        break
    fi

    got_key=0
    key=""
    if read_key 1 key; then
        got_key=1
    fi

    if [[ $got_key -eq 1 ]]; then
        case "$key" in
            +|"=")
                if [[ "$PLAYER_BACKEND" == "native" ]]; then
                    resp=$(send_cmd "volup 5")
                    vol=$(echo "$resp" | awk '{print $2}')
                    [[ -n "$vol" ]] && render_vol_bar "$vol"
                else
                    IS_MUTED=0
                    if vol_pct=$(send_vlc_and_get_vol "volup 2"); then
                        render_vol_bar "$vol_pct"
                    else
                        echo -ne "\r\033[K\033[1;36m[$(date '+%H:%M:%S')] 音量 +2\033[0m"
                    fi
                fi
                SHOW_VOL_UNTIL=$(( $(date +%s) + 2 ))
                ;;
            -|_)
                if [[ "$PLAYER_BACKEND" == "native" ]]; then
                    resp=$(send_cmd "voldown 5")
                    vol=$(echo "$resp" | awk '{print $2}')
                    [[ -n "$vol" ]] && render_vol_bar "$vol"
                else
                    IS_MUTED=0
                    if vol_pct=$(send_vlc_and_get_vol "voldown 2"); then
                        render_vol_bar "$vol_pct"
                    else
                        echo -ne "\r\033[K\033[1;36m[$(date '+%H:%M:%S')] 音量 -2\033[0m"
                    fi
                fi
                SHOW_VOL_UNTIL=$(( $(date +%s) + 2 ))
                ;;
            " "|p|P)
                if [[ "$PLAYER_BACKEND" == "native" ]]; then
                    resp=$(send_cmd "toggle")
                    case "$resp" in
                        PAUSED*)
                            IS_PAUSED=1
                            echo -ne "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] ⏸ 播放已暂停 (按 Space 或 P 恢复)\033[0m"
                            ;;
                        PLAYING*)
                            IS_PAUSED=0
                            echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] ▶️ 已恢复播放\033[0m"
                            SHOW_VOL_UNTIL=$(( $(date +%s) + 1 ))
                            ;;
                    esac
                else
                    send_cmd "pause" >/dev/null
                    if [[ $IS_PAUSED -eq 0 ]]; then
                        IS_PAUSED=1
                        echo -ne "\r\033[K\033[1;33m[$(date '+%H:%M:%S')] ⏸ 播放已暂停 (按 Space 或 P 恢复)\033[0m"
                    else
                        IS_PAUSED=0
                        echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] ▶️ 已恢复播放\033[0m"
                        SHOW_VOL_UNTIL=$(( $(date +%s) + 1 ))
                    fi
                fi
                ;;
            m|M)
                if [[ "$PLAYER_BACKEND" == "native" ]]; then
                    resp=$(send_cmd "mute")
                    case "$resp" in
                        UNMUTED*)
                            IS_MUTED=0
                            echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] 🔊 已取消静音\033[0m"
                            SHOW_VOL_UNTIL=$(( $(date +%s) + 1 ))
                            ;;
                        MUTED*)
                            IS_MUTED=1
                            echo -ne "\r\033[K\033[1;31m[$(date '+%H:%M:%S')] 🔇 已静音 (按 M 恢复)\033[0m"
                            ;;
                    esac
                else
                    if [[ $IS_MUTED -eq 0 ]]; then
                        st_out=$(send_cmd "status")
                        if [[ "$st_out" =~ audio\ volume:\ ([0-9]+) ]] && [[ "${BASH_REMATCH[1]}" -gt 0 ]]; then
                            VLC_SAVED_VOL="${BASH_REMATCH[1]}"
                        fi
                        send_cmd "volume 0" >/dev/null
                        IS_MUTED=1
                        echo -ne "\r\033[K\033[1;31m[$(date '+%H:%M:%S')] 🔇 已静音 (按 M 恢复)\033[0m"
                    else
                        send_cmd "volume ${VLC_SAVED_VOL:-77}" >/dev/null
                        IS_MUTED=0
                        echo -ne "\r\033[K\033[1;32m[$(date '+%H:%M:%S')] 🔊 已取消静音\033[0m"
                        SHOW_VOL_UNTIL=$(( $(date +%s) + 1 ))
                    fi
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
        IFS=$'\t' read -r cur_artist cur_title cur_started_ms cur_dur cur_listeners prev_artist prev_title < "$STATUS_FILE"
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
