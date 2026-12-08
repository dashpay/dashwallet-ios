#!/usr/bin/env python3
"""Fail when a shielded spend in the app does not tell the sync owner its outcome.

Every SDK call that spends shielded notes (the methods in SPEND_CALL) must run inside a
`reportingShieldedSpendOutcome` block (identity-shielded T91, T95): the block
tells the sync owner `shieldedSpendOutcome()` after the spend returns or throws,
so the balances it touched are held, read again and released by a sync on every
path. `ShieldedTransferCoordinator` is the one exception: its routes tell the
sync owner through `scheduleShieldedResync` on every outcome, which its own unit
tests check route by route.

Scans the Swift files under DashWallet/Sources for calls of the spend methods
below. Prints `<file>:<line>: <method> outside reportingShieldedSpendOutcome`
per call outside a block and exits 1 on any.
"""
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from check_identity_top_up_announced import matching  # noqa: E402
from check_no_old_swift_lookup import code_lines  # noqa: E402

SCANNED_DIR = os.path.join("DashWallet", "Sources")
# Every public SwiftDashSDK method that spends shielded notes at the SDK pin (platform 92103b70d4,
# packages/swift-sdk/Sources/SwiftDashSDK/PlatformWallet): the transfers out of the pool, the identity
# funding from it, the shielded tip, the private contact requests and documents paid from it, and the
# token pool spends.
SPEND_CALL = re.compile(
    r"\.(shieldedUnshield|shieldedWithdraw|shieldedTransfer|shieldedIdentityCreateFromPool|"
    r"shieldedIdentityTopUpFromPool|sendShieldedTip|sendPrivateContactRequest|acceptPrivateContactRequest|"
    r"createPrivateDocumentEntry|shieldedTokenTransfer|shieldedTokenUnshield|shieldedTokenPurchaseFromPool)\s*\("
)
REPORTING = re.compile(r"\breportingShieldedSpendOutcome\b")
ALLOWED_FILES = {"ShieldedTransferCoordinator.swift"}


def reporting_spans(code):
    """Each `reportingShieldedSpendOutcome` call: its argument list, if any, and its closure."""
    for match in REPORTING.finditer(code):
        end = match.end()
        rest = re.match(r"\s*\(", code[end:])
        if rest:
            end = matching(code, end + rest.end() - 1)
        rest = re.match(r"\s*\{", code[end:])
        if rest:
            end = matching(code, end + rest.end() - 1)
        yield match.start(), end


def violations(root):
    base = os.path.join(root, SCANNED_DIR)
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames.sort()
        for name in sorted(filenames):
            if not name.endswith(".swift") or name in ALLOWED_FILES:
                continue
            path = os.path.join(dirpath, name)
            with open(path, encoding="utf-8") as f:
                lines = list(code_lines(f.read()))
            code = "\n".join(line for _, line in lines)
            spans = list(reporting_spans(code))
            for match in SPEND_CALL.finditer(code):
                if any(start <= match.start() < end for start, end in spans):
                    continue
                line = code.count("\n", 0, match.start()) + 1
                yield "%s:%d: %s outside reportingShieldedSpendOutcome" % (
                    os.path.relpath(path, root), line, match.group(1))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    found = list(violations(parser.parse_args().root))
    for v in found:
        print(v)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
