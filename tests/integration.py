"""Debian 12/13 systemd integration with pinned Xray versions and a local ACME fixture.

Runs only in the disposable CI container. Downloads/installs the real Xray core;
the local TLS certificate is self-signed and NEVER claims ACME validation.
"""
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import time
from urllib.parse import unquote

import pexpect

ROOT = Path('/workspace')
CONFIG = Path('/usr/local/etc/xray/config.json')
CERT = Path('/etc/xray-cert/server.crt')
KEY = Path('/etc/xray-cert/server.key')
FIXTURE = Path('/etc/xray-cert/acme/ci.example.test_ecc')
RAW = 'https://raw.githubusercontent.com/brian952700/xhttp/main/'
MENU = '请选择 [1-8]：'
PAUSE = '按 Enter 返回菜单…'


def run(*args, check=True, **kwargs):
    return subprocess.run(args, check=check, text=True, **kwargs)


def check(name, predicate):
    if not predicate:
        raise AssertionError(name)
    print(f'PASS: {name}', flush=True)


def content():
    return json.loads(CONFIG.read_text())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def active():
    return run('systemctl', 'is-active', '--quiet', 'xray', check=False).returncode == 0


def service_instance():
    return run('systemctl', 'show', '-p', 'MainPID', '-p', 'InvocationID', 'xray',
               capture_output=True).stdout.strip()


def check_reapply(label):
    instance = service_instance()
    result = manager("""download() { echo unexpected-download >&2; return 71; }
cp() {
    if [[ $* == *'/previous/'* ]]; then echo unexpected-backup >&2; return 72; fi
    command cp "$@"
}
install_xray""", capture_output=True)
    check(label + ': skips core download and backup', '跳过核心下载和备份' in result.stdout)
    check(label + ': unchanged update keeps the same process', active() and service_instance() == instance)


def spawn(command, args=()):
    child = pexpect.spawn(command, list(args), encoding='utf-8', timeout=360)
    child.logfile_read = sys.stdout
    return child


def close(child):
    child.expect(pexpect.EOF)
    child.close()
    check('interactive command exit status', child.exitstatus == 0)


def expect_install(child, message):
    failure = child.expect_exact([message, '安装未完成：', pexpect.EOF])
    if failure:
        raise AssertionError(f'Installation ended while waiting for {message!r}: {child.before[-3000:]}')


def resume(child):
    child.expect_exact(PAUSE)
    child.sendline('')
    child.expect_exact(MENU)


def certificate(domain='ci.example.test'):
    fixture = FIXTURE.parent / (domain + '_ecc')
    fixture.mkdir(parents=True, exist_ok=True)
    (fixture / (domain + '.conf')).touch()
    run('openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
        '-nodes', '-days', '7', '-subj', '/CN=' + domain,
        '-addext', 'subjectAltName=DNS:' + domain,
        '-addext', 'basicConstraints=critical,CA:FALSE',
        '-keyout', str(fixture / 'key.pem'), '-out', str(fixture / 'fullchain.cer'))


def manager(code, check_result=True, **kwargs):
    return run('bash', '-c', 'source /usr/local/bin/xy\n' + code, check=check_result, **kwargs)


def proxy_test(uuid, domain='ci.example.test'):
    cert_der = subprocess.check_output(['openssl', 'x509', '-in', str(CERT), '-outform', 'DER'])
    cert_pin = hashlib.sha256(cert_der).hexdigest()
    client_config = {
        'log': {'loglevel': 'info'},
        'inbounds': [{'listen': '127.0.0.1', 'port': 10808, 'protocol': 'socks',
                      'settings': {'auth': 'noauth', 'udp': False}}],
        'outbounds': [{'protocol': 'vless', 'settings': {'vnext': [{
            'address': '127.0.0.1', 'port': 8443,
            'users': [{'id': uuid, 'encryption': 'none'}]}]},
            'streamSettings': {'network': 'xhttp', 'security': 'tls',
                'xhttpSettings': {'path': '/ci'},
                # Self-signed certificate is only used in this local CI test.
                'tlsSettings': {'serverName': domain, 'pinnedPeerCertSha256': cert_pin}}}]
    }
    client_file = Path('/tmp/ci-client.json')
    client_file.write_text(json.dumps(client_config))
    with open('/tmp/ci-client.log', 'w') as log:
        client = subprocess.Popen(['xray', 'run', '-config', str(client_file)], stdout=log, stderr=log)
        try:
            for _ in range(3):
                response = run('curl', '-fsS', '--max-time', '5', '--noproxy', '',
                    '--socks5-hostname', '127.0.0.1:10808', 'http://127.0.0.1:19080/',
                    check=False, capture_output=True)
                if response.returncode == 0:
                    check('VLESS+xHTTP+TLS transfers HTTP via SOCKS', response.stdout == 'xy-ci-ok\n')
                    return
                time.sleep(1)
            raise AssertionError('Local proxy failed: ' + response.stderr + Path('/tmp/ci-client.log').read_text())
        finally:
            client.terminate()
            client.wait(timeout=10)


def main():
    expected = os.environ['EXPECTED_DEBIAN_VERSION']
    release = dict(line.split('=', 1) for line in Path('/etc/os-release').read_text().splitlines() if '=' in line)
    check('Debian ' + expected, release.get('VERSION_ID', '').strip('"') == expected)
    check('real systemd PID 1', Path('/proc/1/comm').read_text().strip() == 'systemd')
    for script in ('xy.sh', 'install.sh', 'tests/acme-fixture.sh'):
        run('bash', '-n', str(ROOT / script))
    run('shellcheck', '--severity=error', str(ROOT / 'xy.sh'), str(ROOT / 'install.sh'))
    check('Bash syntax and ShellCheck error-level checks', True)

    FIXTURE.mkdir(parents=True)
    (FIXTURE / 'ci.example.test.conf').touch()
    certificate()
    shutil.copy(ROOT / 'tests/acme-fixture.sh', FIXTURE.parent / 'acme.sh')
    (FIXTURE.parent / 'acme.sh').chmod(0o755)

    # The main job checks the public bytes before running the actual README command.
    # Preflight uses the checked-out files without touching production download URLs.
    entry = ROOT / 'install.sh'
    bootstrap = (ROOT / 'README.md').read_text().split('```bash\n', 1)[1].split('\n```', 1)[0]
    if os.environ['TEST_PUBLIC'] == '0':
        local = entry.read_text().replace(RAW + 'xy.sh', (ROOT / 'xy.sh').as_uri())
        local = local.replace("--proto '=https'", "--proto '=file'")
        entry = Path('/tmp/xy-local-install.sh')
        entry.write_text(local)
        entry.chmod(0o644)
        bootstrap = 'set -o pipefail; cat /tmp/xy-local-install.sh | bash'
    run('apt-get', 'purge', '-y', 'curl', 'ca-certificates')
    Path('/etc/ssl/certs/ca-certificates.crt').unlink(missing_ok=True)
    check('minimal system has no curl/jq/socat/cron', all(shutil.which(c) is None for c in ('curl', 'jq', 'socat', 'cron')))
    run('apt-get', 'update')
    run('apt-get', 'install', '-y', 'curl', 'ca-certificates', env=dict(os.environ, DEBIAN_FRONTEND='noninteractive'))
    # Pin only the GitHub release response. All other requests still use real curl.
    curl_wrapper = Path('/usr/local/bin/curl')
    with curl_wrapper.open('x') as wrapper:
        wrapper.write("""#!/bin/bash
if [[ ${!#} == https://api.github.com/repos/XTLS/Xray-core/releases/latest ]]; then
    while (( $# )); do
        if [[ $1 == -o ]]; then
            printf '%s\\n' '{"tag_name":"v26.11.9","draft":false,"prerelease":false}' > "$2" || exit 1
            printf 200
            exit 0
        fi
        shift
    done
    exit 22
fi
exec /usr/bin/curl "$@"
""")
    curl_wrapper.chmod(0o755)
    child = spawn('bash', ['-c', bootstrap])
    child.expect_exact('请输入域名（已解析到本服务器）：')
    child.sendline('new.example.test')
    child.expect_exact('监听端口 [443]：')
    child.sendline('8443')
    child.expect_exact('xHTTP 路径 [/]：')
    child.sendline('/ci')
    child.expect_exact('确认并继续？[Y/n]（输入 e 重新填写）：')
    child.sendline('')
    expect_install(child, '证书申请失败')
    resume(child)
    check('failed first issuance leaves no active domain or config',
          not Path('/etc/xray-cert/domain.txt').exists() and not CONFIG.exists())
    check('fresh install failure stops and disables the new service and displays recovery advice',
          not active() and run('systemctl', 'is-enabled', '--quiet', 'xray', check=False).returncode != 0
          and '配置未完成' in child.before and '运行中' not in child.before)
    failed_first = FIXTURE.parent / 'new.example.test_ecc/new.example.test.conf'
    check('failed first issue also retires the new renewal task',
          not failed_first.exists() and Path(str(failed_first) + '.removed').exists())
    # A pre-existing service must not be disabled on a failed retry.
    run('systemctl', 'enable', 'xray')
    retry = manager("""download() { printf 'exit 19\\n' > "$2"; }
install_xray""", check_result=False, input='retry.example.test\n8443\n/ci\ny\n', capture_output=True)
    check('pre-existing unit keeps its enabled state on failed retry',
          retry.returncode == 19 and run('systemctl', 'is-enabled', '--quiet', 'xray', check=False).returncode == 0)
    child.sendline('1')
    child.expect_exact('请输入域名（已解析到本服务器）：')
    child.sendline('https://invalid/')
    child.expect_exact('域名格式错误')
    child.expect_exact('请输入域名（已解析到本服务器）：')
    child.sendline('ci.example.test')
    child.expect_exact('监听端口 [443]：')
    child.sendline('abc')
    child.expect_exact('端口必须是 1–65535 的整数。')
    child.expect_exact('监听端口 [443]：')
    child.sendline('80')
    child.expect_exact('端口须为 1–65535，且保留 80 给证书验证。')
    child.expect_exact('监听端口 [443]：')
    child.sendline('8443')
    child.expect_exact('xHTTP 路径 [/]：')
    child.sendline('bad-path')
    child.expect_exact('路径须以 / 开头')
    child.expect_exact('xHTTP 路径 [/]：')
    child.sendline('/ci')
    child.expect_exact('请确认节点信息')
    child.expect_exact('确认并继续？[Y/n]（输入 e 重新填写）：')
    Path('/run/xy').mkdir(mode=0o700, exist_ok=True)
    run('flock', '-n', '/run/xy/manager.lock', 'true')
    child.sendline('')
    expect_install(child, '安装阶段 [####] 已完成 4/4')
    expect_install(child, '安装/更新完成；证书续期回调已注册。')
    resume(child)
    child.timeout = 60
    check('downloaded manager matches checkout', Path('/usr/local/bin/xy').read_bytes() == (ROOT / 'xy.sh').read_bytes())
    check('real Xray service active after first install', active())
    check('missing dependencies automatically installed', all(shutil.which(c) for c in ('curl', 'jq', 'openssl', 'socat', 'cron', 'flock', 'ss')))
    check('CA trust automatically installed', Path('/etc/ssl/certs/ca-certificates.crt').stat().st_size > 0)
    run('systemctl', 'is-enabled', 'xray')
    run('systemctl', 'is-active', 'cron')
    check('independent renewal cron installed', '17 3 * * * root /usr/local/bin/xy --renew-cron'
          in Path('/etc/cron.d/xy-acme').read_text())
    admin = content()['inbounds'][0]['settings']['clients'][0]['id']

    # Input review is read-only: cancel, edit, and occupied-port recovery.
    baseline = (CONFIG.read_bytes(), digest(CERT), digest(KEY))
    cancelled = manager('installation_inputs\nprintf "confirmed=%s\\n" "$INSTALL_CONFIRMED"',
                        input='cancel.example.test\n9443\n/\nn\n', capture_output=True)
    check('cancel input review does not touch live state', 'confirmed=no' in cancelled.stdout and
          baseline == (CONFIG.read_bytes(), digest(CERT), digest(KEY)))
    edited = manager('installation_inputs\nprintf "result=%s,%s,%s,%s\\n" "$INSTALL_CONFIRMED" "$DOMAIN" "$PORT" "$XPATH"',
                     input='first.example.test\n9443\n/\ne\nci.example.test\n8443\n9443\n/edited\ny\n',
                     capture_output=True)
    check('review can edit values and recover occupied port', 'TCP 8443 已被占用' in edited.stdout and
          'result=yes,ci.example.test,9443,/edited' in edited.stdout)
    failure = manager("dependencies() { echo fixture-dependency-error >&2; return 19; }\ninstall_xray",
                      check_result=False, capture_output=True)
    check('installation error retains stage, detail, advice and exit status', failure.returncode == 19 and
          all(text in failure.stderr for text in ('fixture-dependency-error', '检查系统及依赖', '软件源')) and
          baseline == (CONFIG.read_bytes(), digest(CERT), digest(KEY)))

    manager("""run_logged() { echo 'unexpected package manager invocation' >&2; return 1; }
dpkg-query() { echo query >> /tmp/xy-ci-package-count; command dpkg-query "$@"; }
dependencies""")
    check('one package query, no package install on current system',
          Path('/tmp/xy-ci-package-count').read_text().splitlines() == ['query'])
    owner = manager('listening 8443 1', check_result=False, capture_output=True)
    check('a listener owned by another PID is not accepted', owner.returncode != 0)

    # Presentation checks use real PTYs; links must stay identical when copied.
    plain = manager('list_users', capture_output=True).stdout
    check('redirected node output has no ANSI codes', '\x1b' not in plain)
    link = next(line for line in plain.splitlines() if line.startswith('vless://'))
    check('exported link omits explicit SNI', '&sni=' not in link.split('#', 1)[0] and '?sni=' not in link.split('#', 1)[0])
    check('node export contains only username and standalone link',
          [' '.join(line.split()) for line in plain.splitlines() if line.strip()] == ['用户名 admin', link])

    def terminal_output(code, extra=None):
        env = dict(os.environ, TERM='xterm-256color')
        env.pop('NO_COLOR', None)
        env.update(extra or {})
        terminal = pexpect.spawn('bash', ['-c', 'source /usr/local/bin/xy\n' + code],
                                 encoding='utf-8', timeout=30, env=env)
        terminal.expect(pexpect.EOF)
        output = terminal.before
        terminal.close()
        return output, terminal.exitstatus

    colored, rc = terminal_output('list_users')
    check('TTY colors link green without altering URI', rc == 0 and
          '\x1b[32m' + link + '\x1b[0m' in colored)
    for extra in ({'NO_COLOR': ''}, {'TERM': 'dumb'}):
        output, rc = terminal_output('list_users', extra)
        check('NO_COLOR/TERM=dumb produces clean copyable link', rc == 0 and
              '\x1b' not in output and link in output)
    menu, rc = terminal_output('show_menu')
    check('menu displays live status/domain and exit last', rc == 0 and '运行中' in menu and
          '\x1b[36mXHTTP 节点管理\x1b[0m' in menu and
          '\x1b[35mci.example.test\x1b[0m' in menu and menu.index('7. 更新域名及证书') < menu.index('8. 退出') and
          '\x1b[2J' not in menu)
    hidden, rc = terminal_output("run_logged bash -c 'echo routine-detail'")
    check('successful command details hidden in terminal', rc == 0 and 'routine-detail' not in hidden)
    failed, rc = terminal_output("run_logged bash -c 'echo detailed-failure >&2; exit 23'")
    check('failed command details and exit status preserved', rc == 23 and 'detailed-failure' in failed)
    verbose, rc = terminal_output("run_logged bash -c 'echo routine-detail'", {'XY_VERBOSE': '1'})
    check('verbose mode retains successful command details', rc == 0 and 'routine-detail' in verbose)

    live, rc = terminal_output("show_install_output=yes; run_logged bash -c 'echo install-detail'")
    check('install mode displays command output by default', rc == 0 and 'install-detail' in live)

    instance = service_instance()
    domain_file = CERT.parent / 'domain.txt'
    original = domain_file.read_bytes()
    domain_file.unlink()
    bad = manager('add_user', input='no-domain\n', check_result=False, capture_output=True)
    check('missing domain aborts before adding a user or restarting',
          bad.returncode != 0 and '缺少域名记录' in bad.stderr and '已添加用户' not in bad.stdout
          and CONFIG.read_bytes() == baseline[0] and service_instance() == instance)
    domain_file.write_bytes(original)
    domain_file.chmod(0o600)
    bad = manager("collect_links() { return 28; }\nadd_user", input='rejected\n',
                  check_result=False, capture_output=True)
    check('link generation error leaves configuration and process untouched',
          bad.returncode == 28 and CONFIG.read_bytes() == baseline[0] and service_instance() == instance)
    released = manager("""render_links() { flock -n /run/xy/manager.lock true || exit 47; }
list_users""")
    check('read lock released before printing', released.returncode == 0)
    def cert_inodes():
        return [p.stat().st_ino for p in (CERT, KEY, domain_file)]
    inodes = cert_inodes()

    username = 'ci "quoted" \\ user #&中文'
    child.sendline('2')
    child.expect_exact('请输入新用户名/邮箱：')
    child.sendline(username)
    child.expect_exact('已添加用户：' + username)
    resume(child)
    check('adding a user does not replace the certificate files', cert_inodes() == inodes)
    check('special-character user safely added', any(c['email'] == username for c in content()['inbounds'][0]['settings']['clients']))
    exports = manager('list_users', capture_output=True).stdout.splitlines()
    links = [line for line in exports if line.startswith('vless://')]
    check('batch export preserves order, names and link encoding',
          [unquote(link.split('#', 1)[1]) for link in links] == ['admin', username] and
          all('@ci.example.test:8443?' in link and '&path=%2Fci#' in link for link in links) and
          any(line.endswith(username) for line in exports if '用户名' in line))
    # Read-only export must work even while the core or a download tool is unavailable.
    exports_only = manager('require_tools() { return 1; }\nlist_users', capture_output=True)
    check('link export does not need installation tools', all(link in exports_only.stdout for link in links))
    before = content()
    after_add = service_instance()
    child.sendline('1')
    expect_install(child, '安装/更新完成；证书续期回调已注册。')
    resume(child)
    check('update preserves every existing user and setting', content() == before)
    check('same version after adding a user skips restart', after_add == service_instance())

    child.sendline('3')
    child.expect_exact('请输入要删除的用户名/邮箱：')
    child.sendline(username)
    child.expect_exact('[y/N]：')
    manager('del_user', input=username + '\ny\n')
    manager('add_user', input=username + '\n')
    replacement = content()
    child.sendline('y')
    child.expect_exact('用户已被其他操作删除或替换')
    resume(child)
    check('stale deletion confirmation cannot delete a replacement UUID',
          replacement != before and content() == replacement)

    child.sendline('3')
    child.expect_exact('请输入要删除的用户名/邮箱：')
    child.sendline(username)
    child.expect_exact('[y/N]：')
    child.sendline('y')
    child.expect_exact('已删除用户：' + username)
    resume(child)
    check('delete user preserves original UUID', content()['inbounds'][0]['settings']['clients'] == [{'id': admin, 'email': 'admin'}])
    check('deleting a user leaves certificate and domain inodes alone', cert_inodes() == inodes)
    check_reapply('delete user')
    child.sendline('3')
    child.expect_exact('请输入要删除的用户名/邮箱：')
    child.sendline('admin')
    child.expect_exact('[y/N]：')
    child.sendline('y')
    child.expect_exact('至少需要保留一个用户。')
    resume(child)
    before_restart = service_instance()
    child.sendline('6')
    child.expect_exact('Xray 服务已重启并正常运行。')
    resume(child)
    check('restart menu preserves settings and users', active() and content()['inbounds'][0]['settings']['clients'][0]['id'] == admin)
    check('explicit restart always starts a new process', service_instance() != before_restart)
    check_reapply('manual restart')
    before = (CONFIG.read_bytes(), digest(CERT), digest(KEY))
    child.sendline('7')
    child.expect_exact('请输入新域名（留空保留当前域名，仅更新证书）：')
    child.sendline('')
    child.expect_exact('强制重新签发证书？重复操作可能触发 CA 限额 [y/N]：')
    child.sendline('n')
    child.expect_exact('确定更新域名及证书？[y/N]：')
    child.sendline('n')
    resume(child)
    check('cancel certificate update leaves files unchanged', before == (CONFIG.read_bytes(), digest(CERT), digest(KEY)))
    child.sendline('7')
    child.expect_exact('请输入新域名（留空保留当前域名，仅更新证书）：')
    child.sendline('https://invalid/')
    child.expect_exact('域名格式错误')
    resume(child)
    child.sendline('8')
    close(child)

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def do_GET(self):
            self.send_response(200)
            self.send_header('Content-Length', str(len(b'xy-ci-ok\n')))
            self.end_headers()
            self.wfile.write(b'xy-ci-ok\n')
        def log_message(self, *args):
            pass
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 19080), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    direct = run('curl', '-fsS', '--max-time', '5', '--noproxy', '*', 'http://127.0.0.1:19080/', capture_output=True)
    check('local HTTP fixture responds directly', direct.stdout == 'xy-ci-ok\n')
    debug_config = content()
    debug_config['log']['loglevel'] = 'info'
    # Xray 26.10+ blocks private targets for VLESS by default. Allow only
    # this disposable local fixture, without changing generated production config.
    debug_config['outbounds'][0]['settings'] = {'finalRules': [
        {'action': 'allow', 'network': 'tcp', 'ip': ['127.0.0.1/32'], 'port': '19080'}]}

    Path('/tmp/debug-server.json').write_text(json.dumps(debug_config))
    manager('lock\napply_config /tmp/debug-server.json')
    proxy_test(admin)

    # Exercise a real core upgrade and one failed activation with the original client.
    upstream = Path('/tmp/xy-ci-upstream.sh')
    run('curl', '-fsSL', '--retry', '3',
        'https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh', '-o', str(upstream))
    run('bash', str(upstream), 'install', '--version', 'v26.10.31',
        '--manually-restart-later', '--no-update-service', '--without-logfiles')
    run('systemctl', 'restart', 'xray')
    core = Path('/usr/local/bin/xray')
    check('pinned old Xray core installed',
          '26.10.31' in run(str(core), '-version', capture_output=True).stdout.splitlines()[0])
    proxy_test(admin)

    tracked = (core, CONFIG, CERT, KEY, Path('/etc/xray-cert/domain.txt'),
               Path('/usr/local/share/xray/geoip.dat'), Path('/usr/local/share/xray/geosite.dat'),
               Path('/etc/systemd/system/xray.service'))
    def snapshot():
        return [(digest(p), p.stat().st_uid, p.stat().st_gid, p.stat().st_mode) for p in tracked]

    def main_pid():
        return run('systemctl', 'show', '-p', 'MainPID', '--value', 'xray',
                   capture_output=True).stdout.strip()

    previous = snapshot()
    marker = Path('/tmp/xy-ci-failed-activation')
    pinned_download = '''download() {
    if [[ $1 == "$INSTALL_URL" ]]; then
        cp /tmp/xy-ci-upstream.sh "$2"
    else
        curl -fsSL "$1" -o "$2"
    fi
}
'''
    fail_activation = '''eval "$(declare -f healthy_restart | sed '1s/healthy_restart/real_restart/')"
healthy_restart() {
    if [[ ! -e /tmp/xy-ci-failed-activation ]]; then
        /usr/local/bin/xray -version | grep -q '26[.]11[.]9' || return 98
        [[ $(systemctl show -p MainPID --value xray) == "$CI_OLD_PID" ]] || return 99
        systemctl stop xray || return
        touch /tmp/xy-ci-failed-activation || return
        return 19
    fi
    real_restart
}
install_xray'''
    failed = manager(pinned_download + fail_activation, check_result=False,
                     env=dict(os.environ, CI_OLD_PID=main_pid()))
    check('failed activation kept old process until cutover and restored old deployment',
          failed.returncode == 19 and marker.is_file() and active() and snapshot() == previous and
          digest(Path(f'/proc/{main_pid()}/exe')) == previous[0][0])
    proxy_test(admin)

    manager(pinned_download + 'install_xray')
    check('retry starts the upgraded core and preserves node and service settings',
          '26.11.9' in run(str(core), '-version', capture_output=True).stdout.splitlines()[0] and
          active() and digest(Path(f'/proc/{main_pid()}/exe')) == digest(core) != previous[0][0] and
          snapshot()[1:5] == previous[1:5] and snapshot()[-1] == previous[-1])
    proxy_test(admin)
    upgraded_pid = main_pid()
    manager(pinned_download + 'install_xray')
    check('identical update leaves Xray running without a restart', main_pid() == upgraded_pid)

    old_instance = service_instance()
    old_files = [(p.stat().st_ino, digest(p)) for p in tracked]
    http_failure = """curl() {
    while (( $# )); do
        if [[ $1 == -o ]]; then printf '%s' '{"message":"API rate limit exceeded"}' > "$2"; break; fi
        shift
    done
    printf 403
}
install_xray"""
    refused = manager(http_failure, check_result=False, capture_output=True)
    check('rate limit during version lookup is distinguished and leaves files alone',
          refused.returncode != 0 and '请求受限' in refused.stderr and service_instance() == old_instance and
          [(p.stat().st_ino, digest(p)) for p in tracked] == old_files)
    no_write = """latest_release() { echo v88.2.1; }
download() { printf 'exit 17\\n' > "$2"; }
install_xray"""
    failed = manager(no_write, check_result=False, capture_output=True)
    check('failure before upstream writes preserves inode, permissions and service',
          failed.returncode == 17 and service_instance() == old_instance and
          [(p.stat().st_ino, digest(p)) for p in tracked] == old_files)
    check_reapply('retry after installer failure')
    manager("latest_release() { echo v26.10.31; }\ndownload() { return 87; }\ninstall_xray")
    check('older latest release never downgrades the running core', old_instance == service_instance())

    manual = content()
    manual['log']['loglevel'] = 'warning'
    CONFIG.write_text(json.dumps(manual))
    before_manual = service_instance()
    manager(pinned_download + 'install_xray')
    check('manual config change invalidates cached deployment', service_instance() != before_manual and active())
    before = CONFIG.read_bytes()
    Path('/tmp/invalid.json').write_text('{invalid')
    result = manager('lock\napply_config /tmp/invalid.json', check_result=False)
    check('invalid JSON rejected without changing live config', result.returncode != 0 and CONFIG.read_bytes() == before and active())

    busy = content()
    busy['inbounds'][0]['port'] = 19080  # occupied by the real HTTP server
    Path('/tmp/busy.json').write_text(json.dumps(busy))
    result = manager('lock\napply_config /tmp/busy.json', check_result=False)
    check('failed real service restart rolls back config and service', result.returncode != 0 and CONFIG.read_bytes() == before and active())

    old_cert = digest(CERT)
    previous_instance = service_instance()
    run('/usr/local/bin/xy', '--renew-cron', timeout=30)
    check('unchanged certificate cron callback skips restart', service_instance() == previous_instance)
    # Calling the callback without the inherited descriptor must fail promptly.
    forged = run('/usr/local/bin/xy', '--renew-reload', 'ci.example.test', check=False,
                 env=dict(os.environ, XY_CRON_LOCK='1'), timeout=10)
    check('missing inherited cron lock rejected', forged.returncode != 0 and service_instance() == previous_instance)
    certificate()
    renewal_log = Path('/var/log/xy-acme.log')
    renewal_log.write_bytes(b'x' * 1048576)
    run('/usr/local/bin/xy', '--renew-cron', timeout=30)
    check('large renewal log rotated', Path(str(renewal_log) + '.1').is_file())
    check('locked cron and saved callback deploy matching new certificate',
          digest(CERT) != old_cert and active() and service_instance() != previous_instance)
    check_reapply('certificate renewal')
    good_cert, good_key = digest(CERT), digest(KEY)
    previous_instance = service_instance()
    certificate()
    shutil.copy(CERT, FIXTURE / 'fullchain.cer')
    result = run('/usr/local/bin/xy', '--renew-cron', check=False, timeout=30)
    check('mismatched certificate rejected without replacing active pair',
          result.returncode != 0 and digest(CERT) == good_cert and digest(KEY) == good_key
          and service_instance() == previous_instance and active())
    certificate()
    run('/usr/local/bin/xy', '--renew-cron', timeout=30)
    check('cron retries successfully after a failed deployment', digest(CERT) != good_cert and active())
    previous_instance = service_instance()
    result = manager('update_domain_cert', input='\nn\ny\n', capture_output=True)
    check('same-domain update skips unchanged service',
          '已跳过重启' in result.stdout and 'vless://' in result.stdout
          and previous_instance == service_instance())
    proxy_test(admin)

    run('systemctl', 'stop', 'xray')
    certificate()
    run('/usr/local/bin/xy', '--renew-cron', timeout=30)
    check('automatic renewal installs valid files while a stopped node remains stopped',
          not active() and digest(CERT) == digest(FIXTURE / 'fullchain.cer')
          and not Path('/run/xy/deployed.sha').exists())
    # A stopped unit may have been unloaded by systemd before startup.
    manager("""
        systemctl() {
            if [[ $1 == reset-failed ]]; then
                echo 'Unit xray.service not loaded.' >&2
                return 1
            fi
            command systemctl "$@"
        }
        restart_xray
    """)
    check('stopped unit starts despite reset-failed error', active())
    proxy_test(admin)


    # Exercise domain/certificate operations against real Xray, with CA calls replaced.
    certificate()
    domain_file = Path('/etc/xray-cert/domain.txt')
    baseline = (CONFIG.read_bytes(), domain_file.read_bytes(), digest(CERT), digest(KEY))
    result = manager('update_domain_cert', check_result=False, input='missing.example.test\ny\n')
    check('failed certificate issuance preserves live state', result.returncode != 0 and
          baseline == (CONFIG.read_bytes(), domain_file.read_bytes(), digest(CERT), digest(KEY)) and active())

    # A dedicated tool can coexist with a legacy domain managed by root's ACME.
    shared_home = Path('/root/.acme.sh')
    shared_home.mkdir(exist_ok=True)
    shutil.copy(FIXTURE.parent / 'acme.sh', shared_home / 'acme.sh')
    shared_domain = shared_home / FIXTURE.name
    FIXTURE.rename(shared_domain)
    result = manager('update_domain_cert', check_result=False, input='new.example.test\ny\n')
    new_dir = FIXTURE.parent / 'new.example.test_ecc'
    check('failed target only retires its own new renewal and retains legacy source',
          result.returncode != 0 and (new_dir / 'new.example.test.conf.removed').is_file()
          and not (new_dir / 'new.example.test.conf').exists()
          and (shared_domain / 'ci.example.test.conf').is_file() and active())
    selected = manager('DOMAIN=ci.example.test\nselect_acme\nprintf "%s" "$ACME_BASE"', capture_output=True)
    check('dedicated executable does not hide shared ACME domain', selected.stdout == str(shared_home))
    shared_domain.rename(FIXTURE)
    shared_domain.mkdir()
    (shared_domain / 'ci.example.test.conf').touch()
    duplicate = manager('DOMAIN=ci.example.test\nselect_acme', check_result=False, capture_output=True)
    check('ambiguous domain ownership rejected without changing files', duplicate.returncode != 0 and
          baseline == (CONFIG.read_bytes(), domain_file.read_bytes(), digest(CERT), digest(KEY)))
    (shared_domain / 'ci.example.test.conf').unlink()
    shared_domain.rmdir()

    certificate('foreign.example.test')
    foreign = FIXTURE.parent / 'foreign.example.test_ecc/foreign.example.test.conf'
    foreign.write_text("Le_RealKeyPath='/etc/another-service/key.pem'\nLe_ReloadCmd='reload-other'\n")
    old_foreign = digest(foreign)
    result = manager('update_domain_cert', check_result=False, input='foreign.example.test\ny\n', capture_output=True)
    check('foreign certificate deployment is never taken over', result.returncode != 0 and
          '未接管' in result.stderr and digest(foreign) == old_foreign and active())

    certificate('wrong.example.test')
    wrong_conf = FIXTURE.parent / 'wrong.example.test_ecc/wrong.example.test.conf'
    binding = ("Le_RealKeyPath='/etc/xray-cert/server.key'\nLe_RealFullChainPath='/etc/xray-cert/server.crt'\n"
               "Le_ReloadCmd='__ACME_BASE64__START_c3lzdGVtY3RsIHJlc3RhcnQgeHJheQ==__ACME_BASE64__END_'\n"
               "Le_InstallCertSuccessTime='1'\n")
    wrong_conf.write_text(binding)
    shutil.copy(FIXTURE / 'fullchain.cer', FIXTURE.parent / 'wrong.example.test_ecc/fullchain.cer')
    shutil.copy(FIXTURE / 'key.pem', FIXTURE.parent / 'wrong.example.test_ecc/key.pem')
    result = manager('update_domain_cert', check_result=False, input='wrong.example.test\ny\n')
    check('wrong-domain certificate rejected without changing live state', result.returncode != 0 and
          baseline == (CONFIG.read_bytes(), domain_file.read_bytes(), digest(CERT), digest(KEY)) and active())
    check('failed switch restores only prior deployment fields and preserves new metadata',
          sorted(wrong_conf.read_text().splitlines()) == sorted(binding.splitlines() + ["Le_Other='new'"]))

    certificate('next.example.test')
    target_conf = FIXTURE.parent / 'next.example.test_ecc/next.example.test.conf'
    archived_conf = Path(str(target_conf) + '.removed')
    target_conf.rename(archived_conf)
    # Inject failure only in the first restart; rollback must really restart Xray.
    rollback_code = """eval "$(declare -f healthy_restart | sed '1s/healthy_restart/real_restart/')"
healthy_restart() {
    if [[ ! -e /tmp/xy-fail-once ]]; then touch /tmp/xy-fail-once; return 1; fi
    real_restart
}
update_domain_cert"""
    result = manager(rollback_code, check_result=False, input='next.example.test\ny\n')
    check('failed domain deployment restores domain/config/certificates/service', result.returncode != 0 and
          baseline == (CONFIG.read_bytes(), domain_file.read_bytes(), digest(CERT), digest(KEY)) and active())
    check('failed activation retires a restored renewal without removing its archive',
          not target_conf.exists() and archived_conf.exists() and (FIXTURE / 'ci.example.test.conf').exists())

    child = spawn('/usr/local/bin/xy')
    child.expect_exact(MENU)
    child.sendline('7')
    child.expect_exact('请输入新域名（留空保留当前域名，仅更新证书）：')
    child.sendline('next.example.test')
    child.expect_exact('确定更新域名及证书？[y/N]：')
    child.sendline('y')
    child.expect_exact('域名及证书更新完成。')
    child.expect_exact('@next.example.test:8443')
    child.expect_exact('是否清理旧域名证书？[y/N]：')
    run('flock', '-n', '/run/xy/manager.lock', 'true')
    child.sendline('')
    resume(child)
    check('cleanup defaults to preserving old archive and staging',
          (FIXTURE / 'ci.example.test.conf.removed').is_file() and Path('/etc/xray-cert/staging/ci.example.test/server.key').is_file())
    check('domain change preserves full Xray config', CONFIG.read_bytes() == baseline[0])
    check('domain change deploys matching certificate and domain', domain_file.read_text().strip() == 'next.example.test' and active())
    child.sendline('8')
    close(child)
    proxy_test(admin, 'next.example.test')
    check_reapply('domain switch')
    current_cert = digest(CERT)
    run('/usr/local/bin/xy', '--renew-reload', 'ci.example.test')
    check('old domain callback cannot replace new certificate', digest(CERT) == current_cert and active())

    # Force a same-domain renewal through the menu and verify actual certificate replacement.
    certificate('next.example.test')
    child = spawn('/usr/local/bin/xy')
    child.expect_exact(MENU)
    child.sendline('7')
    child.expect_exact('请输入新域名（留空保留当前域名，仅更新证书）：')
    child.sendline('')
    child.expect_exact('强制重新签发证书？重复操作可能触发 CA 限额 [y/N]：')
    child.sendline('y')
    child.expect_exact('确定更新域名及证书？[y/N]：')
    child.sendline('y')
    child.expect_exact('域名及证书更新完成。')
    resume(child)
    child.sendline('8')
    close(child)
    check('same-domain certificate refresh preserves configuration', CONFIG.read_bytes() == baseline[0] and digest(CERT) != current_cert and active())
    proxy_test(admin, 'next.example.test')


    # Switching back to an archived domain restores its ACME renewal configuration.
    result = manager('update_domain_cert', input='ci.example.test\ny\nn\n')
    check('returning to previous domain restores renewal config', domain_file.read_text().strip() == 'ci.example.test' and
          (FIXTURE / 'ci.example.test.conf').is_file() and CONFIG.read_bytes() == baseline[0] and active())
    proxy_test(admin)


    # Refuse deleting the current certificate or a path outside the managed homes.
    result = manager('lock\ncleanup_old_domain_cert ci.example.test "$ACME_HOME" _ecc', check_result=False)
    check('cleanup refuses active domain', result.returncode != 0 and (FIXTURE / 'key.pem').is_file() and active())
    result = manager('lock\ncleanup_old_domain_cert next.example.test /tmp _ecc', check_result=False)
    check('cleanup refuses unrecognized ACME home', result.returncode != 0)

    unrelated = FIXTURE.parent / 'unrelated.example.test_ecc'
    unrelated.mkdir()
    (unrelated / 'keep').write_text('must survive')
    protected = Path('/tmp/xy-protected-cert')
    protected.mkdir()
    (protected / 'keep').write_text('must survive')
    old_stage = Path('/etc/xray-cert/staging/next.example.test')
    shutil.rmtree(old_stage)
    old_stage.symlink_to(protected, target_is_directory=True)
    result = manager('lock\ncleanup_old_domain_cert next.example.test "$ACME_HOME" _ecc', check_result=False)
    check('cleanup refuses symlink without deleting either target', result.returncode != 0 and
          (protected / 'keep').is_file() and (FIXTURE.parent / 'next.example.test_ecc/key.pem').is_file())
    old_stage.unlink()

    # Simulate legacy staging left behind by versions predating per-domain paths.
    shutil.copy(CERT, '/etc/xray-cert/staging/server.crt')
    shutil.copy(KEY, '/etc/xray-cert/staging/server.key')

    # Opt-in cleanup is offered after success and after the new client link.
    child = spawn('/usr/local/bin/xy')
    child.expect_exact(MENU)
    child.sendline('7')
    child.expect_exact('请输入新域名（留空保留当前域名，仅更新证书）：')
    child.sendline('next.example.test')
    child.expect_exact('确定更新域名及证书？[y/N]：')
    child.sendline('y')
    child.expect_exact('域名及证书更新完成。')
    child.expect_exact('@next.example.test:8443')
    child.expect_exact('是否清理旧域名证书？[y/N]：')
    proxy_test(admin, 'next.example.test')
    child.sendline('y')
    child.expect_exact('已清理旧域名 ci.example.test 的证书存档和暂存文件。')
    resume(child)
    child.sendline('8')
    close(child)
    check('opt-in cleanup removes only old domain files',
          not FIXTURE.exists() and not Path('/etc/xray-cert/staging/ci.example.test').exists() and
          not Path('/etc/xray-cert/staging/server.crt').exists() and not Path('/etc/xray-cert/staging/server.key').exists() and
          (unrelated / 'keep').read_text() == 'must survive' and
          (FIXTURE.parent / 'acme.sh').is_file() and Path('/etc/cron.d/xy-acme').is_file() and
          (FIXTURE.parent / 'next.example.test_ecc/key.pem').is_file() and
          domain_file.read_text().strip() == 'next.example.test' and CONFIG.read_bytes() == baseline[0] and active())
    run('/usr/local/bin/xy', '--renew-reload', 'next.example.test')
    proxy_test(admin, 'next.example.test')

    # Bootstrap under sudo must still read the menu from /dev/tty.
    run('useradd', '-m', 'ciuser')
    sudoers = Path('/etc/sudoers.d/xy-ci')
    sudoers.write_text('ciuser ALL=(ALL) NOPASSWD: ALL\n')
    sudoers.chmod(0o440)
    before = CONFIG.read_bytes()
    previous_inode = Path('/usr/local/bin/xy').stat().st_ino
    curl_wrapper.unlink()
    run('apt-get', 'remove', '-y', 'curl')
    manager('restart_xray')
    check('manual restart works without curl', active() and not shutil.which('curl'))
    child = spawn('runuser', ['-u', 'ciuser', '--', 'bash', str(entry)])
    child.expect_exact(MENU)
    child.sendline('8')
    close(child)
    check('bootstrap replaces manager inode', Path('/usr/local/bin/xy').stat().st_ino != previous_inode)
    check('non-root entry restores curl and preserves configuration', shutil.which('curl') is not None and CONFIG.read_bytes() == before)

    shared = Path('/root/.acme.sh/unrelated-site.keep')
    shared.parent.mkdir(exist_ok=True)
    shared.write_text('must survive')
    child = spawn('/usr/local/bin/xy')
    child.expect_exact(MENU)
    child.sendline('5')
    child.expect_exact('确定彻底卸载？[y/N]：')
    manager('add_user', input='last-minute-change\n')
    child.sendline('y')
    child.expect_exact('域名或配置已变化')
    resume(child)
    check('stale uninstall confirmation preserves changed deployment',
          active() and CONFIG.is_file() and CERT.is_file())
    child.sendline('5')
    child.expect_exact('确定彻底卸载？[y/N]：')
    child.sendline('y')
    child.expect_exact('卸载完成。')
    close(child)
    check('uninstall removes manager/config/cert/cron/logs', all(not p.exists() for p in (
        CONFIG, CERT, KEY, Path('/usr/local/bin/xy'), Path('/etc/cron.d/xy-acme'),
        Path('/var/log/xy-acme.log.1'), Path('/run/xy/deployed.sha'))))
    check('uninstall preserves shared ACME directory', shared.read_text() == 'must survive')
    print('ALL INTEGRATION CHECKS PASSED. Public ACME issuance was NOT tested.', flush=True)


if __name__ == '__main__':
    main()
