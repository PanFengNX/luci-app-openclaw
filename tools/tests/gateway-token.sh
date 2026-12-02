#!/bin/sh
# gateway-token.sh — 首页「复制网关密钥」：留存 / 读取 / 更换
#
# 背景（2026-12-02 真机，OpenClaw 2026.12.1）：
#   首页点「打开控制台」要重新认证。原因是控制台靠地址里的 #token= 自动登录，而
#   插件取不到 token：OpenClaw 把它迁进了密钥库（配置里只剩 SecretRef）。
#   `openclaw secrets store get` 的帮助原话：
#     Read an env-kind value; secret-kind values are write-only
#   官方读取途径 `gateway auth-token --show` 要求交互式终端，设备上又没有 script(1)。
#   所以：趁还知道的时候留一份 root 专属副本；已经读不到时只能换一个新的。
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
import subprocess
import sys
import tempfile

PROJ = pathlib.Path(sys.argv[1])
FILES = {
    'lib': PROJ / 'root/usr/libexec/openclaw/lib.sh',
    'cli': PROJ / 'root/usr/libexec/openclaw/cli.sh',
    'ins': PROJ / 'root/usr/libexec/openclaw/install.sh',
    'ctl': PROJ / 'luasrc/controller/openclaw.lua',
    'view': PROJ / 'luasrc/view/openclaw/status.htm',
}
src = dict((k, p.read_text(encoding='utf-8') if p.exists() else '') for k, p in FILES.items())

fails = []
total = 0


def check(name, cond, extra=''):
    global total
    total += 1
    print(('  ok   ' if cond else '  FAIL ') + name)
    if not cond:
        fails.append(name)
        if extra != '':
            print('       ' + str(extra)[:300])


def func(s, name):
    # shell 函数：`\nname() {` 到第一个顶格的 `}`
    i = s.find('\n' + name + '() {')
    if i < 0:
        return ''
    i += 1
    j = s.find('\n}\n', i)
    return s[i:j + 3] if j > i else ''


def lfunc(s, name):
    # Lua 函数：`function name()` 到第一个顶格的 `end`
    i = s.find('\nfunction ' + name + '()')
    if i < 0:
        return ''
    i += 1
    j = s.find('\nend\n', i)
    return s[i:j + 4] if j > i else ''


def code(fn):
    # 只留代码行。注释里为了解释「为什么不用 X」而提到 X，不能算成用了 X。
    return '\n'.join(l for l in fn.split('\n') if l.strip() and not l.lstrip().startswith('#'))


def sh_run(text, td, name):
    f = td / name
    f.write_text(text, encoding='utf-8', newline='\n')
    p = subprocess.run(['sh', str(f)], capture_output=True, text=True, timeout=120)
    return p.returncode, p.stdout, p.stderr


def posix(p):
    return str(p).replace('\\', '/')


TOK_A = 'a' * 64
TOK_B = 'b' * 64
PLAIN = 'plain-token-0123456789abcdef0123456789'
REF = '{"source":"store","provider":"default","id":"gw-token"}'

# ---------------------------------------------------------------- 静态契约
gt = code(func(src['cli'], 'get_token'))
check('get_token：SecretRef 时读插件留存的副本，不再直接返回空',
      'oc_gwtoken_saved' in gt and "'{'*'}') return 0" not in gt, gt[:600])
check('get_token：配置里是明文时顺手留存一份副本', 'oc_gwtoken_remember "$t"' in gt)

d0 = src['cli'].find('\ttoken-reset)\n')
# 截到下一条 case 分支为止：分支名所在行只有**一个** tab，分支体是两个以上。
disp = src['cli'][d0:d0 + 1200] if d0 >= 0 else ''
cut = len(disp)
for k in range(1, len(disp.split('\n'))):
    line = disp.split('\n')[k]
    if line.startswith('\t') and not line.startswith('\t\t'):
        cut = sum(len(x) + 1 for x in disp.split('\n')[:k])
        break
disp = code(disp[:cut])
check('token-reset：失败必须非 0 退出（否则错误文案会被当成密钥）',
      'token-reset)' in disp and 'exit 1' in disp and 'oc_gwtoken_rotate' in disp
      and 0 <= disp.find('require_safe') < disp.find('oc_gwtoken_rotate'), disp[:500])

rem = code(func(src['lib'], 'oc_gwtoken_write')) + '\n' + code(func(src['lib'], 'oc_gwtoken_remember'))
check('留存副本：umask 077 + 目录 0700 + 文件 0600',
      'umask 077' in rem and 'chmod 700' in rem and 'chmod 600' in rem)
wr = code(func(src['lib'], 'oc_gwtoken_write'))
check('留存副本：先写新文件再原子替换，不留半截密钥；临时名带 pid（并发不互相覆盖）',
      '.new.$$"' in wr and 'mv -f' in wr and 'chmod 600' in wr, wr[:600])
check('留存副本：字符集与长度有硬性限制', '*[!A-Za-z0-9._~+/=-]*' in rem and '-ge 24' in rem)

push = code(func(src['lib'], 'oc_gwtoken_push'))
check('写配置走 config patch --stdin（密钥只经标准输入）',
      'config patch --stdin' in push and 'config set' not in push and '--batch-json' not in push
      and 'TMPDIR=' in push, push[:700])
check('写配置不经 oc_as_user_timeout（无 timeout 命令的设备上它让 --stdin 读到 /dev/null），由外层看门狗负责超时',
      'oc_as_user_timeout' not in push and 'oc_as_user env' in push and 'wait "$pid"' in push
      and 'OC_GWTOKEN_PUSH_TIMEOUT' in push, push[:700])
# 踩过的坑：只在 case 里判断、不先取默认值 -> 变量未设置时看门狗 sleep "" 立刻返回，
# 把刚起来的管道当场杀掉（行为测试里「更换成功」全部变成失败）。这条盯住写法。
check('看门狗超时值先取默认值再校验（否则未设置时等于 0 秒，当场误杀）',
      'OC_GWTOKEN_PUSH_TIMEOUT="${OC_GWTOKEN_PUSH_TIMEOUT:-120}"' in push, push[:700])
pk = code(func(src['lib'], 'oc_gwtoken_patch_kill'))
check('看门狗清理：按 /proc/<pid>/cmdline 精确匹配这条命令，不用 pgrep -f',
      '/proc/' in pk and 'config patch --stdin' in pk and 'pgrep' not in pk, pk[:500])

rot = code(func(src['lib'], 'oc_gwtoken_rotate'))
check('更换：两阶段 —— 暂存 -> 写配置 -> 转正；正式副本只在配置写成功后才变',
      0 <= rot.find('oc_gwtoken_write "$(oc_gwtoken_pending)" "$tok"') < rot.find('oc_gwtoken_push "$tok"')
      < rot.find('mv -f "$(oc_gwtoken_pending)" "$(oc_gwtoken_file)"'), rot[:1500])
check('更换：写配置失败只清暂存，不动正式副本（不存在「副本是未生效密钥」的窗口）',
      'oc_gwtoken_drop_pending' in rot and 'oc_gwtoken_remember' not in rot)
check('更换：stdout 不输出密钥（由 get_token 统一打印）', 'printf' not in rot)
check('更换：认证模式不是 token 就拒绝（不悄悄改掉用户的登录方式）',
      'gateway.auth.mode' in rot and "''|token) ;;" in rot)
rl = code(func(src['lib'], 'oc_gwtoken_remote_linked'))
check('remote 凭据只在「单独配置且没有 remote.url」时一并更新',
      'gateway.remote.url' in rl and 'gateway.remote.token' in rl)

ins_i = src['ins'].find('已生成网关 token（原本缺失）')
check('安装时生成密钥后留存副本',
      0 < ins_i < src['ins'].find('oc_gwtoken_remember "$token"'))

api = code(lfunc(src['ctl'], 'api_token_reset'))
check('控制器：必须 POST + 显式 confirm=1',
      'is_post()' in api and 'confirm' in api and '~= "1"' in api, api[:500])
check('控制器：响应禁止缓存', 'no-store' in api)
check('控制器：只有「退出码 0 且长得像密钥」才当成功',
      'if ok and tok:match(' in api and 'run_capture(SH .. " token-reset")' in api)
check('控制器：端点已注册', '"api", "token_reset"' in src['ctl'])

v = src['view']
js = v[v.find('function gwTokenCopy('):v.find('function loadInfo(){')] if 'function gwTokenCopy(' in v else ''
check('视图：有「复制网关密钥」按钮且已绑定',
      'id="btn-token"' in v and "$('btn-token').onclick = copyGatewayToken;" in v)
check('视图：取不到密钥时先让用户确认，并写明旧密钥失效',
      'window.confirm(msg)' in js and '旧密钥立即失效' in js
      and "post(API.tokenReset, { confirm: '1' }" in js, js[:300])
check('视图：密钥只进剪贴板，不进 innerHTML / localStorage / 地址栏',
      'innerHTML' not in js and 'localStorage' not in js and 'sessionStorage' not in js
      and 'href' not in js and 'gwTokenCopy(tok' in js and 'gwTokenCopy(nt' in js)
check('视图：更换期间按钮置灰，结束后恢复（不会永久卡住）',
      js.find('btn.disabled = true') < js.find('post(API.tokenReset') < js.find('btn.disabled = false'))

# ---------------------------------------------------------------- 行为
FNS = '\n'.join(func(src['lib'], n) for n in (
    'oc_gwtoken_file', 'oc_gwtoken_saved', 'oc_gwtoken_write', 'oc_gwtoken_remember',
    'oc_gwtoken_pending', 'oc_gwtoken_drop_pending', 'oc_gwtoken_forget',
    'oc_gwtoken_remote_linked', 'oc_gwtoken_push', 'oc_gwtoken_rotate')) + '\n' + func(src['cli'], 'get_token')
# 注意：oc_gwtoken_patch_kill 刻意不放进 FNS —— 行为测试里用桩（见 STUB），
# 真函数会去扫 /proc 并杀进程，不能在测试机上跑。它的实现由上面的静态断言盯住。

STUB = r'''
oc_base_dir() { printf '%s' "$BASE"; }
oc_oc_bin() { printf '%s' "$BIN"; }
oc_conf() { printf '%s' "$CONF"; }
oc_home_dir() { printf '%s/home' "$BASE"; }
oc_node_dir() { printf '%s/node' "$BASE"; }
oc_oc_dir() { printf '%s/oc' "$BASE"; }
oc_rand_hex() { printf '%s' "$FAKE_RAND"; }
# 配置取值的桩：JSONMAP 里每行「路径<TAB>值」，没有这一行就当作没有这个键
oc_json_get() { awk -F'\t' -v k="$2" '$1==k{sub(/^[^\t]*\t/,""); print; exit}' "$JSONMAP"; }
# oc_as_user 的桩：记下参数、把标准输入原样存起来、返回预设退出码。
# 它和真实实现一样从**管道**里读标准输入 —— 被测函数把整条管道放到了后台，
# 这一步就是在验证：后台执行时密钥仍然能到达命令的标准输入。
oc_as_user() {
	printf '%s\n' "$@" >"$ARGS_CAP"
	[ -z "${PUSH_HANG:-}" ] || { sleep 60; return 0; }
	cat >"$STDIN_CAP"
	return "$PUSH_RC"
}
# 看门狗清理的桩：只记一笔「被调用过」（真函数不进 FNS，见上面的说明）
oc_gwtoken_patch_kill() { printf 'called\n' >>"$KILL_CAP"; }
'''

JM_REF = '$.gateway.auth.token\t' + REF + '\n'
JM_PLAIN = '$.gateway.auth.token\t' + PLAIN + '\n'
JM_REMOTE = JM_REF + '$.gateway.remote.token\t{"source":"store","provider":"default","id":"r"}\n'
JM_REMOTE_URL = JM_REMOTE + '$.gateway.remote.url\tws://other-gateway.example\n'
JM_PASSWORD = JM_REF + '$.gateway.auth.mode\tpassword\n'


def saved(sub):
    f = sub / 'base/secure/gateway-token'
    return f.read_text(encoding='utf-8').strip() if f.exists() else None


def leftovers(sub):
    return sorted(x.name for x in (sub / 'base/secure').iterdir()
                  if x.name not in ('gateway-token', 'delpass'))


# 被测函数自己的 stdout/stderr 单独落到文件里：测试脚本后面为了断言而 echo 的内容
# 不能和它混在一起，否则「函数不打印密钥」这条断言量的是测试脚本自己。
ROT_BODY = ('oc_gwtoken_rotate >"$ROT_OUT" 2>"$ROT_ERR"; echo "|rc=$?"; echo "err=$OC_GWTOKEN_ERR"; '
            'echo "saved=$(oc_gwtoken_saved)"')


def fields(out):
    return dict(l.split('=', 1) for l in out.splitlines() if '=' in l and not l.startswith('|'))


with tempfile.TemporaryDirectory() as td:
    d = pathlib.Path(td)

    def run(name, body, base_tok=None, jsonmap='', rand=TOK_B, push_rc=0, bin_ok=True,
            hang=False, timeout=None):
        sub = d / name
        base = sub / 'base'
        base.mkdir(parents=True)
        conf = sub / 'openclaw.json'
        conf.write_text('{}', encoding='utf-8')
        binp = sub / 'oc/bin/openclaw'
        if bin_ok:
            binp.parent.mkdir(parents=True)
            binp.write_text('#!/bin/sh\n', encoding='utf-8')
            binp.chmod(0o755)
        jm = sub / 'jsonmap'
        jm.write_text(jsonmap, encoding='utf-8')
        if base_tok is not None:
            (base / 'secure').mkdir()
            (base / 'secure/gateway-token').write_text(base_tok + '\n', encoding='utf-8')
        cfg = [
            'BASE=' + repr(posix(base)), 'BIN=' + repr(posix(binp)), 'CONF=' + repr(posix(conf)),
            'JSONMAP=' + repr(posix(jm)), 'FAKE_RAND=' + repr(rand), 'PUSH_RC=%d' % push_rc,
            'ARGS_CAP=' + repr(posix(sub / 'args.txt')), 'STDIN_CAP=' + repr(posix(sub / 'stdin.txt')),
            'OC_RUNDIR=' + repr(posix(sub)),
            'ROT_OUT=' + repr(posix(sub / 'rot.out')), 'ROT_ERR=' + repr(posix(sub / 'rot.err')),
            'KILL_CAP=' + repr(posix(sub / 'kill.txt')), 'PUSH_HANG=' + repr('1' if hang else ''),
        ]
        if timeout is not None:
            cfg.append('OC_GWTOKEN_PUSH_TIMEOUT=%d' % timeout)
        return sub, sh_run('\n'.join(['#!/bin/sh', STUB, FNS] + cfg + [body]) + '\n', d, name + '.sh')

    def pushed(sub):
        f = sub / 'stdin.txt'
        return json.loads(f.read_text(encoding='utf-8')) if f.exists() else None

    def args_of(sub):
        f = sub / 'args.txt'
        return f.read_text(encoding='utf-8') if f.exists() else ''

    # ---- 留存 / 读取 -----------------------------------------------------
    sub, (rc, out, err) = run('rem_ok', 'oc_gwtoken_remember "%s"; echo "|rc=$?"; '
                                     'echo "saved=$(oc_gwtoken_saved)"; '
                                     'ls "$(oc_base_dir)/secure" | tr "\\n" ","' % TOK_A)
    o = out.splitlines()
    check('留存 -> 立刻读回同一个密钥', o[:2] == ['|rc=0', 'saved=' + TOK_A], (o, err[:200]))
    check('留存：目录下只有密钥文件本身，不留 .new / 暂存', leftovers(sub) == [], leftovers(sub))

    sub, (rc, out, err) = run('rem_again', 'oc_gwtoken_remember "%s"; echo "|rc=$?"; echo "saved=$(oc_gwtoken_saved)"' % TOK_A,
                              base_tok=TOK_B)
    check('留存：再次留存会替换成新值', out.splitlines() == ['|rc=0', 'saved=' + TOK_A], out)

    sub, (rc, out, err) = run('saved_none', 'oc_gwtoken_saved; echo "|rc=$?"')
    check('没有副本时：无输出、返回非 0', out == '|rc=1\n', repr(out))

    BAD = [('太短', 'short-token'),
           ('含空格', 'has space in token 0123456789abcdef'),
           ('含分号', 'abc;def0123456789abcdef0123456789'),
           ('含 $ ', 'abc$HOME0123456789abcdef0123456789')]
    for idx, (label, bad) in enumerate(BAD):
        sub, (rc, out, err) = run('rem_bad_%d' % idx, 'oc_gwtoken_remember "%s"; echo "|rc=$?"' % bad,
                                  base_tok=TOK_B)
        check('留存拒绝不合法的密钥：%s' % label,
              out == '|rc=1\n' and saved(sub) == TOK_B, (out, saved(sub)))

    sub, (rc, out, err) = run('forget', 'oc_gwtoken_forget; oc_gwtoken_saved; echo "|rc=$?"', base_tok=TOK_B)
    check('forget 之后读不到', out == '|rc=1\n' and saved(sub) is None, out)

    # ---- get_token -------------------------------------------------------
    sub, (rc, out, err) = run('gt_plain', 'get_token', jsonmap=JM_PLAIN)
    check('get_token：配置是明文 -> 返回它', out == PLAIN, repr(out))
    check('get_token：明文时顺手留存副本', saved(sub) == PLAIN, saved(sub))

    sub, (rc, out, err) = run('gt_ref_none', 'get_token; echo "|rc=$?"', jsonmap=JM_REF)
    check('get_token：SecretRef 且没有副本 -> 返回空（绝不把引用当密钥）', out == '|rc=0\n', repr(out))
    sub, (rc, out, err) = run('gt_ref_saved', 'get_token', base_tok=TOK_A, jsonmap=JM_REF)
    check('get_token：SecretRef 且有副本 -> 返回副本', out == TOK_A, repr(out))

    # ---- 更换 ------------------------------------------------------------
    sub, (rc, out, err) = run('rot_ok', ROT_BODY, jsonmap=JM_REF)
    check('更换成功：正式副本就位，没有留下暂存文件', saved(sub) == TOK_B and leftovers(sub) == [],
          leftovers(sub))
    f = fields(out)
    check('更换成功：返回 0、无错误、副本是新密钥',
          '|rc=0' in out and f.get('err') == '' and f.get('saved') == TOK_B, (out, err[:200]))
    ro = (sub / 'rot.out').read_text(encoding='utf-8') if (sub / 'rot.out').exists() else '(未捕获)'
    re_ = (sub / 'rot.err').read_text(encoding='utf-8') if (sub / 'rot.err').exists() else '(未捕获)'
    check('更换：函数自己的 stdout / stderr 都不出现密钥',
          TOK_B not in ro and TOK_B not in re_, (ro[:120], re_[:120]))
    check('更换：经标准输入交给 config patch --stdin 的是合法 JSON',
          pushed(sub) == {'gateway': {'auth': {'mode': 'token', 'token': TOK_B}}},
          (sub / 'stdin.txt').read_text(encoding='utf-8')[:200] if (sub / 'stdin.txt').exists() else '(未调用)')
    a = args_of(sub).splitlines()
    check('更换：正常结束时看门狗没有触发清理', not (sub / 'kill.txt').exists())
    check('更换：命令行参数里没有密钥，命令是 config patch --stdin',
          TOK_B not in a and 'config' in a and 'patch' in a and '--stdin' in a, a[:12])

    sub, (rc, out, err) = run('rot_password', ROT_BODY, base_tok=TOK_A, jsonmap=JM_PASSWORD)
    f = fields(out)
    check('更换：网关是密码认证 -> 拒绝、说明原因、不碰配置也不动副本',
          '|rc=1' in out and 'password' in (f.get('err') or '') and pushed(sub) is None
          and saved(sub) == TOK_A, out)

    sub, (rc, out, err) = run('rot_remote', 'oc_gwtoken_rotate; echo "|rc=$?"', jsonmap=JM_REMOTE)
    check('更换：单独配置了 remote 凭据（无 remote.url）-> 一并更新',
          '|rc=0' in out and pushed(sub)['gateway'].get('remote') == {'token': TOK_B}, pushed(sub))

    sub, (rc, out, err) = run('rot_remote_url', 'oc_gwtoken_rotate; echo "|rc=$?"', jsonmap=JM_REMOTE_URL)
    check('更换：配了 remote.url（可能指向另一台网关）-> 不动 remote 凭据',
          '|rc=0' in out and 'remote' not in pushed(sub)['gateway'], pushed(sub))

    sub, (rc, out, err) = run('rot_push_fail', ROT_BODY, jsonmap=JM_REF, push_rc=1)
    f = fields(out)
    check('改配置失败：返回非 0、给出原因、不留半截状态（本来没有副本就没有，暂存也清掉）',
          '|rc=1' in out and f.get('err') != '' and saved(sub) is None and leftovers(sub) == [],
          (out, leftovers(sub)))

    sub, (rc, out, err) = run('rot_push_fail_old', ROT_BODY, base_tok=TOK_A, jsonmap=JM_REF, push_rc=1)
    check('改配置失败：原来的正式副本原封不动', '|rc=1' in out and saved(sub) == TOK_A
          and leftovers(sub) == [], (out, leftovers(sub)))

    sub, (rc, out, err) = run('rot_stale_pending', 'oc_gwtoken_write "$(oc_gwtoken_pending)" "stale-pending-token-0123456789abcdef0123"; '
                              'oc_gwtoken_rotate; echo "|rc=$?"; echo "saved=$(oc_gwtoken_saved)"', jsonmap=JM_REF)
    check('上次中途留下的暂存文件会被丢弃，不会混进正式副本',
          '|rc=0' in out and 'saved=' + TOK_B in out and leftovers(sub) == [], (out, leftovers(sub)))

    sub, (rc, out, err) = run('rot_hang', ROT_BODY, jsonmap=JM_REF, hang=True, timeout=2)
    f = fields(out)
    killed = (sub / 'kill.txt').exists()
    check('写配置卡住：看门狗到点终止、按失败处理、清掉暂存、错误里提示再试一次',
          '|rc=1' in out and '已经变了' in (f.get('err') or '') and saved(sub) is None
          and leftovers(sub) == [] and killed, (out, err[:200], killed))

    sub, (rc, out, err) = run('rot_nobin', ROT_BODY, base_tok=TOK_A, jsonmap=JM_REF, bin_ok=False)
    check('没装 OpenClaw：直接失败，不碰配置也不动副本',
          '|rc=1' in out and saved(sub) == TOK_A and pushed(sub) is None, out)

    sub, (rc, out, err) = run('rot_badrand', ROT_BODY, base_tok=TOK_A, jsonmap=JM_REF, rand='ZZnot-hex!')
    check('随机源不可用：直接失败，不动副本（宁可失败也不用弱密钥）',
          '|rc=1' in out and saved(sub) == TOK_A and pushed(sub) is None, out)

print('共 %d 项，失败 %d 项' % (total, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
