# 0090 — Download through the tx client and upload the source through the REST API, with the credentials read once per run

- **Status:** Accepted
- **Date:** 2026-12-08 (#1596)
- **Deciders:** romchornyi (ADR author)
- Supersedes [ADR-0088](0088-download-through-the-tx-client-and-upload-the-source-through-the-rest-api.md).

## Context

The routine has to upload English source files and download every locale's translations and the service's copy of the English source. The Transifex client `tx` 1.6.17 is installed and already serves the Watch and App Store resources through the repository's `.tx/config`; the Developer's credentials live in `~/.transifexrc`. During the Translation sync pause the app's resources were removed from `.tx/config` so that a bare `tx push` / `tx pull` could not touch them. The pull must tell a real translation from the English stand-in the service fills in for an untranslated text (AC-03).

ADR-0088 made the same choice and had each run's configuration name the host of the repository's `.tx/config`, `https://www.transifex.com`, by whose exact name `tx` finds the token. `tx` 1.6 writes the section as `https://app.transifex.com`, so on the first real run a Developer whose `~/.transifexrc` tx itself had written got "tx has no token". `tx` 1.6.17 also takes the REST host only from the section it selects, and falls back to `https://rest.api.transifex.com` only when no section matches; and it reads `~/.transifexrc` again on every call. This ADR keeps everything ADR-0088 decided and changes only where the credentials come from.

## Decision drivers

- AC-07: the push refuses to send anything other than English source texts.
- AC-03: a stand-in for a missing translation counts as no translation; a translation saved word-for-word as the English source is a Service translation.
- The routine uses the Developer's existing access; no new credentials, none stored in the repository.
- Source push + translation pull + summary in ≤ 5 min.

## Considered options

1. **The `tx` client with a configuration the routine writes per run** — a `.tx/config` in a throwaway folder whose file filters point into that folder; pulls `Localizable.strings` in `--mode onlytranslated` and `Localizable.stringsdict` in `--mode translator`.
2. **The service's REST API, called from Python** — asynchronous download jobs, paging and per-string data (translation state, review state, dates), with the token read from `~/.transifexrc`.
3. **Downloads through `tx`, the source upload through the REST API** — option 1 for every download; the two source uploads call `resource_strings_async_uploads` directly.

## Decision outcome

**Chosen:** option 3 — the routine runs `tx` for downloads against a configuration it writes into a fresh throwaway folder for each run, and never adds the app's resources to the repository's `.tx/config`; it uploads the English source itself through the REST API. The first draft chose option 1 for the upload too. `tx` 1.6.17 retries an upload after a busy or failing answer (429, 502, 503, 504) with the file already read to its end, so the retry sends an empty source ([transifex/cli#266](https://github.com/transifex/cli/issues/266), open, no release fixes it), and the service then drops that resource's translations; reading the service back afterwards only finds the damage. An upload of its own sends the whole file on every attempt and knows whether a failure came before or after the service accepted the file, at the cost of about 150 lines and a fake REST service in the tests. Downloads keep `tx`: they reuse the client the Developer already has and change nothing on the service.

The rules:
- Push: the throwaway folder holds only `en.lproj/Localizable.strings` and `en.lproj/Localizable.stringsdict`; before the first upload the routine checks that the upload set holds English files only and stops with exit 2 otherwise (AC-07). It posts each file to `resource_strings_async_uploads` for its resource, with `keep_translations` true and `replace_edited_strings` false, and checks the upload's status until the service applied it; it never calls a translation endpoint. A submission answered busy or unavailable is sent again whole, at most 5 times, after the wait the service asks for; one resource's upload with its checks may take 15 minutes. A refusal of the submission, or a check that says `failed`, means the file was not taken; any other stop once the submission may have been accepted (a broken connection, a server error, a refusal while checking, the time limit, Ctrl-C) is reported as one that may or may not have reached the service, and so is a refusal, a failed check or an applied one after an earlier attempt of the same resource was answered 502, 503 or 504. After the upload it runs `tx pull --source` again and compares the service's keys with the upload set, naming any key that differs (source coverage).
- The credentials are the ones `tx` 1.6.17 reads, from one `~/.transifexrc` section: the first of `https://www.transifex.com` and `https://app.transifex.com` whose section holds a token, else the first of them that has a section. The token is `TX_TOKEN`, else that section's `token`; the REST host is that section's `rest_hostname`, and `https://rest.api.transifex.com` only when neither section exists. A section without a `rest_hostname` stops the run before the service is asked, as `tx` would. It sends the token only in the request's `Authorization` header and never prints or stores it, only to an `https` host (`http` only on the loopback, for the tests), and follows no redirect. A token that is not one printable ASCII word or an unusable host stops the push before the service is asked, with a message that carries neither. `TX_HOSTNAME`, which `tx` reads and the upload does not, stops both commands before any service call.
- Each run reads `~/.transifexrc` once, when its throwaway folder is made, and its configuration names the host of the section it chose, so every `tx` call and every REST request ask the same service with the same token. `tx` still reads `~/.transifexrc` on each call, so this detects an edit made during a run rather than preventing it: a call running while the file is edited may already use the edited section. The run reads the file again after each download and right before the upload and stops on a difference, "~/.transifexrc changed during the run": before the upload, a pull has written nothing and a push has sent nothing; during the read-back after the upload, the upload has reached the service and the push ends as a failed read-back. The repository's `.tx/config` is not read. What the service does with a kept translation when a key's English changes is confirmed after the first such push; a kept translation is held back by the pull until it is re-translated, where the pull has the record of the pull before that push (AC-15).
- Pull: `tx pull --source`, then `tx pull --all --mode onlytranslated` for the `.strings` resource and `tx pull --all --mode translator` for the `.stringsdict` resource, then `tx pull --source` again, all into the throwaway folder; when the two reads of the source differ the pull stops, so no translation is checked against English it was not exported with; the Catalog is touched only after every download finished.
- Every `tx pull` gets `--silent`: `tx` 1.6.17 writing to a pipe cuts each line about a resource to 78 characters, so the line `Resource <project>.<resource> does not exist`, which a pull prints with exit 0, would not reach the routine whole; with `--silent` it does, and only the progress lines are left out. The routine runs the `tx` found on `PATH` by its absolute path, since each call runs in the throwaway folder.
- The routine never prints or stores credentials; a refusal by the service is reported as «the service refused access» (AC-06).

## Consequences

**Positive**
- No new credential path or dependency: downloads use the same client as the Watch and App Store routine, and the upload reads the credentials that client reads.
- No retry of an upload can send anything but the whole file.
- Defence in depth for AC-07: even a wrong flag has no translated file to send.

**Negative**
- The service's documentation names what each mode returns for an untranslated text: `onlytranslated` leaves it empty in a `.strings` export and brings the English in a `.stringsdict` export; `translator` leaves it empty in a `.stringsdict` export. A read-only pull of the real project into a throwaway folder confirms it before the first real pull. What the service does with a translation when a key's English changes is not documented; only a read-only pull after the first push that changes the English of an existing key shows it.
- An empty source can still reach the service by another way (a `tx push` by hand, an earlier version of this routine). A later push whose service source holds fewer than half of the upload set's keys in a resource, while a pull record is at `HEAD` or the service holds a key in either, stops before it sends anything; a service without a key and without a record was never pushed to. The same stop meets a source that grew to more than twice the service's keys; it has no bypass, and its message names both causes. Restoring translations from the backup is a step in the service, not a command of the routine.
- The upload is a second integration with the service besides `tx`: a change of the REST API's upload endpoint breaks the push, not the pull.
- The routine sees no per-string review state; AC-02 takes a translation whatever its review state, so nothing depends on it.

**Neutral**
- Moving the downloads to the REST API later touches only the service adapter; the converter and the merge stay.

## Links

- Supersedes: [0088](0088-download-through-the-tx-client-and-upload-the-source-through-the-rest-api.md)
- Related ADR: [0076](0076-feed-the-existing-strings-and-stringsdict-resources-from-the-catalog.md) (the files it moves)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
