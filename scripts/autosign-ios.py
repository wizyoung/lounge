#!/usr/bin/env python3
"""
Automatic wireless 7-day iOS re-signing & installation for LivingRoomRemote (Lounge).

How it works:
1. Runs periodically via macOS LaunchAgent (every 15 min) with <20ms fast-path exit
   when the device was already refreshed within the last 20 hours.
2. When due, checks that the configured iPhone is reachable over local Wi-Fi (CoreDevice) and
   that the user is not actively screen-streaming via LivingRoomStream.
3. Safely rotates (backs up -> removes -> restores on failure) Xcode's cached
   .mobileprovision so Apple issues a brand-new 7-day expiration date.
4. Builds an incremental Release .app into a dedicated cache DerivedData and
   installs it wirelessly via `xcrun devicectl device install app`.
5. Gracefully handles locked screens: attempts once when locked (if unlockedSinceBoot),
   backs off locked retries for 2 hours if rejected, and installs immediately within
   15 minutes as soon as the user unlocks the phone on home Wi-Fi.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

# ---- Configuration ---------------------------------------------------------

REPO_DIR = Path(__file__).resolve().parent.parent
HOME = Path.home()
SUPPORT_DIR = HOME / "Library" / "Application Support" / "LivingRoomRemoteAutoSign"
SYNCED_SCRIPT_PATH = SUPPORT_DIR / "autosign-ios.py"
SYNCED_IOS_DIR = SUPPORT_DIR / "ios" / "LivingRoomRemote"
REPO_IOS_DIR = REPO_DIR / "ios" / "LivingRoomRemote"


def resolve_project_path() -> Path:
    """Always prefer the TCC-safe Application Support mirror so manual and launchd
    runs share the exact same warm DerivedData path (~7s incremental builds)."""
    synced_proj = SYNCED_IOS_DIR / "LivingRoomRemote.xcodeproj"
    if synced_proj.exists():
        return synced_proj
    return REPO_IOS_DIR / "LivingRoomRemote.xcodeproj"


def _load_local_env() -> None:
    """Loads optional local KEY=VALUE overrides (never committed to Git)."""
    for env_file in (SUPPORT_DIR / "local.env", REPO_DIR / ".env.local"):
        if not env_file.is_file():
            continue
        try:
            for raw in env_file.read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip().strip('"').strip("'")
                if k and k not in os.environ:
                    os.environ[k] = v
        except Exception:
            pass


_load_local_env()

SCHEME = "LivingRoomRemote"
CONFIGURATION = "Release"
BUNDLE_ID = os.environ.get("LIVING_ROOM_IOS_BUNDLE_ID", "com.lounge.remote")
DEVICE_ID = os.environ.get("LIVING_ROOM_IOS_DEVICE_ID", "")
DEVICE_NAME = os.environ.get("LIVING_ROOM_IOS_DEVICE_NAME", "iPhone")

PROFILE_DIRS = [
    HOME / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles",
    HOME / "Library" / "MobileDevice" / "Provisioning Profiles",
]
CACHE_DIR = HOME / "Library" / "Caches" / "LivingRoomRemoteAutoSign"
DERIVED_DATA_DIR = CACHE_DIR / "DerivedData"
APP_BUNDLE_PATH = DERIVED_DATA_DIR / "Build" / "Products" / f"{CONFIGURATION}-iphoneos" / "LivingRoomRemote.app"
STATE_FILE = CACHE_DIR / "state.json"
LOCK_FILE = CACHE_DIR / "autosign.lock"
LOG_FILE = HOME / "Library" / "Logs" / "LivingRoomRemoteAutoSign.log"
LAUNCH_AGENT_LABEL = os.environ.get("LIVING_ROOM_LAUNCH_AGENT_LABEL", "com.lounge.remote.autosign")
LAUNCH_AGENT_PLIST = HOME / "Library" / "LaunchAgents" / f"{LAUNCH_AGENT_LABEL}.plist"

REFRESH_INTERVAL_HOURS = float(os.environ.get("LIVING_ROOM_REFRESH_HOURS", "20"))
BUILD_CACHE_MAX_AGE_HOURS = 12.0
LOCKED_RETRY_COOLDOWN_HOURS = 2.0
URGENT_REMAINING_HOURS = 36.0
NOTIFY_REMAINING_HOURS = 24.0
NOTIFY_COOLDOWN_HOURS = 24.0


# ---- Time & Logging --------------------------------------------------------

def utc_now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def local_str(ts: dt.datetime | None) -> str:
    if ts is None:
        return "未知"
    return ts.astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")


def parse_iso(val: str | None) -> dt.datetime | None:
    if not val:
        return None
    try:
        parsed = dt.datetime.fromisoformat(val)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed
    except ValueError:
        return None


def log(msg: str, echo: bool = False) -> None:
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    line = f"[{dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] {msg}\n"
    try:
        with LOG_FILE.open("a", encoding="utf-8") as f:
            f.write(line)
        # Keep log bounded
        if LOG_FILE.stat().st_size > 200_000:
            lines = LOG_FILE.read_text(encoding="utf-8", errors="ignore").splitlines()
            LOG_FILE.write_text("\n".join(lines[-400:]) + "\n", encoding="utf-8")
    except OSError:
        pass
    if echo or sys.stdout.isatty():
        print(line, end="", flush=True)


def notify_macos(title: str, message: str) -> None:
    script = f'display notification {json.dumps(message)} with title {json.dumps(title)}'
    subprocess.run(["/usr/bin/osascript", "-e", script], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# ---- State Persistence -----------------------------------------------------

def load_state() -> dict[str, Any]:
    if not STATE_FILE.exists():
        return {}
    try:
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_state(state: dict[str, Any]) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp.replace(STATE_FILE)


# ---- Provisioning Profiles -------------------------------------------------

def decode_profile(path: Path) -> dict[str, Any] | None:
    try:
        out = subprocess.check_output(
            ["/usr/bin/security", "cms", "-D", "-i", str(path)],
            stderr=subprocess.DEVNULL,
        )
        pl = plistlib.loads(out)
        for key in ("CreationDate", "ExpirationDate"):
            if key in pl and isinstance(pl[key], dt.datetime) and pl[key].tzinfo is None:
                pl[key] = pl[key].replace(tzinfo=dt.timezone.utc)
        return pl
    except Exception:
        return None


def find_matching_profiles() -> list[tuple[Path, dict[str, Any]]]:
    matches: list[tuple[Path, dict[str, Any]]] = []
    for d in PROFILE_DIRS:
        if not d.exists():
            continue
        for raw in glob.glob(str(d / "*.mobileprovision")):
            p = Path(raw)
            pl = decode_profile(p)
            if not pl:
                continue
            appid = pl.get("Entitlements", {}).get("application-identifier", "")
            if appid.endswith(f".{BUNDLE_ID}") or appid == BUNDLE_ID:
                matches.append((p, pl))
    matches.sort(key=lambda item: item[1].get("ExpirationDate", dt.datetime.min.replace(tzinfo=dt.timezone.utc)), reverse=True)
    return matches


def embedded_profile_info() -> dict[str, Any] | None:
    embedded = APP_BUNDLE_PATH / "embedded.mobileprovision"
    if not embedded.exists():
        return None
    return decode_profile(embedded)


def sources_newer_than_app() -> bool:
    if not APP_BUNDLE_PATH.exists():
        return True
    app_mtime = APP_BUNDLE_PATH.stat().st_mtime
    ios_root = resolve_project_path().parent
    for root, dirs, files in os.walk(ios_root):
        dirs[:] = [d for d in dirs if d not in ("xcuserdata", ".git", "build")]
        for name in files:
            p = Path(root) / name
            try:
                if p.stat().st_mtime > app_mtime:
                    return True
            except OSError:
                pass
    return False


def sync_to_support_dir(echo: bool = False) -> bool:
    """Mirror script + ios/LivingRoomRemote (~1.4 MB) to ~/Library/Application Support
    so macOS LaunchAgent is never blocked by ~/Documents TCC restrictions."""
    repo_script = Path(__file__).resolve()
    if repo_script == SYNCED_SCRIPT_PATH.resolve():
        return True
    if not REPO_IOS_DIR.exists():
        return False
    SYNCED_IOS_DIR.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(repo_script, SYNCED_SCRIPT_PATH)
    SYNCED_SCRIPT_PATH.chmod(0o755)
    res = subprocess.run(
        [
            "/usr/bin/rsync", "-a", "--delete",
            "--exclude", "xcuserdata",
            "--exclude", ".DS_Store",
            f"{REPO_IOS_DIR}/",
            f"{SYNCED_IOS_DIR}/",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if res.returncode != 0:
        log(f"同步到 Application Support 失败: {res.stdout.strip()}", echo=True)
        return False
    if echo:
        log(f"已同步最新 iOS 源码与脚本至 {SUPPORT_DIR}", echo=True)
    return True


# ---- Device & Activity Probes ----------------------------------------------

def is_actively_in_use() -> tuple[bool, str]:
    # 1. Active screen/audio streaming helper
    if subprocess.run(["/usr/bin/pgrep", "-x", "LivingRoomStream"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        return True, "LivingRoomStream 正在串流"

    # 2. Non-loopback established TCP connection on port 47831
    res = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-iTCP:47831", "-sTCP:ESTABLISHED"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    if res.returncode == 0:
        for line in res.stdout.splitlines()[1:]:
            if "->" in line:
                peer = line.split("->", 1)[1].split()[0]
                if not peer.startswith(("127.0.0.1:", "[::1]:")):
                    return True, f"遥控器正在连接 ({peer})"
    return False, ""


def probe_device_lock_state(timeout: int = 8) -> tuple[bool, dict[str, Any] | None, str]:
    with tempfile.NamedTemporaryFile(prefix="lr_lock_", suffix=".json", delete=False) as tf:
        json_path = Path(tf.name)
    try:
        cmd = [
            "/usr/bin/xcrun", "devicectl", "device", "info", "lockState",
            "--device", DEVICE_ID,
            "--timeout", str(timeout),
            "--json-output", str(json_path),
        ]
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout + 10)
        if json_path.exists() and json_path.stat().st_size > 0:
            data = json.loads(json_path.read_text(encoding="utf-8"))
            if data.get("info", {}).get("outcome") == "success":
                return True, data.get("result", {}), ""
        err = (proc.stdout or "").strip().splitlines()
        return False, None, err[-1] if err else f"exit={proc.returncode}"
    except subprocess.TimeoutExpired:
        return False, None, "timeout"
    except Exception as exc:
        return False, None, str(exc)
    finally:
        json_path.unlink(missing_ok=True)


# ---- Build & Wireless Install ----------------------------------------------

def build_with_fresh_profile(force_rotate: bool, echo: bool = False) -> tuple[bool, dict[str, Any] | None, str]:
    now = utc_now()
    emb = embedded_profile_info()
    if not force_rotate and emb and not sources_newer_than_app():
        created = emb.get("CreationDate")
        expires = emb.get("ExpirationDate")
        if created and expires:
            age_h = (now - created).total_seconds() / 3600.0
            if age_h < BUILD_CACHE_MAX_AGE_HOURS and expires > now + dt.timedelta(days=5):
                log(f"复用 {age_h:.1f} 小时前已签好的缓存包 (有效期至 {local_str(expires)})", echo=echo)
                return True, emb, ""

    DERIVED_DATA_DIR.mkdir(parents=True, exist_ok=True)
    backup_dir = Path(tempfile.mkdtemp(prefix="lr_prof_bak_"))
    backed_up: list[tuple[Path, Path]] = []

    try:
        for prof_path, pl in find_matching_profiles():
            dst = backup_dir / prof_path.name
            shutil.move(str(prof_path), str(dst))
            backed_up.append((dst, prof_path))
            log(f"暂存旧描述文件 {prof_path.name} (原有效期至 {local_str(pl.get('ExpirationDate'))})", echo=echo)

        project_path = resolve_project_path()
        cmd = [
            "/usr/bin/xcodebuild",
            "-project", str(project_path),
            "-scheme", SCHEME,
            "-configuration", CONFIGURATION,
            "-destination", "generic/platform=iOS",
            "-derivedDataPath", str(DERIVED_DATA_DIR),
            "-allowProvisioningUpdates",
            "build",
        ]
        log("开始向苹果刷新 7 天证书并增量编译 Release 包...", echo=echo)
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=300)
        if proc.returncode != 0:
            # Restore backed-up profiles immediately
            for src, orig in backed_up:
                if src.exists():
                    shutil.move(str(src), str(orig))
            tail = "\n".join(proc.stdout.splitlines()[-25:])
            return False, None, f"xcodebuild 失败 (exit={proc.returncode}):\n{tail}"

        new_emb = embedded_profile_info()
        if not new_emb:
            for src, orig in backed_up:
                if src.exists():
                    shutil.move(str(src), str(orig))
            return False, None, "编译成功但未找到 embedded.mobileprovision"

        log(
            f"编译与重签成功！新证书有效期至 {local_str(new_emb.get('ExpirationDate'))}",
            echo=echo,
        )
        return True, new_emb, ""
    except Exception as exc:
        for src, orig in backed_up:
            if src.exists():
                shutil.move(str(src), str(orig))
        return False, None, f"编译异常: {exc}"
    finally:
        shutil.rmtree(backup_dir, ignore_errors=True)


def install_wirelessly(timeout: int = 90, echo: bool = False) -> tuple[bool, str, bool]:
    """Returns (ok, output_tail, is_lock_error)."""
    with tempfile.NamedTemporaryFile(prefix="lr_inst_", suffix=".json", delete=False) as tf:
        json_path = Path(tf.name)
    try:
        cmd = [
            "/usr/bin/xcrun", "devicectl", "device", "install", "app",
            "--device", DEVICE_ID,
            "--timeout", str(timeout),
            "--json-output", str(json_path),
            str(APP_BUNDLE_PATH),
        ]
        log(f"正在无线推送安装到 {DEVICE_NAME} ({DEVICE_ID})...", echo=echo)
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout + 15)
        out = (proc.stdout or "").strip()
        if json_path.exists() and json_path.stat().st_size > 0:
            try:
                data = json.loads(json_path.read_text(encoding="utf-8"))
                if data.get("info", {}).get("outcome") == "success":
                    return True, out, False
            except Exception:
                pass
        if proc.returncode == 0:
            return True, out, False
        low = out.lower()
        is_lock_err = any(k in low for k in ("locked", "passcode", "unlock", "kamddevicelockederror"))
        return False, "\n".join(out.splitlines()[-12:]), is_lock_err
    except subprocess.TimeoutExpired:
        return False, "无线安装超时", False
    except Exception as exc:
        return False, str(exc), False
    finally:
        json_path.unlink(missing_ok=True)


# ---- Main Actions ----------------------------------------------------------

def maybe_notify_expiring(state: dict[str, Any], reason: str) -> None:
    now = utc_now()
    expires = parse_iso(state.get("installed_expires_at"))
    if not expires:
        profs = find_matching_profiles()
        if profs:
            expires = profs[0][1].get("ExpirationDate")
    if not expires:
        return
    rem_h = (expires - now).total_seconds() / 3600.0
    if rem_h > NOTIFY_REMAINING_HOURS:
        return
    last_notified = parse_iso(state.get("last_notified_at"))
    if last_notified and (now - last_notified).total_seconds() / 3600.0 < NOTIFY_COOLDOWN_HOURS:
        return
    notify_macos(
        "客厅遥控 iOS 签名提醒",
        f"剩余约 {max(0.0, rem_h):.0f} 小时到期，自动续签暂未成功（{reason}）。请连家里 Wi-Fi 解锁手机或检查 Xcode 登录状态。",
    )
    state["last_notified_at"] = now.isoformat()
    save_state(state)


def run_refresh(force: bool, echo: bool) -> int:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    lock_fh = LOCK_FILE.open("w")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("已有另一个自动续签任务在运行，跳过本次。", echo=echo)
        return 0

    try:
        now = utc_now()
        state = load_state()

        last_installed = parse_iso(state.get("last_installed_at"))
        installed_expires = parse_iso(state.get("installed_expires_at"))

        if not force and last_installed:
            age_h = (now - last_installed).total_seconds() / 3600.0
            if age_h < REFRESH_INTERVAL_HOURS:
                # Fast-path exit: do nothing and avoid noisy logs
                if echo:
                    log(
                        f"距上次无线续签仅 {age_h:.1f} 小时 (< {REFRESH_INTERVAL_HOURS:.0f}h)，"
                        f"当前手机签名有效期至 {local_str(installed_expires)}，无需重复续签。",
                        echo=True,
                    )
                return 0

        remaining_h = (
            (installed_expires - now).total_seconds() / 3600.0
            if installed_expires
            else 999.0
        )

        # Avoid interrupting active TV control / screen streaming unless urgent
        if not force and remaining_h > URGENT_REMAINING_HOURS:
            busy, reason = is_actively_in_use()
            if busy:
                log(f"检测到正在使用遥控器 ({reason})，本次顺延，稍后再试。", echo=echo)
                return 0

        # Probe device over Wi-Fi / USB before touching Xcode profiles
        reachable, lock_info, err = probe_device_lock_state(timeout=8)
        if not reachable or lock_info is None:
            log(f"未检测到设备 {DEVICE_NAME} 在线 ({err})，等待下次自动重试。", echo=echo)
            maybe_notify_expiring(state, "设备未连接局域网")
            return 1 if force else 0

        unlocked_since_boot = bool(lock_info.get("unlockedSinceBoot", False))
        passcode_required = bool(lock_info.get("passcodeRequired", False))

        if not unlocked_since_boot:
            log(f"设备 {DEVICE_NAME} 重启后尚未解锁过，无法安装，等待解锁后重试。", echo=echo)
            maybe_notify_expiring(state, "手机重启后未解锁")
            return 1 if force else 0

        # If device is locked and we already failed a locked attempt recently, wait for unlock
        if not force and passcode_required:
            last_locked_fail = parse_iso(state.get("last_locked_fail_at"))
            if last_locked_fail:
                since_fail_h = (now - last_locked_fail).total_seconds() / 3600.0
                if since_fail_h < LOCKED_RETRY_COOLDOWN_HOURS:
                    return 0

        # Keep TCC-safe mirror updated whenever invoked manually from repo
        if force:
            sync_to_support_dir(echo=echo)

        # Build / rotate profile (or reuse <12h fresh build if previous locked install failed)
        ok_build, emb, build_err = build_with_fresh_profile(force_rotate=force, echo=echo)
        if not ok_build or not emb:
            log(f"构建/刷新证书失败: {build_err}", echo=True)
            state["last_error"] = build_err[:500]
            state["last_error_at"] = now.isoformat()
            save_state(state)
            maybe_notify_expiring(state, "Xcode 证书刷新失败")
            return 1

        # Push wirelessly to iPhone
        ok_inst, inst_out, is_lock_err = install_wirelessly(timeout=90, echo=echo)
        if not ok_inst:
            log(f"无线安装失败 (passcodeRequired={passcode_required}, lockErr={is_lock_err}): {inst_out}", echo=True)
            state["last_error"] = inst_out[:500]
            state["last_error_at"] = now.isoformat()
            if passcode_required or is_lock_err:
                state["last_locked_fail_at"] = now.isoformat()
                log("手机锁屏导致本次安装被系统拦截；已缓存今日新包，待手机解锁连 Wi-Fi 后将在 15 分钟内秒速补装。", echo=echo)
            save_state(state)
            maybe_notify_expiring(state, "锁屏或无线安装失败")
            return 1 if force else 0

        # Success!
        new_exp = emb.get("ExpirationDate")
        new_created = emb.get("CreationDate")
        state["last_installed_at"] = now.isoformat()
        state["installed_created_at"] = new_created.isoformat() if new_created else None
        state["installed_expires_at"] = new_exp.isoformat() if new_exp else None
        state["installed_while_locked"] = passcode_required
        state.pop("last_locked_fail_at", None)
        state.pop("last_error", None)
        state.pop("last_error_at", None)
        save_state(state)

        log(
            f"✅ 无线续签成功！设备={DEVICE_NAME}，锁屏状态={'锁屏' if passcode_required else '已解锁'}，"
            f"新签名有效期至 {local_str(new_exp)}",
            echo=True,
        )
        return 0
    finally:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
        lock_fh.close()


def show_status() -> int:
    now = utc_now()
    state = load_state()
    profs = find_matching_profiles()
    emb = embedded_profile_info()

    print("=== 客厅遥控 (Lounge) iOS 自动续签状态 ===")
    print(f"目标设备      : {DEVICE_NAME} ({DEVICE_ID})")
    print(f"Bundle ID     : {BUNDLE_ID}")

    last_inst = parse_iso(state.get("last_installed_at"))
    inst_exp = parse_iso(state.get("installed_expires_at"))
    if last_inst:
        age_h = (now - last_inst).total_seconds() / 3600.0
        print(f"上次无线续签  : {local_str(last_inst)} ({age_h:.1f} 小时前)")
    else:
        print("上次无线续签  : 尚未由自动脚本记录")

    if inst_exp:
        rem = inst_exp - now
        rem_days = rem.total_seconds() / 86400.0
        print(f"手机端过期时间: {local_str(inst_exp)} (剩余 {rem_days:.2f} 天)")
    elif profs:
        exp = profs[0][1].get("ExpirationDate")
        rem_days = (exp - now).total_seconds() / 86400.0 if exp else 0.0
        print(f"本机描述文件  : {local_str(exp)} (剩余 {rem_days:.2f} 天)")

    if emb and emb.get("ExpirationDate"):
        print(f"缓存包有效期  : {local_str(emb.get('ExpirationDate'))}")

    if state.get("last_error"):
        print(f"最近一次报错  : [{local_str(parse_iso(state.get('last_error_at')))}] {state['last_error']}")

    # LaunchAgent status
    uid = os.getuid()
    la = subprocess.run(
        ["/bin/launchctl", "print", f"gui/{uid}/{LAUNCH_AGENT_LABEL}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    print(f"后台定时任务  : {'✅ 运行中' if la.returncode == 0 else '❌ 未加载'} ({LAUNCH_AGENT_PLIST})")

    # Live wireless probe
    reachable, lock_info, err = probe_device_lock_state(timeout=6)
    if reachable and lock_info is not None:
        locked_txt = "锁屏" if lock_info.get("passcodeRequired") else "已解锁"
        boot_txt = "已解锁过" if lock_info.get("unlockedSinceBoot") else "重启后未解锁"
        print(f"当前设备连线  : ✅ 在线 ({locked_txt}, {boot_txt})")
    else:
        print(f"当前设备连线  : ⚪ 离线/不可达 ({err})")

    print(f"日志文件      : {LOG_FILE}")
    return 0


def install_launch_agent() -> int:
    if not sync_to_support_dir(echo=True):
        print("❌ 无法同步 iOS 源码到 Application Support，中止安装。", file=sys.stderr)
        return 1

    LAUNCH_AGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
    plist_data = {
        "Label": LAUNCH_AGENT_LABEL,
        "ProgramArguments": ["/usr/bin/python3", str(SYNCED_SCRIPT_PATH)],
        "StartInterval": 900,  # Lightweight check every 15 minutes
        "RunAtLoad": True,
        "ProcessType": "Background",
        "EnvironmentVariables": {
            "PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(HOME),
        },
        "StandardOutPath": "/dev/null",
        "StandardErrorPath": str(LOG_FILE),
    }
    with LAUNCH_AGENT_PLIST.open("wb") as f:
        plistlib.dump(plist_data, f)

    uid = os.getuid()
    domain = f"gui/{uid}"
    subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{LAUNCH_AGENT_LABEL}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    res = subprocess.run(["/bin/launchctl", "bootstrap", domain, str(LAUNCH_AGENT_PLIST)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        print(f"❌ 加载 LaunchAgent 失败: {res.stdout}", file=sys.stderr)
        return res.returncode
    print(f"✅ 已安装并启动后台定时任务: {LAUNCH_AGENT_PLIST} (每 15 分钟轻量检测，每 {REFRESH_INTERVAL_HOURS:.0f} 小时无线续满 7 天)")
    return 0


def uninstall_launch_agent() -> int:
    uid = os.getuid()
    subprocess.run(["/bin/launchctl", "bootout", f"gui/{uid}/{LAUNCH_AGENT_LABEL}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    LAUNCH_AGENT_PLIST.unlink(missing_ok=True)
    print(f"✅ 已停止并移除后台定时任务: {LAUNCH_AGENT_PLIST}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="LivingRoomRemote iOS 自动无线续签工具")
    parser.add_argument("--force", action="store_true", help="忽略冷却时间，立刻刷新 7 天证书并无线重装")
    parser.add_argument("--status", action="store_true", help="查看当前签名有效期、设备和定时任务状态")
    parser.add_argument("--install-agent", action="store_true", help="安装并启动 macOS 后台 LaunchAgent")
    parser.add_argument("--uninstall-agent", action="store_true", help="停止并移除 macOS 后台 LaunchAgent")
    parser.add_argument("--sync", action="store_true", help="将当前仓库的 iOS 源码与脚本同步到后台免权限镜像目录")
    args = parser.parse_args()

    if args.sync:
        return 0 if sync_to_support_dir(echo=True) else 1
    if args.install_agent:
        return install_launch_agent()
    if args.uninstall_agent:
        return uninstall_launch_agent()
    if args.status:
        return show_status()
    return run_refresh(force=args.force, echo=args.force)


if __name__ == "__main__":
    sys.exit(main())
