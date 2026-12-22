# Gist GEO for WordPress VIP: releases

This repository publishes builds of the **Gist GEO** WordPress plugin for the WordPress VIP Integrations Center. Each release is a tag plus a GitHub Release with one zip.

Gist GEO checks how visible a WordPress site is to AI search, on one wp-admin page, and offers three opt-in fixes: allow AI search crawlers in robots.txt, serve /llms.txt, and add homepage Organization/WebSite markup. Each fix is off until a site admin turns it on, changes only what WordPress outputs, and goes away when turned off. The plugin calls no external service. Its `readme.txt` describes each check and fix.

Support: support@gist.ai

## Get the plugin

1. Open the [Releases page](https://github.com/prorata-growth/gist-geo-wordpress-releases/releases) and choose the latest version.
2. Under **Assets**, download `gist-geo.zip`. Ignore the two "Source code" files. GitHub adds them to every release automatically, and they won't install as a plugin.
3. In wp-admin, go to **Plugins → Add New → Upload Plugin**, choose the zip, and activate it.

It needs WordPress 6.9 or later and PHP 8.2 or later.

On WordPress VIP, use the Integrations Center once Gist GEO is listed there.

## Release rules

These follow WordPress VIP's rules for integration releases.

- **One tag per release**, named `vX.Y.Z`. The version matches the plugin header in `gist-geo.php`, the `VIP_GIST_GEO_VERSION` constant, `readme.txt`'s `Stable tag` and `vip-manifest.yaml`'s `plugin_version`.
- **Each tag has a GitHub Release with one asset, `gist-geo.zip`.** It holds one top-level folder, `gist-geo/`, with `gist-geo.php` inside, and only what the plugin needs to run: PHP, views, assets, the production `vendor/` autoloader, `readme.txt`, `LICENSE` and `vip-manifest.yaml`. No tests, CI files or development dependencies.
- **Never move, delete or reuse a tag.** Releases in this repository are immutable. To fix a release, publish the next patch version.
- **Settings and stored data stay compatible between versions**, because VIP can roll a site back to the previous version.

## What else is here

- `production/gist-geo-<version>.zip`: the same file as each release's `gist-geo.zip`.
- `production/with-dependencies/gist-geo-full-<version>.zip`: the full build, with tests, CI workflows and development files. `vip-integration validate` checks this build, because its rules read the tests and the CI matrix.

## How to cut a release

1. In the private source repository, set the version in the four places above and merge it to `main`.
2. The merge starts the source repository's **Build Plugin** workflow, which builds the package once `main`'s required checks have passed. Open the latest successful run on `main` and note its run ID, the number at the end of the run's URL. Send VIP the `gist-geo-full-<version>.zip` from that run's `gist-geo-<version>-<commit>-build` artifact for review. Don't use a `gist-geo-pr-<number>` artifact: it is only for trying out a pull request, and `release.sh` refuses it.
3. When VIP accepts the version, release that same run. Here, on `main` with a clean working tree:

   ```sh
   ./release.sh --dry-run --run <run-id>   # checks everything, changes nothing
   ./release.sh --run <run-id>
   ```

4. Email WordPress VIP that the release is ready, with its changelog. VIP reviews it and chooses when it ships.

`release.sh --run` downloads the run's artifact with `gh`, so you need read access to the source repository. GitHub keeps the artifact for 90 days. After that, start Build Plugin by hand on `main`. It builds `main` as it is then, so first check that the plugin hasn't changed since VIP reviewed it. You can also pass an artifact you downloaded yourself, or a folder holding its two zips, instead of `--run`.

`release.sh` checks the zips and runs `validate` on the full build. It creates the release as a draft, downloads its asset back to compare checksums, commits both zips to `production/`, and only then publishes the release, which creates the tag. If a step fails before publishing, it deletes the draft, so no tag exists.
