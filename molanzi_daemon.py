"""Manages the local background process manually; registers no login item or startup service."""
from __future__ import annotations

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time


def notify_ready(fd):
    """The child notifies the parent after binding the HTTP port; process identity is never judged through the web page."""
    if fd is not None:
        try:
            os.write(fd, b"READY\n")
        finally:
            os.close(fd)


class DaemonManager:
    def __init__(self, state_dir=None, log_dir=None, script=None):
        self.state_dir = Path(state_dir or Path.home() / "Library/Application Support/Molanzi")
        self.log_dir = Path(log_dir or Path.home() / "Library/Logs/Molanzi")
        self.metadata_path = self.state_dir / "daemon.json"
        self.log_path = self.log_dir / "daemon.log"
        self.script = str(Path(script or Path(__file__).with_name("molanzi.py")).resolve())

    @contextmanager
    def _lock(self):
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd = os.open(self.state_dir / "daemon.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)

    def _read(self):
        try:
            metadata = json.loads(self.metadata_path.read_text())
        except FileNotFoundError:
            return None
        except (ValueError, UnicodeError) as exc:
            raise RuntimeError("Background process record is corrupt; no process was signalled.") from exc
        if (not isinstance(metadata, dict)
                or type(metadata.get("pid")) is not int or metadata["pid"] <= 1
                or type(metadata.get("port")) is not int or not 1 <= metadata["port"] <= 65535
                or not isinstance(metadata.get("token"), str)
                or not re.fullmatch(r"[0-9a-f]{64}", metadata["token"])
                or not isinstance(metadata.get("script"), str)):
            raise RuntimeError("Background process record is invalid; no process was signalled.")
        return metadata

    def _save(self, metadata):
        fd, name = tempfile.mkstemp(prefix=".daemon-", dir=self.state_dir)
        try:
            with os.fdopen(fd, "w") as stream:
                json.dump(metadata, stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(name, self.metadata_path)
        finally:
            if os.path.exists(name):
                os.unlink(name)

    def _matches(self, metadata):
        """Check both the repository path and the random token generated on each start, so PID reuse never kills the wrong process."""
        if not metadata or metadata["script"] != self.script:
            return False
        result = subprocess.run(["/bin/ps", "-ww", "-p", str(metadata["pid"]), "-o", "command="],
                                capture_output=True, text=True, timeout=3, check=False)
        command = result.stdout.strip()
        return (result.returncode == 0
                and f" {self.script} " in f" {command} "
                and re.search(r"(?:^|\s)--daemon-token\s+" + re.escape(metadata["token"])
                              + r"(?:\s|$)", command) is not None)

    @staticmethod
    def _port_available(port):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            try:
                sock.bind(("127.0.0.1", port))
            except OSError:
                return False
        return True

    @staticmethod
    def _wait_ready(child, fd, timeout=10):
        deadline = time.monotonic() + timeout
        data = b""
        while time.monotonic() < deadline:
            readable, _, _ = select.select([fd], [], [], min(0.1, max(0, deadline - time.monotonic())))
            if readable:
                chunk = os.read(fd, 64)
                if not chunk:
                    return False
                data += chunk
                if data == b"READY\n":
                    return child.poll() is None
                if len(data) > 64:
                    return False
            if child.poll() is not None:
                return False
        return False

    def status(self):
        # A status query creates no directory, lock file or metadata.
        metadata = self._read()
        if metadata and self._matches(metadata):
            print(f"Background service running (PID {metadata['pid']}): http://127.0.0.1:{metadata['port']}")
            print(f"Log: {self.log_path}")
            return 0
        print("Molanzi background service is not running." + (" The old process record is stale; no other process was affected." if metadata else ""))
        return 1

    def start(self, port=8765, demo=False):
        with self._lock():
            metadata = self._read()
            if metadata and self._matches(metadata):
                print(f"Background service already running: http://127.0.0.1:{metadata['port']} (PID {metadata['pid']})")
                return 0
            if not self._port_available(port):
                print(f"Port {port} is already in use. Stop the existing service manually or choose another port with --port; no process was stopped.")
                return 1
            self.log_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            log_fd = os.open(self.log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
            read_fd = write_fd = None
            child = None
            try:
                read_fd, write_fd = os.pipe()
                os.fchmod(log_fd, 0o600)
                token = secrets.token_hex(32)
                command = [sys.executable, "-u", self.script, "--port", str(port), "--no-browser",
                           "--daemon-token", token, "--daemon-ready-fd", str(write_fd)]
                if demo:
                    command.append("--demo")
                child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log_fd, stderr=log_fd,
                                         cwd=str(Path(self.script).parent), start_new_session=True,
                                         close_fds=True, pass_fds=(write_fd,))
                os.close(write_fd)
                write_fd = None
                metadata = {"pid": child.pid, "port": port, "token": token, "script": self.script}
                self._save(metadata)
                if self._wait_ready(child, read_fd):
                    print(f"Background service started: http://127.0.0.1:{port} (PID {child.pid})")
                    print(f"Log: {self.log_path}")
                    return 0
                # On a failed start, clean up only the child created this time and keep the log for diagnosis; never use SIGKILL.
                if child.poll() is None:
                    child.send_signal(signal.SIGINT)
                    try:
                        child.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        print(f"The background service did not finish starting and has not exited. Check the log: {self.log_path}, then run daemon stop.")
                        return 1
                self.metadata_path.unlink(missing_ok=True)
                print(f"The background service failed to start; check the log: {self.log_path}")
                return 1
            except BaseException:
                # If writing metadata fails or the parent is interrupted, leave no unmanaged child process behind.
                if child is not None and child.poll() is None:
                    child.send_signal(signal.SIGINT)
                    try:
                        child.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        print(f"The new background process has not exited (PID {child.pid}); check the log: {self.log_path}")
                raise
            finally:
                os.close(log_fd)
                if read_fd is not None:
                    os.close(read_fd)
                if write_fd is not None:
                    os.close(write_fd)

    def stop(self):
        with self._lock():
            metadata = self._read()
            if not metadata:
                print("Molanzi background service is not running.")
                return 0
            if not self._matches(metadata):
                print("The old background process has exited or its identity does not match; no other process was signalled.")
                self.metadata_path.unlink(missing_ok=True)
                return 0
            try:
                os.kill(metadata["pid"], signal.SIGINT)
            except ProcessLookupError:
                pass
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                if not self._matches(metadata):
                    self.metadata_path.unlink(missing_ok=True)
                    print("Background service stopped; the device connection and heartbeat are closed.")
                    return 0
                time.sleep(0.1)
            print(f"The background service is still exiting; it was not force-killed. Check the log: {self.log_path}, and run daemon stop again later.")
            return 1


def run_daemon(action, port=8765, demo=False):
    try:
        manager = DaemonManager()
        if action == "start":
            return manager.start(port, demo)
        if action == "stop":
            return manager.stop()
        if action == "status":
            return manager.status()
        raise ValueError("Unknown background service action")
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"Cannot manage the background service: {exc}", file=sys.stderr)
        return 1
