"""Hand negative outcomes observed inside the reused bridge fixture modules to a caller.

A module calls `witness(name, **facts)` where it has just observed a refusal. The facts are
values it read itself (probe outputs, exit codes, counts of server log lines), never literals
and never credentials. A caller that needs the evidence appends a callable to OBSERVERS (the
postgres-02 container-hosts run checks each fact against its expected value). With no observer
the call does nothing, so the Darwin and older fixture paths are unchanged.
"""
OBSERVERS = []


def witness(name, **facts):
    for observe in OBSERVERS:
        observe(name, dict(facts))
