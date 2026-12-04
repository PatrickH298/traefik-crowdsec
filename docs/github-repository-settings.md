# GitHub repository settings

Everything here is set in the GitHub web interface; nothing needs a script or
the API. Do it once, in this order, before merging the first pull request, so
that pull request is already held to the rules.

Two rulesets are importable files in [`.github/rulesets/`](../.github/rulesets/).
The other settings are listed with the reason for each, so you can judge a
change later.

> **Plan limits.** Rulesets are enforced on public repositories on every plan,
> and on private repositories with GitHub Pro, Team or Enterprise. Secret
> scanning and push protection are free for public repositories; private ones
> need GitHub Secret Protection.

## 1. General

**Settings → General**

| Section | Setting | Value | Why |
| --- | --- | --- | --- |
| Features | Wikis | off | Documentation lives in the repository, reviewed like code. |
| Features | Issues | **on** | Renovate's Dependency Dashboard is an issue. |
| Features | Sponsorships, Discussions, Projects | off | Unused surface. |
| Pull Requests | Allow merge commits | off | One way in: squash. |
| Pull Requests | Allow squash merging | on, default message *Pull request title and description* | GitHub signs the squash commit, which the ruleset requires. |
| Pull Requests | Allow rebase merging | off | GitHub cannot sign rebased commits. |
| Pull Requests | Always suggest updating pull request branches | on | The ruleset requires branches to be up to date. |
| Pull Requests | Allow auto-merge | on | Renovate merges CI tooling updates once checks pass. Image and plugin updates wait for your review. |
| Pull Requests | Automatically delete head branches | on | No stale branches. |
| Releases | Enable release immutability | on | A published release (and its tag) can no longer be changed. Hosts deploy tags. |

## 2. Rulesets

**Settings → Rules → Rulesets → New ruleset → Import a ruleset**, once for
each file. Review what the import shows, then **Create**.

### [`main.json`](../.github/rulesets/main.json): the default branch

| Rule | Effect |
| --- | --- |
| Restrict deletions, Block force pushes | `main` cannot be deleted or rewritten. |
| Require linear history | No merge commits. |
| Require signed commits | Every commit on `main` is verified. Squash merges are signed by GitHub, so your own commits need no signing key. |
| Require a pull request before merging | No direct pushes, even for you. Squash only; conversations must be resolved. |
| Required approvals: 0 | You are the only maintainer and cannot approve your own pull requests. Raise it to 1 (and enable *Require review from Code Owners*) as soon as someone else can push. |
| Require status checks to pass, up to date | `Lint`, `Compose config` and `Smoke test` from [`ci.yml`](../.github/workflows/ci.yml) must pass on the branch as it would be merged. |
| Bypass list: empty | Nobody, admins included, skips these rules. For an emergency path, add *Repository admin* with *For pull requests only*: still no direct pushes, but you could merge a red pull request. |

The status check names are the CI job names. If you rename a job, update the
ruleset, or every pull request will wait for a check that never comes.

### [`release-tags.json`](../.github/rulesets/release-tags.json): `v*` tags

Tags matching `v*` can be created only by repository admins, and by nobody
can be moved or deleted. Hosts deploy a tag (see
[deploy-aws.md](deploy-aws.md)), so a tag must always mean the same commit.

## 3. Actions

**Settings → Actions → General**

| Setting | Value | Why |
| --- | --- | --- |
| Actions permissions | *Allow <owner>, and select non-<owner>, actions and reusable workflows* with only *Allow actions created by GitHub* ticked | CI uses `actions/checkout` and nothing else; the lint tools come from PyPI with pinned hashes. |
| Require actions to be pinned to a full-length commit SHA | on | A moved tag cannot change what runs. Renovate keeps the SHAs current. |
| Fork pull request workflows from outside collaborators | *Require approval for all external contributors* | Nobody runs code in your CI without you looking first. |
| Workflow permissions | *Read repository contents and packages permissions* | The default token is read-only; jobs ask for nothing more. |
| Allow GitHub Actions to create and approve pull requests | off | A workflow cannot approve its own changes. |
| Artifact and log retention | 30 days | Enough to debug; less kept around. |

## 4. Advanced Security

**Settings → Advanced Security** (formerly *Code security*)

| Setting | Value | Why |
| --- | --- | --- |
| Private vulnerability reporting | enabled | The route [SECURITY.md](../SECURITY.md) points to. |
| Dependency graph | enabled | Feeds the alerts below. |
| Dependabot alerts | enabled | Renovate reads them and opens security updates immediately, without waiting the usual 3 days. |
| Dependabot security updates | **disabled** | Renovate already does this; both would open duplicate pull requests. |
| Dependabot version updates | none (no `dependabot.yml`) | Same reason. |
| Code scanning → CodeQL analysis | *Default* setup, language *GitHub Actions* | Finds injection and permission problems in workflows. |
| Secret Protection: secret scanning | enabled | Flags credentials committed by mistake. |
| Secret Protection: push protection | enabled | Refuses the push before the secret is in history at all. |

## 5. Renovate

Install the **Renovate** GitHub App (by Mend) from the GitHub Marketplace,
choose **Only select repositories** and pick this repository (and the other
stacks you move to GitHub). It finds [`renovate.json`](../renovate.json) and
starts at once: no onboarding pull request.

What it then does:

- pins and updates image tags and digests in the compose files, the plugin
  version in `compose.yaml`, the action SHAs in workflows and the lint tools;
- waits 3 days after a release before proposing it, when the registry gives
  a release date, as Docker Hub does; an image from a registry that gives
  none, such as GHCR, is proposed at once instead of held back for good
  (`minimumReleaseAgeBehaviour` in `renovate.json`);
- never merges an image or plugin update by itself: each waits for your
  review, and major updates are proposed only after you tick them on the
  Dependency Dashboard issue;
- merges CI tooling updates (action SHAs, lint tools) by itself once the
  required checks pass: they cannot change a host.

Merging here changes no host. A host picks an update up when you deploy it
(see [operations.md](operations.md#updating)).

## 6. Access

**Settings → Collaborators**: no one else needs access. If someone does, give
the least role that works, then raise the ruleset's required approvals.

**Your account** (not this repository): two-factor authentication with a
passkey or security key, and fine-grained personal access tokens scoped to
single repositories if you need tokens at all. Your GitHub account controls
every host deploying from here.
