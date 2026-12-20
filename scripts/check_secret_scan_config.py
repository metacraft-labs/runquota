"""Refuse a commit that would weaken or silently disable the secret scan.

detect-secrets loads its detectors from .secrets.baseline. If the baseline
names a plugin file that is missing, it disables every detector and exits 0;
and a line exclusion, an inline allowlist or a verification policy recorded
in the baseline applies to every file. This hook always runs and checks:

  * scripts/detect_secrets_github_pat.py exists, is tracked, and detects
    github_pat_ tokens;
  * .secrets.baseline is in the format of VERSION (the pinned detect-secrets;
    detect-secrets rewrites an older baseline with whatever entry is running),
    declares exactly PLUGINS (every default detector with
    its default settings, plus the github_pat_ plugin) and no filter outside
    FILTERS (detect-secrets' heuristic filters): no line, file or secret
    exclusion, no inline allowlist, no verification policy;
  * .pre-commit-config.yaml has one main detect-secrets entry, which uses the
    baseline, and one entry for .pre-commit-config.yaml itself, which uses no
    baseline (so it can never write its line exclusion into it) and loads the
    plugin and disables the inline allowlist on its command line; both pass
    --no-verify.

This hook cannot protect its own entry: a commit that removes or narrows
secret-scan-config also stops it from running. That half is left to review
of changes to scripts/ and .pre-commit-config.yaml.

Change PLUGINS or FILTERS only together with the baseline, in a reviewed
commit.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

PLUGIN_FILE = "scripts/detect_secrets_github_pat.py"
PLUGIN_PATTERN = "github_pat_[0-9A-Za-z_]{80,}"
BASELINE = ".secrets.baseline"
VERSION = "1.5.0"
CONFIG = ".pre-commit-config.yaml"
CONFIG_FILES = r"^\.pre-commit-config\.yaml$"
ALLOWLIST_FILTER = "detect_secrets.filters.allowlist.is_line_allowlisted"

PLUGINS = [
    {"name": "ArtifactoryDetector"},
    {"name": "AWSKeyDetector"},
    {"name": "AzureStorageKeyDetector"},
    {"name": "Base64HighEntropyString", "limit": 4.5},
    {"name": "BasicAuthDetector"},
    {"name": "CloudantDetector"},
    {"name": "DiscordBotTokenDetector"},
    {"name": "GitHubFineGrainedTokenDetector", "path": "file://" + PLUGIN_FILE},
    {"name": "GitHubTokenDetector"},
    {"name": "GitLabTokenDetector"},
    {"name": "HexHighEntropyString", "limit": 3.0},
    {"name": "IbmCloudIamDetector"},
    {"name": "IbmCosHmacDetector"},
    {"name": "IPPublicDetector"},
    {"name": "JwtTokenDetector"},
    {"name": "KeywordDetector", "keyword_exclude": ""},
    {"name": "MailchimpDetector"},
    {"name": "NpmDetector"},
    {"name": "OpenAIDetector"},
    {"name": "PrivateKeyDetector"},
    {"name": "PypiTokenDetector"},
    {"name": "SendGridDetector"},
    {"name": "SlackDetector"},
    {"name": "SoftlayerDetector"},
    {"name": "SquareOAuthDetector"},
    {"name": "StripeDetector"},
    {"name": "TelegramBotTokenDetector"},
    {"name": "TwilioKeyDetector"},
]

FILTERS = [
    "detect_secrets.filters.heuristic.is_indirect_reference",
    "detect_secrets.filters.heuristic.is_likely_id_string",
    "detect_secrets.filters.heuristic.is_lock_file",
    "detect_secrets.filters.heuristic.is_not_alphanumeric_string",
    "detect_secrets.filters.heuristic.is_potential_uuid",
    "detect_secrets.filters.heuristic.is_prefixed_with_dollar_sign",
    "detect_secrets.filters.heuristic.is_sequential_string",
    "detect_secrets.filters.heuristic.is_swagger_file",
    "detect_secrets.filters.heuristic.is_templated_secret",
]


def tracked(path: str) -> bool:
    out = subprocess.run(
        ["git", "ls-files", "--cached", "--", path], capture_output=True, text=True, check=True
    ).stdout
    return out.strip() == path


def detect_secrets_entries(config: str) -> list[list[str]]:
    """The lines of each 'id: detect-secrets' hook entry, comments removed."""
    lines = []
    for line in config.splitlines():
        if line.lstrip().startswith("#"):
            continue
        if not re.search(r"['\"]", line):
            line = re.sub(r"\s+#.*$", "", line)
        lines.append(line.rstrip())
    entries, current = [], None
    for line in lines:
        if re.match(r"^\s*- (id|repo):", line):
            if current is not None:
                entries.append(current)
            current = [line] if re.fullmatch(r"\s*- id:\s*detect-secrets", line) else None
        elif current is not None:
            current.append(line)
    if current is not None:
        entries.append(current)
    return entries


def tokens(entry: list[str]) -> list[str]:
    """Every scalar in the entry, unquoted: keys, values and list items."""
    out = []
    for line in entry:
        for t in re.findall(r"'[^']*'|\"[^\"]*\"|[^\s\[\],:]+(?::(?!\s|$)[^\s\[\],]*)*", line):
            out.append(t[1:-1] if t[:1] in "'\"" else t)
    return out


def files_value(entry: list[str]) -> str | None:
    for line in entry:
        m = re.fullmatch(r"\s*files:\s*(.+)", line)
        if m:
            v = m.group(1).strip()
            return v[1:-1] if v[:1] in "'\"" and v[-1:] == v[:1] else v
    return None


def problems() -> list[str]:
    bad = []
    if not (os.path.isfile(PLUGIN_FILE) and tracked(PLUGIN_FILE)):
        bad.append(f"{PLUGIN_FILE} is missing or untracked: detect-secrets would disable every detector")
    elif PLUGIN_PATTERN not in open(PLUGIN_FILE, encoding="utf-8").read():
        bad.append(f"{PLUGIN_FILE} no longer detects github_pat_ tokens")
    try:
        base = json.load(open(BASELINE, encoding="utf-8"))
    except (OSError, ValueError) as e:
        return bad + [f"{BASELINE} is unreadable: {e}"]
    if base.get("version") != VERSION:
        bad.append(f"{BASELINE}: version {base.get('version')!r}, expected {VERSION!r} (the pinned detect-secrets)")
    if base.get("plugins_used") != PLUGINS:
        bad.append(f"{BASELINE}: plugins_used differs from the reviewed detector set")
    extra = [
        f.get("path") for f in base.get("filters_used", []) if f.get("path") not in FILTERS or set(f) != {"path"}
    ]
    if extra:
        bad.append(f"{BASELINE}: filter(s) not allowed (an exclusion, the allowlist, or a verification policy): {extra}")
    try:
        config = open(CONFIG, encoding="utf-8").read()
    except OSError as e:
        return bad + [f"{CONFIG} is unreadable: {e}"]
    entries = detect_secrets_entries(config)
    pins = [e for e in entries if files_value(e) == CONFIG_FILES]
    main = [e for e in entries if files_value(e) != CONFIG_FILES]
    if len(main) != 1 or len(pins) != 1:
        bad.append(
            f"{CONFIG}: expected one main detect-secrets entry and one for {CONFIG}, "
            f"found {len(main)} and {len(pins)}"
        )
    for e in entries:
        if "--no-verify" not in tokens(e):
            bad.append(f"{CONFIG}: a detect-secrets entry lacks --no-verify")
    for e in main:
        t = tokens(e)
        if "--baseline" not in t or BASELINE not in t:
            bad.append(f"{CONFIG}: the main detect-secrets entry does not use {BASELINE}")
    for e in pins:
        t = tokens(e)
        if "--baseline" in t or BASELINE in t:
            bad.append(f"{CONFIG}: the {CONFIG} entry must not use a baseline: it would write its line exclusion into it")
        if "--plugin" not in t or PLUGIN_FILE not in t:
            bad.append(f"{CONFIG}: the {CONFIG} entry does not load {PLUGIN_FILE}")
        if "--disable-filter" not in t or ALLOWLIST_FILTER not in t:
            bad.append(f"{CONFIG}: the {CONFIG} entry does not disable the inline allowlist")
    return bad


def main() -> int:
    bad = problems()
    for b in bad:
        print(b, file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
