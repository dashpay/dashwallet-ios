#!/usr/bin/env python3
"""Fail when a shielded spend in the app does not run through the sync owner's spend gate.

Every SDK call that spends shielded notes (the methods in SPEND_CALL) must run inside a
`runShieldedSpend` block (identity-shielded AC-17): before the call the sync owner refuses a
held source and marks it held, and after the spend returns or throws it hears the outcome, so
the balances it touched are held, read again and released by a sync on every path. No file is
exempt, the transfer coordinator included.

Scans the Swift files under DashWallet/Sources for calls of the spend methods
below. Prints `<file>:<line>: <method> outside runShieldedSpend`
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
# Every public SwiftDashSDK method that spends shielded notes at the SDK pin (`.platform-ref`, checked at platform
# e432ee2c33, packages/swift-sdk/Sources/SwiftDashSDK/PlatformWallet): the transfers out of the pool, the identity
# funding from it, the shielded tip, the private contact requests and documents paid from it, and the
# token pool spends.
SPEND_CALL = re.compile(
    r"\.(shieldedUnshield|shieldedWithdraw|shieldedTransfer|shieldedIdentityCreateFromPool|"
    r"shieldedIdentityTopUpFromPool|sendShieldedTip|sendPrivateContactRequest|acceptPrivateContactRequest|"
    r"acceptContactRequestReplyingInKind|"
    r"createPrivateDocumentEntry|shieldedTokenTransfer|shieldedTokenUnshield|shieldedTokenPurchaseFromPool)\s*\("
)
REPORTING = re.compile(r"\brunShieldedSpend\b")
# The adapter that implements `ShieldedSpendSDK` over the SDK: its methods carry the spend methods' names, so every
# call of them is itself checked here; its body is where the SDK call is made for them.
ADAPTER = re.compile(r"\bclass\s+\w+\s*:\s*ShieldedSpendSDK\s*\{")
ALLOWED_FILES: set = set()


def adapter_spans(code):
    """The body of each class that implements `ShieldedSpendSDK`."""
    for match in ADAPTER.finditer(code):
        yield match.start(), matching(code, match.end() - 1)


def reporting_spans(code):
    """Each `runShieldedSpend` call: its argument list, if any, and its closure."""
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
            spans = list(reporting_spans(code)) + list(adapter_spans(code))
            for match in SPEND_CALL.finditer(code):
                if any(start <= match.start() < end for start, end in spans):
                    continue
                line = code.count("\n", 0, match.start()) + 1
                yield "%s:%d: %s outside runShieldedSpend" % (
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
