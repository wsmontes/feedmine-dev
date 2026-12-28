#!/usr/bin/env python3
"""Says what is wrong with a recipe, one "path: message" per problem, against the bundled schema.

    scripts/recipe_check.py file.feedmine ...

It knows only the keywords that schema uses, and stops if it meets another one. What a JSON
Schema cannot state, or not plainly, is checked here: how deep conditions nest, how many conditions
and how many addresses the whole recipe holds, that no key is written twice, that a look names only
forms that exist, and which pieces of a form cannot work together.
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
FORMS = {form["const"] for form in SCHEMA["$defs"]["form"]["oneOf"]}
(FORM_NAME, OWN_FORM), = SCHEMA["$defs"]["look"]["properties"]["custom"]["patternProperties"].items()
NEVER = SCHEMA["$defs"]["look"]["properties"]["never"]
ARRANGEMENTS = OWN_FORM["properties"]["arrange"]["enum"]
KNOWN = {"type", "additionalProperties", "required", "properties", "patternProperties", "items", "minItems",
         "maxItems", "uniqueItems", "minLength", "maxLength", "minimum", "maximum", "exclusiveMinimum",
         "maxProperties", "minProperties", "const", "enum", "not", "pattern", "format", "oneOf", "$ref", "title",
         "description", "examples", "default", "$schema", "$id", "$defs"}
# "format": "uri" for the addresses of feeds: with a host and no spaces. RecipeReader.swift has the same expression.
ADDRESS = (r"""^https?://([^\s\x00-\x20/?#@]*@)?(\[[0-9A-Fa-f:.]+\]|[^\s\x00-\x20/?#@:\[\]<>"%{}|\\^`]+)"""
           r"""(:[0-9]*)?([/?#][^\s\x00-\x20]*)?$""")
TYPES = {"object": dict, "array": list, "string": str, "integer": int, "number": (int, float),
         "boolean": bool}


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
    return isinstance(value, TYPES[kind]) and isinstance(value, bool) == (kind == "boolean")


def matches(pattern, text):
    # In a schema "$" is the end of the text; in Python it also matches before a final line break.
    return re.search(re.sub(r"\$$", r"\\Z", pattern), text)


def join(path, key):
    return f"{path}.{key}" if path else key


def check(value, schema, path):
    if schema is False:
        return [f"{path}: belongs to the whole feed, not here"]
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
    if "const" in schema and (value != schema["const"] or isinstance(value, bool) != isinstance(schema["const"], bool)):
        say(f"must be {schema['const']}")
    if "not" in schema and not check(value, schema["not"], path):
        say(f"{value!r} is refused here")
    if "enum" in schema and value not in schema["enum"]:
        say(f"{value!r} is not in the list")
    if "oneOf" in schema and sum(not check(value, option, path) for option in schema["oneOf"]) != 1:
        # What is wrong inside an object, when an object is one of the options.
        objects = [option for option in schema["oneOf"] if option.get("type") == "object" and isinstance(value, dict)]
        if objects:
            found += check(value, objects[0], path)
        else:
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


def part(owner, key, kind):
    """What is under `key`, or an empty one when it is missing or of another type."""
    value = owner.get(key) if isinstance(owner, dict) else None
    return value if isinstance(value, kind) else kind()


def conditions(recipe):
    """Every condition with its path and level, lanes first and each look last. Walked without recursion, so that
    a hostile file cannot exhaust the stack."""
    def of(owner, key, path):
        value = owner.get(key) if isinstance(owner, dict) else None
        return [(value, join(path, key), 1)] if isinstance(value, dict) else []

    def of_look(look, path):
        found = []
        for index, rule in enumerate(part(look, "rules", list)):
            found += of(rule, "when", f"{path}.rules[{index}]")
        for name, form in sorted(part(look, "custom", dict).items()):
            found += of(form, "needs", f"{path}.custom.{name}")
        return found

    lanes = recipe.get("lanes") if isinstance(recipe, dict) else None
    pending = []
    for index, lane in enumerate(lanes if isinstance(lanes, list) else []):
        if isinstance(lane, dict):
            path = f"lanes[{index}]"
            pending += of(lane, "from", path) + of(lane.get("exclude"), "matching", f"{path}.exclude")
            pending += of_look(lane.get("look"), f"{path}.look")
    if isinstance(recipe, dict):
        pending += of(recipe.get("exclude"), "matching", "exclude") + of_look(recipe.get("look"), "look")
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


def has_no_duration(condition):
    """Whether every story the condition accepts is of a format with nothing to play."""
    media, branches = part(condition, "media", list), part(condition, "any", list)
    return (bool(media) and all(value in ("text", "forum") for value in media)
            or any(map(has_no_duration, part(condition, "all", list)))
            or bool(branches) and all(map(has_no_duration, branches)))


def look_problems(look, path, of_the_feed):
    """The names a look uses, and the pieces of its own forms that cannot work together."""
    found, own = [], part(look, "custom", dict)

    # Not joined in one set: a hostile file could ask for that once per lane.
    def exists(name):
        return name in FORMS or name in own or name in of_the_feed

    def names(owner, key, where):
        return [f"{where}.{key}[{index}]: {name!r} is not a form"
                for index, name in enumerate(part(owner, key, list)) if isinstance(name, str) and not exists(name)]

    found += [f"{path}.forms.{name}: is not a form" for name in part(look, "forms", dict)
              if not exists(name) and matches(FORM_NAME, name)]
    found += names(look, "never", path)
    # A name refused in "never" bans nothing. Between a lane and its feed it is no mistake: "never" simply wins.
    banned = {name for name in part(look, "never", list)
              if isinstance(name, str) and exists(name) and name not in NEVER["items"]["not"]["enum"]}
    for index, rule in enumerate(part(look, "rules", list)):
        found += names(rule, "use", f"{path}.rules[{index}]")
        use = part(rule, "use", list)
        if use and all(isinstance(name, str) and name in banned for name in use):
            found.append(f"{path}.rules[{index}].use: \"never\" bans every form of this rule")
    for name, form in own.items():
        where = f"{path}.custom.{name}"
        if name in FORMS:
            found.append(f"{where}: already exists as a form of the app")
        if not isinstance(form, dict):
            continue
        # An "arrange" that is wrong by itself says so already.
        arrange = form.get("arrange", "stack")
        if "columns" in form and arrange != "grid" and arrange in ARRANGEMENTS:
            found.append(f"{where}.columns: only a grid has columns")
        if form.get("picture") is False and part(form, "title", dict).get("place") == "over":
            found.append(f"{where}.title.place: \"over\" writes on the picture, and \"picture\" is false")
        if form.get("measure") == "duration" and has_no_duration(part(form, "needs", dict)):
            found.append(f"{where}.measure: the stories \"needs\" accepts have no duration")
    return found


def problems(recipe):
    """A recipe read with `load` is also checked for keys written twice."""
    # A newer format may hold anything, so its other fields are not judged, not even how deep they nest.
    if isinstance(recipe, dict) and is_a(recipe.get("version"), "integer") and recipe["version"] > 1:
        return ["version: this recipe is from a newer version of FeedMine"]
    addresses = 0
    over, lengths = [], []
    for count, (condition, path, level) in enumerate(conditions(recipe), 1):
        if level > MAX_DEPTH:
            # Nothing below is looked at: the schema check recurses.
            return [f"{path}: conditions nest more than {MAX_DEPTH} levels"]
        if count > MAX_CONDITIONS:
            return [f"{path}: more than {MAX_CONDITIONS} conditions in the recipe"]
        # Whole numbers, neither included. Only the conditions of a look have them.
        longer, shorter = condition.get("titleOver"), condition.get("titleUnder")
        if ("look." in path and is_a(longer, "integer") and is_a(shorter, "integer")
                and 1 <= longer <= 500 and 1 <= shorter <= 500 and shorter - longer < 2):
            lengths.append(f"{path}.titleUnder: no title has more than {longer} and fewer than {shorter} characters")
        sources = condition.get("sources")
        if isinstance(sources, list):
            addresses += len(sources)
            if addresses > MAX_ADDRESSES and not over:
                over = [f"{path}.sources: more than {MAX_ADDRESSES} addresses in the recipe"]
    top = part(recipe, "look", dict)
    looks = [(top, "look")] + [(part(lane, "look", dict), f"lanes[{index}].look")
                               for index, lane in enumerate(part(recipe, "lanes", list))]
    named = [problem for look, path in looks for problem in look_problems(look, path, part(top, "custom", dict))]
    return written_twice(recipe) + check(recipe, SCHEMA, "") + named + lengths + over


if __name__ == "__main__":
    failed = False
    for name in sys.argv[1:]:
        for problem in problems(load(Path(name).read_text(encoding="utf-8"))) or ["ok"]:
            failed |= problem != "ok"
            print(f"{name}: {problem}")
    sys.exit(failed)
