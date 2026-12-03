#!/bin/sh
# openclaw - one click backup / restore
#
# 备份内容（只备份"不可再生"的部分）：
#   $BASE_DIR/home/.openclaw   配置、模型、渠道、会话、工作区数据
#   /etc/config/openclaw    UCI 设置
#
# 刻意不备份（体积大且可重新获取）：
#   $BASE_DIR/node  $BASE_DIR/openclaw  npm-cache  cache  logs
#
# ⚠️ 备份里含 API Key（.env / openclaw.json），所以归档一律 600，
#    并且在 UI 上明确提示"不要外传"。
#
# 用法：
#   backup.sh create [--name <n>] [--no-workspace]
#   backup.sh list
#   backup.sh verify <file>
#   backup.sh restore <file> [--no-safety]
#   backup.sh delete <file>
#   backup.sh path
#
# 所有输出均为单行 JSON（除 path）。
#
# 审计日志：每次 create / verify / restore / delete 的结果追加到
#   $OC_BKUPLOG（/var/log/openclaw-backup.log），格式：
#   YYYY-MM-DD HH:MM:SS <ACTION> <RESULT> <detail>
# 读取用 openclaw/cli.sh 的 backup-log [N] 子命令。

OC_LIB="/usr/libexec/openclaw/lib.sh"
[ -f "$OC_LIB" ] || OC_LIB="$(dirname "$0")/lib.sh"
. "$OC_LIB"

BACKUP_FORMAT=2
BACKUP_DIR_NAME="backups"

# 还原时允许的最大解压体积（防 zip bomb / 塞满磁盘）
# 解压体积上限：**不能写死**。真机事故：数据目录 3.3GB（agents 2.6GB +
# workspace 680MB），而这里写死 512MB —— 于是插件自己产出的备份，
# 自己的 verify/restore 全部拒绝（"归档解压体积超过 512MB 上限"）。
# 用户以为有备份，实际一个都恢复不了。
#
# 现在改成两条动态判据，保留"防 zip bomb / 防撑爆磁盘"的初衷：
#   1. 压缩比：解压体积 <= 归档大小 × RESTORE_RATIO_MAX（正常 tar.gz 约 2~6 倍）
#   2. 可用空间：解压体积 <= 目标盘可用空间的 80%
# 两者取较小值；RESTORE_MIN_MB 是压缩比判据的下限，避免小归档被过度限制。
RESTORE_RATIO_MAX=40
RESTORE_MIN_MB=1024

backup_dir() { printf '%s/%s' "$(oc_base_dir)" "$BACKUP_DIR_NAME"; }

jstr() { oc_json_str "${1:-}"; }

# 本脚本的 stdout 契约是"只有一行 JSON"。lib.sh 的 oc_info 是往 stdout 写的
# （它是给安装日志用的进度通道），在会输出 JSON 的命令里必须换成 stderr 版本，
# 否则一行进度就会把 JSON 破坏掉。
blog() { printf '%s [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

# ---------------------------------------------------------------- audit log
# 一行一条：YYYY-MM-DD HH:MM:SS <ACTION> <RESULT> <detail>
#   ACTION: CREATE / RESTORE / DELETE / VERIFY / PRUNE
#           （PRUNE 是保留字：轮转只做 mv，不删除归档，当前没有调用点）
#   RESULT: OK / FAIL
# detail 只放文件名、体积、重启状态这类信息，绝不放凭据。
#
# 写失败绝不能影响主流程：/var/log 在只读根文件系统上可能不可写，
# 所以整条链路以 2>/dev/null || true 收尾，函数恒定返回 0。
oc_bklog() {
	local action="$1" result="$2" detail="${3:-}" size
	case "$action" in
		CREATE|RESTORE|DELETE|VERIFY|PRUNE) ;;
		*) return 0 ;;
	esac
	case "$result" in
		OK|FAIL) ;;
		*) return 0 ;;
	esac
	# 日志按行解析：detail 里的换行/控制字符可以伪造出另一条记录，
	# 必须在写盘前全部剥掉（与 oc_json_str 的处理口径一致）。
	detail="$(printf '%s' "$detail" | tr -d '\000-\037\177')"
	[ -n "$detail" ] || detail="-"

	# 轮转：超过 512KB 就把当前文件改名保留一份，再重新开始。
	# 不用 rm、不用 logrotate：始终只留 .1 一份历史。
	if [ -f "$OC_BKUPLOG" ]; then
		size="$(wc -c <"$OC_BKUPLOG" 2>/dev/null | tr -d ' ')"
		case "$size" in ''|*[!0-9]*) size=0 ;; esac
		[ "$size" -le 524288 ] || mv -f "$OC_BKUPLOG" "$OC_BKUPLOG.1" 2>/dev/null || true
	fi

	printf '%s %s %s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
		"$action" "$result" "$detail" >>"$OC_BKUPLOG" 2>/dev/null || true
	return 0
}

# 当前动作的审计状态。失败记录集中在两个"出口"上，不在每个 if 分支里重复：
#   * die_json()        —— create/verify/restore/delete 的全部业务失败
#   * bk_require_dir()  —— oc_require_dir 的 exit 2（不经过 die_json）
#   * oc_restore_abort()—— INT/TERM/HUP 中断
# 成功路径在动作末尾显式调用一次 bk_finish_ok()。BK_DONE 保证每个动作
# 最多写一条记录（成功后再走到 die_json 也不会重复记 FAIL）。
BK_ACTION=""
BK_DETAIL=""
BK_DONE=0

bk_begin() { BK_ACTION="$1"; BK_DETAIL="${2:-}"; BK_DONE=0; }
bk_detail() { BK_DETAIL="${1:-}"; }

bk_finish_ok() {
	[ "$BK_DONE" = "1" ] && return 0
	[ -n "$BK_ACTION" ] || return 0
	BK_DONE=1
	oc_bklog "$BK_ACTION" OK "$BK_DETAIL"
}

bk_finish_fail() {
	[ "$BK_DONE" = "1" ] && return 0
	[ -n "$BK_ACTION" ] || return 0
	BK_DONE=1
	oc_bklog "$BK_ACTION" FAIL "$BK_DETAIL"
}

bk_size_h() {
	# bk_size_h <bytes> -> "12.3MB" / "512B"
	local b="${1:-0}"
	case "$b" in ''|*[!0-9]*) b=0 ;; esac
	awk -v b="$b" 'BEGIN {
		if (b >= 1048576) printf "%.1fMB", b / 1048576
		else printf "%dB", b
	}'
}

bk_require_dir() {
	# oc_require_dir 失败时直接 exit 2：既不输出 JSON，也不经过 die_json。
	# 放进子 shell 里跑，既保留原有的 stderr 文案与退出码，又能在退出前
	# 补一条 FAIL 审计记录。
	if ( oc_require_dir "${1:-}" ); then
		return 0
	fi
	BK_DETAIL="${BK_DETAIL:+$BK_DETAIL }安装目录不可用"
	bk_finish_fail
	exit 2
}

die_json() {
	# 所有业务失败的唯一出口：先把原因补进 detail，再记 FAIL。
	BK_DETAIL="${BK_DETAIL:+$BK_DETAIL }$1"
	bk_finish_fail
	printf '{"ok":false,"error":"%s"}\n' "$(jstr "$1")"
	exit 1
}

# ---------------------------------------------------------------- 路径约束
oc_backup_resolve() {
	# oc_backup_resolve <name|abs-path> -> prints a safe absolute archive path
	# 只接受两种输入：
	#   1) 纯文件名  -> 解析到 $BACKUP_DIR 下
	#   2) $OC_RUNDIR 下的绝对路径（LuCI 上传的临时文件）
	# 其余一律拒绝，避免通过 API 读写任意文件。
	local in="$1" d
	d="$(backup_dir)"

	case "$in" in
		'') return 1 ;;
		*/*)
			case "$in" in
				"${OC_RUNDIR:-/nonexistent}"/*) ;;
				*) return 1 ;;
			esac
			# 前缀匹配是纯字符串比较，不归一化：`$OC_RUNDIR/../..` 也能匹配上。
			# 这里必须再挡一次 `..`，否则就能引用 RUNDIR 之外的任意文件。
			case "$in" in
				*"/../"*|*"/..") return 1 ;;
			esac
			[ -f "$in" ] || return 1
			[ ! -L "$in" ] || return 1
			printf '%s' "$in"
			return 0
			;;
	esac

	# 纯文件名：禁止任何路径成分
	case "$in" in
		*..*) return 1 ;;
	esac
	case "$in" in
		*.tar.gz) ;;
		*) return 1 ;;
	esac
	[ -f "$d/$in" ] || return 1
	[ ! -L "$d/$in" ] || return 1
	printf '%s/%s' "$d" "$in"
}

# ---------------------------------------------------------------- 归档校验
oc_archive_inspect() {
	# oc_archive_inspect <archive> -> "entries<TAB>bytes" on stdout, rc!=0 on reject
	#
	# 这是还原路径上最重要的一道防线。仅靠 tar 解压是不够的：
	#   * 绝对路径条目 / `..` 条目可以直接写到目标树之外
	#   * 符号链接 / 硬链接条目可以在目标树里埋一个指向 /etc 的链接，
	#     后续条目再顺着它写出去
	#   * 设备 / FIFO 条目同理
	# 所以这里逐条检查类型与路径，任何一条不合规就整体拒绝。
	local f="$1" tmp="$OC_RUNDIR/bk-list.$$" names="$OC_RUNDIR/bk-names.$$" bad entries bytes

	# 路径使用 tar -tzf 的纯路径输出，避免 GNU tar / BusyBox tar 的 owner
	# 字段数量不同导致合法归档被误判。详细清单只用于首字段类型检查。
	rm -f "$tmp" "$names" 2>/dev/null
	tar -tzf "$f" >"$names" 2>/dev/null || { rm -f "$tmp" "$names"; return 1; }
	[ -s "$names" ] || { rm -f "$tmp" "$names"; return 1; }
	tar -tvzf "$f" >"$tmp" 2>/dev/null || { rm -f "$tmp" "$names"; return 1; }
	[ -s "$tmp" ] || { rm -f "$tmp" "$names"; return 1; }

	bad="$(awk '
		{
			name=$0
			if (name ~ /[[:cntrl:]]/) { print "条目名含控制字符：" name; exit }
			if (name ~ /^\//) { print "绝对路径条目：" name; exit }
			if (name ~ /(^|\/)\.\.(\/|$)/) { print "含 .. 的条目：" name; exit }
			if (name !~ /^\.\//) { print "非相对路径条目：" name; exit }
		}
	' "$names")"
	if [ -n "$bad" ]; then
		rm -f "$tmp" "$names" 2>/dev/null
		oc_err "归档校验失败：$bad"
		OC_ARC_BAD="$bad"     # 供上层 die_json 显示具体原因
		return 1
	fi
	# 类型检查：普通文件 / 目录 / **相对且不逃逸的符号链接** 放行，其余拒绝。
	#
	# 真机事故：数据目录里有 OpenClaw 自带的便携 git（158 个相对符号链接，
	# 如 ./home/.openclaw/bin/git-2.50.1/usr/bin/git -> ../lib/git-core/git）。
	# 原来"见 l 就拒绝"导致插件自己产出的备份**自己恢复不了** —— 与 512MB
	# 上限是同一类错误：校验比生成更严格，等于没有备份。
	#
	# 安全边界没有放松：
	#   * 绝对路径目标（/etc/passwd）一律拒绝；
	#   * 相对目标按层数推演，任何一步逃出解压根（depth < 0）就拒绝；
	#   * 硬链接 / 设备 / FIFO 仍然一律拒绝（硬链接可以跨路径共享 inode，
	#     判断"是否逃逸"的成本与风险都不值得）。
	bad="$(awk -v BASE="$(oc_base_dir 2>/dev/null)" '
		function depth_of(p,   n, parts, i, d) {
			d = 0
			n = split(p, parts, "/")
			for (i = 1; i <= n; i++) {
				if (parts[i] == "" || parts[i] == ".") continue
				if (parts[i] == "..") { d--; if (d < 0) return -1 }
				else d++
			}
			return d
		}
		# 取最后一个 " -> " 的位置（文件名本身可能含 " -> "）
		function lastsep(s,   i, j, k) {
			k = 0; i = 1
			while ((j = index(substr(s, i), " -> ")) > 0) { k = i + j - 1; i = k + 4 }
			return k
		}
		NR == FNR { nm[FNR] = $0; next }
		{
			type = substr($0, 1, 1)
			if (type == "-" || type == "d") next
			if (type != "l") { print "非普通文件/目录/符号链接条目（" type "）"; exit }
			k = lastsep($0)
			if (k == 0) { print "符号链接条目无法解析目标：" nm[FNR]; exit }
			target = substr($0, k + 4)
			name = nm[FNR]
			# 绝对目标：只允许落在本安装目录内。
			# OpenClaw 自己会建这类链接（plugin-skills/canvas -> <base>/global/...），
			# 一律拒绝会让插件自己的备份恢复不了；而 /etc/passwd 这种系统路径
			# 仍然必须拒绝。
			if (target ~ /^\//) {
				if (BASE == "" || index(target, BASE "/") != 1) {
					print "符号链接指向安装目录之外的绝对路径：" name " -> " target
					exit
				}
				next
			}
			d = depth_of(name) - 1
			n = split(target, tp, "/")
			for (i = 1; i <= n; i++) {
				if (tp[i] == "" || tp[i] == ".") continue
				if (tp[i] == "..") { d--; if (d < 0) { print "符号链接逃出解压根：" name " -> " target; exit } }
				else d++
			}
		}
	' "$names" "$tmp")"
	if [ -n "$bad" ]; then
		rm -f "$tmp" "$names" 2>/dev/null
		oc_err "归档校验失败：$bad"
		OC_ARC_BAD="$bad"     # 供上层 die_json 显示具体原因
		return 1
	fi
	if ! grep -q '^\./BACKUP-INFO$' "$names"; then
		rm -f "$tmp" "$names" 2>/dev/null
		oc_err "缺少 BACKUP-INFO，不是本程序生成的备份"
		return 1
	fi

	entries="$(wc -l <"$names" 2>/dev/null | tr -d ' ')"
	if tar --version 2>/dev/null | grep -q 'GNU tar'; then
		bytes="$(awk '{ s=$5; if (s ~ /^[0-9]+$/) t += s } END { printf "%d", t }' "$tmp")"
	else
		bytes="$(awk '{ s=$3; if (s ~ /^[0-9]+$/) t += s } END { printf "%d", t }' "$tmp")"
	fi
	rm -f "$tmp" "$names" 2>/dev/null
	case "$entries" in ''|*[!0-9]*) entries=0 ;; esac
	case "$bytes"   in ''|*[!0-9]*) bytes=0 ;; esac

	printf '%s\t%s\n' "$entries" "$bytes"
	return 0
}

oc_archive_summary() {
	# oc_archive_summary <archive> -> 一行 JSON 片段（不含外层大括号）
	#
	# 「校验」原来只回答"安全吗"，用户看不到里面有什么 —— 150 KB 的包会让人
	# 怀疑是不是没备份全。这里把条目数、解压后体积、以及关键区域的条目数
	# 一并报出来：配置 / 数据根 / 会话 / 工作区 / 密钥文件。
	local f="$1" tmp="$OC_RUNDIR/bk-sum.$$" n_cfg n_data n_sess n_ws n_env n_delpass n_cloudpass n_cloudhome n_plugins total
	rm -f "$tmp" 2>/dev/null
	# 只要**普通文件**（清单行首是 '-'）：tar -t 也列目录，目录会把
	# "会话 2 个文件"说成 3 个 —— 用户数一遍就会发现对不上。
	# 名字从第 6 个字段起（busybox 与 GNU tar 的 -tv 都是这个格式）。
	tar -tzvf "$f" 2>/dev/null | awk 'substr($0,1,1) == "-" {
		name = ""; for (i = 6; i <= NF; i++) name = name (i > 6 ? " " : "") $i; print name
	}' >"$tmp" || { rm -f "$tmp"; printf '"entries":0'; return 1; }
	[ -s "$tmp" ] || { rm -f "$tmp"; printf '"entries":0'; return 1; }
	total="$(wc -l <"$tmp" 2>/dev/null | tr -d ' ')"
	n_cfg="$(grep -c '^\./etc/config/openclaw$' "$tmp" 2>/dev/null)"
	n_env="$(grep -c '^\./home/\.openclaw/\.env$' "$tmp" 2>/dev/null)"
	n_sess="$(grep -c '^\./home/\.openclaw/agents/.*/sessions/' "$tmp" 2>/dev/null)"
	n_ws="$(grep -c '^\./home/\.openclaw/workspace/' "$tmp" 2>/dev/null)"
	n_data="$(grep -c '^\./home/\.openclaw/' "$tmp" 2>/dev/null)"
	n_delpass="$(grep -c '^\./secure/delpass$' "$tmp" 2>/dev/null)"
	n_cloudpass="$(grep -c '^\./cloud/pass$' "$tmp" 2>/dev/null)"
	n_cloudhome="$(grep -c '^\./cloud/home/' "$tmp" 2>/dev/null)"
	n_plugins="$(grep -c '^\./plugins/' "$tmp" 2>/dev/null)"
	rm -f "$tmp" 2>/dev/null
	# 逐个校验成数字，**不用 eval**：grep -c 在极少数情况下会输出空串或
	# 带空白的值，直接拼进 JSON 就坏了；但 eval 拼变量名会把统计值当代码执行。
	oc_sum_num() { case "${1:-}" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac; }
	total="$(oc_sum_num "$total")"
	n_cfg="$(oc_sum_num "$n_cfg")"
	n_env="$(oc_sum_num "$n_env")"
	n_sess="$(oc_sum_num "$n_sess")"
	n_ws="$(oc_sum_num "$n_ws")"
	n_data="$(oc_sum_num "$n_data")"
	n_delpass="$(oc_sum_num "$n_delpass")"
	n_cloudpass="$(oc_sum_num "$n_cloudpass")"
	n_cloudhome="$(oc_sum_num "$n_cloudhome")"
	n_plugins="$(oc_sum_num "$n_plugins")"
	printf '"entries":%s,"has_config":%s,"has_env":%s,"sessions":%s,"workspace":%s,"data_files":%s,"has_delpass":%s,"has_cloud_pass":%s,"cloud_login_files":%s,"plugin_files":%s' \
		"$total" "$([ "$n_cfg" -gt 0 ] && echo true || echo false)" \
		"$([ "$n_env" -gt 0 ] && echo true || echo false)" "$n_sess" "$n_ws" "$n_data" \
		"$([ "$n_delpass" -gt 0 ] && echo true || echo false)" \
		"$([ "$n_cloudpass" -gt 0 ] && echo true || echo false)" "$n_cloudhome" "$n_plugins"
	return 0
}

oc_archive_ok_size() {
	# 体积上限检查：解压后不得撑爆磁盘，也不接受 zip bomb。
	# 判据见文件头的 RESTORE_RATIO_MAX / RESTORE_MIN_MB 注释。
	#
	# 返回：0 可以；1 超限。OC_ARC_LIMIT_MSG 带回具体原因（供调用方报错），
	# 因为只说"超过上限"用户不知道该清空间还是该怀疑归档。
	local f="$1" bytes arch ratio_mb free_mb space_mb allowed
	OC_ARC_LIMIT_MSG=""
	bytes="$(tar -tzvf "$f" 2>/dev/null | awk '{ s=$3; if (s ~ /^[0-9]+$/) t += s } END { printf "%d", t }')"
	case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
	# 取不到大小就不在这里拦：解压阶段还有可用空间检查兜底，
	# 而误拦一个正常归档（导致备份不可恢复）的代价远大于放过。
	[ "$bytes" -gt 0 ] || return 0

	arch="$(stat -c %s "$f" 2>/dev/null)"
	case "$arch" in ''|*[!0-9]*) arch=0 ;; esac
	ratio_mb=$RESTORE_MIN_MB
	if [ "$arch" -gt 0 ]; then
		ratio_mb=$(( arch / 1048576 * RESTORE_RATIO_MAX ))
		[ "$ratio_mb" -ge "$RESTORE_MIN_MB" ] || ratio_mb=$RESTORE_MIN_MB
	fi

	free_mb="$(oc_free_mb "$(oc_base_dir)" 2>/dev/null)"
	case "$free_mb" in ''|*[!0-9]*) free_mb=0 ;; esac
	if [ "$free_mb" -gt 0 ]; then
		space_mb=$(( free_mb * 8 / 10 ))
	else
		# 读不到可用空间时退回压缩比判据，不要因此拒绝一切归档
		space_mb=$ratio_mb
	fi

	allowed=$ratio_mb
	[ "$space_mb" -lt "$allowed" ] && allowed=$space_mb
	[ "$allowed" -gt 0 ] || allowed=$RESTORE_MIN_MB

	if [ "$bytes" -gt $(( allowed * 1048576 )) ]; then
		if [ "$space_mb" -lt "$ratio_mb" ]; then
			OC_ARC_LIMIT_MSG="归档解压需要 $(( bytes / 1048576 ))MB，超过当前可用空间的 80%（可用 ${free_mb}MB）。请先清理空间或把数据目录换到大容量盘"
		else
			OC_ARC_LIMIT_MSG="归档解压需要 $(( bytes / 1048576 ))MB，超过压缩比上限（${RESTORE_RATIO_MAX} 倍）。该归档可疑或已损坏，已拒绝"
		fi
		return 1
	fi
	return 0
}

# ---------------------------------------------------------------- create
# Gateway 运行时 SQLite 等文件正在被写入，tar 读到一半会报
# "file changed as we read it" 并以非 0 退出。这类错误没有确定性，重试
# 可能拿到一致快照；磁盘满、权限、I/O 等确定性错误立即失败。
# 返回：0 成功 / 73 三次都只是文件变化 / 74 确定性错误 / 75 清理失败。
oc_tar_create_retry() {
	local _out="$1" _stage="$2" _err="$OC_RUNDIR/bk-tar.err"
	local _try=1 _rc _cls
	shift 2
	while [ "$_try" -le 3 ]; do
		rm -f "$_out" 2>/dev/null || return 75
		[ ! -e "$_out" ] && [ ! -L "$_out" ] || return 75
		# LC_ALL=C：把 tar 的消息语言钉死为英文，否则分类短语在非英文
		# locale 下匹配不到，本应重试的文件变化会被当成确定性错误。
		# busybox tar 本身不做本地化，这一句对它是无操作。
		LC_ALL=C tar -czf "$_out" -C "$_stage" "$@" . 2>"$_err"
		_rc=$?
		if [ "$_rc" -eq 0 ]; then
			# 成功判据只看退出码 —— 与改动前的原始语义一致（原代码就是
			# `if ! tar …; then`）。stderr 里可能只有无害 warning，删除它
			# 会丢诊断（终审指出），所以原样保留，交由 cmd_create 之外的
			# 调用方自行忽略。
			return 0
		fi
		# 分类策略（功能优先，同时不放行真实错误）：
		#   * 出现「文件变化」短语就允许重试 —— 即使 tar 还输出了别的无害
		#     诊断行（例如 removing leading …），不采取「除少数行外全算真实
		#     错误」的反向策略，否则现场最常见的组合会被误判成确定性失败。
		#   * 只有命中明确的致命特征（磁盘满 / 权限 / 读写失败 / I/O 错误 /
		#     文件损坏）才立刻判确定性错误。
		#   * 两者都不命中（rc≠0 且没有变化短语）按确定性错误处理，保守不重试。
		# awk 与 tar 同样钉在 C locale，保证英文文案匹配。
		_cls="$(LC_ALL=C awk '
			/No space left|Permission denied|Operation not permitted|Cannot write|Cannot open|Cannot stat|Read error|write error|Input\/output error|is not a directory|No such file|Unexpected EOF|truncated/ { fatal=1; next }
			/file changed as we read it/ { changed=1; next }
			{ next }
			END { if (fatal) print "real"; else if (changed) print "changed"; else print "real" }
		' "$_err" 2>/dev/null)"
		if [ "$_cls" != "changed" ]; then
			rm -f "$_out" 2>/dev/null || return 75
			[ ! -e "$_out" ] && [ ! -L "$_out" ] || return 75
			return 74
		fi
		_try=$((_try + 1))
	done
	rm -f "$_out" 2>/dev/null || return 75
	[ ! -e "$_out" ] && [ ! -L "$_out" ] || return 75
	return 73
}

cmd_create() {
	local name="" ws=1
	# 下面这些是本函数用的临时变量，必须 local：ash 里未 local 的赋值会污染
	# 全局，而 cmd_restore 也用了 _pl/_ct* 这类名字 —— 会互相踩。
	local _src_n _stg_n _pkgname _nm _crontab _data_rel _tar_rc
	while [ $# -gt 0 ]; do
		case "$1" in
			--name) shift; name="${1:-}"; [ $# -eq 0 ] || shift ;;
			--no-workspace) ws=0; shift ;;
			*) shift ;;
		esac
	done

	bk_begin CREATE
	bk_require_dir "$(oc_base_dir)"
	local base home data dir stamp out stage ts
	base="$(oc_base_dir)"
	home="$(oc_home_dir)"
	data="$(oc_data_dir)"
	dir="$(backup_dir)"

	[ -d "$data" ] || die_json "数据目录不存在：$data（尚未安装或未初始化？）"

	mkdir -p "$dir" || die_json "无法创建备份目录 $dir"
	chmod 700 "$dir" 2>/dev/null
	# 与文件级权限处理保持一致：目录收紧失败同样要告警，不能静默放过
	# （0755 的目录会让其他本地用户枚举出备份文件名与数量）。
	local dmode
	dmode="$(stat -c %a "$dir" 2>/dev/null)"
	case "$dmode" in
		700) ;;
		'')  oc_warn "无法确认备份目录权限，请自行确认 $dir 不可被他人访问" ;;
		*)   oc_warn "备份目录权限为 $dmode（期望 700）：$dir" ;;
	esac

	stamp="$(date +%Y%m%d-%H%M%S)"
	if [ -n "$name" ]; then
		case "$name" in
			*[!A-Za-z0-9._-]*) die_json "备份名只能包含字母数字与 . _ -" ;;
			# `..` 能通过上面的字符集，但 oc_backup_resolve 对纯文件名一律
			# 拒绝含 `..` 的输入 —— 那样会造出无法 verify/delete/restore 的备份。
			*..*) die_json "备份名不能包含 .." ;;
		esac
		out="$dir/openclaw-backup-$stamp-$name.tar.gz"
	else
		out="$dir/openclaw-backup-$stamp.tar.gz"
	fi
	# 后续失败（空间不足、复制失败、打包失败）都能带上目标文件名
	bk_detail "$(basename "$out")"

	# 需要的空间 ≈ 数据目录大小；先粗查一下
	local need
	need="$(du -sm "$data" 2>/dev/null | awk '{print $1}')"
	case "$need" in ''|*[!0-9]*) need=0 ;; esac
	local free
	free="$(oc_free_mb "$dir")"
	case "$free" in ''|*[!0-9]*) free=0 ;; esac
	if [ "$need" -gt 0 ] && [ "$free" -lt $((need + 8)) ]; then
		die_json "备份空间不足：需要约 ${need}MB，可用 ${free}MB"
	fi
	# 暂存目录不能再放 $OC_RUNDIR：OpenWrt 上它在 /tmp（tmpfs，内存盘）。
	# 实测这台机器数据目录 7.8G、tmpfs 只有 5.8G 可用 4.2G，于是
	# 「复制数据目录需要约 10018MB，/tmp/.openclaw 可用 4257MB」每天必失败。
	# 改放数据盘：<安装目录>/tmp 与数据同盘，容量由磁盘决定。
	#
	# 而且不再整份 cp -a：7.8G 数据复制一份再打包，等于临时占用 15G+，
	# 慢且容易撑爆。现在直接从数据目录打包（见下面的 tar），暂存目录只放
	# BACKUP-INFO 与 UCI 配置这两个小文件。
	local stage_root stage_free
	stage_root="$base/tmp"
	mkdir -p "$stage_root" 2>/dev/null
	[ -d "$stage_root" ] || stage_root="$dir"
	stage_free="$(oc_free_mb "$stage_root")"
	case "$stage_free" in ''|*[!0-9]*) stage_free=0 ;; esac
	# 打包是流式的，落盘的是压缩后的归档（通常远小于原数据），
	# 但 tar 需要一点余量；这里只要求不小于数据量的 1/4 且至少 256MB，
	# 真正不够时 tar 自己会报错。
	local need_stage=0
	if [ "$need" -gt 0 ]; then
		need_stage=$((need / 4))
		[ "$need_stage" -ge 256 ] || need_stage=256
	fi
	if [ "$need_stage" -gt 0 ] && [ "$stage_free" -gt 0 ] \
		&& [ "$stage_free" -lt $((need_stage + 8)) ]; then
		die_json "打包空间不足：$stage_root 可用 ${stage_free}MB，至少需要 ${need_stage}MB"
	fi

	stage="$stage_root/bkstage.$$"
	# 只回收 60 分钟以上的陈旧残留。无差别 rm -rf 会连另一个并发实例正在
	# 使用的暂存目录一起删掉（restore 的安全快照就是通过 create 并发跑起来的）。
	find "$stage_root" -maxdepth 1 -name 'bkstage.*' -mmin +60 -exec rm -rf {} \; 2>/dev/null
	rm -rf "$stage"
	mkdir -p "$stage/etc/config" "$stage/home" || die_json "无法创建暂存目录"
	trap 'rm -rf "${stage:-}" 2>/dev/null' EXIT INT TERM HUP

	cp /etc/config/openclaw "$stage/etc/config/openclaw" 2>/dev/null

	# 数据目录用**硬链接树**进暂存区，而不是 cp -a 复制。
	# 暂存目录现在和数据同盘（都在 <安装目录> 下），硬链接合法：
	#   * 不额外占空间（7.8G 数据不再变成 15G）
	#   * 元数据操作，秒级完成（cp -a 要读满 7.8G）
	#   * tar 读的是同样的内容，归档布局与老版本完全一致
	# 跨文件系统时 cp -al 会失败，退回 cp -a（慢但正确）。
	if ! cp -al "$data" "$stage/home/.openclaw" 2>/dev/null; then
		oc_rmtree "$stage/home/.openclaw"
		cp -a "$data" "$stage/home/.openclaw" 2>/dev/null || {
			oc_rmtree "$stage"; die_json "暂存数据目录失败（硬链接与复制都不可用）"
		}
	fi
	# cp 也可能"部分成功"（磁盘满、某个文件权限不够）却返回非 0 之外的
	# 情况，或者被信号打断。打包一棵残缺的树会产出看起来正常的备份 ——
	# 还原时才发现少了文件。这里用条目数粗校验一次（只读元数据，很快）。
	if [ -d "$data" ]; then
		_src_n="$(find "$data" 2>/dev/null | wc -l)"
		_stg_n="$(find "$stage/home/.openclaw" 2>/dev/null | wc -l)"
		case "$_src_n:$_stg_n" in
			*[!0-9:]*|'') : ;;
			*)
				if [ "$_stg_n" -lt "$_src_n" ]; then
					oc_rmtree "$stage"
					die_json "暂存数据不完整（源 $_src_n 项，暂存 $_stg_n 项），已中止备份以免产出残缺归档"
				fi
				;;
		esac
	fi

	# 扩展状态使用固定相对归档路径，恢复后直接可用。
	mkdir -p "$stage/secure" "$stage/cloud" "$stage/plugins" || die_json "无法创建扩展备份暂存目录"
	if [ -e "$base/secure/delpass" ]; then
		[ -f "$base/secure/delpass" ] && [ ! -L "$base/secure/delpass" ] &&
			cp -p "$base/secure/delpass" "$stage/secure/delpass" 2>/dev/null || {
				oc_rmtree "$stage"; die_json "删除密码凭据备份失败，已中止以免产生不完整归档"
			}
	fi
	if [ -e "$base/cloud/pass" ]; then
		[ -f "$base/cloud/pass" ] && [ ! -L "$base/cloud/pass" ] &&
			cp -p "$base/cloud/pass" "$stage/cloud/pass" 2>/dev/null || {
				oc_rmtree "$stage"; die_json "云备份口令备份失败，已中止以免产生不完整归档"
			}
	fi
	if [ -e "$base/cloud/home" ]; then
		[ -d "$base/cloud/home" ] && [ ! -L "$base/cloud/home" ] &&
			cp -a "$base/cloud/home" "$stage/cloud/home" 2>/dev/null || {
				oc_rmtree "$stage"; die_json "云登录态备份失败，已中止以免产生不完整归档"
			}
	fi
	_plugroot="$(oc_oc_dir)/lib/node_modules"
	# 归档全局插件和 OpenClaw 自带的嵌套插件；保留相对布局，
	# 否则 provider 虽然出现在清单里，恢复后仍不会被 Node 发现。
	if [ -d "$_plugroot" ]; then
		for _nm in "$_plugroot"/*; do
			[ -d "$_nm" ] || continue
			case "$(basename "$_nm")" in openclaw|npm|.bin|cache|node_modules) continue ;; esac
			mkdir -p "$stage/plugins/global" || die_json "插件暂存失败"
			cp -a "$_nm" "$stage/plugins/global/" 2>/dev/null || die_json "插件暂存失败"
		done
		if [ -d "$_plugroot/openclaw/node_modules" ]; then
			mkdir -p "$stage/plugins/nested/openclaw" || die_json "嵌套插件暂存失败"
			for _nm in "$_plugroot/openclaw/node_modules"/*; do
				[ -d "$_nm" ] || continue
				case "$(basename "$_nm")" in .bin|.cache|npm) continue ;; esac
				cp -a "$_nm" "$stage/plugins/nested/openclaw/" 2>/dev/null || die_json "嵌套插件暂存失败"
			done
		fi
	fi
	if [ -e "$base/cloud/bin" ]; then
		[ -d "$base/cloud/bin" ] && [ ! -L "$base/cloud/bin" ] || { oc_rmtree "$stage"; die_json "云组件目录备份失败"; }
		mkdir -p "$stage/cloud/bin" || die_json "云组件暂存失败"
		for _cloud_src in "$base/cloud/bin"/*; do
			[ -e "$_cloud_src" ] || [ -L "$_cloud_src" ] || continue
			[ -f "$_cloud_src" ] && [ ! -L "$_cloud_src" ] || { oc_rmtree "$stage"; die_json "云组件包含非普通文件，已中止备份"; }
			cp -p "$_cloud_src" "$stage/cloud/bin/" 2>/dev/null || { oc_rmtree "$stage"; die_json "云组件暂存失败"; }
		done
	fi

	# 插件清单：skill / provider 插件装在**程序目录**
	# （<openclaw_dir>/lib/node_modules 或 .../openclaw/node_modules），
	# **不在数据目录里** —— 重装 OpenClaw 会全部丢失，恢复数据也带不回来。
	# 插件动辄几十 MB，不适合整份进归档；这里只记清单，
	# 还原时由 UI 提示"这些插件需要重新安装"，并按清单尽量自动重装。
	# 进度说明走 blog()（写 stderr）。这里原本调用了一个从未定义的
	# export_note()，"记录插件清单" 这行因此在每次备份时都以
	#   backup.sh: line 530: export_note: not found
	# 出现在日志里 —— 备份本身能完成，但那行报错会让人以为备份失败了。
	# 本文件约定：stdout 只放 JSON（LuCI 解析），所有说明一律 stderr。
	blog "记录插件清单"
	{
		printf '# 程序目录下已安装的插件（一行一个包名）\n'
		for _nm in "$(oc_oc_dir)"/*/node_modules/* "$(oc_oc_dir)"/lib/node_modules/* \
			"$(oc_oc_dir)"/lib/node_modules/openclaw/node_modules/*; do
			[ -d "$_nm" ] || continue
			case "$(basename "$_nm")" in
				openclaw|npm|.bin|.package-lock.json|corepack) continue ;;
			esac
			# 只认带 package.json 的目录，避免把散落的缓存目录当插件
			[ -f "$_nm/package.json" ] || continue
			_pkgname="$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
				"$_nm/package.json" 2>/dev/null | head -n1)"
			[ -n "$_pkgname" ] || continue
			# 作用域包（@scope/name）从两级目录推回来
			case "$_nm" in
				*/@*/node_modules/*) printf '%s/%s\n' \
					"$(basename "$(dirname "$(dirname "$_nm")")")" "$(basename "$_nm")" ;;
				*) printf '%s\n' "$_pkgname" ;;
			esac
		done | sort -u
	} >"$stage/plugins.txt" 2>/dev/null || { oc_rmtree "$stage"; die_json "插件清单备份失败，已中止以免产生不完整归档"; }

	# 定时任务：插件自己维护的那一行在 /etc/crontabs/root 里，
	# **不在数据目录内**。不记录的话，恢复后云备份/自动化全部消失。
	_crontab="${OC_CRONTAB:-/etc/crontabs/root}"
	if [ -r "$_crontab" ]; then
		grep -F '# openclaw' "$_crontab" 2>/dev/null >"$stage/crontab.txt" || true
	fi
	[ -s "$stage/crontab.txt" ] || : >"$stage/crontab.txt"

	# 清单：还原时用它确认"这是我们自己的备份"
	{
		printf 'format=%s\n' "$BACKUP_FORMAT"
		printf 'created=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
		printf 'openclaw=%s\n' "$(uci_get main.oc_version 'unknown')"
		printf 'node=%s\n' "$(uci_get main.node_version 'unknown')"
		printf 'base_dir=%s\n' "$base"
		printf 'data_dir=%s\n' "$data"
		printf 'openclaw_dir=%s\n' "$(oc_oc_dir)"
		printf 'arch=%s\n' "$(oc_arch)"
		printf 'system=OpenWrt %s\n' "$(oc_sys_version)"
		printf 'with_workspace=%s\n' "$ws"
		printf 'content=state,secure,cloud,plugins\n'
		printf 'has_delpass=%s\n' "$( [ -f "$stage/secure/delpass" ] && printf true || printf false )"
		printf 'has_cloud_pass=%s\n' "$( [ -f "$stage/cloud/pass" ] && printf true || printf false )"
		printf 'cloud_login_files=%s\n' "$(find "$stage/cloud/home" -type f 2>/dev/null | wc -l | tr -d ' ')"
		printf 'plugin_files=%s\n' "$(find "$stage/plugins" -type f 2>/dev/null | wc -l | tr -d ' ')"
	} >"$stage/BACKUP-INFO"

	# 排除运行时产物：日志、缓存、临时文件、锁。
	# 用 set -- 逐个传参而不是拼成一个字符串：拼字符串时 *.log 可能先被
	# shell 做 glob 展开，tar 就会收到错误的排除模式。
	#
	# 路径必须是**相对归档根的精确路径**。原来写的是裸名字
	# （--exclude='logs' / 'cache' / 'tmp'），tar 会匹配任意层级 ——
	# 实测 workspace/logs 这样的用户真实数据也被一并排除，备份悄悄少东西。
	# 现在只排数据根下那一层，workspace 里的同名目录保留。
	_data_rel='./home/.openclaw'
	set -- --exclude="${_data_rel}/logs" --exclude="${_data_rel}/log" \
		--exclude="${_data_rel}/cache" --exclude="${_data_rel}/tmp" \
		--exclude="${_data_rel}/diagnostics" \
		--exclude='*.log' --exclude='*.tmp' \
		--exclude='*.lock' --exclude='*.pid' --exclude='*.sock' \
		--exclude='node_modules'
	[ "$ws" = "1" ] || set -- "$@" --exclude="${_data_rel}/workspace"

	# 打包前暂停网关（默认开启，main.backup_stop_service=0 可关）。
	#
	# 真机事故：agent 数据库 1.2GB，网关持续写入，tar 读到一半必然报
	#   "file changed as we read it" / "File shrank by ..."
	# 重试 3 次也只是碰运气 —— 11-01、11-02、11-04 的定时备份全部失败，
	# 备份日志里连续三条 CREATE FAIL。备份是安全网，不能靠运气。
	#
	# 停服务 → 打包 → 一定恢复（trap EXIT，任何退出路径都会拉起来）。
	# 凌晨备份停机几十秒，换取"归档一定是完整一致"的，是值得的。
	# 想避免停机可以把 main.backup_stop_service 设为 0（回到旧行为）。
	_oc_bk_resume() {
		[ "${_oc_bk_stopped:-0}" = "1" ] || return 0
		_oc_bk_stopped=0
		[ -x /etc/init.d/openclaw ] || return 0
		/etc/init.d/openclaw start >/dev/null 2>&1 || \
			oc_warn "备份完成但服务未能自动恢复，请手动执行：/etc/init.d/openclaw start"
	}
	_oc_bk_stopped=0
	_oc_bk_stop_svc="$(uci_get main.backup_stop_service '1' 2>/dev/null)"
	[ -n "$_oc_bk_stop_svc" ] || _oc_bk_stop_svc=1
	if [ "$_oc_bk_stop_svc" != "0" ] && [ -x /etc/init.d/openclaw ]; then
		if [ -n "$(oc_gateway_pids 2>/dev/null)" ]; then
			blog "备份前暂停网关（避免打包到一半数据库被改写）"
			trap '_oc_bk_resume' EXIT INT TERM HUP
			/etc/init.d/openclaw stop >/dev/null 2>&1 || true
			_oc_bk_stopped=1
			# 等进程真正退出（最多 30 秒）。停不掉也不要硬来：
			# 继续打包，让 oc_tar_create_retry 的重试逻辑去处理。
			_oc_bk_w=0
			while [ "$_oc_bk_w" -lt 30 ] && [ -n "$(oc_gateway_pids 2>/dev/null)" ]; do
				sleep 1
				_oc_bk_w=$((_oc_bk_w + 1))
			done
			if [ -n "$(oc_gateway_pids 2>/dev/null)" ]; then
				oc_warn "网关在 30 秒内未完全退出，继续打包（可能仍会触发文件变化重试）"
			fi
		fi
	fi

	oc_tar_create_retry "$out" "$stage" "$@"
	_tar_rc=$?
	# 打包结束：立刻恢复服务，别让用户多等
	_oc_bk_resume
	if [ "$_tar_rc" -ne 0 ]; then
		_oc_stage_cleanup_rc=0
		oc_rmtree "$stage" || _oc_stage_cleanup_rc=1
		[ ! -e "$stage" ] && [ ! -L "$stage" ] || _oc_stage_cleanup_rc=1
		_oc_out_cleanup_rc=0
		rm -f "$out" 2>/dev/null || _oc_out_cleanup_rc=1
		[ ! -e "$out" ] && [ ! -L "$out" ] || _oc_out_cleanup_rc=1
		if [ "$_oc_stage_cleanup_rc" -ne 0 ] || [ "$_oc_out_cleanup_rc" -ne 0 ]; then
			die_json "清理失败：无法删除不完整的备份暂存目录或输出文件，已中止（请检查备份目录权限与文件系统）；打包本身的错误：$(head -n1 "$OC_RUNDIR/bk-tar.err" 2>/dev/null)"
		fi
		if [ "$_tar_rc" -eq 73 ]; then
			die_json "备份期间文件持续变化，已重试 3 次仍无法生成一致归档，建议暂停高频会话写入后重试"
		fi
		if [ "$_tar_rc" -eq 75 ]; then
			die_json "无法清理不完整的备份输出，已中止（请检查备份目录权限与文件系统）"
		fi
		die_json "打包失败：$(head -n1 "$OC_RUNDIR/bk-tar.err" 2>/dev/null)"
	fi
	rm -rf "$stage"

	chmod 600 "$out" 2>/dev/null

	# 有些文件系统上 chmod 不生效（挂载选项、非 POSIX 后端）。备份里含 API Key，
	# 所以不能静默放过：收紧失败要明确告警，并把实际权限回报给 UI。
	local mode
	mode="$(stat -c %a "$out" 2>/dev/null)"
	case "$mode" in
		600|400) ;;
		'') oc_warn "无法确认备份文件权限，请自行确认 $out 不可被他人读取" ;;
		*)  oc_warn "备份文件权限为 $mode（期望 600）。该文件含 API Key，请手动执行：chmod 600 $out" ;;
	esac

	ts="$(date +%s)"
	local size
	# stat -c %s 是 O(1) 元数据读取；wc -c 会把整个归档读一遍。备份刚写完
	# 还在页缓存里时差别不大，但闪存/机械盘上的旧归档一旦要重读就很慢。
	size="$(stat -c %s "$out" 2>/dev/null | tr -d ' \r\n')"
	case "$size" in ''|*[!0-9]*) size=0 ;; esac

	blog "已创建备份 $out (${size} 字节)"
	bk_detail "$(basename "$out") $(bk_size_h "$size")"
	bk_finish_ok
	printf '{"ok":true,"file":"%s","size":%s,"created":%s,"mode":"%s","contains_secrets":true}\n' \
		"$(jstr "$(basename "$out")")" "$size" "$ts" "$(jstr "${mode:-unknown}")"
}

# ---------------------------------------------------------------- list
cmd_list() {
	local dir first=1 f n size ts
	dir="$(backup_dir)"
	printf '['
	[ -d "$dir" ] || { printf ']\n'; return 0; }
	# 新的在前。
	#
	# **不能**写成 `for f in $(ls ...)`：命令替换的结果按 IFS 分词，安装目录
	# 一旦含空格，每个路径都被拆成多段，下面的 [ -f ] 全部失败 —— 列表返回
	# []，用户看到"备份页一片空白"，可磁盘上备份其实都在。
	#
	# 这里用 glob 展开（路径展开不按空白拆，空格原样保留），把 mtime 与路径
	# 用 TAB 拼成一行，按数值倒序排，再整行切回路径。三点理由：
	#   * 排序键用 **mtime**，与原来 `ls -1t` 的语义完全一致。改按文件名里的
	#     时间戳排会退化：手工放进来的 openclaw-backup-manual.tar.gz 这类
	#     匹配 glob 但不是本脚本产出的文件，会按字典序冒充"最新"。
	#   * 数值排序不受 locale 影响，不必依赖 LC_ALL=C。
	#   * TAB 分隔：路径里可能有空格，不能按空格切。
	# 无匹配时 glob 原样留下模式本身，由 [ -f ] 跳过。
	{
		for f in "$dir"/openclaw-backup-*.tar.gz; do
			if [ -f "$f" ]; then
				printf '%s\t%s\n' "$(oc_mtime "$f")" "$f"
			fi
		done
	} | sort -rn 2>/dev/null | while IFS="$(printf '\t')" read -r ts f; do
		[ -n "$f" ] || continue
		[ -f "$f" ] || continue
		n="${f##*/}"
		# 必须用 stat -c %s：wc -c 会把整个归档读一遍，2.5GB 的备份在
		# 路由器存储上要几十秒，列表接口直接超时 —— 用户看到的就是
		# 「本地备份一直不出 / 卡住，过一会儿又好了」（页缓存热了就快了）。
		# stat -c 在 GNU 与 busybox 上都可用（本文件 cmd_create、lib.sh
		# oc_mtime 早已依赖它）。
		size="$(stat -c %s "$f" 2>/dev/null | tr -d ' \r\n')"
		case "$size" in ''|*[!0-9]*) size=0 ;; esac
		case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
		[ "$first" = "1" ] || printf ','
		first=0
		printf '{"file":"%s","size":%s,"mtime":%s}' "$(jstr "$n")" "$size" "$ts"
	done
	printf ']\n'
}

# ---------------------------------------------------------------- verify
cmd_verify() {
	local in="$1" p
	bk_begin VERIFY "$in"
	p="$(oc_backup_resolve "$in")" || die_json "非法的备份文件引用：$in"
	[ -f "$p" ] || die_json "备份不存在：$in"

	if ! oc_archive_ok_size "$p"; then
		die_json "${OC_ARC_LIMIT_MSG:-归档解压体积超过上限，已拒绝}"
	fi
	if ! oc_archive_inspect "$p" >/dev/null; then
		die_json "归档未通过安全校验（${OC_ARC_BAD:-路径越界 / 链接 / 设备文件 / 缺少清单}）"
	fi
	local vsize
	vsize="$(wc -c <"$p" 2>/dev/null | tr -d ' ')"
	case "$vsize" in ''|*[!0-9]*) vsize=0 ;; esac
	bk_detail "$(basename "$p") $(bk_size_h "$vsize")"
	local sum
	sum="$(oc_archive_summary "$p")"
	bk_finish_ok
	printf '{"ok":true,"file":"%s","size":%s,%s}\n' "$(jstr "$(basename "$p")")" "$vsize" "$sum"
}

# ---------------------------------------------------------------- restore
cmd_restore() {
	local in="" safety=1 dry=0
	while [ $# -gt 0 ]; do
		case "$1" in
			--no-safety) safety=0; shift ;;
			# 演练：完整走一遍"校验 + 解压 + 内容核对"，但**不动线上数据**。
			# 用户真正关心的是"这份备份到底能不能恢复"，而不是"文件在不在"。
			# 也是审计手段：没有这个开关，就只能拿线上数据去赌。
			--dry-run) dry=1; shift ;;
			*) [ -z "$in" ] && in="$1"; shift ;;
		esac
	done
	bk_begin RESTORE "$in"
	[ -n "$in" ] || die_json "未指定备份文件"

	bk_require_dir "$(oc_base_dir)"
	local p
	p="$(oc_backup_resolve "$in")" || die_json "非法的备份文件引用：$in"

	# 1) 先校验，再动任何东西
	if ! oc_archive_ok_size "$p"; then
		die_json "${OC_ARC_LIMIT_MSG:-归档解压体积超过上限，已拒绝}"
	fi
	oc_archive_inspect "$p" >/dev/null || die_json "归档未通过安全校验，已拒绝还原"

	# 2) 安全快照：还原失败时还能回去
	local safety_file=""
	if [ "$safety" = "1" ] && [ "$dry" = "0" ]; then
		local before
		before="$(cmd_create --name "pre-restore" 2>/dev/null)"
		case "$before" in
			*'"ok":true'*)
				safety_file="$(printf '%s' "$before" | sed -n 's/.*"file":"\([^"]*\)".*/\1/p')"
				;;
		esac
		[ -n "$safety_file" ] || oc_warn "未能创建还原前快照，继续（--no-safety 可静默跳过）"
	fi

	# 3) 停网关（配置正在被替换）—— 演练模式不停，线上完全无感
	if [ "$dry" = "0" ]; then
		[ -x /etc/init.d/openclaw ] && /etc/init.d/openclaw stop >/dev/null 2>&1
	fi

	# 4) 解压到暂存区（绝不直接解到目标树）
	# home/data 必须在装 trap 之前就定义好：中断处理函数会用到它们。
	local home data
	home="$(oc_home_dir)"
	data="$(oc_data_dir)"

	local stage terr old="" moved=0 _src_n _stg_n _pkgname _nm
	local _ct _ctdir _cttmp _pl _cloud_target _plugin_target
	local cloud_bin_status="skipped" cloud_bin_target="" cloud_bin_old="" cloud_bin_moved=0 cloud_bin_new=0
	local restore_journal="" restore_uci="" restore_cron="" restore_ext="" restore_plugins=""
	local restore_committed=0 rollback_rc=0 rollback_done=0
	stage="$OC_RUNDIR/restore.$$"
	terr="$OC_RUNDIR/bk-tar.$$.err"
	# Private journal: every external object touched below gets an explicit
	# present/absent marker and a copy before the first mutation.
	restore_journal="$OC_RUNDIR/restore-journal.$$"
	restore_uci="$restore_journal/uci"
	restore_cron="$restore_journal/crontab"
	restore_ext="$restore_journal/ext"
	restore_plugins="$restore_journal/plugins"
	restore_snapshot() {
		local src="$1" dst="$2" kind="$3"
		mkdir -p "$dst" || return 1
		if [ -e "$src" ] && [ ! -L "$src" ]; then
			printf 'present\n' >"$dst/present" || return 1
			case "$kind" in
				file) cp -p "$src" "$dst/object" || return 1 ;;
				dir) cp -a "$src" "$dst/object" || return 1 ;;
			esac
		else
			printf 'absent\n' >"$dst/present" || return 1
		fi
	}
	if [ -e "$restore_journal" ] || [ -L "$restore_journal" ]; then
		[ -d "$restore_journal" ] && [ ! -L "$restore_journal" ] ||
			die_json "还原事务日志路径不是安全目录"
	else
		mkdir -m 700 "$restore_journal" || die_json "无法创建还原事务日志"
	fi
	chmod 700 "$restore_journal" 2>/dev/null || die_json "无法收紧还原事务日志权限"
	for _journal_dir in "$restore_uci" "$restore_cron" "$restore_ext" "$restore_plugins"; do
		if [ -e "$_journal_dir" ] || [ -L "$_journal_dir" ]; then
			[ -d "$_journal_dir" ] && [ ! -L "$_journal_dir" ] ||
				die_json "还原事务日志子目录不是安全目录"
		else
			mkdir -m 700 "$_journal_dir" || die_json "无法创建还原事务日志子目录"
		fi
		chmod 700 "$_journal_dir" 2>/dev/null || die_json "无法收紧还原事务日志权限"
	done
	# Snapshot all non-data external objects before any restore mutation.
	restore_snapshot /etc/config/openclaw "$restore_uci" file || die_json "无法暂存 UCI 配置"
	restore_snapshot "${OC_CRONTAB:-/etc/crontabs/root}" "$restore_cron" file || die_json "无法暂存 crontab"
	restore_snapshot "$(oc_base_dir)/secure/delpass" "$restore_ext/delpass" file || die_json "无法暂存 secure/delpass"
	restore_snapshot "$(oc_base_dir)/cloud/pass" "$restore_ext/cloud-pass" file || die_json "无法暂存 cloud/pass"
	restore_snapshot "$(oc_base_dir)/cloud/home" "$restore_ext/cloud-home" dir || die_json "无法暂存 cloud/home"
	restore_snapshot "$(oc_oc_dir)/lib/node_modules" "$restore_plugins" dir || die_json "无法暂存插件目录"
	find "$OC_RUNDIR" -maxdepth 1 -name 'restore.*' -mmin +60 -exec rm -rf {} \; 2>/dev/null
	rm -rf "$stage"
	mkdir -p "$stage" || die_json "无法创建暂存目录"

	# 失败时所有替换都必须回滚；成功提交后才清理旧目录。
	oc_restore_rollback() {
		if [ "${rollback_done:-0}" = "1" ]; then return "$rollback_rc"; fi
		rollback_done=1
		rollback_rc=0
		if [ "${moved:-0}" = "1" ] && [ -n "${old:-}" ] && [ -d "$old" ]; then
			if [ -e "$data" ] || [ -L "$data" ]; then
				oc_rmtree "$data" || rollback_rc=1
			fi
			if [ ! -e "$data" ] && [ ! -L "$data" ]; then
				if mv "$old" "$data" 2>/dev/null; then moved=0; else rollback_rc=1; fi
			fi
		fi
		if [ "${cloud_bin_moved:-0}" = "1" ] && [ -n "${cloud_bin_old:-}" ] && [ -d "$cloud_bin_old" ]; then
			if [ -e "$cloud_bin_target" ] || [ -L "$cloud_bin_target" ]; then
				oc_rmtree "$cloud_bin_target" || rollback_rc=1
			fi
			if [ ! -e "$cloud_bin_target" ] && [ ! -L "$cloud_bin_target" ]; then
				if mv "$cloud_bin_old" "$cloud_bin_target" 2>/dev/null; then cloud_bin_moved=0; else rollback_rc=1; fi
			fi
		fi
		restore_copy_back() {
			local snap="$1" dst="$2" kind="$3" present
			present="$(cat "$snap/present" 2>/dev/null)" || return 1
			if [ "$present" = present ]; then
				if [ -e "$dst" ] || [ -L "$dst" ]; then
					if [ "$kind" = dir ]; then oc_rmtree "$dst" || return 1; else rm -f "$dst" || return 1; fi
				fi
				mkdir -p "$(dirname "$dst")" || return 1
				if [ "$kind" = dir ]; then cp -a "$snap/object" "$dst"; else cp -p "$snap/object" "$dst"; fi
			else
				if [ -e "$dst" ] || [ -L "$dst" ]; then
					if [ "$kind" = dir ]; then oc_rmtree "$dst"; else rm -f "$dst"; fi
				fi
			fi
		}
		if ! restore_copy_back "$restore_uci" /etc/config/openclaw file; then oc_warn "UCI 回滚失败"; rollback_rc=1; fi
		if ! restore_copy_back "$restore_cron" "${OC_CRONTAB:-/etc/crontabs/root}" file; then oc_warn "crontab 回滚失败"; rollback_rc=1; fi
		if ! restore_copy_back "$restore_ext/delpass" "$(oc_base_dir)/secure/delpass" file; then oc_warn "secure/delpass 回滚失败"; rollback_rc=1; fi
		if ! restore_copy_back "$restore_ext/cloud-pass" "$(oc_base_dir)/cloud/pass" file; then oc_warn "cloud/pass 回滚失败"; rollback_rc=1; fi
		if ! restore_copy_back "$restore_ext/cloud-home" "$(oc_base_dir)/cloud/home" dir; then oc_warn "cloud/home 回滚失败"; rollback_rc=1; fi
		if ! restore_copy_back "$restore_plugins" "$(oc_oc_dir)/lib/node_modules" dir; then oc_warn "插件目录回滚失败"; rollback_rc=1; fi
			if [ "$rollback_rc" = "0" ] && [ -n "$restore_journal" ]; then oc_rmtree "$restore_journal" || rollback_rc=1; fi
		return "$rollback_rc"
	}
	oc_restore_cleanup() {
		if [ "${restore_committed:-0}" != "1" ]; then
			oc_restore_rollback || oc_warn "还原回滚未完成，事务日志和残留目录已保留"
			[ "${rollback_rc:-0}" = "0" ] || return 0
		fi
		oc_rmtree "${stage:-}"
	}
	oc_restore_abort() {
		oc_restore_cleanup
		exit 1
	}
	restore_committed=0
	trap 'oc_restore_cleanup' EXIT
	trap 'oc_restore_abort' INT TERM HUP

	rm -f "$terr" 2>/dev/null
	if ! tar -xzf "$p" -C "$stage" 2>"$terr"; then
		rm -rf "$stage"
		die_json "解压失败：$(head -n1 "$terr" 2>/dev/null)"
	fi
	rm -f "$terr"

	# 4b) 演练模式：解压成功 + 内容核对通过就收工，不碰线上任何东西
	if [ "$dry" = "1" ]; then
		local _files _dirs _has_cfg _has_env _has_info _sess _ok=1
		_files="$(find "$stage" -type f 2>/dev/null | wc -l | tr -d ' \r\n')"
		_dirs="$(find "$stage" -type d 2>/dev/null | wc -l | tr -d ' \r\n')"
		case "$_files" in ''|*[!0-9]*) _files=0 ;; esac
		case "$_dirs" in ''|*[!0-9]*) _dirs=0 ;; esac
		[ -f "$stage/BACKUP-INFO" ] && _has_info=1 || _has_info=0
		[ -f "$stage/home/.openclaw/openclaw.json" ] && _has_cfg=1 || _has_cfg=0
		[ -f "$stage/home/.openclaw/.env" ] && _has_env=1 || _has_env=0
		_sess="$(find "$stage/home/.openclaw" -path '*sessions*' -type f 2>/dev/null | wc -l | tr -d ' \r\n')"
		case "$_sess" in ''|*[!0-9]*) _sess=0 ;; esac
		# 内容核对的判据：有清单、有主配置、文件数不为 0。
		# 缺任何一项都说明归档是空的或结构不对 —— 那才是真正需要告诉用户的。
		[ "$_has_info" = "1" ] && [ "$_has_cfg" = "1" ] && [ "$_files" -gt 0 ] || _ok=0
		oc_rmtree "$stage"
		trap - EXIT INT TERM HUP
		if [ "$_ok" = "1" ]; then
			printf '{"ok":true,"dryRun":true,"file":"%s","files":%s,"dirs":%s,"has_config":%s,"has_env":%s,"sessions":%s}\n' \
				"$(basename "$p")" "$_files" "$_dirs" \
				"$([ "$_has_cfg" = 1 ] && echo true || echo false)" \
				"$([ "$_has_env" = 1 ] && echo true || echo false)" "$_sess"
			return 0
		fi
		die_json "演练失败：归档解压成功但内容不完整（清单=$_has_info 主配置=$_has_cfg 文件数=$_files）"
	fi

	# 5) UCI 配置
	# 不能整份覆盖：备份来自另一台机器 / 另一个安装目录时，base_dir、
	# state_dir、openclaw_dir 都指向本机不存在的路径，随后 oc_fix_perms
	# 会按这些错路径去 chown（等于白做），新数据仍归 root，网关 EACCES 起不来。
	# 只搬"与路径无关"的设置，路径一律保留本机当前值。
	if [ -f "$stage/etc/config/openclaw" ]; then
		local _k _v
		for _k in port bind auto_start core_dumps npm_registry node_mirror \
			cloud_enabled cloud_period cloud_weekday cloud_hour cloud_minute \
			cloud_keep cloud_encrypt preinstall_providers; do
			_v="$(uci -q -c "$stage/etc/config" get "openclaw.main.$_k" 2>/dev/null)" || continue
			[ -n "$_v" ] || continue
			uci -q set "openclaw.main.$_k=$_v" 2>/dev/null || true
		done
		# commit 失败 = 设置没落盘。不能静默：用户会以为还原成功了。
		if ! uci -q commit openclaw 2>/dev/null; then
			oc_warn "UCI 设置写入失败（commit 返回非 0），端口/镜像源等设置可能未生效"
		fi
		oc_info "已还原非路径类设置（端口/绑定/自启/镜像源/云备份计划）"
	fi

	# 6a) 数据目录（整体替换，先移到一边以便失败回滚）
	if [ -d "$stage/home/.openclaw" ]; then
		mkdir -p "$home" 2>/dev/null
		# 名字带 PID：既不与上一次中断留下的残留同名（否则下面那句 rm -rf
		# 会把唯一一份原数据删掉），也让中断 trap 能精确回滚。
		old="$home/.openclaw.pre-restore.$$"
		rm -rf "$old" 2>/dev/null
		if [ -d "$data" ]; then
			if mv "$data" "$old" 2>/dev/null; then
				moved=1
			else
				# mv 失败必须立刻中止：若继续 cp -a 而 $data 仍在，
				# 内容会被嵌成 $data/.openclaw，还原结果静默错误。
				rm -rf "$stage"
				die_json "无法移动现有数据目录 $data（原数据未改动，已中止）"
			fi
		fi
		if ! cp -a "$stage/home/.openclaw" "$data" 2>/dev/null; then
			rm -rf "$data" 2>/dev/null
			[ "$moved" = "1" ] && mv "$old" "$data" 2>/dev/null && moved=0
			rm -rf "$stage"
			die_json "写入数据目录失败，已回滚到还原前状态"
		fi
		# 这里**不能**删 $old：还原出来的可能是不兼容的旧 schema，
		# 网关起不来时这份旧数据是唯一的退路。等下面确认服务真的起来了再删。
	else
		oc_warn "备份里没有 home/.openclaw，数据目录保持不变"
	fi

	# 6b) 定时任务：备份里记的 openclaw 行写回 crontab
	# 放在数据目录恢复**之后**：写 crontab 是不可回滚的副作用，
	# 若数据恢复失败把旧数据挪回去，crontab 不该已经被改过。
	# 这些行不在数据目录内，不写回就等于"恢复后云备份静默消失"。
	# ⚠️ 暂存目录必须活到 6b / 6c 读完 crontab.txt、plugins.txt 之后才能回收
	#    （见 6c 段末尾的 oc_rmtree）。此处提前删除会让两个分支恒假。
	# 外部凭据与插件恢复：目标由当前设备路径推导，旧归档无新增目录时跳过。
	local _ext _src _dst _parent _plugin _cloud_file _cloud_tmp
	for _ext in secure/delpass cloud/pass cloud/home; do
		_src="$stage/$_ext"
		[ -e "$_src" ] || continue
		case "$_ext" in
			secure/delpass|cloud/pass) [ -f "$_src" ] || die_json "扩展凭据条目类型错误" ;;
			cloud/home) [ -d "$_src" ] || die_json "云登录目录条目类型错误" ;;
		esac
		_dst="$base/$_ext"
		_parent="$(dirname "$_dst")"
		mkdir -p "$_parent" 2>/dev/null || die_json "扩展凭据目标不可用"
		if [ -d "$_src" ]; then
			oc_rmtree "$_dst"
			cp -a "$_src" "$_parent/" 2>/dev/null || die_json "云登录态恢复失败"
		else
			_cttmp="$_dst.restore.$$"
			rm -f "$_cttmp" 2>/dev/null
			cp -p "$_src" "$_cttmp" 2>/dev/null && mv "$_cttmp" "$_dst" 2>/dev/null || { rm -f "$_cttmp"; die_json "扩展凭据恢复失败"; }
		fi
	done
	if [ -d "$stage/plugins" ]; then
		_plugroot="$(oc_oc_dir)/lib/node_modules"
		mkdir -p "$_plugroot" 2>/dev/null || die_json "插件目录不可用"
		for _plugin in "$stage/plugins/global"/* "$stage/plugins"/*; do
			case "${_plugin#"$stage/plugins/"}" in global|nested) continue ;; esac
			[ -d "$_plugin" ] || continue
			_dst="$_plugroot/$(basename "$_plugin")"
			_plugin_target="${_dst}.restore.$$"
			oc_rmtree "$_plugin_target"
			cp -a "$_plugin" "$_plugin_target" 2>/dev/null || die_json "插件恢复失败"
			[ -d "$_dst" ] && mv "$_dst" "${_dst}.pre-restore.$$" 2>/dev/null || true
			mv "$_plugin_target" "$_dst"
			# 2>/dev/null || die_json "插件恢复失败"
		done
		if [ -d "$stage/plugins/nested/openclaw" ]; then
			mkdir -p "$(oc_oc_dir)/lib/node_modules/openclaw/node_modules" || die_json "嵌套插件目录不可用"
			for _plugin in "$stage/plugins/nested/openclaw"/*; do
				[ -d "$_plugin" ] || continue
				_dst="$(oc_oc_dir)/lib/node_modules/openclaw/node_modules/$(basename "$_plugin")"
				oc_rmtree "$_dst"
				cp -a "$_plugin" "$(dirname "$_dst")/" 2>/dev/null || die_json "嵌套插件恢复失败"
			done
		fi
	fi

	# cloud/bin 是当前设备上的云组件安装目录，不信任归档里的路径配置。
	# 仅恢复归档中的普通文件；先组装到同父目录的临时目录，再原子替换旧目录。
	# 这样失败时旧目录仍在，且旧归档没有该目录时完全跳过。
	_cloud_target="$base/cloud/bin"
	if [ -e "$stage/cloud/bin" ] || [ -L "$stage/cloud/bin" ]; then
		[ -d "$stage/cloud/bin" ] || die_json "云组件目录条目类型错误"
		cloud_bin_target="$_cloud_target"
		_cloud_tmp="$_cloud_target.restore.$$"
		oc_rmtree "$_cloud_tmp"
		mkdir -p "$_cloud_tmp" 2>/dev/null || die_json "无法创建云组件恢复暂存目录"
		for _cloud_file in "$stage/cloud/bin"/*; do
			[ -e "$_cloud_file" ] || [ -L "$_cloud_file" ] || continue
			[ -f "$_cloud_file" ] && [ ! -L "$_cloud_file" ] || die_json "云组件归档包含非普通文件"
			cp -p "$_cloud_file" "$_cloud_tmp/$(basename "$_cloud_file")" 2>/dev/null || die_json "云组件文件恢复失败"
		done
		chmod 700 "$_cloud_tmp" 2>/dev/null || true
		for _cloud_file in "$_cloud_tmp"/*; do
			[ -f "$_cloud_file" ] || continue
			chmod 700 "$_cloud_file" 2>/dev/null || true
			chown root:root "$_cloud_file" 2>/dev/null || true
		done
		if [ -d "$cloud_bin_target" ] && [ ! -L "$cloud_bin_target" ]; then
			cloud_bin_old="$_cloud_target.pre-restore.$$"
			oc_rmtree "$cloud_bin_old"
			mv "$cloud_bin_target" "$cloud_bin_old" 2>/dev/null || { oc_rmtree "$_cloud_tmp"; die_json "无法移动旧云组件目录（原目录未改动）"; }
			cloud_bin_moved=1
		elif [ -e "$cloud_bin_target" ] || [ -L "$cloud_bin_target" ]; then
			oc_rmtree "$_cloud_tmp"
			die_json "云组件目标不是安全目录"
		fi
		if ! mv "$_cloud_tmp" "$cloud_bin_target" 2>/dev/null; then
			[ "$cloud_bin_moved" = "1" ] && mv "$cloud_bin_old" "$cloud_bin_target" 2>/dev/null && cloud_bin_moved=0
			oc_rmtree "$_cloud_tmp"
			die_json "云组件目录替换失败，旧目录已保留"
		fi
		# Keep the old tree until the restored gateway is confirmed healthy.
		# The EXIT/abort cleanup will restore it if a later step fails.
		cloud_bin_status="restored"
	fi
	oc_harden_root_paths "$base"

	if [ -s "$stage/crontab.txt" ]; then
		_ct="${OC_CRONTAB:-/etc/crontabs/root}"
		_ctdir="$(dirname "$_ct")"
		if [ -d "$_ctdir" ]; then
			# 先去掉现有的 openclaw 行（避免重复），再追加备份里的。
			# 用同目录临时文件 + mv：crond 正在读这个文件。
			_cttmp="$_ctdir/.openclaw-restore.$$"
			if [ -f "$_ct" ]; then
				grep -vF '# openclaw' "$_ct" >"$_cttmp" 2>/dev/null || : >"$_cttmp"
			else
				: >"$_cttmp"
			fi
			cat "$stage/crontab.txt" >>"$_cttmp" 2>/dev/null
			if [ -s "$_cttmp" ] && chmod 600 "$_cttmp" 2>/dev/null && mv "$_cttmp" "$_ct" 2>/dev/null; then
				oc_info "已恢复定时任务（$(wc -l <"$stage/crontab.txt" | tr -d ' ') 行）"
				# 让 crond 重新加载：不重启也能生效，但部分固件需要 HUP
				[ -x /etc/init.d/cron ] && /etc/init.d/cron reload >/dev/null 2>&1 || true
			else
				rm -f "$_cttmp" 2>/dev/null
				oc_warn "定时任务未能写回，请手动把备份里的 crontab.txt 内容加回 $_ct"
			fi
		fi
	fi

	# 6c) 插件清单：插件装在程序目录，不在备份里 —— 明确告诉用户要重装哪些。
	# 不静默跳过：用户会以为"恢复完就一模一样了"，直到某个 skill 用不了才发现。
	if [ -s "$stage/plugins.txt" ]; then
		_pl="$(grep -v '^#' "$stage/plugins.txt" 2>/dev/null | grep -v '^$' | tr '\n' ' ')"
		if [ -n "$_pl" ]; then
			oc_warn "备份里记录了这些插件（装在程序目录，未随数据备份）：$_pl"
			oc_warn "若刚重装过 OpenClaw，请在「模型」页重新安装上述插件，否则对应 provider 不可用"
		fi
	fi

	# 6c 之后才回收暂存目录：6b / 6c 需要读 $stage 下的两个清单。
	# 用 oc_rmtree（lib.sh），不新增 rm -rf。失败路径由 EXIT trap
	# oc_restore_cleanup 兜底，这里只管正常路径。
	oc_rmtree "$stage"

	# 7) 凭据文件重新收紧权限，并修正属主
	[ -f "$data/.env" ] && chmod 600 "$data/.env" 2>/dev/null
	oc_fix_perms >/dev/null 2>&1

	# 8) 起网关，并**等到端口真的应答**才算成功。
	# 原来只判断 start 的返回值：procd 的 start 是异步的，立刻返回 0，
	# 于是无论网关能不能起来都报「重启成功」。冷启动实测 28-90 秒。
	local started=0 port
	port="$(uci_get main.port 18789)"
	case "$port" in ''|*[!0-9]*) port=18789 ;; esac
	if [ -x /etc/init.d/openclaw ]; then
		/etc/init.d/openclaw start >/dev/null 2>&1
		local _i=0
		while [ "$_i" -lt 120 ]; do
			if oc_gateway_pids >/dev/null 2>&1 && [ -n "$(oc_gateway_pids)" ]; then
				if command -v curl >/dev/null 2>&1; then
					# 判据与状态页同一套（oc_http_answers）：任意 HTTP 状态码都算起来，
					# 两种协议都试。原先只认 2xx/3xx 且只探明文：网关启用了 gateway.tls
					# （2026.12）或 / 需要鉴权时，这里会白等满 120 秒再判「没起来」。
					if oc_http_answers "$port" loopback; then
						started=1; break
					fi
				else
					# 没有 curl：无法验端口。等 5 秒再确认进程仍在，
					# 否则"起来后又崩"会被误判为还原成功、随后删掉旧数据。
					sleep 5
					if [ -n "$(oc_gateway_pids)" ]; then
						started=1; break
					fi
				fi
			fi
			sleep 1
			_i=$((_i + 1))
		done
	fi

	if [ "$started" != "1" ] && { [ "$moved" = "1" ] || [ "$cloud_bin_moved" = "1" ]; }; then
		# 起不来时统一走事务回滚；EXIT trap 只负责兜底，避免重复删除或恢复。
		oc_warn "还原后网关未能启动，正在回滚到还原前状态"
		oc_restore_rollback
		if [ "$rollback_rc" = "0" ]; then
			/etc/init.d/openclaw restart >/dev/null 2>&1
			bk_detail "$(basename "$p")"
			die_json "还原后网关未能启动（可能是不兼容的旧 schema），已自动回滚到还原前状态。还原前安全快照：${safety_file:-无}"
		fi
		bk_detail "$(basename "$p")"
		die_json "还原后网关未能启动，且自动回滚失败；事务日志、旧目录和暂存目录已保留（安全快照：${safety_file:-无}）"
	fi

	# Commit only after old copies are removed successfully; otherwise the
	# journal and rollback state remain available for safe manual recovery.
	if [ "$moved" = "1" ]; then
		oc_rmtree "$old" || die_json "还原成功但无法清理旧数据目录，事务日志已保留：$restore_journal"
		moved=0
	fi
	if [ "$cloud_bin_moved" = "1" ]; then
		oc_rmtree "$cloud_bin_old" || die_json "还原成功但无法清理旧云组件目录，事务日志已保留：$restore_journal"
		cloud_bin_moved=0
	fi
	if ! oc_rmtree "$restore_journal"; then
		bk_detail "$(basename "$p")"
		die_json "还原已完成但无法删除事务日志，日志已保留：$restore_journal"
	fi
	restore_committed=1

	blog "已从备份还原：$(basename "$p")"
	bk_detail "$(basename "$p")"
	bk_finish_ok
	printf '{"ok":true,"file":"%s","safety_backup":"%s","restarted":%s,"cloud_bin":"%s"}\n' \
		"$(jstr "$(basename "$p")")" "$(jstr "$safety_file")" \
		"$([ "$started" = "1" ] && echo true || echo false)" "$(jstr "$cloud_bin_status")"
}

# ---------------------------------------------------------------- delete
cmd_delete() {
	local in="$1" p
	[ -n "$in" ] || die_json "未指定备份文件"
	p="$(oc_backup_resolve "$in")" || die_json "非法的备份文件引用：$in"
	# 审计：$p 已是解析后的绝对路径，日志里只记文件名（与 create/verify 口径一致）。
	# 放在解析之后、真正删除之前：解析失败的非法调用不产生记录，失败分支统一由
	# die_json 记 FAIL，这里不重复记。
	bk_begin DELETE "$(basename "$p")"
	# 只允许删备份目录里的文件（oc_backup_resolve 已保证），再确认一次
	case "$p" in
		"$(backup_dir)"/*) ;;
		*) die_json "只允许删除备份目录内的文件" ;;
	esac
	rm -f "$p" || die_json "删除失败"
	bk_finish_ok
	printf '{"ok":true,"file":"%s"}\n' "$(jstr "$(basename "$p")")"
}

# ---------------------------------------------------------------- dispatch
case "${1:-}" in
	create)  shift; cmd_create "$@" ;;
	list)    cmd_list ;;
	verify)  shift; cmd_verify "$@" ;;
	restore) shift; cmd_restore "$@" ;;
	delete)  shift; cmd_delete "$@" ;;
	path)    backup_dir; printf '\n' ;;
	*)
		cat <<EOF
Usage: backup.sh {create [--name n] [--no-workspace]|list|verify <f>|restore <f> [--no-safety]|delete <f>|path}
EOF
		exit 1
		;;
esac
