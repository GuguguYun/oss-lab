"""mini-swe-agent DefaultAgent (batch config) against fake_openai.py.
usage: python bench_mini.py PORT OUT_TRAJ  (env: ROUNDS)
fake_openai.py must run with TOOL_ARGS='{"command":"..."}' and
FINAL_ARGS='{"command":"echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"}'."""
import os
import resource
import sys
import time
from pathlib import Path

import yaml

from minisweagent.agents.default import DefaultAgent
from minisweagent.config import builtin_config_dir
from minisweagent.environments.local import LocalEnvironment
from minisweagent.models.litellm_model import LitellmModel

PORT = os.environ["PORT"]
OUT = os.environ.get("TRAJ_OUT") or None
cfg = yaml.safe_load((builtin_config_dir / "default.yaml").read_text())
model_cfg = cfg.get("model", {})
model_cfg["model_kwargs"] = {**(model_cfg.get("model_kwargs") or {}), "api_base": f"http://127.0.0.1:{PORT}/v1", "api_key": "sk-fake"}
model = LitellmModel(model_name="openai/gpt-4o-mini", cost_tracking="ignore_errors", **{k: v for k, v in model_cfg.items() if k not in ("model_name", "cost_tracking", "model_class")})
env = LocalEnvironment(**cfg.get("environment", {}))
agent_cfg = dict(cfg["agent"])
if OUT:
    agent_cfg["output_path"] = Path(OUT)
agent = DefaultAgent(model, env, **agent_cfg)
t0 = time.perf_counter()
res = agent.run("Run the commands you are given.")
dt = time.perf_counter() - t0
size = Path(OUT).stat().st_size if OUT else 0
print(f"mini done in {dt:.3f}s, {len(agent.messages)} messages, traj {size} bytes, maxrss {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1024:.0f} MB, exit {res.get('exit_status')}")
