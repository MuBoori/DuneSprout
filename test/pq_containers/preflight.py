"""Decide whether the container fixtures can run: READY, SKIP:<reason> or a failure.

Checks run in the order of the closed codes: CLI, context, local socket, engine
reachability and version, image, artifacts, fixture subnet, resources.

As a command, the last stdout line is `READY`, `SKIPPED container-hosts: <reason>`
or `FAILED container-hosts: <reason>`. A skip exits 0, or 1 when
FRAMEWORK_CONTAINER_HOSTS=required. A failure exits 1 in every mode. When the
engine carries a residual (FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 on an
ownership-disabled mount) the line is `READY residual=<names>`.
"""
import argparse
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import engine as engine_module  # noqa: E402
import stage_manifest  # noqa: E402

DEFAULT_MEMORY = 1 << 30


def check_artifacts(engine, image, artifacts, root=None):
    """Check each artifact at use. A stage (by volume name or artifact label, see
    stage_manifest.is_stage) must also be bound to the checkout's stage sources."""
    for item in artifacts:
        if not image:
            raise engine_module.Refused("artifact_digest_mismatch:" + item["name"], "no image to hash with")
        if not stage_manifest.is_stage(engine, item):
            engine.artifact(image, item["name"], item["volume"], item["manifest"], item["sha256"],
                            sealed=bool(item.get("sealed")))
            continue
        try:
            stage_manifest.check_stage(engine, image, item, root)
        except stage_manifest.StageError as error:
            code = (error.reason if error.reason.startswith(("stage_revision_", "stage_source_"))
                    else "artifact_digest_mismatch")
            raise engine_module.Refused(f"{code}:{item['name']}", error.detail) from None
        except KeyError as error:
            raise engine_module.Refused(f"artifact_digest_mismatch:{item['name']}",
                                        f"the stage pin lacks {error}") from None


def preflight(context=None, image=None, artifacts=(), min_memory=DEFAULT_MEMORY, min_cpus=1,
              subnet=engine_module.FIXTURE_SUBNET, environ=None, root=None):
    """Return (outcome, engine) where outcome is READY or SKIP:<reason>; raise Refused on failure."""
    try:
        engine = engine_module.connect(context, environ)
        if engine.server_major() < engine_module.MIN_SERVER_MAJOR:
            raise engine_module.Skip("engine_too_old")
        if image:
            engine.image(image)
        check_artifacts(engine, image, artifacts, root)
        engine.subnet_free(subnet)
        engine.resources(min_memory, min_cpus)
    except engine_module.Skip as skip:
        return f"SKIP:{skip.reason}", None
    return "READY", engine


def residual_suffix(residuals):
    return f" residual={','.join(residuals)}" if residuals else ""


def report(outcome, required, out=None, residuals=()):
    """Print the final line for a preflight outcome and return the exit status."""
    out = sys.stdout if out is None else out
    if outcome == "READY":
        if engine_module.NOOWNERS_RESIDUAL in residuals:
            print(f"residual: {engine_module.NOOWNERS_STATEMENT}", file=sys.stderr)
        print("READY" + residual_suffix(residuals), file=out)
        return 0
    print(f"SKIPPED container-hosts: {outcome.removeprefix('SKIP:')}", file=out)
    return 1 if required else 0


def refuse(refused, out=None):
    out = sys.stdout if out is None else out
    if refused.detail:
        print(f"refused: {refused.detail}", file=sys.stderr)
    print(f"FAILED container-hosts: {refused.reason}", file=out)
    return 1


def guarded(run_after_ready, *, context=None, image=None, artifacts=(), min_memory=DEFAULT_MEMORY,
            min_cpus=1, environ=None, root=None):
    """Run preflight, then `run_after_ready(engine)` only when READY. Returns an exit status."""
    environ = dict(os.environ if environ is None else environ)
    try:
        required = engine_module.mode(environ) == "required"
        outcome, engine = preflight(context, image, artifacts, min_memory, min_cpus, environ=environ, root=root)
    except engine_module.Refused as refused:
        return refuse(refused)
    if outcome != "READY":
        return report(outcome, required)
    return run_after_ready(engine)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--context")
    parser.add_argument("--image")
    parser.add_argument("--artifacts", type=Path, help="JSON list of {name, volume, manifest, sha256, sealed, kind, ...}")
    parser.add_argument("--min-memory-mib", type=int, default=DEFAULT_MEMORY >> 20)
    parser.add_argument("--min-cpus", type=int, default=1)
    parser.add_argument("--root", type=Path, help="the git checkout a stage is bound to (default: this checkout)")
    args = parser.parse_args()
    artifacts = json.loads(args.artifacts.read_text()) if args.artifacts else []
    sys.exit(guarded(lambda engine: report("READY", False, residuals=engine.residuals),
                     context=args.context, image=args.image,
                     artifacts=artifacts, min_memory=args.min_memory_mib << 20, min_cpus=args.min_cpus,
                     root=args.root))


if __name__ == "__main__":
    main()
