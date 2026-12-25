"""Pushes every ball against its box for one episode, without a host language."""

from physics import OBS_PER_BODY
from sim_batch import EPISODE_STEPS, SimBatch


def main() raises:
    var sim = SimBatch(64)
    var obs = sim.batch.obs_data_ptr()
    for env in range(64):
        sim.batch.act_data_ptr()[unsafe_offset=env * sim.batch.act_dim()] = 8.0
    for _ in range(EPISODE_STEPS):
        sim.step(1.0 / 60.0, 2)
    var box_x = obs[unsafe_offset=OBS_PER_BODY]
    if Int(obs) != Int(sim.batch.obs_data_ptr()) or box_x < 2.5 or sim.reset() != 64 or obs[unsafe_offset=OBS_PER_BODY] != 2.0:
        raise Error("sim_batch: moved array, still box or missed reset")
    print("PASS SIM BATCH MOJO | 64 environments, box pushed to x =", box_x)
