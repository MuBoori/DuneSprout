"""Derive mixed weekly schedule catalog v3 from the frozen interval/daily schema."""
from copy import deepcopy
from itertools import combinations
import json
from pathlib import Path
import sys

DAY_NAMES = ("monday","tuesday","wednesday","thursday","friday","saturday","sunday")


def contract(source):
    document = json.loads(source.read_text())
    definitions = document["$defs"]
    daily = definitions["named-daily"]
    definitions["zone"] = daily["properties"]["timezone"]
    daily["properties"]["timezone"] = {"$ref":"#/$defs/zone"}
    weekly = deepcopy(daily)
    weekly["properties"]["recurrence"] = {"const":"weekly_wall_clock"}
    weekly["properties"]["days"] = {"$ref":"#/$defs/weekdays"}
    weekly["required"].append("days")
    definitions["named-weekly"] = weekly
    definitions["weekdays"] = {"enum":[list(days) for count in range(1,8) for days in combinations(DAY_NAMES,count)]}
    document["title"] = "Compiled schedule catalog v3"
    document["items"]["oneOf"].append({"$ref":"#/$defs/named-weekly"})
    return document


def render(value, depth=0):
    indent = "  " * depth
    inline = json.dumps(value)
    if len(indent) + len(inline) <= 105 or not isinstance(value,(dict,list)):
        return inline
    if isinstance(value,dict):
        start,end = "{","}"
        rows = [json.dumps(key) + ": " + render(item,depth+1) for key,item in value.items()]
    else:
        start,end = "[","]"
        rows = [render(item,depth+1) for item in value]
    return start + "\n" + ",\n".join(indent + "  " + row for row in rows) + "\n" + indent + end


if __name__ == "__main__":
    print(render(contract(Path(sys.argv[1]))))
