"""Compare built FluxMarkdown renderers, serially, in fresh windowless native WebKit processes."""
import argparse
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


class _TerminatedBySignal(BaseException):
    def __init__(self, signum: int):
        super().__init__(f"terminated by signal {signum}")
        self.signum = signum

ROOT = Path(__file__).resolve().parents[2]
SIZE = 2 * 1024 * 1024
CASES = ("dense", "prose", "refs", "html", "emoji", "chinese", "single")


def _pgid_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _quiesce_group(proc: subprocess.Popen, natural_grace_s: float = 0.05) -> str:
    pgid = proc.pid

    def _done() -> bool:
        return proc.poll() is not None and not _pgid_alive(pgid)

    if _done():
        return "natural"
    if natural_grace_s > 0 and proc.poll() is not None:
        nat_dl = time.monotonic() + natural_grace_s
        while time.monotonic() < nat_dl:
            if _done():
                return "natural"
            time.sleep(0.01)
    if _done():
        return "natural"
    try:
        os.killpg(pgid, signal.SIGTERM)
    except OSError:
        pass
    td = time.monotonic() + 1.0
    while time.monotonic() < td:
        if _done():
            return "forced-cleanup"
        time.sleep(0.02)
    if not _done():
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass
        kd = time.monotonic() + 1.5
        while time.monotonic() < kd:
            if _done():
                return "forced-cleanup"
            time.sleep(0.02)
    return "forced-cleanup" if _done() else "unresolved"


def run_probe_bounded(argv, env, timeout_s: float):
    """Run one WebKit probe in its own process group under an outer monotonic deadline (B33-27, B34-13, B18).

    Signals during process acquisition are recorded without raising so `proc` is never lost to
    an interruption between fork/exec and local binding; launch through teardown share one
    unified outcome path so callers always observe `cleanup == "unresolved"` before deleting workdirs!
    """
    if not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ValueError(f"timeout_s must be positive and finite (got {timeout_s!r})")
    deadline = time.monotonic() + timeout_s
    interrupted_sig = 0
    raise_in_communicate = False
    prev_handlers = {}

    def _on_term_sig(signum, _frame):
        nonlocal interrupted_sig
        if interrupted_sig == 0:
            interrupted_sig = signum
        if raise_in_communicate:
            raise _TerminatedBySignal(signum)

    for _sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        cur = signal.getsignal(_sig)
        if cur != signal.SIG_IGN:
            prev_handlers[_sig] = cur
            signal.signal(_sig, _on_term_sig)

    proc = None
    stdout = ""
    stderr = ""
    timed_out = False
    outcome = "natural"
    try:
        if interrupted_sig == 0:
            proc = subprocess.Popen(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
                start_new_session=True,
            )
            outcome = "unresolved"
            if interrupted_sig == 0:
                rem = max(0.0, deadline - time.monotonic())
                try:
                    raise_in_communicate = True
                    if interrupted_sig != 0:
                        raise _TerminatedBySignal(interrupted_sig)
                    stdout, stderr = proc.communicate(timeout=rem)
                except subprocess.TimeoutExpired:
                    timed_out = True
                except _TerminatedBySignal as exc:
                    if interrupted_sig == 0:
                        interrupted_sig = exc.signum
                except KeyboardInterrupt:
                    if interrupted_sig == 0:
                        interrupted_sig = signal.SIGINT
                finally:
                    raise_in_communicate = False
    except _TerminatedBySignal as exc:
        if interrupted_sig == 0:
            interrupted_sig = exc.signum
    except KeyboardInterrupt:
        if interrupted_sig == 0:
            interrupted_sig = signal.SIGINT
    finally:
        raise_in_communicate = False
        try:
            if proc is not None:
                nat_grace = 0.0 if (timed_out or interrupted_sig) else min(0.05, max(0.0, deadline - time.monotonic()))
                outcome = _quiesce_group(proc, natural_grace_s=nat_grace)
                if outcome != "unresolved" and (timed_out or interrupted_sig):
                    try:
                        out2, err2 = proc.communicate(timeout=0.1)
                        if out2:
                            stdout += out2
                        if err2:
                            stderr += err2
                    except Exception:
                        pass
        finally:
            for _sig, _prev in prev_handlers.items():
                signal.signal(_sig, _prev)
    if not timed_out and not interrupted_sig and time.monotonic() > deadline:
        timed_out = True
    return {
        "returncode": proc.returncode if proc is not None else None,
        "stdout": stdout,
        "stderr": stderr,
        "timed_out": timed_out,
        "interrupted_sig": interrupted_sig,
        "cleanup": outcome,
        "pgid": proc.pid if proc is not None else None,
    }


def fixture(case):
    start = "# Session\n\n"
    end = "\n\nLAST-MARKER\n"
    if case == "refs":
        start += "[guide topic]\n\n"
        end = "\n\n[guide\ntopic]: https://example.com/guide" + end
    elif case == "html":
        end = "\n\n<details>\n\nContents\n\n</details>" + end
    parts = [start]
    used = len((start + end).encode())
    i = 0
    while case != "single":
        if case == "prose":
            block = f"Paragraph {i}. " + "A reader opens a Markdown document. " * 15 + "\n\n"
        elif case == "chinese":
            block = f"## 第 {i} 页\n\n" + "阅读中文文档时可以从标题导航到这一段。" * 30 + "\n\n"
        else:
            reply = "Reply :smile: " if case == "emoji" else "Reply "
            block = (f"## Turn {i}\n\n> prompt {i}\n\n" + reply + "words " * 80 + "\n\n```text\n"
                     + f"log line {i}\n" * 12 + f"```\n\n| a | b |\n|---|---|\n| {i} | x |\n\n")
        n = len(block.encode())
        if used + n > SIZE:
            break
        parts.append(block)
        used += n
        i += 1
    return "".join(parts) + "P" * (SIZE - used) + end


def validate_sample_row(row: object, case: str, mode: str) -> dict:
    """Validate rendered fixture completeness outside the timed interval (R62 B-F21)."""
    if not isinstance(row, dict):
        raise RuntimeError(f"Probe returned non-object JSON payload: {row!r}")
    if row.get("bytes") != SIZE:
        raise RuntimeError(f"Probe byte count mismatch for case={case!r} mode={mode!r}: expected {SIZE}, got {row.get('bytes')!r}")
    if row.get("hasEndMarker") is not True:
        raise RuntimeError(f"Probe did not render fixture end marker LAST-MARKER (case={case!r}, mode={mode!r})")
    blocks = row.get("blocks")
    if type(blocks) is not int or blocks < 1:
        raise RuntimeError(f"Probe rendered invalid block count {blocks!r} (case={case!r}, mode={mode!r})")
    dom_hash = row.get("domHash")
    if type(dom_hash) is not int or dom_hash < 0:
        raise RuntimeError(f"Probe returned invalid domHash {dom_hash!r} (case={case!r}, mode={mode!r})")
    guide_links = row.get("guideLinks")
    if type(guide_links) is not int or guide_links < 0:
        raise RuntimeError(f"Probe returned invalid guideLinks {guide_links!r} (case={case!r}, mode={mode!r})")
    if mode != "follow":
        if row.get("hasSessionHeading") is not True:
            raise RuntimeError(f"Full-document render missing '# Session' heading (case={case!r}, mode={mode!r})")
        if row.get("hasMiddleBlock") is not True:
            raise RuntimeError(f"Full-document render missing representative middle content (case={case!r}, mode={mode!r})")
        if case == "refs" and guide_links != 1:
            raise RuntimeError(
                f"Full-document 'refs' render must resolve exactly 1 guide link (got {guide_links!r}, mode={mode!r})"
            )
    return row


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--renderer", nargs=2, metavar=("LABEL", "DIST"), action="append", required=True)
    cli.add_argument("--case", choices=CASES, default="dense")
    cli.add_argument("--mode", choices=("head", "follow", "lines"), default="head")
    cli.add_argument("--runs", type=int, default=5)
    cli.add_argument("--timeout", type=float, default=50.0)
    args = cli.parse_args()
    if args.runs < 1:
        cli.error("runs must be positive")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        cli.error("timeout must be a positive finite number")
    if len({label for label, _ in args.renderer}) != len(args.renderer):
        cli.error("renderer labels must be unique")
    for _, directory in args.renderer:
        if not (Path(directory) / "index.html").is_file():
            cli.error(f"no built index.html in {directory}")
    folder = tempfile.mkdtemp(prefix="flux-quicklook-load-")
    preserve_folder = False
    outer_prev_handlers = {}
    outer_sig = 0

    def _on_outer_sig(signum, _frame):
        nonlocal outer_sig
        if outer_sig == 0:
            outer_sig = signum
        raise _TerminatedBySignal(signum)

    for _sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        cur = signal.getsignal(_sig)
        if cur != signal.SIG_IGN:
            outer_prev_handlers[_sig] = cur
            signal.signal(_sig, _on_outer_sig)

    try:
        directory = Path(folder)
        executable = directory / "probe"
        def check_supervised_step(step_res: dict, step_label: str, timeout_label: str) -> None:
            nonlocal preserve_folder
            if step_res["cleanup"] == "unresolved":
                preserve_folder = True
                sys.stderr.write(
                    f"{step_label}: process group pgid={step_res['pgid']} remained unresolved; preserving {folder}\n"
                )
                sys.exit(125)
            if step_res["interrupted_sig"]:
                sys.exit(128 + step_res["interrupted_sig"])
            if step_res["timed_out"]:
                raise RuntimeError(
                    f"{step_label}: timed out after {timeout_label}: {step_res['stderr'].strip()}"
                )
            # B19: Require natural process-group completion for BOTH compilation and probes!
            if step_res["cleanup"] == "forced-cleanup":
                raise RuntimeError(
                    f"{step_label}: required forced cleanup of surviving descendants: {step_res['stderr'].strip()}"
                )
            if step_res["returncode"]:
                raise RuntimeError(
                    f"{step_label} failed (rc={step_res['returncode']}): {step_res['stderr'].strip()}"
                )

        compile_res = run_probe_bounded(
            ["swiftc", str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
             str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
             str(ROOT / "benchmark/support/webkit-probe/main.swift"), "-o", str(executable)],
            env=os.environ.copy(),
            timeout_s=180.0,
        )
        check_supervised_step(compile_res, "swiftc", "180s")
        script = directory / "measure.js"
        script.write_text(
            f"const mode = {json.dumps(args.mode)};\n"
            f"const fixtureCase = {json.dumps(args.case)};\n"
            + Path(__file__).with_name("measure.js").read_text()
        )
        source = directory / "fixture.md"
        source.write_text(fixture(args.case))
        actual_size = source.stat().st_size
        if actual_size != SIZE:
            raise RuntimeError(
                f"Generated fixture {args.case!r} size mismatch: expected {SIZE} bytes, got {actual_size} bytes"
            )
        # Only the measurement width is controlled. Prevent inherited probe flags
        # from opening a UI, changing zoom, or interrupting the cold-start sample.
        env = {k: v for k, v in os.environ.items() if not k.startswith("FLUX_MATH_PROBE_")}
        rows = []
        for run in range(args.runs):
            offset = run % len(args.renderer)
            for label, dist in args.renderer[offset:] + args.renderer[:offset]:
                res = run_probe_bounded(
                    [str(executable), "flux-renderer://bundle/index.html",
                     str(Path(dist).resolve()), str(script), str(source), f"{args.timeout:g}"],
                    env=env,
                    timeout_s=args.timeout,
                )
                check_supervised_step(res, f"{label}, repetition {run + 1}: probe", f"{args.timeout:g}s")
                row = validate_sample_row(json.loads(res["stdout"]), args.case, args.mode)
                rows.append(dict(label=label, run=run + 1, **row))
        print(json.dumps(dict(fixture=args.case, mode=args.mode, samples=rows), indent=2))
    except _TerminatedBySignal as exc:
        sys.exit(128 + exc.signum)
    finally:
        for _sig, _prev in outer_prev_handlers.items():
            signal.signal(_sig, _prev)
        if not preserve_folder:
            shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
