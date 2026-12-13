# Manga sources: extension stores

## Why a repository is required at all

Manga sites publish HTML plus JavaScript, not downloadable files. There is no URL
for "chapter 42"; a viewer script assembles image fragments at read time. Something
must therefore understand each site individually - parse its DOM, follow its token
or Cloudflare dance, reconstruct page order. That something is an extension: a
per-site scraper, one per source, maintained by whoever reverse-engineered that site.

Consequences worth knowing:

- Extensions break whenever the target site changes markup. A stalled install means
  the extension is out of date, not that the cluster is broken.
- The official Tachiyomi catalogue was discontinued. Suwayomi now ships with **no
  default store**, so a fresh server shows an empty Extensions tab and can fetch
  nothing. This looks like a bug and is not one.
- Keiyoushi, the usual successor repo, serves Suwayomi 2.4.x only a stub index whose
  two entries are literally named "Outdated App" and "Update to Mihon 0.20.1+". It is
  deliberately refusing old clients. Do not treat an empty keiyoushi list as a
  misconfiguration.

## Configured store

| | |
|---|---|
| Name | Yuzono (badge `Yuzu`) |
| Index URL | `https://raw.githubusercontent.com/cuong-tran/manga-repo/repo/index.json` |
| Extensions | 1731, every one carrying a prebuilt JAR |
| Verified | 2026-12-13, Asura Scans APK + JAR both download from inside the cluster |

Prebuilt JARs matter specifically for Suwayomi: it runs these extensions on the JVM,
converting DEX to JAR. A repo offering only APKs installs far more slowly.

Note the GitHub project name (`cuong-tran/manga-repo`) differs from the store name it
declares inside its own index. Searching for the store name will not find the repo.

## How to add or re-add a store

The setting lives in `server.conf` as `server.extensionStores`, persisted in the PVC's
database. It is **not** settable through the deployment manifest: `EXTENSION_REPOS` is
a Docker-image-only variable that this build ignores entirely - setting it produces a
harmless no-op and an empty Extensions tab.

Add through GraphQL rather than editing `server.conf` by hand:

```bash
curl -sS -X POST https://suwayomi.tail2f38ea.ts.net/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"mutation { addExtensionStore(input: {indexUrl: \"<INDEX_URL>\"}) { extensionStore { name } } }"}'
```

Then force the index to be pulled - adding a store does not populate the list on its
own, and nothing indicates this:

```bash
curl -sS -X POST https://suwayomi.tail2f38ea.ts.net/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"mutation { fetchExtensions(input: {}) { extensions { name pkgName } } }"}'
```

Verify:

```bash
curl -sS -X POST https://suwayomi.tail2f38ea.ts.net/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"{ extensions { nodes { name pkgName installed } } }"}'
```

Because the value is stored in the database, it survives pod rollouts and node
moves. A restore from scratch - new PVC, no backup - loses it, so re-run the two
mutations above.

## API notes for this version

Suwayomi 2.4 moved the endpoint from `/api/v1/graphql` to **`/api/graphql`**. Several
older guides and client integrations still use the previous path and receive 404.
`/api-docs` serves the authoritative route list.

GraphQL argument names must be discovered, not guessed; introspection is available:

```graphql
{ __type(name: "AddExtensionStoreInput") { inputFields { name type { kind name } } } }
```

Worth knowing: `fetchExtensions` returns plain lists, while the `extensions` query
returns a connection with `nodes`. Getting this wrong yields a validation error rather
than an empty result.

## Trust considerations

Any extension repository repackages third-party code under its own signing key, and
that code executes inside the cluster. The configured store uses key
`cbec121aa82ebb02aaa73806992e0368a97d47b5451ed6524816d03084c45905`; keiyoushi uses a
different one, so switching stores re-signs everything.

Mitigations already in place: suwayomi runs with all capabilities dropped, a read-only
root filesystem and a non-root UID; egress is default-deny with internet access granted
only to the three labelled workloads; downloaded archives pass through the hourly
sanitizer before Kavita opens them. None of this makes a repository trustworthy, it
bounds the damage.

## Overgeared specifically

Overgeared exists both as a web novel (text) and as a manhwa adaptation. Suwayomi is
for the manhwa only. Asura Scans carries the unofficial scan; the official translation
is on Lezhin and Tappytoon, which may or may not have extensions. Related sources
present in the configured store: `Asuratoons (unoriginal)`, `Comic Asura`.
