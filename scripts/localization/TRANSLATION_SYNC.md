# Translation sync

> **ADRs:** [ADR-0076](../../docs/adr/0076-feed-the-existing-strings-and-stringsdict-resources-from-the-catalog.md), [ADR-0077](../../docs/adr/0077-take-the-wording-checks-reference-from-the-catalog-of-the-last-translation-pull.md), [ADR-0078](../../docs/adr/0078-never-remove-a-key-in-a-source-push.md), [ADR-0090](../../docs/adr/0090-download-through-the-tx-client-and-upload-through-the-rest-api-with-the-credentials-read-once-per-run.md) · **Feature:** [Translation sync of the String Catalog](../../docs/features/translation-sync/README.md)

`translation_sync.py` moves the main app's texts between the String Catalog
(`DashWallet/Localizable.xcstrings`) and the translation service (Transifex project
`dash-mobile-wallets`). A Developer runs it by hand before a release; CI never contacts the service.
Only English source texts, with the developer comments of the plain ones in use, ever leave the repository. This file fixes the commands, exit codes, errors,
reports and the pull record; the tests assert against it.

## 1. Invocation

```
python3 scripts/localization/translation_sync.py pull
python3 scripts/localization/translation_sync.py push
python3 scripts/localization/translation_sync.py -h | --help
```

Runs on macOS from any folder of the repository checkout, with `python3` (standard library only),
`xcrun xcstringstool`, `swift` and the Transifex client `tx` on `PATH`, and the Developer's own
`~/.transifexrc`. The project and the two resources (`app-localizable-strings`,
`app-localizable-strings-dict`) are fixed in the script; the repository's `.tx/config` is neither read
nor changed and keeps only the Watch and App Store resources (ADR-0090). Each run works in a fresh
throwaway folder outside the repository, whose `.tx/config` holds no token, and deletes it at the end,
also on exit 2; only the saved old bytes of a stopped pull may stay (§5, `translation-sync-before-pull-…`). `tx` runs with its input closed, so without a token it cannot ask for one: the run stops with
`tx has no token for https://www.transifex.com or https://app.transifex.com in ~/.transifexrc`. A `tx` call that takes longer than
15 minutes is stopped and counts as failed. The script runs `tx` by the absolute path found on `PATH`, and
passes `--silent` to every `pull`: `tx` writing to a pipe cuts each line about a resource to 78 characters, the
line that names a missing resource among them; `--silent` keeps those lines whole.

`tx` downloads; the push uploads the English source itself, through the service's REST API
(`resource_strings_async_uploads`), with `keep_translations` set and edited texts kept, because `tx` 1.6.17 retries
an upload with the file already read and sends an empty file
([transifex/cli#266](https://github.com/transifex/cli/issues/266), not fixed in any release), which drops that
resource's translations. The upload reads the token `tx` reads (`TX_TOKEN`, else the `token` of the
`~/.transifexrc` section `https://www.transifex.com`, else of `https://app.transifex.com`, the name `tx` 1.6 writes;
without a token in either, the first of the two that exists) and that section's `rest_hostname`, which `tx` needs
too (`https://rest.api.transifex.com` only when neither section exists). Each run reads `~/.transifexrc` once and
names that section's host in its `tx` configuration, so every download and the upload ask the same service. Each `tx`
call still reads the file itself, so an edit made during a run can reach the call running then; the run checks the file
after each download and right before the upload, and stops when it changed: before the upload, a pull has written
nothing and a push has sent nothing; in the read-back after the upload, the upload has already reached the service and
the stop is that read-back's (§5). The upload prints and stores neither value, sends the token only to an
`https` host (`http` only on the loopback, as the tests serve), and follows no redirect. `TX_HOSTNAME` is refused: `tx`
would read it and the upload would not. It sends the whole file on
every attempt: a submission the service answers busy or unavailable (429, 502, 503, 504) is sent again, at most 5
times, after the wait the service asks for. Each resource's upload, with its status checks, may take 15 minutes.
Once an upload may have reached the service, every stop of the push names the backup to check the translations
against, and a later push stops before it sends anything while a resource still holds fewer than half of the
upload set's keys (§5).

## 2. The routine before a release

1. **Update the branch**: `git fetch origin`, and work on a fresh branch from `origin/develop`, with the Catalog,
   the pull record and the plural fixture as they are at `HEAD` (`git status`): `pull` stops otherwise, and so does `push` for the Catalog (§5).
2. **Back up the service**: `python3 scripts/localization/backup_service.py` from the checkout; step 6 repeats this
   immediately before the push. It downloads into a new folder of `~/dash-translation-backups/` (a link to another
   volume works) the English source and both lists of every locale, `en.lproj` the source, each list in the mode that
   leaves an untranslated text or plural form empty instead of the English: `onlytranslated` for
   `Localizable.strings`, `translator` for `Localizable.stringsdict`, whose `onlytranslated` export brings the English
   text in its place. `tx` can exit 0 without writing a file, so it then checks the new folder: both English files,
   and both lists in every locale folder, in every language the service's project lists (read through its REST API
   before the downloads, so a locale added there since is expected too) and in every locale of the last *complete*
   backup (the newest folder holding a `BACKUP_COMPLETE` file; a failed attempt never gets one, so a retry is checked
   against the same list), except a locale retired on purpose (below). It writes that file and prints
   `BACKUP COMPLETE: <folder>, <n> locales`, exit 0. On anything else (`BACKUP INCOMPLETE:` and the missing files, an
   `error:` line, exit 2) **stop the routine here**, run it again, and never pull or push on an incomplete backup.
   A backup folder or locale folder it cannot look into (no permission, an I/O error) stops it with an `error:` line:
   it is never read as a folder without `BACKUP_COMPLETE` or a locale that is not there. Only folders named like the
   backups it makes (`2026-12-07-143000`) count; any other entry of the folder, such as the system folders at the root
   of a volume, is left alone.
   A locale the app ships (`XCSTRINGS_LANGUAGES_TO_COMPILE` at `HEAD`) that the service does not list under the same
   code is no translation of the service's: the backup names it on a `LOCAL ONLY:` line, and the pull leaves its
   wording as it is in the Catalog. It stops before it reads the service when `TX_HOSTNAME` is set: `tx` would read
   it, and `pull` and `push` refuse it (§5). Its tests run it against the same fake `tx` and REST API as the routine's.

   A locale the service no longer offers is named as missing too, from the last complete backup. Only after checking
   on the service that the locale was removed there on purpose, add its code, one per line, to
   `~/dash-translation-backups/RETIRED_LOCALES`: the check then leaves out only that locale of the earlier backups, and
   keeps every other locale they hold. A complete backup that holds a retired locale again takes its code out of the
   file before it writes `BACKUP_COMPLETE`, so the locale is checked again from then on. Keep every `BACKUP_COMPLETE`
   file.

   Before the first real pull, look through that backup once: an untranslated text or plural form must be missing or
   empty, never the English; the pull reads an English one as a translation. Whether a key keeps its translations when its English changes can only be seen after a push: after the
   first one that changes the English of an existing key, repeat the backup and look (ADR-0090).
   Look also whether the service returns the sentence around the plural variable translated for the three phrases
   "Added %lld of %lld masternodes …", "The shared privacy pool …" and "Your device time is …" (ADR-0076), and after the
   pull judge their `format-in-english` rows: where the service never offers that sentence, they stay Local translations.
3. **`python3 scripts/localization/zero_loss_check.py --release`**, and judge its findings. Run it before the
   pull: a pull moves the check's reference, so a wording change no pull brought would be absorbed. A deliberate local
   change of a plural translation, merged into `develop`, makes the plural-form test red until a pull: `pull` then rewrites the record and the
   fixture, also when it takes nothing, and its pull request accepts the change.
4. **`pull`**, then review the pull record (§6.3) like any wording change.
5. **Commit** `DashWallet/Localizable.xcstrings`, `scripts/localization/LAST_TRANSLATION_PULL.md` and
   `DashWalletTests/Localization/BaselinePluralForms.json` together, in their own pull request. A rejected
   translation is fixed on the service; then run steps 3 and 4 again on a **fresh branch from `origin/develop`** and
   replace the old pull request: a second pull on top of the first would leave a record without the first one's changes.
   **Immediately before the merge, merge `origin/develop` into the branch (do not rebase it), run
   `zero_loss_check.py --release` again and judge its findings**: the branch's reference is still the pull's commit. The squash commit
   on `develop` becomes the reference next, so a plain text changed there while the pull request was open is not found after it.
6. **`push`**, after that pull request is merged, on an up-to-date `develop` (`git fetch origin`, then
   `git switch --detach origin/develop`). **Immediately before it, run the backup of step 2 again**: the push removes no
   key (ADR-0078), but it changes English texts, and work Translators did since the first backup is in neither that
   backup nor the Catalog.
   **Before every push, run steps 3 and 4 once more on a fresh branch from `origin/develop`**: the release check, then `pull`.
   When the pull changes none of its three files, push. When it changes one, steps 4 and 5 follow for it too (the review, a pull request of
   its own, the check before its merge), and then this step begins again. Until the push the service shows Translators the old English, and a
   translation saved then would look current after it (§6.3); and a translation made for an English that changed after the last pull would be held back.
   **One push at a time**: agree in the team channel who pushes, and start no push while another person's runs. Each
   resource's upload replaces its English whole; the push reads the source again right before the upload and stops
   when another push changed it, but a push landing in the seconds between that read and the upload is not seen, and
   its keys would be removed with their translations (ADR-0078). A push whose `error:` line ends with the hold (`… no restore and no edit
   in its editor (TRANSLATION_SYNC.md §5)`: an upload that *may or may not have reached the service*, a service *still
   processing another upload*, or any error the push did not expect once its upload began and before both uploads were applied), or that ended with neither
   `RESULT: DONE` nor an `error:` line (killed, crashed, its terminal or machine stopped), extends this hold to every change of the service's English source: until the service
   confirms that upload settled, nobody pushes, from that commit or another, restores the backup or edits the source in
   the service's editor (§5, "After an upload that may or may not have reached the service").
   A changed `.strings` comment costs no text its translations: on 2026-12-23 a one-key test resource on the service,
   uploaded as the push uploads, kept its translation, its review state and its string hash when only the comment
   changed, and showed the new comment as the string's Developer Notes (§11). **After the first push**, check that a sample of unchanged keys in several locales
   kept their translations and review state, `%d ATM(s) in %@`, `%d merchant(s) in %@` and `%ld used` among them.
   The Catalog must be the one at `HEAD`: an uncommitted edit of it survives that switch, and `push` stops on it.
   Never push from anywhere else. From a branch whose own pull is not in `develop` the push updates the English, and
   until the first pull is merged no other branch can then tell that a translation was made for the old English
   (§6.3); from a branch behind `develop` it sends older English, which the next push from `develop` puts right. The
   push lists every key the service holds that the Catalog does not send (`KEPT` lines, §7); removing the obsolete
   ones is a separate, manual step (§7.3). The pull compares each Service translation with
   the English the service holds now, before a push changes it. After an English change always pull first: otherwise
   a translation made for the new English before the next pull is held back (§6.3) until it is edited again.

## 3. Commands

| Command | Reads | Writes | Talks to the service |
|---|---|---|---|
| `pull` | Catalog, pull record, plural fixture and key map on disk and at `HEAD`, the shipped locales of the project file at `HEAD` | Catalog, pull record, plural fixture — each whose bytes change, all or none (§6.1 step 6) | downloads only: the English source, every locale of `Localizable.strings` with `--mode onlytranslated` and of `Localizable.stringsdict` with `--mode translator`, and the English source again |
| `push` | Catalog on disk and at `HEAD`, whether a commit at `HEAD` holds the pull record | nothing in the repository | downloads the English source, downloads it again right before the upload, uploads the English source of both resources, downloads it again |
| `backup_service.py` (§2 step 2) | the shipped locales of the project file at `HEAD`, `~/dash-translation-backups/` | a new backup folder there, `RETIRED_LOCALES` | reads the project's languages, downloads the English source and every locale of both resources |

The commands take no flag but `-h` / `--help`; anything else is a usage error (exit 2).

## 4. Exit codes

| Code | Meaning |
|---|---|
| `0` | Done. A pull published those of the Catalog, the pull record and the plural fixture whose bytes changed (§6.1 step 6), or found nothing new and left all three byte-identical. Refused translations are listed in the record, not failures. A push brought the service to the upload set. |
| `2` | Cannot run, or stopped. The reason is one line on stderr (§5) and no report is printed. A pull that exits 2 leaves the Catalog, the pull record and the plural fixture unchanged, except a file the stderr line names as not as it was before the pull, with the copy of its old bytes (§5), or as missing or to be checked. A push that exits 2 before its upload changed nothing on the service; one that exits 2 after it names what reached the service, and what may or may not have when an upload failed without a refusal, timed out, was interrupted or stopped on another error; then, and after a submission answered 409 (the service still processes another upload), until the service confirms that upload settled, nothing changes the service's English source, `push` from the same commit included (§5). |

There is no exit 1 (a Ctrl-C in a pull while nothing is being published ends the run with Python's own traceback; in a push before its upload, with `interrupted; nothing was sent`). A report or message that its stream cannot take (closed, a pipe nobody reads) is lost and changes no exit code; a character it cannot encode is written escaped. A key or text in a message, the report or the record shows a direction control (U+202A to U+202E, U+2066 to U+2069) as its `\u` escape, so the line keeps its order.

## 5. Errors

One line on stderr, `error: <message>`. No message carries a credential, a token, the `~/.transifexrc`
content or the service's own error text.

| Command | When | Message |
|---|---|---|
| all | a command other than `pull` / `push`, or another argument | `usage: python3 scripts/localization/translation_sync.py {pull,push}` |
| all | not inside a git checkout, or the Catalog is missing with no moved-aside file next to it | `not inside a dashwallet-ios checkout` |
| all | `tx`, `xcrun xcstringstool` or `swift` not found | `<tool> not found on PATH` |
| all | the service refuses the credentials, the project or a resource (a resource `tx` reports missing included) before anything reached it. With a token in both `~/.transifexrc` sections, the token of `https://www.transifex.com` is the one used; `tx` 1.6 writes `https://app.transifex.com`, so the `www` token is the older one: delete that stale section, or set `TX_TOKEN` | `the service refused access; nothing changed` |
| all | `~/.transifexrc` has no token in a section named `https://www.transifex.com` or `https://app.transifex.com` (the name `tx` 1.6 writes), and `TX_TOKEN` is not set; the service was not asked | `tx has no token for https://www.transifex.com or https://app.transifex.com in ~/.transifexrc; nothing changed` |
| all | `TX_HOSTNAME` is set: `tx` would read it and the push's upload would not, so the two could reach different services. Checked before any download | `TX_HOSTNAME is set; this routine reaches the service named in ~/.transifexrc only: unset it; nothing changed` |
| all | the Catalog, the pull record, the plural fixture or the key map (`pull`), or the Catalog (`push`), is not byte for byte the one at `HEAD`: an edit, a Debug build's sync, a removal of the record or the fixture, a pull not committed, staged changes included. Checked before any download; the next record would lose the earlier pull's list, a push would send uncommitted texts, and a key map of another version would pair a Moved key with another old key or with none | `not as at HEAD: <path>[, <path>…] (see git status and git diff HEAD); set your own edits aside or merge them into develop first, discard only what an earlier pull wrote, then run <command> again; nothing was written` (`push`: `nothing was sent`) |
| all | the Catalog, the pull record, the plural fixture or (`pull`) the key map is missing and a moved-aside file of an interrupted publication is next to it | `<aside file> was left by an interrupted publication of <path> and may hold its only copy; compare it with <path>, keep what is needed, delete it, then run again` |
| all | any other error reading or writing a local file (the Catalog or the key map cannot be parsed, the Catalog writer fails, a disk error), or any other error a step of the run raises (a Catalog of a shape it cannot read, a Catalog key or text that holds a NUL character, another control character than tab, newline and carriage return, U+FFFE or U+FFFF (`a noncharacter (U+FFFE or U+FFFF)`), or half of a surrogate pair, which push (English of the entries it sends) stops on before the upload and pull (the key and texts of every entry and locale) before the download with `ListsError: key "<key>": the key holds <what>` or `ListsError: key "<key>": a text holds <what>`, or a carriage return in a counted key or text, which an XML list would read back as a newline and both stop on with `ListsError: key "<key>": a counted key holds a carriage return` or `ListsError: key "<key>": a counted text holds a carriage return`, or a comment that holds a NUL character or half of a surrogate pair, which pull stops on with `ListsError: key "<key>": the comment holds <what>`, a tool the pull runs that fails) | `<error type>: <message>` (`push`, before its upload: `<error type>: <message>; nothing was sent`), `scripts/localization/zero_loss_key_map.json is missing` or `DashWallet.xcodeproj/project.pbxproj is missing at HEAD` (`pull`, before the download), or the message of a check the plural fixture builder shares with its own command (`baseline_plural_forms.py`) |
| `pull` | a download fails, or a locale, a resource or the English source is missing after `tx` returned | `these did not arrive: <resource>/<locale>, …; the Catalog is unchanged` |
| `pull` | the English source read after the translations differs from the one read before them (a push landed meanwhile): a translation would be checked against English it was not exported with | `the service's English source changed while the translations were read; the Catalog is unchanged; run pull again` |
| `pull` | a downloaded list cannot be read (text that is not valid, a malformed list, a key that appears twice in one list or one `.stringsdict` dictionary, whatever its values (`duplicate key "<key>"`), a `.strings` escape that is half of a surrogate pair, a `.stringsdict` whose root is not a dictionary, with a value or a key that is not text, or with dictionaries nested deeper than 8 levels under a key, or a key or text with a NUL character, which the Catalog compile refuses, or with another control character than tab, newline and carriage return, or U+FFFE or U+FFFF, which an XML list cannot hold, or, in a `.stringsdict`, a carriage return, which an XML list reads back as a newline: `key "<key>" holds <what>`, or `key "<key>" holds a key with <what>` for a key inside a counted phrase, where `<what>` is `a NUL character`, `a control character`, `a noncharacter (U+FFFE or U+FFFF)` or `a carriage return`) | `the service sent a list that cannot be read: <where>: <reason>; the Catalog is unchanged`, where `<where>` is the list, with its line for a `.strings` parse error |
| `pull` | the merge would change a Local translation without a Service translation in its place (a defect of the routine) | `the merge would lose Local translations (<locale>/<key>, …); nothing was written` |
| `pull` | the Catalog changed between the read at the start and the check under the folder lock | `the Catalog changed during the run; nothing was written, run pull again` (the record, the fixture or the key map: `<path> changed during the run; …`) |
| `pull` | a commit made during the run changed the shipped locales at `HEAD` (the plural fixture was built with the old list); checked directly before the publication and before the report that nothing is new | `the shipped locales in DashWallet.xcodeproj/project.pbxproj changed at HEAD during the run; nothing was written, run pull again` |
| `pull` | writing the three files fails or is interrupted part-way (Ctrl-C, SIGTERM or SIGHUP) | `<why>; nothing was written, run pull again`, or one of the lines of "A pull whose publication stops" below |
| `push` | the key or the English of an entry in use holds a direction embedding, override or isolate (U+202A to U+202E, U+2066 to U+2069), which the push's read-back refuses; checked before any download. LRM, RLM and ALM (U+200E, U+200F, U+061C) are sent | `key "<key>" holds U+<code>, a direction control (U+202A to U+202E, U+2066 to U+2069); nothing was sent`, or `the English of key "<key>" holds …` |
| all | `~/.transifexrc` no longer names the section, token or `rest_hostname` the run started with (edited, or replaced by `tx`, during the run); checked after each download and right before the upload (found during the read-back after the upload, it ends as that read-back below). This detects the edit, it does not prevent it: a download running at the time may have used the edited section. A pull has written nothing, a push has sent nothing, a backup's folder holds what was downloaded and stays without `BACKUP_COMPLETE` | `~/.transifexrc changed during the run; run again` |
| all | the token is not one word of printable ASCII, or `rest_hostname` is missing from the section or is not an `https` address without user, path or query (`http` only on the loopback); checked before any download. Neither value is shown | `the token or rest_hostname for https://www.transifex.com or https://app.transifex.com in ~/.transifexrc (or TX_TOKEN) cannot be used: the token must be one word of printable ASCII and rest_hostname an https address; nothing changed` |
| `push` | the service's English source cannot be downloaded or read before the upload (a failed call, or a list that cannot be read, as for `pull`, or one with a key or text that holds a direction embedding, override or isolate: `key "<key>" holds a direction control (U+202A to U+202E, U+2066 to U+2069)`) | `could not read the service's English source[ (<why>)]; nothing was sent`, where a `<why>` about a list starts with that list, `en.lproj/Localizable.strings` or `en.lproj/Localizable.stringsdict` |
| `push` | the service's English source holds fewer than half of the keys the upload set holds in a resource, and a pull record is at `HEAD` or the service holds a key in either resource: an earlier upload may have left it emptied (an upload by `tx`, transifex/cli#266, also in both resources in one run). Checked after the source is read, before anything is sent; a service that holds no key in either resource while no pull record is at `HEAD` was never pushed to, and its first push goes through. The check cannot tell an emptied resource from a source that grew to more than twice the service's keys, and stops both: if the resource in the service holds as many keys as its English file in the backup, and `git diff` of the Catalog since the last push shows the growth, the growth is real, and the routine has no way past the check; pushing that Catalog takes a reviewed change to `emptied` in `translation_sync.py` | `the service's English source holds fewer than half of the upload set's keys in <resource>[, <resource>]: an earlier upload may have sent an empty file (transifex/cli#266), which drops translations; restore the source and its translations in the service from the backup of TRANSLATION_SYNC.md §2 step 6 taken before that upload (~/dash-translation-backups/) before you run push again; if the service holds the keys of that backup, the source grew to more than twice the service's keys, which this check stops too (TRANSLATION_SYNC.md §5); nothing was sent` |
| `push` | Ctrl-C or another error the push did not expect, before the upload began | `interrupted; nothing was sent` or `<error type>: <message>; nothing was sent` |
| `push` | Ctrl-C or another error the push did not expect, once the upload began and before both uploads were applied, where no line below applies | `interrupted` or `<error type>: <message>`, then `; the upload may or may not have reached the service; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again; until the service confirms every job of that upload finished, …` as below |
| `push` | the upload folder holds a file other than `en.lproj/Localizable.strings` and `en.lproj/Localizable.stringsdict` | `the upload set carries locale <code>; nothing was sent` |
| `push` | the upload set's entry for a key lacks a plural variable the service holds for it (a renamed substitution, or a shape change): the service keys a plural's translations by its key and variable, so they would detach | `key "<key>": the upload drops the plural variable <name>[, <name>] the service holds for it, and the service keys a plural's translations by its key and variable: keep the name in the Catalog, or remove the key in the service's editor first (TRANSLATION_SYNC.md §7.3); nothing was sent` |
| `push` | the English source read again right before the upload differs from the read the upload set was built from: another push landed meanwhile, and the whole-resource upload would remove the keys it added | `the service's English source changed while this push prepared its upload (another push?); nothing was sent; run push again` |
| `push` | the service did not take the file of the first resource: it refused the submission (a client error other than access or 409, or busy on every attempt), or its check of the file failed; nothing of it applies | `the service did not take the file of <resource>; nothing changed` |
| `push` | the service answered the first resource's submission 409: it is still processing another upload of that resource, whose job may yet apply and replace it whole | `the service is still processing another upload of <resource> and did not take this one; nothing was sent; until the service confirms every job of that upload finished, change the service's English source in no way: no push, from this commit or another, no restore and no edit in its editor (TRANSLATION_SYNC.md §5)` |
| `push` | an upload that may have reached the service did not end as applied: its submission failed (a broken connection, a server error, unavailable on every attempt), it took longer than 15 minutes, its status could not be read once the service had accepted it (a refusal of access then included), or Ctrl-C or another error stopped it | `<cause>, so <resource> may or may not have reached the service; reached the service: <resource or none>[; did not reach it: <resource>]; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again; until the service confirms every job of that upload finished, change the service's English source in no way: no push, from this commit or another, no restore and no edit in its editor (TRANSLATION_SYNC.md §5)`, where `<cause>` is `the upload failed`, `the upload timed out`, `the upload's status could not be read`, `the upload stopped on an unexpected error (<error type>)` (any other error once its submission began), `an earlier attempt of the upload may have reached the service` (an attempt answered 502, 503 or 504 and a later one was refused, its file failed or it was applied: the earlier one may have queued a job that still applies) or `interrupted`, and `did not reach it` names a resource not yet submitted |
| `push` | one resource's upload was applied and the service refused access to the other's submission, did not take its file, or answered it 409 | `the service refused access to <resource>`, `the service did not take the file of <resource>` or `the service is still processing another upload of <resource> and did not take this one`, then `; reached the service: <resource>; did not reach it: <resource>; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again`, and after a 409 `; until the service confirms every job of that upload finished, …` as above |
| `push` | the upload went through, but the English source cannot be downloaded again or read (a failed call, a list that cannot be read, a disk error, `~/.transifexrc` changed during the run) | `the upload reached the service, but its English source could not be read back; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again` |
| `push` | Ctrl-C or another error stopped the run between two resources' uploads, or right after the last one, while no upload was under way | `interrupted` or `the upload stopped on an unexpected error (<error type>)`, then `; reached the service: <resource or none>[; did not reach it: <resource>]; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again` |
| `push` | both uploads were applied, and Ctrl-C or another error the push did not expect stopped the run (while the service is compared with the upload set or the report is written), where no other line applies | `the upload reached the service, but the push stopped (interrupted)` or `the upload reached the service, but the push stopped (<error type>: <message>)`, then `; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again` |
| `push` | the upload went through, and Ctrl-C stopped the run before the service was compared with the upload set | `the upload reached the service, but the run was interrupted before the service was checked against the upload set; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again` |
| `push` | the upload went through, and the service refused access when its English source was downloaded again | `the upload reached the service, but the service refused access when its English source was read back; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again` |
| `push` | after the upload, the service holds fewer than half of the keys the upload set holds in a resource, and the service then drops that resource's translations. A difference of single keys touches a few; an empty file leaves none | `the upload reached the service, but the service now holds fewer than half of the upload set's keys in <resource>[, <resource>], which drops translations; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again`, then one `DIFFER` line per key (§7.2) |
| `push` | after the upload, the service's English source differs from the upload set | `the upload reached the service, but the service differs from the upload set in <n> keys; check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 (~/dash-translation-backups/) before you run push again`, then one `DIFFER` line per key (§7.2) |
| `push` | a commit at `HEAD` holds the pull record but a shallow clone cut that commit off | `shallow clone, the last translation pull's commit cannot be found; fetch the full history` |

**After an upload that may or may not have reached the service**: a push whose `error:` line ends with this hold
(an upload that may or may not have reached the service, a submission the service did not take while it is *still
processing another upload* of the resource, or any error the push did not expect once its upload began and before
both uploads were applied, a Ctrl-C included), and a push that ended with neither `RESULT: DONE` nor an `error:` line (killed, crashed, its terminal or
machine stopped). Every other `error:` line says what reached the service, and needs no hold. The service may still hold a job
of that upload that has not applied yet; it replaces the resource whole when it does, and the push cannot see it (the
service names no job of a submission whose answer was lost). Until the service's support confirms that every job of
that upload has finished, nobody in the team changes the service's English source: no push, **from the same commit
included**, no restore from the backup, no edit or removal of a key in the service's editor. The older job would undo
any of them, and remove a restored or added key with its translations. A push from the same commit is no exception:
it reads the service's source again and keeps the keys only the service holds, so its upload differs from the earlier
one once that source changed. A backup that matches, or a push that ends with `RESULT: DONE`, is no such
confirmation: the older job can still apply after it. Comparing the service with the backup only reads, and may run
meanwhile. Once the service confirms, compare again, restore from the backup if needed, then go on from §2 step 3. If
the service cannot confirm it, change nothing; raise it in the team channel and decide there.

**Restoring from the backup.** Never while the hold above is open. Upload the backup's files in the service's web editor, one resource at a time: the
English source first (`en.lproj/…`), then each locale's list as that locale's translation. Never run `tx push` in the
backup folder, although it holds a `.tx/config`: `tx` 1.6.17 can send an empty file on a retry (transifex/cli#266),
the damage the restore is meant to undo. Then run `pull` and `push` again from §2 step 3.

After `the service differs …`, running `push` again may not help: the service parsed a text differently,
and the `DIFFER` lines name what to fix in the converter.

A source text a project member edited in the service's own editor stays there: the service protects it from
a push, so every push ends with that key among the `DIFFER` lines. Revert the edit on the service, or merge the same
change of the Catalog into `develop`, then go on with step 6 of §2.

### A pull whose publication stops

**When.** Writing the three files fails or is interrupted part-way. `<why>` is the error that stopped it, or
`KeyboardInterrupt`, `stopped by SIGTERM` or `stopped by SIGHUP`. The files already written are put back. A Ctrl-C,
SIGTERM or SIGHUP during the put-back, or just before it, is ignored; one sent as the last file is published acts
after it, as it was set to. Only SIGKILL or a crash can stop the run between two files.

**The saved copy.** Before it publishes, the pull saves the old bytes of the files it changes in a fresh folder
outside the checkout, `translation-sync-before-pull-…` in the system's temporary folder. The folder is removed unless
a file that existed before the pull does not hold its old bytes at the end; then the system may delete it (a restart,
a few days): take the copy out of it at once. After SIGKILL or a crash, the old bytes are in the newest such folder.

**The line**, one of:

| Case | Message |
|---|---|
| the copy cannot be saved | `could not save the files as they were before the pull (<why>); nothing was written, run pull again` |
| every file holds its old bytes and the publication left no file | `<why>; nothing was written, run pull again` |
| anything else | `<why>[; <state>…][; <paths> were put back to how they were before the pull]: <action>, …, then run pull again` |

A file kept other than at `HEAD` stops the next pull before it downloads (§5, `not as at HEAD`). No action restores a
file with git.

**`<why>` and its action:**

| `<why>` | Action |
|---|---|
| a write made meanwhile is kept in a conflict file | `merge <conflict file> into <path>` |
| that write could not be renamed; the conflict file is its second name | `merge <aside file> into <path>, delete <aside file>[, delete <conflict file>]` |
| `a write into <path> made while it was published was in <aside file>, which is gone` | `check <path>` |
| `<aside file> was left by an interrupted publication of <path> and may hold its only copy` | `compare <aside file> with <path>, keep what is needed, delete <aside file>` |
| `<what stopped>; <aside file> may hold the only copy of <path> and could not be read (<why>)` | the same |
| `<what stopped>; <aside file> may hold the only copy of <path> and is empty and could not be identified (<why>)` | the same |
| `[<what stopped>; ]<path> could not be put back (<why>)`, with what is known of the moved-aside file | `move <aside file> back to <path>` |
| a staged, probe or moved-aside file could not be removed | `delete <file>` |
| `[<what stopped>; ]<path> is missing, and <aside file>, the file it was moved to while it was published, is gone` | `restore <path>` |
| `<path> holds another program's save, and …` or `<path> could not be read, and …` (the moved-aside file is gone) | `check <path>` |

**`<state>` and its action:**

| `<state>` | Action |
|---|---|
| `<file> was left beside <path>` (a file a put-back left) | `check <file>, keep what is needed, delete it` |
| `<path> is not as it was before the pull (it is missing)` | `compare <path> with <its copy in that folder>, keep what is needed` |
| `<path> is not as it was before the pull (it could not be read: <why>)` | the same |
| `<path> is not as it was before the pull (it holds this pull's result[: <why>])` | the same |
| `<path> is not as it was before the pull (another program changed it)` | the same |
| any of these for a file that did not exist before the pull | `keep or delete <path>` |

## 6. `pull`

### 6.1 What it does

1. Reads the Catalog, the pull record, the plural fixture and the key map (`scripts/localization/zero_loss_key_map.json`)
   on disk, once, and stops unless each is the one at `HEAD` (§5). Reads the shipped locales
   (`XCSTRINGS_LANGUAGES_TO_COMPILE`) from the project file at `HEAD`, so an uncommitted edit of that file changes nothing.
   The merge and the plural fixture use these reads.
2. Downloads every locale of both resources (`tx pull --all --mode onlytranslated` for `Localizable.strings`,
   `--mode translator` for `Localizable.stringsdict`) and the English source (`tx pull --source`). Anything missing → exit 2.
3. Reads the lists into Catalog form (ADR-0076) and pairs locales one to one by code: `zh-Hans` takes
   nothing from `zh`. A locale on one side only is listed and left alone.
   A key the service's English holds in both lists is read, in English and in every locale, from the list of the
   Catalog's shape (`Localizable.stringsdict` for a counted phrase or a key the Catalog lacks, `Localizable.strings` for
   a plain text), so a translation is compared with the English it was made for; the other copy is ignored.
4. Decides each text in use × each shared locale by the merge rule (§6.2). The service key is the
   Catalog key; a Moved key takes the translation under its current key, and only when that key has
   none, the one under its old key from the key map.
5. Checks that no Local translation changed without a Service translation in its place.
6. Reads the shipped locales at `HEAD` again and stops unless they are the ones of step 1 (§5), also when there is
   nothing to write. Under the folder lock of the Catalog, the record, the fixture and the key map, checks all four still hold the
   bytes it read (also when there is nothing to write: the push may follow that report), saves the old bytes of the files it changes in a folder outside the checkout, then publishes the merged Catalog (in the Xcode app's byte layout, through
   `catalog_io`), the pull record (§6.3) and the plural fixture (§8.2). A pull writes each of the three whose bytes change, all or none: with something taken, the
   Catalog, the record and, where it changes, the fixture. A pull that takes nothing while a record is
   on disk, and finds what that record lists (its «Refused», «English differences», «Locales not
   shared», «Pending re-translation», «English seen» and «Plural fixture» sections render the same) and the fixture as built from the Catalog, writes none of the
   three, so the wording checks' reference does not move. A pull that takes nothing but finds something
   new (a new refusal, English difference or unshared locale, a local change of a plural translation, or a fixture that differs), or finds no record on disk, rewrites the
   record, and the plural fixture where it differs from the one built from the Catalog (a counted
   phrase added since the last pull, or the fixture's `baseline` moving to the record); the Catalog
   stays unchanged. A publication that stops part-way puts back what it wrote and names each file that is not as
   before, with its saved copy (§5); the saved folder is removed otherwise. Committing the files moves the wording checks' reference to that Catalog.
7. Prints the report (§6.4).

What a taken translation becomes in the Catalog:
- `stringUnit.value` — the Service translation, each placeholder spelled as the current English spells
  that argument (`%d` → `%lld`).
- `stringUnit.state` — always `"translated"`; the routine sees no review state through `tx`.
- A counted phrase gets exactly the plural categories the locale needs — the ones Foundation selects for
  the locale at the zero-loss check's counts, plus `other` — each from the service's form of the same
  category; all of them or none. Where CLDR defines a `zero` category (Arabic among the app's
  locales), the service's `zero` form is kept too: Foundation shows it for 0. Elsewhere a `zero` form is dropped, and 0 reads
  like the form the locale selects for 0.
- The English (`localizations.en`), Unused entries (`extractionState: stale`), the entry set and the
  locale set are never written.

### 6.2 Outcomes per text and locale

Every text in use × every shared locale lands in exactly one column. A counted phrase counts once.
Unused entries and `en` are not counted.

| Outcome | When | Catalog |
|---|---|---|
| `added` | a Service translation took the place of an English copy (in any shape and however its codes are numbered and spelled: each of its texts, or each sentence it shows, 0 included where a variable offers a `zero` form, is empty, an English one, or the key) or an empty value | written |
| `replaced` | a Service translation took the place of a different Local translation | written |
| `same` | the Service translation as it would be taken (respelled, a `zero` form the pull drops left out) shows what the Catalog's value shows: the same text, argument and spelling of every code, for every form the locale needs, and for 0 where either offers a `zero` form: a side without one shows the form its locale selects for 0. A plain value stands for every form; how the codes are numbered and a form the locale does not need are not compared; a needed form the Catalog lacks is a difference | unchanged |
| `kept` | the service has no translation (missing, or empty); the Catalog keeps its value | unchanged |
| `refused` | a Service translation not taken, with a reason below | unchanged |

Refusal reasons, checked in this order:

| Reason | When | Detail |
|---|---|---|
| `english-changed` | the service's English for that key (text or shape) differs from the Catalog's; or the key's English moved since the last pull (§6.3, «Pending re-translation») | — (the English pair is in «English differences», a Moved key's under its old key; when only the last pull's English differs, the translation is in «Pending re-translation»; a key with no English on the service has no pair) |
| `direction-control` | a text of the translation holds a direction embedding, override or isolate (U+202A to U+202E, U+2066 to U+2069): it reorders what follows, the digits of an amount included. The marks LRM, RLM and ALM (U+200E, U+200F, U+061C) are taken. Only that text in that locale is refused | `U+<code>` of the first one |
| `placeholder-mismatch` | an argument missing, extra, or of another kind (whole number, decimal number, text/object), matched by number and kind; a plural form other than `other` may leave out the count; or a substitution variable read from another argument than the English's (in the format or the substitution); or a counted translation of a plain English text; or a counted translation whose format is not the English's kind (text around the one variable, or several variables). Unnumbered codes are numbered apart from numbered ones, as Foundation reads them; in a substitution's form they count from its argument. Also a form or plain text that names a plural variable its English does not, and, where the English takes an argument, a percent that is no `%%`, format code or count (`50 % de`, `%*d`), which the app would format, and, whatever the English takes, a code spelled with a digit other than 0-9 (`%１$@`); a code with `*` is never respelled, a translation without the `*` of its English is refused, and a service English with one, or without the Catalog English's, is another English. A format code is any Foundation reads, `%a` and `%A` included (a decimal number) | `argument <n> missing` / `argument <n> extra` / `argument <n> is <kind>, English has <kind>` / `argument <n> takes a width argument (*) in English` / `%arg extra` / `variable <name> takes argument <n>, English has <n>` / `plural forms, English has none` / `its plural format differs from the English` / `extra variable <name>` / `a percent that is no format code: "<percent>"` |
| `plural-form-missing` | a counted phrase lacks a plural category the locale needs (a plain translation of a counted phrase lacks them all), or its substitution variables (in the format or the substitutions) differ from the English's | `missing <category>[, <category>]` / `missing variable <name>` / `extra variable <name>` |
| `format-in-english` | a counted phrase with substitutions whose words around the variables are still the English ones, its forms translated or not: taken, it would show an English sentence with translated words in it. Codes, spaces, punctuation and letter case are not compared; a format without words is taken | `the text around the plural variable is English` |
| `placeholder-touches-word` | a format code or plural variable of a text is written against a letter or digit on a side where the same argument of its English reference is not (matched by number, the count of a form as the count): on screen the argument runs into that word (es `%@tarifa`, `"1%@"`, `%lldde`, ar `%lldالمحاولات`). A literal percent written against the code is part of it (es `%lld%%debido`). A unit is taken only where the English writes one too (`%lldh` → `%lldч`). A neighbour that belongs to another code is none (`%1$lld%2$@`), nor a letter of a script that writes no space between words (CJK, kana, Hangul, Thai, Lao, Khmer, Myanmar, Tibetan: ko `%@로`); in ja, zh, th, lo, km, my and bo no letter is | `a format code touches a word: "<word>"` |
| `whitespace-at-edge` | a non-empty text of the translation starts or ends with whitespace (a space, no-break space or line break) where its English reference does not, or does not where the English does: the code joins texts to what comes before or after them (`"Used at: "` + an address), so a lost space runs the two together and an added one indents the line. Only the presence is compared, not which whitespace. This check and `placeholder-touches-word` judge only the texts the pull takes: a plural form it drops is not checked | `whitespace at its <start\|end>, English has none` / `no whitespace at its <start\|end>, English has some` |

### 6.3 Pull record — `scripts/localization/LAST_TRANSLATION_PULL.md`

Written only with a pull that exits 0. The newest commit that changed it is the wording checks' reference (ADR-0077). It holds
no date, time, run id or credential. UTF-8, no BOM, `\n` line ends; texts are JSON strings, so every
line stays one line; a counted phrase's value is a JSON object of category → text, keys sorted
(substitutions: `{"format": …, "substitutions": {<variable>: {<category>: …}}}`).

````
# Last translation pull

Written by `python3 scripts/localization/translation_sync.py pull`; see TRANSLATION_SYNC.md.
Commit it together with DashWallet/Localizable.xcstrings and DashWalletTests/Localization/BaselinePluralForms.json.

## Counts per locale

| locale | added | replaced | same | kept | refused |
|---|---|---|---|---|---|
| <locale> | <n> | <n> | <n> | <n> | <n> |

## Refused

```
REFUSED locale=<locale> key=<json>[ service_key=<json>] reason=<reason>[ detail=<json>]
```

## Replaced

```
REPLACED locale=<locale> key=<json>[ service_key=<json>] old=<json> new=<json>
```

## Added

```
ADDED locale=<locale> key=<json>[ service_key=<json>] old=<json> new=<json>
```

## English differences

```
ENGLISH key=<json>[ service_key=<json>] catalog=<json> service=<json>
```

## Locales not shared

```
SERVICE-ONLY <locale>
CATALOG-ONLY <locale>
```

## Pending re-translation

```
PENDING locale=<locale> key=<json> translation=<json>
```

## English seen

```
SEEN key=<json> english=<json>
```

## Plural fixture

```
FIXTURE sha256=<hex>
```
````

| Section | Order | Notes |
|---|---|---|
| Counts per locale | by locale | one row per shared locale |
| Refused | locale, then key | |
| Replaced | locale, then key | listed apart from Added |
| Added | locale, then key | `old` is the English copy or `""` |
| English differences | key | every key in use whose service English differs, under the key or, with `service_key`, under a Moved key's old key; the Catalog's English stays |
| Locales not shared | kind, then locale | |
| Pending re-translation | locale, then key | a Service translation refused as `english-changed`, held back until re-translated, or a translation of other English in a service-only locale, which has no «Refused» row; `translation` is the service's text then |
| English seen | key | the Catalog's English of every text in use at this pull |
| Plural fixture | one line | the SHA-256 of the plural fixture built from this pull's Catalog: a local change of a plural translation changes the record, so the next pull moves the reference and the fixture |

`service_key` appears only when the service holds the text under a Moved key's old key; «Pending re-translation» names
the Catalog's key, whose «Refused» row in the pull that held the translation names the old one. An empty section keeps
its heading and an empty code block, so the layout never shifts.

**When a key's English changes.** The service may keep a translation after its English changed, and
nothing a `tx` download shows says so. The next pull therefore reads «English seen» and «Pending
re-translation» from the record on disk, the newest pull this branch holds: a key whose English
differs from what that pull saw refuses each Service translation as `english-changed` and holds it as
pending; a pending translation is refused while the service still holds that same text, and taken by
the merge rule once a Translator changed it. Every `english-changed` refusal holds its translation as pending, the
first pull's included, so the push that follows its merge cannot make it look current. A locale on the service only is
held the same way, without a row: its translation of English other than the Catalog's, or of a key whose English moved
since the last pull, is pending until a Translator changes it, so adding the locale to the Catalog after the push does
not take it. All this is in the record,
so a branch without it, such as one from `develop` before the first pull is merged, does not have it. It cannot see a
translation saved for the old English after the last pull and before the push: the next pull takes that one, so the pull
directly before every push (§2 step 6) keeps that time short. A pending translation the
service does not hold in a pull, or whose locale or entry that pull leaves out, stays pending.

### 6.4 Report (stdout)

```
translation pull — project: dash-mobile-wallets
locale       added  replaced  same  kept  refused
<locale>     <n>    <n>       <n>   <n>   <n>
english differences: <n>
locales not shared: service only <n>, catalog only <n>
record: scripts/localization/LAST_TRANSLATION_PULL.md
RESULT: DONE (<n> taken, <n> refused)
```

`taken` = added + replaced, summed over locales. The details are in the record only.

## 7. `push`

### 7.1 Upload set (ADR-0078)

A push never removes a key. It uploads the Catalog's English texts other than Unused entries, plus, in each
resource, every service key that resource's upload lacks, with the service's English unchanged (a key the
service holds in both resources stays in both). Whether a pull record is at `HEAD` changes only the check for an
emptied service (§5).

The upload set is `en.lproj/Localizable.strings` (plain texts) and `en.lproj/Localizable.stringsdict`
(entries with plural variations or substitutions in English): plural variations as `%#@count@` with the
whole sentence in each form, substitutions with their format and each argument numbered (ADR-0076). A
phrase with plural variations whose English the service already holds (equal apart from the name of its plural
variable and how the format numbers it) is sent as the service holds it, so its translations stay attached; it counts as `same`.
One whose English changed is sent with the new forms under the service's variable name (and its format, when that reads
the same argument): the service keys a `.stringsdict` text by its key and that name, so a rename would detach its translations.
Substitutions are sent as the Catalog spells them, because the pull reads their names and their format.
The push checks the upload folder holds those two files only before the first upload, sends each to the source
endpoint only, never a translation, and sets `keep_translations`, so the service is asked to keep the translations of
a key whose English changes, and `replace_edited_strings` off, so a text edited in the service's editor stays (ADR-0090). After the upload it downloads the English source again and compares
it with the upload set, key by key: the texts, not the comments.
Each plain text in use goes with the Catalog's developer comment. A kept key goes with the service's
English and no comment, also where the Catalog has one; an entry of a `.stringsdict` has none.

### 7.2 Report (stdout)

```
source push — project: dash-mobile-wallets
resource                      added  updated  same  kept
app-localizable-strings       <n>    <n>      <n>   <n>
app-localizable-strings-dict  <n>    <n>      <n>   <n>
KEPT resource=<resource> key=<json>
after upload: <n> keys on the service, <n> in the upload set, 0 differ
RESULT: DONE
```

Per resource, against the service's English source read before the upload: `added` — keys the service
lacked; `updated` — keys whose English changed; `same` — keys with the same English; `kept` — service
keys the Catalog does not send in that resource, kept with the service's English. One `KEPT` line per kept key
(sorted by resource, then key) names it for the manual removal (§7.3).

### 7.3 Removing obsolete keys by hand

The push leaves every key the Catalog no longer sends on the service. Removing one deletes its translations, so it
is a person's decision, made rarely (a release that removed texts), never during the routine's push:

1. Go on only while no push runs and no hold of §5 ("After an upload that may or may not have reached the service")
   is open. Take the backup of §2 step 2; go on only after it prints `BACKUP COMPLETE`.
2. From the `KEPT` lines of the last push, pick the keys the app no longer uses: the old keys of Moved keys only after
   the first pull has taken their translations, Unused entries, and the copy of a key in the list its shape no longer
   belongs to (a counted phrase's plain copy in `Localizable.strings`).
3. Delete them in the service's editor (the resource's source strings), one resource at a time.
4. Run `push` once more: those keys are no longer among the `KEPT` lines, and nothing else changed.

`DIFFER` line (stderr, sorted by resource, then key; a counted phrase as its `.stringsdict` entry):

```
DIFFER resource=<resource> key=<json> upload=<json|absent> service=<json|absent>
```

## 8. The wording checks after a pull

### 8.1 Zero-loss check, release mode (ADR-0077)

Once a commit at `HEAD` holds the pull record, `python3 scripts/localization/zero_loss_check.py --release`
compares with the Catalog at that record's newest commit (on `develop`, the squash commit, with whatever else it merged: step 5), key by key, and its header reads
`baseline: <12-hex> (last translation pull)`. Without a record it works as before. See
[ZERO_LOSS_CHECK.md](ZERO_LOSS_CHECK.md).

### 8.2 Plural-form fixture

`DashWalletTests/Localization/BaselinePluralForms.json` keeps its shape. `pull` writes it from the
pulled Catalog (identity mapping: `baseline_key` = `key`), and its `baseline` field then names
`scripts/localization/LAST_TRANSLATION_PULL.md`, whose newest commit is the reference. The standalone
`python3 scripts/localization/baseline_plural_forms.py` reads the Baseline through the key map while no
commit at `HEAD` holds the record, and the Catalog at the record's commit after it, so never run it between a
`pull` and its commit: it would replace the pulled fixture, and commit what it writes before a `pull`, which stops otherwise; a shallow clone that
cut that commit off stops with exit 2 and the shallow-clone message.

## 9. Example

Placeholder keys and wording only.

```
$ python3 scripts/localization/translation_sync.py pull
translation pull — project: dash-mobile-wallets
locale       added  replaced  same  kept  refused
de           180    12        1400  600   2
uk           210    9         1380  590   1
english differences: 3
locales not shared: service only 1, catalog only 2
record: scripts/localization/LAST_TRANSLATION_PULL.md
RESULT: DONE (411 taken, 3 refused)

# after the pull request is merged, the pull of step 6 changed nothing, the backup repeated, on origin/develop
$ python3 scripts/localization/translation_sync.py push
source push — project: dash-mobile-wallets
resource                      added  updated  same  kept
app-localizable-strings       3      5        2600  2
app-localizable-strings-dict  0      0        62    0
KEPT resource=app-localizable-strings key="Old key"
KEPT resource=app-localizable-strings key="Old title"
after upload: 2672 keys on the service, 2672 in the upload set, 0 differ
RESULT: DONE
```

## 10. Tests

`python3 -m unittest discover -s scripts/localization/tests -p 'test_translation_sync_*.py'` runs the
routine against a fake `tx` (`scripts/localization/fixtures/translation_sync/fake_tx/`) for downloads and a fake REST
API on 127.0.0.1 (`scripts/localization/fixtures/translation_sync/fake_rest.py`) for uploads, named by a
`~/.transifexrc` in a temporary `HOME`; no test reaches the service.

## 11. Comments for Translators

A Translator sees each text without its screen; the comment is all they have. It is written in code, as
`String(localized: "…", comment: "…")` in Swift and the second argument of `NSLocalizedString` in Objective-C. A
Debug build copies it into the Catalog, and the push sends it with the text, where the service shows it as the
string's Developer Notes. A comment of a `.stringsdict` text (a counted phrase) stays in the Catalog: the push sends
none. Write it in English, in this order, leaving out what does not apply:

`<where>: <what it is>. <the meaning of an ambiguous word>. <what fills each placeholder>. <a length limit>.`

- **Where**: the screen, sheet or menu, as a user would name it (`Settings › Local Currency search`).
- **What it is**: a button, a screen title, a row, a status, an alert's message. A one- or two-word text says
  whether it is a verb, a noun or an adjective there.
- **Meaning**: the sense a Translator could miss (`Change`: a verb, change these terms, not money given back).
- **Placeholders**: every placeholder as the key writes it (`%@`, `%lld`, `%1$@`) and what fills it: a money amount
  with its currency sign, a number, a name, the text the user typed.
- **Length**: only where the space is tight (`keep it short: a tab bar label`).

A key used in several places gets the comment of each place, and Xcode joins them with a line break; where the
meaning is the same, write the same comment. A text that means something else in another place is a key of its own
(one key per meaning, as #1561 split them).

`python3 scripts/ci/check_translator_comments.py --check --base origin/develop` runs on every pull request (against its
base branch) and every push (against the commit before it). It fails on a text in use whose comment is missing, has
fewer than five words, or leaves out a format code of the key (an unnumbered one, `%@`, as often as the key has
it), read as the pull reads format codes, unless the base's Catalog has the same finding: a comment written before
the check stays accepted until it is rewritten, and each comment line of a key is checked. A Catalog the check
cannot read at the base stops it. Without `--check` it lists every finding. A place that gives no comment adds no
line to the Catalog: a new place of a key that already has a comment is left to the review.
