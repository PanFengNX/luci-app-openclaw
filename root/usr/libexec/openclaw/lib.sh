#!/bin/sh
# openclaw - shared helpers
# POSIX sh (busybox ash) compatible.

OC_NAME="openclaw"
OC_UCI="openclaw"
OC_LOGDIR="/var/log"
OC_LOGFILE="$OC_LOGDIR/openclaw.log"
OC_INSTALLLOG="$OC_LOGDIR/openclaw-install.log"
OC_TASKLOG="$OC_LOGDIR/openclaw-task.log"
OC_BKUPLOG="$OC_LOGDIR/openclaw-backup.log"

# 单个日志文件的上限（256KB）。OpenWrt 的 /var 是 tmpfs：日志无限增长会吃内存，
# 落盘设备上则耗 flash。所有写日志的路径都应在追加之前调用 oc_log_rotate()。
OC_LOG_MAX_BYTES=262144

OC_USER="openclaw"
OC_GROUP="openclaw"

# ---------------------------------------------------------------- rundir
# Everything transient used to live at hard-coded /tmp/openclaw-* names.
# /tmp is mode 1777 on OpenWrt, so any local user could pre-create those
# paths: a symlink at .../install.rc makes us overwrite an arbitrary file as
# root, and a pre-created lock directory denies every management action.
# We now keep one private, mode-0700 directory and validate its ownership on
# every start. The name stays predictable on purpose - diag-run and diag-poll
# are separate processes and must agree on where the output file is.
OC_RUNDIR_BASE="/tmp/.openclaw"

oc_dir_uid() {
	# oc_dir_uid <dir> -> numeric owner uid ("-1" when unknown).
	# `[ -O ]` is a bash-ism and busybox's test is not guaranteed to have it.
	local d="$1" u
	u="$(stat -c %u "$d" 2>/dev/null)"
	[ -n "$u" ] || u="$(ls -ldn "$d" 2>/dev/null | awk '{print $3}')"
	case "$u" in ''|*[!0-9]*) u="-1" ;; esac
	printf '%s' "$u"
}

oc_rundir() {
	# oc_rundir -> prints the private scratch dir (empty + rc 1 when unusable)
	local d="$OC_RUNDIR_BASE" uid
	uid="$(id -u 2>/dev/null || echo 0)"

	# a symlink or a regular file at that name is never legitimate
	if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
		rm -f "$d" 2>/dev/null || return 1
	fi

	if [ ! -d "$d" ]; then
		# mkdir -m can fail to apply the mode on some filesystems while still
		# creating the directory - that is not a reason to give up, the chmod
		# below makes another attempt and the contents stay unreadable to
		# others on any normal tmpfs anyway.
		mkdir -m 700 "$d" 2>/dev/null
		[ -d "$d" ] || return 1
	fi

	# 属主不符时的处理：root 收回来；**非 root 不能拒绝**，换到自己的目录。
	#
	# 原来非 root 直接 return 1，于是 uid 998（网关运行用户）下连只读命令
	# （status / info / token / log）全部报「临时目录不属于当前用户」并失败，
	# 锁也拿不到 —— CLI 排障与 cron 自动化全部失效。
	# 而 /tmp/.openclaw 通常是 root（LuCI / procd）先创建的，所以这不是罕见路径，
	# 是**默认路径**。
	if [ "$(oc_dir_uid "$d" 2>/dev/null)" != "$uid" ]; then
		if [ "$uid" = "0" ]; then
			chown "$uid" "$d" 2>/dev/null || true
		else
			# 回落到自己的目录（放在 HOME 下，同用户可写；仍强制 0700）。
			local alt="${HOME:-/tmp}/.openclaw-run-$uid"
			if [ -L "$alt" ] || { [ -e "$alt" ] && [ ! -d "$alt" ]; }; then
				rm -f "$alt" 2>/dev/null || return 1
			fi
			[ -d "$alt" ] || mkdir -m 700 "$alt" 2>/dev/null
			[ -d "$alt" ] || return 1
			# 二次校验：回落目录也必须属于自己，否则等于把私有目录交给别人
			[ "$(oc_dir_uid "$alt" 2>/dev/null)" = "$uid" ] || return 1
			chmod 700 "$alt" 2>/dev/null || true
			printf '%s' "$alt"
			return 0
		fi
	fi
	chmod 700 "$d" 2>/dev/null || true
	printf '%s' "$d"
}

# Resolved once, at load time. Every caller then shares the same directory.
# On failure we still point at the base name rather than at "" - that keeps
# every derived path under /tmp/.openclaw instead of escaping to "/lock",
# and the subsequent mkdir simply fails (fail closed).
OC_RUNDIR="$(oc_rundir)"
[ -n "$OC_RUNDIR" ] || OC_RUNDIR="$OC_RUNDIR_BASE"
OC_LOCK_DIR="$OC_RUNDIR/lock"
OC_DL="$OC_RUNDIR/dl"

# ---------------------------------------------------------------- logging
oc_log_rotate() {
	# oc_log_rotate <file> [max_bytes]
	#
	# 超过上限就把 <file> 改名为 <file>.1（只保留一份历史，旧的 .1 被覆盖）。
	# 用 mv 而不是 rm：rename 是原子的，正在被 tail -f 的读者最多丢一次内容；
	# 也不碰文件权限（mv 保留原 mode/owner）。
	# 任何一步拿不到可信结果都直接返回，绝不影响调用方的写入。
	local f="${1:-}" max="${2:-$OC_LOG_MAX_BYTES}" size
	[ -n "$f" ] || return 0
	[ -f "$f" ] || return 0
	case "$max" in ''|*[!0-9]*) max="$OC_LOG_MAX_BYTES" ;; esac
	size="$(wc -c <"$f" 2>/dev/null | tr -d ' \r\n')"
	case "$size" in ''|*[!0-9]*) return 0 ;; esac
	[ "$size" -gt "$max" ] 2>/dev/null || return 0
	mv -f "$f" "$f.1" 2>/dev/null || return 0
	return 0
}

oc_log() {
	# oc_log <level> <message>
	local lvl="$1"; shift
	local line dir f
	line="$(date '+%Y-%m-%d %H:%M:%S') [$lvl] $*"
	printf '%s\n' "$line"
	# never let a read-only /var/log break the caller
	dir="$OC_LOGDIR"
	f="$OC_LOGFILE"
	# /var/log 在多数固件上是 755 root:root，非 root 身份（网关用户 998）
	# 调用时 `-w` 为假，日志**静默丢弃** —— CLI 与 cron 排障时表现为
	# "日志里什么都没有"，且没有任何提示。回落到安装目录下的 logs/
	# （本包创建、属主正确），保证日志至少有一份落地。
	if [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
		local alt
		alt="$(oc_base_dir 2>/dev/null)/logs"
		if [ -n "$alt" ] && [ -d "$alt" ] && [ -w "$alt" ]; then
			dir="$alt"
			f="$alt/${OC_LOGFILE##*/}"
		fi
	fi
	if [ -d "$dir" ] && [ -w "$dir" ]; then
		oc_log_rotate "$f"
		printf '%s\n' "$line" >>"$f" 2>/dev/null || true
	fi
}

oc_info() { oc_log INFO "$@"; }
# WARN and ERROR go to stderr: several commands (info / diag-poll / install-status)
# print a JSON payload on stdout and a stray log line would corrupt it.
oc_warn() { oc_log WARN "$@" >&2; }
oc_err()  { oc_log ERROR "$@" >&2; }
oc_raw()  { printf '%s\n' "$*"; }

# ---------------------------------------------------------------- portability
oc_timeout() {
	# oc_timeout <seconds> <cmd...>
	# busybox 的 timeout 在部分老版本 / 精简构建里没有（实机见过
	# "timeout: not found"）。缺失时退化为直接执行 —— 不设上限，但必须
	# 在 stderr 留一行告警，否则用户只会看到命令莫名变慢。
	# 注意用 "$@" 转发，绝不把参数拼成字符串（会破坏含空格的路径）。
	local t="$1"; shift
	if command -v timeout >/dev/null 2>&1; then
		timeout "$t" "$@"
		return $?
	fi
	# 没有 timeout applet 时**自己兜底**：放到后台跑，到点先 TERM 再 KILL。
	# 早先这里是"直接执行、不设上限"，代价很实在 —— 实机缺 timeout，
	# `openclaw models list --all` 一旦卡住，模型页的下拉框就永远是空的
	# （前端 20 秒超时，后端却可能跑几分钟）。宁可杀掉，也不能无限等。
	"$@" &
	local pid=$! wd rc
	(
		i=0
		while [ "$i" -lt "$t" ]; do
			sleep 1
			kill -0 "$pid" 2>/dev/null || exit 0
			i=$((i + 1))
		done
		oc_warn "命令超过 ${t} 秒，已终止：$*"
		kill -TERM "$pid" 2>/dev/null
		sleep 1
		kill -KILL "$pid" 2>/dev/null
	) >/dev/null 2>&1 &
	wd=$!
	wait "$pid" 2>/dev/null
	rc=$?
	kill "$wd" 2>/dev/null
	return "$rc"
}

# ---------------------------------------------------------------- uci
uci_get() {
	# uci_get <key> [default]
	local v
	v="$(uci -q get "${OC_UCI}.${1}" 2>/dev/null)"
	[ -n "$v" ] || v="${2:-}"
	printf '%s' "$v"
}

uci_set() {
	# uci_set <key> <value>
	uci -q set "${OC_UCI}.${1}=${2}" 2>/dev/null
}

uci_commit() { uci -q commit "$OC_UCI" 2>/dev/null; }

# base directory (everything lives inside it)
oc_base_dir() {
	local d
	d="$(uci_get main.base_dir '')"
	[ -n "$d" ] || d="/mnt/data/OpenClaw"
	# normalise: strip trailing slashes, but never turn "/" into "" ——
	# an empty result would make every derived path relative (e.g. oc_oc_bin
	# would become "/bin/openclaw") and hide the real value in error messages.
	d="${d%/}"
	[ -n "$d" ] || d="/"
	printf '%s' "$d"
}

# ---------------------------------------------------------------- node paths
# 运行时有两种部署方式（main.node_mode）：
#   private（默认）: 解压到 <安装目录>/node，只有本插件用它，系统里其他程序看不到。
#   global        : 解压到 /usr/lib/nodejs 并在 /usr/bin 建 node/npm/npx 符号链接，
#                   全系统都能直接用（代价是会占用 overlay 空间、且要接管 /usr/bin）。
# 两种模式下 $(oc_node_dir)/bin/node 都指向真实的 node 二进制，路径约定因此自洽。
OC_NODE_GLOBAL_DIR="/usr/lib/nodejs"

oc_node_mode() {
	local m
	m="$(uci_get main.node_mode private)"
	case "$m" in
		global) printf 'global' ;;
		*)      printf 'private' ;;
	esac
}

oc_node_dir() {
	if [ "$(oc_node_mode)" = "global" ]; then
		printf '%s' "$OC_NODE_GLOBAL_DIR"
	else
		printf '%s/node' "$(oc_base_dir)"
	fi
}
oc_oc_dir() {
	# OpenClaw 程序目录。默认是 <安装目录>/openclaw，但可以用 main.openclaw_dir
	# 单独指定 —— 例如程序放内置 flash、数据（会话/工作区）放大容量磁盘。
	#
	# ⚠️ 这是用户可配置的路径，所以任何会 chown / chmod / rm -rf 它的地方
	# 都必须先过 oc_oc_dir_safe()，否则把 openclaw_dir 设成 /etc 就会递归接管系统目录。
	local d
	d="$(uci_get main.openclaw_dir '')"
	[ -n "$d" ] || d="$(oc_base_dir)/openclaw"
	d="${d%/}"
	[ -n "$d" ] || d="/"
	printf '%s' "$d"
}
oc_oc_dir_safe() {
	# 0 when the configured program dir is a safe place to write to / delete from.
	# 复用 base_dir 的形状校验：拒绝相对路径、..、系统前缀，存在时解析符号链接后复查。
	oc_validate_base_dir "$(oc_oc_dir)"
}
oc_state_dir() {
	# OpenClaw 数据根目录：openclaw.json / .env / 会话 / 工作区都在它下面。
	# 默认 <安装目录>/home/.openclaw（历史行为）；可用 main.state_dir 覆盖 ——
	# 例如把数据放到大容量磁盘，或者指向本机已有的 OpenClaw 数据目录
	# （可以直接 uci set 指定，不需要搬动文件）。
	#
	# ⚠️ 与 oc_oc_dir() 同理，这是用户可配置路径：任何会 chown / chmod / 删除它
	# 的地方都必须先过安全校验，不能拿 UCI 值直接递归操作。
	local d
	d="$(uci_get main.state_dir '')"
	[ -n "$d" ] || d="$(oc_base_dir)/home/.openclaw"
	d="${d%/}"
	[ -n "$d" ] || d="/"
	printf '%s' "$d"
}
oc_home_dir()  { printf '%s/home' "$(oc_base_dir)"; }
oc_data_dir()  { oc_state_dir; }
oc_conf()      { printf '%s/openclaw.json' "$(oc_state_dir)"; }

# ---------------------------------------------------------------- CLI state env
# CLI 与网关必须指向同一份配置/环境文件。state_dir 可被 main.state_dir 覆盖，
# 但 OpenClaw CLI 只认自己的默认（$HOME/.openclaw），不会去读 UCI ——
# 所以在这里统一导出，所有 source lib.sh 的脚本（以及 /usr/bin/openclaw 包装器）
# 调用 CLI 时都会自动带上，不用每个调用点各写一遍。
#
# 若 state_dir 被覆盖（数据放大容量盘、手工指向已有安装）而这里不导出，CLI 会
# 继续读写 <安装目录>/home/.openclaw，与网关和 oc_conf() 用的 state_dir 分家：
# 表现为模型页保存成功但网关不生效、改端口重启没变、API Key 写了仍报未配置。
#
# 默认布局下这两个值与改动前完全一致（<base_dir>/home/.openclaw[/openclaw.json]），
# 因此默认行为不变。oc_home_dir() 仍表示进程 HOME，与 state 目录是两回事，不要混用。
#
# ⚠️ 新增调用 CLI 的地方不要再自己拼 HOME 去猜 state 路径，直接依赖这两个变量。
# 注意这是载入时求值的快照：同一进程内修改 UCI 的 main.state_dir 后，已导出的值
# 不会自动更新（改完 main.state_dir 请用新进程，或重新 source 本文件后再调 CLI）。
OC_STATE_DIR="$(oc_state_dir)"
OC_CONF_FILE="$(oc_conf)"
export OPENCLAW_STATE_DIR="$OC_STATE_DIR"
export OPENCLAW_CONFIG_PATH="$OC_CONF_FILE"

oc_node_bin() {
	# global 模式优先用 /usr/bin/node（存在且可执行时），
	# 否则退回运行时目录里的真实二进制。private 模式行为不变。
	if [ "$(oc_node_mode)" = "global" ]; then
		if [ -x /usr/bin/node ]; then
			printf '/usr/bin/node'
		else
			printf '%s/bin/node' "$OC_NODE_GLOBAL_DIR"
		fi
		return 0
	fi
	printf '%s/node/bin/node' "$(oc_base_dir)"
}
oc_oc_bin()    { printf '%s/bin/openclaw' "$(oc_oc_dir)"; }

# ---------------------------------------------------------------- legacy config keys
# 2026.10 起 OpenClaw 删除了 gateway.controlUi 下的三个认证相关键。配置里只要
# 出现任意一个，整份 openclaw.json 就会被判为无效（Unrecognized key），网关直接
# 拒绝启动。较早版本的管理程序每次被调用（启动/停止/安装/打开管理页）都会无条件
# 写回这三个键，所以「用户手动删一次」没有用 —— 本插件复用同一份配置时，必须
# 自己把它们清掉。
#
# 清理结果通过全局变量回传给调用方（busybox ash 没有 local -n，沿用
# OC_PID_REASON 的既有风格）。调用方在调用前不要依赖旧值。
OC_LEGACY_CONTROLUI_APPLICABLE=0	# 1 = 版本门禁通过，确实做了检测
OC_LEGACY_CONTROLUI_FOUND=0		# 检测到的旧键数量
OC_LEGACY_CONTROLUI_REMOVED=0		# 实际删掉的旧键数量

oc_legacy_controlui_keys() {
	# 逐行输出 2026.10 已删除的 controlUi 键名（不带 gateway.controlUi 前缀）。
	# busybox 没有数组，调用方用 for + 命令替换遍历。
	printf '%s\n' \
		allowInsecureAuth \
		dangerouslyDisableDeviceAuth \
		dangerouslyAllowHostHeaderOriginFallback
}

oc_installed_version() {
	# oc_installed_version [oc-dir] -> x.y.z；取不到时无输出并返回 1。
	#
	# 优先读 npm 包自带的 package.json：不启动 CLI，也就不受「配置文件非法」
	# 影响 —— 而配置非法正是本函数要修的故障。若只靠 `openclaw --version`，
	# 一旦 CLI 启动时校验配置，版本门禁就会把清理永久跳过。
	#
	# oc-dir 可显式指定：install.sh 可能用 --base-dir/--openclaw-dir 装到
	# 与 UCI 不同的目录，此时不能依赖 oc_oc_dir()。
	local ocdir pj v
	ocdir="${1:-}"
	[ -n "$ocdir" ] || ocdir="$(oc_oc_dir)"
	pj="$ocdir/lib/node_modules/openclaw/package.json"
	v=""
	if [ -f "$pj" ]; then
		if command -v jsonfilter >/dev/null 2>&1; then
			v="$(jsonfilter -i "$pj" -e '@.version' 2>/dev/null | head -n1)"
		fi
		[ -n "$v" ] || v="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$pj" 2>/dev/null | head -n1)"
	fi
	if [ -z "$v" ] && [ -x "$ocdir/bin/openclaw" ]; then
		v="$(HOME="$(oc_home_dir)" oc_timeout 20 "$ocdir/bin/openclaw" --version 2>/dev/null | head -n1)"
	fi
	# 统一成纯数字版本：去掉 "v" 前缀和任何非数字尾巴
	# （v2026.10.3 / 2026.10.3-beta.1 -> 2026.10.3）
	v="$(printf '%s' "$v" | sed 's/^[^0-9]*//; s/[^0-9.].*$//')"
	case "$v" in
		''|*[!0-9.]*) return 1 ;;
	esac
	case "$v" in
		*[0-9]*) ;;
		*) return 1 ;;
	esac
	printf '%s' "$v"
}

oc_obsolete_heartbeat_paths() {
	# 从 `openclaw config validate` 的输出里挑出「2026.11 已移除的心跳键」路径。
	#
	# 输入行形如：  - agents.defaults: Unrecognized key: "heartbeat"
	# 输出：每行一个完整路径（去重），例如 agents.defaults.heartbeat。
	#
	# 只认 heartbeat 这一个键名：别的未知键可能有迁移办法，误删等于丢用户配置。
	# stdin 输入、stdout 输出，纯函数（便于回归测试）。
	# 注意要拼回 .heartbeat：报错行里的路径只到父对象（`agents.defaults: ...`），
	# 直接拿父路径去 unset 会删掉整个 defaults 段。
	grep -oE 'agents\.(defaults|entries\.[A-Za-z0-9_.-]+): Unrecognized key: "heartbeat"' 2>/dev/null \
		| sed 's/: Unrecognized.*//' | sed 's/$/.heartbeat/' | sort -u
}

oc_purge_legacy_controlui() {
	# oc_purge_legacy_controlui [config-path] [oc-dir] [node-bin]
	#
	# 删除 2026.10 已不再支持的 gateway.controlUi.* 旧键（较早版本写入，残留会
	# 让整份配置失效）。
	# 只在已安装版本 >= 2026.10.0 时动手：更早的版本里这些键仍然合法，删掉会
	# 改变旧版行为。取不到版本时什么都不做。
	#
	# oc-dir / node-bin 可显式指定，供 install.sh 在 --base-dir / --openclaw-dir
	# 与 UCI 不一致时使用；省略时走 oc_oc_dir() / oc_node_bin()。
	#
	# 幂等；任何失败都只 oc_warn 并返回 0，绝不中断调用方。
	# **stdout 永远为空** —— 调用方（info / diag / repair --json）可能正在输出 JSON。
	local conf="${1:-}" ocdir="${2:-}" node_bin="${3:-}"
	local ver keys k present n tmp bak ts
	local orig_mode orig_uid orig_gid

	OC_LEGACY_CONTROLUI_APPLICABLE=0
	OC_LEGACY_CONTROLUI_FOUND=0
	OC_LEGACY_CONTROLUI_REMOVED=0

	[ -n "$conf" ] || conf="$(oc_conf)"
	[ -f "$conf" ] || return 0
	command -v jsonfilter >/dev/null 2>&1 || return 0

	ver="$(oc_installed_version "$ocdir")" || return 0
	[ -n "$ver" ] || return 0
	ver_ge "$ver" "2026.10.0" || return 0
	OC_LEGACY_CONTROLUI_APPLICABLE=1

	present=""
	for k in $(oc_legacy_controlui_keys); do
		# 值可能是 false：jsonfilter 输出 "false"（非空），同样算存在。
		# 只有「无输出」才表示键不存在。
		if [ -n "$(jsonfilter -i "$conf" -e "@.gateway.controlUi.$k" 2>/dev/null)" ]; then
			present="$present $k"
		fi
	done
	[ -n "$present" ] || return 0
	n=0
	for k in $present; do
		n=$((n + 1))
	done
	OC_LEGACY_CONTROLUI_FOUND="$n"

	[ -n "$node_bin" ] || node_bin="$(oc_node_bin)"
	if [ ! -x "$node_bin" ]; then
		oc_warn "无法清理 2026.10 废弃配置键：Node.js 不可执行（$node_bin）"
		return 0
	fi

	ts="$(date +%s 2>/dev/null)"
	case "$ts" in ''|*[!0-9]*) ts="$$" ;; esac
	bak="$conf.legacy.bak.$ts"
	if ! cp "$conf" "$bak" 2>/dev/null; then
		oc_warn "无法备份配置文件，已跳过清理 2026.10 废弃配置键：$conf"
		return 0
	fi
	chmod 600 "$bak" 2>/dev/null || true

	# 重写会把文件变成 root:root；先记下原值，覆盖后恢复 —— 网关以 openclaw
	# 用户运行，属主/权限不对就直接读不到配置。
	orig_mode="$(stat -c %a "$conf" 2>/dev/null)"
	orig_uid="$(stat -c %u "$conf" 2>/dev/null)"
	orig_gid="$(stat -c %g "$conf" 2>/dev/null)"

	# 临时文件必须和目标同目录：跨文件系统的 mv 不是原子替换，掉电可能留下
	# 半个配置。jsonfilter 只能查询、不能改写，这里用 Node 做结构化删除；
	# 版本门禁已保证 OpenClaw 装着，而它必须有 Node 才能运行。
	# 参数全部经 argv 传递，不拼进脚本字符串，路径含空格也不会出错。
	tmp="$conf.legacy.tmp.$$"
	rm -f "$tmp" 2>/dev/null || true
	if ! "$node_bin" -e '
const fs = require("fs");
const a = process.argv.slice(1);
const src = a[0], dst = a[1], keys = a.slice(2);
const doc = JSON.parse(fs.readFileSync(src, "utf8"));
const ui = doc && doc.gateway && doc.gateway.controlUi;
if (ui && typeof ui === "object" && !Array.isArray(ui)) {
	for (const k of keys) delete ui[k];
}
fs.writeFileSync(dst, JSON.stringify(doc, null, 2) + "\n", { mode: 0o600 });
' "$conf" "$tmp" $present 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		oc_warn "清理 2026.10 废弃配置键失败（配置未改动）：$conf"
		return 0
	fi

	# 校验：必须是合法 JSON、非空，且旧键确实消失。任何一项不满足都保留原文件。
	if [ ! -s "$tmp" ] || ! jsonfilter -i "$tmp" -e '$' >/dev/null 2>&1; then
		rm -f "$tmp" 2>/dev/null || true
		oc_warn "清理 2026.10 废弃配置键失败：重写结果不是合法 JSON（配置未改动）：$conf"
		return 0
	fi
	for k in $present; do
		if [ -n "$(jsonfilter -i "$tmp" -e "@.gateway.controlUi.$k" 2>/dev/null)" ]; then
			rm -f "$tmp" 2>/dev/null || true
			oc_warn "清理 2026.10 废弃配置键失败：重写后仍存在 gateway.controlUi.$k（配置未改动）"
			return 0
		fi
	done

	if ! mv -f "$tmp" "$conf" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		oc_warn "清理 2026.10 废弃配置键失败：无法覆盖配置文件 $conf"
		return 0
	fi

	case "$orig_mode" in ''|*[!0-7]*) orig_mode="" ;; esac
	[ -n "$orig_mode" ] && chmod "$orig_mode" "$conf" 2>/dev/null
	case "$orig_uid" in ''|*[!0-9]*) orig_uid="" ;; esac
	case "$orig_gid" in ''|*[!0-9]*) orig_gid="" ;; esac
	if [ -n "$orig_uid" ] && [ -n "$orig_gid" ]; then
		chown "$orig_uid:$orig_gid" "$conf" 2>/dev/null \
			|| oc_warn "无法恢复配置文件属主（$orig_uid:$orig_gid）：$conf"
	fi

	for k in $present; do
		OC_LEGACY_CONTROLUI_REMOVED=$((OC_LEGACY_CONTROLUI_REMOVED + 1))
		oc_warn "已移除 2026.10 不再支持的配置键 gateway.controlUi.$k（较早版本写入，保留会导致网关拒绝启动）"
	done
	oc_warn "配置清理完成：共移除 $OC_LEGACY_CONTROLUI_REMOVED 个 2026.10 不再支持的配置键（备份：$bak）"
	return 0
}

oc_npm_cli() {
	# npm 的 CLI 入口（npm-cli.js）。覆盖 private / global 两种布局：
	#   1. <运行时目录>/lib/node_modules/npm/bin/npm-cli.js   （官方 tar 包布局）
	#   2. 由 /usr/bin/npm 反查（global 模式我们建的链接）
	#   3. 由 node 二进制相对定位（运行时目录被替换成别的布局时）
	#   4. 在运行时目录里 find 兜底
	local c nb d
	c="$(oc_node_dir)/lib/node_modules/npm/bin/npm-cli.js"
	[ -f "$c" ] && { printf '%s' "$c"; return 0; }
	if [ -L /usr/bin/npm ]; then
		c="$(readlink -f /usr/bin/npm 2>/dev/null)" || c=""
		[ -n "$c" ] && [ -f "$c" ] && { printf '%s' "$c"; return 0; }
	fi
	nb="$(oc_node_bin)"
	if [ -n "$nb" ]; then
		d="$(dirname "$nb")"
		for c in "$d/../lib/node_modules/npm/bin/npm-cli.js" "$d/npm-cli.js"; do
			[ -f "$c" ] && { printf '%s' "$c"; return 0; }
		done
	fi
	c="$(find "$(oc_node_dir)" -name npm-cli.js 2>/dev/null | head -n1)"
	[ -n "$c" ] && { printf '%s' "$c"; return 0; }
	return 1
}

# ---------------------------------------------------------------- global node
# 「系统全局安装」= 解压到 $OC_NODE_GLOBAL_DIR，再把 node/npm/npx 链接进 /usr/bin。
# 铁律：只接管本插件自己建的链接，绝不静默覆盖系统已有的 Node.js ——
# 覆盖后发行版包管理器卸载时会连带删掉我们的运行时，反之我们卸载也会删掉别人的文件。

oc_node_global_bins() {
	printf 'node npm npx'
}

oc_node_global_owned() {
	# oc_node_global_owned <path> -> 0 = 可以安全接管
	#   * 路径不存在
	#   * 路径是指向 $OC_NODE_GLOBAL_DIR 的符号链接（本插件建的）
	# 其余情况（普通文件、指向别处的链接、目录）一律 1。
	local l="$1" t
	if [ ! -e "$l" ] && [ ! -L "$l" ]; then
		return 0
	fi
	[ -L "$l" ] || return 1
	t="$(readlink -f "$l" 2>/dev/null)" || t=""
	[ -n "$t" ] || return 1
	case "$t" in
		"$OC_NODE_GLOBAL_DIR"/*) return 0 ;;
	esac
	return 1
}

oc_node_global_conflict() {
	# 打印第一个不允许接管的 /usr/bin/<cmd>；无冲突时无输出并返回 1
	local b
	for b in $(oc_node_global_bins); do
		if ! oc_node_global_owned "/usr/bin/$b"; then
			printf '/usr/bin/%s' "$b"
			return 0
		fi
	done
	return 1
}

oc_node_link() {
	# oc_node_link <target> <link> 幂等；只删「我们自己的」旧链接。
	# 只删符号链接本身（find -maxdepth 0 -type l），绝不跟随它进入目标目录。
	local t="$1" l="$2" cur
	if [ -L "$l" ]; then
		cur="$(readlink "$l" 2>/dev/null)"
		[ "$cur" = "$t" ] && return 0
		find "$l" -maxdepth 0 -type l -delete 2>/dev/null || true
	elif [ -e "$l" ]; then
		# 普通文件/目录：oc_node_global_conflict 已经拦过，这里是第二道防线
		return 1
	fi
	ln -s "$t" "$l" 2>/dev/null || return 1
	return 0
}

# ---------------------------------------------------------------- http
oc_fetch() {
	# oc_fetch <url> <dest> [max-time] [accept]
	# accept 仅在 curl 可用时生效（curl 是唯一能可靠设置请求头的下载工具）；
	# wget / uclient-fetch 本来就不发 Accept，忽略该参数即可，行为与不带时一致。
	local url="$1" dest="$2" mt="${3:-60}" accept="${4:-}"
	local proxy

	# The URL may come from UCI (npm_registry / node_mirror) which the user
	# edits from LuCI. Quoting alone is not enough: a value beginning with "-"
	# is still parsed as an option by curl/wget, and this runs as root.
	oc_safe_url "$url" || { oc_err "拒绝下载非法 URL：$url"; return 126; }

	proxy="$(uci_get main.http_proxy '')"
	if [ -n "$proxy" ]; then
		oc_safe_url "$proxy" || { oc_err "拒绝使用非法代理地址：$proxy"; return 126; }
	fi

	if command -v curl >/dev/null 2>&1; then
		# 用 set -- 拼参数：可选头/代理都不需要 eval（URL 来自 UCI，不能进 shell 代码）。
		set -- -fsSL --connect-timeout 10 --max-time "$mt"
		if [ -n "$accept" ]; then
			set -- "$@" -H "Accept: $accept"
		fi
		if [ -n "$proxy" ]; then
			set -- "$@" -x "$proxy"
		fi
		curl "$@" -o "$dest" "$url"
	elif command -v wget >/dev/null 2>&1; then
		# busybox wget 没有 -x/--proxy 选项，只认 http_proxy / https_proxy 环境变量。
		# 代理为空时**不要**导出这两个变量：空值会把调用方（或 busybox 默认值）
		# 覆盖掉，等于强制直连。
		if [ -n "$proxy" ]; then
			http_proxy="$proxy" https_proxy="$proxy" \
				wget -q -T "$mt" -O "$dest" "$url"
		else
			wget -q -T "$mt" -O "$dest" "$url"
		fi
	elif command -v uclient-fetch >/dev/null 2>&1; then
		# uclient-fetch 同样只认环境变量（没有代理命令行选项）。
		if [ -n "$proxy" ]; then
			http_proxy="$proxy" https_proxy="$proxy" \
				uclient-fetch -q -T "$mt" -O "$dest" "$url"
		else
			uclient-fetch -q -T "$mt" -O "$dest" "$url"
		fi
	else
		return 127
	fi
}

oc_fetch_body() {
	# oc_fetch_body <url> [max-time] -> stdout
	local url="$1" mt="${2:-40}" tmp
	tmp="$(mktemp "$OC_RUNDIR/fetch.XXXXXX" 2>/dev/null || echo "$OC_RUNDIR/fetch.$$")"
	oc_fetch "$url" "$tmp" "$mt" || { rm -f "$tmp"; return 1; }
	cat "$tmp"; rm -f "$tmp"
}

# ---------------------------------------------------------------- semver
# pure shell semver compare, works on busybox ash
_ver_field() {
	# _ver_field <version> <index 1..3>
	# NOTE: awk is used instead of cut because `cut -d. -f2` returns the whole
	# string when the delimiter is missing ("25" -> "25", not "").
	local v="$1" i="$2" f
	v="${v#v}"
	f="$(printf '%s' "$v" | awk -F. -v n="$i" '{ x = $n; if (x == "") x = 0; print x }')"
	# keep leading digits only (24.16.0-beta.3 -> 24 / 16 / 0)
	f="$(printf '%s' "$f" | sed 's/[^0-9].*$//')"
	[ -n "$f" ] || f=0
	printf '%s' "$f"
}

_ver_raw() {
	# _ver_raw <version> <index> - raw field (may be "" or "x")
	printf '%s' "$1" | awk -F. -v n="$2" '{ print $n }'
}

ver_cmp() {
	# ver_cmp <a> <b> -> -1 / 0 / 1   (numeric fields only)
	local a="$1" b="$2" i=1 av bv
	while [ "$i" -le 3 ]; do
		av="$(_ver_field "$a" "$i")"
		bv="$(_ver_field "$b" "$i")"
		if [ "$av" -lt "$bv" ]; then printf -- '-1'; return 0; fi
		if [ "$av" -gt "$bv" ]; then printf '1'; return 0; fi
		i=$((i + 1))
	done
	printf '0'
}

ver_eq() { [ "$(ver_cmp "$1" "$2")" = "0" ]; }
ver_ge() { [ "$(ver_cmp "$1" "$2")" != "-1" ]; }
ver_le() { [ "$(ver_cmp "$1" "$2")" != "1" ]; }
ver_gt() { [ "$(ver_cmp "$1" "$2")" = "1" ]; }
ver_lt() { [ "$(ver_cmp "$1" "$2")" = "-1" ]; }

# ---------------------------------------------------------------- npm engines
# supports: >=, >, <=, <, =, ^, ~, x-ranges (24.x / 24.16.x), *
_cmp_one() {
	# _cmp_one <version> <comparator>
	local v="$1" c="$2" cv
	case "$c" in
		''|'*'|'x'|'X') return 0 ;;
		'>-'|'>='*) cv="${c#>=}"; ;;
		'<='*)      cv="${c#<=}"; ;;
		'>'*)       cv="${c#>}"; ;;
		'<'*)       cv="${c#<}"; ;;
		'='*)       cv="${c#=}"; ;;
		'^'*)       cv="${c#^}"; ;;
		'~'*)       cv="${c#~}"; ;;
		*)          cv="$c"; ;;
	esac
	# x-ranges: 24.x -> only compare given fields
	local i=1 av bv cf
	while [ "$i" -le 3 ]; do
		av="$(_ver_field "$v" "$i")"
		bv="$(_ver_field "$cv" "$i")"
		cf="$(_ver_raw "$cv" "$i")"
		case "$cf" in
			x|X|'') break ;;
		esac
		if [ "$av" -ne "$bv" ]; then
			case "$c" in
				'>='*) [ "$av" -gt "$bv" ] && return 0 || return 1 ;;
				'<='*) [ "$av" -lt "$bv" ] && return 0 || return 1 ;;
				'>'*)  [ "$av" -gt "$bv" ] && return 0 || return 1 ;;
				'<'*)  [ "$av" -lt "$bv" ] && return 0 || return 1 ;;
				'='*|*) return 1 ;;
			esac
		fi
		i=$((i + 1))
	done
	# all compared fields are equal
	case "$c" in
		'>='*|'<='*|'='*|'^'*|'~'*) return 0 ;;
		'>'*|'<'*) return 1 ;;
		*) return 0 ;;
	esac
}

_caret_ok() {
	# ^24.16.0 -> >=24.16.0 <25.0.0 ; ^0.x handled loosely
	local v="$1" cv="${2}" v0 v1 c0 c1
	v0="$(_ver_field "$v" 1)"; v1="$(_ver_field "$v" 2)"
	c0="$(_ver_field "$cv" 1)"; c1="$(_ver_field "$cv" 2)"
	ver_ge "$v" "$cv" || return 1
	if [ "$c0" -gt 0 ]; then
		[ "$v0" -eq "$c0" ] || return 1
	else
		[ "$v0" -eq 0 ] && [ "$v1" -eq "$c1" ] || return 1
	fi
	return 0
}

_tilde_ok() {
	# ~24.16.0 -> >=24.16.0 <24.17.0
	local v="$1" cv="$2" v0 v1 c0 c1
	ver_ge "$v" "$cv" || return 1
	v0="$(_ver_field "$v" 1)"; v1="$(_ver_field "$v" 2)"
	c0="$(_ver_field "$cv" 1)"; c1="$(_ver_field "$cv" 2)"
	[ "$v0" -eq "$c0" ] && [ "$v1" -eq "$c1" ]
}

engines_match() {
	# engines_match <node_version> <engines_spec>
	# spec example: ">=24.16.0 <25 || >=26.1.0"
	local v="$1" spec="$2" range cmp ok
	[ -n "$spec" ] || return 0
	# split on || (trailing newline matters: read would drop the last segment)
	printf '%s\n' "$spec" | tr '|' '\n' | while IFS= read -r range; do
		[ -n "$(printf '%s' "$range" | tr -d ' \t')" ] || continue
		ok=1
		for cmp in $range; do
			case "$cmp" in
				'^'*) _caret_ok "$v" "${cmp#^}" || ok=0 ;;
				'~'*) _tilde_ok "$v" "${cmp#~}" || ok=0 ;;
				*)    _cmp_one "$v" "$cmp" || ok=0 ;;
			esac
		done
		[ "$ok" = "1" ] && printf 'MATCH'
	done | grep -q MATCH
}

engines_min_version() {
	# engines_min_version <spec> -> lowest version satisfying spec (numeric scan)
	# used only for UI hints; returns e.g. 24.16.0
	local spec="$1" v
	v="$(printf '%s' "$spec" | grep -o '[0-9]\+\.[0-9]\+\.[0-9]\+' | head -n1)"
	[ -n "$v" ] || v="$(printf '%s' "$spec" | grep -o '[0-9]\+\.[0-9]\+' | head -n1)"
	printf '%s' "${v:-0.0.0}"
}

# ---------------------------------------------------------------- json
oc_json_get() {
	# oc_json_get <file> <path>  (jsonfilter syntax) - fallback grep
	command -v jsonfilter >/dev/null 2>&1 || return 1
	jsonfilter -i "$1" -e "$2" 2>/dev/null | head -n1
}

oc_json_has() {
	[ -f "$1" ] || return 1
	grep -q "$2" "$1" 2>/dev/null
}

# 结构化凭据判定在 credential.sh 里，与 init.d 共用同一份实现。
#
# 加载路径必须**相对本文件解析**，不能写死 /usr/libexec/openclaw/credential.sh：
# 测试会把这个目录整体复制到临时目录再 source lib.sh（见 backup-archive.sh、
# path-validate.sh），写死绝对路径会让复制出来的副本加载不到，表现为
# "line 783: .../credential.sh: No such file or directory"。
# 安装位置上两种解析结果相同；复制/测试场景下只有相对解析能工作。
_OC_LIB_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || _OC_LIB_DIR=""
if [ -n "$_OC_LIB_DIR" ] && [ -r "$_OC_LIB_DIR/credential.sh" ]; then
	. "$_OC_LIB_DIR/credential.sh"
else
	# 找不到就定义 fail-closed 桩：宁可拒绝启动，也不退回形状猜测。
	# （调用方 oc_credential_state 返回 UNREAD，init.d 据此拒绝。）
	oc_credential_state() {
		OC_CRED_STATE=UNREAD
		OC_CRED_ENV=""
		OC_CRED_DESC="缺少 credential.sh（无法判定网关凭据）"
		return 0
	}
	oc_gateway_auth_mode() { printf 'token'; }
	oc_cred_state_starts() { return 1; }
fi

oc_json_str() {
	# oc_json_str <value> -> escaped, safe to embed inside a JSON string literal.
	# Every value that ends up in a printf'd JSON document MUST go through this:
	# an unescaped quote breaks the document and lets injected markup travel all
	# the way into the LuCI pages.
	#
	# Control characters are illegal inside a JSON string. They are dropped with
	# tr (portable, present in busybox) instead of an awk character class, whose
	# octal ranges are not reliably supported across awk implementations.
	# \n (012) and \t (011) are kept: \n separates lines, \t gets escaped.
	local v="${1:-}"
	if command -v tr >/dev/null 2>&1; then
		printf '%s' "$v" | tr -d '\000-\010\013-\015\016-\037\177' 2>/dev/null
	else
		printf '%s' "$v"
	fi | awk 'BEGIN { ORS = "" } {
		gsub(/\\/, "\\\\")   # backslash first, or we double the escapes we add
		gsub(/"/,  "\\\"")
		gsub(/\t/, "\\t")
		# newlines survive `tr` on purpose: a multi-line message must still
		# yield ONE valid JSON string, so emit the two-character escape
		if (NR > 1) printf "\\n"
		printf "%s", $0
	}'
}

oc_url_ip_private() {
	# Reject loopback, RFC1918, link-local, multicast and unspecified ranges.
	#
	# **198.18.0.0/15 必须放行**（实测踩过）：它是 RFC 2544 网络设备基准测试段，
	# 同时是 Clash / sing-box / mihomo 这类透明代理 **fake-ip 模式的默认段**。
	# 开着 OpenClash 的设备上，github.com / nodejs.org / 各家 API 的域名全部解析
	# 成 198.18.x.x，而真实流量由代理接管（curl 实测 HTTP 200）。把它当内网拒绝
	# 的后果是：整台设备上所有走代理的域名都被判为"攻击目标"，模型列表、公开
	# 目录、上游接口全线失败 —— 而网络其实是通的。
	#
	# 安全性上放行它是成立的：198.18.0.0/15 不在公网路由表里，也没有任何真实
	# 主机使用它；没有透明代理时连接直接失败（no route），有代理时流量被送出去
	# 解析回原域名。它**不是**内网服务的可达地址，因此不构成 SSRF 落点。
	# 真正危险的 169.254.169.254（云元数据）在下面仍然拒绝。
	local ip="$1" rc
	case "$ip" in
		*.*)
			printf '%s\n' "$ip" | awk -F. 'NF!=4 { exit 2 } { for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i>255) exit 2; if($1==0 || $1==10 || $1==127 || ($1==100 && $2>=64 && $2<=127) || ($1==169 && $2==254) || ($1==172 && $2>=16 && $2<=31) || ($1==192 && (($2==0 && ($3==0 || $3==2)) || $2==168)) || ($1==198 && ($2==51 && $3==100)) || ($1==203 && $2==0 && $3==113) || $1>=224) exit 1; exit 0 }' >/dev/null 2>&1
			rc=$?
			[ "$rc" = 1 ] && return 0
			[ "$rc" = 0 ] && return 1
			return 1
			;;
		*)
			case "$(printf '%s' "$ip" | tr 'A-F' 'a-f')" in
				::|::1|fc*|fd*|fe[89a-f]*|ff*|::ffff:*|*::*:ffff:*) return 0 ;;
				*:*[0-9a-f]*) return 1 ;;
				*) return 1 ;;
			esac
			;;
	esac
}

oc_url_host_valid() {
	local host="$1"
	[ -n "$host" ] || return 1
	case "$host" in *[!A-Za-z0-9.:-]*) return 1 ;; esac
	case "$host" in
		*:) return 1 ;;
		*:* ) printf '%s' "$host" | awk 'BEGIN { n=gsub(/:/, ":"); if (n < 2 || n > 7) exit 1 } /[^0-9A-Fa-f:.]/ { exit 1 }' || return 1 ;;
		*.*) printf '%s' "$host" | awk -F. 'NF==4 { for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || (length($i)>1 && $i ~ /^0/) || $i>255) exit 1; exit 0 } { exit 1 }' || return 1 ;;
		*[!A-Za-z0-9.-]*) return 1 ;;
		*) case "$host" in *[!A-Za-z0-9-]*) return 1 ;; esac ;;
	esac
	case "$host" in .*) return 1 ;; esac
	return 0
}

oc_url_host_ips() {
	# oc_url_host_ips <host> -> 该主机名的全部解析结果，一行一个（失败时不输出）
	#
	# oc_url_resolve_public 把「解析到内网地址」和「根本没有 DNS 工具 / 解析不
	# 出来」都归成同一个失败返回值。模型列表这条路径需要把两者分开：
	#   * 解析到内网  -> 必须拒绝（云元数据 169.254.169.254 这类目标）
	#   * 解析不出来  -> 放宽，交给 curl 自己解析（内网设备常常没有 DNS 工具，
	#     这正是不放宽就永远拉不到模型的原因）
	# 所以单独暴露一个"只取结果、不做判定"的版本。
	#
	# **busybox nslookup 的坑（真机实测）**：它的输出第一段是 DNS 服务器自己 ——
	#   Server:		127.0.0.1
	#   Address:	127.0.0.1:53
	# 旧解析把 `127.0.0.1:53` 当成了 IP：它按 `.` 切是 4 段、末段是 "1:53"，
	# oc_url_ip_private 里的数字校验失败后返回"不是私网"，于是被当成可用地址
	# 交给 curl --resolve —— 直接报 `(49) Could not parse CURLOPT_RESOLVE entry`。
	# 规则：**同时含点和冒号的 token 一定是 "IPv4:端口"（服务器行），丢弃**；
	# 纯 IPv6 不含点，正常保留。
	local host="$1"
	[ -n "$host" ] || return 1
	if command -v getent >/dev/null 2>&1; then
		getent ahosts "$host" 2>/dev/null | awk '{print $1}'
	elif command -v nslookup >/dev/null 2>&1; then
		nslookup "$host" 2>/dev/null | awk '
			/[Aa]ddress[ \t]*:[ \t]/ {
				v = $NF
				if (v ~ /\./ && v ~ /:/) next        # 127.0.0.1:53 —— 服务器行
				if (v ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print v; next }
				if (v ~ /^[0-9A-Fa-f]*:[0-9A-Fa-f:]*$/)    { print v; next }
			}'
	else
		return 1
	fi
}

oc_url_host_resolves_private() {
	# oc_url_host_resolves_private <host> -> 0 表示"确实解析到了内网地址"
	#
	# 与"解析不出来"严格区分：拿不到任何解析结果时返回 1（非内网），
	# 由调用方决定是否放宽。宁可在这条路径上放宽，也不能把内网目标放过去。
	local ip any=0
	while IFS= read -r ip; do
		case "$ip" in *.*|*:*) ;; *) continue ;; esac
		any=1
		oc_url_ip_private "$ip" && return 0
	done <<EOF
$(oc_url_host_ips "$1")
EOF
	[ "$any" = "1" ] && return 1
	return 1
}

oc_url_resolve_public() {
	local host="$1" ip found=""
	OC_URL_IP=""
	[ -n "$host" ] || return 1
	case "$host" in
		*[!0-9.]*)
			# 域名：解析逻辑统一走 oc_url_host_ips（含 busybox nslookup
			# 服务器行的过滤）。不要在这里再抄一份解析 —— 两份实现必然漂移，
			# 而 `127.0.0.1:53` 这个坑正是抄第二份时漏掉的。
			while IFS= read -r ip; do
				[ -n "$ip" ] || continue
				oc_url_ip_private "$ip" && return 1
				[ -n "$found" ] || found="$ip"
			done <<EOF
$(oc_url_host_ips "$host")
EOF
			;;
		*) found="$host" ;;
	esac
	[ -n "$found" ] || return 1
	oc_url_ip_private "$found" && return 1
	OC_URL_IP="$found"
	return 0
}

oc_safe_url() {
	# oc_safe_url validates URL syntax for all download callers. Model discovery
	# additionally calls oc_url_resolve_public before handing the URL to curl.
	local url="${1:-}" mode="${2:-allow-http}" rest authority host port tab
	tab="$(printf '\t')"
	case "$url" in *' '*|*"$tab"*) return 1 ;; esac
	case "$url" in
		https://*) rest="${url#https://}"; port=443 ;;
		http://*)
			if [ "$mode" = strict ] && [ "$(uci_get main.allow_http_binaries 0)" != 1 ]; then
				oc_err "拒绝通过明文 http 下载可执行文件：$url"
				return 1
			fi
			rest="${url#http://}"; port=80 ;;
		*) return 1 ;;
	esac
	authority="${rest%%/*}"; [ -n "$authority" ] || return 1
	case "$authority" in *'@'*|*'?'*|*'#'*) return 1 ;; esac
	case "$authority" in
		\[*\]:[0-9]*) host="${authority#\[}"; host="${host%%\]*}"; port="${authority##*]:}" ;;
		\[*\]) host="${authority#\[}"; host="${host%\]}" ;;
		*:*:*) return 1 ;;
		*:*) host="${authority%%:*}"; port="${authority##*:}" ;;
		*) host="$authority" ;;
	esac
	[ -n "$host" ] || return 1
	case "$port" in ''|*[!0-9]*) return 1 ;; esac
	[ "$port" -le 65535 ] 2>/dev/null || return 1
	OC_URL_HOST="$host"
	OC_URL_PORT="$port"
	return 0
}

# ---------------------------------------------------------------- misc
oc_arch() {
	case "$(uname -m)" in
		x86_64|amd64)  printf 'x86_64' ;;
		aarch64|arm64) printf 'arm64' ;;
		armv7*|armv6*) printf 'armv7l' ;;
		*) printf '%s' "$(uname -m)" ;;
	esac
}

# Node.js tarball arch token (unofficial-builds naming)
oc_node_arch() {
	case "$(oc_arch)" in
		x86_64)   printf 'x64' ;;
		arm64)    printf 'arm64' ;;
		armv7l)   printf 'armv7l' ;;
		loongarch64|loong64) printf 'loong64' ;;
		riscv64)  printf 'riscv64' ;;
		*) printf '%s' "$(oc_arch)" ;;
	esac
}

# host OS release string (OpenWrt 24.10.x / 25.12.x / ...)
oc_sys_release() {
	if [ -r /etc/os-release ]; then
		sed -n 's/^OPENWRT_RELEASE="\{0,1\}\([^"]*\)"\{0,1\}/\1/p' /etc/os-release 2>/dev/null | head -n1
	fi
}

oc_sys_version() {
	local v
	v="$(oc_sys_release)"
	[ -n "$v" ] || v="$(sed -n 's/^DISTRIB_RELEASE=.\([^"'"'"']*\).*/\1/p' /etc/openwrt_release 2>/dev/null | head -n1)"
	[ -n "$v" ] || v="$(sed -n 's/^DISTRIB_DESCRIPTION=.\([^"'"'"']*\).*/\1/p' /etc/openwrt_release 2>/dev/null | head -n1)"
	printf '%s' "${v:-unknown}"
}

oc_major() {
	# 25.12.4 -> 25 ; 24.10.7 -> 24
	printf '%s' "$(oc_sys_version | cut -d. -f1)"
}

oc_has_apk() { command -v apk >/dev/null 2>&1; }

oc_pkg_install_hint() {
	# print the right command for this system
	if oc_has_apk; then printf 'apk add'; else printf 'opkg install'; fi
}

oc_need() {
	# oc_need <cmd> [hint-package]
	command -v "$1" >/dev/null 2>&1 && return 0
	[ -n "${2:-}" ] && oc_warn "缺少命令 $1，请执行：$(oc_pkg_install_hint) $2"
	return 1
}

oc_ca_ok() {
	[ -f /etc/ssl/certs/ca-certificates.crt ] && return 0
	[ -d /etc/ssl/certs ] && ls /etc/ssl/certs/*.crt >/dev/null 2>&1 && return 0
	return 1
}

oc_is_musl() {
	if command -v ldd >/dev/null 2>&1; then
		ldd /bin/busybox 2>&1 | grep -q musl && return 0
	fi
	ls /lib/libc.musl-* >/dev/null 2>&1 && return 0
	ls /lib/ld-musl-* >/dev/null 2>&1 && return 0
	return 1
}

oc_mtime() {
	# oc_mtime <path> -> 文件 mtime 的 epoch 秒；取不到时输出空串。
	#
	# 不要用 `date -r`：那是 GNU coreutils 的扩展，busybox 的 date 不支持
	# （本机实测 `date -r f +%s` 直接报错）。带 `|| echo 0` 兜底更糟 ——
	# 会静默变成 0，于是 age 恒等于当前时间（十几亿秒），任何 TTL 都不会命中。
	# stat -c %Y 在 GNU 与 busybox 上都可用。
	local f="${1:-}" v
	[ -n "$f" ] && [ -e "$f" ] || return 0
	v="$(stat -c %Y "$f" 2>/dev/null)"
	case "$v" in
		''|*[!0-9]*) v="" ;;
	esac
	[ -n "$v" ] || v="$(date -r "$f" +%s 2>/dev/null)"
	case "$v" in
		''|*[!0-9]*) v="" ;;
	esac
	printf '%s' "$v"
}

oc_free_mb() {
	# free space in MB of a path
	local p="$1"
	df -m "$p" 2>/dev/null | awk 'NR==2{print $4}'
}

oc_mounts() {
	# list candidate mount points with free MB and fs type
	# 数据来源是 /proc/mounts（而不是 df 的整表）：只保留真实可写磁盘上的
	# 挂载点，并逐个过 oc_validate_base_dir —— 下拉里出现的东西，安装时
	# 必须是真的会被接受的（/tmp、/overlay、/var 等系统目录一律剔除）。
	# 输出：挂载点<TAB>可用MB<TAB>文件系统，按可用空间从大到小。
	# 约定：只往 stdout 写结果（cmd_mounts 会直接拼进 JSON），日志走 stderr。
	local dev mnt fst opts rest free seen=""
	# 数据源可覆盖：测试用假 mounts 文件喂进来，线上仍是 /proc/mounts。
	local mf="${OC_PROC_MOUNTS:-/proc/mounts}"
	[ -r "$mf" ] || return 0
	while read -r dev mnt fst opts rest; do
		[ -n "$mnt" ] || continue
		# /proc/mounts 把空格 / 制表符转义成 \040 / \011；这类路径不能
		# 原样交给 df，直接跳过。
		case "$mnt" in *'\'*) continue ;; esac
		# 只收真实可写磁盘；tmpfs / overlay / squashfs / nfs / cifs 等一律不收
		case "$fst" in
			ext2|ext3|ext4|f2fs|xfs|btrfs|exfat|vfat|ntfs|ntfs3|fuseblk|jfs|ufs) ;;
			*) continue ;;
		esac
		# 只读挂载装不了东西
		case ",$opts," in *,ro,*) continue ;; esac
		# 排除系统前缀。/boot 与 /efi 是引导分区：vfat、通常几十到一两百 MB，
		# 装不下 Node 运行时 + OpenClaw 本体，列进下拉只会让人误选。
		case "$mnt" in
			/|/rom|/rom/*|/overlay|/overlay/*|/tmp|/tmp/*|/var|/var/*) continue ;;
			/usr|/usr/*|/etc|/etc/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*) continue ;;
			/boot|/boot/*|/efi|/efi/*|/run|/run/*) continue ;;
		esac
		# 同一挂载点可能被多个 bind mount 枚举到
		case "$seen" in *"|$mnt|"*) continue ;; esac
		seen="$seen|$mnt|"
		# 与安装时同一套校验（stderr 丢弃）：不通过的直接剔除
		oc_validate_base_dir "$mnt" 2>/dev/null || continue
		free="$(df -m "$mnt" 2>/dev/null | awk 'NR==2{print $4}')"
		case "$free" in ''|*[!0-9]*) continue ;; esac
		# 装不下的不列：Node 运行时 + OpenClaw 本体约 400 MB，留一倍余量。
		# 一个 119 MB 的分区列在下拉里，用户选中后必然在安装阶段失败。
		[ "$free" -ge 512 ] 2>/dev/null || continue
		printf '%s\t%s\t%s\n' "$mnt" "$free" "$fst"
	done <"$mf" | sort -rn -k2,2
}

# ---------------------------------------------------------------- node runtime probe
# 「安装前先看看本机是不是已经有能用的 Node」的只读探测层。
# 与上一节同一条约定：oc_probe_node_runtimes() 的输出会被直接当成 JSON 响应体，
# 所以这一节里**只能往 stdout 写结果**，日志一律走 oc_warn / oc_err（stderr）。
# 谁在这里加一行 oc_info，谁的 JSON 就坏掉。
#
# 候选是固定列表 + oc_mounts() 给出的挂载点（每个挂载点只看 5 个固定名字），
# 绝不做全盘遍历：几 TB 的盘上 find / 会跑到天荒地老，而这个函数要给 UI 同步调用。
#
# source 取值（调用方据此区分「这份 node 是谁的」）：
#   system         发行版带的 / 用户自己装的（/usr/bin、/usr/local/bin、/opt/...）
#   plugin-global  本插件的全局目录 /usr/lib/nodejs（含指向它的 /usr/bin/node 链接）
#   plugin-private 本插件 private 模式的运行时 <安装目录>/node
#   mount          从挂载点上探测到的

oc_node_engines_spec() {
	# 当前 OpenClaw 的 engines.node 要求；取不到时无输出并返回 1。
	# 离线解析：versions.sh 已把 npm 文档里的 engines 落盘成 oc-versions.tsv，
	# 这里只读缓存 —— 探测必须是纯本地、快、无副作用，绝不发起网络请求。
	local dir ocv e
	dir="${OC_CACHE_DIR:-${OC_RUNDIR:-/tmp/.openclaw}/cache}"
	ocv="$(uci_get main.oc_version latest)"
	[ -n "$ocv" ] || ocv="latest"
	case "$ocv" in
		latest|stable|extended-stable|beta)
			if [ -f "$dir/oc-tags.tsv" ]; then
				ocv="$(awk -F'\t' -v x="$ocv" '$1==x{printf "%s", $2; exit}' "$dir/oc-tags.tsv" 2>/dev/null)"
			fi
			;;
	esac
	[ -n "$ocv" ] || return 1
	[ -f "$dir/oc-versions.tsv" ] || return 1
	e="$(awk -F'\t' -v x="$ocv" '$1==x{printf "%s", $2; exit}' "$dir/oc-versions.tsv" 2>/dev/null)"
	[ -n "$e" ] || return 1
	printf '%s' "$e"
}

oc_node_rt_candidates() {
	# oc_node_rt_candidates [base_dir] -> 每行 "source<TAB>path"
	local bd m free fst rel
	bd="${1:-$(oc_base_dir)}"
	printf 'system\t%s\n' /usr/bin/node
	printf 'system\t%s\n' /usr/local/bin/node
	printf 'system\t%s\n' /opt/bin/node
	printf 'system\t%s\n' /opt/node/bin/node
	printf 'plugin-global\t%s/bin/node\n' "$OC_NODE_GLOBAL_DIR"
	if [ -n "$bd" ]; then
		printf 'plugin-private\t%s/node/bin/node\n' "$bd"
	fi
	# 挂载点范围复用 oc_mounts()（与安装目录候选同一份口径），
	# 每个挂载点只试下面几个固定名字。
	while IFS="$(printf '\t')" read -r m free fst; do
		[ -n "$m" ] || continue
		for rel in bin/node node/bin/node nodejs/bin/node usr/bin/node openclaw/node/bin/node; do
			printf 'mount\t%s/%s\n' "$m" "$rel"
		done
	done <<EOF
$(oc_mounts)
EOF
}

oc_node_rt_num() {
	# oc_node_rt_num <"v24.16.0-xxx"> -> "24.16.0"；解析不出数字版本时返回 1。
	# 只做"去掉非数字尾巴"这一件事，比较交给 ver_cmp/engines_match，不另写一套 semver。
	local nv="${1#v}"
	case "$nv" in
		*[!0-9.]*) nv="$(printf '%s' "$nv" | sed 's/[^0-9.].*$//')" ;;
	esac
	case "$nv" in
		*[0-9]*) ;;
		*) return 1 ;;
	esac
	printf '%s' "$nv"
}

oc_node_rt_perm_ok() {
	# oc_node_rt_perm_ok <real-path> -> 0 = 允许执行它
	# 候选里包含挂载盘上的 node（U 盘 / 外置盘常被挂成普通用户可写），而这个探测会被
	# install.sh 以 root 调用 —— 以 root 执行一个"谁都改得动"的二进制等于把 root 交出去。
	# 所以组/他人可写的候选一律不执行（只报 usable=false）。
	# 取不到 mode 时不做限制（fail open）：fail closed 会让没有 `stat -c` 的极端
	# busybox 上整个探测失效，代价比这点残余风险更大。
	local m g o
	m="$(stat -c %a "$1" 2>/dev/null)"
	case "$m" in ''|*[!0-7]*) return 0 ;; esac
	# 去掉 setuid/setgid/sticky 位，只留 rwx 三位
	while [ "${#m}" -gt 3 ]; do m="${m#?}"; done
	o="${m#??}"            # 第 3 位：other
	g="${m#?}"; g="${g%?}" # 第 2 位：group
	case "$g" in 2|3|6|7) return 1 ;; esac
	case "$o" in 2|3|6|7) return 1 ;; esac
	return 0
}

oc_node_rt_version() {
	# oc_node_rt_version <node-binary> -> "vX.Y.Z"（跑不出来时无输出）
	# timeout 封顶：候选里可能混进坏链接或自解压脚本，绝不能让探测挂住。
	local b="$1" v
	if command -v timeout >/dev/null 2>&1; then
		v="$(timeout 5 "$b" -v 2>/dev/null)"
	else
		v="$("$b" -v 2>/dev/null)"
	fi
	printf '%s' "$v"
}

oc_node_rt_probe() {
	# oc_node_rt_probe [engines_spec] [base_dir]
	#   -> 每行 "source<TAB>path<TAB>version<TAB>usable"
	# 内部共用接口：JSON 版（oc_probe_node_runtimes）和 install.sh 的提示版
	# （oc_node_runtime_other_usable）都走这里，免得在 shell 里解析 JSON。
	local spec="${1:-}" bd="${2:-}" src p v nv usable real seen
	[ -n "$bd" ] || bd="$(oc_base_dir)"
	seen=""
	while IFS="$(printf '\t')" read -r src p; do
		[ -n "$p" ] || continue
		# 同一个文件可能被多条候选命中（显式路径 / 挂载点 / 符号链接），按路径去重
		case "$seen" in *"|$p|"*) continue ;; esac
		seen="$seen|$p|"
		[ -e "$p" ] || continue
		real="$(readlink -f "$p" 2>/dev/null)" || real=""
		[ -n "$real" ] || real="$p"
		case "$seen" in *"|$real|"*) continue ;; esac
		seen="$seen|$real|"
		# 解析后落在本插件全局目录里的（典型：我们建的 /usr/bin/node 链接）归为
		# plugin-global —— 调用方据此判断"这是我自己的运行时，不是别人的"。
		case "$real" in "$OC_NODE_GLOBAL_DIR"/*) src="plugin-global" ;; esac
		v=""
		usable=false
		if [ -x "$p" ] && oc_node_rt_perm_ok "$real"; then
			v="$(oc_node_rt_version "$p")"
		fi
		if [ -n "$v" ]; then
			nv="$(oc_node_rt_num "$v")" || nv=""
			if [ -n "$nv" ]; then
				if [ -n "$spec" ]; then
					engines_match "$nv" "$spec" && usable=true
				else
					# engines 未知（缓存没建起来 / 离线）：只能按"跑得起来"判定，
					# 由调用方决定要不要采信（oc_probe_node_runtimes 会 warn）
					usable=true
				fi
			fi
		fi
		printf '%s\t%s\t%s\t%s\n' "$src" "$p" "$v" "$usable"
	done <<EOF
$(oc_node_rt_candidates "$bd")
EOF
}

oc_probe_node_runtimes() {
	# oc_probe_node_runtimes [engines_spec] [base_dir] -> JSON 数组，每项
	#   {"path":"..","version":"..","source":"..","usable":true|false}
	# 只往 stdout 写 JSON；日志走 stderr（oc_warn / oc_err）。
	local spec="${1:-}" bd="${2:-}" src p v usable first=1
	[ -n "$bd" ] || bd="$(oc_base_dir)"
	if [ -z "$spec" ]; then
		spec="$(oc_node_engines_spec)"
		[ -n "$spec" ] || oc_warn "无法确定 OpenClaw 的 engines.node（版本缓存未生成或设备离线），本次只按「可执行 + 能跑出 -v」判定 node 是否可用"
	fi
	printf '['
	while IFS="$(printf '\t')" read -r src p v usable; do
		[ -n "$p" ] || continue
		[ "$first" = "1" ] || printf ','
		first=0
		# source 只可能是上面四个固定词，path/version 是外部数据，必须转义
		printf '{"path":"%s","version":"%s","source":"%s","usable":%s}' \
			"$(oc_json_str "$p")" "$(oc_json_str "$v")" "$src" "$usable"
	done <<EOF
$(oc_node_rt_probe "$spec" "$bd")
EOF
	printf ']'
}

oc_node_runtime_other_usable() {
	# oc_node_runtime_other_usable [engines_spec] [base_dir]
	#   -> 打印第一个「可用、且不属于本插件全局目录」的运行时 "path<TAB>version"；
	#      没有时返回 1。
	# 给 install.sh 的安装日志提示用（在 shell 里解析 JSON 太脆，所以走内部接口）。
	local spec="${1:-}" bd="${2:-}" src p v usable
	[ -n "$bd" ] || bd="$(oc_base_dir)"
	[ -n "$spec" ] || spec="$(oc_node_engines_spec)"
	while IFS="$(printf '\t')" read -r src p v usable; do
		[ "$usable" = "true" ] || continue
		[ "$src" = "plugin-global" ] && continue
		printf '%s\t%s\n' "$p" "$v"
		return 0
	done <<EOF
$(oc_node_rt_probe "$spec" "$bd")
EOF
	return 1
}

oc_rand_hex() {
	# 32 bytes hex。候选失败时宁可失败也不产出弱随机值。
	# 兜底顺序为 od -> hexdump -> sha256sum(临时文件) -> md5sum(临时文件)。
	# 摘要候选先核对同一临时文件的长度，再对这份已验证的数据求摘要。
	local h="" tmp n
	if [ -r /dev/urandom ]; then
		# 长度对了还不够：od/hexdump 的输出必须真的是 64 位小写十六进制，
		# 否则调用方"只判空"会把一串非法字符当成网关 token 写进配置。
		h="$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | od -An -v -tx1 2>/dev/null | tr -d ' \n')"
		case "$h" in
			????????????????????????????????????????????????????????????????)
				case "$h" in *[!0-9a-f]*) ;; *) printf '%s' "$h"; return 0 ;; esac ;;
		esac
		h="$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | hexdump -e '32/1 "%02x"' 2>/dev/null)"
		case "$h" in
			????????????????????????????????????????????????????????????????)
				case "$h" in *[!0-9a-f]*) ;; *) printf '%s' "$h"; return 0 ;; esac ;;
		esac
		# 私有临时目录不存在就不许退化到文件系统根或可预测文件名。
		if [ -d "${OC_RUNDIR:-}" ] && command -v sha256sum >/dev/null 2>&1; then
			tmp="$(mktemp "$OC_RUNDIR/rnd.XXXXXX" 2>/dev/null)"
			if [ -n "$tmp" ]; then
				if : >"$tmp" 2>/dev/null && dd if=/dev/urandom of="$tmp" bs=32 count=1 2>/dev/null; then
					n="$(wc -c <"$tmp" 2>/dev/null | tr -d ' \n')"
					if [ "$n" = 32 ]; then
						h="$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}')"
						case "$h" in
							????????????????????????????????????????????????????????????????)
								case "$h" in *[!0-9a-f]*) ;; *) rm -f "$tmp"; printf '%s' "$h"; return 0 ;; esac ;;
						esac
					fi
				fi
				rm -f "$tmp"
			fi
		fi
		if [ -d "${OC_RUNDIR:-}" ] && command -v md5sum >/dev/null 2>&1; then
			tmp="$(mktemp "$OC_RUNDIR/rnd.XXXXXX" 2>/dev/null)"
			if [ -n "$tmp" ]; then
				if : >"$tmp" 2>/dev/null && dd if=/dev/urandom of="$tmp" bs=64 count=1 2>/dev/null; then
					n="$(wc -c <"$tmp" 2>/dev/null | tr -d ' \n')"
					if [ "$n" = 64 ]; then
						# md5sum 只给 32 位十六进制，而调用方按 64 位使用
						# （网关 token / 候选标识），所以取两块各自独立的随机
						# 数据分别求摘要后拼接，保证输出仍是 64 位。
						h="$(md5sum "$tmp" 2>/dev/null | awk '{print $1}')$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | md5sum 2>/dev/null | awk '{print $1}')"
						case "$h" in
							????????????????????????????????????????????????????????????????)
								case "$h" in *[!0-9a-f]*) ;; *) rm -f "$tmp"; printf '%s' "$h"; return 0 ;; esac ;;
						esac
					fi
				fi
				rm -f "$tmp"
			fi
		fi
	fi
	return 1
}

oc_pty_run() {
	# oc_pty_run <seconds> <cmd...> —— 在伪终端里执行命令并回传其输出
	#
	# 为什么需要它：`openclaw gateway auth-token --show` 会检查 stdout 是不是
	# TTY，不是就**拒绝打印**（官方行为，防止凭据静默进入管道与日志）。
	# 而 LuCI 侧只能用命令替换捕获，永远不是 TTY —— 于是命令执行成功、
	# 输出为空，表现为「这条命令用不了」。script(1) 能造一个 pty，
	# 让这类命令认为自己在交互式终端里。
	#
	# 没有 script 时**绝不假装成功**：返回 127，由调用方给出可读提示。
	# 否则用户只看到一片空白，会以为命令没生效。
	local t="$1"; shift
	local out rc qcmd a

	command -v script >/dev/null 2>&1 || return 127

	# script -c 只接受**一个**命令串，所以这里必须拼字符串。
	# 每个参数单独单引号转义 —— 不转义等于把参数当命令解析，
	# 与 api_run 的逐 token 单引号是同一条纪律。
	qcmd=""
	for a in "$@"; do
		qcmd="$qcmd $(printf '%s' "$a" | sed "s/'/'\\\\''/g; s/^/'/; s/$/'/")"
	done

	out="$(oc_timeout "$t" script -q -c "$qcmd" /dev/null 2>&1)"
	rc=$?
	# pty 会把 \n 变成 \r\n；脚本头部还可能带 ANSI 颜色。
	# 与 cmd_log 的清理口径一致：先去掉 ESC，再剥掉 [..m 形式的样式码。
	printf '%s\n' "$out" | tr -d '\r' | tr -d '\033' | sed 's/\[[0-9;]*[A-Za-z]//g'
	return $rc
}

# ---------------------------------------------------------------- 网关密钥（插件留存的那份）
# 为什么要有这份副本：
#   OpenClaw 会把配置里的明文凭据迁进密钥库（配置里只剩一个 SecretRef）。密钥库里
#   secret 类型的值是**只写不读**的 —— `openclaw secrets store get` 的帮助原话是
#   “Read an env-kind value; secret-kind values are write-only”；官方读取途径
#   `gateway auth-token --show` 又要求交互式终端（标准输出不是 TTY 就拒绝打印），
#   而 LuCI 只能用管道捕获，OpenWrt 上也不一定有 script(1) 可以模拟终端。
#   于是密钥一旦被迁走，插件就再也不知道它，「打开控制台」没法带 token 自动登录。
#   所以趁还知道的时候留一份：目录 0700、文件 0600、root 属主，与删除密码、
#   加密口令放在同一个 secure/ 下（oc_harden_root_paths 会把它从网关用户手里收回）。
oc_gwtoken_file() {
	printf '%s/secure/gateway-token' "$(oc_base_dir 2>/dev/null)"
}

oc_gwtoken_saved() {
	# 打印插件留存的网关密钥；没有则无输出并返回 1。
	local f
	f="$(oc_gwtoken_file)"
	[ -n "$f" ] && [ -s "$f" ] || return 1
	sed -n '1p' "$f" 2>/dev/null | tr -d '\r\n'
}

oc_gwtoken_write() {
	# oc_gwtoken_write <文件> <密钥> -> 0 表示已写入 root-only 文件。stdout 恒为空。
	#
	# 密钥只出现在 shell 内建命令的参数位（printf 是 busybox 的内建），不进任何
	# 外部进程的 argv —— /proc/<pid>/cmdline 全局可读，这是本项目的安全基线。
	# 先写 0600 的新文件再原子替换，不出现「半截密钥」的窗口；临时名带 pid，
	# 两次并发调用各写各的，不会互相覆盖。
	local f="$1" tok="${2:-}" dir
	case "$tok" in ''|*[!A-Za-z0-9._~+/=-]*) return 1 ;; esac
	[ "${#tok}" -ge 24 ] || return 1	# 官方：少于 24 字符的 token 会被安全审计告警
	dir="$(dirname "$f")"
	[ -n "$f" ] && [ -n "$dir" ] && [ "$dir" != "/" ] || return 1
	(umask 077 && mkdir -p "$dir" && chmod 700 "$dir") || return 1
	if (umask 077 && printf '%s\n' "$tok" >"$f.new.$$" && mv -f "$f.new.$$" "$f"); then
		chmod 600 "$f" 2>/dev/null
		chown root:root "$f" 2>/dev/null
		return 0
	fi
	rm -f "$f.new.$$" 2>/dev/null
	return 1
}

oc_gwtoken_remember() {
	# oc_gwtoken_remember <密钥> -> 直接把一个**已经生效**的密钥记为正式副本。
	# 只用于「配置里本来就是这个明文」「刚生成并写进了配置」这两种确定生效的情况。
	oc_gwtoken_write "$(oc_gwtoken_file)" "$1"
}

oc_gwtoken_pending() {
	# 「准备启用」的新密钥先放这里，配置确认写成功后才转正（见 oc_gwtoken_rotate）
	printf '%s/secure/gateway-token.pending' "$(oc_base_dir 2>/dev/null)"
}

oc_gwtoken_drop_pending() {
	rm -f "$(oc_gwtoken_pending)" "$(oc_gwtoken_pending).new."* 2>/dev/null
}

oc_gwtoken_forget() {
	rm -f "$(oc_gwtoken_file)" "$(oc_gwtoken_file).new."* \
		"$(oc_gwtoken_pending)" "$(oc_gwtoken_pending).new."* 2>/dev/null
}

oc_gwtoken_remote_linked() {
	# -> 0 表示本机 CLI 的连接凭据 gateway.remote.token 是单独配置的、且没有另外的
	# gateway.remote.url（即它指向的就是本机网关）。只有这种情况换密钥时要一并更新：
	# 否则换完 auth.token，插件自己执行的 openclaw 命令会被网关拒绝。
	# 配了 remote.url 的不动 —— 那可能是指向另一台网关的凭据。
	local conf rt
	conf="$(oc_conf 2>/dev/null)"
	[ -f "$conf" ] || return 1
	[ -z "$(oc_json_get "$conf" '$.gateway.remote.url' 2>/dev/null)" ] || return 1
	rt="$(oc_json_get "$conf" '$.gateway.remote.token' 2>/dev/null)"
	[ -n "$rt" ]
}

oc_gwtoken_patch_kill() {
	# 看门狗触发后，清掉可能还挂着的 `openclaw config patch --stdin`。
	# 按 /proc/<pid>/cmdline 逐个匹配**这条命令本身**；不用 pgrep -f openclaw ——
	# 那个模式会连带杀掉网关和插件自己的进程（本项目的安全基线明令禁止）。
	local p c
	for p in /proc/[0-9]*; do
		c="$(tr '\000' ' ' <"$p/cmdline" 2>/dev/null)" || continue
		case "$c" in
			*'config patch --stdin'*) kill -KILL "${p#/proc/}" 2>/dev/null ;;
		esac
	done
	return 0
}

oc_gwtoken_push() {
	# oc_gwtoken_push <密钥> -> 0 表示已写进 OpenClaw 配置。密钥只经标准输入传递。
	#
	# 用官方的 `openclaw config patch --stdin`：从标准输入读一个 JSON 对象，对象
	# 递归合并，**整份配置校验通过后才落盘**（官方文档 Write safety：校验失败则
	# 现有配置原样保留）。不直接改 openclaw.json，也不把密钥放进 `config set`
	# 的参数位或 --batch-json。
	# gateway.auth.mode 一并写成 token：官方说明「认证模式不变时密钥轮换会热生效，
	# 模式变化才需要重启」，显式写死模式是为了保证这个前提成立。
	# token 的字符集已在 oc_gwtoken_write 里限定，直接拼进 JSON 字符串是安全的。
	#
	# **不能**用 oc_as_user_timeout 来套超时：没有 timeout 命令的设备上，它的包装
	# 脚本会把命令放进后台（"$@" &），而后台进程的标准输入是 /dev/null，
	# `--stdin` 读到的是空输入 —— 真机（2026-12-02，iStoreOS 25.12.6）正是这种情况。
	# 这里改成：整条管道放后台，由外层看门狗到点终止。管道右侧的标准输入来自
	# 管道本身，su -c 原样透传，中间没有任何会吞掉标准输入的环节。
	local tok="$1" patch pid wp rc
	patch="{\"gateway\":{\"auth\":{\"mode\":\"token\",\"token\":\"$tok\"}"
	if oc_gwtoken_remote_linked; then
		patch="$patch,\"remote\":{\"token\":\"$tok\"}"
	fi
	patch="$patch}}"
	# 先取默认值再校验。只写 case 而不赋值的话，变量未设置时依然是空，
	# 看门狗里的 sleep "" 会立刻返回，把刚起来的管道当场杀掉。
	OC_GWTOKEN_PUSH_TIMEOUT="${OC_GWTOKEN_PUSH_TIMEOUT:-120}"
	case "$OC_GWTOKEN_PUSH_TIMEOUT" in ''|*[!0-9]*|0) OC_GWTOKEN_PUSH_TIMEOUT=120 ;; esac
	( printf '%s\n' "$patch" | oc_as_user env HOME="$(oc_home_dir)" \
		TMPDIR="$(oc_base_dir)/tmp" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
		"$(oc_oc_bin)" config patch --stdin ) >/dev/null 2>&1 &
	pid=$!
	( sleep "$OC_GWTOKEN_PUSH_TIMEOUT"; kill -TERM "$pid" 2>/dev/null; \
		oc_gwtoken_patch_kill ) >/dev/null 2>&1 &
	wp=$!
	rc=0
	wait "$pid" 2>/dev/null || rc=$?
	kill "$wp" 2>/dev/null
	wait "$wp" 2>/dev/null
	return "$rc"
}

oc_gwtoken_rotate() {
	# 换一个新的网关密钥。stdout 恒为空；失败原因在 OC_GWTOKEN_ERR。
	#
	# 这会让旧密钥立即失效，只能由用户明确确认后触发（控制器的 api_token_reset
	# 要求 POST + confirm=1）。官方轮换清单：生成并设置新密钥 -> 更新各客户端 ->
	# 确认旧密钥已不可用。
	#
	# 两阶段，正式副本里永远是「已经确认生效」的密钥：
	#   1) 新密钥写进暂存文件（gateway-token.pending）；
	#   2) 写 OpenClaw 配置；
	#   3) 配置写成功了，才把暂存文件转正为正式副本。
	# 如果反过来「先存正式副本、再改配置」，进程恰好死在两步之间时，副本里是一个
	# 还没生效的密钥 —— 而读取接口因为它非空就不再进入更换流程，从此卡死。
	# 第 2 步失败时只清暂存、不动正式副本，所以也不需要「把副本恢复成旧值」。
	OC_GWTOKEN_ERR=""
	local tok old bin conf mode
	bin="$(oc_oc_bin 2>/dev/null)"
	if [ -z "$bin" ] || [ ! -x "$bin" ]; then
		OC_GWTOKEN_ERR="OpenClaw 未安装"
		return 1
	fi
	conf="$(oc_conf 2>/dev/null)"
	if [ ! -f "$conf" ]; then
		OC_GWTOKEN_ERR="找不到 OpenClaw 配置文件"
		return 1
	fi
	# 只在网关本来就是「密钥认证」时才换。用户如果配的是密码认证或别的模式，
	# 这里把模式改成 token 就等于悄悄换掉了他的登录方式 —— 拒绝并说明原因。
	# 空值按 token 处理：OpenClaw 的默认认证模式就是 token。
	mode="$(oc_json_get "$conf" '$.gateway.auth.mode' 2>/dev/null)"
	case "$mode" in
		''|token) ;;
		*)
			OC_GWTOKEN_ERR="当前网关的认证模式是 ${mode}，不是密钥认证；为了不改变现有的登录方式，没有更换密钥"
			return 1 ;;
	esac
	tok="$(oc_rand_hex)"
	case "$tok" in ''|*[!0-9a-f]*)
		OC_GWTOKEN_ERR="无法生成安全随机密钥（随机源不可用）"
		return 1 ;;
	esac
	# 上次更换中途被打断可能留下暂存文件：它对应的密钥不一定生效过，直接丢弃。
	oc_gwtoken_drop_pending
	if ! oc_gwtoken_write "$(oc_gwtoken_pending)" "$tok"; then
		OC_GWTOKEN_ERR="无法保存密钥副本（$(oc_gwtoken_file 2>/dev/null)）"
		return 1
	fi
	if ! oc_gwtoken_push "$tok"; then
		oc_gwtoken_drop_pending
		OC_GWTOKEN_ERR="写入 OpenClaw 配置失败（配置校验未通过，或网关用户无法写配置文件）。如果刚才等了很久才失败，网关密钥可能其实已经变了 —— 再点一次「复制网关密钥」并确认更换即可恢复"
		return 1
	fi
	if ! mv -f "$(oc_gwtoken_pending)" "$(oc_gwtoken_file)"; then
		OC_GWTOKEN_ERR="新密钥已经写进 OpenClaw 配置，但插件没能保存它的副本（$(oc_gwtoken_file 2>/dev/null)）；请检查目录权限后重新更换一次"
		return 1
	fi
	chmod 600 "$(oc_gwtoken_file)" 2>/dev/null
	return 0
}

# ---------------------------------------------------------------- 删除密码
# 删除备份（本地 / 云端）前的二次确认密码。与「加密口令」完全独立：
#   * 加密口令用于解密备份内容，必须能还原成原文，所以只能明文存 0600 文件；
#   * 删除密码只用于「你是不是真的要删」，永远不需要还原，所以**只存哈希**。
# 两者共用一套存储会让「改了删除密码导致老备份解不开」，必须分开。
#
# 存储：$(oc_base_dir)/secure/delpass，目录 0700、文件 0600、root 属主。
# 内容：<alg>:<hex>:<salt>
#   alg 记录算法（sha256 / md5），验证时按存储的算法重算 —— 否则某天系统
#   补上 sha256sum，之前用 md5 存的密码就再也验证不过。
oc_delpass_dir()  { printf '%s/secure' "$(oc_base_dir)"; }
oc_delpass_file() { printf '%s/delpass' "$(oc_delpass_dir)"; }

oc_delpass_present() {
	local f
	f="$(oc_delpass_file)"
	[ -f "$f" ] && [ -s "$f" ]
}

oc_delpass_hash_alg() {
	# oc_delpass_hash_alg <alg> <salt> <pass> -> stdout 十六进制摘要
	#
	# 口令只经 stdin 进 printf 的参数位，不进 argv：/proc/<pid>/cmdline 全局可读。
	# printf '%s%s' 不会解释参数里的反斜杠（POSIX 只对格式串做转义），
	# 所以含 \ 的口令也能正确参与计算。
	local alg="$1" salt="$2" pass="$3" hex
	case "$alg" in
		sha256)
			command -v sha256sum >/dev/null 2>&1 || return 1
			hex="$(printf '%s%s' "$salt" "$pass" | sha256sum 2>/dev/null | awk '{print $1}')" ;;
		md5)
			command -v md5sum >/dev/null 2>&1 || return 1
			hex="$(printf '%s%s' "$salt" "$pass" | md5sum 2>/dev/null | awk '{print $1}')" ;;
		*) return 1 ;;
	esac
	[ -n "$hex" ] || return 1
	printf '%s' "$hex"
}

oc_delpass_set() {
	# oc_delpass_set <pass> -> 0 成功 / 1 失败（不打印任何东西到 stdout）
	local pass="$1" dir f salt alg h tmp
	dir="$(oc_delpass_dir)"
	f="$(oc_delpass_file)"
	mkdir -p "$dir" 2>/dev/null || return 1
	chmod 700 "$dir" 2>/dev/null || true

	salt="$(oc_rand_hex 2>/dev/null)" || salt=""
	[ -n "$salt" ] || return 1

	if command -v sha256sum >/dev/null 2>&1; then alg=sha256; else alg=md5; fi
	h="$(oc_delpass_hash_alg "$alg" "$salt" "$pass")" || return 1
	[ -n "$h" ] || return 1

	# 先写同目录临时文件再 mv：中断时不会留下半截密码文件（那会让用户
	# 既删不掉也设不了新密码）。
	tmp="$dir/.delpass.$$"
	rm -f "$tmp" 2>/dev/null
	if ! ( umask 077; printf '%s:%s:%s' "$alg" "$h" "$salt" >"$tmp" && echo >>"$tmp" ) 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null
		return 1
	fi
	chmod 600 "$tmp" 2>/dev/null || true
	if ! mv -f "$tmp" "$f" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null
		return 1
	fi
	chmod 600 "$f" 2>/dev/null || true
	return 0
}

oc_delpass_verify() {
	# oc_delpass_verify <pass> -> 0 匹配 / 1 不匹配或未设置
	local pass="$1" f line alg want salt got
	f="$(oc_delpass_file)"
	oc_delpass_present || return 1
	line="$(head -n 1 "$f" 2>/dev/null)"
	alg="${line%%:*}"
	line="${line#*:}"
	want="${line%%:*}"
	salt="${line#*:}"
	[ -n "$alg" ] && [ -n "$want" ] && [ -n "$salt" ] || return 1
	got="$(oc_delpass_hash_alg "$alg" "$salt" "$pass")" || return 1
	[ -n "$got" ] || return 1
	# 定长比较：本地 HTTP 界面上时序攻击不现实，但比较本身没有成本，
	# 不做反而要在评审里解释「为什么这里可以例外」。
	[ "${#got}" -eq "${#want}" ] || return 1
	[ "$got" = "$want" ]
}

oc_delpass_clear() {
	# 只删这一个文件；不存在也算成功（幂等）。
	local f
	f="$(oc_delpass_file)"
	[ -e "$f" ] || [ -L "$f" ] || return 0
	rm -f "$f" 2>/dev/null
}

oc_rmtree() {
	# oc_rmtree <path> -> 删除目录内容与目录本身；不存在时静默成功。
	#
	# 用 find -depth -delete 而不是 rm -rf：
	#   * 不跟随符号链接（-delete 隐含 -depth，且 find 默认不解引用）；
	#   * 递归删除的动作范围能一眼看懂；
	#   * 与 install.sh 清理 node 目录的写法一致。
	# 这是本项目对"删目录"的统一做法，新增代码请用它。
	local d="${1:-}"
	[ -n "$d" ] || return 0
	[ -e "$d" ] || return 0
	# 拒绝危险目标：这些目录删了会毁系统。调用方本不该传进来，
	# 但删目录是不可逆操作，多一道闸不值钱。
	case "$d" in
		/|/tmp|/var|/etc|/usr|/root|/overlay|/rom|/proc|/sys|/dev|/run|/mnt|/bin|/sbin|/lib)
			oc_err "拒绝删除系统路径：$d"
			return 1 ;;
	esac
	find "$d" -depth -delete 2>/dev/null
	return 0
}

oc_kill_tree() {
	# Kill ONLY the actual gateway process (and its direct children).
	# The old form was `pgrep -f openclaw | kill -9`: it matched *anything* with
	# "openclaw" in the command line - including this very script and a user's
	# `tail -f openclaw.log` - and the uninstall would kill itself halfway.
	#
	# 先 TERM 再等，最后才 KILL：直接 SIGKILL 会让 sqlite 的 -wal 留在热状态，
	# 而且进程还没释放 18789 时下一步 start 就撞端口。调用方（uninstall）
	# 在这之后会 rm -rf 程序目录，所以必须确认进程真的没了。
	local p kids i
	# 第一轮：TERM，给 30 秒（与 init.d 的 term_timeout 对齐）
	for p in $(oc_gateway_pids); do
		kids="$(pgrep -P "$p" 2>/dev/null)"
		# shellcheck disable=SC2086
		[ -n "$kids" ] && kill $kids 2>/dev/null
		kill "$p" 2>/dev/null
	done
	i=0
	while [ -n "$(oc_gateway_pids)" ] && [ "$i" -lt 30 ]; do
		sleep 1
		i=$((i + 1))
	done
	# 第二轮：仍在的才 KILL
	for p in $(oc_gateway_pids); do
		kids="$(pgrep -P "$p" 2>/dev/null)"
		# shellcheck disable=SC2086
		[ -n "$kids" ] && kill -9 $kids 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	# 再等 5 秒确认；还有残留就返回失败，让调用方别急着 rm -rf
	i=0
	while [ -n "$(oc_gateway_pids)" ] && [ "$i" -lt 5 ]; do
		sleep 1
		i=$((i + 1))
	done
	[ -z "$(oc_gateway_pids)" ]
}

oc_gateway_age_ok() {
	# oc_gateway_age_ok <secs> -> 0 表示网关进程启动还不到 <secs> 秒
	#
	# 用途：OpenClaw 2026.11 起启动要 15-40 秒（进程引导 → schema 预检 →
	# 会话准入 → 插件加载 → 端口绑定）。这段时间里进程在跑、端口还没监听，
	# 状态页若照常探测就会显示「运行中（端口未应答）」，用户以为坏了。
	# 拿不到进程年龄时返回 1（不下结论），调用方按原逻辑处理。
	local secs="${1:-120}" p started now age
	case "$secs" in ''|*[!0-9]*) secs=120 ;; esac
	now="$(date +%s 2>/dev/null)"
	case "$now" in ''|*[!0-9]*) return 1 ;; esac
	for p in $(oc_gateway_pids 2>/dev/null); do
		started="$(stat -c %Y "/proc/$p" 2>/dev/null)"
		case "$started" in ''|*[!0-9]*) continue ;; esac
		age=$((now - started))
		[ "$age" -lt "$secs" ] && return 0
	done
	return 1
}

oc_gateway_pids() {
	# pids of the real gateway process.
	#
	# 判据不能只看 argv[0] 是不是 node 二进制。网关启动后 Node 会把
	# process.title 改成 "openclaw-gateway"，Linux 上这会**直接改写 argv[0]**，
	# 于是 /proc/<pid>/cmdline 变成只有一个 token 的 "openclaw-gateway"，
	# 既不含 node 路径也不含 "gateway run"。同理 comm 变成 "openclaw-gatewa"
	# （15 字符截断），所以 `pgrep -x node` 也永远不中。
	#
	# 性能：**不能对每个 pid 都 fork**。原来的写法对每个 pid 跑
	# `tr` + `head` 两次命令替换，几百个进程就是上千次 fork —— 单次调用
	# 在路由器上要几秒，而 install.sh 的「等进程退出」循环每秒调一次，
	# 于是升级过程像卡死。这里先用内建 read 读 comm（零 fork）预筛，
	# 只有 comm 像 node / openclaw-gatewa 的才去读 cmdline。
	local d p comm a0 nb cmd
	nb="$(oc_node_bin 2>/dev/null)"
	for d in /proc/[0-9]*; do
		p="${d#/proc/}"
		[ "$p" = "$$" ] && continue
		comm=""
		[ -r "$d/comm" ] && read -r comm 2>/dev/null <"$d/comm"
		[ -n "$comm" ] || continue

		# 主判据：process.title 改写后 comm 是 openclaw-gatewa（15 字符截断）
		case "$comm" in
			openclaw-gatewa*|openclaw-gateway)
				printf '%s\n' "$p"
				continue ;;
		esac

		# 兼容分支：还没改 title 时 comm 是 node / node-MainThread
		case "$comm" in
			node|node-*) ;;
			*) continue ;;
		esac

		[ -r "$d/cmdline" ] || continue
		cmd="$(tr '\0' '\n' 2>/dev/null <"$d/cmdline")"
		[ -n "$cmd" ] || continue
		a0="$(printf '%s\n' "$cmd" | head -n1)"
		if [ -n "$nb" ] && [ "$a0" = "$nb" ]; then
			case "$(printf '%s' "$cmd" | tr '\n' ' ')" in
				*" gateway "*|*" gateway run"*) printf '%s\n' "$p" ;;
			esac
		fi
	done
}

oc_ensure_user() {
	if ! grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null; then
		if command -v useradd >/dev/null 2>&1; then
			useradd -r -M -s /bin/false -d "$(oc_home_dir)" "$OC_USER" >/dev/null 2>&1
		elif command -v adduser >/dev/null 2>&1; then
			adduser -D -H -S -s /bin/false -h "$(oc_home_dir)" "$OC_USER" >/dev/null 2>&1
		fi
	fi
	grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null
}

oc_fs_supports_fowner() {
	# oc_fs_supports_fowner <dir> -> 0 = 支持设置属主，1 = 不支持
	#
	# exfat / vfat / ntfs 在 Linux 上没有真正的 uid/gid 语义（挂载时用一个
	# 全局 uid 顶替），`chown` 必然失败。而这几个文件系统恰恰是 USB 硬盘/
	# SSD 上最常见的（本插件也允许把数据装到它们上面），于是每次启动都刷
	# "无法把 xxx 的属主改为 openclaw，网关可能因权限不足失败" ——
	# 用户看到告警却做不了任何事，因为这不是可以修的。
	#
	# 判据**以 /proc/mounts 为准**：stat -f -c %T 在部分场合（MSYS、某些
	# 内核）返回 "UNKNOWN (0x...)"，据此判断会一律当成"支持"，等于没修。
	# 做法：把目标路径解析成物理路径，找它**最长匹配**的挂载点，取 fs 类型。
	local d="${1:-}" phys mnt fst best="" bestlen=-1 bestfst=""
	[ -n "$d" ] || return 1
	[ -e "$d" ] || return 1
	phys="$(readlink -f "$d" 2>/dev/null)" || phys=""
	[ -n "$phys" ] || phys="$d"

	if [ -r /proc/mounts ]; then
		while read -r _dev _mnt fst _rest; do
			[ -n "$_mnt" ] || continue
			# 只接受目标路径的**前缀**挂载点，取最长的那个（即真正的所属挂载）
			case "$phys" in
				"$_mnt"|"$_mnt"/*) ;;
				*) continue ;;
			esac
			[ "${#_mnt}" -gt "$bestlen" ] || continue
			best="$_mnt"; bestlen="${#_mnt}"; bestfst="$fst"
		done </proc/mounts
	fi

	if [ -z "$bestfst" ]; then
		# 没有 /proc/mounts 或没能匹配：退回 stat -f，且只在能拿到**具体
		# 类型名**时才采信；拿不到就当支持（宁可多试一次 chown）。
		bestfst="$(stat -f -c %T "$phys" 2>/dev/null)"
		case "$bestfst" in *UNKNOWN*|''|*'('*) bestfst="" ;; esac
	fi

	case "$bestfst" in
		exfat|msdos|vfat|fat|fat32|ntfs|ntfs3|fuseblk|cifs|smb|cifs*|smb*|nfs|nfs4|nfs*|9p|tmpfs|ramfs)
			return 1 ;;
		*)
			return 0 ;;
	esac
}

oc_probe_user_access() {
	# 以服务用户身份验证目录可写（供 install / repair / selftest 共用）。
	# root 的 [ -w ] 对被 root 拥有的 0755 目录永远为真，不能作为判据。
	local d="${1:-}" probe rc
	[ -d "$d" ] || return 1
	probe="$d/.oc-write-probe.$$"
	su -s /bin/sh "${OC_USER:-openclaw}" -c "touch '$probe' 2>/dev/null" 2>/dev/null
	rc=$?
	# 判 rc 之外还要确认文件真的建出来了：某些文件系统上 touch 不报错但
	# 没有创建（或创建在别处）。两者都满足才算"可写"。
	if [ "$rc" -eq 0 ] && [ -f "$probe" ]; then
		rm -f "$probe" 2>/dev/null || true
		return 0
	fi
	rm -f "$probe" 2>/dev/null || true
	return 1
}

oc_is_tmp_root() {
	# oc_is_tmp_root <path> -> 0 当且仅当 basename 是 openclaw-<纯数字>
	#
	# 为什么不能只靠 glob openclaw-[0-9]*：那一层还有 openclaw-<date>.log
	# （形如 openclaw-2026-10-25.log，以数字开头，会被 glob 命中）。
	# 靠 [ -d ] 挡掉文件是不够的 —— 判据要独立成立，不依赖"它恰好是文件"。
	local n suf
	n="${1##*/}"
	case "$n" in openclaw-*) ;; *) return 1 ;; esac
	suf="${n#openclaw-}"
	case "$suf" in ''|*[!0-9]*) return 1 ;; esac
	return 0
}

oc_pin_system_tmp_root() {
	# /tmp/openclaw 钉成 root:root 0700 —— 这是消除"临时根身份错位"的关键。
	#
	# 机制（读 OpenClaw 源码 + Hermes 实机验证）：
	#   resolvePreferredOpenClawTmpDir() 先试 /tmp/openclaw，
	#   合格判据两条：属主 == 当前 uid，且 mode & 0o022 == 0。
	#   不合格就回退 os.tmpdir()/openclaw-<uid>（即 $TMPDIR/openclaw-<uid>），
	#   同样要求属主 == 当前 uid；再不合格则**硬失败**，一切需要状态的操作被拒。
	#
	# 后果链条（就是现场那个故障）：
	#   1. root 的 TMPDIR 是 $BASE/tmp（procd 之外我们自己设的）→
	#      root 的 fallback 落在 **VAR 域内部** $BASE/tmp/openclaw-0；
	#   2. 此后任何一次 chown -R VAR 把它翻成 998；
	#   3. root 再跑 → "has owner uid 998, expected uid 0" → 永久被拒。
	#
	# 钉成 root:root 0700 之后：root 永远命中 preferred（不在 VAR 里造目录），
	# 服务用户走自己的 $TMPDIR/openclaw-<uid>（落在 $BASE/tmp，日志因此落盘，
	# 而不是留在 tmpfs 里每次重启丢失）。
	#
	# 幂等；/tmp 是 tmpfs，重启即失，所以必须在**服务启动路径**里调用，
	# 不能只在装包时做一次。
	mkdir -p /tmp/openclaw 2>/dev/null || return 0
	chown root:root /tmp/openclaw 2>/dev/null || true
	# 权限位必须一起钉：判据含 mode & 0o022 == 0，改成 0777 会让 root 的
	# preferred 判定失败、又退回 fallback，污染复发。
	chmod 700 /tmp/openclaw 2>/dev/null || true
	return 0
}

oc_sweep_stale_tmp() {
	# 清掉临时根里**别的身份**留下的 openclaw-<uid> 目录。
	#
	# 只匹配 openclaw-[0-9]：同一层还有 openclaw-update-report-*、
	# openclaw-update-run-handoff-*、openclaw-<date>.log，
	# 用 openclaw-* 会把它们一起删掉（Hermes 实测误删 9 个）。
	#
	# ⚠️ 绝不清 $state_dir/tmp —— 自 OpenClaw 2026.10 起，状态所有权锁就住在
	#   $OPENCLAW_STATE_DIR/tmp/openclaw-<uid>/state.<hash>.lock
	# （官方 gateway-lock 文档）。它和"临时目录"同名同位置，但**不是**缓存：
	#   删掉它 = 把正在进行的网关/维护的锁 sidecar 抽走，于是数据库里留下一条
	#   指向已消失进程的租约，之后每次启动与 doctor 都被判为
	#   "undergoing offline maintenance by sqlite-maintenance process <pid>"，
	#   而那个 pid 早已不存在 —— 表现为「升级到 10.8 后网关永远起不来，
	#   doctor 也修不好」。这条是实机踩到的。
	# 只清真正的一次性临时根：$base/tmp（网关 TMPDIR）与 /tmp。
	local base state uid d root o name
	base="$(oc_base_dir 2>/dev/null)/tmp"
	state="$(oc_state_dir 2>/dev/null)"
	uid="$(id -u "${OC_USER:-openclaw}" 2>/dev/null)"
	case "${uid:-}" in ''|*[!0-9]*) return 0 ;; esac

	for root in "$base" /tmp; do
		[ -d "$root" ] || continue
		# 防御：万一 base 恰好指向 state 目录，别把锁一起删了
		[ -n "$state" ] && [ "$root" = "$state/tmp" ] && continue
		for d in "$root"/openclaw-*; do
			[ -d "$d" ] || continue
			# 必须是 openclaw-<纯数字>：同层还有 openclaw-<date>.log 等，
			# 只靠 glob 与 [ -d ] 挡不干净。
			oc_is_tmp_root "$d" || continue
			name="${d##*/}"
			# 服务用户自己的保留
			[ "${name#openclaw-}" = "$uid" ] && continue
			o="$(stat -c %u "$d" 2>/dev/null)"
			rm -rf "$d" 2>/dev/null && \
				oc_warn "已清理残留临时根 $d（原属主 uid=${o:-未知}）"
		done
	done
	return 0
}

oc_state_lock_pid() {
	# oc_state_lock_pid <lockfile> -> 打印锁文件里记录的 pid；读不到返回 1
	local f="$1" p
	[ -f "$f" ] || return 1
	p="$(sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$f" 2>/dev/null | head -n1)"
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	printf '%s' "$p"
	return 0
}

oc_state_owner_pids() {
	# oc_state_owner_pids <state-dir> -> 每行一个记录在所有权 sidecar 里的 pid
	#
	# 官方 gateway-lock 文档：所有权在
	#   $OPENCLAW_STATE_DIR/tmp/openclaw-<uid>/state.<hash>.lock
	# 以及兼容投影 gateway.state.lock 里记录 pid / 进程启动身份。
	# 这里只读这些 sidecar，**不改不删**；读不到合法 pid 就什么都不输出
	# （宁可少报，也不要把一个瞎猜的 pid 交给 kill）。
	local sd="$1" d f pid
	[ -n "$sd" ] || return 0
	[ -d "$sd/tmp" ] || return 0
	for d in "$sd"/tmp/openclaw-*; do
		[ -d "$d" ] || continue
		for f in "$d"/state*.lock "$d"/gateway.state.lock; do
			[ -f "$f" ] || continue
			pid="$(oc_state_lock_pid "$f" 2>/dev/null)" || continue
			case "$pid" in ''|*[!0-9]*) continue ;; esac
			printf '%s\n' "$pid"
		done
	done | sort -u
	return 0
}

oc_http_answers() {
	# oc_http_answers <port> [bind] -> 0 端口在应答 HTTP
	#
	# 判据是"拿到**任意** HTTP 状态码"，不是"2xx/3xx"。这条是真机证据逼出来的：
	# 在同一台设备上 `openclaw gateway status` 报 "Connectivity check: ok"，
	# 而插件报 reachable=false、状态页显示「运行中（端口未应答）」。原因就是
	# 网关的 / 需要鉴权，未带 token 回 401/404，旧判据只认 2xx/3xx，把
	# **健康网关判成了死的**。
	# 401/403/404/5xx 都证明 socket 已监听、HTTP 栈在工作；只有连不上（000）
	# 才算不应答。顺序：先 /healthz（官方健康端点），再 /（兼容老版本）。
	#
	# 主机顺序与状态页一致（bind=lan/auto 时先 LAN IP 再回环）：网关的 bind
	# 可能来自 openclaw.json 只监听 LAN，回环探测会失败。
	#
	# 协议跟着配置走：OpenClaw 2026.12 的 gateway.tls.enabled=true 会让端口变成
	# HTTPS/WSS 监听，明文 http:// 探测拿不到任何状态码（curl 000），而网关
	# 其实好好的 —— 真机上 gateway health 是 OK，状态页却报「端口未应答」。
	# 先按配置里的协议探，再拿另一种协议兜底（刚切换、配置与实际不一致时
	# 也能判对）。连不上时每次 curl 很快就被 RST，多试一种协议不拖慢页面。
	local port="$1" bind="${2:-lan}" code host path scheme
	case "$port" in ''|*[!0-9]*) return 1 ;; esac
	command -v curl >/dev/null 2>&1 || return 1
	for scheme in $(oc_gateway_schemes); do
		for host in $(oc_probe_hosts_plain "$bind"); do
			for path in /healthz /; do
				code="$(oc_curl_status "$scheme" "$host" "$port" "$path")"
				case "$code" in
					[1-5][0-9][0-9]) return 0 ;;
				esac
			done
		done
	done
	return 1
}

oc_gateway_tls() {
	# oc_gateway_tls -> 0 配置里启用了 gateway.tls（网关监听 HTTPS/WSS）
	#
	# 只读配置文件，不起 node：这个函数在状态轮询路径上。
	# 读不到配置、没有 jsonfilter、或值不是 true，一律按「没启用」处理 ——
	# 探测那边还有另一种协议兜底，判错的代价只是多一次很快失败的 curl。
	local conf v
	conf="$(oc_conf 2>/dev/null)"
	[ -n "$conf" ] && [ -f "$conf" ] || return 1
	v="$(oc_json_get "$conf" '$.gateway.tls.enabled' 2>/dev/null | head -n1)"
	[ "$v" = "true" ]
}

oc_gateway_scheme() {
	# oc_gateway_scheme -> https | http（给界面上拼控制台地址用）
	if oc_gateway_tls; then printf 'https'; else printf 'http'; fi
}

oc_gateway_schemes() {
	# oc_gateway_schemes -> 依次尝试的协议（每行一个）
	if oc_gateway_tls; then printf 'https\nhttp\n'; else printf 'http\nhttps\n'; fi
}

oc_curl_status() {
	# oc_curl_status <scheme> <host> <port> <path> -> HTTP 状态码（连不上是 000）
	#
	# https 加 -k：gateway.tls.autoGenerate 生成的是自签名证书，过不了校验。
	# 这里只是本机探活，不发送任何凭据，不校验证书不会泄露什么。
	local scheme="$1" host="$2" port="$3" path="$4"
	case "$port" in ''|*[!0-9]*) printf '000'; return 1 ;; esac
	case "$scheme" in
		https)
			curl -sk -o /dev/null --connect-timeout 1 --max-time 2 \
				-w '%{http_code}' "https://${host}:${port}${path}" 2>/dev/null ;;
		*)
			curl -s -o /dev/null --connect-timeout 1 --max-time 2 \
				-w '%{http_code}' "http://${host}:${port}${path}" 2>/dev/null ;;
	esac
}

oc_probe_hosts_plain() {
	# oc_probe_hosts_plain <bind> -> 依次尝试的主机名
	#
	# 与 cli.sh 的 oc_probe_hosts 同一语义，但放在 lib 里（repair.sh 只加载
	# lib.sh，不加载 cli.sh）。两处必须一致，否则"状态页说健康、修复说半死"。
	local bind="${1:-lan}" ip
	case "$bind" in
		lan|auto)
			ip="$(uci -q get network.lan.ipaddr 2>/dev/null)"
			case "$ip" in ''|*[!0-9.]*) ;; *) printf '%s\n' "$ip" ;; esac
			;;
	esac
	# 127.0.0.1 永远试：网关默认也监听回环，
	# 而 LAN IP 在 bind=loopback 时根本不该被访问。
	printf '%s\n' 127.0.0.1
}

oc_stop_pids() {
	# oc_stop_pids <pid...> -> 0 全部退出 / 1 仍有存活
	#
	# 先 TERM 给足退出时间（网关要落盘、释放 SQLite），再 KILL。
	# 参数必须来自 oc_state_owner_pids + 身份核对，不能拿 pgrep 结果直接用：
	# `pgrep -f openclaw` 会命中 tail -f openclaw.log 之类的无关进程。
	local p i alive
	[ "$#" -gt 0 ] || return 0
	for p in "$@"; do
		case "$p" in ''|*[!0-9]*) return 1 ;; 1) return 1 ;; esac
	done
	for p in "$@"; do kill -TERM "$p" 2>/dev/null; done
	i=0
	while [ "$i" -lt 15 ]; do
		alive=""
		for p in "$@"; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
		[ -n "$alive" ] || return 0
		sleep 1
		i=$((i + 1))
	done
	for p in $alive; do kill -KILL "$p" 2>/dev/null; done
	i=0
	while [ "$i" -lt 10 ]; do
		alive=""
		for p in "$@"; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
		[ -n "$alive" ] || return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}

oc_release_blocked_state_owner() {
	# oc_release_blocked_state_owner <state-dir> <port> <bind> [<网关 pid 列表>] [<最小存活秒数>]
	#
	# 解决的真机现象：页面显示「运行中（端口未应答）」。进程还在、procd 也认它
	# 在跑，但它已经半死（卡在启动/迁移里，HTTP 端口永不应答），同时**持有**
	# 状态目录所有权。官方策略是新进程等它最多 5 分钟；procd 的 respawn 永不
	# 放弃，于是每一轮都撞同一个占用者 —— 永远起不来，而日志只说
	# 「Another gateway (pid N) already owns this state directory」。
	#
	# 官方（docs.openclaw.ai/gateway/gateway-lock）允许的路径是：
	#   * 持有者已死 → 运行时自己回收；
	#   * 持有者仍活 → **先停掉它**，再启动（锁文件绝不手工删）。
	# 这里就是"先停掉它"，但只在**三条同时成立**时才动手：
	#   1) sidecar 记录的 pid 仍存活；
	#   2) 该 pid 确实是本插件的网关进程（身份核对，杀错人不可接受）；
	#   3) 该端口当前不应答（健康网关一律不干预，官方行为也是让它继续持有）；
	#   4) 该进程已经存活了足够久（默认 120s）。这一条挡的是"刚被 procd 拉起的
	#      新网关"：它拿到端口前必然不应答，杀它就是杀死正在启动的正常进程。
	#      同时也挡住 PID 复用 —— 复用的新进程一定"很年轻"。
	#
	# 返回：0 = 无占用或已释放；1 = 有占用但无法安全释放（需人工）；
	#       2 = 占用者健康，未做处理；3 = 占用者刚启动，暂不判定。
	local sd="$1" port="$2" bind="${3:-lan}" own="${4:-}" minage="${5:-120}"
	local pids alive p q found now started age
	pids="$(oc_state_owner_pids "$sd" 2>/dev/null)"
	[ -n "$pids" ] || return 0
	if [ -z "$own" ]; then
		own="$(oc_gateway_pids 2>/dev/null)"
	fi
	alive=""
	for p in $pids; do
		kill -0 "$p" 2>/dev/null || continue
		alive="$alive $p"
	done
	# 记录里的进程都已消失：运行时在下次启动会自己回收，不需要我们碰锁。
	[ -n "$alive" ] || return 0
	for p in $alive; do
		found=0
		for q in $own; do
			[ "$q" = "$p" ] && { found=1; break; }
		done
		# 不是我们的网关进程：绝不 kill。可能是用户自己跑的另一个实例，
		# 也可能是同端口竞争的其它服务 —— 交给人判断。
		[ "$found" = "1" ] || return 1
	done
	if oc_http_answers "$port" "$bind"; then
		return 2
	fi
	# 进程存活时长：/proc/<pid> 目录的 mtime 就是进程启动时刻（无需 HZ 换算）。
	# 读不到就不动它 —— 拿不到证据时宁可不作为。
	case "$minage" in ''|*[!0-9]*) minage=120 ;; esac
	now="$(date +%s 2>/dev/null)"
	case "$now" in ''|*[!0-9]*) return 1 ;; esac
	for p in $alive; do
		started="$(stat -c %Y "/proc/$p" 2>/dev/null)"
		case "$started" in ''|*[!0-9]*) return 1 ;; esac
		age=$((now - started))
		# 3 = 进程太年轻，还没到能判定为半死的时候。不能复用 2（那代表
		# "健康在应答"），否则界面会说"已有网关在应答"而端口明明不应答。
		[ "$age" -lt "$minage" ] && return 3
	done
	oc_stop_pids $alive || return 1
	for p in $alive; do
		kill -0 "$p" 2>/dev/null && return 1
	done
	return 0
}

oc_clear_stale_state_lock() {
	# 官方当前恢复协议（docs.openclaw.ai/gateway/gateway-lock）：
	#   1) `openclaw gateway recover-lock` 只做检查，报告记录的 PID、
	#      主机/命名空间、心跳年龄，并给出确认命令；
	#   2) 操作者确认 holder 已停止后，执行输出里给出的
	#      `openclaw gateway recover-lock --confirm <fingerprint>`；
	#      官方用 fs-safe 的"仅在未变化时删除"协议清 sidecar，并在独占
	#      状态所有权下清匹配的 SQLite / PostgreSQL owner lease；
	#   3) 心跳续期、payload 变化、文件被替换或 lease 变化都会让确认失效，
	#      必须重新检查；**不得手工删除锁文件**。
	#
	# 官方文档**没有**规定该命令的输出格式、fingerprint 的形状或退出码语义。
	# 所以这里不猜格式、不用正则去"提取"指纹、不裁剪输出：
	#   * 只调用检查命令，把 rc 与官方原始输出**完整**写进日志；
	#   * 由操作者照抄官方给出的确认命令；
	#   * 无论 rc 是什么，锁都保持原样 —— 不删、不自动 --confirm。
	#
	# 返回：0=没有发现锁（可继续）；1=发现锁且官方检查已执行，必须人工确认；2=无法执行官方检查。
	local sd="$1" ocbin="${2:-}" d f pid out rc
	[ -n "$sd" ] || return 0
	[ -d "$sd/tmp" ] || return 0
	for d in "$sd"/tmp/openclaw-*; do
		[ -d "$d" ] || continue
		for f in "$d"/state*.lock "$d"/gateway.state.lock; do
			[ -f "$f" ] || continue
			pid="$(oc_state_lock_pid "$f" 2>/dev/null)"
			# CLI 路径由调用方传入（self 的 OB）。不在这里猜 OC_OC_DIR ——
			# 那不是库里定义的变量，猜错会让整段逻辑永远走不到，
			# 于是"假装修好了"而实际上什么都没检查。
							if [ -n "$ocbin" ] && [ -x "$ocbin" ]; then
					out="$(oc_as_user_timeout 60 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
						OPENCLAW_STATE_DIR="$sd" OPENCLAW_CONFIG_PATH="$sd/openclaw.json" \
						"$ocbin" gateway recover-lock 2>&1)"
					rc=$?
					# 2026.11.x 起该命令被移除（`openclaw gateway --help` 里没有
					# recover-lock）。新版的锁协议是：进程所有者用 fs-safe 的
					# remove-if-unchanged，**死进程/启动身份变化的锁在启动时自动
					# 回收**，只有「无法验证的外来持有者」才需要人工确认。
					# 因此命令不存在时不能继续 fail-closed —— 那会让网关永远起不来，
					# 用户只能手工去跑 doctor。此处交给网关自己回收，只记一条日志。
					case "$out" in
						*'has no command "recover-lock"'*|*'no such command'*|*"has no command 'recover-lock'"*)
							oc_warn "该 OpenClaw 版本已移除 gateway recover-lock；锁由新版启动时自动回收，继续启动"
							return 0 ;;
					esac
				# 126/127 表示命令不可执行；其它返回码不能单独证明结果。
				# 只有官方输出明确给出 confirm/fingerprint/holder 线索时，
				# 才归类为“需人工恢复”；未知输出 fail-closed 为 2。
					if [ "$rc" = "126" ] || [ "$rc" = "127" ]; then
						oc_warn "状态锁存在，无法执行官方 recover-lock 检查（rc=$rc）；保持原样"
						result=2
					elif printf '%s\n' "$out" | grep -qiE 'confirm|fingerprint|holder|owner'; then
						oc_warn "状态锁存在，官方 recover-lock 检查已返回人工恢复线索；保持原样"
						result=1
					elif [ "$rc" = "0" ]; then
						# A lock is present: rc=0 is not a documented proof that no
						# recovery is needed. Unknown output must never allow doctor.
						oc_warn "状态锁存在，官方 recover-lock 返回 rc=0 但输出未确认人工恢复；fail-closed，保持原样"
						result=2
					else
						oc_warn "状态锁存在，官方 recover-lock 检查结果无法确认（rc=$rc）；保持原样"
						result=2
					fi
					printf '%s\n' "$out" | while IFS= read -r _l; do oc_warn "recover-lock| $_l"; done
					return "$result"
				else
					oc_warn "状态锁存在，无法执行官方 recover-lock 检查（CLI 不可用）；保持原样"
					return 2
				fi
		done
	done
	return 0
}

oc_heal_openclaw_cache_dirs() {
	# oc_heal_openclaw_cache_dirs <target-uid> -> 清掉属主与目标 uid 不符的
	# <cache>/openclaw-<uid> 临时目录，返回删除数。
	#
	# OpenClaw 会校验自己的临时目录 `<cache>/openclaw-<uid>` 的属主必须等于
	# **当前进程 uid**，否则拒绝一切需要状态的操作（体检、doctor --fix、
	# 模型清单），报错形如：
	#   Unsafe fallback OpenClaw temp dir ".../openclaw-0";
	#   has owner uid 998, expected uid 0
	#
	# 这个目录是历史遗留的坑：以前插件用 root 跑过 CLI（生成 openclaw-0），
	# 随后 oc_fix_perms 的 `chown -R` 把整个数据目录交给网关用户（把 openclaw-0
	# 也翻成 998）。之后无论用哪个身份跑，总有一方被拒 —— 而且**与具体 uid
	# 无关**，换一台设备是 1000/1001 也一样。所以判据是"属主是否等于目标
	# uid"，而不是写死某个数字。
	#
	# 这些都是纯缓存目录（可随时重建），删除是安全的；符号链接一律跳过。
	local want="${1:-}" home d dir owner n=0
	[ -n "$want" ] || return 0
	case "$want" in ''|*[!0-9]*) return 0 ;; esac
	for home in "$(oc_home_dir)" "${XDG_CACHE_HOME:-}" "$HOME"; do
		[ -n "$home" ] || continue
		for dir in "$home/.cache"; do
			[ -d "$dir" ] || continue
			[ -L "$dir" ] && continue
			for d in "$dir"/openclaw-*; do
				[ -d "$d" ] || continue
				[ -L "$d" ] && continue
				case "${d##*/}" in
					openclaw-[0-9]*) ;;
					*) continue ;;
				esac
				owner="$(stat -c '%u' "$d" 2>/dev/null)"
				case "$owner" in ''|*[!0-9]*) continue ;; esac
				# 名字里的 uid 与属主不一致 = 历史遗留（典型：openclaw-0
				# 被 chown -R 翻成了网关用户）。这种目录对**任何**身份都不
				# 合法，必须删掉重建，否则 root 永远被 OpenClaw 拒绝。
				name_uid="${d##*-}"
				case "$name_uid" in ''|*[!0-9]*) name_uid="" ;; esac
				if [ -n "$name_uid" ] && [ "$owner" != "$name_uid" ]; then
					rm -rf "$d" 2>/dev/null && n=$((n + 1))
					continue
				fi
				[ "$owner" = "$want" ] && continue
				rm -rf "$d" 2>/dev/null && n=$((n + 1))
			done
		done
	done
	printf '%s' "$n"
}

oc_as_user_timeout() {
	# oc_as_user_timeout <secs> <cmd> [args...] —— 以网关用户执行，并套超时
	#
	# **不能**写成 `oc_as_user oc_timeout 120 cmd ...`：oc_timeout 是 shell
	# 函数，su 过去是一个全新的 shell，函数根本不存在，于是命令变成
	# `oc_timeout: not found`；而 oc_as_user 把 stderr 丢掉了，上层看到的
	# 是"命令成功但没有任何输出"——实测「体检」按钮就是这样变成一片空白的。
	#
	# 也**不能**写成 `oc_as_user sh -c '...oc_timeout "$@"...' sh 120 cmd`：
	# oc_as_user 会对每个参数做单引号 quote，内联脚本里的 `$@` 和双引号会被
	# su 外层的 shell 再次展开，脚本被破坏，实测直接 rc=127 且无输出。
	# 所以用一张固定内容的包装脚本转发：oc_as_user 只对它做普通参数 quote，
	# 不存在嵌套引号被二次展开的问题。
	local secs="$1"; shift
	# 包装脚本必须放在**网关用户可读可执行**的目录里：OC_RUNDIR 是 root 0700，
	# 降权后连目录都进不去。$base/tmp 由本插件创建、属主是网关用户、0700、
	# 在大容量盘上，正合适；拿不到时退回 /tmp（世界可写，但内容固定且每次
	# 都重写，属主是 root）。
	local wrap
	wrap="$(oc_base_dir 2>/dev/null)/tmp/timeout-wrap.sh"
	case "$wrap" in
		/tmp/*|'') wrap="${OC_RUNDIR:-/tmp/.openclaw}/timeout-wrap.sh" ;;
	esac
	# **内容自包含，绝不 source lib.sh**（真机实测，1.8.71 的模型清单就是
	# 被它弄空的）：lib.sh 载入时会 export OPENCLAW_STATE_DIR /
	# OPENCLAW_CONFIG_PATH —— 这两个是**官方 CLI 认的环境变量**。root
	# shell 里 uci 可用、值是对的；但包装脚本在 su 之后以网关用户跑，
	# PATH 一旦不含 /sbin 就拿不到 uci，lib.sh 回退默认值
	# `/mnt/data/OpenClaw/...`，官方 CLI 跟着去读一个不存在的 state 目录，
	# 只输出一行 "Gateway is not running..."，模型列表直接为空
	# （实测 22 行 -> 0 行）。超时逻辑内联进来，不依赖任何函数库。
	if [ ! -s "$wrap" ]; then
		: >"$wrap" 2>/dev/null || return 127
		chmod 755 "$wrap" 2>/dev/null || true
		printf '%s\n' \
			'#!/bin/sh' \
			'# 自包含超时包装：刻意不 source lib.sh（它会 export' \
			'# OPENCLAW_STATE_DIR / OPENCLAW_CONFIG_PATH，su 之后的用户' \
			'# shell 里可能变成默认值，官方 CLI 会跟着读错 state 目录）' \
			'_t="$1"; shift' \
			'if command -v timeout >/dev/null 2>&1; then' \
			'	exec timeout "$_t" "$@"' \
			'fi' \
			'"$@" &' \
			'_pid=$!' \
			'( _i=0' \
			'  while [ "$_i" -lt "$_t" ]; do' \
			'	sleep 1' \
			'	kill -0 "$_pid" 2>/dev/null || exit 0' \
			'	_i=$((_i + 1))' \
			'  done' \
			'  printf "%s\n" "命令超过 ${_t} 秒，已终止" >&2' \
			'  kill -TERM "$_pid" 2>/dev/null' \
			'  sleep 1' \
			'  kill -KILL "$_pid" 2>/dev/null' \
			') >/dev/null 2>&1 &' \
			'_wd=$!' \
			'wait "$_pid" 2>/dev/null' \
			'_rc=$?' \
			'kill "$_wd" 2>/dev/null' \
			'exit "$_rc"' >"$wrap"
	fi
	oc_as_user "$wrap" "$secs" "$@"
}

oc_as_user() {
	# oc_as_user <cmd> [args...] —— 以网关用户身份执行命令
	#
	# 为什么必须这样：OpenClaw 的临时目录是 <cache>/openclaw-<uid>，
	# 并且**校验它属于当前进程的 uid**（防符号链接与共享临时目录攻击）。
	# 我们以 root 跑 CLI 时会创建 openclaw-0，而 oc_fix_perms 的 chown -R
	# 又把它改成网关用户（998）—— 于是下次 root 再跑就报：
	#   Unsafe fallback OpenClaw temp dir "...openclaw-0"; has owner uid 998,
	#   expected uid 0
	# 然后拒绝一切需要状态的操作（doctor、gateway status、插件安装）。
	# 以网关用户执行，uid 自始至终一致，这个冲突不存在。
	#
	# 已经是目标用户时直接 exec，不套 su（省一层进程，也避免 su 的环境差异）。
	local u="${OC_USER:-}"
	[ -n "$u" ] || { "$@"; return $?; }
	[ "$(id -u 2>/dev/null)" = "$(id -u "$u" 2>/dev/null)" ] && { "$@"; return $?; }
	grep -q "^${u}:" /etc/passwd 2>/dev/null || { "$@"; return $?; }

	# 降权之前先把"属主与目标用户不符"的缓存临时目录清掉。
	# 不清的后果见 oc_heal_openclaw_cache_dirs() 的注释：OpenClaw 会以
	# "临时目录属主不对"为由拒绝执行任何需要状态的操作，而页面只会显示
	# "共享状态数据库不可读"，完全指不到真正原因。这一步是幂等的，
	# 正常情况下一个目录都不会删。
	_oc_heal_n="$(oc_heal_openclaw_cache_dirs "$(id -u "$u" 2>/dev/null)" 2>/dev/null)"
	case "$_oc_heal_n" in ''|0|*[!0-9]*) : ;; *) oc_warn "已清理属主不符的 OpenClaw 缓存目录 ${_oc_heal_n} 个" ;; esac

	# 不传 TMPDIR：root 的上下文里 TMPDIR 绝不能指向 VAR 域，否则
	# 它的 fallback 临时根会生在 VAR 里，被后来的 chown -R 翻成服务用户，
	# 从此 root 永久被拒（现场故障的完整成因）。
	# 以服务用户跑时 TMPDIR 由调用方（procd env / 显式传参）决定。
	local quoted="" a
	for a in "$@"; do
		quoted="$quoted $(printf '%s' "$a" | sed "s/'/'\\\\''/g; s/^/'/; s/$/'/")"
	done
	# cwd 必须可访问：root 从 /root(0700) 调用时，su 之后 cwd 仍指向 /root，
	# 子进程在 spawn 阶段 chdir 失败，只报一句与权限无关的
	# "Command failed during launch or output capture (EACCES)"。
	# 这是该报错的唯一成因，必须在命令串**内部** cd。
	quoted="cd $(printf '%s' "${OC_HOME_FOR_USER:-$HOME}" | sed "s/'/'\\\\''/g; s/^/'/; s/$/'/") 2>/dev/null || cd /tmp; $quoted"
	# shellcheck disable=SC2086
	su -s /bin/sh "$u" -c "$quoted" 2>/dev/null
}

oc_clean_sqlite_snapshots() {
	# oc_clean_sqlite_snapshots [keep_newest] [min_age_sec] -> 打印删除的目录数
	#
	# 背景（2026-11-04 真机实测，这是"升级后经常出问题"的根因）：
	#
	# OpenClaw 每次以**只读**方式打开 SQLite（doctor、网关启动、会话读取都会
	# 走到），都会在 `$XDG_CACHE_HOME/openclaw/`（默认 ~/.cache/openclaw）下
	# 用 copy_file_range **复制一份完整数据库**做私有快照，目录名形如
	#   openclaw-sqlite-readonly-v2-<6位随机>
	# 旧版本是 openclaw-sqlite-readonly-<pid>-<随机>。
	#
	# 清理只注册在 @openclaw/fs-safe 的 `process.once("exit")` —— 也就是
	# **只有正常退出才删**。被 SIGKILL / procd 重启 / 崩溃 / 磁盘写满打断时，
	# 快照永久残留，而且每个都是整库大小。
	#
	# 实测后果：一台设备积了 51 个快照 × 约 1.2GB ≈ 63GB，/SSD 用到 100%。
	# 磁盘满之后，下一次升级时 doctor 无法创建新快照 →
	# `SQLite read-only worker failed ... No space left on device` →
	# schema 迁移中断 → 网关启动失败（页面显示"运行中（端口未应答）"）。
	# 每次升级都会再漏一个，所以表现为"升级后经常出问题"。
	#
	# 安全边界：
	#   * 只匹配这两种**确切**目录名，不做任何递归扫描；
	#   * 跳过 mtime 在 min_age_sec 以内的（默认 600 秒）—— 可能正被使用；
	#   * 符号链接不跟随（先判 -d 再判 -L，链接一律跳过）；
	#   * 只删这些目录本身，不碰同级的其它内容。
	#
	# 返回：删除的目录数（整数，写 stdout）。调用方据此决定是否重试。
	local keep="${1:-0}" min_age="${2:-600}" home dir now n=0 d mt age
	now="$(date +%s 2>/dev/null)"
	case "$now" in ''|*[!0-9]*) now=0 ;; esac
	case "$keep" in ''|*[!0-9]*) keep=0 ;; esac
	case "$min_age" in ''|*[!0-9]*) min_age=600 ;; esac

	for home in "$(oc_home_dir)" "${XDG_CACHE_HOME:-}" "$HOME"; do
		[ -n "$home" ] || continue
		for dir in "$home/.cache/openclaw" "$home/openclaw"; do
			[ -d "$dir" ] || continue
			[ -L "$dir" ] && continue
			# 按 mtime 从新到旧排，前 keep 个保留
			while IFS= read -r d; do
				[ -n "$d" ] || continue
				[ -d "$d" ] || continue
				[ -L "$d" ] && continue
				case "${d##*/}" in
					openclaw-sqlite-readonly-v2-*) ;;
					openclaw-sqlite-readonly-[0-9]*-*) ;;
					*) continue ;;
				esac
				mt="$(oc_mtime "$d" 2>/dev/null)"
				case "$mt" in ''|*[!0-9]*) mt=0 ;; esac
				# mt=0（取不到时间）时按"足够旧"处理：这类残留本来就该清
				if [ "$mt" -gt 0 ] && [ "$now" -gt 0 ]; then
					age=$((now - mt))
					[ "$age" -lt "$min_age" ] && continue
				fi
				rm -rf "$d" 2>/dev/null && n=$((n + 1))
			done <<EOF
$(ls -dt "$dir"/openclaw-sqlite-readonly-* 2>/dev/null | tail -n +$((keep + 1)))
EOF
		done
	done
	printf '%s' "$n"
}

oc_harden_root_paths() {
	# oc_harden_root_paths <base> -> 把 base 下 root-only 的凭据与归档路径收紧
	#
	# oc_fix_perms 会 chown -R 整个安装目录给服务用户，但下列路径属于
	# root-only：删除密码哈希、云备份加密口令、备份归档本身。它们必须保持
	# root 属主，否则网关（或任一第三方插件）被攻陷后可直接读走，从
	# "网关失陷"升级成"云端备份全泄"。
	# 这里逐个收紧，而不是把 base 改成白名单递归：白名单漏一个目录就会让
	# 网关写不了自己的运行目录，代价远高于收益。
	# 只处理存在的路径；任何一步失败只告警，不影响调用方返回码。
	local b="${1:-}"
	[ -n "$b" ] || return 0

	local sec="$b/secure"
	if [ -d "$sec" ]; then
		chown -R root:root "$sec" 2>/dev/null || oc_warn "无法把 $sec 属主改回 root"
		chmod -R go-rwx "$sec" 2>/dev/null || oc_warn "无法收紧 $sec 的组/其他权限"
		chmod 700 "$sec" 2>/dev/null || oc_warn "无法把 $sec 权限设为 0700"
	fi

	local pass="$b/cloud/pass"
	if [ -f "$pass" ]; then
		chown root:root "$pass" 2>/dev/null || oc_warn "无法把 $pass 属主改回 root"
		chmod 600 "$pass" 2>/dev/null || oc_warn "无法把 $pass 权限设为 0600"
	fi

	# 云组件根目录本身也必须收回。
	#
	# cloud_secure_reason 是从可执行文件逐级往上检查到 OC_CLOUD_ROOT 的，
	# 每一级都要求 root:root。只修 cloud/bin 而漏掉 $b/cloud 时，父目录仍
	# 是 oc_fix_perms 递归交出去的服务用户，整条链照样判 insecure-owner ——
	# 表现为「明明修了 bin，云备份还是不可用」。
	local cloud_root="$b/cloud"
	if [ -d "$cloud_root" ]; then
		chown root:root "$cloud_root" 2>/dev/null || oc_warn "无法把 $cloud_root 属主改回 root"
		chmod 700 "$cloud_root" 2>/dev/null || oc_warn "无法把 $cloud_root 权限设为 0700"
	fi

	# bdpan 的登录态也必须保持 root-only；oc_fix_perms 先递归交给
	# openclaw，再由这里收回，避免网关进程读到云登录凭据。
	local cloud_home="$b/cloud/home"
	if [ -d "$cloud_home" ]; then
		chown -R root:root "$cloud_home" 2>/dev/null || oc_warn "无法把 $cloud_home 属主改回 root"
		chmod -R go-rwx "$cloud_home" 2>/dev/null || oc_warn "无法收紧 $cloud_home 的组/其他权限"
		chmod 700 "$cloud_home" 2>/dev/null || oc_warn "无法把 $cloud_home 权限设为 0700"
	fi

	# bdpan 本体（$b/cloud/bin）同样必须保持 root-only。
	#
	# 这条曾经漏掉，后果是**静默的**：oc_fix_perms 的 chown -R 把
	# bdpan 改成服务用户，而 cloud_bin_secure 要求它 root:root，
	# 于是「云备份」整条链被自己的安全校验挡死 —— status 仍显示
	# 「已安装」，ls 却返回空列表，日志里只有一行 oc_warn。
	# 触发点很多：装 OpenClaw、改模型、加渠道、恢复备份都会跑
	# oc_fix_perms。所以必须在这里无条件收回，且覆盖目录内全部文件
	# （安装器可能顺带留下其它辅助二进制）。
	local cloud_bin_dir="$b/cloud/bin"
	if [ -d "$cloud_bin_dir" ]; then
		chown -R root:root "$cloud_bin_dir" 2>/dev/null || oc_warn "无法把 $cloud_bin_dir 属主改回 root"
		# 递归收回全部组/其他权限，包含 .installed-version 等隐藏文件；
		# 只做 go-rwx，不抹掉 root 的执行位。顶部目录再明确固定为 0700。
		chmod -R go-rwx "$cloud_bin_dir" 2>/dev/null || oc_warn "无法收紧 $cloud_bin_dir 的组/其他权限"
		chmod 700 "$cloud_bin_dir" 2>/dev/null || oc_warn "无法把 $cloud_bin_dir 权限设为 0700"
		# 只减权限会让「文件被打成 0644/0600」永远修不好：安全校验要求
		# 可执行，而 repair 路径不补 x 位，用户只能靠重装。这里对 bdpan
		# 显式补回属主执行位（0755 = 白名单内的确定结果），不碰其它文件。
		if [ -f "$cloud_bin_dir/bdpan" ] && [ ! -L "$cloud_bin_dir/bdpan" ]; then
			chmod 755 "$cloud_bin_dir/bdpan" 2>/dev/null || oc_warn "无法恢复 bdpan 的执行权限"
		fi
	fi

	local bk="$b/backups"
	if [ -d "$bk" ]; then
		chown -R root:root "$bk" 2>/dev/null || oc_warn "无法把 $bk 属主改回 root"
		chmod -R go-rwx "$bk" 2>/dev/null || oc_warn "无法收紧 $bk 的组/其他权限"
		chmod 700 "$bk" 2>/dev/null || oc_warn "无法把 $bk 权限设为 0700"
	fi
	return 0
}

oc_fix_perms() {
	local base ocdir
	base="$(oc_base_dir)"
	ocdir="$(oc_oc_dir)"

	if [ -d "$base" ]; then
		if grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null; then
			chown -R "$OC_USER":"$OC_GROUP" "$base" 2>/dev/null || chown -R "$OC_USER" "$base" 2>/dev/null
		fi
		chmod -R u+rwX "$base" 2>/dev/null
		# 递归 chown 之后把 root-only 的凭据与归档路径收紧回来。
		# 顺序不能反：先保证网关可写，再收回不该给它的东西。
		# 必须放在这里而不是函数末尾：下面 "$base"/* 分支会提前 return，
		# 而默认 openclaw_dir 正是 "$base/openclaw"，末尾的调用永远到不了。
		oc_harden_root_paths "$base"
	fi

	# 程序目录可以独立于安装目录。那种情况下它不在上面的 chown -R 覆盖范围里，
	# 而网关是以 $OC_USER 运行的 —— 不补这一刀就读不到 node_modules。
	# 注意必须先过安全校验：否则把 openclaw_dir 设成 /etc 就会递归改系统目录属主。
	case "$ocdir" in
		"$base"|"$base"/*) return 0 ;;	# 已在上面处理
	esac
	[ -d "$ocdir" ] || return 0
	if ! oc_oc_dir_safe; then
		oc_warn "跳过程序目录权限修复：$ocdir 未通过安全校验"
		return 0
	fi
	if grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null; then
		chown -R "$OC_USER":"$OC_GROUP" "$ocdir" 2>/dev/null || chown -R "$OC_USER" "$ocdir" 2>/dev/null
	fi
	chmod -R u+rwX "$ocdir" 2>/dev/null
	return 0
}

oc_install_owner_bad() {
	# 安装树属主是否需要修复。返回 0 = 需要修复（树不是 $OC_USER 的）。
	#
	# 为什么单独查这个：OpenClaw 自更新（openclaw update，以网关用户运行）的
	# package-publication-admission 阶段校验**安装树属主 == 运行进程 uid**。
	# 树被 root 写过（root 跑过 npm install / 手工部署）后属主就是 root，
	# 自更新从此永远被拒 —— 真机实测从未成功过。oc_fix_perms 的 chown -R
	# 理论上会覆盖安装树，但它静默失败（2>/dev/null）且从不回头验证，
	# 所以需要这个"只读探测"给安装收尾、一键修复和 postinst 自愈共用。
	#
	# probe 对象按优先级：bin/openclaw（更新器 admission 实际校验的对象）
	# → lib/node_modules/openclaw（npm 包根）→ 目录本身（最小安装）。
	local ocdir probe
	ocdir="$(oc_oc_dir)"
	[ -d "$ocdir" ] || return 1
	for probe in "$ocdir/bin/openclaw" "$ocdir/lib/node_modules/openclaw" "$ocdir"; do
		[ -e "$probe" ] && break
	done
	[ -e "$probe" ] || return 1
	[ "$(stat -c %U "$probe" 2>/dev/null)" != "$OC_USER" ]
}

oc_resolve_dir() {
	# oc_resolve_dir <dir> -> 解析符号链接后的真实目录（stdout）。
	#
	# 为什么需要它：busybox `chown -R` 对**符号链接操作数**默认不递归——
	# 只 chown 链接本身，链接指向的树一个文件都不动（2026-11-07 真机教训：
	# `openclaw` 目录是指向另一棵 npm 树的符号链接时，`chown -R openclaw
	# openclaw/` 执行成功但 stat 探测依旧 root，表现为"修了还是坏"且无任何
	# 报错）。任何递归 chown 前，都必须先把操作数解析成真实路径。
	#
	# 解析链：readlink -f → `cd && pwd -P` 兜底 → 原样返回（交由调用方的
	# 安全校验继续把关）。
	local d="${1:-}" r=""
	[ -n "$d" ] || return 0
	if command -v readlink >/dev/null 2>&1; then
		r="$(readlink -f "$d" 2>/dev/null)"
	fi
	if [ -z "$r" ] || [ ! -d "$r" ]; then
		r="$(cd "$d" 2>/dev/null && pwd -P)"
	fi
	printf '%s' "${r:-$d}"
}

oc_fix_install_owner() {
	# 把安装树属主归还网关用户（幂等）。返回 0 = 树已归 $OC_USER 或无需处理。
	# 顺序不可颠倒：安全校验 → 服务用户存在性（fail-open）→ 探测 → chown → 复验。
	# chown 失败只告警不拦截调用方：安装本身可能已成功，属主错误只影响自更新
	# （2026-11-04 教训：功能路径上的检查必须 fail-open）。
	local ocdir real probe ptgt pdir crc
	ocdir="$(oc_oc_dir)"
	[ -d "$ocdir" ] || return 0
	if ! oc_oc_dir_safe; then
		oc_warn "跳过安装树属主修复：$ocdir 未通过安全校验"
		return 1
	fi
	if ! grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null; then
		# 没有服务用户（root 直跑等场景）：无事可做，也不算失败。
		return 0
	fi
	if oc_install_owner_bad; then
		# 必须解析符号链接后 chown：busybox `chown -R` 遇到符号链接操作数
		# 只改链接本身、不进树（2026-11-07 真机实测：执行"成功"但树纹丝不动）。
		# 解析出的真实路径还要再过一次形状校验——符号链接完全可能指到
		# 校验时看不见的地方（oc_oc_dir_safe 校验的是配置路径）。
		real="$(oc_resolve_dir "$ocdir")"
		if [ "$real" != "$ocdir" ] && ! oc_validate_base_dir "$real"; then
			oc_warn "安装树属主修复被拒绝：$ocdir 解析到 $real，后者未通过安全校验"
			return 1
		fi
		# 不要写成 `if ! chown ...; then ... $? ...`：`!` 取反后 $? 恒为 0，
		# 日志会变成「失败（退出码 0）」，把真实原因（如只读文件系统、
		# 不支持的属主位）彻底藏掉。用 || 直接接住原始退出码。
		crc=0
		chown -R "$OC_USER":"$OC_GROUP" "$real" 2>/dev/null || crc=$?
		if [ "$crc" -ne 0 ]; then
			chown -R "$OC_USER" "$real" 2>/dev/null \
				|| oc_warn "chown -R $OC_USER $real 失败（退出码 $crc）"
		fi
		# 操作数本身若是符号链接，也一并归位（admission 若按 lstat 看链接
		# 本身，链接属主同样不能是 root）。
		[ "$real" != "$ocdir" ] && chown -h "$OC_USER":"$OC_GROUP" "$ocdir" 2>/dev/null
		# 递归 chown 同样不跟随**树内**的符号链接：launcher（bin/openclaw）
		# 常是指向另一棵 npm 树（如 /SSD/OpenClaw/global）的符号链接，
		# stat 探测（跟链接）看的是树外目标的属主，admission 校验的也是它。
		# 必须对每个探测对象单独解析终点并归还属主。
		for probe in "$ocdir/bin/openclaw" "$ocdir/lib/node_modules/openclaw" "$ocdir"; do
			[ -L "$probe" ] || continue
			ptgt="$(readlink -f "$probe" 2>/dev/null)"
			[ -n "$ptgt" ] && [ "$ptgt" != "$probe" ] || continue
			pdir="$ptgt"
			[ -d "$ptgt" ] || pdir="$(dirname "$ptgt")"
			if ! oc_validate_base_dir "$pdir"; then
				oc_warn "跳过 $probe 的链接终点 $ptgt：未通过安全校验"
				continue
			fi
			if [ -d "$ptgt" ]; then
				chown -R "$OC_USER":"$OC_GROUP" "$ptgt" 2>/dev/null \
					|| chown -R "$OC_USER" "$ptgt" 2>/dev/null \
					|| oc_warn "chown -R $OC_USER $ptgt 失败"
			else
				chown "$OC_USER":"$OC_GROUP" "$ptgt" 2>/dev/null \
					|| chown "$OC_USER" "$ptgt" 2>/dev/null \
					|| oc_warn "chown $OC_USER $ptgt 失败"
			fi
			chown -h "$OC_USER":"$OC_GROUP" "$probe" 2>/dev/null
		done
	fi
	if oc_install_owner_bad; then
		# 复验仍失败：把 stat/ls 证据带出来，别再让失败无声无息。
		for probe in "$ocdir/bin/openclaw" "$ocdir/lib/node_modules/openclaw" "$ocdir"; do
			[ -e "$probe" ] && break
		done
		oc_warn "安装树属主仍不是 $OC_USER（$(ls -ld "$probe" 2>/dev/null || stat -c '%n %U:%G' "$probe" 2>/dev/null || echo "$probe 不可 stat")；解析路径 $(oc_resolve_dir "$ocdir")）：OpenClaw 自更新（openclaw update）会被拒绝。可执行 /usr/libexec/openclaw/repair.sh owner-fix 修复"
		return 1
	fi
	return 0
}

# ---------------------------------------------------------------- safety
# The rules below exist to keep a bad install from bricking the router:
#   * refuse to operate on system / dot-path base directories
#   * a real lock so two LuCI clicks cannot run two installs at once
#   * refuse privileged ports
#   * download with progress + stall detection instead of a silent curl
#   * space check before downloading

oc_canonical_dir() {
	# oc_canonical_dir <abs path> -> physically resolved equivalent (prints),
	# rc 1 when it cannot be resolved. busybox ash has no builtin realpath
	# (and busybox `realpath` may be disabled), so we walk the path with
	# `cd -P` which resolves every symlink component itself.
	local p="$1"
	[ -n "$p" ] || return 1
	case "$p" in /*) ;; *) return 1 ;; esac
	( cd -P "$p" 2>/dev/null && pwd -P ) 2>/dev/null
}

oc_validate_existing_path() {
	# Reject symlinks in every existing component, while allowing a new leaf.
	local path="$1" rest component prefix="/"
	rest="${path#/}"
	while [ -n "$rest" ]; do
		case "$rest" in
			*/*) component="${rest%%/*}"; rest="${rest#*/}" ;;
			*) component="$rest"; rest="" ;;
		esac
		[ -n "$component" ] || continue
		prefix="${prefix%/}/$component"
		if [ -L "$prefix" ]; then
			return 1
		fi
	done
	return 0
}

oc_validate_base_dir() {
	# oc_validate_base_dir <dir> -> 0 safe / 1 unsafe
	#
	# Three layers:
	#   1. shape filter - absolute path, no "." / ".." segments, and never on
	#      a system prefix (see oc_validate_base_dir_shape)
	#   2. physical resolution - `/mnt/data/OpenClaw -> /etc` must not slip
	#      past a pure string filter, because oc_fix_perms later runs
	#      `chown -R` and `chmod -R` on the base dir
	#   3. the final component must not itself be a symlink - `chown -R link`
	#      dereferences its argument, so that would hit the target tree
	#
	# A base dir that does not exist yet (fresh install) is still accepted:
	# only the part that physically exists can hide anything, so we never
	# require the full path to resolve.
	local dir="$1" phys
	dir="$(printf '%s' "${dir:-}" | sed 's/[[:space:]]*$//')"
	dir="${dir%/}"
	oc_validate_base_dir_shape "$dir" || return 1
	oc_validate_existing_path "$dir" || return 1

	if [ -L "$dir" ]; then
		return 1
	fi
	if [ -e "$dir" ]; then
		phys="$(readlink -f "$dir" 2>/dev/null)" || phys=""
		[ -n "$phys" ] || phys="$(oc_canonical_dir "$dir" 2>/dev/null)" || phys=""
		# the path exists but cannot be resolved: refuse rather than trust
		[ -n "$phys" ] || return 1
		oc_validate_base_dir_shape "$phys" || return 1
	fi
	return 0
}

oc_validate_base_dir_shape() {
	# pure string checks used by oc_validate_base_dir (and safe to call on
	# an already-resolved path)
	local dir="$1"
	[ -n "$dir" ] || return 1
	case "$dir" in
		/*) ;;
		*) return 1 ;;
	esac
	[ "$dir" != "/" ] || return 1
	case "$dir" in
		/root|/root/*) return 1 ;;
	esac
	case "$dir" in
		*"/../"*|*"/.."|*"/./"*|*"/.") return 1 ;;
	esac
	case "$dir" in
		/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/usr|/usr/*|/etc|/etc/*) return 1 ;;
		/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*) return 1 ;;
		/tmp|/tmp/*|/var|/var/*|/overlay|/overlay/*|/rom|/rom/*) return 1 ;;
		/boot|/boot/*|/efi|/efi/*) return 1 ;;
	esac
	return 0
}

oc_require_dir() {
	# oc_require_dir <dir> - exits 2 unless <dir> is a safe install target
	local d="${1:-}"
	if [ -z "$d" ]; then
		oc_err "未配置安装目录，请先在 LuCI 选择数据目录并保存"
		exit 2
	fi
	if ! oc_validate_base_dir "$d"; then
		oc_err "拒绝在不安全的安装目录上操作：$d"
		oc_err "请改用专用目录，例如 /mnt/sda1/OpenClaw 或 /mnt/data/OpenClaw"
		exit 2
	fi
	return 0
}

oc_require_base_dir() {
	# exits 2 with a clear message when the configured base dir is unusable
	oc_require_dir "$(oc_base_dir)"
}

oc_safe_port() {
	# oc_safe_port <port> -> 0 ok (>1024, numeric)
	local p="${1:-}"
	case "$p" in
		''|*[!0-9]*) return 1 ;;
	esac
	# busybox `test` overflows on very large integers: "99999999999999999999"
	# would silently pass both bounds. Cap the length first so the numeric
	# comparisons below always see a value they can represent.
	[ ${#p} -le 5 ] || return 1
	[ "$p" -gt 1024 ] 2>/dev/null || return 1
	[ "$p" -le 65535 ] 2>/dev/null || return 1
	return 0
}

# ---------------------------------------------------------------- locking
[ -n "$OC_LOCK_DIR" ] || OC_LOCK_DIR="$OC_RUNDIR/lock"

oc_ppid() {
	[ -r "/proc/$1/stat" ] || return 1
	awk '{print $4}' "/proc/$1/stat" 2>/dev/null
}

# Set by oc_pid_alive() on failure: exited | zombie | reused | no-pid.
# Kept as a global (no `local -n` in ash) so callers can explain *why* a lock
# was treated as stale.
OC_PID_REASON=""

oc_pid_alive() {
	# oc_pid_alive <pid> -> 0 only when <pid> is a live process of this plugin.
	#
	# `kill -0` alone is not good enough to decide whether a lock holder still
	# runs:
	#   * a zombie (dead, not yet reaped) still accepts signal 0;
	#   * after the holder exits its pid can be recycled by an unrelated
	#     process, which also accepts signal 0.
	# Either case left the lock unbreakable ("另一个操作正在运行", forever).
	# So require all three: /proc entry, non-zombie state, and an argv that
	# still names one of our scripts.
	local pid="${1:-}" statline state cmd
	OC_PID_REASON=""
	case "$pid" in ''|*[!0-9]*) OC_PID_REASON="no-pid"; return 1 ;; esac
	[ -d "/proc/$pid" ] || { OC_PID_REASON="exited"; return 1; }

	statline="$(cat "/proc/$pid/stat" 2>/dev/null)"
	[ -n "$statline" ] || { OC_PID_REASON="exited"; return 1; }
	# Field 2 (comm) is wrapped in parens and may itself contain spaces and
	# parens ("(node) worker"). Strip through the *last* ") " and take the
	# first remaining field - awk '{print $3}' would read the wrong token.
	state="${statline##*) }"
	state="${state%% *}"
	[ "$state" = "Z" ] && { OC_PID_REASON="zombie"; return 1; }

	cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)"
	# kernel threads have an empty cmdline; either way it is not ours
	[ -n "$cmd" ] || { OC_PID_REASON="reused"; return 1; }
	case "$cmd" in
		*openclaw/cli.sh*|*openclaw/install.sh*|*openclaw/backup.sh*|\
		*openclaw/cloud.sh*|*openclaw/models.sh*|*openclaw/channels.sh*|\
		*openclaw/versions.sh*|*openclaw/github-update.sh*)
			return 0 ;;
	esac
	OC_PID_REASON="reused"
	return 1
}

oc_pid_reason_text() {
	# oc_pid_reason_text <reason> -> human readable (for logs only)
	case "${1:-}" in
		zombie) printf '持锁进程已成为僵尸进程' ;;
		reused) printf 'pid 已被其它进程复用' ;;
		no-pid) printf '锁内没有有效的 pid 记录' ;;
		*)      printf '持锁进程已退出' ;;
	esac
}

oc_pid_in_ancestry() {
	# true when <pid> is one of our own parents (stale-lock self recovery)
	local target="$1" cur depth
	case "${target:-}" in ''|*[!0-9]*) return 1 ;; esac
	cur="$$"; depth=0
	while [ -n "$cur" ] && [ "$cur" -gt 1 ] 2>/dev/null && [ "$depth" -lt 64 ]; do
		[ "$cur" = "$target" ] && return 0
		cur="$(oc_ppid "$cur" 2>/dev/null || true)"
		depth=$((depth + 1))
	done
	return 1
}

# 锁的持有者关系有四种：
#   OWN    自己创建的 → 退出时删除
#   ADOPT  祖先进程创建的（install.sh 调 cli.sh）→ **绝不删除**，只静默放行
#   none   没有锁 → 创建后成为 OWN
#   other  别的进程正在用 → 拒绝
OC_LOCK_STATE=""

_oc_lock_mark_own() {
	OC_LOCK_STATE="own"
	echo "$$" >"$OC_LOCK_DIR/pid" 2>/dev/null || true
	# 只删自己建的锁。用 OC_LOCK_STATE 判断，而不是"trap 里无条件 rm -rf" ——
	# 后者在 ADOPT 情形下会删掉父进程还在用的锁。
	trap '[ "$OC_LOCK_STATE" = "own" ] && oc_rmtree "$OC_LOCK_DIR"' EXIT
	trap '[ "$OC_LOCK_STATE" = "own" ] && oc_rmtree "$OC_LOCK_DIR"; exit 1' INT TERM HUP
}

oc_lock_acquire() {
	# returns 0 on success, 2 when another operation holds the lock
	if mkdir "$OC_LOCK_DIR" 2>/dev/null; then
		_oc_lock_mark_own
		return 0
	fi

	local pid reason steal
	pid="$(cat "$OC_LOCK_DIR/pid" 2>/dev/null || true)"

	# 祖先进程持锁：install.sh 起 cli.sh 时就是这样。这里**不能**清理再重建 ——
	# 清理会删掉父进程仍在使用的锁，而父进程的 EXIT trap 反过来又会删掉我们的，
	# 结果两个进程都以为自己独占，锁等于不存在。正确做法是继承：放行，但不拥有。
	if [ -n "$pid" ] && oc_pid_in_ancestry "$pid"; then
		OC_LOCK_STATE="adopt"
		trap - EXIT INT TERM HUP 2>/dev/null
		return 0
	fi

	if [ -n "$pid" ] && oc_pid_alive "$pid"; then
		oc_err "另一个操作正在运行（锁 $OC_LOCK_DIR，pid $pid）"
		return 2
	fi

	# 区分三种“死锁”原因，排查时能直接看出是退出、僵尸还是 pid 复用
	if [ -z "$pid" ]; then
		reason="no-pid"
	else
		reason="$OC_PID_REASON"
	fi
	oc_warn "检测到陈旧锁（pid ${pid:-未知}，$(oc_pid_reason_text "$reason")），自动接管：$OC_LOCK_DIR"

	# 抢占必须原子。原来是 `rm -rf` 再 `mkdir`：A 删锁的瞬间 B 恰好 mkdir
	# 成功，接着 A 的 rm 把 B 的**活锁**删掉，然后 A 也 mkdir 成功 —— 两个
	# 进程同时持锁。rename 是原子的：mv 只有一个赢家，输家的 mv 失败。
	steal="$OC_LOCK_DIR.stale.$$"
	oc_rmtree "$steal"
	if ! mv "$OC_LOCK_DIR" "$steal" 2>/dev/null; then
		# 没抢到：要么别人先接管了，要么原来那个锁自己消失了。
		# 两种情况都回到起点重试一次，成功就说明确实空出来了。
		if mkdir "$OC_LOCK_DIR" 2>/dev/null; then
			_oc_lock_mark_own
			return 0
		fi
		oc_err "无法获取操作锁（接管失败）：$OC_LOCK_DIR"
		return 2
	fi
	oc_rmtree "$steal"

	if mkdir "$OC_LOCK_DIR" 2>/dev/null; then
		_oc_lock_mark_own
		return 0
	fi
	oc_err "无法获取操作锁：$OC_LOCK_DIR"
	return 2
}

oc_lock_release() {
	# 只删自己建的锁；ADOPT 状态说明锁属于父进程，放手走人。
	[ "$OC_LOCK_STATE" = "own" ] && oc_rmtree "$OC_LOCK_DIR"
	OC_LOCK_STATE=""
	trap - EXIT INT TERM HUP 2>/dev/null || true
}

oc_locked() { [ -d "$OC_LOCK_DIR" ]; }

oc_lock_busy() {
	# 锁是否被**活着的**进程持有。0 = 忙，1 = 空闲或只有陈旧残留。
	#
	# 与 oc_locked 的区别很重要：oc_locked 只看目录在不在，于是任何一次
	# 被 SIGKILL / OOM / 断电打断的操作都会留下目录，之后所有升级都被
	# "另一个操作正在运行"永久拒绝 —— 除非用户知道要手工 unlock。
	# 升级入口必须问这个函数，而不是 oc_locked。
	local pid
	[ -d "$OC_LOCK_DIR" ] || return 1
	pid="$(cat "$OC_LOCK_DIR/pid" 2>/dev/null || true)"
	case "${pid:-}" in ''|*[!0-9]*) return 1 ;; esac
	oc_pid_alive "$pid" || return 1
	# 祖先进程持锁时对我们而言是"可用"的（会以 ADOPT 方式继承）
	oc_pid_in_ancestry "$pid" && return 1
	return 0
}

# ---------------------------------------------------------------- download
oc_fmt_elapsed() {
	local total="${1:-0}" h m s
	case "$total" in ''|*[!0-9]*) total=0 ;; esac
	h=$((total / 3600)); m=$(((total % 3600) / 60)); s=$((total % 60))
	# zero padded so the progress line keeps a stable width while polling
	if [ "$h" -gt 0 ]; then printf '%dh%02dm%02ds' "$h" "$m" "$s"
	elif [ "$m" -gt 0 ]; then printf '%dm%02ds' "$m" "$s"
	else printf '%ds' "$s"; fi
}

oc_download() {
	# oc_download <url> <dest> [label] [max-time]
	# Downloads in the background and reports progress, so a stalled transfer
	# is visible in the log instead of looking like a hung installer.
	local url="$1" dest="$2" label="${3:-下载}" mt="${4:-600}"
	local err start_ts last_change last_size last_report cpid rc
	local now size quiet elapsed size_mb

	err="$OC_RUNDIR/curl.err"
	rm -f "$err" 2>/dev/null || true
	mkdir -p "$(dirname "$dest")" 2>/dev/null || true

	# same guard as oc_fetch: mirrors are user editable and we run as root
	oc_safe_url "$url" || { oc_err "拒绝下载非法 URL：$url"; return 126; }

	oc_info "$label: $url"

	if ! command -v curl >/dev/null 2>&1; then
		# no curl: fall back and keep it simple
		oc_fetch "$url" "$dest" "$mt" && return 0
		return $?
	fi

	local proxy
	proxy="$(uci_get main.http_proxy '')"
	if [ -n "$proxy" ] && ! oc_safe_url "$proxy"; then
		oc_err "拒绝使用非法代理地址：$proxy"
		return 126
	fi
	if [ -n "$proxy" ]; then
		curl -fSL --retry 2 --retry-delay 1 --connect-timeout 15 --max-time "$mt" \
			-x "$proxy" -o "$dest" "$url" 2>"$err" &
	else
		curl -fSL --retry 2 --retry-delay 1 --connect-timeout 15 --max-time "$mt" \
			-o "$dest" "$url" 2>"$err" &
	fi
	cpid="$!"

	start_ts="$(date +%s 2>/dev/null || echo 0)"
	last_change="$start_ts"; last_size=0; last_report="$start_ts"

	while kill -0 "$cpid" 2>/dev/null; do
		sleep 15
		kill -0 "$cpid" 2>/dev/null || break
		now="$(date +%s 2>/dev/null || echo 0)"
		size="$(wc -c <"$dest" 2>/dev/null || echo 0)"
		case "$size" in ''|*[!0-9]*) size=0 ;; esac
		[ "$size" -ne "$last_size" ] && { last_size="$size"; last_change="$now"; }
		if [ $((now - last_report)) -ge 60 ]; then
			last_report="$now"
			quiet=$((now - last_change)); elapsed="$((now - start_ts))"
			size_mb=$((size / 1048576))
			if [ "$size" -gt 0 ]; then
				if [ "$quiet" -ge 60 ]; then
					oc_warn "$label 进行中（已用 $(oc_fmt_elapsed "$elapsed")；${quiet}s 无新数据；已下载 ${size_mb}MB）"
				else
					oc_info "$label 进行中（已用 $(oc_fmt_elapsed "$elapsed")；已下载 ${size_mb}MB）"
				fi
			else
				oc_info "$label 进行中（已用 $(oc_fmt_elapsed "$elapsed")；暂无数据）"
			fi
		fi
	done

	wait "$cpid"; rc=$?
	if [ "$rc" -ne 0 ]; then
		oc_err "$label 失败 (rc=$rc): $url"
		tail -n 5 "$err" 2>/dev/null | while IFS= read -r ln; do oc_err "$ln"; done
		return "$rc"
	fi
	oc_info "$label 完成（$(( $(wc -c <"$dest" 2>/dev/null || echo 0) / 1024 ))KB）"
	return 0
}

oc_archive_ok() {
	# verify a cached .tar.xz before trusting it
	local a="$1"
	[ -s "$a" ] || return 1
	if command -v xz >/dev/null 2>&1; then
		xz -t "$a" >/dev/null 2>&1 && return 0
		return 1
	fi
	tar -tJf "$a" >/dev/null 2>&1
}

oc_need_space() {
	# oc_need_space <path> <mb>
	local p="$1" need="$2" avail
	avail="$(df -m "$p" 2>/dev/null | awk 'NR==2{print $4}')"
	case "${avail:-}" in ''|*[!0-9]*) return 0 ;; esac   # unknown -> do not block
	if [ "$avail" -lt "$need" ] 2>/dev/null; then
		oc_err "磁盘空间不足：$p 需要 ${need}MB，可用 ${avail}MB"
		return 1
	fi
	return 0
}

# ---------------------------------------------------------------- token
oc_token() {
	# 24 random bytes hex, with fallbacks
	local t
	t="$(dd if=/dev/urandom bs=24 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
	[ -n "$t" ] || t="$(openssl rand -hex 24 2>/dev/null)"
	[ -n "$t" ] || t="$(head -c 32 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | awk '{print $1}')"
	[ -n "$t" ] || t="$(awk 'BEGIN{srand();for(i=0;i<24;i++)printf "%02x", int(rand()*256)}')"
	printf '%s' "$t"
}

# ---------------------------------------------------------------- entry
oc_entry() {
	# locate the openclaw CLI entry inside the private npm prefix
	local g entries
	g="$(oc_oc_dir)/lib/node_modules/openclaw"
	entries="$g/openclaw.mjs $g/dist/cli.js $g/dist/index.js $g/openclaw.js"
	for e in $entries; do
		[ -f "$e" ] && { printf '%s' "$e"; return 0; }
	done
	[ -x "$(oc_oc_bin)" ] && { printf '%s' "$(oc_oc_bin)"; return 0; }
	return 1
}

oc_env_file() { printf '%s/.env' "$(oc_data_dir)"; }
