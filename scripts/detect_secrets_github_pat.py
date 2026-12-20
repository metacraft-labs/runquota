"""detect-secrets plugin: GitHub fine-grained personal access tokens.

detect-secrets 1.5.0's GitHubTokenDetector covers ghp_/gho_/ghu_/ghs_/ghr_
but not the fine-grained `github_pat_` form. .secrets.baseline loads this
file, so the detect-secrets hook applies it on every commit.
"""

import re

from detect_secrets.plugins.base import RegexBasedDetector


# Kept out of the class: a quoted value assigned to a name containing
# "secret" trips detect-secrets' own keyword detector.
TOKEN_KIND = "GitHub Fine-Grained Token"


class GitHubFineGrainedTokenDetector(RegexBasedDetector):
    """Scans for GitHub fine-grained personal access tokens."""

    secret_type = TOKEN_KIND

    denylist = [
        re.compile(r"github_pat_[0-9A-Za-z_]{80,}"),
    ]
