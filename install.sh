#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo 'Run as root.'; exit 1; }
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
for cmd in python3 pveversion apt-get systemctl curl flock dpkg gpg; do
 command -v "$cmd" >/dev/null || { echo "Missing dependency: $cmd"; exit 1; }
done
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_CODENAME:-} == trixie && $(pveversion) == pve-manager/9.* ]] || { echo 'Requires Proxmox VE 9 on Debian Trixie.'; exit 1; }
umask 077
exec 9>/run/proxmox-quicksetup.lock
flock -n 9 || { echo 'Another QuickSetup is running.'; exit 1; }
export QUICKSETUP_SOURCE="${BASH_SOURCE[0]}"
exec python3 -I -u - "$@" <<'PY'
import argparse, hashlib, json, os, pathlib, re, shutil, signal, subprocess, tempfile, time
import concurrent.futures
import fcntl
import sys
import contextlib
import stat
from urllib.parse import urlsplit

P = pathlib.Path
APT = P("/etc/apt")
BASE = P("/usr/share/javascript/proxmox-widget-toolkit")
KEY = P("/usr/share/keyrings/proxmox-archive-keyring.gpg")
STATE = P("/root/proxmox-quicksetup-backups")
MARK = "/*QuickSetup-no-nag-v1*/"
DESIRED = f"Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-no-subscription\nSigned-By: {KEY}\n"


def run(*args):
    subprocess.run(args, check=True)


def fields(stanza):
    result = {}
    current = None
    for line in stanza.splitlines():
        if line.startswith("#"):
            continue
        if line.startswith((" ", "\t")) and current:
            result[current] += " " + line.strip()
            continue
        if not line.strip():
            continue
        m = re.fullmatch(r"([\w-]+):\s*(.*)", line)
        if not m:
            raise ValueError("Malformed Deb822 stanza")
        current = m[1].lower()
        if current in result:
            raise ValueError("Duplicate Deb822 field: " + current)
        result[current] = m[2].strip()
    return result


def enterprise(uri):
    return urlsplit(uri).hostname == "enterprise.proxmox.com"


def compatible(uri, suite, signed):
    u = urlsplit(uri)
    return (
        u.scheme in ("http", "https")
        and u.hostname == "download.proxmox.com"
        and not u.username
        and not u.password
        and u.port is None
        and not u.query
        and not u.fragment
        and u.path.rstrip("/") == "/debian/pve"
        and suite == "trixie"
        and signed == str(KEY)
    )


def check_channel(path, uris, suites, components):
    if any(map(enterprise, uris)) and suites != ["trixie"]:
        raise ValueError(f"Wrong enterprise suite in {path}")
    if set(components) & {"pvetest", "pve-test", "ceph-test"} or (
        "test" in components and any("/debian/ceph" in u or "/debian/pve" in u for u in uris)
    ):
        raise ValueError(f"Conflicting test repository in {path}")


def supports_native(f):
    def values(key):
        return set(f.get(key, "").replace(",", " ").split())

    for key, add, remove in (("arch", "arch+", "arch-"),
                             ("architectures", "architectures-add", "architectures-remove")):
        base = values(key) if key in f else {"amd64"}
        if "amd64" not in (base | values(add)) - values(remove):
            return False
    return True


def plan_sources(apt, originals=None):
    changes = {}
    found = 0
    ceph = False
    target = apt / "sources.list.d/proxmox.sources"
    for p in [
        apt / "sources.list",
        *sorted((apt / "sources.list.d").glob("*.list")),
        *sorted((apt / "sources.list.d").glob("*.sources")),
    ]:
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise ValueError(f"Unsafe source: {p}")
        if not p.exists():
            continue
        raw = p.read_bytes()
        if originals is not None:
            originals[p] = raw
        s = raw.decode().replace("\r\n", "\n")
        updated = s
        if p.suffix == ".sources":
            parts = re.split(r"(\n[ \t]*\n)", s)
            for i in range(0, len(parts), 2):
                f = fields(parts[i])
                uris = f.get("uris", "").split()
                comps = f.get("components", "").split()
                if f.get("enabled", "yes").lower() in ("no", "false", "0"):
                    continue
                check_channel(p, uris, f.get("suites", "").split(), comps)
                if any(map(enterprise, uris)):
                    if not all(map(enterprise, uris)):
                        raise ValueError(f"Mixed Enterprise URIs: {p}")
                    ceph |= any("/ceph" in u for u in uris)
                    if "enabled" in f:
                        parts[i] = re.sub(
                            r"(?im)^Enabled:[^\n]*(?:\n[ \t]+[^\n]*)*",
                            "Enabled: no",
                            parts[i],
                        )
                    else:
                        parts[i] = (
                            parts[i].rstrip("\n")
                            + "\nEnabled: no"
                            + ("\n" if parts[i].endswith("\n") else "")
                        )
                elif "pve-no-subscription" in comps and "deb" in f.get("types", "").split():
                    if (
                        set(f)
                        - {
                            "types",
                            "uris",
                            "suites",
                            "components",
                            "signed-by",
                            "enabled",
                        }
                        or comps != ["pve-no-subscription"]
                        or len(uris) != 1
                        or not compatible(uris[0], f.get("suites"), f.get("signed-by"))
                    ):
                        raise ValueError(f"Conflicting PVE source: {p}")
                    found += 1
            updated = "".join(parts)
        else:
            lines = s.splitlines(keepends=True)
            for i, line in enumerate(lines):
                m = re.match(
                    r"^\s*(deb(?:-src)?)\s+(?:\[([^\]]*)\]\s+)?(\S+)\s+(\S+)\s+([^#\n]+)",
                    line,
                )
                if not m:
                    continue
                kind, opts, uri, suite, comps = m.groups()
                check_channel(p, [uri], [suite], comps.split())
                if enterprise(uri):
                    ceph |= "/ceph" in uri
                    lines[i] = "# " + line
                elif kind == "deb" and "pve-no-subscription" in comps.split():
                    signed = re.search(r"(?:^|\s)signed-by=(\S+)", opts or "")
                    if (
                        len((opts or "").split()) != 1
                        or comps.split() != ["pve-no-subscription"]
                        or not compatible(uri, suite, signed[1] if signed else None)
                    ):
                        raise ValueError(f"Conflicting PVE source: {p}")
                    found += 1
            updated = "".join(lines)
        if updated != s:
            changes[p] = updated
    if found > 1:
        raise ValueError("Duplicate active PVE sources")
    if not found:
        old = changes.get(target, target.read_text() if target.exists() else "")
        changes[target] = old.rstrip() + "\n\n" + DESIRED if old.strip() else DESIRED
    return changes, ceph


POPUPS = (
    (
        "108366cbd62dd814b1d80786b863c8751fd6e0b68f16736966b2c15ccdbc6449",
        "299ee6bc1ac92560be27a4867cd2e8d3c31bfb130e4d61ab347068c44ca1fc0c",
        "orig_cmd()",
        "})",
    ),
    (
        "1c2df6ba0db86198fba4512af3c02c8b932d87767f336984781b73fc7f741330",
        "934e2c56db73f6f63283b9e4f1ce7f8c8f40115d8c295cdbfec6adcc155629f3",
        "a()",
        "}})",
    ),
)


# Only patch the specific popup branch, preserving the request and other callbacks.
def patch(s):
    # Refuse old broad bypass: require reinstall of matching toolkit first.
    if "PortableDevelopment-no-nag" in s:
        raise ValueError("Legacy broad patch detected; reinstall matching toolkit package first")
    # Match the complete vendor method, independent of changes elsewhere
    # in the bundle. Accept only its original or exact patched form.
    if len(re.findall(r"\bchecked_command\s*:", s)) != 1:
        raise ValueError("Missing or ambiguous checked_command")
    start = s.find("checked_command:")
    end = s.find("assemble_field_data:", start)
    if start < 0 or end < 0:
        raise ValueError("Unknown toolkit layout. Use --keep-popup for repository setup.")
    method = s[start:end].rstrip()
    # proxmox-widget-toolkit 5.2.24, readable and minified respectively.
    for original, patched, callback, terminator in POPUPS:
        digest = hashlib.sha256(method.encode()).hexdigest()
        if digest == patched and s.count(MARK) == 1:
            return s
        if digest == original and MARK not in s:
            a = method.index("Ext.Msg.show(")
            b = method.index(terminator, a) + len(terminator)
            updated = method[:a] + MARK + callback + method[b:]
            if hashlib.sha256(updated.encode()).hexdigest() != patched:
                raise ValueError("Unexpected popup replacement")
            return s[:start] + updated + s[start + len(method) :]
    raise ValueError("Unknown popup signature. Use --keep-popup for repository setup.")


def atomic(p, data, meta=None):
    fd, tmp = tempfile.mkstemp(prefix=".quicksetup-", dir=p.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if meta:
            st = meta.stat()
            os.chown(tmp, st.st_uid, st.st_gid)
            shutil.copystat(meta, tmp)
        else:
            os.chmod(tmp, 0o644)
        os.replace(tmp, p)
        fd = os.open(p.parent, os.O_DIRECTORY)
        os.fsync(fd)
        os.close(fd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def save_manifest(b, m):
    atomic(b / "manifest.json", json.dumps(m).encode())
    os.chmod(b / "manifest.json", 0o600)


def health():
    for _ in range(15):
        if (
            subprocess.run(["systemctl", "is-active", "--quiet", "pveproxy"]).returncode == 0
            and subprocess.run(
                [
                    "curl",
                    "-q",
                    "--noproxy",
                    "*",
                    "-kfsS",
                    "--max-time",
                    "3",
                    "-o",
                    "/dev/null",
                    "https://127.0.0.1:8006/",
                ]
            ).returncode
            == 0
        ):
            return
        time.sleep(1)
    raise RuntimeError("pveproxy HTTPS health check failed")


def refresh():
    run("apt-get", "update", "-o", "APT::Update::Error-Mode=any")


def toolkit_version():
    return subprocess.check_output(
        ["dpkg-query", "-W", "-f=${Version}", "proxmox-widget-toolkit"], text=True
    ).strip()


def rollback(b, m):
    if m["web"] and m.get("toolkit") != toolkit_version():
        raise RuntimeError("Toolkit version changed. Manual recovery required.")
    # Check all files before restoring any of them.
    for entry in m["files"]:
        p = P(entry["path"])
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise RuntimeError(f"Unsafe target: {p}")
        current = hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None
        if current not in (entry["before"], entry["after"]):
            raise RuntimeError(f"External modification: {p}")
        if (
            entry["backup"]
            and hashlib.sha256((b / entry["backup"]).read_bytes()).hexdigest() != entry["before"]
        ):
            raise RuntimeError("Backup integrity failure")
    for entry in reversed(m["files"]):
        p = P(entry["path"])
        original = b / entry["backup"] if entry["backup"] else None
        current = hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None
        if current == entry["before"]:
            continue
        if current != entry["after"]:
            raise RuntimeError(f"External modification; manual recovery required: {p}")
        if original:
            atomic(p, original.read_bytes(), original)
        else:
            p.unlink()
            fd = os.open(p.parent, os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
    if m["web"]:
        run("systemctl", "restart", "pveproxy")
        health()
    m["state"] = "rolled-back"
    save_manifest(b, m)
    if m.get("update"):
        if m.get("phase", "").startswith("installation"):
            print("Check dpkg --audit and package state. Packages were not rolled back.")
        return
    try:
        refresh()
    except subprocess.CalledProcessError:
        print("Files restored. APT refresh failed; check original sources.")


VERSION = "1.1.2"
SUITE = "trixie"
DEFAULT = "download.proxmox.com"
SERVERS = {
    DEFAULT: "Default",
    "na.cdn.proxmox.com": "North America",
    "fr.cdn.proxmox.com": "France",
    "de.cdn.proxmox.com": "Germany",
}
DEBKEY = P("/usr/share/keyrings/debian-archive-keyring.gpg")
LOCKS = [
    P(x)
    for x in (
        "/var/lib/dpkg/lock-frontend",
        "/var/lib/dpkg/lock",
        "/var/lib/apt/lists/lock",
        "/var/cache/apt/archives/lock",
    )
]
JS = ("proxmoxlib.js", "proxmoxlib.min.js")


def options(argv):
    parser = argparse.ArgumentParser(allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    for action in ("install", "update", "recover"):
        mode.add_argument("--" + action, action="store_true")
    parser.add_argument("--keep-popup", action="store_true")
    parser.add_argument("--allow-ceph-disable", action="store_true")
    parser.add_argument("--version", action="version", version=VERSION)
    args = parser.parse_args(argv)
    if (args.update or args.recover) and (args.keep_popup or args.allow_ceph_disable):
        parser.error("Installation flags require install mode")
    if not argv:
        print(
            f"PROXMOX QUICKSETUP | v{VERSION}\n"
            + "=" * 42
            + "\n\n1) Install / Configure\n2) Update Proxmox Server\n0) Exit\n\n"
            + "=" * 42,
            flush=True,
        )
        with open("/dev/tty", "r") as tty:
            print("Select an option [0]: ", end="", flush=True)
            choice = tty.readline().strip()
        if choice in ("", "0"):
            return None
        if choice not in ("1", "2"):
            parser.error("Invalid option")
        args.update = choice == "2"
        args.install = choice == "1"
    return args



def use_detached_console():
    # The Proxmox web shell is owned by pveproxy. SSH is independent. Treat
    # other local interactive consoles the same way; noninteractive callers
    # retain the synchronous entry point and exit status.
    return (not os.environ.get("SSH_CONNECTION")
            and os.environ.get("QUICKSETUP_WORKER") != "1"
            and (os.isatty(1) or os.isatty(2)))


def worker_arguments(args):
    action = "--recover" if args.recover else "--update" if args.update else "--install"
    return [action] + (["--keep-popup"] if args.keep_popup else []) + (
        ["--allow-ceph-disable"] if args.allow_ceph_disable else [])


def stage_console_worker():
    source = P(os.environ["QUICKSETUP_SOURCE"]).resolve(strict=True)
    # The downloaded installer must be a normal, owner-controlled source file.
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        st = os.fstat(stream.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o022:
            raise RuntimeError("Use a verified root-owned installer file or run from SSH.")
        content = stream.read(2 * 1024 * 1024 + 1)
    if not content or len(content) > 2 * 1024 * 1024:
        raise RuntimeError("Invalid installer source file")
    job = P(tempfile.mkdtemp(prefix="proxmox-quicksetup-job-", dir="/run"))
    script, log = job / "install.sh", job / "run.log"
    script.write_bytes(content)
    script.chmod(0o700)
    log.touch(mode=0o600, exist_ok=False)
    return job, script, log


def detach_console(args):
    if not shutil.which("systemd-run"):
        raise RuntimeError("Use SSH: systemd-run is unavailable for a detached console operation.")
    job, script, log = stage_console_worker()
    unit = job.name + ".service"
    print("Launching independent QuickSetup operation. The browser console may disconnect.", flush=True)
    print("Progress log:", log, flush=True)
    print("After reconnecting: cat", log, flush=True)
    # The original shell obtained this flock. Release before starting the
    # independent service, which reacquires the same lock before ANY changes.
    fcntl.flock(9, fcntl.LOCK_UN)
    os.close(9)
    cmd = ["systemd-run", "--wait", "--collect", "--unit=" + unit,
           "--property=Type=exec", "--property=StandardInput=null",
           "--property=StandardOutput=append:" + str(log),
           "--property=StandardError=inherit", "--setenv=QUICKSETUP_WORKER=1",
           "/bin/bash", str(script), *worker_arguments(args)]
    # The service manager owns the child, not this terminal. Never --pipe or
    # --pty: those would tie its stdout and lifetime to the web console.
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, start_new_session=True)
    with log.open("r", encoding="utf-8", errors="replace") as output:
        while proc.poll() is None:
            chunk = output.read()
            if chunk:
                print(chunk, end="", flush=True)
            time.sleep(0.2)
        print(output.read(), end="", flush=True)
    if proc.returncode:
        raise RuntimeError(f"Detached operation failed ({proc.returncode}); inspect {log}")
    print("Detached operation finished successfully.", flush=True)


def probe(host):
    start = time.monotonic()
    with tempfile.TemporaryDirectory() as tmp:
        release = P(tmp) / "InRelease"
        verified = P(tmp) / "verified"
        result = subprocess.run(
            [
                "curl",
                "-q",
                "-sS",
                "--connect-timeout",
                "3",
                "--max-time",
                "10",
                "--max-filesize",
                "1048576",
                "-o",
                str(release),
                "-w",
                "%{http_code}",
                f"http://{host}/debian/pve/dists/{SUITE}/InRelease",
            ],
            capture_output=True,
            text=True,
        )
        if result.returncode or result.stdout != "200":
            raise ValueError(result.stderr.strip() or "HTTP " + result.stdout)
        subprocess.run(
            [
                "sqv",
                "--keyring",
                str(KEY),
                "--cleartext",
                "--output",
                str(verified),
                str(release),
            ],
            capture_output=True,
            check=True,
            timeout=5,
        )
        meta = fields(verified.read_text())
        if (
            meta.get("origin") != "Proxmox"
            or meta.get("codename") != SUITE
            or "pve-no-subscription" not in meta.get("components", "").split()
            or "pve-no-subscription/binary-amd64/Packages" not in meta.get("sha256", "").split()
        ):
            raise ValueError("Unexpected repository metadata")
    return round((time.monotonic() - start) * 1000)


def servers():
    print("CHECKING PROXMOX DOWNLOAD SERVERS", flush=True)
    times = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        jobs = {h: pool.submit(probe, h) for h in SERVERS}
        for h, job in jobs.items():
            try:
                times[h] = job.result()
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print("[FAIL]", SERVERS[h], exc)
            else:
                print("[OK]", SERVERS[h], times[h], "ms")
    if not times:
        raise RuntimeError("No verified Proxmox server available")
    return sorted(times, key=lambda h: (h != DEFAULT, times[h]))


def check_locks():
    with contextlib.ExitStack() as stack:
        for path in LOCKS:
            if path.exists():
                handle = stack.enter_context(path.open("r+b"))
                try:
                    fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise RuntimeError(f"Package manager busy: {path}")


def snapshot():
    parts = APT / "sources.list.d"
    if parts.is_symlink() or not parts.is_dir():
        raise ValueError("Unsafe sources directory")
    result = {}
    for p in [APT / "sources.list", *parts.glob("*.list"), *parts.glob("*.sources")]:
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise ValueError(f"Unsafe source: {p}")
        if p.exists():
            result[p] = p.read_bytes()
    return result


def entries(path, text):
    # Yield the exact URI span so only that active entry can be redirected.
    if path.suffix == ".sources":
        pos = 0
        for part in re.split(r"(\n[ \t]*\n)", text):
            offset = pos
            pos += len(part)
            f = fields(part)
            if not f or f.get("enabled", "yes").lower() in ("no", "false", "0"):
                continue
            if f.get("enabled", "yes").lower() not in ("yes", "true", "1"):
                raise ValueError(f"Invalid Enabled in {path}")
            match = re.search(r"(?im)^URIs:\s*(\S+)", part)
            if not match:
                raise ValueError(f"Invalid URIs in {path}")
            yield f, offset + match.start(1)
    else:
        for match in re.finditer(
            r"(?m)^[ \t]*deb(?:-src)?[ \t]+(?:\[([^\]\n]*)\][ \t]+)?(\S+)[ \t]+(\S+)([^#\n]*)",
            text,
        ):
            opts = {}
            for token in (match[1] or "").split():
                k, sep, v = token.partition("=")
                if not sep or k.lower() in opts:
                    raise ValueError(f"Invalid options in {path}")
                opts[k.lower()] = v
            yield dict(
                opts,
                types=match[0].split()[0],
                uris=match[2],
                suites=match[3],
                components=match[4].strip(),
            ), match.start(2)


def update_plan(files):
    required = (SUITE, SUITE + "-updates", SUITE + "-security")
    seen = set()
    target = None
    for p, raw in files.items():
        if p.name.startswith(".") or not re.fullmatch(r"[a-zA-Z0-9_.-]+", p.name):
            raise ValueError(f"APT may ignore nonstandard filename: {p}")
        text = raw.decode()
        if "\r" in text:
            raise ValueError(f"Review non-Unix line endings in {p}")
        for f, start in entries(p, text):
            uris = f["uris"].split()
            suites = f.get("suites", "").split()
            comps = f.get("components", "").split()
            if any(
                f.get(k, "no").lower() not in ("no", "false", "0")
                for k in (
                    "trusted",
                    "allow-insecure",
                    "allow-weak",
                    "allow-downgrade-to-insecure",
                )
            ):
                raise ValueError(f"Review trust options in {p}")
            check_channel(p, uris, suites, comps)
            if "deb" not in f.get("types", "").split():
                continue
            if any(map(enterprise, uris)):
                if not all(map(enterprise, uris)):
                    raise ValueError(f"Mixed Enterprise source: {p}")
                continue
            if (
                any(
                    urlsplit(u).hostname in SERVERS
                    and urlsplit(u).path.rstrip("/") == "/debian/pve"
                    for u in uris
                )
                and "pve-no-subscription" not in comps
            ):
                raise ValueError(f"Review nonstandard Proxmox source: {p}")
            if "pve-no-subscription" in comps:
                if (
                    target
                    or len(uris) != 1
                    or comps != ["pve-no-subscription"]
                    or set(f) - {"enabled", "types", "uris", "suites", "components", "signed-by"}
                    or not compatible(uris[0], f.get("suites"), f.get("signed-by"))
                ):
                    raise ValueError(f"Duplicate or conflicting PVE source: {p}")
                target = (p, start, uris[0])
                continue
            if "main" not in comps:
                if any(
                    (urlsplit(u).hostname or "").endswith(".debian.org") for u in uris
                ) and set(suites) & set(required):
                    raise ValueError(f"Review split Debian components in {p}")
                continue
            for suite in suites:
                hosts = [urlsplit(u) for u in uris]
                official = any((u.hostname or "").endswith(".debian.org") for u in hosts)
                if suite not in required:
                    if official and suite != SUITE + "-backports":
                        raise ValueError(f"Review Debian suite in {p}")
                    continue
                security = suite.endswith("-security")
                standard = all(
                    u.scheme in ("http", "https")
                    and (u.hostname or "").endswith(".debian.org")
                    and (
                        u.path.rstrip("/") == ("/debian-security" if security else "/debian")
                        or (
                            security
                            and u.hostname == "security.debian.org"
                            and not u.path.rstrip("/")
                        )
                    )
                    for u in hosts
                )
                if not standard:
                    # A third-party repository can also use suite trixie and component main.
                    if official or any(
                        u.path.rstrip("/") in ("/debian", "/debian-security") for u in hosts
                    ):
                        raise ValueError(f"Review custom Debian mirror: {p}")
                    continue
                if (
                    len(uris) != 1
                    or suite in seen
                    or f.get("signed-by", str(DEBKEY)) != str(DEBKEY)
                    or not supports_native(f)
                ):
                    raise ValueError(f"Duplicate or conflicting Debian source: {p}")
                seen.add(suite)
    changes = {}
    for suite in required:
        if suite in seen:
            continue
        uri = (
            "https://security.debian.org/debian-security"
            if suite.endswith("-security")
            else "https://deb.debian.org/debian"
        )
        p = APT / f"sources.list.d/quicksetup-{suite}.sources"
        changes[p] = (
            f"Types: deb\nURIs: {uri}\nSuites: {suite}\nComponents: main contrib non-free-firmware\nSigned-By: {DEBKEY}\n"
        )
    if not target:
        p = APT / "sources.list.d/quicksetup-pve.sources"
        changes[p] = DESIRED
        target = (p, DESIRED.index("http://"), f"http://{DEFAULT}/debian/pve")
    if changes.keys() & files.keys():
        raise ValueError("Existing QuickSetup file requires manual review")
    return changes, target


def apt_sources(b, files, target, host):
    # Private per-invocation view. No fallback URL ever enters the host configuration.
    view = b / host
    view.mkdir()
    parts = view / "sources.list.d"
    parts.mkdir()
    main = view / "sources.list"
    main.touch()
    path, start, uri = target
    for p, data in files.items():
        if p == path and host != DEFAULT:
            text = data.decode()
            if not text.startswith(uri, start):
                raise ValueError("Repository location changed")
            data = (
                text[:start] + f"http://{host}/debian/pve" + text[start + len(uri) :]
            ).encode()
        (main if p == APT / "sources.list" else parts / p.name).write_bytes(data)
    return [
        "-o",
        "Dir::Etc::sourcelist=" + str(main),
        "-o",
        "Dir::Etc::sourceparts=" + str(parts),
        "-o",
        "Dir::Cache::pkgcache=",
        "-o",
        "Dir::Cache::srcpkgcache=",
        "-o",
        "APT::Get::List-Cleanup=false",
        "-o",
        "Acquire::Retries=0",
        "-o",
        "Acquire::http::Timeout=30",
        "-o",
        "Acquire::https::Timeout=30",
        "-o",
        "DPkg::Lock::Timeout=0",
        "-o",
        "Acquire::AllowInsecureRepositories=false",
        "-o",
        "APT::Get::AllowUnauthenticated=false",
    ]


def apt(opts, *args):
    cmd = ["apt-get", *opts, *args]
    env = dict(
        os.environ,
        LC_ALL="C",
        DEBIAN_FRONTEND="noninteractive",
        DEBIAN_PRIORITY="critical",
        APT_LISTCHANGES_FRONTEND="none",
        NEEDRESTART_MODE="l",
        UCF_FORCE_CONFFOLD="1",
    )
    proc = subprocess.Popen(
        cmd,
        start_new_session=True,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    lines = []
    display = True
    try:
        for line in proc.stdout:
            lines.append(line)
            if display:
                try:
                    print(line, end="", flush=True)
                except OSError:
                    # Losing the display must not kill a package transaction.
                    display = False
        code = proc.wait()
    except BaseException:
        # During actual installation finish_installation defers terminating
        # signals, matching the previous subprocess.run behavior.
        proc.kill()
        proc.wait()
        raise
    finally:
        proc.stdout.close()
    output = "".join(lines)
    if code:
        raise subprocess.CalledProcessError(code, cmd, output=output)
    return output


def simulation(output):
    if re.search(r"^(Remv|Purg) |^\d+ upgraded,.*? [1-9]\d* to remove", output, re.M):
        raise RuntimeError("Package removal refused. Review the proposed upgrade manually.")
    if not re.search(r"^\d+ upgraded, \d+ newly installed, 0 to remove", output, re.M):
        raise RuntimeError("Unrecognized APT simulation")
    return [line for line in output.splitlines() if line.startswith("Inst ")]


def inventory():
    rows = subprocess.check_output(
        ["dpkg-query", "-W", "-f=${binary:Package}\\t${Version}\\t${db:Status-Status}\\n"],
        text=True,
    )
    return {
        n: v
        for n, v, status in (row.split("\t") for row in rows.splitlines())
        if status == "installed"
    }


@contextlib.contextmanager
def finish_installation():
    # Let dpkg finish safely even if the controlling terminal disconnects.
    received = []
    signals = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
    previous = {sig: signal.signal(sig, lambda s, frame: received.append(s)) for sig in signals}
    try:
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if received:
        raise KeyboardInterrupt("Stop requested during installation. Check package state.")


def packages(b, m, files, target, hosts, summary):
    with tempfile.TemporaryDirectory(dir=b, prefix="apt-") as tmp:
        download_install(b, m, files, target, hosts, summary, P(tmp))


def download_install(b, m, files, target, hosts, summary, view):
    flags = [
        "--no-remove",
        "-y",
        "-o",
        "Dpkg::Options::=--force-confdef",
        "-o",
        "Dpkg::Options::=--force-confold",
    ]
    for host in hosts:
        if snapshot() != files:
            raise RuntimeError("External repository change")
        print("Selected:", SERVERS[host], flush=True)
        opts = apt_sources(view, files, target, host)
        try:
            print("Refreshing package indexes...", flush=True)
            apt(opts, "update", "--error-on=any")
            print("Checking the package upgrade plan...", flush=True)
            plan = simulation(apt(opts, "-s", "dist-upgrade"))
            print("Downloading packages...", flush=True)
            apt(opts, *flags, "--download-only", "dist-upgrade")
        except subprocess.CalledProcessError as exc:
            msg = exc.output or ""
            if any(
                "enterprise.proxmox.com" in line.lower()
                and re.search(r"\b(401|403|unauthorized|forbidden)\b", line, re.I)
                for line in msg.splitlines()
            ):
                raise RuntimeError(
                    "Enterprise authorization failed. Check subscription access. Sources unchanged."
                ) from exc
            if (
                re.search(
                    r"signature|NO_PUBKEY|not signed|hash sum mismatch|unauthenticated|expired|not valid yet|bad.?sig|invalid key|verification failed|missing key",
                    msg,
                    re.I,
                )
                or "-s" in exc.cmd
            ):
                raise
            print("[WARN] Index or download failed on", host)
            continue
        if simulation(apt(opts, "-s", "dist-upgrade")) != plan or snapshot() != files:
            raise RuntimeError("Repository or package plan changed")
        summary["CDN used"] = SERVERS[host]
        m["phase"] = "installation started"
        save_manifest(b, m)
        # Never retry this call. APT enforces the no-removal rule under its own lock.
        print("Installing verified cached packages...", flush=True)
        with finish_installation():
            apt(opts, *flags, "--no-download", "dist-upgrade")
        m["phase"] = "installation finished"
        save_manifest(b, m)
        return
    raise RuntimeError("All verified endpoints exhausted before installation")


def popup_state():
    originals = {}
    changes = {}
    for name in JS:
        p = BASE / name
        if p.is_symlink() or not p.is_file():
            raise ValueError(f"Missing or unsafe toolkit file: {p}")
        originals[p] = p.read_bytes()
        text = originals[p].decode()
        new = patch(text)
        if new != text:
            changes[p] = new
    return originals, changes


def verified_popup():
    try:
        return not popup_state()[1]
    except ValueError:
        return False


def restore_popup():
    try:
        originals, changes = popup_state()
    except ValueError as exc:
        print("[WARN]", exc)
        return "WARN unsupported toolkit, left intact"
    if changes:
        transact(originals, changes, update_popup=True)
    if not verified_popup():
        raise RuntimeError("Popup verification failed")
    return "OK verified"


def system_version():
    return subprocess.check_output(["pveversion"], text=True).strip().split("/")[1]


def audit_packages():
    if subprocess.check_output(["dpkg", "--audit"]).strip():
        raise RuntimeError("Review dpkg --audit before continuing")
    run("apt-get", "check")


def prepare_update():
    summary = {
        "Previous version": "Unknown",
        "Current version": "Unknown",
        "Packages updated": "Unknown",
        "CDN used": "None",
        "Reboot required": "Unknown",
    }
    steps = dict.fromkeys(
        [
            "Preflight",
            "Repository connectivity",
            "Debian and Proxmox sources",
            "Enterprise sources preserved",
            "Package upgrade",
            "Default endpoint",
            "Subscription popup",
            "Package health",
            "Proxmox web service",
        ],
        "SKIP",
    )
    step = "Preflight"
    success = False
    changes = {}
    try:
        check_locks()
        if not DEBKEY.is_file():
            raise RuntimeError("Missing Debian archive keyring")
        before = inventory()
        if not {"proxmox-ve", "pve-manager"} <= before.keys():
            raise RuntimeError("Required Proxmox packages missing")
        ver = system_version()
        print("Proxmox VE", ver, "Debian", P("/etc/debian_version").read_text().strip(), SUITE)
        files = snapshot()
        changes, target = update_plan(files)
        summary["Previous version"] = ver
        steps[step] = "OK"
        step = "Repository connectivity"

        # Source snapshots and the pending manifest precede any change.
        def operation(b, m):
            nonlocal step
            hosts = servers()
            steps[step] = "OK"
            step = "Debian and Proxmox sources"
            expected = {**files, **{p: s.encode() for p, s in changes.items()}}
            if snapshot() != expected or update_plan(expected)[0]:
                raise RuntimeError("Sources changed during preflight")
            steps[step] = "OK"
            steps["Enterprise sources preserved"] = "OK"
            steps["Default endpoint"] = "OK standard source retained"
            step = "Package upgrade"
            audit_packages()
            packages(b, m, expected, target, hosts, summary)
            steps[step] = "OK"
            step = "Enterprise sources preserved"
            if snapshot() != expected:
                raise RuntimeError("Repository changes detected after installation")
            steps[step] = "OK"

        previously_patched = verified_popup()
        old_toolkit = before.get("proxmox-widget-toolkit")
        transact(files, changes, operation=operation)
        step = "Package health"
        after = inventory()
        summary["Packages updated"] = sum(v != before.get(k) for k, v in after.items())
        summary["Current version"] = system_version()
        summary["Reboot required"] = "Yes" if P("/run/reboot-required").exists() else "Unknown"
        print("Widget toolkit:", old_toolkit, "->", after.get("proxmox-widget-toolkit"))
        step = "Subscription popup"
        if previously_patched:
            steps[step] = restore_popup()
        else:
            steps[step] = "SKIP no verified prior patch"
        step = "Package health"
        if not {"proxmox-ve", "pve-manager"} <= after.keys():
            raise RuntimeError("Required Proxmox packages missing")
        audit_packages()
        run("systemctl", "is-active", "--quiet", "pvedaemon")
        run("systemctl", "is-active", "--quiet", "pve-cluster")
        steps[step] = "OK"
        step = "Proxmox web service"
        health()
        steps[step] = "OK"
        success = True
    finally:
        if not success:
            steps[step] = "FAIL"
            if (
                steps["Package upgrade"] != "OK"
                and changes
                and steps["Debian and Proxmox sources"] == "OK"
            ):
                steps["Debian and Proxmox sources"] = "WARN check rollback output"
                steps["Default endpoint"] = "OK no permanent failover URL"
        print("\nPROXMOX QUICKSETUP | UPDATE SUMMARY\n" + "=" * 42)
        for name, status in steps.items():
            label, _, note = status.partition(" ")
            print(f"[{label}] {name}", note)
        for name, value in summary.items():
            print(f"{name}: {value}")
        print(
            "UPDATE COMPLETED"
            if success
            else "UPDATE FAILED – review output. Installed packages are not rolled back."
        )


def main():
    args = options(sys.argv[1:])
    if args is None:
        return
    if use_detached_console():
        return detach_console(args)
    STATE.mkdir(mode=0o700, exist_ok=True)
    if STATE.is_symlink() or STATE.stat().st_uid != os.geteuid() or STATE.stat().st_mode & 0o077:
        raise RuntimeError("Unsafe backup directory")
    pending = []
    for b in STATE.glob("transaction-*"):
        if b.is_symlink():
            raise RuntimeError("Unsafe backup path")
        if (
            b.stat().st_uid != os.geteuid()
            or b.stat().st_mode & 0o077
            or (b / "manifest.json").is_symlink()
        ):
            raise RuntimeError("Unsafe transaction directory")
        if (b / "manifest.json").exists():
            m = json.loads((b / "manifest.json").read_text())
            if m["state"] == "pending":
                pending.append((b, m))
    if pending:
        if not args.recover:
            raise RuntimeError("Interrupted transaction; run with --recover")
        check_locks()
        for b, m in pending:
            rollback(b, m)
        return
    if args.recover:
        print("No pending transaction")
        return
    if not KEY.is_file():
        raise RuntimeError("Missing signing key")
    run("gpg", "--batch", "--show-keys", str(KEY))
    # dpkg -V may return success with mismatches; explicitly check its output.
    if subprocess.check_output(["dpkg", "-V", "proxmox-archive-keyring"]).strip():
        raise RuntimeError("Keyring package verification failed")
    if args.update:
        if not shutil.which("sqv"):
            raise RuntimeError("Debian sqv is required to verify repository metadata")
        return prepare_update()
    check_locks()
    originals = {}
    changes, ceph = plan_sources(APT, originals)
    if ceph and not args.allow_ceph_disable:
        raise RuntimeError(
            "Ceph Enterprise source detected. Configure replacement first or explicitly use --allow-ceph-disable."
        )
    if not args.keep_popup:
        js, edits = popup_state()
        originals.update(js)
        changes.update(edits)
    if not changes:
        refresh()
        print("Already configured")
        return
    transact(originals, changes)


def transact(originals, changes, operation=None, update_popup=False):
    for p in changes:
        if p.is_symlink() or (p.exists() and not p.is_file()):
            raise RuntimeError(f"Unsafe target: {p}")
    b = P(tempfile.mkdtemp(prefix="transaction-", dir=STATE))
    m = {"state": "pending", "files": [], "web": any(p.parent == BASE for p in changes)}
    if operation or update_popup:
        m["update"] = True
    if operation:
        m["phase"] = "preparation"
        m["sources"] = {}
        for index, (source, data) in enumerate(originals.items()):
            name = f"source-{index}"
            atomic(b / name, data, source)
            if (b / name).read_bytes() != data:
                raise RuntimeError("Source backup failed")
            m["sources"][str(source)] = {"name": name, "sha256": hashlib.sha256(data).hexdigest()}
    if m["web"]:
        m["toolkit"] = toolkit_version()
    for i, (p, s) in enumerate(changes.items()):
        name = str(i) if p in originals else None
        if name is not None:
            atomic(b / name, originals[p], p)
            if (b / name).read_bytes() != originals[p]:
                raise RuntimeError("Backup integrity failure")
        m["files"].append(
            {
                "path": str(p),
                "backup": name,
                "before": (hashlib.sha256((b / name).read_bytes()).hexdigest() if name else None),
                "after": hashlib.sha256(s.encode()).hexdigest(),
            }
        )
    save_manifest(b, m)
    print("Backup:", b, flush=True)
    try:
        for (p, s), entry in zip(changes.items(), m["files"]):
            if (
                p.is_symlink()
                or (hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else None)
                != entry["before"]
            ):
                raise RuntimeError(f"External modification: {p}")
            atomic(p, s.encode(), p if p.exists() else None)
            if p.read_bytes() != s.encode():
                raise RuntimeError(f"Write verification failed: {p}")
        if operation:
            operation(b, m)
        elif not update_popup:
            refresh()
        if m["web"]:
            if not verified_popup():
                raise RuntimeError("Popup verification failed")
            print("Configuration changes verified. Restarting pveproxy; browser consoles may disconnect.", flush=True)
            run("systemctl", "restart", "pveproxy")
            health()
            print("[OK] Proxmox HTTPS health check passed.", flush=True)
        m["state"] = "complete"
        save_manifest(b, m)
    except BaseException:
        print("Restoring configuration. No package rollback.", flush=True)
        rollback(b, m)
        raise
    # Keep five completed/rolled-back backups; never prune pending transactions.
    finished = sorted(
        (
            x
            for x in STATE.glob("transaction-*")
            if (x / "manifest.json").exists()
            and json.loads((x / "manifest.json").read_text())["state"]
            in ("complete", "rolled-back")
        ),
        key=lambda x: x.stat().st_mtime,
        reverse=True,
    )
    for x in finished[5:]:
        shutil.rmtree(x)
    if not operation and not update_popup:
        print("Complete.")


def interrupted(*_):
    raise KeyboardInterrupt("Interrupted")


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        sys.exit(f"[FAIL] {exc}")
PY
