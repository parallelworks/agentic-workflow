# Studio Workshop Deployment

This describes how the shared workshop Studio is configured. It's one instance of [ACTIVATE Studio](https://github.com/parallelworks/activate-studio), launched with the repository's `deploy/workflow.yaml` (release `v1.231`) on a cloud cluster. Several ACTIVATE users share it, and each uses their own AI provider.

- **Launched by:** a single administrator, the ACTIVATE user who runs the workflow.
- **Inputs file:** `workshop-inputs.json`
- **Posture:** `multi-strict` ("Multi-user, personal keys required")

---

## 1. How ACTIVATE users are kept apart

Everyone uses the same Studio, but each person is identified separately, and their models, chats and credentials are kept separate.

| What | How it's separated |
| --- | --- |
| **Identity** | The ACTIVATE session proxy forwards a short-lived signed token (`X-PW-User-Token`, `sub: user:<username>`) with every request. The Studio checks it against the platform's keys. Sign-in is required: requests without a valid token are refused. |
| **AI models** | Each participant connects their own provider in **Settings → Accounts**: either **Sign in with ACTIVATE** (the gateway models on their own account) or their own **OpenAI-compatible endpoint** and key. The strict posture never falls back to the deployment's model endpoint or credential. Without their own provider, chat tells them to connect one. |
| **Platform actions** | My library, buckets, workflows, desktops and pw code run on the participant's own ACTIVATE sign-in or key. The Studio's own ACTIVATE credential is never used for a person. |
| **Chats** | Each conversation belongs to its author and isn't visible to others (`shared_chat_history: false`). |
| **Saved credentials** | Kept per user in the Studio's encrypted store in the index directory. |
| **My library** | Each participant's own folder on the cluster, read and written as that participant, through their own ACTIVATE access. This needs the cluster to be shared with their group. |
| **Shared library** | **Not** separated. Every signed-in user can search and read it. By default they can also change it, and all changes are written as the administrator's Linux account (see section 3). |
| **Administration** | Only the administrator can change settings, indexing, depth, updates or who may change files. `admins` is left empty: the user who launches the workflow (`PW_USER`) is always an administrator, so nobody else is. |

**Limit:** this separation is enforced by the Studio, on the identity ACTIVATE gives it. It does **not** separate people on the filesystem. The server and every file it writes belong to the administrator's Linux account.

---

## 2. Dependence on ACTIVATE

This deployment can't run without ACTIVATE.

- **Launch:** the deploy workflow runs on ACTIVATE against an ACTIVATE cluster (`resource`).
- **Access:** participants reach the Studio only through the ACTIVATE session proxy. The URL is an ACTIVATE endpoint, and the session must be **shared with the workshop group** on ACTIVATE.
- **Sign-in:** user identity comes only from the token the proxy forwards (`AUTH_JWKS_URL` = `https://<platform_host>/api/platform/keys`). Without ACTIVATE there's no sign-in, and the strict posture refuses everyone.
- **Endpoint registration:** `pw endpoints http` uses the administrator's **pw CLI sign-in on the cluster** (`pw_api_key` is left empty on purpose, so no key sits in a file).
- **Models:** participants usually sign in with ACTIVATE to use its AI gateway. An outside OpenAI-compatible endpoint also works, but only after they've reached the Studio through ACTIVATE.
- **Participant access to the cluster:** My library and pw code need the cluster to be shared with the workshop group on ACTIVATE.

**On the cluster before each launch** (as the administrator):

```bash
pw auth login --device   # once per cluster; approve the code in ACTIVATE
pw auth whoami           # confirm user and platform
```

The CLI sign-in is stored in the administrator's home folder on the cluster. It's lost if the cluster is rebuilt, and it expires after 30 days unused or 90 days in total.

---

## 3. Security considerations

The ACTIVATE warning that "session sharing allows other users to act as your user" applies to where the program runs. The Studio runs as the administrator's account. The strict posture limits what participants can do *through the Studio*. It can't change which account the process runs as.

**What protects the administrator**

- Participants are identified as themselves, never as the administrator. The proxy token carries no credentials.
- The administrator's ACTIVATE credential runs nothing on a participant's behalf.
- No shell runs as the administrator: on a Studio with sign-in, the host's own pw code isn't offered to anyone.
- **Custom tools are off** (`custom_tools: false`). A custom tool runs commands as the administrator's account and could read everyone's chats and saved sign-ins. Keep it off.
- Only the administrator can change settings.

**What still runs as the administrator**

1. **Shared library:** readable by all, and writable by all by default. Every change lands as the administrator's file. Set **Settings → Indexing → Libraries → Who may change files** to add-only or read-only, and keep nothing private in it.
2. **The Studio process can read the administrator's home folder:** the pw CLI sign-in, the participants' encrypted sign-ins in the index directory, and the key that decrypts them. No Studio feature exposes these files, but a flaw in the Studio would act with the administrator's account.
3. **The pw CLI sign-in on the cluster** can act as the administrator on ACTIVATE. If participants can log in to the cluster, make sure home folders aren't readable by other accounts.

**Practices for this deployment**

- Use a cluster made for the workshop, with only workshop material in the shared library.
- Keep `custom_tools: false` and `shared_chat_history: false`.
- Restrict **Who may change files** before participants arrive.
- After the workshop:
  - revoke the session share
  - run `pw auth logout` on the cluster, or delete the cluster
  - stop the Studio with a **Cleanup** run

---

## 4. Inputs to set for each deployment

`workshop-inputs.json` is ready to use apart from three things. Everything else stays as it is, including `admins: ""`.

| Input | Where | Set it to |
| --- | --- | --- |
| **Cluster** | `resource_and_execution.resource` | The name of the ACTIVATE cluster that runs the Studio. |
| **Platform host** | `model_settings.platform_host` | Your ACTIVATE host, e.g. `activate.parallel.works`. Used for sign-in and the JWT keys. |
| **Studio root** | `app_settings.workdir`, `kb_settings.kb_root`, `kb_settings.index_base` | Paths under the cluster's shared storage for the administrator: `/shared/<admin>/studio-work`, `/shared/<admin>/workshop-kb`, `/shared/<admin>/studio-index`. |

Keep the Studio root on `/shared`, not `~`. On a cloud cluster, home folders are on each node's own disk and can be lost. The library, index and settings survive restarts only if the cluster's `/shared` storage is kept.

**Template** (fill in the three placeholders):

```json
{
  "resource_and_execution": { "resource": "<cluster-name>", "scheduler": false },
  "session_settings": { "session_name": "studio-workshop", "unique_suffix": false, "session_method": "web" },
  "app_settings": {
    "app_name": "Studio Workshop",
    "suggested_prompts": "What is in the workshop library?;Summarize the getting-started guide;Which files changed most recently?",
    "workdir": "/shared/<admin>/studio-work",
    "source": "github",
    "repo_url": "https://github.com/parallelworks/activate-studio",
    "git_ref": "v1.231",
    "bundle_file": "studio-bundle.tar.gz",
    "refresh_software": false,
    "self_url": "",
    "app_port": 0
  },
  "kb_settings": {
    "kb_root": "/shared/<admin>/workshop-kb",
    "index_base": "/shared/<admin>/studio-index",
    "kb_label": "Workshop Library",
    "mission": "A hands-on workshop Studio. Everyone shares the Workshop Library; each participant uses their own ACTIVATE sign-in or their own AI provider for chat.",
    "starter_dirs": "materials,exercises,datasets",
    "build_gufi": true,
    "run_index": true
  },
  "model_settings": { "posture": "multi-strict", "platform_host": "<platform-host>", "pw_api_key": "", "gateway_url": "" },
  "access_settings": {
    "admins": "",
    "bucket_endpoints": "",
    "shared_chat_history": false,
    "oidc_client_id": "",
    "oidc_client_secret": "",
    "custom_tools": false
  }
}
```

No secrets are in this file (`pw_api_key` and `oidc_client_secret` are empty), so it's safe to commit.

---

## Settings made in the Studio after launch

These aren't workflow inputs. They're saved in the Studio's settings and kept across relaunches.

- **Settings → Indexing → Libraries → Depth:** **Meaning on all files**, so code repositories get search by meaning and a full semantic map. The default, *Meaning on documents*, covers only documents, Markdown, text and images.
- **Settings → Indexing → Libraries → Who may change files:** add-only or read-only for participants.

## Operating the deployment

| Task | How |
| --- | --- |
| **Start** | Run the workflow with `session_method: "web"`. Check `endpoint.log` in the work directory for the URL. |
| **Test a deployment** | Run it with `session_method: "e2e"`. |
| **Stop** | Run it with `session_method: "cleanup"` and the same session name. This stops the watchdog first, then the server (SIGTERM), then the endpoint agent. Killing only `studio-server` doesn't work: the run loop and watchdog start it again. |
| **Stop by hand** | In the work directory: `kill "$(cat watchdog.pid)"`, then `pkill -TERM -u "$(id -u)" -f 'studio-serve[.]sh'`, then `kill "$(cat agent.pid)"`. Never `kill -9` the server. |
| **Restart** | Run with `"web"` again. The existing library, index and settings are reused. An index job cut off by SIGTERM picks up where it stopped. |
| **After every (re)launch** | Run `pw auth whoami` on the cluster. Confirm the session is still shared with the workshop group, since a relaunch registers a new endpoint. |
| **Participants** | Hand out `studio-workshop-participant-checklist.md`. |

