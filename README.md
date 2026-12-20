# Optimizely DXP Blob Exporter

Export and download the media blobs (images, PDFs and other files) of an Optimizely DXP environment, formerly Episerver DXP, to your local CMS site.

**Images broken after restoring a DXP database locally?** The database only holds references to the media; the files themselves are in Azure Blob Storage in Optimizely's cloud. This tool downloads them, so your local site can read them with `FileBlobProvider`.

- Works with any CMS 12 or CMS 13 project hosted on Optimizely DXP.
- Runs on Windows and macOS (macOS: not tested yet).
- Finds the media container, gets a read-only SAS link through the EpiCloud PowerShell module, and downloads with AzCopy.
- Run it again later and it downloads only new or changed files.

> Unofficial community tool, not supported by Optimizely.

## Quick start

Get the tool, then run the commands below from its folder:

```
git clone https://github.com/Bachhsunkid/optimizely-dxp-blob-exporter.git
cd optimizely-dxp-blob-exporter
```

**1. Create your settings file**

| Windows (PowerShell) | macOS |
|---|---|
| `Copy-Item .env.example .env` | `cp .env.example .env` |

Fill in these three values. Don't have them? See [New to DXP?](#new-to-dxp)

```ini
DXP_PROJECT_ID=
DXP_CLIENT_KEY=
DXP_CLIENT_SECRET=
```

`.env` is ignored by git. Keep your secret there and nowhere else.

**2. Download**

| Windows | macOS |
|---|---|
| `.\get-blobs.cmd` (or double-click it) | `bash get-blobs.sh` |

Before downloading, the tool shows the project, environment and target folder and asks you to confirm. If AzCopy is missing, it offers to install it. To preview without downloading, add `-DryRun`.

**3. Point your site at the files (first time only)**

The tool ends by printing the setting with your real path. Merge it into your site's `appsettings.Development.json`, then restart the site:

```json
"EPiServer": { "Cms": { "FileBlobProvider": { "Path": "C:\\Users\\you\\dxp-blobs\\<project id>\\integration" } } }
```

**Next time** you restore a newer database, repeat step 2 only. It downloads new and changed files and never deletes local ones.

## New to DXP?

### Get your project id, key and secret

1. Open the [PaaS Portal](https://paasportal.episerver.net/) and your project. No access? Ask your tech lead to add you.
2. Copy the **project id**: the GUID in the address bar, also shown on the **API** tab. You can paste the whole address into `DXP_PROJECT_ID`.
3. On the **API** tab, click **Add API credentials**. Name it (for example `anna local blobs`), tick **Integration** only, and save.
4. Copy the **key** and **secret** right away. The secret is shown only once; if you lose it, delete the credential and create a new one.

Create your own credential instead of reusing the one from the deployment pipeline. You can then delete yours at any time without breaking deployments.

### Words you will meet

| Word | Meaning |
|---|---|
| DXP | Optimizely's cloud hosting. A project has the environments Integration, Preproduction and Production. |
| PaaS Portal | The website where you manage a DXP project: deployments, databases, API credentials. |
| Blob | A media file (image, PDF...) uploaded to the CMS. |
| Storage container | The cloud folder that holds an environment's blobs, often called `mysitemedia`. |
| FileBlobProvider | The part of the CMS that reads blobs from a local folder. `Path` is that folder. |
| SAS link | A temporary download link. The tool requests a read-only one that expires after 4 hours. |

## Reference

### What it replaces

| By hand | The tool |
|---|---|
| Install EpiCloud and AzCopy | Checks both. A missing EpiCloud module is installed for your user without asking; AzCopy is installed only if you agree |
| `Get-EpiStorageContainer` | Finds the media container and skips the others (logs, `bacpacs`, `sourcemaps`) |
| `Get-EpiStorageContainerSasLink` | Requests a read-only link |
| `azcopy sync "<sas link>" "<folder>" --delete-destination=false` | Runs it, then checks that the result looks like CMS blobs |

### Options and settings

A value is taken from the first place that has one: **option > environment variable > `.env` > default**.

| Option | Setting (`.env` or environment variable) | Default |
|---|---|---|
| `-ProjectId` | `DXP_PROJECT_ID` | required |
| | `DXP_CLIENT_KEY` | required |
| | `DXP_CLIENT_SECRET` | required |
| `-Environment` | `DXP_ENVIRONMENT` | `Integration` |
| `-Container` | `DXP_BLOB_CONTAINER` | found automatically; asks if there are several |
| `-Destination` | `DXP_BLOB_DESTINATION` | `~/dxp-blobs/{project}/{env}` |

Destinations accept `/` or `\`, `~`, and the tokens `{home}`, `{env}`, `{container}` and `{project}`.

| Option | Effect |
|---|---|
| `-DryRun` | Show what would be downloaded, change nothing |
| `-ListContainers` | List the environment's storage containers and stop |
| `-Mode Copy` | Download everything again and overwrite local files |
| `-RetentionHours 8` | Keep the download link valid for longer (1-24 hours, default 4) |
| `-NoPrompt` | Never ask: start without confirmation, fail if a required value is missing. AzCopy is not installed; a missing EpiCloud module still is |
| `-Force` | Skip the confirmation before the download, also for Production |

Options go after the launcher:

```powershell
.\get-blobs.cmd -Environment Preproduction -DryRun
```

### Automation

Set `DXP_PROJECT_ID`, `DXP_CLIENT_KEY` and `DXP_CLIENT_SECRET` as environment variables and add `-NoPrompt` (for Production also `-Force`). The exit code is 0 on success and 1 on failure.

### Use it with several projects

Nothing in the tool is tied to one project; `.env` decides which one is used. To switch, change the three required values in `.env`. If you switch often, keep one copy of this folder per project, each with its own `.env`.

By default each project and environment downloads to its own folder, so their files never mix. If you set `DXP_BLOB_DESTINATION`, keep `{project}` and `{env}` in it for the same reason.

## Troubleshooting

| What you see | What to do |
|---|---|
| `401` or `403` | The key or secret is wrong or incomplete, or the credential does not have that environment ticked. Create a new credential. |
| `404` | Check `DXP_PROJECT_ID` and the environment name. |
| The wrong project is used | Answer `n` at the confirmation. The `[1/4] Settings` step shows where the project id came from. An environment variable overrides `.env`. |
| Every image is still broken | Restart the site. Check that `Path` is the folder that directly contains the folders with 32-character names. |
| Some images are missing | The database and the blobs are from different environments or dates. Use a recent database from the same environment. |
| One image is damaged, or you changed it locally | Sync keeps local files that are newer than the cloud copy. Run with `-Mode Copy` to download everything again. |
| The download stopped halfway | Run it again; finished files are skipped. If the link expired, add `-RetentionHours 12`. |
| "Running scripts is disabled" (Windows) | Start it with `get-blobs.cmd`, not the `.ps1` file. |
| `pwsh: command not found` (macOS) | Start it with `get-blobs.sh`; it offers to install PowerShell 7. |

## Security

- `.env` holds your secret in plain text. Never commit or share it. Tick only the environment you need on the credential, and delete it in the PaaS Portal when you are done.
- Production media can contain personal data (GDPR). The tool asks before downloading it; go ahead only if your project has agreed to it.

## License

[MIT](LICENSE)
