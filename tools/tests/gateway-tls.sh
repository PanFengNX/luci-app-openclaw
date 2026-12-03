#!/bin/sh
# gateway-tls.sh — 网关启用 HTTPS（gateway.tls）后的探测、地址与等待
#
# 背景（2026-12-03 真机，OpenClaw 2026.12.1）：
#   设备配置里 gateway.tls.enabled=true（自签名证书），网关监听变成 HTTPS/WSS。
#   官方 `gateway health` 是 OK，插件的状态页却报「运行中（端口未应答）」，
#   「打开控制台」拼的 http:// 地址也打不开；安装后 / 恢复后的「等网关起来」
#   只认明文 2xx/3xx，会白等满 120 秒。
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
import pathlib
import subprocess
import sys
import tempfile

PROJ = pathlib.Path(sys.argv[1])
FILES = {
    'lib': PROJ / 'root/usr/libexec/openclaw/lib.sh',
    'cli': PROJ / 'root/usr/libexec/openclaw/cli.sh',
    'ins': PROJ / 'root/usr/libexec/openclaw/install.sh',
    'bak': PROJ / 'root/usr/libexec/openclaw/backup.sh',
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
    i = s.find('\n' + name + '() {')
    if i < 0:
        return ''
    i += 1
    j = s.find('\n}\n', i)
    return s[i:j + 3] if j > i else ''


def code(fn):
    # 只留代码行：注释里解释「以前为什么错」时提到的旧写法不算数。
    return '\n'.join(l for l in fn.split('\n') if l.strip() and not l.lstrip().startswith('#'))


def posix(p):
    # MSYS 的 sh 不认 `C:/...` 形式的 PATH 条目（会静默跳过，结果跑到系统自带的
    # curl 上去），所以统一换算成 `/c/...`。
    s_ = str(p).replace('\\', '/')
    if len(s_) > 1 and s_[1] == ':':
        s_ = '/' + s_[0].lower() + s_[2:]
    return s_


FNS = '\n'.join(func(src['lib'], n) for n in (
    'oc_gateway_tls', 'oc_gateway_scheme', 'oc_gateway_schemes',
    'oc_curl_status', 'oc_http_answers', 'oc_probe_hosts_plain', 'oc_json_get'))

# 桩 curl：按协议返回预设状态码，并把每次调用的参数记进 $OC_TEST_LOG
CURL_STUB = r'''#!/bin/sh
printf '%s\n' "$*" >>"$OC_TEST_LOG"
url=""
for a in "$@"; do url="$a"; done
# OC_TEST_ONLY 非空时，只有 URL 里含这个子串的请求才会应答（模拟「只监听某个地址」）
only="$(cat "$OC_TEST_ONLY" 2>/dev/null)"
if [ -n "$only" ]; then
	case "$url" in
		*"$only"*) ;;
		*) printf '000'; exit 0 ;;
	esac
fi
case "$url" in
	https://*) printf '%s' "$(cat "$OC_TEST_HTTPS" 2>/dev/null)" ;;
	http://*)  printf '%s' "$(cat "$OC_TEST_HTTP" 2>/dev/null)" ;;
esac
exit 0
'''
# 桩 jsonfilter：只认 $.gateway.tls.enabled
JSONFILTER_STUB = r'''#!/bin/sh
f=""
while [ $# -gt 0 ]; do
	case "$1" in
		-i) f="$2"; shift 2 ;;
		*) shift ;;
	esac
done
[ -f "$f" ] || exit 1
awk '/"tls"[ ]*:/{t=1} t && /"enabled"[ ]*:/{
	if ($0 ~ /true/) print "true"; else print "false"; exit}' "$f"
'''

# 桩 uci：只回答 network.lan.ipaddr
UCI_STUB = r'''#!/bin/sh
case "$*" in
	*"network.lan.ipaddr"*) [ -n "${OC_TEST_LANIP:-}" ] && printf '%s\n' "$OC_TEST_LANIP" ;;
esac
exit 0
'''

TLS_ON = '{\n  "gateway": {\n    "tls": {\n      "enabled": true,\n      "autoGenerate": true\n    }\n  }\n}\n'
TLS_OFF = '{\n  "gateway": {\n    "tls": {\n      "enabled": false\n    }\n  }\n}\n'
TLS_ABSENT = '{\n  "gateway": {\n    "port": 18789\n  }\n}\n'


def run(name, conf, http, https, body='oc_http_answers 18789 loopback; echo "rc=$?"', only='', lanip=''):
    with tempfile.TemporaryDirectory() as td:
        d = pathlib.Path(td)
        (d / 'bin').mkdir()
        for nm, text in (('curl', CURL_STUB), ('jsonfilter', JSONFILTER_STUB), ('uci', UCI_STUB)):
            (d / 'bin' / nm).write_text(text, encoding='utf-8', newline='\n')
        # 可执行标记必须由 shell 自己打：Windows 上 Python 的 chmod 不会让 MSYS 的 sh
        # 认为文件可执行，桩会被静默跳过、跑到系统自带的 curl 上去。
        subprocess.run(['sh', '-c', 'chmod +x "$0"/*', posix(d / 'bin')], check=False)
        (d / 'only').write_text(only, encoding='utf-8')
        (d / 'http').write_text(http, encoding='utf-8')
        (d / 'https').write_text(https, encoding='utf-8')
        if conf is not None:
            (d / 'openclaw.json').write_text(conf, encoding='utf-8')
        stubs = ['oc_conf() { printf %s ' + repr(posix(d / 'openclaw.json')) + '; }'] if conf is not None \
            else ['oc_conf() { printf %s ' + repr(posix(d / 'missing.json')) + '; }']
        script = '\n'.join([
            '#!/bin/sh',
            'OC_TEST_LOG=' + repr(posix(d / 'log')),
            'OC_TEST_HTTP=' + repr(posix(d / 'http')),
            'OC_TEST_HTTPS=' + repr(posix(d / 'https')),
            'OC_TEST_ONLY=' + repr(posix(d / 'only')),
            'OC_TEST_LANIP=' + repr(lanip),
            'export OC_TEST_LOG OC_TEST_HTTP OC_TEST_HTTPS OC_TEST_ONLY OC_TEST_LANIP',
            'PATH=' + repr(posix(d / 'bin')) + ':"$PATH"',
            'export PATH',
        ] + stubs + [
            # oc_probe_hosts_plain 会问 uci 要 LAN IP；这里没有 uci，绑 loopback 即可
            FNS,
            body,
        ]) + '\n'
        f = d / 'j.sh'
        f.write_text(script, encoding='utf-8', newline='\n')
        p = subprocess.run(['sh', str(f)], capture_output=True, text=True, timeout=120)
        log = (d / 'log').read_text(encoding='utf-8') if (d / 'log').exists() else ''
        urls = [l.split()[-1] for l in log.splitlines() if l.strip()]
        return p.returncode, p.stdout, p.stderr, log, urls


# ---------------------------------------------------------------- 行为：oc_gateway_tls
for label, conf, want in (('tls.enabled=true', TLS_ON, 0), ('tls.enabled=false', TLS_OFF, 1),
                          ('没有 tls 段', TLS_ABSENT, 1), ('配置文件不存在', None, 1)):
    rc, out, err, log, urls = run('tls', conf, '000', '000', 'oc_gateway_tls; echo "rc=$?"')
    check('oc_gateway_tls：%s -> rc=%d' % (label, want), 'rc=%d' % want in out, (out, err)[:2])
for label, conf, want in (('tls.enabled=true', TLS_ON, 'https'), ('tls.enabled=false', TLS_OFF, 'http'),
                          ('没有 tls 段', TLS_ABSENT, 'http'), ('配置文件不存在', None, 'http')):
    rc, out, err, log, urls = run('scheme', conf, '000', '000', 'oc_gateway_scheme')
    check('oc_gateway_scheme：%s -> %s' % (label, want), out.strip() == want, out)

# ---------------------------------------------------------------- 行为：oc_http_answers
cases = (
    ('网关启用了 TLS，只有 https 应答（401）', TLS_ON, '000', '401', 0, 'https://127.0.0.1:18789/healthz'),
    ('没启用 TLS，只有明文应答', TLS_OFF, '200', '000', 0, 'http://127.0.0.1:18789/healthz'),
    ('没有 tls 段，只有明文应答', TLS_ABSENT, '200', '000', 0, 'http://127.0.0.1:18789/healthz'),
    ('配置说启用了 TLS，实际只有明文在应答（刚切换）-> 靠兜底判对', TLS_ON, '401', '000', 0,
     'https://127.0.0.1:18789/healthz'),
    ('配置说没启用，实际只有 https 在应答 -> 靠兜底判对', TLS_OFF, '000', '503', 0,
     'http://127.0.0.1:18789/healthz'),
    ('两种协议都不应答 -> 不算在监听', TLS_ON, '000', '000', 1, 'https://127.0.0.1:18789/healthz'),
)
for i, (label, conf, http, https, want, first) in enumerate(cases):
    rc, out, err, log, urls = run('probe%d' % i, conf, http, https)
    check('探测：%s' % label, 'rc=%d' % want in out, (out, err, urls))
    if urls:
        check('探测：先按配置里的协议探（第 %d 组，第一次是 %s）' % (i, first), urls[0] == first, urls)

# 两种协议都不应答的场景才会把两种协议都试一遍，参数在这里看
rc, out, err, log, urls = run('k', TLS_ON, '000', '000')
check('https 探测带 -k（自签名证书过不了校验），明文探测不带',
      '-sk -o' in log and '-s -o' in log, log[:400])
check('探测不发送任何凭据（curl 参数里没有 token / header）',
      'token' not in log and 'Authorization' not in log and '-H ' not in log, log[:300])
check('两种协议都不应答时两种都试过（http 与 https 各至少一次）',
      any(u.startswith('https://') for u in urls) and any(u.startswith('http://') for u in urls), urls)

rc, out, err, log, urls = run('port', TLS_ON, '200', '200', 'oc_curl_status http 127.0.0.1 abc /; echo "|rc=$?"')
check('oc_curl_status：端口不是数字 -> 000 且非 0（不把非法值拼进 URL）',
      out.strip().startswith('000') and '|rc=1' in out, out)

LAN = '192.168.10.2'
rc, out, err, log, urls = run('bind_lan', TLS_ON, '000', '401', 'oc_http_answers 18789 lan; echo "rc=$?"',
                              only=LAN, lanip=LAN)
check('bind=lan：回环不应答、只监听 LAN IP 的 https 应答 -> 在监听',
      'rc=0' in out and any(LAN in u for u in urls), (out, err, urls))
check('bind=lan：LAN IP 排在回环之前', urls and LAN in urls[0], urls)
rc, out, err, log, urls = run('bind_lo', TLS_ON, '000', '401', 'oc_http_answers 18789 loopback; echo "rc=$?"',
                              only=LAN, lanip=LAN)
check('bind=loopback：不去探 LAN IP，所以判为不应答', 'rc=1' in out and not any(LAN in u for u in urls),
      (out, err, urls))

# ---------------------------------------------------------------- 静态契约
ha = code(func(src['lib'], 'oc_http_answers'))
check('oc_http_answers：不再写死 http://，协议来自 oc_gateway_schemes',
      'http://' not in ha and 'oc_gateway_schemes' in ha and 'oc_curl_status' in ha, ha[:500])
cs = code(func(src['lib'], 'oc_curl_status'))
check('oc_curl_status：超时仍然是连接 1 秒 / 总共 2 秒（状态轮询路径不能被拖慢）',
      cs.count('--connect-timeout 1') == 2 and cs.count('--max-time 2') == 2, cs)

info = src['cli']
i = info.find('"tls":%s,"url":"%s://%s:%s/"')
check('info：输出 tls 字段，地址的协议按配置拼（不再写死 http://）', i >= 0, '没找到新的格式串')
seg = info[i:i + 900] if i >= 0 else ''
check('info：tls 来自 oc_gateway_tls，协议来自 oc_gateway_scheme',
      'oc_gateway_tls' in seg and 'oc_gateway_scheme' in seg
      and seg.find('oc_gateway_tls') < seg.find('oc_gateway_scheme') < seg.find('network.lan.ipaddr'), seg[:700])
check('cli.sh 的兜底探测（lib 过旧时）也两种协议都试，不再只探明文',
      'schemes="http https"' in src['cli'] and 'oc_curl_status "$scheme" "$host" "$port" "/"' in src['cli'])
check('status 输出也带 tls 字段', "printf ',\"tls\":%s'" in src['cli'])

for key, label in (('ins', 'install.sh'), ('bak', 'backup.sh')):
    s = src[key]
    old_wait = '-w \'%{http_code}\' "http://127.0.0.1:${port}/"' in s
    new_wait = 'oc_http_answers "$port" loopback' in s
    check('%s：等网关起来改用 oc_http_answers，不再只认明文 2xx/3xx' % label, new_wait and not old_wait,
          'new=%s old=%s' % (new_wait, old_wait))
    check('%s：等待循环里不再有 grep -qE \'^[23]\'（TLS / 需鉴权时永远等不到）' % label,
          "grep -qE '^[23]'" not in s)

v = src['view']
check('首页 controlUrl 按后端 info.tls 选协议', "(tls === true ? 'https://' : 'http://')" in v
      and 'controlUrl(port, d.tls)' in v and "controlUrl(port)" not in v.replace('function controlUrl(port, tls)', ''))
check('首页本机地址与「无 token」提示里的协议也跟着 tls 走',
      "schemeOf(d) + '127.0.0.1:'" in v and v.count("schemeOf(d)") >= 2
      and "'http://127.0.0.1:'" not in v)
check('首页对 HTTPS 有提示（首次打开要信任自签名证书）', '自签名证书' in v and '继续前往' in v)
ro = src['view'][src['view'].find('function renderOpen(){'):]
ro = ro[:ro.find('\n}\n')] if '\n}\n' in ro else ro[:4000]
check('首页提示优先级没变：端口无效 > 端口未应答 > 服务未启动 > HTTPS 提示',
      0 <= ro.find("msg = running ? '端口无效，无法打开' : '服务未启动'") < ro.find('d.reachable === false')
      < ro.find('d.tls === true'), ro[:900])

print('  共 %d 项，失败 %d 项' % (total, len(fails)))
sys.exit(1 if fails else 0)
PYEOF
