# Маленькие заменители архивов CMS. Установщики внутри проверяют то же, что настоящие:
# имена параметров, длину пароля, наличие файлов - и так же молчат о своих ошибках.
import hashlib, json, os, sys, zipfile
out = sys.argv[1]; os.makedirs(out)
COMMON = r"""<?php
$F = getenv('F');
function opt($n) { global $argv; foreach ($argv as $i => $a) {
    if (strpos($a, "--$n=") === 0) return substr($a, strlen($n) + 3);
    if ($a === "--$n") return $argv[$i + 1] ?? ''; } return null; }
function rec($what) { global $F, $argv; file_put_contents("$F/cms.log", "$what " . json_encode(array_slice($argv, 1), JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES) . "\n", FILE_APPEND); }
function need($c, $m) { if (!$c) { echo "ERROR: $m\n"; exit(getenv('QUIET') ? 0 : 1); } }
if (getenv('HANG')) { touch("$F/hang"); sleep(30); }
$PUB = getcwd(); need((fileperms($PUB) & 0777) === 0700, "public открыт во время установки");
if (getenv('FIX_FAIL')) { file_put_contents("$F/db/" . basename(glob("$F/db/ws_*")[0]), "3"); need(false, 'сбой'); }
"""
J = COMMON + r"""rec('joomla'); need($argv[1] === 'install', 'команда');
foreach (['site-name','admin-user','admin-username','admin-email','admin-password','db-type','db-host','db-user','db-pass','db-name'] as $k) need(opt($k), $k);
need(strlen(opt('admin-password')) >= 12, 'пароль'); file_put_contents("$F/db/" . opt('db-name'), '70');
if (opt('db-type') === 'pgsql') shell_exec("PGPASSWORD=" . opt('db-pass') . " /usr/bin/psql -h $F/pg -U " . opt('db-user') . " -c 'CREATE TABLE j_users(x int)' " . opt('db-name'));
file_put_contents("$PUB/configuration.php", '<?php // ' . opt('site-name') . "\nclass JConfig {\n\tpublic \$host = 'localhost';\n\tpublic \$user = '" . opt('db-user') . "';\n\tpublic \$password = '" . opt('db-pass') . "';\n\tpublic \$db = '" . opt('db-name') . "';\n\tpublic \$dbprefix = 'j_';\n\tpublic \$smtppass = 'other';\n\tpublic \$log_path = '$PUB/administrator/logs';\n}\n"); unlink("$PUB/installation/joomla.php"); rmdir("$PUB/installation");
"""
JC = "<?php file_put_contents(getenv('F').'/cms.log', 'config '.implode(' ', array_slice($argv,1)).\"\\n\", FILE_APPEND);"
QUIET = COMMON.replace("<?php\n", "<?php putenv('QUIET=1');\n", 1)
O = QUIET + r"""rec('opencart'); need($argv[1] === 'install', 'команда');
foreach (['username','email','password','http_server','db_username','db_password','db_database'] as $k) need(opt($k), $k);
need(strlen(opt('password')) >= 5 && strlen(opt('password')) <= 20, 'пароль'); need(is_file("$PUB/config.php") && is_file("$PUB/admin/config.php"), 'config');
file_put_contents("$F/db/" . opt('db_database'), '150'); $u = opt('http_server');
$db = "define('DB_HOSTNAME', 'localhost');\ndefine('DB_USERNAME', '" . opt('db_username') . "');\ndefine('DB_PASSWORD', '" . opt('db_password') . "');\ndefine('DB_DATABASE', '" . opt('db_database') . "');\ndefine('DB_PREFIX', 'oc_');\n";
$c = "<?php\n{$db}define('HTTP_SERVER', '$u');\ndefine('DIR_STORAGE', DIR_SYSTEM . 'storage/');\ndefine('DIR_LOGS', DIR_STORAGE . 'logs/');\n";
file_put_contents("$PUB/config.php", $c); file_put_contents("$PUB/admin/config.php", str_replace("$u'", "{$u}admin/'", $c) . "define('HTTP_CATALOG', '$u');\n");
"""
M = QUIET + r"""need(ini_get('memory_limit') === '512M', 'memory_limit'); rec('modx'); $raw = file_get_contents(opt('config')); preg_match_all('~<(\w+)>([^<>]*)</\1>~', $raw, $m);
$x = (object) array_map(fn($v) => html_entity_decode($v), array_combine($m[1], $m[2])); need(opt('installmode') === 'new', 'режим');
foreach (['database','database_user','database_password','cmsadmin','cmspassword','cmsadminemail','core_path','context_web_path'] as $k) need((string) $x->$k !== '', $k);
need(is_dir($x->core_path), 'core_path'); need((fileperms(opt('config')) & 077) === 0, 'права config.xml');
file_put_contents("$F/db/" . $x->database, '60'); file_put_contents($x->core_path . 'config/config.inc.php', "<?php\n\$database_server = 'localhost';\n\$database_user = '$x->database_user';\n\$database_password = '$x->database_password';\n\$dbase = '$x->database';\n\$table_prefix = 'modx_';\n\$database_dsn = 'mysql:host=localhost;dbname=$x->database;charset=utf8mb4';\n\$http_host='$x->http_host';\n\$modx_core_path= '$x->core_path';\n"); file_put_contents("$F/modx.xml", $raw);
"""
W = COMMON.replace("need((fileperms", "if (in_array('install', $argv)) need((fileperms") + r"""rec('wp'); $a = implode(' ', $argv); $y = file_get_contents(getenv('WP_CLI_CONFIG_PATH')); need(opt('path') === $PUB, 'path');
if (strpos($a, 'core download')) { file_put_contents("$PUB/index.php", '<?php'); mkdir("$PUB/wp-admin"); }
if (strpos($a, 'config create')) { need(preg_match('/config create:\n  dbpass: "(\w{32})"/', $y, $m), 'dbpass');
    file_put_contents("$PUB/wp-config.php", "<?php\ndefine( 'DB_NAME', '" . opt('dbname') . "' );\ndefine( 'DB_USER', '" . opt('dbuser') . "' );\ndefine( 'DB_PASSWORD', '$m[1]' );\ndefine( 'DB_HOST', 'localhost' );\n"); }
if (strpos($a, 'core install')) { need(preg_match('/core install:\n  admin_password: "\w{18}"/', $y) && opt('url') && opt('title') && opt('admin_user') && opt('admin_email'), 'install'); file_put_contents("$F/db/ws_a_ru", '12'); }
"""
# OpenCart 3: установщик с обработчиком ошибок из PHP 7
O3 = QUIET + r"""error_reporting(E_ALL);
function handleError($errno, $errstr, $errfile, $errline, array $errcontext) { return !(error_reporting() & $errno) ? false : throw new Exception($errstr); }
set_error_handler('handleError'); strlen(null); $x = []; @$x['нет'];
rec('opencart3'); $o = array_slice($argv, 2); need($argv[1] === 'install' && opt('language') === null, 'команда');
foreach (['username','email','password','http_server','db_username','db_password','db_database'] as $k) need(opt($k), $k);
file_put_contents("$F/db/" . opt('db_database'), '130'); $u = opt('http_server');
$c = "<?php\ndefine('HTTP_SERVER', '$u');\ndefine('HTTPS_SERVER', '$u');\ndefine('DIR_STORAGE', DIR_SYSTEM . 'storage/');\n";
file_put_contents("$PUB/config.php", $c); file_put_contents("$PUB/admin/config.php", str_replace("$u'", "{$u}admin/'", $c) . "define('HTTPS_CATALOG', '$u');\n");
"""
D = "<?php function install_drupal($l, $s) { $argv = $GLOBALS['argv'] ?? []; " + COMMON.replace("<?php\n", "").replace("function opt", "} function opt").replace("if (getenv('HANG'))", "function go($s) { $F = getenv('F'); if (getenv('HANG'))") + r"""
    file_put_contents("$F/cms.log", 'drupal ' . json_encode($s, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES) . "\n");
    $db = $s['forms']['install_settings_form']; $db = $db[$db['driver']]; $a = $s['forms']['install_configure_form'];
    need($s['interactive'] === false && $db['username'] && $db['password'] && $a['site_name'] && $a['account']['name'] && $a['account']['pass']['pass1'] === $a['account']['pass']['pass2'], 'параметры');
    need(strpos(file_get_contents("$PUB/sites/default/settings.php"), 'trusted_host_patterns') !== false, 'settings');
    file_put_contents("$PUB/sites/default/settings.php", "\$databases['default']['default'] = array (\n  'database' => '$db[database]',\n  'username' => '$db[username]',\n  'password' => '$db[password]',\n  'prefix' => '',\n  'host' => 'localhost',\n);\n\$redis = ['password' => 'other'];\n", FILE_APPEND);
    if (strpos($s['forms']['install_settings_form']['driver'], 'mysql')) file_put_contents("$F/db/" . $db['database'], '75'); }
"""
D = D.replace("$argv = $GLOBALS['argv'] ?? []; $F = getenv('F');", "go($s);")
PS = COMMON + r"""need($argc > 5, 'argc'); rec('prestashop'); foreach (['domain','db_server','db_user','db_password','db_name','name','email','password','country','timezone'] as $k) need(opt($k), $k);
need(!preg_match('/[<>={}|`]/', opt('name')), 'название'); file_put_contents("$F/db/" . opt('db_name'), '280'); mkdir("$PUB/var/cache", 0777, true); touch("$PUB/var/cache/x");
file_put_contents("$PUB/app/config/parameters.php", "<?php return array (\n  'parameters' => array (\n    'database_host' => '127.0.0.1',\n    'database_name' => '" . opt('db_name') . "',\n    'database_user' => '" . opt('db_user') . "',\n    'database_password' => '" . opt('db_password') . "',\n    'database_prefix' => 'ps_',\n  ),\n);"); rename("$PUB/admin", "$PUB/admin123qwe"); unlink("$PUB/install/index_cli.php"); rmdir("$PUB/install");
"""
def z(name, files):
    p = os.path.join(out, name)
    with zipfile.ZipFile(p, "w") as f:
        for k, v in files.items(): f.writestr(k, v)
    return p
def rel(repo, items):
    json.dump([{"tag_name": t, "draft": False, "prerelease": pre, "assets": [{"name": n, "browser_download_url": f"https://github.com/{repo}/releases/download/{t}/{n}",
        "digest": "sha256:" + hashlib.sha256(open(os.path.join(out, n), "rb").read()).hexdigest() if os.path.exists(os.path.join(out, n)) else None}]} for t, pre, n in items],
        open(os.path.join(out, repo.replace("/", "_") + "_releases"), "w"))
for v in ("6.10.0", "6.2.2", "5.4.12"):
    z(f"Joomla_{v}-Stable-Full_Package.zip", {"index.php": v, "administrator/index.php": "", "installation/joomla.php": J, "cli/joomla.php": JC})
rel("joomla/joomla-cms", [("7.0.0-alpha1", True, "Joomla_7.0.0-alpha1-Alpha-Full_Package.zip"), ("6.2.2", False, "Joomla_6.2.2-Stable-Full_Package.zip"),
    ("5.4.12", False, "Joomla_5.4.12-Stable-Full_Package.zip"), ("6.10.0", False, "Joomla_6.10.0-Stable-Full_Package.zip")])
z("opencart-4.1.0.4.zip", {"readme.txt": "", "upload/index.php": "", "upload/config-dist.php": "", "upload/admin/config-dist.php": "", "upload/admin/index.php": "",
    "upload/install/cli_install.php": O, "upload/system/storage/logs/index.html": ""})
oc3 = {"upload/index.php": "", "upload/admin/index.php": "", "upload/install/cli_install.php": O3, "upload/system/storage/logs/index.html": ""}
z("opencart-3.0.5.1.zip", oc3); z("v3.0.4.1.zip", {"ocStore-3.0.4.1/" + k: v for k, v in oc3.items()})
json.dump([{"name": n} for n in ("v3.0.4.1", "v3.0.3.7")], open(os.path.join(out, "ocStore_ocStore_tags"), "w"), indent=1)
md5 = lambda n: hashlib.md5(open(os.path.join(out, n), "rb").read()).hexdigest()
xml = ""
for v in ("12.0.1", "11.5.1", "12.1.0-beta1"):
    new = not v.startswith("11."); al = "<?php return require __DIR__ . '%s/vendor/autoload.php';" % ("/.." if new else "")
    z(f"drupal-{v}.zip", {f"drupal-{v}/" + ("web/" if new and k[:6] != "vendor" else "") + k: t for k, t in {"index.php": "", "autoload.php": al, "autoload_runtime.php": al, "vendor/autoload.php": "<?php return is_dir(dirname(__DIR__) . '/web/core') || is_dir(dirname(__DIR__) . '/core') ? 1 : exit(1);", "core/includes/install.core.inc": D, "sites/default/default.settings.php": "<?php\n"}.items()})
    xml += f"<release><version>{v}</version><status>published</status><files>" + "".join(f"<file><url>https://ftp.drupal.org/files/projects/drupal-{v}.{e}</url><archive_type>{e}</archive_type><md5>{md5(f'drupal-{v}.zip')}</md5></file>" for e in ("tar.gz", "zip")) + "</files></release>"
open(os.path.join(out, "current"), "w").write(f"<?xml version='1.0'?><project><releases>{xml}</releases></project>")
z("inner.zip", {"index.php": "", "admin/index.php": "", "app/config/x": "", "install/index_cli.php": PS})
with zipfile.ZipFile(os.path.join(out, "prestashop.zip"), "w") as f: f.write(os.path.join(out, "inner.zip"), "prestashop.zip"); f.writestr("index.php", "")
json.dump({"version": "9.2.2", "php_max_version": "8.5", "zip_download_url": "https://api.prestashop-project.org/assets/x/prestashop.zip", "zip_md5": md5("prestashop.zip")}, open(os.path.join(out, "stable"), "w"))
# Node.js: вместо node отвечает небольшой сервер на Python
NODE = """#!/bin/bash
[[ $1 != --version ]] || { echo VER; exit; }
exec python3 "$1" VER
"""
NPM = """#!/bin/bash
echo "npm $*" >> "$F/npm.log"; [[ $1 != ci && $1 != install ]] || { mkdir -p node_modules; exit; }
[[ $1 != run || $2 != build ]] || exit 0
exec python3 server.js VER
"""
import io, tarfile
for sfx, v in (("", "v24.24.0"), (".2", "v24.25.0")):
    n = f"node-{v}-linux-x64.tar.gz"
    with tarfile.open(os.path.join(out, n), "w:gz") as t:
        for k, b in (("bin/node", NODE), ("bin/npm", NPM)):
            i = tarfile.TarInfo(f"node-{v}-linux-x64/{k}"); b = b.replace("VER", v).encode(); i.size = len(b); i.mode = 0o755; t.addfile(i, io.BytesIO(b))
    h = hashlib.sha256(open(os.path.join(out, n), "rb").read()).hexdigest()
    open(os.path.join(out, "SHASUMS" + sfx), "w").write(f"{'0'*64}  node-{v}-linux-arm64.tar.gz\n{h}  {n}\n")
rel("opencart/opencart", [("3.0.5.1", False, "opencart-3.0.5.1.zip"), ("4.1.0.4", False, "opencart-4.1.0.4.zip")])
z("modx-3.2.5-pl.zip", {"modx-3.2.5-pl/index.php": "", "modx-3.2.5-pl/setup/index.php": M, "modx-3.2.5-pl/core/config/x": "", "modx-3.2.5-pl/core/cache/old": "", "modx-3.2.5-pl/manager/index.php": ""})
json.dump([{"name": n} for n in ("v3.2.4-pl", "v3.2.5-pl", "v3.3.0-rc1", "v2.8.8-pl")], open(os.path.join(out, "modxcms_revolution_tags"), "w"), indent=1)
open(os.path.join(out, "wp-cli-3.0.1.phar"), "w").write(W)
rel("wp-cli/wp-cli", [("v3.0.1", False, "wp-cli-3.0.1.phar")])
# Почта: Stalwart, stalwart-cli и Roundcube
def tar(name, mode, files):
    with tarfile.open(os.path.join(out, name), mode) as t:
        for k, b in files.items():
            i = tarfile.TarInfo(k); b = b.encode(); i.size = len(b); i.mode = 0o644; t.addfile(i, io.BytesIO(b))
sha = lambda n: hashlib.sha256(open(os.path.join(out, n), "rb").read()).hexdigest()
FAKE = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_stalwart.py"), encoding="utf8").read()
tar("stalwart-x86_64-unknown-linux-gnu.tar.gz", "w:gz", {"stalwart": FAKE})
tar("stalwart-cli-x86_64-unknown-linux-gnu.tar.xz", "w:xz", {"stalwart-cli-x86_64-unknown-linux-gnu/stalwart-cli": FAKE})
open(os.path.join(out, "stalwart-x86_64-unknown-linux-gnu.tar.gz.sha256"), "w").write(sha("stalwart-x86_64-unknown-linux-gnu.tar.gz") + "  x\n")
json.dump([{"tag_name": t} for t in ("v1.5.0", "v1.4.10", "v1.4.2", "v1.4.11-rc.1", "v1.4.0")], open(os.path.join(out, "stalwartlabs_stalwart_releases"), "w"), indent=1)
RC = "<?php chdir(__DIR__ . '/..'); $d = dirname(getcwd()) . '/webmail'; $config = []; include 'config/config.inc.php'; if (getenv('RC_FAIL') || strlen($config['des_key']) !== 24) exit(1);\n" \
     "file_put_contents(\"$d/db.sqlite\", VER . \"\\n\", FILE_APPEND);\n"
for v in ("1.7.7", "1.7.10"):
    d = f"roundcubemail-{v}/"
    tar(f"roundcubemail-{v}-complete.tar.gz", "w:gz", {d + k: t for k, t in {"public_html/index.php": "", "public_html/static.php": "", "public_html/installer.php": "", "installer/index.php": "", "bin/initdb.sh": "",
        "bin/updatedb.sh": RC.replace("VER", f"'{v}'"), "SQL/sqlite.initial.sql": "", "config/defaults.inc.php": "", "plugins/password/drivers/x.php": "",
        "program/include/iniset.php": f"<?php\ndefine('RCMAIL_VERSION', '{v}');\n"}.items()})
rel("roundcube/roundcubemail", [("1.8.0", False, "roundcubemail-1.7.7-complete.tar.gz"), ("1.7.7", False, "roundcubemail-1.7.7-complete.tar.gz")])
os.rename(os.path.join(out, "roundcube_roundcubemail_releases"), os.path.join(out, "rc_old"))
rel("roundcube/roundcubemail", [("1.7.7", False, "roundcubemail-1.7.7-complete.tar.gz"), ("1.7.10", False, "roundcubemail-1.7.10-complete.tar.gz")])
