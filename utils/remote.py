"""
Remote target helpers for IT Admin Toolkit.

When app.target_computer is set, PowerShell snippets are wrapped in
Invoke-Command so they run on the remote machine over WinRM.
"""
import base64
import subprocess

LOCAL_NAMES = ("", "localhost", ".", "127.0.0.1")


def get_target(app):
    """Return the remote computer name, or None for the local machine."""
    t = (getattr(app, "target_computer", None) or "").strip()
    return None if t.lower() in LOCAL_NAMES else t


def remote_wrap(app, script):
    """Wrap a PowerShell script so it runs on app.target_computer (if set).

    The script is base64-encoded (UTF-16LE) so no quoting/escaping issues
    can occur, then rebuilt as a scriptblock and sent with Invoke-Command.
    """
    target = get_target(app)
    if not target:
        return script
    b64 = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    safe = target.replace("'", "''")
    return (
        "$sb = [scriptblock]::Create([Text.Encoding]::Unicode.GetString("
        f"[Convert]::FromBase64String('{b64}'))); "
        f"Invoke-Command -ComputerName '{safe}' -ScriptBlock $sb -ErrorAction Stop"
    )


def admin_share_path(app, local_path):
    """Map C:\\Windows\\... to \\\\TARGET\\C$\\Windows\\... when a target is set."""
    target = get_target(app)
    if not target or len(local_path) < 2 or local_path[1] != ":":
        return local_path
    return "\\\\" + target + "\\" + local_path[0] + "$" + local_path[2:]


def test_target(computer, timeout=20):
    """Ping + Test-WSMan. Returns (ok, message)."""
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    safe = computer.replace("'", "''")
    try:
        r = subprocess.run(
            ["powershell", "-NoProfile", "-Command",
             f"Test-Connection -ComputerName '{safe}' -Count 1 -Quiet"],
            capture_output=True, text=True, timeout=timeout, creationflags=flags)
        if "True" not in r.stdout:
            return False, f"{computer} did not respond to ping"
        r = subprocess.run(
            ["powershell", "-NoProfile", "-Command",
             f"Test-WSMan -ComputerName '{safe}' -ErrorAction Stop | Out-Null; 'OK'"],
            capture_output=True, text=True, timeout=timeout, creationflags=flags)
        if "OK" not in r.stdout:
            err = (r.stderr or "").strip().splitlines()
            return False, "WinRM not reachable: " + (err[0] if err else "unknown error")
        return True, "OK"
    except subprocess.TimeoutExpired:
        return False, "Connection test timed out"
    except Exception as e:  # pragma: no cover
        return False, str(e)
