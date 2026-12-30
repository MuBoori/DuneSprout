"""Limited test helper for the published inspect schema, without meta-schema conformance."""
import re


TYPE_CHECKS = {
    "object": lambda value: isinstance(value, dict),
    "array": lambda value: isinstance(value, list),
    "string": lambda value: isinstance(value, str),
    "boolean": lambda value: type(value) is bool,
    "integer": lambda value: type(value) is int or (type(value) is float and value.is_integer()),
}

ANNOTATIONS = {"$schema", "title"}
BOUNDS = {"minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum"}
KEYWORDS = ANNOTATIONS | BOUNDS | {
    "$defs", "$ref", "type", "const", "enum", "required", "properties",
    "additionalProperties", "uniqueItems", "oneOf", "prefixItems", "items", "contains", "pattern", "not",
}
LOCAL_REF = "#/$defs/"


def json_equal(left, right):
    if type(left) is bool or type(right) is bool:
        return type(left) is type(right) and left == right
    if isinstance(left, list) and isinstance(right, list):
        return len(left) == len(right) and all(json_equal(a, b) for a, b in zip(left, right))
    if isinstance(left, dict) and isinstance(right, dict):
        return left.keys() == right.keys() and all(json_equal(left[key], right[key]) for key in left)
    return left == right


class DiscoverySchema:
    def __init__(self, document):
        self.document = document
        self.definitions = document.get("$defs", {}) if isinstance(document, dict) else {}
        if not isinstance(self.definitions, dict):
            raise ValueError("expected named definitions")
        self.check_schema(document, ())
        for name, definition in self.definitions.items():
            self.check_schema(definition, (name,))

    def reference_name(self, reference):
        if not isinstance(reference, str) or not reference.startswith(LOCAL_REF):
            raise ValueError(f"unsupported reference {reference!r}")
        name = reference[len(LOCAL_REF):]
        if not name or "/" in name or "~" in name or name not in self.definitions:
            raise ValueError(f"unsupported reference {reference!r}")
        return name

    def check_schema(self, schema, references):
        if not isinstance(schema, dict):
            raise ValueError("expected an object schema")
        unknown = schema.keys() - KEYWORDS
        if unknown:
            raise ValueError(f"unsupported schema keywords {sorted(unknown)!r}")
        if "$defs" in schema and schema is not self.document:
            raise ValueError("definitions must be at the document root")
        for field in schema.keys() & ANNOTATIONS:
            if not isinstance(schema[field], str):
                raise ValueError(f"expected a string for {field}")
        for field in schema.keys() & BOUNDS:
            if type(schema[field]) is not int or schema[field] < 0:
                raise ValueError(f"expected a nonnegative integer for {field}")
        if "$ref" in schema:
            name = self.reference_name(schema["$ref"])
            if name in references:
                raise ValueError(f"cyclic schema reference {name!r}")
            self.check_schema(self.definitions[name], (*references, name))
        if "type" in schema and schema["type"] not in TYPE_CHECKS:
            raise ValueError(f"unsupported type {schema['type']!r}")
        if "pattern" in schema:
            re.compile(schema["pattern"])
        if "required" in schema:
            names = schema["required"]
            if not isinstance(names, list) or not all(isinstance(name, str) for name in names):
                raise ValueError("expected a list of required property names")
        if "uniqueItems" in schema and type(schema["uniqueItems"]) is not bool:
            raise ValueError("expected a boolean for uniqueItems")
        if "additionalProperties" in schema and type(schema["additionalProperties"]) is not bool:
            raise ValueError("expected a boolean for additionalProperties")
        props = schema.get("properties", {})
        if not isinstance(props, dict):
            raise ValueError("expected named properties")
        for property_schema in props.values():
            self.check_schema(property_schema, references)
        for field in schema.keys() & {"oneOf", "enum", "prefixItems"}:
            if not isinstance(schema[field], list) or not schema[field]:
                raise ValueError(f"expected a nonempty array for {field}")
        for branch in schema.get("oneOf", []) + schema.get("prefixItems", []):
            self.check_schema(branch, references)
        for field in schema.keys() & {"items", "contains", "not"}:
            self.check_schema(schema[field], references)

    def accepts(self, value):
        return self.matches(self.document, value)

    def matches(self, schema, value):
        if "$ref" in schema:
            target = self.definitions[self.reference_name(schema["$ref"])]
            if not self.matches(target, value):
                return False
        if "type" in schema and not TYPE_CHECKS[schema["type"]](value):
            return False
        if "const" in schema and not json_equal(schema["const"], value):
            return False
        if "enum" in schema and not any(json_equal(item, value) for item in schema["enum"]):
            return False
        if "oneOf" in schema and sum(self.matches(branch, value) for branch in schema["oneOf"]) != 1:
            return False
        if "not" in schema and self.matches(schema["not"], value):
            return False
        if type(value) in (int, float):
            if value < schema.get("minimum", value) or value > schema.get("maximum", value):
                return False
        if isinstance(value, dict):
            if any(field not in value for field in schema.get("required", [])):
                return False
            properties = schema.get("properties", {})
            if schema.get("additionalProperties") is False and value.keys() - properties.keys():
                return False
            return all(self.matches(properties[key], value[key]) for key in value.keys() & properties.keys())
        if isinstance(value, list):
            if not schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", len(value)):
                return False
            if schema.get("uniqueItems") and any(json_equal(x, y) for i, x in enumerate(value) for y in value[:i]):
                return False
            if "contains" in schema and not any(self.matches(schema["contains"], item) for item in value):
                return False
            prefix = schema.get("prefixItems", [])
            if not all(self.matches(rule, item) for rule, item in zip(prefix, value)):
                return False
            return "items" not in schema or all(self.matches(schema["items"], item) for item in value[len(prefix):])
        if isinstance(value, str):
            if not schema.get("minLength", 0) <= len(value) <= schema.get("maxLength", len(value)):
                return False
            # JSON Schema patterns are search assertions. The document supplies anchors.
            return "pattern" not in schema or re.search(schema["pattern"], value) is not None
        return True
