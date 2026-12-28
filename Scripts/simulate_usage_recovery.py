"""Compare fallback exit after the first healthy publication, in virtual seconds."""
import random
import statistics

TRIALS = 5000
LIMIT = 86400


def trial(rng, jitter):
    # All three owners were stalled before the publication at t=0.
    arrivals = [rng.randrange(1, 121) for _ in range(3)]
    observed = [0] * 3
    refresh = rng.randrange(1, 61)
    last_publication = 0
    previous = set()
    waiting = set()
    stable = 0
    new_exit = None
    while True:
        t = min(refresh, *arrivals)
        if t >= LIMIT:
            return LIMIT, new_exit
        if t == refresh:
            refresh += 60
        publication = t // 300 * 300
        for i in range(3):
            if arrivals[i] == t:
                observed[i] = t
                arrivals[i] += 120 + rng.randint(-jitter, jitter)
        lag = {i for i in range(3) if observed[i] > publication}
        if new_exit is None and t >= 60:
            new_exit = t
        # Previous policy adds every fresh gap, even a single new event.
        waiting.intersection_update(lag)
        if t // 300 != last_publication:
            waiting.clear()
        waiting.update(lag - previous)
        if waiting:
            stable = None
        elif stable is None:
            stable = t
        elif t - stable >= 60:
            return t, new_exit
        previous = lag
        last_publication = t // 300


for jitter in (0, 15):
    rng = random.Random(632)
    results = [trial(rng, jitter) for _ in range(TRIALS)]
    for name, times in zip(("old", "new"), zip(*results)):
        print(jitter, name, "P50", statistics.median(times), "P90", sorted(times)[4499],
              "censored", times.count(LIMIT))
