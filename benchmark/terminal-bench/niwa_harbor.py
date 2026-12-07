"""Harbor adapter: niwa runs on the host and works in the trial container over TRAMP.

    PYTHONPATH=benchmark/terminal-bench harbor run -p TASK -a niwa_harbor:NiwaAgent -m gpt-6-astra

Harbor builds and starts the task's compose project; this adapter finds the
``main`` service container and starts run-niwa.sh against it.  Harbor then runs
the task's verifier as usual.

Configuration comes from the environment, because Harbor validates ``--ak``
options against a declared schema:

    NIWA_TB_PROVIDER_TEMPLATE  provider export (export-provider.el output); copied
                               per trial because the driver deletes its copy.
                               It holds credentials: keep it mode 600 and delete
                               it after the runs.  The ``-m`` model must be in
                               its ``:models`` list.
    NIWA_TB_EFFORT, NIWA_TB_PRESET, NIWA_TB_TIMEOUT, NIWA_TB_QUIET  passed through

NIWA_TB_PRESET selects niwa-implement (default), niwa-tb-lean or niwa-tb-bare;
see niwa-tb-run.el.
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from harbor.agents.base import BaseAgent
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent


class NiwaAgent(BaseAgent):
    @staticmethod
    def name() -> str:
        return "niwa"

    def version(self) -> str | None:
        result = subprocess.run(["git", "-C", str(REPO), "rev-parse", "--short", "HEAD"],
                                capture_output=True, text=True, check=False)
        return result.stdout.strip() or None

    async def setup(self, environment: BaseEnvironment) -> None:
        pass

    async def _main_container(self, environment: BaseEnvironment) -> str:
        from harbor.environments.docker.docker import _sanitize_docker_compose_project_name

        project = _sanitize_docker_compose_project_name(environment.session_id)
        proc = await asyncio.create_subprocess_exec(
            "docker", "ps", "--filter", f"label=com.docker.compose.project={project}",
            "--format", "{{.ID}}\t{{.Names}}", stdout=asyncio.subprocess.PIPE)
        stdout, _ = await proc.communicate()
        for line in stdout.decode(errors="replace").splitlines():
            cid, _, name = line.partition("\t")
            if name.strip().endswith(("-main-1", "_main_1")):
                return cid.strip()
        raise RuntimeError(f"no main container for compose project {project!r}")

    async def run(self, instruction: str, environment: BaseEnvironment,
                  context: AgentContext) -> None:
        out = Path(self.logs_dir) / "niwa"
        out.mkdir(parents=True, exist_ok=True)
        instruction_file = out / "instruction.md"
        instruction_file.write_text(instruction, encoding="utf-8")

        template = os.environ.get("NIWA_TB_PROVIDER_TEMPLATE")
        if not template:
            raise RuntimeError("NIWA_TB_PROVIDER_TEMPLATE is not set")
        fd, provider = tempfile.mkstemp(prefix="niwa-tb-provider-", suffix=".el")
        os.close(fd)
        os.chmod(provider, 0o600)
        shutil.copyfile(template, provider)

        model = (self.model_name or "gpt-6-astra").split("/")[-1]
        env = dict(os.environ, NIWA_TB_PROVIDER=provider, NIWA_TB_MODEL=model)
        container = await self._main_container(environment)
        self.logger.info("niwa: container %s, model %s", container, model)
        try:
            proc = await asyncio.create_subprocess_exec(
                str(HERE / "run-niwa.sh"), container, str(instruction_file), str(out),
                env=env, stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
            status = await proc.wait()
        finally:
            if os.path.exists(provider):
                os.unlink(provider)

        result_file = out / "result.json"
        result = json.loads(result_file.read_text()) if result_file.exists() else {}
        usage = result.get("usage") or {}
        # Harbor's input count includes cached tokens (as Codex reports it); niwa's telemetry counts them apart.
        uncached, cached = usage.get("input-tokens"), usage.get("cached-tokens")
        context.n_input_tokens = None if uncached is None else uncached + (cached or 0)
        context.n_cache_tokens = cached
        context.n_output_tokens = usage.get("output-tokens")
        context.metadata = {"niwa_exit_status": status, "niwa_result": result}
        if status not in (0, 2):
            raise RuntimeError(f"run-niwa.sh exited with {status}; see {out}/emacs.log")
