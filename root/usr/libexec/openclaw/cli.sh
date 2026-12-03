#!/bin/sh
# openclaw - OpenClaw 控制接口（LuCI 控制器的后端）
#
# Native (non-docker) deployment of the official OpenClaw package:
#   procd + private Node.js runtime + npm global install of "openclaw".
#
# 位置：/usr/libexec/openclaw/cli.sh
# 以前叫 /usr/libexec/istorec/openclaw.sh —— 那个目录名是 iStoreOS 的约定，
# 但本包并不依赖 iStoreOS，沿用它只会让人误以为必须装 iStore。
# 现在和其他 helper（lib.sh / install.sh / backup.sh …）放在同一个目录。
#
# 下面这组子命令原本是给 iStore 的 entry.sh 契约用的，保留是因为它们本身
# 就是合理的只读/控制入口（SSH 里也能用），不再依赖任何 iStore 机制：
#   cli.sh status   -> "" (not deployed) | "stopped" | "running"
#   cli.sh port     -> gateway port
#   cli.sh token    -> gateway auth token
#   cli.sh install|start|stop

OC_LIB="/usr/libexec/openclaw/lib.sh"
OC_VER="/usr/libexec/openclaw/versions.sh"
OC_INSTALL="/usr/libexec/openclaw/install.sh"
OC_MODELS="/usr/libexec/openclaw/models.sh"
OC_CHANNELS="/usr/libexec/openclaw/channels.sh"
OC_REPAIR="/usr/libexec/openclaw/repair.sh"
OC_BACKUP="/usr/libexec/openclaw/backup.sh"
OC_CLOUD="/usr/libexec/openclaw/cloud.sh"
. "$OC_LIB"

INITD="/etc/init.d/openclaw"
# inside the private 0700 rundir - see oc_rundir() in lib.sh
DIAG_PREFIX="${OC_RUNDIR:-/tmp/.openclaw}/diag"
OC_INST_RC="${OC_RUNDIR:-/tmp/.openclaw}/install.rc"
OC_INST_DONE="${OC_RUNDIR:-/tmp/.openclaw}/install.done"
# pid of the running install.sh (written by install-bg) and the time install-bg
# was launched. The latter only covers the fork -> exec window: for a few
# milliseconds the pid is alive but its cmdline does not mention install.sh yet,
# and without it a status poll right after install-bg would report "lost".
OC_INST_PID="${OC_RUNDIR:-/tmp/.openclaw}/install.pid"
# install.sh 写在这里的实际日志路径（它可能回退到 rundir）
OC_INST_LOGPATH="${OC_RUNDIR:-/tmp/.openclaw}/install.logpath"
OC_INST_START="${OC_RUNDIR:-/tmp/.openclaw}/install.start"
OC_INST_START_GRACE=15

installed() {
	[ -x "$(oc_oc_bin)" ] && [ -x "$(oc_node_bin)" ]
}

# ---------------------------------------------------------------- guards
# Modelled on iStoreOS's manager: never touch a system directory, never start on a
# privileged port, and never let two operations run at the same time.
require_safe() {
	oc_require_base_dir
	local p
	p="$(get_port)"
	if ! oc_safe_port "$p"; then
		oc_err "端口 $p 不安全（必须是 1025-65535 之间的数字），已拒绝操作"
		exit 2
	fi
}

need_lock() {
	# mutating commands only
	oc_lock_acquire || exit 2
}

json_escape() {
	# stdin -> body of a JSON string literal (surrounding quotes not included)
	#
	# doctor / repair print progress lines with CR and ANSI escapes. Raw control
	# characters are invalid inside a JSON string and made the LuCI page throw
	# on JSON.parse, so they are stripped here before the awk pass.
	if command -v tr >/dev/null 2>&1; then
		tr -d '\000-\010\013\014\016-\037\177' 2>/dev/null | _json_escape_awk
	else
		_json_escape_awk
	fi
}

_json_escape_awk() {
	awk '{ gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); printf "%s\\n", $0 }'
}

# ---------------------------------------------------------------- async diag
# doctor / repair can take minutes; running them inline makes the LuCI request
# time out and leaves the user with a spinning button. Run detached and poll.
DIAG_TIMEOUT=900   # a diag that runs longer than this is considered lost

diag_paths() {
	DIAG_LOG="${DIAG_PREFIX}-${1}.log"
	DIAG_PID="${DIAG_PREFIX}-${1}.pid"
	DIAG_EXIT="${DIAG_PREFIX}-${1}.exit"
	DIAG_LOCK="${DIAG_PREFIX}-${1}.lock"
	DIAG_TS="${DIAG_PREFIX}-${1}.ts"
}

# returns 0 when a previous run is provably gone (dead pid / over the timeout),
# so its lock can be reclaimed instead of the button spinning forever
diag_stale() {
	[ -d "$DIAG_LOCK" ] || return 1
	local pid ts now
	pid="$(cat "$DIAG_PID" 2>/dev/null || true)"
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		# alive - only give up on it once it blows the hard timeout
		ts="$(cat "$DIAG_TS" 2>/dev/null || true)"
		now="$(date +%s)"
		case "${ts:-}" in ''|*[!0-9]*) return 1 ;; esac
		[ $((now - ts)) -gt "$DIAG_TIMEOUT" ] || return 1
		oc_warn "诊断 ${1:-} 已运行超过 ${DIAG_TIMEOUT}s，判定为丢失并回收"
		return 0
	fi
	oc_warn "诊断 ${1:-} 的进程已退出，回收残留锁：$DIAG_LOCK"
	return 0
}

diag_body() {
	# runs in the background subshell
	set +e
	case "$1" in
		doctor)
			oc_env_doctor ;;
		doctor-fix)
			printf '===== openclaw doctor =====\n'
			oc_env_doctor
			printf '\n===== openclaw doctor --fix =====\n'
			if installed; then
				# 必须以网关用户执行：root 身份会用到 <cache>/openclaw-0，
				# 被 chown -R 翻属主后会被 OpenClaw 以「临时目录不安全」拒绝，
				# 一键诊断就只剩一句 "shared state database is unreadable"。
				oc_as_user_timeout 300 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
					PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
					"$(oc_oc_bin)" doctor --fix 2>&1 | tail -n 60
			fi
			printf '\n===== 一键修复 =====\n'
			sh "$OC_REPAIR" ;;
		repair)
			sh "$OC_REPAIR" ;;
	esac
}

cmd_diag_run() {
	local name="${2:-}"
	case "$name" in
		doctor|doctor-fix|repair) ;;
		*) printf '{"ok":false,"error":"unknown diag: %s"}\n' "$name"; return 1 ;;
	esac
	diag_paths "$name"
	if ! mkdir "$DIAG_LOCK" 2>/dev/null; then
		if ! diag_stale "$name"; then
			printf '{"busy":true,"name":"%s"}\n' "$name"
			return 0
		fi
		rm -rf "$DIAG_LOCK" 2>/dev/null || true
		mkdir "$DIAG_LOCK" 2>/dev/null || {
			printf '{"ok":false,"error":"无法启动诊断"}\n'
			return 1
		}
	fi
	rm -f "$DIAG_EXIT" 2>/dev/null || true
	: >"$DIAG_LOG"
	date +%s >"$DIAG_TS"
	# 子 shell 自己也要接 /dev/null：它继承了 LuCI 请求的 stdout 管道，而
	# popen 的 close 会等到**所有**写端关闭才返回。doctor 跑几分钟，请求就会
	# 一直挂着直到浏览器超时（前端只会报「服务无响应」）。内层 diag_body 的
	# 输出仍然写 $DIAG_LOG，不受影响。
	(
		diag_body "$name" >"$DIAG_LOG" 2>&1
		echo "$?" >"$DIAG_EXIT"
		rm -rf "$DIAG_LOCK" 2>/dev/null || true
	) </dev/null >/dev/null 2>&1 &
	# $$ is still the parent's pid inside a subshell, so record the real
	# worker pid from $! - otherwise liveness checks look at the wrong process
	echo "$!" >"$DIAG_PID"
	printf '{"started":true,"name":"%s"}\n' "$name"
}

cmd_diag_poll() {
	local name="${2:-}" out rc
	case "$name" in
		doctor|doctor-fix|repair) ;;
		*) printf '{"ok":false,"error":"unknown diag: %s"}\n' "$name"; return 1 ;;
	esac
	diag_paths "$name"
	[ -f "$DIAG_LOG" ] || { printf '{"done":true,"rc":"0","output":""}\n'; return 0; }
	out="$(tail -n 400 "$DIAG_LOG" | json_escape)"
	if [ -f "$DIAG_EXIT" ]; then
		rc="$(cat "$DIAG_EXIT" 2>/dev/null)"
		printf '{"done":true,"rc":"%s","output":"%s"}\n' "${rc:-0}" "$out"
		return 0
	fi
	# no exit code yet - if the worker is gone the run was killed; report it
	# instead of leaving the UI in "running" forever
	if diag_stale "$name"; then
		rm -rf "$DIAG_LOCK" 2>/dev/null || true
		rc=124
		out="${out}\\n-----\\n诊断进程已中断（被终止或超时 ${DIAG_TIMEOUT}s），以上为已产生的输出。"
		printf '{"done":true,"rc":"%s","output":"%s"}\n' "$rc" "$out"
		return 0
	fi
	printf '{"done":false,"output":"%s"}\n' "$out"
}

running() {
	# 「网关在跑」必须由 argv 判定，不能用 `pgrep -f 'openclaw.*(gateway|run)'`。
	# 那个模式（本项目安全基线明令禁止）实测会把下面这些**不是网关**的进程
	# 判成运行中：
	#   /bin/sh /usr/libexec/openclaw/cli.sh run date    ← 终端页执行命令
	#   /usr/bin/tail -f /var/log/openclaw.log gateway   ← 用户的 tail
	# 后果不只是显示错误：状态页会认为服务正常，而实际操作全在对着不存在的
	# 网关。
#
# 注意：`--force`（install.sh 的）**只控制"同版本 Node 是否重新下载"**，
# 它不会清理占用端口的进程 —— 全仓没有这样的实现，别照这句去改。
	# oc_gateway_pids() 只接受 argv[0] 恰为私有 node 二进制、且含 gateway
	# 子命令的进程，与 uninstall 的强杀用的是同一套判据。
	[ -n "$(oc_gateway_pids 2>/dev/null)" ] && return 0
	# pid 文件这条分支保留：procd 之外的启动方式（手工 nohup）可能没有
	# 可识别的 argv。但文件目前只有 init.d 的 stop 会删、没有任何地方写，
	# 所以它在标准路径上恒不成立，只作为兜底。
	[ -f /var/run/openclaw.pid ] && \
		kill -0 "$(cat /var/run/openclaw.pid 2>/dev/null)" 2>/dev/null && return 0
	return 1
}

get_port() {
	local p
	p="$(uci_get main.port '')"
	[ -n "$p" ] || p="18789"
	printf '%s' "$p"
}

get_token() {
	local conf t _saved
	conf="$(oc_conf)"
	[ -f "$conf" ] || return 0
	t="$(oc_json_get "$conf" '$.gateway.auth.token')"
	[ -n "$t" ] || t="$(sed -n 's/.*"token"[^"]*"\([^"]*\)".*/\1/p' "$conf" | head -n1)"
	# token 可能是 SecretRef（形如 {"source":"store","provider":...,"id":...}）。
	# 那是**引用**而不是明文，密钥库又只写不可读，取不出真值。
	# 原样返回的后果：面板把这段 JSON 拼进 #token= URL，用户登录必然失败，
	# 而且它会留在浏览器历史里。这里如实返回空，由前端提示「由密钥库托管」。
	case "$t" in
		'{'*'}')
			# SecretRef：那是**引用**而不是明文，密钥库里 secret 类型的值只写不读
			# （见 lib.sh oc_gwtoken_remember 的说明），原样返回只会被前端拼进
			# #token= 地址、留在浏览器历史里。能用的是插件自己留存的那一份。
			_saved="$(oc_gwtoken_saved 2>/dev/null)"
			[ -n "$_saved" ] && printf '%s' "$_saved"
			return 0 ;;
	esac
	# 配置里是明文：趁现在还知道，给插件留一份 root 专属副本。OpenClaw 之后把它
	# 迁进密钥库时，这份副本就是「打开控制台」还能自动登录的唯一依靠。
	# 失败不影响本次返回（本次本来就拿到了明文）。
	if [ -z "$(oc_gwtoken_saved 2>/dev/null)" ]; then
		command -v oc_gwtoken_remember >/dev/null 2>&1 && \
			oc_gwtoken_remember "$t" 2>/dev/null || true
	fi
	printf '%s' "$t"
}

cmd_status() {
	if ! installed; then
		printf ''
		return 1
	fi
	if running; then printf 'running\n'; else printf 'stopped\n'; fi
}

cmd_start() {
	installed || { oc_err "OpenClaw 未安装"; return 1; }
	require_safe
	need_lock
	"$INITD" start
}

cmd_stop() {
	"$INITD" stop
}

cmd_restart() {
	installed || { oc_err "OpenClaw 未安装"; return 1; }
	require_safe
	need_lock
	"$INITD" restart
}

cmd_install() {
	shift
	require_safe
	need_lock
	sh "$OC_INSTALL" "$@"
}

# 写一行到安装日志（供 install-bg 的拒绝路径使用）。
# 与 install.sh 的 ilog() 同一份文件，面板通过 api_ilog 读它。
_inst_log_note() {
	local f="${OC_INSTALLLOG:-${OC_RUNDIR:-/tmp/.openclaw}/install.log}"
	local dir
	dir="$(dirname "$f")"
	[ -d "$dir" ] && [ -w "$dir" ] || { f="${OC_RUNDIR:-/tmp/.openclaw}/install.log"; }
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$f" 2>/dev/null || true
}

cmd_install_bg() {
	# non blocking install for LuCI; progress in $OC_INSTALLLOG
	# NOTE: do not hold the lock here - this process exits immediately, which
	# would release it. install.sh acquires (and holds) the lock itself.
	shift

	# 拒绝也要留痕。原来三条拒绝路径直接 exit 2，**不创建也不写日志文件**
	# （只有 install.sh 才写），于是面板打开"升级日志"只能显示"暂无安装日志"，
	# 用户完全不知道被拒的原因。拒绝也是"发生过的事"。
	_reject() {
		_inst_log_note "[拒绝] $1"
		oc_err "$1"
		exit 2
	}

	require_safe
	# 用 oc_lock_busy（问"有没有**活着的**进程持锁"），不是裸 oc_locked
	# （只问"目录在不在"）。用后者的话，任何一次被 SIGKILL / OOM / 断电
	# 打断的操作都会把锁目录留在那里，之后**每次升级都被拒绝**，用户只能
	# 摸到 SSH 里手工 unlock —— 这正是"无法升级"的成因。
	# 陈旧锁交给 install.sh 里的 oc_lock_acquire 原子接管。
	if oc_lock_busy; then
		_reject "另一个操作正在运行，请稍后再试（操作锁被占用；可能是「一键修复」「备份还原」或云备份在进行）"
	fi
	# install.sh takes the lock only after it has been forked, so oc_locked
	# alone leaves a window where two clicks both get through. The pid-based
	# check closes it (and also covers a foreground `install`).
	if oc_inst_alive; then
		_reject "已有安装进程在运行，请稍后再试（可在弹窗里查看它的实时日志）"
	fi
	# ---- 自动清理上一次的残留（借鉴 iStore 的升级策略）----------------
	# 升级入口不能假设"上一次是干净结束的"。断电、OOM、用户关页面、上一次
	# 装到一半卡住 —— 这些都会留下痕迹，而每一样都可能让这次升级失败：
	#   * 陈旧锁目录        → 已由上面的 oc_lock_busy 放行，install.sh 会原子接管
	#   * 残留的完成标记    → 会让状态轮询以为"已经有结果了"，看到旧结论
	#   * 上一次的半截日志  → 与本次日志混在一起，看不出哪句是这次的
	#   * 残留的 install.sh → 若还在跑，下面 oc_inst_alive 会拒绝（正确的）
	# 这里把前三类清掉；第四类交给上面的检查（跑着就不能动）。
	local _stale
	if [ -d "$OC_LOCK_DIR" ]; then
		_stale="$(cat "$OC_LOCK_DIR/pid" 2>/dev/null || true)"
		oc_warn "发现残留的操作锁（pid ${_stale:-未知}），已判定为陈旧并清理"
		_inst_log_note "[清理] 移除上一次留下的陈旧锁（pid ${_stale:-未知}）"
		oc_rmtree "$OC_LOCK_DIR"
	fi
	for _f in "$OC_INST_DONE" "$OC_INST_RC" "$OC_INST_PID" "$OC_INST_START" "$OC_INST_LOGPATH"; do
		[ -e "$_f" ] && rm -f "$_f" 2>/dev/null
	done
	# 上一次的日志移到 .1：不删（它是失败的唯一现场），但也别混进本次日志。
	if [ -s "$OC_INSTALLLOG" ]; then
		mv -f "$OC_INSTALLLOG" "$OC_INSTALLLOG.1" 2>/dev/null || rm -f "$OC_INSTALLLOG" 2>/dev/null
	fi
	rm -f "$OC_INSTALLLOG" 2>/dev/null || true
	mkdir -p "$OC_LOGDIR" "$(dirname "$OC_INST_RC")" 2>/dev/null || true
	date +%s >"$OC_INST_START" 2>/dev/null || true
	# 子 shell 的 stdio 必须离开 LuCI 请求的管道（同 diag）：内层已经
	# 自己 & 了，所以现在能返回只是巧合 —— 一旦内层改成前台（为了 wait 拿 rc，
	# 现在正是 & + wait），请求就会挂到安装结束。这里显式关掉，不依赖内层形状。
	(
		# Record install.sh's own pid, not the subshell's: a forked shell keeps
		# the parent's cmdline (openclaw.sh install-bg ...), which does not
		# contain install.sh, so the liveness check would never match it.
		#
		# 用 >> 而不是 >：install.sh 自己也往这个文件追加（ilog），而 `>` 打开的
		# 描述符有独立的文件偏移，两边会互相覆盖 —— 日志里出现重复行和半截行。
		# O_APPEND 让所有写者都落在文件末尾。日志在启动前已被 rm -f，
		# install.sh 开头还会再截断一次，所以不需要这里的 `>` 来清空。
		sh "$OC_INSTALL" "$@" >>"$OC_INSTALLLOG" 2>&1 &
		inst_pid=$!
		printf '%s' "$inst_pid" >"$OC_INST_PID" 2>/dev/null || true
		wait "$inst_pid"
		inst_rc=$?
		printf '%s' "$inst_rc" >"$OC_INST_RC"
		touch "$OC_INST_DONE"
	) </dev/null >/dev/null 2>&1 &
	# OC_INSTALLLOG may contain quotes after the user picked a custom path
	printf '{"started":true,"log":"%s"}\n' "$(oc_json_str "$OC_INSTALLLOG")"
}

# ---------------------------------------------------------------- install status
# Liveness is decided from /proc/<pid>/cmdline (argv, NUL separated) only -
# never `pgrep -f install.sh`, which also matches an editor, a `tail -f` or a
# grep and cannot tell a recycled pid from the real install. Same convention
# as oc_gateway_pids() in lib.sh.
oc_inst_cmdline_ok() {
	# True when <pid> is alive AND its argv is `<shell> <install.sh> ...`.
	# Both halves matter:
	#   * the pid alone is not enough - pids get recycled, and the next process
	#     to inherit the number would look like a running install forever;
	#   * a plain substring match on the whole cmdline would also hit an editor
	#     (`vi install.sh`), a grep, or a `sh -c '... install.sh ...'` wrapper.
	# So one argv token must equal $OC_INSTALL exactly, and argv[0] must be a
	# shell. Newlines cannot occur in either (fixed path, shell name).
	local p="$1"
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	[ -d "/proc/$p" ] || return 1
	tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null | awk -v want="$OC_INSTALL" '
		NR == 1 { a0 = $0; sub(/.*\//, "", a0) }
		$0 == want { hit = 1 }
		END { exit (hit && a0 ~ /^(sh|ash|bash|dash|busybox)$/) ? 0 : 1 }
	'
}

oc_inst_pid_alive() {
	local pid
	pid="$(cat "$OC_INST_PID" 2>/dev/null)"
	oc_inst_cmdline_ok "$pid"
}

oc_inst_scan_pid() {
	# Fallback for pid files left by an older version (or lost on reboot):
	# find the install.sh process by argv instead of trusting a pid.
	local d pid
	for d in /proc/[0-9]*; do
		[ -d "$d" ] || continue
		pid="${d#/proc/}"
		if oc_inst_cmdline_ok "$pid"; then
			printf '%s' "$pid"
			return 0
		fi
	done
	return 1
}

oc_inst_alive() {
	oc_inst_pid_alive && return 0
	oc_inst_scan_pid >/dev/null 2>&1
}

oc_inst_starting() {
	# install-bg forks first and install.sh gets its own cmdline a moment
	# later; treat the first OC_INST_START_GRACE seconds as "starting" so a
	# poll in that window is not reported as lost.
	local ts now
	[ -f "$OC_INST_START" ] || return 1
	ts="$(cat "$OC_INST_START" 2>/dev/null)"
	case "$ts" in ''|*[!0-9]*) return 1 ;; esac
	now="$(date +%s)"
	[ $((now - ts)) -le "$OC_INST_START_GRACE" ]
}

cmd_install_status() {
	local rc state msg done_at
	if [ -f "$OC_INST_DONE" ]; then
		rc="$(cat "$OC_INST_RC" 2>/dev/null)"
		case "$rc" in ''|*[!0-9]*) rc="" ;; esac
		[ "$rc" = "0" ] && state=done || state=failed
		# mtime of the marker, for the UI; an old marker does NOT change the
		# state (a 24h+ result is still a result).
		done_at="$(stat -c %Y "$OC_INST_DONE" 2>/dev/null)"
		case "$done_at" in
			''|*[!0-9]*) done_at="$(date -r "$OC_INST_DONE" +%s 2>/dev/null)" ;;
		esac
		case "$done_at" in ''|*[!0-9]*) done_at="" ;; esac
	else
		rc=""
		if oc_inst_alive || oc_inst_starting; then
			state=running
		elif [ -f "$OC_INST_START" ] || [ -f "$OC_INST_PID" ]; then
			# install-bg writes these markers, so their presence means an install
			# was started during this boot but its process has exited.
			state=lost
			msg="后台安装进程已退出，但没有留下完成标记，可能被系统杀死或磁盘写满；请重试安装。"
		else
			# Markers in /tmp disappear after reboot; no markers means no install
			# was started during this boot, not that an install was interrupted.
			state=idle
		fi
	fi
	# 报告 install.sh **实际在用**的日志路径。它会因 /var/log 不可写而回退到
	# rundir，而那是另一个进程内的变量 —— 不读标记文件的话，这里报的路径
	# 可能与真正在写的文件不是同一个，面板就会一直显示空日志。
	local logp
	logp=""
	if [ -r "$OC_INST_LOGPATH" ]; then
		logp="$(cat "$OC_INST_LOGPATH" 2>/dev/null)"
	fi
	case "$logp" in
		/*) ;;
		*) logp="$OC_INSTALLLOG" ;;
	esac
	printf '{"state":"%s","rc":"%s","log":"%s","msg":"%s","done_at":"%s"}\n' \
		"$state" "${rc:-}" "$(oc_json_str "$logp")" "$(oc_json_str "$msg")" "$done_at"
}

cmd_update() {
	# update openclaw (and node if required)
	shift
	require_safe
	need_lock
	sh "$OC_INSTALL" --force "$@"
}

cmd_uninstall() {
	require_safe
	need_lock
	local base ocdir
	base="$(oc_base_dir)"
	ocdir="$(oc_oc_dir)"

	# 程序目录是用户可配置的，删之前必须单独确认：
	#   * 形状不安全（/etc、含 ..、符号链接）→ 直接拒绝
	#   * 等于安装目录、或是安装目录的上级 → 会把 home 数据一起删掉，也拒绝
	if ! oc_oc_dir_safe; then
		oc_err "拒绝卸载：配置的 OpenClaw 程序目录不安全（$ocdir）"
		exit 2
	fi
	if [ "$ocdir" = "$base" ]; then
		oc_err "拒绝卸载：程序目录与安装目录相同（$ocdir），会连带删除数据"
		exit 2
	fi
	case "$base" in
		"$ocdir"/*)
			oc_err "拒绝卸载：程序目录是安装目录的上级（$ocdir 包含 $base），会连带删除数据"
			exit 2 ;;
	esac

	"$INITD" stop >/dev/null 2>&1
	"$INITD" disable >/dev/null 2>&1
	# oc_kill_tree 现在先 TERM 再 KILL，并返回"进程是否真的没了"。
	# 没清干净就 rm -rf 程序目录，会删掉一个仍在运行的进程的 node_modules
	# （它随后会以奇怪的错误崩溃）。
	if ! oc_kill_tree; then
		oc_err "仍有网关进程未退出，已中止卸载（避免删除运行中程序的目录）"
		oc_err "请稍后重试；若反复出现，可用 SSH 检查进程后手动 kill"
		printf '{"ok":false,"error":"仍有网关进程未退出，已中止卸载"}\n'
		return 1
	fi
	oc_info "删除 $ocdir 与 $base/node（保留 $base/home 配置数据）"
	rm -rf "$ocdir" "$base/node" "$base/npm-cache" "$base/cache"
	uci_set main.installed 0
	uci_commit
	printf '{"ok":true}\n'
}

_reachable_flag() {
	# JSON 字面量：true / false / null
	#
	# 只在「已安装 **且** 进程在跑」时才真去探测端口。
	# 未安装或已停止时端口本来就不该应答，探测必然等到 connect 超时
	# （实测单次 1.3-3.3 秒），而结论毫无信息量 —— 白白拖慢状态页。
	# 这两种情况返回 null（= 未知/不适用），前端只在 === false 时才提示
	# 「端口未应答」，所以 null 不会造成误报。
	installed || { printf 'null'; return 0; }
	running   || { printf 'null'; return 0; }
	# 宽限期：刚启动的网关还没绑端口，此时探测必然失败。
	# 报 false 会让页面显示「运行中（端口未应答）」，而它只是还在起 ——
	# 2026.11 起启动要 15-40 秒，这个误报在每次升级/重启后都会出现。
	if command -v oc_gateway_age_ok >/dev/null 2>&1 && oc_gateway_age_ok 150; then
		printf 'null'
		return 0
	fi
	oc_gateway_reachable "$(get_port)" "$(uci_get main.bind lan)" \
		&& printf 'true' || printf 'false'
}

oc_gateway_reachable() {
	# oc_gateway_reachable <port> <bind> -> 0 能拿到 2xx/3xx
	#
	# 为什么要单独做这件事：procd 报 running、pgrep 也能看到进程，但网关
	# 可能卡在启动中途（schema 迁移、插件初始化）或已半死。此时页面显示
	# "运行中"，点「打开控制台」却是连接被拒 —— 用户没法判断到底哪一层坏了。
	# 主动发一个 HTTP 请求就能把这两种情况分开。
	#
	# 同时区分 running 与 reachable 两个字段，UI 上就能显示「运行中」与
	# 「运行中（未托管）」的区别。
	#
	# 顺序：bind 是 lan/auto 时先试 LAN IP，再回退 127.0.0.1；其余只试本地。
	# 超时给得很短（连接 1 秒、总共 2 秒）：这个函数在 status 轮询路径上，
	# 不能因为它把整个页面拖慢。
	local port="$1" bind="${2:-lan}"
	case "$port" in ''|*[!0-9]*) return 1 ;; esac
	# 判据统一到 lib.sh 的 oc_http_answers：任意 HTTP 状态码都算在应答。
	# 这里曾经只认 2xx/3xx 且只探 /，于是网关回 401 时状态页谎报
	# 「运行中（端口未应答）」，而同机 `openclaw gateway status` 说
	# "Connectivity check: ok" —— 两个结论冲突，界面信了错的那个。
	if command -v oc_http_answers >/dev/null 2>&1; then
		oc_http_answers "$port" "$bind"
		return $?
	fi
	# 兜底（lib.sh 版本过旧时）：至少把 401/403 也算作在监听。
	# 协议同样两种都试：网关启用了 gateway.tls 时只有 https 应答。
	local code host scheme schemes
	command -v curl >/dev/null 2>&1 || return 1
	schemes="http https"
	command -v oc_gateway_schemes >/dev/null 2>&1 && schemes="$(oc_gateway_schemes)"
	for scheme in $schemes; do
		for host in $(oc_probe_hosts "$bind"); do
			code="$(oc_curl_status "$scheme" "$host" "$port" "/" 2>/dev/null)"
			case "$code" in
				[1-5][0-9][0-9]) return 0 ;;
			esac
		done
	done
	return 1
}

oc_probe_hosts() {
	# oc_probe_hosts <bind> -> 依次尝试的主机名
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

cmd_info() {
	local st port token ver nver base free home ocdir _pkg
	if installed; then
		if running; then
			# 进程在，但端口未必应答：区分"真在服务"和"起来了但没通"。
			# 此前只看 pgrep，网关卡在 schema 迁移 / 插件初始化时也报 running。
			st="running"
		else
			st="stopped"
		fi
	else
		st="not_installed"
	fi
	port="$(get_port)"
	token="$(get_token)"
	base="$(oc_base_dir)"
	ocdir="$(oc_oc_dir)"
	free="$(oc_free_mb "$base")"
	home="$(oc_home_dir)"
	if installed; then
		# 优先读 package.json 里的 version：纯文件读，毫秒级。
		# 原来每次都起一个完整的 Node 进程跑 `openclaw --version`，
		# 而这个进程模型 RSS 上 GB —— 状态页每次刷新都要付一次这个代价。
		_pkg="$(oc_oc_dir)/lib/node_modules/openclaw/package.json"
		if [ -f "$_pkg" ]; then
			ver="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_pkg" 2>/dev/null | head -n1)"
		fi
		# 读不到（布局变了）才回退到 CLI，并且加超时兜底：
		# 以前没有 timeout，CLI 卡住会把整个 info 请求拖死。
		if [ -z "${ver:-}" ]; then
			ver="$(HOME="$home" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				oc_timeout 10 "$(oc_oc_bin)" --version 2>/dev/null | head -n1)"
		fi
		nver="$(oc_timeout 10 "$(oc_node_bin)" -v 2>/dev/null)"
	fi
	printf '{"status":"%s","installed":%s,"reachable":%s,"port":"%s","token":"%s","openclaw":"%s","node":"%s","node_mode":"%s","base_dir":"%s","openclaw_dir":"%s","oc_dir_custom":%s,"home":"%s","free_mb":"%s","arch":"%s","musl":%s,"bind":"%s","node_mirror":"%s","enabled":%s,"core_dumps":%s,"tls":%s,"url":"%s://%s:%s/"}\n' \
		"$st" \
		"$(installed && echo true || echo false)" \
		"$(_reachable_flag)" \
		"$(oc_json_str "$port")" "$(oc_json_str "$token")" \
		"$(oc_json_str "${ver:-}")" "$(oc_json_str "${nver:-}")" \
		"$(oc_node_mode)" \
		"$(oc_json_str "$base")" "$(oc_json_str "$ocdir")" \
		"$([ -n "$(uci_get main.openclaw_dir '')" ] && echo true || echo false)" \
		"$(oc_json_str "$home")" "${free:-0}" \
		"$(oc_arch)" "$(oc_is_musl && echo 1 || echo 0)" \
		"$(uci_get main.bind lan)" \
		"$(oc_json_str "$(uci_get main.node_mirror '')")" \
		"$(uci_get main.enabled 0)" \
		"$(uci_get main.core_dumps 0)" \
		"$(oc_gateway_tls 2>/dev/null && echo true || echo false)" \
		"$(oc_json_str "$(oc_gateway_scheme)")" \
		"$(oc_json_str "$(uci -q get network.lan.ipaddr 2>/dev/null || echo 127.0.0.1)")" \
		"$(oc_json_str "$port")"
}

cmd_versions() {
	local ocv njson tag
	ocv="$(sh "$OC_VER" oc-versions refresh)"
	njson="$(sh "$OC_VER" node-versions refresh)"
	printf '{"openclaw":%s,"node":%s,"sources":%s}\n' \
		"${ocv:-[]}" "${njson:-[]}" "$(sh "$OC_VER" urls)"
}

cmd_log() {
	# cmd_log [N] [source]
	#   source = all（默认）| gateway | file | syslog
	#
	# gateway : **网关自己写的日志文件** —— $base/tmp/openclaw-<uid>/openclaw-*.log。
	#           这是唯一包含真正启动过程、插件加载、schema 迁移、崩溃堆栈的地方，
	#           也是排查 segfault 必须看的文件。以前界面完全读不到它：
	#           日志页只读 /var/log/openclaw.log（管理脚本自己写的几行），
	#           所以用户看到的几乎永远是空白。
	# file    : /var/log/openclaw.log —— 管理脚本写的（安装 / 启动 / 修复动作）
	# syslog  : logread 里 openclaw 相关的行 —— procd 转发的 stdout/stderr，
	#           只有一行行摘要，细节不如 gateway 文件。
	# all     : 三者合并，用分节标题隔开。
	local n="${2:-200}" src="${3:-all}"
	case "$n" in ''|*[!0-9]*) n=200 ;; esac
	case "$src" in
		all|gateway|file|syslog) ;;
		*) src=all ;;
	esac

	_log_file() {
		[ -f "$OC_LOGFILE" ] && tail -n "$n" "$OC_LOGFILE"
	}

	# 找最新的网关日志。目录名带 uid（openclaw-998），CLI 与网关可能各有一份，
	# 取 mtime 最新的那个；不写死 uid，否则换了运行用户就找不到。
	_gateway_log_path() {
		local base f newest=""
		base="$(oc_base_dir 2>/dev/null)" || base=""
		[ -n "$base" ] || return 0
		for f in "$base"/tmp/openclaw-*/openclaw-*.log; do
			[ -f "$f" ] || continue
			if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then newest="$f"; fi
		done
		printf '%s' "$newest"
	}

	_log_gateway() {
		local f
		f="$(_gateway_log_path)"
		if [ -z "$f" ]; then
			printf '（未找到网关日志文件：%s/tmp/openclaw-*/openclaw-*.log）\n' \
				"$(oc_base_dir 2>/dev/null)"
			printf '网关可能尚未启动过，或安装目录不同。\n'
			return 0
		fi
		printf '# %s\n' "$f"
		tail -n "$n" "$f" 2>/dev/null
	}

	_log_syslog() {
		# logread 不一定存在（精简固件可能没装）；匹配 openclaw 标签。
		command -v logread >/dev/null 2>&1 || {
			printf '（本机没有 logread，无法读取系统日志）'
			return 0
		}
		# logread 必须有超时。实测某些 iStoreOS 构建上它**既不返回也不报错**
		# （读日志环时卡住），没有超时会把 CGI 进程占死，页面永久转圈。
		# oc_timeout 在缺 timeout applet 时自带后台 TERM/KILL 兜底。
		local _sl _rc
		_sl="$(oc_timeout 5 logread 2>/dev/null)"
		_rc=$?
		if [ "$_rc" -ne 0 ] || [ -z "$_sl" ]; then
			# 读不到就说清去哪看真实日志，而不是留一片空白
			printf '（系统日志不可用：logread %s）\n' \
				"$([ "$_rc" -eq 124 ] || [ "$_rc" -eq 143 ] && echo '5 秒内未返回，已中止' || echo '无输出')"
			printf '网关自身的日志请选「网关日志」来源，路径：%s/tmp/openclaw-*/openclaw-*.log\n' \
				"$(oc_base_dir 2>/dev/null)"
			return 0
		fi
		printf '%s\n' "$_sl" | grep -i 'openclaw' | tail -n "$n"
	}

	case "$src" in
		gateway) _log_gateway ;;
		file)    _log_file ;;
		syslog)  _log_syslog ;;
		all)
			printf '===== 网关日志 =====\n'
			_log_gateway
			printf '\n===== 管理脚本日志（%s）=====\n' "$OC_LOGFILE"
			_log_file
			printf '\n===== 系统日志（logread，仅摘要）=====\n'
			_log_syslog
			;;
	esac
}

cmd_tasklog() {
	local n="${2:-200}"
	[ -f "$OC_TASKLOG" ] && tail -n "$n" "$OC_TASKLOG"
}

cmd_selfheal_schema() {
	# selfheal-schema : 迁移数据库 schema（doctor --fix），以网关用户身份执行。
	#
	# 由 init.d 在"上次启动因 SqliteSchemaMismatchError 失败"时后台调用，
	# 让崩溃重启循环能自己退出。放在 cli.sh 而不是 init.d 里，是因为 init.d
	# 不 source lib.sh，拿不到 oc_as_user_timeout（跨 su 的包装）。
	# 失败不报错：下一次 respawn 会再判断一次，10 分钟节流由调用方负责。
	installed || return 0
	oc_as_user_timeout 600 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
		PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
		"$(oc_oc_bin)" doctor --fix
}

cmd_unlock() {
	# unlock : 只读判断 + 必要时清锁，**不取锁**（取锁就永远解不开了）。
	# stdout 只允许一行 JSON；说明信息一律走 stderr。
	local pid cmd reason pidjson
	if ! oc_locked; then
		printf '{"ok":true,"locked":false}\n'
		return 0
	fi

	pid="$(cat "$OC_LOCK_DIR/pid" 2>/dev/null || true)"
	if [ -n "$pid" ] && oc_pid_alive "$pid"; then
		cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)"
		cmd="${cmd% }"
		printf '{"ok":false,"locked":true,"pid":%s,"cmd":"%s","error":"仍有操作在运行，请等待其完成"}\n' \
			"$pid" "$(oc_json_str "$cmd")"
		return 2
	fi

	# 到这里锁已被判定为陈旧：pid 已退出 / 僵尸 / 被复用 / 锁内没有 pid。
	# 用既有的 oc_lock_release() 清锁（它只删本插件 0700 rundir 下的锁目录，
	# 不触碰任何用户数据）；不新写删除语句，避免引入新的递归删除模式。
	if [ -z "$pid" ]; then
		reason="no-pid"
	else
		reason="$OC_PID_REASON"
	fi
	case "$pid" in
		''|*[!0-9]*) pidjson="null" ;;
		*)           pidjson="$pid" ;;
	esac
	oc_lock_release
	oc_warn "已清理陈旧锁：$OC_LOCK_DIR（pid ${pid:-未知}，$(oc_pid_reason_text "$reason")）"
	printf '{"ok":true,"locked":false,"cleared":true,"pid":%s,"reason":"stale"}\n' "$pidjson"
	return 0
}

cmd_repair() {	# one click repair
	shift
	local args=""
	for a in "$@"; do case "$a" in --json|--no-restart) args="$args $a";; esac; done
	require_safe
	need_lock
	sh "$OC_REPAIR" $args
}

oc_env_doctor() {
	# run openclaw doctor if available
	#
	# **必须以网关用户身份执行**（实测「体检」按钮报错的根因）：
	# OpenClaw 会校验它的临时目录 <cache>/openclaw-<uid> 属主是否等于当前进程
	# uid。root 跑会创建 openclaw-0，而 oc_fix_perms 的 chown -R 之后又把它
	# 改成网关用户（任意 uid，不一定是 998），于是下一次 root 再跑就报
	#   Unsafe fallback OpenClaw temp dir ".../openclaw-0"; has owner uid N,
	#   expected uid 0
	# 并拒绝一切需要状态的操作，页面只显示"共享状态数据库不可读"。
	# 以网关用户跑，uid 自始至终一致，这个冲突从根上不存在 ——
	# 且与 install.sh 里的 doctor 调用口径统一。
	#
	# TMPDIR 显式指到 $base/tmp：该目录由本插件创建、属主是网关用户、0700、
	# 落在大容量盘上。不指定时会回退到共享 /tmp 下的目录，属主不符会被拒。
	if installed; then
		oc_as_user_timeout 120 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
			PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
			"$(oc_oc_bin)" doctor
	else
		printf 'OpenClaw 未安装\n'
	fi
}

cmd_doctor() {
	# doctor [--fix] : run openclaw doctor, optionally auto repair afterwards
	shift
	local fix=0 a
	for a in "$@"; do [ "$a" = "--fix" ] && fix=1; done
	require_safe
	if [ "$fix" = "1" ]; then
		need_lock
		printf '===== openclaw doctor =====\n'
		oc_env_doctor
		printf '\n===== openclaw doctor --fix =====\n'
		if installed; then
			# 先取输出再截尾：管道给 tail 时 $? 恒为 0，
			# diag 会永远报「完成（退出码 0）」，哪怕 doctor --fix 失败。
			local _o
			_o="$(oc_as_user_timeout 300 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
				PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				"$(oc_oc_bin)" doctor --fix 2>&1)"
			printf '%s\n' "$_o" | tail -n 60
			[ -z "$_o" ] || printf '\n'
		fi
		printf '===== 一键修复 =====\n'
		sh "$OC_REPAIR"
	else
		oc_env_doctor
	fi
}

cmd_run() {
	# run an openclaw command (argv comes from the LuCI terminal box)
	shift
	if ! installed; then printf 'OpenClaw 未安装\n'; return 1; fi

	# 允许照官方文档写全名。页面写了「无需写 openclaw 前缀」，但用户看文档时
	# 拿到的就是 `openclaw gateway auth-token --show` —— 直接粘进来时
	# argv[1] 是 "openclaw"，会被下面的白名单当成未知子命令拒掉。
	# 与其让人去删前缀，不如在这里剥掉：它本来就是我们自己的程序名。
	case "${1:-}" in
		openclaw|/usr/bin/openclaw) shift ;;
	esac
	[ $# -gt 0 ] || { printf '缺少子命令（例如 status）\n'; return 1; }

	# Second gate. The controller already whitelists the sub-command and
	# single-quotes every token, so nothing here can reach a shell - but if a
	# future caller forgets to quote, these characters are what turn an
	# argument into a command. Rejecting them costs us nothing: no openclaw
	# argument needs a $, backtick or pipe.
	local a
	for a in "$@"; do
		# single quoted literals, not a bracket expression: backslash escapes
		# inside [...] are not portable across ash / bash / dash
		case "$a" in
			*'$'*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'('*|*')'*|*'{'*|*'}'*|*'!'*|*'\'* )
				printf '拒绝执行：参数包含不允许的字符（$ ` ; | & < > ( ) { } ! \\）\n'
				return 126 ;;
		esac
	done

	# 先捕获输出与退出码，再截尾 —— 直接管道给 tail 时 $? 是 tail 的，
	# 恒为 0，openclaw 的真实失败被吞掉（终端页里失败的 config set /
	# doctor 都显示成功）。
	local _out _rc
	if run_needs_tty "$@"; then
		# 这类命令只在 TTY 下肯输出（见 oc_pty_run 的说明）。
		_out="$(oc_as_user env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
			PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
			oc_pty_run 120 "$(oc_oc_bin)" "$@")"
		_rc=$?
		if [ "$_rc" -eq 127 ]; then
			printf '这条命令需要一个交互式终端，而本机没有 script(1) 可以模拟。\n'
			printf '请在 SSH 里直接执行：openclaw %s\n' "$*"
			return 127
		fi
	else
		# 以网关用户执行（与 doctor/models 同口径）：root 跑会让 OpenClaw
		# 用 <cache>/openclaw-0，属主被 chown 翻过之后一律被拒 —— 用户在
		# 终端里执行 update / doctor / config 都会看到「临时目录不安全」。
		_out="$(oc_as_user_timeout 120 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
			PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
			"$(oc_oc_bin)" "$@" 2>&1)"
		_rc=$?
	fi
	printf '%s\n' "$_out" | tail -n 200
	return $_rc
}

run_needs_tty() {
	# 哪些子命令必须在伪终端里跑。
	#
	# 判据不是"重不重要"，而是"它会不会检查 stdout 是不是 TTY"。
	# 目前已知两类：
	#   * gateway auth-token  —— 打印网关凭据，官方明确拒绝管道/重定向
	#   * qr / pairing qr     —— 二维码要靠终端等宽字体渲染
	# 其它命令在管道里都能正常输出，不必绕 pty（绕了反而会把 \n 变 \r\n）。
	case "${1:-} ${2:-}" in
		"gateway auth-token"*) return 0 ;;
		"pairing qr"*)         return 0 ;;
	esac
	case "${1:-}" in
		qr) return 0 ;;
	esac
	return 1
}

cmd_snapshot() {
	# snapshot [lines]
	# 只读。输出**单个 JSON 对象**，包含：
	#   status    : 与 info 同源的服务状态（installed/running/reachable/port/...）
	#   logs      : 各来源的日志尾部（gateway 最有价值）
	#   crash     : dmesg 里与崩溃相关的行 + core_pattern + 已有 core 文件
	#   paths     : 关键路径，自动化不必再猜
	#
	# 与 info 的分工：info 是面板用的轻量状态；snapshot 是给排障用的、
	# 自带上下文的一次性快照。日志一律走尾部截断，不会把几十 MB 塞进响应。
	local n="${2:-200}" port base
	case "$n" in ''|*[!0-9]*) n=200 ;; esac
	[ "$n" -gt 2000 ] && n=2000

	base="$(oc_base_dir 2>/dev/null)"
	port="$(get_port 2>/dev/null)"

	# 各段分别生成，最后拼起来：这样单段失败不会毁掉整个 JSON。
	local gw_text gw_path sys_text crash_text
	gw_path=""
	for _f in "$base"/tmp/openclaw-*/openclaw-*.log; do
		[ -f "$_f" ] || continue
		if [ -z "$gw_path" ] || [ "$_f" -nt "$gw_path" ]; then gw_path="$_f"; fi
	done
	if [ -n "$gw_path" ]; then
		gw_text="$(tail -n "$n" "$gw_path" 2>/dev/null)"
	else
		gw_text=""
	fi

	sys_text=""
	if command -v logread >/dev/null 2>&1; then
		# 同 cmd_log：logread 在部分固件会挂死，必须有超时。
		sys_text="$(oc_timeout 5 logread 2>/dev/null | grep -i 'openclaw' | tail -n "$n")"
	fi

	crash_text=""
	if command -v dmesg >/dev/null 2>&1; then
		crash_text="$(dmesg 2>/dev/null \
			| grep -iE 'segfault|openclaw|oom|killed process|out of memory' \
			| tail -n 40)"
	fi

	printf '{"ok":true'
	printf ',"status":{'
	printf '"state":"%s"' "$(running && echo running || echo stopped)"
	printf ',"installed":%s' "$(installed && echo true || echo false)"
	printf ',"reachable":%s' "$(_reachable_flag)"
	printf ',"tls":%s' "$(oc_gateway_tls 2>/dev/null && echo true || echo false)"
	printf ',"port":"%s"' "$(oc_json_str "$port")"
	printf ',"openclaw":"%s"' "$(oc_json_str "$(oc_oc_bin 2>/dev/null)")"
	printf '}'
	printf ',"paths":{'
	printf '"base_dir":"%s"' "$(oc_json_str "$base")"
	printf ',"state_dir":"%s"' "$(oc_json_str "$(oc_state_dir 2>/dev/null)")"
	printf ',"home":"%s"' "$(oc_json_str "$(oc_home_dir 2>/dev/null)")"
	printf ',"gateway_log":"%s"' "$(oc_json_str "$gw_path")"
	printf ',"manager_log":"%s"' "$(oc_json_str "$OC_LOGFILE")"
	printf '}'
	printf ',"logs":{'
	printf '"gateway":"%s"' "$(oc_json_str "$gw_text")"
	printf ',"syslog":"%s"' "$(oc_json_str "$sys_text")"
	printf '}'
	printf ',"crash":{'
	printf '"core_pattern":"%s"' "$(oc_json_str "$(cat /proc/sys/kernel/core_pattern 2>/dev/null)")"
	printf ',"dmesg":"%s"' "$(oc_json_str "$crash_text")"
	printf '}'
	printf '}\n'
}

cmd_diag_export() {
	# diag-export [--out <dir>]
	#
	# 把排障需要的材料**落到 OpenClaw 自己的数据目录**，供 agent 直接读取。
	#
	# 为什么用文件而不是 HTTP：网关是上游 npm 包，往里加路由等于改上游；
	# 而这个目录本来就属于网关用户（init.d 会 chown 给它），agent 有读权限。
	# 于是"agent 看日志"这条链路不需要任何新权限、也不需要开端口。
	#
	# 输出（默认 <state_dir>/diagnostics/）：
	#   snapshot.json        一次性的机器可读快照（状态+路径+日志+崩溃）
	#   gateway-log-tail.txt 网关自己的日志尾部（有崩溃堆栈的就是这份）
	#   manager-log-tail.txt 管理脚本动作日志
	#   crash.txt            dmesg 里与崩溃相关的行 + core_pattern
	#   README.txt           给 agent / 人的说明：这些文件是什么、怎么用
	#
	# 只写这一个目录，不碰别处；写完把属主改成网关用户，否则 agent 读不了。
	local out="" n=400
	while [ $# -gt 0 ]; do
		case "$1" in
			--out) shift; out="${1:-}"; [ $# -eq 0 ] || shift ;;
			--lines) shift; n="${1:-400}"; [ $# -eq 0 ] || shift ;;
			*) shift ;;
		esac
	done
	case "$n" in ''|*[!0-9]*) n=400 ;; esac
	out="${out:-$(oc_state_dir)/diagnostics}"

	# 目录必须能建、可写；失败要说清原因（这里常踩的是 state_dir 只读）
	if ! mkdir -p "$out" 2>/dev/null; then
		printf '{"ok":false,"error":"无法创建目录：%s"}\n' "$(oc_json_str "$out")"
		return 1
	fi
	if [ ! -w "$out" ]; then
		printf '{"ok":false,"error":"目录不可写：%s"}\n' "$(oc_json_str "$out")"
		return 1
	fi

	local gw_path
	gw_path=""
	for _f in "$(oc_base_dir)"/tmp/openclaw-*/openclaw-*.log; do
		[ -f "$_f" ] || continue
		if [ -z "$gw_path" ] || [ "$_f" -nt "$gw_path" ]; then gw_path="$_f"; fi
	done

	# snapshot.json：复用 cmd_snapshot 的输出，保证两处口径一致
	if cmd_snapshot snapshot "$n" >"$out/snapshot.json.tmp" 2>/dev/null; then
		mv -f "$out/snapshot.json.tmp" "$out/snapshot.json" 2>/dev/null
	else
		rm -f "$out/snapshot.json.tmp" 2>/dev/null
	fi

	if [ -n "$gw_path" ]; then
		tail -n "$n" "$gw_path" 2>/dev/null >"$out/gateway-log-tail.txt" \
			|| : >"$out/gateway-log-tail.txt"
		printf '# 源文件：%s\n' "$gw_path" | cat - "$out/gateway-log-tail.txt" \
			>"$out/gateway-log-tail.txt.new" 2>/dev/null \
			&& mv -f "$out/gateway-log-tail.txt.new" "$out/gateway-log-tail.txt" 2>/dev/null
	else
		printf '未找到网关日志：%s/tmp/openclaw-*/openclaw-*.log\n' \
			"$(oc_base_dir)" >"$out/gateway-log-tail.txt"
	fi

	[ -f "$OC_LOGFILE" ] && tail -n "$n" "$OC_LOGFILE" >"$out/manager-log-tail.txt" 2>/dev/null
	[ -f "$out/manager-log-tail.txt" ] || : >"$out/manager-log-tail.txt"

	{
		printf '=== dmesg（崩溃相关）===\n'
		command -v dmesg >/dev/null 2>&1 \
			&& dmesg 2>/dev/null | grep -iE 'segfault|openclaw|oom|killed process' | tail -n 60 \
			|| printf '(dmesg 不可用)\n'
		printf '\n=== core_pattern ===\n'
		cat /proc/sys/kernel/core_pattern 2>/dev/null || printf '(读不到)\n'
	} >"$out/crash.txt" 2>&1

	cat >"$out/README.txt" 2>/dev/null <<'DIAGEOF'
这是 luci-app-openclaw 生成的诊断快照，供 OpenClaw agent 或人工排查使用。

文件说明：
  snapshot.json         机器可读：status（是否运行/端口是否应答）、paths（各目录
                        与日志位置）、logs（网关与系统日志尾部）、crash（崩溃线索）
  gateway-log-tail.txt  网关进程自己写的日志尾部。排查闪退、插件加载失败、
                        schema 迁移问题看这一份，其它日志里没有。
  manager-log-tail.txt  管理器（安装/升级/修复/备份）的动作记录，回答"谁在什么时候
                        做了什么"。
  crash.txt             dmesg 里 segfault / OOM 相关行，以及 core_pattern（core 文件
                        会落到哪）。

建议的读取顺序：
  1. snapshot.json 里 status.state 与 status.reachable
     —— 进程在跑但 reachable=false，通常是还在初始化（等 10-30 秒）或启动失败。
  2. gateway-log-tail.txt 的最后 100 行
     —— 真正的错误一般就在这里。
  3. crash.txt 里有没有 segfault
     —— 有的话说明是原生崩溃（node 或 .node 模块），需要 core 文件分析。

注意：这些文件由本插件生成，会被下一次 diag-export 覆盖。
本目录已从备份中排除（属于可重建的诊断产物）。
DIAGEOF

	chmod 600 "$out"/*.json "$out"/*.txt 2>/dev/null
	# 属主给网关用户：cli.sh 以 root 跑，不改属主的话 agent 读不到。
	if grep -q "^${OC_USER}:" /etc/passwd 2>/dev/null; then
		chown -R "${OC_USER}:${OC_GROUP}" "$out" 2>/dev/null \
			|| chown -R "$OC_USER" "$out" 2>/dev/null || true
	fi

	local files
	files="$(find "$out" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')"
	printf '{"ok":true,"dir":"%s","files":%s,"gateway_log":"%s"}\n' \
		"$(oc_json_str "$out")" "${files:-0}" "$(oc_json_str "$gw_path")"
}

cmd_mounts() {
	printf '['
	local first=1 m free fst
	while IFS="$(printf '\t')" read -r m free fst; do
		[ -n "$m" ] || continue
		[ "$first" = "1" ] || printf ','
		first=0
		printf '{"path":"%s","free_mb":"%s","dev":"%s"}' "$m" "$free" "$fst"
	done <<EOF
$(oc_mounts)
EOF
	printf ']'
}

cmd_node_existing() {
	# 只读：列出本机已有的 node 运行时（JSON 数组，每项 path/version/source/usable）。
	# 探测逻辑在 lib.sh 的 oc_probe_node_runtimes()，这里只把结果原样吐到 stdout ——
	# 与本文件其它 JSON 命令同一条约定：日志一律走 stderr（oc_warn / oc_err），
	# 所以这里绝不能用 oc_info，否则会往 JSON 前面插一行日志，LuCI 的 JSON.parse 直接报错。
	# 不取锁、不过 require_safe：纯只读，且它不写任何文件、不改 UCI。
	oc_probe_node_runtimes
	printf '\n'
}

# ---------------------------------------------------------------- devices
# 局域网 / Tailnet 访问 Control UI 时 OpenClaw 要求一次性配对批准
# （127.0.0.1 自动批准）。这两条命令把「SSH 手敲 openclaw devices ...」
# 降到 LuCI 里的一个按钮。
#
# 约定与 node-existing 相同：stdout 只有 JSON，日志一律走 stderr
# （oc_warn / oc_err / oc_timeout 的告警都写 stderr），前端直接 JSON.parse。
# 批准是逐条动作：这里刻意不提供 approve-all，避免一次误批陌生设备。

oc_devices_clean() {
	# stdin -> 去掉 CR 与 ANSI SGR 的纯文本（表格解析前先归一化）
	tr -d '\r' 2>/dev/null | tr -d '\033' 2>/dev/null | sed 's/\[[0-9;]*m//g' 2>/dev/null
}

oc_devices_parse() {
	# stdin: `openclaw devices list` 的纯文本
	# stdout: 每行 "id<TAB>label<TAB>role<TAB>requestedAt"
	#
	# 兼容三种常见形态：
	#   * ASCII / Unicode 表格（| ... | 或 │ ... │）
	#   * 两列以上用连续空白分隔的表格
	#   * 段落标记：只看 pending 段，遇到 paired / approved 段停止
	# 解析不出来时什么都不输出，由调用方降级为 raw（不报错、不崩溃）。
	awk '
	function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
	function valid(id) {
		if (id == "" || length(id) < 3 || length(id) > 128) return 0
		if (id !~ /^[A-Za-z0-9._-]+$/ || substr(id, 1, 1) == "-") return 0
		if (tolower(id) ~ /^(id|request|requestid|device|label|role|status|pending|none)$/) return 0
		return 1
	}
	function emit(id, label, role, req) {
		id = trim(id); label = trim(label); role = trim(role); req = trim(req)
		if (!valid(id)) return
		gsub(/\t/, " ", label); gsub(/\t/, " ", role); gsub(/\t/, " ", req)
		printf "%s\t%s\t%s\t%s\n", id, label, role, req
	}
	function row(m,   i, h, hasid, hasdev, hasrole, hastime, allsep) {
		if (m < 3) return
		allsep = 1
		for (i = 1; i <= m; i++) if (f[i] !~ /^[-=_+ ]+$/) { allsep = 0; break }
		if (allsep) return
		hasid = 0; hasdev = 0; hasrole = 0; hastime = 0
		for (i = 1; i <= m; i++) {
			h = tolower(f[i]); gsub(/[ _-]+/, "", h)
			if (h == "requestid" || h == "id" || h == "request" || h == "deviceid") hasid = 1
			if (h == "device" || h == "label" || h == "name" || h == "devicename") hasdev = 1
			if (h == "role" || h == "scope") hasrole = 1
			if (h == "requested" || h == "requestedat" || h == "time" || h == "created" || h == "createdat" || h == "when") hastime = 1
		}
		if (!havehdr && hasid && (hasdev || hasrole || hastime)) {
			# 表头出现后按列名重新映射；没有出现的列留空（不能沿用默认列号，
			# 否则 "Device ID | Role | Requested" 会把 Role 同时当成 label）
			idc = 0; labc = 0; rolec = 0; reqc = 0
			for (i = 1; i <= m; i++) {
				h = tolower(f[i]); gsub(/[ _-]+/, "", h)
				if (h == "requestid" || h == "id" || h == "request" || h == "deviceid") idc = i
				else if (h == "device" || h == "label" || h == "name" || h == "devicename") labc = i
				else if (h == "role" || h == "scope") rolec = i
				else if (h == "requested" || h == "requestedat" || h == "time" || h == "created" || h == "createdat" || h == "when") reqc = i
			}
			havehdr = 1
			return
		}
		emit(f[idc], f[labc], f[rolec], f[reqc])
	}
	BEGIN { inpending = 1; havehdr = 0; idc = 1; labc = 2; rolec = 3; reqc = 4 }
	{
		line = $0
		low = tolower(line)
		if (line ~ /^[ \t]*$/) next
		# 段落标记：只在"不是表格行"的文本上判断，避免设备名里带 pending
		# 的数据行被整行丢弃。pending 段保留，paired / approved 段跳过。
		if (line !~ /[|│]/ && line !~ /[ \t][ \t]+/) {
			if (low ~ /(^|[^a-z])(pending|awaiting)/ || low ~ /(待批准|待配对|等待批准)/) { inpending = 1; next }
			if (low ~ /(^|[^a-z])(paired|approved|trusted)/ || low ~ /(已配对|已批准|已知设备)/) { inpending = 0; next }
		}
		if (!inpending) next

		if (line ~ /[|│]/) {
			gsub(/│/, "|", line)
			n = split(line, cells, "|")
			m = 0
			for (i = 1; i <= n; i++) {
				c = trim(cells[i])
				if (c != "") { m++; f[m] = c }
			}
			row(m)
			next
		}

		# 连续两个以上空白才当作列分隔：普通句子（"No pending requests"）不会被误判
		if (line ~ /[ \t][ \t]+/) {
			n = split(line, parts, /[ \t][ \t]+/)
			m = 0
			for (i = 1; i <= n; i++) {
				c = trim(parts[i])
				if (c != "") { m++; f[m] = c }
			}
			row(m)
		}
	}'
}

oc_devices_parse_kv() {
	# 兜底解析 "Request ID: ... / Device: ... / Role: ... / Requested: ..." 形态。
	# 只在表格解析没有任何结果时调用；同样解析失败就输出空。
	awk '
	function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
	function valid(id) {
		if (id == "" || length(id) < 3 || length(id) > 128) return 0
		if (id !~ /^[A-Za-z0-9._-]+$/ || substr(id, 1, 1) == "-") return 0
		if (tolower(id) ~ /^(id|request|requestid|device|label|role|status|pending|none)$/) return 0
		return 1
	}
	function flush() {
		if (id != "" && valid(id)) {
			gsub(/\t/, " ", label); gsub(/\t/, " ", role); gsub(/\t/, " ", req)
			printf "%s\t%s\t%s\t%s\n", id, label, role, req
		}
		id = ""; label = ""; role = ""; req = ""
	}
	BEGIN { id = ""; label = ""; role = ""; req = "" }
	{
		line = $0
		low = tolower(line)
		if (line ~ /^[ \t]*$/) next
		if (low ~ /^[ \t]*(pending|awaiting)/ || low ~ /(待批准|待配对|等待批准)/) next
		if (low ~ /^[ \t]*(paired|approved|trusted)/ || low ~ /already paired|paired devices|approved devices|trusted devices/ || low ~ /(已配对|已批准|已知设备)/) { flush(); exit }
		if (match(line, /^[ \t]*[-*]?[ \t]*"?[A-Za-z][A-Za-z0-9 _-]*"?[ \t]*[:=][ \t]*/)) {
			key = substr(line, 1, RLENGTH)
			val = substr(line, RLENGTH + 1)
			gsub(/^[ \t]*[-*]?[ \t]*"?/, "", key)
			gsub(/"?[ \t]*[:=][ \t]*$/, "", key)
			k = tolower(key); gsub(/[ _-]+/, "", k)
			# 兼容每行一个 JSON 对象："id": "req_abc",
			sub(/,[ \t]*$/, "", val)
			val = trim(val)
			if (val ~ /^".*"$/) { sub(/^"/, "", val); sub(/"$/, "", val) }
			if (k == "requestid" || k == "id" || k == "request" || k == "deviceid") { flush(); id = val }
			else if (k == "device" || k == "label" || k == "name" || k == "devicename") label = val
			else if (k == "role" || k == "scope") role = val
			else if (k == "requested" || k == "requestedat" || k == "time" || k == "created" || k == "createdat" || k == "when") req = val
		}
	}
	END { flush() }'
}

cmd_devices_pending() {
	if ! installed; then
		printf '{"ok":false,"error":"运行环境尚未安装"}\n'
		return 1
	fi

	local raw rc clean rows tailtxt rawjson
	raw="$(HOME="$(oc_home_dir)" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
		oc_timeout 20 "$(oc_oc_bin)" devices list 2>&1)"
	rc=$?

	# 命令本身失败（子命令不存在 / 网关未启动 / 未登录）：把输出尾部交给前端。
	if [ "$rc" -ne 0 ]; then
		tailtxt="$(printf '%s\n' "$raw" | tail -n 20)"
		[ -n "$tailtxt" ] || tailtxt="执行 openclaw devices list 失败（无输出）"
		printf '{"ok":false,"error":"%s"}\n' "$(printf '%s\n' "$tailtxt" | json_escape)"
		return 1
	fi

	clean="$(printf '%s\n' "$raw" | oc_devices_clean)"
	rows="$(printf '%s\n' "$clean" | oc_devices_parse)"
	[ -n "$rows" ] || rows="$(printf '%s\n' "$clean" | oc_devices_parse_kv)"

	printf '{"ok":true,"pending":['
	local first=1 rid rlabel rrole rreq
	while IFS="$(printf '\t')" read -r rid rlabel rrole rreq; do
		[ -n "$rid" ] || continue
		if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
		printf '{"id":"%s","label":"%s","role":"%s","requestedAt":"%s"}' \
			"$(oc_json_str "$rid")" "$(oc_json_str "$rlabel")" \
			"$(oc_json_str "$rrole")" "$(oc_json_str "$rreq")"
	done <<EOF
$rows
EOF
	printf ']'

	# 解析不出条目但命令确实有输出：把原文（前 40 行）交给前端展示。
	# 这样 OpenClaw 改了输出格式时用户仍能看到内容并手动处理，而不是面对一个
	# 永远空着的列表。明确的 "no pending" 文案不算解析失败，不附 raw。
	if [ -z "$rows" ] && [ -n "$(printf '%s' "$clean" | tr -d '[:space:]')" ]; then
		case "$(printf '%s' "$clean" | tr 'A-Z' 'a-z')" in
			*"no pending"*|*"0 pending"*|*"没有"*|*"暂无"*|*"无待"*) ;;
			*)
				rawjson="$(printf '%s\n' "$clean" | head -n 40 | json_escape)"
				[ -z "$rawjson" ] || printf ',"raw":"%s"' "$rawjson"
				;;
		esac
	fi
	printf '}\n'
	return 0
}

cmd_devices_approve() {
	# devices-approve <requestId>
	#
	# requestId 会进入命令行，白名单是硬要求：只允许 [A-Za-z0-9._-]，
	# 长度 <= 128。另外拒绝前导 "-" —— 它虽然符合白名单，但会被
	# `openclaw devices approve` 当成选项（例如 --help），而不是设备 id。
	local id="${2:-}"
	if [ -z "$id" ]; then
		printf '{"ok":false,"error":"缺少 requestId"}\n'
		return 1
	fi
	if [ "${#id}" -gt 128 ]; then
		printf '{"ok":false,"error":"requestId 过长（上限 128）"}\n'
		return 1
	fi
	case "$id" in
		*[!A-Za-z0-9._-]*)
			printf '{"ok":false,"error":"requestId 非法（只允许字母数字与 . _ -）"}\n'
			return 1 ;;
		-*)
			printf '{"ok":false,"error":"requestId 非法（不能以 - 开头）"}\n'
			return 1 ;;
	esac

	if ! installed; then
		printf '{"ok":false,"error":"运行环境尚未安装"}\n'
		return 1
	fi

	local out rc tailtxt
	out="$(HOME="$(oc_home_dir)" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
		oc_timeout 30 "$(oc_oc_bin)" devices approve "$id" 2>&1)"
	rc=$?

	if [ "$rc" -eq 0 ]; then
		printf '{"ok":true,"approved":"%s"}\n' "$(oc_json_str "$id")"
		return 0
	fi

	tailtxt="$(printf '%s\n' "$out" | tail -n 20)"
	[ -n "$tailtxt" ] || tailtxt="批准失败（命令无输出）"
	printf '{"ok":false,"error":"%s"}\n' "$(printf '%s\n' "$tailtxt" | json_escape)"
	return 1
}

cmd_save() {
	# save basic settings from uci-like key=value pairs
	shift
	while [ $# -gt 0 ]; do
		case "$1" in
			--base-dir)
				# refuse a dangerous target instead of silently accepting it.
				# 提示必须说清"哪些不允许 + 该选什么"：用户撞到这条时往往不知道
				# /overlay 是系统分区，只说"不安全"会让人反复重试同一个路径。
				if ! oc_validate_base_dir "${2:-}"; then
					oc_err "拒绝保存不安全的安装目录：${2:-}"
					oc_err "不能选 /、/root、/usr、/etc、/tmp、/var、/proc、/sys、/dev、/run 等系统路径，"
					oc_err "也不能选系统分区 /overlay（根文件系统的 overlay，容量与系统共用）或只读的 /rom。"
					oc_err "含 . 或 .. 段的路径、相对路径，以及指向上述目录的符号链接同样会被拒绝。"
					oc_err "请改选数据盘挂载点下的目录，例如 /mnt/<磁盘>/OpenClaw（面板的安装目录下拉可直接选）。"
					exit 2
				fi
				uci_set main.base_dir "$2"; shift 2 ;;
			--openclaw-dir)
				# 程序目录可单独指定；空值表示"恢复默认（<安装目录>/openclaw）"
				local b="${2%/}" cur
				# 与后面的冲突判定用同一个安装目录：--base-dir 可能已在本轮保存过
				cur="$(oc_base_dir)"
				if [ -n "${2:-}" ]; then
					if ! oc_validate_base_dir "$2"; then
						oc_err "拒绝保存不安全的程序目录：${2}"
						oc_err "不能选 /、/root、/usr、/etc、/tmp、/var 等系统路径，也不能选系统分区 /overlay、/rom。"
						oc_err "推荐留空 —— 程序会自动装到 ${cur}/openclaw；"
						oc_err "要单独指定时请选数据盘下的独立目录，例如 /mnt/<磁盘>/OpenClaw-program。"
						exit 2
					fi
					# 程序目录不能是安装目录本身或它的上级，否则卸载时
					# `rm -rf "$ocdir"` 会把数据（home）一起删掉
					if [ "$b" = "$cur" ]; then
						oc_err "程序目录不能等于安装目录（$cur）：卸载时会连同数据（会话 / 工作区）一起删除。"
						oc_err "推荐留空 —— 留空时程序自动装到 ${cur}/openclaw，与数据分开。"
						exit 2
					fi
					case "$cur" in
						"$b"/*)
							oc_err "程序目录不能是安装目录的上级（$b 包含 $cur）：卸载时会连同安装目录（含数据）一起删除。"
							oc_err "推荐留空 —— 留空时程序自动装到 ${cur}/openclaw。"
							exit 2 ;;
					esac
				fi
				uci_set main.openclaw_dir "$2"; shift 2 ;;
			--port)
				if ! oc_safe_port "${2:-}"; then
					oc_err "拒绝保存不安全端口：${2:-}（必须是 1025-65535）"
					exit 2
				fi
				uci_set main.port "$2"; shift 2 ;;
			--bind)
				# openclaw accepts a named scope (lan / loopback / all / auto)
				# or an address; anything else is not worth passing to it
				case "${2:-}" in
					*[!A-Za-z0-9_.:-]* )
						oc_err "拒绝保存非法 bind：${2:-}"; exit 2 ;;
				esac
				uci_set main.bind "$2"; shift 2 ;;
			--oc-version) uci_set main.oc_version "$2"; shift 2 ;;
			--node-version) uci_set main.node_version "$2"; shift 2 ;;
			--node-mode)
				# 运行时部署方式：private（默认）| global
				case "${2:-}" in
					private|global) uci_set main.node_mode "$2" ;;
					*) oc_err "拒绝保存非法 node 模式：${2:-}（只能 private/global）"; exit 2 ;;
				esac
				shift 2 ;;
			--enabled)
				case "${2:-}" in 0|1) uci_set main.enabled "$2" ;;
					*) oc_err "拒绝保存非法 enabled：${2:-}（只能 0/1）"; exit 2 ;;
				esac
				shift 2 ;;
			--core-dumps)
				# 崩溃排查开关：1 = 允许 core dump（写到 <安装目录>/logs/）。
				# 默认 0 —— core 文件可能几百 MB，崩溃循环会写满存储。
				case "${2:-}" in 0|1) uci_set main.core_dumps "$2" ;;
					*) oc_err "拒绝保存非法 core_dumps：${2:-}（只能 0/1）"; exit 2 ;;
				esac
				shift 2 ;;
			# mirrors and proxies are handed to curl/npm as root; a value
			# starting with "-" would be parsed as an option, not a URL.
			# --npm-registry / --http-proxy are the names LuCI actually posts
			# (it derives them from the setting keys), so both spellings work.
			--registry|--npm-registry)
				if [ -n "${2:-}" ] && ! oc_safe_url "$2"; then
					oc_err "拒绝保存非法 registry：${2}（必须是 http(s) 地址）"; exit 2
				fi
				uci_set main.npm_registry "$2"; shift 2 ;;
			--node-mirror)
				if [ -n "${2:-}" ] && ! oc_safe_url "$2"; then
					oc_err "拒绝保存非法 node 镜像源：${2}（必须是 http(s) 地址）"; exit 2
				fi
				uci_set main.node_mirror "$2"; shift 2 ;;
			--proxy|--http-proxy)
				if [ -n "${2:-}" ] && ! oc_safe_url "$2"; then
					oc_err "拒绝保存非法代理：${2}（必须是 http(s) 地址）"; exit 2
				fi
				uci_set main.http_proxy "$2"; shift 2 ;;
			*) shift ;;
		esac
	done
	uci_commit
	if installed; then
		if [ -x "$(oc_oc_bin)" ]; then
			HOME="$(oc_home_dir)" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				"$(oc_oc_bin)" config set gateway.port "$(get_port)" >/dev/null 2>&1
			HOME="$(oc_home_dir)" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				"$(oc_oc_bin)" config set gateway.bind "$(uci_get main.bind lan)" >/dev/null 2>&1
		fi
		cmd_restart >/dev/null 2>&1
	fi
	printf '{"ok":true}\n'
}

# ---------------------------------------------------------------- backup
# 备份/恢复的实现在 backup.sh 里；这里只负责守卫与分发。
# 变更类操作（create/restore/delete）都要过 require_safe + need_lock，
# 只读操作（list/verify/path）不需要。
cmd_backup() {
	# 创建备份：输出 {"ok":true,"file":..,"size":..}
	shift
	require_safe
	need_lock
	sh "$OC_BACKUP" create "$@"
}

cmd_backups() {
	# 列出备份：输出 JSON 数组
	sh "$OC_BACKUP" list
}

cmd_backup_verify() {
	# 只校验归档安全性，不还原
	shift
	sh "$OC_BACKUP" verify "$@"
}

cmd_backup_dryrun() {
	# 恢复演练：完整走"校验 + 解压 + 内容核对"，但不动线上数据。
	# 与 verify 的区别：verify 只看结构；演练真的把 3GB 解开一遍，
	# 能证明"这份备份确实恢复得出来"。
	shift
	sh "$OC_BACKUP" restore "$@" --dry-run
}

cmd_backup_delete() {
	shift
	require_safe
	need_lock
	sh "$OC_BACKUP" delete "$@"
}

# ---------------------------------------------------------------- 删除密码
# 删除备份（本地 / 云端）的二次确认。**只在这一层做校验是不够的** ——
# 真正的强制点在 LuCI 控制器（api_backup_delete / api_cloud_rm），
# 这里提供的是同一套判据的实现，让 SSH 里也能设 / 验 / 清。
#
# 口令一律从 stdin 读：argv 在 /proc/<pid>/cmdline 里全局可读。
# 与 cloud.sh 的 set-pass 同一口径（tr -d '\r' 兼容 CRLF，命令替换去掉行尾换行）。

delpass_validate() {
	# delpass_validate <pass> -> 0 合法 / 1 不合法（原因写进 DELPASS_ERR）
	local pass="${1:-}"
	DELPASS_ERR=""
	if [ ${#pass} -lt 6 ] || [ ${#pass} -gt 128 ]; then
		DELPASS_ERR="删除密码长度必须为 6-128 个字符"
		return 1
	fi
	case "$pass" in
		*[[:cntrl:]]*) DELPASS_ERR="删除密码不能包含换行或控制字符"; return 1 ;;
	esac
	case "$pass" in
		*[![:space:]]*) ;;
		*) DELPASS_ERR="删除密码不能全是空格"; return 1 ;;
	esac
	return 0
}

cmd_delpass_status() {
	local set=false
	oc_delpass_present && set=true
	printf '{"ok":true,"set":%s}
' "$set"
}

cmd_delpass_set() {
	local pass
	pass="$(tr -d '\r')"
	delpass_validate "$pass" || {
		printf '{"ok":false,"error":"%s"}
' "$(oc_json_str "$DELPASS_ERR")"
		exit 1
	}
	if ! oc_delpass_set "$pass"; then
		printf '{"ok":false,"error":"无法保存删除密码（目录不可写或权限不足）"}
'
		exit 1
	fi
	printf '{"ok":true}
'
}

cmd_delpass_verify() {
	local pass
	pass="$(tr -d '\r')"
	if ! oc_delpass_present; then
		printf '{"ok":false,"unset":true,"error":"尚未设置删除密码"}
'
		exit 1
	fi
	if ! oc_delpass_verify "$pass"; then
		# 失败后固定延迟 1 秒：这个接口能被脚本反复调用，而 6 位口令的
		# 搜索空间不大。1 秒/次把它从"秒级爆破"压到"小时级"，代价是
		# 用户输错时多等 1 秒。
		sleep 1 2>/dev/null || true
		printf '{"ok":false,"error":"删除密码不正确"}
'
		exit 1
	fi
	printf '{"ok":true}
'
}

cmd_delpass_clear() {
	# 清除也要验旧密码：否则谁打开页面都能先把保护关掉再删。
	local pass
	pass="$(tr -d '\r')"
	if ! oc_delpass_present; then
		printf '{"ok":true}
'
		return 0
	fi
	if ! oc_delpass_verify "$pass"; then
		sleep 1 2>/dev/null || true
		printf '{"ok":false,"error":"删除密码不正确"}
'
		exit 1
	fi
	oc_delpass_clear || {
		printf '{"ok":false,"error":"无法清除删除密码"}
'
		exit 1
	}
	printf '{"ok":true}
'
}

cmd_backup_log() {
	# 备份审计日志（只读）：输出 JSON 数组，按时间正序（最早的在前）。
	# 用法 backup-log [N]：N 默认 50、上限 500，0 与非数字一律按 50。
	# 日志由 backup.sh 的 oc_bklog() 写入，每行格式：
	#   YYYY-MM-DD HH:MM:SS <ACTION> <RESULT> <detail>
	# 只读，不取锁；文件不存在或为空时输出 []。
	local n="${2:-}" line t rest action result detail first=1

	case "$n" in ''|*[!0-9]*) n=50 ;; esac
	# busybox 的 test 对超长整数会溢出（参见 lib.sh 的 oc_safe_port），
	# 先按长度截断再做数值比较。
	[ ${#n} -le 5 ] || n=500
	[ "$n" -gt 500 ] 2>/dev/null && n=500
	[ "$n" -gt 0 ] 2>/dev/null || n=50

	if [ ! -f "$OC_BKUPLOG" ] || [ ! -s "$OC_BKUPLOG" ]; then
		printf '[]\n'
		return 0
	fi

	printf '['
	# 先 tail 取最后 N 条，再按原顺序解析 —— 输出即为时间正序，前端可直接顺序渲染。
	tail -n "$n" "$OC_BKUPLOG" 2>/dev/null | while IFS= read -r line; do
		# 时间戳必须符合固定宽度，否则视为格式不符，静默跳过
		case "$line" in
			[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\ *) ;;
			*) continue ;;
		esac
		# time 固定 19 字符：用参数展开截取。不能用 cut -d' ' 拼 ——
		# date 与 action 之间只有一个空格，按空格切会少一个字段。
		t="${line%"${line#???????????????????}"}"
		rest="${line#???????????????????}"	# 第 20 字符起，必须是空格
		case "$rest" in
			' '*) rest="${rest# }" ;;
			*) continue ;;
		esac
		# 第一个词是 action
		case "$rest" in
			*' '*) action="${rest%% *}"; rest="${rest#* }" ;;
			*) continue ;;
		esac
		# 第二个词是 result，其余全部是 detail（保留其内部空格）
		case "$rest" in
			*' '*) result="${rest%% *}"; detail="${rest#* }" ;;
			*)     result="$rest"; detail="" ;;
		esac
		[ -n "$action" ] && [ -n "$result" ] || continue
		[ "$first" = "1" ] || printf ','
		first=0
		printf '{"time":"%s","action":"%s","result":"%s","detail":"%s"}' \
			"$(oc_json_str "$t")" "$(oc_json_str "$action")" \
			"$(oc_json_str "$result")" "$(oc_json_str "$detail")"
	done
	printf ']\n'
}

cmd_restore() {
	# 还原：会先做一次安全快照，再停网关、替换数据、重启
	shift
	require_safe
	need_lock
	sh "$OC_BACKUP" restore "$@"
}

# ---------------------------------------------------------------- cloud
# 云备份的实现在 cloud.sh 里；这里只做透传，不复制任何业务逻辑。
# cloud.sh 自己保证 stdout 只有一行 JSON、日志走 stderr / $OC_TASKLOG，
# 所以这里不需要（也不能）再包一层 JSON。
#   cloud <动作>       动作见 usage（status / upload / schedule-apply / backup-run ...）
#   cloud-status       便捷入口：等价于 cloud status
# backup-run 由 cron 调用，自己取锁；schedule-* 只改 crontab，不需要安装目录守卫。
cmd_cloud() {
	shift
	sh "$OC_CLOUD" "$@"
}

cmd_cloud_status() {
	sh "$OC_CLOUD" status
}

# ---------------------------------------------------------------- export
# 诊断导出：把排查问题需要的日志 / 系统信息 / 配置打成一个 tar.gz。
#
# 只读操作，不取锁。stdout 只允许一行 JSON（cmd_export 末尾），
# 所有进度与告警一律走 stderr —— lib.sh 的 oc_info() 是写 stdout 的，
# 在这条路径上用一次就会把 JSON 契约破坏掉。
#
# 脱敏是本功能的核心。除了对 openclaw.json / .env / uci show 做结构化脱敏，
# 还会把提取到的真实密钥值对日志、doctor 输出再做一次全文替换：日志里回显的
# token、doctor 打印的配置摘要、进程列表里的 argv 都属于同一批秘密。
export_note() { printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

export_fail() {
	printf '{"ok":false,"error":"%s"}\n' "$(oc_json_str "${1:-unknown error}")"
	return 1
}

export_timeout() {
	# export_timeout <seconds> <cmd...>
	# 实现已提升到 lib.sh 的 oc_timeout()（带 command -v timeout 检查）；
	# 这里保留函数名，避免改动 cmd_export 里既有的调用点。
	oc_timeout "$@"
}

export_stage_cleanup() {
	# 只删自己建的暂存目录：先删文件再自底向上 rmdir（不新增递归强制删除）
	if [ -n "${EXPORT_STAGE:-}" ] && [ -d "$EXPORT_STAGE" ]; then
		find "$EXPORT_STAGE" -type f -exec rm -f {} \; 2>/dev/null
		find "$EXPORT_STAGE" -depth -type d -exec rmdir {} \; 2>/dev/null
	fi
	EXPORT_STAGE=""
	[ -n "${EXPORT_SECRETS:-}" ] && rm -f "$EXPORT_SECRETS" "$EXPORT_SECRETS.uniq" 2>/dev/null
	[ -n "${EXPORT_TMPERR:-}" ] && rm -f "$EXPORT_TMPERR" 2>/dev/null
	EXPORT_SECRETS=""
	EXPORT_TMPERR=""
	return 0
}

export_redact_env() {
	# export_redact_env <src> <dst> <secrets>
	#
	# 逐行只输出 NAME=***：
	#   * 注释行 / 空行直接丢弃 —— 注释里同样可能贴过密钥
	#   * 只按第一个 = 切分，值里再出现 = 不影响变量名
	#   * export NAME=... / CRLF / 带引号的值都能处理
	#   * 变量名不合法的行一律丢弃，绝不原样输出
	# 同时把"名字看起来是密钥"的真实值记到密钥表，供后续全文脱敏使用。
	local src="$1" dst="$2" sec="$3"
	if [ ! -f "$src" ]; then
		: >"$dst"
		return 0
	fi
	awk -v sec="$sec" -v sq="'" '
		function add(name, v) {
			gsub(/^[ \t]+/, "", v); gsub(/[ \t]+$/, "", v)
			if (length(v) < 6) return
			# 只收集密钥类变量：把 BASE_URL 之类也当密钥全文替换会毁掉诊断信息
			if (toupper(name) ~ /(KEY|TOKEN|SECRET|PASSWORD|PASSWD|AUTH|CREDENTIAL)/)
				print v >> sec
		}
		{
			line = $0
			sub(/\r$/, "", line)
			if (line ~ /^[ \t]*$/) next
			if (line ~ /^[ \t]*#/) next
			rest = line
			sub(/^[ \t]+/, "", rest)
			prefix = ""
			if (rest ~ /^export[ \t]+/) {
				prefix = "export "
				sub(/^export[ \t]+/, "", rest)
			}
			eq = index(rest, "=")
			if (eq <= 1) next
			name = substr(rest, 1, eq - 1)
			gsub(/[ \t]+$/, "", name)
			if (name !~ /^[A-Za-z_][A-Za-z0-9_]*$/) next
			v = substr(rest, eq + 1)
			c1 = substr(v, 1, 1); c2 = substr(v, length(v), 1)
			if (length(v) >= 2 && ((c1 == "\"" && c2 == "\"") || (c1 == sq && c2 == sq)))
				v = substr(v, 2, length(v) - 2)
			add(name, v)
			print prefix name "=***"
		}
	' "$src" >"$dst"
}

export_redact_json() {
	# export_redact_json <src> <dst> <secrets>
	#
	# 逐行重写 "key": "value" 形式的键值对。键名归一化（小写、去掉 _ -）后
	# 命中敏感词才替换，所以 "mode": "token" 不会被误伤，而 apiKey / api_key /
	# authToken / refresh_token / clientSecret 都能覆盖。
	# jsonfilter 只能查询不能改写，sed 在 BRE 下做不了大小写不敏感的键名匹配；
	# 这里用 busybox 自带的 awk，没有引入新依赖。
	local src="$1" dst="$2" sec="$3"
	if [ ! -f "$src" ]; then
		return 1
	fi
	awk -v sec="$sec" '
		function sensitive(k,   x) {
			x = tolower(k)
			gsub(/[_-]/, "", x)
			if (x == "key" || x == "apikey" || x == "token" || x == "secret" ||
			    x == "password" || x == "passwd" || x == "authorization" ||
			    x == "credential" || x == "credentials" || x == "privatekey" ||
			    x == "accesskey" || x == "secretkey" || x == "bearer" ||
			    x ~ /token$/ || x ~ /secret$/ || x ~ /apikey$/ ||
			    x ~ /password$/ || x ~ /credential$/)
				return 1
			return 0
		}
		function add(v) {
			if (length(v) >= 6) print v >> sec
		}
		{
			line = $0
			out = ""
			while (match(line, /"[^"]*"[ \t]*:[ \t]*"[^"]*"/)) {
				pair = substr(line, RSTART, RLENGTH)
				out = out substr(line, 1, RSTART - 1)
				line = substr(line, RSTART + RLENGTH)
				c = index(pair, ":")
				key = substr(pair, 1, c - 1)
				val = substr(pair, c + 1)
				kk = key; gsub(/^[ \t]*"/, "", kk); gsub(/"[ \t]*$/, "", kk)
				vv = val; gsub(/^[ \t]*"/, "", vv); gsub(/"[ \t]*$/, "", vv)
				if (sensitive(kk)) {
					add(vv)
					out = out key ": \"***\""
				} else {
					out = out pair
				}
			}
			print out line
		}
	' "$src" >"$dst"
}

export_redact_uci() {
	# export_redact_uci <dst> <secrets>   (uci show 的输出从 stdin 读)
	# 只替换 option 名命中敏感词的值；其余行原样保留。
	local dst="$1" sec="$2"
	awk -v sec="$sec" -v sq="'" '
		function sensitive(k,   x) {
			x = tolower(k)
			gsub(/[_-]/, "", x)
			if (x == "key" || x == "apikey" || x == "token" || x == "secret" ||
			    x == "password" || x == "passwd" || x == "authorization" ||
			    x == "credential" || x == "credentials" || x == "privatekey" ||
			    x == "accesskey" || x == "secretkey" || x == "bearer" ||
			    x ~ /token$/ || x ~ /secret$/ || x ~ /apikey$/ ||
			    x ~ /password$/ || x ~ /credential$/)
				return 1
			return 0
		}
		function add(v) {
			if (length(v) >= 6) print v >> sec
		}
		{
			line = $0
			eq = index(line, "=")
			if (eq > 0) {
				left = substr(line, 1, eq - 1)
				val = substr(line, eq + 1)
				k = left
				sub(/^.*\./, "", k)
				v = val
				if (length(v) >= 2 && substr(v, 1, 1) == sq && substr(v, length(v), 1) == sq)
					v = substr(v, 2, length(v) - 2)
				if (sensitive(k)) {
					add(v)
					print left "=" sq "***" sq
					next
				}
			}
			print line
		}
	' >"$dst"
}

export_scrub_file() {
	# export_scrub_file <file> <secrets>
	# 用真实密钥值做全文替换（长值优先），再兜底常见密钥形态与 URL 凭据。
	local f="$1" sec="$2" tmp
	[ -f "$f" ] || return 0
	tmp="$f.scrub.$$"
	awk -v secfile="$sec" '
		BEGIN {
			n = 0
			if (secfile != "") {
				while ((getline v < secfile) > 0) {
					if (length(v) >= 6) { n++; s[n] = v }
				}
				close(secfile)
			}
			for (i = 1; i <= n; i++)
				for (j = i + 1; j <= n; j++)
					if (length(s[j]) > length(s[i])) { t = s[i]; s[i] = s[j]; s[j] = t }
		}
		{
			line = $0
			for (i = 1; i <= n; i++) {
				v = s[i]
				p = index(line, v)
				while (p > 0) {
					line = substr(line, 1, p - 1) "***" substr(line, p + length(v))
					p = index(line, v)
				}
			}
			while (match(line, /sk-[A-Za-z0-9_-]+/)) {
				if (RLENGTH < 12) break
				line = substr(line, 1, RSTART - 1) "sk-***" substr(line, RSTART + RLENGTH)
			}
			while (match(line, /[Bb]earer[ \t]+[A-Za-z0-9._~+\/-]+/)) {
				if (RLENGTH < 20) break
				line = substr(line, 1, RSTART - 1) "Bearer ***" substr(line, RSTART + RLENGTH)
			}
			gsub(/\/\/[^\/@ \t]+:[^\/@ \t]+@/, "//***@", line)
			print line
		}
	' "$f" >"$tmp" 2>/dev/null && mv "$tmp" "$f"
	return 0
}

export_verify_stage() {
	# export_verify_stage <stage> <secrets>
	# 打包前自证：拿真实密钥值反向扫描暂存区，任何一个还能匹配到就中止。
	# 另外单独校验 .env 输出只剩 NAME=***。
	local stage="$1" sec="$2" v n=0 leak=0
	if [ -f "$stage/config/env.txt" ]; then
		if ! awk 'length($0) > 0 && $0 !~ /^(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*=\*\*\*$/ { bad = 1 } END { exit bad ? 1 : 0 }' "$stage/config/env.txt"; then
			export_note "脱敏自检失败：config/env.txt 中存在未脱敏的行"
			return 1
		fi
	fi
	[ -f "$sec" ] || return 0
	sort -u "$sec" >"$sec.uniq" 2>/dev/null || cp "$sec" "$sec.uniq" 2>/dev/null || return 1
	while IFS= read -r v; do
		[ -n "$v" ] || continue
		[ "${#v}" -ge 6 ] || continue
		n=$((n + 1))
		if grep -rFq -e "$v" "$stage" 2>/dev/null; then
			leak=$((leak + 1))
			export_note "脱敏自检：打包内容中仍能匹配到第 $n 个密钥值"
		fi
	done <"$sec.uniq"
	rm -f "$sec.uniq" 2>/dev/null
	if [ "$leak" -ne 0 ]; then
		return 1
	fi
	export_note "脱敏自检通过：$n 个已知密钥值均未出现在打包内容中"
	return 0
}

cmd_export() {
	# export [输出路径]
	local out ts stage outdir sec terr size mode
	local _gw_n _gwf _gwname _gw_list _core_found _c
	local base state ocdir home envf envf2 f

	shift
	if [ "$#" -gt 1 ]; then
		export_fail "用法：openclaw.sh export [输出路径]"
		return 1
	fi
	out="${1:-}"
	case "$out" in
		-*) export_fail "未知参数：$out"; return 1 ;;
	esac
	if [ -z "$out" ]; then
		ts="$(date +%Y%m%d-%H%M%S)"
		out="/tmp/luci-app-openclaw-diag-${ts}.tar.gz"
	fi
	case "$out" in
		/*) ;;
		*) out="$(pwd)/$out" ;;
	esac
	case "$out" in
		*/) export_fail "输出路径不能是目录：$out"; return 1 ;;
	esac
	# 不跟随符号链接、不覆盖已有文件：tar 以 root 打开目标，预置的链接
	# 会把归档写到任意位置。
	if [ -e "$out" ] || [ -L "$out" ]; then
		export_fail "输出文件已存在：$out"
		return 1
	fi
	outdir="$(dirname "$out")"
	if [ ! -d "$outdir" ]; then
		export_fail "输出目录不存在：$outdir"
		return 1
	fi
	if [ ! -w "$outdir" ]; then
		export_fail "输出目录不可写：$outdir"
		return 1
	fi
	command -v tar >/dev/null 2>&1 || { export_fail "缺少 tar，无法打包"; return 1; }

	umask 077

	base="$(oc_base_dir)"
	state="$(oc_state_dir)"
	ocdir="$(oc_oc_dir)"
	home="$(oc_home_dir)"

	# 暂存目录放在输出文件同目录：避免把大日志先复制进 /tmp（tmpfs）吃内存，
	# 也保证 tar 的目标与暂存处于同一个文件系统。
	stage="$outdir/.openclaw-diag.$$"
	EXPORT_STAGE="$stage"
	trap 'export_stage_cleanup' EXIT
	trap 'export_stage_cleanup; exit 130' INT TERM HUP
	if ! mkdir -m 700 "$stage" 2>/dev/null; then
		EXPORT_STAGE=""
		export_fail "无法创建暂存目录：$stage"
		return 1
	fi
	if ! mkdir -p "$stage/logs" "$stage/system" "$stage/config" 2>/dev/null; then
		export_stage_cleanup
		export_fail "无法创建暂存子目录"
		return 1
	fi

	# 密钥表：只在本进程内使用，放在私有 rundir（700），不参与打包。
	sec="$OC_RUNDIR/diag-secrets.$$"
	EXPORT_SECRETS="$sec"
	if ! : >"$sec" 2>/dev/null; then
		sec="$stage/.secrets"
		EXPORT_SECRETS="$sec"
		: >"$sec" 2>/dev/null || true
	fi
	chmod 600 "$sec" 2>/dev/null

	export_note "收集元信息与配置"
	{
		printf 'created=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
		printf 'plugin=luci-app-openclaw\n'
		printf 'hostname=%s\n' "$(uname -n 2>/dev/null)"
		printf 'system=%s\n' "$(oc_sys_version 2>/dev/null)"
		printf 'arch=%s\n' "$(oc_arch 2>/dev/null)"
		printf 'base_dir=%s\n' "$base"
		printf 'openclaw_dir=%s\n' "$ocdir"
		printf 'state_dir=%s\n' "$state"
		printf 'log_file=%s\n' "$OC_LOGFILE"
		printf 'task_log=%s\n' "$OC_TASKLOG"
		printf 'install_log=%s\n' "$OC_INSTALLLOG"
	} >"$stage/meta.txt"

	# uci：完整输出，按 option 名脱敏
	if command -v uci >/dev/null 2>&1; then
		uci show openclaw 2>/dev/null | export_redact_uci "$stage/config/uci-show.txt" "$sec"
	else
		printf '# uci 不可用\n' >"$stage/config/uci-show.txt"
	fi

	# openclaw.json
	if [ -f "$(oc_conf)" ]; then
		if ! export_redact_json "$(oc_conf)" "$stage/config/openclaw.json" "$sec"; then
			printf '# 读取 %s 失败\n' "$(oc_conf)" >"$stage/config/openclaw.json"
		fi
	else
		printf '# 不存在：%s\n' "$(oc_conf)" >"$stage/config/openclaw.json"
	fi

	# .env：models.sh 写的是 $HOME/.openclaw/.env（HOME=oc_home_dir），
	# lib.sh 的 oc_env_file 用的是 $(oc_data_dir)/.env。state_dir 被覆盖时
	# 两者不是同一个文件，所以两个位置都收，绝不漏掉真正的那份。
	envf="$(oc_data_dir)/.env"
	export_redact_env "$envf" "$stage/config/env.txt" "$sec"
	envf2="$home/.openclaw/.env"
	if [ "$envf2" != "$envf" ] && [ -f "$envf2" ]; then
		export_redact_env "$envf2" "$stage/config/env-home.txt" "$sec"
	fi

	export_note "收集日志"
	if [ -f "$OC_LOGFILE" ]; then
		cat "$OC_LOGFILE" >"$stage/logs/openclaw.log" 2>/dev/null || : >"$stage/logs/openclaw.log"
	else
		printf '# 不存在：%s\n' "$OC_LOGFILE" >"$stage/logs/openclaw.log"
	fi
	if [ -f "$OC_TASKLOG" ]; then
		cat "$OC_TASKLOG" >"$stage/logs/openclaw-task.log" 2>/dev/null || : >"$stage/logs/openclaw-task.log"
	else
		printf '# 不存在：%s\n' "$OC_TASKLOG" >"$stage/logs/openclaw-task.log"
	fi
	if [ -f "$OC_INSTALLLOG" ]; then
		cat "$OC_INSTALLLOG" >"$stage/logs/openclaw-install.log" 2>/dev/null || : >"$stage/logs/openclaw-install.log"
	fi

	# 网关自己的日志：这是排查崩溃/启动失败唯一有用的那份。
	# /var/log 下那三个是管理脚本写的动作记录，网关从不写它们。
	export_note "收集网关日志"
	# 取**最新**的三份，不是"字典序前三份"：日志文件名带日期，字典序恰好
	# 等于时间序，直接 break 会拿到最旧的三份 —— 排查崩溃时最没用的就是它们。
	# 用 oc_mtime 排序（stat -c %Y，GNU 与 busybox 通用）。
	_gw_n=0
	_gw_list="$(for _gwf in "$base"/tmp/openclaw-*/openclaw-*.log; do
		[ -f "$_gwf" ] || continue
		printf '%s\t%s\n' "$(oc_mtime "$_gwf")" "$_gwf"
	done | sort -rn | head -n 3 | cut -f2-)"
	if [ -n "$_gw_list" ]; then
		while IFS= read -r _gwf; do
			[ -n "$_gwf" ] || continue
			_gw_n=$((_gw_n + 1))
			# 每份只取尾部 2000 行：日志可能几十 MB，整份打进诊断包既慢又没人看完。
			_gwname="$(basename "$(dirname "$_gwf")")-$(basename "$_gwf")"
			tail -n 2000 "$_gwf" 2>/dev/null >"$stage/logs/gw-$_gwname" \
				|| : >"$stage/logs/gw-$_gwname"
		done <<EOF
$_gw_list
EOF
	fi
	if [ "$_gw_n" -eq 0 ]; then
		printf '# 未找到网关日志：%s/tmp/openclaw-*/openclaw-*.log\n' "$base" \
			>"$stage/logs/gw-NOTFOUND.txt"
	fi

	# 崩溃现场：段错误查不下去就是因为这里从来没被收集过。
	# dmesg 里有 "segfault at ... ip=..." 那一行（内核打的，唯一能定位到
	# 具体指令的证据）；core_pattern 决定 core 落到哪。
	export_note "收集崩溃现场"
	{
		printf '=== dmesg 相关行 ===\n'
		if command -v dmesg >/dev/null 2>&1; then
			dmesg 2>/dev/null | grep -iE 'segfault|openclaw|oom|killed process|out of memory' \
				| tail -n 80 || printf '(无匹配)\n'
		else
			printf '(dmesg 不可用)\n'
		fi
		printf '\n=== /proc/sys/kernel/core_pattern ===\n'
		cat /proc/sys/kernel/core_pattern 2>/dev/null || printf '(读不到)\n'
		printf '\n=== ulimit -c ===\n'
		ulimit -c 2>/dev/null || printf '(未知)\n'
	} >"$stage/system/crash.txt" 2>&1

	# 已有的 core 文件：只登记路径与大小，不打包（几十到几百 MB）。
	{
		printf '=== core 文件 ===\n'
		_core_found=0
		for _c in "$base"/logs/core.* "$base"/logs/core-* /tmp/core.*; do
			[ -f "$_c" ] || continue
			_core_found=1
			printf '%s  %s bytes  %s\n' "$_c" \
				"$(wc -c <"$_c" 2>/dev/null | tr -d ' ')" \
				"$(date -r "$_c" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '?')"
		done
		[ "$_core_found" = "0" ] && printf '(没有 core 文件。若服务在闪退，请到设置页把「崩溃转储」打开后重现一次)\n'
	} >"$stage/system/core-files.txt" 2>&1

	export_note "收集系统信息"
	uname -a >"$stage/system/uname.txt" 2>&1 || true
	df -h >"$stage/system/df.txt" 2>&1 || true
	if command -v free >/dev/null 2>&1; then
		free >"$stage/system/free.txt" 2>&1 || true
	else
		printf '(free 不可用)\n' >"$stage/system/free.txt"
	fi
	if [ -r /proc/mounts ]; then
		# 用 index() 做字面匹配：base_dir 里出现正则元字符时不会失效。
		# 长度为 1 或 "/" 的路径不参与，否则会把所有挂载都打进来。
		awk -v a="$base" -v b="$state" -v c="$ocdir" -v d="$home" '
			{
				hit = 0
				if (length(a) > 1 && index($0, a)) hit = 1
				if (!hit && length(b) > 1 && index($0, b)) hit = 1
				if (!hit && length(c) > 1 && index($0, c)) hit = 1
				if (!hit && length(d) > 1 && index($0, d)) hit = 1
				if (!hit && index(tolower($0), "openclaw")) hit = 1
				if (hit) print
			}' /proc/mounts >"$stage/system/mounts.txt" 2>/dev/null || true
	else
		printf '(/proc/mounts 不可用)\n' >"$stage/system/mounts.txt"
	fi
	{
		printf 'openclaw --version:\n'
		if installed; then
			( HOME="$home" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				export_timeout 30 "$(oc_oc_bin)" --version 2>&1 | head -n 5 )
		else
			printf '(未安装)\n'
		fi
		printf '\nnode -v:\n'
		if [ -x "$(oc_node_bin)" ]; then
			export_timeout 15 "$(oc_node_bin)" -v 2>&1
		elif command -v node >/dev/null 2>&1; then
			export_timeout 15 node -v 2>&1
		else
			printf '(未找到 node)\n'
		fi
	} >"$stage/system/versions.txt" 2>&1
	{
		if ps w >/dev/null 2>&1; then ps w 2>/dev/null; else ps 2>/dev/null; fi
	} | awk 'NR == 1 || index(tolower($0), "openclaw")' >"$stage/system/processes.txt" 2>/dev/null || true

	export_note "运行 doctor（timeout 120s，失败不影响打包）"
	{
		if installed; then
			( HOME="$home" PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
				oc_as_user_timeout 120 env HOME="$(oc_home_dir)" TMPDIR="$(oc_base_dir)/tmp" \
					PATH="$(oc_node_dir)/bin:$(oc_oc_dir)/bin:$PATH" \
					"$(oc_oc_bin)" doctor 2>&1 )
		else
			printf '(openclaw 未安装，跳过 doctor)\n'
		fi
	} >"$stage/doctor.txt" 2>&1 || true

	# 值级二次脱敏：日志/doctor/uci/进程列表里回显的密钥一并清掉
	export_note "脱敏与自检"
	for f in "$stage/logs/openclaw.log" "$stage/logs/openclaw-task.log" \
		"$stage/logs/openclaw-install.log" "$stage/config/openclaw.json" \
		"$stage/config/uci-show.txt" "$stage/doctor.txt" "$stage/meta.txt" \
		"$stage/system/uname.txt" "$stage/system/df.txt" "$stage/system/free.txt" \
		"$stage/system/mounts.txt" "$stage/system/versions.txt" \
		"$stage/system/processes.txt"; do
		export_scrub_file "$f" "$sec"
	done

	if ! export_verify_stage "$stage" "$sec"; then
		export_stage_cleanup
		export_fail "脱敏自检失败：检测到明文密钥，已中止导出"
		return 1
	fi
	# 密钥表绝不能进归档（正常情况下它在 rundir，这里兜底）
	rm -f "$stage/.secrets" 2>/dev/null

	EXPORT_TMPERR="$OC_RUNDIR/diag-tar.$$.err"
	if ! tar -czf "$out" -C "$stage" . 2>"$EXPORT_TMPERR"; then
		terr="$(head -n 1 "$EXPORT_TMPERR" 2>/dev/null)"
		export_stage_cleanup
		rm -f "$out" 2>/dev/null
		export_fail "打包失败：${terr:-tar 返回非 0}"
		return 1
	fi

	chmod 600 "$out" 2>/dev/null
	mode="$(stat -c %a "$out" 2>/dev/null)"
	case "$mode" in
		600|400) ;;
		'')  export_note "警告：无法确认归档权限，请手动执行 chmod 600 $out" ;;
		*)   export_note "警告：归档权限为 $mode（期望 600），请手动执行 chmod 600 $out" ;;
	esac
	size="$(wc -c <"$out" 2>/dev/null | tr -d ' ')"
	case "$size" in ''|*[!0-9]*) size=0 ;; esac

	export_stage_cleanup
	printf '{"ok":true,"path":"%s","size":%s}\n' "$(oc_json_str "$out")" "$size"
	return 0
}

case "${1:-}" in
	status)        cmd_status ;;
	start)         cmd_start ;;
	stop)          cmd_stop ;;
	restart)       cmd_restart ;;
	install)       cmd_install "$@" ;;
	install-bg)    cmd_install_bg "$@" ;;
	install-status) cmd_install_status ;;
	update)        cmd_update "$@" ;;
	uninstall)     cmd_uninstall ;;
	info)          cmd_info ;;
	versions)      cmd_versions ;;
	check)         shift; sh "$OC_VER" check "$@" ;;
	log)           cmd_log "$@" ;;
	tasklog)       cmd_tasklog "$@" ;;
	unlock)        cmd_unlock ;;
	doctor)        cmd_doctor "$@" ;;
	fix)           cmd_repair "$@" ;;
	repair)        cmd_repair "$@" ;;
	diag-run)      cmd_diag_run "$@" ;;
	diag-poll)     cmd_diag_poll "$@" ;;
	backup)        cmd_backup "$@" ;;
	backups)       cmd_backups ;;
	backup-verify) cmd_backup_verify "$@" ;;
	backup-dryrun) cmd_backup_dryrun "$@" ;;
	backup-delete) cmd_backup_delete "$@" ;;
	backup-log)    cmd_backup_log "$@" ;;
	delpass-status) cmd_delpass_status ;;
	delpass-set)    cmd_delpass_set ;;
	delpass-verify) cmd_delpass_verify ;;
	delpass-clear)  cmd_delpass_clear ;;
	backup-path)   sh "$OC_BACKUP" path ;;
	restore)       cmd_restore "$@" ;;
	cloud)         cmd_cloud "$@" ;;
	cloud-status)  cmd_cloud_status ;;
	export)        cmd_export "$@" ;;
	run)           cmd_run "$@" ;;
	mounts)        cmd_mounts ;;
	snapshot)      cmd_snapshot "$@" ;;
	diag-export)   cmd_diag_export "$@" ;;
	node-existing) cmd_node_existing ;;
	devices-pending) cmd_devices_pending ;;
	devices-approve) cmd_devices_approve "$@" ;;
	save)          cmd_save "$@" ;;
	port)          get_port; printf '\n' ;;
	token)         get_token; printf '\n' ;;
	token-reset)
		# 会改动安装目录下的文件，先过路径安全校验（与其它写操作一致）。
		require_safe
		# 换一个新的网关密钥并打印它。失败必须非 0 退出：控制器 run_capture 把
		# 标准错误并进了输出，返回 0 的话错误文案会被当成密钥回给前端。
		if oc_gwtoken_rotate; then
			get_token; printf '\n'
		else
			oc_err "${OC_GWTOKEN_ERR:-更换网关密钥失败}"
			exit 1
		fi ;;
	models)        shift; sh "$OC_MODELS" "$@" ;;
	channels)      shift; sh "$OC_CHANNELS" "$@" ;;
	selfheal-schema) cmd_selfheal_schema ;;
	*)
		cat <<EOF
openclaw - OpenClaw Launcher (OpenWrt)

Usage: openclaw.sh <command> [options]

  install [--oc-version <v|latest|extended-stable|beta>]
          [--node-version <vX.Y.Z|auto|system>] [--base-dir <dir>]
          [--openclaw-dir <dir>] [--node-mode <private|global>] [--no-start]
          --openclaw-dir relocates the program itself (default <base-dir>/openclaw)
          --node-mode global installs Node.js into /usr/lib/nodejs and links it
          into /usr/bin (system-wide, default); private keeps it under <base-dir>
  install-bg ...            same, detached; poll with install-status
  install-status            {"state":"running|done|failed|lost","rc":..,"log":..,"msg":..,"done_at":..}
  update  [install options] reinstall / upgrade OpenClaw
  uninstall                 remove runtimes, keep config data
  start | stop | restart
  status                    "" | stopped | running
  port | token
  info                      full JSON status
  versions                  online version lists (OpenClaw + Node.js)
  check <oc-ver> <node-ver> verify node satisfies openclaw engines.node
  save --port 18789 --bind lan --base-dir /mnt/data/OpenClaw
       [--openclaw-dir /mnt/nvme0n1-3/OpenClaw]   (empty resets to <base>/openclaw)
  models presets|models <p>|discover <p>|apply <p> <key> [model] [base]|current
  channels weixin install|weixin login|list
  run <openclaw args...>    e.g. run plugins list
  doctor [--fix]            run openclaw doctor; --fix also repairs
  repair [--json] [--no-restart]  one click repair
  diag-run <doctor|doctor-fix|repair>   start a diagnostic in the background
  diag-poll <name>          {"done":bool,"rc":..,"output":".."}  (for LuCI)
  backup [--name <n>] [--no-workspace]   create a backup of config + data
  backups                   JSON array of existing backups
  backup-verify <file>      validate an archive WITHOUT restoring it
  backup-dryrun <file>      rehearse a restore (extract + check, touch nothing)
  backup-delete <file>      delete one backup
  delpass-status            whether a delete password is set
  delpass-set               set the delete password (reads stdin)
  delpass-verify            verify the delete password (reads stdin)
  delpass-clear             clear it, requires the current one (stdin)
  backup-log [n]            JSON array of backup audit records (oldest first,
                            default 50, max 500)
  backup-path               print the backup directory
  restore <file> [--no-safety]   validate, snapshot, then restore
  cloud <status|install-cli|login-url|login-code|logout|upload|ls|download|rm|
         schedule-status|schedule-apply|schedule-clear|backup-run>
                           百度网盘云备份（后端透传，stdout 为单行 JSON）。
                           schedule-apply 按 UCI 的 cloud_* 写入 crontab 的
                           openclaw-cloud 行；backup-run 是 cron 入口，自己取锁
                           并写 $OC_TASKLOG，失败时同样 exit 0
  cloud-status              等价于 cloud status
  log [n] | tasklog [n]
  unlock                    clear a stale operation lock (refuses while the
                            lock holder is still running; JSON on stdout)
  export [path]             diagnostic bundle: full logs + system info + redacted
                            openclaw.json / .env / uci (default
                            /tmp/luci-app-openclaw-diag-<ts>.tar.gz, mode 600)
  snapshot [lines]          one-shot read-only JSON: status + log tails + crash info
                            (for agents / automation; `info` is the light one)
  diag-export [--out DIR] [--lines N]
                            write snapshot.json + log tails + crash.txt into
                            <state_dir>/diagnostics/ so an agent reading the
                            OpenClaw data dir can see what is wrong (no new
                            permissions, no extra port)
  mounts                    candidate install targets with free space
  node-existing             JSON array of node runtimes already on this device
                            (path / version / source / usable; read-only, installs nothing)
  devices-pending           {"ok":true,"pending":[{id,label,role,requestedAt}]}
                            pending Control UI pairing requests (raw fallback when
                            the CLI output format is not recognised)
  devices-approve <id>      approve ONE pending device (no approve-all by design)

Safety: install/start/restart/update/uninstall/repair refuse to run when the
configured base_dir is a system path (/usr /etc /tmp /var /overlay /rom ...) or
when the gateway port is <= 1024. Mutating commands take a lock in the private
rundir ($OC_LOCK_DIR) so two clicks can never overlap.
EOF
		;;
esac
