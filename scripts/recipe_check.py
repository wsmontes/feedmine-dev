#!/usr/bin/env python3
"""Says what is wrong with a recipe, one "path: message" per problem, against the bundled schema.

    scripts/recipe_check.py file.feedmine ...

It knows only the keywords that schema uses, and stops if it meets another one. Four things a
JSON Schema cannot state are checked here: how deep conditions nest, how many conditions and how
many addresses the whole recipe holds, and that no key is written twice.
"""
import json
import re
import sys
from pathlib import Path

SCHEMA = json.loads((Path(__file__).resolve().parent.parent / "feedmine/Resources/recipe-1.schema.json")
                    .read_text(encoding="utf-8"))
MAX_DEPTH = 5
MAX_ADDRESSES = 500
MAX_CONDITIONS = 300
KNOWN = {"type", "additionalProperties", "required", "properties", "patternProperties", "items", "minItems",
         "maxItems", "uniqueItems", "minLength", "maxLength", "minimum", "maximum", "exclusiveMinimum",
         "maxProperties", "minProperties", "const", "enum", "pattern", "format", "oneOf", "$ref", "title",
         "description", "examples", "default", "$schema", "$id", "$defs"}
# "format": "uri" for the addresses of feeds: with a host and no spaces. RecipeReader.swift has the same expression.
ADDRESS = (r"""^https?://([^\s\x00-\x20/?#@]*@)?(\[[0-9A-Fa-f:.]+\]|[^\s\x00-\x20/?#@:\[\]<>"%{}|\\^`]+)"""
           r"""(:[0-9]*)?([/?#][^\s\x00-\x20]*)?$""")
TYPES = {"object": dict, "array": list, "string": str, "integer": int, "number": (int, float)}


class Object(dict):
    """A JSON object that remembers which keys were written twice; a dict keeps the last and says nothing."""
    repeated = ()


def with_repeated(pairs):
    found, seen = Object(pairs), set()
    if len(found) < len(pairs):
        found.repeated = list(dict.fromkeys(key for key, _ in pairs if key in seen or seen.add(key)))
    return found


def load(text):
    return json.loads(text, object_pairs_hook=with_repeated)


def is_a(value, kind):
    # 70.0 is an integer to a schema.
    if kind == "integer" and isinstance(value, float):
        return value.is_integer()
    # Python counts true and false as integers; JSON does not.
    return isinstance(value, TYPES[kind]) and not isinstance(value, bool)


def matches(pattern, text):
    # In a schema "$" is the end of the text; in Python it also matches before a final line break.
    return re.search(re.sub(r"\$$", r"\\Z", pattern), text)


def join(path, key):
    return f"{path}.{key}" if path else key


def check(value, schema, path):
    unknown = set(schema) - KNOWN
    assert not unknown, f"the schema uses keywords this check ignores: {unknown}"
    found = []

    def say(message, where=path):
        found.append(f"{where}: {message}")

    if "$ref" in schema:
        found += check(value, SCHEMA["$defs"][schema["$ref"].split("/")[-1]], path)
    if "type" in schema and not is_a(value, schema["type"]):
        say(f"not of type {schema['type']}")
        return found
    if "const" in schema and (value != schema["const"] or isinstance(value, bool)):
        say(f"must be {schema['const']}")
    if "enum" in schema and value not in schema["enum"]:
        say(f"{value!r} is not in the list")
    if "oneOf" in schema and sum(not check(value, option, path) for option in schema["oneOf"]) != 1:
        say(f"{value!r} is not in the list")
    if isinstance(value, str):
        if not schema.get("minLength", 0) <= len(value) <= schema.get("maxLength", len(value)):
            say("too short or too long")
        if "pattern" in schema and not matches(schema["pattern"], value):
            say(f"{value!r} is not written as expected")
        elif schema.get("format") == "uri" and not matches(ADDRESS, value):
            say(f"{value!r} is not a complete address")
    if is_a(value, "number"):
        if (not schema.get("minimum", value) <= value <= schema.get("maximum", value)
                or "exclusiveMinimum" in schema and value <= schema["exclusiveMinimum"]):
            say("out of range")
    if isinstance(value, list):
        if not schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", len(value)):
            say("too few or too many items")
        if schema.get("uniqueItems") and len({json.dumps(item, sort_keys=True) for item in value}) != len(value):
            say("a value is repeated")
        for index, item in enumerate(value):
            found += check(item, schema.get("items", {}), f"{path}[{index}]")
    if isinstance(value, dict):
        for key in schema.get("required", []):
            if key not in value:
                say("missing", join(path, key))
        if not schema.get("minProperties", 0) <= len(value) <= schema.get("maxProperties", len(value)):
            say("too few or too many fields")
        for key, item in value.items():
            rules = [schema["properties"][key]] if key in schema.get("properties", {}) else []
            rules += [rule for pattern, rule in schema.get("patternProperties", {}).items() if matches(pattern, key)]
            for rule in rules:
                found += check(item, rule, join(path, key))
            if not rules and schema.get("additionalProperties") is False:
                say("unknown field", join(path, key))
    return found


def conditions(recipe):
    """Every condition with its path and level, lanes first. Walked without recursion, so that
    a hostile file cannot exhaust the stack."""
    def of(owner, key, path):
        value = owner.get(key) if isinstance(owner, dict) else None
        return [(value, join(path, key), 1)] if isinstance(value, dict) else []

    lanes = recipe.get("lanes") if isinstance(recipe, dict) else None
    pending = []
    for index, lane in enumerate(lanes if isinstance(lanes, list) else []):
        if isinstance(lane, dict):
            path = f"lanes[{index}]"
            pending += of(lane, "from", path) + of(lane.get("exclude"), "matching", f"{path}.exclude")
    if isinstance(recipe, dict):
        pending += of(recipe.get("exclude"), "matching", "exclude")
    pending.reverse()
    while pending:
        condition, path, level = pending.pop()
        yield condition, path, level
        inner = [(condition.get("not"), f"{path}.not")]
        for key in ("all", "any"):
            if isinstance(condition.get(key), list):
                inner += [(item, f"{path}.{key}[{index}]") for index, item in enumerate(condition[key])]
        pending += [(item, where, level + 1) for item, where in reversed(inner) if isinstance(item, dict)]


def written_twice(recipe):
    pending, found = [(recipe, "")], []
    while pending:
        value, path = pending.pop()
        if isinstance(value, dict):
            found += [f"{join(path, key)}: written twice" for key in getattr(value, "repeated", ())]
            pending += [(item, join(path, key)) for key, item in value.items()]
        elif isinstance(value, list):
            pending += [(item, f"{path}[{index}]") for index, item in enumerate(value)]
    return found


def problems(recipe):
    """A recipe read with `load` is also checked for keys written twice."""
    # A newer format may hold anything, so its other fields are not judged, not even how deep they nest.
    if isinstance(recipe, dict) and is_a(recipe.get("version"), "integer") and recipe["version"] > 1:
        return ["version: this recipe is from a newer version of FeedMine"]
    addresses = 0
    over = []
    for count, (condition, path, level) in enumerate(conditions(recipe), 1):
        if level > MAX_DEPTH:
            # Nothing below is looked at: the schema check recurses.
            return [f"{path}: conditions nest more than {MAX_DEPTH} levels"]
        if count > MAX_CONDITIONS:
            return [f"{path}: more than {MAX_CONDITIONS} conditions in the recipe"]
        sources = condition.get("sources")
        if isinstance(sources, list):
            addresses += len(sources)
            if addresses > MAX_ADDRESSES and not over:
                over = [f"{path}.sources: more than {MAX_ADDRESSES} addresses in the recipe"]
    return written_twice(recipe) + check(recipe, SCHEMA, "") + over


if __name__ == "__main__":
    failed = False
    for name in sys.argv[1:]:
        for problem in problems(load(Path(name).read_text(encoding="utf-8"))) or ["ok"]:
            failed |= problem != "ok"
            print(f"{name}: {problem}")
    sys.exit(failed)
