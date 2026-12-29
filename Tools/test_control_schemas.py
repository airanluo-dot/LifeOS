#!/usr/bin/env python3
"""Offline checks for the two public v1 schemas. Use only synthetic study exports."""
import argparse
import base64
import copy
import json
from pathlib import Path
import tempfile

import verify_exchange


ROOT = Path(__file__).resolve().parents[1]
ITEM_TYPES = {"agents": "Agent", "workflows": "Workflow", "tools": "Tool",
              "runs": "Run", "artifacts": "Artifact"}


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def load(path):
    return json.loads(path.read_bytes(), object_pairs_hook=verify_exchange.unique)


def schema(name):
    document = load(ROOT / "Schemas" / f"{name}-v1.schema.json")
    require(document["$schema"] == "https://json-schema.org/draft/2020-12/schema", "Wrong dialect")
    require(document["$id"] == f"urn:lifeos:{name}:v1", "Wrong schema identity")

    # Check even annotation-only contentSchema references. No resolver may
    # download a schema or read another file based on instance data.
    def walk(value):
        if isinstance(value, list):
            for item in value:
                walk(item)
        elif isinstance(value, dict):
            if "$ref" in value:
                ref = value["$ref"]
                require(ref.startswith("#/$defs/") and ref[8:] in document["$defs"], "Non-local or dangling ref")
            for child in value.values():
                walk(child)

    walk(document)
    return document


class Cases:
    def __init__(self, validator, control, tool):
        for document in (control, tool):
            validator.check_schema(document)
        self.root = validator(control, format_checker=validator.FORMAT_CHECKER)
        self.tool = validator(tool, format_checker=validator.FORMAT_CHECKER)
        self.positive = self.negative = 0

    def definition(self, name):
        return self.root.evolve(schema={"$ref": "#/$defs/" + name})

    def accept(self, validator, value, label):
        error = next(validator.iter_errors(value), None)
        if error is not None:
            raise RuntimeError(f"{label} rejected at {error.json_path} by {error.validator}")
        self.positive += 1

    def reject(self, validator, value, label):
        require(not validator.is_valid(value), f"Expected rejection of {label}")
        self.negative += 1

    def mutations(self, validator, value, changes):
        for path, replacement in changes:
            trial = copy.deepcopy(value)
            parent = trial
            *names, leaf = path.split(".")
            for name in names:
                parent = parent[int(name)] if isinstance(parent, list) else parent[name]
            parent[leaf] = replacement
            self.reject(validator, trial, path)

    def bundle(self, value, label):
        self.accept(self.root, value, label)
        for group, name in ITEM_TYPES.items():
            validator = self.definition(name)
            for item in value[group]:
                self.accept(validator, item, name)
        # In Draft 2020-12 the content vocabulary is annotation-only.
        # Decode and validate inner documents explicitly, without activation.
        tools = value["tools"] + [t for run in value["runs"] for t in run["toolBindings"]]
        for entry in tools:
            self.accept(self.tool, json.loads(entry["manifest"]), "embedded tool")
        for item in value["artifacts"]:
            record = item["record"]
            body = record["content"]
            if record["kind"] == "org.lifeos.control.result":
                if body["fields"].get("outputFormat") == "json":
                    require(isinstance(json.loads(body["text"]), dict), "Expected JSON object")
                continue
            inner = json.loads(base64.b64decode(body["payload"], validate=True))
            if record["kind"] == "selection":
                part = self.definition("SelectionState")
                self.accept(part, inner, "selection")
                self.reject(part, {**inner, "excluded": inner["items"]}, "excluded selection items")
            else:
                part = self.definition("FindingIndex")
                self.accept(part, inner, "finding index")
                self.mutations(part, inner, [("version", 2), ("entries.0.origin", "verified"),
                                             ("entries.0.citations", [0]), ("entries.0.citations", [1, 1])])

    def examples(self, value, extension):
        self.bundle(value, "official study")
        self.accept(self.root, {**value, "metadata": {"source": "synthetic"}}, "root metadata")
        self.reject(self.root, {**value, **dict.fromkeys(ITEM_TYPES, [])}, "empty business bundle")
        self.reject(self.root, {k: v for k, v in value.items() if k != "runs"}, "missing array")
        self.mutations(self.root, value, [
            ("version", True), ("agents.0.version", 2), ("agents.0.id", "unassigned"),
            ("agents.0.environment.spaces", ["restricted"]), ("agents.0.environment.concurrency", 9),
            ("agents.0.memory", [{"library": value["agents"][0]["id"], "object": value["agents"][1]["id"]}]),
            ("agents.0.outputFormat", "json"), ("agents.0.profile.qwenNoThink", True),
            ("agents.0.profile.contextTokens", 255), ("agents.0.profile.responseFormat", "automatic"),
            ("workflows.0.budget.maxTokens", -1), ("workflows.0.budget.parallelism", 0),
            ("workflows.0.nodes.0.agentID", None), ("workflows.0.nodes.1.arguments", '{"query":"hidden"}'),
            ("workflows.0.nodes.1.agentID", value["agents"][0]["id"]),
            ("workflows.0.nodes.1.iterations", 33), ("workflows.0.nodes.1.inputIndices", [1, 1]),
            ("workflows.0.nodes.1.inputIndices", [65]), ("workflows.0.nodes.1.requireAllInputs", "true"),
            ("workflows.0.edges.0.mapping", "anything"), ("tools.0.version", 2), ("tools.0.manifest", extension)
        ])
        branch = value["workflows"][0]["nodes"][1]
        for mode in (None, True, False):
            self.accept(self.definition("WorkflowNode"), {**branch, "requireAllInputs": mode}, "dependency mode")
        self.mutations(self.definition("WorkflowNode"), {**branch, "test": "countAtLeast"},
                       [("operand", "65537"), ("operand", "-1")])
        agent = copy.deepcopy(value["agents"][0])
        for provider, url in [("lmStudio", "http://127.0.0.1:1234/v1"),
                              ("compatible", "https://api.example.org/v1")]:
            agent["profile"].update(provider=provider, endpoint=url, model="test", qwenNoThink=True)
            agent["environment"].update(allowLoopback=provider == "lmStudio", allowRemote=provider == "compatible")
            item = self.definition("Agent")
            self.accept(item, agent, "network profile syntax")
            self.mutations(item, agent, [("profile.endpoint", "http://example.org/v1"),
                                         ("profile.endpoint", "https://user@example.org/v1"),
                                         ("profile.qwenNoThink", 1)])
        self.accept(self.tool, extension, "official extension")
        self.accept(self.tool, {**extension, "version": 4}, "extension revision")
        for operation, omitted in [("headings", "caseSensitive"), ("countOccurrences", "maxResults")]:
            variant = {**extension, "operation": operation}
            del variant[omitted]
            self.accept(self.tool, variant, operation)
            self.reject(self.tool, {**extension, "operation": operation}, "unsupported operation option")
        self.mutations(self.tool, extension, [
            ("api", 2), ("schema", 2), ("version", 0), ("id", "lifeos_extension"),
            ("capabilities", ["searchSelection"]), ("caseSensitive", None), ("maxResults", 33),
            ("command", "not permitted")
        ])
        builtin = json.loads(value["tools"][0]["manifest"])
        self.mutations(self.tool, builtin, [("version", 2), ("name", "Changed"), ("id", "lifeos_read")])

    def history(self, value):
        self.bundle(value, "synthetic run")
        run = value["runs"][0]
        documents = [a for a in value["artifacts"]
                     if a["record"]["content"]["fields"].get("outputFormat") in {"json", "markdown"}]
        if documents:
            require(len(documents) == 2, "Expected both document outputs")
            for doc in documents:
                self.mutations(self.definition("Artifact"), doc, [
                    ("record.content.fields.facts", "verified"), ("record.content.fields.outputFormat", "evidence"),
                    ("record.content.payload", "e30="), ("record.content.fields.provider", "source"),
                    ("record.content.fields.model", "")
                ])
            self.mutations(self.definition("Run"), run, [
                ("attempt", 0), ("receipts.0.resultDigest", None), ("receipts.0.kind", "execute"),
                ("receipts.0.external", False), ("receipts.0.usage.inputTokens", -1)
            ])
            return
        self.mutations(self.definition("Run"), run, [
            ("attempt", 0), ("state", "done"), ("approvalDigest", "bad"), ("inputs.0.revision", None),
            ("steps.0.output", None), ("steps.0.iteration", 0), ("receipts.0.resultDigest", None),
            ("receipts.0.kind", "execute"), ("receipts.0.external", not run["receipts"][0]["external"]),
            ("toolBindings.0.version", 2)
        ])
        evidence = next(a for a in value["artifacts"] if a["record"]["kind"] == "artifact")
        self.mutations(self.definition("Artifact"), evidence, [
            ("record.author", "unknown"), ("record.schema", 2), ("record.space", "restricted"),
            ("record.content.fields.facts", "verified"), ("record.content.payload", None),
            ("record.content.fragments.0.anchor.text.utf16", -1), ("record.content.original", "file")
        ])

    def documents(self, value):
        self.bundle(value, "official document workflow")
        require({a.get("outputFormat") for a in value["agents"]} == {"json", "markdown"}, "Document modes changed")
        require(any(n.get("requireAllInputs") is True for n in value["workflows"][0]["nodes"]),
                "Expected an all-input dependency")
        self.mutations(self.root, value, [
            ("agents.0.profile.qwenNoThink", True), ("agents.0.verbatimEvidence", True),
            ("agents.0.jsonKeys", ["excerpt", "excerpt"]), ("agents.0.jsonKeys", ["9wrong"]),
            ("agents.0.jsonKeys", ["x" * 65]), ("agents.0.jsonKeys", [f"field{i}" for i in range(17)]),
            ("agents.1.jsonKeys", ["no_markdown_fields"]),
            ("agents.0.profile.responseFormat", "prompt"), ("agents.0.outputFormat", "text")
        ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path, nargs="?", help="Build a temporary source-only study with this CLI")
    parser.add_argument("--synthetic-run", type=Path, action="append", default=[],
                        help="A complete synthetic run produced by the acceptance drivers. Repeatable.")
    parser.add_argument("--require-jsonschema", action="store_true", help="Fail if the optional validator is absent")
    args = parser.parse_args()
    control, tool = schema("control"), schema("tool")
    try:
        from jsonschema import Draft202012Validator
    except ImportError:
        if args.require_jsonschema:
            parser.error("Install jsonschema >= 4.18 in a development environment")
        print(json.dumps({"localReferences": "ok", "draftValidation": "skipped", "reason": "jsonschema unavailable"}))
        return
    cases = Cases(Draft202012Validator, control, tool)
    cases.examples(load(ROOT / "Examples/Control/Study.json"), load(ROOT / "Examples/Toolbox/MatchLines/tool.json"))
    cases.documents(load(ROOT / "Examples/Control/Document.json"))
    cases.bundle(load(ROOT / "Examples/Control/ModelTool.json"), "model-requested tool")
    histories = 0
    if args.executable:
        from test_exchange_roundtrip import Lab
        with tempfile.TemporaryDirectory(prefix="lifeos-schema-") as temp:
            _, bundle = Lab(args.executable.resolve(strict=True), Path(temp)).study()
            cases.history(bundle)
            histories += 1
    for path in args.synthetic_run:
        verify_exchange.read(path)
        cases.history(load(path))
        histories += 1
    print(json.dumps({"draftValidation": "2020-12", "syntheticRuns": histories,
                      "accepted": cases.positive, "rejected": cases.negative}))


if __name__ == "__main__":
    main()
