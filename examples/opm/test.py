"""ZSP as another Odin project has it through opm: python3 examples/opm/test.py

The project beside this, built twice with opm and run, each time writing a row to an embedded node's local space and
reading it back, and finding the node's event loop the one its own nbio has: once depending on this checkout by path,
importing `libs:zsp/...`; and once by git, from a repository of this checkout's files as they are now (committed or not)
under a file:// URL, importing `pkg:<ZSP's module>/...`. ZSP's own dependency, odinlibs, comes as ZSP's odin.lock pins
it, from GitHub.

opm is $OPM, or `opm` on PATH. It builds with `odin` on PATH, or $ODIN, as ./x does. Everything it fetches or makes goes in
a temporary folder of its own, removed at the end, the cache of what opm downloads among it.
"""

import os
import shutil
import stat
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
EXE = ".exe" if os.name == "nt" else ""
MODULE = "github.com/zeronsh/zeron-state-protocol"


def run(*args, cwd=None, env=None):
    done = subprocess.run(list(args), cwd=cwd, env=env, capture_output=True, text=True)
    if done.returncode != 0:
        raise AssertionError(f"{' '.join(args)} failed ({done.returncode}):\n{done.stdout}{done.stderr}")
    return done.stdout.strip()


def snapshot(into):
    """A bare repository whose branch main is this checkout's tracked and untracked files (not those ignored), as they
    are now, in one commit with no parent: what a consumer would fetch, had this been pushed."""
    env = dict(os.environ, GIT_INDEX_FILE=os.path.join(into, "index"))
    for k in ("GIT_DIR", "GIT_WORK_TREE"):
        env.pop(k, None)
    run("git", "add", "-A", ".", cwd=ROOT, env=env)
    tree = run("git", "write-tree", cwd=ROOT, env=env)
    who = dict(env, GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@localhost", GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@localhost")
    commit = run("git", "commit-tree", tree, "-m", "as checked out", cwd=ROOT, env=who)
    bare = os.path.join(into, "zsp.git")
    run("git", "init", "-q", "--bare", bare)
    run("git", "push", "-q", bare, f"{commit}:refs/heads/main", cwd=ROOT)
    os.remove(os.path.join(into, "index"))
    return bare, commit


def consumer(into, dependency, imports):
    """The project beside this, made in `into` with its dependency on ZSP and its imports as given."""
    os.makedirs(os.path.join(into, "src"))
    with open(os.path.join(HERE, "odin.toml")) as f:
        manifest = f.read()
    with open(os.path.join(into, "odin.toml"), "w") as f:
        f.write(manifest.replace('zsp = { path = "../.." }', f"zsp = {dependency}", 1))
    with open(os.path.join(HERE, "src", "main.odin")) as f:
        main = f.read()
    with open(os.path.join(into, "src", "main.odin"), "w") as f:
        f.write(main.replace('"libs:zsp/', f'"{imports}/'))


def build_and_run(opm, into, env):
    run(opm, "sync", cwd=into, env=env)
    out = os.path.join(into, "consumer" + EXE)
    run(opm, "build", f"-out:{out}", cwd=into, env=env)
    data = os.path.join(into, "data")
    os.makedirs(data)
    said = run(out, data)
    assert said.startswith("wrote and read back"), said


def removable(func, path, _):
    # What opm keeps in its cache it makes read-only.
    os.chmod(os.path.dirname(path), stat.S_IRWXU)
    os.chmod(path, stat.S_IRWXU)
    func(path)


def main(opm, dir):
    env = dict(os.environ, OPM_CACHE=os.path.join(dir, "cache"))
    # By path, the checkout itself, and its own alias.
    by_path = os.path.join(dir, "path")
    consumer(by_path, '{ path = "%s" }' % ROOT.replace("\\", "/"), "libs:zsp")
    build_and_run(opm, by_path, env)
    # By git, as a project elsewhere has it, word for word, and by module: git fetching from the repository made here in
    # place of GitHub's, as opm's own tests do it.
    bare, commit = snapshot(dir)
    bare = bare.replace("\\", "/")
    url = "file://" + ("/" if not bare.startswith("/") else "") + bare
    count = int(env.get("GIT_CONFIG_COUNT", "0"))
    env.update({"GIT_CONFIG_COUNT": str(count + 1), f"GIT_CONFIG_KEY_{count}": f"url.{url}.insteadOf", f"GIT_CONFIG_VALUE_{count}": f"https://{MODULE}"})
    by_git = os.path.join(dir, "git")
    consumer(by_git, f'{{ git = "https://{MODULE}", branch = "main" }}', f"pkg:{MODULE}")
    build_and_run(opm, by_git, env)
    with open(os.path.join(by_git, "odin.lock")) as f:
        lock = f.read()
    assert f'module = "{MODULE}"' in lock and f'commit = "{commit}"' in lock, lock  # this checkout's, not GitHub's


if __name__ == "__main__":
    opm = os.environ.get("OPM") or shutil.which("opm")
    if not opm:
        sys.exit("no opm: $OPM or `opm` on PATH")
    dir = tempfile.mkdtemp(prefix="zsp-opm-")
    try:
        main(opm, dir)
        print("ok   ZSP built and run as an opm dependency, by path and by git")
    finally:
        shutil.rmtree(dir, onerror=removable)
    # `./x selftest` sets ZSP_FAIL, to see that ./x test says this failed.
    if os.environ.get("ZSP_FAIL"):
        sys.exit("failing, as ZSP_FAIL asks")
