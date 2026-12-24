**Build status**: [![CI](https://github.com/crystallabs/fluence/actions/workflows/ci.yml/badge.svg)](https://github.com/crystallabs/fluence/actions/workflows/ci.yml)
[![Version](https://img.shields.io/github/tag/crystallabs/fluence.svg?maxAge=360)](https://github.com/crystallabs/fluence/releases/latest)
[![License](https://img.shields.io/github/license/crystallabs/fluence.svg)](https://github.com/crystallabs/fluence/blob/master/LICENSE)

# Fluence

Elegant wiki powered by Crystal, with markdown as native format and a WYSIWYG editor.

Content is stored in a Git repository, which is the single source of truth — Fluence keeps no cache or index that can go stale. Two storage modes are supported and auto-detected:

1. **Bare repository** (default for new installations): the data directory is a bare Git repository. Fluence reads from and commits to it directly, without any checkout. External contributions are made with regular Git tooling — Fluence itself serves the repository over HTTP (see "Git access over HTTP" below), so `git clone` the wiki URL, edit, commit, and `git push` — pushed changes are visible in the wiki immediately.
1. **Working tree** (used automatically when the data directory contains a `.git` checkout): the data directory is a normal checkout. Pages can also be created and edited directly on the filesystem, and such changes are likewise visible immediately. Set the environment variable `FLUENCE_STORAGE=worktree` before first startup to choose this mode for a new installation.

Fluence uses latest versions: Bootstrap 5.3.8, EasyMDE 2.20.0, Font Awesome 6.7.2, and highlight.js 11.11.1. All assets are served locally; pages make no requests to external CDNs.

## Installation and Startup

Fluence is implemented in Crystal and you will need a Crystal compiler. Obtain it from https://crystal-lang.org/docs/installation/.

To download and compile Fluence, do:

```bash
git clone https://github.com/crystallabs/fluence
cd fluence
shards
make lint      # builds and runs ameba; should report no failures
crystal spec
make           # or 'make release'
```

Alternatively, build and run it with Docker:

```bash
docker compose up --build
```

The result of the compilation will be one executable file &mdash; bin/fluence.

Prebuilt binaries for Linux (static) and macOS, both x86_64 and aarch64, are attached to every [release](https://github.com/crystallabs/fluence/releases) as `fluence-<version>-<linux|macos>-<arch>.tar.gz`, together with the `public/` assets directory. Unpack the archive and run `./fluence` from the unpacked directory; `git` must be installed on the host. The macOS binaries are not signed; if macOS refuses to run a downloaded one, clear the quarantine flag with `xattr -d com.apple.quarantine fluence`.

Run this file and visit [http://localhost:3000/](http://localhost:3000/) in your browser.

To configure Fluence, please do so in `config/options.cr`. After changing the options, you need to rebuild Fluence.

Whether a page opens in edit or preview mode is governed by the `open_*_in_edit` options; a link can override this for a single visit with `?edit` or `?view` appended to the page URL.

While editing, unsaved changes are kept as a draft in the browser (localStorage, per page) and restored on the next visit to the page, with a notice offering to discard them; saving the page clears the draft. "Save and continue" saves the page without leaving the editor, so long edits can be committed in steps. Nothing is written to the wiki repository until the page is saved.

If somebody else has changed, renamed, or deleted the page since you began to edit it, saving does not replace their version: a warning tells who changed it and when, with your text still in the editor. Saving again then replaces the current version. This also holds for drafts from an earlier visit. Scripts that post a page are not checked, unless they send the version they started from (the `base` field of the edit form).

## Example

Here is how it currently looks:

![Fluence Wiki Screenshot](https://raw.githubusercontent.com/crystallabs/fluence/master/docs/screenshot.png)

## Maintenance Tips

When Fluence starts, by default it will create two subdirectories in the current directory:

1. `data/` for actual Wiki pages and their attached media files — a Git repository (bare by default; see storage modes above), with pages under `pages/` and attachments under `media/` in the repository tree
1. `meta/` for metadata, which currently consists of files `users`, `acl`, and `secret` (the auto-generated session-signing secret; sessions survive restarts because of it, and the `WIKI_SECRET` environment variable overrides it). When serving Fluence over HTTPS, also set `FLUENCE_SECURE_COOKIES` (to any value) so cookies are marked Secure.

`meta/users` and `meta/acl` may be edited by hand while Fluence runs: both files are re-read before every change made through the wiki, so such edits are never overwritten by the copy Fluence holds in memory.

Internal errors are answered with a plain error page and logged; set the environment variable `KEMAL_ENV=development` to see their details in the browser.

There are no files or directories required to pre-exist for Fluence to work. The locations can be overridden with the environment variables `FLUENCE_DATADIR` and `FLUENCE_METADIR`.

Static assets (stylesheets, scripts, logo) are served from the `public/` directory of the source tree Fluence was compiled from, so the binary can be started from any working directory. If that tree is not available at runtime, point `FLUENCE_PUBLICDIR` at a copy of `public/`.

Attachment uploads are limited to 32 MB per request (`FLUENCE_MAX_UPLOAD`, in bytes) and other request bodies, such as page saves, to 8 MB (`FLUENCE_MAX_PAGE_SIZE`); larger requests are refused with 413.

There is no index or cache: listings, titles, internal-link resolution, and search always operate on the current repository contents, so nothing can go out of sync.

Page content is GitHub Flavored Markdown (tables, strikethrough, autolinks, emoji). Raw HTML in pages is not rendered, and attachments other than images, plain text, PDF, audio, and video are offered for download rather than displayed, so that no page or upload can run script in readers' browsers. Every form and script request of the wiki carries a per-session CSRF token, and POST requests without it are refused with 403, so other sites cannot make a logged-in browser change the wiki; the git routes under `/repo`, authenticated with HTTP Basic rather than cookies, are exempt. Links between pages are ordinary markdown links — `[Title](/pages/name)`, or a target relative to the current page such as `[Title](sibling)`. To convert content written with the `[[wikilink]]` syntax to standard links, start Fluence once with `FLUENCE_MIGRATE_WIKILINKS=1` — it rewrites all affected pages, commits them, and exits.

## Page history

Every change made through the wiki is a git commit whose subject names the action and the entry: `Create page docs/guide`, `Update page docs/guide`, `Rename page docs/guide -> docs/handbook`, `Delete page docs/guide`, `Upload media docs/guide/shot.png`. The optional "Change summary" entered next to the Save button becomes the commit body, restores describe themselves there too, and the links updated after a rename are a commit of their own (`Update links after renaming page docs/guide -> docs/handbook`). Commits are authored by the acting wiki user and committed by "Fluence Wiki".

Each page links to its history (`/pages/<name>?history`): the list of commits that touched it, following renames. Every revision can be viewed as it was (`?rev=<commit>`) and its changes shown as a diff (`?diff=<commit>`); users with write permission on the page can restore any revision, which saves its content as a new commit. The history views live under the page's own URL, so the page's ACL applies to them.

## Renaming and deleting pages

Renaming a page moves its attachments (`media/<name>/...`) along with it in the same commit, and so its subpages and their attachments if these are to be renamed too. Links in the moved pages, relative ones included, are then updated to lead where they did before; with "Update links" checked, so are links to them in other pages, except in those the user may not write to. A page is never renamed over an existing one: that one has to be deleted or renamed first. Deleting a page deletes its attachments in the same commit. If subpages are not included, they keep their attachments in both cases.

## Pages by title

Besides its name, every page can be reached through its title at `/titles/<slug>`, where the slug is the title (or the last component of the name) lowercased with runs of non-alphanumeric characters replaced by `-`. When several pages share a title, say `alice/calendar`, `bob/calendar`, and `carol/calendar`, the URL `/titles/calendar` shows them one after another, each under a link to the page itself; only pages the visitor may read are included. Fresh installs grant guests read access to `/titles/*`; on an existing installation add that ACL rule to open the view to anonymous visitors.

## User settings

Logged-in users have a settings page (their name in the navigation bar, or `/users/settings`) with preferences that are stored in `meta/users` and apply from any browser: whether pages open in edit or view mode (or follow the site's `open_*_in_edit` options), whether the editor starts in side-by-side preview and/or fullscreen, the delay before the editor stores a draft in the browser (0 disables drafts), and the color scheme (light, dark, or the browser's preference). The same page has a form to change the password; it asks for the current password, and logs the user out of all other browsers.

## Git access over HTTP

Fluence serves the wiki repository over the git smart HTTP protocol at `/repo`, so no separate git hosting is needed:

```bash
git clone http://username@wiki.host:3000/repo
cd repo
# edit pages/*.md, add media/, commit...
git push
```

Files must be named the way the wiki names them, or they are not reachable through it and are left out of its listings: pages are `pages/<name>.md` where the name consists of lowercase letters, digits, and `-`, with `/` separating levels (for example `pages/docs/user-guide.md`), and attachments live under `media/<page name>/` with the same characters plus `.`, in any case. A pushed `pages/README.md` or `pages/My Notes.md` is therefore ignored; rename it to `pages/readme.md` or `pages/my-notes.md`.

Authentication is HTTP Basic with the wiki username and password (git prompts for it, and credential helpers work as usual). After 10 failed logins within 15 minutes from one client address or for one username, further attempts are rejected until the failures age out — over git as if the credentials were wrong, in the login form with an error. Authorization uses the regular ACL, checked against the `/repo` URL: fetching/cloning requires **Read**, pushing requires **Write**. With the default ACLs of a fresh install this means any registered user can clone and pull, admins can also push, and anonymous users have no git access. To change that, add ACL rules on the path `/repo/*` — for example give the `user` group Write on `/repo/*` to let all registered users push, or the `guest` group Read on `/repo/*` to allow anonymous cloning.

Note that git access is all-or-nothing per operation: a clone contains the entire repository and its full history, and a push can modify any page or media file. Per-page ACL rules (such as a `None` rule hiding `/pages/private/*` from some group) are enforced by the wiki UI, but not within git transfers — grant Read/Write on `/repo/*` only to groups that may see and change everything.

Both storage modes accept pushes. In bare mode (the default), pushed commits are simply added to the repository. In working-tree mode, a push also updates the checkout (via git's `receive.denyCurrentBranch=updateInstead`); a push is refused while the checkout has uncommitted changes. Concurrent wiki edits are safe in both modes: wiki commits advance HEAD with compare-and-swap, so a simultaneous push and wiki edit cannot silently overwrite each other.



## Current State / Usability

The Fluence Wiki is usable. On-disk format for data won't change so you will be able to upgrade in the future without trouble.

Important things to have in mind currently:

On a fresh install, the first user to register becomes admin (member of the `admin` group, which can manage users and ACLs); everyone who registers later is a regular user who can read and edit pages and media but not administer the wiki. Registration is open by default and doesn't require any confirmation; set `FLUENCE_REGISTRATION=closed` to disable self-registration, after which only admins can add accounts through the admin interface (only the first user can still register). Admins can also reset the password of any user there, which logs that user out everywhere. The permission scheme can be further configured via both `meta/acl` and the GUI.

Things we have in mind or are working on are listed in [project issues](https://github.com/crystallabs/fluence/issues). Your comments will help us decide on priorities.
