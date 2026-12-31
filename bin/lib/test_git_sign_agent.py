"""Tests for bin/git-sign-agent, run against a real ssh-agent and a software key."""

import base64
import os
import pathlib
import shutil
import socket
import struct
import subprocess
import tempfile
import time

import pytest

BIN = pathlib.Path(__file__).resolve().parents[1] / "git-sign-agent"
SIGN_REQUEST = 13
SIGN_RESPONSE = 14
FAILURE = 5


def pack(value):
    return struct.pack(">I", len(value)) + value


def sshsig(namespace=b"git", reserved=b"", hash_name=b"sha512", digest=b"d" * 64):
    return b"SSHSIG" + pack(namespace) + pack(reserved) + pack(hash_name) + pack(digest)


def keygen(path):
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(path)], check=True)
    return base64.b64decode(pathlib.Path(f"{path}.pub").read_text().split()[1])


class Agent:
    def __init__(self, root):
        self.root = root
        self.key = root / "key"
        self.blob = keygen(self.key)
        self.sock = root / "state" / "agent.sock"
        env = {k: v for k, v in os.environ.items() if k != "GIT_SIGN_AGENT_INNER"}
        self.command = [str(BIN), "--key", str(self.key), "--socket", str(self.sock)]
        self.log = root / "log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen(self.command, env=env, stderr=log)
        deadline = time.time() + 10
        while not self.sock.exists():
            assert self.process.poll() is None and time.time() < deadline, "agent did not start"
            time.sleep(0.05)

    def send(self, message):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(10)
            conn.connect(str(self.sock))
            conn.sendall(pack(message))
            header = conn.recv(4, socket.MSG_WAITALL)
            return conn.recv(struct.unpack(">I", header)[0], socket.MSG_WAITALL)

    def sign(self, data, blob=None):
        return self.send(bytes([SIGN_REQUEST]) + pack(blob or self.blob) + pack(data) + struct.pack(">I", 0))[0]

    def run(self, *command, **kwargs):
        env = {**os.environ, "SSH_AUTH_SOCK": str(self.sock)}
        return subprocess.run(command, env=env, capture_output=True, text=True, timeout=20, **kwargs)


@pytest.fixture(scope="module")
def agent():
    # A macOS socket path has a 104-byte limit, which pytest's tmp_path can exceed.
    root = pathlib.Path(tempfile.mkdtemp(prefix="gsa.", dir="/tmp"))
    agent = Agent(root)
    yield agent
    agent.process.kill()
    agent.process.wait()
    shutil.rmtree(root)


def test_signs_a_commit_that_git_verifies(agent):
    repo = agent.root / "repo"
    public = agent.key.with_suffix(".pub").read_text().strip()
    signers = agent.root / "signers"
    signers.write_text(f"t@example.com {public}\n")
    config = {
        "user.name": "T",
        "user.email": "t@example.com",
        "gpg.format": "ssh",
        "gpg.ssh.program": "ssh-keygen",
        "gpg.ssh.allowedSignersFile": str(signers),
        "user.signingkey": f"key::{public}",
    }
    git = ["git", *(arg for k, v in config.items() for arg in ("-c", f"{k}={v}"))]
    agent.run("git", "init", "-q", str(repo))
    commit = agent.run(*git, "commit", "-q", "-S", "--allow-empty", "-m", "x", cwd=repo)
    assert commit.returncode == 0, commit.stderr
    verify = agent.run(*git, "verify-commit", "HEAD", cwd=repo)
    assert verify.returncode == 0, verify.stderr


def test_lists_only_the_signing_key(agent):
    listed = agent.run("ssh-add", "-L").stdout.splitlines()
    assert [line.split()[1] for line in listed] == [base64.b64encode(agent.blob).decode()]


@pytest.mark.parametrize("hash_name,length", [(b"sha256", 32), (b"sha512", 64)])
def test_signs_git_payloads(agent, hash_name, length):
    assert agent.sign(sshsig(hash_name=hash_name, digest=b"d" * length)) == SIGN_RESPONSE


def userauth(blob):
    return (
        pack(b"s" * 32)
        + bytes([50])
        + pack(b"git")
        + pack(b"ssh-connection")
        + pack(b"publickey")
        + b"\x01"
        + pack(b"ssh-ed25519")
        + pack(blob)
    )


@pytest.mark.parametrize(
    "payload",
    [
        pytest.param(sshsig(namespace=b"file"), id="other namespace"),
        pytest.param(sshsig(namespace=b"git\0"), id="namespace with a suffix"),
        pytest.param(sshsig(namespace=b""), id="empty namespace"),
        pytest.param(sshsig(reserved=b"x"), id="reserved field set"),
        pytest.param(sshsig(hash_name=b"md5", digest=b"d" * 16), id="unknown hash"),
        pytest.param(sshsig(digest=b"d" * 63), id="wrong digest length"),
        pytest.param(sshsig() + b"x", id="trailing bytes"),
        pytest.param(sshsig()[:-1], id="truncated"),
        pytest.param(b"SSHSIG", id="magic only"),
        pytest.param(b"", id="empty"),
        pytest.param(b"x" + sshsig(), id="leading byte"),
    ],
)
def test_refuses_other_payloads(agent, payload):
    assert agent.sign(payload) == FAILURE


def test_refuses_an_ssh_login(agent):
    assert agent.sign(userauth(agent.blob)) == FAILURE


def test_refuses_another_key(agent):
    assert agent.sign(sshsig(), blob=keygen(agent.root / "other")) == FAILURE


@pytest.mark.parametrize("kind", [k for k in range(256) if k not in (11, SIGN_REQUEST)])
def test_refuses_every_other_request_type(agent, kind):
    assert agent.send(bytes([kind]))[0] == FAILURE


def test_still_signs_after_add_remove_and_lock_requests(agent):
    keygen(agent.root / "added")
    assert agent.run("ssh-add", str(agent.root / "added")).returncode != 0
    assert agent.run("ssh-add", "-D").returncode != 0
    assert agent.sign(sshsig()) == SIGN_RESPONSE


def test_a_stalled_client_does_not_block_signing(agent):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stalled:
        stalled.connect(str(agent.sock))
        stalled.sendall(b"\0\0")
        assert agent.sign(sshsig()) == SIGN_RESPONSE


def test_an_oversized_message_closes_the_connection(agent):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(10)
        conn.connect(str(agent.sock))
        conn.sendall(struct.pack(">I", 0xFFFFFFFF))
        assert conn.recv(1) == b""


def test_only_the_owner_can_reach_the_socket(agent):
    assert agent.sock.parent.stat().st_mode & 0o777 == 0o700
    assert agent.sock.stat().st_mode & 0o077 == 0


def test_a_second_agent_leaves_the_first_in_place(agent):
    env = {k: v for k, v in os.environ.items() if k != "GIT_SIGN_AGENT_INNER"}
    second = subprocess.run(agent.command, env=env, capture_output=True, text=True, timeout=20)
    assert second.returncode == 1
    assert "already answers" in second.stderr
    assert agent.sign(sshsig()) == SIGN_RESPONSE


@pytest.fixture
def own_agent():
    root = pathlib.Path(tempfile.mkdtemp(prefix="gsa.", dir="/tmp"))
    agent = Agent(root)
    yield agent
    agent.process.kill()
    agent.process.wait()
    shutil.rmtree(root)


def test_exits_when_its_ssh_agent_is_gone(own_agent):
    # ssh-agent forks the agent and execs git-sign-agent in the parent, so the child is ssh-agent.
    children = subprocess.run(["pgrep", "-P", str(own_agent.process.pid)], capture_output=True, text=True, check=True)
    for pid in children.stdout.split():
        os.kill(int(pid), 9)
    with pytest.raises((ConnectionError, struct.error)):
        own_agent.sign(sshsig())
    assert own_agent.process.wait(timeout=10) == 1
    assert not own_agent.sock.exists()


def test_removes_its_socket_when_stopped(own_agent):
    own_agent.process.terminate()
    assert own_agent.process.wait(timeout=10) == 0
    assert not own_agent.sock.exists()


def test_a_failed_start_removes_a_stale_socket(own_agent):
    own_agent.process.kill()
    own_agent.process.wait()
    assert own_agent.sock.exists()
    own_agent.key.unlink()
    env = {k: v for k, v in os.environ.items() if k != "GIT_SIGN_AGENT_INNER"}
    assert subprocess.run(own_agent.command, env=env, capture_output=True, timeout=20).returncode != 0
    assert not own_agent.sock.exists()


def test_signs_again_after_idle_connections_time_out(own_agent):
    idle = []
    try:
        for _ in range(100):
            conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.connect(str(own_agent.sock))
            idle.append(conn)
        time.sleep(11)
        assert own_agent.sign(sshsig()) == SIGN_RESPONSE
    finally:
        for conn in idle:
            conn.close()


def test_a_flood_of_refusals_writes_few_log_lines(own_agent):
    for _ in range(500):
        own_agent.send(b"\x01")
    own_agent.process.terminate()
    own_agent.process.wait(timeout=10)
    assert len(own_agent.log.read_text().splitlines()) < 20
