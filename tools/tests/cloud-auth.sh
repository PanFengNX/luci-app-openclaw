#!/bin/sh
# cloud-auth.sh — bdpan 3.9.0「统一授权入口」：登录三步与业务命令的授权状态
#
# 背景（2026-12-04 真机，bdpan 3.9.0）：
#   百度网盘上传「又有问题」。现场：
#     * `bdpan login --get-auth-url`（插件原来的登录方式）被直接拒绝：
#         Error: ⚠️ Skill 版本提示 … 当前使用的是旧版百度网盘 Skill，授权流程已升级。
#     * whoami 是 authenticated:false —— 登录态已经没了。
#     * `bdpan ls`（以及上传）在未登录时返回 rc=1 + status=confirmation_required，
#       插件不认识这个状态，只会把一坨 JSON 当错误抛出来。
#   3.9.0 起登录是：login --json --skill-name baidu-drive --skill-version 1.7.8
#   --auth-flow cli [--auth-confirmed]，结果用 data.status 表达。
#
# 退出码：0 = 全部通过；1 = 有失败

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
PROJ="${1:-$(cd "$HERE/../.." && pwd)}"
PY=""
for cand in python3 python "${HOME:-}/.workbuddy/binaries/python/versions/3.13.12/python.exe"; do
	if command -v "$cand" >/dev/null 2>&1 || [ -x "$cand" ]; then PY="$cand"; break; fi
done
[ -n "$PY" ] || { echo "    跳过：找不到 python"; exit 0; }

"$PY" - "$PROJ" <<'PYEOF'
import json
import pathlib
import re
import subprocess
import sys
import tempfile

PROJ = pathlib.Path(sys.argv[1])
NL = chr(10)
src = (PROJ / 'root/usr/libexec/openclaw/cloud.sh').read_text(encoding='utf-8')
lib = (PROJ / 'root/usr/libexec/openclaw/lib.sh').read_text(encoding='utf-8')
ctl = (PROJ / 'luasrc/controller/openclaw.lua').read_text(encoding='utf-8')
view = (PROJ / 'luasrc/view/openclaw/backup.htm').read_text(encoding='utf-8')

total = 0
fails = []


def check(name, cond, extra=''):
    global total
    total += 1
    print(('  ok   ' if cond else '  FAIL ') + name)
    if not cond:
        fails.append(name)
        if extra != '':
            print('       ' + str(extra)[:320])


def func(name):
    return func_in(src, name)


def func_in(text, name):
    # 按行号切函数体：下一个顶层函数定义即为结束（函数体里的 awk 程序含花括号，
    # 不能靠大括号配对）。
    lines = text.splitlines()
    starts = [(i, m.group(1)) for i, l in enumerate(lines)
              for m in [re.match(r'^([a-z_][a-z0-9_]*)\(\)\s*\{', l)] if m]
    for idx, (ln, nm) in enumerate(starts):
        if nm == name:
            end = starts[idx + 1][0] if idx + 1 < len(starts) else len(lines)
            return NL.join(lines[ln:end])
    return ''


def between(text, a, b):
    """text 里 a 到 b 之间的一段；任一端找不到时返回空串（改动前的代码没有这些段落，
    这时应当判失败，而不是让整组测试在这里崩掉）。"""
    i = text.find(a)
    if i < 0:
        return ''
    j = text.find(b, i)
    return text[i:j] if 0 <= j <= i + 20000 else text[i:i + 4000]


def P(p):
    s_ = pathlib.Path(p).as_posix()
    return '/c' + s_[2:] if len(s_) > 1 and s_[1] == ':' else s_


def code(fn):
    return NL.join(l for l in fn.split(NL) if l.strip() and not l.lstrip().startswith('#'))


AUTH_URL = 'https://openapi.baidu.com/oauth/2.0/authorize?response_type=cli&client_id=x'
NOTICE = '授权前请先确认安全须知：仅在可信环境授权，以免网盘数据被窃取。' + chr(10) + '是否确认继续百度网盘授权？'

# 桩 bdpan：按 $BD_MODE（new / old）与 $BD_HOME 里的状态文件回应
BD_STUB = r'''#!/bin/sh
printf '%s\n' "$*" >>"$BD_LOG"
D="$BD_HOME"
case "$1" in
	login)
		case "$*" in
			*--help*|*" -h")
				if [ "$BD_MODE" = old ]; then
					printf 'Usage:\n  bdpan login [flags]\n\nFlags:\n      -accept-disclaimer\n      -get-auth-url\n      -set-code string\n'
				else
					printf 'Usage:\n  bdpan login [flags]\n\nFlags:\n      -auth-confirmed    是否已确认安全须知\n  -auth-flow string   授权流程（cli）\n      -json\n  -skill-name string\n  -skill-version string\n'
				fi
				exit 0 ;;
		esac
		if [ "$BD_MODE" = old ]; then
			case "$*" in
				*--get-auth-url*) printf '请打开以下链接授权：https://pan.baidu.com/disk/main/log?_auth=abc\n' ;;
				*--set-code*) : >"$D/authed"; printf '授权成功\n' ;;
			esac
			exit 0
		fi
		conf=0
		case "$*" in *--auth-confirmed*) conf=1 ;; esac
		[ -f "$BD_BADURL" ] && bad=1 || bad=0
		if [ -f "$D/authed" ]; then
			printf '{"code":0,"data":{"status":"authenticated","message":"已登录"},"error":""}\n'; exit 0
		fi
		if [ -f "$D/pending" ]; then
			rm -f "$D/pending"; : >"$D/authed"
			printf '{"code":0,"data":{"status":"authenticated","message":"登录成功"},"error":""}\n'; exit 0
		fi
		if [ "$conf" = 0 ] || [ "$bad" = 1 ]; then
			printf '{"code":2,\n  "data": {\n    "status": "confirmation_required",\n    "message": "%s\\n"\n  },\n  "error": "授权前请先确认安全须知"\n}\n' "$BD_NOTICE"
			exit 1
		fi
		printf '{"code":2,"data":{"status":"authorization_required","auth_url":"%s","message":"当前任务尚未执行。"},"error":"需要授权"}\n' "$BD_URL"
		exit 1 ;;
	whoami)
		if [ -f "$D/authed" ]; then
			printf '{\n  "authenticated": true,\n  "user_name": "panfeng1025"\n}\n'
		else
			printf '{\n  "authenticated": false\n}\n'
		fi
		exit 0 ;;
	ls)
		if [ -f "$D/authed" ]; then printf '[{"name":"openclaw-backups"}]\n'; exit 0; fi
		printf '{"code":2,"data":{"status":"confirmation_required","message":"授权前请先确认安全须知"},"error":"授权前请先确认安全须知"}\n'
		exit 1 ;;
esac
exit 0
'''

COMMON_STUBS = NL.join([
    'oc_timeout() { shift; "$@"; }',
    'clock_status_cache_drop() { :; }',
    'cloud_redact() { cat; }',
    'oc_cut_utf8() { n="$1"; shift; cut -c1-"$n" 2>/dev/null || cat; }',
    'cloud_tmp_cleanup() { :; }',
    'cloud_fail_reason() { printf \'{"ok":false,"reason":"%s","error":"%s"}\\n\' "$1" "$2"; exit "${3:-1}"; }',
    'cloud_secure_reason() { printf missing; }',
])


def run(name, mode, confirm=None, pre=None, body='cmd_login 0', old_url=None, badurl=False,
        url=AUTH_URL, notice=NOTICE, call_ls=False):
    """跑一个场景：返回 (rc, stdout, bdpan 收到的参数列表)。"""
    with tempfile.TemporaryDirectory() as td:
        d = pathlib.Path(td)
        (d / 'bin').mkdir()
        (d / 'home').mkdir()
        (d / 'bd').write_text(BD_STUB, encoding='utf-8', newline=NL)
        subprocess.run(['sh', '-c', 'chmod +x "$0"', P(d / 'bd')], check=False)
        for f in (pre or []):
            (d / 'home' / f).write_text('', encoding='utf-8')
        script = NL.join([
            '#!/bin/sh',
            'BD_MODE=' + repr(mode), 'BD_HOME=' + repr(P(d / 'home')), 'BD_LOG=' + repr(P(d / 'log')),
            'BD_URL=' + repr(url), 'BD_NOTICE=' + repr(notice), 'BD_BADURL=' + ('1' if badurl else ''),
            'OC_RUNDIR=' + repr(P(d)), 'OC_CLOUD_HOME=' + repr(P(d / 'home')),
            'export BD_MODE BD_HOME BD_LOG BD_URL BD_NOTICE OC_RUNDIR OC_CLOUD_HOME',
            'export BD_BADURL',
            'cloud_bin_ready() { printf %s ' + repr(P(d / 'bd')) + '; }',
            COMMON_STUBS,
            # 转义用真的：安全须知原文带换行，JSON 必须仍然合法
            'jstr() { oc_json_str "${1:-}"; }',
            'oc_warn() { :; }',
            'cloud_fail() { printf \'{"ok":false,"error":"%s"}\\n\' "$(jstr "${1:-未知错误}")"; exit "${2:-1}"; }',
            'oc_safe_url() { case "$1" in http://*|https://*) return 0 ;; *) return 1 ;; esac; }',
            func_in(lib, 'oc_json_str'), func('cloud_fail'),
            func('cloud_login_flag_error'),
            func('cloud_run'), func('cloud_login_has_flag'), func('cloud_login_err'),
            func('cloud_json_scalar'), func('cloud_whoami_user'), func('cloud_unified_auth'),
            func('cloud_login_url_get'), func('cloud_login_exec'), func('cloud_login_flags'),
            func('cloud_auth_required'), func('cloud_auth_required_text'),
            func('cloud_ls_tsv'), func('cloud_ls_empty_state'), func('cloud_ls_not_logged_in'),
            func('cmd_login_url'), func('cmd_login'), func('cmd_login_code'), func('cmd_ls'),
            'OC_CLOUD_REMOTE=openclaw-backups',
            'cloud_tail_err() { tail -n "${2:-5}" "$1"; }',
            body,
        ]) + NL
        f = d / 'j.sh'
        f.write_text(script, encoding='utf-8', newline=NL)
        p = subprocess.run(['sh', str(f)], capture_output=True, text=True, timeout=120)
        log = (d / 'log').read_text(encoding='utf-8') if (d / 'log').exists() else ''
        return p.returncode, p.stdout, p.stderr, log


def js(out):
    try:
        return json.loads(out.strip().splitlines()[-1])
    except Exception:
        return None


# ---------------------------------------------------------------- 登录三步（行为）
rc, out, err, log = run('s1', 'new', body='cmd_login 0')
j = js(out)
check('第 1 步（未登录，confirm=0）-> confirmation_required，并带上安全须知原文',
      rc == 0 and j and j.get('ok') is True and j.get('state') == 'confirmation_required'
      and '仅在可信环境授权' in (j.get('message') or '') and chr(10) in (j.get('message') or ''), (out, err)[:2])
first = [l for l in log.splitlines() if l.startswith('login ') and '--help' not in l]
check('第 1 步的命令：统一授权入口的参数齐全，且不带 --auth-confirmed',
      len(first) == 1 and all(k in first[0] for k in ('login --json', '--no-check-update', '--skill-name baidu-drive',
                                                      '--skill-version 1.7.8', '--auth-flow cli'))
      and '--auth-confirmed' not in first[0], first)
check('探测用的是 login --help（看用法里有没有 --auth-flow）',
      any(l.startswith('login --help') for l in log.splitlines()), log[:300])

rc, out, err, log = run('s2', 'new', body='cmd_login 1')
j = js(out)
check('第 2 步（用户已同意，confirm=1）-> authorization_required + 授权链接',
      rc == 0 and j and j.get('state') == 'authorization_required' and j.get('url') == AUTH_URL, (out, err)[:2])
second = [l for l in log.splitlines() if l.startswith('login ') and '--help' not in l]
check('第 2 步的命令带 --auth-confirmed（只有用户点了「同意」才会出现）',
      len(second) == 1 and '--auth-confirmed' in second[0] and second[0].index('--auth-flow cli') < second[0].index('--auth-confirmed'), second)

# 模拟「用户已经在网页上完成授权」：CLI 手里有一个待领取的 key
rc, out, err, log = run('s3', 'new', pre=['pending'], body='cmd_login 0')
j = js(out)
check('第 3 步（网页已授权，confirm=0）-> 领取凭据，authenticated，并带回用户名',
      rc == 0 and j and j.get('state') == 'authenticated' and j.get('user') == 'panfeng1025', (out, err)[:2])
third = [l for l in log.splitlines() if l.startswith('login ') and '--help' not in l]
check('第 3 步的命令不带 --auth-confirmed（领取不需要重新确认）',
      len(third) == 1 and '--auth-confirmed' not in third[0], third)

rc, out, err, log = run('s4', 'new', pre=['authed'], body='cmd_login 0')
j = js(out)
check('已登录时直接 authenticated，不要求确认', rc == 0 and j and j.get('state') == 'authenticated', (out, err)[:2])

rc, out, err, log = run('s5', 'new', pre=['authed'], body='cmd_login 1')
j = js(out)
check('已登录时即使带 confirm=1 也只是 authenticated（不会重复发链接）',
      rc == 0 and j and j.get('state') == 'authenticated', (out, err)[:2])

# ---------------------------------------------------------------- 失败与拒绝
rc, out, err, log = run('badconfirm', 'new', body='cmd_login 2')
j = js(out)
check('confirm 只接受 0 / 1（其它值在调用组件之前就拒绝）',
      rc != 0 and j and j.get('ok') is False and 'confirm' in (j.get('error') or '') and 'login --json' not in log, (out, log)[:2])

rc, out, err, log = run('badurl2', 'new', url='https://example.invalid/auth?x=1', pre=['confirmed_once'], body='cmd_login 1')
j = js(out)
check('授权链接不是百度域名 -> 拒绝，不把链接交给页面',
      rc != 0 and j and j.get('ok') is False and 'state' not in (j or {}) and 'url' not in (j or {}), (out, err)[:2])

rc, out, err, log = run('noturl', 'new', notice='', url='not-a-url', body='cmd_login 1')
check('组件返回无法识别的结果 -> ok:false，并带上退出码与原因，不假装成功',
      rc != 0 and (js(out) or {}).get('ok') is False, (out, err)[:2])

# ---------------------------------------------------------------- 旧版本组件
rc, out, err, log = run('old', 'old', body='cmd_login 0')
j = js(out)
old_cmd = [l for l in log.splitlines() if l.startswith('login ') and '--help' not in l and not l.endswith(' -h')]
check('老版本组件：走旧流程，state=legacy + 授权链接',
      rc == 0 and j and j.get('state') == 'legacy' and 'pan.baidu.com' in (j.get('url') or ''), (out, err)[:2])
check('老版本组件：命令是 login --accept-disclaimer --get-auth-url（原行为不变）',
      len(old_cmd) == 1 and '--get-auth-url' in old_cmd[0] and '--auth-flow' not in old_cmd[0], old_cmd)

rc, out, err, log = run('oldcode', 'old', body='cmd_login_code abcd1234')
j = js(out)
check('老版本组件：提交授权码仍然可用', rc == 0 and j and j.get('ok') is True, (out, err)[:2])

rc, out, err, log = run('newcode', 'new', body='cmd_login_code abcd1234')
j = js(out)
check('新版本组件：提交授权码 -> 明确指引到新流程（不把「Skill 版本提示」甩给用户）',
      rc != 0 and j and j.get('ok') is False and '我已完成授权' in (j.get('error') or ''), (out, err)[:2])

# ---------------------------------------------------------------- 业务命令的授权状态
rc, out, err, log = run('ls', 'new', body='cmd_ls')
j = js(out)
check('列目录遇到 confirmation_required -> ok:true + 空列表 + 中性提示（不是红色错误）',
      rc == 0 and j and j.get('ok') is True and j.get('data') == [] and '尚未登录' in (j.get('note') or ''), (out, err)[:2])
rc, out, err, log = run('ls-ok', 'new', pre=['authed'], body='cmd_ls')
j = js(out)
check('已登录时列目录正常返回', rc == 0 and j and j.get('ok') is True and isinstance(j.get('data'), list), (out, err)[:2])

# cmd_login_url（旧端点）在新组件上：如实报错而不是成功
rc, out, err, log = run('oldurl-new', 'new', body='cmd_login_url')
j = js(out)
check('旧端点 login-url 在新组件上 -> ok:false（不会给出一个假链接）',
      rc != 0 and (j is None or j.get('ok') is False), (out, err)[:2])

# ---------------------------------------------------------------- 判定函数
with tempfile.TemporaryDirectory() as td:
    d = pathlib.Path(td)
    f = d / 'judge.sh'
    f.write_text(NL.join(['#!/bin/sh', func('cloud_auth_required'),
                          'cloud_auth_required "$1"; echo "rc=$?"']), encoding='utf-8', newline=NL)
    for label, text, want in (('confirmation_required', 'x confirmation_required y', 0),
                              ('authorization_required', '"status":"authorization_required"', 0),
                              ('带换行的 JSON', '{\n "status": "confirmation_required"\n}', 0),
                              ('目录不存在', 'Error: 找不到指定的文件或目录（错误码 -9）', 1),
                              ('网络超时', 'Error: timeout', 1),
                              ('空串', '', 1)):
        p = subprocess.run(['sh', P(f), text], capture_output=True, text=True, timeout=30)
        check('cloud_auth_required：%s -> %s' % (label, '需要授权' if want == 0 else '不是授权问题'),
              ('rc=%d' % want) in p.stdout, p.stdout + p.stderr)

    f.write_text(NL.join(['#!/bin/sh', func('cloud_ls_not_logged_in'),
                          'cloud_ls_not_logged_in "$1"; echo "rc=$?"']), encoding='utf-8', newline=NL)
    for label, text, want in (('3.9.0 的 confirmation_required', '"status":"confirmation_required"', 0),
                              ('3.9.0 的 authorization_required', '"status":"authorization_required"', 0),
                              ('旧的未登录措辞', '请先登录', 0),
                              ('目录不存在（不能被当成未登录）', '找不到指定的文件或目录（错误码 -9）', 1)):
        p = subprocess.run(['sh', P(f), text], capture_output=True, text=True, timeout=30)
        check('cloud_ls_not_logged_in：%s' % label, ('rc=%d' % want) in p.stdout, p.stdout + p.stderr)

    # cloud_json_scalar 的层级参数（默认行为不变）
    f.write_text(NL.join(['#!/bin/sh', func('cloud_json_scalar'),
                          'cloud_json_scalar "$1" "$2" "${3:-1}"']), encoding='utf-8', newline=NL)
    j = d / 'x.json'
    j.write_text('{"status":"outer","message":"m0","data":{"status":"inner","message":"m1\\nline2"}}', encoding='utf-8')
    p = subprocess.run(['sh', P(f), P(j), 'status'], capture_output=True, text=True, timeout=30)
    check('cloud_json_scalar：不给层级时仍取第 1 层（原有行为不变）', p.stdout == 'outer' + NL, repr(p.stdout))
    p = subprocess.run(['sh', P(f), P(j), 'status', '2'], capture_output=True, text=True, timeout=30)
    check('cloud_json_scalar：层级 2 取到 data.status', p.stdout == 'inner' + NL, repr(p.stdout))
    p = subprocess.run(['sh', P(f), P(j), 'auth_url', '2'], capture_output=True, text=True, timeout=30)
    check('cloud_json_scalar：键不存在 -> 空（不串到别的键）', p.stdout.strip() == '', repr(p.stdout))
    p = subprocess.run(['sh', P(f), P(j), 'message', '2'], capture_output=True, text=True, timeout=30)
    check('cloud_json_scalar：第 2 层的字符串正常解转义', p.stdout == 'm1' + NL + 'line2' + NL, repr(p.stdout))

# ---------------------------------------------------------------- 上传：授权问题不删远端
up = code(func('cloud_upload_file'))
check('上传失败时先判断是不是授权问题，再谈删除远端残留',
      0 <= up.find('cloud_auth_required "$(cat "$tmp"') < up.find('cloud_rm_remote "$remote_name"'), '')
check('上传遇到授权问题：直接给出「去重新登录」的指引',
      'cloud_fail "$(cloud_auth_required_text)"' in up)

# ---------------------------------------------------------------- 静态契约
check('分发里有 login 子命令', re.search(r'(?m)^\tlogin\)\s+shift; cmd_login "\$@" ;;', src) is not None)
lg = code(func('cmd_login'))
check('登录命令里没有任何用户输入进入命令行（参数全是常量）',
      '--skill-name baidu-drive --skill-version 1.7.8 --auth-flow cli' in lg and 'confirm' in lg
      and '$code' not in lg, lg[:600])
check('授权链接只认百度域名', 'https://pan.baidu.com/*|https://*.baidu.com/*' in lg)

lfunc = re.search(r'function api_cloud_login\(\)(.*?)\nend\n', ctl, re.S)
check('控制器有 api_cloud_login', lfunc is not None)
la = lfunc.group(1) if lfunc else ''
check('登录端点必须 POST，且 confirm 只接受 0 / 1',
      'if not is_post() then' in la and 'confirm ~= "0" and confirm ~= "1"' in la and 'cloud_exec("login " .. confirm)' in la)
check('登录端点已注册路由，且不在只读白名单里（不能 GET 调用）',
      '"api", "cloud_login"}' in ctl and not re.search(r'cloud_login\s*=\s*true', ctl))
check('没有把登录端点加进 GET 可调用的清单',
      not re.search(r'(?m)^\s*cloud_login\s*=\s*true', ctl))

check('前端：登录走 post(API.cloud_login)',
      re.search(r'post\(\s*API\.cloud_login', view) is not None and 'cloud_login: \'<%=luci.dispatcher.build_url' in view)
check('前端：只有「同意并继续」按钮发 confirm=1',
      view.count('clLogin(true)') == 1 and "$('btn-cl-agree').onclick" in view
      and "$('btn-cl-login').onclick      = function(){ clLogin(false); };" in view)
check('前端：安全须知原文只进 textContent', "$('cl-confirm-wrap').textContent = msg" in view and 'innerHTML' not in between(view, 'function clLogin(', 'function clLoginCode('))
check('前端：授权链接先验域名再打开', "baidu\\.com\\//i.test(u)" in view or 'baidu\\.com' in between(view, 'function clLogin(', 'function clLoginCode('))
check('前端：旧的「获取授权链接」按钮与函数已移除', 'btn-cl-loginurl' not in view and 'function clLoginUrl(' not in view)
check('前端：登出后清掉登录三步的中间状态', 'clLoginReset();' in between(view, 'function clLogout(', '// ---------------------------------------------------------------- 第三步'))

print('  共 %d 项，失败 %d 项' % (total, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
