import json
import sys

from zspd import zspd

EVERYONE = "everyone"


def members(dir):
    found = {}
    for line in zspd("members", dir).splitlines():
        rest, _, subject = line.partition("\t")
        key, *words = rest.split()
        rights = {}
        for word in words:
            scope, colon, what = word.partition(":")
            if colon:
                rights[scope] = "v" if "v" in what else "w" if "w" in what else "r"
        found[key] = (subject, rights, words[-1:] in (["owner"], ["admin"]))
    return found


def wanted(directory):
    teams = {EVERYONE: list(directory["people"]), **directory.get("teams", {})}
    want = {}
    for person, devices in directory["people"].items():
        rights = {}
        for scope, rule in directory["scopes"].items():
            for right, who in (("r", rule.get("read", [])), ("w", rule.get("write", [])), ("v", rule.get("vouch", []))):
                if any(person == name or person in teams.get(name, []) for name in who):
                    rights[scope] = right
        for key in devices:
            want[key] = (person, rights)
    return want


def sync(dir, directory):
    have, want, did = members(dir), wanted(directory), []
    for key, (subject, rights, rules) in have.items():
        if rules:
            continue
        for scope in rights:
            if scope not in want.get(key, ("", {}))[1]:
                did.append(("revoke", key, scope))
    for key, (person, rights) in want.items():
        subject, held, rules = have.get(key, ("", {}, False))
        if rules:
            continue
        for scope, right in rights.items():
            if held.get(scope) != right:
                did.append(("admit", key, scope, *{"r": ["read"], "w": [], "v": ["vouch"]}[right]))
        if subject != person and rights:
            did.append(("subject", key, person))
    for command, *args in did:
        zspd(command, dir, *args)
    return did


if __name__ == "__main__":
    with open(sys.argv[2]) as f:
        for step in sync(sys.argv[1], json.load(f)):
            print(*step)
