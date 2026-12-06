#!/usr/bin/env python3
"""Preserve the legacy JoinMarket state and prepare its local Core RPC wallet."""

import configparser
import fcntl
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path


DATA = Path("/mnt/hdd/app-data")
CORE_STORAGE = Path("/mnt/hdd/app-storage/bitcoin")
CORE_CONF = DATA / "bitcoin/bitcoin.conf"
JM_CONF = DATA / ".joinmarket/joinmarket.cfg"
LEGACY_WALLET = "wallet.dat"
DESCRIPTOR_WALLET = "watch-only-descriptor-wallet"
USER_SCRIPT = Path(__file__).resolve()
ASSETS = USER_SCRIPT.parent.parent / "assets"
SYSTEMD = Path("/etc/systemd/system")
CORE_NETWORKS = {
    "main": (8332, ""),
    "test": (18332, "testnet3"),
    "signet": (38332, "signet"),
    "regtest": (18443, "regtest"),
}
JOINMARKET_NETWORKS = {"mainnet": "main", "testnet": "test", "signet": "signet", "regtest": "regtest"}


def modern_core(version=None):
    if version is None:
        result = subprocess.run(
            ["/usr/local/bin/bitcoind", "--version"], capture_output=True, text=True, check=True
        )
        match = re.search(r"^Bitcoin Core(?: daemon)? version v([0-9]+)\.", result.stdout)
    else:
        match = re.fullmatch(r"v?([0-9]+)\.[0-9]+(?:\.[0-9]+)?(?:rc[0-9]+)?", version)
    return bool(match and int(match[1]) >= 30)


def local_blockchain():
    """Read the settings for an existing JoinMarket installation on this node."""
    config = configparser.ConfigParser(interpolation=None, inline_comment_prefixes=("#", ";"))
    try:
        with regular_file(JM_CONF) as stream:
            config.read_string(stream.read().decode("utf-8"))
    except FileNotFoundError:
        return None
    if not config.has_section("BLOCKCHAIN"):
        raise ValueError("JoinMarket config has no BLOCKCHAIN section")
    chain = config["BLOCKCHAIN"]
    if chain.get("rpc_host", "localhost") not in ("127.0.0.1", "localhost", "::1"):
        return None
    if chain.get("blockchain_source", "bitcoin-rpc") not in ("bitcoin-rpc", "bitcoin-rpc-no-history", "regtest"):
        return None
    return chain


def local_wallet():
    settings = local_blockchain()
    return settings.get("rpc_wallet_file", "") if settings is not None else None


def rpc_port(settings):
    port = settings.get("rpc_port")
    if port:
        return int(port)
    chain = JOINMARKET_NETWORKS.get(settings.get("network", "mainnet"))
    if chain is None:
        raise ValueError("JoinMarket RPC port is missing")
    return CORE_NETWORKS[chain][0]


def core_chain(options, settings):
    selected = {
        chain for network, chain in JOINMARKET_NETWORKS.items()
        if network != "mainnet" and options.get(network) in ("", "1")
    }
    if options.get("chain"):
        selected.add(options["chain"])
    if options.get("testnet4") in ("", "1"):
        selected.add("testnet4")
    if len(selected) > 1:
        raise ValueError("Bitcoin Core configuration selects multiple networks")
    # The parallel tbitcoind and sbitcoind services select their network on
    # the command line. In a shared config, JoinMarket specifies which to use.
    network = settings.get("network", "mainnet")
    chain = next(iter(selected), JOINMARKET_NETWORKS.get(network))
    if chain not in CORE_NETWORKS:
        raise ValueError("Back up the legacy wallet separately for this Bitcoin Core network")
    return chain


def loopback_ports(bindings, default_port, rpc_host):
    ipv4 = {"127.0.0.1", "0.0.0.0"}
    ipv6 = {"::1", "::"}
    addresses = {"127.0.0.1": ipv4, "::1": ipv6, "localhost": ipv4 | ipv6 | {"localhost"}}
    for binding in bindings:
        host, separator, port = binding.rpartition(":")
        # An IPv6 address is bracketed when it has an explicit port.
        if not separator or (":" in host and not host.endswith("]")):
            host, port = binding, default_port
        if host.strip("[]") in addresses[rpc_host]:
            yield int(port)


def require_raspiblitz_wallet(settings):
    """Validate the local Core endpoint and return its managed wallet directory."""
    with regular_file(CORE_CONF) as stream:
        lines = stream.read().decode("utf-8").splitlines()
    options = {}
    rpc_bindings = {}
    section = ""
    for line in lines:
        line = line.partition("#")[0].strip()
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1]
        elif "=" in line:
            key, _, value = line.partition("=")
            name = f"{section}.{key.strip()}" if section else key.strip()
            options.setdefault(name, value.strip())
            if name.rsplit(".", 1)[-1] == "rpcbind":
                rpc_bindings.setdefault(name, []).append(value.strip())
    chain = core_chain(options, settings)
    if "includeconf" in options or f"{chain}.includeconf" in options:
        raise ValueError("Back up and migrate the legacy wallet separately when Bitcoin Core uses includeconf")
    default_port, subdirectory = CORE_NETWORKS[chain]
    # rpcport and walletdir in the default section apply to mainnet only.
    expected_port = options.get(f"{chain}.rpcport")
    walletdir = options.get(f"{chain}.walletdir")
    bindings = rpc_bindings.get(f"{chain}.rpcbind", [])
    if chain == "main":
        expected_port = expected_port or options.get("rpcport")
        walletdir = walletdir or options.get("walletdir")
        bindings = [*bindings, *rpc_bindings.get("rpcbind", [])]
    expected_port = int(expected_port or default_port)
    expected_ports = {expected_port}
    # The primary Testnet setup binds port 8332 through rpcbind. Core
    # honors these explicit ports when rpcallowip enables the binds.
    if bindings and (options.get(f"{chain}.rpcallowip") or options.get("rpcallowip")):
        expected_ports = set(loopback_ports(bindings, expected_port, settings.get("rpc_host", "localhost")))
    if rpc_port(settings) not in expected_ports:
        raise ValueError("Back up and migrate the configured JoinMarket wallet on its own Core instance")

    data_dir = CORE_CONF.parent
    storage_dir = CORE_STORAGE / subdirectory
    if walletdir:
        allowed = (
            data_dir / "wallets", data_dir,
            data_dir / subdirectory / "wallets", data_dir / subdirectory,
            storage_dir / "wallets", storage_dir,
        )
        configured = Path(walletdir)
        for candidate in allowed:
            # Only the provisioned mount links may be resolved. Any link
            # below a mount is rejected by the descriptor-relative open.
            root = DATA if candidate.is_relative_to(DATA) else CORE_STORAGE.parent
            if configured in (candidate, root.resolve() / candidate.relative_to(root)):
                return candidate
        raise ValueError("Back up and migrate the legacy wallet in its custom Core wallet directory")
    # All RaspiBlitz Core services set -datadir to the shared STORAGE directory.
    wallets = storage_dir / "wallets"
    try:
        with open_wallet_path(wallets) as descriptor:
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                return wallets
    except FileNotFoundError:
        pass
    return storage_dir


@contextmanager
def migration_lock():
    descriptor = os.open("/run/raspiblitz-joinmarket-wallet.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


@contextmanager
def backup_directory():
    # app-data belongs to bitcoin. Pin the root-owned backup directories so a
    # replacement or symlink cannot redirect a privileged wallet copy.
    parent = os.open(DATA, os.O_RDONLY | os.O_DIRECTORY)
    descriptors = [parent]
    try:
        for name, mode in (("backup", 0o755), ("joinmarket", 0o700)):
            created = False
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
                created = True
            except FileExistsError:
                pass
            directory = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            descriptors.append(directory)
            info = os.fstat(directory)
            if info.st_uid != 0 or info.st_mode & 0o022:
                raise PermissionError("JoinMarket backup parent must be root-owned and protected")
            if created:
                os.fchmod(directory, mode)
                os.fsync(directory)
                os.fsync(parent)
            parent = directory
        if os.fstat(parent).st_mode & 0o077:
            raise PermissionError("JoinMarket backup directory must have mode 0700")
        yield Path(f"/proc/self/fd/{parent}")
    finally:
        for descriptor in reversed(descriptors):
            os.close(descriptor)


def wallet_source(path):
    try:
        return DATA, path.relative_to(DATA)
    except ValueError:
        return CORE_STORAGE, path.relative_to(CORE_STORAGE)


@contextmanager
def open_wallet_path(path):
    """Open a managed path without following application-owned links."""
    root, relative = wallet_source(path)
    if root == CORE_STORAGE:
        # Provisioning links app-storage to the storage mount. Pin that
        # directory and open the bitcoin subdirectory without following links.
        root = CORE_STORAGE.parent
        relative = path.relative_to(root)
    components = relative.parts
    parent = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    descriptors = [parent]
    try:
        for component in components[:-1]:
            parent = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            descriptors.append(parent)
        descriptor = os.open(components[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        descriptors.append(descriptor)
        yield descriptor
    finally:
        for descriptor in reversed(descriptors):
            os.close(descriptor)


@contextmanager
def regular_file(path):
    with open_wallet_path(path) as descriptor:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            raise ValueError(f"Expected a regular wallet file: {path}")
        with os.fdopen(descriptor, "rb", closefd=False) as stream:
            yield stream


def wallet_files(path, optional=True):
    try:
        with open_wallet_path(path) as descriptor:
            mode = os.fstat(descriptor).st_mode
            entries = sorted(os.listdir(descriptor)) if stat.S_ISDIR(mode) else []
    except FileNotFoundError:
        if optional:
            return
        raise
    if stat.S_ISREG(mode):
        yield path
    elif stat.S_ISDIR(mode):
        for entry in entries:
            if entry.startswith(".") and entry.endswith(".lock"):
                raise ValueError("Close open JoinMarket wallets before backing up")
            yield from wallet_files(path / entry, optional=False)
    else:
        raise ValueError(f"Unsupported file in wallet backup: {path}")


def copy_wallet_file(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with regular_file(source) as reader:
        with destination.open("xb") as writer:
            shutil.copyfileobj(reader, writer)
            writer.flush()
            os.fsync(writer.fileno())


def matches_backup(source, backup):
    with regular_file(source) as original, backup.open("rb") as copy:
        while True:
            data = original.read(64 * 1024)
            if data != copy.read(64 * 1024):
                return False
            if not data:
                return True


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def backup_legacy_wallet(core_already_started=False):
    settings = local_blockchain()
    if settings is None:
        raise ValueError("JoinMarket is no longer configured for this node")
    wallet_dir = require_raspiblitz_wallet(settings)
    core_wallets = list(wallet_files(wallet_dir / LEGACY_WALLET))
    if local_wallet() == LEGACY_WALLET and not core_wallets:
        raise ValueError("The configured wallet.dat is missing from the RaspiBlitz wallet directory")
    sources = [
        CORE_CONF,
        JM_CONF,
        *wallet_files(JM_CONF.parent / "wallets"),
        *core_wallets,
    ]
    files = {}
    for source in sources:
        root, relative = wallet_source(source)
        if root == CORE_STORAGE:
            relative = Path("app-storage/bitcoin") / relative
        files[relative] = source
    with backup_directory() as destination:
        for previous in sorted(destination.glob("20*T*Z-*"), reverse=True):
            if previous.is_symlink() or not previous.is_dir():
                continue
            previous_files = {entry.relative_to(previous) for entry in previous.rglob("*") if entry.is_file()}
            # Pre-start commands compare the complete snapshot. After Core's
            # precheck, keep that original Core config for rollback.
            if previous_files == files.keys() and all(
                matches_backup(source, previous / relative)
                for relative, source in files.items()
                if source != CORE_CONF or not core_already_started
            ):
                report_backup(previous.name)
                return
        with tempfile.TemporaryDirectory(prefix=".incomplete-", dir=destination) as temporary:
            staging = Path(temporary)
            for relative, source in files.items():
                copy_wallet_file(source, staging / relative)
            if not all(matches_backup(source, staging / relative) for relative, source in files.items()):
                raise ValueError("Could not verify the JoinMarket wallet backup")
            for directory, _, _ in os.walk(staging, topdown=False):
                sync_directory(directory)
            stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            name = stamp + "-" + staging.name[len(".incomplete-"):]
            staging.rename(destination / name)
            sync_directory(destination)
        report_backup(name)


def report_backup(name):
    print(f"# JoinMarket wallet backup: {DATA / 'backup/joinmarket' / name}", flush=True)


def backup(version, stop_services=False):
    if not modern_core(version) or local_wallet() not in ("", LEGACY_WALLET):
        return
    stopped = []
    try:
        if stop_services:
            for service in ("joinmarket-api.service", "bitcoind.service", "tbitcoind.service", "sbitcoind.service"):
                if subprocess.run(["systemctl", "is-active", "--quiet", service], check=False).returncode == 0:
                    subprocess.run(["systemctl", "stop", service], check=True)
                    stopped.append(service)
        with migration_lock():
            if local_wallet() in ("", LEGACY_WALLET):
                backup_legacy_wallet()
    except Exception:
        for service in reversed(stopped):
            subprocess.run(["systemctl", "start", service], check=False)
        raise


def rpc(*arguments):
    settings = local_blockchain()
    if settings is None:
        raise ValueError("JoinMarket is no longer configured for this node")
    username = settings.get("rpc_user", "")
    password = settings.get("rpc_password")
    if settings.get("rpc_cookie_file"):
        cookie = subprocess.run(
            ["runuser", "-u", "joinmarket", "--", "cat", "--", settings["rpc_cookie_file"]],
            capture_output=True, text=True, timeout=5, check=False,
        )
        if cookie.returncode or ":" not in cookie.stdout:
            raise ValueError("Could not read the JoinMarket RPC cookie")
        username, password = cookie.stdout.strip().split(":", maxsplit=1)
    if not username or not password:
        raise ValueError("Configure the JoinMarket RPC password or cookie before preparing its wallet")
    result = subprocess.run(
        [
            "runuser", "-u", "joinmarket", "--", "/usr/local/bin/bitcoin-cli",
            "-conf=/dev/null", "-datadir=/home/joinmarket",
            f"-rpcconnect={settings.get('rpc_host', 'localhost')}", f"-rpcport={rpc_port(settings)}",
            f"-rpcuser={username}", "-stdinrpcpass", *arguments,
        ],
        input=f"{password}\n",
        capture_output=True, text=True, timeout=75, check=False,
    )
    if result.returncode:
        raise ValueError("Bitcoin Core RPC failed while preparing the JoinMarket wallet")
    return json.loads(result.stdout)


def prepare():
    with migration_lock():
        wallet = local_wallet()
        if wallet not in ("", LEGACY_WALLET, DESCRIPTOR_WALLET) or not modern_core():
            return
        if rpc("-rpcwait", "-rpcwaittimeout=60", "getnetworkinfo")["version"] < 300000:
            raise ValueError("The running Bitcoin Core is older than the installed binary")
        loaded = rpc("listwallets")
        if wallet != DESCRIPTOR_WALLET:
            if LEGACY_WALLET in loaded:
                existing = rpc(f"-rpcwallet={LEGACY_WALLET}", "getwalletinfo")
                if existing["descriptors"] and not existing["private_keys_enabled"]:
                    return
                raise ValueError("wallet.dat is already loaded. Select a watch-only wallet in JoinMarket before migrating.")
            backup_legacy_wallet(core_already_started=True)
        if DESCRIPTOR_WALLET not in loaded:
            names = {entry["name"] for entry in rpc("listwalletdir")["wallets"]}
            if DESCRIPTOR_WALLET in names:
                rpc("loadwallet", DESCRIPTOR_WALLET, "true")
            else:
                rpc("-named", "createwallet", f"wallet_name={DESCRIPTOR_WALLET}", "disable_private_keys=true",
                    "load_on_startup=true")
        info = rpc(f"-rpcwallet={DESCRIPTOR_WALLET}", "getwalletinfo")
        if info["descriptors"] is not True or info["private_keys_enabled"] is not False:
            raise ValueError("The JoinMarket RPC wallet must be a watch-only descriptor wallet")
        if wallet != DESCRIPTOR_WALLET:
            subprocess.run(["runuser", "-u", "joinmarket", "--", sys.executable, str(USER_SCRIPT), "select"], check=True)
            print("# Open each existing JoinMarket wallet, then use WALLET > RESCAN to recover its history.")


def select_descriptor():
    if local_wallet() not in ("", LEGACY_WALLET):
        raise ValueError("JoinMarket RPC wallet selection changed during migration")
    original = JM_CONF.read_text()
    section = re.search(r"(?im)^[ \t]*\[BLOCKCHAIN\][^\n]*\n[^\x00]*?(?=^[ \t]*\[|\Z)", original)
    if not section:
        raise ValueError("Cannot locate the JoinMarket BLOCKCHAIN settings")
    settings, count = re.subn(
        r"(?im)^[ \t]*rpc_wallet_file[ \t]*[:=].*$",
        f"rpc_wallet_file = {DESCRIPTOR_WALLET}", section[0],
    )
    if count == 0:
        header, _, rest = settings.partition("\n")
        settings = f"{header}\nrpc_wallet_file = {DESCRIPTOR_WALLET}\n{rest}"
    with tempfile.NamedTemporaryFile(mode="w", dir=JM_CONF.parent, delete=False) as output:
        path = Path(output.name)
        try:
            output.write(original[:section.start()] + settings + original[section.end():])
            output.flush()
            os.fsync(output.fileno())
            path.replace(JM_CONF)
            sync_directory(JM_CONF.parent)
        finally:
            path.unlink(missing_ok=True)


def install_service():
    if local_wallet() is None or not modern_core():
        return
    service = SYSTEMD / "joinmarket-wallet.service"
    shutil.copyfile(ASSETS / service.name, service)
    service.chmod(0o644)
    jam_service = SYSTEMD / "joinmarket-api.service"
    if jam_service.is_file():
        drop_in = SYSTEMD / "joinmarket-api.service.d/20-wallet-prepare.conf"
        drop_in.parent.mkdir(exist_ok=True)
        shutil.copyfile(ASSETS / "joinmarket-wallet-jam.conf", drop_in)
        drop_in.chmod(0o644)
    subprocess.run(["systemctl", "enable", "joinmarket-wallet.service"], check=True)
    subprocess.run(["systemctl", "daemon-reload"], check=True)


def main():
    action, *args = sys.argv[1:]
    if action == "modern":
        return 0 if modern_core() else 1
    if action == "select":
        if os.geteuid() == 0:
            raise ValueError("Select the RPC wallet as the JoinMarket service user")
        select_descriptor()
        return 0
    if os.geteuid() != 0:
        raise ValueError("Run the JoinMarket wallet migration as root")
    os.umask(0o077)
    if action == "backup":
        backup(None)
    elif action == "backup-update":
        backup(args[0], stop_services=True)
    elif action == "prepare":
        prepare()
    elif action == "install-service":
        install_service()
    else:
        raise ValueError("Unknown JoinMarket wallet action")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except configparser.Error:
        sys.exit("# JoinMarket wallet migration failed: invalid JoinMarket configuration")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"# JoinMarket wallet migration failed: {error}")
