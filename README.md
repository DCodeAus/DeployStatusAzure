# Deployment Status Page for WebSphere / Liberty (Azure Pipelines)

> **In one sentence:** every time an Azure pipeline deploys an EAR to a WebSphere or Liberty box, a small extra step writes down *what* was deployed, *where*, *by whom* and *whether it came up*, on one shared page that anyone in the project can open.

**Who it's for:** teams that deploy EAR files to IBM WebSphere (traditional) or Liberty on Linux/Unix from Azure Pipelines, and want one place that answers "what's deployed where?" without logging on to servers or digging through pipeline runs. The script itself is plain bash, so it also works from Jenkins, GitLab or by hand ([section 15](#15-running-it-outside-azure-pipelines)).

**Requirements, in short:** a self-hosted Linux build agent with `bash`, `git`, `curl`, `awk` and `sort`; an Azure Repos repository (or branch) the pipeline can push to; and, optionally, a health page on each app. Nothing is installed on the WebSphere / Liberty servers. Full details are in [section 5.1](#51-prerequisites).

**Licence:** MIT, see [Licence](#licence).

![Where each piece runs: Nexus → Azure Pipelines agent → scp to the WebSphere boxes → deploy-status.sh records it and pushes to the deploy-status repo in Azure Repos, which shows DEPLOYMENTS.md in the browser](docs/images/1-how-it-fits.svg)

---

## Contents

- [Quick summary (read this first)](#quick-summary-read-this-first)
1. [Why this exists](#1-why-this-exists)
2. [What the status page shows](#2-what-the-status-page-shows)
3. [How it works](#3-how-it-works)
4. [Words used in this document](#4-words-used-in-this-document)
5. [One-time setup (done once per Azure DevOps project)](#5-one-time-setup-done-once-per-azure-devops-project)
6. [Adding the status step to a deploy pipeline](#6-adding-the-status-step-to-a-deploy-pipeline)
   - [6B. Alternative: keep everything in your own pipeline repository](#6b-alternative-keep-everything-in-your-own-pipeline-repository)
7. [Template reference: record-deploy.yml](#7-template-reference-record-deployyml)
8. [Health checks explained](#8-health-checks-explained)
9. [Day-to-day use](#9-day-to-day-use)
10. [Frequently asked questions](#10-frequently-asked-questions)
11. [Troubleshooting](#11-troubleshooting)
12. [Script reference: deploy-status.sh](#12-script-reference-deploy-statussh)
13. [Optional: full deploy template for new pipelines](#13-optional-full-deploy-template-for-new-pipelines)
14. [What's in this repository](#14-whats-in-this-repository)
15. [Running it outside Azure Pipelines](#15-running-it-outside-azure-pipelines)
16. [Known limitations and what has been tested](#16-known-limitations-and-what-has-been-tested)
- [Licence](#licence)

---

## Quick summary (read this first)

- **What it is.** A shared page, `DEPLOYMENTS.md`, kept in the Azure Repos repository **`deploy-status`**. It lists every application, the build that's deployed in every environment (DEV, PRE-PROD, PROD…) and on every box (line1, line2…), who deployed it and when, and whether its health check passed.
- **How it gets updated.** Each deploy pipeline has one extra block of YAML at the end, which calls the shared **`record-deploy.yml` template**. That template runs the bash script **`deploy-status.sh`**. It runs after the EAR has been copied and the server restarted (after `post-release.sh`), and updates the page.
- **What it doesn't do.** It doesn't deploy anything, it doesn't touch the WebSphere boxes (except an optional read-only health check), and **it can't fail or slow down a release**: if the status update has a problem, the step shows a warning and the release carries on.
- **What you need to do:**
  - **If you own a deploy pipeline:** follow [section 6](#6-adding-the-status-step-to-a-deploy-pipeline). It takes about 10 minutes per pipeline.
  - **If you just want to know what's deployed:** open **Repos → deploy-status → `DEPLOYMENTS.md`** (or the project wiki), described in [section 2](#2-what-the-status-page-shows).
  - **If you're setting it up for the first time:** follow [section 5](#5-one-time-setup-done-once-per-azure-devops-project).

### Two ways to set it up

| | **Option A: shared `deploy-status` repo** (sections 5 and 6) | **Option B: everything in your own repo** ([section 6B](#6b-alternative-keep-everything-in-your-own-pipeline-repository)) |
|---|---|---|
| Where the tooling lives | Once, in a separate `deploy-status` repo | In your pipeline repo's `scripts/` folder |
| Where the page lives | `main` of the `deploy-status` repo | A dedicated **`deploy-status` branch** of your own repo |
| What a pipeline adds | `resources` block + template call | One `bash:` step calling `scripts/record-deploy.sh` |
| Access needed | Read/push on a second repo | Push to **one branch** of your own repo only |
| Best when | Many pipelines in many repos share one page | Pipelines run from one repo and may only touch that repo |

**Not sure which?** If your pipelines all run from one repository and are only allowed to touch that repository, use Option B. Otherwise Option A keeps one page for many repositories.

### The two pieces, in plain terms

| Piece | What it is | Who touches it |
|---|---|---|
| **`deploy-status.sh`** | A **bash script**. It does the actual work: health check, update the data, rebuild the page, push it | Nobody, day to day. It lives in the `deploy-status` repo and the template runs it for you |
| **`templates/record-deploy.yml`** | An **Azure Pipelines step template**: a reusable block of YAML steps, stored once in the `deploy-status` repo. It fetches the status repo and runs `deploy-status.sh` once per box, with the safety settings already in place | **Pipeline owners**, who reference it from their pipeline with about 10 lines of YAML |

So you **don't** add another `.sh` file to each pipeline repository, and you **don't** call the script directly. Each pipeline **references the template**, and the template calls the script. A fix or improvement to the template or script reaches every pipeline on its next run.

---

## 1. Why this exists

This tool assumes a common setup: applications are packaged as EAR files and stored in an artifact repository such as Nexus, and Azure YAML pipelines deploy them. Each pipeline:

1. downloads the EAR from Nexus,
2. copies it with `scp` into the monitored directory on each WebSphere / Liberty box (Linux/Unix), and
3. runs a restart script (called `post-release.sh` in the examples here), which restarts the server with `systemctl`. Liberty picks the file up by hot deploy.

This works, but it leaves several questions hard to answer:

- *"Which build of shop is on PRE-PROD right now?"*
- *"Are line1 and line2 in PROD running the same build?"*
- *"Who deployed to UAT this morning, and did it come up?"*

Without a tool like this, answering them means digging through pipeline runs or logging on to the boxes. This tool records the answer **at the moment of each deploy**, in one place everyone can read.

---

## 2. What the status page shows

The page is the file **`DEPLOYMENTS.md`** in the **`deploy-status`** repository. Open it in Azure DevOps under **Repos → Files → deploy-status → DEPLOYMENTS.md**. If the wiki is set up ([step 5.4](#54-optional-show-the-page-in-the-project-wiki)), it's also under **Overview → Wiki**.

![Example DEPLOYMENTS.md: overview of apps by environment, one table per environment, recent deploys](docs/images/4-example-page.svg)

The page has four parts, top to bottom.

### 2.1 Header and warning banner

- **"Last updated"** is the time (UTC) of the most recent change to the page.
- If any box is failing its health check, a red banner says how many, e.g. **"❌ 1 deployment(s) failing their health check."** If you only look at one thing, look at this.

### 2.2 Overview table

One row per application, one column per environment. Each cell shows the build currently deployed there.

- **⚠️ next to a cell** means the boxes in that environment are **not all on the same build**, e.g. PRE-PROD line1 has `1.4.1-b110` and line2 has `1.4.2-b118`. That's normal in the middle of a rolling deploy, but if it stays like that, something was missed.
- **"—"** means the application has never been recorded in that environment.

### 2.3 One table per environment

Environments appear in the order DEV → SIT → UAT → PRE-PROD → PROD; any others come after, alphabetically. Each table has one row per application per box:

| Column | Meaning |
|---|---|
| **App** | Application name, e.g. `shop` |
| **Line** | Which line / cluster member, e.g. `line1`. Shows "—" if the environment has only one box |
| **Host** | The server the EAR was copied to |
| **Build** | The build that was deployed. **Click it to open the Azure Pipelines run** that deployed it |
| **Deployed (UTC)** | When the deploy was recorded |
| **By** | Who ran the pipeline (from Azure DevOps) |
| **Health** | ✅ **UP**: the health page answered correctly. ❌ **DOWN**: it didn't, and the reason is shown (e.g. `HTTP 503`). ➖ **n/a**: the app has no health check configured, which is *not* a failure |
| **Checked (UTC)** | When the health check last ran: at deploy time, or by the hourly recheck |

### 2.4 Recent deploys

The last **3** deploys across everything, newest first. This shows at a glance what changed most recently.

### 2.5 Build numbers

A build can be **any text**, whatever each project uses: `118`, `1.4.2-b118`, `release2026`, `Release 2026 Q3`. The page stores and compares it exactly as written, and nothing assumes it's a number.

---

## 3. How it works

### 3.1 The big picture

Look at the diagram at the top of this document:

1. **Nexus** holds the EAR files.
2. **The Azure Pipelines agent** (a self-hosted Linux agent) runs the pipeline. It downloads the EAR, copies it to the boxes, and runs `post-release.sh` to restart them. **These are your existing steps and they don't change.**
3. **At the end of the pipeline, the new status steps run on the same agent.** They come from the `record-deploy.yml` template, which calls the script `deploy-status.sh`.
4. The script optionally checks the app's **health page**, updates the status files, and **pushes them to the `deploy-status` repository** in Azure Repos.
5. **Azure Repos displays `DEPLOYMENTS.md`** as a formatted page.

> **Nothing is installed on the WebSphere / Liberty boxes.** The status step runs entirely on the build agent. At most, it makes an HTTP request to the app's health page.

### 3.2 What happens inside one status step

![What one record run does: health check, lock, git sync, upsert row, append history, regenerate page, commit and push, retrying if another pipeline pushed first](docs/images/2-record-steps.svg)

For each box that was deployed to, the step:

1. **Runs the health check**, if one is configured. It keeps retrying while the server starts up (details in [section 8](#8-health-checks-explained)).
2. **Takes a lock**, so two updates on the same agent can't interfere.
3. **Fetches the latest version** of the `deploy-status` repository.
4. **Updates that box's row** in `deployments.tsv`. Each row is identified by **app + environment + line + host**. If the row exists (a redeploy to the same box), it is **replaced**; otherwise a new row is added. So the page always shows what's on each box **now**, not a growing list.
5. **Appends a line** to `deploy-history.tsv`, which feeds "Recent deploys".
6. **Regenerates `DEPLOYMENTS.md`** from those two files. The page is never edited directly.
7. **Commits and pushes** to `deploy-status`. The commit message ends with `[skip ci]`, so these commits never trigger a pipeline.
8. **If the push is rejected** because another pipeline pushed first, it goes back to step 3, re-applies its change on top of the newer version and pushes again (up to 5 times). **Two pipelines deploying at the same moment can't overwrite each other.**

### 3.3 Safety rules built into the template

- **It only runs if everything before it succeeded** (`condition: succeeded()`). A failed deploy is never recorded as if it had worked.
- **It can't fail the pipeline.**
  - A DOWN health check is recorded on the page and doesn't affect the step at all.
  - If the status update itself breaks (repo unreachable, no permission…), the error becomes a ⚠️ **warning** in the run summary, and the step and run stay **green**.
  - As a last safety net, `continueOnError: true` catches anything else (e.g. the time limit). In that case the step turns orange and the run shows **"Partially succeeded"**, but later stages still run.
  - The one exception is if you deliberately set `failOnUnhealthy: true` (or `--strict`).
- **It has a time limit** (`timeoutInMinutes`, default 10 per box), so a hanging health check can't hold up a release.

### 3.4 Where the data lives

Everything is in the Azure Repos repository **`deploy-status`**:

| File | What it is | Edit by hand? |
|---|---|---|
| `DEPLOYMENTS.md` | **The status page** | **No.** It's regenerated on every update |
| `deployments.tsv` | The data the page is built from: one line per app/environment/line/host | Only in an emergency (see [9.6](#96-fixing-a-mistake)) |
| `deploy-history.tsv` | The last 500 deploys | No |
| `deploy-status.sh` | The script | Only to change behaviour, via a normal reviewed commit |
| `templates/`, `pipelines/` | The Azure Pipelines templates and pipelines | As above |
| `README.md`, `docs/` | This documentation | Yes |

The repository's own history is a full audit trail: every deploy is one commit, e.g. `deploy: shop 1.4.2-b118 -> PRE-PROD/line1 (app01) [health: PASS] [skip ci]`.

---

## 4. Words used in this document

| Word | Meaning here |
|---|---|
| **App** | One application / EAR, e.g. `shop`. The name shown on the page |
| **Build** / **version** | The version deployed, as known in Nexus, e.g. `118` or `release2026` |
| **Environment** | DEV, SIT, UAT, PRE-PROD, PROD… Always stored in UPPER CASE |
| **Line** | One of several boxes serving the same environment, e.g. `line1`, `line2`. Optional |
| **Host** / **box** | The Linux/Unix server running WebSphere or Liberty, e.g. `app01.example.com` |
| **Target** | One line + host pair in the template, i.e. one box you deployed to |
| **Status repo** | The Azure Repos repository `deploy-status`, which holds the page, the data and the tooling |
| **Step template** | A reusable block of Azure Pipelines YAML steps, stored in one repository and referenced from many pipelines (`- template: file.yml@repo`) |
| **Health check** | An optional HTTP request to the app's health/status page after deploy, to confirm it came up |
| **Record** | What the status step does: write one deploy onto the page |

---

## 5. One-time setup (done once per Azure DevOps project)

Someone with project-administrator rights does this once. After that, each pipeline owner only needs [section 6](#6-adding-the-status-step-to-a-deploy-pipeline).

### 5.1 Prerequisites

| Item | Requirement |
|---|---|
| **Build agent** | A **self-hosted Linux agent** (the one the deploy pipelines already use). It needs `bash`, `git`, `curl`, `awk` and `sort`, which every standard Linux agent has. Microsoft-hosted agents usually can't reach servers on a private network |
| **Locked-down agents** | You don't need to log on to the agent. Your existing pipeline already proves most requirements: `checkout: self` uses `git`, `bash:` steps use bash, and a curl-based Nexus download uses `curl`. On every run, the script also checks for everything it needs **before** doing anything. If something is missing, the log says exactly what, e.g. `missing required command(s): curl - ask the agent administrators to install them`, and the pipeline still stays green with a warning |
| **Azure DevOps rights** | Permission to create a repository and change its security settings |
| **WebSphere boxes** | Nothing. If you use health checks, the agent must be able to reach the health page over HTTP(S), or see [8.6](#86-when-the-agent-cant-reach-the-app-port) |

### 5.2 Create the `deploy-status` repository

The status repository holds both **the tooling** (script and templates) and **the generated page**. The easiest way to create it is to import this repository:

1. In Azure DevOps, go to **Repos**. Open the repository drop-down at the top and choose **Import repository**.
2. **Clone URL:** `https://github.com/DCodeAus/DeployStatusAzure.git`
3. **Name:** `deploy-status`. Other pipelines reference this exact name.
4. Click **Import**.

You should now have a `deploy-status` repository containing `deploy-status.sh`, `templates/`, `pipelines/`, `docs/` and this `README.md`, on branch `main`.

> **Alternative without importing:** create an empty repository called `deploy-status` (with a README so `main` exists), then copy in `deploy-status.sh`, the `templates/` folder and the `pipelines/` folder, and commit.

> **Keep this repository for status only.** Before each update, the status step resets its copy of the repository to the latest `main`. Don't use it as a working area for anything else.

### 5.3 Allow pipelines to push to it

Pipelines run as a special Azure DevOps identity called the **build service**. It needs permission to push the updated page:

1. Go to **Project settings** (bottom left) → **Repositories** → select **deploy-status** → **Security** tab.
2. In the user list, find **`<Your Project Name> Build Service (<your organisation name>)`**.
3. Set **Contribute** to **Allow**. It saves automatically.
4. **Branch policies:** make sure `main` in `deploy-status` has **no** "require a pull request" policy. The pipelines push to it directly. (Branch policies are under **Repos → Branches → main → … → Branch policies**.)

> **"Protect access to repositories in YAML pipelines".** If this project setting is on (under Project settings → Pipelines → Settings), the first time each pipeline runs with the status step, Azure pauses it with **"This pipeline needs permission to access a resource"**. Click **View → Permit**. This happens once per pipeline.

### 5.4 (Optional) Show the page in the project wiki

This lets people find the page under **Overview → Wiki** without browsing repositories:

1. Go to **Overview → Wiki**. From the wiki drop-down, choose **Publish code as wiki**.
2. **Repository:** `deploy-status`. **Branch:** `main`. **Folder:** `/`. **Wiki name:** e.g. `Deployment Status`.
3. Click **Publish**.

The wiki then shows `DEPLOYMENTS.md` (the page) and `README.md` (this guide), and updates automatically after every deploy.

### 5.5 (Optional, recommended) Hourly health recheck

A health check on its own only tells you the app was up **at deploy time**. To keep the ✅ / ❌ column current, set up the scheduled recheck pipeline. It's already in the repository:

1. Open `pipelines/status-recheck.yml` in the `deploy-status` repository. Check two values:
   - `cron`: how often it runs (default: every hour, UTC);
   - `pool`: the agent pool name (default `my-linux-pool`). Change it to the pool your deploy pipelines use.
2. Go to **Pipelines → New pipeline → Azure Repos Git → deploy-status → Existing Azure Pipelines YAML file**, pick `/pipelines/status-recheck.yml`, and **Save** (or Run).
3. Optionally rename it to e.g. **"Deployment status – health recheck"**.

Each run re-tests every health check stored on the page (same URL and settings as at deploy time) and updates the Health and Checked columns. Apps without a health check are left as n/a.

> If any app uses `--health-via-ssh` ([8.6](#86-when-the-agent-cant-reach-the-app-port)), uncomment the `variables` block and the `InstallSSHKey` task in that file so the recheck can ssh to the boxes.

**One-time setup is now complete.**

---

## 6. Adding the status step to a deploy pipeline

Do this once for each deploy pipeline. You'll edit that pipeline's YAML file (e.g. `azure-pipelines.yml`) in three places. You don't add any script to the pipeline's repository: the YAML references the shared template, and the template runs the script.

### 6.1 Before you start: gather these values

| What you need | Example | Where to find it in your pipeline |
|---|---|---|
| **App name** | `shop` | Whatever you call the application. This is what appears on the page |
| **Version variable** | `$(earVersion)` | The variable or parameter your pipeline already uses to download the EAR from Nexus. You might see it as `$(version)`, `${{ parameters.version }}`, `$(Build.BuildNumber)`… Use **the same one** |
| **Environment name** | `PRE-PROD` | The stage or environment being deployed to |
| **Boxes** | `app01.example.com` (line1), `app02.example.com` (line2) | The hosts your pipeline `scp`s to. Use **the same spelling every time** (short name *or* full name, not a mix) |
| **Health page** (optional) | `https://app01.example.com:9443/shop/health` | Ask whoever looks after the app. Leave it out if there isn't one |
| **Your project name** | `WAS Deploys` | Shown at the top of Azure DevOps |

### 6.2 Change 1: tell the pipeline about the `deploy-status` repository

Add this `resources` block near the top of the YAML file, at the same level as `trigger:`, `stages:`, `jobs:` or `steps:`. If the file already has `resources: repositories:`, add just the `- repository:` entry to the existing list.

```yaml
resources:
  repositories:
    - repository: deploystatus          # a short alias used below; leave as is
      type: git                          # "git" = Azure Repos in this organisation
      name: YourProject/deploy-status    # <-- your project name / deploy-status
```

### 6.3 Change 2: make your own repository's checkout explicit

> **Why this is needed.** The status step checks out the `deploy-status` repository. When a job has **any** checkout step, Azure stops doing its automatic checkout of your own repository, and when it has **two**, it puts each in its own sub-folder. Without this change, a job that uses files from its own repo (for example `post-release.sh`) might not find them.

**Which case are you?**

- **The job is a normal `job:` (or just `steps:`) and uses files from its own repository.** Add this as the **very first step** of the job:

  ```yaml
  - checkout: self
    path: s          # keeps your repository exactly where it was ($(Build.SourcesDirectory))
  ```

  If the job **already** has a `- checkout: self` step, just add `path: s` to it.

- **The job is a `deployment:` job.** Deployment jobs don't check out any repository automatically. If yours already works without a checkout step, **you don't need to change anything**.

- **You don't want to touch checkouts at all.** Skip this change and set `getStatusRepo: clone` in the template call (see [7.3](#73-how-the-template-gets-the-status-repo-getstatusrepo)). It then fetches the status repository with `git clone` rather than a checkout step, so your checkouts stay exactly as they are. *Caveat:* this only works if "Protect access to repositories in YAML pipelines" is **off** for the project.

### 6.4 Change 3: add the status step after your release steps

Add the template call **in the same job, after the step that runs `post-release.sh`** (the systemd restart), so it's the last thing the job does:

```yaml
    # ... your existing steps: download EAR, scp to boxes, post-release.sh (systemctl restart) ...

    - template: templates/record-deploy.yml@deploystatus
      parameters:
        app: shop                       # <-- app name for the page
        version: $(earVersion)             # <-- the SAME version variable you deploy with
        environment: PRE-PROD              # <-- environment name
        targets:                           # <-- every box this job deployed to
          - { line: line1, host: app01.example.com }
          - { line: line2, host: app02.example.com }
        healthUrl: https://{host}:9443/shop/health    # optional; {host} is filled in per box
        healthArgs: --expect UP --insecure               # optional; see section 8
```

Notes:

- **One box with no line:** write `- { host: dev01.example.com }`.
- **No health page:** delete the `healthUrl` and `healthArgs` lines. The page then shows ➖ n/a for this app.
- **If the pipeline deploys to several environments** (one stage each), add the template call at the end of **each** stage's deploy job, with that stage's environment and boxes.
- **Why after the restart?** The new build only runs once the server has restarted. If the step ran earlier, the health check could see the **old** build still running, and the page would claim the new build is up when it isn't.

### 6.5 A complete before-and-after example

**Before** (a typical existing pipeline):

```yaml
trigger: none

parameters:
  - name: earVersion
    displayName: EAR version
    type: string

stages:
  - stage: PRE_PROD
    jobs:
      - job: deploy
        pool: { name: my-linux-pool }
        steps:
          - bash: ./scripts/download-ear.sh "${{ parameters.earVersion }}"
          - bash: ./scripts/copy-ear.sh app01.example.com app02.example.com
          - bash: ./scripts/post-release.sh app01.example.com app02.example.com      # systemctl restart
```

**After** (the three changes are marked `NEW`):

```yaml
trigger: none

parameters:
  - name: earVersion
    displayName: EAR version
    type: string

resources:                                         # NEW (change 1)
  repositories:
    - repository: deploystatus
      type: git
      name: YourProject/deploy-status

stages:
  - stage: PRE_PROD
    jobs:
      - job: deploy
        pool: { name: my-linux-pool }
        steps:
          - checkout: self                         # NEW (change 2)
            path: s
          - bash: ./scripts/download-ear.sh "${{ parameters.earVersion }}"
          - bash: ./scripts/copy-ear.sh app01.example.com app02.example.com
          - bash: ./scripts/post-release.sh app01.example.com app02.example.com      # systemctl restart

          - template: templates/record-deploy.yml@deploystatus             # NEW (change 3)
            parameters:
              app: shop
              version: ${{ parameters.earVersion }}
              environment: PRE-PROD
              targets:
                - { line: line1, host: app01.example.com }
                - { line: line2, host: app02.example.com }
              healthUrl: https://{host}:9443/shop/health
              healthArgs: --expect UP --insecure
```

### 6.6 Run it and check

1. Commit the YAML change and run the pipeline as normal.
2. If Azure shows **"This pipeline needs permission to access a resource"**, click **View → Permit** (first run only; see [5.3](#53-allow-pipelines-to-push-to-it)).
3. At the end of the run you'll see new steps named **"Status page: get deploystatus"** and **"Status page: record shop on app01.example.com"** (one per box). They should be green.
   - If the run summary shows a ⚠️ **"Status page not updated"** warning, or a step is **orange**, the release itself still succeeded. Open the step's log and check [Troubleshooting](#11-troubleshooting).
4. Open **Repos → deploy-status → DEPLOYMENTS.md**. Your app and boxes should be listed with the version you just deployed.

### 6.7 Checklist for each pipeline

- [ ] `resources: repositories:` contains `deploystatus` → `YourProject/deploy-status`
- [ ] Your own repository's checkout is handled (`checkout: self` + `path: s`, or a deployment job, or `getStatusRepo: clone`)
- [ ] The template call is **after** `post-release.sh`, in the same job
- [ ] `version:` uses the **same** variable as the Nexus download
- [ ] `targets:` lists **every** box that job deployed to, spelled consistently
- [ ] The health URL (if any) is the real health page, with no passwords in it
- [ ] The first run was permitted, and the steps are green
- [ ] The app appears correctly on `DEPLOYMENTS.md`

---

## 6B. Alternative: keep everything in your own pipeline repository

Use this if your deploy pipelines all run from **one repository** and are only allowed to access **that** repository. Nothing outside your repo is involved. The tooling sits in your `scripts/` folder, and the page is stored on a separate **`deploy-status` branch** of the same repo, so `main` and your code history are never touched.

### 6B.1 How it works

```
your-repo
├── main  (your code, untouched)
│   └── scripts/
│       ├── post-release.sh          ← existing
│       ├── deploy-status.sh         ← added: does the work
│       └── record-deploy.sh         ← added: the one you call from the pipeline
│
└── deploy-status  (separate branch, only the status step writes here)
    ├── DEPLOYMENTS.md               ← THE STATUS PAGE
    ├── deployments.tsv
    └── deploy-history.tsv
```

When the pipeline runs `scripts/record-deploy.sh`, the wrapper:

1. **Makes sure the `deploy-status` branch exists.** On the very first run it creates an empty one. That branch shares no history or files with `main`.
2. **Checks that branch out into a separate temporary folder** (a *git worktree*), so the pipeline's own checkout is **never changed**. It uses the same credentials as your checkout.
3. **Calls `deploy-status.sh`**, which health-checks, updates the page and pushes to the `deploy-status` branch. Exactly as in [section 3.2](#32-what-happens-inside-one-status-step), it retries if another pipeline pushed at the same moment.
4. **Removes the temporary folder.**

### 6B.2 One-time setup

**Step 1: add the two scripts to your repo.**
Copy `deploy-status.sh` and `scripts/record-deploy.sh` from this repository into your repo's `scripts/` folder. **They must be in the same folder.** Commit them with the executable bit set:

```bash
cp deploy-status.sh scripts/record-deploy.sh <your-repo>/scripts/
cd <your-repo>
git add --chmod=+x scripts/deploy-status.sh scripts/record-deploy.sh
git commit -m "Add deployment status page scripts"
```

You can rename `record-deploy.sh` if you like, as long as it stays next to `deploy-status.sh`.

**Step 2: create the `deploy-status` branch.**
The first pipeline run can create it, but only if the build service has **Create branch** permission on the repo. To avoid granting that, have someone create it once by hand:

```bash
git clone https://dev.azure.com/<org>/<project>/_git/<your-repo> status-setup
cd status-setup
git checkout --orphan deploy-status          # a new branch with no history
git rm -rf -q .                              # empty it (this does not affect main)
git commit --allow-empty -m "Create deploy-status branch [skip ci]"
git push origin deploy-status
cd .. && rm -rf status-setup
```

**Step 3: let the pipeline push to that branch, and only that branch.**

1. Go to **Repos → Branches**, find **`deploy-status`**, click **… → Branch security**.
2. Select **`<Project name> Build Service (<org name>)`**.
3. Set **Contribute** to **Allow**.

This permission applies to the `deploy-status` branch only. `main` and every other branch keep their existing rules.

**Step 4: check branch policies.**
Make sure `deploy-status` has **no** branch policies (no required pull requests or reviewers). Policies on `main` are unaffected and can stay as they are.

### 6B.3 Changes to each pipeline

**Change 1: allow the checkout to push.** Your pipeline already has a `checkout: self` step. Add one line:

```yaml
- checkout: self
  persistCredentials: true      # NEW: lets record-deploy.sh push to the deploy-status branch
```

There's only one checkout, so there's no `path: s` issue as there is in Option A.

**Change 2: add the status step after `post-release.sh`.** Call the script once per box:

```yaml
    # ... your existing steps, ending with post-release.sh (systemctl restart) ...

    - bash: |
        scripts/record-deploy.sh --app shop --build "$(earVersion)" --env PRE-PROD \
          --line line1 --host app01.example.com \
          --health-url https://app01.example.com:9443/shop/health --expect UP --insecure \
          || echo "##vso[task.logissue type=warning]Status page not updated for app01 - see log above"

        scripts/record-deploy.sh --app shop --build "$(earVersion)" --env PRE-PROD \
          --line line2 --host app02.example.com \
          --health-url https://app02.example.com:9443/shop/health --expect UP --insecure \
          || echo "##vso[task.logissue type=warning]Status page not updated for app02 - see log above"
      displayName: Record deploy on status page
      condition: succeeded()       # only record if the deploy worked
      continueOnError: true        # safety net, e.g. if the step hits its time limit
      timeoutInMinutes: 10         # hard time limit
```

- Replace `$(earVersion)` with **the same variable you use to download the EAR** from Nexus.
- **No health page?** Leave out the `--health-url`, `--expect` and `--insecure` options.
- Every option from [section 12](#12-script-reference-deploy-statussh) can be added, e.g. `--health-timeout 300`. **Don't add `--strict`**: it's the one option that turns a DOWN health check into a failure.
- **Keep the `|| echo "##vso[task.logissue type=warning]…"` on every line, and keep `condition`, `continueOnError` and `timeoutInMinutes`.** Together they make sure the status step can never fail your pipeline. See below.

#### What happens if something goes wrong

| Situation | The status step shows | The pipeline run |
|---|---|---|
| Everything works | ✅ green | ✅ **green** (Succeeded) |
| The app's health check fails (app is DOWN) | ✅ green. DOWN is recorded **on the page** | ✅ **green** |
| The status update itself breaks (no permission, git error, branch missing…) | ✅ green, with a ⚠️ **yellow warning** in the run summary: *"Status page not updated for … - see log above"* | ✅ **green**. Later stages run as normal |
| The step hits its 10-minute time limit | 🟠 orange (Azure stops the step, so the `\|\|` line can't run; `continueOnError` catches it) | 🟠 **Partially succeeded**. Later stages still run |

How it works:

- **`|| echo "##vso[task.logissue type=warning]…"`**: if `record-deploy.sh` fails, this line runs instead. It turns the failure into a **warning** that Azure shows in the run summary, and the step still ends successfully. You can still see the problem without the run going red or orange.
- **`continueOnError: true`** is the safety net for anything the `||` can't catch. In practice that's the time limit: when Azure stops a step for taking too long, nothing inside the step gets to run.
- **`condition: succeeded()`** means the step is skipped entirely if the deploy failed, so a failed deploy is never recorded as if it worked.
- **`timeoutInMinutes: 10`** means a hanging health check can't hold up the release. Keep it above any `--health-timeout` you set (default 3 minutes per box).
- If your pipeline deploys to several environments (one stage each), add this step at the end of each stage's deploy job, with that stage's environment and boxes.

**A full before-and-after example:**

```yaml
# BEFORE
steps:
  - checkout: self
  - bash: ./scripts/download-ear.sh "$(earVersion)"
  - bash: ./scripts/copy-ear.sh app01.example.com app02.example.com
  - bash: ./scripts/post-release.sh app01.example.com app02.example.com      # systemctl restart

# AFTER
steps:
  - checkout: self
    persistCredentials: true                                        # NEW
  - bash: ./scripts/download-ear.sh "$(earVersion)"
  - bash: ./scripts/copy-ear.sh app01.example.com app02.example.com
  - bash: ./scripts/post-release.sh app01.example.com app02.example.com      # systemctl restart
  - bash: |                                                         # NEW
      scripts/record-deploy.sh --app shop --build "$(earVersion)" --env PRE-PROD --line line1 --host app01.example.com \
        || echo "##vso[task.logissue type=warning]Status page not updated for app01 - see log above"
      scripts/record-deploy.sh --app shop --build "$(earVersion)" --env PRE-PROD --line line2 --host app02.example.com \
        || echo "##vso[task.logissue type=warning]Status page not updated for app02 - see log above"
    displayName: Record deploy on status page
    condition: succeeded()
    continueOnError: true
    timeoutInMinutes: 10
```

### 6B.4 Viewing the page

- **In Repos:** go to **Repos → Files**, switch the branch drop-down (top left) from `main` to **`deploy-status`**, and open **`DEPLOYMENTS.md`**.
- **In the wiki (recommended, so nobody has to switch branches):** go to **Overview → Wiki → Publish code as wiki**, choose your repo, **branch `deploy-status`**, folder `/`, and name it e.g. `Deployment Status`.

### 6B.5 Hourly health recheck

Copy `pipelines/status-recheck-same-repo.yml` into your repo, check the `cron`, `branches` and `pool` values marked `# <--`, and create a pipeline from it (**Pipelines → New pipeline → your repo → Existing Azure Pipelines YAML file**). It runs:

```bash
scripts/record-deploy.sh render --recheck --health-timeout 20
```

### 6B.6 Other commands

`record-deploy.sh` passes everything through to `deploy-status.sh`, using the `deploy-status` branch:

```bash
scripts/record-deploy.sh render --recheck                    # re-run all health checks
scripts/record-deploy.sh remove --app shop --env PRE-PROD --line line2 --host app02.example.com
```

Run these from any clone of your repo with push rights to the `deploy-status` branch. Use `DEPLOY_STATUS_BRANCH=<name>` to use a branch name other than `deploy-status`.

### 6B.7 Checklist (Option B)

- [ ] `scripts/deploy-status.sh` and `scripts/record-deploy.sh` are committed **in the same folder**, executable
- [ ] The `deploy-status` branch exists, and it's empty apart from the status files
- [ ] The build service has **Contribute** on the `deploy-status` branch, and that branch has no policies
- [ ] `checkout: self` has `persistCredentials: true`
- [ ] The status step comes **after** `post-release.sh`, with `condition: succeeded()`, `continueOnError: true` and `timeoutInMinutes`
- [ ] Every `record-deploy.sh` line ends with `|| echo "##vso[task.logissue type=warning]…"`, and there's no `--strict`
- [ ] `--build` uses the **same** variable as the Nexus download, and there's one `record-deploy.sh` line per box
- [ ] The first run is green, and `DEPLOYMENTS.md` on the `deploy-status` branch shows the deploy

### 6B.8 Troubleshooting (Option B)

| What you see | Why | What to do |
|---|---|---|
| `record-deploy: branch 'deploy-status' not found … creating it`, then a push error | The build service can't create branches | Create the branch by hand ([6B.2 step 2](#6b2-one-time-setup)) |
| `TF401027 … GenericContribute` / `git push failed after 5 attempts` | No Contribute on the `deploy-status` branch, or a branch policy on it | Grant Contribute in **Branch security** for that branch, and remove any policies on it |
| `fatal: could not read Username` / authentication failed | `persistCredentials: true` is missing from `checkout: self` | Add it ([6B.3](#6b3-changes-to-each-pipeline)) |
| `deploy-status.sh: No such file or directory` | The two scripts aren't in the same folder | Put `deploy-status.sh` next to `record-deploy.sh` |
| A pipeline triggers on the `deploy-status` branch | The trigger includes all branches | It shouldn't happen, because the status commits carry `[skip ci]`. Also exclude the branch: `trigger: branches: exclude: [ deploy-status ]` |

---

## 7. Template reference: `record-deploy.yml`

### 7.1 All parameters

| Parameter | Required? | Default | What it does |
|---|---|---|---|
| `app` | **yes** | | Application name shown on the page, e.g. `shop` |
| `version` | **yes** | | What was deployed: `118`, `1.4.2-b118`, `release2026`… A pipeline variable such as `$(earVersion)` or `${{ parameters.earVersion }}` is fine |
| `environment` | **yes** | | Environment name, e.g. `PRE-PROD`. Stored upper-case, so `pre-prod` and `PRE-PROD` are the same |
| `targets` | **yes** | | A list of the boxes deployed to: `- { line: line1, host: app01.example.com }`. `line` is optional |
| `healthUrl` | no | *(none)* | Health page to check after deploy. `{host}` is replaced by each box's host name. Empty means no health check, shown as ➖ n/a |
| `healthArgs` | no | *(none)* | Extra health-check options, e.g. `--expect UP --insecure --health-timeout 300`. `{host}` is replaced here too. All options are in [section 12](#12-script-reference-deploy-statussh) |
| `failOnUnhealthy` | no | `false` | `false`: a failed health check is **recorded** as ❌ DOWN and the pipeline stays green (with a warning). `true`: a failed health check **fails** the pipeline |
| `getStatusRepo` | no | `checkout` | How the status repository is fetched: `checkout`, `clone` or `none`. See [7.3](#73-how-the-template-gets-the-status-repo-getstatusrepo) |
| `repository` | no | `deploystatus` | The alias from your `resources: repositories:` block. Only change it if you used a different alias |
| `repositoryName` | no | `deploy-status` | Repository name, used only by `getStatusRepo: clone` |
| `timeoutInMinutes` | no | `10` | Maximum time per box for the status step, including the health check |

### 7.2 What the template adds to your job

For a call with two targets, the job gets three extra steps:

1. **Status page: get deploystatus** fetches the status repository (with push rights) into `$(Pipeline.Workspace)/deploy-status`.
2. **Status page: record shop on app01.example.com** health-checks and records box 1.
3. **Status page: record shop on app02.example.com** health-checks and records box 2.

All three use `condition: succeeded()`. The "record" steps turn any failure into a ⚠️ warning, so they stay green (unless `failOnUnhealthy: true`), and each has the `timeoutInMinutes` limit. All three also have `continueOnError: true` as a last safety net. The "get" step is a checkout, so it can't be wrapped: if it fails, it turns orange, and the run shows "Partially succeeded".

### 7.3 How the template gets the status repo (`getStatusRepo`)

| Value | How it works | When to use it |
|---|---|---|
| `checkout` *(default)* | A normal Azure `checkout` step with `persistCredentials: true` | Recommended. Works with every project security setting. Needs the `checkout: self` change from [6.3](#63-change-2-make-your-own-repositorys-checkout-explicit) in normal jobs |
| `clone` | A `git clone` using the job's access token (`System.AccessToken`) | When you don't want to change your job's checkouts at all. Only works if "Protect access to repositories in YAML pipelines" is **off** |
| `none` | Fetches nothing; assumes the status repo is already in `$(Pipeline.Workspace)/deploy-status` | For the **second and later** template calls in the **same job** (e.g. several apps deployed by one job) |

### 7.4 Several apps deployed by one job

Call the template once per app. The first call fetches the status repository and the later ones reuse it:

```yaml
- template: templates/record-deploy.yml@deploystatus
  parameters:
    app: shop
    version: $(shopVersion)
    environment: PROD
    targets: [ { line: line1, host: prod01.example.com }, { line: line2, host: prod02.example.com } ]

- template: templates/record-deploy.yml@deploystatus
  parameters:
    app: stock
    version: $(stockVersion)
    environment: PROD
    targets: [ { line: line1, host: prod01.example.com }, { line: line2, host: prod02.example.com } ]
    getStatusRepo: none            # already fetched by the call above
```

### 7.5 Several environments in one pipeline

If the pipeline has one stage per environment (DEV, then PRE-PROD, then PROD), add the template call at the end of the deploy job in **each** stage, with that stage's `environment` and `targets`. Each stage runs on its own agent, so each one fetches the status repo itself (use the default `getStatusRepo`).

---

## 8. Health checks explained

Health checks are **optional**. Without them the page still shows the build, box, time and person, and the Health column says ➖ n/a.

### 8.1 What counts as UP

The step requests `healthUrl` with `curl`. The box is **UP** when both of these are true:

- the response is **HTTP 200–299**, and
- if `--expect TEXT` was given, the response body **contains that text**.

**Anything else counts as DOWN:**

- an error status (4xx or 5xx);
- a redirect (3xx). Redirects are not followed, so point the URL at the exact health page;
- no answer (connection refused or timed out);
- a 2xx response that's missing the expected text.

The reason is shown on the page, e.g. `❌ DOWN — HTTP 503`, or `❌ DOWN — HTTP 200 but body lacks "UP"`.

### 8.2 Waiting for the server to start

![Health check timeline: optional delay, then an attempt every interval. The old build answering, no response and HTTP 503 all keep it waiting; HTTP 200 with the expected version means UP; reaching the timeout means DOWN](docs/images/3-health-check.svg)

After `systemctl restart`, the command returns quickly, but WebSphere takes a while to start the JVM and the application. The health check allows for this:

- it tries, and if the result isn't UP it **waits 10 seconds and tries again** (`--health-interval`);
- it keeps going for up to **180 seconds** (`--health-timeout`);
- the **first UP** answer ends the check and records ✅ UP;
- if the time runs out first, it records ❌ DOWN with the last reason seen.

**Set `--health-timeout` comfortably longer than your slowest app's normal start-up time**, e.g. `--health-timeout 300` for an app that takes three minutes. Keep the template's `timeoutInMinutes` (default 10) above it.

### 8.3 Making sure it's the *new* build that's up

A health check can be fooled if the **old** build answers it. That's why the step goes **after** `post-release.sh`: the systemd restart stops the old JVM, so anything that answers afterwards is the new one.

For extra certainty: **if the app's health or status page shows its version, use `--expect` with the version.** The check then only passes when the page shows the build you just deployed:

```yaml
healthArgs: --expect ${{ parameters.earVersion }} --insecure
```

> **Liberty hot deploy without a restart:** the old version keeps answering for a few seconds while the new one is swapped in. Add `--health-delay 15` to wait before the first attempt, or use `--expect <version>` as above.

### 8.4 Choosing `--expect`

| App type | Typical health URL | Good `--expect` |
|---|---|---|
| Status page that prints the version | `https://{host}:9443/<app>/status` | the version, e.g. `${{ parameters.earVersion }}` |
| Liberty with the `mpHealth` feature | `https://{host}:9443/health` or `/health/ready` | `UP` |
| Spring Boot Actuator inside the EAR | `https://{host}:9443/<app>/actuator/health` | `"status":"UP"` |
| A custom status page | whatever the app provides | some text it only shows when healthy |
| No health page | leave out `healthUrl` | |

### 8.5 Certificates

Internal servers often use self-signed or internal-CA certificates, which `curl` rejects (`SSL certificate problem`). Either add `--insecure` to `healthArgs`, or have the agent's administrator install the internal CA certificate on the agent.

### 8.6 When the agent can't reach the app port

Sometimes the firewall lets the agent reach the box over ssh (that's how the EAR is copied) but not on the application's HTTP port. In that case, run the check **on the box itself** over ssh, against `localhost`:

```yaml
healthUrl: http://localhost:9080/shop/health
healthArgs: --health-via-ssh --ssh-target wasadmin@{host} --expect UP
```

Requirements:

- the agent must have an ssh key for that user loaded, the same way your `scp` step does (e.g. the `InstallSSHKey` task);
- the box must have `curl` installed. Most Linux has it, but **AIX often doesn't**.

### 8.7 Should a DOWN health check fail the release?

- **Default (`failOnUnhealthy: false`):** no. The page shows ❌ DOWN with the reason, the step shows a warning, and the pipeline finishes green. This is the default because the page is for **visibility**, and a slow-starting app shouldn't block a release.
- **`failOnUnhealthy: true`:** the pipeline fails if the health check fails. The result is still written to the page first. Use this where a failed start should stop the pipeline, e.g. before a PROD stage.

### 8.8 Security

Health URLs and pipeline links appear on the page, and everyone with access to the project can read it. **Never put a username or password in a health URL** (e.g. `https://user:pass@host/…`). Health pages should not require a login.

---

## 9. Day-to-day use

### 9.1 Checking what's deployed

Open **Repos → deploy-status → DEPLOYMENTS.md** (or the wiki). Read the banner first, then the Overview, then the environment you care about. Click a build number to jump to the pipeline run that deployed it.

### 9.2 Deploying

Nothing changes. Run your deploy pipeline as usual. The page updates within a few seconds of each box finishing, plus however long the health check takes.

### 9.3 Seeing the history

- **Recent deploys** on the page shows the last 3.
- **`deploy-history.tsv`** in the repo keeps the last 500. It's a tab-separated text file you can open in Excel.
- **The commit history** of `deploy-status` (Repos → Commits) shows every single update, with its message.

### 9.4 Removing a box or application that no longer exists

If a server is decommissioned or an app retired, its row stays on the page until it's removed. To remove it, run this from any Linux/macOS machine with git access (or from a one-off pipeline step):

```bash
git clone https://dev.azure.com/<org>/<project>/_git/deploy-status
cd deploy-status
bash deploy-status.sh remove --dir . --git \
  --app shop --env PRE-PROD --line line2 --host app02.example.com
```

The app, environment, line and host must match the row exactly (environment ignores upper/lower case).

### 9.5 Changing the order of environments, or adding new ones

New environment names appear automatically. They're listed after the standard ones, alphabetically. To set your own order, add a pipeline variable called `DEPLOY_STATUS_ENV_ORDER` to the deploy pipelines and the recheck pipeline, e.g. `DEV TEST SIT UAT PRE-PROD PROD DR`.

### 9.6 Fixing a mistake

- **Wrong version or details recorded:** re-run the pipeline (or the record step) with the correct values. The row is replaced.
- **A stray row** (e.g. a host spelled two different ways): remove it as in [9.4](#94-removing-a-box-or-application-that-no-longer-exists).
- **Last resort:** edit `deployments.tsv` directly in Azure Repos. It's tab-separated, one line per box. Then run any deploy or the recheck pipeline to regenerate the page.

---

## 10. Frequently asked questions

**What exactly do I add to my pipeline? Another `.sh` script?**
That depends on the option. With **Option B**, yes: `scripts/deploy-status.sh` and `scripts/record-deploy.sh` go into your repo, and the pipeline gets one `bash:` step calling `record-deploy.sh` ([6B.3](#6b3-changes-to-each-pipeline)). With **Option A**, no new script goes into your pipeline's repository. You add about 10 lines of YAML: a `resources` entry pointing at the `deploy-status` repo, and a `- template: templates/record-deploy.yml@deploystatus` step after `post-release.sh` ([section 6](#6-adding-the-status-step-to-a-deploy-pipeline)). The template is a shared, reusable set of pipeline steps; at run time it fetches the `deploy-status` repo and runs the bash script `deploy-status.sh` from there. Think of it as calling a shared function: you pass in the app, version, environment and boxes, and it does the rest.

**Is it a separate job or pipeline?**
No. It runs as extra **steps** inside your existing deploy job, on the same agent, straight after the release steps. The only separate pipeline is the optional hourly health recheck ([5.5](#55-optional-recommended-hourly-health-recheck)).

**Does anything get installed on the WebSphere / Liberty servers?**
No. The status step runs on the build agent. The only contact with the servers is the optional health check, an HTTP GET to the health page (or `curl` over ssh if you use `--health-via-ssh`).

**Can this break or slow down a release?**
It can't break one. A status problem shows as a ⚠️ warning and the run stays green. A timeout or failed checkout is caught by `continueOnError: true`, so the run shows "Partially succeeded" but carries on. The exception is if you deliberately set `failOnUnhealthy: true`. Without a health check, it adds a few seconds per box. With one, it adds as long as the app takes to start, capped by `--health-timeout` and `timeoutInMinutes`.

**Why not run it at the same time as the deploy, to save time?**
Because the page would then claim the new build is on a box before it actually is, and a failed deploy would still be recorded as the new version. Running after the restart means the page only ever shows builds that really deployed. If time is a concern, drop the health check from the deploy step and let the hourly recheck fill in UP/DOWN.

**Why not put it inside `post-release.sh`?**
- As a separate pipeline step, it shows up on its own in the run view.
- It can be set to never fail the release.
- It works the same way regardless of where `post-release.sh` runs.
- If `post-release.sh` runs on the server itself, the server would need git access to Azure Repos, which is best avoided.

**What if two pipelines finish at exactly the same time?**
Both updates are kept. The second push is rejected, and that pipeline re-fetches, re-applies its change and pushes again.

**Can I record a deploy that was done by hand?**
Yes. Run `deploy-status.sh record` from any machine with git access, as in [section 15](#15-running-it-outside-azure-pipelines).

**My build numbers contain words. Is that OK?**
Yes. A build is stored exactly as text: `118`, `1.4.2-b118`, `release2026` and `Release 2026 Q3` all work.

**Who can see the page?**
Anyone who can read the `deploy-status` repository (or the wiki), which normally means everyone in the Azure DevOps project.

**Does the page update if nobody deploys?**
Only if the hourly recheck pipeline ([5.5](#55-optional-recommended-hourly-health-recheck)) is set up. It refreshes the Health column. Builds only change when someone deploys.

**Why is there a `[skip ci]` on every commit in `deploy-status`?**
It tells Azure DevOps not to start any pipeline because of these commits, so a status update can never trigger a build or loop.

**Can I change how the script works?**
Yes. It's `deploy-status.sh` in the `deploy-status` repository. Change it through a normal commit (ideally reviewed). Every pipeline uses the new version from its next run.

---

## 11. Troubleshooting

Start with the log of the orange or red **"Status page: …"** step in the pipeline run. Lines starting with `deploy-status:` explain what it did.

| What you see | Why | What to do |
|---|---|---|
| Run pauses: **"This pipeline needs permission to access a resource"** | First use of `deploy-status` by this pipeline, with repository protection on | Click **View → Permit** |
| `TF401019: The Git repository … does not exist`, or the checkout step fails | `name:` in the `resources` block is wrong | It must be `YourProject/deploy-status`, using the exact project and repository names |
| `TF401027: You need the Git 'GenericContribute' permission` / `git push failed after 5 attempts` | The build service can't push to `deploy-status`, or `main` has a branch policy | Grant **Contribute** ([5.3](#53-allow-pipelines-to-push-to-it)) and remove any PR policy on `main` in `deploy-status` |
| An earlier step suddenly can't find `post-release.sh` or other repo files | The status checkout changed where your own repository is checked out | Add `- checkout: self` with `path: s` as the job's first step ([6.3](#63-change-2-make-your-own-repositorys-checkout-explicit)), or use `getStatusRepo: clone` |
| `getStatusRepo: clone` fails with 401/403 | "Protect access to repositories in YAML pipelines" is on | Use the default `getStatusRepo: checkout` |
| `cp: cannot stat '…/deploy-status/deploy-status.sh'` | The status repo wasn't fetched in this job | Use `getStatusRepo: none` only after an earlier call **in the same job**. Otherwise use `checkout` |
| `missing required command(s): …` | The agent lacks a basic tool (e.g. `curl` or `git`) | Ask the agent administrators to install what's listed. The release itself is unaffected |
| Health: `no response: Failed to connect` | The agent can't reach the app's port (firewall), or the app is down | Check the URL from the agent. If it's a firewall, use `--health-via-ssh` ([8.6](#86-when-the-agent-cant-reach-the-app-port)) |
| Health: `no response: SSL certificate problem` | Self-signed or internal certificate | Add `--insecure`, or install the CA on the agent ([8.5](#85-certificates)) |
| Health: `HTTP 302` | The URL redirects, usually to a login page | Use the exact health URL, which must not require login |
| Health: `HTTP 200 but body lacks "…"` | The page answered but didn't contain the `--expect` text | Check what the page really returns. With `--expect <version>`, the old build may still be running |
| Health DOWN at deploy, but the app is fine a few minutes later | The app takes longer to start than `--health-timeout` | Raise it, e.g. `--health-timeout 300`, and keep `timeoutInMinutes` above it |
| ✅ UP but the new build isn't actually live | The old build answered the check | Make sure the step is **after** the restart. Use `--expect <version>` ([8.3](#83-making-sure-its-the-new-build-thats-up)) |
| `--health-via-ssh`: `curl: not found` / `ksh: curl: not found` | The box has no `curl` (common on AIX) | Install curl on the box, or check from the agent directly |
| `--health-via-ssh`: `Permission denied (publickey)` / `Host key verification failed` | The agent has no ssh key, or doesn't know that host | Load the key and known_hosts the same way your `scp` step does (e.g. `InstallSSHKey`) |
| The same box appears twice | Host or line spelled differently between runs (`app01` vs `app01.example.com`) | Pick one spelling for all pipelines, and remove the stray row ([9.4](#94-removing-a-box-or-application-that-no-longer-exists)) |
| `timed out waiting for …/.deploy-status.lock` | A previous status step on the same agent was killed mid-update | If nothing else is running, delete that folder on the agent, or just re-run |
| Page shows an old build after a deploy | The status step was skipped (an earlier step failed) or showed a warning | Check the run. The step only records successful deploys |

---

## 12. Script reference: `deploy-status.sh`

The template calls the script for you. You only need this section to add options through `healthArgs`, or to run the script by hand.

```
deploy-status.sh <command> [options]
```

### 12.1 Commands

| Command | What it does |
|---|---|
| `record` | Adds or updates one box's row, runs its health check (if given), adds a history line, and regenerates the page |
| `render` | Regenerates the page from the stored data. With `--recheck`, it first re-runs every stored health check (used by the hourly pipeline) |
| `remove` | Deletes one row (decommissioned box or app) and regenerates the page |
| `--help` | Prints usage |

### 12.2 Deployment options

| Option | Required? | Description |
|---|---|---|
| `--app NAME` | `record`, `remove` | Application name |
| `--build VERSION` | `record` | What was deployed. Any text |
| `--env NAME` | `record`, `remove` | Environment. Stored upper-case |
| `--line NAME` | no | Line, e.g. `line1`. For `remove`, give it if the row has one |
| `--host HOST` | `record`, `remove` | The box |
| `--deployed-by WHO` | no | "By" column. **Filled in automatically in Azure Pipelines** (the person who started the run) |
| `--pipeline-url URL` | no | Link behind the build number. **Filled in automatically in Azure Pipelines** (link to the run) |

### 12.3 Health check options (use these in `healthArgs`)

| Option | Default | Description |
|---|---|---|
| `--health-url URL` | none | The page to check. The template sets this from `healthUrl` |
| `--expect TEXT` | none | The response must also contain `TEXT` |
| `--insecure` | off | Accept self-signed / internal certificates |
| `--health-timeout SEC` | `180` | Keep retrying for up to this many seconds |
| `--health-interval SEC` | `10` | Wait this long between attempts |
| `--health-delay SEC` | `0` | Wait this long before the first attempt |
| `--health-via-ssh` | off | Run the check on the box over ssh (use a `localhost` URL) |
| `--ssh-target USER@HOST` | the host | ssh login for `--health-via-ssh`, e.g. `wasadmin@{host}` |
| `--strict` | off | Exit with code 2 if the check fails. The template sets this from `failOnUnhealthy` |
| `--recheck` | off | `render` only: re-run all stored health checks |

### 12.4 Storage and page options

| Option | Environment variable | Default | Description |
|---|---|---|---|
| `--dir PATH` | `DEPLOY_STATUS_DIR` | `.` | Folder with the data files and page (the template uses the status repo checkout) |
| `--git` | `DEPLOY_STATUS_GIT=1` | off | Fetch, commit and push the folder as a git repository, retrying if another update got there first |
| `--git-branch NAME` | `DEPLOY_STATUS_BRANCH` | `main` | Branch to update |
| `--output FILE` | `DEPLOY_STATUS_OUTPUT` | `DEPLOYMENTS.md` | Name of the page file |
| `--env-order "A B C"` | `DEPLOY_STATUS_ENV_ORDER` | `DEV SIT UAT PRE-PROD PROD` | Order of environments on the page |
| | `DEPLOY_STATUS_TITLE` | `Deployment Status` | Page heading |
| | `DEPLOY_STATUS_HISTORY_ROWS` | `3` | Rows in "Recent deploys" |
| | `DEPLOY_STATUS_SSH_OPTS` | none | Extra ssh options for `--health-via-ssh` |
| | `HEALTH_TIMEOUT`, `HEALTH_INTERVAL`, `HEALTH_DELAY` | `180`, `10`, `0` | Same as the options above |

In Azure Pipelines, a **pipeline variable** with one of these names reaches the script automatically, e.g. a variable `DEPLOY_STATUS_ENV_ORDER`.

### 12.5 Exit codes

| Code | Meaning |
|---|---|
| `0` | Success. Also returned when a health check fails, unless `--strict` is set |
| `1` | Something went wrong: bad options, a lock timeout, or the push failed 5 times |
| `2` | `--strict` was set and the health check failed |

---

## 13. Optional: full deploy template for new pipelines

**Skip this section if you're adding the status step to existing pipelines.**

For building a **new** deploy pipeline from scratch, `templates/deploy-ear.yml` does the whole job. For each environment it:

1. downloads the EAR from Nexus;
2. copies it with `scp` to every box;
3. optionally runs a restart command (e.g. `sudo systemctl restart …`) on each box;
4. records everything with `record-deploy.yml`.

`pipelines/example-deploy-pipeline.yml` shows it used for DEV → PRE-PROD → PROD.

### 13.1 Extra setup the full template needs

Your existing pipelines probably have their own equivalents of these already.

1. **ssh key as a secure file:**
   - Go to **Pipelines → Library → Secure files → + Secure file** and upload the **private** key for the WebSphere ssh user. Name it `was_deploy_key`.
   - Under **Pipeline permissions**, allow the pipeline to use it.
   - The matching public key must be in `~wasadmin/.ssh/authorized_keys` on every box.
2. **Variable group `deploy-secrets`:**
   - Go to **Pipelines → Library → + Variable group**.
   - Add `nexusUser`, `nexusPassword` (click the 🔒 to make it secret) and `wasKnownHosts`. Set `wasKnownHosts` to the output of `ssh-keyscan host1 host2 …`, covering every box.
   - Allow the pipeline to use the group.
3. **Environments:** under **Pipelines → Environments**, create `DEV`, `PRE-PROD` and `PROD`. Optionally add **Approvals and checks** on PROD.

### 13.2 `deploy-ear.yml` parameters

| Parameter | Required | Default | Description |
|---|---|---|---|
| `environment` | yes | | Azure DevOps environment **and** the name on the page |
| `app` | yes | | Application name |
| `version` | yes | | Version to download and deploy |
| `targets` | yes | | Boxes: `- { line: line1, host: app01.example.com }` |
| `deployDir` | yes | | Monitored directory on the boxes (see 13.3) |
| `earUrl` | yes | | Nexus download URL. `{app}` and `{version}` are filled in |
| `sshUser` | no | `wasadmin` | ssh user on the boxes |
| `sshKeySecureFile` | no | `was_deploy_key` | Name of the secure file with the private key |
| `restartCommand` | no | *(none)* | Command run on each box after the copy, e.g. `sudo systemctl restart was-server1`. Leave it empty for Liberty hot deploy |
| `healthUrl`, `healthArgs`, `failOnUnhealthy` | no | | As in [7.1](#71-all-parameters) |
| `repository` | no | `deploystatus` | Alias of the status repo in `resources` |
| `pool` | no | `my-linux-pool` | Self-hosted agent pool |

### 13.3 Where the EAR goes on the box

Paths vary by installation, so check yours:

| Server | Typical monitored directory | When the EAR is picked up |
|---|---|---|
| **Liberty** | `/opt/IBM/WebSphere/Liberty/usr/servers/<server>/dropins/` | Within seconds (hot deploy), or at restart |
| **Traditional WebSphere** (monitored directory enabled) | `/opt/IBM/WebSphere/AppServer/profiles/<profile>/monitoredDeployableApps/servers/<server>/` | At the next poll, or at restart |

---

## 14. What's in this repository

```
deploy-status/
├── README.md                          ← this guide
├── LICENSE                            ← MIT licence
├── deploy-status.sh                   ← the script (records, health-checks, builds the page)
├── scripts/
│   └── record-deploy.sh               ← Option B: wrapper you call from your own repo's pipeline
├── templates/
│   ├── record-deploy.yml              ← ★ the step template every deploy pipeline uses
│   └── deploy-ear.yml                 ← optional: full deploy job for new pipelines
├── pipelines/
│   ├── status-recheck.yml             ← hourly health recheck (Option A)
│   ├── status-recheck-same-repo.yml   ← hourly health recheck (Option B)
│   └── example-deploy-pipeline.yml    ← optional: example new pipeline using deploy-ear.yml
├── docs/images/                       ← pictures used in this guide
│
│   created automatically by the first deploy:
├── DEPLOYMENTS.md                     ← THE STATUS PAGE
├── deployments.tsv                    ← current state (one row per box)
└── deploy-history.tsv                 ← last 500 deploys
```

> The upstream copy of this tooling is at https://github.com/DCodeAus/DeployStatusAzure. **Pipelines use the copy in your Azure Repos `deploy-status` repository.** If you improve it, commit there, and pull in upstream changes when you want them.

---

## 15. Running it outside Azure Pipelines

The script is plain bash and doesn't depend on Azure, so you can run it anywhere with `bash`, `git` and `curl`. That includes recording a manual deploy, or testing changes on your own machine.

**Record a deploy by hand:**

```bash
git clone https://dev.azure.com/<org>/<project>/_git/deploy-status
cd deploy-status
bash deploy-status.sh record --dir . --git \
  --app shop --build release2026 --env UAT --line line1 --host uat01.example.com \
  --deployed-by "Your Name"
```

**Try it locally without git or servers** (writes to `/tmp/ds` only):

```bash
bash deploy-status.sh record --dir /tmp/ds --app shop --build 118 --env DEV --host dev01
bash deploy-status.sh record --dir /tmp/ds --app shop --build 118 --env PRE-PROD --line line1 --host app01
bash deploy-status.sh record --dir /tmp/ds --app shop --build release2026 --env PRE-PROD --line line2 --host app02
cat /tmp/ds/DEPLOYMENTS.md
```

**Other CI tools:** it also detects Jenkins (`$BUILD_URL`, `$BUILD_USER_ID`) and GitLab (`$CI_JOB_URL`, `$GITLAB_USER_LOGIN`) for the build link and "By" column.

---

## 16. Known limitations and what has been tested

**Tested** (locally, on macOS with bash 3.2):

- recording, updating rows and the ⚠️ build-mismatch marker;
- builds that are numbers or words;
- health checks: passing, failing, timing out, `--expect`, `--strict`, `--health-delay`, and `--health-via-ssh` (with a simulated ssh);
- the hourly `--recheck`, and `remove`;
- **six pipelines pushing at the same moment, with nothing lost**;
- a simulation of Azure's checkout step (shallow, detached) with the script run from the status repo;
- the template's record step run with the same environment variables Azure provides;
- Option B (`record-deploy.sh`): first-run branch creation (including two runs creating it at once), 9 concurrent records from two simulated agents, `render --recheck` and `remove`, with `main` and the pipeline's working copy left untouched.

**Not yet tested:**

- **inside a real Azure DevOps pipeline.** The first real run is the final check, and the most likely first-run issues are the repository permission ([5.3](#53-allow-pipelines-to-push-to-it)) and the checkout path ([6.3](#63-change-2-make-your-own-repositorys-checkout-explicit));
- on a Linux agent, which is designed for but not yet run;
- against real WebSphere / Liberty servers.

**Limitations:**

- The page shows the **current** state plus the last 3 deploys. Older history is in `deploy-history.tsv` (last 500) and the repository's commit history.
- A health check is a single HTTP request: it shows the app answered, not that every feature works.
- Hosts must be spelled consistently, or the same box appears twice.
- The recheck uses the health settings stored at the box's **last deploy**. Changing a health URL takes effect after the next deploy to that box.

---

## Licence

MIT. See [LICENSE](LICENSE). Use it, change it and share it; there's no warranty.
