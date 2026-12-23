# NI-FBUS DD Installer: vendor catalog

> **This repository contains LINKS ONLY, no DD files.** Every link points to the vendor's own website. Downloads are subject to each vendor's terms (for example Yokogawa's software agreement), which you accept on the vendor's terms, not here.

This repository holds `vendor-catalog.json`, the list of FOUNDATION Fieldbus device description (DD) packages that
**NI-FBUS DD Installer** can download directly from the device makers' own public file hosts. The app reads it at
start-up and before an install, so a fix or a new package here reaches every PC without a new
app release.

## How the app uses it

- The app's `data\sources.json` names this file's raw address in `catalogUrl`. Empty = the app uses the catalog it
  shipped with.
- On launch (with a 10 s timeout and `If-None-Match`) the app downloads the file, checks it and keeps a copy in
  `cache\catalog\vendor-catalog.json`. In use: the fresh download → the last good copy → the catalog shipped with the
  app. The app's log says which one, and its `updated` date.
- **Safety check.** The app rejects the whole file when it is not valid JSON, its `version` is not the one the app
  reads, or a terms link is not https. It rejects a single entry when its `zipUrl` is not https, its host is not on
  the allow-list **built into the app**, or its file type is not `.ffo .sym .ff5 .sy5 .cff` or `.zip`
  (an address without a file name in it needs `fileName`, a plain `.zip` name, and `sha256`; app 2.0.1 and later). From any zip the app
  reads and writes only DD/CFF files and ignores the rest; a zip without any DD file is rejected. This file's `allowedHosts` is ignored by the
  app: **an online catalog can never add hosts**. A new host needs a new app release.
- Rejected entries and files are written to the app's log; the app falls back as above.

## File format (version 5)

```json
{
  "version": 5,
  "checked": "2026-12-23",
  "updated": "2026-12-23",
  "entries": [
    {
      "type": "honeywell-blob",            // source type in the app's sources.json, or "learned-download"
      "vendorId": "honeywell",             // company id in sources.json
      "product": "SmartLine STT850 …",      // shown in lists
      "deviceName": "STT850 temperature transmitter", // optional, shorter name for lists
      "pageUrl": "https://…",              // optional product or library page (https)
      "zipUrl": "https://…/file.zip",      // the download itself (https, allowed host)
      "fileName": "package.zip",           // only when zipUrl does not end in the file name (ABB); needs sha256
      "ddFiles": ["0101.ffo", "…"],        // DD/CFF names inside, when known
      "manufacturerId": "48574C",          // optional, 6 hex digits
      "deviceType": "0006",                // optional, 4 hex digits
      "models": ["STT850"],                // words a model search matches
      "sha256": "…64 hex…",                // optional: when set, the download must match it
      "size": 1450145,                     // optional, bytes
      "terms": "yokogawa",                 // optional key into "terms": the user must agree first
      "learnTarget": "abb|264DS|0004|02/01", // optional: the learnTargets device this link is for
      "foundBy": "pattern"                 // optional: guessed from Yokogawa's file naming and answered 200 (see below)
    }
  ],
  "terms": [ { "key": "…", "title": "…", "summary": "…", "linkText": "…", "url": "https://…", "checkbox": "…", "button": "I agree" } ],
  "learn": [ … ],
  "deviceTypes": [ { "manufacturerId": "48574C", "deviceType": "0006", "name": "…", "source": "…" } ],
  "allowedHosts": [ "…" ]
}
```

(The comments above are for reading only; JSON has no comments.)

`learnTargets` are other vendors' devices in Yokogawa's library. `"notFound": true` marks one whose library page no longer
exists (its old address is kept as `deadPage`): the app then offers "Find in library" for it straight away. A `learn` rule's
`linkText` is matched as part of the link's text; `*` and extra spaces do not count.

## How to update it

You need PowerShell 7.

1. Collect learned links. On a PC with the app, set `"maintenanceTools": true` in `data\settings.json` and restart the app.
   Then **Settings → Downloads → Export learned links…** saves
   `vendor-catalog.local.json`. Those are links the app saw while someone downloaded files in its built-in browser,
   checked with one request without cookies (so links that need a sign-in are never included).
2. Run the tool from this folder (HEAD requests only; nothing is downloaded):

   ```powershell
   ./tools/update-catalog.ps1 -Merge path/to/vendor-catalog.local.json
   ```

   It merges the files without duplicates (same `zipUrl` = same entry) under the company each link was learned for,
   refuses links that are not https, not on `allowedHosts` or not an allowed file type, sends one HEAD request to
   every link and prints the answer for each, sets `updated` to today when something changed and prints a summary.
   Exit code 2 means at least one link is dead or behind a bot check.
3. Fill in package details (a person must run this and agree to the vendor's terms themselves):

   ```powershell
   ./tools/update-catalog.ps1 -FillDetails -AcceptTermsFor Yokogawa
   ```

   For each company named in `-AcceptTermsFor` it prints that company's software agreement (summary and link from
   the catalog's `terms`) and continues only if you type `I AGREE`. Then it downloads every package that lacks
   details and fills in `sha256`, `size`, `manufacturerId`, `deviceType` / `deviceTypes` (read from the DD files'
   folder names or the `.cff`) and `ddFiles`. A zip without DD files is dropped. Packages of companies you did not
   agree for are skipped. It refuses to run with redirected input.
4. Fix or remove dead entries by hand, read the diff, then commit and push.

### Pattern probe

```powershell
./tools/update-catalog.ps1 -ProbeYokogawaPattern
```

One of Yokogawa's copies of other vendors' packages is named `fbs-264ds-0201.zip` (model, DEV_REV, DD_REV). For every learn target without a
link the probe asks for at most four likely names with a HEAD request: nothing is downloaded, at most one request per
second, and it stops at the first 403, 429 or bot check. Hits are saved for the target's own company with
`"foundBy": "pattern"` and Yokogawa's terms. The app still checks the manufacturer ID inside every such package.

First run, 22 Dec 2026: the site answered 403 to the first name (`fbs-264ds-0101.zip`), so the probe stopped with no hits.

The tool never reads or scrapes vendor web pages and never gets past bot checks, sign-ins or vendor terms.
`-Delay` sets the pause between requests to one host (default 1 s).

`seed\catalog-seed.json` is the research the catalog started from (22 Dec 2026): Yokogawa's direct packages and the
other vendors' devices Yokogawa's library hosts DD packages for ("learnTargets").
## Rules for entries

- Only the device makers' own public file hosts, and only hosts the app already allows.
- No files that need a sign-in, a paid account or a bot check.
- Do not change `version`: the app rejects a version it does not read.
