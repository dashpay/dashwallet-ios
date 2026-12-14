# 0076 — Feed the existing .strings and .stringsdict resources from the Catalog

- **Status:** Accepted
- **Date:** 2026-11-26
- **Deciders:** Roman Chornyi (owner), recorded with Claude during `design`

## Context

Since the String Catalog move the main app's texts live in one Catalog (`DashWallet/Localizable.xcstrings`), while the translation service still holds them in the two resources the old per-locale lists fed: `app-localizable-strings` (Apple `.strings`, 2,686 source keys) and `app-localizable-strings-dict` (Apple `.stringsdict`, 62 keys). All of the Translators' work, about 3,000 Service translations across the 21 shipped locales, is attached to those two resources. The service also offers a resource type in the Catalog's own format, but documents it only partly (an upload takes every language in the file; plural variants are reordered and collapsed on download; language mapping, merge-versus-overwrite on pull and carry-over from existing resources are not documented), and no sandbox project exists to try it.

## Decision drivers

- AC-12: every text whose English source is unchanged keeps its existing translations on the service; keeping their review state is preferred (owner, 2026-11-25).
- AC-04, AC-16: counted phrases keep every plural form a locale's rules need, in both directions.
- AC-07 and the owner's ground rule: only English source texts ever leave the repository.
- No sandbox: the design may rely only on behaviour already shown on the real project — the 2026-11-18 source push into these two resources matched the app's keys 2,686/2,686 and 62/62.

## Considered options

1. **Keep the two existing resources and convert the Catalog both ways** — the push writes the Catalog's English as `en.lproj/Localizable.strings` + `Localizable.stringsdict`; the pull reads each locale's pair back into Catalog entries.
2. **Create a new String Catalog resource** — push and pull the Catalog's format directly; the new resource starts empty and receives earlier work only through the service's translation memory.

## Decision outcome

**Chosen:** option 1 — the routine keeps feeding `app-localizable-strings` and `app-localizable-strings-dict`, converting the Catalog to and from the Apple list formats. It is the only option that meets AC-12 by construction (translations and their review state stay attached to unchanged keys) and it relies only on behaviour the 2026-11-18 push already showed, where option 2 would rest on undocumented behaviour that cannot be tried without a sandbox.

The converter's rules:
- An entry whose English has plural variations or substitutions (49 + 13 today) goes to the `.stringsdict` resource; every other entry goes to `.strings`, with the Catalog's developer comment before it where it has one (`*/` and characters a list cannot hold spelled harmlessly; a `.stringsdict` carries no comment, and the push compares texts only). The key is the Catalog key.
- A counted phrase whose English has plural variations is written with the format `%#@<variable>@` and the whole sentence in each plural form — the shape the service parses correctly since dashpay/dashwallet-ios#1451. One whose English has substitutions is written with its own format, the sentence around its variables included; whether the service lets Translators translate that sentence is not known, so the pull refuses a translation whose format still holds the English words.
- On the way back, a locale's `.stringsdict` entry becomes the Catalog's plural variations (or substitutions) for that locale; which plural forms a locale needs comes from its plural rules, never from what the service sent (AC-04, AC-16); a `zero` form the service sent is kept where CLDR defines that category and dropped elsewhere.

## Consequences

**Positive**
- Every Service translation, with its review state, stays where Translators left it, under an unchanged key (the old keys of Moved keys, the Unused texts and the plain copies of counted phrases leave with the first exact push, ADR-0078); the first push needs no translation-memory step.
- The push and pull formats are the ones the 2026-11-18 push and its backup already exercised.

**Negative**
- A converter in both directions is new code to maintain; a Catalog feature the Apple lists cannot express (device variations, nested substitutions) would need converter work before it can travel. None is used today.
- A text that moves between plain and counted (or the reverse) changes resource, so on the service it appears as a new text for Translators, and the first exact push removes its old copy with the translations.

**Neutral**
- Moving to a String Catalog resource later stays possible; its cost is the carry-over this option avoids now.

## Links

- Related ADR: [0088](0088-download-through-the-tx-client-and-upload-the-source-through-the-rest-api.md) (how the files travel)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
