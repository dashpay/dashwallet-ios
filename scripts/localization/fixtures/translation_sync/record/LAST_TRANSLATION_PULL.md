# Last translation pull

Written by `python3 scripts/localization/translation_sync.py pull`; see TRANSLATION_SYNC.md.
Commit it together with DashWallet/Localizable.xcstrings and DashWalletTests/Localization/BaselinePluralForms.json.

## Counts per locale

| locale | added | replaced | same | kept | refused |
|---|---|---|---|---|---|
| de | 2 | 0 | 1 | 0 | 1 |
| uk | 0 | 1 | 0 | 2 | 2 |

## Refused

```
REFUSED locale=de key="Sample %d items" reason=placeholder-mismatch detail="argument 1 is text/object, English has whole number"
REFUSED locale=uk key="Sample button" reason=english-changed
REFUSED locale=uk key="Sample moved title" service_key="Sample old title" reason=plural-form-missing detail="missing few"
```

## Replaced

```
REPLACED locale=uk key="Sample title" old="Старий заголовок" new="Новий заголовок"
```

## Added

```
ADDED locale=de key="Sample %lld words" old={"one":"%lld word","other":"%lld words"} new={"one":"%lld Wort","other":"%lld Wörter"}
ADDED locale=de key="Sample moved title" service_key="Sample old title" old="" new="Line \"one\"\nLine two"
```

## English differences

```
ENGLISH key="Sample button" catalog="Continue" service="Next"
ENGLISH key="Sample moved title" service_key="Sample old title" catalog="Moved title" service="Old moved title"
```

## Locales not shared

```
SERVICE-ONLY xx_XX
CATALOG-ONLY zh-Hans
CATALOG-ONLY zh-Hant-TW
```

## Pending re-translation

```
```

## English seen

```
```

## Plural fixture

```
FIXTURE sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
```
