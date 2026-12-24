#!/usr/bin/env python3
"""Regenerate docs/contracts/quota-naming-v1.json from the Swift sources.

The quota axis names — L1 company, L2 SubProvider, L3 group — decide how every
surface in both clients arranges providers, and AGENTS.md § 7.1 makes getting
them identical a behavioural rule rather than a nicety. They live in several
places here, so this reads them rather than restating them: L1, L2 and the
bucket overrides come from docs/contracts/provider-catalog-v1.json (serialised
from the typed ProviderCatalog by ProviderCatalogContractTests; this script
only validates and renders it), L3 from three Swift files.

Run after regenerating provider-catalog-v1.json, or after changing the
group-label table in MiniWindowGroupLabelCatalog, the grouping rules in
MenuBarQuotaGrouping, or the window suffixes in QuotaFieldRegistry. A test
fails if the file drifts.
"""
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent


def read(relative: str) -> str:
    return (ROOT / relative).read_text()


def slice_between(text: str, start: str, end: str) -> str:
    begin = text.index(start)
    return text[begin : text.index(end, begin)]


def provider_catalog() -> dict:
    """The generated catalogue, checked before anything is read from it.

    provider-catalog-v1.json is serialised from the typed Swift catalogue by
    ProviderCatalogContractTests; this only validates the parts it renders.
    """
    catalog = json.loads(read("docs/contracts/provider-catalog-v1.json"))
    if catalog.get("schema") != "provider-catalog-v1":
        raise SystemExit("provider-catalog-v1.json has an unexpected schema")
    if not str(catalog.get("schemaVersion", "")).startswith("1."):
        raise SystemExit("provider-catalog-v1.json has an unexpected schemaVersion")
    companies = {entry["id"] for entry in catalog["companies"]}
    whole = []
    for sub in catalog["subProviders"]:
        if sub["companyID"] not in companies:
            raise SystemExit(f"{sub['id']} names an unknown company")
        whole += [s["tool"] for s in sub["quotaSources"] if s["buckets"]["kind"] != "only"]
    if len(whole) != len(set(whole)):
        raise SystemExit("a tool has more than one whole-tool source")
    return catalog


def sources(catalog: dict):
    """Every (SubProvider, quota source) pair, in catalogue order."""
    for sub in catalog["subProviders"]:
        for source in sub["quotaSources"]:
            yield sub, source


def hierarchy(catalog: dict) -> dict:
    """L1 company and L2 SubProvider for every quota tool as a whole.

    The key is the tool's raw value — the wire key both clients use. A
    bucket-scoped source (Grok Bot) is an override below, not a hierarchy
    entry; `noQuotaHarness` has no source.
    """
    companies = {entry["id"]: entry["name"] for entry in catalog["companies"]}
    out = {
        source["tool"]: {"company": companies[sub["companyID"]], "subProvider": sub["name"]}
        for sub, source in sources(catalog)
        if source["buckets"]["kind"] != "only"
    }
    if not out:
        raise SystemExit("provider-catalog-v1.json has no whole-tool sources")
    return out


def bucket_overrides(catalog: dict) -> list:
    """(SubProvider, source, bucket) for buckets an `only` selector claims."""
    return [
        (sub, source, bucket)
        for sub, source in sources(catalog)
        if source["buckets"]["kind"] == "only"
        for bucket in source["buckets"]["ids"]
    ]


def group_labels() -> dict:
    """The short label each L3 group shows, e.g. codex.spark -> "Spark"."""
    source = read("Sources/VibeBarApp/Views/MiniWindowGroupLabelCatalog.swift")
    catalog = slice_between(source, "static let all:", "static func defaultLabel")
    return {
        key: label
        for key, _title, label in re.findall(
            r'\.init\(id: "([^"]+)", title: "([^"]*)", defaultLabel: "([^"]*)"\)', catalog
        )
    }


def group_key_rules() -> dict:
    """How a bucket id becomes an L3 group key, in the order native applies."""
    # The rules themselves live in Core so the menu bar's group merge can be
    # tested without AppKit; the App-side catalog only forwards to them.
    source = read("Sources/VibeBarCore/Models/MenuBarQuotaGrouping.swift")
    body = slice_between(source, "static func quotaGroupKey(", "static func namingGroupKey")

    exact = []
    # A case can list several buckets: `case "a", "b": return "key"`. Matching
    # only the single-bucket form silently dropped codex.spark, which is the
    # kind of omission a generator must fail on rather than quietly ship.
    for buckets, tool, key in re.findall(
        r'case ((?:"[^"]+"(?:, )?)+)(?: where tool == \.(\w+))?: return "([^"]+)"', body
    ):
        for bucket in re.findall(r'"([^"]+)"', buckets):
            entry = {"bucket": bucket, "key": key}
            if tool:
                entry["tool"] = tool
            exact.append(entry)

    contains = []
    current_tool = None
    for line in body.splitlines():
        tool_match = re.search(r"if tool == \.(\w+) \{", line)
        if tool_match:
            current_tool = tool_match.group(1)
            continue
        needle_match = re.search(r'if id\.contains\("([^"]+)"\) \{ return "([^"]+)" \}', line)
        if needle_match and current_tool:
            contains.append({
                "tool": current_tool,
                "contains": needle_match.group(1),
                "key": needle_match.group(2),
            })
            continue
        list_match = re.search(
            r'if \[([^\]]+)\]\.contains\(id\) \{', line)
        if list_match and current_tool:
            buckets = re.findall(r'"([^"]+)"', list_match.group(1))
            contains.append({"tool": current_tool, "anyOf": buckets, "key": None})
    # The multi-bucket `anyOf` branches return on the following line.
    keys = re.findall(r'\]\.contains\(id\)\s*\{\s*return\s*"([^"]+)"', body, re.S)
    pending = [rule for rule in contains if rule["key"] is None]
    for rule, key in zip(pending, keys):
        rule["key"] = key

    defaults = dict(
        re.findall(r'case \.(\w+): return "([^"]+)"',
                   slice_between(source, "static func namingGroupKey", "static func allModelsGroupKey"))
    )

    # Which buckets go through the rules at all. The rest take their tool's
    # default group, and a second implementation cannot infer the difference:
    # Codex's plain Weekly is "All", but its Spark buckets are their own group.
    branch = slice_between(
        read("Sources/VibeBarCore/Models/MenuBarQuotaGrouping.swift"),
        "static func isBranchStyleField",
        "\n    }",
    )
    always = re.findall(r"if field\.tool == \.(\w+) \{\s*\n\s*return true", branch)
    listed = re.findall(r'"([\w]+)"', branch[branch.index("switch field.bucketId"):])
    if not always or not listed:
        raise SystemExit("the branch-style rule did not parse")

    suffixes = re.findall(
        r'"(_[a-z_]+)"',
        slice_between(read("Sources/VibeBarCore/Models/QuotaFieldRegistry.swift"),
                      "static func bucketGroupStem", "return stem.isEmpty"),
    )
    rules = {
        "exact": exact,
        "contains": contains,
        "defaultGroup": defaults,
        "stemSuffixes": [s for s in suffixes if s != "_window"],
        "branchStyle": {
            "alwaysTools": always,
            "buckets": listed,
            "discoveredNeedGroupTitle": True,
        },
    }
    # Every group key the Swift switch can return must have made it into one of
    # the rule lists. A regex that stops matching is otherwise indistinguishable
    # from a rule that was deleted.
    returned = set(re.findall(r'return "([\w.+-]+)"', body))
    captured = {rule["key"] for rule in exact} | {rule["key"] for rule in contains}
    missing = returned - captured
    if missing:
        raise SystemExit(f"groupKey rules not captured: {sorted(missing)}")
    if any(rule["key"] is None for rule in contains):
        raise SystemExit("a multi-bucket rule did not find its key")
    return rules


def main() -> None:
    catalog = provider_catalog()
    tools = hierarchy(catalog)
    scoped = bucket_overrides(catalog)
    document = {
        "schema": "quota-naming-v1",
        "note": (
            "The quota axis: L1 company, L2 SubProvider, L3 group. Generated by "
            "Scripts/generate_quota_naming_contract.py from provider-catalog-v1.json "
            "(companies and SubProviders), MenuBarQuotaGrouping.swift, "
            "MiniWindowGroupLabelCatalog.swift and QuotaFieldRegistry.swift. "
            "Usage-axis names (harnesses) are a different axis and never mix "
            "with these in one list."
        ),
        "hierarchy": tools,
        "retiredQuotaProviders": catalog.get("retiredQuotaProviders", []),
        "subProviderOverrides": [
            {"tool": source["tool"], "bucket": bucket, "subProvider": sub["name"]}
            for sub, source, bucket in scoped
        ],
        "ungrouped": [
            {"tool": source["tool"], "bucket": bucket,
             "why": "sits directly under its SubProvider, with no L3 group"}
            for sub, source, bucket in scoped if source["grouping"] == "ungrouped"
        ],
        "groupLabels": group_labels(),
        "groupKey": group_key_rules(),
        "fallback": (
            "A bucket no rule names takes the key '<tool>.<stem>', where the stem "
            "is the bucket id with one stemSuffix removed, and shows the bucket's "
            "own groupTitle as its label."
        ),
        "groupKeyOrder": (
            "Cursor first: grok_bot_weekly is ungrouped, its other buckets go "
            "through the rules. Then branchStyle decides whether a bucket is its "
            "own L3 group at all — alwaysTools always are, a bucket in "
            "branchStyle.buckets is, and a bucket discovered at runtime is "
            "exactly when it carried a groupTitle. Everything else takes its "
            "tool's defaultGroup, and has none if the tool is not listed there. "
            "Only a branch-style bucket reaches exact, then contains in order, "
            "then the fallback."
        ),
    }
    path = ROOT / "docs/contracts/quota-naming-v1.json"
    path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
    print(f"{path.name}: {len(tools)} tools, {len(document['groupLabels'])} group labels, "
          f"{len(document['groupKey']['exact'])} exact + {len(document['groupKey']['contains'])} pattern rules")


if __name__ == "__main__":
    main()
