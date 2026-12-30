"""Validate the closed v26 contract and the exact projection of typed declarations."""
from copy import deepcopy
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def declarations():
    import hashlib
    def pin(material):
        return hashlib.sha256(material.encode("ascii")).hexdigest()
    return [
        {"name": "home.title", "version": 1, "slot": 64, "kind": "variant",
         "labels": ["brief", "full"], "default": "full",
         "pin": pin("framework-flags-v1|variant|64|home.title|1|full|10000:brief|brief|full"),
         "rollout": {"basis_points": 10000, "value": "brief"}},
        {"name": "home.title", "version": 65535, "slot": 1, "kind": "boolean",
         "default": False, "pin": pin("framework-flags-v1|boolean|1|home.title|65535|false|0:true|false|true"),
         "rollout": {"basis_points": 0, "value": True}},
        {"name": "label-test", "version": 1, "slot": 2, "kind": "variant",
         "labels": ["false", "true"], "default": "false",
         "pin": pin("framework-flags-v1|variant|2|label-test|1|false|-|false|true")},
    ]


def check(record, contract, previous):
    schema = DiscoverySchema(contract)
    assert record["data"]["feature_flags"] == declarations()
    assert record["data"]["manifest_version"] == 26
    assert schema.accepts(record) and not DiscoverySchema(previous).accepts(record)
    for index, patch in [
        (0, {"slot": 0}), (0, {"slot": 65}), (0, {"version": 65536}), (0, {"name": "x\n"}),
        (0, {"pin": "0"*63}), (0, {"labels": []}), (0, {"labels": ["a"]*2}),
        (0, {"default": False}), (0, {"labels": ["x"*33]}), (0, {"actor": "private"}),
        (1, {"labels": ["true", "false"]}), (1, {"default": "false"}),
        (1, {"rollout": {"basis_points": 10001, "value": True}}),
        (1, {"rollout": {"basis_points": 100, "value": "true"}}),
        (2, {"rollout": {"basis_points": 50, "value": False}}),
    ]:
        invalid = deepcopy(record)
        invalid["data"]["feature_flags"][index].update(patch)
        assert not schema.accepts(invalid), patch
    for items in ([], declarations()*22, None):
        invalid = deepcopy(record)
        if items is None:
            del invalid["data"]["feature_flags"]
        else:
            invalid["data"]["feature_flags"] = items
        assert not schema.accepts(invalid)


if __name__ == "__main__":
    import subprocess
    exe, new, previous = map(Path, sys.argv[1:])
    contract = json.loads(new.read_bytes())
    record = json.loads(subprocess.check_output([exe.resolve()]))
    check(record, contract, json.loads(previous.read_bytes()))
